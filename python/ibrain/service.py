"""iBrain: suggestions during calls, memory search, and the work done after calls.

During a call it reads the final transcript lines (iParse topic `transcript`) and every 15 s, when there are new
lines, asks the local model for action items, reminders, a coaching nudge and questions it can help answer.
Answers come from your own history (iStore) and from knowledge servers through iConnect (the search phrase is
the only thing that leaves the Mac). Only suggestions that do not repeat an earlier one are stored and sent.

iBrain talks only to project apps and to its own model helpers on 127.0.0.1.

Methods
    brain.status                                   -> models, calls, memory, settings
    brain.suggestions {event_id?, status?, limit?} -> suggestions (newest first)
    brain.act {id, action: accept|dismiss|edit|reopen, text?, owner?, due?} -> suggestion (+ action_item)
    brain.search {query, limit?, kinds?}           -> hits [{kind, id, score, text, title, ts, event_id}]
    brain.ask {question}                           -> answer, sources
    brain.cycle {event_id}                         -> suggestions made now (normally every interval_s)
    brain.index {budget_s?}                        -> indexed
    brain.models                                   -> chat [..], embed [..]
    brain.home {day?}                              -> digest, today (calendar + briefs), overdue, due_today,
                                                      counts, waiting (messages nobody answered)
    brain.meetings {limit?, before?, query?}       -> recorded meetings with attendees, notes headline, items
    brain.meeting {id}                             -> meeting, attendees, notes, brief, items, transcript, chat,
                                                      coaching
    brain.people {query?, limit?} / brain.person {id}
    brain.items {status?, direction?, person_id?, event_id?, limit?} -> items (with their source), counts
    brain.item {id, action: accept|done|dismiss|reopen|edit, text?, owner?, due?} -> item
    brain.summarize {event_id, force?} / brain.brief {event_id, force?} / brain.digest {day?, force?}
    brain.coaching {event_id}                      -> talk numbers, WSS coverage, rubric, strengths, try_next
    brain.coach {event_id}                         -> the same, worked out again
    brain.trends {limit?}                          -> your numbers over recent calls, and averages
    brain.drafts {status?, event_id?, limit?}      -> drafts, counts (proposed, failed)
    brain.propose {kind: follow_up|reply|calendar, event_id? | message_id? | item_id?, start?, end?, force?}
                                                   -> draft (status proposed; stored here only)
    brain.draft {id, action: edit|approve|retry|discard, subject?, body?, recipients?, detail?} -> draft
                                                   (approve is your click in iShow: iConnect then creates it
                                                   as a Gmail/Slack draft or a calendar entry; never sent)
    settings.get / settings.set {model?, live?, interval_s?, window_s?, idle_unload_s?, knowledge?, index?,
                                 me_name?, insights?, digest_hour?, coaching?, wss?, drafts?}
Topics
    brain.suggestion {suggestion row with detail}  new or changed
    brain.cycle {event_id, made, skipped, seconds, error?}
    brain.changed {what: items|notes|brief|digest|coaching|drafts, id?}

Between calls (store unlocked, model installed, no call): meeting notes after each call, commitments in new
messages (every 30 min), briefs for meetings in the next 3 hours (every 10 min), and the digest once a day
after digest_hour (with a notification).
"""
from __future__ import annotations

import asyncio
import base64
import json
import time
import uuid
from array import array
from pathlib import Path

from pc_common.channel import ChannelError, Client
from pc_common.service import Service, main as _main

from . import coaching, diarize, drafting, home, insights, llm, people, prompts, speakers
from .live import LiveCall, dedupe_key, due_date, owner_key, said_before, similar
from .memory import Memory, index_loop

DEFAULTS = {"model": "qwen3.5-9b", "embed_model": "embeddinggemma-2", "live": True, "interval_s": 15,
            "window_s": 180, "idle_unload_s": 600, "knowledge": True, "index": True, "me_name": "",
            "insights": True, "digest_hour": 7, "coaching": True, "wss": True, "drafts": True}
KINDS = ("action_item", "reminder", "nudge", "answer")
# Cosine similarity a memory hit needs (EmbeddingGemma: related text about 0.8, unrelated about 0.55).
CONTEXT_MIN, ANSWER_MIN = 0.65, 0.62


