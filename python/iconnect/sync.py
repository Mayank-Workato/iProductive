"""Reading Slack, Gmail, Google Calendar and Zoom through their MCP servers into iStore.

Each server with a role (slack, gmail, calendar, zoom) gets a reader. Every minute iConnect runs the readers of
the servers that are ready; each continues from its cursor (kept in the server's `source.cursor`), stays within
a request budget per run, and stores only what the rules in docs/PLAN.md › Decisions keep:

  Slack     every message in your DMs and group DMs; channel messages that mention you, @here, @channel or
            @everyone; your own messages; and the whole thread around any of those.
  Gmail     everything except Promotions and Social, plus everything you sent.
  Calendar  events from a day ago to two weeks ahead, with attendees; recorded meetings are matched to them.
  Zoom      after a recorded Zoom call: who attended, and Zoom's transcript when there is one.

Rows are keyed by the source's own ids, so reading something twice changes nothing.

The answers' exact shapes on your servers are not known until the first real sign-in, so the readers look for
the usual field names (Slack and Gmail API names, and simplified ones) rather than one fixed layout.
"""
from __future__ import annotations

import base64
import datetime as dt
import email.utils
import html
import json
import logging
import os
import re
import time
import urllib.parse
import uuid
from pathlib import Path

from . import http, mcp, oauth
from .servers import NeedsSignIn

log = logging.getLogger("pc.iconnect.sync")

BACKFILL_DAYS = 7


class ToolFailed(Exception):
    pass


class RateLimited(Exception):
    pass


class OutOfBudget(Exception):
    pass


# ------------------------------------------------------------------ reading answers

def unwrap(result: dict):
    """The useful part of a tools/call result: structured content, else the text parsed as JSON, else the text."""
    if not isinstance(result, dict):
        return result
    if isinstance(result.get("structuredContent"), (dict, list)):
        return result["structuredContent"]
    texts = [c.get("text", "") for c in result.get("content") or [] if isinstance(c, dict) and c.get("type") == "text"]
    text = "\n".join(t for t in texts if t)
    try:
        return json.loads(text)
    except ValueError:
        return text


def first(d, *keys, default=None):
    if not isinstance(d, dict):
        return default
    for k in keys:
        if "." in k:
            cur = d
            for part in k.split("."):
                cur = cur.get(part) if isinstance(cur, dict) else None
            if cur not in (None, ""):
                return cur
        elif d.get(k) not in (None, ""):
            return d[k]
    return default


def find_list(obj, *keys) -> list:
    """The first list under one of keys, looking one level into data/result/response wrappers too."""
    if isinstance(obj, list):
        return obj
    if not isinstance(obj, dict):
        return []
    for k in keys:
        if isinstance(obj.get(k), list):
            return obj[k]
        if isinstance(obj.get(k), dict):  # e.g. Slack search: messages: {matches: [...]}
            inner = find_list(obj[k], "matches", "items", "results", k)
            if inner:
                return inner
    for wrap in ("data", "result", "response", "body"):
        if isinstance(obj.get(wrap), (dict, list)):
            inner = find_list(obj[wrap], *keys)
            if inner:
                return inner
    return []


def next_token(obj, *keys):
    for k in keys:
        v = first(obj, k)
        if v:
            return v
    for wrap in ("response_metadata", "data", "result", "paging", "pagination"):
        if isinstance(obj, dict) and isinstance(obj.get(wrap), dict):
            v = next_token(obj[wrap], *keys)
            if v:
                return v
    return None


# ------------------------------------------------------------------ the store

class Writer:
    """Puts rows into iStore through the channel. Caches identity ids."""

    def __init__(self, store):
        self.store = store
        self._identities: dict[tuple[str, str], str] = {}

    async def put(self, table: str, rows: list[dict], conflict: list[str] | None = None) -> list:
        if not rows:
            return []
        body = {"table": table, "rows": rows}
        if conflict:
            body["conflict"] = conflict
        r = await self.store.call("store.put", body, timeout=30)
        if r.get("spooled"):
            raise ToolFailed("the store locked during the read")
        return r["ids"]

    async def query(self, table: str, where: dict, limit: int = 500, order_by: str | None = None) -> list[dict]:
        body = {"table": table, "where": where, "limit": limit}
        if order_by:
            body["order_by"] = order_by
        return (await self.store.call("store.query", body, timeout=30))["rows"]

    async def existing(self, source: str, external_ids: list[str]) -> set[str]:
        out: set[str] = set()
        for i in range(0, len(external_ids), 200):
            chunk = external_ids[i:i + 200]
            rows = await self.query("message", {"source": source, "external_id": chunk}, limit=len(chunk))
            out |= {r["external_id"] for r in rows}
        return out

    async def identity(self, source: str, handle: str, name: str | None = None) -> str:
        key = (source, handle.lower())
        if key in self._identities and not name:
            return self._identities[key]
        row = {"source": source, "handle": handle, "created_at": time.time()}
        if name:
            row["display_name"] = name
        ids = await self.put("identity", [row], conflict=["source", "handle"])
        self._identities[key] = ids[0]
        return ids[0]

    async def me(self, **fields) -> None:
        """Records your own address or Slack id on your person row (is_me)."""
        rows = await self.query("person", {"is_me": 1}, limit=1)
        fields = {k: v for k, v in fields.items() if v}
        if rows:
            changes = {k: v for k, v in fields.items() if not rows[0].get(k)}
            if changes:
                await self.put("person", [{"id": rows[0]["id"], **changes}])
            pid = rows[0]["id"]
        else:
            pid = str(uuid.uuid4())
            await self.put("person", [{"id": pid, "name": fields.get("name") or "Me", "is_me": 1,
                                       "created_at": time.time(), **{k: v for k, v in fields.items() if k != "name"}}])
        for source, handle in (("email", fields.get("email")), ("slack", fields.get("slack_id"))):
            if handle:
                iid = await self.identity(source, handle)
                await self.put("identity", [{"id": iid, "person_id": pid}])


