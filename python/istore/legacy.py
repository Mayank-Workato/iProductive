"""Imports today's single-app database and its recording folders into the encrypted store.

Rows keep their ids, so running the import again adds only what is new and never changes rows
already in the store. Recording files are encrypted into store/media; the originals are not
touched. Files under ~/Documents need macOS permission, so in the running app they are read
through iOSService (ServiceFiles); tests and the command line read them directly (LocalFiles).
"""
from __future__ import annotations

import os
import sqlite3
import time
import uuid
from pathlib import Path
from typing import Iterator, Protocol

from .store import Store, StoreError

# Parents before children, so foreign keys hold while inserting.
TABLES = ("person", "event", "transcript_segment", "message", "action_item", "coaching_note", "event_attendee")
SKIP_FILES = {".DS_Store"}
NAMESPACE = uuid.UUID("6f1d3a0e-58a4-4c34-9a55-1b8f5c1e2d40")

KINDS = {
    "recording.mp4": ("recording", "video/mp4"),
    "audio.wav": ("audio_mixed", "audio/wav"),
    "transcript.txt": ("transcript_file", "text/plain"),
    "transcript.json": ("transcript_file", "application/json"),
    "audio.json": ("metadata", "application/json"),
}


class Files(Protocol):
    def list(self, folder: str) -> list[str]: ...
    def read(self, path: str) -> Iterator[bytes]: ...


class LocalFiles:
    def list(self, folder: str) -> list[str]:
        try:
            return sorted(n for n in os.listdir(folder) if os.path.isfile(os.path.join(folder, n)))
        except FileNotFoundError:
            return []

    def read(self, path: str) -> Iterator[bytes]:
        with open(path, "rb") as f:
            while chunk := f.read(1 << 20):
                yield chunk


def default_db_path() -> Path:
    return Path.home() / "Library" / "Application Support" / "PersonalCoach" / "personalcoach.sqlite"


def snapshot(db_path: Path) -> sqlite3.Connection:
    """A consistent in-memory copy of the old database, read without changing it."""
    src = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    mem = sqlite3.connect(":memory:")
    try:
        src.backup(mem)
    finally:
        src.close()
    mem.row_factory = sqlite3.Row
    return mem


def import_legacy(store: Store, db_path: Path | None = None, files: Files | None = None,
                  with_media: bool = True) -> dict:
    store._need_unlocked()
    db_path = Path(db_path or default_db_path())
    files = files or LocalFiles()
    if not db_path.exists():
        raise StoreError(f"no database at {db_path}")
    old = snapshot(db_path)
    version = old.execute("PRAGMA user_version").fetchone()[0]
    if version > 2:
        raise StoreError(f"old database is version {version}; expected 1 or 2")

    report: dict = {"source": str(db_path), "tables": {}, "media": {"files": 0, "bytes": 0, "skipped": 0}}
    names = {r[0] for r in old.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    for table in TABLES:
        if table not in names:
            continue
        cols = set(store.columns(table))
        rows = [{k: r[k] for k in r.keys() if k in cols} for r in old.execute(f"SELECT * FROM {table}")]
        added = store.insert_missing(table, rows)
        report["tables"][table] = {"source": len(rows), "added": added}
    for r in old.execute("SELECT key, value FROM meta"):
        store.set_meta(f"legacy.{r['key']}", r["value"])

    if with_media:
        for ev in old.execute("SELECT id, folder_path FROM event WHERE folder_path IS NOT NULL"):
            for name in files.list(ev["folder_path"]):
                if name in SKIP_FILES:
                    continue
                media_id = str(uuid.uuid5(NAMESPACE, f"{ev['id']}/{name}"))
                if store.get("media", media_id) is not None:
                    report["media"]["skipped"] += 1
                    continue
                kind, mime = KINDS.get(name, ("legacy_file", None))
                row = store.save_media({"id": media_id, "event_id": ev["id"], "kind": kind, "mime": mime,
                                        "original_name": name, "created_at": time.time()},
                                       files.read(os.path.join(ev["folder_path"], name)))
                report["media"]["files"] += 1
                report["media"]["bytes"] += row["bytes"]

    # Every source row must now be in the store.
    missing = {}
    for table, n in report["tables"].items():
        pk = store.primary_key(table)
        for r in old.execute(f"SELECT {', '.join(pk)} FROM {table}"):
            if store.get(table, {c: r[c] for c in pk}) is None:
                missing[table] = missing.get(table, 0) + 1
    report["missing"] = missing
    store.set_meta(f"legacy_import:{db_path}", str(time.time()))
    old.close()
    return report
