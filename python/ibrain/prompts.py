"""Prompts and answer schemas for the local chat model. Answers are JSON constrained by a schema, so a reply
the code cannot read is rare; anything that still does not fit is dropped, never shown half-read."""
from __future__ import annotations

import time

LIVE_SCHEMA = {
    "type": "object",
    "properties": {
        "action_items": {"type": "array", "maxItems": 4, "items": {
            "type": "object",
            "properties": {"text": {"type": "string"}, "owner": {"type": "string"},
                           "direction": {"type": "string", "enum": ["mine", "theirs", "unknown"]},
                           "due": {"type": "string"}},
            "required": ["text", "owner", "direction", "due"]}},
        "reminders": {"type": "array", "maxItems": 2, "items": {
            "type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}},
        "nudges": {"type": "array", "maxItems": 1, "items": {
            "type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}},
        "questions": {"type": "array", "maxItems": 2, "items": {
            "type": "object", "properties": {"question": {"type": "string"}, "search": {"type": "string"}},
            "required": ["question", "search"]}},
    },
    "required": ["action_items", "reminders", "nudges", "questions"],
}

LIVE_SYSTEM = """You help {me} during a live call. You read the newest part of the transcript and suggest only \
what is new and useful right now. Transcript lines look like "[mm:ss] Speaker: text"; "You" is {me}.

Return JSON with four lists. Each may be empty, and usually most are.
- action_items: concrete tasks someone in the call committed to or was asked to do in the NEW lines. \
text says what will be done, starting with a verb. owner is the person's name as heard, "me" for You, or "" if \
unclear. direction is "mine" when You took it on, "theirs" when someone else did, else "unknown". due is the \
deadline as said ("Friday", "next week", "March 3") or "".
- reminders: something from the Context that You should bring up in this call (an open item with these people, \
a recent message). Only when the conversation makes it relevant.
- nudges: one short coaching tip about how You are running the call, only when clearly warranted (You talked \
for minutes without a question, a question to You went unanswered, the call is over time).
- questions: factual questions asked in the NEW lines that You may need help answering. search is a short \
phrase of 3 to 8 words to look up in a knowledge base: the topic only, with no people's names, company names, \
amounts or other details from the call.

Write each item in under 20 words, in the language the call is in. Never repeat or rephrase anything listed \
under "Already suggested". Never invent facts."""

ANSWER_SCHEMA = {
    "type": "object",
    "properties": {"answer": {"type": "string"}, "used": {"type": "array", "items": {"type": "integer"}}},
    "required": ["answer", "used"],
}

ANSWER_SYSTEM = """You answer a question for {me} during a call, in at most two short sentences, using only the \
numbered snippets. List the numbers of the snippets you used. If the snippets do not answer the question, \
answer "" and used []. Answer in the language of the question."""


def clock(seconds: float) -> str:
    s = max(0, int(seconds))
    return f"{s // 60:02d}:{s % 60:02d}"


def live_messages(me: str, meeting: dict, lines: list[dict], new_from: int, context: list[str],
                  already: list[str], now_s: float | None = None) -> list[dict]:
    """lines: [{t (seconds from start), speaker, text}] oldest first; lines[new_from:] are new."""
    parts = []
    head = [f"Meeting: {meeting.get('title') or 'untitled'}"]
    if meeting.get("attendees"):
        head.append("Attendees: " + ", ".join(meeting["attendees"][:15]))
    if meeting.get("scheduled_end"):
        left = (meeting["scheduled_end"] - (now_s or time.time())) / 60
        head.append(f"Scheduled to end in {left:.0f} minutes" if left >= 0 else f"Over time by {-left:.0f} minutes")
    parts.append("\n".join(head))
    if context:
        parts.append("Context:\n" + "\n".join(f"- {c}" for c in context))
    if already:
        parts.append("Already suggested:\n" + "\n".join(f"- {a}" for a in already[-25:]))
    earlier = lines[:new_from]
    if earlier:
        parts.append("Earlier in the call:\n" + "\n".join(_line(x) for x in earlier))
    parts.append("NEW lines:\n" + "\n".join(_line(x) for x in lines[new_from:]))
    return [{"role": "system", "content": LIVE_SYSTEM.format(me=me)},
            {"role": "user", "content": "\n\n".join(parts)}]


def answer_messages(me: str, question: str, snippets: list[dict]) -> list[dict]:
    body = "\n".join(f"[{i + 1}] ({s.get('source', '')}) {s['text'][:700]}" for i, s in enumerate(snippets))
    return [{"role": "system", "content": ANSWER_SYSTEM.format(me=me)},
            {"role": "user", "content": f"Question: {question}\n\nSnippets:\n{body}"}]


def _line(x: dict) -> str:
    return f"[{clock(x['t'])}] {x['speaker']}: {x['text']}"
