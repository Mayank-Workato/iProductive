# Local channel contract (version 1)

How PersonalCoach's apps talk to each other on one Mac. Swift (`Sources/PCChannel`) and Python
(`python/pc_common/channel.py`) implement the same rules and both test against
[`fixtures/frames.json`](fixtures/frames.json).

Why not gRPC: the apps exchange small JSON messages plus raw audio and images. A framed format over
Unix sockets needs no third-party libraries in Swift or Python, which keeps the bundle small and
every binary signable.

## Where the sockets are

- Folder: `~/Library/Application Support/PersonalCoach/run/`, mode `0700`. Tests and development
  set `PC_HOME` to use `$PC_HOME/run/` instead.
- One socket per app that serves: `<app>.sock`, mode `0600`. Apps: `iosservice`, `istore`,
  `icapture`, `iparse`, `ibrain`, `iconnect`. `ishow` is a client only.
- If a socket path would be longer than 100 bytes, the folder is `/tmp/pc-<uid>/` (mode `0700`,
  owned by the user) instead.
- A server accepts a connection only when the peer runs as the same user (`getpeereid`).

## Frame

```
u32 header_length (big-endian) | u32 payload_length (big-endian) | header (UTF-8 JSON) | payload (bytes)
```

Header at most 1 MiB, payload at most 64 MiB. The payload carries binary data (audio samples,
images) so it never goes through JSON.

Header fields:

| Field | Type | Meaning |
|---|---|---|
| `v` | int | Protocol version, `1` |
| `kind` | string | `req`, `res`, `err`, `sub`, `unsub`, `evt` |
| `id` | int | Request id (`req`/`res`/`err`) or subscription id (`sub`/`unsub`/`evt`), chosen by the client |
| `method` | string | For `req`: what to do, e.g. `health.ping` |
| `topic` | string | For `sub`/`evt`: the stream, e.g. `audio` |
| `body` | object | Arguments, results or event data. Unknown fields are ignored |
| `ts` | int | Sender's system clock, UTC milliseconds |

## Exchanges

- **Request:** client sends `req{id, method, body}`; server answers `res{id, body}` or
  `err{id, body: {code, message}}`. Codes: `unknown_method`, `bad_request`, `unavailable`,
  `locked`, `internal`; iStore adds `not_set_up`, `wrong_secret` and `corrupt`; iOSService's
  file reads add `forbidden` and `not_found`.
- **Subscribe:** client sends `sub{id, topic, body}` (body may filter); server answers `res{id}`,
  then sends `evt{id, topic, body}` with an optional payload for every event. `unsub{id}` stops it.
- **Lossy topics** (audio, screenshots for preview): when a subscriber falls more than 2 MiB
  behind, the server drops its oldest queued events and counts them in `health.ping`.

## Every app answers

`health.ping` → `{app, version, pid, started_ms, status, details}`, where `status` is `ok`,
`degraded`, `locked`, `new` (iStore before setup) or `not_built`.

## Time

All timestamps are UTC milliseconds from the system clock (`ts`, `start_ms`, ...). Audio events
also carry `mono_ns`, a monotonic clock reading, so a clock adjustment mid-call can't reorder
samples.

## Audio events (topic `audio`, from `iosservice`)

`body: {track: "mic"|"system"|"dictation", seq, index, start_ms, mono_ns, sample_rate: 16000,
channels: 1, format: "f32le", frames}`; payload: `frames` little-endian float32 samples. `index` is the
track's sample count before this chunk, so a reader that lost chunks (the topic is lossy) can place
the next one; `index / 16000` is the same clock as the `speech` topic's `start` and `end`.

## iStore (`istore`)

The full list of methods and topics is in the docstring of `python/istore/service.py`. In short:
`store.status/setup/unlock/lock`, passphrase and recovery-key changes, `store.put/delete/get/query/
count/search`, `store.set_attendees`, `media.put` (one payload) or `media.begin/append/finish`
(streamed), `media.read`, `store.backup`, `store.import_legacy`. Topics `store.changed
{table, op, ids}` and `store.state {state}`.

Rows are JSON objects keyed by column name (see `python/istore/schema.py`). `store.put` updates only
the columns it is given. Binary column values are written `{"$b64": "..."}`. While locked,
`store.put`, `store.delete` and media writes succeed and return `spooled: true`; reads fail with
`locked`.

