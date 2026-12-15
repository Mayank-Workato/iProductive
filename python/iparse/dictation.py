"""Dictation: hold ⌥Space, speak, release. The text is typed into the app in front and saved as a note.

iOSService reports the key (hotkey topic), records the microphone as the "dictation" track and runs Apple's
engine on it for live partials. On release, Whisper decodes the whole recording (it hears which of English,
French or German was spoken); Apple's text is the fallback.
"""
from __future__ import annotations

import asyncio
import logging
import time
import uuid

from pc_common.channel import ChannelError

from . import text as T
from .langid import detect_text, language_of_locale, locale_for
from .ring import AudioRing

log = logging.getLogger("pc.dictation")
TRACK = "dictation"


class Dictation:
    min_seconds = 0.3

    def __init__(self, svc):
        self.svc = svc
        self.state = "idle"
        self.ring = AudioRing(300)
        self.finals: list[str] = []
        self.partial = ""
        self.app = ""
        self.started_ms = 0
        self.locale = "en-US"
        self.last: dict | None = None
        self._lock = asyncio.Lock()

    def on_hotkey(self, ev: dict, payload: bytes = b"") -> None:
        if ev.get("name") != "dictation":
            return
        loop = asyncio.get_running_loop()
        loop.create_task(self.begin(ev) if ev.get("state") == "down" else self.end(ev))

    def on_speech(self, ev: dict, payload: bytes = b"") -> None:
        if self.state != "listening":
            return
        text = (ev.get("text") or "").strip()
        if ev.get("final"):
            if text:
                self.finals.append(text)
            self.partial = ""
        else:
            self.partial = text
        self.svc.publish("dictation", {"state": "partial", "text": " ".join(self.finals + [self.partial]).strip()})

    def on_audio(self, body: dict, payload: bytes) -> None:
        if self.state == "listening":
            self.ring.append(payload, body.get("index"))

    async def begin(self, ev: dict) -> None:
        async with self._lock:
            if self.state != "idle":
                return
            self.state = "listening"
            self.ring, self.finals, self.partial = AudioRing(300), [], ""
            self.app, self.started_ms = ev.get("app", ""), ev.get("wall_ms") or int(time.time() * 1000)
            s = self.svc.settings
            lang = s.get("dictation_language", "auto")
            self.locale = locale_for(s.get("start_language", "en") if lang == "auto" else lang, s.get("locales"))
            ios = self.svc.ios
            try:
                # The engine first, so it is listening when the first samples arrive.
                await ios.call("speech.start", {"track": TRACK, "locale": self.locale,
                                                "glossary": self.svc.glossary_for(language_of_locale(self.locale)).terms},
                               timeout=30)
            except ChannelError as e:
                log.info("dictation without Apple speech: %s", e.code)
            try:
                await ios.call("dictation.start", timeout=10)
            except ChannelError as e:
                self.state = "idle"
                self.svc.publish("dictation", {"state": "error", "message": f"{e.code}: {e.message[:120]}"})
                return
            self.svc.publish("dictation", {"state": "listening", "app": self.app})

    async def end(self, ev: dict | None = None) -> dict | None:
        async with self._lock:
            if self.state != "listening":
                return None
            self.state = "finishing"
            ios = self.svc.ios
            try:
                await ios.call("dictation.stop", timeout=10)
            except ChannelError:
                pass
            try:
                await ios.call("speech.stop", {"track": TRACK}, timeout=30)
            except ChannelError:
                pass
            self.state = "deciding"
            try:
                result = await self._finish()
            finally:
                self.state = "idle"
            return result

    async def _finish(self) -> dict | None:
        apple = " ".join(self.finals + ([self.partial] if self.partial else [])).strip()
        seconds = len(self.ring.buf) / self.ring.rate
        text, lang, engine = apple, language_of_locale(self.locale), "apple"
        w = self.svc.whisper
        audio = self.ring.slice(0, self.ring.total_seconds)
        if w is not None and w.available and audio is not None and seconds >= self.min_seconds:
            forced = self.svc.settings.get("dictation_language", "auto")
            prompt = self.svc.glossary_for(lang).whisper_prompt()
            try:
                r = await w.transcribe(audio, prompt, forced if forced != "auto" else "auto")
                same = r["language"] == lang
                chosen, used = T.choose(apple, r["text"], same_language=same) if apple else (r["text"], bool(r["text"]))
                if used and not T.is_non_speech(chosen):
                    text, lang, engine = chosen, r["language"] or lang, "whisper"
            except Exception as e:  # noqa: BLE001
                log.warning("dictation decode failed: %s", e)
        if engine == "apple" and apple:
            lang = detect_text(apple)[0] or lang
        if not text or T.is_non_speech(text):
            self.svc.publish("dictation", {"state": "done", "text": "", "seconds": round(seconds, 2)})
            return None
        typed = text + (" " if self.svc.settings.get("dictation_trailing_space", True) else "")
        app, app_name, error = self.app, "", None
        try:
            r = await self.svc.ios.call("type.text", {"text": typed}, timeout=30)
            app, app_name = r.get("app") or app, r.get("app_name", "")
        except ChannelError as e:
            error = f"{e.code}: {e.message[:120]}"
        note = {"id": str(uuid.uuid4()), "event_id": self.svc.current_event_id(), "kind": "dictation", "text": text,
                "language": lang, "target_app": app, "wall_ms": self.started_ms, "created_at": time.time()}
        try:
            await self.svc.store.call("store.put", {"table": "note", "rows": [note]}, timeout=30)
        except ChannelError as e:
            error = error or f"note not saved: {e.code}"
        self.last = {**note, "engine": engine, "seconds": round(seconds, 2), "app_name": app_name, "error": error}
        self.svc.publish("dictation", {"state": "done", "text": text, "language": lang, "app": app,
                                       "engine": engine, "error": error})
        return self.last
