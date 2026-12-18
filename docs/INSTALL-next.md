# Installing PersonalCoach 2

PersonalCoach records your calls (Zoom, Teams, Meet, Chime, Slack huddles, Webex). It shows a live transcript in English, French and German, with a translation beside each line. It reads your Slack, Gmail and Google Calendar through MCP servers, and turns all of it into notes, action items, briefs, coaching and drafts that you approve.

Everything runs on this Mac and is encrypted with your passphrase. The app never sends a message: it only creates drafts, and only after you approve them.

## What you need

- An Apple Silicon Mac. Built and tested on an M4 Max with 36 GB running macOS 26; smaller Macs are untested. The AI model alone takes about 6.5 GB of memory during calls.
- About 8 GB free for the app and models (15 GB with the optional Gemma model), plus room for recordings. The audio is about 28 MB per hour of calls; screenshots add more.
- Nothing else: Python, Whisper, the model runner and speaker separation are all inside the app. Homebrew is not needed.

**If PersonalCoach 1 is installed:** it has the same name. Quit it first, because both would record the same call. Move it out of Applications or rename it, then import its data from Setup once version 2 runs.

## Install

1. Unzip `PersonalCoach-<version>-arm64.zip` and drag **PersonalCoach.app** to **Applications**.
2. The app is signed with a local certificate, not notarized by Apple, so macOS blocks it at first. Allow it in Terminal; this also covers the helper programs inside the app:
   ```bash
   xattr -dr com.apple.quarantine /Applications/PersonalCoach.app
   ```
   Or open it once and click **Open Anyway** in System Settings › Privacy & Security.
3. Download the models (about 6.5 GB). In Terminal, from the unzipped folder:
   ```bash
   ./get-models.sh
   ```
   Each file is checked against a pinned SHA-256 before it is kept, and an interrupted download resumes. Add `--gemma` for the alternative chat model (about 7 GB more). `./get-models.sh --check` shows what is installed.
4. Open **PersonalCoach**.

## First run

1. **Passphrase.** Set one, then save the recovery key, which is shown once. Your data is encrypted with them. Forgetting both loses everything, and nobody can recover it.
2. **Setup:**
   - **Start at login:** allow it in System Settings › General › Login Items & Extensions. This keeps the background apps running when the window is closed.
   - **Permissions:** grant each one with its **Ask** button. They all go to *iOSService*, the only part of the app that talks to macOS: Microphone, Screen & System Audio Recording, Speech Recognition, Accessibility (captions, names and meeting chat), Calendars and Notifications.
   - **Optional:** download Apple's French and German speech models. Without them, Whisper writes those lines a second or two later.
3. **Connections.** The app comes with three Workato MCP servers (Slack, Gmail, Google Calendar) waiting for a sign-in. Nothing is sent to them before you sign in. Sign in when the window asks, or remove them and add your own in Settings › Connections.
4. **Coming from version 1:** import its data in Setup.

## Use

- **Calls** are detected when a call app uses the microphone and plays audio. The live window opens by itself without taking focus. You can also choose **Start Recording** in the menu bar.
- **Home** shows Today, Meetings (notes, brief, coaching, transcript), People, Action Items, Drafts, Coaching, and Search & Ask.
- **Drafts:** follow-ups, replies and calendar entries wait in Home › Drafts. Approving one creates a draft in Gmail or Slack, or an entry on your calendar, that you send or keep yourself.
- **Dictation:** hold ⌥Space to type into any app.
- **Privacy:** Settings › Privacy has redaction rules, the decrypted export, and the log of everything that left the Mac.

## Remove

1. In the menu bar, choose **Services…**, then click **Remove from login**.
2. Quit PersonalCoach and delete it from Applications.
3. Your data stays in `~/Library/Application Support/PersonalCoach`, encrypted, until you delete that folder. The models are in its `models` folder.
