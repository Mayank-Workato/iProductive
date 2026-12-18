"""iCapture: call detection (ported from the Swift tests), screenshot targets and duplicates,
captions, and a whole call over the channel with a stand-in iOSService and the real iStore."""
import asyncio
import os
import shutil
import tempfile
import time
import unittest
from pathlib import Path

from icapture import callapps, calendar, screens
from icapture.captions import CaptionTracker, caption_area, parse_lines
from icapture.detector import CallDetector, Config
from pc_common.channel import ChannelError, Client, Server
from pc_common.paths import Paths

ZOOM = {"pid": 100, "bundle_id": "us.zoom.xos", "name": "zoom.us", "titles": ["Zoom Meeting"]}
CHROME = {"pid": 200, "bundle_id": "com.google.Chrome", "name": "Google Chrome",
          "titles": ["Inbox - Gmail - Google Chrome",
                     "Meet - abc-defg-hij - Camera and microphone recording - Google Chrome - Work"]}
NOTES = {"pid": 300, "bundle_id": "com.example.Dictation", "name": "Dictation Pad", "titles": []}


def on(app, input=True, output=True):
    return {**app, "input": input, "output": output}


class Rig:
    def __init__(self, **cfg):
        self.started, self.ended, self.seen = [], [], []
        self.d = CallDetector(Config(**cfg), on_start=self.started.append,
                              on_end=lambda c, dur: self.ended.append((c, dur)),
                              on_app_seen=lambda name, bid: self.seen.append(name))
        self.apps = []

    def run(self, a, b):
        for t in range(a, b + 1):
            self.d.tick(float(t), self.apps)


class DetectorTests(unittest.TestCase):
    def test_known_app_starts_after_delay(self):
        r = Rig()
        r.apps = [on(ZOOM, output=False)]
        r.run(0, 4)
        self.assertEqual(r.started, [])
        r.run(5, 5)
        self.assertEqual((r.started[0].app_name, r.started[0].title), ("Zoom", "Zoom Meeting"))

    def test_meet_in_chrome_named_from_tab(self):
        r = Rig()
        r.apps = [on(CHROME)]
        r.run(0, 6)
        self.assertEqual((r.started[0].app_name, r.started[0].title), ("Google Meet (Google Chrome)", "Meet - abc-defg-hij"))

    def test_unknown_app_needs_output(self):
        r = Rig()
        r.apps = [on(NOTES, output=False)]
        r.run(0, 30)
        self.assertEqual(r.started, [])
        r.apps = [on(NOTES)]
        r.run(31, 31)
        self.assertEqual(len(r.started), 1)

    def test_personalcoach_never_starts_a_call(self):
        r = Rig()
        r.apps = [on({"pid": 9, "bundle_id": "com.personalcoach.iosservice", "name": "iOSService"})]
        r.run(0, 30)
        self.assertEqual(r.started, [])

    def test_ends_after_grace_only(self):
        r = Rig()
        r.apps = [on(ZOOM)]
        r.run(0, 20)
        r.apps = []
        r.run(21, 26)
        r.apps = [on(ZOOM)]
        r.run(27, 40)
        self.assertEqual(r.ended, [])
        r.apps = []
        r.run(41, 49)
        self.assertEqual(r.ended, [])
        r.run(50, 51)
        self.assertEqual(len(r.ended), 1)
        self.assertAlmostEqual(r.ended[0][1], 40, delta=1.5)

    def test_ignored_app(self):
        r = Rig(ignored={"us.zoom.xos"})
        r.apps = [on(ZOOM)]
        r.run(0, 30)
        self.assertEqual(r.started, [])

    def test_seen_once_and_current_app(self):
        r = Rig()
        r.apps = [on(ZOOM)]
        r.run(0, 3)
        self.assertEqual(r.seen, ["Zoom"])
        self.assertEqual(r.d.current_app(r.apps)[0], "Zoom")


class CallAppsTests(unittest.TestCase):
    def test_titles_and_names(self):
        self.assertEqual(callapps.clean_title("Meet - abc-defg-hij - Camera and microphone recording - Google Chrome - Work"),
                         "Meet - abc-defg-hij")
        self.assertEqual(callapps.clean_title("Amazon Chime - Weekly sync — Mozilla Firefox"), "Amazon Chime - Weekly sync")
        self.assertEqual(callapps.clean_title("Zoom Meeting"), "Zoom Meeting")
        self.assertEqual(callapps.display_name("com.apple.Safari", "Safari", "Amazon Chime"), "Amazon Chime (Safari)")
        self.assertEqual(callapps.display_name("com.example.x", "Some App", None), "Some App")
        self.assertEqual(callapps.link_hints("Google Meet (Google Chrome)", "com.google.Chrome"), ["meet.google.com"])


