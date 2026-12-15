"""One call's live transcription: Apple speech per track in iOSService, Whisper here, echo filter, language per
line, translation, storage, and the transcript topic."""
from __future__ import annotations

import asyncio
import logging
import time
from collections import deque

from pc_common.channel import ChannelError

from .hybrid import EchoFilter, HybridTranscriber, Segment
from .langid import LANGUAGES, language_of_locale, locale_for
from .ring import AudioRing
from .translate import SegmentTranslations

log = logging.getLogger("pc.pipeline")
TRACKS = {"mic": "You", "system": "Them"}


class CallPipeline:
    def __init__(self, svc, event_id: str, started_ms: int, tracks: dict[str, str] | None = None):
        self.svc = svc
        self.event_id = event_id
        self.started_ms = started_ms
        self.settings = svc.settings
        self.rings = {t: AudioRing(120) for t in (tracks or TRACKS)}
        self.hybrids = {t: HybridTranscriber(t, speaker, self.rings[t], svc.whisper, svc.glossary_for,
                                             self._from_hybrid, started_ms, self._on_language)
                        for t, speaker in (tracks or TRACKS).items()}
        self.echo = EchoFilter(self._on_segment)
        self.translations = SegmentTranslations(svc.translator, event_id, self.put, self.settings)
        self.engine_language = {t: self.settings.get("start_language", "en") for t in self.hybrids}
        self.votes = {t: deque(maxlen=3) for t in self.hybrids}
        self.mismatch = {t: False for t in self.hybrids}
        self.stored: set[str] = set()
        self.finals: dict[str, Segment] = {}
        self._partial_at: dict[str, float] = {}
        self._partial_later: dict[str, asyncio.TimerHandle] = {}
        self._store_q: asyncio.Queue = asyncio.Queue()
        self._store_task: asyncio.Task | None = None
        self._warm_task: asyncio.Task | None = None
        self._switching: set[str] = set()
        self.notes: list[str] = []
        self.live_final_at: dict[str, float] = {}

    # ------------------------------------------------------------ lifecycle

    async def start(self) -> None:
        loop = asyncio.get_running_loop()
        self._store_task = loop.create_task(self._store_writer())
        if self.settings.get("warm_translation", True):
            self._warm_task = loop.create_task(self.svc.translator.warm(self.svc.translator.call_pairs()))
        for track in self.hybrids:
            await self._start_engine(track, self.engine_language[track])

    async def _start_engine(self, track: str, lang: str, fallback: bool = True) -> bool:
        locale = locale_for(lang, self.settings.get("locales"))
        glossary = self.svc.glossary_for(lang).terms
        try:
            await self.svc.ios.call("speech.start", {"track": track, "locale": locale, "glossary": glossary},
                                    timeout=60)
            self.engine_language[track] = lang
            return True
        except ChannelError as e:
            if e.code == "not_installed":
                self.svc.missing_speech.add(lang)
                name = {"en": "English", "fr": "French", "de": "German"}.get(lang, locale)
                self.svc.notice("speech_missing", f"Apple's {name} speech model is not downloaded, so Whisper writes "
                                f"{name} lines a moment later. Download it in Setup › Speech.")
            else:
                self.notes.append(f"speech {track}: {e.code} {e.message[:100]}")
            if fallback and lang != "en":
                return await self._start_engine(track, "en", fallback=False)
            return False

    async def stop(self) -> None:
        try:
            await self.svc.ios.call("speech.stop", {}, timeout=60)
        except ChannelError as e:
            self.notes.append(f"speech stop: {e.code}")
        for h in self.hybrids.values():
            await h.finish()
        for handle in self._partial_later.values():
            handle.cancel()
        await self.translations.drain()
        if self._warm_task and not self._warm_task.done():
            self._warm_task.cancel()
        self._store_q.put_nowait(None)
        if self._store_task:
            await self._store_task

    # ------------------------------------------------------------ inputs

    def on_speech(self, ev: dict) -> None:
        h = self.hybrids.get(ev.get("track"))
        if h is not None:
            h.handle(ev)

    def on_audio(self, body: dict, payload: bytes) -> None:
        ring = self.rings.get(body.get("track"))
        if ring is not None:
            ring.append(payload, body.get("index"))

    # ------------------------------------------------------------ segments

    def _from_hybrid(self, seg: Segment) -> None:
        if seg.stage == "live_final":
            self.live_final_at[seg.id] = time.monotonic()
        self.echo.handle(seg)

    def _on_segment(self, seg: Segment) -> None:
        if not seg.text:
            self.svc.publish("transcript", {**seg.public(self.event_id), "withdrawn": True})
            self.translations.on_segment(seg)
            self.finals.pop(seg.id, None)
            if seg.id in self.stored:
                self._store_q.put_nowait(("delete", "transcript_segment", [seg.id]))
            return
        if seg.stage == "partial":
            self._publish_partial(seg)
        else:
            later = self._partial_later.pop(seg.id, None)
            if later:
                later.cancel()
            self.svc.publish("transcript", seg.public(self.event_id))
        if seg.final:
            self.finals[seg.id] = seg
            self.stored.add(seg.id)
            self._store_q.put_nowait(("put", "transcript_segment", [self._row(seg)]))
        self.translations.on_segment(seg)

    def _publish_partial(self, seg: Segment) -> None:
        """At most one partial per line every partial_ms; a held-back partial is sent when its slot comes."""
        if self.mismatch.get(seg.track):
            # Apple is listening in the wrong language: its partials are noise until Whisper's line arrives.
            seg = Segment(**{**seg.__dict__, "text": "…"})
        gap = self.settings.get("partial_ms", 250) / 1000
        now = time.monotonic()
        wait = self._partial_at.get(seg.id, 0.0) + gap - now
        if wait <= 0:
            self._partial_at[seg.id] = now
            self.svc.publish("transcript", seg.public(self.event_id))
            return
        old = self._partial_later.pop(seg.id, None)
        if old:
            old.cancel()

        def send():
            self._partial_later.pop(seg.id, None)
            self._partial_at[seg.id] = time.monotonic()
            self.svc.publish("transcript", seg.public(self.event_id))
        self._partial_later[seg.id] = asyncio.get_running_loop().call_later(wait, send)

    def _row(self, seg: Segment) -> dict:
        return {"id": seg.id, "event_id": self.event_id, "start_time": round(seg.start, 3),
                "end_time": round(seg.end, 3), "text": seg.text, "speaker": seg.speaker, "is_final": 1,
                "created_at": seg.created_at, "track": seg.track, "language": seg.language, "engine": seg.engine,
                "confidence": seg.probability, "wall_ms": seg.wall_ms}

    # ------------------------------------------------------------ language

    def _on_language(self, track: str, lang: str, prob: float, seconds: float) -> None:
        """Switches a track's Apple engine after `switch_after` lines in a row in another language."""
        votes = self.votes[track]
        votes.append(lang)
        engine = self.engine_language[track]
        need = self.settings.get("switch_after", 2)
        recent = list(votes)[-need:]
        self.mismatch[track] = len(recent) == need and all(v != engine for v in recent)
        if (self.mismatch[track] and len(set(recent)) == 1 and lang in LANGUAGES
                and track not in self._switching and lang not in self.svc.missing_speech):
            self._switching.add(track)
            asyncio.get_running_loop().create_task(self._switch(track, lang))

    async def _switch(self, track: str, lang: str) -> None:
        try:
            if await self._start_engine(track, lang, fallback=False):
                self.mismatch[track] = False
                self.svc.publish("parse.language", {"event_id": self.event_id, "track": track, "language": lang})
        finally:
            self._switching.discard(track)

    # ------------------------------------------------------------ storage

    async def put(self, table: str, rows: list[dict]) -> None:
        self._store_q.put_nowait(("put", table, rows))

    async def _store_writer(self) -> None:
        """One writer, so rows reach iStore in the order they were made (translations after their line)."""
        while True:
            item = await self._store_q.get()
            if item is None:
                return
            op, table, data = item
            try:
                if op == "put":
                    await self.svc.store.call("store.put", {"table": table, "rows": data}, timeout=30)
                else:
                    await self.svc.store.call("store.delete", {"table": table, "ids": data}, timeout=30)
            except ChannelError as e:
                self.notes.append(f"store {table}: {e.code}")
                log.warning("store %s %s: %s", op, table, e.code)

    def stats(self) -> dict:
        delays = [d for h in self.hybrids.values() for d in h.refine_delays]
        return {"event_id": self.event_id,
                "tracks": {t: {**h.counts, "engine_language": self.engine_language[t]} for t, h in self.hybrids.items()},
                "refine_p50": _pct(delays, 50), "refine_p95": _pct(delays, 95),
                "translate_p50": _pct(self.translations.delays, 50), "translate_p95": _pct(self.translations.delays, 95),
                "meeting_language": self.translations.meeting_language, "notes": self.notes[-10:],
                "offsets": {t: round(h.offset, 3) for t, h in self.hybrids.items()}}


def _pct(xs: list[float], p: int) -> float | None:
    if not xs:
        return None
    s = sorted(xs)
    return round(s[min(len(s) - 1, int(len(s) * p / 100))], 3)
