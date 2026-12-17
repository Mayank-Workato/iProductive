"""iConnect: the only app that reaches the internet. It connects to your MCP servers and keeps their
sign-ins.

Servers are rows in iStore's `source` table (kind "mcp"); their secrets (OAuth tokens and client, or the key
parameters of the address) are in the `credential` table, so both are encrypted with the store and readable
only while it is unlocked. While it is locked every server shows "locked" and nothing asks for a sign-in.
A server asks for a sign-in (or a key) only when iConnect has no usable one: none saved, or the server or its
sign-in server refused what was saved.

Methods
    connect.servers                                   -> store, servers [summary]
    connect.add {url, name?, role?}                   -> server   (a key in the address makes it a key server)
    connect.update {id, name?, enabled?, role?, client_id?, client_secret?, scope?, allow_tools?, deny_tools?,
                    search_tool?, search_arg?} -> server
    connect.set_key {id, url}                         -> server
    connect.remove {id}
    connect.sign_in {id}                              -> url   (iShow opens it in the browser)
    connect.cancel_sign_in {id}                       -> server
    connect.sign_out {id}                             -> server
    connect.check {id?}                               -> servers
    connect.tools {id}                                -> tools [{name, description, allowed}]
    connect.call {id, tool, arguments?}               -> result   (reading tools only, see servers.allowed)
    connect.sync {id?}                                -> servers  (reads now; normally every minute, see sync.py)
    connect.search {query, limit?, app?}              -> snippets [{source, title, url, text}], searched, servers
                                                         (knowledge servers; the phrase is redacted and logged)
    connect.outbound {limit?, since?}                 -> rows   (what left the Mac, newest first)
    connect.draft {draft_id}                          -> draft_id, status, server, tool, external_id
                                                         (an approved draft becomes a draft or an attendee-free
                                                         calendar entry at the service; never sent, see drafts.py)
    settings.get / settings.set {redirect_port?, redirect_host?, check_every_s?} -> settings
Topics
    connect.server {summary}    whenever a server's status or details change
"""
from __future__ import annotations

import asyncio
import json
import time
import urllib.parse
import uuid
from pathlib import Path

from pc_common.channel import ChannelError, Client
from pc_common.service import Service, main as _main

from . import drafts, http, knowledge, oauth, sync
from .servers import NEEDS_PERSON, Connection, NeedsSignIn, allowed, split_key

DEFAULTS = {"redirect_host": "127.0.0.1", "redirect_port": 47823, "check_every_s": 900, "seeded": False}
TICK_S = 60