class IBrainService(Service):
    app = "ibrain"

    def __init__(self, paths=None):
        super().__init__(paths)
        self.store = Client("istore", self.paths)
        self.connect = Client("iconnect", self.paths)
        self.capture = Client("icapture", self.paths)
        self.parse = Client("iparse", self.paths)
        self.ios = Client("iosservice", self.paths)
        self.settings_path = self.paths.base / "settings" / "ibrain.json"
        self.settings = self._load_settings()
        self.chat = llm.LlamaServer(self.paths.base, "chat", self.settings["model"], self.paths.logs)
        self.embedder = llm.LlamaServer(self.paths.base, "embed", self.settings["embed_model"], self.paths.logs)
        self.memory = Memory(self.store, self.embedder)
        self.calls: dict[str, LiveCall] = {}
        self.cycling: dict[str, asyncio.Task] = {}
        self.recent: dict[str, dict] = {}   # suggestions of calls in progress, by id (readable while locked)
        self.store_state = "down"
        self.me_name: str | None = None
        # async fn(service, event_id), run in order once the after-call transcript is stored
        self.aftercall_jobs: list = [job_speakers, job_notes, job_coaching, job_follow_up]
        self.state = insights.State(self.paths.base)
        self.insight_task: asyncio.Task | None = None
        self.last_brief = self.last_commit = 0.0
        self.after_waits: dict[str, asyncio.Event] = {}
        self.last_merge = 0.0
        self._tasks: set[asyncio.Task] = set()
        self._loops: list[asyncio.Task] = []
        for name, fn in {
            "brain.status": self.m_status, "brain.suggestions": self.m_suggestions, "brain.act": self.m_act,
            "brain.search": self.m_search, "brain.ask": self.m_ask, "brain.cycle": self.m_cycle,
            "brain.index": self.m_index, "brain.models": self.m_models,
            "brain.home": self._read(home.home), "brain.meetings": self._read(home.meetings),
            "brain.meeting": self._read(home.meeting), "brain.people": self._read(home.people),
            "brain.person": self._read(home.person), "brain.items": self._read(home.items),
            "brain.item": self._read(home.item), "brain.summarize": self.m_summarize, "brain.brief": self.m_brief,
            "brain.digest": self.m_digest,
            "brain.coaching": self._read(self._scorecard), "brain.coach": self.m_coach,
            "brain.trends": self._read(lambda svc, b: coaching.trends(svc.store, int(b.get("limit") or 20))),
            "brain.drafts": self._read(drafting.list_drafts), "brain.propose": self.m_propose,
            "brain.draft": self._read(self._draft_act),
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
        if s["model"] not in llm.CHAT_MODELS:
            s["model"] = DEFAULTS["model"]
        return s

    def _save_settings(self) -> None:
        self.paths.ensure(self.settings_path.parent)
        tmp = self.settings_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.settings, indent=2))
        tmp.replace(self.settings_path)

    async def m_settings_get(self, body, payload):
        return dict(self.settings)

    async def m_settings_set(self, body, payload):
        checks = {
            "model": lambda v: v in llm.CHAT_MODELS,
            "embed_model": lambda v: v in llm.EMBED_MODELS,
            "live": lambda v: isinstance(v, bool), "knowledge": lambda v: isinstance(v, bool),
            "index": lambda v: isinstance(v, bool),
            "interval_s": lambda v: isinstance(v, (int, float)) and 5 <= v <= 300,
            "window_s": lambda v: isinstance(v, (int, float)) and 30 <= v <= 900,
            "idle_unload_s": lambda v: isinstance(v, (int, float)) and v >= 60,
            "me_name": lambda v: isinstance(v, str) and len(v) <= 80,
            "insights": lambda v: isinstance(v, bool),
            "coaching": lambda v: isinstance(v, bool), "wss": lambda v: isinstance(v, bool),
            "drafts": lambda v: isinstance(v, bool),
            "digest_hour": lambda v: isinstance(v, int) and not isinstance(v, bool) and 0 <= v <= 23,
        }
        for k, v in body.items():
            if k not in checks:
                raise ChannelError("bad_request", f"unknown setting {k}")
            if not checks[k](v):
                raise ChannelError("bad_request", f"{k}: value not allowed")
        old_model = self.settings["model"]
        self.settings.update(body)
        self._save_settings()
        if self.settings["model"] != old_model:
            self.chat.stop()
            self.chat = llm.LlamaServer(self.paths.base, "chat", self.settings["model"], self.paths.logs)
        return dict(self.settings)

    # ------------------------------------------------------------ life

    def status(self):
        if self.store_state != "unlocked":
            state = {"down": "waiting_for_store"}.get(self.store_state, self.store_state)
        elif not self.chat.installed():
            state = "degraded"
        else:
            state = "ok"
        return state, {"store": self.store_state, "model": self.chat.key, "model_installed": self.chat.installed(),
                       "model_running": self.chat.running, "calls": list(self.calls),
                       "error": self.chat.error}

    async def on_start(self) -> None:
        for client, topic, fn in ((self.store, "store.state", self._on_store_state),
                                  (self.capture, "call", self._on_call),
                                  (self.capture, "caption", self._on_caption),
                                  (self.parse, "transcript", self._on_transcript),
                                  (self.parse, "transcript.done", self._on_transcript_done)):
            try:
                await client.subscribe(topic, fn, timeout=2)
            except ChannelError:
                pass  # kept: sent once that app comes up
        self._loops = [asyncio.create_task(self._live_loop()), asyncio.create_task(self._house_loop()),
                       asyncio.create_task(index_loop(self.memory, self._can_index))]
        self._spawn(self._sync_state())
        self._spawn(self._pick_up_call())

    async def on_stop(self) -> None:
        for t in self._loops + list(self._tasks):
            t.cancel()
        self.chat.stop()
        self.embedder.stop()
        for c in (self.store, self.connect, self.capture, self.parse, self.ios):
            await c.close()

    def _spawn(self, coro) -> asyncio.Task:
        t = asyncio.create_task(coro)
        self._tasks.add(t)
        t.add_done_callback(self._tasks.discard)
        return t

    def _can_think(self) -> bool:
        return (self.settings["insights"] and self.store_state == "unlocked" and not self.calls
                and self.chat.installed())

    async def _insights(self) -> None:
        """Briefs, commitments and the digest, one after another; stops when a call starts."""
        now = time.time()
        jobs = []
        if now - self.last_brief > 600:
            self.last_brief = now
            jobs.append(("brief", insights.briefs_due))
        if now - self.last_commit > 1800:
            self.last_commit = now
            jobs.append(("items", insights.commitments))
        day = time.strftime("%Y-%m-%d")
        if time.localtime().tm_hour >= self.settings["digest_hour"] and self.state.get("digest_day") != day:
            jobs.append(("digest", self._daily_digest))
        for what, job in jobs:
            if not self._can_think():
                return
            try:
                if await job(self):
                    self.server.publish("brain.changed", {"what": what})
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001
                self.log.exception("%s job failed", what)

    async def _daily_digest(self, _svc=None) -> bool:
        day = time.strftime("%Y-%m-%d")
        r = await insights.digest(self)
        self.state.set("digest_day", day)
        if r:
            try:
                await self.ios.call("notify", {"title": "Your day", "body": r["headline"][:180]}, timeout=5)
            except ChannelError:
                pass
        return bool(r)

    def _read(self, fn):
        async def handler(body, payload):
            if self.store_state != "unlocked":
                raise ChannelError("locked", "the store is locked")
            return await fn(self, body or {})
        return handler

    def _need_model(self) -> None:
        if self.store_state != "unlocked":
            raise ChannelError("locked", "the store is locked")
        if not self.chat.installed():
            raise ChannelError("unavailable", f"the model {self.chat.key} is not installed")

    async def m_summarize(self, body, payload):
        self._need_model()
        r = await insights.summarize_meeting(self, body.get("event_id") or "", force=bool(body.get("force", True)))
        if r:
            self.server.publish("brain.changed", {"what": "notes", "id": body.get("event_id")})
        return r or {"summary_id": None, "text": None, "items": 0}

    async def m_brief(self, body, payload):
        self._need_model()
        r = await insights.brief_for(self, body.get("event_id") or "", force=bool(body.get("force", True)))
        if r:
            self.server.publish("brain.changed", {"what": "brief", "id": body.get("event_id")})
        return r or {"summary_id": None, "text": None}

    async def m_digest(self, body, payload):
        self._need_model()
        r = await insights.digest(self, body.get("day"), force=bool(body.get("force", True)))
        if r:
            self.server.publish("brain.changed", {"what": "digest", "id": r["day"]})
        return r or {"summary_id": None, "text": None}

    async def _scorecard(self, svc, body: dict) -> dict:
        eid = body.get("event_id") or ""
        m = (await self.store.call("store.query", {"table": "coaching_metric", "where": {"event_id": eid},
                                                   "limit": 500}))["rows"]
        n = (await self.store.call("store.query", {"table": "coaching_note", "where": {"event_id": eid},
                                                   "order_by": "created_at", "limit": 100}))["rows"]
        return coaching.scorecard(m, n)

    async def m_coach(self, body, payload):
        if self.store_state != "unlocked":
            raise ChannelError("locked", "the store is locked")
        eid = body.get("event_id") or ""
        r = await coaching.coach_meeting(self, eid, force=True, wss=self.settings["wss"])
        if r is None:
            raise ChannelError("not_found", "no transcript with your voice for that meeting")
        self.server.publish("brain.changed", {"what": "coaching", "id": eid})
        return await self._scorecard(self, {"event_id": eid})

    async def m_propose(self, body, payload):
        if self.store_state != "unlocked":
            raise ChannelError("locked", "the store is locked")
        kind, force = body.get("kind"), bool(body.get("force"))
        if kind == "calendar":
            d = await drafting.calendar_for_item(self, body.get("item_id") or "", body.get("start"), body.get("end"),
                                                 force=force)
        elif kind in ("follow_up", "reply"):
            self._need_model()
            if kind == "follow_up":
                d = await drafting.follow_up(self, body.get("event_id") or "", force=force)
                if d is None:
                    raise ChannelError("not_found", "nobody outside your company with an email address on that call")
            else:
                d = await drafting.reply(self, body.get("message_id") or "", force=force)
        else:
            raise ChannelError("bad_request", "kind must be follow_up, reply or calendar")
        self.server.publish("brain.changed", {"what": "drafts", "id": d["id"]})
        return d

    async def _draft_act(self, svc, body: dict) -> dict:
        d = await drafting.act(self, body)
        self.server.publish("brain.changed", {"what": "drafts", "id": d["id"]})
        return d

    def _can_index(self) -> bool:
        return self.settings["index"] and self.store_state == "unlocked" and not self.calls

    def _on_store_state(self, body, payload) -> None:
        self.store_state = body.get("state") or "down"
        if self.store_state == "unlocked":
            self._spawn(self._load_me())

    async def _sync_state(self) -> None:
        try:
            self.store_state = (await self.store.call("store.status", timeout=5)).get("state") or "down"
        except ChannelError:
            self.store_state = "down"
        if self.store_state == "unlocked":
            await self._load_me()

    async def _load_me(self) -> None:
        try:
            rows = (await self.store.call("store.query", {"table": "person", "where": {"is_me": 1}, "limit": 1}))["rows"]
            if rows and rows[0].get("name"):
                self.me_name = rows[0]["name"]
        except ChannelError:
            pass

    def me(self) -> str:
        return self.settings["me_name"] or self.me_name or "the user"

    async def _pick_up_call(self) -> None:
        """A call already in progress when iBrain starts."""
        try:
            st = await self.capture.call("call.status", timeout=3)
        except ChannelError:
            return
        info = st.get("call") or {}
        if st.get("active") and info.get("event_id"):
            self._on_call({"state": "started", **info}, b"")

    async def _house_loop(self) -> None:
        """Keeps the store state current and stops idle model helpers."""
        while True:
            try:
                await asyncio.sleep(30)
                await self._sync_state()
                idle = float(self.settings["idle_unload_s"])
                if not self.calls and self.chat.running and self.chat.idle_for() > idle and not self.chat.busy.locked():
                    self.chat.stop()
                if self.embedder.running and self.embedder.idle_for() > idle:
                    self.embedder.stop()
                if self.store_state == "unlocked" and not self.calls and time.time() - self.last_merge > 600:
                    self.last_merge = time.time()
                    merged = await people.merge_job(self.store)
                    if merged:
                        self.log.info("merged %d duplicate people", merged)
                if self._can_think() and (self.insight_task is None or self.insight_task.done()):
                    self.insight_task = self._spawn(self._insights())
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001
                self.log.exception("house loop")

    # ------------------------------------------------------------ calls

    def _on_call(self, body, payload) -> None:
        eid = body.get("event_id")
        if not eid:
            return
        if body.get("state") == "started" and eid not in self.calls:
            self.calls[eid] = LiveCall(eid, body.get("start_ms") or body.get("started_ms"), body.get("title"),
                                       body.get("app"))
            self.calls[eid].names = speakers.LiveNames()
            if self.settings["live"] and self.chat.installed():
                self._spawn(self.chat.start())   # load the model while people say hello
            self._spawn(self._meeting_info(self.calls[eid], force=True))
        elif body.get("state") == "ended" and eid in self.calls:
            self._spawn(self._end_call(eid))
            self._spawn(self._after_call_when_ready(eid))

    async def _end_call(self, eid: str) -> None:
        call = self.calls.get(eid)
        if call is None:
            return
        task = self.cycling.get(eid)
        if task and not task.done():
            await asyncio.wait([task], timeout=120)
        if self.settings["live"] and call.has_new():
            try:
                await self.cycle(call)
            except Exception:  # noqa: BLE001
                self.log.exception("last cycle failed")
        self.calls.pop(eid, None)
        for k in [k for k, v in self.recent.items() if v.get("event_id") == eid]:
            self.recent.pop(k, None)

    def _on_transcript(self, body, payload) -> None:
        call = self.calls.get(body.get("event_id"))
        if call is not None:
            call.add(body)

    def _on_caption(self, body, payload) -> None:
        call = self.calls.get(body.get("event_id"))
        if call is not None and call.names is not None:
            call.names.add(body)

    def _on_transcript_done(self, body, payload) -> None:
        eid = body.get("event_id")
        if eid in self.after_waits:
            self.after_waits[eid].set()
        elif eid:
            self._spawn(self._after_call(eid))   # an older call iParse transcribed again

    async def _after_call_when_ready(self, eid: str, wait_s: float = 2700) -> None:
        """After-call work waits for iParse's after-call transcript (better lines, final speakers), or runs
        without it when that does not come (Whisper off or the store locked for long)."""
        ev = self.after_waits.setdefault(eid, asyncio.Event())
        try:
            await asyncio.wait_for(ev.wait(), wait_s)
        except asyncio.TimeoutError:
            pass
        self.after_waits.pop(eid, None)
        await self._after_call(eid)

    async def _after_call(self, eid: str) -> None:
        for _ in range(2880):            # the work needs the store: wait for an unlock (up to a day)
            if self.store_state == "unlocked":
                break
            await asyncio.sleep(30)
        for job in self.aftercall_jobs:
            try:
                await job(self, eid)
            except Exception:  # noqa: BLE001
                self.log.exception("after-call job %s failed", getattr(job, "__name__", job))

    async def _meeting_info(self, call: LiveCall, force: bool = False) -> None:
        if not force and time.time() - call.meeting_at < 120:
            return
        call.meeting_at = time.time()
        try:
            ev = (await self.store.call("store.get", {"table": "event", "id": call.event_id}))["row"] or {}
            att = (await self.store.call("store.attendees", {"event_id": call.event_id}))["attendees"]
        except ChannelError:
            return
        names = [a.get("name") or a.get("email") for a in att if not a.get("is_me") and (a.get("name") or a.get("email"))]
        call.meeting = {"title": ev.get("title") or call.title, "attendees": names,
                        "attendee_ids": [a.get("person_id") or a.get("id") for a in att],
                        "scheduled_end": ev.get("scheduled_end")}

    async def _live_loop(self) -> None:
        while True:
            try:
                await asyncio.sleep(1)
                if self.settings["coaching"]:
                    for call in list(self.calls.values()):
                        await self._rule_nudges(call)
                if not self.settings["live"] or not self.chat.installed():
                    continue
                now = time.monotonic()
                for eid, call in list(self.calls.items()):
                    if not call.has_new():
                        continue
                    if call.last_cycle_s and now - call.last_cycle_s < float(self.settings["interval_s"]):
                        continue
                    task = self.cycling.get(eid)
                    if task and not task.done():
                        call.skipped += 1          # behind: the GPU is busy (Whisper comes first)
                        call.last_cycle_s = now
                        continue
                    call.last_cycle_s = now
                    self.cycling[eid] = self._spawn(self._cycle_logged(call))
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001
                self.log.exception("live loop")

    async def _cycle_logged(self, call: LiveCall) -> None:
        t0 = time.monotonic()
        err = None
        made: list = []
        try:
            made = await self.cycle(call)
        except (llm.ModelError, ChannelError) as e:
            err = str(e)
            self.log.warning("cycle for %s failed: %s", call.event_id, e)
        self.server.publish("brain.cycle", {"event_id": call.event_id, "made": len(made), "skipped": call.skipped,
                                            "seconds": round(time.monotonic() - t0, 2), "error": err})

    async def cycle(self, call: LiveCall) -> list[dict]:
        """One round of suggestions for a call: returns the new suggestions (already stored and sent)."""
        lines, new_from = call.window(float(self.settings["window_s"]))
        if new_from >= len(lines):
            return []
        await self._meeting_info(call)
        new_lines = lines[new_from:]
        context = await self._context(call, " ".join(x["text"] for x in new_lines)[-800:])
        msgs = prompts.live_messages(self.me(), call.meeting or {"title": call.title}, lines, new_from, context,
                                     [t for _, t in call.sent])
        answer, info = await self.chat.chat_json(msgs, prompts.LIVE_SCHEMA, max_tokens=600)
        call.mark_covered(lines)
        call.cycles += 1
        window = (new_lines[0]["wall_ms"], new_lines[-1]["end_ms"])
        made = []
        for item in answer.get("action_items") or []:
            text = (item.get("text") or "").strip()
            owner, direction = (item.get("owner") or "").strip(), item.get("direction") or "unknown"
            if text and not await self._repeat(call, "action_item", text, owner_key(owner, direction)):
                due = (item.get("due") or "").strip()
                made.append(self._suggestion(call, "action_item", text, {
                    "owner": owner, "direction": direction, "due": due, "due_date": due_date(due)}, window))
        for kind, key in (("reminder", "reminders"), ("nudge", "nudges")):
            for item in answer.get(key) or []:
                text = (item.get("text") or "").strip()
                if text and not await self._repeat(call, kind, text, ""):
                    made.append(self._suggestion(call, kind, text, {}, window))
        for s in made:
            await self._save(s)
        for q in (answer.get("questions") or [])[:2]:
            question, phrase = (q.get("question") or "").strip(), (q.get("search") or "").strip()
            if not question or any(similar(question, x.get("detail", {}).get("question", ""))
                                   for x in self.recent.values() if x["event_id"] == call.event_id):
                continue
            s = await self._answer(call, question, phrase, window)
            if s:
                await self._save(s)
                made.append(s)
        return made

    async def _repeat(self, call: LiveCall, kind: str, text: str, owner: str) -> bool:
        """Said before in the same words, or (with the embedding model) in other words by the same owner."""
        if call.is_repeat(text):
            return True
        if not self.embedder.installed():
            return False
        try:
            vec = (await self.embedder.embed([self.memory.doc(text)]))[0]
        except llm.ModelError:
            return False
        if said_before(vec, kind, owner, call.sent_vecs):
            return True
        call.sent_vecs.append({"kind": kind, "owner": owner, "vec": vec})
        return False

    async def _context(self, call: LiveCall, recent_text: str) -> list[str]:
        out = []
        ids = set(call.meeting.get("attendee_ids") or [])
        firsts = {n.split()[0].lower() for n in call.meeting.get("attendees") or [] if n and n.split()}
        try:
            items = (await self.store.call("store.query", {"table": "action_item", "where": {"status": "open"},
                                                           "order_by": "created_at desc", "limit": 200}))["rows"]
        except ChannelError:
            items = []
        for a in items:
            owner = (a.get("owner_name") or "").split()
            if (a.get("owner_person_id") in ids) or (owner and owner[0].lower() in firsts):
                due = time.strftime(" due %b %d", time.localtime(a["due_date"])) if a.get("due_date") else ""
                out.append(f"Open item: {a['text']} (owner {a.get('owner_name') or 'unknown'}{due})")
            if len(out) >= 3:
                break
        if recent_text.strip() and self.embedder.installed():
            hits = await self.memory.search(recent_text, limit=3, kinds=["message", "summary", "action_item", "segment"],
                                            exclude_event=call.event_id, min_score=CONTEXT_MIN, text_search=False)
            for h in hits:
                when = time.strftime("%b %d", time.localtime(h["ts"])) if h.get("ts") else ""
                out.append(f"{h.get('title') or h['kind']} ({when}): {' '.join(h['text'].split())[:220]}")
        return out

    async def _answer(self, call: LiveCall, question: str, phrase: str, window) -> dict | None:
        snippets = []
        if self.settings["knowledge"] and phrase:
            try:
                r = await self.connect.call("connect.search", {"query": phrase, "limit": 3, "app": "ibrain"}, timeout=30)
                snippets += r.get("snippets") or []
            except ChannelError:
                pass
        for h in await self.memory.search(question, limit=3, exclude_event=call.event_id, min_score=ANSWER_MIN):
            snippets.append({"source": "Your history", "title": h.get("title") or "", "text": h["text"][:700],
                             "ref": {"kind": h["kind"], "id": h["id"]}})
        if not snippets:
            return None
        ans, info = await self.chat.chat_json(prompts.answer_messages(self.me(), question, snippets),
                                              prompts.ANSWER_SCHEMA, max_tokens=200)
        text = (ans.get("answer") or "").strip()
        if not text:
            return None
        used = [snippets[i - 1] for i in ans.get("used") or [] if isinstance(i, int) and 1 <= i <= len(snippets)]
        return self._suggestion(call, "answer", text, {"question": question, "search": phrase,
                                                        "snippets": used or snippets[:1]}, window)

    def _suggestion(self, call: LiveCall, kind: str, text: str, detail: dict, window) -> dict:
        call.sent.append((kind, text))
        now = time.time()
        return {"id": str(uuid.uuid4()), "event_id": call.event_id, "kind": kind, "text": text, "detail": detail,
                "status": "new", "model": self.chat.key, "window_start_ms": window[0], "window_end_ms": window[1],
                "created_at": now, "updated_at": now}

    async def _rule_nudges(self, call: LiveCall) -> None:
        """Coaching rules (no model): a long monologue, most of the talking. Each at most every 5 minutes."""
        now = time.time()
        if now - call.rules_at < 5:
            return
        call.rules_at = now
        now_ms = int(now * 1000)
        for rule, text in coaching.live_nudges(call.ordered(), now_ms, (now_ms - call.started_ms) / 1000):
            if now - call.nudged.get(rule, 0) < coaching.NUDGE_COOLDOWN_S:
                continue
            call.nudged[rule] = now
            s = self._suggestion(call, "nudge", text, {"rule": rule}, (now_ms - 60_000, now_ms))
            s["model"] = "rules"
            await self._save(s)

    async def _save(self, s: dict) -> None:
        row = {k: v for k, v in s.items() if k != "detail"}
        row["detail_json"] = s.get("detail") or {}
        self.recent[s["id"]] = s
        try:
            await self.store.call("store.put", {"table": "suggestion", "rows": [row]})
        except ChannelError as e:
            self.log.warning("suggestion not stored: %s", e)
        self.server.publish("brain.suggestion", s)

    # ------------------------------------------------------------ methods

    async def m_status(self, body, payload):
        return {"models": {"chat": self.chat.summary(), "embed": self.embedder.summary()},
                "calls": {eid: {"lines": len(c.lines), "cycles": c.cycles, "skipped": c.skipped,
                                "suggestions": len(c.sent)} for eid, c in self.calls.items()},
                "memory": {"indexed": self.memory.indexed, "last_run": self.memory.last_run,
                           "error": self.memory.last_error},
                "store": self.store_state, "settings": dict(self.settings)}

    async def m_models(self, body, payload):
        def info(kind, table):
            return [{"key": k, "name": v["name"], "bytes": v["bytes"],
                     "installed": llm.model_file(self.paths.base, v["file"]).exists(),
                     "selected": k == self.settings["model" if kind == "chat" else "embed_model"]}
                    for k, v in table.items()]
        return {"chat": info("chat", llm.CHAT_MODELS), "embed": info("embed", llm.EMBED_MODELS),
                "runner": str(llm.find_binary()) if llm.find_binary() else None}

    async def m_suggestions(self, body, payload):
        eid, status = body.get("event_id"), body.get("status")
        limit = int(body.get("limit") or 200)
        out = {}
        try:
            where = {k: v for k, v in (("event_id", eid), ("status", status)) if v}
            for r in (await self.store.call("store.query", {"table": "suggestion", "where": where,
                                                            "order_by": "created_at desc", "limit": limit}))["rows"]:
                out[r["id"]] = _with_detail(r)
        except ChannelError as e:
            if e.code != "locked":
                raise
        for s in self.recent.values():
            if (not eid or s["event_id"] == eid) and (not status or s["status"] == status):
                out[s["id"]] = s
        return {"suggestions": sorted(out.values(), key=lambda s: s["created_at"], reverse=True)[:limit]}

    async def _find(self, sid: str) -> dict:
        if sid in self.recent:
            return self.recent[sid]
        row = (await self.store.call("store.get", {"table": "suggestion", "id": sid}))["row"]
        if row is None:
            raise ChannelError("not_found", "no such suggestion")
        return _with_detail(row)

    async def m_act(self, body, payload):
        s = dict(await self._find(str(body.get("id") or "")))
        action = body.get("action")
        if action not in ("accept", "dismiss", "edit", "reopen"):
            raise ChannelError("bad_request", "action is accept, dismiss, edit or reopen")
        detail = dict(s.get("detail") or {})
        if body.get("text") is not None:
            text = " ".join(str(body["text"]).split())
            if not text:
                raise ChannelError("bad_request", "text is empty")
            s["text"] = text
        if body.get("owner") is not None:
            detail["owner"] = str(body["owner"]).strip()
        if body.get("due") is not None:
            detail["due"] = str(body["due"]).strip()
            detail["due_date"] = due_date(detail["due"])
        now = time.time()
        item = None
        if action == "accept":
            s["status"] = "accepted"
        elif action == "dismiss":
            s["status"] = "dismissed"
        elif action == "reopen":
            s["status"] = "new"
        if s["kind"] == "action_item" and (action == "accept" or detail.get("action_item_id")):
            item = await self._action_item(s, detail, action, now)
            detail["action_item_id"] = item["id"]
        s["detail"], s["updated_at"] = detail, now
        row = {"id": s["id"], "text": s["text"], "status": s["status"], "detail_json": detail, "updated_at": now}
        await self.store.call("store.put", {"table": "suggestion", "rows": [row]})
        if s["id"] in self.recent:
            self.recent[s["id"]] = s
        self.server.publish("brain.suggestion", s)
        return {"suggestion": s, "action_item": item}

    async def _action_item(self, s: dict, detail: dict, action: str, now: float) -> dict:
        owner = detail.get("owner") or ""
        mine = detail.get("direction") == "mine" or owner.lower() in ("me", "i", "you")
        status = {"dismiss": "dismissed", "reopen": "open"}.get(action, "open")
        person = None
        if mine:
            owner = self.me() if self.me() != "the user" else "me"
        else:
            person = await self._person_for(s["event_id"], owner)
        item = {"id": detail.get("action_item_id") or str(uuid.uuid4()), "text": s["text"], "owner_name": owner or None,
                "owner_person_id": person, "direction": "mine" if mine else (detail.get("direction") or "unknown"),
                "due_date": detail.get("due_date"), "status": status, "confidence": 0.8, "source_kind": "call",
                "source_event_id": s["event_id"], "source_timestamp": (s.get("window_start_ms") or 0) / 1000 or None,
                "dedupe_key": dedupe_key(s["text"]), "suggestion_id": s["id"], "model": s.get("model"),
                "updated_at": now}
        if not detail.get("action_item_id"):
            item["created_at"] = now
        await self.store.call("store.put", {"table": "action_item", "rows": [item]})
        return item

    async def _person_for(self, event_id: str, name: str) -> str | None:
        if not name:
            return None
        try:
            att = (await self.store.call("store.attendees", {"event_id": event_id}))["attendees"]
        except ChannelError:
            return None
        first = name.split()[0].lower()
        for a in att:
            n = (a.get("name") or "").lower()
            if n == name.lower() or (n.split() and n.split()[0] == first):
                return a.get("person_id") or a.get("id")
        return None

    async def m_search(self, body, payload):
        q = " ".join(str(body.get("query") or "").split())
        if not q:
            raise ChannelError("bad_request", "query is empty")
        return {"hits": await self.memory.search(q, int(body.get("limit") or 10), body.get("kinds"))}

    async def m_ask(self, body, payload):
        q = " ".join(str(body.get("question") or "").split())
        if not q:
            raise ChannelError("bad_request", "question is empty")
        hits = await self.memory.search(q, limit=6)   # the model picks the snippets that answer
        snippets = [{"source": h.get("title") or h["kind"], "text": h["text"][:900],
                     "ref": {"kind": h["kind"], "id": h["id"], "event_id": h.get("event_id"), "ts": h.get("ts")}}
                    for h in hits]
        if not snippets:
            return {"answer": "", "sources": []}
        ans, _ = await self.chat.chat_json(prompts.answer_messages(self.me(), q, snippets), prompts.ANSWER_SCHEMA,
                                           max_tokens=300)
        used = [snippets[i - 1] for i in ans.get("used") or [] if isinstance(i, int) and 1 <= i <= len(snippets)]
        return {"answer": (ans.get("answer") or "").strip(), "sources": used}

    async def m_cycle(self, body, payload):
        call = self.calls.get(body.get("event_id"))
        if call is None:
            raise ChannelError("not_found", "no call in progress with that id")
        task = self.cycling.get(call.event_id)
        if task and not task.done():
            await task
        call.last_cycle_s = time.monotonic()
        self.cycling[call.event_id] = asyncio.ensure_future(self.cycle(call))
        return {"suggestions": await self.cycling[call.event_id]}

    async def m_index(self, body, payload):
        return {"indexed": await self.memory.index_some(float(body.get("budget_s") or 20))}


