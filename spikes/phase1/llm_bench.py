#!/usr/bin/env python3
"""Local-LLM action-item extraction benchmark against Ollama.

usage: llm_bench.py MODEL [--reps N] [--loop SECONDS INTERVAL]

Standalone: runs the extraction N times on the full test call and reports speed and recall.
Loop: repeats the extraction every INTERVAL seconds for SECONDS (used while Whisper is streaming
to see whether the two slow each other down).
"""
import json, sys, time, urllib.request, os

HERE = os.path.dirname(os.path.abspath(__file__))
REF = json.load(open(os.path.join(HERE, "audio", "reference.json")))
TRANSCRIPT = "\n".join(f"{l['speaker']}: {l['text']}" for l in REF)

# Ground truth: each action item, with words that should appear in a correct extraction.
TRUTH = {
    "Priya sends order form to procurement": [["order form"], ["priya", "procurement"]],
    "Daniel rotates API token (you follow up)": [["token"], ["daniel"]],
    "Send retry options summary": [["retry"]],
    "Draft training agenda": [["agenda"], ["training"]],
    "Solutions architect prepares MCP proposal": [["proposal"], ["architect", "mcp", "pricing"]],
}

SYSTEM = (
    "You extract action items from a meeting transcript. An action item is a commitment by a specific "
    "person to do something. Reply with JSON only: "
    '{"items":[{"text":"...","owner":"You|Them|<name>","due":"<date or null>"}]}. '
    '"You" is the user; "Them" is the other party. Do not invent items.'
)


def chat(model, transcript, think=False, num_ctx=8192):
    body = {
        "model": model, "stream": False, "format": "json", "think": think,
        "options": {"temperature": 0, "num_ctx": num_ctx},
        "messages": [{"role": "system", "content": SYSTEM},
                     {"role": "user", "content": "Transcript:\n" + transcript}],
    }
    req = urllib.request.Request("http://127.0.0.1:11434/api/chat", json.dumps(body).encode(),
                                 {"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=600) as r:
        out = json.load(r)
    out["_wall"] = time.time() - t0
    return out


def score(content):
    content = content.strip()
    if content.startswith("```"):
        content = content.split("\n", 1)[1].rsplit("```", 1)[0]
    try:
        items = json.loads(content).get("items", [])
    except Exception:
        return None, 0, 0
    blob = [json.dumps(i).lower() for i in items]
    found = 0
    for _, groups in TRUTH.items():
        if any(all(any(w in b for w in g) for g in groups) for b in blob):
            found += 1
    return len(items), found, len(TRUTH)


def report(model, out):
    n, found, total = score(out["message"]["content"])
    pe, pd = out.get("prompt_eval_count", 0), out.get("prompt_eval_duration", 1) / 1e9
    ec, ed = out.get("eval_count", 0), out.get("eval_duration", 1) / 1e9
    load = out.get("load_duration", 0) / 1e9
    valid = "valid JSON" if n is not None else "INVALID JSON"
    print(f"  wall {out['_wall']:.1f}s | load {load:.1f}s | prompt {pe} tok @ {pe / max(pd, 1e-6):.0f} tok/s | "
          f"output {ec} tok @ {ec / max(ed, 1e-6):.1f} tok/s | {valid}, items {n}, recall {found}/{total}")
    return out


def main():
    model = sys.argv[1]
    if "--loop" in sys.argv:
        i = sys.argv.index("--loop"); secs, interval = float(sys.argv[i + 1]), float(sys.argv[i + 2])
        end = time.time() + secs; k = 0
        while time.time() < end:
            t = time.time(); report(model, chat(model, TRANSCRIPT)); k += 1
            time.sleep(max(0, interval - (time.time() - t)))
        return
    reps = int(sys.argv[sys.argv.index("--reps") + 1]) if "--reps" in sys.argv else 3
    print(f"{model}: transcript {len(TRANSCRIPT.split())} words")
    for r in range(reps):
        print(f" run {r + 1}{' (includes model load)' if r == 0 else ''}")
        out = report(model, chat(model, TRANSCRIPT))
        if r == reps - 1:
            print("  sample output:", out["message"]["content"][:420].replace("\n", " "))


if __name__ == "__main__":
    main()
