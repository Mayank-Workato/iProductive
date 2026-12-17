"""MCP client over Streamable HTTP (JSON-RPC 2.0 by POST; answers as JSON or as an event stream).

The session does not know how it is signed in: `endpoint()` gives the address (with any key parameters) and
the headers (with any bearer token) for each request. A 401 or 403 is raised as AuthFailed with the server's
WWW-Authenticate header, so the caller can refresh a token or ask for a sign-in.
"""
from __future__ import annotations

import itertools
import json
from typing import Awaitable, Callable

from . import http

PROTOCOL_VERSION = "2025-06-18"
CLIENT_INFO = {"name": "PersonalCoach iConnect", "version": "0.1.0"}

Endpoint = Callable[[], Awaitable[tuple[str, dict]]]


class MCPError(Exception):
    """The server answered with a JSON-RPC error, or with something that is not MCP."""

    def __init__(self, message: str, code: int | None = None):
        super().__init__(message)
        self.code = code


class AuthFailed(Exception):
    def __init__(self, status: int, www_authenticate: str = ""):
        super().__init__(f"HTTP {status}")
        self.status = status
        self.www_authenticate = www_authenticate


class Session:
    def __init__(self, endpoint: Endpoint, timeout: float = 60.0):
        self.endpoint = endpoint
        self.timeout = timeout
        self.session_id: str | None = None
        self.protocol: str | None = None
        self.server_info: dict = {}
        self.capabilities: dict = {}
        self._ids = itertools.count(1)

    @property
    def ready(self) -> bool:
        return self.protocol is not None

    def _headers(self, extra: dict) -> dict:
        h = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream", **extra}
        if self.session_id:
            h["Mcp-Session-Id"] = self.session_id
        if self.protocol:
            h["MCP-Protocol-Version"] = self.protocol
        return h

    async def _post(self, message: dict, want_id=None) -> http.Response:
        url, extra = await self.endpoint()
        r = await http.request("POST", url, self._headers(extra), json.dumps(message).encode(),
                               timeout=self.timeout, want_id=want_id)
        if r.status in (401, 403):
            raise AuthFailed(r.status, r.header("www-authenticate"))
        return r

    async def initialize(self) -> dict:
        self.session_id = None
        self.protocol = None
        rid = next(self._ids)
        r = await self._post({"jsonrpc": "2.0", "id": rid, "method": "initialize",
                              "params": {"protocolVersion": PROTOCOL_VERSION, "capabilities": {},
                                         "clientInfo": CLIENT_INFO}}, want_id=rid)
        result = self._result(r, rid)
        self.session_id = r.header("mcp-session-id") or None
        self.protocol = str(result.get("protocolVersion") or PROTOCOL_VERSION)
        self.server_info = result.get("serverInfo") or {}
        self.capabilities = result.get("capabilities") or {}
        r = await self._post({"jsonrpc": "2.0", "method": "notifications/initialized"})
        if r.status >= 400:
            raise MCPError(f"server refused the initialized notice (HTTP {r.status})")
        return result

    async def request(self, method: str, params: dict | None = None) -> dict:
        if not self.ready:
            await self.initialize()
        for attempt in (0, 1):
            rid = next(self._ids)
            msg = {"jsonrpc": "2.0", "id": rid, "method": method}
            if params is not None:
                msg["params"] = params
            r = await self._post(msg, want_id=rid)
            if r.status == 404 and self.session_id and attempt == 0:
                # The server forgot the session: start a new one and ask again.
                await self.initialize()
                continue
            return self._result(r, rid)
        raise MCPError("session lost")

    def _result(self, r: http.Response, rid) -> dict:
        if r.status != 200:
            raise MCPError(f"HTTP {r.status}")
        try:
            msg = r.json()
        except http.NetError as e:
            raise MCPError(str(e)) from None
        if isinstance(msg, list):  # a batch: take ours
            msg = next((m for m in msg if isinstance(m, dict) and m.get("id") == rid), None)
        if not isinstance(msg, dict) or msg.get("id") != rid:
            raise MCPError("answer does not match the request")
        if "error" in msg:
            err = msg["error"] or {}
            raise MCPError(str(err.get("message") or "error"), err.get("code"))
        result = msg.get("result")
        if not isinstance(result, dict):
            raise MCPError("answer has no result")
        return result

    async def list_tools(self) -> list[dict]:
        tools: list[dict] = []
        cursor = None
        for _ in range(50):
            res = await self.request("tools/list", {"cursor": cursor} if cursor else {})
            tools += [t for t in res.get("tools") or [] if isinstance(t, dict) and t.get("name")]
            cursor = res.get("nextCursor")
            if not cursor:
                break
        return tools

    async def call_tool(self, name: str, arguments: dict) -> dict:
        return await self.request("tools/call", {"name": name, "arguments": arguments})

    async def close(self) -> None:
        """Ends the session on the server when it gave one (best effort)."""
        if not self.session_id:
            return
        try:
            url, extra = await self.endpoint()
            await http.request("DELETE", url, self._headers(extra), timeout=10)
        except Exception:  # noqa: BLE001
            pass
        self.session_id = None
        self.protocol = None
