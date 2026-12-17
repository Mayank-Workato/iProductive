"""One configured MCP server: how it signs in, whether it is usable now, and the tools it may call.

Status (what iShow shows; only needs_sign_in and needs_key ask the person for anything):
    checking       being checked
    ready          signed in and answering
    needs_sign_in  OAuth server with no usable tokens: none saved, or the refresh token was refused
    needs_key      key server with no key, or the key was refused
    signing_in     waiting for the browser
    signed_out     the person signed out; stays so until they sign in
    error          could not be reached or answered wrongly; tokens are kept and it is tried again
    locked         the store is locked, so the tokens cannot be read
    disabled       switched off

Auth kinds: "oauth" (bearer token from a sign-in), "query" (key parameters in the address), "none", and
"auto" (not known yet: the first check finds out).
"""
from __future__ import annotations

import asyncio
import json
import logging
import re
import secrets
import time
import urllib.parse

from . import http, mcp, oauth

log = logging.getLogger("pc.iconnect")

NEEDS_PERSON = ("needs_sign_in", "needs_key")
SIGN_IN_TIMEOUT_S = 600
REFRESH_EARLY_S = 300

# Tools any server may run: reading only. Others need the server's allow_tools setting.
READ_PREFIXES = ("get_", "list_", "search_", "read_", "find_", "batch_get_", "lookup_", "query_", "fetch_",
                 "describe_", "retrieve_")
WRITE_WORDS = re.compile(r"(^|_)(send|post|delete|trash|remove|update|create|upsert|archive|unarchive|schedule|"
                         r"invite|share|move|rename|upload|mark|star|unstar|respond|add|set|cancel|forward|reply|"
                         r"progress|transition|approve|reject|start|stop)(_|$)", re.I)


def allowed(tool: dict, config: dict) -> bool:
    name = str(tool.get("name") or "")
    if name in (config.get("deny_tools") or []):
        return False
    if name in (config.get("allow_tools") or []):
        return True
    if (tool.get("annotations") or {}).get("readOnlyHint") is False:
        return False
    return name.lower().startswith(READ_PREFIXES) and not WRITE_WORDS.search(name)


def split_key(url: str) -> tuple[str, dict]:
    """An address and its query parameters, which hold the key for key servers."""
    u = urllib.parse.urlsplit(url.strip())
    params = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
    return urllib.parse.urlunsplit((u.scheme, u.netloc, u.path or "/", "", "")), params


def with_query(url: str, params: dict) -> str:
    if not params:
        return url
    u = urllib.parse.urlsplit(url)
    q = urllib.parse.parse_qsl(u.query, keep_blank_values=True) + list(params.items())
    return urllib.parse.urlunsplit((u.scheme, u.netloc, u.path, urllib.parse.urlencode(q), ""))


class NeedsSignIn(Exception):
    pass


