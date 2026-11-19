#!/usr/bin/env python3
"""Scores results/fm.jsonl (from `spike fm`) with the same ground truth as llm_bench.py."""
import json, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from llm_bench import score
path = sys.argv[1] if len(sys.argv) > 1 else "results/fm.jsonl"
for line in open(path):
    r = json.loads(line)
    if "error" in r:
        print(f"{r['variant']:7} rep {r['rep']}: ERROR {r['error'][:200]}"); continue
    n, found, total = score(r["content"])
    status = "valid JSON" if n is not None else "INVALID JSON"
    print(f"{r['variant']:7} rep {r['rep']}: {r['wall']:.1f}s | {status}, items {n}, recall {found}/{total}")
    if r["rep"] == 0:
        print("   ", r["content"][:700].replace("\n", " "))
