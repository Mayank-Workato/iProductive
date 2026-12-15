"""Captions and speaker names read from the call app through Accessibility.

iOSService returns the app's text-bearing elements in document order. An adapter finds the
caption area and turns it into (speaker, text) lines; CaptionTracker turns successive reads into
new and growing caption rows.

The caption-area hints below are a first guess per app. They must be checked against real calls:
run `pc-python icapture ax-dump` during a call with captions on and add the result to
python/tests/fixtures/ax/ so each adapter is tested against what the app really shows.
"""
from __future__ import annotations

import re
import uuid
from dataclasses import dataclass, field

CAPTION_HINTS = {
    "us.zoom.xos": ["caption", "subtitle", "live transcript"],
    "com.microsoft.teams2": ["live captions", "caption"],
    "com.microsoft.teams": ["live captions", "caption"],
    "com.amazon.Amazon-Chime": ["caption"],
    "com.tinyspeck.slackmacgap": ["caption"],
    "Cisco-Systems.Spark": ["caption", "closed caption"],
    "com.cisco.webexmeetingsapp": ["caption", "closed caption"],
    "*": ["caption", "captions", "subtitle", "untertitel", "sous-titres", "transcript"],
}
_NAME_COLON = re.compile(r"^\s*([^:\n]{1,60}?)\s*:\s+(.+)$", re.S)


def node_text(n: dict) -> str:
    return (n.get("value") or n.get("title") or n.get("desc") or "").strip()


def caption_area(nodes: list[dict], bundle_id: str | None) -> list[dict]:
    """The nodes inside the first element that names itself as captions."""
    hints = CAPTION_HINTS.get(bundle_id or "", []) + CAPTION_HINTS["*"]
    for i, n in enumerate(nodes):
        label = " ".join(str(n.get(k) or "") for k in ("title", "desc", "id")).lower()
        if any(h in label for h in hints) and len(node_text(n)) < 80:
            depth = n["depth"]
            inside = []
            for m in nodes[i + 1:]:
                if m["depth"] <= depth:
                    break
                inside.append(m)
            if inside:
                return inside
    return []


def parse_lines(area: list[dict]) -> list[tuple[str | None, str]]:
    """(speaker, text) pairs. Handles "Name: text" in one element, and a short name element
    followed by a longer text element."""
    lines: list[tuple[str | None, str]] = []
    pending_name: str | None = None
    for n in area:
        t = node_text(n)
        if not t:
            continue
        m = _NAME_COLON.match(t)
        if m and len(m.group(1).split()) <= 5:
            lines.append((m.group(1).strip(), m.group(2).strip()))
            pending_name = None
        elif len(t.split()) <= 4 and not t.endswith((".", "?", "!")) and t[:1].isupper() and pending_name is None:
            pending_name = t
        else:
            lines.append((pending_name, t))
            pending_name = None
    return lines


@dataclass
class CaptionRow:
    id: str
    speaker: str | None
    text: str
    wall_ms: int


@dataclass
class CaptionTracker:
    """Turns successive caption reads into rows: a line that grows updates its row; a new line
    adds a row. Lines scrolled out of the caption area are kept as they were last seen."""
    rows: list[CaptionRow] = field(default_factory=list)
    _visible: list[CaptionRow] = field(default_factory=list)

    def update(self, lines: list[tuple[str | None, str]], wall_ms: int) -> tuple[list[CaptionRow], list[CaptionRow]]:
        """Returns (new rows, changed rows)."""
        new, changed = [], []
        visible: list[CaptionRow] = []
        pool = list(self._visible)
        for speaker, text in lines:
            match = None
            for r in pool:
                same_speaker = r.speaker == speaker or speaker is None or r.speaker is None
                if same_speaker and (text.startswith(r.text[: max(8, len(r.text) // 2)]) or r.text == text):
                    match = r
                    break
            if match:
                pool.remove(match)
                if match.text != text:
                    match.text = text
                    if speaker and not match.speaker:
                        match.speaker = speaker
                    changed.append(match)
                visible.append(match)
            else:
                row = CaptionRow(str(uuid.uuid4()), speaker, text, wall_ms)
                self.rows.append(row)
                new.append(row)
                visible.append(row)
        self._visible = visible
        return new, changed
