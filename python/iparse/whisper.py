"""The Whisper helper: a local whisper-server (whisper.cpp) on 127.0.0.1, owned by iParse.

It runs on the GPU in its own process, so it is not routed through iOSService. Model: large-v3-turbo q5_0
(the old app's choice: full-model accuracy at a third of the memory). Requests are serialized; live
refinements go before after-call work.
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
import socket
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from array import array
from pathlib import Path

from .langid import LANGUAGES, WHISPER_NAMES

log = logging.getLogger("pc.whisper")
MODEL_NAME = "ggml-large-v3-turbo-q5_0.bin"
ROOT = Path(__file__).resolve().parents[2]


def binary_candidates() -> list[Path]:
    out = []
    if os.environ.get("PC_WHISPER_SERVER"):
        out.append(Path(os.environ["PC_WHISPER_SERVER"]))
    # Inside the bundle: Contents/Resources/python/bin/python3 -> Contents/Helpers/whisper-server
    exe = Path(sys.executable).resolve()
    for parent in exe.parents:
        if parent.name == "Contents":
            out.append(parent / "Helpers" / "whisper-server")
            break
    out += [ROOT / "build/next/PersonalCoach.app/Contents/Helpers/whisper-server",
            ROOT / "build/PersonalCoach.app/Contents/Helpers/whisper-server"]
    return out


def find_binary() -> Path | None:
    return next((p for p in binary_candidates() if p.is_file() and os.access(p, os.X_OK)), None)


def model_path(base: Path) -> Path:
    if os.environ.get("PERSONALCOACH_WHISPER_MODEL"):
        return Path(os.environ["PERSONALCOACH_WHISPER_MODEL"])
    own = base / "models" / MODEL_NAME
    if own.exists():
        return own
    # A test home shares the real model rather than holding a 574 MB copy.
    real = Path.home() / "Library/Application Support/PersonalCoach/models" / MODEL_NAME
    return real if real.exists() else own


def wav_f32(samples: array, rate: int = 16_000) -> bytes:
    data = samples.tobytes()
    return (b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVEfmt "
            + struct.pack("<IHHIIHH", 16, 3, 1, rate, rate * 4, 4, 32) + b"data" + struct.pack("<I", len(data)) + data)


def pick_language(result: dict, allowed=LANGUAGES) -> tuple[str | None, float]:
    """Whisper's detected language, limited to the allowed set: its own pick if allowed, otherwise the most
    likely allowed language from its probabilities."""
    name = (result.get("detected_language") or result.get("language") or "").lower()
    code = WHISPER_NAMES.get(name, name if len(name) == 2 else None)
    prob = float(result.get("detected_language_probability") or 0.0)
    if code in allowed:
        return code, prob
    probs = result.get("language_probabilities") or {}
    if isinstance(probs, dict):
        best = max(((probs.get(c, 0.0), c) for c in allowed), default=(0.0, None))
        if best[0] > 0:
            return best[1], float(best[0])
    return None, 0.0


class WhisperServer:
    def __init__(self, base: Path, threads: int = 8):
        self.base = base
        self.threads = threads
        self.proc: subprocess.Popen | None = None
        self.url: str | None = None
        self.error: str | None = None
        self._lock = asyncio.Lock()
        self._live_waiting = 0
        self._idle = asyncio.Event()
        self._idle.set()
        self.decodes = 0
        self.decode_seconds = 0.0

    @property
    def pid_file(self) -> Path:
        return self.base / "run-state" / "whisper-server.pids"

    @property
    def available(self) -> bool:
        return self.url is not None and self.proc is not None and self.proc.poll() is None

    def installed(self) -> bool:
        return find_binary() is not None and model_path(self.base).exists()

    async def start(self, ready_timeout: float = 60.0) -> bool:
        if self.available:
            return True
        binary, model = find_binary(), model_path(self.base)
        if binary is None:
            self.error = "whisper-server not found"
            return False
        if not model.exists():
            self.error = f"Whisper model missing: {model}"
            return False
        self.reap_orphans()
        port = free_port()
        self.proc = subprocess.Popen([str(binary), "-m", str(model), "--host", "127.0.0.1", "--port", str(port),
                                      "-t", str(self.threads), "-l", "auto"],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
        self._record(self.proc.pid, add=True)
        url = f"http://127.0.0.1:{port}"
        deadline = time.monotonic() + ready_timeout
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                self.error = "whisper-server exited during startup"
                self._record(self.proc.pid, add=False)
                self.proc = None
                return False
            if await asyncio.to_thread(_answers, url):
                self.url, self.error = url, None
                log.info("whisper-server ready on port %d", port)
                return True
            await asyncio.sleep(0.3)
        self.error = "whisper-server did not become ready"
        self.stop()
        return False

    def stop(self) -> None:
        p, self.proc, self.url = self.proc, None, None
        if p is not None:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(5)
                except subprocess.TimeoutExpired:
                    p.kill()
            self._record(p.pid, add=False)

    # ------------------------------------------------------------ orphans

    def _read_pids(self) -> list[int]:
        try:
            return [int(x) for x in self.pid_file.read_text().split()]
        except (OSError, ValueError):
            return []

    def _record(self, pid: int, add: bool) -> None:
        pids = [p for p in self._read_pids() if p != pid] + ([pid] if add else [])
        self.pid_file.parent.mkdir(parents=True, exist_ok=True)
        self.pid_file.write_text("\n".join(map(str, pids)))

    def reap_orphans(self) -> None:
        """Stops servers a crashed iParse left behind (re-parented to launchd)."""
        keep = []
        for pid in self._read_pids():
            try:
                out = subprocess.run(["/bin/ps", "-o", "ppid=,comm=", "-p", str(pid)], capture_output=True,
                                     text=True, timeout=2).stdout.split()
            except (OSError, subprocess.SubprocessError):
                continue
            if len(out) < 2 or not out[1].endswith("whisper-server"):
                continue
            if out[0] == "1":
                try:
                    os.kill(pid, 15)
                    log.info("stopped orphaned whisper-server %d", pid)
                except OSError:
                    pass
            else:
                keep.append(pid)
        self.pid_file.parent.mkdir(parents=True, exist_ok=True)
        self.pid_file.write_text("\n".join(map(str, keep)))

    # ------------------------------------------------------------ decoding

    async def transcribe(self, samples: array, prompt: str = "", language: str = "auto",
                         live: bool = True, timeout: float = 30.0) -> dict:
        """{text, language, probability, segments, seconds}. Live requests jump ahead of background ones."""
        if not self.available:
            raise RuntimeError(self.error or "whisper-server is not running")
        if live:
            self._live_waiting += 1
            self._idle.clear()
        else:
            while self._live_waiting:
                await self._idle.wait()
        try:
            async with self._lock:
                t = time.monotonic()
                fields = {"temperature": "0.0", "response_format": "verbose_json", "language": language}
                if prompt:
                    fields["prompt"] = prompt
                raw = await asyncio.to_thread(_post, self.url + "/inference", wav_f32(samples), fields, timeout)
                dt = time.monotonic() - t
                self.decodes += 1
                self.decode_seconds += dt
        finally:
            if live:
                self._live_waiting -= 1
                if not self._live_waiting:
                    self._idle.set()
        lang, prob = pick_language(raw)
        if language != "auto":
            lang, prob = language, 1.0
        # Pieces are separated by newlines and carry their own leading space; a piece can end mid-word
        # ("ret" + "ry"), so the newlines are removed, not turned into spaces.
        text = " ".join((raw.get("text") or "").replace("\n", "").split())
        segs = [{"start": float(s.get("start", 0)), "end": float(s.get("end", 0)), "raw": s.get("text") or "",
                 "text": " ".join((s.get("text") or "").split())} for s in raw.get("segments") or []]
        return {"text": text, "language": lang, "probability": prob, "segments": segs, "seconds": dt}


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _answers(url: str) -> bool:
    try:
        urllib.request.urlopen(url + "/", timeout=1).read()
        return True
    except (urllib.error.URLError, OSError):
        return False


def _post(url: str, wav: bytes, fields: dict, timeout: float) -> dict:
    boundary = "pc-" + uuid.uuid4().hex
    body = bytearray()
    for k, v in fields.items():
        body += f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode()
    body += (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="a.wav"\r\n'
             f"Content-Type: audio/wav\r\n\r\n").encode() + wav + f"\r\n--{boundary}--\r\n".encode()
    req = urllib.request.Request(url, data=bytes(body),
                                 headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        data = r.read()
    try:
        return json.loads(data)
    except ValueError:
        raise RuntimeError(f"whisper-server answered: {data[:200]!r}")
