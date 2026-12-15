# PersonalCoach build plan

A local-only meeting and inbox assistant for one person, on one Mac (M4 Max, 36 GB). It's being rebuilt as six cooperating apps on one macOS layer. Diagram and per-app build progress: [architecture-i-apps.html](architecture-i-apps.html) ([published page](https://claude.ai/artifact/X9RXiuxPSEZZ3q2mHaXap8)).

Plan rewritten 2026-12-14 for the six-app design. The single-app plan (Phases 0–10) is in git history before this date.

## Where things stand

About **58% built**, weighted by rough size (inventory of 74 items on the architecture page). Phases 1 to 5 are built: the six apps run from one signed bundle, `build/next/PersonalCoach.app`. 535 Swift and 105 Python tests pass. The old single app is still the one in use until you switch over (Phase 5, steps below).

**Measured on this Mac with recorded audio:**
- Live English text 1.0% WER on the test call (Apple alone 1.9%), 0.3% after the call. Whisper's correction lands 0.9 s (p50) after Apple's line.
- A call mixing English, French and German (synthetic voices): language right on 8 of 8 lines, 4.8% WER, translation shown 0.5 s (p50) after a line.
- iShow on the new apps, end to end on a test folder: the setup window opens while the store is new, the live window opens when a call starts and shows each line with its translation beside it.
- Channel round trip 0.13 ms p95; audio from Swift to Python 0.6 ms p95. Encrypted store: Argon2id passphrase check about 0.5 s; today's data imported in a dry run.

**Not yet verified:** anything on a real call with the new apps, because iOSService doesn't have its macOS permissions yet (microphone, screen recording, speech, Accessibility, calendar); starting at login; French and German on real speech. From the old app, still unverified: Teams auto-detection, switching mic devices, a second monitor, long meetings.

**Your steps to switch over:** quit the old app (both would record the same call), open `build/next/PersonalCoach.app`, set your passphrase and save the recovery key, press **Start at login** and allow it in Login Items, give iOSService its permissions in Setup, and import the old app's data in Setup. Optionally download Apple's French and German speech models in Setup. After a real call works, quit and delete the old app.

Background: [PHASE1-SPIKE.md](PHASE1-SPIKE.md) (engine choice), [PHASE1-STREAMING.md](PHASE1-STREAMING.md) (live transcription design).

## Architecture

| App | Language | Does | Alone holds |
|---|---|---|---|
| iOSService | Swift | Every call into macOS: audio and screen capture, call activity, Accessibility (captions, speaker names), Apple speech, OCR, translation, hotkey, notifications | Every macOS permission |
| iCapture | Python | Spots calls in Zoom, Teams, Meet, Chime, Slack huddles and Webex. Records You and Them. Takes a screenshot every 10 s and marks duplicates. Puts captions and names on the timeline | — |
| iParse | Python | Detects language (EN, FR, DE), live and after-call transcription, translation both ways, screen text, dictation text. Decides how fast text reaches the screen | Whisper helper process |
| iStore | Python | Only reader and writer of the database and media files. Search, encryption, backups | The encryption key, once unlocked |
| iConnect | Python | MCP client for your servers: Gmail, Slack, Google Calendar, Zoom, CRM, knowledge bases. Knowledge search for iBrain. Drafts you approve | Internet access, server credentials |
| iBrain | Python | Suggestions every 15 s (action items, reminders, nudges, answers), meeting and name matching, summaries, briefs, digests, coaching | Local AI model helper process |
| iShow | Swift | Home app: live view during calls (original beside translation), suggestions, meetings, people, search, action items, scorecards, approvals, unlock, settings, app health | — |

- **Talking between apps:** a small framed protocol (JSON header plus binary payload) over Unix sockets in a folder only you can read; each connection's user is checked. Requests and answers for calls, subscriptions for live streams such as audio, text and suggestions. Contract: [contracts/README.md](../contracts/README.md).
- **Running:** one signed app bundle holds all seven. launchd keeps the background apps running with iShow closed.
- **Models:** Whisper and the local AI model run as their own helper processes and use the GPU directly. They're not routed through iOSService, because GPU memory and work queues can't cross processes. Apple's speech, OCR and translation do go through iOSService.
- **Time:** UTC milliseconds from the system clock, with a monotonic counter so a clock adjustment mid-call can't reorder lines.
- **Data:** people and identities, messages, meetings, capture (audio, screenshots, segments, translations, screen text), intelligence (suggestions, action items, summaries, coaching). Derived rows record the model that made them. Full-text and vector search.
- **What leaves the Mac:** only through iConnect: search phrases for knowledge answers, and drafts you approved.

