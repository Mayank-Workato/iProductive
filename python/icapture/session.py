"""One call, from detection to the end: the meeting row, the calendar match, both audio tracks,
a screenshot every 10 s and the captions. Everything is stored through iStore, which spools it
when locked, so a call is recorded even before you unlock."""
from __future__ import annotations

import asyncio
import json
import logging
import time
import uuid

from pc_common.channel import ChannelError, Client
from pc_common.clock import now_ms

from . import calendar, screens
from .captions import CaptionTracker, caption_area, parse_lines
from .chat import ChatTracker, chat_area, is_me, parse_messages
from .detector import Call

log = logging.getLogger("pc.icapture")

SCREENSHOT_EVERY_S = 10.0
CAPTIONS_EVERY_S = 1.0
TRACKS = {"mic": "audio_mic", "system": "audio_system"}


def local_time_zone() -> str | None:
    try:
        import os
        link = os.readlink("/etc/localtime")
        return link.split("zoneinfo/")[-1] if "zoneinfo/" in link else None
    except OSError:
        return None


class CallSession:
    def __init__(self, call: Call, ios: Client, store: Client, publish, manual: bool = False,
                 screenshot_every: float = SCREENSHOT_EVERY_S, captions_every: float = CAPTIONS_EVERY_S):
        self.call, self.ios, self.store, self.publish, self.manual = call, ios, store, publish, manual
        self.event_id = str(uuid.uuid4())
        self.started_ms = int(call.started_at * 1000)
        self.screenshot_every, self.captions_every = screenshot_every, captions_every
        self.finder = screens.DuplicateFinder()
        self.paths: dict[str, str] = {}
        self.captions = CaptionTracker()
        self.chat = ChatTracker()
        self.counts = {"screenshots": 0, "duplicates": 0, "blank": 0, "captions": 0, "chat": 0, "audio_packets": 0}
        self.notes: list[str] = []
        self._uploads: dict[str, str] = {}
        self._queues: dict[str, asyncio.Queue] = {}
        self._loops: list[asyncio.Task] = []
        self._writers: list[asyncio.Task] = []
        self._sub: int | None = None

    # ------------------------------------------------------------ helpers

    async def put(self, table: str, rows: list[dict], **kw) -> dict | None:
        try:
            return await self.store.call("store.put", {"table": table, "rows": rows, **kw})
        except ChannelError as e:
            log.error("store.put %s failed: %s", table, e.code)
            self.notes.append(f"store {table}: {e.code}")
            return None

    def info(self) -> dict:
        return {"event_id": self.event_id, "app": self.call.app_name, "title": self.call.title,
                "started_ms": self.started_ms, "manual": self.manual, **self.counts, "notes": self.notes[-5:]}

    # ------------------------------------------------------------ start

    async def start(self) -> None:
        await self.put("event", [{
            "id": self.event_id, "kind": "meeting", "source_app": self.call.app_name, "title": self.call.title,
            "started_at": self.call.started_at, "app_bundle_id": self.call.bundle_id,
            "time_zone": local_time_zone(), "processing_state": "recording",
            "metadata_json": json.dumps({"detected": not self.manual, "pid": self.call.pid}),
        }])
        self.publish("call", {"state": "started", **self.info()})
        await self._match_calendar()
        await self._start_audio()
        self._loops.append(asyncio.create_task(self._screenshot_loop()))
        self._loops.append(asyncio.create_task(self._caption_loop()))

    async def _match_calendar(self) -> None:
        try:
            events = (await self.ios.call("calendar.events", {"from_ms": self.started_ms - 3 * 3600_000,
                                                               "to_ms": self.started_ms + 3 * 3600_000}))["events"]
        except ChannelError as e:
            self.notes.append(f"calendar: {e.code}")
            return
        match = calendar.best_match(events, self.started_ms, self.call.app_name, self.call.bundle_id)
        if not match:
            return
        row = {"id": self.event_id, "calendar_event_id": match["id"], "scheduled_start": match["start_ms"] / 1000,
               "scheduled_end": match["end_ms"] / 1000, "location": match.get("url") or match.get("location")}
        if match.get("title"):
            row["title"] = match["title"]
            self.call.title = match["title"]
        await self.put("event", [row])
        if match.get("attendees"):
            try:
                await self.store.call("store.set_attendees", {"event_id": self.event_id,
                                                             "attendees": match["attendees"]})
            except ChannelError as e:
                # Locked: the calendar event id is kept, so attendees can be added after unlock.
                self.notes.append(f"attendees: {e.code}")

    async def _start_audio(self) -> None:
        for track, kind in TRACKS.items():
            try:
                r = await self.store.call("media.begin", {"row": {
                    "event_id": self.event_id, "kind": kind, "mime": "audio/aac", "wall_ms": self.started_ms,
                    "original_name": f"{track}.aac"}})
                self._uploads[track] = r["upload"]
            except ChannelError as e:
                self.notes.append(f"audio {track} storage: {e.code}")
            q: asyncio.Queue = asyncio.Queue()
            self._queues[track] = q
            self._writers.append(asyncio.create_task(self._writer(track, q)))
        self._sub = await self.ios.subscribe("audio.aac", self._on_aac)
        try:
            await self.ios.call("capture.start", {"tracks": list(TRACKS)})
        except ChannelError as e:
            self.notes.append(f"capture: {e.code} {e.message[:120]}")
            log.error("capture.start failed: %s", e.code)

    def _on_aac(self, body: dict, payload: bytes) -> None:
        q = self._queues.get(body.get("track"))
        if q is not None:
            q.put_nowait((body, payload))

    async def _writer(self, track: str, q: asyncio.Queue) -> None:
        """Appends one track's packets in order; finishes the file after the last packet."""
        while True:
            body, payload = await q.get()
            upload = self._uploads.get(track)
            if payload and upload:
                try:
                    await self.store.call("media.append", {"upload": upload}, payload)
                    self.counts["audio_packets"] += body.get("packets", 0)
                except ChannelError as e:
                    self.notes.append(f"audio {track}: {e.code}")
            if body.get("last"):
                if upload:
                    try:
                        await self.store.call("media.finish", {"upload": upload})
                    except ChannelError as e:
                        self.notes.append(f"audio {track} finish: {e.code}")
                return

    # ------------------------------------------------------------ screenshots

    async def _screenshot_loop(self) -> None:
        while True:
            try:
                await self.screenshot()
            except asyncio.CancelledError:
                raise
            except ChannelError as e:
                if not self.notes or not self.notes[-1].startswith("screenshot"):
                    self.notes.append(f"screenshot: {e.code} {e.message[:120]}")
            except Exception:  # noqa: BLE001
                log.exception("screenshot failed")
            await asyncio.sleep(self.screenshot_every)

    async def screenshot(self) -> dict | None:
        listing = await self.ios.call("screen.windows")
        target = screens.choose_target(self.call.pid, self.call.bundle_id, listing["windows"], listing["displays"])
        if not target:
            return None
        why = target.pop("why")
        meta, image = await self.ios.request("screen.capture", {**target, "max_side": 1920, "format": "jpeg"})
        if screens.is_blank(meta["spread"]):
            self.counts["blank"] += 1
            return None
        text = await self._ocr(image)
        window = next((w for w in listing["windows"] if w["window_id"] == target.get("window_id")), None)
        common = {"event_id": self.event_id, "kind": "screenshot", "mime": "image/jpeg", "width": meta["width"],
                  "height": meta["height"], "fingerprint": meta["dhash"], "wall_ms": meta["wall_ms"],
                  "mono_ns": meta["mono_ns"], "window_title": window.get("title") if window else None,
                  "metadata_json": json.dumps({"target": target, "why": why})}
        dup = self.finder.match(meta["dhash"], text)
        if dup is not None:
            row = {**common, "id": str(uuid.uuid4()), "duplicate_of": dup.media_id, "path": self.paths[dup.media_id],
                   "bytes": 0, "created_at": time.time()}
            await self.put("media", [row])
            self.counts["duplicates"] += 1
        else:
            row = (await self.store.call("media.put", {"row": common}, image))["row"]
            self.finder.add(screens.Shot(row["id"], meta["dhash"], text))
            self.paths[row["id"]] = row["path"]
            self.counts["screenshots"] += 1
        self.publish("screenshot", {"event_id": self.event_id, "media_id": row["id"],
                                    "duplicate_of": row.get("duplicate_of"), "text": text,
                                    "wall_ms": meta["wall_ms"]})
        return row

    async def _ocr(self, image: bytes) -> str | None:
        """Screen text helps tell slides apart; skipped until iOSService offers OCR."""
        try:
            r = await self.ios.request("ocr.read", {}, image, timeout=10)
            return "\n".join(l["text"] for l in r[0].get("lines", []))
        except ChannelError:
            return None

    # ------------------------------------------------------------ captions

    async def _caption_loop(self) -> None:
        try:
            trusted = (await self.ios.call("ax.trusted"))["trusted"]
        except ChannelError:
            trusted = False
        if not trusted:
            self.notes.append("captions: Accessibility permission is off for iOSService")
            return
        while True:
            try:
                await self.read_captions()
            except asyncio.CancelledError:
                raise
            except ChannelError as e:
                log.warning("captions: %s", e.code)
            except Exception:  # noqa: BLE001
                log.exception("captions failed")
            await asyncio.sleep(self.captions_every)

    async def read_captions(self) -> int:
        nodes = (await self.ios.call("ax.texts", {"pid": self.call.pid}, timeout=5))["nodes"]
        lines = parse_lines(caption_area(nodes, self.call.bundle_id))
        new, changed = self.captions.update(lines, now_ms())
        rows = [{"id": r.id, "event_id": self.event_id, "kind": "caption", "speaker_name": r.speaker,
                 "text": r.text, "source_app": self.call.app_name, "wall_ms": r.wall_ms, "created_at": time.time()}
                for r in new + changed]
        if rows:
            await self.put("caption", rows)
            for r in rows:
                self.publish("caption", r)
        self.counts["captions"] = len(self.captions.rows)
        await self.read_chat(nodes)
        return len(rows)

    async def read_chat(self, nodes: list[dict]) -> int:
        """Meeting chat from the same Accessibility read; each message stored once, with its sender."""
        new = self.chat.update(parse_messages(chat_area(nodes, self.call.bundle_id)))
        if not new:
            return 0
        now = time.time()
        rows = [{"id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"chat:{self.event_id}:{key}")), "event_id": self.event_id,
                 "source": "meeting_chat", "external_id": f"{self.event_id}:{key}", "sender_name": sender,
                 "body": text, "sent_at": now, "is_from_me": int(is_me(sender)),
                 "metadata_json": json.dumps({"app": self.call.app_name, "time_shown": when})}
                for key, sender, when, text in new]
        await self.put("message", rows)
        for r in rows:
            self.publish("chat", {k: r[k] for k in ("id", "event_id", "sender_name", "body", "sent_at", "is_from_me")})
        self.counts["chat"] += len(rows)
        return len(rows)

    # ------------------------------------------------------------ stop

    async def stop(self, duration: float | None = None) -> dict:
        for t in self._loops:
            t.cancel()
        try:
            await self.ios.call("capture.stop")
        except ChannelError as e:
            self.notes.append(f"capture stop: {e.code}")
            for q in self._queues.values():
                q.put_nowait(({"last": True}, b""))
        writers = self._writers
        try:
            await asyncio.wait_for(asyncio.gather(*writers, return_exceptions=True), 15)
        except asyncio.TimeoutError:
            self.notes.append("audio: last packets did not arrive")
            for t in writers:
                t.cancel()
        if self._sub is not None:
            await self.ios.unsubscribe(self._sub)
        ended = time.time()
        if duration is None:
            duration = ended - self.call.started_at
        await self.put("event", [{"id": self.event_id, "ended_at": self.call.started_at + duration,
                                  "duration": duration, "processing_state": "recorded"}])
        info = {**self.info(), "duration": duration}
        self.publish("call", {"state": "ended", **info})
        try:
            await self.store.call("store.backup", {}, timeout=120)
        except ChannelError:
            pass  # locked or no backup folder; the daily backup catches up
        return info
