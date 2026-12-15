"""Encrypted backups to a local folder, and restore into an empty one.

Layout of a backup folder:
    snapshots/<UTC time>/keyring.json    wrapped keys: opens only with the passphrase or recovery key
    snapshots/<UTC time>/store.db        the database, encrypted with the same key
    snapshots/<UTC time>/manifest.enc    what the snapshot holds, encrypted
    snapshots/<UTC time>/complete        written last; a snapshot without it is ignored
    media/<yyyy>/<mm>/<id>.pcm           media files, already encrypted, shared by all snapshots
Media files never change once written, so each is copied once.
"""
from __future__ import annotations

import json
import os
import shutil
import time
from pathlib import Path

from . import crypto
from .crypto import Keyring, MediaReader
from .store import Store, StoreError, open_db

KEEP_SNAPSHOTS = 30


def _copy_private(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(dst.name + ".part")
    shutil.copyfile(src, tmp)
    os.chmod(tmp, 0o600)
    with open(tmp, "rb") as f:
        os.fsync(f.fileno())
    os.replace(tmp, dst)


def backup(store: Store, dest: Path, keep: int = KEEP_SNAPSHOTS) -> dict:
    """Writes a snapshot. The store must be unlocked. Safe to run while the store is in use."""
    store._need_unlocked()
    dest = Path(dest)
    started = time.time()
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(started))
    snaps = dest / "snapshots"
    snap = snaps / stamp
    n = 1
    while snap.exists():
        n += 1
        snap = snaps / f"{stamp}-{n}"
    snap.mkdir(parents=True)
    for d in (dest, snaps, snap):
        os.chmod(d, 0o700)

    _copy_private(store.keyring_path, snap / "keyring.json")

    # A consistent copy of the live database, encrypted with the same key.
    src = open_db(store.db_path, store.keys.db_key)
    dst = open_db(snap / "store.db", store.keys.db_key)
    try:
        src.backup(dst)
    finally:
        src.close()
        dst.execute("PRAGMA journal_mode=DELETE")
        dst.close()
    os.chmod(snap / "store.db", 0o600)

    media = [dict(r) for r in store.db.execute("SELECT id, path, bytes, sha256 FROM media")]
    copied = 0
    for m in media:
        s, d = store.media_dir / m["path"], dest / "media" / m["path"]
        if not s.exists():
            continue
        if not d.exists() or d.stat().st_size != s.stat().st_size:
            _copy_private(s, d)
            copied += 1

    counts = {t: store.count(t) for t in ("event", "transcript_segment", "message", "person", "media")}
    manifest = {"snapshot": snap.name, "created_at": started, "schema": store.db.execute(
        "PRAGMA user_version").fetchone()[0], "counts": counts, "media": media}
    (snap / "manifest.enc").write_bytes(
        crypto.encrypt_blob(store.keys.meta_key, json.dumps(manifest).encode(), b"manifest"))
    (snap / "complete").write_text("")
    pruned = prune(dest, keep)
    store.set_meta("last_backup_at", str(started))
    store.set_meta("last_backup_dir", str(dest))
    return {"snapshot": str(snap), "media_copied": copied, "media_total": len(media), "counts": counts,
            "pruned": pruned, "seconds": round(time.time() - started, 3)}


def snapshots(dest: Path) -> list[Path]:
    d = Path(dest) / "snapshots"
    if not d.exists():
        return []
    return sorted(p for p in d.iterdir() if (p / "complete").exists())


def prune(dest: Path, keep: int) -> int:
    """Keeps the newest `keep` snapshots. Media files stay: nothing in the store expires."""
    snaps = snapshots(dest)
    old = snaps[:-keep] if keep > 0 else []
    for p in old:
        shutil.rmtree(p)
    return len(old)


def restore(backup_dir: Path, target_store: Path, passphrase: str | None = None,
            recovery_key: str | None = None, snapshot: str | None = None) -> dict:
    """Restores a snapshot (the newest by default) into an empty store folder and checks every
    file: the database's integrity and each media file's decryption and checksum."""
    backup_dir, target_store = Path(backup_dir), Path(target_store)
    if target_store.exists() and any(target_store.iterdir()):
        raise StoreError(f"{target_store} is not empty")
    snaps = snapshots(backup_dir)
    if not snaps:
        raise StoreError("no complete snapshot in that folder")
    snap = next((s for s in snaps if s.name == snapshot), None) if snapshot else snaps[-1]
    if snap is None:
        raise StoreError(f"no snapshot {snapshot}")

    keyring = Keyring(snap / "keyring.json")
    keys = keyring.unlock_passphrase(passphrase) if passphrase is not None else keyring.unlock_recovery(recovery_key)
    manifest = json.loads(crypto.decrypt_blob(keys.meta_key, (snap / "manifest.enc").read_bytes(), b"manifest"))

    target_store.mkdir(parents=True, exist_ok=True)
    os.chmod(target_store, 0o700)
    _copy_private(snap / "keyring.json", target_store / "keyring.json")
    _copy_private(snap / "store.db", target_store / "store.db")
    db = open_db(target_store / "store.db", keys.db_key)
    try:
        ok = db.execute("PRAGMA integrity_check").fetchone()[0]
        if ok != "ok":
            raise StoreError(f"database integrity check failed: {ok}")
    finally:
        db.close()

    bad = []
    for m in manifest["media"]:
        src = backup_dir / "media" / m["path"]
        dst = target_store / "media" / m["path"]
        if not src.exists():
            bad.append(m["id"])
            continue
        _copy_private(src, dst)
        try:
            with MediaReader(dst, keys) as r:
                if r.verify() != m["sha256"]:
                    bad.append(m["id"])
        except crypto.CorruptFile:
            bad.append(m["id"])
    for d in (target_store / "media", target_store / "spool"):
        d.mkdir(exist_ok=True)
        os.chmod(d, 0o700)
    return {"snapshot": snap.name, "counts": manifest["counts"], "media": len(manifest["media"]),
            "media_failed": bad}