def language_of(text: str) -> str | None:
    try:
        from iparse.langid import detect_text
    except ImportError:
        return None
    lang, conf = detect_text(text[:2000])
    return lang if conf >= 0.5 else None


# ------------------------------------------------------------------ readers

class Reader:
    role = ""
    every_s = 60
    budget_default = 30

    def __init__(self, conn, writer: Writer):
        self.conn = conn
        self.w = writer
        self.config = conn.config
        self.requests = 0
        self.budget = int(self.config.get("requests_per_run") or self.budget_default)
        self.new = 0

    def tool(self, *names: str) -> str:
        """The server's tool for one of names: exact name first, then one that starts with it (Workato adds
        suffixes such as `_Google_Calendar_`)."""
        have = [t["name"] for t in self.conn.tools]
        for n in names:
            if n in have:
                return n
        for n in names:
            for h in have:
                if h.startswith(n):
                    return h
        raise ToolFailed(f"{self.conn.name} has no {names[0]} tool")

    def has_tool(self, *names: str) -> bool:
        try:
            self.tool(*names)
            return True
        except ToolFailed:
            return False

    async def call(self, names: str | tuple, args: dict):
        if self.requests >= self.budget:
            raise OutOfBudget()
        self.requests += 1
        name = self.tool(*(names if isinstance(names, tuple) else (names,)))
        args = {k: v for k, v in args.items() if v is not None}
        try:
            result = await self.conn.call(name, args)
        except mcp.MCPError as e:
            if e.code == 429 or "rate" in str(e).lower():
                raise RateLimited(str(e)) from None
            raise ToolFailed(f"{name}: {e}") from None
        payload = unwrap(result)
        if result.get("isError"):
            text = payload if isinstance(payload, str) else json.dumps(payload)[:300]
            if re.search(r"rate.?limit|ratelimited|too many requests|429", text, re.I):
                raise RateLimited(text[:200])
            raise ToolFailed(f"{name}: {text[:300]}")
        if isinstance(payload, dict) and payload.get("ok") is False:
            err = str(payload.get("error") or "error")
            if "rate" in err:
                raise RateLimited(err)
            raise ToolFailed(f"{name}: {err}")
        return payload

    async def run(self, state: dict) -> dict:
        raise NotImplementedError


def _backfill_s(config: dict) -> float:
    return float(config.get("backfill_days", BACKFILL_DAYS)) * 86400


# ------------------------------------------------------------------ Slack

_MENTION = re.compile(r"<@([UW][A-Z0-9]+)(?:\|[^>]*)?>")
_BROADCAST = re.compile(r"<!(here|channel|everyone)(?:\|[^>]*)?>")
_LINK = re.compile(r"<(https?://[^|>]+)(?:\|([^>]*))?>")
_CHANNEL_REF = re.compile(r"<#[CG][A-Z0-9]+\|([^>]*)>")


def slack_kind(ch: dict) -> str:
    t = str(ch.get("type") or "").lower()
    if t in ("im", "mpim", "private_channel", "public_channel"):
        return {"private_channel": "private", "public_channel": "public"}.get(t, t)
    if ch.get("is_im"):
        return "im"
    if ch.get("is_mpim"):
        return "mpim"
    cid = str(ch.get("id") or "")
    if cid.startswith("D"):
        return "im"
    if ch.get("is_private") or ch.get("is_group"):
        return "private"
    return "public"


