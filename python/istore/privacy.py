"""Redaction rules and export.

Redaction rules (table `redaction`) replace a word, a phrase or a regular expression in every text iStore
stores from then on (messages, transcript lines, notes, summaries, items, drafts...), and in what iConnect sends
out. Applying them to text stored earlier is a separate step you start; it rewrites that text and cannot be
undone.

An export writes your data, decrypted, as JSON Lines files in a new folder you choose: one file per table.
Sign-ins (credential), vectors (embedding) and recordings are left out.
"""
from __future__ import annotations

import json
import os
import re
import time
from pathlib import Path

# Text columns that rules apply to.
REDACT_COLUMNS = {
    "message": ("subject", "body"), "transcript_segment": ("text",), "summary": ("text",), "note": ("text",),
    "action_item": ("text",), "suggestion": ("text",), "caption": ("text",), "screen_text": ("text",),
    "translation": ("text",), "draft": ("subject", "body"), "coaching_note": ("text",), "thread": ("subject",),
}
EXPORT_SKIP = {"credential", "embedding", "meta"}
MAX_PATTERN = 200


class Rule:
    def __init__(self, row: dict):
        self.id = row["id"]
        pat = row["pattern"]
        self.rx = re.compile(pat if row.get("is_regex") else re.escape(pat), 0 if row.get("is_regex") else re.I)
        self.replacement = row.get("replacement") or "[redacted]"

    def apply(self, text: str) -> str:
        return self.rx.sub(self.replacement, text)


def check(pattern: str, is_regex: bool) -> None:
    """Raises ValueError for a rule that cannot be used."""
    if not pattern or not pattern.strip():
        raise ValueError("the pattern is empty")
    if len(pattern) > MAX_PATTERN:
        raise ValueError(f"the pattern is longer than {MAX_PATTERN} characters")
    if is_regex:
        try:
            rx = re.compile(pattern)
        except re.error as e:
            raise ValueError(f"not a valid regular expression: {e}") from None
        if rx.fullmatch(""):
            raise ValueError("the expression matches empty text")


def apply(rules: list[Rule], text):
    if not rules or not isinstance(text, str) or not text:
        return text
    for r in rules:
        text = r.apply(text)
    return text


def redact_rows(rules: list[Rule], table: str, rows: list[dict]) -> list[dict]:
    cols = REDACT_COLUMNS.get(table)
    if not rules or not cols:
        return rows
    out = []
    for row in rows:
        if isinstance(row, dict) and any(c in row for c in cols):
            row = {**row, **{c: apply(rules, row[c]) for c in cols if c in row}}
        out.append(row)
    return out


def redact_existing(db, rules: list[Rule]) -> dict[str, int]:
    """Rewrites stored text with the rules. Returns the rows changed per table."""
    changed: dict[str, int] = {}
    if not rules:
        return changed
    for table, cols in REDACT_COLUMNS.items():
        n = 0
        db.execute("BEGIN")
        try:
            for rowid, *vals in db.execute(f"SELECT rowid, {', '.join(cols)} FROM {table}").fetchall():
                new = [apply(rules, v) for v in vals]
                if new != list(vals):
                    sets = [(c, v) for c, v, old in zip(cols, new, vals) if v != old]
                    db.execute(f"UPDATE {table} SET {', '.join(f'{c} = ?' for c, _ in sets)} WHERE rowid = ?",
                               [v for _, v in sets] + [rowid])
                    n += 1
            db.execute("COMMIT")
        except Exception:
            db.execute("ROLLBACK")
            raise
        if n:
            changed[table] = n
    return changed


def export(db, tables: list[str], dest: Path, schema_version: int) -> dict:
    """Writes each table to <dest>/PersonalCoach export <date>/<table>.jsonl. Returns the folder and counts."""
    dest = Path(dest).expanduser()
    if not dest.is_absolute():
        raise ValueError("choose a folder (an absolute path)")
    if not dest.is_dir():
        raise ValueError("that folder does not exist")
    out = dest / time.strftime("PersonalCoach export %Y-%m-%d %H%M%S")
    out.mkdir(mode=0o700)
    counts = {}
    for table in tables:
        if table in EXPORT_SKIP:
            continue
        cur = db.execute(f"SELECT * FROM {table}")
        names = [d[0] for d in cur.description]
        n = 0
        path = out / f"{table}.jsonl"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            for row in cur:
                rec = {}
                for k, v in zip(names, row):
                    if isinstance(v, (bytes, bytearray, memoryview)):
                        continue                      # recordings and other binary values stay in the store
                    if k.endswith("_json") and isinstance(v, str):
                        try:
                            v = json.loads(v)
                        except ValueError:
                            pass
                    rec[k] = v
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
                n += 1
        counts[table] = n
    manifest = {"exported_at": time.time(), "schema_version": schema_version, "tables": counts,
                "left_out": sorted(EXPORT_SKIP | {"recordings (media files)"}),
                "note": "Not encrypted. Keep this folder somewhere safe or delete it when done."}
    fd = os.open(out / "manifest.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=2)
    return {"folder": str(out), "tables": counts}
