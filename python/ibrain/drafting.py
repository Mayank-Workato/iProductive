"""Drafts iBrain proposes: a follow-up email after a customer call, a reply to a message waiting for you, and a
calendar entry (on your own calendar, no invitations) for an action item.

A draft is only a row in iStore (status "proposed") until you approve it in iShow. Approving hands it to iConnect,
which creates it as a draft in Gmail or Slack (you send it yourself from there) or as a calendar entry. Nothing is
ever sent by PersonalCoach.

Statuses: proposed -> approved -> created | failed; proposed or failed -> discarded. Edits are allowed while a
draft is proposed or failed (a failed draft goes back to proposed).
"""
from __future__ import annotations

import datetime as dt
import json
import time
import uuid

from pc_common.channel import ChannelError

from .insights import people_context, transcript_lines

DRAFT_SCHEMA = {"type": "object", "properties": {
    "subject": {"type": "string"},
    "body": {"type": "string"},
}, "required": ["subject", "body"]}

FOLLOW_UP_SYSTEM = """You write a short follow-up email from {me} to the people {me} met, right after the call. \
Plain text only (no markdown headings, no bold). Greet them by first name. Thank them in one sentence. Recap \
what was discussed or agreed in 2 to 4 short "- " bullets. Then "Next steps" with who does what and by when, only \
as said in the notes. Close with {me}'s first name. Use only facts from the notes: never invent numbers, prices, \
dates, features, promises or attachments. Write in the language most of the meeting was in. subject: short, \
names the topic."""

REPLY_SYSTEM = """You draft {me}'s reply to the last message in a conversation. Plain text, short, in the \
language and tone of the conversation. Answer what was asked only with facts in the conversation or the \
context; when the answer is not there, say {me} will come back on it (never invent facts, dates or \
commitments). No signature for Slack; for email close with {me}'s first name. subject: for email only, \
"Re: " and the original subject; otherwise ""."""

STATUSES = ("proposed", "approved", "created", "failed", "discarded")
EDITABLE = ("proposed", "failed")


def _json(v, default):
    if isinstance(v, (dict, list)):
        return v
    try:
        return json.loads(v) if v else default
    except (TypeError, ValueError):
        return default


def view(row: dict) -> dict:
    """A draft row as iShow shows it."""
    out = {k: v for k, v in row.items() if k not in ("recipients_json", "detail_json")}
    out["recipients"] = _json(row.get("recipients_json"), [])
    out["detail"] = _json(row.get("detail_json"), {})
    return out


async def list_drafts(svc, body: dict) -> dict:
    where = {}
    if body.get("status"):
        where["status"] = body["status"]
    if body.get("event_id"):
        where["event_id"] = body["event_id"]
    rows = (await svc.store.call("store.query", {"table": "draft", "where": where, "order_by": "updated_at desc",
                                                 "limit": int(body.get("limit") or 100)}))["rows"]
    counts: dict[str, int] = {}
    for s in ("proposed", "failed"):
        counts[s] = len((await svc.store.call("store.query", {"table": "draft", "where": {"status": s},
                                                              "limit": 500}))["rows"])
    return {"drafts": [view(r) for r in rows], "counts": counts}


async def _put(svc, row: dict) -> dict:
    await svc.store.call("store.put", {"table": "draft", "rows": [row]})
    return (await svc.store.call("store.get", {"table": "draft", "id": row["id"]}))["row"]


async def _existing(svc, did: str) -> dict | None:
    return (await svc.store.call("store.get", {"table": "draft", "id": did}))["row"]


async def _save_proposal(svc, did: str, row: dict, force: bool) -> dict:
    """Stores a proposal unless one with this id was already approved, created or discarded."""
    have = await _existing(svc, did)
    if have and have["status"] not in EDITABLE and not force:
        return view(have)
    if have and have["status"] in ("approved",):
        raise ChannelError("busy", "that draft is being created now")
    now = time.time()
    full = {"id": did, "status": "proposed", "error": None, "external_id": None, "approved_at": None,
            "created_at": have["created_at"] if have else now, "updated_at": now, **row}
    for k in ("recipients_json", "detail_json"):
        if not isinstance(full.get(k), str):
            full[k] = json.dumps(full.get(k) or ([] if k == "recipients_json" else {}))
    return view(await _put(svc, full))


