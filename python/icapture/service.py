"""iCapture: spots calls and records them through iOSService into iStore.

Methods
    call.status                   -> {active, call?, detector: {debounce, grace, ignored}}
    call.start {title?}           -> call info   (manual start; labelled with the app using the mic)
    call.stop                     -> call info
    settings.set {debounce?, grace?, ignored?}
    ax.dump {pid?}                -> {pid, app, nodes}   (for writing caption adapters)
Topics
    call {state: started|ended, event_id, app, title, started_ms, ...}
    screenshot {event_id, media_id, duplicate_of, text, wall_ms}
    caption {id, event_id, speaker_name, text, wall_ms, ...}
    chat {id, event_id, sender_name, body, sent_at, is_from_me}   meeting chat, each message once

Command line: pc-python icapture ax-dump [--pid N] [--out file.json]
"""
from __future__ import annotations

import argparse
import asyncio
import json
import sys
import time

from pc_common.channel import ChannelError, Client
from pc_common.paths import Paths
from pc_common.service import Service, main as _main

from .detector import Call, CallDetector, Config
from .session import CallSession


class ICaptureService(Service):
    app = "icapture"

    def __init__(self, paths=None, session_options: dict | None = None):
        super().__init__(paths)
        self.ios = Client("iosservice", self.paths)
        self.store = Client("istore", self.paths)
        self.settings_path = self.paths.base / "settings" / "icapture.json"
        self.detector = CallDetector(self._load_config(), on_start=self._on_call_start, on_end=self._on_call_end)
        self.session: CallSession | None = None
        self.session_options = session_options or {}
        self.last_apps: list[dict] = []
        self._lock = asyncio.Lock()
        for name, fn in {"call.status": self.m_status, "call.start": self.m_start, "call.stop": self.m_stop,
                         "settings.set": self.m_settings, "ax.dump": self.m_ax_dump}.items():
            self.server.handle(name, fn)

    def _load_config(self) -> Config:
        try:
            d = json.loads(self.settings_path.read_text())
            return Config(d.get("debounce", 5.0), d.get("grace", 10.0), set(d.get("ignored", [])))
        except (OSError, ValueError):
            return Config()

    def _save_config(self) -> None:
        c = self.detector.config
        self.paths.ensure(self.settings_path.parent)
        self.settings_path.write_text(json.dumps({"debounce": c.debounce, "grace": c.grace,
                                                  "ignored": sorted(c.ignored)}))

    def status(self):
        return "ok", {"in_call": self.session is not None}

    async def on_start(self) -> None:
        self._activity_task = asyncio.create_task(self._watch_activity())

    async def _watch_activity(self) -> None:
        while True:
            try:
                await self.ios.subscribe("activity", self._on_activity)
                return
            except ChannelError:
                await asyncio.sleep(2)

    def _on_activity(self, body: dict, payload: bytes) -> None:
        self.last_apps = body.get("apps", [])
        if self.session is not None and self.session.manual:
            return
        self.detector.tick(time.time(), self.last_apps)

    def _on_call_start(self, call: Call) -> None:
        asyncio.get_running_loop().create_task(self._begin(call, manual=False))

    def _on_call_end(self, call: Call, duration: float) -> None:
        asyncio.get_running_loop().create_task(self._end(duration))

    async def _begin(self, call: Call, manual: bool) -> dict:
        async with self._lock:
            if self.session is not None:
                return self.session.info()
            self.session = CallSession(call, self.ios, self.store, self.server.publish, manual=manual,
                                       **self.session_options)
            self.log.info("call started: %s", call.app_name)
            await self.session.start()
            return self.session.info()

    async def _end(self, duration: float | None = None) -> dict | None:
        async with self._lock:
            s, self.session = self.session, None
            if s is None:
                return None
            info = await s.stop(duration)
            self.log.info("call ended after %.0f s", info["duration"])
            return info

    async def on_stop(self) -> None:
        await self._end()
        await self.ios.close()
        await self.store.close()

    # ------------------------------------------------------------ methods

    async def m_status(self, body, payload):
        c = self.detector.config
        return {"active": self.session is not None, "call": self.session.info() if self.session else None,
                "detector": {"debounce": c.debounce, "grace": c.grace, "ignored": sorted(c.ignored)}}

    async def m_start(self, body, payload):
        found = self.detector.current_app(self.last_apps)
        name, title = found if found else ("Manual", "Recording")
        app = next((a for a in self.last_apps if a.get("input")), {})
        call = Call("manual", name, app.get("bundle_id"), app.get("pid", 0), body.get("title") or title, time.time())
        return await self._begin(call, manual=True)

    async def m_stop(self, body, payload):
        if self.detector.active is not None:
            self.detector.active = None
        return await self._end() or {}

    async def m_settings(self, body, payload):
        c = self.detector.config
        if "debounce" in body:
            c.debounce = float(body["debounce"])
        if "grace" in body:
            c.grace = float(body["grace"])
        if "ignored" in body:
            c.ignored = set(body["ignored"])
        self._save_config()
        return await self.m_status({}, b"")

    async def m_ax_dump(self, body, payload):
        pid = body.get("pid")
        app = None
        if pid is None:
            apps = (await self.ios.call("activity.now"))["apps"]
            app = next((a for a in apps if a.get("input")), None)
            if app is None:
                raise ChannelError("not_found", "no app is using the microphone; pass pid")
            pid = app["pid"]
        nodes = (await self.ios.call("ax.texts", {"pid": pid, "max_nodes": 20000}, timeout=30))["nodes"]
        return {"pid": pid, "app": app, "nodes": nodes}


def ax_dump_cli(argv: list[str]) -> None:
    ap = argparse.ArgumentParser(prog="icapture ax-dump")
    ap.add_argument("--pid", type=int)
    ap.add_argument("--out")
    ap.add_argument("--home")
    a = ap.parse_args(argv)

    async def go():
        c = await Client("icapture", Paths(a.home) if a.home else Paths()).connect()
        r = await c.call("ax.dump", {"pid": a.pid} if a.pid else {}, timeout=60)
        await c.close()
        return r
    r = asyncio.run(go())
    text = json.dumps(r, indent=1, ensure_ascii=False)
    if a.out:
        with open(a.out, "w") as f:
            f.write(text)
        print(f"{len(r['nodes'])} nodes written to {a.out}")
    else:
        print(text)


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["ax-dump"]:
        return ax_dump_cli(argv[1:])
    _main(ICaptureService, argv)
