"""iStore: the only reader and writer of the database and media files.

All store work runs on one worker thread, in order, so the channel stays responsive during a
passphrase check, an import or a backup.

Methods (body fields; see contracts/README.md for the frame format)
    store.status                                   -> state, schema, spool_pending, last_backup_at
    store.setup {passphrase}                       -> recovery_key (shown once)
    store.unlock {passphrase | recovery_key}       -> applied, failed (spooled writes)
    store.lock
    store.change_passphrase {current, passphrase}
    store.reset_passphrase {recovery_key, passphrase}
    store.new_recovery_key {current}               -> recovery_key
    store.put {table, rows, conflict?}             -> saved, ids, spooled?
    store.delete {table, ids}
    store.get {table, id}                          -> row
    store.query {table, where?, order_by?, limit?, offset?} -> rows
    store.count {table, where?}                    -> count
    store.search {text, limit?, kinds?}            -> hits
    store.set_attendees {event_id, attendees, source?} -> attendees, spooled? (when locked: applied at unlock)
    store.attendees {event_id}
    store.vector_search {model, vector, limit?, kinds?} -> hits [{owner_kind, owner_id, score}]
    store.merge_people {keep, merge: [ids]}         -> merged, person  (every reference moves to keep)
    store.redact_existing {confirm: true}          -> changed {table: rows}  (applies redaction rules to stored
                                                      text; cannot be undone)
    store.export {dest}                            -> folder, tables  (decrypted JSON Lines in a new folder)
    store.people {query?, limit?, ids?}            -> people with meetings, last/next meeting, open_items,
                                                      messages, last_message_at
    store.unembedded {kind, model, limit?}          -> rows without an embedding from model (message, note,
                                                       summary, action_item, event)
    media.put {row} + payload                      -> row
    media.begin {row} / media.append {upload} + payload / media.finish {upload} / media.abort {upload}
    media.read {id, offset?, length?}              -> payload
    store.backup {dest?}                           -> report
    store.backup_dir {dest?}                       -> dest (sets it when given)
    store.import_legacy {db_path?, with_media?}    -> report
Topics
    store.changed {table, op, ids}    store.state {state}
"""
from __future__ import annotations

import asyncio
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from pc_common.channel import ChannelError, Client
from pc_common.service import Service, main as _main

from . import backup as backups
from . import legacy
from .crypto import CorruptFile, WrongSecret
from .store import LOCKED, NEW, UNLOCKED, Store, StoreError

MAX_READ = 16 << 20
BACKUP_EVERY_S = 24 * 3600


class ServiceFiles:
    """Reads files under ~/Documents through iOSService, which holds the macOS permission."""

    def __init__(self, client: Client, loop: asyncio.AbstractEventLoop):
        self.client, self.loop = client, loop

    def _call(self, method: str, body: dict) -> tuple[dict, bytes]:
        return asyncio.run_coroutine_threadsafe(self.client.request(method, body, timeout=30), self.loop).result()

    def list(self, folder: str) -> list[str]:
        try:
            return self._call("files.list", {"folder": folder})[0]["files"]
        except ChannelError as e:
            if e.code == "not_found":
                return []
            raise

    def read(self, path: str):
        offset = 0
        while True:
            body, data = self._call("files.read", {"path": path, "offset": offset, "length": 4 << 20})
            if data:
                yield data
                offset += len(data)
            if body.get("eof") or not data:
                return


