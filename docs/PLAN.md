# PersonalCoach build plan

Native macOS app, local-only. Extends the MeetingCapture codebase.

## Architecture

```
Capture (mic + system audio, separate tracks)
   -> Streaming transcriber (partial/final segments, speaker = You/Them)
   -> Event bus -> Live window (2nd screen)
                -> Action-item extractor (local LLM, rolling)
                -> Coaching engine
                -> Unified SQLite store <- Slack ingest, Gmail ingest, Calendar
```

Stack: Swift/SwiftUI, ScreenCaptureKit, Apple Speech + whisper.cpp, SQLite (FTS5), MLX or Ollama.
Hardware: M4 Max, 36GB. Plan for large Whisper live plus a 14B-class LLM; 32B 4-bit is possible but tight.

## Status

- **Phase 0: done.** Logger, event bus, unified SQLite store (FTS5 search), legacy history import, coordinator dual-write. 445/445 tests pass.

- **Phase 1: hybrid transcriber built** (see [PHASE1-STREAMING.md](PHASE1-STREAMING.md)): off by default, tested end to end on a recorded call (1.0% WER vs 1.9% Apple-only); live mic/system-audio capture not yet exercised. 475 tests pass.

- **Phase 2: live window built** (`Sources/PersonalCoachLib/LiveDisplay/`): second-screen SwiftUI window (menu bar -> Live Transcript, Cmd-Shift-L), speaker colors (You blue, Them orange), dimmed italic partials revised in place, pause that freezes the screen with a "N new updates" banner, font size, clear, recording indicator with elapsed time, Settings toggle for live transcription. State rules are unit tested (486 tests); the layout was checked only via an offscreen render (`docs/live-window.png`). Not yet run in the real app, on a second monitor, or full screen; auto-opens when a recording starts (needs live transcription on; separate setting, default on; opens without taking focus from the call). Auto-open itself was only compile- and setting-tested, not seen opening.
- **Any app, meeting details, portability (2026-11-26):**
  - *Any call app:* detection now uses Core Audio's per-process microphone/speaker activity (macOS 14.2+), so Zoom, Amazon Chime, Google Meet in a browser, Teams, Slack, FaceTime, Webex and others start a recording. Browser and Safari helper processes are traced to their app; Siri's always-on mic and PersonalCoach itself are ignored; Settings → Detection lists apps seen with per-app switches. Recordings are labelled with the real app (no more "Microsoft Teams" for everything). Unit-tested with fake activity; the real lookup was checked with Safari playing audio. Not yet seen starting on a real Zoom/Meet/Chime call.
  - *Echo filter:* without headphones, "You" lines that repeat a "Them" line at the same time are withdrawn (window and database).
  - *Meeting details:* schema v2 adds app, time zone, scheduled start/end, calendar event id and meeting link to each event, and an `event_attendee` table (role, response, organizer) linked to `person` (matched by email). Attendees and the real title come from macOS Calendar (Google/Exchange accounts added there) when Calendar access is allowed; the event is matched by time and meeting link. Unit-tested, including upgrading an existing v1 database. Not yet run against a real calendar (needs the user's permission).
  - *Other Macs:* whisper.cpp, ggml and libomp are bundled in the app (`scripts/bundle-whisper.sh`); verified transcribing the test call in 3.1 s on the GPU with Homebrew blocked. The model downloads in-app (574 MB, size and SHA-256 checked). Settings → Setup shows what a Mac has. `scripts/package.sh` makes the zip; `docs/INSTALL.md` is the guide. Apple Silicon only; live transcription needs macOS 26.
- **Review and end-to-end check (2026-11-26):** three independent code reviews; confirmed defects fixed with regression tests (503 unit tests pass). The real app was driven end to end with a debug-only hook (`open build/PersonalCoach.app --args --pc-test-record 45`, add `--pc-test-quit-during` to quit mid-recording) while the test call played through the speakers.
  - Verified in the real app: mic and system-audio capture, live transcript on both tracks (all segments final), recording file finalized and playable, batch transcript after the call, Whisper starts and stops with the recording, quit during a recording finalizes first, orphaned whisper-server cleaned up at launch, elapsed timer, main window opens on record. Batch Whisper on the test call: 0.3% WER.
  - Biggest find: recordings had never been finalized (inherited from MeetingCapture). ScreenCaptureKit idle frames were appended to AVAssetWriter, which then failed; every MP4 lacked its index and post-processing silently skipped it.
  - Not verified: permission prompts and the menu bar icon from the user's side, Teams auto-detection, mic device switching, second monitor/full screen. Known limitation: without headphones the mic also hears the other side, so their words appear under "You" too (no echo cancellation).
  - App log: `~/Library/Logs/PersonalCoach/app.log`.
- **Phase 1 spike: done.** See [PHASE1-SPIKE.md](PHASE1-SPIKE.md). Recommendation: Apple SpeechAnalyzer for live text, Whisper q5 turbo + vocabulary prompt for the authoritative text, ~8B local LLM.
  Addendum: DictationTranscriber rejected (4.5% WER, 4 finals per call); Apple Foundation Models is a viable light extractor (4/5 recall, ~2 s). `WhisperTranscriber` binary lookup fixed (`whisper-cli`).

## Phases

| # | Phase | Done when |
|---|---|---|
| 0 | Foundations: event bus, logger, unified schema (Event, Message, TranscriptSegment, ActionItem, Person, CoachingNote), migrate old history | App builds, tests pass, old recordings still show |
| 1 | Streaming transcription: protocol with partial/final segments, separate mic/system tracks, Apple Speech + whisper.cpp sliding window, batch Whisper as accuracy pass | Live text within ~2s during a Teams call |
| 2 | Live display: second-screen SwiftUI window, speaker colors, pause, recording indicator | A real call runs with the window full-screen on the other monitor |
| 3 | Local action-item extraction: `LocalLLMService` behind the summarizer protocol, rolling cadence, structured items (owner, due, source, confidence, status, timestamp), accept/edit/dismiss | Items appear during the call and can be corrected in one click |
| 4 | Hotkeys and quick capture: global push-to-talk, clipboard, notifications (port of voice-to-text-mac) | Cmd+Shift+V dictation works in any app |
| 5 | Broader detection: Zoom, Meet, Slack huddles, Calendar signal, per-app toggles | Each app starts/stops capture automatically |
| 6 | Slack and Gmail ingestion: read-only OAuth, tokens in Keychain, unified timeline | A commitment in Slack and in email both appear in the item list |
| 7 | Cross-source intelligence: dedupe, two-way commitments, stale reminders, FTS search, local Q&A | Same task from three sources shows as one item |
| 8 | Coaching: talk ratio, fillers, pace, interruptions, question counts, WSS discovery coverage, live nudges, scorecard | Every call gets a scorecard |
| 9 | Follow-ups and sync: draft recaps (never auto-sent), optional Jira/Tasks/Calendar sync with confirm | Drafts appear after each meeting; nothing leaves without a click |
| 10 | Hardening: retention, per-source pause, redaction, audit log, encrypted store, crash recovery, signing | Runs all day without disrupting a call |

Estimate: 10-14 weeks for one person; Phases 0-3 give a useful tool in 4-6 weeks.

## First steps

1. Phase 0 foundations.
2. Phase 1 spike: compare Apple Speech vs whisper.cpp (large-v3-turbo) on live mic + system audio, and measure how large a local LLM can run alongside.

## Risks

- Live transcription accuracy/speed: dual backends plus accuracy pass.
- Local LLM quality: structured output, confidence scores, human confirmation.
- CPU/battery during calls: cadenced LLM calls, lighter mode.
- Teams title detection breaking on updates: configurable rules, fixture tests.
- Slack/Gmail app approval: personal OAuth apps first; check Workato policy before connecting work accounts.
- Consent/legal: visible indicator, easy pause, consent banner, employer policy.
