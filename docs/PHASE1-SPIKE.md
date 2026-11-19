# Phase 1 spike: streaming transcription and LLM headroom

Machine: MacBook Pro, Apple M4 Max, 36 GB, macOS 26.6. Everything ran on-device.
Code and raw results: `spikes/phase1/` (harness, `analyze.py`, `llm_bench.py`, `results/*.jsonl`).

## What was tested

A 112-second, two-speaker call (US English "You", Indian English "Them") with 311 words, 5 real action
items, and domain terms (Workato, NetSuite, Salesforce, MCP, names, dates). Audio was fed in real time in
100 ms chunks. Four variants: **clean**, **noisy** (phone-band filter plus pink noise), **dense** (turns back
to back, no pauses) and **overlap** (each turn interrupts the previous one by 1.2 s, mixed on one channel).

Backends:
- **Apple** `SpeechAnalyzer` / `SpeechTranscriber` (macOS 26), volatile results on, `en_US` model already installed.
- **Whisper** large-v3-turbo via `whisper-server` (whisper.cpp 1.8.4, Metal), model kept loaded. Energy VAD cuts
  utterances at 0.5 s of silence (25 s cap); the open utterance is re-decoded every 2 s as a partial, once more
  as a final. The server stands in for linking libwhisper in the app; compute is the same.

## Results