class IStoreService(Service):
    app = "istore"

    def __init__(self, paths=None, argon2: dict | None = None):
        super().__init__(paths)
        self.store = Store(self.paths.store, argon2=argon2)
        self.pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="istore")
        self.uploads: dict[str, tuple[object, dict, float]] = {}
        self.ios = Client("iosservice", self.paths)
        self._timer: asyncio.Task | None = None
        self.store.listeners.append(self._changed)
        for name, fn in {
            "store.status": self.m_status, "store.setup": self.m_setup, "store.unlock": self.m_unlock,
            "store.lock": self.m_lock, "store.change_passphrase": self.m_change_passphrase,
            "store.reset_passphrase": self.m_reset_passphrase, "store.new_recovery_key": self.m_new_recovery,
            "store.put": self.m_put, "store.delete": self.m_delete, "store.get": self.m_get,
            "store.query": self.m_query, "store.count": self.m_count, "store.search": self.m_search,
            "store.set_attendees": self.m_set_attendees, "store.attendees": self.m_attendees,
            "store.vector_search": self.m_vector_search, "store.unembedded": self.m_unembedded,
            "store.merge_people": self.m_merge_people, "store.people": self.m_people,
            "store.redact_existing": self.m_redact_existing, "store.export": self.m_export,
            "media.put": self.m_media_put, "media.begin": self.m_media_begin, "media.append": self.m_media_append,
            "media.finish": self.m_media_finish, "media.abort": self.m_media_abort, "media.read": self.m_media_read,
            "store.backup": self.m_backup, "store.backup_dir": self.m_backup_dir,
            "store.import_legacy": self.m_import_legacy,
        }.items():
            self.server.handle(name, fn)

    # ------------------------------------------------------------ plumbing

    def status(self):
        s = self.store.state
        return ("ok" if s == UNLOCKED else s), {"store": s, "spool_pending": self.store.spool_pending()}

    async def run_store(self, fn, *args, **kwargs):
        """Runs fn on the store thread and turns store errors into channel errors."""
        loop = asyncio.get_running_loop()
        try:
            return await loop.run_in_executor(self.pool, lambda: fn(*args, **kwargs))
        except WrongSecret as e:
            raise ChannelError("wrong_secret", str(e)) from None
        except StoreError as e:
            raise ChannelError(e.code, str(e)) from None
        except CorruptFile as e:
            raise ChannelError("corrupt", str(e)) from None
        except (KeyError, TypeError, ValueError) as e:
            raise ChannelError("bad_request", f"{type(e).__name__}: {e}") from None

    def _changed(self, table: str, op: str, ids: list) -> None:
        # Called on the store thread.
        self._loop.call_soon_threadsafe(self.server.publish, "store.changed", {"table": table, "op": op, "ids": ids})

    def _state_changed(self) -> None:
        self.server.publish("store.state", {"state": self.store.state})

    async def on_start(self) -> None:
        self._loop = asyncio.get_running_loop()
        self._timer = asyncio.create_task(self._backup_loop())

    async def on_stop(self) -> None:
        if self._timer:
            self._timer.cancel()
        await self.run_store(self.store.close)
        self.pool.shutdown(wait=True)
        await self.ios.close()

    async def _backup_loop(self) -> None:
        while True:
            await asyncio.sleep(3600)
            try:
                if self.store.state != UNLOCKED:
                    continue
                last = await self.run_store(self.store.meta, "last_backup_at")
                if last is None or time.time() - float(last) > BACKUP_EVERY_S:
                    report = await self.m_backup({}, b"")
                    self.log.info("daily backup: %s media copied", report["media_copied"])
            except asyncio.CancelledError:
                raise
            except Exception as e:  # noqa: BLE001
                self.log.error("daily backup failed: %s", type(e).__name__)

    # ------------------------------------------------------------ keys

    async def m_status(self, body, payload):
        def go():
            s = self.store.state
            out = {"state": s, "spool_pending": self.store.spool_pending()}
            if s == UNLOCKED:
                out["schema"] = self.store.db.execute("PRAGMA user_version").fetchone()[0]
                out["last_backup_at"] = self.store.meta("last_backup_at")
            return out
        return await self.run_store(go)

    async def m_setup(self, body, payload):
        recovery = await self.run_store(self.store.setup, body["passphrase"])
        self._state_changed()
        return {"recovery_key": recovery}

    async def m_unlock(self, body, payload):
        result = await self.run_store(self.store.unlock, passphrase=body.get("passphrase"),
                                      recovery_key=body.get("recovery_key"))
        self._state_changed()
        return result

    async def m_lock(self, body, payload):
        await self.run_store(self.store.lock)
        self._state_changed()
        return {}

    async def m_change_passphrase(self, body, payload):
        def go():
            self.store.keyring.unlock_passphrase(body["current"])
            self.store.change_passphrase(body["passphrase"])
        await self.run_store(go)
        return {}

    async def m_reset_passphrase(self, body, payload):
        await self.run_store(self.store.reset_passphrase, body["recovery_key"], body["passphrase"])
        self._state_changed()
        return {}

    async def m_new_recovery(self, body, payload):
        def go():
            self.store.keyring.unlock_passphrase(body["current"])
            return self.store.new_recovery_key()
        return {"recovery_key": await self.run_store(go)}

    # ------------------------------------------------------------ data

    async def m_put(self, body, payload):
        return await self.run_store(self.store.put, body["table"], body["rows"], body.get("conflict"))

    async def m_delete(self, body, payload):
        return await self.run_store(self.store.delete, body["table"], body["ids"])

    async def m_get(self, body, payload):
        return {"row": await self.run_store(self.store.get, body["table"], body["id"])}

    async def m_query(self, body, payload):
        rows = await self.run_store(self.store.query, body["table"], body.get("where"), body.get("order_by"),
                                    body.get("limit", 100), body.get("offset", 0))
        return {"rows": rows}

    async def m_count(self, body, payload):
        return {"count": await self.run_store(self.store.count, body["table"], body.get("where"))}

    async def m_search(self, body, payload):
        return {"hits": await self.run_store(self.store.search, body["text"], body.get("limit", 50),
                                             body.get("kinds"))}

    async def m_vector_search(self, body, payload):
        return {"hits": await self.run_store(self.store.vector_search, body["model"], body["vector"],
                                             body.get("limit", 20), body.get("kinds"))}

    async def m_unembedded(self, body, payload):
        return {"rows": await self.run_store(self.store.unembedded, body["kind"], body["model"],
                                             body.get("limit", 50))}

    async def m_merge_people(self, body, payload):
        return await self.run_store(self.store.merge_people, body["keep"], list(body.get("merge") or []))

    async def m_set_attendees(self, body, payload):
        rows = await self.run_store(self.store.set_attendees, body["event_id"], body["attendees"],
                                    body.get("source", "calendar"))
        if rows is None:   # locked: applied at unlock
            return {"attendees": [], "spooled": True}
        return {"attendees": rows}

    async def m_attendees(self, body, payload):
        return {"attendees": await self.run_store(self.store.attendees, body["event_id"])}

    async def m_redact_existing(self, body, payload):
        if body.get("confirm") is not True:
            raise ChannelError("bad_request", "rewriting stored text cannot be undone; send confirm: true")
        return await self.run_store(self.store.redact_existing)

    async def m_export(self, body, payload):
        return await self.run_store(self.store.export, str(body.get("dest") or ""))

    async def m_people(self, body, payload):
        return {"people": await self.run_store(self.store.people, body.get("query"), body.get("limit", 200),
                                               body.get("ids"))}

    # ------------------------------------------------------------ media

    async def m_media_put(self, body, payload):
        return {"row": await self.run_store(self.store.save_media, body.get("row", {}), [payload])}

    async def m_media_begin(self, body, payload):
        row = dict(body.get("row", {}))
        row.setdefault("id", str(uuid.uuid4()))
        rel = self.store.media_path(row["id"])
        writer = await self.run_store(self.store.open_media_writer, rel)
        upload = str(uuid.uuid4())
        self.uploads[upload] = (writer, {**row, "path": str(rel)}, time.monotonic())
        return {"upload": upload, "id": row["id"]}

    def _upload(self, body):
        u = self.uploads.get(body.get("upload"))
        if u is None:
            raise ChannelError("bad_request", "unknown upload")
        return u

    async def m_media_append(self, body, payload):
        writer, row, _ = self._upload(body)
        await self.run_store(writer.write, payload)
        self.uploads[body["upload"]] = (writer, row, time.monotonic())
        return {"bytes": writer.size}

    async def m_media_finish(self, body, payload):
        writer, row, _ = self._upload(body)
        del self.uploads[body["upload"]]

        def go():
            sha = writer.close()
            full = {"kind": "file", "created_at": time.time(), **row, "bytes": writer.size, "sha256": sha}
            self.store.put("media", [full])
            return full
        return {"row": await self.run_store(go)}

    async def m_media_abort(self, body, payload):
        writer, _, _ = self._upload(body)
        del self.uploads[body["upload"]]
        await self.run_store(writer.abort)
        return {}

    async def m_media_read(self, body, payload):
        length = min(int(body.get("length", MAX_READ)), MAX_READ)
        data = await self.run_store(self.store.read_media, body["id"], int(body.get("offset", 0)), length)
        return {"bytes": len(data)}, data

    # ------------------------------------------------------------ backups and import

    def _backup_dir(self) -> Path:
        d = self.store.meta("backup_dir")
        return Path(d) if d else self.paths.base / "backups"

    async def m_backup(self, body, payload):
        def go():
            dest = Path(body["dest"]) if body.get("dest") else self._backup_dir()
            return backups.backup(self.store, dest)
        return await self.run_store(go)

    async def m_backup_dir(self, body, payload):
        def go():
            if body.get("dest"):
                self.store.set_meta("backup_dir", str(Path(body["dest"]).expanduser()))
            return {"dest": str(self._backup_dir())}
        return await self.run_store(go)

    async def m_import_legacy(self, body, payload):
        files = legacy.LocalFiles() if body.get("direct") else ServiceFiles(self.ios, asyncio.get_running_loop())
        return await self.run_store(legacy.import_legacy, self.store, body.get("db_path"), files,
                                    body.get("with_media", True))


def main(argv=None):
    _main(IStoreService, argv)