## Decisions (as of 2026-12-14)

- **Use:** personal productivity only. No consent prompts, no app review, no cloud models. Data is not exposed as an MCP server.
- **Slack:** DMs (one-to-one and group), direct mentions, @here and @channel, and your own replies. The whole thread is kept for context.
- **Gmail:** everything except Promotions and Social, plus mail you sent. Jira, Salesforce and Gong notifications are therefore kept: Gmail files them under Updates.
- **Calendar, Zoom, CRM and knowledge:** through MCP servers you'll provide.
- **Calls:** Zoom, Teams, Meet, Chime, Slack huddles, Webex. Real-time names from the call app's captions and active speaker where it shows them; Zoom names after the call.
- **Screen:** a screenshot every 10 s of the shared screen, or the call app's window when nobody shares. A duplicate is stored as a pointer to its first copy, found by image fingerprint and screen text across the whole meeting. No video file. Password managers are never on screen in meetings, so nothing is excluded.
- **Languages:** detected per line among English, French and German. Live text uses the best local engine. Apple's on-device translation both ways, original beside translation.
- **Suggestions:** every 15 s, shown as they arrive. Answers draw on knowledge MCP servers through iConnect. iBrain talks only to project apps. Action items are stored locally.
- **Dictation:** hold ⌥Space. Text is typed into the app you're in and saved as a note.
- **Data:** kept with no expiry. Encrypted with your passphrase, plus a recovery key. Calls are recorded even before you unlock. Encrypted backups go to a local folder.
- **Portability:** macOS only for now. Only iOSService and iShow use macOS.

## Phases

The old single app keeps working until the switch-over in Phase 5. Phase 6 can run alongside Phases 3–5 once Phase 2 is done.

| # | Phase | Apps | Done when |
|---|---|---|---|
| 1 | Foundations | all | All seven processes start from one signed app at login and report health. A message crosses the channel in under 5 ms. Audio streams from Swift to Python with under 50 ms delay. The app installs on a Mac without Homebrew |
| 2 | Encrypted store | iStore | Today's database imports with every row. Nothing is readable without the passphrase or recovery key. Writes work while locked. A backup restores into an empty folder. The store's behaviour from today's tests holds |
| 3 | Capture moves out | iOSService, iCapture | On real Zoom and Meet calls: two audio tracks, a screenshot every 10 s of the shared screen or call window with duplicates marked, and captions with names stored. Only iOSService appears in Privacy settings |
| 4 | Three languages and translation | iParse, iOSService | English WER on the test call stays at or below 1.5%. French and German WER below 8% on public test sets. Language detected per line. Translation on screen within 2 s of each final line. Screen text stored for each new screenshot. Dictation types into any app |
| 5 | Switch-over | iShow | A real call runs entirely on the new apps, with the original beside the translation. Unlock and recovery work. The old single app is removed |
| 6 | Mail, Slack, calendar, Zoom | iConnect, iStore | A day of Gmail and Slack matches the filter rules exactly, checked against counts in Gmail and Slack. Calendar events match meetings. Zoom names arrive after calls |
| 7 | Live suggestions | iBrain, iShow, iConnect | On the reference calls: suggestions every 15 s, on screen within 1 s of being made. At least 4 of 5 reference action items found with the right owner. Answers name their source. Live text keeps up while the model runs |
| 8 | Who said what | iParse, iBrain, iStore | Several remote speakers are told apart and named. One person is linked across Slack, email, calendar and captions. Meeting chat is stored with its senders |
| 9 | Home app and cross-source intelligence | iShow, iBrain | The same task from a call, Slack and email shows as one item. Commitments in both directions, with reminders when stale. A brief before each calendar meeting. A daily digest. Search and Q&A over history |
| 10 | Coaching | iBrain, iShow | Every call gets a scorecard: talk ratio, pace, filler words in three languages, interruptions, questions, WSS discovery coverage. Live nudges |
| 11 | Follow-ups and hardening | all | Drafts after each meeting, created only after approval. Runs all day through long calls, mic switches and a second monitor. Crash recovery, per-source pause, redaction, export, a log of everything that left the Mac |

