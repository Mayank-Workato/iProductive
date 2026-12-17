"""iConnect reading Slack, Gmail, Google Calendar and Zoom from stand-in servers: the rules in docs/PLAN.md ›
Decisions, read from a cursor, nothing stored twice, and no writing tool ever called."""
from __future__ import annotations

import json
import time
import unittest
import uuid

from iconnect import standin_tools as T
from iconnect.standin import StandIn
from iconnect.sync import parse_gmail, unwrap
from tests.test_iconnect import Home, run


async def add(h: Home, s: StandIn, role: str, name: str) -> str:
    srv = await h.cc.call("connect.add", {"url": s.url, "name": name, "role": role})
    assert srv["status"] == "ready", srv
    return srv["id"]


async def rows(h: Home, table: str, where: dict, limit=500) -> list[dict]:
    return (await h.st.call("store.query", {"table": table, "where": where, "limit": limit}))["rows"]


def meta(row: dict) -> dict:
    m = row.get("metadata_json")
    return json.loads(m) if isinstance(m, str) and m else (m or {})


class SlackTests(unittest.TestCase):
    def test_slack_rules_threads_and_cursor(self):
        tools = T.SlackTools()
        s = StandIn(mode="query", key="k", toolset=tools).start()
        ts = sorted(m["ts"] for ms in tools.msgs.values() for m in ms)
        ts += sorted(m["ts"] for ms in tools.replies.values() for m in ms)
        t = {i: f"{float(x):.6f}" for i, x in enumerate(sorted(ts, key=float), start=1)}

        async def go():
            async with Home() as h:
                sid = await add(h, s, "slack", "Slack")
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                rep = r["servers"][0]["sync"]
                self.assertIsNone(rep["error"], rep)
                got = {m["external_id"]: m for m in await rows(h, "message", {"source": "slack"})}
                want = {f"D1:{t[1]}", f"D1:{t[2]}", f"G1:{t[3]}", f"C1:{t[5]}", f"C1:{t[6]}", f"C1:{t[7]}",
                        f"C1:{t[8]}", f"C1:{t[9]}", f"C2:{t[10]}", f"C2:{t[11]}", f"C3:{t[13]}"}
                self.assertEqual(set(got), want)            # hello all, unrelated chatter, pricing thread left out
                self.assertEqual(rep["new"], len(want))
                review = got[f"C1:{t[7]}"]
                self.assertEqual(review["body"], "@You Test can you review the SOW?")
                self.assertEqual(review["sender_name"], "Alex Kim")
                self.assertIn("mention", meta(review)["why"])
                self.assertEqual(got[f"C1:{t[9]}"]["thread_id"], f"C1:{t[7]}")
                self.assertEqual({k for k, m in got.items() if m["is_from_me"]},
                                 {f"D1:{t[2]}", f"C1:{t[6]}", f"C1:{t[9]}"})
                self.assertIn("here", meta(got[f"C1:{t[5]}"])["why"])
                self.assertIn("channel", meta(got[f"C3:{t[13]}"])["why"])
                th = await rows(h, "thread", {"source": "slack", "external_id": f"C1:{t[7]}"})
                self.assertEqual(th[0]["subject"], "@You Test can you review the SOW?")
                self.assertEqual(th[0]["channel"], "general")
                parties = await rows(h, "message_party", {"message_id": review["id"]})
                self.assertEqual(sorted(p["role"] for p in parties), ["from", "mention"])
                me = await rows(h, "person", {"is_me": 1})
                self.assertEqual(me[0]["slack_id"], "UME")
                self.assertNotIn("post_message", [n for n, _ in tools.calls])

                # Again: nothing new, nothing stored twice.
                c = h.svc.conns[sid]
                for ch in c.sync_state["channels"].values():
                    ch["next_at"] = 0
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertEqual(r["servers"][0]["sync"]["new"], 0)
                self.assertEqual(len(await rows(h, "message", {"source": "slack"})), len(want))

                # New: a DM, and your reply in the lunch thread (found by search, though history shows only roots).
                dm = tools.add("D1", "U2", "Also the SOW please")
                mine = tools.reply("C2", t[10], "UME", "On my way")
                for ch in c.sync_state["channels"].values():
                    ch["next_at"] = 0
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertEqual(r["servers"][0]["sync"]["new"], 2)
                got = {m["external_id"] for m in await rows(h, "message", {"source": "slack"})}
                self.assertTrue({f"D1:{dm}", f"C2:{mine}"} <= got)

                # The cursor survives a restart.
                await h.stop_iconnect()
                await h.start_iconnect()
                from tests.test_iconnect import wait_for
                await wait_for(lambda: h.status(sid) == "ready")
                self.assertTrue(h.svc.conns[sid].sync_state.get("channels"))
        try:
            run(go())
        finally:
            s.stop()