class SlackReader(Reader):
    role = "slack"
    budget_default = 40
    LIST_EVERY_S = 900
    THREAD_RECHECK_S = 300
    THREAD_ACTIVE_S = 3 * 86400

    async def run(self, state: dict) -> dict:
        now = time.time()
        if not state.get("me"):
            info = await self.call("get_user_info", {})
            user = info.get("user") if isinstance(info, dict) and isinstance(info.get("user"), dict) else info
            me = first(user, "id", "user_id")
            if not me:
                raise ToolFailed("could not tell who you are in Slack")
            state["me"] = me
            state.setdefault("users", {})[me] = first(user, "real_name", "name", "display_name",
                                                      "profile.real_name", default=me)
            await self.w.me(slack_id=me, name=state["users"][me])
        me = state["me"]
        users: dict = state.setdefault("users", {})
        channels: dict = state.setdefault("channels", {})
        threads: dict = state.setdefault("threads", {})
        to_read: dict[str, dict] = {}       # thread key -> {"cid", "ts"}

        try:
            # 1. The conversations you are in.
            if now - state.get("listed_at", 0) > self.LIST_EVERY_S or not channels:
                cursor, pages = state.get("list_cursor"), 0
                while pages < 20:
                    res = await self.call("list_member_channels", {"types": "im,mpim,private_channel,public_channel",
                                                                   "limit": 100, "cursor": cursor,
                                                                   "response_format": "standard"})
                    pages += 1
                    for ch in find_list(res, "channels", "conversations", "items", "results"):
                        cid = first(ch, "id", "channel_id")
                        if not cid:
                            continue
                        kind = slack_kind(ch)
                        known = channels.setdefault(cid, {"oldest": f"{now - _backfill_s(self.config):.6f}",
                                                          "next_at": 0, "quiet": 0})
                        known["kind"] = kind
                        known["name"] = first(ch, "name", "name_normalized", default="") or (
                            f"DM {first(ch, 'user', default='')}" if kind == "im" else cid)
                        if kind == "im" and first(ch, "user"):
                            known["user"] = ch["user"]
                    cursor = next_token(res, "next_cursor", "cursor")
                    state["list_cursor"] = cursor
                    if not cursor:
                        state["listed_at"] = now
                        break

            # 2. Mentions and your own messages anywhere, threads included (history only shows thread roots).
            searches = self.config.get("slack_searches") or ["<@{me}>", "from:<@{me}>"]
            seen_q: dict = state.setdefault("search_latest", {})
            for q in searches:
                query = q.replace("{me}", me)
                res = await self.call("search_messages", {"query": query, "count": 20, "sort": "timestamp",
                                                          "sort_dir": "desc"})
                latest = float(seen_q.get(query, now - _backfill_s(self.config)))
                top = latest
                for m in find_list(res, "messages", "matches", "results", "items"):
                    ts = str(first(m, "ts", default="0"))
                    if float(ts) <= latest:
                        continue
                    top = max(top, float(ts))
                    ch = m.get("channel") if isinstance(m.get("channel"), dict) else {}
                    cid = first(ch, "id") or first(m, "channel_id", "channel")
                    if not isinstance(cid, str):
                        continue
                    root = first(m, "thread_ts") or _thread_from_permalink(first(m, "permalink", default="")) or ts
                    to_read[f"{cid}:{root}"] = {"cid": cid, "ts": root}
                    if cid not in channels:
                        channels[cid] = {"oldest": ts, "next_at": now, "quiet": 0, "kind": slack_kind({**ch, "id": cid}),
                                         "name": first(ch, "name", default=cid)}
                seen_q[query] = f"{top:.6f}"

            # 3. New messages in each conversation, most recent activity first; DMs every minute.
            due = sorted((c for c in channels.items() if c[1].get("next_at", 0) <= now),
                         key=lambda c: (c[1].get("kind") not in ("im", "mpim"), c[1].get("next_at", 0)))
            for cid, ch in due:
                got, cursor = [], None
                for _ in range(5):
                    res = await self.call("read_channel_messages", {"channel_id": cid, "oldest": ch["oldest"],
                                                                    "limit": 200, "cursor": cursor,
                                                                    "response_format": "standard"})
                    got += find_list(res, "messages", "items", "history")
                    cursor = next_token(res, "next_cursor")
                    if not cursor:
                        break
                keep = []
                for m in got:
                    ts = str(first(m, "ts", default=""))
                    if not ts:
                        continue
                    key = f"{cid}:{first(m, 'thread_ts', default=ts)}"
                    if self._wanted(m, ch, me) or key in threads:
                        keep.append(m)
                        if int(first(m, "reply_count", default=0) or 0) > 0 or key in threads:
                            latest_reply = str(first(m, "latest_reply", default=ts))
                            if key not in threads or latest_reply > threads[key].get("latest", ""):
                                to_read[key] = {"cid": cid, "ts": first(m, "thread_ts", default=ts)}
                if keep:
                    await self._store(cid, ch, keep, me, users, threads, reason=None)
                newest = max((str(first(m, "ts", default="0")) for m in got), default=None)
                if newest and newest > ch["oldest"]:
                    ch["oldest"] = newest
                if got:
                    ch["quiet"] = 0
                else:
                    ch["quiet"] = min(ch.get("quiet", 0) + 1, 6)
                cap = 300 if ch.get("kind") in ("im", "mpim") else 900
                ch["next_at"] = now + min(60 * 2 ** ch["quiet"], cap) - 5

            # 4. Threads that have something for you; and followed threads still active, now and then.
            for key, t in threads.items():
                if (key not in to_read and now - float(t.get("latest", 0)) < self.THREAD_ACTIVE_S
                        and now - t.get("checked", 0) > self.THREAD_RECHECK_S):
                    cid, _, ts = key.partition(":")
                    to_read[key] = {"cid": cid, "ts": ts}
            for key, t in list(to_read.items()):
                cid = t["cid"]
                ch = channels.get(cid) or {"kind": "public", "name": cid}
                known = threads.get(key, {})
                got, cursor = [], None
                for _ in range(5):
                    res = await self.call("read_thread", {"channel_id": cid, "thread_ts": t["ts"], "cursor": cursor,
                                                          "oldest": known.get("latest"), "limit": 200})
                    got += find_list(res, "messages", "replies", "items")
                    cursor = next_token(res, "next_cursor")
                    if not cursor:
                        break
                if got:
                    await self._store(cid, ch, got, me, users, threads, reason="thread", thread_ts=t["ts"])
                threads.setdefault(key, {})["checked"] = now
                to_read.pop(key, None)
        except OutOfBudget:
            pass  # the rest continues next minute
        # Forget threads quiet for a month.
        for key in [k for k, t in threads.items() if now - float(t.get("latest", now)) > 30 * 86400]:
            threads.pop(key, None)
        return state

    def _wanted(self, m: dict, ch: dict, me: str) -> bool:
        if ch.get("kind") in ("im", "mpim"):
            return True
        text = str(m.get("text") or "")
        if first(m, "user") == me:
            return True
        if any(u == me for u in _MENTION.findall(text)) or _BROADCAST.search(text):
            return True
        return False

    async def _name(self, uid: str, users: dict) -> str:
        if not uid:
            return ""
        if uid not in users:
            try:
                info = await self.call("get_user_info", {"user_id": uid})
                user = info.get("user") if isinstance(info, dict) and isinstance(info.get("user"), dict) else info
                users[uid] = first(user, "real_name", "display_name", "name", "profile.real_name", default=uid)
            except (ToolFailed, OutOfBudget):
                return uid
        return users[uid]

    async def _text(self, text: str, users: dict) -> str:
        async def sub_all(s):
            out, last = [], 0
            for m in _MENTION.finditer(s):
                out.append(s[last:m.start()])
                out.append("@" + await self._name(m.group(1), users))
                last = m.end()
            out.append(s[last:])
            return "".join(out)
        text = await sub_all(text)
        text = _BROADCAST.sub(lambda m: "@" + m.group(1), text)
        text = _CHANNEL_REF.sub(lambda m: "#" + m.group(1), text)
        text = _LINK.sub(lambda m: m.group(2) or m.group(1), text)
        return html.unescape(text)

    async def _store(self, cid, ch, msgs, me, users, threads, reason, thread_ts=None) -> None:
        msgs = [m for m in msgs if first(m, "ts")]
        ext = [f"{cid}:{m['ts']}" for m in msgs]
        have = await self.w.existing("slack", ext)
        by_thread: dict[str, list] = {}
        for m in msgs:
            root = str(first(m, "thread_ts", default=thread_ts or m["ts"]))
            by_thread.setdefault(root, []).append(m)
        for root, items in by_thread.items():
            key = f"{cid}:{root}"
            root_msg = next((m for m in items if m["ts"] == root), None)
            latest = max(str(m["ts"]) for m in items)
            trow = {"source": "slack", "external_id": key, "channel": ch.get("name") or cid,
                    "last_message_at": float(latest),
                    "metadata_json": {"channel_id": cid, "channel_type": ch.get("kind"), "thread_ts": root}}
            if root_msg is not None:
                trow["subject"] = (await self._text(str(root_msg.get("text") or ""), users)).split("\n")[0][:120]
            tid = (await self.w.put("thread", [trow], conflict=["source", "external_id"]))[0]
            t = threads.setdefault(key, {})
            if latest > t.get("latest", ""):
                t["latest"] = latest
            rows, parties = [], []
            for m in items:
                uid = str(first(m, "user", "bot_id", default=""))
                raw = str(m.get("text") or "")
                body = await self._text(raw, users)
                why = []
                if ch.get("kind") in ("im", "mpim"):
                    why.append(ch["kind"])
                if me in _MENTION.findall(raw):
                    why.append("mention")
                why += [b for b in _BROADCAST.findall(raw)]
                if uid == me:
                    why.append("mine")
                if reason:
                    why.append(reason)
                ext_id = f"{cid}:{m['ts']}"
                row = {"source": "slack", "external_id": ext_id, "thread_id": key, "thread_ref": tid,
                       "sender_name": await self._name(uid, users) if uid.startswith(("U", "W")) else
                       first(m, "username", "bot_profile.name", default=uid),
                       "body": body or "(no text)", "sent_at": float(m["ts"]), "is_from_me": int(uid == me),
                       "language": language_of(body),
                       "metadata_json": {"channel_id": cid, "channel": ch.get("name"), "channel_type": ch.get("kind"),
                                         "ts": m["ts"], "thread_ts": root, "user": uid, "why": why,
                                         "reply_count": first(m, "reply_count"), "files": len(m.get("files") or [])}}
                rows.append(row)
                if ext_id not in have:
                    self.new += 1
                    parties.append((ext_id, uid, _MENTION.findall(raw)))
            ids = await self.w.put("message", rows, conflict=["source", "external_id"])
            idmap = dict(zip((r["external_id"] for r in rows), ids))
            prow = []
            for ext_id, uid, mentioned in parties:
                if uid:
                    iid = await self.w.identity("slack", uid, users.get(uid))
                    prow.append({"message_id": idmap[ext_id], "role": "from", "identity_id": iid, "address": uid,
                                 "name": users.get(uid)})
                for u in dict.fromkeys(mentioned):
                    iid = await self.w.identity("slack", u, users.get(u))
                    prow.append({"message_id": idmap[ext_id], "role": "mention", "identity_id": iid, "address": u,
                                 "name": users.get(u)})
            await self.w.put("message_party", prow)


