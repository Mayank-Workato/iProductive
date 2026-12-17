"""Phase 8: who said what. Names for "Them" lines from captions, voices and attendees; one person per human across
Slack, Gmail, Calendar and captions; meeting chat read from the call app."""
from __future__ import annotations

import time
import unittest
import uuid

from ibrain import diarize, people, speakers
from icapture.chat import ChatTracker, chat_area, is_me, parse_messages
from tests.test_ibrain import BrainHome
from tests.test_iconnect import run, wait_for


def node(text, depth=3, **kw):
    return {"value": text, "depth": depth, **kw}


class SpeakerTests(unittest.TestCase):
    def test_caption_names_lines_by_words_and_time(self):
        caps = [{"speaker_name": "Alex Kim", "text": "we signed off on the revised statement of work", "wall_ms": 10_500},
                {"speaker_name": "Priya Shah", "text": "I will send it by end of day Thursday", "wall_ms": 22_400},
                {"speaker_name": "Priya Shah", "text": "unrelated much later", "wall_ms": 90_000}]
        self.assertEqual(speakers.caption_name(10_000, 15_000, "We signed off on the revised statement of work.", caps),
                         "Alex Kim")
        self.assertEqual(speakers.caption_name(22_000, 26_000, "Yes, I will send it by end of day Thursday.", caps),
                         "Priya Shah")
        self.assertIsNone(speakers.caption_name(50_000, 55_000, "Something nobody captioned.", caps))

    def test_voices_and_the_only_other_person_fill_gaps(self):
        segs = [{"id": "a", "track": "system", "start_time": 10, "end_time": 14, "text": "statement of work signed",
                 "voice": 0},
                {"id": "b", "track": "system", "start_time": 30, "end_time": 33, "text": "no caption here", "voice": 0},
                {"id": "c", "track": "system", "start_time": 40, "end_time": 43, "text": "other voice", "voice": 1},
                {"id": "m", "track": "mic", "start_time": 50, "end_time": 52, "text": "me"}]
        caps = [{"speaker_name": "Alex Kim", "text": "statement of work signed", "wall_ms": 10_100}]
        self.assertEqual(speakers.name_lines(segs, caps, 0), {"a": "Alex Kim", "b": "Alex Kim"})
        self.assertEqual(speakers.name_lines(segs, caps, 0, others=["Alex Kim"]),
                         {"a": "Alex Kim", "b": "Alex Kim", "c": "Alex Kim"})

    def test_voice_turns_label_lines(self):
        segs = [{"id": "a", "start_time": 10.0, "end_time": 14.0}, {"id": "b", "start_time": 20.0, "end_time": 22.0}]
        diarize.label_segments(segs, [(0.0, 12.5, 0), (12.5, 30.0, 1)], offset_s=0.0)
        self.assertEqual([s["voice"] for s in segs], [0, 1])
        self.assertEqual(diarize.best_person([1.0, 0.0], {"p1": [0.9, 0.436], "p2": [0.0, 1.0]})[0], "p1")
        self.assertIsNone(diarize.best_person([1.0, 0.0], {"p2": [0.0, 1.0]})[0])

    def test_match_person(self):
        att = [{"id": "1", "name": "Alex Kim"}, {"id": "2", "name": "Priya Shah"}, {"id": "3", "name": "Alex Moreau"}]
        self.assertEqual(speakers.match_person("alex kim", att)["id"], "1")
        self.assertEqual(speakers.match_person("Priya", att)["id"], "2")
        self.assertIsNone(speakers.match_person("Alex", att))      # two Alexes: not guessed


