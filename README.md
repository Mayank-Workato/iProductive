# PersonalCoach

A local-only meeting and inbox assistant for one person on one Mac. It records your calls and shows a live transcript in English, French and German, with a translation beside each line. It reads your Slack, Gmail, Google Calendar and Zoom through your MCP servers. While you talk, it suggests action items, reminders and answers. After each call it writes notes, coaching scorecards and draft follow-ups, and it sends nothing until you approve.

- **Everything runs on the Mac.** Speech, translation and the AI model are local; there are no cloud models.
- **Everything is encrypted.** All stored data is protected by your passphrase, with a recovery key as backup.
- **Very little leaves the Mac.** Only search phrases sent to your knowledge servers, and drafts you approved, ever leave, and each one is logged.
- **The app never sends a message.** It creates drafts; you send them yourself.

> **Status (Dec 18, 2026):** all eleven phases are built and tested on test folders: **87% built** by the build inventory below. 546 Swift and 176 Python tests pass. An installer zip for the new app is built. What is left needs you: a passphrase, macOS permissions, sign-ins to your servers, and a real call. Until you switch over, the old single app (see [Repository layout](#repository-layout)) is still the one in daily use.

![Live window during a call: each line with its speaker and language, the translation beside it, and suggestions on the right](docs/images/live.png)

## Contents

- [Architecture](#architecture)
- [Outcomes by phase](#outcomes-by-phase)
- [Build progress by app](#build-progress-by-app)
- [The app](#the-app)
- [Privacy and security](#privacy-and-security)
- [Build, test and run](#build-test-and-run)
- [Switching over from the old app](#switching-over-from-the-old-app)
- [Not yet verified and open points](#not-yet-verified-and-open-points)
- [Repository layout](#repository-layout)
- [Documentation](#documentation)

## Architecture

![PersonalCoach as six apps on one Mac over iOSService](docs/architecture.svg)

Six apps cooperate on one Mac, on top of one macOS layer. They ship together in one signed bundle (`build/next/PersonalCoach.app`).

| App | Language | What it does | Only it holds |
|---|---|---|---|
| **iOSService** | Swift | Every call into macOS: mic and system audio, screenshots, call activity and window titles, Accessibility (captions, speaker names, meeting chat), Apple speech, Vision OCR, translation, the dictation hotkey and typing, notifications | Every macOS permission |
| **iCapture** | Python | Spots calls in Zoom, Teams, Meet, Chime, Slack huddles and Webex. Records two tracks: You and Them. Takes a screenshot every 10 s and marks repeats. Puts captions and names on the timeline | — |
| **iParse** | Python | Detects the language of each line (EN, FR, DE). Live and after-call transcription, translation both ways, screen text, dictation. Decides how fast text reaches the screen | The Whisper helper process |
| **iStore** | Python | The only reader and writer of the database and media files. Full-text and vector search, encryption, backups, redaction, export | The encryption key, once unlocked |
| **iConnect** | Python | MCP client for your servers (Gmail, Slack, Google Calendar, Zoom, knowledge). Reads on a schedule, runs knowledge searches for iBrain, and creates drafts you approved | Internet access and server sign-ins |
| **iBrain** | Python | Suggestions every 15 s, meeting and name matching, who said what, notes, briefs, digests, coaching, and proposing drafts | The local AI model helper process |
| **iShow** | Swift | The app you see: live window, Home, approvals, unlock, Settings, Setup, and the health of every app | — |

**How the apps fit together**
- **Talking between apps:** a small framed protocol, a JSON header plus a binary payload, over Unix sockets in a folder only you can read. Each connection's user is checked. It carries requests, answers, and subscriptions for live streams (audio, text, suggestions). Channel round trip is 0.13 ms p95. See [contracts/README.md](contracts/README.md).
- **Running:** launchd keeps the background apps running when iShow is closed. iShow registers them when you press **Start at login**.
- **Models:** Whisper (`whisper-server`) and the AI model (`llama-server`, llama.cpp with Metal) run as helper processes and use the GPU directly. Apple speech, OCR and translation go through iOSService.
- **Time:** UTC milliseconds from the system clock, with a monotonic counter, so a clock change mid-call can't reorder lines.
- **What leaves the Mac:** only through iConnect. That means search phrases for knowledge answers, and drafts you approved. Each one is logged first.

The interactive version of the diagram, with build progress per app, is [docs/architecture-i-apps.html](docs/architecture-i-apps.html).

## Outcomes by phase

| # | Phase | Apps | Outcome | Key result |
|---|---|---|---|---|
| 1 | Foundations | all | Built and measured | Channel round trip 0.13 ms p95 (target 5 ms); audio Swift→Python 0.74 ms p95 (target 50 ms); the bundle runs without Homebrew |
| 2 | Encrypted store | iStore | Built and tested | Today's data imported in a dry run: 6 meetings and 12 recordings (222 MB) byte for byte; backup restores into an empty folder |
| 3 | Capture moves out | iOSService, iCapture | Built, tested with a stand-in | Two tracks, screenshots with repeats marked, captions with names; first real call still to come |
| 4 | Three languages and translation | iParse, iOSService | Built and measured | English 1.0% WER live (target 1.5%), 0.3% after the call; language right on 8 of 8 mixed-language lines; translation 0.5 s after a line |
| 5 | Switch-over | iShow | Built and tested | Live window, unlock and recovery key, Setup and Settings work end to end on a test folder; the switch itself is yours |
| 6 | Mail, Slack, calendar, Zoom | iConnect, iStore | Built, tested with stand-ins | OAuth and key sign-in, Slack/Gmail/Calendar/Zoom readers; waiting on your first sign-in |
| 7 | Live suggestions | iBrain, iShow, iConnect | Built and measured | Qwen3.5-9B found 6 of 6 action items, no bad answers, 7.7 s per 15 s cycle beside Whisper |
| 8 | Who said what | iParse, iBrain, iStore | Built, installed and tested with real models | Three voices told apart in 47 s of audio in 1.6 s; lines named by voice in a later call with no captions |
| 9 | Home and cross-source intelligence | iShow, iBrain | Built and tested | Notes, one item for the same task across call, Slack and email, briefs, morning digest, search and Q&A |
| 10 | Coaching | iBrain, iShow | Built and tested | Talk metrics in three languages, 20 WSS areas each backed by a quote, the 7-dimension rubric, live nudges |
| 11 | Follow-ups and hardening | all | Built and tested | Drafts created only after approval (never sent), redaction, export, a log of what left the Mac |

"Tested" means automated tests on test folders, with stand-ins for call apps, MCP servers and recorded audio. "Measured" means numbers taken on this Mac (M4 Max, 36 GB) with recorded audio. Nothing has run on a real call with the new apps yet: iOSService still needs its macOS permissions.

### 1. Foundations
- **Built:** the channel in Swift (`Sources/PCChannel`) and Python (`python/pc_common`), both tested against shared fixtures. A bundled CPython 3.14.10 runtime with `cryptography` and SQLite3 Multiple Ciphers compiled into `pysqlite3`, every native file signed with the local certificate. launchd agents and a health view.
- **Measured:**
  - Channel round trip p95: 0.14 ms Swift↔Swift and 0.13 ms Python→Swift (target 5 ms).
  - Audio from Swift to Python: 0.74 ms p95 (target 50 ms).
  - The bundle runs all six services with `/opt/homebrew` and `/usr/local` blocked, and its encryption self-check passes.
- **Not yet checked:** starting at login. It needs you to press **Start at login**.

### 2. Encrypted store (iStore)
- **Built:**
  - SQLCipher-format database (SQLite3 Multiple Ciphers). Media files in 1 MiB AES-GCM chunks, so playback can seek.
  - The data key is wrapped by your passphrase (Argon2id, 1 GiB, about 0.5 s) and by a recovery key shown once.
  - Writes made while locked go to a sealed spool and are moved in after unlock.
  - FTS5 full-text search and vector search. Schema migrations, now at version 6.
  - Encrypted backups to a local folder, newest 30 kept.
- **Tested:**
  - A dry run on today's real data, into a throwaway store: all 6 meetings, 7 transcript lines and 12 recording files (222 MB), byte for byte.
  - Backup and restore into an empty folder.
- **Left for you:** your real store is created when you set your passphrase in iShow.

### 3. Capture moves out (iOSService, iCapture)
- **iOSService:**
  - Call activity per app.
  - Both audio tracks: 16 kHz for the speech engines, and AAC at 32 kbit/s for storage, about 14 MB per track per hour.
  - Window lists and screenshots with a 256-bit fingerprint.
  - The Accessibility reader, which also switches on Chrome's web content for Meet.
  - Calendar, permissions and notifications.
- **iCapture:**
  - Call detection, ported with its tests; calendar match and attendees.
  - Each track streamed into an encrypted media file.
  - Screenshots of the call window, or of your display while you share. Repeats are found by fingerprint and by screen text.
  - Captions parsed into speaker and text rows that update as they grow.
  - A simulated call made while the store was locked had everything stored after unlock, attendees included.
- **Not yet verified:** everything that needs macOS permissions and a real call. The sharing-toolbar titles and caption areas for each call app are first guesses. Running `pc-python icapture ax-dump` during a real call gives the data to fix them.

### 4. Three languages and translation (iParse)
- **Built:**
  - Hybrid live transcription: Apple's partial lines, with each final line corrected by Whisper. Echo filter and overlap trimming.
  - After-call transcript, a glossary for each language, and language detection per line (EN, FR, DE).
  - Translation both ways through iOSService; OCR for each new screenshot; dictation (hold ⌥Space).
- **Measured** on a 112 s English test call (`pc-python iparse bench`):
  - Apple alone: 1.9% WER.
  - Live with Whisper's corrections: 1.0% (target 1.5%). After the call: 0.3%.
  - Whisper's correction lands 0.9 s p50 (1.8 s p95) after Apple's line.
- **Measured** on a synthetic call mixing the three languages (macOS voices):
  - Language right on 8 of 8 lines.
  - 4.8% WER: English 5.9%, French 6.5%, German 0%.
  - Translation on screen 0.5 s p50 after a line.
  - Vision OCR read 3 of 3 test lines in 0.4 s.
- **Not yet verified:** French and German on real speech and on public test sets (downloading them needs your OK). Dictation and screen text on a real screen.

### 5. Switch-over (iShow)
- **Built:**
  - The menu bar: call, store and service state; record and stop; lock and unlock.
  - The live window. It opens by itself when a call starts without taking focus, stays above other windows, and shows over full-screen calls. Each line has its speaker and language, with the translation beside it.
  - First-run passphrase and recovery key, unlock, reset with the recovery key, and passphrase change.
  - Settings, Setup (encryption, start at login, permissions, speech and translation models, importing the old app's data), and the dictation panel.
  - `iShow --snapshot DIR` draws every window with sample data, without any permission.
- **Tested:** Swift tests for the live lines, plus an end-to-end run on a test folder.
- **Left for you:** the steps in [Switching over](#switching-over-from-the-old-app).

### 6. Mail, Slack, calendar, Zoom (iConnect)
- **Built:**
  - An MCP client over Streamable HTTP, with two ways to sign in: OAuth in the browser, or a key in the server address.
  - Server details and sign-ins are stored encrypted in iStore. A sign-in window opens only for a server without a usable sign-in.
  - Readers for Slack (DMs, mentions, @here, @channel, your replies, whole threads) and Gmail (everything except Promotions and Social).
  - Calendar events linked to recorded meetings, and Zoom participants and transcripts after a call.
  - Each server is read on its own schedule from a saved cursor. Only reading tools can be called.
- **Tested:** against stand-in servers shaped like the Workato Slack, Gmail and Calendar tools, including a stand-in sign-in server run as real processes.
- **Waiting on:** your first sign-in to each server. Then a day of reading to compare against Slack, Gmail and Calendar. CRM (Salesforce, Gong) waits for those servers.

### 7. Live suggestions (iBrain)
- **Built:**
  - `llama-server` (llama.cpp b12977, Metal), started and stopped by iBrain, with answers constrained to a JSON schema.
  - Every 15 s during a call: action items with owners and due dates, reminders, nudges, and answers to questions. Each is shown once (repeats found by embedding similarity).
  - Answers come from your history (vector search) and your knowledge servers. Only the search phrase leaves the Mac, and it is logged.
  - Search and Q&A over meetings, messages and notes.
- **Measured** on the reference call, with Whisper decoding beside the model (`pc-python ibrain bench`):

  | | Qwen3.5-9B (default) | Gemma-4-12B |
  |---|---|---|
  | Expected action items found | 6 of 6 | 6 of 6 |
  | Bad JSON answers | 0 | 0 |
  | Time per 15 s cycle, p50 (worst) | 7.7 s (11.9 s) | 9.2 s (23.9 s) |
  | Tokens per second | 16 | 11 |
  | Memory | 6.4 GB | 7.7 GB |

  Gemma's worst cycle took longer than the 15 s cycle itself, so Qwen stays the default. Gemma can be chosen in Settings › Assistant.

### 8. Who said what
- **Built:**
  - After each call, lines from the other people are named from captions first, then by voice, then from the only other attendee.
  - People seen in Slack, Gmail, Calendar, captions and Zoom are merged into one when it is safe.
  - Voiceprints recognise a voice in the next call. Meeting chat is stored with its senders.
- **Installed** (Dec 16): speaker separation with sherpa-onnx 2.0.4, pyannote segmentation 3.0 and 3D-Speaker CAM++.
  - Installed by `scripts/vendor-speakers.sh`, which checks pinned SHA-256s and never runs anything from the downloads.
- **Tested with the real models** (three macOS voices, 47 s):
  - Every line went to the right voice, with or without the number of people given, in about 1.6 s.
  - A voice was recognised in a later recording.
  - In a call where captions named only one line per person, every line was named. In a second call with no captions, every line was named by voiceprint.
- **Not yet verified:** real calls, where voices are closer and the audio is compressed. The two thresholds are tuned on test voices only.

### 9. Home and cross-source intelligence
- **Built:**
  - Meeting notes after each call: summary, decisions and open questions, with long calls done in parts. Action items arrive as suggestions you accept or dismiss.
  - Commitments both ways, found in Slack and Gmail every 30 minutes. The same task from a call, Slack and email becomes one item.
  - A brief for each calendar meeting, 3 hours ahead. A digest each morning after 7:00.
  - The Home window: Today, Meetings (notes, items, brief, coaching, transcript, chat), People, Action Items, Drafts, Coaching, Search & Ask.

### 10. Coaching
- **Built:**
  - After every call: talk ratio, pace, filler words (English, French and German), questions and open questions, longest monologue, and interruptions both ways.
  - After customer calls: which of 20 WSS areas were covered (Value Framework, the four Value Drivers, CUP of MEDDPICC), each backed by a quote that must appear in the transcript.
  - The 7 dimensions of the WSS Manager Coaching Rubric, levels 1–5, with strengths and what to try next.
  - Live nudges, which need no model: a monologue over 90 s, or over 80% of the talking in 5 minutes.
  - Trends over recent calls.

### 11. Follow-ups and hardening
- **Built:**
  - **Drafts:** after customer calls, a follow-up email to the people outside your company; replies to messages waiting for you; and calendar entries for action items, on your calendar only. You edit, approve or discard each one in Home › Drafts.
  - **How an approved draft is made:** iConnect uses draft tools only, never send, post, schedule, forward or invite tools, and logs each one first. You send drafts yourself.
  - **Privacy settings:** redaction rules applied to all text stored from then on, and to earlier text only after you confirm. A decrypted export, after a warning. The log of everything that left the Mac. All in Settings › Privacy.
  - **Security notes:** [docs/SECURITY.md](docs/SECURITY.md).
- **Not yet verified:** all-day running, long meetings, mic switches and a second monitor. These need real calls on the new apps.

## Build progress by app

From the build inventory in [docs/inventory.json](docs/inventory.json): 82 items, recounted Dec 18. Each item is weighted by rough size (small 1, medium 2, large 3).
- Built and tested counts in full.
- Built but not yet tried on a real call or with your servers counts three quarters.
- Partly built counts half.

| App | Built | Still partly built or to do |
|---|---|---|
| **All of it** | **87%** | |
| iOSService | 81% | Captions and active speaker in all six call apps (partly) |
| iCapture | 75% | Finding the shared screen, captions on the timeline (partly) |
| iParse | 91% | French and German quality on real speech (partly) |
| iStore | 100% | |
| iConnect | 71% | CRM records for briefs (Salesforce, Gong) |
| iBrain | 89% | |
| iShow | 96% | |
| Platform | 91% | French and German benchmark (partly) |

Most of the remaining gap is "not yet tried on a real call or with your servers", not code still to write.

## The app

| Home: today, meetings, due items, messages waiting for you | Coaching across recent calls |
|---|---|
| ![Home › Today](docs/images/home.png) | ![Home › Coaching](docs/images/home-coaching.png) |

![Home › Drafts: drafts wait for your approval and are never sent by the app](docs/images/home-drafts.png)

These pictures come from `iShow --snapshot` and use made-up sample data.

## Privacy and security

Details: [docs/SECURITY.md](docs/SECURITY.md).
- **Encrypted at rest:**
  - Transcripts, messages, notes, items, drafts, people, voiceprints and server sign-ins are all in one encrypted database. Recordings are encrypted files beside it.
  - Nothing can be read while the store is locked.
  - Forgetting both the passphrase and the recovery key loses everything, by design.
- **What leaves the Mac,** only through iConnect and each one logged:
  - Reads from your MCP servers.
  - Search phrases for knowledge answers: never transcript text, and redacted first.
  - Drafts after you approve them.
- **No cloud models.** iBrain talks only to the other apps here, and iConnect is the only app on the internet.
- **Drafts are never sent.** iConnect calls only tools whose name says draft, or creates a calendar event with no attendees. It refuses any tool whose name says send, post, schedule, forward, delete, trash, publish, invite, share, update or remove.
- **Signing:** every binary is signed with the "PersonalCoach Local Signing" certificate, never ad hoc, which would reset macOS permissions. Third-party downloads are pinned by SHA-256.
- **Recording law:** recording a call without telling the participants is an offence in some places, for example Germany, France and some US states.

## Build, test and run

**Requirements**
- An Apple Silicon Mac. Built and measured on macOS 26 on an M4 Max with 36 GB; other setups are untested.
- Xcode command-line tools (Swift 5.9 or later).
- For bundling: the "PersonalCoach Local Signing" certificate in your keychain, and Homebrew's `whisper-cpp` on the build Mac.

**Swift (old app, iOSService, iShow)**

```bash
swift build
swift run PersonalCoachTests          # 546 tests
.build/debug/iShow --snapshot /tmp/pc-snapshots   # draw every window with sample data
```

**Python apps** use the bundled runtime in `.vendor/python-runtime` and the packages in `python/vendor`. Neither is in git; see *Third-party parts* below.

```bash
.vendor/python-runtime/extracted/python/bin/python3 -I python/run_tests.py          # 176 tests
.vendor/python-runtime/extracted/python/bin/python3 -I python/run_tests.py "test_drafts*"
.vendor/python-runtime/extracted/python/bin/python3 -I python/devstack.py           # all apps on a temporary folder
```

**Bundle:** builds and signs `build/next/PersonalCoach.app` (about 135 MB).

```bash
scripts/bundle-next.sh
```

**Installer zip:** builds the release bundle and zips it with the install guide ([docs/INSTALL-next.md](docs/INSTALL-next.md)) and `get-models.sh`, giving `build/PersonalCoach-<version>-arm64.zip` (about 46 MB). The script refuses to zip a bundle that fails its signature check or holds a store, keys, recordings, logs or tests. It then unpacks the zip and checks the signature again.

```bash
scripts/package-next.sh
```

**Models** (not in the zip; about 6.5 GB). Each file is checked against a pinned SHA-256; add `--gemma` for the alternative chat model, or `--check` to see what is installed:

```bash
scripts/get-models.sh
```

**Third-party parts:** under `.vendor/`, `python/vendor/` and Application Support; none is in git.

| Part | Version | How it gets here |
|---|---|---|
| CPython runtime | 3.14.10 (python-build-standalone) | Downloaded into `.vendor/python-runtime` |
| `pysqlite3` with SQLite3 Multiple Ciphers | 2.7.1 | `scripts/build-pysqlite3mc.sh` |
| `cryptography` | 50.0.2 | Wheel in `python/vendor` |
| whisper.cpp (`whisper-server`) | Homebrew `whisper-cpp` on the build Mac | `scripts/bundle-whisper.sh` copies it in, so users need no Homebrew |
| llama.cpp `llama-server` | b12977 | `scripts/vendor-llama.sh` (checks the release SHA-256) |
| sherpa-onnx with onnxruntime | 2.0.4 | `scripts/vendor-speakers.sh` (checks pinned SHA-256s) |

Models live in `~/Library/Application Support/PersonalCoach/models` and are never in git; `scripts/get-models.sh` downloads them:
- `ggml-large-v3-turbo-q5_0.bin`: Whisper.
- `qwen3.5-9b/Qwen3.5-9B-Q4_K_M.gguf`: the default chat model.
- `gemma-4-12b/gemma-4-12b-it-Q4_K_M.gguf`: the alternative chat model.
- `embeddinggemma-2/embeddinggemma-2-Q8_0.gguf`: embeddings.
- `speakers/`: the segmentation and voiceprint models.

**Useful commands** (`pc-python` is the bundle's launcher; in development, use `python -I python/run.py <app>`):
- `pc-python iparse bench`: transcription quality and timing on the test call.
- `pc-python ibrain bench`: compares the chat models beside Whisper.
- `pc-python icapture ax-dump`: dumps what Accessibility sees during a call.
- `pc-python iparse install-speech fr-FR`: downloads Apple's French speech model.
- `python/run.py iconnect standin`: a stand-in MCP server for testing.

## Switching over from the old app

1. Quit the old app. Both would record the same call.
2. Open `build/next/PersonalCoach.app`.
3. Set your passphrase and save the recovery key.
4. Press **Start at login** and allow it in Login Items.
5. In Setup, give iOSService its permissions: microphone, screen and system audio recording, speech recognition, Accessibility, calendar and notifications.
6. In Setup, import the old app's data.
7. Sign in to Slack, Gmail and Google Calendar when the sign-in window asks. It asks once, and again only if a sign-in stops working.
8. Optionally, download Apple's French and German speech models in Setup.
9. After a real call works, quit and delete the old app.

## Not yet verified and open points

**Needs a real call or your servers**
- Everything on a real call with the new apps: capture, captions per call app, speaker separation on real voices, starting at login.
- All-day running, long meetings, mic switches and a second monitor.
- French and German accuracy on real speech.
- A day of Slack, Gmail and Calendar reading, compared with what those apps show.
- Whether your servers' sign-in accepts PersonalCoach's registration; the first sign-in tells.
- The installer zip on a second Mac: it is checked here (it unpacks, the signature verifies, the bundled Python passes its self-check) but not yet installed elsewhere.
- Whether your servers have the draft tools the stand-ins assume:
  - Gmail: `create_draft` and `create_reply_draft`.
  - Slack: `create_message_draft`.
  - Calendar: `create_default_event`.

**Open points**
- No server yet for CRM (Salesforce, Gong) briefs, Zoom, or knowledge search.
- Backups default to the same disk. An external drive or Time Machine would survive a lost Mac.
- Windows support is tracked in [issue #1](https://github.com/Mayank-Workato/iProductive/issues/1).

**Risks:** [docs/PLAN.md › Risks](docs/PLAN.md#risks).

## Repository layout

| Path | What it is |
|---|---|
| `Sources/PCChannel` | The channel in Swift |
| `Sources/iOSService` | The macOS layer: capture, Accessibility, speech, OCR, translation, input, notifications |
| `Sources/iShow`, `Sources/iShowKit` | The app you see, and its data shapes (shared with the tests) |
| `Sources/PersonalCoachApp`, `Sources/PersonalCoachLib` | The old single app, still in use until the switch-over ([docs/INSTALL.md](docs/INSTALL.md)) |
| `Tests/PersonalCoachTests` | Swift tests |
| `python/pc_common` | The channel, paths, service base and self-check in Python |
| `python/icapture`, `iparse`, `istore`, `iconnect`, `ibrain` | The five Python apps |
| `python/tests` | Python tests |
| `contracts/` | The channel contract and shared test frames |
| `packaging/`, `scripts/` | Info.plists, entitlements, the launcher, and the build, vendor and signing scripts |
| `spikes/` | Experiments behind the design decisions |
| `docs/` | Plan, security notes, architecture pages, inventory, images |

## Documentation

| Document | What it covers |
|---|---|
| [docs/PLAN.md](docs/PLAN.md) | The build plan: decisions, the eleven phases with done-when checks, the status of each, risks |
| [docs/SECURITY.md](docs/SECURITY.md) | Where data lives, what leaves the Mac, drafts, redaction, export, sign-ins, signing, known limits |
| [contracts/README.md](contracts/README.md) | The channel contract and every app's methods and topics |
| [docs/architecture-i-apps.html](docs/architecture-i-apps.html) | The architecture diagram with build progress per app |
| [docs/inventory.json](docs/inventory.json) | The build inventory behind the percentages |
| [docs/PHASE1-SPIKE.md](docs/PHASE1-SPIKE.md), [docs/PHASE1-STREAMING.md](docs/PHASE1-STREAMING.md) | Why these speech engines, and how live transcription works |
| [docs/INSTALL-next.md](docs/INSTALL-next.md) | Installing the new app from the zip (shipped inside it as INSTALL.md) |
| [docs/INSTALL.md](docs/INSTALL.md) | Installing the old single app |
