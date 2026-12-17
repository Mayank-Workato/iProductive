"""Prompts and schemas for the work iBrain does outside calls: meeting summaries, commitments in messages,
pre-meeting briefs and the daily digest. Each asks for JSON; anything that does not fit is dropped."""
from __future__ import annotations

ITEM = {"type": "object",
        "properties": {"text": {"type": "string"}, "owner": {"type": "string"},
                       "direction": {"type": "string", "enum": ["mine", "theirs", "unknown"]},
                       "due": {"type": "string"}},
        "required": ["text", "owner", "direction", "due"]}

SUMMARY_SCHEMA = {"type": "object", "properties": {
    "summary": {"type": "array", "maxItems": 8, "items": {"type": "string"}},
    "decisions": {"type": "array", "maxItems": 8, "items": {"type": "string"}},
    "action_items": {"type": "array", "maxItems": 15, "items": ITEM},
    "open_questions": {"type": "array", "maxItems": 6, "items": {"type": "string"}},
}, "required": ["summary", "decisions", "action_items", "open_questions"]}

SUMMARY_SYSTEM = """You write the notes of a meeting for {me} from its transcript. Lines are "[mm:ss] Speaker: \
text"; "You" is {me}.
- summary: up to 8 short bullet sentences on what was discussed and concluded, most important first.
- decisions: what was agreed.
- action_items: every commitment or request: text starts with a verb; owner is the person's name, or "me" for \
{me}; direction "mine" when {me} owns it, "theirs" when someone else does; due as said, or "".
- open_questions: questions left unanswered.
Write in English unless most of the meeting is in another language. Never invent anything."""

PART_SCHEMA = {"type": "object", "properties": {
    "notes": {"type": "array", "maxItems": 10, "items": {"type": "string"}},
    "action_items": {"type": "array", "maxItems": 10, "items": ITEM},
}, "required": ["notes", "action_items"]}

PART_SYSTEM = """You take notes on one part of a long meeting for {me}. Lines are "[mm:ss] Speaker: text"; \
"You" is {me}. notes: up to 10 short sentences on what was said and decided. action_items: commitments and \
requests (owner "me" for {me}, direction "mine"/"theirs"/"unknown", due as said or ""). Never invent anything."""

COMMIT_SCHEMA = {"type": "object", "properties": {"items": {"type": "array", "maxItems": 20, "items": {
    "type": "object",
    "properties": {"message": {"type": "integer"}, "text": {"type": "string"}, "owner": {"type": "string"},
                   "direction": {"type": "string", "enum": ["mine", "theirs", "unknown"]}, "due": {"type": "string"}},
    "required": ["message", "text", "owner", "direction", "due"]}}}, "required": ["items"]}

COMMIT_SYSTEM = """You find commitments in {me}'s messages. Each message is numbered and shows who sent it; \
"me" is {me}. Return an item for each concrete task someone committed to ("I'll send it Friday") or was \
asked to do ("can you review the SOW?") — not greetings, thanks, FYIs or questions answered in the same \
thread. message is the number of the message. text starts with a verb and is under 15 words. owner is who will \
do it ("me" for {me}). direction "mine" when {me} owns it, else "theirs". due as said, or "". Most messages \
have none; an empty list is fine."""

BRIEF_SCHEMA = {"type": "object", "properties": {
    "context": {"type": "array", "maxItems": 5, "items": {"type": "string"}},
    "open_items": {"type": "array", "maxItems": 6, "items": {"type": "string"}},
    "talking_points": {"type": "array", "maxItems": 5, "items": {"type": "string"}},
}, "required": ["context", "open_items", "talking_points"]}

BRIEF_SYSTEM = """You prepare {me} for a meeting in a few minutes, from notes of earlier meetings with these \
people, open action items and recent messages. context: what happened last time and since (short bullets). \
open_items: commitments still open, each with its owner. talking_points: what {me} should raise or ask. Only \
use what is given; if there is little, return little."""

DIGEST_SCHEMA = {"type": "object", "properties": {
    "headline": {"type": "string"},
    "focus": {"type": "array", "maxItems": 5, "items": {"type": "string"}},
}, "required": ["headline", "focus"]}

DIGEST_SYSTEM = """You write {me}'s morning digest from today's meetings, overdue and due action items, and \
messages still waiting for a reply. headline: one sentence on the day. focus: up to 5 bullets of what matters \
most today, most urgent first, naming people and deadlines. Only use what is given."""


def numbered(lines: list[str]) -> str:
    return "\n".join(f"[{i + 1}] {x}" for i, x in enumerate(lines))
