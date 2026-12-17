"""What iBrain keeps about the call in progress, and the small text rules around suggestions: whether a new
suggestion repeats an earlier one, and when a spoken deadline falls."""
from __future__ import annotations

import datetime as dt
import re
import time

STOP = set("""a an the and or but if then so to of in on at by for with from as is are was were be been it its this
that these those i you he she we they me my your our their them us do does did will would can could should shall
may might must have has had not no yes just also very really about into over up out off than too let lets let's
le la les un une des et ou de du en au aux pour par sur avec dans est sont je tu il elle nous vous ils elles
der die das ein eine und oder zu von mit auf für ist sind ich du er sie wir ihr es nicht""".split())

_WORD = re.compile(r"[\w']+", re.UNICODE)


def tokens(text: str) -> set[str]:
    return {w for w in (m.group(0).lower().strip("'") for m in _WORD.finditer(text or ""))
            if len(w) > 2 and w not in STOP}


def similar(a: str, b: str, threshold: float = 0.5) -> bool:
    ta, tb = tokens(a), tokens(b)
    if not ta or not tb:
        return (a or "").strip().lower() == (b or "").strip().lower()
    inter = len(ta & tb)
    return inter / len(ta | tb) >= threshold or inter / min(len(ta), len(tb)) >= 0.8


def dedupe_key(text: str) -> str:
    return " ".join(sorted(tokens(text)))[:200]


# ---------------------------------------------------------------- deadlines

_DAYS = {
    "monday": 0, "tuesday": 1, "wednesday": 2, "thursday": 3, "friday": 4, "saturday": 5, "sunday": 6,
    "lundi": 0, "mardi": 1, "mercredi": 2, "jeudi": 3, "vendredi": 4, "samedi": 5, "dimanche": 6,
    "montag": 0, "dienstag": 1, "mittwoch": 2, "donnerstag": 3, "freitag": 4, "samstag": 5, "sonntag": 6,
    "mon": 0, "tue": 1, "wed": 2, "thu": 3, "fri": 4,
}
_MONTHS = {
    "january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7, "august": 8,
    "september": 9, "october": 10, "november": 11, "december": 12,
    "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9, "oct": 10,
    "nov": 11, "dec": 12,
    "janvier": 1, "février": 2, "fevrier": 2, "mars": 3, "avril": 4, "mai": 5, "juin": 6, "juillet": 7,
    "août": 8, "aout": 8, "septembre": 9, "octobre": 10, "novembre": 11, "décembre": 12, "decembre": 12,
    "januar": 1, "februar": 2, "märz": 3, "maerz": 3, "juni": 6, "juli": 7, "oktober": 10, "dezember": 12,
}


def due_date(text: str, now: float | None = None) -> float | None:
    """End of the day a spoken deadline names, as epoch seconds (local time), or None when unclear."""
    if not text:
        return None
    t = text.lower().strip()
    today = dt.datetime.fromtimestamp(now if now is not None else time.time()).date()

    def end(d: dt.date) -> float:
        return dt.datetime.combine(d, dt.time(17, 0)).timestamp()

    if re.search(r"\b(today|end of (the )?day|eod|aujourd'hui|heute)\b", t):
        return end(today)
    if re.search(r"\b(tomorrow|demain|morgen)\b", t):
        return end(today + dt.timedelta(days=1))
    if re.search(r"\b(end of (the )?week|eow|this week|fin de (la )?semaine|ende der woche|diese woche)\b", t):
        return end(today + dt.timedelta(days=(4 - today.weekday()) % 7))
    if re.search(r"\b(next week|semaine prochaine|nächste woche|naechste woche)\b", t):
        return end(today + dt.timedelta(days=7 - today.weekday() + 4))
    if re.search(r"\b(end of (the )?month|eom|fin du mois|ende des monats)\b", t):
        nxt = (today.replace(day=28) + dt.timedelta(days=4)).replace(day=1)
        return end(nxt - dt.timedelta(days=1))
    m = re.search(r"\b(\d{4})-(\d{2})-(\d{2})\b", t)
    if m:
        try:
            return end(dt.date(int(m[1]), int(m[2]), int(m[3])))
        except ValueError:
            return None
    m = re.search(r"\b([a-zäéû]+)\.? (\d{1,2})(st|nd|rd|th)?\b", t) or None
    d = None
    if m and m[1] in _MONTHS:
        d = _month_day(today, _MONTHS[m[1]], int(m[2]))
    else:
        m = re.search(r"\b(\d{1,2})(er|\.)? ([a-zäéû]+)\b", t)
        if m and m[3] in _MONTHS:
            d = _month_day(today, _MONTHS[m[3]], int(m[1]))
    if d:
        return end(d)
    for w, wd in _DAYS.items():
        if re.search(rf"\b{w}\b", t):
            ahead = (wd - today.weekday()) % 7 or 7
            # "next Friday" is Friday of next week when this week's Friday is still to come.
            if re.search(r"\bnext\b|\bprochain\b|\bnächsten\b", t) and ahead <= 6 - today.weekday():
                ahead += 7
            return end(today + dt.timedelta(days=ahead))
    return None


