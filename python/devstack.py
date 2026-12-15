"""Starts all seven processes for development, checks their health, and stops them.

    python -I python/devstack.py [--home DIR] [--keep]

Without --home it uses a temporary folder, so it never touches real data. --keep leaves them
running until Ctrl-C.
"""
from __future__ import annotations

import argparse
import asyncio
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path[:0] = [str(HERE), str(HERE / "vendor")]

from pc_common.channel import Client  # noqa: E402
from pc_common.paths import APPS, Paths  # noqa: E402

PY_APPS = [a for a in APPS if a != "iosservice"]


def commands(bundle: Path | None) -> dict[str, list[str]]:
    """How to start each app: from the source tree, or from a built bundle."""
    if bundle:
        c = bundle / "Contents"
        cmds = {"iosservice": [str(c / "Helpers/iOSService.app/Contents/MacOS/iOSService")]}
        for app in PY_APPS:
            cmds[app] = [str(c / "MacOS/pc-python"), app]
        return cmds
    env = os.environ.get("PC_IOSSERVICE")
    cmds = {"iosservice": [env or str(ROOT / ".build" / "debug" / "iOSService")]}
    for app in PY_APPS:
        cmds[app] = [sys.executable, "-I", str(HERE / "run.py"), app]
    return cmds


def start_all(home: str, bundle: Path | None = None) -> dict[str, subprocess.Popen]:
    return {app: subprocess.Popen(cmd + ["--home", home]) for app, cmd in commands(bundle).items()}


async def health(paths: Paths, timeout: float = 10.0) -> dict[str, dict]:
    out: dict[str, dict] = {}
    deadline = time.monotonic() + timeout
    for app in APPS:
        while True:
            try:
                c = await Client(app, paths, reconnect=False).connect(timeout=1)
                t = time.perf_counter()
                h = await c.call("health.ping", timeout=2)
                h["rtt_ms"] = (time.perf_counter() - t) * 1000
                await c.close()
                out[app] = h
                break
            except Exception as e:  # noqa: BLE001
                if time.monotonic() > deadline:
                    out[app] = {"status": "down", "error": str(e)}
                    break
                await asyncio.sleep(0.05)
    return out


def stop_all(procs: dict[str, subprocess.Popen]) -> None:
    for p in procs.values():
        if p.poll() is None:
            p.send_signal(signal.SIGTERM)
    for p in procs.values():
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--home")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--bundle", type=Path, help="start the apps from a built PersonalCoach.app")
    args = ap.parse_args()
    home = args.home or tempfile.mkdtemp(prefix="pcdev", dir="/tmp")
    paths = Paths(home)
    procs = start_all(home, args.bundle)
    try:
        result = asyncio.run(health(paths))
        width = max(len(a) for a in APPS)
        for app in APPS:
            h = result[app]
            rtt = f"{h['rtt_ms']:.2f} ms" if "rtt_ms" in h else "-"
            print(f"{app:<{width}}  {h['status']:<10} pid {h.get('pid', '-'):<7} {rtt}")
        up = all(h["status"] != "down" for h in result.values())
        if args.keep and up:
            print("running; Ctrl-C to stop")
            try:
                signal.pause()
            except KeyboardInterrupt:
                pass
        return 0 if up else 1
    finally:
        stop_all(procs)
        if not args.home:
            shutil.rmtree(home, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
