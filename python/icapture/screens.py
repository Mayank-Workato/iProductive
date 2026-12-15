"""Which screen to photograph during a call, and whether a screenshot repeats an earlier one.

Target: the screen shown in the meeting, or the call app's window when nobody shares.
- When you share, call apps show a small sharing toolbar; then the shared display is captured
  (PersonalCoach's own windows are left out by iOSService).
- Otherwise the call app's largest visible window: a share by someone else shows inside it.
  For a browser, the window whose title names the meeting service.
The sharing-toolbar titles below are a first guess per app and need checking on real calls.

Duplicates: a screenshot repeats an earlier one in the same meeting when their 256-bit
fingerprints differ in at most HASH_SAME bits, or in at most HASH_MAYBE bits and their screen
text is at least TEXT_SAME alike. A repeat is stored as a pointer to the first copy.
"""
from __future__ import annotations

import difflib
from dataclasses import dataclass, field

from . import callapps

HASH_SAME = 10
HASH_MAYBE = 40
TEXT_SAME = 0.95
BLANK_SPREAD = 3.0

# Window titles (lowercase substrings) that show you are sharing your screen.
SHARE_TOOLBARS = {
    "us.zoom.xos": ["zoom share toolbar", "share toolbar", "you are screen sharing"],
    "com.microsoft.teams2": ["sharing control bar", "you're sharing", "you are sharing"],
    "com.microsoft.teams": ["sharing control bar", "you're sharing"],
    "com.amazon.Amazon-Chime": ["screen share", "you are sharing"],
    "com.tinyspeck.slackmacgap": ["you're sharing your screen", "screen share"],
    "Cisco-Systems.Spark": ["sharing", "share control"],
    "com.cisco.webexmeetingsapp": ["sharing", "share control"],
    "*browser*": ["is sharing your screen", "is sharing a window", "is sharing this tab", "stop sharing"],
}


def hamming(a: str, b: str) -> int:
    return bin(int(a, 16) ^ int(b, 16)).count("1")


def text_similarity(a: str, b: str) -> float:
    a, b = " ".join(a.split()).lower(), " ".join(b.split()).lower()
    if not a and not b:
        return 1.0
    return difflib.SequenceMatcher(None, a, b, autojunk=False).ratio()


def choose_target(call_pid: int, bundle_id: str | None, windows: list[dict], displays: list[dict]) -> dict:
    """{"display_id": n} or {"window_id": n}, with "why"."""
    hints = SHARE_TOOLBARS.get(bundle_id or "", [])
    if callapps.is_browser(bundle_id):
        hints = hints + SHARE_TOOLBARS["*browser*"]
    mine = [w for w in windows if w["pid"] == call_pid and w.get("on_screen", True)]
    if any(any(h in (w.get("title") or "").lower() for h in hints) for w in mine):
        main = next((d for d in displays if d.get("main")), displays[0] if displays else None)
        if main:
            return {"display_id": main["display_id"], "why": "you are sharing"}
    normal = [w for w in mine if w.get("layer", 0) == 0 and w["w"] >= 200 and w["h"] >= 150]
    if callapps.is_browser(bundle_id):
        meeting = [w for w in normal if callapps.web_service(w.get("title"))]
        normal = meeting or normal
    if normal:
        best = max(normal, key=lambda w: w["w"] * w["h"])
        return {"window_id": best["window_id"], "why": "call window"}
    main = next((d for d in displays if d.get("main")), displays[0] if displays else None)
    return {"display_id": main["display_id"], "why": "no call window"} if main else {}


@dataclass
class Shot:
    media_id: str
    dhash: str
    text: str | None = None


@dataclass
class DuplicateFinder:
    """Remembers every distinct screenshot of one meeting."""
    shots: list[Shot] = field(default_factory=list)

    def match(self, dhash: str, text: str | None = None) -> Shot | None:
        best, best_d = None, 1 << 30
        for s in self.shots:
            d = hamming(dhash, s.dhash)
            if d <= HASH_SAME:
                if d < best_d:
                    best, best_d = s, d
                continue
            if d <= HASH_MAYBE and text is not None and s.text is not None \
                    and text_similarity(text, s.text) >= TEXT_SAME and d < best_d:
                best, best_d = s, d
        return best

    def add(self, shot: Shot) -> None:
        self.shots.append(shot)


def is_blank(spread: float) -> bool:
    return spread < BLANK_SPREAD
