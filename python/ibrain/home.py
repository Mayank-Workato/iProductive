"""What iShow's Home window reads from iBrain: today, meetings, people and action items. Everything comes from
iStore; nothing here uses the model except the summarize, brief and digest methods in service.py."""
from __future__ import annotations

import json
import time

from pc_common.channel import ChannelError

from . import coaching, insights
from .live import due_date

STATUSES = ("suggested", "open", "done", "dismissed")
ITEM_ACTIONS = {"accept": "open", "done": "done", "dismiss": "dismissed", "reopen": "open"}


def _meta(row: dict) -> dict:
    m = row.get("metadata_json")
    if isinstance(m, str):
        try:
            return json.loads(m)
        except ValueError:
            return {}
    return m or {}


async def _q(store, table: str, where: dict, order_by: str | None = None, limit: int = 200) -> list[dict]:
    body = {"table": table, "where": where, "limit": limit}
    if order_by:
        body["order_by"] = order_by
    return (await store.call("store.query", body))["rows"]


async def _summaries(store, event_ids: list[str], kind: str) -> dict[str, dict]:
    if not event_ids:
        return {}
    rows = await _q(store, "summary", {"event_id": event_ids, "kind": kind}, limit=len(event_ids) * 2)
    return {r["event_id"]: r for r in rows}


async def _names(store, event_id: str) -> list[dict]:
    try:
        att = (await store.call("store.attendees", {"event_id": event_id}))["attendees"]
    except ChannelError:
        return []
    return [{"id": a["id"], "name": a.get("name") or a.get("email") or "?", "is_me": bool(a.get("is_me"))} for a in att]


def calendar_link(meeting: dict, calendar: list[dict]) -> dict | None:
    """The calendar event a recorded meeting belongs to: the one iConnect matched, else one that started within
    20 minutes of it."""
    cid = _meta(meeting).get("calendar_event_id")
    for c in calendar:
        if c["id"] == cid:
            return c
    near = [c for c in calendar if abs((c.get("started_at") or 0) - (meeting.get("started_at") or 0)) <= 1200]
    return min(near, key=lambda c: abs(c["started_at"] - meeting["started_at"])) if near else None


# ---------------------------------------------------------------- items

async def item_rows(store, items: list[dict]) -> list[dict]:
    """Items with where they came from: the meeting title or the message's sender and source."""
    eids = list({i["source_event_id"] for i in items if i.get("source_event_id")})
    mids = list({i["source_message_id"] for i in items if i.get("source_message_id")})
    events = {e["id"]: e for e in await _q(store, "event", {"id": eids}, limit=len(eids))} if eids else {}
    msgs = {m["id"]: m for m in await _q(store, "message", {"id": mids}, limit=len(mids))} if mids else {}
    out = []
    for i in items:
        src = {"kind": i.get("source_kind")}
        if i.get("source_event_id") in events:
            e = events[i["source_event_id"]]
            src.update({"event_id": e["id"], "title": e.get("title"), "at": e.get("started_at")})
        if i.get("source_message_id") in msgs:
            m = msgs[i["source_message_id"]]
            src.update({"message_id": m["id"], "from": m.get("sender_name"), "app": m.get("source"),
                        "subject": m.get("subject"), "at": m.get("sent_at"),
                        "excerpt": " ".join((m.get("body") or "").split())[:240]})
        out.append({"id": i["id"], "text": i["text"], "owner": i.get("owner_name"),
                    "owner_person_id": i.get("owner_person_id"), "direction": i.get("direction") or "unknown",
                    "due_date": i.get("due_date"), "status": i["status"], "created_at": i.get("created_at"),
                    "source": src})
    return out


async def items(svc, body: dict) -> dict:
    status = body.get("status") or ["suggested", "open"]
    status = [status] if isinstance(status, str) else status
    if any(s not in STATUSES for s in status):
        raise ChannelError("bad_request", f"status is one of {', '.join(STATUSES)}")
    where: dict = {"status": status}
    if body.get("direction") in ("mine", "theirs"):
        where["direction"] = body["direction"]
    if body.get("person_id"):
        where["owner_person_id"] = body["person_id"]
    if body.get("event_id"):
        where["source_event_id"] = body["event_id"]
    rows = await _q(svc.store, "action_item", where, "created_at desc", int(body.get("limit") or 300))
    # Overdue first, then by due date, then newest.
    now = time.time()
    rows.sort(key=lambda r: (r["status"] != "suggested" and not (r.get("due_date") and r["due_date"] < now),
                             r.get("due_date") or 9e12, -(r.get("created_at") or 0)))
    counts = {s: (await svc.store.call("store.count", {"table": "action_item", "where": {"status": s}}))["count"]
              for s in ("suggested", "open")}
    return {"items": await item_rows(svc.store, rows), "counts": counts}