class CalendarTests(unittest.TestCase):
    def ev(self, id, start_min, end_min, **kw):
        base = 1_765_000_000_000
        return {"id": id, "title": id, "start_ms": base + start_min * 60_000, "end_ms": base + end_min * 60_000,
                "attendees": [], **kw}

    def test_prefers_matching_link_then_closest(self):
        at = 1_765_000_000_000 + 2 * 60_000
        events = [self.ev("standup", 0, 15), self.ev("zoom call", 5, 30, url="https://x.zoom.us/j/1"),
                  self.ev("all day", -600, 900, all_day=True), self.ev("later", 60, 90)]
        self.assertEqual(calendar.best_match(events, at, "Zoom", "us.zoom.xos")["id"], "zoom call")
        self.assertEqual(calendar.best_match(events[:1] + events[2:], at, "Zoom", "us.zoom.xos")["id"], "standup")

    def test_declined_and_out_of_window_are_skipped(self):
        at = 1_765_000_000_000
        declined = self.ev("declined", 0, 30, attendees=[{"is_current_user": True, "response": "declined"}])
        self.assertIsNone(calendar.best_match([declined, self.ev("old", -120, -60)], at, None, None))


class ScreenTests(unittest.TestCase):
    WINDOWS = [
        {"window_id": 1, "pid": 100, "title": "Zoom Meeting", "w": 1400, "h": 900, "layer": 0, "on_screen": True},
        {"window_id": 2, "pid": 100, "title": "", "w": 300, "h": 60, "layer": 3, "on_screen": True},
        {"window_id": 3, "pid": 555, "title": "Keynote", "w": 1800, "h": 1100, "layer": 0, "on_screen": True},
    ]
    DISPLAYS = [{"display_id": 7, "w": 3024, "h": 1964, "main": True}]

    def test_call_window_unless_you_share(self):
        t = screens.choose_target(100, "us.zoom.xos", self.WINDOWS, self.DISPLAYS)
        self.assertEqual((t.get("window_id"), t["why"]), (1, "call window"))
        sharing = self.WINDOWS + [{"window_id": 4, "pid": 100, "title": "zoom share toolbar window", "w": 500,
                                   "h": 50, "layer": 3, "on_screen": True}]
        t = screens.choose_target(100, "us.zoom.xos", sharing, self.DISPLAYS)
        self.assertEqual((t.get("display_id"), t["why"]), (7, "you are sharing"))

    def test_browser_picks_meeting_window(self):
        wins = [{"window_id": 10, "pid": 200, "title": "Inbox - Gmail", "w": 1800, "h": 1100, "layer": 0},
                {"window_id": 11, "pid": 200, "title": "Meet - abc-defg-hij", "w": 1200, "h": 800, "layer": 0}]
        self.assertEqual(screens.choose_target(200, "com.google.Chrome", wins, self.DISPLAYS)["window_id"], 11)

    def test_duplicates_by_hash_and_text(self):
        f = screens.DuplicateFinder()
        a = "f" * 64
        f.add(screens.Shot("a", a, "Q3 roadmap\nRevenue up 12%"))
        near = "f" * 62 + "00"          # 8 bits differ
        self.assertEqual(f.match(near, None).media_id, "a")
        mid = "0" * 6 + "f" * 58        # 24 bits differ
        self.assertIsNone(f.match(mid, None), "without text only close fingerprints count")
        self.assertEqual(f.match(mid, "Q3 roadmap\nRevenue up 12%").media_id, "a")
        self.assertIsNone(f.match(mid, "Q4 hiring plan\nHeadcount 40"))
        self.assertIsNone(f.match("0" * 64, "Q3 roadmap\nRevenue up 12%"), "far fingerprints never match")
        self.assertTrue(screens.is_blank(1.0))