def _first_name(name: str | None) -> str:
    return (name or "").split(" ")[0].split("@")[0]


# ---------------------------------------------------------------- follow-up after a call

async def follow_up(svc, event_id: str, force: bool = False) -> dict | None:
    """An email to the call's attendees from outside your company, from the meeting notes and its action items.
    None for internal calls or when there is nobody with an email address to write to."""
    store = svc.store
    ev = (await store.call("store.get", {"table": "event", "id": event_id}))["row"]
    if ev is None:
        raise ChannelError("not_found", "no such meeting")
    att = (await store.call("store.attendees", {"event_id": event_id}))["attendees"]
    me = next((a for a in att if a.get("is_me")), None)
    if me is None:
        rows = (await store.call("store.query", {"table": "person", "where": {"is_me": 1}, "limit": 1}))["rows"]
        me = rows[0] if rows else {}
    domain = (me.get("email") or "").split("@")[-1].lower() if "@" in (me.get("email") or "") else None
    to = [a for a in att if not a.get("is_me") and a.get("email")
          and (domain is None or a["email"].split("@")[-1].lower() != domain)]
    if not to:
        return None
    notes = (await store.call("store.query", {"table": "summary", "where": {"event_id": event_id, "kind": "meeting"},
                                              "limit": 1}))["rows"]
    items = (await store.call("store.query", {"table": "action_item", "where": {
        "source_event_id": event_id, "status": ["open", "suggested", "done"]}, "limit": 40}))["rows"]
    if not notes:
        _, lines = await transcript_lines(store, event_id)
        if len(lines) < 3:
            return None
        text = "\n".join(f"{'You' if l['me'] else l['speaker']}: {l['text']}" for l in lines[-120:])
        source = "Transcript (end of the call):\n" + text
    else:
        source = "Meeting notes:\n" + notes[0]["text"]
    if items:
        source += "\n\nAction items:\n" + "\n".join(
            f"- {i['text']} (owner {i.get('owner_name') or 'unknown'}"
            + (time.strftime(", due %a %b %d", time.localtime(i["due_date"])) if i.get("due_date") else "") + ")"
            for i in items)
    prompt = (f"Meeting: {ev.get('title') or 'untitled'} on "
              f"{time.strftime('%a %b %d', time.localtime(ev.get('started_at') or time.time()))}\n"
              f"Writing to: {', '.join(a.get('name') or a['email'] for a in to)}\n\n{source}")
    r, _ = await svc.chat.chat_json([{"role": "system", "content": FOLLOW_UP_SYSTEM.format(me=svc.me())},
                                     {"role": "user", "content": prompt}], DRAFT_SCHEMA, max_tokens=900, timeout=240)
    body = (r.get("body") or "").strip()
    if not body:
        return None
    did = str(uuid.uuid5(uuid.NAMESPACE_URL, f"draft:follow_up:{event_id}"))
    return await _save_proposal(svc, did, {
        "kind": "email", "event_id": event_id, "subject": (r.get("subject") or ev.get("title") or "Follow-up")[:200],
        "body": body, "recipients_json": [a["email"] for a in to], "model": svc.chat.key,
        "detail_json": {"purpose": "follow_up", "names": [a.get("name") for a in to]}}, force)


# ---------------------------------------------------------------- reply to a message

