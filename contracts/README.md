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
  `locked`, `internal`.
- **Subscribe:** client sends `sub{id, topic, body}` (body may filter); server answers `res{id}`,
  then sends `evt{id, topic, body}` with an optional payload for every event. `unsub{id}` stops it.
- **Lossy topics** (audio, screenshots for preview): when a subscriber falls more than 2 MiB
  behind, the server drops its oldest queued events and counts them in `health.ping`.

## Every app answers

`health.ping` → `{app, version, pid, started_ms, status, details}`, where `status` is `ok`,
`degraded`, `locked` or `not_built`.

## Time

All timestamps are UTC milliseconds from the system clock (`ts`, `start_ms`, ...). Audio events
also carry `mono_ns`, a monotonic clock reading, so a clock adjustment mid-call can't reorder
samples.

## Audio events (topic `audio`, from `iosservice`)

`body: {track: "mic"|"system", seq, start_ms, mono_ns, sample_rate: 16000, channels: 1,
format: "f32le", frames}`; payload: `frames` little-endian float32 samples.