class PeopleTests(unittest.TestCase):
    def test_merge_plan(self):
        P = lambda i, name, email=None, slack=None, me=0, at=0: {"id": i, "name": name, "email": email, "slack_id": slack,
                                                                 "is_me": me, "created_at": at}
        plan = dict(people.plan([
            P("cal", "Alex Kim", "alex.kim@acme.com", at=1), P("slack", "Alex Kim", slack="U2", at=2),
            P("cap", "Alex  KIM (Acme)", at=3),
            P("mail", "priya.shah@acme.com", "priya.shah@acme.com", at=1), P("slackp", "Priya Shah", slack="U3", at=2),
            P("j1", "Jonas Weber", "jonas@a.com"), P("j2", "Jonas Weber", "jonas@b.com"),   # two emails: not merged
            P("me1", "Sam", "sam@x.com", me=1), P("me2", "Sam Lee", slack="UME", me=1),
            P("a1", "Alex"), P("a2", "Alex"),                                               # first names: never
        ]))
        self.assertEqual(sorted(plan["cal"]), ["cap", "slack"])
        self.assertEqual(plan["mail"], ["slackp"])
        self.assertEqual(plan["me1"], ["me2"])
        self.assertNotIn("j1", plan)
        self.assertNotIn("j2", plan)
        self.assertFalse({"a1", "a2"} & (set(plan) | {x for v in plan.values() for x in v}))
        self.assertEqual(people.norm("Zoë  O'Brien"), "zoe o brien")

    def test_merge_in_the_store_moves_every_reference(self):
        async def go():
            async with BrainHome() as h:
                now = time.time()
                await h.put("person", [{"id": "cal", "name": "Alex Kim", "email": "alex.kim@acme.com", "created_at": now},
                                       {"id": "slack", "name": "Alex Kim", "slack_id": "U2", "created_at": now + 1}])
                await h.put("identity", [{"id": "i1", "person_id": "slack", "source": "slack", "handle": "U2",
                                          "created_at": now}])
                await h.put("message", [{"id": "m1", "source": "slack", "external_id": "x", "sender_person_id": "slack",
                                         "body": "hi", "sent_at": now}])
                eid = await h.meeting(attendees=())
                await h.put("event_attendee", [{"event_id": eid, "person_id": "cal"},
                                               {"event_id": eid, "person_id": "slack"}])
                await h.put("action_item", [{"id": "a1", "text": "x", "owner_person_id": "slack", "created_at": now,
                                             "updated_at": now}])
                n = await people.merge_job(h.st)
                self.assertEqual(n, 1)
                p = (await h.st.call("store.get", {"table": "person", "id": "cal"}))["row"]
                self.assertEqual((p["email"], p["slack_id"]), ("alex.kim@acme.com", "U2"))
                self.assertIsNone((await h.st.call("store.get", {"table": "person", "id": "slack"}))["row"])
                self.assertEqual((await h.rows("identity"))[0]["person_id"], "cal")
                self.assertEqual((await h.rows("message"))[0]["sender_person_id"], "cal")
                self.assertEqual((await h.rows("action_item"))[0]["owner_person_id"], "cal")
                self.assertEqual([a["person_id"] for a in await h.rows("event_attendee", {"event_id": eid})], ["cal"])
                self.assertEqual(await people.merge_job(h.st), 0)
        run(go())