class CaptionTests(unittest.TestCase):
    NODES = [
        {"depth": 0, "role": "AXWindow", "title": "Zoom Meeting"},
        {"depth": 1, "role": "AXButton", "desc": "Mute"},
        {"depth": 1, "role": "AXGroup", "desc": "Captions"},
        {"depth": 2, "role": "AXStaticText", "value": "Ann Lee: Let's look at the renewal"},
        {"depth": 2, "role": "AXStaticText", "value": "Bob"},
        {"depth": 2, "role": "AXStaticText", "value": "pricing is due next week."},
        {"depth": 1, "role": "AXButton", "desc": "Leave"},
    ]

    def test_area_and_lines(self):
        lines = parse_lines(caption_area(self.NODES, "us.zoom.xos"))
        self.assertEqual(lines, [("Ann Lee", "Let's look at the renewal"), ("Bob", "pricing is due next week.")])
        self.assertEqual(caption_area(self.NODES[:2], "us.zoom.xos"), [])

    def test_tracker_grows_and_adds(self):
        t = CaptionTracker()
        new, changed = t.update([("Ann", "Let's look at")], 1000)
        self.assertEqual((len(new), len(changed)), (1, 0))
        new, changed = t.update([("Ann", "Let's look at the renewal")], 2000)
        self.assertEqual((len(new), len(changed), changed[0].text), (0, 1, "Let's look at the renewal"))
        new, changed = t.update([("Ann", "Let's look at the renewal"), ("Bob", "Sure")], 3000)
        self.assertEqual(([r.speaker for r in new], changed), (["Bob"], []))
        self.assertEqual([r.wall_ms for r in t.rows], [1000, 3000])


class FakeIOS:
    """Stands in for iOSService: activity, capture with AAC packets, windows, screenshots, calendar, captions."""

    def __init__(self, paths):
        self.server = Server("iosservice", paths)
        self.shots = ["f" * 64, "f" * 62 + "00", "0" * 32 + "f" * 32]  # first, near-repeat, different
        self.captured = 0
        self.caption_reads = 0
        self.packets: dict[str, bytearray] = {"mic": bytearray(), "system": bytearray()}
        s = self.server
        s.handle("capture.start", self.capture_start)
        s.handle("capture.stop", self.capture_stop)
        s.handle("screen.windows", self.windows)
        s.handle("screen.capture", self.capture)
        s.handle("calendar.events", self.calendar)
        s.handle("ax.trusted", lambda b, p: self.ok({"trusted": True}))
        s.handle("ax.texts", self.ax)
        self._feeding = None

    async def ok(self, body):
        return body

    async def capture_start(self, body, payload):
        async def feed():
            seq = 0
            while True:
                for track in ("mic", "system"):
                    data = bytes([seq % 256]) * 50
                    self.packets[track] += data
                    self.server.publish("audio.aac", {"track": track, "seq": seq, "packets": 1}, data)
                seq += 1
                await asyncio.sleep(0.01)
        self._feeding = asyncio.create_task(feed())
        return {"tracks": body["tracks"]}

    async def capture_stop(self, body, payload):
        self._feeding.cancel()
        for track in ("mic", "system"):
            self.packets[track] += b"END"
            self.server.publish("audio.aac", {"track": track, "packets": 1, "last": True}, b"END")
        return {}

    async def windows(self, body, payload):
        return {"windows": [{"window_id": 1, "pid": 100, "title": "Zoom Meeting", "w": 1400, "h": 900, "layer": 0}],
                "displays": [{"display_id": 7, "w": 100, "h": 100, "main": True}]}

    async def capture(self, body, payload):
        h = self.shots[min(self.captured, len(self.shots) - 1)]
        self.captured += 1
        return ({"width": 1400, "height": 900, "format": "jpeg", "dhash": h, "mean": 120, "spread": 40,
                 "wall_ms": int(time.time() * 1000), "mono_ns": time.monotonic_ns()}, b"\xff\xd8 jpeg " + h.encode())

    async def calendar(self, body, payload):
        now = int(time.time() * 1000)
        return {"events": [{"id": "cal-1", "title": "Renewal call", "start_ms": now - 60_000, "end_ms": now + 1800_000,
                            "url": "https://x.zoom.us/j/1", "attendees": [
                                {"name": "Ann Lee", "email": "ann@x.com", "is_organizer": True},
                                {"name": "Me", "email": "me@x.com", "is_current_user": True}]}]}

    async def ax(self, body, payload):
        self.caption_reads += 1
        text = "Let's look at the renewal" if self.caption_reads > 1 else "Let's look at"
        return {"nodes": [{"depth": 0, "role": "AXWindow", "title": "Zoom"},
                          {"depth": 1, "role": "AXGroup", "desc": "Captions"},
                          {"depth": 2, "role": "AXStaticText", "value": f"Ann Lee: {text}"}]}