def _thread_from_permalink(url: str) -> str | None:
    q = urllib.parse.parse_qs(urllib.parse.urlsplit(url or "").query)
    return (q.get("thread_ts") or [None])[0]


# ------------------------------------------------------------------ Gmail

EXCLUDED_LABELS = {"CATEGORY_PROMOTIONS", "CATEGORY_SOCIAL", "SPAM", "TRASH"}


def _b64(data: str) -> str:
    try:
        return base64.urlsafe_b64decode(data + "=" * (-len(data) % 4)).decode("utf-8", "replace")
    except (ValueError, TypeError):
        return ""


def _strip_html(s: str) -> str:
    s = re.sub(r"(?is)<(script|style).*?</\1>", " ", s)
    s = re.sub(r"(?i)<br\s*/?>|</p>|</div>|</tr>", "\n", s)
    s = re.sub(r"<[^>]+>", " ", s)
    s = html.unescape(s)
    return re.sub(r"[ \t]+", " ", re.sub(r"\n\s*\n+", "\n\n", s)).strip()


def _gmail_body(payload: dict) -> str:
    plain, rich = [], []

    def walk(p):
        mime = str(p.get("mimeType") or "")
        data = (p.get("body") or {}).get("data")
        if data and mime == "text/plain":
            plain.append(_b64(data))
        elif data and mime == "text/html":
            rich.append(_b64(data))
        for part in p.get("parts") or []:
            walk(part)
    walk(payload)
    if plain:
        return "\n".join(plain).strip()
    return _strip_html("\n".join(rich))