def parse_due(v) -> float | None:
    """A due date from iShow: epoch seconds, an ISO date, words ("next Friday"), or empty for none."""
    if v in (None, "", 0):
        return None
    if isinstance(v, (int, float)):
        return float(v)
    s = str(v).strip()
    try:
        import datetime as dt
        d = dt.date.fromisoformat(s[:10])
        return dt.datetime.combine(d, dt.time(17)).timestamp()
    except ValueError:
        pass
    got = due_date(s, time.time())
    if got is None:
        raise ChannelError("bad_request", f"could not read the due date {s!r}")
    return got


async def item(svc, body: dict) -> dict:
    iid = body.get("id")
    row = (await svc.store.call("store.get", {"table": "action_item", "id": iid}))["row"] if iid else None
    if row is None:
        raise ChannelError("not_found", "no such action item")
    now = time.time()
    upd: dict = {"id": iid, "updated_at": now}
    action = body.get("action") or "edit"
    if action in ITEM_ACTIONS:
        upd["status"] = ITEM_ACTIONS[action]
    elif action != "edit":
        raise ChannelError("bad_request", "action is accept, done, dismiss, reopen or edit")
    if "text" in body:
        text = " ".join(str(body["text"] or "").split())
        if not text:
            raise ChannelError("bad_request", "text is empty")
        upd["text"] = text
    if "owner" in body:
        owner = " ".join(str(body["owner"] or "").split())
        mine = owner.lower() in ("me", "i", "you", svc.me().lower())
        upd.update({"owner_name": (svc.me() if svc.me() != "the user" else "me") if mine else (owner or None),
                    "direction": "mine" if mine else ("theirs" if owner else "unknown"),
                    "owner_person_id": None if mine or not owner else await _person_named(svc.store, owner)})
    if "due" in body:
        upd["due_date"] = parse_due(body["due"])
    await svc.store.call("store.put", {"table": "action_item", "rows": [upd]})
    row = (await svc.store.call("store.get", {"table": "action_item", "id": iid}))["row"]
    svc.server.publish("brain.changed", {"what": "items", "id": iid})
    return {"item": (await item_rows(svc.store, [row]))[0]}


async def _person_named(store, name: str) -> str | None:
    rows = await _q(store, "person", {"name": {"like": name}}, limit=2)
    if len(rows) == 1:
        return rows[0]["id"]
    first = name.split()[0]
    rows = await _q(store, "person", {"name": {"like": f"{first} %"}}, limit=2)
    return rows[0]["id"] if len(rows) == 1 else None


# ---------------------------------------------------------------- meetings

async def meetings(svc, body: dict) -> dict:
    store = svc.store
    where: dict = {"kind": "meeting"}
    if body.get("before"):
        where["started_at"] = {"<": float(body["before"])}
    if body.get("query"):
        where["title"] = {"like": f"%{body['query']}%"}
    rows = await _q(store, "event", where, "started_at desc", int(body.get("limit") or 50))
    ids = [r["id"] for r in rows]
    notes = await _summaries(store, ids, "meeting")
    its = await _q(store, "action_item", {"source_event_id": ids, "status": ["suggested", "open", "done"]},
                   limit=2000) if ids else []
    out = []
    for r in rows:
        mine = [i for i in its if i.get("source_event_id") == r["id"]]
        out.append({"id": r["id"], "title": r.get("title"), "app": r.get("source_app"), "started_at": r.get("started_at"),
                    "duration": r.get("duration") or ((r.get("ended_at") or 0) - r["started_at"]
                                                      if r.get("ended_at") else None),
                    "state": r.get("processing_state"), "attendees": await _names(store, r["id"]),
                    "has_notes": r["id"] in notes,
                    "headline": (notes[r["id"]]["text"].splitlines()[0].lstrip("- ") if r["id"] in notes else None),
                    "items": {"suggested": sum(i["status"] == "suggested" for i in mine),
                              "open": sum(i["status"] == "open" for i in mine)}})
    return {"meetings": out}


async def meeting(svc, body: dict) -> dict:
    store = svc.store
    eid = body.get("id")
    ev = (await store.call("store.get", {"table": "event", "id": eid}))["row"] if eid else None
    if ev is None:
        raise ChannelError("not_found", "no such meeting")
    notes = (await _summaries(store, [eid], "meeting")).get(eid)
    brief = None
    if ev.get("kind") == "meeting":
        cal = await _q(store, "event", {"kind": "calendar", "started_at": {
            ">": ev["started_at"] - 86400, "<": ev["started_at"] + 86400}}, limit=50)
        link = calendar_link(ev, cal)
        if link:
            brief = (await _summaries(store, [link["id"]], "brief")).get(link["id"])
    else:
        brief = (await _summaries(store, [eid], "brief")).get(eid)
    _, lines = await insights.transcript_lines(store, eid)
    its = await _q(store, "action_item", {"source_event_id": eid}, "created_at", 200)
    chat = await _q(store, "message", {"event_id": eid, "source": "meeting_chat"}, "sent_at", 500)
    card = coaching.scorecard(await _q(store, "coaching_metric", {"event_id": eid}, limit=500),
                              await _q(store, "coaching_note", {"event_id": eid}, "created_at", 100))
    return {"meeting": {"id": eid, "kind": ev.get("kind"), "title": ev.get("title"), "app": ev.get("source_app"),
                        "started_at": ev.get("started_at"), "ended_at": ev.get("ended_at"),
                        "state": ev.get("processing_state")},
            "attendees": await _names(store, eid),
            "notes": notes and {"text": notes["text"], "model": notes.get("model"), "at": notes["created_at"]},
            "brief": brief and {"text": brief["text"], "at": brief["created_at"]},
            "items": await item_rows(store, its),
            "transcript": lines,
            "chat": [{"from": m.get("sender_name"), "mine": bool(m.get("is_from_me")), "text": m.get("body"),
                      "at": m.get("sent_at")} for m in chat],
            "coaching": card}


