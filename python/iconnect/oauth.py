"""OAuth 2 sign-in for MCP servers, as the MCP authorization spec describes it.

1. The server answers 401 with `WWW-Authenticate: Bearer resource_metadata="…"`. That document names the
   sign-in (authorization) server; its own metadata gives the authorize, token and registration addresses.
2. iConnect needs a client id. One set in the server's settings is used as is; otherwise iConnect registers
   itself once with the sign-in server (dynamic client registration) and keeps what it got.
3. The browser opens the authorize address with a PKCE challenge. The sign-in server sends the browser back
   to http://127.0.0.1:<port>/callback, where the Receiver below takes the code.
4. The code is exchanged for an access token and a refresh token; the refresh token gets new access tokens
   without another sign-in until the sign-in server stops accepting it.
"""
from __future__ import annotations

import asyncio
import base64
import hashlib
import html
import re
import secrets
import time
import urllib.parse

from . import http

CLIENT_NAME = "PersonalCoach"


class OAuthError(Exception):
    """Sign-in failed. `permanent` means the saved tokens are no good and a new sign-in is needed."""

    def __init__(self, message: str, code: str = "", permanent: bool = False):
        super().__init__(message)
        self.code = code
        self.permanent = permanent


# ------------------------------------------------------------------ discovery

_PARAM = re.compile(r'([A-Za-z0-9_\-]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^\s,]+))')


def parse_www_authenticate(value: str) -> dict:
    """{'scheme': 'bearer', 'resource_metadata': …, 'scope': …, 'error': …} from one header value."""
    value = (value or "").strip()
    if not value:
        return {}
    scheme, _, rest = value.partition(" ")
    out = {"scheme": scheme.lower()}
    for m in _PARAM.finditer(rest):
        out[m.group(1).lower()] = m.group(2).replace('\\"', '"') if m.group(2) is not None else m.group(3)
    return out


def canonical_resource(url: str) -> str:
    u = urllib.parse.urlsplit(url)
    return urllib.parse.urlunsplit((u.scheme.lower(), u.netloc.lower(), u.path or "/", "", ""))


def _well_known(base: str, name: str) -> list[str]:
    """Addresses to try for a metadata document of `base` (RFC 8414 and OpenID Connect forms)."""
    u = urllib.parse.urlsplit(base)
    origin = f"{u.scheme}://{u.netloc}"
    path = u.path.rstrip("/")
    out = []
    if path:
        out.append(f"{origin}/.well-known/{name}{path}")
    out.append(f"{origin}/.well-known/{name}")
    return out


async def discover(server_url: str, www_authenticate: str = "") -> dict:
    """What the sign-in needs: the resource, its sign-in server's metadata and the scopes to ask for."""
    params = parse_www_authenticate(www_authenticate)
    prm = None
    candidates = [params["resource_metadata"]] if params.get("resource_metadata") else []
    candidates += _well_known(server_url, "oauth-protected-resource")
    for url in candidates:
        try:
            http.check_url(url)
            status, doc = await http.get_json(url)
        except http.NetError:
            continue
        if status == 200 and isinstance(doc, dict) and doc.get("authorization_servers"):
            prm = doc
            break
    if prm is None:
        raise OAuthError("the server does not say where to sign in", "no_metadata")
    issuer = str(prm["authorization_servers"][0])
    http.check_url(issuer)
    meta = await authorization_server_metadata(issuer)
    scope = params.get("scope") or " ".join(prm.get("scopes_supported") or []) or None
    return {"resource": prm.get("resource") or canonical_resource(server_url), "issuer": issuer,
            "server": meta, "scope": scope}


async def authorization_server_metadata(issuer: str) -> dict:
    u = urllib.parse.urlsplit(issuer)
    origin, path = f"{u.scheme}://{u.netloc}", u.path.rstrip("/")
    tries = []
    if path:
        tries += [f"{origin}/.well-known/oauth-authorization-server{path}",
                  f"{origin}/.well-known/openid-configuration{path}",
                  f"{origin}{path}/.well-known/openid-configuration",
                  f"{origin}{path}/.well-known/oauth-authorization-server"]
    else:
        tries += [f"{origin}/.well-known/oauth-authorization-server", f"{origin}/.well-known/openid-configuration"]
    for url in tries:
        try:
            status, doc = await http.get_json(url)
        except http.NetError:
            continue
        if status != 200 or not isinstance(doc, dict):
            continue
        if doc.get("issuer") and doc["issuer"].rstrip("/") != issuer.rstrip("/"):
            continue  # RFC 8414: a document for another issuer is not ours
        if doc.get("authorization_endpoint") and doc.get("token_endpoint"):
            for k in ("authorization_endpoint", "token_endpoint", "registration_endpoint", "revocation_endpoint"):
                if doc.get(k):
                    http.check_url(doc[k])
            return {k: doc[k] for k in ("issuer", "authorization_endpoint", "token_endpoint", "registration_endpoint",
                                        "revocation_endpoint", "code_challenge_methods_supported",
                                        "token_endpoint_auth_methods_supported", "scopes_supported") if k in doc}
    raise OAuthError(f"no sign-in metadata at {issuer}", "no_metadata")