async def reply(svc, message_id: str, force: bool = False) -> dict:
    store = svc.store
    m = (await store.call("store.get", {"table": "message", "id": message_id}))["row"]
    if m is None:
        raise ChannelError("not_found", "no such message")
    if m["source"] not in ("gmail", "slack"):
        raise ChannelError("bad_request", "replies can be drafted for Gmail and Slack messages")
    meta = _json(m.get("metadata_json"), {})
    thread = []
    if m.get("thread_id"):
        thread = (await store.call("store.query", {"table": "message", "where": {
            "source": m["source"], "thread_id": m["thread_id"], "sent_at": {"<=": m["sent_at"]}},
            "order_by": "sent_at desc", "limit": 8}))["rows"][::-1]
    if not any(t["id"] == m["id"] for t in thread):
        thread.append(m)
    convo = "\n".join(f"{'You' if t.get('is_from_me') else (t.get('sender_name') or '?')}: "
                      f"{' '.join((t.get('body') or '').split())[:800]}" for t in thread)
    ctx = ""
    if m.get("sender_person_id"):
        c = await people_context(store, [m["sender_person_id"]], days=30)
        if c["items"]:
            ctx = "\n\nOpen action items with this person:\n" + "\n".join(f"- {i['text']}" for i in c["items"][:8])
    kind = "email" if m["source"] == "gmail" else "slack"
    prompt = (f"{'Email' if kind == 'email' else 'Slack'} conversation"
              + (f", subject: {m.get('subject')}" if m.get("subject") else "") + f"\n\n{convo}{ctx}")
    r, _ = await svc.chat.chat_json([{"role": "system", "content": REPLY_SYSTEM.format(me=svc.me())},
                                     {"role": "user", "content": prompt}], DRAFT_SCHEMA, max_tokens=600, timeout=180)
    body = (r.get("body") or "").strip()
    if not body:
        raise ChannelError("unavailable", "the model wrote nothing")
    if kind == "email":
        parties = (await store.call("store.query", {"table": "message_party", "where": {
            "message_id": m["id"], "role": "from"}, "limit": 1}))["rows"]
        to = [parties[0]["address"]] if parties and parties[0].get("address") else []
        subj = m.get("subject") or ""
        detail = {"purpose": "reply", "message_ref": m["id"],
                  "reply_to": {"message_id": m["external_id"], "thread_id": m.get("thread_id")}}
        row = {"kind": "email", "subject": subj if subj.lower().startswith("re:") else f"Re: {subj}".strip(),
               "recipients_json": to}
    else:
        cid = meta.get("channel_id") or m["external_id"].split(":")[0]
        root = meta.get("thread_ts")
        if not root and meta.get("channel_type") not in ("im", "mpim"):
            root = meta.get("ts")                       # in a channel, answer in the message's thread
        detail = {"purpose": "reply", "message_ref": m["id"], "channel": cid, "thread_ts": root,
                  "channel_name": meta.get("channel")}
        row = {"kind": "slack", "subject": None, "recipients_json": [m.get("sender_name") or cid]}
    did = str(uuid.uuid5(uuid.NAMESPACE_URL, f"draft:reply:{message_id}"))
    return await _save_proposal(svc, did, {**row, "thread_id": m.get("thread_ref"), "body": body,
                                           "model": svc.chat.key, "detail_json": detail}, force)


# ---------------------------------------------------------------- calendar entry for an item

def default_slot(due: float | None, now: float | None = None, minutes: int = 30) -> tuple[float, float]:
    """Half an hour before the item is due when that is still ahead; otherwise tomorrow at 9:00."""
    now = now or time.time()
    if due and due - minutes * 60 > now + 600:
        return due - minutes * 60, due
    d = dt.date.fromtimestamp(now) + dt.timedelta(days=1)
    while d.weekday() >= 5:
        d += dt.timedelta(days=1)
    start = dt.datetime.combine(d, dt.time(9, 0)).timestamp()
    return start, start + minutes * 60


