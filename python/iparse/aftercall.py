"""After-call transcript: Whisper over each recorded track with long context (the old app's most accurate pass).

Windows follow the live lines that survived the echo filter: consecutive lines in one language, up to 28 s,
so silence and echoes are skipped and each window is decoded in its own language. Rows are stored with engine
"whisper-after" beside the live rows; readers prefer them when present. The event's processing_state becomes
"transcribed". Runs only when no call is in progress and the store is unlocked.
"""
from __future__ import annotations

import json
import logging
import math
import time
import uuid
from array import array

from pc_common.channel import ChannelError

from . import text as T

log = logging.getLogger("pc.aftercall")
NS = uuid.UUID("9d6f0a52-7c1e-4b0b-8f3a-2e5d4c6b1a77")
RATE, FRAME = 16_000, 1024
LEAD, TAIL = 4, 2
TRACKS = {"audio_mic": ("mic", "You"), "audio_system": ("system", "Them")}


def split_adts(data: bytes) -> list[tuple[int, int]]:
    """(offset, length) of each ADTS frame, header included."""
    out, i, n = [], 0, len(data)
    while i + 7 <= n:
        if data[i] != 0xFF or (data[i + 1] & 0xF0) != 0xF0:
            break
        length = ((data[i + 3] & 3) << 11) | (data[i + 4] << 3) | (data[i + 5] >> 5)
        if length < 7 or i + length > n:
            break
        out.append((i, length))
        i += length
    return out


def plan_windows(rows: list[dict], max_seconds: float = 28.0, max_gap: float = 3.0, pad: float = 0.2) -> list[dict]:
    """Groups live lines (call seconds) into decode windows of one language."""
    out: list[dict] = []
    for r in sorted(rows, key=lambda r: r["start_time"]):
        s, e, lang = float(r["start_time"]), float(r["end_time"]), r.get("language") or "en"
        w = out[-1] if out else None
        if w and w["language"] == lang and s - w["end"] <= max_gap and e - w["start"] <= max_seconds:
            w["end"] = max(w["end"], e)
            w["lines"] += 1
        else:
            out.append({"start": s, "end": e, "language": lang, "lines": 1})
    for w in out:
        w["start"], w["end"] = max(0.0, w["start"] - pad), w["end"] + pad
    return out


def _whole_words(segments: list[dict]) -> list[dict]:
    """Whisper can end a piece mid-word ("ret" | "ry"): a piece that does not start with a space continues the
    previous one. Pieces keep their own spacing here, so raw text is used (see WhisperServer.transcribe)."""
    out: list[dict] = []
    for s in segments:
        raw = s.get("raw", s["text"])
        if out and raw and not raw[0].isspace() and raw[0] not in ".,;:!?":
            out[-1] = {**out[-1], "text": out[-1]["text"] + raw.strip(), "end": s["end"]}
        else:
            out.append(dict(s))
    return out


