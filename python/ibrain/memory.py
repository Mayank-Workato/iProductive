"""iBrain's memory: embeddings for everything worth finding again, and search over them.

Messages, notes, summaries and action items are embedded one row each. Meetings are embedded in chunks of
about 45 seconds (keyed by the chunk's first transcript line) once their transcript is final. Search mixes
vector hits with iStore's full-text hits, so exact names and numbers are found as well as paraphrases.
"""
from __future__ import annotations

import asyncio
import base64
import logging
import time

from pc_common.channel import ChannelError

from .llm import EMBED_MODELS, LlamaServer, ModelError

log = logging.getLogger("pc.ibrain.memory")
KINDS = ("message", "note", "summary", "action_item", "event")
CHUNK_S = 45.0
CHUNK_WORDS = 140
DOC_CHARS = 1500


def chunk_segments(segments: list[dict]) -> list[dict]:
    """Final transcript lines of one meeting -> chunks {first_id, start, end, text}. Lines from the after-call
    pass are used when there are any."""
    after = [s for s in segments if s.get("engine") == "whisper-after"]
    segs = sorted(after or segments, key=lambda s: s.get("start_time") or 0)
    chunks, cur, words = [], [], 0
    for s in segs:
        text = (s.get("text") or "").strip()
        if not text:
            continue
        if cur and ((s.get("start_time") or 0) - (cur[0].get("start_time") or 0) > CHUNK_S or words > CHUNK_WORDS):
            chunks.append(cur)
            cur, words = [], 0
        cur.append(s)
        words += len(text.split())
    if cur:
        chunks.append(cur)
    return [{"first_id": c[0]["id"], "ids": [s["id"] for s in c], "start": c[0].get("start_time") or 0,
             "end": c[-1].get("end_time") or 0,
             "text": "\n".join(f"{speaker(s)}: {s['text'].strip()}" for s in c)} for c in chunks]


def speaker(s: dict) -> str:
    if s.get("speaker"):
        return s["speaker"]
    return "You" if s.get("track") == "mic" else "Them"


