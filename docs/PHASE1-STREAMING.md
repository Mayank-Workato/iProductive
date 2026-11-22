# Phase 1: hybrid streaming transcriber

Live text from Apple `SpeechAnalyzer`, then each finished segment is re-decoded by Whisper and revised in place.
Rationale and measurements: [PHASE1-SPIKE.md](PHASE1-SPIKE.md).

## How it works

```
mic buffers ----> PCMConverter (16 kHz mono) --> HybridTranscriber "You"  --\
system audio ---> PCMConverter                --> HybridTranscriber "Them" ---> emit(StoredSegment)
                                                                                 -> EventBus.transcriptSegment
                                                                                 -> UnifiedStore.upsert (by id)
HybridTranscriber = LiveEngine (Apple) + AudioRing (last 120 s) + SegmentRefiner (whisper-server)
```

1. Partial results are published as `StoredSegment(isFinal: false)` under one stable id per segment.
2. When Apple finalizes a segment it is published again (still `isFinal: false` while Whisper is pending). Its audio
   is cut from the ring, padded 0.15 s each side, and sent to `whisper-server` with a prompt of the glossary plus the
   previous segment's text.
3. The reply is checked and then published with the same id and `isFinal: true`.
4. **Refinement is an upgrade, never a dependency.** With no Whisper installed, a failed request, a rejected reply or a
   refinement waiting more than 20 s, the Apple text is published as final.

Safety checks on a refinement (`RefinementGuard`, `OverlapTrimmer`):
- Rejected when empty, a tag such as `[BLANK_AUDIO]` / `(music)` / `♪`, or its word count is outside 0.5x-2x of Apple's.
- Words repeated from the end of the previous segment are dropped (live engine ranges are approximate, so padded audio
  can include them), unless Apple's own text for the segment also starts with them.

## Files (`Sources/PersonalCoachLib/Streaming/`)

| File | Role |
|---|---|
| `HybridTranscriber.swift` | Orchestrator: partial/final handling, refinement queue, fallbacks |
| `LiveEngine.swift` | `LiveEngine` protocol and `LiveUpdate` |
| `AppleLiveEngine.swift` | macOS 26 SpeechAnalyzer engine, glossary as `contextualStrings` |
| `SegmentRefiner.swift` | `SegmentRefiner`, `WhisperServerRefiner` (HTTP), `RefinementGuard`, `OverlapTrimmer` |
| `WhisperServerProcess.swift` | Starts `whisper-server` on a free 127.0.0.1 port |
| `LiveTranscriptionSession.swift` | One transcriber per track; `makeDefault` builds the production setup |
| `AudioRing.swift`, `PCMConverter.swift`, `WAVEncoder.swift`, `Glossary.swift` | Supporting pieces |

Wiring: `RecordingCoordinator.onLiveAudio` taps both audio tracks; `AppCoordinator` starts and stops the session and
publishes segments to the bus and the store. When a live transcript exists for a meeting, the batch transcript is
not stored a second time.

## Turning it on

It is **off by default** (`AppSettings.liveTranscription`, no UI toggle yet).

```bash
defaults write com.personalcoach.app settings.liveTranscription -bool true
```

- **Glossary:** `~/Library/Application Support/PersonalCoach/glossary.txt`, one term per line (`#` comments). Feeds both engines.
- **Whisper (optional):** `brew install whisper-cpp`, then put `ggml-large-v3-turbo-q5_0.bin` (574 MB, from
  `huggingface.co/ggerganov/whisper.cpp`) in `~/Library/Application Support/PersonalCoach/models/`, or point
  `PERSONALCOACH_WHISPER_MODEL` at it. Without it the app runs on Apple's live text alone.

## Results (one run, synthetic 112 s call, real engines, real time)

| | WER (spike normalization) |
|---|---|
| Apple live text only | 1.9% |
| Hybrid, Whisper revision without previous-text context | 1.3% |
| **Hybrid, with previous-text context (default)** | **1.0%** |

The spike's 0.3% (Whisper on whole pause-delimited utterances) is not reached: segments are Apple's finals, often
1-5 s, so Whisper has less context. Remaining errors are Whisper's own ("sales force", "invoice sink") and one
clipped trailing word before the context prompt was added. A wider pad (0.3 s each side) scored worse, but only on an earlier, cruder WER metric before the overlap trimmer existed, so 0.15 s is a default, not a tuned value.

Reproduce (needs the spike's audio and model, see PHASE1-SPIKE.md):

```bash
S=$PWD/spikes/phase1
PC_INTEGRATION_DUMP=/tmp PC_INTEGRATION_WAV=$S/audio/clean.wav PC_INTEGRATION_REF=$S/audio/reference.json \
PERSONALCOACH_WHISPER_MODEL=$S/models/ggml-large-v3-turbo-q5_0.bin swift run PersonalCoachTests
python3 $S/score_text.py $S/audio/reference.json /tmp/hybrid.txt /tmp/live.txt
```

## Not verified

- **Live capture.** Audio came from a file. The real microphone, ScreenCaptureKit system audio, the CMSampleBuffer
  conversion (`PCMConverter.pcmBuffer`) and the `onLiveAudio` wiring were compiled but never run. They need a person
  and macOS permissions.
- **Refinement delay** (live final to revised text) was not measured; Whisper's decode is ~0.4 s per segment in the spike.
- **Dense/overlapping speech** with this design, real (non-synthetic) voices, and CPU/battery over a full call.
- `AnalysisContext.contextualStrings` is set but its effect on Apple's accuracy was not isolated.
- The app has no live window yet (Phase 2); segments reach only the event bus and the store.

## Session-level check (added after the first report)

`PC_SESSION_MIC_WAV=a.wav PC_SESSION_SYS_WAV=b.wav swift run PersonalCoachTests` drives
`LiveTranscriptionSession.makeDefault` (it starts its own whisper-server, two Apple engines, glossary from
Application Support) with one file per track in real time. With clean.wav on the mic track and dense.wav on the
system track: server ready in 1.1 s, 30 "You" and 29 "Them" segments, all final, glossary terms spelled correctly.
This verifies server lifecycle and two-track wiring. It still does NOT cover the real microphone,
ScreenCaptureKit, the CMSampleBuffer conversion, or macOS permission flows; those need the app running with a person.
