"""iConnect: MCP servers that sign in with OAuth or with a key in the address, against the stand-in server.

The rule under test: a server asks for a sign-in only when iConnect has no usable tokens for it."""
from __future__ import annotations

import asyncio
import contextlib
import json
import tempfile
import time
import unittest
from pathlib import Path

from iconnect import http, oauth
from iconnect.servers import allowed, split_key, with_query
from iconnect.standin import StandIn
from pc_common.channel import ChannelError, Client
from pc_common.paths import Paths

PASS = "correct horse battery"


async def wait_for(cond, timeout=8.0, what="condition"):
    t = time.monotonic()
    while not cond():
        if time.monotonic() - t > timeout:
            raise AssertionError(f"timed out waiting for {what}")
        await asyncio.sleep(0.02)


async def browser(url: str) -> int:
    """What the browser does: open the authorize address, follow the redirect back to iConnect."""
    r = await http.request("GET", url)
    assert r.status == 302, r.status
    back = await http.request("GET", r.header("location"))
    return back.status


class Home:
    """An iStore and an iConnect on a test folder; the store is set up and unlocked."""

    def __init__(self, defaults=None):
        self.dir = Path(tempfile.mkdtemp(prefix="pcc", dir="/tmp"))
        self.paths = Paths(self.dir)
        (self.dir / "settings").mkdir(parents=True)
        import socket
        with socket.socket() as sock:  # a free port, fixed for this home as the real one is
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        (self.dir / "settings" / "iconnect.json").write_text(json.dumps({"redirect_port": port}))
        self.defaults = defaults or []
        self.events: list[dict] = []

    async def __aenter__(self):
        from istore.service import IStoreService
        self.istore = IStoreService(self.paths, argon2={"memory_kib": 8192, "iterations": 1, "lanes": 1})
        self.istore_task = asyncio.create_task(self.istore.run())
        self.st = await Client("istore", self.paths).connect()
        await self.st.call("store.setup", {"passphrase": PASS})
        await self.start_iconnect()
        return self

    async def start_iconnect(self):
        from iconnect.service import IConnectService
        self.svc = IConnectService(self.paths, defaults=self.defaults)
        self.task = asyncio.create_task(self.svc.run())
        self.cc = await Client("iconnect", self.paths).connect()
        await self.cc.subscribe("connect.server", lambda b, p: self.events.append(b))
        await wait_for(lambda: self.svc.store_state == "unlocked", what="iConnect to see the unlocked store")

    async def stop_iconnect(self):
        await self.cc.close()
        await self.svc.stop()
        await self.task

    def status(self, sid: str) -> str:
        c = self.svc.conns.get(sid)
        return c.status if c else "gone"

    async def __aexit__(self, *exc):
        await self.stop_iconnect()
        await self.st.close()
        await self.istore.stop()
        await self.istore_task


def run(coro):
    asyncio.run(asyncio.wait_for(coro, 60))


class PieceTests(unittest.TestCase):
    def test_www_authenticate_header(self):
        p = oauth.parse_www_authenticate('Bearer resource_metadata="https://x.example/.well-known/oauth-protected-'
                                         'resource", scope="a b", error=invalid_token')
        self.assertEqual(p["scheme"], "bearer")
        self.assertEqual(p["resource_metadata"], "https://x.example/.well-known/oauth-protected-resource")
        self.assertEqual(p["scope"], "a b")
        self.assertEqual(p["error"], "invalid_token")
        self.assertEqual(oauth.parse_www_authenticate(""), {})

    def test_key_is_split_from_the_address_and_put_back(self):
        base, params = split_key("https://kb.example/mcp?token=s3cret&ws=7")
        self.assertEqual(base, "https://kb.example/mcp")
        self.assertEqual(params, {"token": "s3cret", "ws": "7"})
        self.assertEqual(with_query(base, params), "https://kb.example/mcp?token=s3cret&ws=7")
        self.assertEqual(http.redact("https://kb.example/mcp?token=s3cret"), "https://kb.example/mcp")

    def test_only_https_or_this_mac(self):
        http.check_url("https://40136.apim.mcp.workato.com/")
        http.check_url("http://127.0.0.1:9/mcp")
        for bad in ("http://example.com/mcp", "ftp://x/", "file:///etc/passwd"):
            with self.assertRaises(http.NetError):
                http.check_url(bad)

    def test_reading_tools_only(self):
        cfg = {}
        ok = ["search_messages", "list_events_Google_Calendar_", "get_message", "read_thread", "batch_get_events"]
        no = ["send_draft", "post_message", "trash_messages", "create_draft", "update_event", "delete_event",
              "list_and_delete", "execute_soql_query", "schedule_message"]
        for n in ok:
            self.assertTrue(allowed({"name": n}, cfg), n)
        for n in no:
            self.assertFalse(allowed({"name": n}, cfg), n)
        self.assertFalse(allowed({"name": "get_x", "annotations": {"readOnlyHint": False}}, cfg))
        self.assertTrue(allowed({"name": "create_draft"}, {"allow_tools": ["create_draft"]}))
        self.assertFalse(allowed({"name": "search_x"}, {"deny_tools": ["search_x"]}))

    def test_metadata_addresses_for_an_issuer_with_a_path(self):
        self.assertEqual(oauth._well_known("https://id.example.com/auth/servers/abc", "oauth-protected-resource"),
                         ["https://id.example.com/.well-known/oauth-protected-resource/auth/servers/abc",
                          "https://id.example.com/.well-known/oauth-protected-resource"])

    def test_pkce_pair(self):
        import base64
        import hashlib
        v, c = oauth.pkce()
        self.assertGreaterEqual(len(v), 43)
        self.assertEqual(c, base64.urlsafe_b64encode(hashlib.sha256(v.encode()).digest()).rstrip(b"=").decode())


