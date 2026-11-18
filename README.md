# PersonalCoach

A local-only macOS app that listens to your meetings, Slack and email, shows a live
transcript on a second screen, and turns it into action items and coaching.

**Status:** Phase 0 complete (445/445 tests pass). Next: Phase 1, streaming transcription.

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

## Phase 0 architecture

| Piece | File |
|---|---|
| Logger (os.Logger + memory sink, content marked private) | `Core/AppLogger.swift` |
| Typed event bus (closures, queues, `AsyncStream`) | `Core/EventBus.swift` |
| SQLite wrapper (system SQLite, transactions, WAL, foreign keys) | `Store/SQLiteDatabase.swift` |
| Versioned schema and migrator | `Store/Schema.swift` |
| Models: event, person, segment, message, action item, coaching note | `Store/UnifiedModels.swift` |
| Store with CRUD and full-text search | `Store/UnifiedStore.swift` |
| One-time import of old `recordings.json` history (read-only) | `Store/LegacyHistoryMigrator.swift` |

Data lives in `~/Library/Application Support/PersonalCoach/personalcoach.sqlite`.
During the transition `AppCoordinator` writes to both the old JSON history (which still drives the UI) and the new store.
The store is not yet encrypted at rest (Phase 10).
