"""iParse: live and after-call transcription in English, French and German, translation, screen text, dictation.

Methods
    parse.status                       -> {whisper, call, dictation, screen_text, after_call, missing_speech}
    settings.get                       -> settings
    settings.set {primary?, mirror?, start_language?, dictation_language?, partial_ms?, provisional_words?,
                  provisional_every?, switch_after?, after_call?, locales?}  -> settings
    transcribe.after {event_id, wait?} -> summary, or {queued: true}
    translate.text {texts, source?, target?} -> {texts, source, target}
    call.begin {event_id, started_ms} / call.end   (normally driven by iCapture's call topic)
Topics
    transcript {event_id, id, track, speaker, start, end, text, stage: partial|live_final|final, final,
                language, engine, wall_ms, withdrawn?}
    translation {event_id, segment_id, source, target, text, stage, final}
    screen_text {event_id, media_id, id, text, language, translation}
    dictation {state: listening|partial|done|error, text?, language?, app?, engine?, error?}
    transcript.done {event_id, tracks, segments, seconds}     (after-call pass finished)
    parse.language {event_id, track, language}                (Apple engine switched language)
    parse.notice {code, message}

Command line: pc-python iparse install-speech fr-FR   (downloads Apple's speech model for that locale)
              pc-python iparse bench --wav FILE --ref REFERENCE.json   (see bench.py)
"""
from __future__ import annotations

import asyncio
import json
import sys
import time
from collections import deque

from pc_common.channel import ChannelError, Client
from pc_common.service import Service, main as _main

from .aftercall import AfterCall
from .dictation import Dictation
from .langid import LANGUAGES, detect_text
from .pipeline import CallPipeline
from .screen import ScreenText
from .text import Glossary
from .translate import Translator
from .whisper import WhisperServer

DEFAULTS = {"primary": "en", "mirror": True, "start_language": "en", "dictation_language": "auto",
            "partial_ms": 250, "provisional_words": 12, "provisional_every": 2.0, "switch_after": 2,
            "after_call": True, "dictation_trailing_space": True, "warm_translation": True,
            "locales": {"en": "en-US", "fr": "fr-FR", "de": "de-DE"}}