async def calendar_for_item(svc, item_id: str, start: float | None = None, end: float | None = None,
                            force: bool = False) -> dict:
    store = svc.store
    it = (await store.call("store.get", {"table": "action_item", "id": item_id}))["row"]
    if it is None:
        raise ChannelError("not_found", "no such action item")
    s, e = default_slot(it.get("due_date"))
    start = float(start) if start else s
    end = float(end) if end else (start + (e - s))
    if end <= start:
        raise ChannelError("bad_request", "the end must be after the start")
    lines = [it["text"]]
    if it.get("owner_name"):
        lines.append(f"Owner: {it['owner_name']}")
    if it.get("source_event_id"):
        ev = (await store.call("store.get", {"table": "event", "id": it["source_event_id"]}))["row"]
        if ev:
            lines.append(f"From the meeting {ev.get('title') or 'untitled'} on "
                         f"{time.strftime('%b %d', time.localtime(ev.get('started_at') or 0))}")
    did = str(uuid.uuid5(uuid.NAMESPACE_URL, f"draft:calendar:{item_id}"))
    return await _save_proposal(svc, did, {
        "kind": "calendar", "action_item_id": item_id, "event_id": it.get("source_event_id"),
        "subject": it["text"][:120], "body": "\n".join(lines), "recipients_json": [], "model": None,
        "detail_json": {"purpose": "calendar", "start": start, "end": end, "time_zone": _zone()}}, force)


def _zone() -> str | None:
    import os
    try:
        return os.readlink("/etc/localtime").split("zoneinfo/", 1)[1]
    except (OSError, IndexError):
        return None


# ---------------------------------------------------------------- your actions

async def act(svc, body: dict) -> dict:
    """edit | approve | discard | retry. Approving is what you do in iShow; it hands the draft to iConnect."""
    did = str(body.get("id") or "")
    row = await _existing(svc, did)
    if row is None:
        raise ChannelError("not_found", "no such draft")
    action = body.get("action")
    now = time.time()
    if action == "edit":
        if row["status"] not in EDITABLE:
            raise ChannelError("conflict", f"a {row['status']} draft cannot be changed")
        upd: dict = {"id": did, "updated_at": now, "status": "proposed", "error": None}
        if "subject" in body:
            upd["subject"] = (body.get("subject") or "")[:300] or None
        if "body" in body:
            if not str(body.get("body") or "").strip():
                raise ChannelError("bad_request", "the draft needs some text")
            upd["body"] = str(body["body"])
        if "recipients" in body:
            rec = body.get("recipients") or []
            if not isinstance(rec, list) or not all(isinstance(r, str) for r in rec):
                raise ChannelError("bad_request", "recipients must be a list of addresses")
            upd["recipients_json"] = json.dumps([r.strip() for r in rec if r.strip()])
        if "detail" in body:
            detail = {**_json(row.get("detail_json"), {}), **(body.get("detail") or {})}
            if row["kind"] == "calendar" and float(detail.get("end") or 0) <= float(detail.get("start") or 0):
                raise ChannelError("bad_request", "the end must be after the start")
            upd["detail_json"] = json.dumps(detail)
        return view(await _put(svc, upd))
    if action == "discard":
        if row["status"] not in EDITABLE:
            raise ChannelError("conflict", f"a {row['status']} draft cannot be discarded")
        return view(await _put(svc, {"id": did, "status": "discarded", "updated_at": now}))
    if action in ("approve", "retry"):
        if row["status"] not in EDITABLE:
            raise ChannelError("conflict", f"the draft is already {row['status']}")
        await _put(svc, {"id": did, "status": "approved", "approved_at": now, "updated_at": now, "error": None})
        try:
            await svc.connect.connect(5)                # not running: say so now, not in two minutes
            await svc.connect.call("connect.draft", {"draft_id": did, "app": "ishow"}, timeout=120)
        except ChannelError as e:
            cur = await _existing(svc, did)
            if cur and cur["status"] == "approved":     # iConnect never got to it
                await _put(svc, {"id": did, "status": "failed", "error": e.message or e.code, "updated_at": time.time()})
        return view(await _existing(svc, did))
    raise ChannelError("bad_request", "action must be edit, approve, retry or discard")