class WholeCallTests(unittest.TestCase):
    def test_detected_call_is_recorded_into_the_store(self):
        from icapture.service import ICaptureService
        from istore.service import IStoreService
        d = Path(tempfile.mkdtemp(prefix="pcc", dir="/tmp"))
        paths = Paths(d)

        async def go():
            ios = FakeIOS(paths)
            await ios.server.start()
            store_svc = IStoreService(paths, argon2={"memory_kib": 8192, "iterations": 1, "lanes": 1})
            store_task = asyncio.create_task(store_svc.run())
            cap = ICaptureService(paths, session_options={"screenshot_every": 0.15, "captions_every": 0.1})
            cap.detector.config = Config(debounce=0.2, grace=0.4)
            cap_task = asyncio.create_task(cap.run())
            c = await Client("istore", paths).connect()
            await c.call("store.setup", {"passphrase": "correct horse battery"})
            await c.call("store.lock")  # the call happens before unlock
            calls = []
            ic = await Client("icapture", paths).connect()
            await ic.subscribe("call", lambda b, p: calls.append(b["state"]))
            while ios.server.subscriber_count("activity") == 0:
                await asyncio.sleep(0.02)
            zoom = on(ZOOM)
            for _ in range(15):
                ios.server.publish("activity", {"apps": [zoom]})
                await asyncio.sleep(0.05)
            await asyncio.sleep(0.6)
            for _ in range(12):
                ios.server.publish("activity", {"apps": []})
                await asyncio.sleep(0.05)
            for _ in range(100):
                if calls == ["started", "ended"]:
                    break
                await asyncio.sleep(0.05)
            self.assertEqual(calls, ["started", "ended"])

            r = await c.call("store.unlock", {"passphrase": "correct horse battery"})
            self.assertEqual(r["failed"], 0)
            ev = (await c.call("store.query", {"table": "event"}))["rows"]
            self.assertEqual(len(ev), 1)
            ev = ev[0]
            self.assertEqual((ev["source_app"], ev["title"], ev["calendar_event_id"]), ("Zoom", "Renewal call", "cal-1"))
            self.assertEqual(ev["processing_state"], "recorded")
            self.assertGreater(ev["duration"], 0.5)
            media = (await c.call("store.query", {"table": "media", "where": {"event_id": ev["id"]}}))["rows"]
            audio = {m["kind"]: m for m in media if m["kind"].startswith("audio")}
            for track, kind in (("mic", "audio_mic"), ("system", "audio_system")):
                _, data = await c.request("media.read", {"id": audio[kind]["id"]})
                self.assertEqual(data, bytes(ios.packets[track]), f"{track} audio stored whole and in order")
            shots = [m for m in media if m["kind"] == "screenshot"]
            firsts = sorted((m for m in shots if not m["duplicate_of"]), key=lambda m: m["wall_ms"])
            dups = sorted((m for m in shots if m["duplicate_of"]), key=lambda m: m["wall_ms"])
            self.assertEqual(len(firsts), 2, "first and different screen")
            self.assertEqual(dups[0]["duplicate_of"], firsts[0]["id"], "the near-repeat points at the first")
            self.assertTrue(all(m["duplicate_of"] == firsts[1]["id"] for m in dups[1:]))
            self.assertTrue(all(m["bytes"] == 0 for m in dups))
            caps = (await c.call("store.query", {"table": "caption", "where": {"event_id": ev["id"]}}))["rows"]
            self.assertEqual([(x["speaker_name"], x["text"]) for x in caps], [("Ann Lee", "Let's look at the renewal")])
            # Attendees from the calendar were spooled while locked and added at unlock.
            att = (await c.call("store.attendees", {"event_id": ev["id"]}))["attendees"]
            self.assertEqual(sorted((x["name"], bool(x["is_me"])) for x in att), [("Ann Lee", False), ("Me", True)])
            await c.close()
            await ic.close()
            await cap.stop()
            await store_svc.stop()
            await asyncio.gather(cap_task, store_task)
            await ios.server.close()

        try:
            asyncio.run(go())
        finally:
            shutil.rmtree(d, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
