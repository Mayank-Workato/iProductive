"""Text helpers ported from the Swift streaming code: glossary, refinement guard, overlap trimmer, word lists."""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from pathlib import Path

_WORD = re.compile(r"[^\w' ]+", re.UNICODE)


def words(text: str) -> list[str]:
    """Lowercase words, keeping letters of any script (accents matter in French and German)."""
    return [w for w in _WORD.sub(" ", text.lower()).replace("_", " ").split(" ") if w]


def _norm(w: str) -> str:
    return "".join(c for c in w.lower() if c.isalnum() or c == "'")


@dataclass
class Glossary:
    """Names of customers, products and colleagues. Biases Whisper's prompt and Apple's contextual strings."""
    terms: list[str] = field(default_factory=list)

    def __post_init__(self):
        seen: set[str] = set()
        out = []
        for t in self.terms:
            t = t.strip()
            if not t or t.startswith("#") or t.lower() in seen:
                continue
            seen.add(t.lower())
            out.append(t)
        self.terms = out

    @classmethod
    def from_text(cls, text: str) -> "Glossary":
        return cls(text.splitlines())

    @classmethod
    def load(cls, *paths: Path) -> "Glossary":
        terms: list[str] = []
        for p in paths:
            try:
                terms += p.read_text(encoding="utf-8").splitlines()
            except OSError:
                pass
        return cls(terms)

    def whisper_prompt(self, max_chars: int = 600) -> str:
        """Whisper reads only the last ~224 prompt tokens, so cap the length, keeping the first terms."""
        out = ""
        for t in self.terms:
            nxt = t if not out else out + ", " + t
            if len(nxt) > max_chars:
                break
            out = nxt
        return out

    @staticmethod
    def ensure_file(path: Path) -> Path:
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("# PersonalCoach glossary: one term per line. Lines starting with # are ignored.\n"
                            "# Add names of customers, products and colleagues so transcripts spell them correctly.\n"
                            "# glossary-fr.txt and glossary-de.txt next to this file add terms for French and German.\n"
                            "Workato\n", encoding="utf-8")
        return path


NON_SPEECH = re.compile(r"^\s*[\[(].*[\])]\s*$")


def is_non_speech(text: str) -> bool:
    """"[BLANK_AUDIO]", "(music)", "♪ ..." and similar tags Whisper produces for silence or noise."""
    return bool(NON_SPEECH.match(text)) or "♪" in text


def choose(live: str, refined: str, same_language: bool = True) -> tuple[str, bool]:
    """Whether a refined text can replace the live text. Whisper can hallucinate on short or quiet audio,
    so an empty result, a tag, or a very different length is rejected. When Whisper heard another language
    than the live engine was set to, the live text is not comparable, so only empty results and tags are
    rejected."""
    live_t, new = live.strip(), refined.strip()
    if not new or is_non_speech(new):
        return live_t, False
    if not same_language:
        return new, True
    lw, nw = len(live_t.split()), len(new.split())
    if lw > 0:
        ratio = nw / lw
        lo, hi = (0.5, 2.0) if lw >= 4 else (0.25, 3.0)
        if not (lo <= ratio <= hi):
            return live_t, False
    return new, True


def trim_leading(refined: str, previous: str | None, live: str | None = None, max_words: int = 4) -> str:
    """Refinement audio is padded, so a refined segment can start with the previous segment's last words.
    Drop that repeated lead-in, unless the live text starts with the same words (then they were said twice)."""
    if not previous:
        return refined
    ws = refined.split()
    prev = [_norm(w) for w in previous.split()]
    if len(ws) <= 1 or not prev:
        return refined
    for k in range(min(max_words, len(prev), len(ws) - 1), 0, -1):
        tail = prev[-k:]
        head = [_norm(w) for w in ws[:k]]
        if tail != head or "" in tail:
            continue
        if live is not None and [_norm(w) for w in live.split()[:k]] == head:
            return refined
        return " ".join(ws[k:])
    return refined