class KeyServerTests(unittest.TestCase):
    def test_key_in_the_address(self):
        s = StandIn(mode="query", key="abc123", sse=True).start()

        async def go():
            async with Home() as h:
                srv = await h.cc.call("connect.add", {"url": s.url, "name": "Knowledge"})
                self.assertEqual(srv["auth"], "query")
                self.assertEqual(srv["status"], "ready", srv["message"])
                self.assertEqual(srv["key_names"], ["key"])
                self.assertEqual(srv["tools"], 3)            # two pages of tools
                self.assertEqual(srv["allowed_tools"], 2)
                self.assertNotIn("abc123", json.dumps(srv))

                # The key is kept with the secrets, not in the server's settings.
                src = (await h.st.call("store.query", {"table": "source", "where": {"id": srv["id"]}}))["rows"][0]
                self.assertNotIn("abc123", src["config_json"])
                cred = (await h.st.call("store.query", {"table": "credential", "where": {"source_id": srv["id"]}}))
                self.assertEqual(json.loads(cred["rows"][0]["data_json"])["params"], {"key": "abc123"})

                # Answers in an event stream are read.
                res = await h.cc.call("connect.call", {"id": srv["id"], "tool": "search_messages",
                                                       "arguments": {"query": "renewal"}})
                self.assertIn("search_messages ok", res["result"]["content"][0]["text"])
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.call", {"id": srv["id"], "tool": "send_message", "arguments": {}})
                self.assertEqual(e.exception.code, "forbidden")
                self.assertNotIn("send_message", [n for n, _ in s.tool_calls])

                # A wrong key asks for the address again; the right one makes it ready.
                bad = await h.cc.call("connect.set_key", {"id": srv["id"], "url": s.url.replace("abc123", "nope")})
                self.assertEqual(bad["status"], "needs_key")
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.set_key", {"id": srv["id"], "url": "https://other.example/mcp?key=1"})
                self.assertEqual(e.exception.code, "bad_request")
                good = await h.cc.call("connect.set_key", {"id": srv["id"], "url": s.url})
                self.assertEqual(good["status"], "ready")
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.add", {"url": s.url})
                self.assertEqual(e.exception.code, "exists")
        try:
            run(go())
        finally:
            s.stop()


