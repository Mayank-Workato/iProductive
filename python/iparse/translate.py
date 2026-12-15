"""Translation through iOSService, and the pace at which text reaches the screen.

Pace (iParse decides it):
- Partials: at most one update per line every `partial_ms` (default 250 ms); the latest text always lands.
- Apple's final line is translated at once, before Whisper's revision, so a translation is on screen about as
  soon as the line is. Whisper's revision is translated again only if its text or language differs.
- A long line still being spoken (>= `provisional_words` words) gets a provisional translation at most every
  `provisional_every` seconds, so a monologue is not left untranslated until it ends.

Direction: lines not in your language (`primary`) are translated into it. With `mirror` on, your own lines
are also translated into the meeting's language (the most frequent other language in this call), so you can
see how you came across. Translations are published on the translation topic; final ones are stored.
"""
from __future__ import annotations

import asyncio
import logging
import time
import uuid
from collections import Counter

from pc_common.channel import ChannelError

from .langid import LANGUAGES

log = logging.getLogger("pc.translate")
NS = uuid.UUID("6f1c4f0e-3b8a-4c64-9a52-1d0c8f6b2e11")


class Translator:
    def __init__(self, ios, settings: dict, publish, notice):
        self.ios = ios
        self.settings = settings
        self.publish = publish
        self.notice = notice
        self.cache: dict[tuple[str, str, str], str] = {}
        self.unavailable: set[tuple[str, str]] = set()
        self.latencies: list[float] = []

    @property
    def primary(self) -> str:
        return self.settings.get("primary", "en")

    async def texts(self, texts: list[str], source: str, target: str) -> list[str] | None:
        if source == target:
            return texts
        if (source, target) in self.unavailable:
            return None
        todo = [t for t in texts if (t, source, target) not in self.cache]
        if todo:
            t0 = time.monotonic()
            try:
                r = await self.ios.call("translate", {"texts": todo, "source": source, "target": target}, timeout=20)
            except ChannelError as e:
                if e.code == "not_installed":
                    self._missing(source, target)
                else:
                    log.warning("translate %s→%s: %s %s", source, target, e.code, e.message[:120])
                return None
            self.latencies.append(time.monotonic() - t0)
            for src, out in zip(todo, r["texts"]):
                self.cache[(src, source, target)] = out
            if len(self.cache) > 5000:
                self.cache.clear()
        return [self.cache[(t, source, target)] for t in texts]


    def call_pairs(self) -> list[tuple[str, str]]:
        """The pairs a call can need: each other language into the primary, and back when mirroring."""
        p = self.primary
        pairs = [(lang, p) for lang in LANGUAGES if lang != p]
        if self.settings.get("mirror", True):
            pairs += [(p, lang) for lang in LANGUAGES if lang != p]
        return pairs

    async def warm(self, pairs: list[tuple[str, str]]) -> None:
        """Loads each pair's model before the first line needs it: a pair's first request takes about 1.2 s,
        later ones about 0.25 s. iOSService runs different pairs side by side. Skips this side's cache, since
        iOSService may have restarted since the last call."""
        async def one(source: str, target: str) -> None:
            try:
                await self.ios.call("translate", {"texts": ["OK"], "source": source, "target": target}, timeout=20)
            except ChannelError as e:
                if e.code == "not_installed":
                    self._missing(source, target)
            except Exception:  # noqa: BLE001  (a warm-up failing changes nothing)
                pass
        await asyncio.gather(*(one(s, t) for s, t in pairs if s != t and (s, t) not in self.unavailable))

    def _missing(self, source: str, target: str) -> None:
        if (source, target) in self.unavailable:
            return
        self.unavailable.add((source, target))
        self.notice("translation_missing", f"Translation {source}→{target} is not downloaded on this Mac "
                    "(System Settings > General > Language & Region > Translation Languages)")


class SegmentTranslations:
    """Per call: which lines to translate, into what, and when."""

    def __init__(self, translator: Translator, event_id: str, store_put, settings: dict):
        self.tr = translator
        self.event_id = event_id
        self.store_put = store_put
        self.settings = settings
        self.version: dict[str, int] = {}
        self.provisional_at: dict[str, float] = {}
        self.languages: Counter = Counter()
        self.tasks: set[asyncio.Task] = set()
        self.shown: dict[str, tuple[str, str]] = {}     # segment id -> (source text, target)
        self.delays: list[float] = []                   # Apple final -> translation published

    @property
    def meeting_language(self) -> str | None:
        others = [(n, lang) for lang, n in self.languages.items() if lang != self.tr.primary]
        if not others:
            return None
        n, lang = max(others)
        return lang if n >= 2 else None

    def target_for(self, seg) -> str | None:
        if seg.language != self.tr.primary:
            return self.tr.primary
        if self.settings.get("mirror", True) and seg.speaker == "You":
            return self.meeting_language
        return None

    def on_segment(self, seg) -> None:
        if not seg.text:
            self.version[seg.id] = self.version.get(seg.id, 0) + 1     # withdrawn: drop pending results
            return
        if seg.final:
            self.languages[seg.language] += 1
        target = self.target_for(seg)
        if target is None:
            return
        if seg.stage == "partial":
            if len(seg.text.split()) < self.settings.get("provisional_words", 12):
                return
            last = self.provisional_at.get(seg.id, 0.0)
            if time.monotonic() - last < self.settings.get("provisional_every", 2.0):
                return
            self.provisional_at[seg.id] = time.monotonic()
        v = self.version[seg.id] = self.version.get(seg.id, 0) + 1
        if seg.final and self.shown.get(seg.id) == (seg.text, target):
            # Whisper agreed with Apple: the translation already on screen stands; store it as final.
            self._spawn(self._run(seg, target, v, store_only=True))
            return
        self._spawn(self._run(seg, target, v))

    def _spawn(self, coro) -> None:
        t = asyncio.get_running_loop().create_task(coro)
        self.tasks.add(t)
        t.add_done_callback(self.tasks.discard)

    async def _run(self, seg, target: str, v: int, store_only: bool = False) -> None:
        t0 = time.monotonic()
        out = await self.tr.texts([seg.text], seg.language, target)
        if out is None or self.version.get(seg.id) != v:
            return
        text = out[0]
        if not store_only:
            self.shown[seg.id] = (seg.text, target)
            if seg.stage == "live_final" or (seg.final and seg.engine == "apple"):
                self.delays.append(time.monotonic() - t0)
        # Also when Whisper agreed with Apple (store_only): the same text, now marked final for the live window.
        self.tr.publish("translation", {"event_id": self.event_id, "segment_id": seg.id, "source": seg.language,
                                        "target": target, "text": text, "stage": seg.stage, "final": seg.final})
        if seg.final:
            await self.store_put("translation", [{
                "id": str(uuid.uuid5(NS, f"{seg.id}>{target}")), "segment_id": seg.id,
                "source_language": seg.language, "target_language": target, "text": text,
                "engine": "apple-translation", "created_at": time.time()}])

    async def drain(self, timeout: float = 30.0) -> None:
        if self.tasks:
            await asyncio.wait(list(self.tasks), timeout=timeout)
