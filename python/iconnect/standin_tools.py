"""Stand-in Slack, Gmail, Google Calendar and Zoom tools for the stand-in MCP server.

Tool names and arguments follow the Workato MCP servers' tools; answers follow the Slack, Gmail, Calendar and
Zoom API layouts. Sample data covers each rule in docs/PLAN.md › Decisions, including what must be left out.
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import re
import time


def _ok(payload) -> dict:
    return {"content": [{"type": "text", "text": json.dumps(payload)}], "isError": False}


def _err(text: str) -> dict:
    return {"content": [{"type": "text", "text": text}], "isError": True}


def _tool(name: str, read_only: bool = True) -> dict:
    return {"name": name, "description": name.replace("_", " "), "inputSchema": {"type": "object"},
            "annotations": {"readOnlyHint": read_only}}


def _props(required: list[str], **props) -> dict:
    return {"type": "object", "properties": {k: ({"type": v} if isinstance(v, str) else v) for k, v in props.items()},
            "required": required}


class Toolset:
    names: list[tuple[str, bool]] = []
    schemas: dict[str, dict] = {}     # input schemas of the tools that describe them

    def __init__(self):
        self.calls: list[tuple[str, dict]] = []
        self.created: list[dict] = []   # drafts and calendar entries made here

    def tools(self) -> list[dict]:
        out = []
        for n, ro in self.names:
            t = _tool(n, ro)
            if n in self.schemas:
                t["inputSchema"] = self.schemas[n]
            out.append(t)
        return out

    def _create(self, kind: str, a: dict, prefix: str) -> dict:
        item = {"id": f"{prefix}{len(self.created) + 1}", "kind": kind, **a}
        self.created.append(item)
        return item

    def call(self, name: str, args: dict) -> dict:
        self.calls.append((name, args))
        fn = getattr(self, "t_" + re.sub(r"_Google_Calendar_$", "", name), None)
        if fn is None:
            return _err(f"no tool {name}")
        return fn(args)


# ------------------------------------------------------------------ Slack

class SlackTools(Toolset):
    names = [("get_user_info", True), ("list_member_channels", True), ("read_channel_messages", True),
             ("read_thread", True), ("search_messages", True), ("post_message", False),
             ("create_message_draft", False), ("schedule_message", False)]
    schemas = {"create_message_draft": _props(["channel_id", "text"], channel_id="string", text="string",
                                              thread_ts="string")}
    ME = "UME"

    def t_create_message_draft(self, a):
        d = self._create("slack", a, "Dr")
        return _ok({"ok": True, "draft": {"id": d["id"], "channel_id": a.get("channel_id")}})

    def __init__(self, base: float | None = None):
        super().__init__()
        b = base or time.time() - 3600
        self.users = {"UME": "You Test", "U2": "Alex Kim", "U3": "Priya Shah", "U4": "Jonas Weber"}
        self.channels = [{"id": "D1", "is_im": True, "user": "U2"},
                         {"id": "G1", "is_mpim": True, "name": "mpdm-you--alex--priya-1"},
                         {"id": "C1", "name": "general", "is_channel": True},
                         {"id": "C2", "name": "random", "is_channel": True},
                         {"id": "C3", "name": "deal-room", "is_private": True}]
        self.msgs: dict[str, list[dict]] = {c["id"]: [] for c in self.channels}
        self.replies: dict[tuple[str, str], list[dict]] = {}
        self.n = 0

        def ts(i):
            return f"{b + i:.6f}"
        self.add("D1", "U2", "Can you send the order form?", ts(1))
        self.add("D1", "UME", "Sending it today.", ts(2))
        self.add("G1", "U3", "Notes from the Acme call are in the doc", ts(3))
        self.add("C1", "U4", "hello all", ts(4))                                    # not kept
        self.add("C1", "U3", "<!here> standup in 5", ts(5))
        self.add("C1", "UME", "My update: integration is live", ts(6))
        self.add("C1", "U2", "<@UME> can you review the SOW?", ts(7))
        self.reply("C1", ts(7), "U3", "Details are in the deal room", ts(8))
        self.reply("C1", ts(7), "UME", "Will do by Friday", ts(9))
        self.add("C2", "U4", "lunch?", ts(10))
        self.reply("C2", ts(10), "U2", "<@UME> you coming?", ts(11))
        self.add("C2", "U4", "unrelated chatter", ts(12))                           # not kept
        self.add("C3", "U4", "<!channel> deploy freeze from Thursday", ts(13))
        self.add("C3", "U2", "pricing approved", ts(14))                            # not kept
        self.reply("C3", ts(14), "U3", "great news", ts(15))                        # not kept

    def add(self, cid, user, text, ts=None) -> str:
        ts = ts or f"{time.time():.6f}"
        self.msgs[cid].append({"type": "message", "ts": ts, "user": user, "text": text})
        return ts

    def reply(self, cid, root_ts, user, text, ts=None) -> str:
        ts = ts or f"{time.time():.6f}"
        root = next(m for m in self.msgs[cid] if m["ts"] == root_ts)
        root["thread_ts"] = root_ts
        self.replies.setdefault((cid, root_ts), []).append({"type": "message", "ts": ts, "user": user, "text": text,
                                                            "thread_ts": root_ts})
        root["reply_count"] = len(self.replies[(cid, root_ts)])
        root["latest_reply"] = ts
        return ts

    def _page(self, items, args, key):
        limit = int(args.get("limit") or 20)
        start = int(args.get("cursor") or 0)
        page = items[start:start + limit]
        nxt = str(start + limit) if start + limit < len(items) else ""
        return _ok({"ok": True, key: page, "has_more": bool(nxt), "response_metadata": {"next_cursor": nxt}})

    def t_get_user_info(self, a):
        uid = a.get("user_id") or self.ME
        return _ok({"ok": True, "user": {"id": uid, "real_name": self.users.get(uid, uid)}})

    def t_list_member_channels(self, a):
        return self._page(self.channels, {**a, "limit": 2}, "channels")   # small pages: paging is tested

    def t_read_channel_messages(self, a):
        oldest = float(a.get("oldest") or 0)
        items = sorted((m for m in self.msgs[a["channel_id"]] if float(m["ts"]) > oldest),
                       key=lambda m: -float(m["ts"]))
        return self._page(items, a, "messages")

    def t_read_thread(self, a):
        cid, root = a["channel_id"], a["thread_ts"]
        oldest = float(a.get("oldest") or 0)
        root_msg = next((m for m in self.msgs[cid] if m["ts"] == root), None)
        items = ([root_msg] if root_msg else []) + self.replies.get((cid, root), [])
        items = [m for m in items if float(m["ts"]) > oldest]
        return self._page(items, a, "messages")

    def t_search_messages(self, a):
        q = a["query"]
        hits = []
        everything = [(c, m) for c, ms in self.msgs.items() for m in ms] + \
                     [(c, m) for (c, _), ms in self.replies.items() for m in ms]
        for cid, m in everything:
            if q.startswith("from:"):
                ok = m["user"] == re.sub(r"[<@>]|from:", "", q)
            else:
                ok = q in m["text"]
            if ok:
                name = next((c.get("name") for c in self.channels if c["id"] == cid), cid)
                link = f"https://example.slack.com/archives/{cid}/p{m['ts'].replace('.', '')}"
                if m.get("thread_ts") and m["thread_ts"] != m["ts"]:
                    link += f"?thread_ts={m['thread_ts']}&cid={cid}"
                hits.append({"ts": m["ts"], "text": m["text"], "user": m["user"], "permalink": link,
                             "channel": {"id": cid, "name": name}})
        hits.sort(key=lambda h: -float(h["ts"]))
        return _ok({"ok": True, "messages": {"matches": hits[:int(a.get("count") or 20)], "total": len(hits)}})


# ------------------------------------------------------------------ Gmail

def _gmail(mid, thread, labels, frm, to, subject, text, at, cc="", html_only=False) -> dict:
    data = base64.urlsafe_b64encode(text.encode()).decode().rstrip("=")
    part = {"mimeType": "text/html" if html_only else "text/plain", "body": {"data": data}}
    return {"id": mid, "threadId": thread, "labelIds": labels, "internalDate": str(int(at * 1000)), "snippet": text[:40],
            "payload": {"mimeType": "multipart/alternative", "parts": [part],
                        "headers": [{"name": "From", "value": frm}, {"name": "To", "value": to},
                                    {"name": "Cc", "value": cc}, {"name": "Subject", "value": subject},
                                    {"name": "Message-ID", "value": f"<{mid}@mail.example>"}]}}


class GmailTools(Toolset):
    names = [("get_gmail_profile", True), ("search_messages", True), ("get_message", True), ("send_draft", False),
             ("create_draft", False), ("create_reply_draft", False), ("forward", False)]
    schemas = {
        "create_draft": _props(["to", "body"], to={"type": "array", "items": {"type": "string"}}, subject="string",
                               body="string", cc={"type": "array", "items": {"type": "string"}}),
        "create_reply_draft": _props(["message_id", "body"], message_id="string", thread_id="string", body="string"),
    }
    ME = "you@example.com"

    def t_create_draft(self, a):
        d = self._create("email", a, "r-")
        return _ok({"id": d["id"], "message": {"id": "m-" + d["id"], "labelIds": ["DRAFT"]}})

    def t_create_reply_draft(self, a):
        if not any(m["id"] == a.get("message_id") for m in self.mail):
            return _err("message not found")
        d = self._create("email", a, "r-")
        return _ok({"id": d["id"], "message": {"id": "m-" + d["id"], "labelIds": ["DRAFT"]}})

    def __init__(self, base: float | None = None):
        super().__init__()
        b = base or time.time() - 3600
        self.mail = [
            _gmail("m1", "t1", ["INBOX", "IMPORTANT"], "Alex Kim <alex@acme.com>", self.ME, "Order form",
                   "Please send the order form by Thursday.", b + 1, cc="Priya Shah <priya@acme.com>"),
            _gmail("m2", "t1", ["SENT"], f"You Test <{self.ME}>", "Alex Kim <alex@acme.com>", "Re: Order form",
                   "Attached. Merci !", b + 2),
            _gmail("m3", "t3", ["INBOX", "CATEGORY_PROMOTIONS"], "Shop <deals@shop.example>", self.ME, "50% off",
                   "Sale today", b + 3),
            _gmail("m4", "t4", ["INBOX", "CATEGORY_SOCIAL"], "Network <noreply@social.example>", self.ME,
                   "You have a new follower", "New follower", b + 4),
            _gmail("m5", "t5", ["INBOX", "CATEGORY_UPDATES"], "Jira <jira@acme.atlassian.net>", self.ME,
                   "[JIRA] PROJ-12 assigned to you", "<div>Issue <b>PROJ-12</b> was assigned to you.</div>", b + 5,
                   html_only=True),
            _gmail("m6", "t6", ["SENT", "CATEGORY_SOCIAL"], f"You Test <{self.ME}>", "Jonas <jonas@example.de>",
                   "Treffen am Montag", "Hallo Jonas, wir sehen uns am Montag.", b + 6),
        ]
        self.page_size = 2

    def add(self, msg: dict) -> None:
        self.mail.append(msg)

    def t_get_gmail_profile(self, a):
        return _ok({"emailAddress": self.ME, "messagesTotal": len(self.mail)})

    def t_search_messages(self, a):
        q = a.get("raw_query", "")
        after = int(re.search(r"after:(\d+)", q).group(1)) if "after:" in q else 0
        items = []
        for m in sorted(self.mail, key=lambda m: -int(m["internalDate"])):
            labels = set(m["labelIds"])
            if int(m["internalDate"]) / 1000 <= after:
                continue
            if "in:sent" in q and "SENT" not in labels:
                continue
            if "-category:promotions" in q and "CATEGORY_PROMOTIONS" in labels:
                continue
            if "-category:social" in q and "CATEGORY_SOCIAL" in labels:
                continue
            items.append({"id": m["id"], "threadId": m["threadId"]})
        start = int(a.get("pageToken") or 0)
        page = items[start:start + self.page_size]
        out = {"messages": page, "resultSizeEstimate": len(items)}
        if start + self.page_size < len(items):
            out["nextPageToken"] = str(start + self.page_size)
        return _ok(out)

    def t_get_message(self, a):
        m = next((m for m in self.mail if m["id"] == a["emailId"]), None)
        return _ok(m) if m else _err("not found")


# ------------------------------------------------------------------ Google Calendar

def _iso(t: float) -> str:
    return dt.datetime.fromtimestamp(t).astimezone().isoformat(timespec="seconds")


class CalendarTools(Toolset):
    names = [("get_user_timezone_Google_Calendar_", True), ("list_events_Google_Calendar_", True),
             ("delete_event_Google_Calendar_", False), ("create_default_event_Google_Calendar_", False),
             ("add_attendees_to_event_Google_Calendar_", False)]
    schemas = {"create_default_event_Google_Calendar_": _props(
        ["summary", "start", "end"], summary="string", description="string", start="object", end="object",
        attendees={"type": "array", "items": {"type": "string"}})}

    def t_create_default_event(self, a):
        if a.get("attendees"):
            return _err("this stand-in refuses invitations")
        d = self._create("calendar", a, "ev-new-")
        return _ok({"id": d["id"], "status": "confirmed", "summary": a.get("summary")})

    def __init__(self, now: float | None = None):
        super().__init__()
        n = now or time.time()
        self.events = [
            {"id": "ev1", "status": "confirmed", "summary": "Acme integration review", "location": "https://zoom.us/j/123",
             "start": {"dateTime": _iso(n - 600)}, "end": {"dateTime": _iso(n + 3000)},
             "organizer": {"email": "alex@acme.com"},
             "attendees": [{"email": "you@example.com", "self": True, "responseStatus": "accepted"},
                           {"email": "alex@acme.com", "displayName": "Alex Kim", "organizer": True,
                            "responseStatus": "accepted"},
                           {"email": "priya@acme.com", "displayName": "Priya Shah", "responseStatus": "tentative"}]},
            {"id": "ev2", "status": "confirmed", "summary": "1:1 with Jonas", "hangoutLink": "https://meet.google.com/abc",
             "start": {"dateTime": _iso(n + 86400)}, "end": {"dateTime": _iso(n + 86400 + 1800)},
             "attendees": [{"email": "you@example.com", "self": True, "responseStatus": "accepted"},
                           {"email": "jonas@example.de", "displayName": "Jonas Weber", "responseStatus": "needsAction"}]},
            {"id": "ev3", "status": "confirmed", "summary": "Company holiday",
             "start": {"date": dt.date.fromtimestamp(n + 3 * 86400).isoformat()},
             "end": {"date": dt.date.fromtimestamp(n + 4 * 86400).isoformat()}},
        ]

    def t_get_user_timezone(self, a):
        return _ok({"timeZone": "Europe/Paris"})

    def t_list_events(self, a):
        if not a.get("timeMin") or not a.get("timeMax") or not a.get("singleEvents"):
            return _err("timeMin, timeMax and singleEvents are required")
        limit = int(a.get("limit") or 10)
        start = int(a.get("pageToken") or 0)
        lim = min(limit, 2)
        out = {"timeZone": a.get("timeZone"), "items": self.events[start:start + lim]}
        if start + lim < len(self.events):
            out["nextPageToken"] = str(start + lim)
        return _ok(out)


# ------------------------------------------------------------------ Zoom

class ZoomTools(Toolset):
    names = [("search_meetings", True), ("get_meeting_participants", True), ("get_meeting_transcript", True),
             ("create_meeting", False)]

    def __init__(self, started: float):
        super().__init__()
        self.started = started

    def t_search_meetings(self, a):
        return _ok({"meetings": [{"uuid": "zU1==", "id": 81234, "topic": "Acme integration review",
                                  "start_time": dt.datetime.fromtimestamp(self.started + 60, dt.timezone.utc)
                                  .strftime("%Y-%m-%dT%H:%M:%SZ")},
                                 {"uuid": "zU2==", "id": 89999, "topic": "Other",
                                  "start_time": dt.datetime.fromtimestamp(self.started - 7200, dt.timezone.utc)
                                  .strftime("%Y-%m-%dT%H:%M:%SZ")}]})

    def t_get_meeting_participants(self, a):
        if a["meeting_id"] != "zU1==":
            return _err("meeting not found")
        return _ok({"participants": [{"name": "Alex Kim", "user_email": "alex@acme.com"},
                                     {"name": "Priya Shah", "user_email": ""},
                                     {"name": "Alex Kim", "user_email": "alex@acme.com"}]})   # rejoined

    def t_get_meeting_transcript(self, a):
        return _ok({"transcript": "WEBVTT\n\n1\n00:00:01.000 --> 00:00:04.000\nAlex Kim: Hello everyone\n\n"
                                  "2\n00:00:05.500 --> 00:00:08.000\nPriya Shah: Bonjour, on commence ?\n"})


# ------------------------------------------------------------------ Knowledge base

class KnowledgeTools(Toolset):
    """A small document search, shaped like the Workato knowledge base and Confluence search tools."""
    names = [("search_knowledge_base", True), ("get_document", True), ("upload_document", False)]
    DOCS = [
        {"id": "k1", "title": "SSO setup", "url": "https://kb.example/sso",
         "content": "Single sign-on supports SAML 2.0 and OpenID Connect. Okta, Entra ID and OneLogin are tested."},
        {"id": "k2", "title": "Data residency", "url": "https://kb.example/residency",
         "content": "Customer data can be hosted in the US, EU (Frankfurt), Japan, Singapore and Australia."},
        {"id": "k3", "title": "API rate limits", "url": "https://kb.example/limits",
         "content": "The platform API allows 60 requests per minute per user and 1,000 per minute per workspace."},
    ]

    def tools(self):
        out = super().tools()
        out[0]["inputSchema"] = {"type": "object", "properties": {"query": {"type": "string"},
                                                                  "max_results": {"type": "integer"}},
                                 "required": ["query"]}
        return out

    def t_search_knowledge_base(self, a):
        words = {w for w in re.findall(r"\w+", (a.get("query") or "").lower()) if len(w) > 2}
        scored = []
        for d in self.DOCS:
            text = (d["title"] + " " + d["content"]).lower()
            n = sum(1 for w in words if w in text)
            if n:
                scored.append((n, d))
        scored.sort(key=lambda x: -x[0])
        hits = [{"title": d["title"], "url": d["url"], "snippet": d["content"]}
                for _, d in scored[: int(a.get("max_results") or 3)]]
        return _ok({"results": hits})

    def t_get_document(self, a):
        d = next((d for d in self.DOCS if d["id"] == a.get("id")), None)
        return _ok(d) if d else _err("not found")
