"""iBrain: live suggestions during a call, answers from knowledge servers and your history, accepting and
dismissing, and memory search. The model is the stand-in in ibrain/standin.py (same HTTP endpoints as
llama-server); one test starts the real llama-server with the real embedding model when it is downloaded."""
from __future__ import annotations

import asyncio
import datetime as dt
import json
import os
import tempfile
import time
import unittest
import uuid
from pathlib import Path

from ibrain import llm, prompts
from ibrain.live import LiveCall, due_date, similar
from ibrain.memory import chunk_segments
from ibrain.standin import StandInLlama
from iconnect import knowledge
from iconnect import standin_tools as T
from iconnect.standin import StandIn
from pc_common.channel import Client, Server
from pc_common.paths import Paths
from tests.test_iconnect import PASS, run, wait_for


class BrainHome:
    """iStore (set up, unlocked), stand-ins for iCapture and iParse, a stand-in model, iBrain, and optionally
    iConnect with a stand-in knowledge server."""

    def __init__(self, knowledge_server: StandIn | None = None):
        self.dir = Path(tempfile.mkdtemp(prefix="pcb", dir="/tmp"))
        self.paths = Paths(self.dir)
        (self.dir / "settings").mkdir(parents=True)
        (self.dir / "settings" / "ibrain.json").write_text(json.dumps({"me_name": "Sam"}))
        self.kb = knowledge_server
        self.events: list[dict] = []
        self.cycles: list[dict] = []

    async def __aenter__(self):
        from istore.service import IStoreService
        self.model = StandInLlama().start()
        self._env = {k: os.environ.get(k) for k in ("PC_BRAIN_CHAT_URL", "PC_BRAIN_EMBED_URL")}
        os.environ["PC_BRAIN_CHAT_URL"] = os.environ["PC_BRAIN_EMBED_URL"] = self.model.url
        self.istore = IStoreService(self.paths, argon2={"memory_kib": 8192, "iterations": 1, "lanes": 1})
        self.istore_task = asyncio.create_task(self.istore.run())
        self.st = await Client("istore", self.paths).connect()
        await self.st.call("store.setup", {"passphrase": PASS})
        self.capture = Server("icapture", self.paths)
        self.capture.handle("call.status", self._call_status)
        await self.capture.start()
        self.parse = Server("iparse", self.paths)
        await self.parse.start()
        if self.kb:
            from iconnect.service import IConnectService
            self.ic = IConnectService(self.paths, defaults=[])
            self.ic_task = asyncio.create_task(self.ic.run())
            self.cc = await Client("iconnect", self.paths).connect()
            await wait_for(lambda: self.ic.store_state == "unlocked", what="iConnect unlocked")
            srv = await self.cc.call("connect.add", {"url": self.kb.url, "name": "Docs", "role": "knowledge"})
            assert srv["status"] == "ready", srv
        from ibrain.service import IBrainService
        self.svc = IBrainService(self.paths)
        self.task = asyncio.create_task(self.svc.run())
        self.bc = await Client("ibrain", self.paths).connect()
        await self.bc.subscribe("brain.suggestion", lambda b, p: self.events.append(b))
        await self.bc.subscribe("brain.cycle", lambda b, p: self.cycles.append(b))
        await wait_for(lambda: self.svc.store_state == "unlocked", what="iBrain to see the unlocked store")
        return self

    async def _call_status(self, body, payload):
        return {"active": False, "call": None}

    async def __aexit__(self, *exc):
        await self.bc.close()
        await self.svc.stop()
        await self.task
        if self.kb:
            await self.cc.close()
            await self.ic.stop()
            await self.ic_task
        await self.capture.close()
        await self.parse.close()
        await self.st.close()
        await self.istore.stop()
        await self.istore_task
        self.model.stop()
        for k, v in self._env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

    async def put(self, table, rows, **kw):
        return await self.st.call("store.put", {"table": table, "rows": rows, **kw})

    async def rows(self, table, where=None, limit=500):
        return (await self.st.call("store.query", {"table": table, "where": where or {}, "limit": limit}))["rows"]

    async def meeting(self, title="Acme weekly", attendees=("Alex Kim",), started=None) -> str:
        eid = str(uuid.uuid4())
        started = started or time.time() - 600
        await self.put("event", [{"id": eid, "kind": "meeting", "source_app": "Zoom", "title": title, "started_at": started,
                                  "processing_state": "recording", "scheduled_end": started + 1800}])
        await self.st.call("store.set_attendees", {"event_id": eid, "source": "calendar", "attendees": [
            {"name": n, "email": n.split()[0].lower() + "@acme.example"} for n in attendees]})
        return eid

    def start_call(self, eid: str, started_ms: int):
        self.capture.publish("call", {"state": "started", "event_id": eid, "app": "Zoom", "title": "Acme weekly",
                                      "started_ms": started_ms})

    def line(self, eid: str, started_ms: int, t: float, speaker: str, text: str, stage="live_final",
             lid: str | None = None, language="en"):
        lid = lid or str(uuid.uuid4())
        self.parse.publish("transcript", {
            "event_id": eid, "id": lid, "track": "mic" if speaker == "You" else "system",
            "speaker": None if speaker == "You" else speaker, "start": t, "end": t + 3, "text": text, "stage": stage,
            "final": stage != "partial", "language": language, "engine": "apple", "wall_ms": started_ms + int(t * 1000)})
        return lid


