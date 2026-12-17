"""A small HTTP client on the standard library, run on worker threads so the channel stays responsive.

Redirects are never followed: a server that answers with one gets an error, so a token is never sent on to
another address. Only https addresses are allowed, except on this Mac (127.0.0.1, ::1, localhost) for the
sign-in receiver and the stand-in server used in tests.
"""
from __future__ import annotations

import asyncio
import json
import ssl
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field

MAX_BODY = 32 << 20
USER_AGENT = "PersonalCoach-iConnect/0.1"
LOOPBACK = {"127.0.0.1", "::1", "localhost"}


class NetError(Exception):
    """The server could not be reached, or answered with something that is not HTTP."""


@dataclass
class Response:
    status: int
    headers: dict = field(default_factory=dict)  # lower-case names
    body: bytes = b""

    def header(self, name: str) -> str:
        return self.headers.get(name.lower(), "")

    def json(self):
        try:
            return json.loads(self.body or b"null")
        except ValueError:
            raise NetError(f"answer is not JSON (HTTP {self.status})") from None


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_opener = urllib.request.build_opener(_NoRedirect, urllib.request.HTTPSHandler(context=ssl.create_default_context()))


def check_url(url: str) -> str:
    """Returns url if it may be called; https anywhere, http only on this Mac."""
    u = urllib.parse.urlsplit(url)
    if u.scheme == "https" and u.hostname:
        return url
    if u.scheme == "http" and u.hostname in LOOPBACK:
        return url
    raise NetError("only https addresses can be used")


def _read_sse(resp, want_id) -> bytes:
    """Reads a text/event-stream answer until the JSON-RPC message with id want_id arrives."""
    data: list[str] = []
    total = 0
    while True:
        raw = resp.readline(MAX_BODY)
        if not raw:
            break
        total += len(raw)
        if total > MAX_BODY:
            raise NetError("answer too large")
        line = raw.decode("utf-8", "replace").rstrip("\r\n")
        if line.startswith("data:"):
            data.append(line[6:] if line[5:6] == " " else line[5:])
            continue
        if line == "" and data:
            text = "\n".join(data)
            data = []
            try:
                msg = json.loads(text)
            except ValueError:
                continue
            if isinstance(msg, dict) and msg.get("id") == want_id and ("result" in msg or "error" in msg):
                return text.encode()
    if data:
        return "\n".join(data).encode()
    raise NetError("the server closed the event stream without an answer")


def _do(method: str, url: str, headers: dict, data: bytes | None, timeout: float, want_id) -> Response:
    check_url(url)
    h = {"User-Agent": USER_AGENT, **headers}
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        try:
            resp = _opener.open(req, timeout=timeout)
        except urllib.error.HTTPError as e:
            resp = e
        status = getattr(resp, "status", None) or resp.code
        hdrs = {k.lower(): v for k, v in resp.headers.items()}
        try:
            if want_id is not None and status == 200 and hdrs.get("content-type", "").startswith("text/event-stream"):
                body = _read_sse(resp, want_id)
                hdrs["content-type"] = "application/json"
            else:
                body = resp.read(MAX_BODY + 1)
                if len(body) > MAX_BODY:
                    raise NetError("answer too large")
        finally:
            resp.close()
        return Response(status, hdrs, body)
    except NetError:
        raise
    except urllib.error.URLError as e:
        raise NetError(f"cannot reach {urllib.parse.urlsplit(url).hostname}: {e.reason}") from None
    except (TimeoutError, OSError, ValueError) as e:
        raise NetError(f"cannot reach {urllib.parse.urlsplit(url).hostname}: {type(e).__name__}") from None


async def request(method: str, url: str, headers: dict | None = None, data: bytes | None = None,
                  timeout: float = 30.0, want_id=None) -> Response:
    """One HTTP request. want_id: for an MCP POST, the JSON-RPC id to wait for in an event-stream answer."""
    return await asyncio.to_thread(_do, method, url, headers or {}, data, timeout, want_id)


async def get_json(url: str, timeout: float = 20.0) -> tuple[int, object]:
    r = await request("GET", url, {"Accept": "application/json"}, timeout=timeout)
    if r.status != 200:
        return r.status, None
    try:
        return r.status, r.json()
    except NetError:
        return r.status, None


async def post_form(url: str, fields: dict, headers: dict | None = None, timeout: float = 30.0) -> Response:
    data = urllib.parse.urlencode({k: v for k, v in fields.items() if v is not None}).encode()
    h = {"Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json", **(headers or {})}
    return await request("POST", url, h, data, timeout)


async def post_json(url: str, body: dict, headers: dict | None = None, timeout: float = 30.0) -> Response:
    h = {"Content-Type": "application/json", "Accept": "application/json", **(headers or {})}
    return await request("POST", url, h, json.dumps(body).encode(), timeout)


def redact(url: str) -> str:
    """The address without its query, for logs and messages: the query may hold a key."""
    u = urllib.parse.urlsplit(url)
    return urllib.parse.urlunsplit((u.scheme, u.netloc, u.path, "", ""))
