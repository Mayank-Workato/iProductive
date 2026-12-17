"""Drafts: iConnect turns an approved draft into a Gmail or Slack draft or an attendee-free calendar entry,
with draft tools only (never send, post, schedule, forward or invite), and logs it before it leaves."""
from __future__ import annotations

import json
import time
import unittest
import uuid

from iconnect import drafts
from iconnect import standin_tools as T
from iconnect.standin import StandIn
from pc_common.channel import ChannelError
from tests.test_ibrain import BrainHome
from tests.test_iconnect import Home, run


def draft_row(kind: str, body: str, status="proposed", **kw) -> dict:
    now = time.time()
    return {"id": str(uuid.uuid4()), "kind": kind, "status": status, "body": body, "created_at": now,
            "updated_at": now, "recipients_json": json.dumps(kw.pop("recipients", [])),
            "detail_json": json.dumps(kw.pop("detail", {})), **kw}


async def put(h: Home, row: dict) -> None:
    await h.st.call("store.put", {"table": "draft", "rows": [row]})


async def get(h: Home, did: str) -> dict:
    return (await h.st.call("store.get", {"table": "draft", "id": did}))["row"]


async def outbound(h: Home) -> list[dict]:
    return (await h.st.call("store.query", {"table": "outbound", "limit": 50}))["rows"]


class PieceTests(unittest.TestCase):
    def test_only_draft_tools(self):
        for name in ("create_draft", "create_reply_draft", "create_message_draft", "gmail_create_draft"):
            self.assertTrue(drafts.safe(name, "email" if "message" not in name else "slack"), name)
        for name in ("send_draft", "create_and_send_draft", "post_message", "schedule_message", "forward",
                     "draft_and_post", "delete_draft", "update_draft", "share_draft", "create_message"):
            self.assertFalse(drafts.safe(name, "email"), name)
            self.assertFalse(drafts.safe(name, "slack"), name)
        self.assertTrue(drafts.safe("create_default_event_Google_Calendar_", "calendar"))
        self.assertTrue(drafts.safe("create_event", "calendar"))
        for name in ("add_attendees_to_event_Google_Calendar_", "update_default_event_Google_Calendar_",
                     "create_draft", "create_event_and_invite", "delete_event"):
            self.assertFalse(drafts.safe(name, "calendar"), name)

    def test_pick_tool(self):
        tools = [{"name": n} for n in ("send_draft", "create_draft", "create_reply_draft", "post_message",
                                         "create_message_draft", "create_focus_time_event_Google_Calendar_",
                                         "create_default_event_Google_Calendar_")]
        self.assertEqual(drafts.pick_tool(tools, "email")["name"], "create_draft")
        self.assertEqual(drafts.pick_tool(tools, "email", reply=True)["name"], "create_reply_draft")
        self.assertEqual(drafts.pick_tool(tools, "slack")["name"], "create_message_draft")
        self.assertEqual(drafts.pick_tool(tools, "calendar")["name"], "create_default_event_Google_Calendar_")
        self.assertIsNone(drafts.pick_tool([{"name": "send_draft"}, {"name": "post_message"}], "email"))

    def test_arguments(self):
        gm = {t["name"]: t for t in T.GmailTools().tools()}
        d = {"kind": "email", "recipients": ["alex@acme.com"], "subject": "Next steps", "body": "Hi Alex",
             "detail": {"cc": ["priya@acme.com"]}}
        self.assertEqual(drafts.arguments(gm["create_draft"], d),
                         {"to": ["alex@acme.com"], "cc": ["priya@acme.com"], "subject": "Next steps",
                          "body": "Hi Alex"})
        r = {**d, "detail": {"reply_to": {"message_id": "m1", "thread_id": "t1"}}}
        self.assertEqual(drafts.arguments(gm["create_reply_draft"], r),
                         {"message_id": "m1", "thread_id": "t1", "body": "Hi Alex"})
        with self.assertRaises(drafts.DraftError):
            drafts.arguments(gm["create_draft"], {**d, "recipients": []})
        with self.assertRaises(drafts.DraftError):      # the tool needs message_id; a new email has none
            drafts.arguments(gm["create_reply_draft"], d)

        sl = {t["name"]: t for t in T.SlackTools().tools()}["create_message_draft"]
        self.assertEqual(drafts.arguments(sl, {"kind": "slack", "recipients": [], "body": "Done",
                                               "detail": {"channel": "D1", "thread_ts": "1.2"}}),
                         {"channel_id": "D1", "thread_ts": "1.2", "text": "Done"})
        with self.assertRaises(drafts.DraftError):
            drafts.arguments(sl, {"kind": "slack", "recipients": [], "body": "x", "detail": {}})

        cal = {t["name"]: t for t in T.CalendarTools().tools()}["create_default_event_Google_Calendar_"]
        start = time.time() + 86400
        a = drafts.arguments(cal, {"kind": "calendar", "recipients": ["alex@acme.com"], "subject": "Send SOW",
                                   "body": "From the Acme call", "detail": {"start": start, "end": start + 1800,
                                                                            "time_zone": "Europe/Paris"}})
        self.assertEqual(a["summary"], "Send SOW")
        self.assertEqual(a["start"]["timeZone"], "Europe/Paris")
        self.assertIn("T", a["start"]["dateTime"])
        self.assertNotIn("attendees", a)                 # never invitations, even with recipients
        with self.assertRaises(drafts.DraftError):
            drafts.arguments(cal, {"kind": "calendar", "body": "x", "detail": {}})

        plain = drafts.arguments({"name": "create_draft"}, d)  # no schema: the plain names
        self.assertEqual(plain["to"], ["alex@acme.com"])

    def test_result_id(self):
        self.assertEqual(drafts.result_id(T._ok({"id": "r-1", "message": {"id": "m"}})), "r-1")
        self.assertEqual(drafts.result_id(T._ok({"ok": True, "draft": {"id": "Dr1"}})), "Dr1")
        self.assertEqual(drafts.result_id({"content": [{"type": "text", "text": "Created draft id: abc123"}]}),
                         "abc123")
        self.assertIsNone(drafts.result_id({"content": []}))


