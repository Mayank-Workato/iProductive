"""Live text from Apple's engine, then Whisper's revision of each finished line (port of HybridTranscriber).

- Partials arrive on the speech topic and are published under one stable id per line (stage "partial").
- When Apple finalizes a line, it is published at once (stage "live_final") so translation can start, and its
  audio is re-decoded by Whisper with the glossary and the previous line as prompt. Whisper also says which
  language was spoken; the line is re-published with stage "final".
- With no Whisper, a failed or rejected refinement, a line too short to refine, or a refinement that waited past
  its deadline, Apple's own text becomes final. Refinement is an upgrade, never a dependency.
- A line is final exactly once. Refinements run in line order, so the previous-line context is always right.
"""
from __future__ import annotations

import asyncio
import logging
import time
import uuid
from dataclasses import dataclass, replace

from . import text as T
from .langid import LANGUAGES, language_of_locale
from .ring import AudioRing

log = logging.getLogger("pc.hybrid")


@dataclass
class Segment:
    id: str
    track: str
    speaker: str
    start: float          # seconds since the call started
    end: float
    text: str
    stage: str            # partial | live_final | final
    language: str
    engine: str           # apple | whisper
    locale: str
    created_at: float
    wall_ms: int
    probability: float | None = None

    @property
    def final(self) -> bool:
        return self.stage == "final"

    def public(self, event_id: str | None) -> dict:
        return {"event_id": event_id, "id": self.id, "track": self.track, "speaker": self.speaker,
                "start": round(self.start, 3), "end": round(self.end, 3), "text": self.text, "stage": self.stage,
                "final": self.final, "language": self.language, "engine": self.engine, "wall_ms": self.wall_ms}


class HybridTranscriber:
    min_refine_seconds = 0.6
    lead_pad = 0.15
    trail_pad = 0.15
    use_previous_text = True
    refine_deadline = 20.0
    # A line Whisper hears in another language than the engine's counts only if it is this long and sure.
    other_language_min_seconds = 1.2
    other_language_min_probability = 0.6

    def __init__(self, track: str, speaker: str, ring: AudioRing, whisper, glossary_for, emit,
                 call_start_ms: int | None = None, on_language=None):
        self.track, self.speaker, self.ring = track, speaker, ring
        self.whisper = whisper
        self.glossary_for = glossary_for          # language -> Glossary
        self.emit = emit
        self.on_language = on_language           # (track, language, probability, seconds)
        self.call_start_ms = call_start_ms
        self.track_start_ms: int | None = None
        self.locale = "en-US"
        self.open_id: str | None = None
        self.open_created = 0.0
        self.open_text = ""
        self.open_start = self.open_end = 0.0
        self.last_final_text: str | None = None
        self.last_final_language: str | None = None
        self.queue: asyncio.Queue | None = None
        self.worker: asyncio.Task | None = None
        self.refine_delays: list[float] = []
        self.counts = {"partials": 0, "finals": 0, "refined": 0, "rejected": 0, "skipped": 0, "failed": 0}

    # ------------------------------------------------------------ times

    @property
    def offset(self) -> float:
        """Call seconds at the track's first sample."""
        if self.call_start_ms is None or self.track_start_ms is None:
            return 0.0
        return (self.track_start_ms - self.call_start_ms) / 1000

    def _segment(self, sid: str, start: float, end: float, text: str, stage: str, created: float) -> Segment:
        return Segment(sid, self.track, self.speaker, start + self.offset, end + self.offset, text, stage,
                       language_of_locale(self.locale), "apple", self.locale, created,
                       int((self.track_start_ms or 0) + start * 1000))

    # ------------------------------------------------------------ engine updates

    def handle(self, ev: dict) -> None:
        if ev.get("track_start_ms"):
            self.track_start_ms = int(ev["track_start_ms"])
        self.locale = ev.get("locale") or self.locale
        text = (ev.get("text") or "").strip()
        final = bool(ev.get("final"))
        start, end = float(ev.get("start", 0)), float(ev.get("end", 0))
        if not text:
            # An empty final closes the open line: finalize it with its last partial.
            if not final or self.open_id is None or not self.open_text:
                if final:
                    self.open_id = None
                return
            text, start, end = self.open_text, self.open_start, self.open_end
        sid = self.open_id or str(uuid.uuid4())
        if self.open_id is None:
            self.open_created = time.time()
        created = self.open_created
        self.open_id = None if final else sid
        if final:
            self.open_text = ""
        else:
            self.open_text, self.open_start, self.open_end = text, start, end
            self.counts["partials"] += 1

        can_refine = (final and self.whisper is not None and self.whisper.available
                      and (end - start) >= self.min_refine_seconds)
        stage = "partial" if not final else ("live_final" if can_refine else "final")
        seg = self._segment(sid, start, end, text, stage, created)
        if stage == "final":
            self.counts["finals"] += 1
            self._enqueue(("context", seg.text, seg.language))
        self.emit(seg)
        if can_refine:
            self._enqueue(("refine", seg, start, end, time.monotonic()))

    def _enqueue(self, item) -> None:
        if self.whisper is None:
            if item[0] == "context":
                self.last_final_text, self.last_final_language = item[1], item[2]
            return
        if self.queue is None:
            self.queue = asyncio.Queue()
            self.worker = asyncio.get_running_loop().create_task(self._work())
        self.queue.put_nowait(item)

    async def _work(self) -> None:
        while True:
            item = await self.queue.get()
            if item is None:
                return
            if item[0] == "context":
                self.last_final_text, self.last_final_language = item[1], item[2]
            else:
                try:
                    await self._refine(*item[1:])
                except Exception:  # noqa: BLE001  (a refinement must never stop the chain)
                    log.exception("refinement crashed")

    async def finish(self) -> None:
        """Finalizes a line the engine left open and waits for every queued refinement."""
        if self.open_id is not None and self.open_text:
            self.handle({"text": self.open_text, "start": self.open_start, "end": self.open_end, "final": True})
        if self.queue is not None:
            self.queue.put_nowait(None)
            await self.worker
            self.queue = self.worker = None

    # ------------------------------------------------------------ refinement

    async def _refine(self, pending: Segment, start: float, end: float, queued_at: float) -> None:
        final = replace(pending, stage="final")
        live_lang = pending.language
        try:
            if time.monotonic() - queued_at > self.refine_deadline or not self.whisper.available:
                self.counts["skipped"] += 1
                return
            audio = self.ring.slice(max(0.0, start - self.lead_pad), end + self.trail_pad)
            if audio is None:
                self.counts["skipped"] += 1
                return
            previous = self.last_final_text
            prompt = self.glossary_for(live_lang).whisper_prompt()
            with_previous = bool(self.use_previous_text and previous and self.last_final_language == live_lang)
            if with_previous:
                prompt += (". " if prompt else "") + previous[-200:]
            r = await self.whisper.transcribe(audio, prompt, "auto")
            lang, prob = r["language"], r["probability"]
            seconds = end - start
            if lang != live_lang:
                if (lang is None or seconds < self.other_language_min_seconds
                        or prob < self.other_language_min_probability):
                    # Not sure enough it is another language: decode as the engine's language.
                    r = await self.whisper.transcribe(audio, prompt, live_lang)
                    lang, prob = live_lang, r["probability"]
                elif with_previous:
                    # The previous line in the prompt is in the engine's language, and Whisper tends to follow it:
                    # a French line after an English one comes back translated into English, even when French is
                    # forced. Decode again in the detected language with only that language's terms.
                    r = await self.whisper.transcribe(audio, self.glossary_for(lang).whisper_prompt(), lang)
            same = lang == live_lang
            refined = T.trim_leading(r["text"], previous, pending.text) if same else r["text"]
            chosen, used = T.choose(pending.text, refined, same_language=same)
            final.text = chosen
            if used:
                final.engine, final.language, final.probability = "whisper", lang, prob
                self.counts["refined"] += 1
            else:
                self.counts["rejected"] += 1
            if self.on_language and lang in LANGUAGES:
                self.on_language(self.track, lang if used else live_lang, prob, seconds)
        except Exception as e:  # noqa: BLE001
            self.counts["failed"] += 1
            log.warning("refinement failed: %s", e)
        finally:
            self.counts["finals"] += 1
            self.last_final_text, self.last_final_language = final.text, final.language
            self.refine_delays.append(time.monotonic() - queued_at)
            self.emit(final)