# ------------------------------------------------------------------ client

async def register(meta: dict, redirect_uri: str) -> dict:
    """Registers iConnect with the sign-in server (RFC 7591). Returns the client to keep."""
    url = meta.get("registration_endpoint")
    if not url:
        raise OAuthError("this sign-in server needs a client id: add one in Settings › Connections", "no_registration")
    methods = meta.get("token_endpoint_auth_methods_supported") or ["none"]
    method = "none" if "none" in methods else ("client_secret_post" if "client_secret_post" in methods
                                               else "client_secret_basic")
    body = {"client_name": CLIENT_NAME, "redirect_uris": [redirect_uri],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
            "token_endpoint_auth_method": method}
    try:
        r = await http.post_json(url, body)
    except http.NetError as e:
        raise OAuthError(str(e), "network") from None
    try:
        doc = r.json() if r.body else {}
    except http.NetError:
        doc = {}
    if r.status not in (200, 201) or not isinstance(doc, dict) or not doc.get("client_id"):
        msg = (doc.get("error_description") or doc.get("error")) if isinstance(doc, dict) else None
        raise OAuthError(f"registration refused: {msg or f'HTTP {r.status}'}", "registration_refused")
    return {"client_id": doc["client_id"], "client_secret": doc.get("client_secret"),
            "auth_method": doc.get("token_endpoint_auth_method") or method, "redirect_uri": redirect_uri,
            "registered": True, "registered_at": time.time()}


# ------------------------------------------------------------------ PKCE and the authorize address

def pkce() -> tuple[str, str]:
    verifier = secrets.token_urlsafe(64)[:96]
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    return verifier, challenge


def authorize_url(meta: dict, client: dict, redirect_uri: str, challenge: str, state: str,
                  scope: str | None, resource: str | None) -> str:
    methods = meta.get("code_challenge_methods_supported")
    if methods and "S256" not in methods:
        raise OAuthError("the sign-in server does not support PKCE with S256", "no_pkce")
    q = {"response_type": "code", "client_id": client["client_id"], "redirect_uri": redirect_uri,
         "code_challenge": challenge, "code_challenge_method": "S256", "state": state}
    if scope:
        q["scope"] = scope
    if resource:
        q["resource"] = resource
    base = meta["authorization_endpoint"]
    return base + ("&" if "?" in base else "?") + urllib.parse.urlencode(q)


# ------------------------------------------------------------------ tokens

def _client_auth(client: dict, fields: dict) -> dict:
    headers = {}
    secret = client.get("client_secret")
    if secret and client.get("auth_method") == "client_secret_basic":
        cred = f"{urllib.parse.quote(client['client_id'], safe='')}:{urllib.parse.quote(secret, safe='')}"
        headers["Authorization"] = "Basic " + base64.b64encode(cred.encode()).decode()
    else:
        fields["client_id"] = client["client_id"]
        if secret:
            fields["client_secret"] = secret
    return headers


async def _token_request(meta: dict, client: dict, fields: dict) -> dict:
    headers = _client_auth(client, fields)
    try:
        r = await http.post_form(meta["token_endpoint"], fields, headers)
    except http.NetError as e:
        raise OAuthError(str(e), "network") from None
    try:
        doc = r.json()
    except http.NetError:
        doc = None
    if r.status == 200 and isinstance(doc, dict) and doc.get("access_token"):
        out = {"access_token": doc["access_token"], "token_type": doc.get("token_type") or "Bearer",
               "obtained_at": time.time()}
        if doc.get("expires_in") is not None:
            try:
                out["expires_at"] = time.time() + float(doc["expires_in"])
            except (TypeError, ValueError):
                pass
        for k in ("refresh_token", "scope"):
            if doc.get(k):
                out[k] = doc[k]
        return out
    code = doc.get("error", "") if isinstance(doc, dict) else ""
    desc = doc.get("error_description", "") if isinstance(doc, dict) else ""
    # invalid_grant: the code or refresh token is no longer accepted; invalid_client: the client is gone.
    permanent = code in ("invalid_grant", "invalid_client", "unauthorized_client") or r.status == 401
    if r.status >= 500:
        permanent = False
    raise OAuthError(f"sign-in server said {code or f'HTTP {r.status}'}{': ' + desc if desc else ''}",
                     code or str(r.status), permanent)