WER is word error rate against the script (digits and ordinals normalized). "Word lag" is when a word appeared on
screen minus when it was spoken (spoken time estimated by spreading a sentence's words evenly over its duration).

| Run | WER | Key-term recall | Median word lag | Memory | Notes |
|---|---|---|---|---|---|
| Apple, clean | 1.9% | 89% | 2.25 s | ~180 MB | Misses "Workato" ("Wercado"), "Salesforce" |
| Apple, noisy | 2.9% | 89% | 2.26 s | ~170 MB | |
| Apple, dense | 1.9% | 89% | 2.12 s | ~170 MB | Handles continuous speech without changes |
| Apple, overlap | 12.5% | 84% | 2.58 s | ~160 MB | |
| Whisper q5 turbo, clean | 1.3% | 89% | 1.20 s | ~780 MB | Sentence final ~0.8 s after speaker stops |
| Whisper q5 turbo, noisy | 1.3% | 89% | 1.21 s | ~700 MB | |
| **Whisper q5 turbo + vocabulary prompt, clean** | **0.3%** | **100%** | **1.19 s** | ~710 MB | Same "Wercado" error fixed by prompt |
| Whisper full turbo + prompt, clean | 0.3% | 100% | 1.18 s | ~1.85 GB | No gain over q5, 2.6x the memory |
| Whisper q5 turbo, dense | 2.6% | 95% | 1.50 s (small sample) | ~750 MB | **Finals arrive up to ~18 s late** |
| Whisper q5 turbo, overlap | 8.4% | 89% | 2.17 s | ~735 MB | Finals up to ~19 s late |

Whisper inference: median 0.36 s for a ~7 s utterance (real-time factor 0.07), so there is large headroom.

### LLM headroom (action-item extraction on the full 326-word transcript, Ollama)

| Model | Size in RAM | Speed alone | Per extraction | Recall (5 true items) | Whisper word lag while it runs | Free memory |
|---|---|---|---|---|---|---|
| gemma4 (8B, Q4) | ~10 GB | 74 tok/s | ~4 s (4.5 s concurrent) | 4/5 | 1.22 s (no change) | ~50% |
| qwen3:32b (Q4) | ~22 GB | 17 tok/s | ~12 s (18.5 s concurrent) | 5/5 | 1.56 s (+0.37 s) | **~11%** |
| llama3.1:70b (Q4) | 42 GB | not run | | | | does not fit in 36 GB |

Both models produced duplicate items (the same task as "Priya" and as "Them"). qwen3:32b invented a year for
dates that had none in the transcript.

## Addendum: Apple's other on-device models

Same machine, same 112 s clean call. Raw results: `results/dictation-clean.jsonl`, `results/fm.jsonl`.

### DictationTranscriber (macOS 26, en_US) vs SpeechTranscriber

| Run | WER | Key-term recall | First text after speech starts | Final after speech ends | Peak RSS |
|---|---|---|---|---|---|
| SpeechTranscriber (re-run) | 1.9% | 89% | 3.6 s | 3.5 s (13 finals) | 172 MB |
| DictationTranscriber | 4.5% | 84% | **0.8 s** | **16 s (only 4 finals)** | 279 MB |

- Dictation shows text sooner, but it finalizes only a handful of times per call, so there are no usable segment
  boundaries for `StoredSegment.isFinal`. It also returns no punctuation or capitalisation, and mis-hears more of the
  domain terms ("Workato" became "cattle"; "NetSuite" and "Priya" were also missed).
- The SpeechTranscriber re-run reproduced the first run (1.9% WER, 2.25 s median word lag), which is the only repeat
  measurement in this spike.
- Verdict: not a replacement for SpeechTranscriber. Its only advantage is quicker first text.

### Apple Foundation Models (on-device system LLM) vs Ollama, action-item extraction

Same transcript and ground truth as `llm_bench.py`, temperature 0, 3 runs each (`fm_score.py`).

| Model | Per extraction | Items returned | Recall (5 true items) | Notes |
|---|---|---|---|---|
| Foundation Models, free-text JSON | 2.4 s | 6 | 3/5 | Echoed the schema placeholder "You\|Them" as an owner |
| Foundation Models, guided schema | 2.2 s | 5 | 4/5 | Always valid; no duplicates |
| gemma4 8B (Ollama) | ~4 s | | 4/5 | 74 tok/s, ~10 GB |
| qwen3:32b (Ollama) | ~12 s | | 5/5 | ~22 GB |

- Guided generation matched gemma4's recall in about half the time, with no model download and no server.
- The recall metric is a keyword match; it does not check the owner. Reading the output, owners were wrong in places
  (for example the order form assigned to "You" when the other party sends it), so this is not a quality tie.
- The guided run missed the "draft a training agenda" item (it has the training session but not the agenda), and
  the "Daniel rotates the token" item was assigned to "Them". No run invented a year, unlike qwen3:32b.
- Free-text output was identical across the 3 runs; guided output varied slightly between runs even at
  temperature 0 (recall stayed 4/5).
- Only one transcript was tested, so treat this as a signal, not a ranking.
- `@Generable` does not compile with the Command Line Tools toolchain (the macro plugin ships with Xcode), so
  the harness builds the schema at runtime (`DynamicGenerationSchema`). A real app build under Xcode could use the macro.

## Conclusions

1. **Whisper is the more accurate and responsive engine** on speech with pauses: lower WER, ~1 s less lag, and a
   sentence is final ~0.8 s after the speaker stops (Apple: 2.4-3.5 s).
2. **Vocabulary biasing matters more than model choice.** Whisper's initial prompt took WER from 1.3% to 0.3% and
   fixed every product/name term. Apple missed the same terms and needs `AnalysisContext.contextualStrings`
   (not tested yet).
3. **Quantized turbo (q5_0) is enough.** Same accuracy and speed as the full model at a third of the memory.
4. **My VAD-per-utterance Whisper strategy fails on continuous speech.** With no pauses, utterances run to the
   25 s cap and finals arrive far too late. Apple does not have this problem.
5. **Overlapping speech on one channel hurts both engines** (8-12% WER). In the real app, mic and system audio are
   separate tracks, so most "You" versus "Them" overlap is separable. This was not measured.
6. **A ~8B LLM runs next to live transcription for free.** A 32B model works, but slows Whisper, takes ~18 s per
   extraction and leaves ~11% memory free, which a real work session (Teams, browser) would likely push into swap.

## Recommendation

**Hybrid transcription, 8B LLM by default.**
- **Live text:** Apple `SpeechAnalyzer` volatile results for the on-screen text. No server, ~180 MB, robust to
  continuous speech, ~2 s lag.
- **Authoritative text:** after each segment ends (silence, speaker turn, or a 10-12 s cap), re-decode that audio
  with Whisper q5 turbo plus a vocabulary prompt and revise the stored segment in place (`isFinal`). This gives
  the 0.3% WER text to the action-item extractor and the archive.
- **Vocabulary:** a user-editable glossary (customers, products, teammates) feeds both the Whisper prompt and
  Apple's contextual strings.
- **LLM:** a ~8B model (gemma4 here) for live extraction, cadenced every 30-60 s on a rolling window. Offer a
  32B model only as an opt-in "after the meeting" pass, not while a call is live.
- **Dedupe items** across speakers/sources before showing them (both models duplicated).

The Phase 0 schema already supports this: `StoredSegment` has `isFinal`, partials are revised in place, and
`AppEvent.transcriptSegment` carries them.

## Caveats (read before trusting the numbers)

- **Synthetic speech.** Text-to-speech is cleaner and more regular than real people. Real WER will be higher
  for both engines, and the Whisper/Apple gap may differ.
- **The vocabulary prompt contained the exact terms the test scores.** That is how a real glossary would be used,
  but the 100% recall is optimistic for terms not in the glossary.
- **No live capture.** Audio was fed from files. Live microphone and ScreenCaptureKit system audio, and the
  mic-versus-system separation, were not exercised. They need a person and macOS permissions.
- **One run per condition**, one machine, no repeats, so small differences (for example 1.2 s vs 1.5 s lag) are
  not significant. Word-lag sample sizes are small for Apple and for the dense/overlap runs.
- **Memory** is process RSS and excludes GPU/unified-memory use by Metal; the free-memory percentage is
  system-wide and is the better signal.
- **Action-item recall** is a keyword match against five known items, not a judgment of correctness.
- The energy VAD is simple. A real VAD (Silero, which `whisper-vad-speech-segments` provides) would do better.

## Found along the way

- `WhisperTranscriber` (inherited from MeetingCapture) looks for a binary called `whisper-cpp`, but Homebrew's
  whisper.cpp 1.8.4 installs `whisper-cli`. Whisper has therefore probably never run in the batch pipeline; it
  silently fell back to Apple Speech. **Fixed:** the lookup now tries `whisper-cli` first, then `whisper-cpp`.
- `gemma4` reports audio capability. Worth a look later as a one-model option, untested here.

## Reproduce

```bash
cd spikes/phase1
python3 audio/make_audio.py          # needs macOS say, ffmpeg, sox
swift build
whisper-server -m models/ggml-large-v3-turbo-q5_0.bin --host 127.0.0.1 --port 8089 -t 8 -l en &
./run.sh apple   "$PWD/audio/clean.wav" apple-clean
./run.sh whisper "$PWD/audio/clean.wav" whisper-clean --server http://127.0.0.1:8089 --prompt "Workato, NetSuite, ..."
REF=reference-dense.json ./run.sh apple "$PWD/audio/dense.wav" apple-dense
python3 llm_bench.py gemma4 --reps 3
```

Models (`spikes/phase1/models/`, 2.1 GB) are gitignored. They came from
`huggingface.co/ggerganov/whisper.cpp` (`ggml-large-v3-turbo.bin`, `ggml-large-v3-turbo-q5_0.bin`).