class PieceTests(unittest.TestCase):
    def test_deadlines(self):
        now = dt.datetime(2026, 12, 15, 10).timestamp()   # a Tuesday
        day = lambda t: dt.datetime.fromtimestamp(due_date(t, now)).strftime("%a %m-%d") if due_date(t, now) else None
        self.assertEqual(day("by Friday"), "Fri 12-18")
        self.assertEqual(day("next Friday"), "Fri 12-25")
        self.assertEqual(day("tomorrow"), "Wed 12-16")
        self.assertEqual(day("demain"), "Wed 12-16")
        self.assertEqual(day("bis Freitag"), "Fri 12-18")
        self.assertEqual(day("March 3"), "Wed 03-03")
        self.assertEqual(day("3 mars"), "Wed 03-03")
        self.assertEqual(day("end of month"), "Thu 12-31")
        self.assertIsNone(day("soon"))
        self.assertIsNone(day(""))

    def test_repeats(self):
        self.assertTrue(similar("Send the pricing deck to Anna", "send Anna the pricing deck"))
        self.assertTrue(similar("Share the SSO setup guide", "Share SSO setup guide with Alex"))
        self.assertFalse(similar("Send the pricing deck", "Book a follow-up call"))

    def test_live_call_lines(self):
        c = LiveCall("e1", started_ms=1_000_000)
        c.add({"id": "a", "stage": "partial", "text": "hel", "start": 0})
        self.assertEqual(c.lines, {})
        c.add({"id": "a", "stage": "live_final", "text": "Hello there", "start": 0, "end": 2, "track": "mic",
               "wall_ms": 1_000_000})
        c.add({"id": "b", "stage": "live_final", "text": "Hi", "start": 3, "end": 4, "track": "system",
               "speaker": "Alex", "wall_ms": 1_003_000})
        c.add({"id": "b", "stage": "final", "text": "Hi Sam", "start": 3, "end": 4, "track": "system",
               "speaker": "Alex", "wall_ms": 1_003_000})
        lines, new_from = c.window(180)
        self.assertEqual([(x["speaker"], x["text"]) for x in lines], [("You", "Hello there"), ("Alex", "Hi Sam")])
        self.assertEqual(new_from, 0)
        c.mark_covered(lines)
        self.assertFalse(c.has_new())
        c.add({"id": "c", "stage": "live_final", "text": "Shall we start?", "start": 10, "end": 12,
               "track": "system", "wall_ms": 1_010_000})
        lines, new_from = c.window(180)
        self.assertEqual(new_from, 2)
        self.assertEqual(lines[2]["speaker"], "Them")
        c.add({"id": "c", "withdrawn": True})
        self.assertFalse(c.has_new())

    def test_meeting_chunks_prefer_after_call_lines(self):
        segs = [{"id": f"s{i}", "start_time": i * 10.0, "end_time": i * 10 + 8, "text": f"line {i}", "track": "mic",
                 "engine": "apple"} for i in range(10)]
        self.assertEqual([c["first_id"] for c in chunk_segments(segs)], ["s0", "s5"])
        after = segs + [{"id": "w0", "start_time": 0, "end_time": 5, "text": "better", "speaker": "Alex",
                         "engine": "whisper-after"}]
        self.assertEqual(chunk_segments(after), [{"first_id": "w0", "ids": ["w0"], "start": 0, "end": 5,
                                                  "text": "Alex: better"}])

    def test_knowledge_arguments_and_snippets(self):
        tool = {"name": "search_kb", "inputSchema": {"type": "object", "properties": {
            "search_text": {"type": "string"}, "top_k": {"type": "integer"}}, "required": ["search_text"]}}
        self.assertEqual(knowledge.arguments(tool, {}, "sso providers", 3), {"search_text": "sso providers", "top_k": 3})
        tools = [{"name": "upload_doc"}, {"name": "get_page"}, tool]
        self.assertEqual(knowledge.search_tool(tools, {})["name"], "search_kb")
        res = {"content": [{"type": "text", "text": json.dumps({"data": {"items": [
            {"name": "SSO", "content": "<p>SAML and <b>OIDC</b></p>", "webViewLink": "https://x"}]}})}]}
        self.assertEqual(knowledge.snippets(res, "Docs", 3),
                         [{"source": "Docs", "title": "SSO", "url": "https://x", "text": "SAML and OIDC"}])
        self.assertEqual(knowledge.redact("account 12345678 for Acme",
                                          [{"pattern": r"\d{8}", "is_regex": 1}, {"pattern": "acme"}]),
                         "account [redacted] for [redacted]")

    def test_prompt_marks_new_lines_and_repeats(self):
        lines = [{"t": 5, "speaker": "You", "text": "Hello"}, {"t": 65, "speaker": "Alex", "text": "Price?"}]
        m = prompts.live_messages("Sam", {"title": "Weekly", "attendees": ["Alex Kim"]}, lines, 1,
                                  ["Open item: X"], ["Send deck"])
        u = m[1]["content"]
        self.assertIn("Earlier in the call:\n[00:05] You: Hello", u)
        self.assertIn("NEW lines:\n[01:05] Alex: Price?", u)
        self.assertIn("Already suggested:\n- Send deck", u)
        self.assertIn("Sam", m[0]["content"])