def _month_day(today: dt.date, month: int, day: int) -> dt.date | None:
    try:
        d = dt.date(today.year, month, day)
    except ValueError:
        return None
    return d if d >= today - dt.timedelta(days=7) else d.replace(year=d.year + 1)


# ---------------------------------------------------------------- the call

class LiveCall:
    """Final lines of one call (Apple's live final, replaced by Whisper's revision), oldest first."""

    def __init__(self, event_id: str, started_ms: int | None = None, title: str | None = None, app: str | None = None):
        self.event_id = event_id
        self.started_ms = int(started_ms) if started_ms is not None else int(time.time() * 1000)
        self.title = title
        self.app = app
        self.lines: dict[str, dict] = {}
        self.covered_ms = 0          # lines that end before this were in an earlier cycle
        self.sent: list[tuple[str, str]] = []  # (kind, text) already suggested this call
        self.meeting: dict = {}      # title, attendees [names], attendee_ids, scheduled_end
        self.meeting_at = 0.0
        self.names = None            # speakers.LiveNames: caption names for "Them" lines
        self.sent_vecs: list[dict] = []  # {kind, owner, vec} of suggestions sent, for repeats in other words
        self.cycles = 0
        self.skipped = 0
        self.nudged: dict[str, float] = {}   # rule -> when it last nudged (coaching)
        self.rules_at = 0.0
        self.last_cycle_s: float | None = None

    def add(self, body: dict) -> bool:
        """A `transcript` event. Returns True when it changed the final text."""
        sid = body.get("id")
        if not sid:
            return False
        if body.get("withdrawn"):
            return self.lines.pop(sid, None) is not None
        if body.get("stage") not in ("live_final", "final") and not body.get("final"):
            return False
        text = (body.get("text") or "").strip()
        if not text:
            return self.lines.pop(sid, None) is not None
        start = float(body.get("start") or 0.0)
        wall = int(body["wall_ms"]) if body.get("wall_ms") is not None else int(self.started_ms + start * 1000)
        end_ms = wall + int(max(0.0, float(body.get("end") or start) - start) * 1000)
        track = body.get("track")
        speaker = body.get("speaker") or ""
        if track == "mic" or speaker.lower() in ("you", "me", "mic"):
            speaker = "You"
        elif not speaker or speaker.lower() in ("them", "system", "remote"):
            speaker = "Them"
        self.lines[sid] = {"id": sid, "t": max(0.0, (wall - self.started_ms) / 1000), "speaker": speaker,
                           "text": text, "wall_ms": wall, "end_ms": end_ms, "language": body.get("language")}
        return True

    def ordered(self) -> list[dict]:
        return sorted(self.lines.values(), key=lambda x: x["wall_ms"])

    def has_new(self) -> bool:
        return any(x["end_ms"] > self.covered_ms for x in self.lines.values())

    def window(self, seconds: float, max_words: int = 2200) -> tuple[list[dict], int]:
        """The last `seconds` of lines plus every new line, trimmed from the front to max_words.
        Returns (lines, index of the first new line)."""
        lines = self.ordered()
        if not lines:
            return [], 0
        last = lines[-1]["wall_ms"]
        keep = [x for x in lines if x["wall_ms"] >= last - seconds * 1000 or x["end_ms"] > self.covered_ms]
        words = 0
        for i in range(len(keep) - 1, -1, -1):
            words += len(keep[i]["text"].split())
            if words > max_words:
                keep = keep[i + 1:]
                break
        new_from = next((i for i, x in enumerate(keep) if x["end_ms"] > self.covered_ms), len(keep))
        if self.names is not None:
            keep = [{**x, "speaker": self.names.name(x) or x["speaker"]} if x["speaker"] == "Them" else x
                    for x in keep]
        return keep, new_from

    def mark_covered(self, lines: list[dict]) -> None:
        if lines:
            self.covered_ms = max(self.covered_ms, max(x["end_ms"] for x in lines))

    def is_repeat(self, text: str) -> bool:
        return any(similar(text, t) for _, t in self.sent)

    def language(self) -> str | None:
        langs = [x["language"] for x in self.ordered()[-20:] if x.get("language")]
        return max(set(langs), key=langs.count) if langs else None


SAME_MEANING = 0.82   # EmbeddingGemma: one task in other words 0.84-0.86; two tasks around one topic up to 0.82


def owner_key(owner: str, direction: str) -> str:
    o = (owner or "").strip().lower()
    if direction == "mine" or o in ("me", "i", "you", "myself"):
        return "me"
    return o.split()[0] if o.split() else ""


def said_before(vec, kind: str, owner: str, sent_vecs: list[dict], threshold: float = SAME_MEANING) -> bool:
    """A suggestion is a repeat in other words when an earlier one of the same kind and owner means the same."""
    for m in sent_vecs:
        if m["kind"] == kind and m["owner"] == owner and sum(x * y for x, y in zip(m["vec"], vec)) >= threshold:
            return True
    return False