async def exchange(meta: dict, client: dict, code: str, verifier: str, redirect_uri: str,
                   resource: str | None) -> dict:
    return await _token_request(meta, client, {"grant_type": "authorization_code", "code": code,
                                               "redirect_uri": redirect_uri, "code_verifier": verifier,
                                               "resource": resource})


async def refresh(meta: dict, client: dict, tokens: dict, resource: str | None) -> dict:
    if not tokens.get("refresh_token"):
        raise OAuthError("no refresh token: sign in again", "no_refresh_token", permanent=True)
    new = await _token_request(meta, client, {"grant_type": "refresh_token", "refresh_token": tokens["refresh_token"],
                                              "resource": resource})
    new.setdefault("refresh_token", tokens["refresh_token"])  # servers that do not rotate it
    return new


async def revoke(meta: dict, client: dict, tokens: dict) -> None:
    url = meta.get("revocation_endpoint")
    if not url:
        return
    for kind in ("refresh_token", "access_token"):
        if tokens.get(kind):
            fields = {"token": tokens[kind], "token_type_hint": kind}
            try:
                await http.post_form(url, fields, _client_auth(client, fields), timeout=10)
            except http.NetError:
                pass


# ------------------------------------------------------------------ the browser comes back here

_PAGE = """<!doctype html><meta charset="utf-8"><title>PersonalCoach</title>
<body style="font: 15px -apple-system, sans-serif; margin: 64px auto; max-width: 480px; color: #222">
<h2 style="font-weight: 600">{title}</h2><p>{text}</p></body>"""


class Receiver:
    """Listens on 127.0.0.1 for the sign-in server's redirect and hands each code to the sign-in waiting for its
    state. Runs only while a sign-in is waiting."""

    def __init__(self, host: str = "127.0.0.1", port: int = 47823):
        self.host, self.port = host, port
        self._server: asyncio.base_events.Server | None = None
        self._waiting: dict[str, tuple[asyncio.Future, str]] = {}

    @property
    def redirect_uri(self) -> str:
        return f"http://{self.host}:{self.port}/callback"

    async def start(self) -> None:
        if self._server:
            return
        try:
            self._server = await asyncio.start_server(self._handle, self.host, self.port)
        except OSError:
            raise OAuthError(f"port {self.port} on this Mac is in use, so the browser cannot come back to "
                             "PersonalCoach. Quit what uses it, or change the port in iConnect's settings.",
                             "port_busy") from None
        if self.port == 0:
            self.port = self._server.sockets[0].getsockname()[1]

    def expect(self, state: str, name: str) -> asyncio.Future:
        fut = asyncio.get_running_loop().create_future()
        self._waiting[state] = (fut, name)
        return fut

    def forget(self, state: str) -> None:
        item = self._waiting.pop(state, None)
        if item and not item[0].done():
            item[0].cancel()

    @property
    def busy(self) -> bool:
        return bool(self._waiting)

    async def close(self) -> None:
        for state in list(self._waiting):
            self.forget(state)
        if self._server:
            self._server.close()
            await self._server.wait_closed()
            self._server = None

    async def _handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            line = await asyncio.wait_for(reader.readline(), 10)
            while True:  # skip the headers
                h = await asyncio.wait_for(reader.readline(), 10)
                if h in (b"\r\n", b"\n", b""):
                    break
            parts = line.decode("latin-1").split()
            target = parts[1] if len(parts) >= 2 and parts[0] == "GET" else ""
            u = urllib.parse.urlsplit(target)
            if u.path != "/callback":
                await self._reply(writer, 404, "Not found", "")
                return
            q = dict(urllib.parse.parse_qsl(u.query))
            item = self._waiting.pop(q.get("state", ""), None)
            if not item:
                await self._reply(writer, 400, "This sign-in link has expired",
                                  "Start the sign-in again from PersonalCoach.")
                return
            fut, name = item
            if q.get("code"):
                if not fut.done():
                    fut.set_result(q["code"])
                await self._reply(writer, 200, f"Signed in to {name}", "You can close this tab and go back to PersonalCoach.")
            else:
                err = q.get("error_description") or q.get("error") or "no code"
                if not fut.done():
                    fut.set_exception(OAuthError(f"sign-in was not completed: {err}", q.get("error", "denied")))
                await self._reply(writer, 200, f"Sign-in to {name} did not finish", err)
        except (asyncio.TimeoutError, ConnectionError, OSError):
            pass
        finally:
            writer.close()

    @staticmethod
    async def _reply(writer: asyncio.StreamWriter, status: int, title: str, text: str) -> None:
        body = _PAGE.format(title=html.escape(title), text=html.escape(text)).encode()
        reason = {200: "OK", 400: "Bad Request", 404: "Not Found"}[status]
        writer.write(f"HTTP/1.1 {status} {reason}\r\nContent-Type: text/html; charset=utf-8\r\n"
                     f"Content-Length: {len(body)}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".encode()
                     + body)
        await writer.drain()