def parse_gmail(msg: dict) -> dict:
    """A Gmail message, from the Gmail API layout or a simplified one."""
    if isinstance(msg.get("message"), dict):
        msg = msg["message"]
    labels = msg.get("labelIds") or msg.get("labels") or []
    if isinstance(labels, str):
        labels = [x.strip() for x in labels.split(",")]
    if isinstance(msg.get("payload"), dict):
        headers = {str(h.get("name", "")).lower(): h.get("value", "") for h in msg["payload"].get("headers") or []}
        body = _gmail_body(msg["payload"]) or msg.get("snippet", "")
    else:
        headers = {k.lower(): v for k, v in (msg.get("headers") or {}).items()} if isinstance(msg.get("headers"), dict) else {}
        for k in ("subject", "from", "to", "cc", "date", "message-id"):
            v = msg.get(k) or msg.get(k.replace("-", "_"))
            if v and k not in headers:
                headers[k] = v if isinstance(v, str) else ", ".join(v) if isinstance(v, list) else str(v)
        body = first(msg, "body", "text", "plain_text", "textBody", "body_text", "snippet", default="")
        if isinstance(body, dict):
            body = first(body, "text", "plain", "content", default="") or _strip_html(first(body, "html", default=""))
        if "<html" in str(body)[:500].lower() or "<div" in str(body)[:500].lower():
            body = _strip_html(str(body))
    sent_at = None
    if first(msg, "internalDate"):
        try:
            sent_at = int(msg["internalDate"]) / 1000
        except (TypeError, ValueError):
            sent_at = None
    if sent_at is None and headers.get("date"):
        try:
            sent_at = email.utils.parsedate_to_datetime(headers["date"]).timestamp()
        except (TypeError, ValueError):
            sent_at = None
    if sent_at is None:
        sent_at = time.time()

    def addrs(v):
        if isinstance(v, list):
            v = ", ".join(str(x) for x in v)
        return [(n, a.lower()) for n, a in email.utils.getaddresses([v or ""]) if a]

    return {"id": str(first(msg, "id", "messageId", "emailId", default="")),
            "thread": str(first(msg, "threadId", "thread_id", default="") or first(msg, "id", default="")),
            "labels": [str(x) for x in labels], "subject": headers.get("subject", ""), "from": addrs(headers.get("from")),
            "to": addrs(headers.get("to")), "cc": addrs(headers.get("cc")), "sent_at": sent_at,
            "body": str(body or "")[:200_000], "message_id": headers.get("message-id")}