class AfterCall:
    def __init__(self, svc):
        self.svc = svc
        self.last: dict | None = None

    async def _read_media(self, media_id: str) -> bytes:
        chunks, offset = [], 0
        while True:
            meta, data = await self.svc.store.request("media.read", {"id": media_id, "offset": offset}, timeout=60)
            chunks.append(data)
            offset += len(data)
            if len(data) < (16 << 20):
                return b"".join(chunks)

    async def decode_range(self, aac: bytes, frames: list[tuple[int, int]], k0: int, k1: int) -> array:
        """Track samples [k0*1024, k1*1024), decoded with a few frames of lead-in so the decoder has settled."""
        lo, hi = max(0, k0 - LEAD), min(len(frames), k1 + TAIL)
        start, end = frames[lo][0], frames[hi - 1][0] + frames[hi - 1][1]
        _, pcm = await self.svc.ios.request("audio.decode", {"format": "aac"}, aac[start:end], timeout=60)
        a = array("f")
        a.frombytes(pcm)
        skip = (k0 - lo) * FRAME
        return a[skip:skip + (k1 - k0) * FRAME]

    async def run(self, event_id: str, offsets: dict[str, float] | None = None) -> dict:
        t0 = time.monotonic()
        w = self.svc.whisper
        if w is None or not w.available:
            raise RuntimeError("Whisper is not running")
        store = self.svc.store
        media = (await store.call("store.query", {"table": "media", "where": {"event_id": event_id,
                                                                              "kind": list(TRACKS)}}))["rows"]
        primary = self.svc.settings.get("primary", "en")
        summary = {"event_id": event_id, "tracks": {}, "segments": 0}
        for m in media:
            track, speaker = TRACKS[m["kind"]]
            offset = (offsets or {}).get(track)
            if offset is None:
                meta = json.loads(m.get("metadata_json") or "{}")
                offset = meta.get("offset", 0.0)
            live = (await store.call("store.query", {"table": "transcript_segment", "where": {
                "event_id": event_id, "track": track, "engine": ["apple", "whisper"]}, "limit": 10000}))["rows"]
            old = (await store.call("store.query", {"table": "transcript_segment", "where": {
                "event_id": event_id, "track": track, "engine": "whisper-after"}, "limit": 10000}))["rows"]
            if old:
                await store.call("store.delete", {"table": "transcript_segment", "ids": [r["id"] for r in old]})
            if not live:
                continue
            aac = await self._read_media(m["id"])
            frames = split_adts(aac)
            if not frames:
                continue
            rows, translations, previous = [], [], None
            for win in plan_windows(live):
                ts, te = win["start"] - offset, win["end"] - offset
                k0 = max(0, int(ts * RATE // FRAME))
                k1 = min(len(frames), math.ceil(te * RATE / FRAME))
                if k1 - k0 < 4:
                    continue
                audio = await self.decode_range(aac, frames, k0, k1)
                lang = win["language"]
                prompt = self.svc.glossary_for(lang).whisper_prompt()
                if previous and previous[1] == lang:
                    prompt += (". " if prompt else "") + previous[0][-200:]
                r = await w.transcribe(audio, prompt, lang, live=False, timeout=120)
                base = k0 * FRAME / RATE + offset
                for n, s in enumerate(_whole_words(r["segments"])):
                    text = s["text"].strip()
                    if not text or T.is_non_speech(text):
                        continue
                    start = round(base + s["start"], 3)
                    rows.append({"id": str(uuid.uuid5(NS, f"{event_id}:{track}:{k0}:{n}")), "event_id": event_id,
                                 "start_time": start, "end_time": round(base + s["end"], 3), "text": text,
                                 "speaker": speaker, "is_final": 1, "created_at": time.time(), "track": track,
                                 "language": lang, "engine": "whisper-after"})
                if r["text"]:
                    previous = (r["text"], lang)
            for lang in {r["language"] for r in rows} - {primary}:
                mine = [r for r in rows if r["language"] == lang]
                out = await self.svc.translator.texts([r["text"] for r in mine], lang, primary)
                for r, t in zip(mine, out or []):
                    translations.append({"id": str(uuid.uuid5(NS, r["id"] + ">" + primary)), "segment_id": r["id"],
                                         "source_language": lang, "target_language": primary, "text": t,
                                         "engine": "apple-translation", "created_at": time.time()})
            for i in range(0, len(rows), 200):
                await store.call("store.put", {"table": "transcript_segment", "rows": rows[i:i + 200]}, timeout=60)
            for i in range(0, len(translations), 200):
                await store.call("store.put", {"table": "translation", "rows": translations[i:i + 200]}, timeout=60)
            summary["tracks"][track] = {"segments": len(rows), "translations": len(translations)}
            summary["segments"] += len(rows)
        await store.call("store.put", {"table": "event", "rows": [{"id": event_id, "processing_state": "transcribed"}]})
        summary["seconds"] = round(time.monotonic() - t0, 1)
        self.last = summary
        self.svc.publish("transcript.done", summary)
        return summary
