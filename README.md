# PersonalCoach

A local-only macOS app that listens to your meetings, Slack and email, shows a live
transcript on a second screen, and turns it into action items and coaching.

**Status:** Phase 0. Forked from MeetingCapture; renamed and building (372/372 tests pass).

- Native Swift/SwiftUI, macOS 14+, Apple Silicon (target: M4 Max, 36GB)
- 100% on-device processing: Whisper/Apple Speech + a local LLM (MLX or Ollama)
- Network use is limited to read-only Slack/Gmail ingestion with your own OAuth tokens

See [docs/PLAN.md](docs/PLAN.md) for the build plan.

## Build and test

```bash
swift build
swift run PersonalCoachTests
./scripts/build-app.sh
```

## Origin

| Source | What was brought in |
|---|---|
| MeetingCapture | Whole codebase: detection, capture, transcription, summarizer, storage, menu bar, permissions, signing scripts |
| voice-to-text-mac | Reference only, in `docs/reference/voice-to-text-mac/` (global hotkey + clipboard idea; to be rewritten in Swift) |
| action-item-tracker | Nothing. The folder was empty |

The old `ClaudeSummarizer` calls the Claude API and must be replaced by a local LLM service (Phase 3).
