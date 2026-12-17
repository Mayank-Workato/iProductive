"""Coaching: talk numbers from a transcript, live nudges from rules, and after customer calls WSS coverage (with
quotes checked against the transcript), rubric levels and notes. The model is the stand-in."""
from __future__ import annotations

import asyncio
import time
import unittest
import uuid

from ibrain import coaching
from tests.test_ibrain import BrainHome
from tests.test_iconnect import run, wait_for


def L(t, end, me, text, language="en"):
    return {"t": t, "end": end, "me": me, "text": text, "language": language}


class NumberTests(unittest.TestCase):
    def test_talk_numbers(self):
        lines = [
            L(0, 20, True, "Um, thanks for joining. So, you know, I wanted to walk through the plan today. "
                           "What does your current process look like?"),
            L(21, 40, True, "And basically we can automate the reconciliation. Is that useful?"),
            L(41, 80, False, "Today we reconcile invoices by hand and it costs us twenty hours a week."),
            L(60, 66, True, "Sorry, how many people?"),                       # cuts in
            L(82, 90, True, "Euh, en fait, comment mesurez-vous le succès ?", "fr"),
            L(92, 100, False, "Also, äh, wir messen das halt quasi nicht.", "de"),
        ]
        m = coaching.metrics(lines)
        self.assertAlmostEqual(m["talk_ratio"], 53 / 100, places=2)            # 20+19+6+8 of 53+47
        self.assertEqual(m["questions"], 4)
        self.assertEqual(m["open_questions"], 3)                               # what, how, comment; not "is that"
        self.assertEqual(m["fillers"], {"um": 1, "you know": 1, "basically": 1, "euh": 1, "en fait": 1})
        self.assertEqual(m["longest_monologue_s"], 40.0)                       # 0-40 s, a 1 s gap
        self.assertEqual((m["interruptions_by_you"], m["interruptions_of_you"]), (1, 0))
        self.assertIsNotNone(m["pace_wpm"])
        self.assertIn("What does your current process look like?", m["question_examples"])

    def test_live_rules(self):
        now = 1_000_000_000

        def line(speaker, start_s, end_s):
            return {"speaker": speaker, "wall_ms": now - int(start_s * 1000), "end_ms": now - int(end_s * 1000),
                    "text": "x"}
        talking = [line("Them", 200, 180)] + [line("You", s, s - 3) for s in range(110, 2, -3)]
        rules = dict(coaching.live_nudges(talking, now, 600))
        self.assertIn("monologue", rules)
        self.assertIn("talk_share", rules)                                     # 108 s of 128 s
        self.assertEqual(coaching.live_nudges(talking, now, 120), [])           # too early in the call
        listening = [line("You", 60, 50), line("Them", 50, 1)]
        self.assertEqual(coaching.live_nudges(listening, now, 600), [])

    def test_quotes_must_be_in_the_call(self):
        lines = [{"text": "Today we reconcile invoices by hand"}, {"text": "and it takes forever."}]
        self.assertTrue(coaching.quoted("we reconcile invoices by hand and it takes forever", lines))
        self.assertFalse(coaching.quoted("we will buy Workato next week", lines))
        self.assertFalse(coaching.quoted("ok", lines))


CALL = [
    ("mic", "You", "Thanks for joining. How do you handle invoice reconciliation right now?"),
    ("system", "Alex Kim", "Today we reconcile invoices by hand in spreadsheets."),
    ("system", "Alex Kim", "It costs us about twenty hours a week and audit findings keep coming back."),
    ("mic", "You", "What would ideal look like for your team?"),
    ("system", "Alex Kim", "Ideally the close takes two days and nobody copies numbers by hand."),
    ("system", "Alex Kim", "Our CFO signs off on anything over fifty thousand."),
    ("system", "Alex Kim", "We also looked at MuleSoft last year."),
    ("mic", "You", "Is the renewal of your current tool in March?"),
]


async def call_with(h: BrainHome, emails: list[str], title="Acme discovery") -> str:
    started = time.time() - 3600
    eid = str(uuid.uuid4())
    await h.put("event", [{"id": eid, "kind": "meeting", "source_app": "Zoom", "title": title, "started_at": started,
                           "ended_at": started + 1800, "processing_state": "transcribed"}])
    await h.st.call("store.set_attendees", {"event_id": eid, "attendees": [
        {"name": e.split("@")[0].title(), "email": e} for e in emails]})
    await h.put("transcript_segment", [
        {"id": str(uuid.uuid4()), "event_id": eid, "start_time": 5 + i * 12, "end_time": 15 + i * 12, "track": tr,
         "speaker": who, "text": text, "engine": "whisper-after", "is_final": 1, "created_at": started}
        for i, (tr, who, text) in enumerate(CALL)])
    return eid


