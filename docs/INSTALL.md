# Installing PersonalCoach on another Mac

> This guide is for the **old single app**, still in use until the switch-over. For the new six-app version, see [Switching over from the old app](../README.md#switching-over-from-the-old-app) in the README.

PersonalCoach records your calls (Zoom, Amazon Chime, Google Meet, Teams, Slack, FaceTime and others),
shows a live transcript, and saves each meeting with its attendees. Everything runs on the Mac; nothing is
sent anywhere unless you add a Claude API key for summaries.

## What you need

- An Apple Silicon Mac (M1 or later).
- macOS 14 or later. Live transcription needs **macOS 26**; on older versions recordings are transcribed
  after the call.
- About 1 GB of free space (the app is 6 MB; the optional Whisper model is 574 MB).

Nothing else: the transcription engine is inside the app. Homebrew is not needed.

## Install

1. Unzip `PersonalCoach-<version>-arm64.zip` and drag **PersonalCoach.app** to **Applications**.
2. Open it. Because the app isn't notarized by Apple, macOS blocks the first launch:
   - open **System Settings → Privacy & Security**, scroll down to *"PersonalCoach" was blocked*, click
     **Open Anyway**, and confirm;
   - or, in Terminal: `xattr -dr com.apple.quarantine /Applications/PersonalCoach.app`
3. PersonalCoach lives in the menu bar (no Dock icon). Opening the app again shows its main window.

## First run

1. **Permissions.** Allow **Microphone** and **Speech Recognition** when asked. For
   **Screen & System Audio Recording**, macOS opens System Settings: switch PersonalCoach on, then quit and
   reopen the app. **Calendar** is optional: it lets each recording pick up the meeting title, scheduled time
   and attendees.
2. **Settings → Setup** shows what is ready. Click **Download** next to *Whisper model* (574 MB, checked
   before use) for the most accurate transcripts. Without it, Apple's speech engine is used.
3. **Settings → Transcription:** turn on **Live transcription** (macOS 26).
4. **Settings → Setup → Glossary → Edit…:** add customer, product and colleague names, one per line.

## Use

- Calls are detected automatically when an app uses the microphone and plays audio for a few seconds;
  **Settings → Detection** lists the apps seen and lets you exclude any of them.
- Or press **Record** in the main window (⇧⌘R while it is focused).
- Wear headphones if you can. Without them the microphone hears the other side; PersonalCoach removes
  those echoes from your track, but headphones give cleaner transcripts.

## Where things are

| What | Where |
|---|---|
| Recordings (video, audio, transcripts) | `~/Documents/MeetingRecordings` (change in Settings → Recording) |
| Database (meetings, attendees, transcripts) | `~/Library/Application Support/PersonalCoach/personalcoach.sqlite` |
| Glossary and Whisper model | `~/Library/Application Support/PersonalCoach/` |
| Log | `~/Library/Logs/PersonalCoach/app.log` |

## Updating

Replace the app in Applications. Permissions are kept as long as the new build is signed with the same
certificate as the old one.

## Building the package (for the person distributing it)

```
brew install whisper-cpp     # once, on the build Mac only; it is copied into the app
scripts/package.sh           # → build/PersonalCoach-<version>-arm64.zip
```

The default signature is a local self-signed certificate, so other Macs show the "blocked" step above. For
distribution to a team, sign with an Apple **Developer ID** certificate and notarize
(`scripts/package.sh --sign "Developer ID Application: …"`, then `scripts/sign-and-notarize.sh`); the app then
opens without that step.
