"""Local channel v1: framed JSON headers plus binary payloads over Unix sockets.

The rules are in contracts/README.md; Sources/PCChannel implements the same in Swift.
"""
from __future__ import annotations

import asyncio
import collections
import inspect
import itertools
import json
import logging
import os
import struct
from typing import Any, Awaitable, Callable

from .clock import now_ms
from .paths import Paths

VERSION = 1
HEAD = struct.Struct(">II")
MAX_HEADER = 1 << 20
MAX_PAYLOAD = 64 << 20
LOSSY_LIMIT = 2 << 20

log = logging.getLogger("pc.channel")


class ChannelError(Exception):
    def __init__(self, code: str, message: str = ""):
        super().__init__(f"{code}: {message}" if message else code)
        self.code = code
        self.message = message


class ProtocolError(ChannelError):
    pass


def encode(header: dict, payload: bytes = b"") -> bytes:
    h = json.dumps(header, separators=(",", ":"), ensure_ascii=False, sort_keys=True).encode("utf-8")
    if len(h) > MAX_HEADER or len(payload) > MAX_PAYLOAD:
        raise ProtocolError("too_large", f"header {len(h)}, payload {len(payload)}")
    return HEAD.pack(len(h), len(payload)) + h + bytes(payload)


def decode(data: bytes) -> tuple[dict, bytes, int]:
    """Decodes one frame from the start of data. Returns header, payload and bytes used."""
    if len(data) < HEAD.size:
        raise ProtocolError("short")
    hl, pl = HEAD.unpack_from(data)
    end = HEAD.size + hl + pl
    if len(data) < end:
        raise ProtocolError("short")
    header = _check(json.loads(data[HEAD.size:HEAD.size + hl]))
    return header, bytes(data[HEAD.size + hl:end]), end


def _check(header: Any) -> dict:
    if not isinstance(header, dict) or header.get("v") != VERSION:
        raise ProtocolError("bad_version", repr(header)[:80])
    return header


async def read_frame(reader: asyncio.StreamReader) -> tuple[dict, bytes]:
    hl, pl = HEAD.unpack(await reader.readexactly(HEAD.size))
    if hl > MAX_HEADER or pl > MAX_PAYLOAD:
        raise ProtocolError("too_large", f"header {hl}, payload {pl}")
    header = _check(json.loads(await reader.readexactly(hl)))
    payload = await reader.readexactly(pl) if pl else b""
    return header, payload


def peer_uid(sock) -> int | None:
    """The peer's user id on a Unix socket (macOS LOCAL_PEERCRED, struct xucred)."""
    try:
        data = sock.getsockopt(0, 1, 76)
        return struct.unpack_from("=II", data)[1]
    except (OSError, struct.error):
        return None


