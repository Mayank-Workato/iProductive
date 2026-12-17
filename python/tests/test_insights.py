"""iBrain between calls: meeting notes with suggested action items, commitments in messages, briefs before
meetings, the morning digest, and what iShow's Home window reads (today, meetings, people, items). The model is
the stand-in in ibrain/standin.py."""
from __future__ import annotations

import time
import unittest
import uuid

from ibrain import home, insights
from pc_common.channel import ChannelError
from tests.test_ibrain import BrainHome
from tests.test_iconnect import run, wait_for

TRANSCRIPT = [
    ("mic", "You", "Thanks for joining, let's go through the rollout."),
    ("system", "Alex Kim", "We agreed to start the pilot in March."),
    ("system", "Alex Kim", "I'll send the security questionnaire by Friday."),
    ("mic", "You", "I'll share the pricing deck tomorrow."),
    ("system", "Alex Kim", "Can you set up the sandbox for our team?"),
    ("system", "Alex Kim", "Who signs off on the budget?"),
]


async def stored_meeting(h: BrainHome, title="Acme rollout", started=None) -> str:
    started = started or time.time() - 3600
    eid = await h.meeting(title=title, attendees=("Alex Kim",), started=started)
    await h.put("event", [{"id": eid, "ended_at": started + 1800, "processing_state": "transcribed"}])
    await h.put("transcript_segment", [
        {"id": str(uuid.uuid4()), "event_id": eid, "start_time": 10 + i * 20, "end_time": 25 + i * 20,
         "track": track, "speaker": who, "text": text, "engine": "whisper-after", "is_final": 1, "created_at": started}
        for i, (track, who, text) in enumerate(TRANSCRIPT)])
    return eid


def user_prompts(h: BrainHome) -> list[str]:
    return [m["content"] for body in h.model.chats() for m in body.get("messages", []) if m["role"] == "user"]


def message(source, body, sent_at, sender="Dana Lee", mine=False, why=None, pid=None, subject=None):
    return {"id": str(uuid.uuid4()), "source": source, "external_id": uuid.uuid4().hex, "body": body,
            "sender_name": "me" if mine else sender, "sender_person_id": pid, "subject": subject,
            "sent_at": sent_at, "is_from_me": int(mine), "metadata_json": {"why": why or []}}


class NotesTests(unittest.TestCase):
    def test_notes_and_suggested_items_after_a_call(self):
        async def go():
            async with BrainHome() as h:
                eid = await stored_meeting(h)
                # An item already open is not suggested again.
                now = time.time()
                await h.put("action_item", [{"id": "open1", "text": "Share the pricing deck tomorrow", "status": "open",
                                             "direction": "mine", "owner_name": "Sam", "created_at": now,
                                             "updated_at": now}])
                await h.svc._after_call(eid)
                notes = await h.rows("summary", {"event_id": eid, "kind": "meeting"})
                self.assertEqual(len(notes), 1)
                text = notes[0]["text"]
                self.assertIn("Discussed Acme rollout", text)
                self.assertIn("Decisions\n- We agreed to start the pilot in March.", text)
                self.assertIn("Open questions\n- Who signs off on the budget?", text)
                items = {i["text"]: i for i in await h.rows("action_item", {"source_event_id": eid})}
                self.assertEqual(set(items), {"Send the security questionnaire by Friday",
                                              "Set up the sandbox for our team"})
                q = items["Send the security questionnaire by Friday"]
                self.assertEqual((q["status"], q["source_kind"], q["direction"], q["owner_name"]),
                                 ("suggested", "call_summary", "theirs", "Alex Kim"))
                self.assertIsNotNone(q["due_date"])
                self.assertEqual(items["Set up the sandbox for our team"]["owner_name"], "Sam")

                # Done once: a second after-call pass changes nothing; brain.summarize redoes the notes only.
                asked = len(h.model.chats())
                await h.svc._after_call(eid)
                self.assertEqual(len(await h.rows("summary", {"event_id": eid})), 1)
                r = await h.bc.call("brain.summarize", {"event_id": eid})
                self.assertEqual(r["items"], 0)
                self.assertGreater(len(h.model.chats()), asked)
                self.assertEqual(len(await h.rows("action_item", {"source_event_id": eid})), 2)
        run(go())

    def test_a_long_meeting_is_noted_in_parts(self):
        async def go():
            async with BrainHome() as h:
                eid = await stored_meeting(h, "Long review")
                old = insights.PART_WORDS
                insights.PART_WORDS = 20
                try:
                    r = await insights.summarize_meeting(h.svc, eid)
                finally:
                    insights.PART_WORDS = old
                prompts = user_prompts(h)
                parts = [p for p in prompts if "Part 1 of" in p or "Part 2 of" in p]
                self.assertGreaterEqual(len(parts), 2)
                self.assertTrue(any("Notes from each part" in p for p in prompts))
                self.assertEqual(r["items"], 3)   # questionnaire, deck, sandbox: found in the parts
        run(go())