# ---------------------------------------------------------------- people

async def people(svc, body: dict) -> dict:
    return {"people": (await svc.store.call("store.people", {"query": body.get("query") or None,
                                                             "limit": int(body.get("limit") or 200)}))["people"]}


async def person(svc, body: dict) -> dict:
    store = svc.store
    pid = body.get("id")
    rows = (await store.call("store.people", {"ids": [pid], "limit": 1}))["people"] if pid else []
    if not rows:
        raise ChannelError("not_found", "no such person")
    links = await _q(store, "event_attendee", {"person_id": pid}, limit=2000)
    eids = [l["event_id"] for l in links]
    evs = await _q(store, "event", {"id": eids, "kind": ["meeting", "calendar"]}, "started_at desc",
                   len(eids) or 1) if eids else []
    now = time.time()
    past = [e for e in evs if e["kind"] == "meeting"][:20]
    upcoming = sorted([e for e in evs if e["kind"] == "calendar" and e["started_at"] > now],
                      key=lambda e: e["started_at"])[:5]
    notes = await _summaries(store, [e["id"] for e in past], "meeting")
    its = await _q(store, "action_item", {"owner_person_id": pid, "status": ["suggested", "open"]},
                   "created_at desc", 100)
    msgs = await _q(store, "message", {"sender_person_id": pid}, "sent_at desc", 20)
    ids = await _q(store, "identity", {"person_id": pid}, limit=50)
    return {"person": rows[0],
            "identities": [{"source": i.get("source"), "handle": i.get("handle"), "name": i.get("display_name")} for i in ids],
            "meetings": [{"id": e["id"], "title": e.get("title"), "started_at": e["started_at"],
                          "headline": notes[e["id"]]["text"].splitlines()[0].lstrip("- ") if e["id"] in notes else None}
                         for e in past],
            "upcoming": [{"id": e["id"], "title": e.get("title"), "started_at": e["started_at"]} for e in upcoming],
            "items": await item_rows(store, its),
            "messages": [{"id": m["id"], "app": m.get("source"), "subject": m.get("subject"),
                          "text": " ".join((m.get("body") or "").split())[:300], "at": m.get("sent_at")} for m in msgs]}


# ---------------------------------------------------------------- today

async def home(svc, body: dict) -> dict:
    store = svc.store
    day, start, end = insights.day_bounds(body.get("day"))
    now = time.time()
    digest = (await store.call("store.query", {"table": "summary", "where": {"kind": "digest", "day": day},
                                               "limit": 1}))["rows"]
    cal = await _q(store, "event", {"kind": "calendar", "started_at": {">=": start, "<": end}}, "started_at", 40)
    recorded = await _q(store, "event", {"kind": "meeting", "started_at": {">=": start - 3600, "<": end}},
                        "started_at", 40)
    briefs = await _summaries(store, [c["id"] for c in cal], "brief")
    today = []
    for c in cal:
        rec = next((m for m in recorded if calendar_link(m, [c]) is not None), None)
        today.append({"id": c["id"], "title": c.get("title"), "started_at": c["started_at"],
                      "ended_at": c.get("ended_at"), "location": c.get("location"),
                      "attendees": await _names(store, c["id"]), "brief": briefs.get(c["id"], {}).get("text"),
                      "recorded_id": rec and rec["id"]})
    unplanned = [m for m in recorded if not any(t["recorded_id"] == m["id"] for t in today)]
    overdue = await _q(store, "action_item", {"status": "open", "due_date": {"<": now}}, "due_date", 30)
    due = await _q(store, "action_item", {"status": "open", "due_date": {">=": now, "<": end}}, "due_date", 30)
    counts = {s: (await store.call("store.count", {"table": "action_item", "where": {"status": s}}))["count"]
              for s in ("suggested", "open")}
    waiting = await insights.waiting_replies(store)
    return {"day": day, "digest": digest[0]["text"] if digest else None,
            "today": today,
            "recorded": [{"id": m["id"], "title": m.get("title"), "started_at": m["started_at"]} for m in unplanned],
            "overdue": await item_rows(store, overdue), "due_today": await item_rows(store, due),
            "counts": counts,
            "waiting": [{"id": w["id"], "from": w.get("sender_name"), "app": w.get("source"), "subject": w.get("subject"),
                         "text": " ".join((w.get("body") or "").split())[:240], "at": w.get("sent_at")}
                        for w in waiting]}