class AfterCallNamingTests(unittest.TestCase):
    def test_lines_named_and_linked_after_the_call(self):
        async def go():
            async with BrainHome() as h:
                started = time.time() - 900
                eid = await h.meeting(attendees=("Alex Kim", "Priya Shah"), started=started)
                s0 = int(started * 1000)
                await h.put("transcript_segment", [
                    {"id": "t1", "event_id": eid, "start_time": 10, "end_time": 14, "track": "system", "speaker": "Them",
                     "text": "We signed off on the statement of work.", "is_final": 1, "created_at": started},
                    {"id": "t2", "event_id": eid, "start_time": 20, "end_time": 24, "track": "system", "speaker": "Them",
                     "text": "Bonjour, je m'appelle Jonas.", "is_final": 1, "created_at": started},
                    {"id": "t3", "event_id": eid, "start_time": 30, "end_time": 31, "track": "mic", "speaker": "You",
                     "text": "Thanks.", "is_final": 1, "created_at": started}])
                await h.put("caption", [
                    {"id": "c1", "event_id": eid, "kind": "caption", "speaker_name": "Alex", "wall_ms": s0 + 10_400,
                     "text": "we signed off on the statement of work", "created_at": started},
                    {"id": "c2", "event_id": eid, "kind": "caption", "speaker_name": "Jonas Weber", "wall_ms": s0 + 20_300,
                     "text": "Bonjour je m'appelle Jonas", "created_at": started}])
                # The call ends; iParse's after-call transcript is done: names are written.
                h.svc.calls[eid] = __import__("ibrain.live", fromlist=["LiveCall"]).LiveCall(eid, s0)
                h.capture.publish("call", {"state": "ended", "event_id": eid})
                await wait_for(lambda: eid in h.svc.after_waits, what="after-call wait")
                h.parse.publish("transcript.done", {"event_id": eid})

                async def named():
                    rows = {r["id"]: r for r in await h.rows("transcript_segment", {"event_id": eid})}
                    return rows if rows["t1"]["speaker"] != "Them" else None
                rows = None
                for _ in range(100):
                    rows = await named()
                    if rows:
                        break
                    await __import__("asyncio").sleep(0.05)
                self.assertIsNotNone(rows)
                att = {a["name"]: a for a in (await h.st.call("store.attendees", {"event_id": eid}))["attendees"]}
                self.assertEqual(rows["t1"]["speaker"], "Alex Kim")              # "Alex" in captions, Alex Kim invited
                self.assertEqual(rows["t1"]["person_id"], att["Alex Kim"]["id"])
                self.assertEqual(rows["t2"]["speaker"], "Jonas Weber")           # not invited: attends by caption
                self.assertEqual(att["Jonas Weber"]["source"], "caption")
                self.assertEqual(rows["t3"]["speaker"], "You")
        run(go())

    def test_live_lines_carry_caption_names_into_the_prompt(self):
        async def go():
            async with BrainHome() as h:
                eid = await h.meeting(attendees=("Priya Shah",))
                t0 = int(time.time() * 1000)
                h.start_call(eid, t0)
                await wait_for(lambda: eid in h.svc.calls, what="call")
                h.svc.settings["interval_s"] = 300
                h.svc.calls[eid].last_cycle_s = time.monotonic()
                h.capture.publish("caption", {"id": "c", "event_id": eid, "speaker_name": "Priya Shah",
                                              "text": "I'll send the order form Thursday", "wall_ms": t0 + 5_200})
                h.line(eid, t0, 5, "Them", "I'll send the order form Thursday.")
                await wait_for(lambda: h.svc.calls[eid].lines and h.svc.calls[eid].names.captions, what="line+caption")
                made = (await h.bc.call("brain.cycle", {"event_id": eid}))["suggestions"]
                self.assertEqual(made[0]["detail"]["owner"], "Priya Shah")
                self.assertIn("] Priya Shah: I'll send the order form Thursday.", h.model.chats()[-1]["messages"][1]["content"])
        run(go())


