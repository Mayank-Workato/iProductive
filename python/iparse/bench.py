"""End-to-end benchmark on a throwaway home: the real iOSService (Apple speech, AAC), iStore and iParse (Whisper).

    pc-python iparse bench --wav spikes/phase1/audio/clean.wav --ref spikes/phase1/audio/reference.json
        [--speed 1] [--translate-to fr] [--terms A,B] [--out DIR] [--ios .build/debug/iOSService]

Feeds the file into the "mic" track in real time, as a call. Writes live.txt (Apple's lines), hybrid.txt (after
Whisper's revision) and after.txt (after-call pass), scores them with spikes/phase1/score_text.py when a
reference is given, and prints refinement and translation delays. --translate-to makes iParse translate every
line into that language, to time translation on an English recording.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

from pc_common.channel import Client
from pc_common.paths import Paths

ROOT = Path(__file__).resolve().parents[2]


def _words(text: str) -> list[str]:
    import re
    t = text.lower().replace("-", " ").replace("’", "'")
    return [w for w in re.sub(r"[^\w' ]+", " ", t).split() if w]


def _align_errors(ref: list[tuple[str, str]], hyp: list[str]) -> dict[str, int]:
    """Word errors per language: one alignment over the whole call, each error charged to the language of the
    reference word it falls on (an inserted word to the reference word before it)."""
    n, m = len(ref), len(hyp)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1):
        d[i][0] = i
    for j in range(m + 1):
        d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (ref[i - 1][0] != hyp[j - 1]))
    errors: dict[str, int] = {}
    i, j = n, m
    while i or j:
        if i and j and d[i][j] == d[i - 1][j - 1] + (ref[i - 1][0] != hyp[j - 1]):
            if ref[i - 1][0] != hyp[j - 1]:
                errors[ref[i - 1][1]] = errors.get(ref[i - 1][1], 0) + 1
            i, j = i - 1, j - 1
        elif i and d[i][j] == d[i - 1][j] + 1:
            errors[ref[i - 1][1]] = errors.get(ref[i - 1][1], 0) + 1
            i -= 1
        else:
            lang = ref[max(0, i - 1)][1] if ref else "?"
            errors[lang] = errors.get(lang, 0) + 1
            j -= 1
    return errors


def score_lines(ref: list[dict], finals: list[dict], offset: float, translations: dict) -> dict:
    """Per-language WER (accents kept) and language accuracy.

    Apple may merge lines in different languages into one segment, so text is not matched line by line: the whole
    call is aligned once and each error is charged to the language of the reference word. A reference line's
    language is that of the final that overlaps it most in time on the track.
    """
    ref_words = [(w, r["language"]) for r in ref for w in _words(r["text"])]
    hyp_words = [w for f in finals for w in _words(f["text"])]
    errors = _align_errors(ref_words, hyp_words)
    counts: dict[str, int] = {}
    for _, lang in ref_words:
        counts[lang] = counts.get(lang, 0) + 1
    right = 0
    rows = []
    for r in ref:
        def overlap(f):
            return min(r["end"], f["end"] - offset) - max(r["start"], f["start"] - offset)
        best = max(finals, key=overlap, default=None)
        lang = best["language"] if best is not None and overlap(best) > 0 else None
        right += lang == r["language"]
        rows.append({"ref_language": r["language"], "language": lang, "ref": r["text"],
                     "text": best["text"] if lang else "",
                     "translation": translations.get(best["id"], "") if lang else ""})
    return {"language_accuracy": f"{right}/{len(ref)}",
            "wer": f"{sum(errors.values()) / max(1, len(ref_words)) * 100:.1f}% ({len(ref_words)} words)",
            "wer_by_language": {k: f"{errors.get(k, 0) / n * 100:.1f}% ({n} words)" for k, n in counts.items()},
            "lines": rows}


def _pct(xs, p):
    if not xs:
        return None
    s = sorted(xs)
    return round(s[min(len(s) - 1, int(len(s) * p / 100))], 3)


async def run(args) -> dict:
    from istore.service import IStoreService
    from .service import IParseService

    home = tempfile.mkdtemp(prefix="pcb")
    paths = Paths(home)
    out = Path(args.out or tempfile.mkdtemp(prefix="pcbench"))
    out.mkdir(parents=True, exist_ok=True)
    ios_bin = args.ios or str(ROOT / ".build/debug/iOSService")
    proc = subprocess.Popen([ios_bin, "--home", home], stderr=open(out / "iosservice.log", "w"))
    if args.terms:
        (Path(home) / "glossary.txt").write_text("\n".join(args.terms.split(",")) + "\n")
    store_svc, parse_svc = IStoreService(paths), IParseService(paths)
    try:
        await store_svc.start()
        if args.translate_to:
            parse_svc.settings.update({"primary": args.translate_to, "mirror": False})
        await parse_svc.start()
        ios, store, parse = Client("iosservice", paths), Client("istore", paths), Client("iparse", paths)
        for c in (ios, store, parse):
            for _ in range(100):
                try:
                    await c.connect(timeout=1)
                    break
                except Exception:  # noqa: BLE001
                    await asyncio.sleep(0.1)
        await store.call("store.setup", {"passphrase": "bench-" + uuid.uuid4().hex}, timeout=60)
        for _ in range(240):
            if parse_svc.whisper and parse_svc.whisper.available:
                break
            await asyncio.sleep(0.25)
        event_id = str(uuid.uuid4())
        started_ms = int(time.time() * 1000)
        await store.call("store.put", {"table": "event", "rows": [{
            "id": event_id, "kind": "meeting", "source_app": "Benchmark", "title": "Benchmark",
            "started_at": started_ms / 1000, "processing_state": "recording"}]})

        seen: dict[str, float] = {}          # segment id -> when its live_final / first final arrived
        apple: dict[str, str] = {}
        finals: dict[str, dict] = {}
        trans_delay: list[float] = []
        aac = bytearray()

        def on_transcript(b, p):
            if b.get("withdrawn"):
                finals.pop(b["id"], None)
                return
            if b["stage"] in ("live_final", "final") and b["id"] not in seen:
                seen[b["id"]] = time.monotonic()
                apple[b["id"]] = b["text"]
            if b["stage"] == "final":
                finals[b["id"]] = b

        def on_translation(b, p):
            if b["stage"] == "final" or b["segment_id"] not in last_tr:
                last_tr[b["segment_id"]] = b["text"]
            t = seen.get(b["segment_id"])
            if t is not None and b["stage"] in ("live_final", "final") and b["segment_id"] not in tr_done:
                tr_done.add(b["segment_id"])
                trans_delay.append(time.monotonic() - t)

        tr_done: set[str] = set()
        last_tr: dict[str, str] = {}
        done: list[dict] = []
        await parse.subscribe("transcript.done", lambda b, p: done.append(b))
        await parse.subscribe("transcript", on_transcript)
        await parse.subscribe("translation", on_translation)
        await ios.subscribe("audio.aac", lambda b, p: aac.extend(p) if b.get("track") == "mic" else None)
        await parse.call("call.begin", {"event_id": event_id, "started_ms": started_ms}, timeout=60)
        t0 = time.monotonic()
        fed = await ios.call("test.feed", {"track": "mic", "path": str(Path(args.wav).resolve()),
                                           "speed": args.speed, "aac": True}, timeout=3600)
        # The recording is stored before the call ends, as iCapture does, so the after-call pass finds it.
        await store.call("media.put", {"row": {"event_id": event_id, "kind": "audio_mic", "mime": "audio/aac",
                                               "wall_ms": started_ms, "original_name": "mic.aac"}}, bytes(aac))
        await asyncio.sleep(1.0)
        stats = await parse.call("call.end", timeout=300)
        for _ in range(3600):
            if done:
                break
            await asyncio.sleep(0.5)
        after = done[0] if done else None
        rows = (await store.call("store.query", {"table": "transcript_segment", "where": {
            "event_id": event_id}, "order_by": "start_time", "limit": 10000}))["rows"]

        ordered = sorted(finals.values(), key=lambda b: b["start"])
        (out / "live.txt").write_text("\n".join(apple[b["id"]] for b in ordered))
        (out / "hybrid.txt").write_text("\n".join(b["text"] for b in ordered))
        (out / "after.txt").write_text("\n".join(r["text"] for r in rows if r["engine"] == "whisper-after"))
        (out / "lines.json").write_text(json.dumps({"finals": ordered, "rows": rows}, indent=1))
        result = {"seconds_fed": fed["seconds"], "wall": round(time.monotonic() - t0, 1), "out": str(out),
                  "lines": len(ordered), "stored_live": sum(1 for r in rows if r["engine"] != "whisper-after"),
                  "after": after, "refine_p50": stats.get("refine_p50"), "refine_p95": stats.get("refine_p95"),
                  "translation_after_line_p50": _pct(trans_delay, 50), "translation_after_line_p95": _pct(trans_delay, 95),
                  "translations": len(trans_delay), "tracks": stats.get("tracks"), "notes": stats.get("notes")}
        ref = json.loads(Path(args.ref).read_text()) if args.ref else None
        if ref and "language" in ref[0]:
            result["per_line"] = score_lines(ref, ordered, (stats.get("offsets") or {}).get("mic", 0.0), last_tr)
        elif args.ref:
            score = subprocess.run([sys.executable, "-I", str(ROOT / "spikes/phase1/score_text.py"), args.ref,
                                    str(out / "live.txt"), str(out / "hybrid.txt"), str(out / "after.txt")],
                                   capture_output=True, text=True)
            result["wer"] = score.stdout.strip().splitlines()
        for c in (ios, store, parse):
            await c.close()
        return result
    finally:
        await parse_svc.on_stop()
        await parse_svc.server.close()
        await store_svc.on_stop()
        await store_svc.server.close()
        proc.terminate()
        proc.wait()


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="iparse bench")
    ap.add_argument("--wav", required=True)
    ap.add_argument("--ref")
    ap.add_argument("--speed", type=float, default=1.0)
    ap.add_argument("--translate-to")
    ap.add_argument("--out")
    ap.add_argument("--ios")
    ap.add_argument("--terms", default="Workato,NetSuite,Salesforce,MCP,Priya,Daniel,Acme",
                    help="glossary, comma-separated (default: the old app's benchmark terms)")
    args = ap.parse_args(argv)
    os.environ.setdefault("PC_LOG_STDERR", "0")
    print(json.dumps(asyncio.run(run(args)), indent=1))
    return 0