class LiveTests(unittest.TestCase):
    def test_call_suggestions_answers_and_actions(self):
        kb_tools = T.KnowledgeTools()
        kb = StandIn(mode="query", key="k", toolset=kb_tools).start()

        async def go():
            async with BrainHome(knowledge_server=kb) as h:
                eid = await h.meeting(attendees=("Alex Kim", "Priya Shah"))
                await h.put("action_item", [{"id": "old1", "text": "Send Alex the security questionnaire",
                                             "owner_name": "Sam", "status": "open", "created_at": time.time() - 86400,
                                             "updated_at": time.time() - 86400}])
                # Alex is not the owner but the item mentions nobody in owner; add one Alex owns.
                await h.put("action_item", [{"id": "old2", "text": "Confirm the renewal budget", "owner_name": "Alex Kim",
                                             "status": "open", "created_at": time.time() - 3600,
                                             "updated_at": time.time() - 3600}])
                t0 = int(time.time() * 1000) - 120_000
                h.start_call(eid, t0)
                await wait_for(lambda: eid in h.svc.calls, what="the call")
                await wait_for(lambda: h.svc.calls[eid].meeting.get("attendees"), what="meeting info")
                h.svc.settings["interval_s"] = 300      # cycles run when the test asks
                h.svc.calls[eid].last_cycle_s = time.monotonic()
                h.line(eid, t0, 5, "You", "Thanks for joining, let's look at the rollout.")
                h.line(eid, t0, 20, "You", "I'll send the pricing deck by Friday.")
                h.line(eid, t0, 30, "Alex Kim", "Could you share the setup guide for SSO with Priya?")
                h.line(eid, t0, 40, "Alex Kim", "Which identity providers does single sign-on support?")
                await wait_for(lambda: len(h.svc.calls[eid].lines) == 4, what="lines")

                made = (await h.bc.call("brain.cycle", {"event_id": eid}, timeout=30))["suggestions"]
                kinds = sorted(s["kind"] for s in made)
                self.assertEqual(kinds, ["action_item", "action_item", "answer"], made)
                deck = next(s for s in made if "pricing deck" in s["text"])
                self.assertEqual(deck["detail"]["direction"], "mine")
                self.assertEqual(dt.datetime.fromtimestamp(deck["detail"]["due_date"]).weekday(), 4)
                ans = next(s for s in made if s["kind"] == "answer")
                self.assertIn("SAML", ans["text"])
                self.assertEqual(ans["detail"]["snippets"][0]["source"], "Docs")
                # Context: Alex's open item reached the prompt; the transcript did not reach the knowledge server.
                live_prompt = h.model.chats()[0]["messages"][1]["content"]
                self.assertIn("Open item: Confirm the renewal budget (owner Alex Kim)", live_prompt)
                self.assertNotIn("security questionnaire", live_prompt)
                q = [a for n, a in kb_tools.calls if n == "search_knowledge_base"]
                self.assertEqual(len(q), 1)
                self.assertNotIn("Alex", q[0]["query"])
                out = (await h.cc.call("connect.outbound", {}))["rows"]
                self.assertEqual([(r["app"], r["kind"]) for r in out], [("ibrain", "search")])
                self.assertEqual(out[0]["summary"], "Docs: " + q[0]["query"])
                # Stored and sent.
                stored = await h.rows("suggestion", {"event_id": eid})
                self.assertEqual(len(stored), 3)
                await wait_for(lambda: len(h.events) == 3, what="suggestion events")

                # Nothing new: no model call. A repeat of the deck promise: no second suggestion.
                n = len(h.model.chats())
                self.assertEqual((await h.bc.call("brain.cycle", {"event_id": eid}))["suggestions"], [])
                self.assertEqual(len(h.model.chats()), n)
                h.line(eid, t0, 60, "You", "So yes, I'll send the pricing deck by Friday.")
                await wait_for(lambda: len(h.svc.calls[eid].lines) == 5, what="line 5")
                self.assertEqual((await h.bc.call("brain.cycle", {"event_id": eid}))["suggestions"], [])
                self.assertIn("Already suggested:\n- Send the pricing deck by Friday", h.model.chats()[-1]["messages"][1]["content"])

                # Accept the SSO item with a new owner and deadline; dismiss the deck.
                sso = next(s for s in made if "SSO" in s["text"])
                r = await h.bc.call("brain.act", {"id": sso["id"], "action": "accept", "due": "tomorrow",
                                                  "text": "Share the SSO setup guide with Priya"})
                item = r["action_item"]
                self.assertEqual(r["suggestion"]["status"], "accepted")
                self.assertEqual(item["owner_name"], "Sam")
                self.assertEqual(item["source_event_id"], eid)
                stored_item = (await h.st.call("store.get", {"table": "action_item", "id": item["id"]}))["row"]
                self.assertEqual(stored_item["text"], "Share the SSO setup guide with Priya")
                self.assertEqual(stored_item["status"], "open")
                self.assertAlmostEqual(stored_item["due_date"], due_date("tomorrow"), delta=1)
                r = await h.bc.call("brain.act", {"id": deck["id"], "action": "dismiss"})
                self.assertEqual(r["suggestion"]["status"], "dismissed")
                self.assertIsNone(r["action_item"])
                r = await h.bc.call("brain.act", {"id": sso["id"], "action": "dismiss"})
                self.assertEqual((await h.st.call("store.get", {"table": "action_item", "id": item["id"]}))["row"]["status"],
                                 "dismissed")

                # The call ends; its suggestions stay readable.
                h.capture.publish("call", {"state": "ended", "event_id": eid})
                await wait_for(lambda: eid not in h.svc.calls, what="call end")
                got = (await h.bc.call("brain.suggestions", {"event_id": eid}))["suggestions"]
                self.assertEqual({s["status"] for s in got}, {"new", "dismissed"})
                self.assertEqual(next(s for s in got if s["id"] == sso["id"])["detail"]["action_item_id"], item["id"])
        try:
            run(go())
        finally:
            kb.stop()

    def test_loop_runs_by_itself_and_works_while_locked(self):
        async def go():
            async with BrainHome() as h:
                eid = await h.meeting()
                t0 = int(time.time() * 1000)
                h.start_call(eid, t0)
                await wait_for(lambda: eid in h.svc.calls, what="the call")
                await h.st.call("store.lock")
                await wait_for(lambda: h.svc.store_state == "locked", what="locked")
                h.line(eid, t0, 3, "Priya Shah", "We'll draft the statement of work by Monday.")
                await wait_for(lambda: h.cycles, timeout=10, what="a cycle")
                self.assertIsNone(h.cycles[0]["error"])
                self.assertEqual(h.cycles[0]["made"], 1)
                got = (await h.bc.call("brain.suggestions", {"event_id": eid}))["suggestions"]
                self.assertEqual(got[0]["detail"]["owner"], "Priya Shah")
                self.assertEqual(got[0]["detail"]["direction"], "theirs")
                # Spooled while locked; stored once unlocked.
                await h.st.call("store.unlock", {"passphrase": PASS})
                self.assertEqual(len(await h.rows("suggestion", {"event_id": eid})), 1)
        run(go())