async def job_speakers(svc: "IBrainService", event_id: str) -> None:
    """Names the Them lines; with speaker separation installed, by voice too (and keeps voiceprints)."""
    voices, voice_people, prints = None, None, {}
    if diarize.available(svc.paths.base):
        try:
            samples, offset = await diarize.load_track(svc.store, svc.ios, event_id)
            if samples is not None and len(samples) > diarize.RATE * 5:
                att = (await svc.store.call("store.attendees", {"event_id": event_id}))["attendees"]
                n = len([a for a in att if not a.get("is_me")]) or None
                turns = await asyncio.to_thread(diarize.separate, svc.paths.base, samples, n)
                prints = await asyncio.to_thread(diarize.voiceprints, svc.paths.base, samples, turns)
                segs = (await svc.store.call("store.query", {"table": "transcript_segment", "where": {
                    "event_id": event_id, "track": "system"}, "limit": 10000}, timeout=30))["rows"]
                diarize.label_segments(segs, turns, offset)
                voices = {sg["id"]: sg["voice"] for sg in segs if "voice" in sg}
                known = await _voiceprints(svc.store)
                voice_people = {}
                for v, vec in prints.items():
                    pid, score = diarize.best_person(vec, known)
                    if pid:
                        p = (await svc.store.call("store.get", {"table": "person", "id": pid}))["row"]
                        if p:
                            voice_people[v] = (pid, p["name"])
        except Exception:  # noqa: BLE001
            svc.log.exception("speaker separation failed for %s; naming from captions only", event_id)
            voices, voice_people, prints = None, None, {}
    r = await speakers.name_meeting(svc.store, event_id, voices, voice_people)
    rows = [{"owner_kind": "voice", "owner_id": pid, "model": diarize.VOICE_MODEL, "dim": len(prints[v]),
             "vector": {"$b64": base64.b64encode(array("f", prints[v]).tobytes()).decode()}, "created_at": time.time()}
            for v, pid in (r.get("voices") or {}).items() if v in prints]
    if rows:
        await svc.store.call("store.put", {"table": "embedding", "rows": rows,
                                           "conflict": ["owner_kind", "owner_id", "model"]})
    svc.log.info("named %s lines of %s (%d voiceprints)", r.get("named"), event_id, len(rows))


