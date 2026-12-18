"""iStore: keys, encrypted files, the store's behaviour (ported from the Swift store tests),
writes while locked, backups and the import of today's database."""
import asyncio
import json
import os
import shutil
import sqlite3
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path

from istore import backup as backups
from istore import crypto, legacy, schema
from istore.crypto import CHUNK, Keyring, MediaReader, MediaWriter, WrongSecret
from istore.store import LOCKED, NEW, UNLOCKED, NotSetUp, Store, StoreError, StoreLocked, fts_query
from pc_common.channel import ChannelError, Client
from pc_common.paths import Paths

FAST = {"memory_kib": 8 * 1024, "iterations": 1, "lanes": 1}
PASS = "correct horse battery"
ROOT = Path(__file__).resolve().parents[2]


def tmpdir() -> Path:
    return Path(tempfile.mkdtemp(prefix="pcs", dir="/tmp"))


def ev(**kw):
    e = {"id": str(uuid.uuid4()), "kind": "meeting", "source_app": "Zoom", "title": "Weekly",
         "started_at": 1_765_000_000.0}
    e.update(kw)
    return e


def seg(event_id, start, text, **kw):
    s = {"id": str(uuid.uuid4()), "event_id": event_id, "start_time": start, "end_time": start + 2,
         "text": text, "created_at": time.time()}
    s.update(kw)
    return s


