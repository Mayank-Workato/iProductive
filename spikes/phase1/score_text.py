#!/usr/bin/env python3
"""score_text.py REFERENCE.json TEXT... : WER of plain-text transcripts, using analyze.py's normalization."""
import json, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from analyze import normalize, wer
ref = normalize(" ".join(l["text"] for l in json.load(open(sys.argv[1]))))
for path in sys.argv[2:]:
    hyp = normalize(open(path).read())
    print(f"{os.path.basename(path)}: WER {wer(ref, hyp) * 100:.1f}% ({len(ref)} ref words)")
