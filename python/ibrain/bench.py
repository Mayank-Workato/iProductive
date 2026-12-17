"""Compares the chat models on the reference call, alone and beside Whisper.

    pc-python ibrain bench [--models qwen3.5-9b,gemma-4-12b] [--whisper] [--out FILE]

The reference call (spikes/phase1/audio/reference.json) is played into iBrain's live loop as fast as the model
answers, one cycle per 15 s of call time, exactly as during a call (same prompt, window and repeat rule). Each
model is scored on the action items a person would write down from that call, on answers that are valid JSON,
on time per cycle, and on memory. --whisper keeps whisper-server decoding the reference audio the whole time,
as during a call, and reports how much each slows the other. Runs on a throwaway folder; nothing is stored.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import statistics
import sys
import tempfile
import time
import wave
from array import array
from pathlib import Path

from . import llm, prompts
from .live import LiveCall, owner_key, said_before, similar

ROOT = Path(__file__).resolve().parents[2]
REF = ROOT / "spikes/phase1/audio/reference.json"
WAV = ROOT / "spikes/phase1/audio/clean.wav"

# What a person would note from the reference call: (owner, what, due as said).
EXPECTED = [
    ("Priya", "send the updated order form to procurement", "Thursday"),
    ("me", "follow up with Daniel about the token rotation", "today"),
    ("Daniel", "rotate the API token and share the new credentials", "Wednesday"),
    ("me", "send a summary of retry options", "next week"),
    ("me", "draft the training agenda and share it", "Monday"),
    ("me", "ask the solutions architect for an MCP server proposal with pricing", "next call"),
]
QUESTION = "process to add an MCP server for the support team"


def read_wav(path: Path) -> array:
    with wave.open(str(path)) as w:
        assert w.getsampwidth() == 2 and w.getnchannels() == 1, "16-bit mono expected"
        raw = array("h", w.readframes(w.getnframes()))
    return array("f", (x / 32768.0 for x in raw))


def matched(found: list[dict]) -> list[bool]:
    out = []
    for owner, what, _ in EXPECTED:
        out.append(any(similar(f["text"], what, 0.3) for f in found))
    return out


async def run_model(key: str, base: Path, lines: list[dict], whisper=None, embedder=None) -> dict:
    server = llm.LlamaServer(base, "chat", key)
    t0 = time.monotonic()
    if not await server.start(ready_timeout=300):
        return {"model": key, "error": server.error}
    load_s = time.monotonic() - t0
    # Warm the prompt cache once, as the model would be by the first real cycle.
    await server.chat([{"role": "user", "content": "Say ok."}], max_tokens=4)
    call = LiveCall("bench", started_ms=0, title="Acme renewal and migration")
    meeting = {"title": "Acme renewal and migration", "attendees": ["Priya Shah", "Daniel Ortiz"]}
    found, questions, cycles, bad = [], [], [], 0
    stop_whisper = asyncio.Event()
    wtimes: list[float] = []
    wtask = asyncio.create_task(_whisper_loop(whisper, stop_whisper, wtimes)) if whisper else None
    next_cut = 15.0
    pending = list(lines)
    peak_mb = 0.0
    while pending:
        while pending and pending[0]["start"] < next_cut:
            x = pending.pop(0)
            call.add({"id": str(x["i"]), "stage": "final", "text": x["text"], "start": x["start"], "end": x["end"],
                      "track": "mic" if x["speaker"] == "You" else "system",
                      "speaker": None if x["speaker"] == "You" else "Priya Shah", "wall_ms": int(x["start"] * 1000)})
        next_cut += 15.0
        if not call.has_new():
            continue
        window, new_from = call.window(180)
        msgs = prompts.live_messages("Sam", meeting, window, new_from, [], [t for _, t in call.sent])
        t1 = time.monotonic()
        try:
            ans, info = await server.chat_json(msgs, prompts.LIVE_SCHEMA, max_tokens=600)
        except llm.ModelError as e:
            bad += 1
            cycles.append({"seconds": round(time.monotonic() - t1, 2), "error": str(e)[:200]})
            call.mark_covered(window)
            continue
        call.mark_covered(window)
        for a in ans.get("action_items") or []:
            if not a.get("text") or call.is_repeat(a["text"]):
                continue
            if embedder is not None:
                vec = (await embedder.embed(["title: none | text: " + a["text"]]))[0]
                ok = owner_key(a.get("owner", ""), a.get("direction", ""))
                if said_before(vec, "action_item", ok, call.sent_vecs):
                    continue
                call.sent_vecs.append({"kind": "action_item", "owner": ok, "vec": vec})
            call.sent.append(("action_item", a["text"]))
            found.append(a)
        for q in ans.get("questions") or []:
            questions.append(q)
        cycles.append({"seconds": info["seconds"], "tokens": info["tokens"], "prompt_tokens": info["prompt_tokens"],
                       "tokens_per_s": info["tokens_per_s"]})
        if server.proc:
            peak_mb = max(peak_mb, llm.rss_mb(server.proc.pid) or 0)
    stop_whisper.set()
    if wtask:
        await wtask
    server.stop()
    secs = [c["seconds"] for c in cycles if "error" not in c]
    hits = matched(found)
    return {
        "model": key, "load_s": round(load_s, 1), "cycles": len(cycles), "json_failures": bad,
        "cycle_s_p50": round(statistics.median(secs), 2) if secs else None,
        "cycle_s_max": round(max(secs), 2) if secs else None,
        "tokens_per_s": round(statistics.median([c["tokens_per_s"] for c in cycles if c.get("tokens_per_s")]), 1)
        if any(c.get("tokens_per_s") for c in cycles) else None,
        "memory_mb": peak_mb, "action_items_found": len(found),
        "expected_matched": sum(hits), "expected": len(EXPECTED),
        "missed": [EXPECTED[i][1] for i, h in enumerate(hits) if not h],
        "extra": [f["text"] for f in found if not any(similar(f["text"], w, 0.3) for _, w, _ in EXPECTED)],
        "question_found": any(similar(q.get("question", ""), QUESTION, 0.25) for q in questions),
        "search_phrases": [q.get("search") for q in questions],
        "items": found,
        "whisper_decode_s_p50": round(statistics.median(wtimes), 2) if wtimes else None,
    }


async def _whisper_loop(whisper, stop: asyncio.Event, times: list[float]) -> None:
    samples = read_wav(WAV)
    clip = samples[: 16000 * 8]
    while not stop.is_set():
        t = time.monotonic()
        await whisper.transcribe(clip, live=True)
        times.append(time.monotonic() - t)


async def whisper_alone(whisper, n: int = 6) -> float:
    clip = read_wav(WAV)[: 16000 * 8]
    times = []
    for _ in range(n):
        t = time.monotonic()
        await whisper.transcribe(clip, live=True)
        times.append(time.monotonic() - t)
    return round(statistics.median(times[1:]), 2)


async def main_async(a) -> dict:
    lines = json.loads(REF.read_text())
    base = Path(tempfile.mkdtemp(prefix="pcbench", dir="/tmp"))
    whisper = None
    report: dict = {"reference": str(REF.relative_to(ROOT)), "lines": len(lines), "results": []}
    if a.whisper:
        from iparse.whisper import WhisperServer
        whisper = WhisperServer(base)
        if not await whisper.start():
            sys.exit(f"whisper-server: {whisper.error}")
        report["whisper_alone_s_p50"] = await whisper_alone(whisper)
    embedder = llm.LlamaServer(base, "embed", "embeddinggemma-2")
    if not embedder.installed():
        embedder = None
    try:
        for key in a.models.split(","):
            if not llm.model_file(base, llm.CHAT_MODELS[key]["file"]).exists():
                report["results"].append({"model": key, "error": "not downloaded"})
                continue
            r = await run_model(key, base, lines, whisper, embedder)
            report["results"].append(r)
            print(json.dumps({k: v for k, v in r.items() if k != "items"}, indent=1), flush=True)
    finally:
        if whisper:
            whisper.stop()
        if embedder:
            embedder.stop()
    return report


def main(argv=None):
    ap = argparse.ArgumentParser(prog="ibrain bench")
    ap.add_argument("--models", default=",".join(llm.CHAT_MODELS))
    ap.add_argument("--whisper", action="store_true", help="decode audio with whisper-server at the same time")
    ap.add_argument("--out", help="write the full report (JSON) here")
    a = ap.parse_args(argv)
    report = asyncio.run(main_async(a))
    if a.out:
        Path(a.out).write_text(json.dumps(report, indent=2))
