"""Base class for the Python apps: a channel server, health.ping and a clean shutdown."""
from __future__ import annotations

import argparse
import asyncio
import logging
import os
import signal

from . import log as pclog
from .channel import Server
from .clock import now_ms
from .paths import Paths


class Service:
    app = "base"
    version = "0.1.0"

    def __init__(self, paths: Paths | None = None):
        self.paths = paths or Paths()
        self.server = Server(self.app, self.paths)
        self.started_ms = now_ms()
        self.log = logging.getLogger("pc")
        self._stop = asyncio.Event()
        self.server.handle("health.ping", self._health)

    # Apps override these.
    def status(self) -> tuple[str, dict]:
        return "ok", {}

    async def on_start(self) -> None:
        pass

    async def on_stop(self) -> None:
        pass

    async def _health(self, body: dict, payload: bytes) -> dict:
        status, details = self.status()
        details = dict(details)
        details["dropped_events"] = self.server.dropped
        return {"app": self.app, "version": self.version, "pid": os.getpid(),
                "started_ms": self.started_ms, "status": status, "details": details}

    async def start(self) -> None:
        await self.server.start()
        await self.on_start()
        self.log.info("started, pid %d", os.getpid())

    async def stop(self) -> None:
        self._stop.set()

    async def run(self) -> None:
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, self._stop.set)
        await self.start()
        try:
            await self._stop.wait()
        finally:
            try:
                await self.on_stop()
            finally:
                await self.server.close()
                self.log.info("stopped")


def main(cls: type[Service], argv: list[str] | None = None) -> None:
    ap = argparse.ArgumentParser(prog=cls.app)
    ap.add_argument("--home", help="data folder (tests and development)")
    ap.add_argument("--stderr", action="store_true", help="also log to stderr")
    args = ap.parse_args(argv)
    paths = Paths(args.home) if args.home else Paths()
    pclog.setup(cls.app, paths, also_stderr=args.stderr)
    asyncio.run(cls(paths).run())
