# PersonalCoach security and privacy notes

What protects your data, what leaves the Mac, and what is still up to you. Kept with the code; checked by the tests
named below.

## Where data lives

- Everything PersonalCoach keeps (transcripts, messages, notes, items, drafts, people, server sign-ins) is in one
  SQLCipher database encrypted with a key derived from your passphrase (Argon2id). Recordings are encrypted
  media files beside it. Nothing is readable while the store is locked; writes made while locked are spooled
  encrypted and applied at the next unlock. (`tests/test_istore.py`)
- Forgetting both the passphrase and the recovery key loses everything, by design.
- Backups are copies of the encrypted files. A backup on the same disk does not survive a lost or broken Mac.
- Model files (`~/Library/Application Support/PersonalCoach/models`) hold no personal data.
- Voiceprints: after a call with speaker separation, one 512-number voiceprint per named person is kept in the
  encrypted database (`embedding`, owner kind `voice`) so their voice is recognised next time. It is biometric
  data about the people you talk to; it never leaves the Mac and is left out of exports.

## What leaves the Mac

Only iConnect reaches the internet; iBrain, iParse, iCapture and iStore talk only to the other apps and to their
own helpers on 127.0.0.1. No cloud model is used.

| What | When | Logged in `outbound` |
|---|---|---|
| Reads from your Slack, Gmail, Calendar and Zoom servers | on each server's schedule, after you signed in | no (nothing of yours is sent) |
| A short search phrase to your knowledge servers | during calls and for Q&A, if "Answers from knowledge servers" is on | yes, kind `search` |
| A draft (Gmail, Slack) or a calendar entry | only after you click approve in Home › Drafts | yes, kind `draft` / `calendar`, before the call |
| Reading tools another app asks for | `connect.call`, reading tools only | yes, kind `call` |

Settings › Privacy shows that log.

## Drafts: never sent

- iBrain proposes drafts as rows with status `proposed`. Only `brain.draft {action: approve}`, which iShow sends
  when you click the button, sets `approved`; iConnect refuses any draft that is not `approved` (`forbidden`).
- iConnect calls draft tools only, whatever a server's `allow_tools` says: a name containing `draft` and none of
  send, post, schedule, forward, delete, trash, publish, invite, share, update or remove; for calendar entries
  `create_event` / `create_default_event*` with any attendee argument removed. `deny_tools` is respected.
- Tests: `tests/test_drafts.py` checks the tool filter, that nothing is created before approval, that
  `send_draft`, `post_message`, `schedule_message`, `forward`, `add_attendees…` and `delete_event…` are never
  called, and that each draft is logged.
- You send a draft yourself from Gmail or Slack.

## Redaction

- Rules (word, phrase or regular expression, with a replacement) apply to every text column listed in
  `python/istore/privacy.py` on every write, so redacted text is never stored, searched, embedded or sent.
- Rules do not apply to text stored before them until you choose "Apply to Stored Text…" and confirm; that
  rewrites the stored text and cannot be undone. Backups made before keep the original.
- Rules are checked before they are stored: empty patterns, patterns over 200 characters, invalid expressions
  and expressions that match empty text are refused. (`tests/test_privacy.py`)
- Not covered: event titles, people's names and email addresses, and recordings (audio is not redacted).
- During a call the live window and the local model see the words as spoken; rules apply when lines are
  stored and to every search phrase before it leaves.

## Export

- "Export…" writes a decrypted copy into a new folder (mode 0700, files 0600) inside the folder you pick, after
  a warning. Sign-ins (`credential`), vectors (`embedding`) and recordings are left out. The copy is not
  encrypted: delete it when you are done.

## Server sign-ins

- OAuth tokens and key parameters are `credential` rows inside the encrypted store; the `connect.server` topic
  never carries them. Sign-in uses PKCE and returns to `http://127.0.0.1:47823/callback`.
- A server asks for a sign-in only when it has no usable one.

## Processes and signing

- All apps ship in one bundle signed with the "PersonalCoach Local Signing" certificate (never ad hoc, which
  resets macOS permissions). Helpers (`whisper-server`, `llama/llama-server`) are signed with
  `scripts/helper.entitlements`.
- Only iOSService holds macOS permissions (microphone, screen recording, speech, Accessibility, calendar,
  notifications).
- The channel is Unix sockets in a 0700 folder under your Application Support; other users on the Mac cannot
  connect.
- The installer zip (`scripts/package-next.sh`) is built only from a bundle whose signature verifies and
  that holds no store, keys, spooled writes, recordings, logs or tests; the zip is unpacked and checked again.
  Models are not in it: `get-models.sh` downloads them and keeps a file only if its SHA-256 matches.
- Third-party code inside the app is pinned and checked: speaker separation (sherpa-onnx 2.0.4 and its
  onnxruntime) is installed by `scripts/vendor-speakers.sh` only from files whose SHA-256 matches the values
  in the script. Nothing from those downloads is run during install; their libraries link only to macOS
  system libraries, make no network calls, and are re-signed with the local certificate after the build
  machines' library search paths are removed. Its two models are read from your Application Support; the
  scripts that came in the model archive are never installed.

## Known limits

- Any app in the bundle can call any other app's methods (one user, one trust zone). A compromised helper
  process could ask iConnect to read from your servers or iStore to export. The `approved` check on drafts and
  `confirm: true` on rewriting stored text guard the two actions that cannot be taken back.
- Recording law: recording calls without telling participants is an offence in some places (Germany, France,
  some US states). That is your call.
- Not yet verified on real calls: all-day running, long meetings, mic switches, a second monitor.