class Memory:
    def __init__(self, store, embedder: LlamaServer):
        self.store = store
        self.embedder = embedder
        self.model = embedder.key
        self.spec = EMBED_MODELS[embedder.key]
        self.indexed = 0
        self.last_error: str | None = None
        self.last_run: float | None = None

    def doc(self, text: str, title: str = "none") -> str:
        return self.spec["doc"].format(title=(title or "none")[:80]) + (text or "")[:DOC_CHARS]

    async def vector(self, query: str):
        return (await self.embedder.embed([self.spec["query"] + query[:DOC_CHARS]]))[0]

    async def _put(self, items: list[tuple[str, str, str]]) -> int:
        """items: (owner_kind, owner_id, document text)."""
        if not items:
            return 0
        vecs = await self.embedder.embed([t for _, _, t in items])
        now = time.time()
        rows = [{"owner_kind": k, "owner_id": oid, "model": self.model, "dim": len(v),
                 "vector": {"$b64": base64.b64encode(v.tobytes()).decode()}, "created_at": now}
                for (k, oid, _), v in zip(items, vecs)]
        await self.store.call("store.put", {"table": "embedding", "rows": rows,
                                            "conflict": ["owner_kind", "owner_id", "model"]}, timeout=30)
        return len(rows)

    async def index_some(self, budget_s: float = 20.0, batch: int = 24) -> int:
        """Embeds rows that have no vector yet, newest first, until nothing is left or the budget is spent."""
        t0, done = time.monotonic(), 0
        try:
            for kind in KINDS:
                while time.monotonic() - t0 < budget_s:
                    rows = (await self.store.call("store.unembedded", {"kind": kind, "model": self.model,
                                                                        "limit": 4 if kind == "event" else batch}))["rows"]
                    if not rows:
                        break
                    if kind == "event":
                        n = 0
                        for e in rows:
                            n += await self._index_event(e)
                    else:
                        items = [(kind, r["id"], self.doc(self._text(kind, r), r.get("subject") or r.get("kind") or "none"))
                                 for r in rows]
                        n = await self._put(items)
                    done += n
                    if len(rows) < (4 if kind == "event" else batch):
                        break
            self.last_error = None
        except (ChannelError, ModelError) as e:
            self.last_error = str(e)
        self.indexed += done
        self.last_run = time.time()
        return done

    def _text(self, kind: str, r: dict) -> str:
        if kind == "message":
            who = r.get("sender_name") or ""
            return f"{who}: {r.get('text') or ''}".strip(": ")
        if kind == "action_item" and r.get("owner_name"):
            return f"{r['text']} (owner: {r['owner_name']})"
        return r.get("text") or ""

    async def _index_event(self, e: dict) -> int:
        segs = (await self.store.call("store.query", {"table": "transcript_segment", "where": {"event_id": e["id"]},
                                                      "order_by": "start_time", "limit": 10000}, timeout=30))["rows"]
        chunks = chunk_segments(segs)
        n = 0
        for i in range(0, len(chunks), 16):
            part = chunks[i:i + 16]
            n += await self._put([("segment", c["first_id"], self.doc(c["text"], e.get("title") or "meeting"))
                                  for c in part])
        return n

    # ------------------------------------------------------------ search

    async def search(self, query: str, limit: int = 8, kinds: list[str] | None = None,
                     exclude_event: str | None = None, min_score: float = 0.0, text_search: bool = True) -> list[dict]:
        """Hits {kind, id, score, text, ts, event_id, title} best first. kinds among message, note, summary,
        action_item, segment."""
        hits: dict[tuple[str, str], dict] = {}
        if self.embedder.installed():
            try:
                q = await self.vector(query)
                vh = (await self.store.call("store.vector_search", {
                    "model": self.model, "vector": {"$b64": base64.b64encode(q.tobytes()).decode()},
                    "limit": limit * 3, "kinds": kinds}))["hits"]
                for h in vh:
                    if h["score"] >= min_score:
                        hits[(h["owner_kind"], h["owner_id"])] = {"kind": h["owner_kind"], "id": h["owner_id"],
                                                                  "score": h["score"]}
            except (ModelError, ChannelError) as e:
                self.last_error = str(e)
        if text_search:
            fts_kinds = [k for k in (kinds or ["segment", "message", "note"]) if k in ("segment", "message", "note")]
            try:
                th = (await self.store.call("store.search", {"text": query, "limit": limit,
                                                             "kinds": fts_kinds}))["hits"] if fts_kinds else []
            except ChannelError:
                th = []
            for h in th:
                key = (h["kind"], h["id"])
                if key in hits:
                    hits[key]["score"] = round(hits[key]["score"] + 0.1, 4)
                else:
                    hits[key] = {"kind": h["kind"], "id": h["id"], "score": 0.5, "snippet": h.get("snippet")}
        ordered = sorted(hits.values(), key=lambda h: h["score"], reverse=True)
        out = []
        for h in ordered:
            r = await self.resolve(h)
            if r is None or (exclude_event and r.get("event_id") == exclude_event):
                continue
            out.append(r)
            if len(out) >= limit:
                break
        return out

    async def resolve(self, h: dict) -> dict | None:
        kind, oid = h["kind"], h["id"]
        table = {"segment": "transcript_segment", "message": "message", "note": "note", "summary": "summary",
                 "action_item": "action_item"}.get(kind)
        if table is None:
            return None
        try:
            row = (await self.store.call("store.get", {"table": table, "id": oid}))["row"]
        except ChannelError:
            return None
        if row is None:
            return None
        out = {"kind": kind, "id": oid, "score": h["score"], "event_id": row.get("event_id")}
        if kind == "segment":
            ev = (await self.store.call("store.get", {"table": "event", "id": row["event_id"]}))["row"] or {}
            segs = (await self.store.call("store.query", {"table": "transcript_segment",
                                                          "where": {"event_id": row["event_id"]},
                                                          "order_by": "start_time", "limit": 10000}))["rows"]
            chunk = next((c for c in chunk_segments(segs) if oid in c["ids"]), None)
            out.update(text=chunk["text"] if chunk else row["text"], title=ev.get("title") or "Meeting",
                       ts=(ev.get("started_at") or 0) + (row.get("start_time") or 0))
        elif kind == "message":
            out.update(text=row.get("body") or "", title=row.get("subject") or f"{row.get('source')} message",
                       ts=row.get("sent_at"), sender=row.get("sender_name"), source=row.get("source"))
        elif kind == "action_item":
            out.update(text=row["text"], title="Action item", ts=row.get("created_at"), status=row.get("status"),
                       owner=row.get("owner_name"))
        else:
            out.update(text=row.get("text") or "", title=kind.capitalize(), ts=row.get("created_at"))
        return out


async def index_loop(memory: Memory, can_run, every_s: float = 60.0) -> None:
    """Runs index_some every minute while can_run() says so (store unlocked, no call taking the GPU)."""
    while True:
        try:
            if can_run():
                await memory.index_some()
        except asyncio.CancelledError:
            raise
        except Exception:  # noqa: BLE001
            log.exception("indexing failed")
        await asyncio.sleep(every_s)