class ServiceTests(unittest.TestCase):
    def test_email_needs_approval_and_is_never_sent(self):
        tools = T.GmailTools()
        s = StandIn(mode="query", key="k", toolset=tools).start()

        async def go():
            async with Home() as h:
                sid = (await h.cc.call("connect.add", {"url": s.url, "name": "Gmail", "role": "gmail"}))["id"]
                row = draft_row("email", "Hi Alex, here are the next steps.", subject="Next steps",
                                recipients=["alex@acme.com"])
                await put(h, row)
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.draft", {"draft_id": row["id"]})
                self.assertEqual(e.exception.code, "forbidden")
                self.assertEqual(tools.created, [])
                self.assertEqual([o for o in await outbound(h) if o["kind"] == "draft"], [])

                await put(h, {"id": row["id"], "status": "approved", "updated_at": time.time()})
                r = await h.cc.call("connect.draft", {"draft_id": row["id"], "app": "ishow"})
                self.assertEqual((r["status"], r["tool"], r["external_id"]), ("created", "create_draft", "r-1"))
                self.assertEqual(tools.created[0]["to"], ["alex@acme.com"])
                got = await get(h, row["id"])
                self.assertEqual((got["status"], got["external_id"], got["source_id"]), ("created", "r-1", sid))
                logged = [o for o in await outbound(h) if o["kind"] == "draft"]
                self.assertEqual(len(logged), 1)
                self.assertIn("email draft", logged[0]["summary"])
                self.assertEqual(logged[0]["app"], "ishow")

                # Again: no longer approved, so nothing more is made.
                with self.assertRaises(ChannelError):
                    await h.cc.call("connect.draft", {"draft_id": row["id"]})

                # A reply goes into the thread with the reply tool.
                rep = draft_row("email", "Merci, Alex.", status="approved",
                                detail={"reply_to": {"message_id": "m1", "thread_id": "t1"}})
                await put(h, rep)
                r = await h.cc.call("connect.draft", {"draft_id": rep["id"]})
                self.assertEqual(r["tool"], "create_reply_draft")

                # Refused by the server: failed, with its words.
                bad = draft_row("email", "x", status="approved", detail={"reply_to": {"message_id": "nope"}})
                await put(h, bad)
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.draft", {"draft_id": bad["id"]})
                self.assertEqual(e.exception.code, "unavailable")
                got = await get(h, bad["id"])
                self.assertEqual(got["status"], "failed")
                self.assertIn("not found", got["error"])

                # Denied by you: that server is not used.
                await h.cc.call("connect.update", {"id": sid, "deny_tools": ["create_draft"]})
                d2 = draft_row("email", "y", status="approved", recipients=["a@b.c"])
                await put(h, d2)
                with self.assertRaises(ChannelError) as e:
                    await h.cc.call("connect.draft", {"draft_id": d2["id"]})
                self.assertEqual(e.exception.code, "unavailable")
        try:
            run(go())
        finally:
            s.stop()
        called = [n for n, _ in tools.calls]
        self.assertNotIn("send_draft", called)
        self.assertNotIn("forward", called)

    def test_slack_and_calendar(self):
        slack, cal = T.SlackTools(), T.CalendarTools()
        s1 = StandIn(mode="query", key="k", toolset=slack).start()
        s2 = StandIn(mode="query", key="k", toolset=cal).start()

        async def go():
            async with Home() as h:
                await h.cc.call("connect.add", {"url": s1.url, "name": "Slack", "role": "slack"})
                await h.cc.call("connect.add", {"url": s2.url, "name": "Calendar", "role": "calendar"})
                sd = draft_row("slack", "Sent the SOW.", status="approved",
                               detail={"channel": "D1", "thread_ts": "1700000000.000100"})
                await put(h, sd)
                r = await h.cc.call("connect.draft", {"draft_id": sd["id"]})
                self.assertEqual((r["tool"], r["external_id"]), ("create_message_draft", "Dr1"))
                self.assertEqual(slack.created[0]["channel_id"], "D1")

                start = time.time() + 86400
                cd = draft_row("calendar", "Send the SOW to Acme", status="approved", subject="Send SOW",
                               recipients=["alex@acme.com"], detail={"start": start, "end": start + 1800})
                await put(h, cd)
                r = await h.cc.call("connect.draft", {"draft_id": cd["id"]})
                self.assertEqual(r["tool"], "create_default_event_Google_Calendar_")
                self.assertNotIn("attendees", cal.created[0])
                kinds = sorted(o["kind"] for o in await outbound(h) if o["kind"] in ("draft", "calendar"))
                self.assertEqual(kinds, ["calendar", "draft"])
        try:
            run(go())
        finally:
            s1.stop()
            s2.stop()
        self.assertFalse({"post_message", "schedule_message"} & {n for n, _ in slack.calls})
        self.assertFalse({"add_attendees_to_event_Google_Calendar_", "delete_event_Google_Calendar_"}
                         & {n for n, _ in cal.calls})