class MessageTests(unittest.TestCase):
    def test_commitments_in_new_messages_once(self):
        async def go():
            async with BrainHome() as h:
                now = time.time()
                await h.put("message", [
                    message("slack", "Can you review the SOW draft by Friday?", now - 600, why=["im"]),
                    message("gmail", "I'll send the signed order form tomorrow.", now - 500, mine=True,
                            subject="Order form"),
                    message("slack", "Lunch was great, thanks!", now - 400),
                    message("slack", "FYI the office is closed Monday.", now - 300)])
                n = await insights.commitments(h.svc)
                self.assertEqual(n, 2)
                items = {i["text"]: i for i in await h.rows("action_item", {"status": "suggested"})}
                self.assertEqual(set(items), {"Review the SOW draft by Friday", "Send the signed order form tomorrow"})
                self.assertEqual(items["Review the SOW draft by Friday"]["source_kind"], "slack")
                self.assertIsNotNone(items["Review the SOW draft by Friday"]["source_message_id"])
                # Only the two that look like tasks went to the model.
                ask = user_prompts(h)
                self.assertTrue(any("[1] Dana Lee on slack" in a and "[2] me on gmail" in a and "Lunch" not in a
                                    for a in ask))

                # The next run reads nothing new; a late message (older time, new id) is still read.
                asked = len(h.model.chats())
                self.assertEqual(await insights.commitments(h.svc), 0)
                self.assertEqual(len(h.model.chats()), asked)
                await h.put("message", [message("gmail", "Could you share the reference architecture?",
                                                now - 900, sender="Lee Park")])
                self.assertEqual(await insights.commitments(h.svc), 1)
                self.assertEqual(await insights.commitments(h.svc), 0)
        run(go())


class BriefAndDigestTests(unittest.TestCase):
    def test_brief_before_a_meeting(self):
        async def go():
            async with BrainHome() as h:
                past = await stored_meeting(h, "Acme rollout", started=time.time() - 7 * 86400)
                await insights.summarize_meeting(h.svc, past)
                alex = next(a for a in (await h.st.call("store.attendees", {"event_id": past}))["attendees"]
                            if a["name"] == "Alex Kim")
                now = time.time()
                await h.put("action_item", [{"id": "a1", "text": "Send the security questionnaire", "status": "open",
                                             "owner_name": "Alex Kim", "owner_person_id": alex["id"],
                                             "direction": "theirs", "created_at": now, "updated_at": now}])
                cal = str(uuid.uuid4())
                await h.put("event", [{"id": cal, "kind": "calendar", "source_app": "Google Calendar",
                                       "title": "Acme pilot check-in", "started_at": now + 3600}])
                await h.st.call("store.set_attendees", {"event_id": cal, "attendees": [
                    {"name": "Alex Kim", "email": "alex@acme.example"}]})
                self.assertEqual(await insights.briefs_due(h.svc), 1)
                brief = (await h.rows("summary", {"event_id": cal, "kind": "brief"}))[0]["text"]
                self.assertIn("Last met about Acme rollout.", brief)
                self.assertIn("Send the security questionnaire (owner Alex Kim)", brief)
                self.assertIn("Talking points\n- Follow up:", brief)
                self.assertEqual(await insights.briefs_due(h.svc), 0)   # once

                # Someone new: no model call, a short note.
                cal2 = str(uuid.uuid4())
                await h.put("event", [{"id": cal2, "kind": "calendar", "source_app": "Google Calendar",
                                       "title": "Intro", "started_at": now + 7200}])
                await h.st.call("store.set_attendees", {"event_id": cal2, "attendees": [{"name": "New Person"}]})
                asked = len(h.model.chats())
                self.assertEqual(await insights.briefs_due(h.svc), 1)
                self.assertEqual(len(h.model.chats()), asked)
        run(go())

    def test_digest_and_today(self):
        async def go():
            async with BrainHome() as h:
                now = time.time()
                day, start, end = insights.day_bounds()
                await h.put("action_item", [
                    {"id": "late", "text": "Send the renewal quote", "status": "open", "owner_name": "Sam",
                     "direction": "mine", "due_date": now - 86400, "created_at": now - 3 * 86400, "updated_at": now},
                    {"id": "sug", "text": "Book the onsite", "status": "suggested", "owner_name": "Sam",
                     "direction": "mine", "created_at": now, "updated_at": now}])
                cal = str(uuid.uuid4())
                await h.put("event", [{"id": cal, "kind": "calendar", "source_app": "Google Calendar",
                                       "title": "Team sync", "started_at": min(end - 60, now + 60)}])
                dm = message("slack", "Did you see my note on the SOW?", now - 3600, why=["im"])
                answered = message("slack", "Quick question about pricing", now - 7200, why=["im"])
                answered["thread_id"] = "t-ans"
                reply = message("slack", "Answered!", now - 7000, mine=True)
                reply["thread_id"] = "t-ans"
                channel = message("slack", "Release notes are out", now - 100, why=[])
                await h.put("message", [dm, answered, reply, channel])

                self.assertTrue(await h.svc._daily_digest())
                d = (await h.rows("summary", {"kind": "digest"}))[0]
                self.assertEqual(d["day"], day)
                self.assertIn("1 meeting today.", d["text"])
                self.assertIn("- Send the renewal quote", d["text"])
                self.assertIn("1 suggested action item to review.", d["text"])
                self.assertEqual(h.svc.state.get("digest_day"), time.strftime("%Y-%m-%d"))
                self.assertIsNone(await insights.digest(h.svc))   # once a day

                r = await h.bc.call("brain.home", {})
                self.assertTrue(r["digest"].startswith("1 meeting today."))
                self.assertEqual([t["title"] for t in r["today"]], ["Team sync"])
                self.assertEqual([i["id"] for i in r["overdue"]], ["late"])
                self.assertEqual(r["counts"], {"suggested": 1, "open": 1})
                self.assertEqual([w["text"] for w in r["waiting"]], ["Did you see my note on the SOW?"])
        run(go())