async def job_notes(svc: "IBrainService", event_id: str) -> None:
    """Meeting notes and suggested action items, once the after-call transcript (with names) is stored."""
    if not (svc.settings["insights"] and svc.chat.installed()):
        return
    for _ in range(480):              # a call that started meanwhile has the model first (up to 4 hours)
        if not svc.calls:
            break
        await asyncio.sleep(30)
    r = await insights.summarize_meeting(svc, event_id)
    if r:
        svc.log.info("notes for %s: %d new items in %.1f s", event_id, r["items"], r.get("seconds") or 0)
        svc.server.publish("brain.changed", {"what": "notes", "id": event_id})


async def job_coaching(svc: "IBrainService", event_id: str) -> None:
    """Talk numbers after every call; WSS coverage and the rubric after customer calls (model installed)."""
    if not svc.settings["coaching"]:
        return
    for _ in range(480):              # the model is the live call's first
        if not svc.calls:
            break
        await asyncio.sleep(30)
    r = await coaching.coach_meeting(svc, event_id, wss=svc.settings["wss"])
    if r:
        svc.log.info("coaching for %s: %s call, %d WSS areas covered", event_id, r.get("call_type"),
                     len(r.get("covered") or {}))
        svc.server.publish("brain.changed", {"what": "coaching", "id": event_id})


