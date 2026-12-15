"""Call detection from iOSService's activity feed. Ported from CallDetector.swift.

A call starts when an app (not PersonalCoach) has used the microphone for `debounce` seconds and
has also played audio (or is a known call app). It ends once that app has stopped using the
microphone for `grace` seconds, riding out mutes and device switches. Dictation apps use the
microphone without playing audio, so they don't count. Apps can be ignored in settings.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Callable

from . import callapps


@dataclass
class Config:
    debounce: float = 5.0
    grace: float = 10.0
    ignored: set[str] = field(default_factory=set)


@dataclass
class Call:
    key: str
    app_name: str
    bundle_id: str | None
    pid: int
    title: str
    started_at: float


class CallDetector:
    def __init__(self, config: Config | None = None,
                 on_start: Callable[[Call], None] | None = None,
                 on_end: Callable[[Call, float], None] | None = None,
                 on_app_seen: Callable[[str, str | None], None] | None = None):
        self.config = config or Config()
        self.on_start, self.on_end, self.on_app_seen = on_start, on_end, on_app_seen
        self.active: Call | None = None
        self._last_input: float | None = None
        self._candidates: dict[str, dict] = {}
        self._seen: set[str] = set()
        self._apps: dict[str, dict] = {}

    @staticmethod
    def key(app: dict) -> str:
        return app.get("bundle_id") or f"pid:{app['pid']}"

    def _input_apps(self, apps: list[dict]) -> dict[str, dict]:
        out = {}
        for a in apps:
            bid = a.get("bundle_id") or ""
            if bid.startswith(callapps.OWN_PREFIX) or bid in self.config.ignored:
                continue
            if a.get("input"):
                out[self.key(a)] = a
        return out

    def current_app(self, apps: list[dict]) -> tuple[str, str] | None:
        """The app using the microphone now, for labelling a manual recording."""
        if self.active:
            return self.active.app_name, self.active.title
        inputs = sorted(self._input_apps(apps).values(), key=lambda a: a["pid"])
        return callapps.describe(inputs[0]) if inputs else None

    def tick(self, now: float, apps: list[dict]) -> None:
        cfg = self.config
        by_key = self._input_apps(apps)
        for k, a in by_key.items():
            if k not in self._seen:
                self._seen.add(k)
                if self.on_app_seen:
                    self.on_app_seen(callapps.describe(a)[0], a.get("bundle_id"))

        if self.active:
            call = self.active
            if call.key in by_key:
                self._last_input = now
            elif (self._last_input is not None and now - self._last_input >= cfg.grace) \
                    or (call.bundle_id or "") in cfg.ignored:
                duration = max(0.0, (self._last_input or now) - call.started_at)
                self.active, self._last_input, self._candidates = None, None, {}
                if self.on_end:
                    self.on_end(call, duration)
            return

        self._candidates = {k: c for k, c in self._candidates.items() if k in by_key}
        for k, a in by_key.items():
            c = self._candidates.get(k)
            if c:
                c["saw_output"] = c["saw_output"] or bool(a.get("output"))
                c["app"] = a
            else:
                self._candidates[k] = {"app": a, "since": now, "saw_output": bool(a.get("output"))}

        ready = [(k, c) for k, c in self._candidates.items()
                 if now - c["since"] >= cfg.debounce
                 and (c["saw_output"] or callapps.is_known_call_app(c["app"].get("bundle_id")))]
        if not ready:
            return
        k, c = min(ready, key=lambda kc: kc[1]["since"])
        name, title = callapps.describe(c["app"])
        self.active = Call(k, name, c["app"].get("bundle_id"), c["app"]["pid"], title, c["since"])
        self._last_input = now
        if self.on_start:
            self.on_start(self.active)