class Connection:
    def __init__(self, svc, row: dict, cred: dict | None):
        self.svc = svc
        self.id: str = row["id"]
        self.name: str = row["name"]
        cfg = row.get("config_json") or {}
        self.config: dict = json.loads(cfg) if isinstance(cfg, str) else dict(cfg)
        self.enabled = bool(row.get("enabled", 1))
        self.cred: dict = cred or {}
        self.status = "checking"
        self.message = ""
        self.tools: list[dict] = []
        self.checked_at: float | None = None
        self.failures = 0
        self.www_auth = ""
        self.session = mcp.Session(self.endpoint)
        self._refresh_lock = asyncio.Lock()
        self._check_lock = asyncio.Lock()
        self._sign_in: tuple[str, asyncio.Task] | None = None
        cur = row.get("cursor")
        try:
            self.sync_state: dict = json.loads(cur) if isinstance(cur, str) and cur else (cur or {})
        except ValueError:
            self.sync_state = {}
        self.sync_report: dict | None = self.sync_state.pop("_report", None)
        self.sync_task: asyncio.Task | None = None

    # ------------------------------------------------------------ facts

    @property
    def url(self) -> str:
        return self.config["url"]

    @property
    def auth(self) -> str:
        return self.config.get("auth") or "auto"

    def summary(self) -> dict:
        tokens = self.cred.get("tokens") or {}
        return {"id": self.id, "name": self.name, "url": self.url, "auth": self.auth, "role": self.config.get("role"),
                "enabled": self.enabled, "status": self.status, "message": self.message,
                "tools": len(self.tools), "allowed_tools": sum(1 for t in self.tools if allowed(t, self.config)),
                "checked_at": self.checked_at, "signed_in_at": self.cred.get("signed_in_at"),
                "expires_at": tokens.get("expires_at"), "has_refresh": bool(tokens.get("refresh_token")),
                "key_names": sorted((self.cred.get("params") or {}).keys()),
                "client": ("configured" if self.config.get("client_id") else
                           "registered" if self.cred.get("client") else None),
                "server_name": self.session.server_info.get("name"), "sync": self.sync_report}

    def set_status(self, status: str, message: str = "") -> None:
        if (status, message) == (self.status, self.message):
            return
        self.status, self.message = status, message
        log.info("%s: %s%s", self.name, status, f" ({message})" if message else "")
        self.svc.publish_server(self)

    async def save(self) -> None:
        await self.svc.save_credential(self)

    # ------------------------------------------------------------ requests

    async def endpoint(self) -> tuple[str, dict]:
        if self.auth == "query":
            return with_query(self.url, self.cred.get("params") or {}), {}
        if self.auth == "oauth":
            t = await self._tokens()
            return self.url, {"Authorization": f"Bearer {t['access_token']}"}
        return self.url, {}

    async def _tokens(self) -> dict:
        t = self.cred.get("tokens")
        if not t or not t.get("access_token"):
            raise NeedsSignIn("not signed in")
        if t.get("expires_at") and t["expires_at"] - time.time() < 60:
            t = await self.refresh(t.get("access_token"))
        return t

    async def refresh(self, stale: str | None = None) -> dict:
        """New access token from the refresh token. `stale` is the token that failed; if another request has
        replaced it meanwhile, that one is used."""
        async with self._refresh_lock:
            t = self.cred.get("tokens") or {}
            if t.get("access_token") and t.get("access_token") != stale:
                return t
            disc, client = self.cred.get("discovery"), self.cred.get("client_used")
            if not t or not disc or not client:
                raise NeedsSignIn("not signed in")
            try:
                new = await oauth.refresh(disc["server"], client, t, disc.get("resource"))
            except oauth.OAuthError as e:
                if e.permanent:
                    self.cred.pop("tokens", None)
                    await self._save_quietly()
                    raise NeedsSignIn("Your sign-in has expired. Sign in again.") from None
                raise
            self.cred["tokens"] = new
            await self._save_quietly()
            return new

    async def _save_quietly(self) -> None:
        try:
            await self.save()
        except Exception as e:  # noqa: BLE001  (a locked store: the tokens live on in memory until the lock)
            log.warning("%s: could not save tokens: %s", self.name, type(e).__name__)

    async def _with_auth(self, fn):
        try:
            return await fn()
        except mcp.AuthFailed as e:
            self.www_auth = e.www_authenticate
            if self.auth != "oauth":
                raise
            stale = (self.cred.get("tokens") or {}).get("access_token")
            if not stale:
                raise NeedsSignIn("not signed in") from None
            await self.refresh(stale)
            try:
                return await fn()
            except mcp.AuthFailed:
                self.cred.pop("tokens", None)
                await self._save_quietly()
                raise NeedsSignIn("The server did not accept the sign-in. Sign in again.") from None

    async def check(self) -> None:
        """Connects and lists the tools; sets the status from what happened."""
        async with self._check_lock:
            if not self.enabled:
                self.set_status("disabled")
                return
            if self._sign_in:
                return
            if self.auth == "oauth" and not (self.cred.get("tokens") or {}).get("access_token"):
                self.set_status("signed_out" if self.cred.get("signed_out") else "needs_sign_in",
                                "" if self.cred.get("signed_out") else "Sign in to connect")
                return
            if self.auth == "query" and not self.cred.get("params"):
                self.set_status("signed_out" if self.cred.get("signed_out") else "needs_key",
                                "" if self.cred.get("signed_out") else "Paste the server address with its key")
                return
            if self.status not in ("ready",):
                self.set_status("checking")
            try:
                async def go():
                    if not self.session.ready:
                        await self.session.initialize()
                    return await self.session.list_tools()
                self.tools = await self._with_auth(go)
                self.checked_at = time.time()
                self.failures = 0
                self.set_status("ready")
            except NeedsSignIn as e:
                self.session = mcp.Session(self.endpoint)
                self.set_status("needs_sign_in", str(e))
            except mcp.AuthFailed as e:
                self.session = mcp.Session(self.endpoint)
                if self.auth == "query":
                    self.set_status("needs_key", "The server did not accept the key. Paste the address again.")
                elif oauth.parse_www_authenticate(e.www_authenticate).get("scheme") == "bearer" or e.status == 401:
                    # Found out: this server wants a sign-in.
                    self.config["auth"] = "oauth"
                    await self.svc.save_source(self)
                    self.set_status("needs_sign_in", "Sign in to connect")
                else:
                    self.set_status("error", f"refused (HTTP {e.status})")
            except (http.NetError, mcp.MCPError, oauth.OAuthError) as e:
                self.failures += 1
                self.session = mcp.Session(self.endpoint)
                self.set_status("error", str(e))

    async def call(self, tool: str, arguments: dict) -> dict:
        if not self.tools:
            await self.check()
        info = next((t for t in self.tools if t.get("name") == tool), None)
        if info is None:
            raise LookupError(tool)
        if not allowed(info, self.config):
            raise PermissionError(tool)
        try:
            return await self._with_auth(lambda: self.session.call_tool(tool, arguments))
        except NeedsSignIn as e:
            self.session = mcp.Session(self.endpoint)
            self.set_status("needs_sign_in", str(e))
            raise
        except mcp.AuthFailed:
            self.set_status("needs_key", "The server did not accept the key. Paste the address again.")
            raise

    async def call_draft(self, tool: str, arguments: dict, kind: str) -> dict:
        """A draft tool (see drafts.py), which iConnect may use for an approved draft whatever allow_tools says."""
        from .drafts import safe
        if not safe(tool, kind) or tool in (self.config.get("deny_tools") or []):
            raise PermissionError(tool)
        if not self.tools:
            await self.check()
        if not any(t.get("name") == tool for t in self.tools):
            raise LookupError(tool)
        try:
            return await self._with_auth(lambda: self.session.call_tool(tool, arguments))
        except NeedsSignIn as e:
            self.session = mcp.Session(self.endpoint)
            self.set_status("needs_sign_in", str(e))
            raise

    async def keep_fresh(self) -> None:
        """Refreshes an access token that runs out soon, so a sign-in stays usable while nothing is called."""
        t = self.cred.get("tokens") or {}
        if self.auth != "oauth" or not t.get("refresh_token") or not t.get("expires_at"):
            return
        if t["expires_at"] - time.time() > REFRESH_EARLY_S:
            return
        try:
            await self.refresh(t.get("access_token"))
        except NeedsSignIn as e:
            self.session = mcp.Session(self.endpoint)
            self.set_status("needs_sign_in", str(e))
        except oauth.OAuthError as e:
            log.warning("%s: refresh failed for now: %s", self.name, e)

    # ------------------------------------------------------------ sign-in

    async def _probe(self) -> str:
        """The WWW-Authenticate header the server sends without a token."""
        body = json.dumps({"jsonrpc": "2.0", "id": 0, "method": "initialize",
                           "params": {"protocolVersion": mcp.PROTOCOL_VERSION, "capabilities": {},
                                      "clientInfo": mcp.CLIENT_INFO}}).encode()
        r = await http.request("POST", self.url, {"Content-Type": "application/json",
                                                  "Accept": "application/json, text/event-stream"}, body, timeout=20)
        return r.header("www-authenticate") if r.status == 401 else ""

    def _client(self, redirect: str, issuer: str) -> dict | None:
        if self.config.get("client_id"):
            secret = self.cred.get("client_secret")
            return {"client_id": self.config["client_id"], "client_secret": secret, "redirect_uri": redirect,
                    "auth_method": self.config.get("client_auth") or ("client_secret_post" if secret else "none"),
                    "registered": False}
        c = self.cred.get("client")
        if c and c.get("redirect_uri") == redirect and c.get("issuer") == issuer:
            return c
        return None

    async def begin_sign_in(self) -> str:
        """Starts a sign-in and returns the address for the browser. The rest happens when the browser returns."""
        if self.auth not in ("oauth", "auto"):
            raise ValueError("this server signs in with a key in its address")
        self.cancel_sign_in(quiet=True)
        receiver = self.svc.receiver
        await receiver.start()
        redirect = receiver.redirect_uri
        try:
            www = self.www_auth or await self._probe()
            disc = await oauth.discover(self.url, www)
        except http.NetError as e:
            raise oauth.OAuthError(str(e), "network") from None
        self.cred["discovery"] = disc
        if self.auth != "oauth":
            self.config["auth"] = "oauth"
            await self.svc.save_source(self)
        client = self._client(redirect, disc["issuer"])
        if client is None:
            client = {**await oauth.register(disc["server"], redirect), "issuer": disc["issuer"]}
            self.cred["client"] = client
            log.info("%s: registered with its sign-in server", self.name)
        await self.save()
        verifier, challenge = oauth.pkce()
        state = secrets.token_urlsafe(24)
        url = oauth.authorize_url(disc["server"], client, redirect, challenge, state,
                                  self.config.get("scope") or disc.get("scope"), disc.get("resource"))
        fut = receiver.expect(state, self.name)
        task = asyncio.create_task(self._finish_sign_in(fut, state, client, verifier, redirect, disc))
        self._sign_in = (state, task)
        self.set_status("signing_in", "Waiting for the browser")
        return url

    async def _finish_sign_in(self, fut, state, client, verifier, redirect, disc) -> None:
        def end(message: str) -> None:
            # Only the sign-in still running sets the status: a cancelled one was replaced, signed out or locked.
            if self._sign_in and self._sign_in[0] != state:
                return
            self._sign_in = None
            if self.status == "signing_in":
                self.set_status("needs_sign_in", message)

        try:
            code = await asyncio.wait_for(fut, SIGN_IN_TIMEOUT_S)
            tokens = await oauth.exchange(disc["server"], client, code, verifier, redirect, disc.get("resource"))
            self.cred.update({"tokens": tokens, "client_used": client, "signed_in_at": time.time()})
            self.cred.pop("signed_out", None)
            await self.save()
            self._sign_in = None
            self.session = mcp.Session(self.endpoint)
            await self.check()
        except asyncio.CancelledError:
            end("Sign-in cancelled")
        except asyncio.TimeoutError:
            end("The sign-in timed out. Try again.")
        except oauth.OAuthError as e:
            if e.code == "invalid_client" and client.get("registered"):
                self.cred.pop("client", None)  # registered again next time
                await self._save_quietly()
            end(str(e))
        except Exception as e:  # noqa: BLE001
            log.exception("%s: sign-in failed", self.name)
            end(f"Sign-in failed: {type(e).__name__}")
        finally:
            self.svc.receiver.forget(state)
            await self.svc.receiver_idle()

    def cancel_sign_in(self, quiet: bool = False) -> None:
        if self._sign_in:
            state, task = self._sign_in
            self._sign_in = None
            self.svc.receiver.forget(state)
            if not task.done():
                task.cancel()

    async def sign_out(self) -> None:
        self.cancel_sign_in(quiet=True)
        tokens = self.cred.pop("tokens", None)
        self.cred.pop("params", None)
        self.cred["signed_out"] = True
        await self.save()
        self.tools = []
        self.session = mcp.Session(self.endpoint)
        self.set_status("signed_out")
        disc, client = self.cred.get("discovery"), self.cred.get("client_used")
        if tokens and disc and client:
            try:
                await asyncio.wait_for(oauth.revoke(disc["server"], client, tokens), 15)
            except Exception:  # noqa: BLE001  (best effort: the tokens are already forgotten here)
                pass

    async def set_key(self, url: str) -> None:
        base, params = split_key(url)
        if base.rstrip("/") != self.url.rstrip("/"):
            raise ValueError("that address is for another server")
        if not params:
            raise ValueError("that address has no key in it")
        self.cred["params"] = params
        self.cred.pop("signed_out", None)
        self.config["auth"] = "query"
        await self.svc.save_source(self)
        await self.save()
        self.session = mcp.Session(self.endpoint)
        await self.check()

    def drop_secrets(self, status: str) -> None:
        self.cancel_sign_in(quiet=True)
        self.cred = {}
        self.tools = []
        self.session = mcp.Session(self.endpoint)
        self.set_status(status)