class OAuthServerTests(unittest.TestCase):
    def test_sign_in_once_then_tokens_are_reused_refreshed_and_asked_for_only_when_refused(self):
        s = StandIn(mode="oauth").start()

        async def go():
            async with Home() as h:
                srv = await h.cc.call("connect.add", {"url": s.url, "name": "Slack stand-in"})
                sid = srv["id"]
                self.assertEqual(srv["auth"], "oauth")          # found out from the 401
                self.assertEqual(srv["status"], "needs_sign_in")

                r = await h.cc.call("connect.sign_in", {"id": sid})
                self.assertIn("code_challenge_method=S256", r["url"])
                self.assertIn("resource=", r["url"])
                self.assertEqual(r["server"]["status"], "signing_in")
                self.assertEqual(r["server"]["client"], "registered")
                self.assertEqual(await browser(r["url"]), 200)
                await wait_for(lambda: h.status(sid) == "ready", what="ready after sign-in")
                self.assertEqual(len(s.clients), 1)

                # Tokens live in the credential table only.
                src = (await h.st.call("store.query", {"table": "source", "where": {"id": sid}}))["rows"][0]
                self.assertNotIn("token", src["config_json"])
                cred = json.loads((await h.st.call("store.query", {"table": "credential",
                                                                   "where": {"source_id": sid}}))["rows"][0]["data_json"])
                self.assertTrue(cred["tokens"]["access_token"] and cred["tokens"]["refresh_token"])

                res = await h.cc.call("connect.call", {"id": sid, "tool": "search_messages", "arguments": {"q": "x"}})
                self.assertFalse(res["result"]["isError"])

                # An expired access token is refreshed without asking anyone.
                s.expire_access_tokens()
                mark = len(h.events)
                await h.cc.call("connect.call", {"id": sid, "tool": "list_channels", "arguments": {}})
                self.assertFalse([e for e in h.events[mark:] if e["status"] in ("needs_sign_in", "needs_key")])
                self.assertEqual(h.status(sid), "ready")

                # Restart: the saved tokens are used; no sign-in is asked for.
                await h.stop_iconnect()
                mark = len(h.events)
                await h.start_iconnect()
                await wait_for(lambda: h.status(sid) == "ready", what="ready after restart")
                self.assertFalse([e for e in h.events[mark:] if e["status"] in ("needs_sign_in", "needs_key")])
                self.assertEqual(len(s.clients), 1)             # not registered again

                # Locked: the tokens cannot be read, but that is not a reason to sign in.
                await h.st.call("store.lock")
                await wait_for(lambda: h.status(sid) == "locked", what="locked")
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.sign_in", {"id": sid})
                self.assertEqual(e.exception.code, "locked")
                await h.st.call("store.unlock", {"passphrase": PASS})
                await wait_for(lambda: h.status(sid) == "ready", what="ready after unlock")

                # The sign-in server refuses the saved tokens: now, and only now, a sign-in is needed.
                s.revoke_everything()
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.call", {"id": sid, "tool": "search_messages", "arguments": {}})
                self.assertEqual(e.exception.code, "sign_in_needed")
                self.assertEqual(h.status(sid), "needs_sign_in")
                self.assertEqual(h.events[-1]["status"], "needs_sign_in")
                health = await h.cc.call("health.ping")
                self.assertEqual(health["status"], "needs_sign_in")
                self.assertEqual(health["details"]["needs_person"], [sid])

                # Signing in again reuses the registration.
                r = await h.cc.call("connect.sign_in", {"id": sid})
                await browser(r["url"])
                await wait_for(lambda: h.status(sid) == "ready", what="ready after second sign-in")
                self.assertEqual(len(s.clients), 1)

                # Signing out is the person's choice: it does not ask for a sign-in, even after a restart.
                out = await h.cc.call("connect.sign_out", {"id": sid})
                self.assertEqual(out["status"], "signed_out")
                self.assertFalse(s.access)                    # revoked at the sign-in server
                await h.stop_iconnect()
                await h.start_iconnect()
                await wait_for(lambda: h.status(sid) == "signed_out", what="still signed out")
        try:
            run(go())
        finally:
            s.stop()

    def test_cancelled_sign_in_and_a_server_without_registration(self):
        s = StandIn(mode="oauth", registration=False).start()

        async def go():
            async with Home() as h:
                srv = await h.cc.call("connect.add", {"url": s.url})
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.sign_in", {"id": srv["id"]})
                self.assertEqual(e.exception.code, "sign_in_failed")
                self.assertIn("client id", e.exception.message)
                self.assertEqual(h.status(srv["id"]), "needs_sign_in")

                # With a client id set, the sign-in starts; cancelling it leaves it waiting for a sign-in.
                await h.cc.call("connect.update", {"id": srv["id"], "client_id": "mine"})
                r = await h.cc.call("connect.sign_in", {"id": srv["id"]})
                self.assertIn("client_id=mine", r["url"])
                self.assertTrue(h.svc.receiver.busy)
                c = await h.cc.call("connect.cancel_sign_in", {"id": srv["id"]})
                await wait_for(lambda: h.status(srv["id"]) == "needs_sign_in", what="cancelled")
                await wait_for(lambda: not h.svc.receiver.busy and h.svc.receiver._server is None,
                               what="receiver closed")
                self.assertIn(c["status"], ("signing_in", "needs_sign_in"))
        try:
            run(go())
        finally:
            s.stop()

    def test_default_servers_are_added_once(self):
        s = StandIn(mode="oauth").start()

        async def go():
            defaults = [{"id": "mcp-std", "name": "Stand-in", "url": f"{s.base}/mcp", "auth": "oauth", "role": "slack"}]
            async with Home(defaults=defaults) as h:
                await wait_for(lambda: h.status("mcp-std") == "needs_sign_in", what="seeded server")
                self.assertFalse([p for m, p in s.log if p == "/mcp"])   # no tokens: nothing sent to the server
                listed = await h.cc.call("connect.servers")
                self.assertEqual([x["role"] for x in listed["servers"]], ["slack"])
                await h.cc.call("connect.remove", {"id": "mcp-std"})
                await h.stop_iconnect()
                await h.start_iconnect()
                await asyncio.sleep(0.2)
                self.assertEqual((await h.cc.call("connect.servers"))["servers"], [])
        try:
            run(go())
        finally:
            s.stop()


if __name__ == "__main__":
    unittest.main()