class ChatTests(unittest.TestCase):
    def test_zoom_and_teams_layouts(self):
        zoom = [node("Meeting Chat", depth=2, title="Meeting Chat"),
                node("From Alex Kim to Everyone: here is the deck link", depth=3),
                node("From Me to Everyone:", depth=3), node("thanks!", depth=3),
                node("Type message here…", depth=3), node("Participants", depth=2)]
        self.assertEqual(parse_messages(chat_area(zoom, "us.zoom.xos")),
                         [("Alex Kim", None, "here is the deck link"), ("Me", None, "thanks!")])
        teams = [node("Captions", depth=2, title="Live captions"), node("Alex: hello", depth=3),
                 node("Chat", depth=2, desc="Meeting chat"),
                 node("Priya Shah", depth=3), node("10:42 AM", depth=3), node("Sharing the SOW now.", depth=3),
                 node("Priya Shah", depth=3), node("10:43", depth=3), node("Can everyone see it?", depth=3)]
        self.assertEqual(parse_messages(chat_area(teams, "com.microsoft.teams2")),
                         [("Priya Shah", "10:42 AM", "Sharing the SOW now."), ("Priya Shah", "10:43", "Can everyone see it?")])
        self.assertTrue(is_me("Me"))
        self.assertTrue(is_me("Sam Lee (me)"))
        self.assertFalse(is_me("Alex Kim"))

    def test_each_message_once(self):
        t = ChatTracker()
        first = t.update([("A", None, "hi"), ("B", None, "yo")])
        self.assertEqual(len(first), 2)
        self.assertEqual(t.update([("A", None, "hi"), ("B", None, "yo")]), [])
        again = t.update([("A", None, "hi"), ("B", None, "yo"), ("A", None, "hi")])   # A said hi twice
        self.assertEqual([(s, x) for _, s, _, x in again], [("A", "hi")])


# --- With the real speaker models (scripts/vendor-speakers.sh). Three system voices stand in for three people.
CONVERSATION = [
    ("Samantha", "Thanks for joining today. I wanted to walk through how your team handles invoices at the moment."),
    ("Daniel", "Sure. Right now finance copies every invoice into the ledger by hand, and it takes most of a week."),
    ("Samantha", "That sounds painful. What happens when an invoice is wrong or a supplier sends it twice?"),
    ("Daniel", "Someone has to spot it, usually late, and then we chase the supplier by email. It is slow."),
    ("Karen", "From the procurement side we also lose track of which approvals are still waiting on a manager."),
    ("Samantha", "Understood. If that process ran by itself, what would you do with the time you got back?"),
    ("Daniel", "We would close the books in two days instead of eight, and spend more time on forecasting."),
    ("Karen", "And I could stop sending reminder emails every Friday afternoon."),
]
PEOPLE = {"Samantha": "Sam Ortiz", "Daniel": "Dan Brooks", "Karen": "Kara Lim"}


def _models_ready() -> bool:
    import shutil
    from pathlib import Path
    return diarize.available(Path("/nonexistent")) and bool(shutil.which("say")) and bool(shutil.which("afconvert"))


def _speak(voice: str, text: str, folder: str):
    import os
    import subprocess
    import wave
    from array import array
    aiff, wav = os.path.join(folder, "line.aiff"), os.path.join(folder, "line.wav")
    subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav], check=True)
    with wave.open(wav) as w:
        pcm = array("h", w.readframes(w.getnframes()))
    return array("f", (x / 32768.0 for x in pcm))


def _recording(lines):
    """16 kHz samples of the lines one after another, and (start s, end s, voice name, text) for each."""
    import tempfile
    from array import array
    samples, truth = array("f"), []
    with tempfile.TemporaryDirectory() as d:
        for voice, text in lines:
            a = _speak(voice, text, d)
            start = len(samples) / diarize.RATE
            samples.extend(a)
            truth.append((start, len(samples) / diarize.RATE, voice, text))
            samples.extend(array("f", bytes(4 * int(0.6 * diarize.RATE))))
    return samples, truth


def _heard(truth, turns):
    """For each true line, the voice index heard most during it."""
    out = []
    for s, e, *_ in truth:
        heard = {}
        for a, b, v in turns:
            if min(b, e) > max(a, s):
                heard[v] = heard.get(v, 0.0) + min(b, e) - max(a, s)
        out.append(max(heard, key=heard.get) if heard else None)
    return out