class IParseService(Service):
    app = "iparse"

    def __init__(self, paths=None, whisper: WhisperServer | None | bool = True):
        super().__init__(paths)
        self.ios = Client("iosservice", self.paths)
        self.store = Client("istore", self.paths)
        self.capture = Client("icapture", self.paths)
        self.settings_path = self.paths.base / "settings" / "iparse.json"
        self.settings = self._load_settings()
        if whisper is True:
            whisper = WhisperServer(self.paths.base)
        self.whisper: WhisperServer | None = whisper or None
        self.translator = Translator(self.ios, self.settings, self.publish, self.notice)
        self.pipeline: CallPipeline | None = None
        self.dictation = Dictation(self)
        self.screen = ScreenText(self)
        self.after = AfterCall(self)
        self.after_jobs: deque = deque()
        self._after_wake = asyncio.Event()
        self.missing_speech: set[str] = set()
        self.notices: deque = deque(maxlen=20)
        self._glossary_cache: dict[str, tuple[float, Glossary]] = {}
        self._tasks: list[asyncio.Task] = []
        self._call_lock = asyncio.Lock()
        self.last_call: dict | None = None
        for name, fn in {"parse.status": self.m_status, "settings.get": self.m_settings_get,
                         "settings.set": self.m_settings_set, "transcribe.after": self.m_after,
                         "translate.text": self.m_translate, "call.begin": self.m_call_begin,
                         "call.end": self.m_call_end}.items():
            self.server.handle(name, fn)

    # ------------------------------------------------------------ helpers

    def publish(self, topic: str, body: dict, payload: bytes = b"", lossy: bool = False) -> None:
        self.server.publish(topic, body, payload, lossy)

    def notice(self, code: str, message: str) -> None:
        if any(n["code"] == code and n["message"] == message for n in self.notices):
            return
        n = {"code": code, "message": message, "wall_ms": int(time.time() * 1000)}
        self.notices.append(n)
        self.log.info("notice %s: %s", code, message)
        self.publish("parse.notice", n)

    def _load_settings(self) -> dict:
        s = json.loads(json.dumps(DEFAULTS))
        try:
            s.update(json.loads(self.settings_path.read_text()))
        except (OSError, ValueError):
            pass
        return s

    def glossary_for(self, lang: str) -> Glossary:
        hit = self._glossary_cache.get(lang)
        if hit and time.monotonic() - hit[0] < 30:
            return hit[1]
        base = self.paths.base
        g = Glossary.load(base / "glossary.txt", base / f"glossary-{lang}.txt")
        self._glossary_cache[lang] = (time.monotonic(), g)
        return g

    def current_event_id(self) -> str | None:
        return self.pipeline.event_id if self.pipeline else None

    def status(self):
        if self.whisper is not None and not self.whisper.available:
            return "degraded", {"whisper": self.whisper.error or "starting"}
        return "ok", {"in_call": self.pipeline is not None, "dictation": self.dictation.state}

    # ------------------------------------------------------------ lifecycle

    async def on_start(self) -> None:
        Glossary.ensure_file(self.paths.base / "glossary.txt")
        loop = asyncio.get_running_loop()
        if self.whisper is not None:
            self._tasks.append(loop.create_task(self._start_whisper()))
        self._tasks.append(loop.create_task(self._subscribe(self.ios, {"speech": self._on_speech,
                                                                       "audio": self._on_audio,
                                                                       "hotkey": self.dictation.on_hotkey})))
        self._tasks.append(loop.create_task(self._subscribe(self.capture, {"call": self._on_call,
                                                                           "screenshot": self._on_screenshot},
                                                            then=self._resume_call)))
        self._tasks.append(loop.create_task(self._subscribe(self.store, {"store.state": self._on_store_state},
                                                            then=self._find_untranscribed)))
        self._tasks.append(loop.create_task(self._after_loop()))

    async def _start_whisper(self) -> None:
        if await self.whisper.start():
            self._after_wake.set()
        else:
            self.notice("whisper_missing", f"Whisper is not available ({self.whisper.error}); "
                        "live text stays Apple's and there is no after-call transcript")

    async def _subscribe(self, client: Client, topics: dict, then=None) -> None:
        while True:
            try:
                for topic, cb in topics.items():
                    await client.subscribe(topic, cb)
                break
            except ChannelError:
                await asyncio.sleep(2)
        if then:
            try:
                await then()
            except ChannelError:
                pass

    async def on_stop(self) -> None:
        if self.pipeline is not None:
            await self._end_call()
        for t in self._tasks:
            t.cancel()
        if self.whisper is not None:
            self.whisper.stop()
        for c in (self.ios, self.store, self.capture):
            await c.close()

    # ------------------------------------------------------------ inputs

    def _on_speech(self, body: dict, payload: bytes) -> None:
        if body.get("track") == "dictation":
            self.dictation.on_speech(body)
        elif self.pipeline is not None:
            self.pipeline.on_speech(body)

    def _on_audio(self, body: dict, payload: bytes) -> None:
        if body.get("track") == "dictation":
            self.dictation.on_audio(body, payload)
        elif self.pipeline is not None:
            self.pipeline.on_audio(body, payload)

    def _on_call(self, body: dict, payload: bytes) -> None:
        loop = asyncio.get_running_loop()
        if body.get("state") == "started":
            loop.create_task(self._begin_call(body["event_id"], int(body.get("started_ms") or time.time() * 1000)))
        elif body.get("state") == "ended":
            loop.create_task(self._end_call(body.get("event_id")))

    def _on_screenshot(self, body: dict, payload: bytes) -> None:
        asyncio.get_running_loop().create_task(self.screen.on_screenshot(body))

    def _on_store_state(self, body: dict, payload: bytes) -> None:
        if body.get("state") == "unlocked":
            asyncio.get_running_loop().create_task(self._find_untranscribed())

    async def _resume_call(self) -> None:
        """iParse restarted during a call: pick it up where it is."""
        st = await self.capture.call("call.status")
        call = st.get("call") if st.get("active") else None
        if call and self.pipeline is None:
            await self._begin_call(call["event_id"], int(call.get("started_ms") or time.time() * 1000))

    async def _begin_call(self, event_id: str, started_ms: int) -> None:
        async with self._call_lock:
            if self.pipeline is not None:
                if self.pipeline.event_id == event_id:
                    return
                await self._stop_pipeline()
            self.pipeline = CallPipeline(self, event_id, started_ms)
            await self.pipeline.start()
            self.log.info("transcribing call %s", event_id)

    async def _end_call(self, event_id: str | None = None) -> None:
        async with self._call_lock:
            if self.pipeline is None or (event_id and self.pipeline.event_id != event_id):
                return
            await self._stop_pipeline()

    async def _stop_pipeline(self) -> None:
        p, self.pipeline = self.pipeline, None
        await p.stop()
        self.last_call = p.stats()
        offsets = {t: h.offset for t, h in p.hybrids.items()}
        await self._save_offsets(p.event_id, offsets)
        if self.settings.get("after_call", True):
            self.after_jobs.append((p.event_id, offsets))
        self._after_wake.set()

    async def _save_offsets(self, event_id: str, offsets: dict) -> None:
        """Keeps each track's start within the call on its media row, for a later after-call pass."""
        try:
            rows = (await self.store.call("store.query", {"table": "media", "where": {
                "event_id": event_id, "kind": ["audio_mic", "audio_system"]}}))["rows"]
            for m in rows:
                track = m["kind"].split("_", 1)[1]
                if track in offsets:
                    meta = json.loads(m.get("metadata_json") or "{}")
                    meta["offset"] = round(offsets[track], 3)
                    await self.store.call("store.put", {"table": "media", "rows": [
                        {"id": m["id"], "metadata_json": json.dumps(meta)}]})
        except ChannelError:
            pass    # locked: the after-call pass uses the offsets it was given

    # ------------------------------------------------------------ after-call queue

    async def _find_untranscribed(self) -> None:
        if not self.settings.get("after_call", True):
            return
        try:
            rows = (await self.store.call("store.query", {"table": "event", "where": {
                "processing_state": "recorded"}, "limit": 50}))["rows"]
        except ChannelError:
            return
        queued = {j[0] for j in self.after_jobs}
        for r in rows:
            if r["id"] not in queued:
                self.after_jobs.append((r["id"], None))
        self._after_wake.set()

    async def _after_loop(self) -> None:
        while True:
            await self._after_wake.wait()
            self._after_wake.clear()
            while self.after_jobs and self.pipeline is None and self.whisper and self.whisper.available:
                event_id, offsets = self.after_jobs[0]
                try:
                    s = await self.after.run(event_id, offsets)
                    self.log.info("after-call transcript for %s: %d lines in %.0f s", event_id, s["segments"],
                                  s["seconds"])
                except ChannelError as e:
                    if e.code == "locked":
                        break                       # resumes on unlock
                    self.log.warning("after-call %s: %s", event_id, e.code)
                except asyncio.CancelledError:
                    raise
                except Exception:  # noqa: BLE001
                    self.log.exception("after-call %s failed", event_id)
                self.after_jobs.popleft()

    # ------------------------------------------------------------ methods

    async def m_status(self, body, payload):
        w = self.whisper
        return {"whisper": None if w is None else {
                    "available": w.available, "error": w.error, "decodes": w.decodes,
                    "mean_decode": round(w.decode_seconds / w.decodes, 3) if w.decodes else None},
                "call": self.pipeline.stats() if self.pipeline else None, "last_call": self.last_call,
                "dictation": {"state": self.dictation.state, "last": self.dictation.last},
                "screen_text": {"count": self.screen.count},
                "after_call": {"queued": [j[0] for j in self.after_jobs], "last": self.after.last},
                "missing_speech": sorted(self.missing_speech), "notices": list(self.notices),
                "settings": self.settings}

    async def m_settings_get(self, body, payload):
        return self.settings

    async def m_settings_set(self, body, payload):
        for k, v in body.items():
            if k not in DEFAULTS:
                raise ChannelError("bad_request", f"unknown setting {k}")
            if k in ("primary", "start_language") and v not in LANGUAGES:
                raise ChannelError("bad_request", f"{k} must be one of {', '.join(LANGUAGES)}")
            if k == "dictation_language" and v not in LANGUAGES + ("auto",):
                raise ChannelError("bad_request", "dictation_language must be auto, en, fr or de")
            self.settings[k] = v
        self.paths.ensure(self.settings_path.parent)
        self.settings_path.write_text(json.dumps(self.settings, indent=1))
        return self.settings

    async def m_after(self, body, payload):
        event_id = body["event_id"]
        if body.get("wait"):
            if self.whisper is None or not self.whisper.available:
                raise ChannelError("unavailable", "Whisper is not running")
            return await self.after.run(event_id, body.get("offsets"))
        self.after_jobs.append((event_id, body.get("offsets")))
        self._after_wake.set()
        return {"queued": True}

    async def m_translate(self, body, payload):
        texts = list(body["texts"])
        target = body.get("target") or self.settings.get("primary", "en")
        source = body.get("source") or detect_text(" ".join(texts))[0]
        if source is None:
            raise ChannelError("bad_request", "could not tell the language; pass source")
        out = await self.translator.texts(texts, source, target)
        if out is None:
            raise ChannelError("unavailable", f"translation {source}→{target} is not available")
        return {"texts": out, "source": source, "target": target}

    async def m_call_begin(self, body, payload):
        await self._begin_call(body["event_id"], int(body.get("started_ms") or time.time() * 1000))
        return {"event_id": body["event_id"]}

    async def m_call_end(self, body, payload):
        await self._end_call()
        return self.last_call or {}


def install_speech(locale: str) -> int:
    async def go():
        c = await Client("iosservice", reconnect=False).connect()
        print(await c.call("speech.install", {"locale": locale}, timeout=1800))
        await c.close()
    asyncio.run(go())
    return 0


def main(argv: list[str] | None = None) -> None:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == "install-speech":
        raise SystemExit(install_speech(argv[1]))
    if argv and argv[0] == "bench":
        from .bench import main as bench_main
        raise SystemExit(bench_main(argv[1:]))
    _main(IParseService, argv)
