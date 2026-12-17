"""Who said what on the "Them" track.

Names come from, best first:
1. the call app's captions (iCapture reads "Name: text" through Accessibility): the caption whose words and time
   match a transcript line names it;
2. speaker separation (diarize.py, when its model is installed): lines of one voice share the name a caption gave
   any of them, and a voice heard in an earlier call is recognised from its voiceprint;
3. a call with one other person: the only other attendee (calendar, or Zoom's participant list).
Each name is linked to a person: an attendee whose full name or unique first name matches, else a person created
from the caption name (people.py later merges it with the same person seen elsewhere).
"""
from __future__ import annotations

import logging
import time

from pc_common.channel import ChannelError

from .live import tokens
from .people import norm

log = logging.getLogger("pc.ibrain.speakers")
BEFORE_MS, AFTER_MS = 2500, 5000


def caption_name(seg_start_ms: int, seg_end_ms: int, text: str, captions: list[dict]) -> str | None:
    """The speaker of the caption that best matches a transcript line: same words, around the same time."""
    words = tokens(text)
    best, best_score = None, 0.0
    for c in captions:
        name = (c.get("speaker_name") or "").strip()
        w = c.get("wall_ms") or 0
        if not name or not (seg_start_ms - BEFORE_MS <= w <= seg_end_ms + AFTER_MS):
            continue
        cw = tokens(c.get("text") or "")
        overlap = len(words & cw) / len(words) if words else 0.0
        near = 1.0 - min(abs(w - seg_start_ms), 8000) / 8000
        score = overlap * 2 + near * 0.3
        if score > best_score:
            best, best_score = name, score
    if best is None:
        return None
    # Words must agree unless the line is too short to tell.
    return best if best_score >= 0.6 or len(words) <= 2 else None


def name_lines(segments: list[dict], captions: list[dict], started_ms: int,
               others: list[str] | None = None) -> dict[str, str]:
    """segment id -> name for "Them" lines (track system). others: the other attendees' names."""
    out: dict[str, str] = {}
    them = [s for s in segments if s.get("track") == "system"]
    for s in them:
        start = s.get("wall_ms") or int(started_ms + (s.get("start_time") or 0) * 1000)
        end = start + int(max(0.0, (s.get("end_time") or 0) - (s.get("start_time") or 0)) * 1000)
        n = caption_name(start, end, s.get("text") or "", captions)
        if n:
            out[s["id"]] = n
    # Voices: one name per diarization label, by majority of the named lines.
    by_label: dict[str, dict[str, int]] = {}
    for s in them:
        label = s.get("voice")
        if label is not None and s["id"] in out:
            by_label.setdefault(label, {}).setdefault(out[s["id"]], 0)
            by_label[label][out[s["id"]]] += 1
    for s in them:
        label = s.get("voice")
        if s["id"] not in out and label in by_label:
            out[s["id"]] = max(by_label[label].items(), key=lambda kv: kv[1])[0]
    # One other person in the call: every unnamed line is theirs.
    names = set(out.values())
    if others and len(others) == 1 and names <= {others[0]} | {n for n in names if _same(n, others[0])}:
        for s in them:
            out.setdefault(s["id"], others[0])
    return out


def _same(a: str, b: str) -> bool:
    na, nb = norm(a), norm(b)
    return na == nb or (na.split() and nb.split() and (na == nb.split()[0] or nb == na.split()[0]))


def match_person(name: str, attendees: list[dict]) -> dict | None:
    """An attendee with this full name, or the only one with this first name."""
    n = norm(name)
    full = [a for a in attendees if norm(a.get("name")) == n]
    if full:
        return full[0]
    first = n.split()[0] if n.split() else ""
    if not first:
        return None
    firsts = [a for a in attendees if norm(a.get("name")).split()[:1] == [first]]
    if len(firsts) == 1:
        return firsts[0]
    return None


