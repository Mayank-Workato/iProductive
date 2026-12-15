"""iStore's data layer: the encrypted database, encrypted media files and the sealed spool.

States
------
new       no keyring yet; setup(passphrase) creates one and returns the recovery key
locked    keyring exists, data key not in memory. Writes are sealed into the spool with the
          public key; reads fail with StoreLocked
unlocked  data key in memory, database open. Unlocking applies the spool first
"""
from __future__ import annotations

import base64
import json
import logging
import os
import re
import shutil
import time
import uuid
from pathlib import Path
from typing import Any, Callable, Iterable

from pysqlite3 import dbapi2 as sqlite

from . import crypto, schema
from .crypto import Keyring, MediaReader, MediaWriter, Unlocked, WrongSecret

log = logging.getLogger("pc.istore")

NEW, LOCKED, UNLOCKED = "new", "locked", "unlocked"
MIN_PASSPHRASE = 8
_IDENT = re.compile(r"^[a-z_][a-z0-9_]*$")


class StoreError(Exception):
    code = "bad_request"


class StoreLocked(StoreError):
    code = "locked"


class NotSetUp(StoreError):
    code = "not_set_up"


def open_db(path: Path, key: bytes) -> sqlite.Connection:
    """Opens (or creates) the SQLCipher-format database with a raw 32-byte key."""
    db = sqlite.connect(str(path), isolation_level=None, check_same_thread=False)
    db.execute("PRAGMA cipher='sqlcipher'")
    db.execute("PRAGMA legacy=4")
    db.execute(f"PRAGMA key=\"x'{key.hex()}'\"")
    try:
        db.execute("SELECT count(*) FROM sqlite_master").fetchone()
    except sqlite.DatabaseError:
        db.close()
        raise WrongSecret("database key does not match") from None
    db.execute("PRAGMA foreign_keys=ON")
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA busy_timeout=5000")
    db.row_factory = sqlite.Row
    return db


def _to_sql(v: Any) -> Any:
    if isinstance(v, bool):
        return int(v)
    if isinstance(v, dict) and set(v) == {"$b64"}:
        return base64.b64decode(v["$b64"])
    if isinstance(v, (dict, list)):
        return json.dumps(v, ensure_ascii=False, sort_keys=True)
    return v


def _from_sql(v: Any) -> Any:
    if isinstance(v, (bytes, memoryview)):
        return {"$b64": base64.b64encode(bytes(v)).decode()}
    return v


def row_dict(r: sqlite.Row | None) -> dict | None:
    return None if r is None else {k: _from_sql(r[k]) for k in r.keys()}


def fts_query(text: str) -> str | None:
    """Each word quoted, so operators and punctuation typed by the user cannot break the query.
    All words must match. Same rule as the Swift store."""
    words = ['"' + w.replace('"', "") + '"' for w in text.split()]
    words = [w for w in words if w != '""']
    return " ".join(words) if words else None


