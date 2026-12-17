"""A stand-in MCP server with its own OAuth sign-in server, on this Mac only, for tests and development.

    python -I run.py iconnect standin [--port 8765] [--mode oauth|query] [--key K] [--sse]

oauth mode: /mcp answers 401 with resource metadata until a bearer token from its sign-in server is sent.
    /auth/register (dynamic registration), /auth/authorize (approves at once and sends the browser back),
    /auth/token (PKCE checked; refresh tokens rotate), /auth/revoke.
query mode: /mcp needs ?key=<key> in the address.
Tools: search_messages, list_channels (reading), send_message (writing: iConnect must refuse to call it).
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import secrets
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class StandIn:
    def __init__(self, port: int = 0, mode: str = "oauth", key: str = "k3y", sse: bool = False,
                 token_lifetime: float = 3600, registration: bool = True, toolset=None):
        self.mode, self.key, self.sse = mode, key, sse
        self.toolset = toolset  # standin_tools.SlackTools() etc.; None: the three generic tools
        self.token_lifetime = token_lifetime
        self.registration = registration
        self.clients: dict[str, dict] = {}
        self.codes: dict[str, dict] = {}
        self.access: dict[str, float] = {}      # token -> expires at
        self.refresh: dict[str, str] = {}       # refresh token -> client id
        self.sessions: set[str] = set()
        self.log: list[tuple[str, str]] = []    # (method, path) of every request
        self.tool_calls: list[tuple[str, dict]] = []
        self.lock = threading.Lock()
        standin = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                standin._get(self)

            def do_POST(self):
                standin._post(self)

            def do_DELETE(self):
                standin.log.append(("DELETE", self.path))
                standin.sessions.discard(self.headers.get("Mcp-Session-Id", ""))
                self.send_response(200)
                self.end_headers()

        self.httpd = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    @property
    def base(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    @property
    def url(self) -> str:
        return f"{self.base}/mcp" + (f"?key={self.key}" if self.mode == "query" else "")

    def start(self) -> "StandIn":
        self.thread.start()
        return self

    def stop(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()

    # ------------------------------------------------------------ controls for tests

    def expire_access_tokens(self) -> None:
        with self.lock:
            for t in self.access:
                self.access[t] = 0

    def revoke_everything(self) -> None:
        with self.lock:
            self.access.clear()
            self.refresh.clear()

    # ------------------------------------------------------------ HTTP

    @staticmethod
    def _send(h, status: int, body=None, headers: dict | None = None, ctype="application/json") -> None:
        data = b"" if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
        h.send_response(status)
        for k, v in (headers or {}).items():
            h.send_header(k, v)
        if data:
            h.send_header("Content-Type", ctype)
        h.send_header("Content-Length", str(len(data)))
        h.end_headers()
        h.wfile.write(data)

    def _body(self, h) -> bytes:
        return h.rfile.read(int(h.headers.get("Content-Length") or 0))

    def _get(self, h) -> None:
        u = urllib.parse.urlsplit(h.path)
        self.log.append(("GET", u.path))
        q = dict(urllib.parse.parse_qsl(u.query))
        if u.path in ("/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"):
            return self._send(h, 200, {"resource": f"{self.base}/mcp", "authorization_servers": [f"{self.base}/auth"],
                                       "scopes_supported": ["mcp.read"], "bearer_methods_supported": ["header"]})
        if u.path == "/.well-known/oauth-authorization-server/auth":
            meta = {"issuer": f"{self.base}/auth", "authorization_endpoint": f"{self.base}/auth/authorize",
                    "token_endpoint": f"{self.base}/auth/token", "revocation_endpoint": f"{self.base}/auth/revoke",
                    "response_types_supported": ["code"], "code_challenge_methods_supported": ["S256"],
                    "grant_types_supported": ["authorization_code", "refresh_token"],
                    "token_endpoint_auth_methods_supported": ["none"]}
            if self.registration:
                meta["registration_endpoint"] = f"{self.base}/auth/register"
            return self._send(h, 200, meta)
        if u.path == "/auth/authorize":
            c = self.clients.get(q.get("client_id", ""))
            if not c or q.get("redirect_uri") not in c["redirect_uris"]:
                return self._send(h, 400, {"error": "invalid_request"})
            if q.get("code_challenge_method") != "S256" or not q.get("code_challenge"):
                return self._send(h, 400, {"error": "invalid_request", "error_description": "PKCE needed"})
            code = secrets.token_urlsafe(16)
            self.codes[code] = {"client_id": q["client_id"], "challenge": q["code_challenge"],
                                "redirect_uri": q["redirect_uri"], "resource": q.get("resource"),
                                "scope": q.get("scope")}
            loc = q["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": q.get("state", "")})
            return self._send(h, 302, None, {"Location": loc})
        return self._send(h, 404, {"error": "not_found"})

    def _post(self, h) -> None:
        u = urllib.parse.urlsplit(h.path)
        self.log.append(("POST", u.path))
        raw = self._body(h)
        if u.path == "/auth/register":
            req = json.loads(raw)
            cid = "client-" + secrets.token_hex(4)
            self.clients[cid] = {"redirect_uris": req.get("redirect_uris") or []}
            return self._send(h, 201, {"client_id": cid, "token_endpoint_auth_method": "none",
                                       "redirect_uris": req.get("redirect_uris")})
        if u.path == "/auth/token":
            return self._token(h, dict(urllib.parse.parse_qsl(raw.decode())))
        if u.path == "/auth/revoke":
            f = dict(urllib.parse.parse_qsl(raw.decode()))
            with self.lock:
                self.access.pop(f.get("token", ""), None)
                self.refresh.pop(f.get("token", ""), None)
            return self._send(h, 200, {})
        if u.path == "/mcp":
            return self._mcp(h, u, raw)
        return self._send(h, 404, {"error": "not_found"})

    def _issue(self, client_id: str) -> dict:
        access, refresh = secrets.token_urlsafe(24), secrets.token_urlsafe(24)
        with self.lock:
            self.access[access] = time.time() + self.token_lifetime
            self.refresh[refresh] = client_id
        return {"access_token": access, "token_type": "Bearer", "expires_in": int(self.token_lifetime),
                "refresh_token": refresh}

    def _token(self, h, f: dict) -> None:
        if f.get("grant_type") == "authorization_code":
            c = self.codes.pop(f.get("code", ""), None)
            if not c or c["client_id"] != f.get("client_id") or c["redirect_uri"] != f.get("redirect_uri"):
                return self._send(h, 400, {"error": "invalid_grant"})
            want = base64.urlsafe_b64encode(hashlib.sha256(f.get("code_verifier", "").encode()).digest()).rstrip(b"=")
            if want.decode() != c["challenge"]:
                return self._send(h, 400, {"error": "invalid_grant", "error_description": "PKCE check failed"})
            return self._send(h, 200, self._issue(c["client_id"]))
        if f.get("grant_type") == "refresh_token":
            with self.lock:
                cid = self.refresh.pop(f.get("refresh_token", ""), None)  # rotates
            if not cid or cid != f.get("client_id"):
                return self._send(h, 400, {"error": "invalid_grant"})
            return self._send(h, 200, self._issue(cid))
        return self._send(h, 400, {"error": "unsupported_grant_type"})

    def _authorized(self, h, u) -> bool:
        if self.mode == "query":
            return dict(urllib.parse.parse_qsl(u.query)).get("key") == self.key
        auth = h.headers.get("Authorization", "")
        token = auth[7:] if auth.startswith("Bearer ") else ""
        with self.lock:
            return self.access.get(token, 0) > time.time()

    def _mcp(self, h, u, raw: bytes) -> None:
        if not self._authorized(h, u):
            hdr = {}
            if self.mode == "oauth":
                hdr["WWW-Authenticate"] = (f'Bearer resource_metadata="{self.base}/.well-known/'
                                           f'oauth-protected-resource/mcp", error="invalid_token"')
            return self._send(h, 401, {"error": "unauthorized"}, hdr)
        msg = json.loads(raw)
        method, rid = msg.get("method"), msg.get("id")
        if rid is None:  # a notification
            return self._send(h, 202)
        headers = {}
        if method == "initialize":
            sid = secrets.token_hex(8)
            self.sessions.add(sid)
            headers["Mcp-Session-Id"] = sid
            result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
                      "serverInfo": {"name": "stand-in", "version": "1"}}
        else:
            if h.headers.get("Mcp-Session-Id") not in self.sessions:
                return self._send(h, 404, {"error": "unknown session"})
            if method == "tools/list" and self.toolset is not None:
                result = {"tools": self.toolset.tools()}
            elif method == "tools/call" and self.toolset is not None:
                p = msg.get("params") or {}
                self.tool_calls.append((p.get("name"), p.get("arguments") or {}))
                result = self.toolset.call(p.get("name"), p.get("arguments") or {})
            elif method == "tools/list":
                page = (msg.get("params") or {}).get("cursor")
                if not page:
                    result = {"tools": [{"name": "search_messages", "description": "Search messages",
                                         "annotations": {"readOnlyHint": True}, "inputSchema": {"type": "object"}},
                                        {"name": "send_message", "description": "Post a message",
                                         "inputSchema": {"type": "object"}}], "nextCursor": "p2"}
                else:
                    result = {"tools": [{"name": "list_channels", "description": "Channels",
                                         "inputSchema": {"type": "object"}}]}
            elif method == "tools/call":
                p = msg.get("params") or {}
                self.tool_calls.append((p.get("name"), p.get("arguments") or {}))
                result = {"content": [{"type": "text", "text": f"{p.get('name')} ok: {json.dumps(p.get('arguments'))}"}],
                          "isError": False}
            else:
                return self._send(h, 200, {"jsonrpc": "2.0", "id": rid,
                                           "error": {"code": -32601, "message": "method not found"}})
        answer = {"jsonrpc": "2.0", "id": rid, "result": result}
        if self.sse:
            note = json.dumps({"jsonrpc": "2.0", "method": "notifications/message", "params": {"level": "info"}})
            body = f"event: message\ndata: {note}\n\nevent: message\ndata: {json.dumps(answer)}\n\n".encode()
            return self._send(h, 200, body, headers, ctype="text/event-stream")
        return self._send(h, 200, answer, headers)


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(prog="iconnect standin")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--mode", choices=("oauth", "query"), default="oauth")
    ap.add_argument("--key", default="k3y")
    ap.add_argument("--sse", action="store_true")
    ap.add_argument("--tools", choices=("generic", "slack", "gmail", "calendar", "knowledge"), default="generic")
    a = ap.parse_args(argv)
    from . import standin_tools as st
    toolset = {"slack": st.SlackTools, "gmail": st.GmailTools, "calendar": st.CalendarTools,
               "knowledge": st.KnowledgeTools}.get(a.tools)
    s = StandIn(a.port, a.mode, a.key, a.sse, toolset=toolset() if toolset else None).start()
    print(f"stand-in MCP server: {s.url}", flush=True)
    try:
        s.thread.join()
    except KeyboardInterrupt:
        s.stop()