class IConnectService(Service):
    app = "iconnect"

    def __init__(self, paths=None, defaults: list[dict] | None = None):
        super().__init__(paths)
        self.store = Client("istore", self.paths)
        self.settings_path = self.paths.base / "settings" / "iconnect.json"
        self.settings = self._load_settings()
        if defaults is None:
            defaults = json.loads((Path(__file__).with_name("defaults.json")).read_text())
        self.default_servers = defaults
        self.receiver = oauth.Receiver(self.settings["redirect_host"], int(self.settings["redirect_port"]))
        self.conns: dict[str, Connection] = {}
        self.store_state = "down"
        self._state_lock = asyncio.Lock()
        self._tasks: set[asyncio.Task] = set()
        self._loop_task: asyncio.Task | None = None
        self.writer = sync.Writer(self.store)
        for name, fn in {
            "connect.servers": self.m_servers, "connect.add": self.m_add, "connect.update": self.m_update,
            "connect.set_key": self.m_set_key, "connect.remove": self.m_remove, "connect.sign_in": self.m_sign_in,
            "connect.cancel_sign_in": self.m_cancel_sign_in, "connect.sign_out": self.m_sign_out,
            "connect.check": self.m_check, "connect.tools": self.m_tools, "connect.call": self.m_call,
            "connect.sync": self.m_sync, "connect.search": self.m_search, "connect.outbound": self.m_outbound,
            "connect.draft": self.m_draft,
            "settings.get": self.m_settings_get, "settings.set": self.m_settings_set,
        }.items():
            self.server.handle(name, fn)

    # ------------------------------------------------------------ settings

    def _load_settings(self) -> dict:
        s = dict(DEFAULTS)
        try:
            s.update(json.loads(self.settings_path.read_text()))
        except (FileNotFoundError, ValueError):
            pass
        return s

    def _save_settings(self) -> None:
        self.paths.ensure(self.settings_path.parent)
        tmp = self.settings_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.settings, indent=2))
        tmp.replace(self.settings_path)

    async def m_settings_get(self, body, payload):
        return {k: v for k, v in self.settings.items() if k != "seeded"}

    async def m_settings_set(self, body, payload):
        for k, v in body.items():
            if k not in DEFAULTS or k == "seeded":
                raise ChannelError("bad_request", f"unknown setting {k}")
            if k == "redirect_port" and (not isinstance(v, int) or not 1024 <= v <= 65535):
                raise ChannelError("bad_request", "redirect_port must be a number from 1024 to 65535")
            if k == "check_every_s" and (not isinstance(v, int) or v < 60):
                raise ChannelError("bad_request", "check_every_s must be at least 60")
            if k == "redirect_host" and v not in ("127.0.0.1", "localhost"):
                raise ChannelError("bad_request", "redirect_host must be 127.0.0.1 or localhost")
            self.settings[k] = v
        self._save_settings()
        if self.receiver.busy:
            raise ChannelError("busy", "a sign-in is waiting; the new address is used for the next one")
        await self.receiver.close()
        self.receiver = oauth.Receiver(self.settings["redirect_host"], int(self.settings["redirect_port"]))
        return await self.m_settings_get({}, b"")

    # ------------------------------------------------------------ life

    def status(self):
        if self.store_state != "unlocked":
            return {"down": "waiting_for_store"}.get(self.store_state, self.store_state), {"store": self.store_state}
        needs = [c.id for c in self.conns.values() if c.status in NEEDS_PERSON]
        ready = sum(1 for c in self.conns.values() if c.status == "ready")
        return ("needs_sign_in" if needs else "ok"), {"servers": len(self.conns), "ready": ready,
                                                       "needs_person": needs}

    async def on_start(self) -> None:
        try:
            await self.store.subscribe("store.state", self._on_store_state)
        except ChannelError:
            pass  # kept: sent when iStore comes up
        self._loop_task = asyncio.create_task(self._loop())

    async def on_stop(self) -> None:
        if self._loop_task:
            self._loop_task.cancel()
        for t in list(self._tasks):
            t.cancel()
        for c in self.conns.values():
            c.cancel_sign_in(quiet=True)
        await self.receiver.close()
        await self.store.close()

    def _spawn(self, coro) -> None:
        t = asyncio.create_task(coro)
        self._tasks.add(t)
        t.add_done_callback(self._tasks.discard)

    def _on_store_state(self, body, payload) -> None:
        self._spawn(self._apply_state(body.get("state") or "down"))

    async def _sync_state(self) -> None:
        try:
            st = await self.store.call("store.status", timeout=5)
            state = st.get("state") or "down"
        except ChannelError:
            state = "down"
        await self._apply_state(state)

    async def _apply_state(self, state: str) -> None:
        async with self._state_lock:
            if state == self.store_state:
                return
            self.store_state = state
            if state == "unlocked":
                await self._load()
            else:
                for c in self.conns.values():
                    c.drop_secrets("locked")
                await self.receiver.close()

    async def _loop(self) -> None:
        last_full = 0.0
        while True:
            try:
                await self._sync_state()
                if self.store_state == "unlocked":
                    full = time.time() - last_full > float(self.settings["check_every_s"])
                    for c in list(self.conns.values()):
                        await c.keep_fresh()
                        if self._sync_due(c):
                            c.sync_task = asyncio.create_task(self._sync(c))
                            self._tasks.add(c.sync_task)
                            c.sync_task.add_done_callback(self._tasks.discard)
                        # Servers that failed are tried again, less often the more they fail.
                        retry = c.status == "error" and (c.failures < 3 or int(time.time() / TICK_S) % 5 == 0)
                        if c.enabled and (retry or (full and c.status == "ready")):
                            self._spawn(c.check())
                    if full:
                        last_full = time.time()
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001
                self.log.exception("iconnect tick failed")
            await asyncio.sleep(TICK_S)

    # ------------------------------------------------------------ reading

    def _sync_due(self, c: Connection) -> bool:
        role = c.config.get("role")
        if role not in sync.READERS or not c.enabled or c.status != "ready":
            return False
        if c.sync_task and not c.sync_task.done():
            return False
        if c.sync_state.get("paused_until", 0) > time.time():
            return False
        last = (c.sync_report or {}).get("at", 0)
        return time.time() - last >= sync.READERS[role].every_s - 5

    async def _sync(self, c: Connection) -> None:
        if self.store_state != "unlocked":
            return
        try:
            state, report = await sync.run_reader(c, self.writer, c.sync_state)
        except NeedsSignIn:
            return  # the status says so already
        except (PermissionError, LookupError, ChannelError) as e:
            state, report = c.sync_state, {"at": time.time(), "new": 0, "error": str(e)[:300]}
        if self.store_state != "unlocked" or self.conns.get(c.id) is not c:
            return
        c.sync_state = state
        c.sync_report = report
        if report.get("error"):
            self.log.warning("%s: read stopped: %s", c.name, report["error"])
        await self.store.call("store.put", {"table": "source", "rows": [
            {"id": c.id, "cursor": {**state, "_report": report}, "last_sync_at": report["at"]}]})
        self.publish_server(c)

    async def m_sync(self, body, payload):
        self._unlocked()
        targets = [self._conn(body)] if body.get("id") else list(self.conns.values())
        runs = []
        for c in targets:
            if c.config.get("role") in sync.READERS and c.status == "ready":
                if c.sync_task and not c.sync_task.done():
                    runs.append(c.sync_task)
                else:
                    c.sync_task = asyncio.create_task(self._sync(c))
                    runs.append(c.sync_task)
        await asyncio.gather(*runs)
        return await self.m_servers({}, b"")

    # ------------------------------------------------------------ store

    async def _load(self) -> None:
        await self._seed()
        rows = (await self.store.call("store.query", {"table": "source", "where": {"kind": "mcp"},
                                                      "order_by": "created_at", "limit": 500}))["rows"]
        creds = {}
        if rows:
            got = await self.store.call("store.query", {"table": "credential",
                                                        "where": {"source_id": [r["id"] for r in rows]}, "limit": 500})
            for r in got["rows"]:
                try:
                    creds[r["source_id"]] = json.loads(r["data_json"])
                except (TypeError, ValueError):
                    self.log.warning("credential for %s is unreadable; it needs a new sign-in", r["source_id"])
        self.conns = {}
        for r in rows:
            c = Connection(self, r, creds.get(r["id"]))
            self.conns[c.id] = c
            self.publish_server(c)
        for c in self.conns.values():
            self._spawn(c.check())

    async def _seed(self) -> None:
        """Adds the servers in defaults.json once, the first time the store is open."""
        if self.settings.get("seeded"):
            return
        now = time.time()
        rows = [{"id": d["id"], "kind": "mcp", "name": d["name"], "enabled": 1, "created_at": now + i / 1000,
                 "config_json": {k: v for k, v in d.items() if k not in ("id", "name")}}
                for i, d in enumerate(self.default_servers)]
        if rows:
            existing = await self.store.call("store.query", {"table": "source", "where": {"id": [r["id"] for r in rows]}})
            have = {r["id"] for r in existing["rows"]}
            rows = [r for r in rows if r["id"] not in have]
        if rows:
            await self.store.call("store.put", {"table": "source", "rows": rows})
        self.settings["seeded"] = True
        self._save_settings()

    async def save_source(self, c: Connection) -> None:
        await self.store.call("store.put", {"table": "source", "rows": [
            {"id": c.id, "name": c.name, "config_json": c.config, "enabled": int(c.enabled)}]})

    async def save_credential(self, c: Connection) -> None:
        if self.store_state != "unlocked":
            raise ChannelError("locked", "the store is locked")
        await self.store.call("store.put", {"table": "credential", "rows": [
            {"source_id": c.id, "kind": c.auth, "data_json": c.cred, "updated_at": time.time()}]})

    def publish_server(self, c: Connection) -> None:
        self.server.publish("connect.server", c.summary())

    async def receiver_idle(self) -> None:
        if not self.receiver.busy:
            await self.receiver.close()

    # ------------------------------------------------------------ methods

    def _unlocked(self) -> None:
        if self.store_state != "unlocked":
            raise ChannelError("locked", "Unlock the store first: server sign-ins are kept in it.")

    def _conn(self, body) -> Connection:
        self._unlocked()
        c = self.conns.get(body.get("id") or "")
        if c is None:
            raise ChannelError("not_found", "no such server")
        return c

    async def m_servers(self, body, payload):
        return {"store": self.store_state, "servers": [c.summary() for c in self.conns.values()]}

    async def m_add(self, body, payload):
        self._unlocked()
        url = str(body.get("url") or "").strip()
        try:
            http.check_url(url)
        except http.NetError as e:
            raise ChannelError("bad_request", str(e)) from None
        base, params = split_key(url)
        if any(c.url.rstrip("/") == base.rstrip("/") for c in self.conns.values()):
            raise ChannelError("exists", "that server is already added")
        name = str(body.get("name") or "").strip() or (urllib.parse.urlsplit(base).hostname or "MCP server")
        config = {"url": base, "auth": "query" if params else "auto"}
        if body.get("role"):
            config["role"] = str(body["role"])
        row = {"id": f"mcp-{uuid.uuid4().hex[:8]}", "kind": "mcp", "name": name, "config_json": config,
               "enabled": 1, "created_at": time.time()}
        await self.store.call("store.put", {"table": "source", "rows": [row]})
        c = Connection(self, row, {"params": params} if params else {})
        self.conns[c.id] = c
        if params:
            await self.save_credential(c)
        self.publish_server(c)
        await c.check()
        return c.summary()

    async def m_update(self, body, payload):
        c = self._conn(body)
        if "name" in body and str(body["name"]).strip():
            c.name = str(body["name"]).strip()
        if "enabled" in body:
            c.enabled = bool(body["enabled"])
        for k in ("client_id", "scope", "client_auth", "role", "search_tool", "search_arg"):
            if k in body:
                if body[k]:
                    c.config[k] = str(body[k])
                else:
                    c.config.pop(k, None)
        for k in ("allow_tools", "deny_tools"):
            if k in body:
                c.config[k] = [str(x) for x in body[k] or []]
        await self.save_source(c)
        if "client_secret" in body:
            if body["client_secret"]:
                c.cred["client_secret"] = str(body["client_secret"])
            else:
                c.cred.pop("client_secret", None)
            await self.save_credential(c)
        await c.check()
        return c.summary()

    async def m_set_key(self, body, payload):
        c = self._conn(body)
        try:
            await c.set_key(str(body.get("url") or ""))
        except ValueError as e:
            raise ChannelError("bad_request", str(e)) from None
        return c.summary()

    async def m_remove(self, body, payload):
        c = self._conn(body)
        c.cancel_sign_in(quiet=True)
        await self.store.call("store.delete", {"table": "credential", "ids": [c.id]})
        await self.store.call("store.delete", {"table": "source", "ids": [c.id]})
        self.conns.pop(c.id, None)
        self.server.publish("connect.server", {**c.summary(), "status": "removed"})
        return {"removed": c.id}

    async def m_sign_in(self, body, payload):
        c = self._conn(body)
        try:
            url = await c.begin_sign_in()
        except ValueError as e:
            raise ChannelError("bad_request", str(e)) from None
        except oauth.OAuthError as e:
            c.set_status("needs_sign_in", str(e))
            await self.receiver_idle()
            raise ChannelError("sign_in_failed", str(e)) from None
        return {"url": url, "server": c.summary()}

    async def m_cancel_sign_in(self, body, payload):
        c = self._conn(body)
        c.cancel_sign_in()
        await asyncio.sleep(0)
        return c.summary()

    async def m_sign_out(self, body, payload):
        c = self._conn(body)
        await c.sign_out()
        return c.summary()

    async def m_check(self, body, payload):
        self._unlocked()
        targets = [self._conn(body)] if body.get("id") else list(self.conns.values())
        await asyncio.gather(*(c.check() for c in targets))
        return await self.m_servers({}, b"")

    async def m_tools(self, body, payload):
        c = self._conn(body)
        if not c.tools:
            await c.check()
        return {"tools": [{"name": t["name"], "description": (t.get("description") or "")[:500],
                           "allowed": allowed(t, c.config)} for t in c.tools]}

    async def m_call(self, body, payload):
        c = self._conn(body)
        tool = str(body.get("tool") or "")
        if c.status in NEEDS_PERSON or c.status == "signed_out":
            raise ChannelError("sign_in_needed", f"{c.name} needs a sign-in")
        try:
            if not c.tools:
                await c.check()
            info = next((t for t in c.tools if t.get("name") == tool), None)
            if info is not None and allowed(info, c.config):  # logged only when it will really be sent
                await self.log_out(body.get("app") or "unknown", c.id, "call", f"{c.name}: {tool}",
                                   {"tool": tool, "arguments": body.get("arguments") or {}})
            result = await c.call(tool, body.get("arguments") or {})
        except LookupError:
            raise ChannelError("not_found", f"{c.name} has no tool {tool}") from None
        except PermissionError:
            raise ChannelError("forbidden", f"{tool} changes data; iConnect only reads") from None
        except NeedsSignIn:
            raise ChannelError("sign_in_needed", f"{c.name} needs a sign-in") from None
        except Exception as e:  # noqa: BLE001
            from .mcp import AuthFailed, MCPError
            if isinstance(e, AuthFailed):
                raise ChannelError("sign_in_needed", f"{c.name} did not accept the key") from None
            if isinstance(e, (MCPError, http.NetError, oauth.OAuthError)):
                raise ChannelError("unavailable", f"{c.name}: {e}") from None
            raise
        return {"result": result}


    # ------------------------------------------------------------ drafts

    async def m_draft(self, body, payload):
        """Creates an approved draft at the service that has a draft tool for it. Never sends anything."""
        self._unlocked()
        did = str(body.get("draft_id") or "")
        row = (await self.store.call("store.get", {"table": "draft", "id": did}))["row"] if did else None
        if row is None:
            raise ChannelError("not_found", "no such draft")
        if row.get("status") != "approved":
            raise ChannelError("forbidden", "the draft is not approved in iShow")
        d = {**row, "recipients": _json(row.get("recipients_json"), []), "detail": _json(row.get("detail_json"), {})}
        reply = bool((d["detail"].get("reply_to") or {}).get("message_id"))
        order = sorted((c for c in self.conns.values() if c.enabled and c.status == "ready"),
                       key=lambda c: (c.id != row.get("source_id"), c.config.get("role") == "knowledge"))
        for c in order:
            if not c.tools:
                await c.check()
            deny = c.config.get("deny_tools") or []
            tool = drafts.pick_tool([t for t in c.tools if t.get("name") not in deny], d["kind"], reply)
            if tool is None:
                continue
            now = time.time()
            try:
                args = drafts.arguments(tool, d)
            except drafts.DraftError as e:
                await self._draft_state(did, "failed", error=str(e))
                raise ChannelError("bad_request", str(e)) from None
            what = {"email": "email draft", "slack": "Slack draft", "calendar": "calendar entry"}[d["kind"]]
            await self.log_out(body.get("app") or "ishow", c.id, "draft" if d["kind"] != "calendar" else "calendar",
                               f"{c.name}: {what} — {(d.get('subject') or d['body'])[:120]}",
                               {"tool": tool["name"], "arguments": args, "draft_id": did})
            try:
                result = await c.call_draft(tool["name"], args, d["kind"])
            except Exception as e:  # noqa: BLE001
                from .mcp import AuthFailed
                await self._draft_state(did, "failed", error=str(e) or type(e).__name__)
                if isinstance(e, (NeedsSignIn, AuthFailed)):
                    raise ChannelError("sign_in_needed", f"{c.name} needs a sign-in") from None
                if isinstance(e, PermissionError):
                    raise ChannelError("forbidden", f"{tool['name']} is not a draft tool") from None
                raise ChannelError("unavailable", f"{c.name}: {e}") from None
            if result.get("isError"):
                msg = " ".join(x.get("text", "") for x in result.get("content") or [])[:300] or "the server refused it"
                await self._draft_state(did, "failed", error=msg)
                raise ChannelError("unavailable", f"{c.name}: {msg}")
            ext = drafts.result_id(result)
            await self._draft_state(did, "created", external_id=ext, source_id=c.id)
            self.log.info("created a %s at %s", what, c.name)
            return {"draft_id": did, "status": "created", "server": c.name, "tool": tool["name"], "external_id": ext,
                    "at": now}
        raise ChannelError("unavailable", {"email": "No ready mail server has a draft tool.",
                                           "slack": "No ready Slack server has a draft tool.",
                                           "calendar": "No ready calendar server can create events."}
                           .get(d["kind"], "Unknown draft kind."))

    async def _draft_state(self, did: str, status: str, **kw) -> None:
        await self.store.call("store.put", {"table": "draft", "rows": [{
            "id": did, "status": status, "updated_at": time.time(), "error": kw.get("error"),
            **{k: v for k, v in kw.items() if k != "error" and v is not None}}]})

    # ------------------------------------------------------------ knowledge and the outbound log

    async def log_out(self, app: str, source_id: str | None, kind: str, summary: str, detail: dict) -> None:
        """Writes one row of what left the Mac. Spooled while the store is locked; never skipped."""
        now = time.time()
        await self.store.call("store.put", {"table": "outbound", "rows": [{
            "id": str(uuid.uuid4()), "at": now, "app": app, "source_id": source_id, "kind": kind,
            "summary": summary[:300], "detail_json": detail}]})

    async def redactions(self) -> list[dict]:
        try:
            return (await self.store.call("store.query", {"table": "redaction", "limit": 1000}))["rows"]
        except ChannelError:
            return []

    async def m_search(self, body, payload):
        phrase = " ".join(str(body.get("query") or "").split())[:200]
        if not phrase:
            raise ChannelError("bad_request", "query is empty")
        limit = max(1, min(int(body.get("limit") or 4), 10))
        servers = [c for c in self.conns.values()
                   if c.config.get("role") == "knowledge" and c.enabled and c.status == "ready"]
        if not servers:
            return {"snippets": [], "searched": [], "servers": 0}
        phrase = knowledge.redact(phrase, await self.redactions())

        async def one(c):
            if not c.tools:
                await c.check()
            tool = knowledge.search_tool(c.tools, c.config)
            if tool is None:
                return c, [], "no search tool"
            args = knowledge.arguments(tool, c.config, phrase, limit)
            await self.log_out(body.get("app") or "unknown", c.id, "search", f"{c.name}: {phrase}",
                               {"tool": tool["name"], "arguments": args})
            try:
                result = await asyncio.wait_for(c.call(tool["name"], args), timeout=float(body.get("timeout") or 20))
            except Exception as e:  # noqa: BLE001
                return c, [], f"{type(e).__name__}: {e}"[:200]
            return c, knowledge.snippets(result, c.name, limit), None

        found = await asyncio.gather(*(one(c) for c in servers))
        out, searched = [], []
        for c, snips, err in found:
            searched.append({"id": c.id, "name": c.name, "hits": len(snips), "error": err})
            out += snips
        return {"snippets": out, "searched": searched, "servers": len(servers), "query": phrase}

    async def m_outbound(self, body, payload):
        rows = (await self.store.call("store.query", {"table": "outbound", "order_by": "at desc",
                                                       "limit": int(body.get("limit") or 200)}))["rows"]
        since = body.get("since")
        return {"rows": [r for r in rows if since is None or r["at"] >= since]}


def main(argv=None):
    if argv and argv[0] == "standin":
        from .standin import main as standin
        return standin(argv[1:])
    _main(IConnectService, argv)


def _json(v, default):
    if isinstance(v, (dict, list)):
        return v
    try:
        return json.loads(v) if v else default
    except (TypeError, ValueError):
        return default