class Store:
    def __init__(self, root: Path, argon2: dict | None = None):
        self.root = Path(root)
        self.argon2 = argon2
        self.keyring_path = self.root / "keyring.json"
        self.db_path = self.root / "store.db"
        self.media_dir = self.root / "media"
        self.spool_dir = self.root / "spool"
        self.keyring = Keyring(self.keyring_path)
        self.keys: Unlocked | None = None
        self.db: sqlite.Connection | None = None
        self._columns: dict[str, dict[str, dict]] = {}
        self._spool_seq = 0
        self.listeners: list[Callable[[str, str, list], None]] = []
        for d in (self.root, self.media_dir, self.spool_dir):
            d.mkdir(parents=True, exist_ok=True)
            os.chmod(d, 0o700)

    # ------------------------------------------------------------ state and keys

    @property
    def state(self) -> str:
        if not self.keyring.exists:
            return NEW
        return UNLOCKED if self.db is not None else LOCKED

    def setup(self, passphrase: str) -> str:
        if self.keyring.exists:
            raise StoreError("the store is already set up")
        _check_passphrase(passphrase)
        if self.db_path.exists():
            raise StoreError("a database exists without a keyring; refusing to overwrite it")
        keys, recovery = self.keyring.create(passphrase, self.argon2)
        self._open(keys)
        self.set_meta("store_id", str(uuid.uuid4()))
        self.set_meta("created_at", str(time.time()))
        return recovery

    def unlock(self, passphrase: str | None = None, recovery_key: str | None = None) -> dict:
        if not self.keyring.exists:
            raise NotSetUp("set a passphrase first")
        if self.db is not None:
            return {"applied": 0}
        if passphrase is not None:
            keys = self.keyring.unlock_passphrase(passphrase)
        elif recovery_key is not None:
            keys = self.keyring.unlock_recovery(recovery_key)
        else:
            raise StoreError("passphrase or recovery_key is required")
        self._open(keys)
        return self.apply_spool()

    def lock(self) -> None:
        if self.db is not None:
            self.db.close()
        self.db = None
        self.keys = None
        self._columns.clear()

    def change_passphrase(self, new_passphrase: str) -> None:
        self._need_unlocked()
        _check_passphrase(new_passphrase)
        self.keyring.set_passphrase(self.keys, new_passphrase, self.argon2)

    def reset_passphrase(self, recovery_key: str, new_passphrase: str) -> None:
        """Forgotten passphrase: the recovery key unlocks and a new passphrase is set."""
        _check_passphrase(new_passphrase)
        keys = self.keyring.unlock_recovery(recovery_key)
        self.keyring.set_passphrase(keys, new_passphrase, self.argon2)
        if self.db is None:
            self._open(keys)
            self.apply_spool()

    def new_recovery_key(self) -> str:
        self._need_unlocked()
        return self.keyring.new_recovery_key(self.keys)

    def _open(self, keys: Unlocked) -> None:
        db = open_db(self.db_path, keys.db_key)
        os.chmod(self.db_path, 0o600)
        schema.migrate(db)
        self.db, self.keys = db, keys

    def _need_unlocked(self) -> None:
        if not self.keyring.exists:
            raise NotSetUp("set a passphrase first")
        if self.db is None:
            raise StoreLocked("the store is locked")

    # ------------------------------------------------------------ meta

    def meta(self, key: str) -> str | None:
        self._need_unlocked()
        r = self.db.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        return r[0] if r else None

    def set_meta(self, key: str, value: str) -> None:
        self._need_unlocked()
        self.db.execute("INSERT INTO meta(key, value) VALUES (?, ?) "
                        "ON CONFLICT(key) DO UPDATE SET value = excluded.value", (key, value))

    # ------------------------------------------------------------ schema helpers

    def columns(self, table: str) -> dict[str, dict]:
        if table not in schema.WRITABLE:
            raise StoreError(f"unknown table {table!r}")
        if table not in self._columns:
            info = self.db.execute(f"PRAGMA table_info({table})").fetchall()
            self._columns[table] = {r["name"]: {"pk": r["pk"], "notnull": r["notnull"]} for r in info}
        return self._columns[table]

    def primary_key(self, table: str) -> list[str]:
        cols = self.columns(table)
        return [c for c, _ in sorted(((c, i["pk"]) for c, i in cols.items() if i["pk"]), key=lambda x: x[1])]

    def _check_cols(self, table: str, names: Iterable[str]) -> None:
        cols = self.columns(table)
        for n in names:
            if n not in cols:
                raise StoreError(f"{table} has no column {n!r}")

    def _notify(self, table: str, op: str, ids: list) -> None:
        for fn in self.listeners:
            try:
                fn(table, op, ids)
            except Exception:  # noqa: BLE001
                log.exception("listener failed")

    # ------------------------------------------------------------ writes

    def put(self, table: str, rows: list[dict], conflict: list[str] | None = None) -> dict:
        """Inserts rows, or updates the given columns of rows that exist (other columns keep
        their stored values). `conflict` names the unique columns that identify an existing row;
        the primary key by default. Returns the stored ids. Spools the write when locked."""
        if not rows:
            return {"saved": 0, "ids": []}
        if self.state == NEW:
            raise NotSetUp("set a passphrase first")
        if self.state == LOCKED:
            if table not in schema.WRITABLE:
                raise StoreError(f"unknown table {table!r}")
            self._spool({"op": "put", "table": table, "rows": rows, "conflict": conflict})
            return {"saved": len(rows), "spooled": True, "ids": [r.get("id") for r in rows]}
        return self._put(table, rows, conflict)

    def _put(self, table: str, rows: list[dict], conflict: list[str] | None, notify: bool = True) -> dict:
        pk = self.primary_key(table)
        target = conflict or pk
        self._check_cols(table, target)
        ids = []
        self.db.execute("BEGIN")
        try:
            for row in rows:
                if not isinstance(row, dict) or not row:
                    raise StoreError("each row must be a non-empty object")
                if pk == ["id"] and "id" not in row and target == pk:
                    row = {"id": str(uuid.uuid4()), **row}
                self._check_cols(table, row)
                missing = [c for c in target if c not in row]
                if missing:
                    raise StoreError(f"{table}: rows need {', '.join(missing)}")
                where = " AND ".join(f"{c} = ?" for c in target)
                key = [_to_sql(row[c]) for c in target]
                # Update the given columns of an existing row (others keep their values), or insert.
                # An upsert would not do: SQLite checks NOT NULL on the insert before the conflict.
                updates = [c for c in row if c not in target and c != "id"]
                found = False
                if updates:
                    cur = self.db.execute(
                        f"UPDATE {table} SET {', '.join(f'{c} = ?' for c in updates)} WHERE {where}",
                        [_to_sql(row[c]) for c in updates] + key)
                    found = cur.rowcount > 0
                else:
                    found = self.db.execute(f"SELECT 1 FROM {table} WHERE {where}", key).fetchone() is not None
                if not found:
                    if pk == ["id"] and "id" not in row:
                        row = {"id": str(uuid.uuid4()), **row}
                    cols = list(row)
                    self.db.execute(f"INSERT INTO {table} ({', '.join(cols)}) VALUES ({', '.join('?' * len(cols))})",
                                    [_to_sql(row[c]) for c in cols])
                if pk == ["id"]:
                    if target == pk:
                        ids.append(row["id"])
                    else:
                        r = self.db.execute(f"SELECT id FROM {table} WHERE {where}", key).fetchone()
                        ids.append(r[0] if r else row.get("id"))
                else:
                    ids.append({c: row.get(c) for c in pk})
            self.db.execute("COMMIT")
        except sqlite.IntegrityError as e:
            self.db.execute("ROLLBACK")
            raise StoreError(f"{table}: {e}") from None
        except Exception:
            self.db.execute("ROLLBACK")
            raise
        if notify:
            self._notify(table, "put", ids)
        return {"saved": len(rows), "ids": ids}

    def insert_missing(self, table: str, rows: list[dict]) -> int:
        """Inserts rows whose primary key is not stored yet; never changes stored rows."""
        self._need_unlocked()
        n = 0
        self.db.execute("BEGIN")
        try:
            for row in rows:
                self._check_cols(table, row)
                cols = list(row)
                cur = self.db.execute(
                    f"INSERT OR IGNORE INTO {table} ({', '.join(cols)}) VALUES ({', '.join('?' * len(cols))})",
                    [_to_sql(row[c]) for c in cols])
                n += cur.rowcount
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise
        return n

    def delete(self, table: str, ids: list) -> dict:
        if self.state == NEW:
            raise NotSetUp("set a passphrase first")
        if self.state == LOCKED:
            self._spool({"op": "delete", "table": table, "ids": ids})
            return {"deleted": len(ids), "spooled": True}
        return self._delete(table, ids)

    def _delete(self, table: str, ids: list, notify: bool = True) -> dict:
        pk = self.primary_key(table)
        n = 0
        media_paths = []
        self.db.execute("BEGIN")
        try:
            for i in ids:
                key = i if isinstance(i, dict) else {pk[0]: i}
                where = " AND ".join(f"{c} = ?" for c in pk)
                params = [key[c] for c in pk]
                if table == "media":
                    r = self.db.execute(f"SELECT path FROM media WHERE {where}", params).fetchone()
                    if r:
                        media_paths.append(r[0])
                n += self.db.execute(f"DELETE FROM {table} WHERE {where}", params).rowcount
            self.db.execute("COMMIT")
        except Exception:
            self.db.execute("ROLLBACK")
            raise
        for p in media_paths:
            # Repeated screenshots point at their first copy's file; keep it while any row uses it.
            if self.db.execute("SELECT 1 FROM media WHERE path = ? LIMIT 1", (p,)).fetchone() is None:
                (self.media_dir / p).unlink(missing_ok=True)
        if notify:
            self._notify(table, "delete", list(ids))
        return {"deleted": n}

    # ------------------------------------------------------------ reads

    def get(self, table: str, id_: Any) -> dict | None:
        self._need_unlocked()
        pk = self.primary_key(table)
        key = id_ if isinstance(id_, dict) else {pk[0]: id_}
        where = " AND ".join(f"{c} = ?" for c in pk)
        return row_dict(self.db.execute(f"SELECT * FROM {table} WHERE {where}", [key[c] for c in pk]).fetchone())

    def query(self, table: str, where: dict | None = None, order_by: str | None = None,
              limit: int = 100, offset: int = 0) -> list[dict]:
        """Rows matching every equality in `where` (a list value means IN, None means IS NULL).
        order_by: a column, optionally with ' desc'."""
        self._need_unlocked()
        where = where or {}
        self._check_cols(table, where)
        clauses, params = [], []
        for c, v in where.items():
            if v is None:
                clauses.append(f"{c} IS NULL")
            elif isinstance(v, list):
                clauses.append(f"{c} IN ({', '.join('?' * len(v))})")
                params += [_to_sql(x) for x in v]
            else:
                clauses.append(f"{c} = ?")
                params.append(_to_sql(v))
        sql = f"SELECT * FROM {table}"
        if clauses:
            sql += " WHERE " + " AND ".join(clauses)
        if order_by:
            parts = order_by.split()
            col, direction = parts[0], (parts[1].upper() if len(parts) > 1 else "ASC")
            self._check_cols(table, [col])
            if direction not in ("ASC", "DESC"):
                raise StoreError("order_by direction is asc or desc")
            sql += f" ORDER BY {col} {direction}"
        sql += " LIMIT ? OFFSET ?"
        params += [max(0, min(int(limit), 10000)), max(0, int(offset))]
        return [row_dict(r) for r in self.db.execute(sql, params)]

    def count(self, table: str, where: dict | None = None) -> int:
        self._need_unlocked()
        where = where or {}
        self._check_cols(table, where)
        sql = f"SELECT count(*) FROM {table}"
        if where:
            sql += " WHERE " + " AND ".join(f"{c} = ?" for c in where)
        return self.db.execute(sql, [_to_sql(v) for v in where.values()]).fetchone()[0]

    def search(self, text: str, limit: int = 50, kinds: list[str] | None = None) -> list[dict]:
        """Full-text search over transcript lines, messages, screen text and notes, newest first."""
        self._need_unlocked()
        match = fts_query(text)
        if match is None:
            return []
        kinds = kinds or ["segment", "message", "screen_text", "note"]
        queries = {
            "segment": """SELECT 'segment' AS kind, s.id, s.event_id, e.started_at + s.start_time AS ts,
                              snippet(segment_fts, 0, '[', ']', '…', 12) AS snippet
                          FROM segment_fts JOIN transcript_segment s ON s.rowid = segment_fts.rowid
                          JOIN event e ON e.id = s.event_id
                          WHERE segment_fts MATCH ? ORDER BY ts DESC LIMIT ?""",
            "message": """SELECT 'message' AS kind, m.id, m.event_id, m.sent_at AS ts,
                              snippet(message_fts, 1, '[', ']', '…', 12) AS snippet
                          FROM message_fts JOIN message m ON m.rowid = message_fts.rowid
                          WHERE message_fts MATCH ? ORDER BY m.sent_at DESC LIMIT ?""",
            "screen_text": """SELECT 'screen_text' AS kind, t.id, t.event_id,
                              COALESCE(md.wall_ms / 1000.0, t.created_at) AS ts,
                              snippet(screen_text_fts, 0, '[', ']', '…', 12) AS snippet
                          FROM screen_text_fts JOIN screen_text t ON t.rowid = screen_text_fts.rowid
                          LEFT JOIN media md ON md.id = t.media_id
                          WHERE screen_text_fts MATCH ? ORDER BY ts DESC LIMIT ?""",
            "note": """SELECT 'note' AS kind, n.id, n.event_id, n.created_at AS ts,
                              snippet(note_fts, 0, '[', ']', '…', 12) AS snippet
                          FROM note_fts JOIN note n ON n.rowid = note_fts.rowid
                          WHERE note_fts MATCH ? ORDER BY n.created_at DESC LIMIT ?""",
        }
        hits = []
        for k in kinds:
            if k not in queries:
                raise StoreError(f"unknown search kind {k!r}")
            hits += [row_dict(r) for r in self.db.execute(queries[k], (match, limit))]
        hits.sort(key=lambda h: h["ts"] or 0, reverse=True)
        return hits[:limit]

    # ------------------------------------------------------------ meetings

    def set_attendees(self, event_id: str, attendees: list[dict], source: str = "calendar") -> list[dict]:
        """Replaces the attendees an event has from `source`. People are matched by email
        (case-insensitive), or by name when there is no email, so one person is one row across
        meetings. Each attendee: name, email, role, response, is_organizer, is_current_user."""
        self._need_unlocked()
        db = self.db
        db.execute("BEGIN")
        try:
            db.execute("DELETE FROM event_attendee WHERE event_id = ? AND source = ?", (event_id, source))
            has_me = db.execute("SELECT 1 FROM person WHERE is_me = 1 LIMIT 1").fetchone() is not None
            seen = set()
            for a in attendees:
                email = (a.get("email") or "").strip().lower() or None
                name = (a.get("name") or "").strip()
                person = None
                if email:
                    person = row_dict(db.execute("SELECT * FROM person WHERE email = ?", (email,)).fetchone())
                    if person and (not person["name"] or person["name"] == email) and name:
                        person["name"] = name
                elif name:
                    person = row_dict(db.execute("SELECT * FROM person WHERE name = ? AND email IS NULL LIMIT 1",
                                                 (name,)).fetchone())
                if person is None:
                    person = {"id": str(uuid.uuid4()), "name": name or email or "Unknown", "email": email,
                              "slack_id": None, "is_me": 0, "created_at": time.time()}
                if a.get("is_current_user") and not has_me:
                    person["is_me"] = 1
                    has_me = True
                db.execute("""INSERT INTO person (id, name, email, slack_id, is_me, created_at)
                              VALUES (:id, :name, :email, :slack_id, :is_me, :created_at)
                              ON CONFLICT(id) DO UPDATE SET name = excluded.name, email = excluded.email,
                                  is_me = excluded.is_me""", person)
                if person["id"] in seen:
                    continue
                seen.add(person["id"])
                db.execute("""INSERT INTO event_attendee (event_id, person_id, role, response, is_organizer, source)
                              VALUES (?, ?, ?, ?, ?, ?)
                              ON CONFLICT(event_id, person_id) DO UPDATE SET role = excluded.role,
                                  response = excluded.response, is_organizer = excluded.is_organizer,
                                  source = excluded.source""",
                           (event_id, person["id"], a.get("role", "required"), a.get("response", "unknown"),
                            int(bool(a.get("is_organizer"))), source))
            db.execute("COMMIT")
        except Exception:
            db.execute("ROLLBACK")
            raise
        self._notify("event_attendee", "put", [event_id])
        return self.attendees(event_id)

    def attendees(self, event_id: str) -> list[dict]:
        self._need_unlocked()
        rows = self.db.execute("""
            SELECT p.*, a.role, a.response, a.is_organizer, a.source
            FROM event_attendee a JOIN person p ON p.id = a.person_id
            WHERE a.event_id = ? ORDER BY a.is_organizer DESC, p.name COLLATE NOCASE""", (event_id,))
        return [row_dict(r) for r in rows]

    # ------------------------------------------------------------ media

    def media_path(self, media_id: str) -> Path:
        t = time.gmtime()
        return Path(f"{t.tm_year:04d}/{t.tm_mon:02d}/{media_id}.pcm")

    def open_media_writer(self, rel: Path) -> MediaWriter:
        if self.state == NEW:
            raise NotSetUp("set a passphrase first")
        dest = self.media_dir / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        if self.keys is not None:
            return MediaWriter(dest, media_key=self.keys.media_key)
        return MediaWriter(dest, spool_public=self.keyring.spool_public)

    def save_media(self, row: dict, chunks: Iterable[bytes]) -> dict:
        """Stores a whole file: encrypts it, then saves its media row (spooled when locked)."""
        media_id = row.get("id") or str(uuid.uuid4())
        rel = self.media_path(media_id)
        w = self.open_media_writer(rel)
        try:
            for c in chunks:
                w.write(c)
            sha = w.close()
        except BaseException:
            w.abort()
            raise
        full = {"kind": "file", "created_at": time.time(), **row, "id": media_id, "path": str(rel),
                "bytes": w.size, "sha256": sha}
        self.put("media", [full])
        return full

    def read_media(self, media_id: str, offset: int = 0, length: int | None = None) -> bytes:
        self._need_unlocked()
        row = self.get("media", media_id)
        if row is None:
            raise StoreError(f"no media {media_id}")
        with MediaReader(self.media_dir / row["path"], self.keys) as r:
            return r.read(offset, length)

    def verify_media(self, media_id: str) -> bool:
        self._need_unlocked()
        row = self.get("media", media_id)
        with MediaReader(self.media_dir / row["path"], self.keys) as r:
            return r.verify() == row["sha256"]

    # ------------------------------------------------------------ spool

    def _spool(self, record: dict) -> None:
        self._spool_seq += 1
        record = {**record, "wall_ms": int(time.time() * 1000)}
        name = f"{record['wall_ms']:015d}-{os.getpid()}-{self._spool_seq:08d}.sealed"
        data = crypto.seal(self.keyring.spool_public, json.dumps(record, ensure_ascii=False).encode(), b"spool")
        tmp = self.spool_dir / (name + ".part")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.spool_dir / name)

    def spool_pending(self) -> int:
        return sum(1 for _ in self.spool_dir.glob("*.sealed"))

    def apply_spool(self) -> dict:
        """Moves writes made while locked into the database, oldest first."""
        self._need_unlocked()
        applied, failed = 0, 0
        for f in sorted(self.spool_dir.glob("*.sealed")):
            try:
                rec = json.loads(crypto.unseal(self.keys.spool_private, f.read_bytes(), b"spool"))
                if rec["op"] == "put":
                    self._put(rec["table"], rec["rows"], rec.get("conflict"))
                elif rec["op"] == "delete":
                    self._delete(rec["table"], rec["ids"])
                f.unlink()
                applied += 1
            except Exception as e:  # noqa: BLE001
                failed += 1
                bad = self.spool_dir / "failed"
                bad.mkdir(exist_ok=True)
                shutil.move(str(f), bad / f.name)
                log.error("spool record %s failed: %s", f.name, type(e).__name__)
        return {"applied": applied, "failed": failed}

    def close(self) -> None:
        self.lock()


def _check_passphrase(p: str) -> None:
    if not isinstance(p, str) or len(p) < MIN_PASSPHRASE:
        raise StoreError(f"the passphrase needs at least {MIN_PASSPHRASE} characters")
