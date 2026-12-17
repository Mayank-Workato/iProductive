"""The local AI model helpers: llama-server processes for the chat model and the embedding model.

Each runs on 127.0.0.1 on a free port, uses the GPU directly and is stopped with iBrain. Model files live in
~/Library/Application Support/PersonalCoach/models/<folder>/ (a test home shares them). `PC_BRAIN_CHAT_URL`
and `PC_BRAIN_EMBED_URL` point at an already running server instead (tests use the stand-in in standin.py).
Nothing here talks to anything but 127.0.0.1.
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from array import array
from pathlib import Path

log = logging.getLogger("pc.ibrain.llm")
ROOT = Path(__file__).resolve().parents[2]

# Chat models iBrain can use. Qwen3.5 thinks before answering unless told not to; JSON answers need it off.
CHAT_MODELS = {
    "qwen3.5-9b": {"name": "Qwen3.5 9B", "file": "qwen3.5-9b/Qwen3.5-9B-Q4_K_M.gguf", "bytes": 5680522464,
                   "ctx": 16384},
    "gemma-4-12b": {"name": "Gemma 4 12B", "file": "gemma-4-12b/gemma-4-12b-it-Q4_K_M.gguf", "bytes": 7121861440,
                    "ctx": 16384},
}
# EmbeddingGemma is trained with these prefixes for queries and documents.
EMBED_MODELS = {
    "embeddinggemma-2": {"name": "EmbeddingGemma 2", "file": "embeddinggemma-2/embeddinggemma-2-Q8_0.gguf",
                         "bytes": 309855456, "dim": 768,
                         "query": "task: search result | query: ", "doc": "title: {title} | text: "},
}
_NO_PROXY = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class ModelError(Exception):
    pass


def models_dir(base: Path) -> Path:
    return base / "models"


def model_file(base: Path, rel: str) -> Path:
    own = models_dir(base) / rel
    if own.exists():
        return own
    real = Path.home() / "Library/Application Support/PersonalCoach/models" / rel
    return real if real.exists() else own


def binary_candidates() -> list[Path]:
    out = []
    if os.environ.get("PC_LLAMA_SERVER"):
        out.append(Path(os.environ["PC_LLAMA_SERVER"]))
    exe = Path(sys.executable).resolve()
    for parent in exe.parents:
        if parent.name == "Contents":
            out.append(parent / "Helpers" / "llama" / "llama-server")
            break
    out += [ROOT / "build/next/PersonalCoach.app/Contents/Helpers/llama/llama-server",
            ROOT / ".vendor/llama.cpp/runtime/llama-server"]
    return out


def find_binary() -> Path | None:
    return next((p for p in binary_candidates() if p.is_file() and os.access(p, os.X_OK)), None)


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _get(url: str, timeout: float = 2.0) -> tuple[int, bytes]:
    try:
        with _NO_PROXY.open(url, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except (urllib.error.URLError, OSError):
        return 0, b""


def _post(url: str, body: dict, timeout: float) -> dict:
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    try:
        with _NO_PROXY.open(req, timeout=timeout) as r:
            return json.loads(r.read())
    except urllib.error.HTTPError as e:
        raise ModelError(f"model server answered {e.code}: {e.read()[:300]!r}") from None
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise ModelError(f"model server: {e}") from None


def rss_mb(pid: int) -> float | None:
    try:
        out = subprocess.run(["/bin/ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True, timeout=2)
        return round(int(out.stdout.strip()) / 1024, 1)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


class LlamaServer:
    """One llama-server process. kind is "chat" or "embed"; key names the model in CHAT_MODELS/EMBED_MODELS."""

    def __init__(self, base: Path, kind: str, key: str, logs: Path | None = None):
        self.base, self.kind, self.key, self.logs = base, kind, key, logs
        self.spec = (CHAT_MODELS if kind == "chat" else EMBED_MODELS)[key]
        self.fixed_url = os.environ.get("PC_BRAIN_CHAT_URL" if kind == "chat" else "PC_BRAIN_EMBED_URL")
        self.proc: subprocess.Popen | None = None
        self.url: str | None = self.fixed_url
        self.error: str | None = None
        self.last_used = time.monotonic()
        self.started_s: float | None = None
        self.load_seconds: float | None = None
        self.calls = 0
        self.seconds = 0.0
        self._start_lock = asyncio.Lock()
        self.busy = asyncio.Lock()  # one chat at a time; the GPU is shared with Whisper

    @property
    def path(self) -> Path:
        return model_file(self.base, self.spec["file"])

    @property
    def pid_file(self) -> Path:
        return self.base / "run-state" / f"llama-{self.kind}.pids"

    def installed(self) -> bool:
        return bool(self.fixed_url) or (find_binary() is not None and self.path.exists())

    @property
    def running(self) -> bool:
        if self.fixed_url:
            return True
        return self.url is not None and self.proc is not None and self.proc.poll() is None

    def summary(self) -> dict:
        d = {"key": self.key, "name": self.spec["name"], "installed": self.installed(), "running": self.running,
             "error": self.error, "calls": self.calls,
             "avg_s": round(self.seconds / self.calls, 2) if self.calls else None,
             "load_s": self.load_seconds}
        if self.proc is not None and self.proc.poll() is None:
            d["memory_mb"] = rss_mb(self.proc.pid)
        return d

    def _args(self, port: int) -> list[str]:
        a = [str(find_binary()), "-m", str(self.path), "--host", "127.0.0.1", "--port", str(port),
             "--no-webui", "-ngl", "999", "-t", "4"]
        if self.kind == "chat":
            a += ["-c", str(self.spec["ctx"]), "-np", "1", "--jinja", "-fa", "on"]
        else:
            a += ["--embedding", "-c", "8192", "-np", "4", "-b", "2048", "-ub", "2048"]
        return a

    async def start(self, ready_timeout: float = 120.0) -> bool:
        async with self._start_lock:
            if self.running:
                return True
            if find_binary() is None:
                self.error = "llama-server not found"
                return False
            if not self.path.exists():
                self.error = f"model not downloaded: {self.spec['file']}"
                return False
            self.reap_orphans()
            port = free_port()
            t0 = time.monotonic()
            logf = open(self.logs / f"llama-{self.kind}.log", "ab") if self.logs and self.logs.is_dir() \
                else subprocess.DEVNULL
            try:
                self.proc = subprocess.Popen(self._args(port), stdout=logf, stderr=logf, stdin=subprocess.DEVNULL)
            finally:
                if logf is not subprocess.DEVNULL:
                    logf.close()
            self._record(self.proc.pid, add=True)
            url = f"http://127.0.0.1:{port}"
            while time.monotonic() - t0 < ready_timeout:
                if self.proc.poll() is not None:
                    self.error = f"llama-server ({self.kind}) exited while loading"
                    self._record(self.proc.pid, add=False)
                    self.proc = None
                    return False
                status, _ = await asyncio.to_thread(_get, url + "/health", 1.0)
                if status == 200:
                    self.url, self.error = url, None
                    self.load_seconds = round(time.monotonic() - t0, 1)
                    self.started_s = time.time()
                    self.last_used = time.monotonic()
                    log.info("llama-server %s (%s) ready on %d in %.1f s", self.kind, self.key, port, self.load_seconds)
                    return True
                await asyncio.sleep(0.25)
            self.error = f"llama-server ({self.kind}) did not load in {ready_timeout:.0f} s"
            self.stop()
            return False

    def stop(self) -> None:
        if self.fixed_url:
            return
        p, self.proc, self.url = self.proc, None, None
        if p is not None:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(5)
                except subprocess.TimeoutExpired:
                    p.kill()
            self._record(p.pid, add=False)
            log.info("llama-server %s stopped", self.kind)

    def idle_for(self) -> float:
        return time.monotonic() - self.last_used

    # ------------------------------------------------------------ calls

    async def chat(self, messages: list[dict], schema: dict | None = None, max_tokens: int = 700,
                   temperature: float = 0.2, timeout: float = 90.0) -> tuple[str, dict]:
        """The model's answer text and timing details. With a schema the answer is JSON that matches it."""
        if not await self.start():
            raise ModelError(self.error or "model not running")
        body = {"messages": messages, "max_tokens": max_tokens, "temperature": temperature, "top_p": 0.9,
                "stream": False, "cache_prompt": True, "chat_template_kwargs": {"enable_thinking": False}}
        if schema is not None:
            body["response_format"] = {"type": "json_schema", "json_schema": {"name": "answer", "schema": schema}}
        async with self.busy:
            t0 = time.monotonic()
            self.last_used = time.monotonic()
            d = await asyncio.to_thread(_post, self.url + "/v1/chat/completions", body, timeout)
            dt = time.monotonic() - t0
            self.calls += 1
            self.seconds += dt
            self.last_used = time.monotonic()
        try:
            text = d["choices"][0]["message"]["content"] or ""
        except (KeyError, IndexError, TypeError):
            raise ModelError(f"unexpected answer: {str(d)[:200]}") from None
        timings = d.get("timings") or {}
        usage = d.get("usage") or {}
        return text, {"seconds": round(dt, 2), "prompt_tokens": usage.get("prompt_tokens"),
                      "tokens": usage.get("completion_tokens"),
                      "tokens_per_s": round(timings["predicted_per_second"], 1) if timings.get("predicted_per_second") else None}

    async def chat_json(self, messages: list[dict], schema: dict, **kw) -> tuple[dict, dict]:
        text, info = await self.chat(messages, schema, **kw)
        try:
            return json.loads(_strip_fence(text)), info
        except ValueError:
            raise ModelError(f"answer is not JSON: {text[:200]!r}") from None

    async def embed(self, texts: list[str], timeout: float = 60.0) -> list[array]:
        if not texts:
            return []
        if not await self.start():
            raise ModelError(self.error or "embedding model not running")
        t0 = time.monotonic()
        self.last_used = t0
        d = await asyncio.to_thread(_post, self.url + "/v1/embeddings", {"input": texts}, timeout)
        self.calls += 1
        self.seconds += time.monotonic() - t0
        self.last_used = time.monotonic()
        rows = sorted(d.get("data") or [], key=lambda r: r.get("index", 0))
        if len(rows) != len(texts):
            raise ModelError(f"asked for {len(texts)} vectors, got {len(rows)}")
        return [array("f", r["embedding"]) for r in rows]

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
        """Stops servers a crashed iBrain left behind (re-parented to launchd)."""
        keep = []
        for pid in self._read_pids():
            try:
                out = subprocess.run(["/bin/ps", "-o", "ppid=,comm=", "-p", str(pid)], capture_output=True,
                                     text=True, timeout=2).stdout.split()
            except (OSError, subprocess.SubprocessError):
                continue
            if len(out) < 2 or not out[1].endswith("llama-server"):
                continue
            if out[0] == "1":
                try:
                    os.kill(pid, 15)
                    log.info("stopped orphaned llama-server %d", pid)
                except OSError:
                    pass
            else:
                keep.append(pid)
        self.pid_file.parent.mkdir(parents=True, exist_ok=True)
        self.pid_file.write_text("\n".join(map(str, keep)))


def _strip_fence(text: str) -> str:
    t = text.strip()
    if t.startswith("```"):
        t = t.split("\n", 1)[1] if "\n" in t else t
        t = t.rsplit("```", 1)[0]
    return t.strip()