class MemoryTests(unittest.TestCase):
    def test_index_search_and_ask(self):
        async def go():
            async with BrainHome() as h:
                now = time.time()
                await h.put("message", [
                    {"id": "m1", "source": "slack", "external_id": "C1:1", "sender_name": "Alex Kim",
                     "body": "The renewal for Acme is due on March 3rd, budget approved.", "sent_at": now - 7200},
                    {"id": "m2", "source": "gmail", "external_id": "g1", "sender_name": "Priya Shah",
                     "subject": "Lunch", "body": "Tacos on Thursday?", "sent_at": now - 3600}])
                eid = str(uuid.uuid4())
                await h.put("event", [{"id": eid, "kind": "meeting", "source_app": "Zoom", "title": "Kickoff", "started_at": now - 86400,
                                       "ended_at": now - 82800, "processing_state": "transcribed"}])
                await h.put("transcript_segment", [
                    {"id": f"{eid}-{i}", "event_id": eid, "start_time": i * 10.0, "end_time": i * 10 + 8,
                     "text": t, "track": "system", "speaker": "Jonas", "is_final": 1, "created_at": now}
                    for i, t in enumerate(["Welcome to the kickoff.", "Data residency must stay in Frankfurt.",
                                           "We need the EU region for the pilot."])])
                await h.put("note", [{"id": "n1", "text": "Ask Jonas about Frankfurt hosting costs",
                                      "created_at": now}])
                r = await h.bc.call("brain.index", {}, timeout=30)
                self.assertEqual(r["indexed"], 4)   # 2 messages, 1 note, 1 meeting chunk
                self.assertEqual((await h.bc.call("brain.index", {}))["indexed"], 0)
                emb = await h.rows("embedding")
                self.assertEqual({(e["owner_kind"], e["dim"]) for e in emb},
                                 {("message", 768), ("note", 768), ("segment", 768)})

                hits = (await h.bc.call("brain.search", {"query": "Acme renewal budget"}))["hits"]
                self.assertEqual(hits[0]["id"], "m1")
                self.assertEqual(hits[0]["title"], "slack message")
                hits = (await h.bc.call("brain.search", {"query": "Frankfurt residency", "kinds": ["segment"]}))["hits"]
                self.assertEqual(hits[0]["kind"], "segment")
                self.assertIn("Jonas: Data residency must stay in Frankfurt.", hits[0]["text"])
                self.assertEqual(hits[0]["title"], "Kickoff")

                r = await h.bc.call("brain.ask", {"question": "When is the Acme renewal due?"}, timeout=30)
                self.assertTrue(r["answer"])
                self.assertEqual(r["sources"][0]["ref"]["id"], "m1")
        run(go())