class AfterCallTests(unittest.TestCase):
    def test_customer_call_scorecard(self):
        async def go():
            async with BrainHome() as h:
                now = time.time()
                await h.put("person", [{"id": "me", "name": "Sam", "email": "sam@mycorp.example", "is_me": 1,
                                        "created_at": now}])
                eid = await call_with(h, ["alex@acme.example"])
                await h.svc._after_call(eid)
                card = await h.bc.call("brain.coaching", {"event_id": eid})
                talk = card["talk"]
                self.assertEqual(talk["questions"], 3)
                self.assertEqual(talk["open_questions"], 2)
                self.assertGreater(talk["talk_ratio"], 0.3)
                wss = {a["key"]: a for a in card["wss"]}
                self.assertEqual(len(wss), len(coaching.WSS_AREAS))
                self.assertTrue(wss["current_state"]["covered"])
                self.assertIn(wss["current_state"]["evidence"], [text for _, _, text in CALL])
                for k in ("negative_effects", "desired_state", "risk_reduction", "economic_buyer", "competition",
                          "compelling_event"):
                    self.assertTrue(wss[k]["covered"], k)
                self.assertFalse(wss["champion"]["covered"])        # the model's quote is not in the call
                self.assertFalse(wss["partners"]["covered"])
                self.assertEqual([r["level"] for r in card["rubric"]], [3] * 7)
                self.assertEqual(card["strengths"], ["Opened with the customer's current process."])
                self.assertEqual(card["try_next"], ["Ask who signs off on the budget and when."])

                m = await h.bc.call("brain.meeting", {"id": eid})
                self.assertEqual(m["coaching"]["talk"]["questions"], 3)
                t = await h.bc.call("brain.trends", {})
                self.assertEqual(t["calls"][0]["wss_covered"], sum(a["covered"] for a in card["wss"]))
                self.assertEqual(t["calls"][0]["rubric_avg"], 3.0)

                # Done once; brain.coach works it out again without duplicating notes.
                asked = len(h.model.chats())
                await h.svc._after_call(eid)
                self.assertEqual(len(h.model.chats()), asked)
                await h.bc.call("brain.coach", {"event_id": eid})
                self.assertEqual(len(await h.rows("coaching_note", {"event_id": eid})), 2)
        run(go())

    def test_internal_call_gets_talk_numbers_only(self):
        async def go():
            async with BrainHome() as h:
                now = time.time()
                await h.put("person", [{"id": "me", "name": "Sam", "email": "sam@mycorp.example", "is_me": 1,
                                        "created_at": now}])
                eid = await call_with(h, ["jonas@mycorp.example"], title="Team sync")
                asked = len(h.model.chats())
                r = await coaching.coach_meeting(h.svc, eid)
                self.assertIsNone(r["call_type"])
                coverage_asks = [c for c in h.model.chats()[asked:]
                                 if "call_type" in str(c.get("response_format"))]
                self.assertEqual(coverage_asks, [])
                card = await h.bc.call("brain.coaching", {"event_id": eid})
                self.assertIsNone(card["wss"])
                self.assertEqual(card["talk"]["questions"], 3)
                self.assertEqual(card["rubric"], [])
        run(go())


class LiveTests(unittest.TestCase):
    def test_monologue_nudge_during_a_call(self):
        async def go():
            async with BrainHome() as h:
                eid = await h.meeting()
                s0 = int(time.time() * 1000) - 400_000
                h.svc.calls[eid] = __import__("ibrain.live", fromlist=["LiveCall"]).LiveCall(eid, s0)
                for i, t in enumerate(range(298, 400, 3)):
                    h.line(eid, s0, t, "You", f"Part {i} of the long product walkthrough continues here")
                await wait_for(lambda: any(e["kind"] == "nudge" and e["detail"].get("rule") == "monologue"
                                           for e in h.events), timeout=15, what="monologue nudge")
                n = next(e for e in h.events if e["detail"].get("rule") == "monologue")
                self.assertTrue(n["text"].startswith("You have been talking for 1 min"))
                self.assertEqual(n["model"], "rules")
                # Not again within 5 minutes.
                h.svc.calls[eid].rules_at = 0
                await h.svc._rule_nudges(h.svc.calls[eid])
                self.assertEqual(sum(1 for e in h.events if e["detail"].get("rule") == "monologue"), 1)
                h.svc.calls.pop(eid)
        run(go())


if __name__ == "__main__":
    unittest.main()
