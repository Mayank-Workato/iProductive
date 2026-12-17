"""Creating approved drafts at your services: an email draft, a Slack message draft, or a calendar entry.

Only these tools can be used here, whatever a server's allow_tools says:
- email and Slack: a tool whose name says draft (create_draft, create_reply_draft, create_message_draft) and
  never send, post, schedule, forward or delete. The draft waits in Gmail or Slack for you to send it yourself.
- calendar: create_event or create_default_event, on your own calendar, without attendees (no invitations).
A draft must be approved in iShow first (status "approved"); iConnect checks that before calling anything.
"""
from __future__ import annotations

import datetime as dt
import json
import re

NEVER = re.compile(r"(^|_)(send|post|schedule|forward|delete|trash|publish|invite|share|update|remove)(_|$)", re.I)
EMAIL_TOOLS = ("create_draft", "create_email_draft", "gmail_create_draft", "draft_email")
REPLY_TOOLS = ("create_reply_draft", "create_draft_reply", "reply_draft")
SLACK_TOOLS = ("create_message_draft", "slack_create_draft", "create_slack_draft")
CALENDAR = re.compile(r"^create_(default_)?event(_|$)", re.I)

NAMES = {
    "to": ("to", "recipients", "to_recipients", "email_to", "to_emails", "emails", "recipient", "toRecipients"),
    "cc": ("cc", "cc_recipients", "ccRecipients"),
    "subject": ("subject", "title"),
    "body": ("body", "text", "content", "message", "body_text", "plain_text_body", "email_body", "bodyText"),
    "thread_id": ("thread_id", "threadId"),
    "message_id": ("message_id", "messageId", "in_reply_to", "reply_to_message_id", "original_message_id", "emailId"),
    "channel": ("channel", "channel_id", "conversation_id", "channelId"),
    "thread_ts": ("thread_ts", "threadTs"),
    "title": ("summary", "title", "name", "event_title"),
    "start": ("start", "start_time", "start_date_time", "startTime", "start_datetime", "startDateTime"),
    "end": ("end", "end_time", "end_date_time", "endTime", "end_datetime", "endDateTime"),
    "description": ("description", "details", "notes", "body"),
    "time_zone": ("time_zone", "timezone", "timeZone"),
}
# With no schema (a server that does not describe its inputs) these names are sent.
PLAIN = {"to": "to", "cc": "cc", "subject": "subject", "body": "body", "thread_id": "thread_id",
         "message_id": "message_id", "channel": "channel", "thread_ts": "thread_ts", "title": "summary",
         "start": "start", "end": "end", "description": "description", "time_zone": "time_zone"}


class DraftError(Exception):
    pass


def safe(name: str, kind: str) -> bool:
    n = name or ""
    if kind == "calendar":
        return bool(CALENDAR.match(n)) and not NEVER.search(n) and "attendee" not in n.lower()
    return "draft" in n.lower() and not NEVER.search(n)


def pick_tool(tools: list[dict], kind: str, reply: bool = False) -> dict | None:
    names = {t.get("name"): t for t in tools}
    if kind == "email":
        order = (REPLY_TOOLS + EMAIL_TOOLS) if reply else EMAIL_TOOLS
    elif kind == "slack":
        order = SLACK_TOOLS
    elif kind == "calendar":
        order = tuple(n for n in names if CALENDAR.match(n or ""))
        order = tuple(sorted(order, key=lambda n: (0 if "default" in n else 1, len(n))))
    else:
        return None
    for n in order:
        if n in names and safe(n, kind):
            return names[n]
    return None


def _iso(t: float, tz: str | None) -> str:
    return dt.datetime.fromtimestamp(t).astimezone().isoformat(timespec="seconds")


def arguments(tool: dict, draft: dict) -> dict:
    """The tool's arguments for this draft, by the names its input schema uses."""
    schema = tool.get("inputSchema") or {}
    props = schema.get("properties") or {}
    required = schema.get("required") or []
    detail = draft.get("detail") or {}
    want: dict = {}
    if draft["kind"] in ("email", "slack"):
        if draft["kind"] == "email":
            want["to"] = draft.get("recipients") or []
            if detail.get("cc"):
                want["cc"] = detail["cc"]
            if draft.get("subject"):
                want["subject"] = draft["subject"]
            reply = detail.get("reply_to") or {}
            if reply.get("message_id"):
                want["message_id"] = reply["message_id"]
            if reply.get("thread_id"):
                want["thread_id"] = reply["thread_id"]
        else:
            want["channel"] = detail.get("channel") or (draft.get("recipients") or [None])[0]
            if detail.get("thread_ts"):
                want["thread_ts"] = detail["thread_ts"]
        want["body"] = draft["body"]
    else:
        if not detail.get("start") or not detail.get("end"):
            raise DraftError("a calendar entry needs a start and an end")
        want.update({"title": draft.get("subject") or draft["body"][:80], "description": draft["body"],
                     "start": _iso(float(detail["start"]), detail.get("time_zone")),
                     "end": _iso(float(detail["end"]), detail.get("time_zone"))})
        if detail.get("time_zone"):
            want["time_zone"] = detail["time_zone"]
    if draft["kind"] == "slack" and not want.get("channel"):
        raise DraftError("a Slack draft needs a channel")
    if draft["kind"] == "email" and not want.get("to") and not want.get("message_id"):
        raise DraftError("an email draft needs a recipient")

    if not props:
        return {PLAIN[k]: v for k, v in want.items() if v not in (None, "", [])}
    out = {}
    for k, v in want.items():
        if v in (None, "", []):
            continue
        name = next((n for n in NAMES[k] if n in props), None)
        if name is None:
            continue
        typ = (props[name] or {}).get("type")
        if typ == "array" and not isinstance(v, list):
            v = [v]
        elif typ == "string" and isinstance(v, list):
            v = ", ".join(v)
        elif typ == "object" and k in ("start", "end"):
            v = {"dateTime": v, **({"timeZone": detail["time_zone"]} if detail.get("time_zone") else {})}
        out[name] = v
    for r in required:
        if r not in out:
            raise DraftError(f"{tool.get('name')} needs {r}, which this draft does not have")
    for bad in ("attendees", "attendee_emails", "invitees", "guests"):
        out.pop(bad, None)                               # never invitations
    return out


def result_id(result: dict) -> str | None:
    """The new draft's or event's id, from a tool result."""
    for c in (result or {}).get("content") or []:
        if c.get("type") != "text":
            continue
        try:
            data = json.loads(c.get("text") or "")
        except ValueError:
            m = re.search(r"\b(?:draft|event|message)?[ _-]?id[\"':= ]+([\w-]{4,})", c.get("text") or "", re.I)
            return m[1] if m else None
        stack = [data]
        while stack:
            d = stack.pop(0)
            if isinstance(d, dict):
                for k in ("draft_id", "draftId", "event_id", "eventId", "id", "ts", "message_ts"):
                    if isinstance(d.get(k), (str, int)) and str(d[k]):
                        return str(d[k])
                stack += [v for v in d.values() if isinstance(v, (dict, list))]
            elif isinstance(d, list):
                stack += d
    return None