class BrainTests(unittest.TestCase):
    """iBrain proposes drafts and keeps them until you approve one in iShow."""

    async def _me(self, h, domain="mycorp.example"):
        await h.put("person", [{"id": "me", "name": "Sam Lee", "email": f"sam@{domain}", "is_me": 1,
                                "created_at": time.time()}])

    def test_follow_up_after_a_customer_call(self):
        from tests.test_insights import stored_meeting

        async def go():
            async with BrainHome() as h:
                await self._me(h)
                eid = await stored_meeting(h)
                await h.svc._after_call(eid)                  # notes, coaching, then the proposed follow-up
                ds = (await h.bc.call("brain.drafts", {"event_id": eid}))["drafts"]
                self.assertEqual(len(ds), 1)
                d = ds[0]
                self.assertEqual((d["kind"], d["status"], d["recipients"]), ("email", "proposed", ["alex@acme.example"]))
                self.assertTrue(d["body"].startswith("Hi Alex"))
                self.assertIn("Acme rollout", d["subject"])
                self.assertEqual((await h.bc.call("brain.drafts", {}))["counts"]["proposed"], 1)

                # Proposed again: the same draft, rewritten; once discarded it stays discarded.
                again = await h.bc.call("brain.propose", {"kind": "follow_up", "event_id": eid})
                self.assertEqual(again["id"], d["id"])
                ed = await h.bc.call("brain.draft", {"id": d["id"], "action": "edit", "body": "Hi Alex, thanks!",
                                                     "recipients": ["alex@acme.example", "priya@acme.example"]})
                self.assertEqual((ed["body"], ed["recipients"][1]), ("Hi Alex, thanks!", "priya@acme.example"))
                with self.assertRaises(ChannelError):
                    await h.bc.call("brain.draft", {"id": d["id"], "action": "edit", "body": "  "})
                with self.assertRaises(ChannelError):
                    await h.bc.call("brain.draft", {"id": d["id"], "action": "edit", "recipients": "alex"})

                # Approved with no iConnect running: failed, with the reason, and can be tried again.
                r = await h.bc.call("brain.draft", {"id": d["id"], "action": "approve"})
                self.assertEqual(r["status"], "failed")
                self.assertTrue(r["error"])
                self.assertIsNotNone(r["approved_at"])

                dis = await h.bc.call("brain.draft", {"id": d["id"], "action": "discard"})
                self.assertEqual(dis["status"], "discarded")
                with self.assertRaises(ChannelError) as e:
                    await h.bc.call("brain.draft", {"id": d["id"], "action": "approve"})
                self.assertEqual(e.exception.code, "conflict")
                kept = await h.bc.call("brain.propose", {"kind": "follow_up", "event_id": eid})
                self.assertEqual(kept["status"], "discarded")  # not proposed again behind your back
        run(go())

    def test_no_follow_up_after_an_internal_call(self):
        async def go():
            async with BrainHome() as h:
                await self._me(h, domain="acme.example")       # Alex is a colleague
                from tests.test_insights import stored_meeting
                eid = await stored_meeting(h)
                await h.svc._after_call(eid)
                self.assertEqual((await h.bc.call("brain.drafts", {}))["drafts"], [])
                with self.assertRaises(ChannelError) as e:
                    await h.bc.call("brain.propose", {"kind": "follow_up", "event_id": eid})
                self.assertEqual(e.exception.code, "not_found")
        run(go())

    def test_replies_and_calendar_entries(self):
        async def go():
            async with BrainHome() as h:
                await self._me(h)
                now = time.time()
                g = {"id": str(uuid.uuid4()), "source": "gmail", "external_id": "m1", "thread_id": "t1",
                     "sender_name": "Alex Kim", "subject": "Order form", "body": "Can you send the order form?",
                     "sent_at": now - 600, "is_from_me": 0, "metadata_json": {"labels": ["INBOX"]}}
                await h.put("message", [g])
                await h.put("message_party", [{"message_id": g["id"], "role": "from", "address": "alex@acme.example",
                                               "name": "Alex Kim"}])
                d = await h.bc.call("brain.propose", {"kind": "reply", "message_id": g["id"]})
                self.assertEqual((d["kind"], d["subject"], d["recipients"]), ("email", "Re: Order form",
                                                                              ["alex@acme.example"]))
                self.assertEqual(d["detail"]["reply_to"], {"message_id": "m1", "thread_id": "t1"})
                self.assertIn("come back", d["body"])

                sl = {"id": str(uuid.uuid4()), "source": "slack", "external_id": "C1:1700000000.000100",
                      "thread_id": "C1:1700000000.000100", "sender_name": "Priya", "body": "@Sam can you review?",
                      "sent_at": now - 300, "is_from_me": 0,
                      "metadata_json": {"channel_id": "C1", "channel": "general", "channel_type": "channel",
                                        "ts": "1700000000.000100", "thread_ts": None, "why": ["mention"]}}
                dm = {**sl, "id": str(uuid.uuid4()), "external_id": "D1:1700000001.000100", "thread_id": None,
                      "metadata_json": {"channel_id": "D1", "channel_type": "im", "ts": "1700000001.000100",
                                        "why": ["im"]}}
                await h.put("message", [sl, dm])
                a = await h.bc.call("brain.propose", {"kind": "reply", "message_id": sl["id"]})
                self.assertEqual((a["kind"], a["detail"]["channel"], a["detail"]["thread_ts"]),
                                 ("slack", "C1", "1700000000.000100"))
                b = await h.bc.call("brain.propose", {"kind": "reply", "message_id": dm["id"]})
                self.assertIsNone(b["detail"]["thread_ts"])    # a direct message is answered in place

                due = now + 2 * 86400
                await h.put("action_item", [{"id": "i1", "text": "Send the SOW to Acme", "status": "open",
                                             "direction": "mine", "owner_name": "Sam", "due_date": due,
                                             "created_at": now, "updated_at": now}])
                c = await h.bc.call("brain.propose", {"kind": "calendar", "item_id": "i1"})
                self.assertEqual((c["kind"], c["recipients"], c["subject"]), ("calendar", [], "Send the SOW to Acme"))
                self.assertAlmostEqual(c["detail"]["end"], due)
                self.assertAlmostEqual(c["detail"]["start"], due - 1800)
                with self.assertRaises(ChannelError):
                    await h.bc.call("brain.draft", {"id": c["id"], "action": "edit",
                                                    "detail": {"start": due, "end": due - 60}})
                self.assertEqual(h.svc.settings["drafts"], True)
        run(go())

    def test_default_slot(self):
        import datetime as dt
        from ibrain.drafting import default_slot
        mon = dt.datetime(2026, 12, 14, 10).timestamp()
        self.assertEqual(default_slot(mon + 7200, now=mon), (mon + 5400, mon + 7200))
        fri = dt.datetime(2026, 12, 18, 16).timestamp()
        s, e = default_slot(None, now=fri)                      # tomorrow is Saturday: Monday 9:00
        self.assertEqual(dt.datetime.fromtimestamp(s), dt.datetime(2026, 12, 21, 9))
        self.assertEqual(e - s, 1800)

    def test_approve_creates_a_gmail_draft_and_sends_nothing(self):
        tools = T.GmailTools()
        gm = StandIn(mode="query", key="k", toolset=tools).start()
        kb = StandIn(mode="query", key="k", toolset=T.KnowledgeTools()).start()

        async def go():
            async with BrainHome(knowledge_server=kb) as h:
                await self._me(h)
                await h.cc.call("connect.add", {"url": gm.url, "name": "Gmail", "role": "gmail"})
                from tests.test_insights import stored_meeting
                eid = await stored_meeting(h)
                await h.bc.call("brain.summarize", {"event_id": eid})
                d = await h.bc.call("brain.propose", {"kind": "follow_up", "event_id": eid})
                self.assertEqual(tools.created, [])            # proposing makes nothing outside the Mac
                r = await h.bc.call("brain.draft", {"id": d["id"], "action": "approve"})
                self.assertEqual((r["status"], r["external_id"]), ("created", "r-1"), r)
                self.assertEqual(tools.created[0]["to"], ["alex@acme.example"])
                self.assertEqual(tools.created[0]["body"], d["body"])
                out = (await h.cc.call("connect.outbound", {}))["rows"]
                self.assertEqual([o["app"] for o in out if o["kind"] == "draft"], ["ishow"])
                with self.assertRaises(ChannelError):
                    await h.bc.call("brain.draft", {"id": d["id"], "action": "edit", "body": "changed"})
        try:
            run(go())
        finally:
            gm.stop()
            kb.stop()
        self.assertNotIn("send_draft", [n for n, _ in tools.calls])


if __name__ == "__main__":
    unittest.main()