async def name_meeting(store, event_id: str, voices: dict[str, int] | None = None,
                       voice_people: dict[int, tuple[str, str]] | None = None) -> dict:
    """After a call: names the Them lines of a meeting and links them to people. voices: segment id -> voice
    index from speaker separation; voice_people: voice -> (person id, name) recognised by voiceprint.
    Returns counts and, per voice, the person it was named as."""
    ev = (await store.call("store.get", {"table": "event", "id": event_id}))["row"]
    if ev is None:
        return {"named": 0}
    segs = (await store.call("store.query", {"table": "transcript_segment", "where": {"event_id": event_id},
                                             "order_by": "start_time", "limit": 10000}, timeout=30))["rows"]
    caps = (await store.call("store.query", {"table": "caption", "where": {"event_id": event_id},
                                             "order_by": "wall_ms", "limit": 20000}, timeout=30))["rows"]
    att = (await store.call("store.attendees", {"event_id": event_id}))["attendees"]
    others = [a["name"] for a in att if not a.get("is_me") and a.get("name")]
    for sg in segs:
        if voices and sg["id"] in voices:
            sg["voice"] = voices[sg["id"]]
    names = name_lines(segs, caps, int((ev.get("started_at") or 0) * 1000), others)
    for sg in segs:   # a voice recognised from an earlier call names lines no caption named
        v = sg.get("voice")
        if sg.get("track") == "system" and sg["id"] not in names and voice_people and v in voice_people:
            names[sg["id"]] = voice_people[v][1]
    if not names:
        return {"named": 0, "voices": {}}
    persons: dict[str, str | None] = {}
    unmatched = []
    for n in set(names.values()):
        a = match_person(n, att)
        if a:
            persons[n] = a["id"]
            if a.get("name") and a["name"] != n:   # "Alex" in captions is Alex Kim in the invite
                names = {sid: (a["name"] if x == n else x) for sid, x in names.items()}
                persons[a["name"]] = a["id"]
        else:
            unmatched.append(n)
    if unmatched:
        # Caption names nobody in the invite matched: people of their own, attending by caption.
        rows = (await store.call("store.set_attendees", {"event_id": event_id, "source": "caption",
                                                         "attendees": [{"name": n} for n in unmatched]}))["attendees"]
        for n in unmatched:
            p = next((r for r in rows if r.get("name") == n), None)
            persons[n] = p["id"] if p else None
    now = time.time()
    await store.call("store.put", {"table": "transcript_segment", "rows": [
        {"id": sid, "speaker": n, "person_id": persons.get(n)} for sid, n in names.items()]}, timeout=30)
    idents = [{"source": "caption", "handle": f"{event_id}:{n}", "display_name": n, "person_id": pid,
               "confidence": 0.8, "created_at": now} for n, pid in persons.items() if pid]
    if idents:
        try:
            await store.call("store.put", {"table": "identity", "rows": idents, "conflict": ["source", "handle"]})
        except ChannelError:
            pass
    by_voice: dict[int, dict[str, int]] = {}
    for sg in segs:
        if sg.get("voice") is not None and sg["id"] in names and persons.get(names[sg["id"]]):
            d = by_voice.setdefault(sg["voice"], {})
            pid = persons[names[sg["id"]]]
            d[pid] = d.get(pid, 0) + 1
    return {"named": len(names), "people": len(persons),
            "voices": {v: max(d.items(), key=lambda kv: kv[1])[0] for v, d in by_voice.items()}}


class LiveNames:
    """Caption names for a call in progress, so live suggestions know who asked or promised what."""

    def __init__(self):
        self.captions: list[dict] = []

    def add(self, body: dict) -> None:
        if body.get("speaker_name") and body.get("wall_ms"):
            self.captions.append({"speaker_name": body["speaker_name"], "text": body.get("text") or "",
                                  "wall_ms": body["wall_ms"]})
            if len(self.captions) > 400:
                self.captions = self.captions[-300:]

    def name(self, line: dict) -> str | None:
        return caption_name(line["wall_ms"], line["end_ms"], line["text"], self.captions)