class GmailReader(Reader):
    role = "gmail"
    budget_default = 60

    def queries(self, after: int) -> list[str]:
        return [f"after:{after} -category:promotions -category:social -in:chats", f"after:{after} in:sent"]

    async def run(self, state: dict) -> dict:
        now = time.time()
        if not state.get("me"):
            prof = await self.call("get_gmail_profile", {})
            me = first(prof, "emailAddress", "email", "email_address", "profile.emailAddress")
            if not me:
                raise ToolFailed("could not tell your Gmail address")
            state["me"] = str(me).lower()
            await self.w.me(email=state["me"])
        me = state["me"]
        p = state.get("pass")
        if not p:
            after = int(state.get("after") or now - _backfill_s(self.config))
            p = state["pass"] = {"after": after, "started": now, "tokens": {}, "done": []}
        try:
            for i, q in enumerate(self.queries(int(p["after"]))):
                while i not in p["done"]:
                    res = await self.call("search_messages", {"raw_query": q, "limit": "50",
                                                              "pageToken": p["tokens"].get(str(i))})
                    items = find_list(res, "messages", "emails", "items", "results")
                    ids = [str(first(m, "id", "messageId", "emailId", default="")) for m in items]
                    ids = [x for x in ids if x]
                    have = await self.w.existing("gmail", ids)
                    for mid in ids:
                        if mid in have:
                            continue
                        msg = await self.call("get_message", {"emailId": mid})
                        await self._store(parse_gmail(msg if isinstance(msg, dict) else {"id": mid}), me)
                        have.add(mid)
                    tok = next_token(res, "nextPageToken", "next_page_token", "pageToken")
                    if tok and items:
                        p["tokens"][str(i)] = tok
                    else:
                        p["done"].append(i)
            # A full pass: next time only what came after it started (with ten minutes of overlap).
            state["after"] = int(p["started"] - 600)
            state["pass"] = None
        except OutOfBudget:
            pass
        return state

    async def _store(self, m: dict, me: str) -> None:
        if not m["id"]:
            return
        labels = set(m["labels"])
        sent = "SENT" in labels or any(a == me for _, a in m["from"])
        if labels & EXCLUDED_LABELS and not sent:
            return  # the search should not return these; checked again here
        tid = (await self.w.put("thread", [{"source": "gmail", "external_id": m["thread"], "subject": m["subject"],
                                            "last_message_at": m["sent_at"]}], conflict=["source", "external_id"]))[0]
        sender = m["from"][0] if m["from"] else ("", "")
        row = {"source": "gmail", "external_id": m["id"], "thread_id": m["thread"], "thread_ref": tid,
               "sender_name": sender[0] or sender[1], "subject": m["subject"], "body": m["body"] or "(no text)",
               "sent_at": m["sent_at"], "is_from_me": int(sent), "language": language_of(m["subject"] + "\n" + m["body"]),
               "metadata_json": {"labels": sorted(labels), "to": [a for _, a in m["to"]], "cc": [a for _, a in m["cc"]],
                                 "message_id": m["message_id"]}}
        mid = (await self.w.put("message", [row], conflict=["source", "external_id"]))[0]
        parties = []
        for role, people in (("from", m["from"]), ("to", m["to"]), ("cc", m["cc"])):
            for name, addr in people:
                iid = await self.w.identity("email", addr, name or None)
                parties.append({"message_id": mid, "role": role, "identity_id": iid, "address": addr, "name": name})
        await self.w.put("message_party", parties)
        self.new += 1


# ------------------------------------------------------------------ Google Calendar

def _local_zone() -> str:
    try:
        target = os.readlink("/etc/localtime")
        return target.split("zoneinfo/", 1)[1]
    except (OSError, IndexError):
        return "UTC"


def _when(v) -> tuple[float | None, bool]:
    if isinstance(v, dict):
        if v.get("dateTime"):
            return dt.datetime.fromisoformat(str(v["dateTime"]).replace("Z", "+00:00")).timestamp(), False
        if v.get("date"):
            return dt.datetime.fromisoformat(str(v["date"])).replace(tzinfo=dt.timezone.utc).timestamp(), True
    if isinstance(v, str) and v:
        d = dt.datetime.fromisoformat(v.replace("Z", "+00:00"))
        return d.timestamp(), len(v) == 10
    return None, False


RESPONSES = {"accepted": "accepted", "declined": "declined", "tentative": "tentative", "needsAction": "unknown"}