class EchoFilter:
    """Withdraws "You" lines that are really the other side leaking from the speakers into the microphone.

    Without headphones the mic hears the call, so the same sentence is transcribed from both tracks. When a final
    "You" line overlaps a final "Them" line in time and most of its words are in it, the "You" copy is re-published
    with empty text. With headphones nothing matches and nothing is withdrawn.
    """
    time_tolerance = 2.5
    min_word_share = 0.6
    MIC, SYSTEM = "You", "Them"

    def __init__(self, forward):
        self.forward = forward
        self.recent_mic: list[Segment] = []
        self.recent_system: list[Segment] = []
        self.withdrawn: set[str] = set()

    def handle(self, seg: Segment) -> None:
        if seg.id in self.withdrawn:
            return
        if not seg.final or not seg.text:
            self.forward(seg)
            return
        out = []
        if seg.speaker == self.MIC:
            if any(self._is_echo(seg, s) for s in self.recent_system):
                self.withdrawn.add(seg.id)
                out.append(self._withdrawal(seg))
            else:
                self._remember(seg, self.recent_mic)
                out.append(seg)
        elif seg.speaker == self.SYSTEM:
            self._remember(seg, self.recent_system)
            out.append(seg)
            for echo in self.recent_mic:
                if self._is_echo(echo, seg):
                    self.withdrawn.add(echo.id)
                    out.append(self._withdrawal(echo))
            self.recent_mic = [m for m in self.recent_mic if m.id not in self.withdrawn]
        else:
            out.append(seg)
        for s in out:
            self.forward(s)

    @staticmethod
    def _withdrawal(seg: Segment) -> Segment:
        return replace(seg, text="", stage="final")

    @staticmethod
    def _remember(seg: Segment, lst: list[Segment]) -> None:
        lst.append(seg)
        horizon = seg.end - 60
        lst[:] = [s for s in lst if s.end >= horizon]

    def _is_echo(self, mic: Segment, system: Segment) -> bool:
        tol = self.time_tolerance
        if not (mic.start <= system.end + tol and system.start <= mic.end + tol):
            return False
        mw, sw = T.words(mic.text), T.words(system.text)
        if not mw:
            return False
        if len(mw) < 3:
            # Very short lines ("Great.") count only when identical and nearly simultaneous.
            return mw == sw and abs(mic.start - system.start) <= 1.5
        sset = set(sw)
        return sum(1 for w in mw if w in sset) / len(mw) >= self.min_word_share
