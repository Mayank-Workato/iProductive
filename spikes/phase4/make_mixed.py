#!/usr/bin/env python3
"""make_mixed.py OUT_DIR: a synthetic call mixing English, French and German lines, made with macOS voices.

Writes mixed.wav (16 kHz mono) and reference.json ({i, language, start, end, text}) for `iparse bench`.
Synthetic speech: it checks language per line, translation and engine switching, not real-world accuracy.
"""
import json
import os
import subprocess
import sys
import tempfile
import wave

LINES = [
    ("en", "Eddy (English (US))", "Thanks for joining. Let's review the integration plan for the customer."),
    ("fr", "Eddy (French (France))", "Bonjour à tous. Nous devons finaliser le contrat avant vendredi."),
    ("fr", "Eddy (French (France))", "Le service juridique a déjà validé la nouvelle version du document."),
    ("en", "Eddy (English (US))", "Great. Can you send me the updated order form by Thursday?"),
    ("de", "Anna", "Guten Morgen. Die Integration läuft seit Montag stabil."),
    ("de", "Anna", "Wir brauchen noch die Freigabe vom Einkauf für die zweite Phase."),
    ("fr", "Eddy (French (France))", "Parfait, je vous envoie le bon de commande demain matin."),
    ("en", "Eddy (English (US))", "Perfect. I will draft the summary and share it with everyone today."),
]
GAP = 0.9

def main(out):
    os.makedirs(out, exist_ok=True)
    tmp = tempfile.mkdtemp()
    frames, ref, t = [], [], 0.0
    silence = b"\0\0" * int(16000 * GAP)
    for i, (lang, voice, text) in enumerate(LINES):
        path = os.path.join(tmp, f"{i}.wav")
        subprocess.run(["say", "-v", voice, "-o", path, "--data-format=LEI16@16000", text], check=True)
        with wave.open(path) as w:
            data = w.readframes(w.getnframes())
        dur = len(data) / 2 / 16000
        frames += [data, silence]
        ref.append({"i": i, "language": lang, "speaker": "You", "start": round(t, 2), "end": round(t + dur, 2), "text": text})
        t += dur + GAP
    with wave.open(os.path.join(out, "mixed.wav"), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
        w.writeframes(silence + b"".join(frames))
    for r in ref:
        r["start"] += GAP; r["end"] += GAP
    json.dump(ref, open(os.path.join(out, "reference.json"), "w"), ensure_ascii=False, indent=1)
    print(f"{len(LINES)} lines, {t + GAP:.1f} s -> {out}")

if __name__ == "__main__":
    main(sys.argv[1])