class _Conn:
    """One socket with an ordered send queue. Lossy frames are dropped, oldest first, when the
    peer falls more than LOSSY_LIMIT bytes behind."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        self.reader, self.writer = reader, writer
        self.queue: collections.deque[tuple[bytes, bool]] = collections.deque()
        self.queued = 0
        self.dropped = 0
        self.closed = False
        self._wake = asyncio.Event()
        self._task = asyncio.get_running_loop().create_task(self._pump())

    def send(self, data: bytes, lossy: bool = False) -> None:
        if self.closed:
            return
        if lossy and self.queued + len(data) > LOSSY_LIMIT:
            kept: collections.deque[tuple[bytes, bool]] = collections.deque()
            for item in self.queue:
                if item[1] and self.queued + len(data) > LOSSY_LIMIT:
                    self.queued -= len(item[0])
                    self.dropped += 1
                else:
                    kept.append(item)
            self.queue = kept
            if self.queued + len(data) > LOSSY_LIMIT:
                self.dropped += 1
                return
        self.queue.append((data, lossy))
        self.queued += len(data)
        self._wake.set()

    async def _pump(self) -> None:
        try:
            while True:
                while self.queue:
                    data, _ = self.queue.popleft()
                    self.queued -= len(data)
                    self.writer.write(data)
                    await self.writer.drain()
                if self.closed:
                    break
                self._wake.clear()
                await self._wake.wait()
        except (ConnectionError, OSError):
            self.closed = True

    def close(self) -> None:
        self.closed = True
        self._wake.set()
        try:
            self.writer.close()
        except Exception:
            pass


Handler = Callable[[dict, bytes], Awaitable[Any]]


def _matches(flt: dict, body: dict) -> bool:
    return all(body.get(k) == v for k, v in flt.items())


class Server:
    def __init__(self, app: str, paths: Paths):
        self.app = app
        self.paths = paths
        self.handlers: dict[str, Handler] = {}
        self.subs: dict[str, dict[tuple[int, int], tuple[_Conn, int, dict]]] = {}
        self.conns: set[_Conn] = set()
        self._dropped_closed = 0
        self._server: asyncio.base_events.Server | None = None
        self.on_subscribe: dict[str, Callable[[dict], Any]] = {}

    def handle(self, method: str, fn: Handler) -> None:
        self.handlers[method] = fn

    def method(self, name: str):
        def deco(fn: Handler) -> Handler:
            self.handle(name, fn)
            return fn
        return deco

    @property
    def dropped(self) -> int:
        return self._dropped_closed + sum(c.dropped for c in self.conns)

    async def start(self) -> None:
        self.paths.ensure_run_dir()
        path = self.paths.socket(self.app)
        if path.exists():
            try:
                _, w = await asyncio.wait_for(asyncio.open_unix_connection(str(path)), 0.5)
                w.close()
                raise ChannelError("unavailable", f"{self.app} is already running")
            except (ConnectionError, FileNotFoundError, OSError, asyncio.TimeoutError):
                path.unlink(missing_ok=True)
        self._server = await asyncio.start_unix_server(self._accept, path=str(path))
        os.chmod(path, 0o600)

    async def close(self) -> None:
        if self._server:
            self._server.close()
            for c in list(self.conns):
                c.close()
            await self._server.wait_closed()
            self._server = None
        self.paths.socket(self.app).unlink(missing_ok=True)

    def subscriber_count(self, topic: str) -> int:
        return len(self.subs.get(topic, {}))

    def publish(self, topic: str, body: dict, payload: bytes = b"", lossy: bool = False) -> int:
        targets = list(self.subs.get(topic, {}).values())
        sent = 0
        for conn, sid, flt in targets:
            if flt and not _matches(flt, body):
                continue
            conn.send(encode({"v": VERSION, "kind": "evt", "id": sid, "topic": topic, "body": body, "ts": now_ms()}, payload), lossy)
            sent += 1
        return sent

    async def _accept(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        sock = writer.get_extra_info("socket")
        if peer_uid(sock) != os.getuid():
            log.warning("rejected a connection from another user")
            writer.close()
            return
        conn = _Conn(reader, writer)
        self.conns.add(conn)
        try:
            while True:
                header, payload = await read_frame(reader)
                kind = header.get("kind")
                if kind == "req":
                    asyncio.get_running_loop().create_task(self._request(conn, header, payload))
                elif kind == "sub":
                    topic = header.get("topic") or ""
                    sid = int(header.get("id", 0))
                    flt = header.get("body") or {}
                    self.subs.setdefault(topic, {})[(id(conn), sid)] = (conn, sid, flt)
                    conn.send(encode({"v": VERSION, "kind": "res", "id": sid, "body": {"topic": topic}, "ts": now_ms()}))
                    hook = self.on_subscribe.get(topic)
                    if hook:
                        r = hook(flt)
                        if inspect.isawaitable(r):
                            await r
                elif kind == "unsub":
                    sid = int(header.get("id", 0))
                    for topic_subs in self.subs.values():
                        topic_subs.pop((id(conn), sid), None)
        except (asyncio.IncompleteReadError, ConnectionError, OSError):
            pass
        except ProtocolError as e:
            log.warning("closing a connection: %s", e.code)
        finally:
            for topic_subs in self.subs.values():
                for key in [k for k in topic_subs if k[0] == id(conn)]:
                    del topic_subs[key]
            self._dropped_closed += conn.dropped
            self.conns.discard(conn)
            conn.close()

    async def _request(self, conn: _Conn, header: dict, payload: bytes) -> None:
        rid = header.get("id")
        method = header.get("method") or ""
        try:
            fn = self.handlers.get(method)
            if fn is None:
                raise ChannelError("unknown_method", method)
            result = await fn(header.get("body") or {}, payload)
            body, out = result if isinstance(result, tuple) else (result, b"")
            conn.send(encode({"v": VERSION, "kind": "res", "id": rid, "body": body or {}, "ts": now_ms()}, out or b""))
        except ChannelError as e:
            conn.send(encode({"v": VERSION, "kind": "err", "id": rid, "body": {"code": e.code, "message": e.message}, "ts": now_ms()}))
        except Exception as e:  # a bug in a handler must not take the server down
            log.exception("handler %s failed", method)
            conn.send(encode({"v": VERSION, "kind": "err", "id": rid, "body": {"code": "internal", "message": type(e).__name__}, "ts": now_ms()}))


Callback = Callable[[dict, bytes], Any]


class Client:
    """Connects to one app. Reconnects by itself and re-subscribes after a reconnect."""

    def __init__(self, app: str, paths: Paths | None = None, reconnect: bool = True):
        self.app = app
        self.paths = paths or Paths()
        self.reconnect = reconnect
        self._ids = itertools.count(1)
        self._pending: dict[int, asyncio.Future] = {}
        self._subs: dict[int, tuple[str, dict, Callback]] = {}
        self._conn: _Conn | None = None
        self._connected = asyncio.Event()
        self._task: asyncio.Task | None = None
        self._closing = False

    @property
    def connected(self) -> bool:
        return self._connected.is_set()

    async def connect(self, timeout: float | None = 5.0) -> "Client":
        if self._task is None or self._task.done():
            # A one-shot client whose last attempt failed tries again.
            self._closing = False
            self._task = asyncio.get_running_loop().create_task(self._run())
        try:
            await asyncio.wait_for(self._connected.wait(), timeout)
        except asyncio.TimeoutError:
            raise ChannelError("unavailable", f"{self.app} is not running")
        return self

    async def close(self) -> None:
        self._closing = True
        if self._conn:
            self._conn.close()
        if self._task:
            self._task.cancel()
            try:
                await self._task
            except (asyncio.CancelledError, Exception):
                pass
        self._task = None

    async def _run(self) -> None:
        delay = 0.05
        path = str(self.paths.socket(self.app))
        while not self._closing:
            try:
                reader, writer = await asyncio.open_unix_connection(path)
            except (FileNotFoundError, ConnectionError, OSError):
                if not self.reconnect:
                    return
                await asyncio.sleep(delay)
                delay = min(delay * 2, 1.0)
                continue
            delay = 0.05
            conn = _Conn(reader, writer)
            self._conn = conn
            for sid, (topic, body, _) in self._subs.items():
                conn.send(encode({"v": VERSION, "kind": "sub", "id": sid, "topic": topic, "body": body, "ts": now_ms()}))
            self._connected.set()
            try:
                while True:
                    header, payload = await read_frame(reader)
                    await self._dispatch(header, payload)
            except (asyncio.IncompleteReadError, ConnectionError, OSError, ProtocolError):
                pass
            finally:
                self._connected.clear()
                conn.close()
                self._conn = None
                for fut in self._pending.values():
                    if not fut.done():
                        fut.set_exception(ChannelError("unavailable", f"lost connection to {self.app}"))
                self._pending.clear()
            if not self.reconnect:
                return

    async def _dispatch(self, header: dict, payload: bytes) -> None:
        kind = header.get("kind")
        hid = header.get("id")
        if kind in ("res", "err"):
            fut = self._pending.pop(hid, None)
            if fut and not fut.done():
                if kind == "res":
                    fut.set_result((header.get("body") or {}, payload))
                else:
                    b = header.get("body") or {}
                    fut.set_exception(ChannelError(b.get("code", "internal"), b.get("message", "")))
        elif kind == "evt":
            sub = self._subs.get(hid)
            if sub:
                # A failing callback must not take the connection down with it.
                try:
                    r = sub[2](header.get("body") or {}, payload)
                    if inspect.isawaitable(r):
                        await r
                except Exception:  # noqa: BLE001
                    logging.getLogger("pc.channel").exception("subscriber for %s failed", sub[0])

    async def request(self, method: str, body: dict | None = None, payload: bytes = b"", timeout: float = 10.0) -> tuple[dict, bytes]:
        if not self._connected.is_set():
            await self.connect(timeout)
        rid = next(self._ids)
        fut = asyncio.get_running_loop().create_future()
        self._pending[rid] = fut
        assert self._conn is not None
        self._conn.send(encode({"v": VERSION, "kind": "req", "id": rid, "method": method, "body": body or {}, "ts": now_ms()}, payload))
        try:
            return await asyncio.wait_for(fut, timeout)
        except asyncio.TimeoutError:
            raise ChannelError("unavailable", f"{self.app} did not answer {method}")
        finally:
            self._pending.pop(rid, None)

    async def call(self, method: str, body: dict | None = None, payload: bytes = b"", timeout: float = 10.0) -> dict:
        return (await self.request(method, body, payload, timeout))[0]

    async def subscribe(self, topic: str, callback: Callback, body: dict | None = None, timeout: float = 5.0) -> int:
        sid = next(self._ids)
        self._subs[sid] = (topic, body or {}, callback)
        if not self._connected.is_set():
            await self.connect(timeout)
        fut = asyncio.get_running_loop().create_future()
        self._pending[sid] = fut
        assert self._conn is not None
        self._conn.send(encode({"v": VERSION, "kind": "sub", "id": sid, "topic": topic, "body": body or {}, "ts": now_ms()}))
        try:
            await asyncio.wait_for(fut, timeout)
        except asyncio.TimeoutError:
            raise ChannelError("unavailable", f"{self.app} did not confirm {topic}")
        finally:
            self._pending.pop(sid, None)
        return sid

    async def unsubscribe(self, sid: int) -> None:
        self._subs.pop(sid, None)
        if self._conn:
            self._conn.send(encode({"v": VERSION, "kind": "unsub", "id": sid, "ts": now_ms()}))