## iOSService file reads

`files.list {folder}` and `files.read {path, offset, length}` (8 MiB at most, answer `{eof, size}`
plus the bytes). Only `~/Documents/MeetingRecordings` and `~/Library/Application Support/
PersonalCoach` are served: they exist so iStore can import today's recordings without its own
macOS permission.

## iOSService capture (Phase 3)

Each Swift file in `Sources/iOSService` starts with the list of its methods and topics.
- `activity` topic, `activity.now`: apps using the microphone or speakers, once a second.
- `capture.start {tracks}`, `capture.stop`, `capture.status`; topics `audio` (above) and `audio.aac`
  (`{track, seq, start_ms, packets, last?}`, payload: AAC-LC ADTS frames, 16 kHz mono, 32 kbit/s;
  appended in order they form a playable `.aac` file).
- `screen.windows {pid?}`, `screen.capture {window_id | display_id, max_side, format, quality}`
  (payload: the image; body has a 256-bit `dhash`, `mean` and `spread`).
- `ax.trusted {prompt?}`, `ax.texts {pid, max_nodes, max_depth, window_title, web}`.
- `permissions.status`, `permissions.request {kind}`, `calendar.events {from_ms, to_ms}`,
  `notify {title, body}`.

## iOSService speech, text and input (Phase 4)

- `speech.start {track, locale, glossary}`, `speech.stop {track?}`, `speech.locales`,
  `speech.install {locale}` (downloads Apple's model; only on your request). Topic `speech {track,
  locale, seq, text, start, end, final, track_start_ms}`: Apple's live text for a track, fed inside
  iOSService from the same samples as the `audio` topic. A locale whose model is not on the Mac
  fails with `not_installed`; nothing is downloaded by itself.
- `ocr.read {languages?}` + image bytes → `{lines: [{text, confidence, box}], ms}` (English, French,
  German).
- `translate {texts, source, target}` → `{texts, ms}`; `translate.status` lists the six language
  pairs as installed, supported or unsupported. A missing pair fails with `not_installed`.
- Topic `hotkey {name: "dictation", state: down|up, wall_ms, app}` for ⌥Space held and released.
  `hotkey.status`. `type.text {text}` types into the frontmost app (needs Accessibility).
- `dictation.start` / `dictation.stop`: the microphone as the `dictation` track (no AAC).
- `audio.decode {format: "aac"}` + ADTS bytes → float32 samples, aligned to the track's first sample.
- `test.feed {track, path, speed, aac}`: plays a sound file into a track; test homes only.

## iParse (`iparse`)

Methods and topics are listed in `python/iparse/service.py`. Topics: `transcript {event_id, id,
track, speaker, start, end, text, stage, final, language, engine, wall_ms, withdrawn?}` where
`stage` goes `partial` → `live_final` (Apple's final line, shown and translated at once) → `final`
(after Whisper's revision; stored). `translation {event_id, segment_id, source, target, text, stage,
final}`, `screen_text`, `dictation`, `transcript.done`, `parse.language`, `parse.notice`.
Transcript rows carry `engine`: `apple` or `whisper` for live lines, `whisper-after` for the
after-call pass, which readers prefer when present.

## iCapture (`icapture`)

`call.status`, `call.start {title?}`, `call.stop`, `settings.set {debounce, grace, ignored}`,
`ax.dump {pid?}`. Topics `call {state: started|ended, event_id, app, title, ...}`,
`screenshot {event_id, media_id, duplicate_of, text, wall_ms}`, `caption {id, event_id,
speaker_name, text, wall_ms}`.

## iShow (client only)

iShow serves nothing; it reads. Topics: `icapture` `call`; `iparse` `transcript`, `translation`,
`dictation`, `parse.notice`; `istore` `store.state`. Calls: `store.status/setup/unlock/lock/
change_passphrase/reset_passphrase/new_recovery_key/backup/backup_dir/import_legacy`, `store.query`
(lines of a call already running when iShow starts), `icapture` `call.status/start/stop/settings.set`,
`iparse` `settings.get/set` and `parse.status`, `iosservice` `permissions.status/request`,
`speech.locales/install` (only from the Setup button) and `translate.status`. Passphrases and
recovery keys pass through once and are not kept.
