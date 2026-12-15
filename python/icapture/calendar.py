"""Picks the calendar event a call belongs to. Ported from CalendarMatcher (Swift)."""
from __future__ import annotations

from . import callapps

EARLY_JOIN_S = 15 * 60
LATE_END_S = 5 * 60


def best_match(events: list[dict], at_ms: int, app_name: str | None, bundle_id: str | None) -> dict | None:
    """In progress (or about to start), not all-day, not declined by the user; preferring a
    meeting link that matches the app, then any meeting link, then attendees, then the start
    closest to the call."""
    hints = callapps.link_hints(app_name or "", bundle_id) if app_name else []
    links = callapps.all_links()

    def text(e):
        return " ".join(x for x in (e.get("location"), e.get("url"), e.get("notes")) if x).lower()

    def declined(e):
        return any(a.get("is_current_user") and a.get("response") == "declined" for a in e.get("attendees", []))

    cands = [e for e in events if not e.get("all_day")
             and e["start_ms"] - EARLY_JOIN_S * 1000 <= at_ms <= e["end_ms"] + LATE_END_S * 1000
             and not declined(e)]

    def score(e):
        t = text(e)
        s = 0
        if hints and any(h in t for h in hints):
            s += 4
        if any(l in t for l in links):
            s += 2
        if e.get("attendees"):
            s += 1
        return (s, -abs(e["start_ms"] - at_ms))

    return max(cands, key=score) if cands else None
