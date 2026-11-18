#!/usr/bin/env python3
"""Regenerates the spike's test audio (clean, noisy, dense, overlap) and reference timings
from script.tsv using macOS `say`, ffmpeg and sox. Run from this folder.

The WAV files are gitignored because they are reproducible and about 20 MB.
"""
import json, os, subprocess, wave

os.chdir(os.path.dirname(os.path.abspath(__file__)))
VOICES = {"You": "Samantha", "Them": "Rishi"}   # US English and Indian English
lines = [l.rstrip("\n").split("\t") for l in open("script.tsv")]
os.makedirs("parts", exist_ok=True)

for i, (speaker, text) in enumerate(lines):
    subprocess.run(["say", "-v", VOICES[speaker], "-r", "175", "-o", f"parts/{i:02d}.aiff", text], check=True)
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", f"parts/{i:02d}.aiff",
                    "-ar", "16000", "-ac", "1", f"parts/{i:02d}.wav"], check=True)

subprocess.run(["sox", "-n", "-r", "16000", "-c", "1", "parts/gap.wav", "trim", "0", "0.6"], check=True)
parts = [f"parts/{i:02d}.wav" for i in range(len(lines))]
durs = []
for p in parts:
    w = wave.open(p)
    durs.append(w.getnframes() / w.getframerate())


def reference(name, gap):
    """gap > 0: silence between turns; gap < 0 would be overlap, passed as negative seconds of overlap."""
    t, out = 0.0, []
    for (speaker, text), d in zip(lines, durs):
        out.append(dict(i=len(out), speaker=speaker, start=round(t, 2), end=round(t + d, 2), text=text))
        t += d + gap
    json.dump(out, open(name, "w"), indent=1)


# clean: 0.6 s of silence between turns
files = []
for p in parts:
    files += [p, "parts/gap.wav"]
subprocess.run(["sox"] + files + ["clean.wav"], check=True)
reference("reference.json", 0.6)

# noisy: phone-band filter plus pink noise
subprocess.run([
    "ffmpeg", "-y", "-loglevel", "error", "-i", "clean.wav", "-f", "lavfi",
    "-i", "anoisesrc=color=pink:amplitude=0.03:sample_rate=16000",
    "-filter_complex", "[0:a]highpass=f=200,lowpass=f=3400[a];[a][1:a]amix=inputs=2:duration=first:weights=1 0.6",
    "-ar", "16000", "-ac", "1", "noisy.wav"], check=True)

# dense: turns back to back, no silence
subprocess.run(["sox"] + parts + ["dense.wav"], check=True)
reference("reference-dense.json", 0.0)

# overlap: each turn starts 1.2 s before the previous one ends, mixed onto one channel
starts, t = [], 0.0
for d in durs:
    starts.append(t)
    t += d - 1.2
cmd = ["ffmpeg", "-y", "-loglevel", "error"]
for p in parts:
    cmd += ["-i", p]
graph = ";".join(f"[{i}:a]adelay={int(s * 1000)}:all=1[a{i}]" for i, s in enumerate(starts))
graph += ";" + "".join(f"[a{i}]" for i in range(len(parts))) + f"amix=inputs={len(parts)}:normalize=0[out]"
subprocess.run(cmd + ["-filter_complex", graph, "-map", "[out]", "-ar", "16000", "-ac", "1", "overlap.wav"], check=True)
reference("reference-overlap.json", -1.2)
print("done")
