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
from array import array
from pathlib import Path
from typing import Any, Callable, Iterable

from pysqlite3 import dbapi2 as sqlite

from . import crypto, privacy, schema
from .vectors import VectorIndex, dot, floats, normalised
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
        self._vectors: dict[str, VectorIndex] = {}
        self._rules: list | None = None   # redaction rules, loaded on first use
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
        self._vectors.clear()
        self._rules = None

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
        if table == "redaction":
            for r in rows:
                if isinstance(r, dict) and "pattern" in r:
                    try:
                        privacy.check(r["pattern"], bool(r.get("is_regex")))
                    except ValueError as e:
                        raise StoreError(f"redaction: {e}") from None
        if table in privacy.REDACT_COLUMNS:
            rows = privacy.redact_rows(self.redaction_rules(), table, rows)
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
        if table == "embedding":
            self._index_rows(rows)
        if table == "redaction":
            self._rules = None
        if notify:
            self._notify(table, "put", ids)
        return {"saved": len(rows), "ids": ids}

    def insert_missing(self, table: str, rows: list[dict]) -> int:
        """Inserts rows whose primary key is not stored yet; never changes stored rows."""
        self._need_unlocked()
        n = 0
        rows = privacy.redact_rows(self.redaction_rules(), table, rows)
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
        if table == "embedding":
            self._vectors.clear()  # rebuilt on the next search
        if table == "redaction":
            self._rules = None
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

    _OPS = {">": ">", ">=": ">=", "<": "<", "<=": "<=", "!=": "!=", "like": "LIKE", "not_null": "IS NOT NULL"}

    def _where(self, table: str, where: dict) -> tuple[list[str], list]:
        """Clauses for `where`: a value means equality, a list IN, None IS NULL, and an object of operators
        ({">": 5, "<=": 9}, {"!=": "done"}, {"like": "%x%"}, {"not_null": true}) a comparison."""
        self._check_cols(table, where)
        clauses, params = [], []
        for c, v in where.items():
            if v is None:
                clauses.append(f"{c} IS NULL")
            elif isinstance(v, list):
                clauses.append(f"{c} IN ({', '.join('?' * len(v))})" if v else "0")
                params += [_to_sql(x) for x in v]
            elif isinstance(v, dict) and v and set(v) <= set(self._OPS) and "$b64" not in v:
                for op, x in v.items():
                    if op == "not_null":
                        clauses.append(f"{c} IS NOT NULL")
                    else:
                        clauses.append(f"{c} {self._OPS[op]} ?")
                        params.append(_to_sql(x))
            else:
                clauses.append(f"{c} = ?")
                params.append(_to_sql(v))
        return clauses, params

    def query(self, table: str, where: dict | None = None, order_by: str | None = None,
              limit: int = 100, offset: int = 0) -> list[dict]:
        """Rows matching every condition in `where` (see _where). order_by: a column, optionally with ' desc'."""
        self._need_unlocked()
        clauses, params = self._where(table, where or {})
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
        clauses, params = self._where(table, where or {})
        sql = f"SELECT count(*) FROM {table}"
        if clauses:
            sql += " WHERE " + " AND ".join(clauses)
        return self.db.execute(sql, params).fetchone()[0]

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

    # ------------------------------------------------------------ vectors

    def _index_rows(self, rows: list[dict]) -> None:
        for r in rows:
            idx = self._vectors.get(r.get("model"))
            v = r.get("vector")
            if idx is not None and isinstance(v, dict) and "$b64" in v:
                idx.add(r["owner_kind"], r["owner_id"], floats(base64.b64decode(v["$b64"])))

    def _vector_index(self, model: str) -> VectorIndex:
        idx = self._vectors.get(model)
        if idx is None or idx.dead > max(1000, len(idx)):
            idx = VectorIndex(model)
            for kind, oid, blob in self.db.execute(
                    "SELECT owner_kind, owner_id, vector FROM embedding WHERE model = ?", (model,)):
                idx.add(kind, oid, floats(blob))
            self._vectors[model] = idx
        return idx

    def vector_search(self, model: str, vector: list | dict, limit: int = 20,
                      kinds: list[str] | None = None) -> list[dict]:
        """The stored vectors most like `vector` (a list of floats or {"$b64": float32 bytes}), best first:
        [{owner_kind, owner_id, score}] with score the cosine similarity of the whole vectors."""
        self._need_unlocked()
        q = floats(base64.b64decode(vector["$b64"])) if isinstance(vector, dict) else array("f", vector)
        if not len(q):
            raise StoreError("vector is empty")
        limit = max(1, min(int(limit), 500))
        idx = self._vector_index(model)
        cands = idx.candidates(q, max(limit * 4, 50), set(kinds) if kinds else None)
        if not cands:
            return []
        qn = normalised(q)
        values = ", ".join("(?, ?)" for _ in cands)
        params = [model] + [x for _, k, o in cands for x in (k, o)]
        hits = []
        for kind, oid, blob in self.db.execute(
                f"SELECT owner_kind, owner_id, vector FROM embedding WHERE model = ? "
                f"AND (owner_kind, owner_id) IN (VALUES {values})", params):
            full = floats(blob)
            if len(full) == len(qn):
                hits.append({"owner_kind": kind, "owner_id": oid, "score": round(dot(qn, normalised(full)), 4)})
        hits.sort(key=lambda h: h["score"], reverse=True)
        return hits[:limit]

    # Rows that have no embedding from `model` yet, newest first, with the text to embed.
    _UNEMBEDDED = {
        "message": """SELECT m.id, m.subject, m.body AS text, m.sender_name, m.sent_at AS ts, m.source
                      FROM message m WHERE m.body IS NOT NULL AND m.body != '' AND NOT EXISTS
                      (SELECT 1 FROM embedding x WHERE x.owner_kind = 'message' AND x.owner_id = m.id AND x.model = ?)
                      ORDER BY m.sent_at DESC LIMIT ?""",
        "note": """SELECT n.id, n.text, n.created_at AS ts FROM note n WHERE NOT EXISTS
                   (SELECT 1 FROM embedding x WHERE x.owner_kind = 'note' AND x.owner_id = n.id AND x.model = ?)
                   ORDER BY n.created_at DESC LIMIT ?""",
        "summary": """SELECT s.id, s.kind, s.text, s.event_id, s.created_at AS ts FROM summary s WHERE NOT EXISTS
                      (SELECT 1 FROM embedding x WHERE x.owner_kind = 'summary' AND x.owner_id = s.id AND x.model = ?)
                      ORDER BY s.created_at DESC LIMIT ?""",
        "action_item": """SELECT a.id, a.text, a.owner_name, a.created_at AS ts FROM action_item a WHERE NOT EXISTS
                          (SELECT 1 FROM embedding x WHERE x.owner_kind = 'action_item' AND x.owner_id = a.id
                           AND x.model = ?) ORDER BY a.created_at DESC LIMIT ?""",
        # Meetings whose transcript is final (after-call pass done, or ended over 6 hours ago) and has no
        # chunk embedded. Chunks are keyed by their first segment.
        "event": """SELECT e.id, e.title, e.started_at AS ts FROM event e
                    WHERE e.kind = 'meeting' AND e.ended_at IS NOT NULL
                    AND (e.processing_state = 'transcribed' OR e.ended_at < ?)
                    AND EXISTS (SELECT 1 FROM transcript_segment s WHERE s.event_id = e.id)
                    AND NOT EXISTS (SELECT 1 FROM transcript_segment s JOIN embedding x
                        ON x.owner_kind = 'segment' AND x.owner_id = s.id AND x.model = ? WHERE s.event_id = e.id)
                    ORDER BY e.started_at DESC LIMIT ?""",
    }

    def unembedded(self, kind: str, model: str, limit: int = 50) -> list[dict]:
        self._need_unlocked()
        if kind not in self._UNEMBEDDED:
            raise StoreError(f"unknown kind {kind!r}")
        limit = max(1, min(int(limit), 500))
        params = (time.time() - 6 * 3600, model, limit) if kind == "event" else (model, limit)
        return [row_dict(r) for r in self.db.execute(self._UNEMBEDDED[kind], params)]

    # ------------------------------------------------------------ meetings

    def set_attendees(self, event_id: str, attendees: list[dict], source: str = "calendar") -> list[dict] | None:
        """Replaces the attendees an event has from `source`. People are matched by email
        (case-insensitive), or by name when there is no email, so one person is one row across
        meetings. Each attendee: name, email, role, response, is_organizer, is_current_user.
        When locked, the change is spooled (applied at unlock, after the event row spooled before it)
        and None is returned."""
        if self.state == NEW:
            raise NotSetUp("set a passphrase first")
        if self.state == LOCKED:
            self._spool({"op": "set_attendees", "event_id": event_id, "attendees": attendees, "source": source})
            return None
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

    def merge_people(self, keep: str, merge: list[str]) -> dict:
        """Makes several person rows one: every reference to a merged row moves to `keep` (attendees and
        voiceprints included), empty fields of `keep` are filled from the others, then they are deleted."""
        self._need_unlocked()
        merge = [m for m in dict.fromkeys(merge) if m and m != keep]
        db = self.db
        if not merge:
            return {"merged": 0}
        if db.execute("SELECT 1 FROM person WHERE id = ?", (keep,)).fetchone() is None:
            raise StoreError("no such person to keep")
        refs = []
        for (table,) in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall():
            for fk in db.execute(f"PRAGMA foreign_key_list({table})").fetchall():
                if fk[2] == "person" and table != "person":
                    refs.append((table, fk[3]))
        db.execute("BEGIN")
        try:
            kept = row_dict(db.execute("SELECT * FROM person WHERE id = ?", (keep,)).fetchone())
            for m in merge:
                other = row_dict(db.execute("SELECT * FROM person WHERE id = ?", (m,)).fetchone())
                if other is None:
                    continue
                for table, col in refs:
                    if table == "event_attendee":
                        # One row per (event, person): keep ours where both were attendees.
                        db.execute("""DELETE FROM event_attendee WHERE person_id = ? AND event_id IN
                                      (SELECT event_id FROM event_attendee WHERE person_id = ?)""", (m, keep))
                    db.execute(f"UPDATE {table} SET {col} = ? WHERE {col} = ?", (keep, m))
                db.execute("""DELETE FROM embedding WHERE owner_kind = 'voice' AND owner_id = ? AND model IN
                              (SELECT model FROM embedding WHERE owner_kind = 'voice' AND owner_id = ?)""", (m, keep))
                db.execute("UPDATE embedding SET owner_id = ? WHERE owner_kind = 'voice' AND owner_id = ?", (keep, m))
                for col in ("email", "slack_id"):
                    if not kept.get(col) and other.get(col):
                        kept[col] = other[col]
                        db.execute(f"UPDATE person SET {col} = NULL WHERE id = ?", (m,))
                if (not kept.get("name") or kept["name"] == kept.get("email")) and other.get("name"):
                    kept["name"] = other["name"]
                kept["is_me"] = int(bool(kept.get("is_me")) or bool(other.get("is_me")))
                db.execute("DELETE FROM person WHERE id = ?", (m,))
            db.execute("UPDATE person SET name = ?, email = ?, slack_id = ?, is_me = ? WHERE id = ?",
                       (kept["name"], kept.get("email"), kept.get("slack_id"), kept["is_me"], keep))
            db.execute("COMMIT")
        except Exception:
            db.execute("ROLLBACK")
            raise
        self._vectors.clear()
        self._notify("person", "put", [keep])
        self._notify("person", "delete", merge)
        return {"merged": len(merge), "person": self.get("person", keep)}

    def attendees(self, event_id: str) -> list[dict]:
        self._need_unlocked()
        rows = self.db.execute("""
            SELECT p.*, a.role, a.response, a.is_organizer, a.source
            FROM event_attendee a JOIN person p ON p.id = a.person_id
            WHERE a.event_id = ? ORDER BY a.is_organizer DESC, p.name COLLATE NOCASE""", (event_id,))
        return [row_dict(r) for r in rows]

    # ------------------------------------------------------------ privacy

    def redaction_rules(self) -> list:
        if self._rules is None:
            rules = []
            for r in self.db.execute("SELECT * FROM redaction ORDER BY created_at"):
                try:
                    rules.append(privacy.Rule(row_dict(r)))
                except re.error:
                    log.warning("a redaction rule is not a valid expression; skipped")
            self._rules = rules
        return self._rules

    def redact_existing(self) -> dict:
        """Applies the rules to text stored earlier. Rewrites it; cannot be undone."""
        self._need_unlocked()
        changed = privacy.redact_existing(self.db, self.redaction_rules())
        for table in changed:
            self._notify(table, "put", [])
        return {"changed": changed, "rules": len(self.redaction_rules())}

    def export(self, dest: str) -> dict:
        self._need_unlocked()
        tables = [r[0] for r in self.db.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '%_fts%' "
            "AND name NOT LIKE 'sqlite_%' ORDER BY name")]
        try:
            return privacy.export(self.db, tables, Path(dest), schema.LATEST)
        except ValueError as e:
            raise StoreError(str(e)) from None

    def people(self, query: str | None = None, limit: int = 200, ids: list[str] | None = None) -> list[dict]:
        """People with how often you meet and write: meetings (recorded), last_meeting_at, next_meeting_at
        (calendar), open_items they own, messages from them and last_message_at. Busiest first."""
        self._need_unlocked()
        where, params = [], []
        if query:
            where.append("(p.name LIKE ? OR p.email LIKE ?)")
            params += [f"%{query}%", f"%{query}%"]
        if ids:
            where.append(f"p.id IN ({','.join('?' * len(ids))})")
            params += list(ids)
        sql = f"""
            SELECT p.*,
              (SELECT count(*) FROM event_attendee a JOIN event e ON e.id = a.event_id
                 WHERE a.person_id = p.id AND e.kind = 'meeting') AS meetings,
              (SELECT max(e.started_at) FROM event_attendee a JOIN event e ON e.id = a.event_id
                 WHERE a.person_id = p.id AND e.kind = 'meeting') AS last_meeting_at,
              (SELECT min(e.started_at) FROM event_attendee a JOIN event e ON e.id = a.event_id
                 WHERE a.person_id = p.id AND e.kind = 'calendar' AND e.started_at > ?) AS next_meeting_at,
              (SELECT count(*) FROM action_item i WHERE i.owner_person_id = p.id AND i.status = 'open') AS open_items,
              (SELECT count(*) FROM message m WHERE m.sender_person_id = p.id) AS messages,
              (SELECT max(m.sent_at) FROM message m WHERE m.sender_person_id = p.id) AS last_message_at
            FROM person p {"WHERE " + " AND ".join(where) if where else ""}
            ORDER BY p.is_me DESC, max(coalesce(last_meeting_at, 0), coalesce(last_message_at, 0)) DESC,
                     p.name COLLATE NOCASE
            LIMIT ?"""
        rows = self.db.execute(sql, [time.time(), *params, max(1, min(int(limit), 2000))])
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
                elif rec["op"] == "set_attendees":
                    self.set_attendees(rec["event_id"], rec["attendees"], rec.get("source", "calendar"))
                else:
                    raise StoreError(f"unknown spool op {rec['op']!r}")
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