async def job_follow_up(svc: "IBrainService", event_id: str) -> None:
    """Proposes a follow-up email after a customer call (from its notes). It waits in iShow for you."""
    if not (svc.settings["drafts"] and svc.settings["insights"] and svc.chat.installed()):
        return
    if await coaching.is_internal(svc.store, event_id) is not False:
        return                        # internal, or nobody with an email address
    for _ in range(480):
        if not svc.calls:
            break
        await asyncio.sleep(30)
    have = (await svc.store.call("store.query", {"table": "draft", "where": {"event_id": event_id, "kind": "email"},
                                                 "limit": 1}))["rows"]
    if have:
        return
    d = await drafting.follow_up(svc, event_id)
    if d:
        svc.log.info("proposed a follow-up email for %s", event_id)
        svc.server.publish("brain.changed", {"what": "drafts", "id": d["id"]})


async def _voiceprints(store) -> dict[str, list[float]]:
    rows = (await store.call("store.query", {"table": "embedding", "where": {
        "owner_kind": "voice", "model": diarize.VOICE_MODEL}, "limit": 5000}))["rows"]
    out = {}
    for r in rows:
        a = array("f")
        a.frombytes(base64.b64decode(r["vector"]["$b64"]))
        out[r["owner_id"]] = list(a)
    return out


def _with_detail(row: dict) -> dict:
    out = {k: v for k, v in row.items() if k != "detail_json"}
    d = row.get("detail_json")
    try:
        out["detail"] = json.loads(d) if isinstance(d, str) else (d or {})
    except ValueError:
        out["detail"] = {}
    return out


def main(argv=None):
    if argv and argv[0] == "standin":
        from .standin import main as standin
        return standin(argv[1:])
    if argv and argv[0] == "bench":
        from .bench import main as bench
        return bench(argv[1:])
    _main(IBrainService, argv)
