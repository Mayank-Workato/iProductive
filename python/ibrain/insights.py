"""Work iBrain does between calls with the local model: meeting notes after a call, commitments found in Slack and
Gmail, a brief before each meeting, and a morning digest. Action items found this way are stored as "suggested":
they show in iShow to accept, edit or dismiss, like the ones from a live call. A new item that repeats an open
one (same words, or same meaning and owner) is not added again.
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import logging
import re
import time
import uuid
from pathlib import Path

from . import insights_prompts as P
from .live import SAME_MEANING, dedupe_key, due_date, owner_key, similar
from .memory import speaker
from .prompts import clock

log = logging.getLogger("pc.ibrain.insights")
PART_WORDS = 3500
BRIEF_AHEAD_S = 3 * 3600
LATE_S = 6 * 3600
COMMIT_HINT = re.compile(
    r"\b(i'll|i will|we'll|we will|i can|let me|can you|could you|would you|please|pls|by (mon|tue|wed|thu|fri|"
    r"sat|sun|tomorrow|eod|end of|next)|deadline|due|follow[- ]?up|send|share|review|schedule|draft|prepare|"
    r"je vais|pourrais-tu|pouvez-vous|merci de|ich werde|kannst du|könnten sie|bitte)\b", re.I)


# ---------------------------------------------------------------- state

class State:
    """Small non-secret bookkeeping (timestamps, a day) in state/ibrain.json."""

    def __init__(self, base: Path):
        self.path = base / "state" / "ibrain.json"
        try:
            self.d = json.loads(self.path.read_text())
        except (FileNotFoundError, ValueError):
            self.d = {}

    def get(self, k, default=None):
        return self.d.get(k, default)

    def set(self, k, v) -> None:
        self.d[k] = v
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.d))
        tmp.replace(self.path)


# ---------------------------------------------------------------- action items

async def add_items(svc, items: list[dict], source: dict, resolve=None, status: str = "suggested") -> list[dict]:
    """Stores model-found action items that do not repeat an open or suggested one. source: source_kind,
    source_event_id or source_message_id, source_timestamp. resolve: async fn(owner name) -> person id."""
    if not items:
        return []
    store = svc.store
    existing = (await store.call("store.query", {"table": "action_item", "where": {
        "status": ["open", "suggested"]}, "order_by": "created_at desc", "limit": 1000}))["rows"]
    if source.get("source_event_id"):
        existing += (await store.call("store.query", {"table": "action_item", "where": {
            "source_event_id": source["source_event_id"]}, "limit": 500}))["rows"]
    me = svc.me()
    out, now = [], time.time()
    for it in items:
        text = " ".join((it.get("text") or "").split())
        if not text:
            continue
        okey = owner_key(it.get("owner") or "", it.get("direction") or "")
        if any(similar(text, e["text"]) for e in existing + out):
            continue
        mine = okey == "me"
        owner = (me if me != "the user" else "me") if mine else (it.get("owner") or "").strip() or None
        if await _same_meaning(svc, text, owner, okey, existing):
            continue
        person = await resolve(owner) if resolve and owner and not mine else None
        out.append({"id": str(uuid.uuid4()), "text": text, "owner_name": owner, "owner_person_id": person,
                    "direction": "mine" if mine else (it.get("direction") or "unknown"),
                    "due_date": due_date(it.get("due") or "", now), "status": status, "confidence": 0.7,
                    "dedupe_key": dedupe_key(text), "model": svc.chat.key, "created_at": now, "updated_at": now,
                    **source})
    if out:
        await store.call("store.put", {"table": "action_item", "rows": out})
    return out


async def _same_meaning(svc, text: str, owner: str | None, okey: str, existing: list[dict]) -> bool:
    """Same meaning as an open or suggested item with the same owner. Both sides are embedded as documents, the
    way Memory indexes action items, so the scores match the live repeat rule."""
    if not existing or not svc.embedder.installed():
        return False
    try:
        doc = f"{text} (owner: {owner})" if owner else text
        vec = (await svc.embedder.embed([svc.memory.doc(doc)]))[0]
        hits = (await svc.store.call("store.vector_search", {
            "model": svc.memory.model, "vector": {"$b64": base64.b64encode(vec.tobytes()).decode()},
            "limit": 5, "kinds": ["action_item"]}))["hits"]
    except Exception:  # noqa: BLE001
        return False
    by_id = {e["id"]: e for e in existing}
    return any(h["score"] >= SAME_MEANING and h["owner_id"] in by_id
               and owner_key(by_id[h["owner_id"]].get("owner_name") or "",
                             by_id[h["owner_id"]].get("direction") or "") == okey for h in hits)


# ---------------------------------------------------------------- meeting notes

async def transcript_lines(store, event_id: str) -> tuple[dict, list[dict]]:
    ev = (await store.call("store.get", {"table": "event", "id": event_id}))["row"]
    segs = (await store.call("store.query", {"table": "transcript_segment", "where": {"event_id": event_id},
                                             "order_by": "start_time", "limit": 20000}, timeout=30))["rows"]
    # Per track: the after-call lines when there are any, else the live ones.
    keep = []
    for track in {s.get("track") for s in segs}:
        mine = [s for s in segs if s.get("track") == track]
        after = [s for s in mine if s.get("engine") == "whisper-after"]
        keep += after or mine
    keep.sort(key=lambda s: s.get("start_time") or 0)
    return ev or {}, [{"t": s.get("start_time") or 0, "end": s.get("end_time") or s.get("start_time") or 0,
                       "speaker": speaker(s), "me": s.get("track") == "mic", "language": s.get("language"),
                       "text": (s.get("text") or "").strip()}
                      for s in keep if (s.get("text") or "").strip()]


def _parts(lines: list[dict], words: int | None = None) -> list[list[dict]]:
    words = words or PART_WORDS
    parts, cur, n = [], [], 0
    for x in lines:
        w = len(x["text"].split())
        if cur and n + w > words:
            parts.append(cur)
            cur, n = [], 0
        cur.append(x)
        n += w
    if cur:
        parts.append(cur)
    return parts


def _render(lines: list[dict]) -> str:
    return "\n".join(f"[{clock(x['t'])}] {x['speaker']}: {x['text']}" for x in lines)


async def summarize_meeting(svc, event_id: str, force: bool = False) -> dict | None:
    """Notes of a recorded meeting (summary row kind "meeting") and its action items (suggested)."""
    store = svc.store
    if not force:
        have = (await store.call("store.query", {"table": "summary", "where": {"event_id": event_id, "kind": "meeting"},
                                                 "limit": 1}))["rows"]
        if have:
            return None
    ev, lines = await transcript_lines(store, event_id)
    if len(lines) < 3:
        return None
    me = svc.me()
    att = (await store.call("store.attendees", {"event_id": event_id}))["attendees"]
    head = f"Meeting: {ev.get('title') or 'untitled'}\nAttendees: " + ", ".join(a["name"] for a in att if a.get("name"))
    parts = _parts(lines)
    items: list[dict] = []
    if len(parts) == 1:
        body = head + "\n\nTranscript:\n" + _render(lines)
    else:
        notes = []
        for i, part in enumerate(parts):
            r, _ = await svc.chat.chat_json([{"role": "system", "content": P.PART_SYSTEM.format(me=me)},
                                             {"role": "user", "content": f"{head}\nPart {i + 1} of {len(parts)}:\n"
                                                                         + _render(part)}],
                                            P.PART_SCHEMA, max_tokens=900, timeout=240)
            notes += [f"(part {i + 1}) {n}" for n in r.get("notes") or []]
            items += r.get("action_items") or []
        body = head + "\n\nNotes from each part of the meeting:\n" + "\n".join(f"- {n}" for n in notes)
    r, info = await svc.chat.chat_json([{"role": "system", "content": P.SUMMARY_SYSTEM.format(me=me)},
                                        {"role": "user", "content": body}], P.SUMMARY_SCHEMA, max_tokens=1400,
                                       timeout=300)
    items += r.get("action_items") or []
    text = "\n".join(f"- {b}" for b in r.get("summary") or [])
    if r.get("decisions"):
        text += "\n\nDecisions\n" + "\n".join(f"- {d}" for d in r["decisions"])
    if r.get("open_questions"):
        text += "\n\nOpen questions\n" + "\n".join(f"- {q}" for q in r["open_questions"])
    sid = str(uuid.uuid5(uuid.NAMESPACE_URL, f"summary:meeting:{event_id}"))
    await store.call("store.put", {"table": "summary", "rows": [{
        "id": sid, "kind": "meeting", "event_id": event_id, "text": text.strip(), "model": svc.chat.key,
        "created_at": time.time()}]})
    added = await add_items(svc, items, {"source_kind": "call_summary", "source_event_id": event_id,
                                         "source_timestamp": ev.get("started_at")})
    return {"summary_id": sid, "text": text.strip(), "items": len(added), "seconds": info.get("seconds")}


# ---------------------------------------------------------------- commitments in messages

async def commitments(svc, batch: int = 12, max_batches: int = 5) -> int:
    """Action items in Slack, Gmail and meeting-chat messages read since the last run. Only messages that look
    like they hold a task go to the model. Messages can arrive late (a mailbox read every few minutes), so each
    run looks back 6 hours past its mark and skips the ids it has already seen."""
    st = svc.state
    mark = float(st.get("messages_after", time.time() - 3 * 86400))
    seen = set(st.get("messages_seen", []))
    rows = (await svc.store.call("store.query", {"table": "message", "where": {
        "sent_at": {">": mark - LATE_S}, "source": ["slack", "gmail", "meeting_chat"]}, "order_by": "sent_at",
        "limit": 1000}))["rows"]
    rows = [r for r in rows if r["id"] not in seen]
    if not rows:
        return 0
    likely = [r for r in rows if COMMIT_HINT.search(f"{r.get('subject') or ''} {r.get('body') or ''}")]
    todo = likely[:batch * max_batches]
    # Up to the last message looked at; when some likely ones wait for the next run, stop before them.
    done = rows if len(todo) == len(likely) else [r for r in rows if r["sent_at"] <= todo[-1]["sent_at"]]
    me, added = svc.me(), 0

    async def sender_or_attendee(m: dict, owner: str) -> str | None:
        first = owner.split()[0].lower()
        if m.get("sender_person_id") and (m.get("sender_name") or "").lower().split()[:1] == [first]:
            return m["sender_person_id"]
        if m.get("event_id"):
            return await svc._person_for(m["event_id"], owner)
        return None

    for i in range(0, len(todo), batch):
        chunk = todo[i:i + batch]
        listing = []
        for r in chunk:
            who = "me" if r.get("is_from_me") else (r.get("sender_name") or "someone")
            subj = f" — {r['subject']}" if r.get("subject") else ""
            listing.append(f"{who} on {r.get('source')}{subj}: {' '.join((r.get('body') or '').split())[:700]}")
        res, _ = await svc.chat.chat_json([{"role": "system", "content": P.COMMIT_SYSTEM.format(me=me)},
                                           {"role": "user", "content": P.numbered(listing)}],
                                          P.COMMIT_SCHEMA, max_tokens=900, timeout=180)
        by_msg: dict[int, list[dict]] = {}
        for it in res.get("items") or []:
            k = it.get("message")
            if isinstance(k, int) and 1 <= k <= len(chunk):
                by_msg.setdefault(k, []).append(it)
        for k, its in by_msg.items():
            m = chunk[k - 1]
            added += len(await add_items(
                svc, its, {"source_kind": m.get("source") or "message", "source_message_id": m["id"],
                           "source_event_id": m.get("event_id"), "source_timestamp": m.get("sent_at")},
                resolve=lambda owner, m=m: sender_or_attendee(m, owner)))
    newest = max(r["sent_at"] for r in done)
    st.set("messages_seen", (list(st.get("messages_seen", [])) + [r["id"] for r in done])[-3000:])
    st.set("messages_after", max(mark, newest))
    return added


# ---------------------------------------------------------------- briefs

async def people_context(store, person_ids: list[str], exclude_event: str | None = None, days: int = 30) -> dict:
    """Earlier meetings (with their notes), open items and recent messages involving these people."""
    if not person_ids:
        return {"meetings": [], "items": [], "messages": []}
    links = (await store.call("store.query", {"table": "event_attendee", "where": {"person_id": person_ids},
                                              "limit": 2000}))["rows"]
    eids = list({l["event_id"] for l in links} - {exclude_event})
    meetings = (await store.call("store.query", {"table": "event", "where": {
        "id": eids, "kind": "meeting", "started_at": {"<": time.time()}}, "order_by": "started_at desc",
        "limit": 3}))["rows"] if eids else []
    notes = (await store.call("store.query", {"table": "summary", "where": {
        "event_id": [m["id"] for m in meetings], "kind": "meeting"}, "limit": 10}))["rows"] if meetings else []
    note_by = {n["event_id"]: n["text"] for n in notes}
    items = (await store.call("store.query", {"table": "action_item", "where": {
        "status": "open", "owner_person_id": person_ids}, "limit": 20}))["rows"]
    items += (await store.call("store.query", {"table": "action_item", "where": {
        "status": "open", "source_event_id": [m["id"] for m in meetings]}, "limit": 20}))["rows"] if meetings else []
    seen = set()
    items = [i for i in items if not (i["id"] in seen or seen.add(i["id"]))]
    msgs = (await store.call("store.query", {"table": "message", "where": {
        "sender_person_id": person_ids, "sent_at": {">": time.time() - days * 86400}}, "order_by": "sent_at desc",
        "limit": 10}))["rows"]
    return {"meetings": [{**m, "notes": note_by.get(m["id"])} for m in meetings], "items": items, "messages": msgs}


async def brief_for(svc, event_id: str, force: bool = False) -> dict | None:
    store = svc.store
    sid = str(uuid.uuid5(uuid.NAMESPACE_URL, f"summary:brief:{event_id}"))
    if not force and (await store.call("store.get", {"table": "summary", "id": sid}))["row"]:
        return None
    ev = (await store.call("store.get", {"table": "event", "id": event_id}))["row"]
    if ev is None:
        return None
    att = [a for a in (await store.call("store.attendees", {"event_id": event_id}))["attendees"] if not a.get("is_me")]
    ctx = await people_context(store, [a["id"] for a in att], exclude_event=event_id)
    if not (ctx["meetings"] or ctx["items"] or ctx["messages"]):
        text = "No earlier meetings, open items or recent messages with these people."
    else:
        parts = [f"Meeting: {ev.get('title') or 'untitled'} at "
                 f"{time.strftime('%a %H:%M', time.localtime(ev.get('started_at') or time.time()))}",
                 "Attendees: " + ", ".join(a["name"] for a in att if a.get("name"))]
        for m in ctx["meetings"]:
            day = time.strftime("%b %d", time.localtime(m.get("started_at") or 0))
            parts.append(f"\nEarlier meeting {day}: {m.get('title')}\n{m.get('notes') or '(no notes)'}")
        if ctx["items"]:
            parts.append("\nOpen action items:\n" + "\n".join(
                f"- {i['text']} (owner {i.get('owner_name') or 'unknown'}"
                + (time.strftime(", due %b %d", time.localtime(i['due_date'])) if i.get("due_date") else "") + ")"
                for i in ctx["items"]))
        if ctx["messages"]:
            parts.append("\nRecent messages:\n" + "\n".join(
                f"- {m.get('sender_name') or '?'} ({m.get('source')}, "
                f"{time.strftime('%b %d', time.localtime(m.get('sent_at') or 0))}): "
                f"{' '.join((m.get('body') or '').split())[:300]}" for m in ctx["messages"]))
        r, _ = await svc.chat.chat_json([{"role": "system", "content": P.BRIEF_SYSTEM.format(me=svc.me())},
                                         {"role": "user", "content": "\n".join(parts)}], P.BRIEF_SCHEMA,
                                        max_tokens=700, timeout=180)
        sections = [("Context", r.get("context")), ("Open items", r.get("open_items")),
                    ("Talking points", r.get("talking_points"))]
        text = "\n\n".join(f"{t}\n" + "\n".join(f"- {x}" for x in xs) for t, xs in sections if xs) or \
            "Nothing to prepare from earlier meetings or messages."
    await store.call("store.put", {"table": "summary", "rows": [{
        "id": sid, "kind": "brief", "event_id": event_id, "text": text, "model": svc.chat.key,
        "created_at": time.time()}]})
    return {"summary_id": sid, "text": text}


async def briefs_due(svc, ahead_s: float = BRIEF_AHEAD_S) -> int:
    now = time.time()
    evs = (await svc.store.call("store.query", {"table": "event", "where": {
        "kind": "calendar", "started_at": {">": now, "<": now + ahead_s}}, "order_by": "started_at", "limit": 20}))["rows"]
    n = 0
    for e in evs:
        if await brief_for(svc, e["id"]):
            n += 1
    return n


# ---------------------------------------------------------------- digest

def day_bounds(day: str | None = None) -> tuple[str, float, float]:
    d = dt.date.fromisoformat(day) if day else dt.date.today()
    start = dt.datetime.combine(d, dt.time()).timestamp()
    return d.isoformat(), start, start + 86400


async def waiting_replies(store, since_s: float = 2 * 86400) -> list[dict]:
    """Messages to you from others in the last two days with nothing from you after them in their thread."""
    now = time.time()
    rows = (await store.call("store.query", {"table": "message", "where": {
        "sent_at": {">": now - since_s}, "source": ["slack", "gmail"]}, "order_by": "sent_at", "limit": 2000}))["rows"]
    last_mine: dict[str, float] = {}

    def thread(r):
        if r.get("thread_id"):
            return r["thread_id"]
        if r.get("thread_ref"):
            return f"{r['source']}:{r['thread_ref']}"
        ext = r.get("external_id") or ""
        return f"{r['source']}:{ext.split(':')[0]}" if r.get("source") == "slack" else f"{r['source']}:{ext}"
    for r in rows:
        if r.get("is_from_me"):
            last_mine[thread(r)] = max(last_mine.get(thread(r), 0), r.get("sent_at") or 0)
    out = []
    for r in rows:
        if r.get("is_from_me"):
            continue
        meta = r.get("metadata_json")
        try:
            meta = json.loads(meta) if isinstance(meta, str) else (meta or {})
        except ValueError:
            meta = {}
        why = meta.get("why") or []
        direct = r.get("source") == "gmail" or any(w in why for w in ("dm", "mpim", "mention", "im"))
        if direct and last_mine.get(thread(r), 0) < (r.get("sent_at") or 0):
            out.append(r)
    return out[-15:]


async def digest(svc, day: str | None = None, force: bool = False) -> dict | None:
    store = svc.store
    day, start, end = day_bounds(day)
    sid = str(uuid.uuid5(uuid.NAMESPACE_URL, f"summary:digest:{day}"))
    if not force and (await store.call("store.get", {"table": "summary", "id": sid}))["row"]:
        return None
    now = time.time()
    meetings = (await store.call("store.query", {"table": "event", "where": {
        "kind": "calendar", "started_at": {">=": start, "<": end}}, "order_by": "started_at", "limit": 30}))["rows"]
    overdue = (await store.call("store.query", {"table": "action_item", "where": {
        "status": "open", "due_date": {"<": now}}, "order_by": "due_date", "limit": 20}))["rows"]
    due_today = (await store.call("store.query", {"table": "action_item", "where": {
        "status": "open", "due_date": {">=": now, "<": end}}, "order_by": "due_date", "limit": 20}))["rows"]
    stale = (await store.call("store.query", {"table": "action_item", "where": {
        "status": "open", "due_date": None, "created_at": {"<": now - 7 * 86400}}, "limit": 10}))["rows"]
    suggested = (await store.call("store.count", {"table": "action_item", "where": {"status": "suggested"}}))["count"]
    waiting = await waiting_replies(store)
    parts = [f"Today is {time.strftime('%A %B %d', time.localtime(start))}."]
    if meetings:
        parts.append("Meetings:\n" + "\n".join(
            f"- {time.strftime('%H:%M', time.localtime(m['started_at']))} {m.get('title') or 'untitled'}" for m in meetings))
    for title, items in (("Overdue", overdue), ("Due today", due_today), ("Open for over a week", stale)):
        if items:
            parts.append(f"{title}:\n" + "\n".join(
                f"- {i['text']} (owner {i.get('owner_name') or 'unknown'}"
                + (time.strftime(", due %b %d", time.localtime(i['due_date'])) if i.get("due_date") else "") + ")"
                for i in items))
    if waiting:
        parts.append("Waiting for your reply:\n" + "\n".join(
            f"- {w.get('sender_name') or '?'} on {w.get('source')}: {' '.join((w.get('body') or '').split())[:200]}"
            for w in waiting))
    if len(parts) == 1:
        text, headline = "A clear day: no meetings, nothing due and nobody waiting.", "A clear day."
    else:
        r, _ = await svc.chat.chat_json([{"role": "system", "content": P.DIGEST_SYSTEM.format(me=svc.me())},
                                         {"role": "user", "content": "\n\n".join(parts)}], P.DIGEST_SCHEMA,
                                        max_tokens=500, timeout=180)
        headline = (r.get("headline") or "").strip() or "Your day."
        text = headline + ("\n\n" + "\n".join(f"- {f}" for f in r.get("focus") or []) if r.get("focus") else "")
    if suggested:
        text += f"\n\n{suggested} suggested action item{'s' if suggested != 1 else ''} to review."
    await store.call("store.put", {"table": "summary", "rows": [{
        "id": sid, "kind": "digest", "day": day, "text": text, "model": svc.chat.key, "created_at": now}]})
    return {"summary_id": sid, "day": day, "text": text, "headline": headline,
            "counts": {"meetings": len(meetings), "overdue": len(overdue), "due_today": len(due_today),
                       "waiting": len(waiting)}}