### 1. Foundations
- Repository: `Sources/PCChannel`, `Sources/iOSService`, `Sources/iShow` (Swift, in the existing package), `python/` (one package per app plus `pc_common`), `contracts/` (channel contract and shared test frames), `packaging/` and `scripts/bundle-next.sh`. Today's app stays buildable until Phase 5.
- Local channel: framed JSON plus binary payload on Unix sockets (not gRPC: no code generator or extra runtime on either side, and binary audio needs no encoding). Socket folder mode 0700, sockets 0600, peer user checked. Lossy topics drop the oldest events for a slow reader.
- Python inside the bundle: CPython 3.14.10 (python-build-standalone), `cryptography` 50.0.2, SQLite3 Multiple Ciphers 2.7.1 compiled into `pysqlite3`; every native file signed with the local certificate.
- launchd agents for the background apps, registered by iShow with `SMAppService`; health shown by a stub iShow.
- Tests: Python `unittest` (`python/run_tests.py`) beside the Swift harness.
- Logs: one file per app in one folder, never transcript or message text.

**Status (2026-12-15):** built and measured, except the login check.
- Channel round trip p95: 0.14 ms Swift↔Swift, 0.13 ms Python→Swift (target 5 ms). Audio Swift→Python delay p95 0.5–0.8 ms (target 50 ms).
- `build/next/PersonalCoach.app` (55 MB) runs all six services with `/opt/homebrew` and `/usr/local` blocked by a sandbox profile; the encrypted-SQLite and crypto self-check passes there.
- Not yet checked: starting at login. It needs you to open the new app, click **Start at login** and allow it in Login Items.

### 2. Encrypted store (iStore)
- Schema v3: today's tables plus `identity`, `source`, `thread`, `message_party`, `suggestion`, `translation`, `screen_text`, `media` (with `duplicate_of`), `summary`, `coaching_metric`. Migrations.
- Search: FTS5 over segments, messages and screen text. A vector index with a small local embedding model.
- Encryption: SQLCipher for the database, AES-GCM per media file. The data key is wrapped by your passphrase (Argon2id) and by a recovery key shown once at setup. While locked, new data goes into a spool sealed with a public key and is moved in after unlock.
- Backups: an encrypted snapshot to a local folder after each meeting and daily, with a tested restore.
- Standard functions over the channel: save, query, search, subscribe.
- Import today's database and recordings.

**Status (2026-12-15):** built and tested (27 tests), except the embedding model (Phase 7 picks it; the `embedding` table is ready).
- Encryption: SQLCipher 4 format through SQLite3 Multiple Ciphers; media files in 1 MiB AES-GCM chunks, so playback can seek. Passphrase cost: Argon2id with 1 GiB, about 0.5 s.
- Dry run on today's real data into a throwaway store: all 6 meetings and 7 transcript lines, and all 12 recording files (222 MB) byte for byte; backup and restore checked. Your real store is created when you set your passphrase (Phase 5, in iShow).
- Recordings under `~/Documents` are read through iOSService (`files.read`), so iStore needs no macOS permission of its own.
- Backups: default folder `~/Library/Application Support/PersonalCoach/backups` (same disk) until you pick another; the newest 30 snapshots are kept, media files once.

### 3. Capture moves out (iOSService, iCapture)
- Spike first: finding the shared screen and reading captions and speaker names in each of the six call apps.
- iOSService: move today's ScreenCaptureKit, AVAudioEngine, Core Audio activity, window titles, permissions and Apple speech code. Add screenshots, the Accessibility reader, Vision OCR, Translation, hotkey and typing, notifications.
- iCapture: port call detection and its tests. Audio frames stamped with the system clock. Screenshots every 10 s, duplicate check, captions and names on the timeline. Everything stored through iStore.

