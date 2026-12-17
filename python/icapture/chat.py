"""Meeting chat read from the call app's window through Accessibility, from the same read as the captions.

An adapter finds the chat panel (an element that names itself as the chat) and turns its text elements into
(sender, time, text) messages. The layouts handled are "From Alex Kim to Everyone: text" (Zoom), "Name: text",
and a name element, an optional time element, then the message. Like the caption hints, these must be checked
against real calls with `pc-python icapture ax-dump` and kept as fixtures.

Each message is stored once as a `message` row (source "meeting_chat") with the sender and the meeting.
"""
from __future__ import annotations

import hashlib
import re
from dataclasses import dataclass, field

CHAT_HINTS = {
    "us.zoom.xos": ["meeting chat", "chat"],
    "com.microsoft.teams2": ["meeting chat", "chat"],
    "com.microsoft.teams": ["meeting chat", "chat"],
    "Cisco-Systems.Spark": ["chat"],
    "com.cisco.webexmeetingsapp": ["chat"],
    "com.amazon.Amazon-Chime": ["chat"],
    "com.tinyspeck.slackmacgap": ["thread", "huddle chat", "messages"],
    "*": ["chat", "in-call messages", "unterhaltung", "discussion", "messages"],
}
_TIME = re.compile(r"^\s*(\d{1,2}[:.]\d{2})(\s?[AaPp]\.?[Mm]\.?)?\s*$")
_FROM = re.compile(r"^\s*(?:From|De|Von)\s+(.+?)\s+(?:to|à|an)\s+(.+?)\s*[:：]\s*(.*)$", re.S | re.I)
_NAME_COLON = re.compile(r"^\s*([^:\n]{1,60}?)\s*:\s+(.+)$", re.S)
_ME = {"me", "you", "moi", "ich", "vous"}


def node_text(n: dict) -> str:
    return (n.get("value") or n.get("title") or n.get("desc") or "").strip()


def chat_area(nodes: list[dict], bundle_id: str | None) -> list[dict]:
    """Nodes inside the first element that names itself as the chat (not the caption area)."""
    hints = CHAT_HINTS.get(bundle_id or "", []) + CHAT_HINTS["*"]
    for i, n in enumerate(nodes):
        label = " ".join(str(n.get(k) or "") for k in ("title", "desc", "id")).lower()
        if "caption" in label or "transcript" in label:
            continue
        if any(h in label for h in hints) and len(node_text(n)) < 60:
            depth = n["depth"]
            inside = []
            for m in nodes[i + 1:]:
                if m["depth"] <= depth:
                    break
                inside.append(m)
            if inside:
                return inside
    return []


def _is_name(t: str) -> bool:
    words = t.split()
    return (1 <= len(words) <= 4 and len(t) <= 40 and not t.endswith((".", "?", "!", ",")) and t[:1].isupper()
            and not _TIME.match(t))


def parse_messages(area: list[dict]) -> list[tuple[str | None, str | None, str]]:
    """(sender, time as shown, text)."""
    out: list[tuple[str | None, str | None, str]] = []
    sender: str | None = None
    when: str | None = None
    expect_text = False      # just after a sender (and time): a short line is the message, not a new sender
    for n in area:
        t = node_text(n)
        if not t or t.lower() in ("chat", "meeting chat", "send", "type message here…", "type message here..."):
            continue
        m = _FROM.match(t)
        if m:
            sender, when = m.group(1).strip(), None
            expect_text = not m.group(3).strip()
            if m.group(3).strip():
                out.append((sender, when, m.group(3).strip()))
            continue
        if _TIME.match(t):
            when = t.strip()
            expect_text = True
            continue
        m = _NAME_COLON.match(t)
        if m and _is_name(m.group(1)):
            out.append((m.group(1).strip(), when, m.group(2).strip()))
            expect_text = False
            continue
        if _is_name(t) and not expect_text:
            sender, when = t, None
            expect_text = True
            continue
        out.append((sender, when, t))
        expect_text = False
    return out


def is_me(sender: str | None, me_name: str | None = None) -> bool:
    if not sender:
        return False
    s = sender.strip().lower()
    return s in _ME or s.endswith("(me)") or s.endswith("(you)") or (bool(me_name) and s == me_name.lower())


@dataclass
class ChatTracker:
    """Messages seen so far in one call; a message is new the first time its sender and text are seen
    (the same text twice from one sender counts twice only if it appears twice in one read)."""
    seen: dict[str, int] = field(default_factory=dict)

    def update(self, messages: list[tuple[str | None, str | None, str]]) -> list[tuple[str, str | None, str | None, str]]:
        counts: dict[str, int] = {}
        new = []
        for sender, when, text in messages:
            key = hashlib.sha1(f"{sender}\x00{text}".encode()).hexdigest()[:16]
            counts[key] = counts.get(key, 0) + 1
            if counts[key] > self.seen.get(key, 0):
                self.seen[key] = counts[key]
                new.append((f"{key}-{counts[key]}", sender, when, text))
        return new