@unittest.skipUnless(_models_ready(), "speaker models not installed (scripts/vendor-speakers.sh)")
class RealVoiceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.samples, cls.truth = _recording(CONVERSATION)

    def test_three_voices_are_told_apart(self):
        from pathlib import Path
        for n in (None, 3):   # number of people unknown, then known from the invite
            t0 = time.monotonic()
            turns = diarize.separate(Path("/nonexistent"), self.samples, n)
            took = time.monotonic() - t0
            heard = _heard(self.truth, turns)
            pairs = {(who, v) for (_, _, who, _), v in zip(self.truth, heard)}
            self.assertEqual(len(pairs), 3, pairs)                       # each person always one voice ...
            self.assertEqual(len({v for _, v in pairs}), 3, pairs)       # ... and a different one per person
            self.assertLess(took, 15.0, f"{took:.1f}s for {len(self.samples) / diarize.RATE:.0f}s of audio")

    def test_a_voice_is_recognised_in_a_later_recording(self):
        from pathlib import Path
        base = Path("/nonexistent")
        turns = diarize.separate(base, self.samples, 3)
        prints = diarize.voiceprints(base, self.samples, turns)
        voice_of = {who: v for (_, _, who, _), v in zip(self.truth, _heard(self.truth, turns))}
        known = {who: prints[v] for who, v in voice_of.items()}
        later, _ = _recording([("Daniel", "Quick update: the ledger export is ready, and the supplier list is clean.")])
        whole = [(0.0, len(later) / diarize.RATE, 0)]
        vec = diarize.voiceprints(base, later, whole)[0]
        who, score = diarize.best_person(vec, known)
        self.assertEqual(who, "Daniel", f"score {score:.2f}")

    def test_after_call_names_every_line_by_voice_and_knows_them_next_time(self):
        from unittest import mock

        async def first_and_second_call():
            from ibrain import service
            async with BrainHome() as h:
                async def put_call(eid, started, captioned):
                    s0 = int(started * 1000)
                    await h.put("transcript_segment", [
                        {"id": f"{eid[:8]}-{i}", "event_id": eid, "start_time": s, "end_time": e, "track": "system",
                         "speaker": "Them", "text": text, "is_final": 1, "created_at": started}
                        for i, (s, e, _, text) in enumerate(self.truth)])
                    await h.put("caption", [
                        {"id": f"{eid[:8]}-c{i}", "event_id": eid, "kind": "caption", "speaker_name": PEOPLE[who],
                         "wall_ms": s0 + int(s * 1000) + 300, "text": text.lower().rstrip("."), "created_at": started}
                        for i, (s, _, who, text) in enumerate(self.truth) if i in captioned])

                async def track(store, ios, event_id, **kw):
                    return self.samples, 0.0

                with mock.patch.object(diarize, "load_track", track):
                    # Call 1: captions name only the first line of each person.
                    started = time.time() - 3600
                    e1 = await h.meeting(attendees=tuple(PEOPLE.values()), started=started)
                    await put_call(e1, started, captioned={0, 1, 4})
                    await service.job_speakers(h.svc, e1)
                    rows = sorted(await h.rows("transcript_segment", {"event_id": e1}), key=lambda r: r["start_time"])
                    self.assertEqual([r["speaker"] for r in rows], [PEOPLE[w] for _, _, w, _ in self.truth])
                    prints = await h.rows("embedding", {"owner_kind": "voice"})
                    self.assertEqual(len(prints), 3)

                    # Call 2: the same people, no captions at all; their voices name them.
                    started = time.time() - 600
                    e2 = await h.meeting(title="Acme follow-up", attendees=tuple(PEOPLE.values()), started=started)
                    await put_call(e2, started, captioned=set())
                    await service.job_speakers(h.svc, e2)
                    rows = sorted(await h.rows("transcript_segment", {"event_id": e2}), key=lambda r: r["start_time"])
                    self.assertEqual([r["speaker"] for r in rows], [PEOPLE[w] for _, _, w, _ in self.truth])
                    self.assertTrue(all(r["person_id"] for r in rows))
        run(first_and_second_call())