class CalendarReader(Reader):
    role = "calendar"
    every_s = 300
    budget_default = 25

    async def run(self, state: dict) -> dict:
        now = time.time()
        if not state.get("tz"):
            tz = None
            if self.has_tool("get_user_timezone"):
                res = await self.call("get_user_timezone", {})
                tz = first(res, "timeZone", "timezone", "value") if isinstance(res, dict) else (res or None)
            state["tz"] = str(tz or _local_zone()).strip()
        lo = dt.datetime.fromtimestamp(now - 86400).astimezone().isoformat(timespec="seconds")
        hi = dt.datetime.fromtimestamp(now + 14 * 86400).astimezone().isoformat(timespec="seconds")
        events, token = [], None
        for _ in range(20):
            res = await self.call("list_events", {
                "timeMin": lo, "timeMax": hi, "timeZone": state["tz"], "singleEvents": True, "limit": 10,
                "maxAttendees": 50, "pageToken": token,
                "fields": "nextPageToken,timeZone,items(id,status,summary,description,location,start,end,attendees,"
                          "organizer,hangoutLink,conferenceData,htmlLink)"})
            events += find_list(res, "items", "events")
            token = next_token(res, "nextPageToken", "next_page_token")
            if not token:
                break
        stored = []
        for e in events:
            eid = first(e, "id")
            start, all_day = _when(e.get("start"))
            end, _ = _when(e.get("end"))
            if not eid or start is None:
                continue
            links = [first(e, "hangoutLink")] + [p.get("uri") for p in (e.get("conferenceData") or {}).get("entryPoints") or []
                                                 if isinstance(p, dict)]
            meta = {"location": e.get("location"), "description": str(e.get("description") or "")[:4000],
                    "links": [x for x in links if x], "status": e.get("status"), "all_day": all_day,
                    "organizer": first(e, "organizer.email"), "calendar": "google"}
            row = {"kind": "calendar", "external_id": eid, "source_app": "Google Calendar",
                   "title": first(e, "summary", default="(no title)"), "started_at": start, "ended_at": end,
                   "duration": (end - start) if end else None, "metadata_json": meta}
            [rid] = await self.w.put("event", [row], conflict=["kind", "external_id"])
            people = [{"name": first(a, "displayName", default=""), "email": first(a, "email", default=""),
                       "response": RESPONSES.get(str(a.get("responseStatus")), "unknown"),
                       "is_organizer": bool(a.get("organizer")), "is_current_user": bool(a.get("self")),
                       "role": "optional" if a.get("optional") else "required"}
                      for a in e.get("attendees") or [] if isinstance(a, dict)]
            if people:
                await self.w.store.call("store.set_attendees", {"event_id": rid, "attendees": people,
                                                                "source": "google_calendar"}, timeout=30)
            stored.append({"id": rid, "title": row["title"], "start_ms": start * 1000, "end_ms": (end or start) * 1000,
                           "all_day": all_day, "location": meta["location"], "url": " ".join(meta["links"]),
                           "notes": meta["description"], "attendees": people})
            self.new += 1
        await self.match(stored)
        return state

    async def match(self, calendar: list[dict]) -> None:
        """Recorded meetings of the last day get the calendar event they belong to, and its attendees."""
        from icapture.calendar import best_match
        now = time.time()
        meetings = await self.w.query("event", {"kind": "meeting"}, limit=100, order_by="started_at desc")
        for m in meetings:
            if not m.get("started_at") or now - float(m["started_at"]) > 2 * 86400:
                continue
            meta = json.loads(m.get("metadata_json") or "{}") if isinstance(m.get("metadata_json"), str) else (m.get("metadata_json") or {})
            if meta.get("calendar_event_id"):
                continue
            hit = best_match(calendar, int(float(m["started_at"]) * 1000), m.get("source_app"), None)
            if not hit:
                continue
            meta.update({"calendar_event_id": hit["id"], "calendar_title": hit["title"]})
            await self.w.put("event", [{"id": m["id"], "metadata_json": meta}])
            if hit["attendees"]:
                await self.w.store.call("store.set_attendees", {"event_id": m["id"], "attendees": hit["attendees"],
                                                                "source": "calendar"}, timeout=30)
            log.info("matched a recorded meeting to its calendar event")


# ------------------------------------------------------------------ Zoom