class HomeTests(unittest.TestCase):
    def test_meetings_people_and_items(self):
        async def go():
            async with BrainHome() as h:
                eid = await stored_meeting(h)
                await insights.summarize_meeting(h.svc, eid)

                ms = (await h.bc.call("brain.meetings", {}))["meetings"]
                self.assertEqual(len(ms), 1)
                self.assertTrue(ms[0]["has_notes"])
                self.assertEqual(ms[0]["headline"], "Discussed Acme rollout.")
                self.assertEqual(ms[0]["items"], {"suggested": 3, "open": 0})
                self.assertEqual([a["name"] for a in ms[0]["attendees"]], ["Alex Kim"])
                self.assertEqual((await h.bc.call("brain.meetings", {"query": "nothing"}))["meetings"], [])

                m = await h.bc.call("brain.meeting", {"id": eid})
                self.assertEqual(len(m["transcript"]), 6)
                self.assertEqual(m["transcript"][1]["speaker"], "Alex Kim")
                self.assertIn("Decisions", m["notes"]["text"])
                self.assertEqual(len(m["items"]), 3)

                r = await h.bc.call("brain.items", {})
                self.assertEqual(r["counts"], {"suggested": 3, "open": 0})
                by = {i["text"]: i for i in r["items"]}
                q = by["Send the security questionnaire by Friday"]
                self.assertEqual(q["source"]["title"], "Acme rollout")

                # Accept, edit, finish, dismiss.
                got = (await h.bc.call("brain.item", {"id": q["id"], "action": "accept"}))["item"]
                self.assertEqual(got["status"], "open")
                got = (await h.bc.call("brain.item", {"id": q["id"], "due": "2026-12-18", "owner": "me"}))["item"]
                self.assertEqual(time.strftime("%Y-%m-%d %H", time.localtime(got["due_date"])), "2026-12-18 17")
                self.assertEqual((got["owner"], got["direction"]), ("Sam", "mine"))
                got = (await h.bc.call("brain.item", {"id": q["id"], "action": "done"}))["item"]
                self.assertEqual(got["status"], "done")
                deck = by["Share the pricing deck tomorrow"]
                self.assertEqual((await h.bc.call("brain.item", {"id": deck["id"], "action": "dismiss"}))["item"]["status"],
                                 "dismissed")
                with self.assertRaises(ChannelError):
                    await h.bc.call("brain.item", {"id": deck["id"], "due": "someday maybe"})
                with self.assertRaises(ChannelError):
                    await h.bc.call("brain.item", {"id": deck["id"], "action": "explode"})
                self.assertEqual((await h.bc.call("brain.items", {"status": ["done"]}))["items"][0]["id"], q["id"])

                ppl = (await h.bc.call("brain.people", {}))["people"]
                alex = next(p for p in ppl if p["name"] == "Alex Kim")
                self.assertEqual(alex["meetings"], 1)
                p = await h.bc.call("brain.person", {"id": alex["id"]})
                self.assertEqual([x["title"] for x in p["meetings"]], ["Acme rollout"])
                self.assertEqual(p["meetings"][0]["headline"], "Discussed Acme rollout.")
                with self.assertRaises(ChannelError):
                    await h.bc.call("brain.person", {"id": "nobody"})
        run(go())

    def test_due_dates_from_ishow(self):
        self.assertIsNone(home.parse_due(""))
        self.assertEqual(home.parse_due(1800000000), 1800000000.0)
        self.assertIsNotNone(home.parse_due("tomorrow"))
        with self.assertRaises(ChannelError):
            home.parse_due("whenever")


if __name__ == "__main__":
    unittest.main()