class GmailTests(unittest.TestCase):
    def test_gmail_rules_paging_and_cursor(self):
        tools = T.GmailTools()
        s = StandIn(mode="query", key="k", toolset=tools).start()

        async def go():
            async with Home() as h:
                sid = await add(h, s, "gmail", "Gmail")
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertIsNone(r["servers"][0]["sync"]["error"])
                got = {m["external_id"]: m for m in await rows(h, "message", {"source": "gmail"})}
                self.assertEqual(set(got), {"m1", "m2", "m5", "m6"})   # promotions and social left out; sent kept
                self.assertEqual(got["m5"]["body"], "Issue PROJ-12 was assigned to you.")
                self.assertTrue(got["m2"]["is_from_me"] and got["m6"]["is_from_me"])
                self.assertEqual(got["m6"]["language"], "de")
                self.assertEqual(got["m1"]["thread_id"], got["m2"]["thread_id"])
                roles = sorted((p["role"], p["address"]) for p in await rows(h, "message_party",
                                                                             {"message_id": got["m1"]["id"]}))
                self.assertEqual(roles, [("cc", "priya@acme.com"), ("from", "alex@acme.com"), ("to", "you@example.com")])
                self.assertEqual((await rows(h, "person", {"is_me": 1}))[0]["email"], "you@example.com")
                self.assertEqual(sum(1 for n, _ in tools.calls if n == "get_message"), 4)
                self.assertNotIn("send_draft", [n for n, _ in tools.calls])

                tools.calls.clear()
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertEqual(r["servers"][0]["sync"]["new"], 0)
                self.assertFalse([n for n, _ in tools.calls if n == "get_message"])   # known ids are not fetched

                tools.add(T._gmail("m7", "t1", ["INBOX"], "Alex Kim <alex@acme.com>", tools.ME, "Re: Order form",
                                   "Thanks, received.", time.time()))
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertEqual(r["servers"][0]["sync"]["new"], 1)
        try:
            run(go())
        finally:
            s.stop()

    def test_simplified_gmail_layout(self):
        m = parse_gmail({"id": "x1", "thread_id": "t9", "subject": "Hi", "from": "Ana <ana@x.fr>",
                         "to": ["you@example.com"], "date": "Tue, 15 Dec 2026 10:00:00 +0100",
                         "body": {"html": "<p>Bonjour<br>Ana</p>"}, "labels": "INBOX,CATEGORY_UPDATES"})
        self.assertEqual((m["thread"], m["subject"], m["from"], m["to"]), ("t9", "Hi", [("Ana", "ana@x.fr")],
                                                                            [("", "you@example.com")]))
        self.assertEqual(m["body"], "Bonjour\nAna")
        self.assertEqual(m["labels"], ["INBOX", "CATEGORY_UPDATES"])
        self.assertAlmostEqual(m["sent_at"], 1797325200, delta=1)
        self.assertEqual(unwrap({"content": [{"type": "text", "text": '{"a": 1}'}]}), {"a": 1})
        self.assertEqual(unwrap({"structuredContent": {"b": 2}, "content": []}), {"b": 2})


class CalendarAndZoomTests(unittest.TestCase):
    def test_calendar_events_attendees_and_meeting_match(self):
        tools = T.CalendarTools()
        s = StandIn(mode="query", key="k", toolset=tools).start()

        async def go():
            async with Home() as h:
                await h.st.call("store.put", {"table": "event", "rows": [{
                    "id": "rec1", "kind": "meeting", "source_app": "Zoom", "title": "Zoom call",
                    "started_at": time.time() - 300}]})
                sid = await add(h, s, "calendar", "Google Calendar")
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertIsNone(r["servers"][0]["sync"]["error"])
                evs = {e["external_id"]: e for e in await rows(h, "event", {"kind": "calendar"})}
                self.assertEqual(set(evs), {"ev1", "ev2", "ev3"})
                self.assertTrue(meta(evs["ev3"])["all_day"])
                self.assertEqual(meta(evs["ev2"])["links"], ["https://meet.google.com/abc"])
                att = (await h.st.call("store.attendees", {"event_id": evs["ev1"]["id"]}))["attendees"]
                self.assertEqual(len(att), 3)
                calls = [a for n, a in tools.calls if n.startswith("list_events")]
                self.assertEqual(calls[0]["timeZone"], "Europe/Paris")
                self.assertTrue(calls[0]["singleEvents"])
                rec = (await rows(h, "event", {"id": "rec1"}))[0]
                self.assertEqual(meta(rec)["calendar_event_id"], evs["ev1"]["id"])
                rec_att = (await h.st.call("store.attendees", {"event_id": "rec1"}))["attendees"]
                self.assertEqual(len(rec_att), 3)
        try:
            run(go())
        finally:
            s.stop()

    def test_zoom_participants_and_transcript_after_the_call(self):
        start = time.time() - 3600
        tools = T.ZoomTools(start)
        s = StandIn(mode="query", key="k", toolset=tools).start()

        async def go():
            async with Home() as h:
                await h.st.call("store.put", {"table": "event", "rows": [{
                    "id": "rec2", "kind": "meeting", "source_app": "Zoom", "title": "Zoom call",
                    "started_at": start, "ended_at": time.time() - 600}]})
                sid = await add(h, s, "zoom", "Zoom")
                r = await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertIsNone(r["servers"][0]["sync"]["error"])
                att = (await h.st.call("store.attendees", {"event_id": "rec2"}))["attendees"]
                self.assertEqual(sorted(a["name"] for a in att), ["Alex Kim", "Priya Shah"])   # rejoin counted once
                caps = sorted(await rows(h, "caption", {"event_id": "rec2"}), key=lambda c: c["wall_ms"])
                self.assertEqual([(c["speaker_name"], c["text"]) for c in caps],
                                 [("Alex Kim", "Hello everyone"), ("Priya Shah", "Bonjour, on commence ?")])
                self.assertEqual(caps[0]["kind"], "zoom_transcript")
                self.assertEqual(caps[1]["wall_ms"], int((start + 5.5) * 1000))
                self.assertTrue(meta((await rows(h, "event", {"id": "rec2"}))[0])["zoom"]["found"])
                tools.calls.clear()
                await h.cc.call("connect.sync", {"id": sid}, timeout=60)
                self.assertEqual([n for n, _ in tools.calls], [])     # done once per meeting
        try:
            run(go())
        finally:
            s.stop()


if __name__ == "__main__":
    unittest.main()