class ModelTests(unittest.TestCase):
    def test_settings_and_models(self):
        async def go():
            async with BrainHome() as h:
                m = await h.bc.call("brain.models")
                self.assertEqual([x["key"] for x in m["chat"]], ["qwen3.5-9b", "gemma-4-12b"])
                s = await h.bc.call("settings.set", {"model": "gemma-4-12b", "interval_s": 20})
                self.assertEqual((s["model"], s["interval_s"]), ("gemma-4-12b", 20))
                self.assertEqual(h.svc.chat.key, "gemma-4-12b")
                for bad in ({"model": "gpt"}, {"interval_s": 1}, {"nope": 1}):
                    with self.assertRaises(Exception):
                        await h.bc.call("settings.set", bad)
                st = await h.bc.call("brain.status")
                self.assertTrue(st["models"]["chat"]["installed"])
        run(go())

    @unittest.skipUnless(llm.find_binary() and llm.model_file(Path("/nonexistent"),
                                                              llm.EMBED_MODELS["embeddinggemma-2"]["file"]).exists(),
                         "llama-server or EmbeddingGemma not on this Mac")
    def test_real_embedding_server(self):
        async def go():
            base = Path(tempfile.mkdtemp(prefix="pcl", dir="/tmp"))
            saved = os.environ.pop("PC_BRAIN_EMBED_URL", None)
            s = llm.LlamaServer(base, "embed", "embeddinggemma-2")
            try:
                v = await s.embed(["task: search result | query: renewal date",
                                   "title: none | text: The renewal is due on March 3rd.",
                                   "title: none | text: Tacos on Thursday?"])
                self.assertEqual(len(v[0]), 768)
                dotp = lambda a, b: sum(x * y for x, y in zip(a, b))
                self.assertGreater(dotp(v[0], v[1]), dotp(v[0], v[2]))
                pid = s.proc.pid
                self.assertEqual(s._read_pids(), [pid])
            finally:
                s.stop()
                if saved is not None:
                    os.environ["PC_BRAIN_EMBED_URL"] = saved
            self.assertEqual(s._read_pids(), [])
        run(go())