**Status (2026-12-15):** built and tested with a stand-in iOSService; not yet run on a real call.
- iOSService: call activity, both audio tracks (16 kHz for speech engines, AAC at 32 kbit/s for storage, about 14 MB per track per hour), windows and screenshots with a 256-bit fingerprint, Accessibility text reader (also switches on Chrome's web content for Meet), permissions, calendar, notifications.
- iCapture: detector ported with its tests; calendar match and attendees; each track streamed into an encrypted media file; screenshot target (call window, or your display while you share); repeats found by fingerprint, and by screen text once OCR exists (Phase 4); captions parsed into (speaker, text) rows that update as they grow. A simulated call while the store was locked stored everything after unlock.
- Not yet verified: everything that needs macOS permissions and real calls. The sharing-toolbar titles and caption areas per app are first guesses; `pc-python icapture ax-dump` during a real call with captions on gives the data to fix them.
- Attendees need the store unlocked; a call recorded while locked keeps its calendar event id so they can be added later (not built yet).

### 4. Three languages and translation (iParse)
- Port the hybrid transcriber (Apple partials from iOSService, Whisper helper corrects each final line), echo filter, refinement guard, overlap trimming, after-call transcript and glossary, with today's tests.
- Language detection per line, limited to English, French and German. Apple speech models and Whisper for French and German. A glossary per language.
- Translation both ways through iOSService (0.5–1 s per sentence measured on this Mac). iParse sets the display pace.
- OCR for each new, non-duplicate screenshot.
- Dictation: hold ⌥Space; text typed into the active app and saved as a note.
- Benchmark on public French and German test sets (downloading them needs your OK) and one real call in each language.

**Status (2026-12-15):** built and tested (48 Python tests); measured on the English test call and on a synthetic call that mixes the three languages. Not yet run on a real call or on public French and German sets.
- English test call (112 s, `pc-python iparse bench`): Apple alone 1.9% WER, live with Whisper's corrections 1.0% (target 1.5%), after the call 0.3%. Whisper's correction lands 0.9 s (p50) and 1.8 s (p95) after Apple's line.
- Synthetic call, 8 lines in English, French and German spoken by macOS voices (`spikes/phase4/make_mixed.py`): language right on 8 of 8 lines; WER 4.8% overall (English 5.9%, French 6.5%, German 0%). Synthetic voices are easier than people, so this checks the switching, not real accuracy.
- Apple's French and German speech models are not installed on this Mac, so Whisper writes those lines and Apple's English engine supplies the timing. Translation shows 0.5 s (p50) after a line; the slowest, 2.6 s, are French and German lines waiting for Whisper. Installing Apple's models (Setup, or `pc-python iparse install-speech fr-FR`) lets those lines be shown and translated at once. Translation models for a call's language pairs load when the call starts.
- Whisper follows the previous line in its prompt: a French line after an English one came back translated into English. Lines Whisper hears in another language are now decoded again without the previous line.
- iOSService additions, checked on this Mac: Vision OCR read 3 of 3 test lines in 0.4 s; all six translation pairs are installed (fr→en about 0.8 s cold, 0.25 s warm); ⌥Space hotkey; typing into the active app (needs the Accessibility permission, not yet granted to iOSService).
- Whisper is now bundled with the new app (`build/next`, 62 MB, signed with the local certificate) and starts from it.
- Not yet verified: dictation and screen text on a real screen, both need iOSService's permissions; French and German WER on public test sets (download needs your OK).

### 5. Switch-over (iShow)
- iShow reads from the channel and iStore. Live view only during calls, original beside translation. Passphrase unlock and recovery-key setup. Health of all apps. Menu bar, Settings and Setup ported.
- Import anything the old app recorded since Phase 2, then remove the old app.

**Status (2026-12-15):** built and tested (5 Swift tests for the live lines; an end-to-end run on a test folder); not yet run on your real data or a real call.
- Menu bar: call state, store state, services; start and stop recording; unlock or lock; Settings, Setup, Services.
- Live window: opens by itself when a call starts without taking focus, stays above other windows (a pin turns that off), shows over full-screen calls. Each line with time, speaker and language; its translation beside it, grey until final. Banners for a locked store and iParse notices. Picks up a call already running when iShow starts.
- Encryption: first-run passphrase (twice), the recovery key shown once with copy (clipboard cleared after a minute) and save-to-file, and a check before it closes; unlock; forgotten passphrase reset with the recovery key; change passphrase; new recovery key; lock.
- Settings: languages (translate into, mirroring, first guess, dictation), second transcript after the call, glossary, live-window behaviour, recording start and stop times, backups (folder, back up now).
- Setup: encryption, start at login, each permission with an Ask button, Whisper, Apple speech per language with a Download button, translation pairs, import of the old app's data.
- Dictation panel: a small panel at the bottom of the screen while ⌥Space is held; it never takes focus.
- `iShow --snapshot DIR` draws every window with sample data, light and dark, without any permission.
- Left for you: setting the passphrase (this creates your real store), login items, permissions, the import, a real call, then removing the old app.

### 6. Mail, Slack, calendar, Zoom (iConnect)
- MCP client and a source registry (server, sign-in, allowed tools, schedule, filter). A stand-in MCP server for tests until your servers arrive.
- Gmail, Slack and Calendar as in Decisions; Zoom participants and transcripts after calls; CRM records (Salesforce, Gong) for meeting briefs.
- Polls every 60 s from a cursor, removes duplicates by message ID, stores server credentials encrypted in iStore.

### 7. Live suggestions (iBrain)
- Local AI model helper (llama.cpp server). Choose between 8B and 14B models by quality, speed and memory beside Whisper on the reference calls.
- Every 15 s on the latest minutes plus retrieved context: action items with owners, reminders, coaching nudges, answers. Only new ones are sent.
- Answers: short search phrases go through iConnect to the knowledge servers. The snippets used are kept with the suggestion.
- Port meeting-to-calendar matching from today's matcher.
- iShow: suggestions panel; accept, edit or dismiss action items.

### 8. Who said what
- Separate several remote speakers on the Them track with a local model.
- Name them from captions and active-speaker labels, Zoom participant lists and calendar attendees.
- One identity per person across Slack, email, calendar and captions.
- Meeting chat (Zoom, Teams and others) read from the call app where it shows it, stored with the sender.

### 9. Home app and cross-source intelligence
- iShow home: meetings, people, search, action items.
- iBrain: commitments in both directions, duplicates merged across sources, stale reminders, summaries, pre-meeting brief, daily digest, Q&A over history.

### 10. Coaching
- Per-call metrics, WSS discovery coverage, live nudges and scorecards. Filler words for each language.

### 11. Follow-ups and hardening
- Follow-up drafts in Gmail or Slack through iConnect after you approve them in iShow. The app never sends. Optional task and calendar entries, each after approval.
- Redaction of terms you choose (for example account numbers) in stored text.
- Long meetings, mic switching, second monitor and full screen, all-day running, crash recovery, per-source pause, export, a log of what left the Mac.

## First steps

1. Phase 1: repository layout, contracts and the channel. Measure the Swift-to-Python audio stream.
2. Phase 3 spike in parallel: shared-screen detection and caption reading in Zoom, Teams, Meet, Chime, Slack huddles and Webex. This is the riskiest new capture work.
3. Phase 2: encrypted iStore and import of today's data.

## Open points

- Your MCP and knowledge servers: address, sign-in, call limits, tool list. Blocks Phase 6 and knowledge answers in Phase 7; a stand-in server covers development until then.
- Model helpers outside iOSService: drawn this way and assumed in Phase 1, not yet confirmed.
- Backup folder: on the same disk it won't survive a disk failure or a lost Mac. An external drive or Time Machine would; files stay encrypted either way.
- Phase 4 needs public French and German test audio downloaded, with your OK at the time.
- Apple's French and German speech models (a download from Apple, started from Setup or `pc-python iparse install-speech`): until then Whisper writes French and German lines a second or two later.

## Risks

- **Call apps differ and change:** shared-screen and caption reading break on updates. Per-app adapters with fixture tests; fall back to the call window and names after the call.
- **GPU and memory:** Whisper, the AI model, Apple speech and translation share 36 GB with the call app. iParse has priority; iBrain skips a cycle when behind. Measured in Phase 7.
- **Python rewrite:** regressions in the transcription pipeline. Port today's tests first; the old app stays until the switch-over.
- **Lost keys:** forgetting both the passphrase and the recovery key loses all data by design.
- **Seven processes:** version mismatch between apps. Versioned contracts; one bundle ships them together.
- **MCP call volume:** polling every 60 s. Cursors and one search per poll; the interval adapts to server limits.
- **Data leaving the Mac:** search phrases for answers. Phrases only, never transcript text, and each one logged.
- **Recording law:** recording calls without telling participants is a criminal offence in Germany and France and needs everyone's consent in some US states. You've decided this is your call.