class ZoomReader(Reader):
    role = "zoom"
    every_s = 300
    budget_default = 15

    async def run(self, state: dict) -> dict:
        now = time.time()
        meetings = await self.w.query("event", {"kind": "meeting"}, limit=100, order_by="started_at desc")
        try:
            for m in meetings:
                if "zoom" not in str(m.get("source_app") or "").lower() or not m.get("ended_at"):
                    continue
                ended = float(m["ended_at"])
                if now - ended > 3 * 86400 or now - ended < 120:
                    continue
                meta = json.loads(m.get("metadata_json") or "{}") if isinstance(m.get("metadata_json"), str) else (m.get("metadata_json") or {})
                if meta.get("zoom"):
                    continue
                found = await self._find(m, state)
                if found is None:
                    if now - ended > 86400:
                        meta["zoom"] = {"found": False}
                        await self.w.put("event", [{"id": m["id"], "metadata_json": meta}])
                    continue
                zid = first(found, "uuid", "id", "meeting_id")
                if not zid:
                    continue
                zid = str(zid)
                people = await self._participants(zid)
                if people:
                    await self.w.store.call("store.set_attendees", {"event_id": m["id"], "attendees": people,
                                                                    "source": "zoom"}, timeout=30)
                lines = await self._transcript(zid, float(m["started_at"]))
                if lines:
                    await self.w.put("caption", [{"id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"zoom:{zid}:{i}")),
                                                  "event_id": m["id"], "kind": "zoom_transcript", "source_app": "Zoom",
                                                  "speaker_name": sp, "text": tx, "wall_ms": w, "created_at": now}
                                                 for i, (sp, tx, w) in enumerate(lines)])
                meta["zoom"] = {"found": True, "meeting": zid, "participants": len(people), "transcript_lines": len(lines)}
                await self.w.put("event", [{"id": m["id"], "metadata_json": meta}])
                self.new += 1
        except OutOfBudget:
            pass
        return state

    async def _find(self, m: dict, state: dict) -> dict | None:
        start = float(m["started_at"])
        day = dt.datetime.fromtimestamp(start).strftime("%Y-%m-%d")
        res = await self.call("search_meetings", {"start_date": day, "end_date": day, "timezone": _local_zone(),
                                                  "limit": 50})
        best, gap = None, 20 * 60
        for z in find_list(res, "meetings", "items", "results"):
            t, _ = _when(first(z, "start_time", "startTime", "start", default=""))
            if t is not None and abs(t - start) <= gap:
                best, gap = z, abs(t - start)
        return best

    async def _participants(self, zid: str) -> list[dict]:
        if not self.has_tool("get_meeting_participants"):
            return []
        res = await self.call("get_meeting_participants", {"meeting_id": zid, "page_size": 100})
        out, seen = [], set()
        for p in find_list(res, "participants", "items", "results"):
            name = first(p, "name", "user_name", "display_name", default="")
            mail = first(p, "user_email", "email", default="")
            key = (mail or name).lower()
            if key and key not in seen:
                seen.add(key)
                out.append({"name": name, "email": mail, "response": "attended"})
        return out

    async def _transcript(self, zid: str, start: float) -> list[tuple[str, str, int]]:
        if not self.has_tool("get_meeting_transcript"):
            return []
        try:
            res = await self.call("get_meeting_transcript", {"meeting_id": zid})
        except ToolFailed:
            return []  # no transcript for this meeting
        rows = find_list(res, "transcript", "entries", "items", "segments", "lines")
        out = []
        if rows:
            for r in rows:
                off = _seconds(first(r, "start", "start_time", "timestamp", "ts", default=0))
                out.append((str(first(r, "speaker", "speaker_name", "name", default="")),
                            str(first(r, "text", "content", default="")), int((start + off) * 1000)))
            return [x for x in out if x[1]]
        text = res if isinstance(res, str) else first(res, "transcript", "text", "content", default="")
        if not isinstance(text, str):
            return []
        # WebVTT, or "[00:01:02] Name: text", or "Name: text" lines.
        cur = 0.0
        for line in text.splitlines():
            line = line.strip()
            tm = re.match(r"^\[?(\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d+)?)\]?(?:\s*-->\s*[\d:.,]+)?\s*(.*)$", line)
            if tm:
                cur = _seconds(tm.group(1))
                line = tm.group(2).strip()
            if not line or line == "WEBVTT" or line.isdigit():
                continue
            sp, _, tx = line.partition(": ")
            if not tx:
                sp, tx = "", line
            out.append((sp, tx, int((start + cur) * 1000)))
        return out


def _seconds(v) -> float:
    if isinstance(v, (int, float)):
        return float(v) / (1000 if v > 86400 * 10 else 1)
    s = str(v).replace(",", ".")
    try:
        parts = [float(x) for x in s.split(":")]
    except ValueError:
        return 0.0
    total = 0.0
    for p in parts:
        total = total * 60 + p
    return total


READERS = {r.role: r for r in (SlackReader, GmailReader, CalendarReader, ZoomReader)}


async def run_reader(conn, writer: Writer, store_cursor: dict | None) -> tuple[dict, dict]:
    """Runs a server's reader once. Returns (cursor, report)."""
    cls = READERS[conn.config["role"]]
    reader = cls(conn, writer)
    state = dict(store_cursor or {})
    started = time.time()
    report = {"at": started, "new": 0, "requests": 0, "error": None}
    try:
        state = await reader.run(state)
    except RateLimited as e:
        state["paused_until"] = time.time() + 300
        report["error"] = f"rate limited; waiting five minutes ({e})"[:300]
    except NeedsSignIn:
        raise
    except (ToolFailed, http.NetError, oauth.OAuthError, mcp.AuthFailed, PermissionError, LookupError) as e:
        report["error"] = (str(e) or type(e).__name__)[:300]
    report.update(new=reader.new, requests=reader.requests, seconds=round(time.time() - started, 2))
    return state, report