class CryptoTests(unittest.TestCase):
    def setUp(self):
        self.dir = tmpdir()

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_recovery_key_round_trip_and_typo(self):
        raw = os.urandom(32)
        text = crypto.format_recovery_key(raw)
        self.assertEqual(len(text.split("-")), 13)
        self.assertEqual(crypto.parse_recovery_key(text), raw)
        self.assertEqual(crypto.parse_recovery_key(text.lower().replace("-", " ")), raw)
        broken = ("B" if text[5] != "B" else "C").join([text[:5], text[6:]])
        with self.assertRaises(WrongSecret):
            crypto.parse_recovery_key(broken)

    def test_keyring_passphrase_recovery_and_changes(self):
        k = Keyring(self.dir / "keyring.json")
        keys, recovery = k.create(PASS, FAST)
        self.assertNotIn(keys.data_key.hex(), (self.dir / "keyring.json").read_text())
        k2 = Keyring(self.dir / "keyring.json")
        self.assertEqual(k2.unlock_passphrase(PASS).data_key, keys.data_key)
        self.assertEqual(k2.unlock_recovery(recovery).data_key, keys.data_key)
        with self.assertRaises(WrongSecret):
            k2.unlock_passphrase("wrong passphrase")
        k2.set_passphrase(keys, "new passphrase 2", FAST)
        with self.assertRaises(WrongSecret):
            k2.unlock_passphrase(PASS)
        self.assertEqual(k2.unlock_passphrase("new passphrase 2").data_key, keys.data_key)
        new_rec = k2.new_recovery_key(keys)
        with self.assertRaises(WrongSecret):
            k2.unlock_recovery(recovery)
        self.assertEqual(k2.unlock_recovery(new_rec).data_key, keys.data_key)
        self.assertEqual(oct(os.stat(self.dir / "keyring.json").st_mode & 0o777), "0o600")

    def test_media_sizes_seek_and_tamper(self):
        keys, _ = Keyring(self.dir / "k.json").create(PASS, FAST)
        for size in (0, 1, CHUNK - 1, CHUNK, CHUNK + 1, int(3.5 * CHUNK)):
            data = os.urandom(size)
            p = self.dir / f"m{size}.pcm"
            with MediaWriter(p, media_key=keys.media_key) as w:
                for i in range(0, size, 300_000):
                    w.write(data[i:i + 300_000])
            with MediaReader(p, keys) as r:
                self.assertEqual(r.size, size)
                self.assertEqual(r.read(), data)
                if size > 10:
                    self.assertEqual(r.read(size // 2, 7), data[size // 2:size // 2 + 7])
            self.assertNotIn(data[:64], p.read_bytes()) if size >= 64 else None
        p = self.dir / f"m{CHUNK + 1}.pcm"
        raw = bytearray(p.read_bytes())
        raw[200] ^= 1
        p.write_bytes(bytes(raw))
        with self.assertRaises(crypto.CorruptFile), MediaReader(p, keys) as r:
            r.read()
        # Dropping the last chunk is detected too.
        q = self.dir / f"m{int(3.5 * CHUNK)}.pcm"
        whole = q.read_bytes()
        q.write_bytes(whole[: len(whole) - (int(0.5 * CHUNK) + 16)])
        with self.assertRaises(crypto.CorruptFile), MediaReader(q, keys) as r:
            r.read()

    def test_sealed_media_and_records(self):
        keys, _ = Keyring(self.dir / "k.json").create(PASS, FAST)
        pub = keys.spool_private.public_key()
        with MediaWriter(self.dir / "s.pcm", spool_public=pub) as w:
            w.write(b"recorded while locked")
        with MediaReader(self.dir / "s.pcm", keys) as r:
            self.assertEqual(r.read(), b"recorded while locked")
        sealed = crypto.seal(pub, b"row", b"spool")
        self.assertEqual(crypto.unseal(keys.spool_private, sealed, b"spool"), b"row")
        with self.assertRaises(crypto.CorruptFile):
            crypto.unseal(keys.spool_private, sealed, b"other")


class StoreTestCase(unittest.TestCase):
    def setUp(self):
        self.dir = tmpdir()
        self.store = Store(self.dir / "store", argon2=FAST)
        self.recovery = self.store.setup(PASS)

    def tearDown(self):
        self.store.close()
        shutil.rmtree(self.dir, ignore_errors=True)


class SchemaTests(unittest.TestCase):
    def test_versions_increase_and_latest(self):
        versions = [v for v, _, _ in schema.MIGRATIONS]
        self.assertEqual(versions, list(range(1, len(versions) + 1)))

    def test_fresh_twice_newer_and_v2_upgrade(self):
        db = sqlite3.connect(":memory:", isolation_level=None)
        self.assertEqual(schema.migrate(db), schema.LATEST)
        self.assertEqual(schema.migrate(db), schema.LATEST)
        names = {r[0] for r in db.execute("SELECT name FROM sqlite_master")}
        for t in ("identity", "media", "screen_text_fts", "note_fts", "segment_fts", "suggestion", "caption"):
            self.assertIn(t, names)
        db.execute(f"PRAGMA user_version = {schema.LATEST + 1}")
        with self.assertRaises(schema.SchemaError):
            schema.migrate(db)
        # A version-2 database (today's app) upgrades with its rows intact.
        old = sqlite3.connect(":memory:", isolation_level=None)
        for v, _, sql in schema.MIGRATIONS[:2]:
            for stmt in schema._statements(sql):
                old.execute(stmt)
        old.execute("PRAGMA user_version = 2")
        old.execute("INSERT INTO event (id, kind, source_app, title, started_at) VALUES ('e', 'meeting', 'Zoom', 't', 1)")
        schema.migrate(old)
        self.assertEqual(old.execute("SELECT title FROM event").fetchone()[0], "t")
        db.close()
        old.close()


class StoreStateTests(StoreTestCase):
    def test_file_is_encrypted_and_needs_the_key(self):
        e = ev(title="Quarterly pricing with Zürich")
        self.store.put("event", [e])
        self.store.close()
        for f in (self.dir / "store").glob("store.db*"):
            raw = f.read_bytes()
            self.assertNotIn(b"SQLite format 3", raw)
            self.assertNotIn("Zürich".encode(), raw)
        with self.assertRaises(Exception):
            sqlite3.connect(str(self.dir / "store/store.db")).execute("SELECT * FROM event").fetchall()

    def test_lock_unlock_with_passphrase_or_recovery(self):
        self.assertEqual(self.store.state, UNLOCKED)
        self.store.lock()
        self.assertEqual(self.store.state, LOCKED)
        with self.assertRaises(StoreLocked):
            self.store.query("event")
        with self.assertRaises(WrongSecret):
            self.store.unlock(passphrase="not it at all")
        self.store.unlock(recovery_key=self.recovery)
        self.assertEqual(self.store.state, UNLOCKED)
        self.store.lock()
        self.store.unlock(passphrase=PASS)
        self.assertEqual(self.store.query("event"), [])

    def test_forgotten_passphrase_reset_with_recovery_key(self):
        self.store.put("event", [ev(id="e1")])
        self.store.lock()
        self.store.reset_passphrase(self.recovery, "a brand new one")
        self.assertIsNotNone(self.store.get("event", "e1"))
        self.store.lock()
        with self.assertRaises(WrongSecret):
            self.store.unlock(passphrase=PASS)
        self.store.unlock(passphrase="a brand new one")

    def test_new_store_refuses_writes_and_short_passphrase(self):
        s = Store(self.dir / "other", argon2=FAST)
        self.assertEqual(s.state, NEW)
        with self.assertRaises(NotSetUp):
            s.put("event", [ev()])
        with self.assertRaises(StoreError):
            s.setup("short")

    def test_writes_while_locked_arrive_after_unlock(self):
        e = ev(id="locked-event")
        self.store.lock()
        r = self.store.put("event", [e])
        self.assertTrue(r["spooled"])
        self.store.put("transcript_segment", [seg("locked-event", 1.0, "said while locked")])
        m = self.store.save_media({"event_id": "locked-event", "kind": "screenshot"}, [b"png bytes"])
        self.assertEqual(self.store.spool_pending(), 3)
        for f in (self.dir / "store/spool").iterdir():
            self.assertNotIn(b"said while locked", f.read_bytes())
        self.assertEqual(self.store.unlock(passphrase=PASS), {"applied": 3, "failed": 0})
        self.assertEqual(self.store.spool_pending(), 0)
        self.assertEqual(self.store.get("event", "locked-event")["title"], "Weekly")
        self.assertEqual(self.store.search("locked")[0]["event_id"], "locked-event")
        self.assertEqual(self.store.read_media(m["id"]), b"png bytes")

    def test_attendees_set_while_locked_arrive_after_unlock(self):
        self.store.lock()
        self.store.put("event", [ev(id="locked-call")])
        self.assertIsNone(self.store.set_attendees("locked-call", [
            {"name": "Ann Lee", "email": "Ann@X.com", "is_organizer": True},
            {"name": "Me", "email": "me@x.com", "is_current_user": True}]))
        for f in (self.dir / "store/spool").iterdir():
            self.assertNotIn(b"Ann Lee", f.read_bytes())          # sealed like every other locked write
        self.assertEqual(self.store.unlock(passphrase=PASS), {"applied": 2, "failed": 0})
        att = {a["name"]: a for a in self.store.attendees("locked-call")}
        self.assertEqual(set(att), {"Ann Lee", "Me"})
        self.assertEqual(att["Ann Lee"]["email"], "ann@x.com")
        self.assertTrue(att["Me"]["is_me"])

    def test_unknown_spool_record_is_set_aside(self):
        self.store.lock()
        self.store._spool({"op": "something_new"})
        self.assertEqual(self.store.unlock(passphrase=PASS), {"applied": 0, "failed": 1})
        self.assertEqual(len(list((self.dir / "store/spool/failed").iterdir())), 1)


class StoreBehaviourTests(StoreTestCase):
    """Ported from the Swift store tests."""

    def test_event_round_trip_update_and_order(self):
        a = ev(title="A", started_at=100.0, metadata_json=json.dumps({"x": 1}))
        b = ev(title="B", started_at=200.0, kind="call")
        self.store.put("event", [a, b])
        self.assertEqual(self.store.get("event", a["id"])["metadata_json"], '{"x": 1}')
        self.store.put("event", [{"id": a["id"], "title": "A2"}])
        self.assertEqual(self.store.count("event"), 2)
        got = self.store.get("event", a["id"])
        self.assertEqual((got["title"], got["started_at"]), ("A2", 100.0))
        self.assertIsNone(self.store.get("event", "missing"))
        self.assertEqual([e["title"] for e in self.store.query("event", order_by="started_at desc")], ["B", "A2"])
        self.assertEqual([e["title"] for e in self.store.query("event", {"kind": "call"})], ["B"])

    def test_meeting_details_nil_keeps_stored(self):
        e = ev(time_zone="Europe/Berlin", location="Room 1")
        self.store.put("event", [e])
        self.store.put("event", [{"id": e["id"], "calendar_event_id": "cal-1"}])
        got = self.store.get("event", e["id"])
        self.assertEqual((got["time_zone"], got["location"], got["calendar_event_id"]),
                         ("Europe/Berlin", "Room 1", "cal-1"))

    def test_external_ids_unique_per_kind(self):
        self.store.put("event", [ev(external_id="x")])
        self.store.put("event", [ev(external_id="x", kind="call")])
        with self.assertRaises(StoreError):
            self.store.put("event", [ev(external_id="x")])

    def test_cascade_and_set_null(self):
        e = ev()
        self.store.put("event", [e])
        self.store.put("transcript_segment", [seg(e["id"], 0, "hello world")])
        self.store.put("coaching_note", [{"id": "c", "event_id": e["id"], "category": "pace", "text": "slow",
                                          "created_at": 1}])
        self.store.put("action_item", [{"id": "a", "text": "send deck", "source_event_id": e["id"],
                                        "created_at": 1, "updated_at": 1}])
        self.store.delete("event", [e["id"]])
        self.assertEqual(self.store.count("transcript_segment"), 0)
        self.assertEqual(self.store.count("coaching_note"), 0)
        self.assertIsNone(self.store.get("action_item", "a")["source_event_id"])
        self.assertEqual(self.store.search("hello"), [])

    def test_segments_rejected_ordered_revised_atomic(self):
        with self.assertRaises(StoreError):
            self.store.put("transcript_segment", [seg("no-such-event", 0, "x")])
        e = ev()
        self.store.put("event", [e])
        s1, s2 = seg(e["id"], 5, "second"), seg(e["id"], 1, "first partial", is_final=0)
        self.store.put("transcript_segment", [s1, s2])
        self.assertEqual([s["text"] for s in self.store.query("transcript_segment", {"event_id": e["id"]},
                                                              order_by="start_time")], ["first partial", "second"])
        self.store.put("transcript_segment", [{"id": s2["id"], "text": "first final", "is_final": 1}])
        self.assertEqual(self.store.search("partial"), [])
        self.assertEqual(len(self.store.search("final")), 1)
        with self.assertRaises(StoreError):
            self.store.put("transcript_segment", [seg(e["id"], 9, "ok"), seg("missing", 9, "bad")])
        self.assertEqual(self.store.count("transcript_segment"), 2)

    def test_people_unique_email_and_me(self):
        me = {"id": "p1", "name": "Me", "email": "Me@Example.com", "is_me": 1, "created_at": 1}
        self.store.put("person", [me, {"id": "p2", "name": "Ann", "slack_id": "U1", "created_at": 1}])
        self.assertEqual(self.store.query("person", {"is_me": 1})[0]["id"], "p1")
        self.assertEqual(self.store.query("person", {"slack_id": "U1"})[0]["name"], "Ann")
        with self.assertRaises(StoreError):
            self.store.put("person", [{"id": "p3", "name": "Dup", "email": "me@example.com", "created_at": 1}])

    def test_messages_reingest_returns_original_id(self):
        m = {"id": "m1", "source": "gmail", "external_id": "x1", "body": "first", "sent_at": 10}
        self.store.put("message", [m], conflict=["source", "external_id"])
        r = self.store.put("message", [{**m, "id": "m-other", "body": "edited"}], conflict=["source", "external_id"])
        self.assertEqual(r["ids"], ["m1"])
        self.assertEqual(self.store.count("message"), 1)
        self.assertEqual(self.store.get("message", "m1")["body"], "edited")
        self.store.put("message", [{**m, "id": "m2", "source": "slack"}], conflict=["source", "external_id"])
        self.assertEqual(self.store.count("message"), 2)
        self.assertEqual(self.store.search("edited")[0]["id"], "m1")

    def test_attendees_one_person_per_email(self):
        e = ev()
        self.store.put("event", [e])
        rows = self.store.set_attendees(e["id"], [
            {"name": "Ann Lee", "email": "ANN@x.com", "is_organizer": True, "response": "accepted"},
            {"name": "Bob", "role": "optional"},
            {"name": "Ann again", "email": "ann@x.com"},
            {"name": "Me", "email": "me@x.com", "is_current_user": True},
        ])
        self.assertEqual([r["name"] for r in rows], ["Ann Lee", "Bob", "Me"])
        self.assertEqual(rows[0]["is_organizer"], 1)
        e2 = ev()
        self.store.put("event", [e2])
        self.store.set_attendees(e2["id"], [{"name": "Ann", "email": "ann@x.com"}])
        self.assertEqual(self.store.count("person"), 3)
        self.assertEqual(self.store.count("person", {"is_me": 1}), 1)

    def test_search_rules(self):
        e = ev(started_at=1000.0)
        self.store.put("event", [e])
        self.store.put("transcript_segment", [seg(e["id"], 1, "pricing for the renewal"),
                                              seg(e["id"], 2, "pricing only")])
        self.store.put("message", [{"id": "m", "source": "slack", "external_id": "1", "body": "renewal pricing",
                                    "sent_at": 5000.0}])
        hits = self.store.search("renewal pricing")
        self.assertEqual([h["kind"] for h in hits], ["message", "segment"])
        self.assertEqual(hits[1]["event_id"], e["id"])
        for nasty in ['"', "AND OR NOT", "pric*", "(renewal", "a:b", "NEAR(x y)"]:
            self.store.search(nasty)
        self.assertEqual(self.store.search("   "), [])
        self.assertEqual(len(self.store.search("pricing", limit=1)), 1)
        self.assertIsNone(fts_query(" \t"))

    def test_screen_text_and_notes_are_searchable(self):
        e = ev()
        self.store.put("event", [e])
        m = self.store.save_media({"event_id": e["id"], "kind": "screenshot", "wall_ms": 2_000_000}, [b"img"])
        self.store.put("screen_text", [{"media_id": m["id"], "event_id": e["id"], "text": "Q3 roadmap slide",
                                        "created_at": 1}])
        self.store.put("note", [{"text": "call Ann about the roadmap", "created_at": 3000.0}])
        self.assertEqual({h["kind"] for h in self.store.search("roadmap")}, {"screen_text", "note"})

    def test_unknown_tables_and_columns_are_refused(self):
        with self.assertRaises(StoreError):
            self.store.put("meta", [{"key": "a", "value": "b"}])
        with self.assertRaises(StoreError):
            self.store.put("event", [{**ev(), "nope": 1}])
        with self.assertRaises(StoreError):
            self.store.query("event", order_by="title; DROP TABLE event")

    def test_media_delete_removes_file(self):
        m = self.store.save_media({"kind": "screenshot"}, [b"a" * 10, b"b" * 10])
        self.assertTrue(self.store.verify_media(m["id"]))
        path = self.dir / "store/media" / m["path"]
        self.assertTrue(path.exists())
        self.store.delete("media", [m["id"]])
        self.assertFalse(path.exists())


class BackupTests(StoreTestCase):
    def test_backup_restores_into_empty_folder(self):
        e = ev(title="Backed up")
        self.store.put("event", [e])
        self.store.put("transcript_segment", [seg(e["id"], 1, "kept safe")])
        big = os.urandom(CHUNK * 2 + 5)
        m = self.store.save_media({"event_id": e["id"], "kind": "recording"}, [big])
        dest = self.dir / "backups"
        r1 = backups.backup(self.store, dest)
        self.assertEqual(r1["media_copied"], 1)
        self.store.put("note", [{"text": "after first", "created_at": 1}])
        r2 = backups.backup(self.store, dest)
        self.assertEqual(r2["media_copied"], 0)
        self.assertEqual(len(backups.snapshots(dest)), 2)
        for f in dest.rglob("*"):
            if f.is_file():
                self.assertNotIn(b"kept safe", f.read_bytes())
        target = self.dir / "restored"
        with self.assertRaises(WrongSecret):
            backups.restore(dest, target, passphrase="wrong guess!!")
        report = backups.restore(dest, target, recovery_key=self.recovery)
        self.assertEqual(report["media_failed"], [])
        restored = Store(target, argon2=FAST)
        restored.unlock(passphrase=PASS)
        self.assertEqual(restored.get("event", e["id"])["title"], "Backed up")
        self.assertEqual(restored.count("note"), 1)
        self.assertEqual(restored.read_media(m["id"]), big)
        restored.close()
        with self.assertRaises(StoreError):
            backups.restore(dest, target, passphrase=PASS)

    def test_prune_keeps_newest(self):
        dest = self.dir / "b"
        for _ in range(3):
            backups.backup(self.store, dest, keep=2)
        self.assertEqual(len(backups.snapshots(dest)), 2)


def make_legacy(dirpath: Path) -> tuple[Path, Path]:
    """A version-2 database like today's app writes, plus a recording folder."""
    folder = dirpath / "MeetingRecordings" / "2026-11-26" / "Manual-Recording-1204"
    folder.mkdir(parents=True)
    (folder / "recording.mp4").write_bytes(os.urandom(CHUNK + 100))
    (folder / "transcript.txt").write_text("hello from the old app")
    (folder / ".DS_Store").write_bytes(b"x")
    db_path = dirpath / "personalcoach.sqlite"
    db = sqlite3.connect(db_path, isolation_level=None)
    for _, _, sql in schema.MIGRATIONS[:2]:
        for stmt in schema._statements(sql):
            db.execute(stmt)
    db.execute("PRAGMA user_version = 2")
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("INSERT INTO meta VALUES ('legacy_import_done:x', '2026-11-26')")
    db.execute("INSERT INTO person (id, name, email, is_me, created_at) VALUES ('p1', 'Me', 'me@x.com', 1, 1)")
    db.execute("INSERT INTO event (id, kind, source_app, title, started_at, folder_path, recording_file, time_zone) "
               "VALUES ('e1', 'meeting', 'Manual', 'Recording', 1764138849, ?, 'recording.mp4', 'Asia/Kolkata')",
               (str(folder),))
    db.execute("INSERT INTO event (id, kind, source_app, title, started_at) VALUES ('e2', 'meeting', 'Teams', 'T', 1)")
    db.execute("INSERT INTO transcript_segment (id, event_id, start_time, end_time, text, created_at) "
               "VALUES ('s1', 'e1', 0, 2, 'hello from the old app', 1)")
    db.execute("INSERT INTO event_attendee (event_id, person_id) VALUES ('e1', 'p1')")
    db.close()  # leaves the WAL in place like a running app would not; the import reads it anyway
    return db_path, folder


class LegacyImportTests(StoreTestCase):
    def test_every_row_and_file_imports_once(self):
        db_path, folder = make_legacy(self.dir)
        r = legacy.import_legacy(self.store, db_path)
        self.assertEqual(r["missing"], {})
        self.assertEqual(r["tables"]["event"], {"source": 2, "added": 2})
        self.assertEqual(r["tables"]["transcript_segment"], {"source": 1, "added": 1})
        self.assertEqual(r["media"]["files"], 2)
        self.assertEqual(self.store.get("event", "e1")["time_zone"], "Asia/Kolkata")
        self.assertEqual(self.store.search("old app")[0]["id"], "s1")
        self.assertEqual(self.store.meta("legacy.legacy_import_done:x"), "2026-11-26")
        rec = self.store.query("media", {"event_id": "e1", "kind": "recording"})[0]
        self.assertEqual(self.store.read_media(rec["id"]), (folder / "recording.mp4").read_bytes())
        # Again: nothing new, nothing changed; the originals are untouched.
        self.store.put("event", [{"id": "e1", "title": "Renamed in the new app"}])
        r2 = legacy.import_legacy(self.store, db_path)
        self.assertEqual(r2["tables"]["event"]["added"], 0)
        self.assertEqual(r2["media"], {"files": 0, "bytes": 0, "skipped": 2})
        self.assertEqual(self.store.get("event", "e1")["title"], "Renamed in the new app")
        self.assertTrue((folder / "recording.mp4").exists())


def ios_binary():
    for c in (os.environ.get("PC_IOSSERVICE"), ROOT / ".build/debug/iOSService"):
        if c and Path(c).is_file():
            return Path(c)
    return None


class IStoreServiceTests(unittest.TestCase):
    """The service over the channel, with iOSService reading the old recordings."""

    def setUp(self):
        self.dir = tmpdir()
        self.paths = Paths(self.dir / "home")
        self.procs = []

    def tearDown(self):
        for p in self.procs:
            p.terminate()
            p.wait(5)
        shutil.rmtree(self.dir, ignore_errors=True)

    def start(self, args, env=None):
        p = subprocess.Popen(args + ["--home", str(self.paths.base)], env=env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(p)
        return p

    @unittest.skipIf(ios_binary() is None, "iOSService is not built")
    def test_over_the_channel(self):
        db_path, folder = make_legacy(self.dir)
        self.start([str(ios_binary())], env={**os.environ, "PC_FILE_ROOTS": str(self.dir)})
        from istore.service import IStoreService

        async def go():
            svc = IStoreService(self.paths, argon2=FAST)
            task = asyncio.create_task(svc.run())
            c = await Client("istore", self.paths).connect()
            changes = []
            await c.subscribe("store.changed", lambda b, p: changes.append(b["table"]))
            self.assertEqual((await c.call("store.status"))["state"], "new")
            with self.assertRaises(ChannelError) as e:
                await c.call("store.put", {"table": "event", "rows": [ev()]})
            self.assertEqual(e.exception.code, "not_set_up")
            rec = (await c.call("store.setup", {"passphrase": PASS}))["recovery_key"]
            self.assertEqual(len(rec), 64)
            await c.call("store.lock")
            await c.call("store.put", {"table": "event", "rows": [ev(id="live")]})
            with self.assertRaises(ChannelError) as e:
                await c.call("store.get", {"table": "event", "id": "live"})
            self.assertEqual(e.exception.code, "locked")
            with self.assertRaises(ChannelError) as e:
                await c.call("store.unlock", {"passphrase": "nope nope nope"})
            self.assertEqual(e.exception.code, "wrong_secret")
            self.assertEqual(await c.call("store.unlock", {"passphrase": PASS}), {"applied": 1, "failed": 0})
            self.assertEqual((await c.call("store.get", {"table": "event", "id": "live"}))["row"]["id"], "live")

            up = await c.call("media.begin", {"row": {"event_id": "live", "kind": "audio_mic"}})
            for _ in range(3):
                await c.call("media.append", {"upload": up["upload"]}, b"\x01" * 700_000)
            row = (await c.call("media.finish", {"upload": up["upload"]}))["row"]
            self.assertEqual(row["bytes"], 2_100_000)
            body, data = await c.request("media.read", {"id": row["id"], "offset": 699_999, "length": 3})
            self.assertEqual(data, b"\x01\x01\x01")

            report = await c.call("store.import_legacy", {"db_path": str(db_path)}, timeout=60)
            self.assertEqual(report["missing"], {})
            self.assertEqual(report["media"]["files"], 2)
            hits = (await c.call("store.search", {"text": "old app"}))["hits"]
            self.assertEqual(hits[0]["id"], "s1")
            b = await c.call("store.backup", {"dest": str(self.dir / "bk")})
            self.assertEqual(b["media_total"], 3)
            await asyncio.sleep(0.05)
            self.assertIn("media", changes)
            await c.close()
            await svc.stop()
            await task
        asyncio.run(go())


if __name__ == "__main__":
    unittest.main()
