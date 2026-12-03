# Diagnostics

The app and the Messages extension log what they do to a queue on the
device and upload it to the home server, where it lands in one JSONL file
per day. It exists for the bugs a debugger can't easily reach: TestFlight
builds, the Messages extension, and failures on someone else's phone.

## Reading the logs

On the server:

```sh
backend/diagnostics/bide-logs                    # the last hour
backend/diagnostics/bide-logs --launches -s 1d   # one line per process launch
backend/diagnostics/bide-logs --launch 3F2A      # everything from one launch
backend/diagnostics/bide-logs --proc messages --level notice --since 6h
backend/diagnostics/bide-logs -f                 # follow
```

Files are in `~/bide-diagnostics/YYYY-MM-DD.jsonl` (UTC days), kept 30 days.
On a device or in Xcode, the same events are in the console under subsystem
`app.trybide.bide`, including `debug` events, which are never uploaded.

## Writing them

```swift
BideLog.info("render", "Drawer screen chosen", ["screen": "compose", "style": "compact"])
BideLog.error("action", "Insert failed", ["code": "4"])
```

- **Category:** a short area name: `lifecycle`, `render`, `layout`, `ui`,
  `action`, `messages`, `network`, `links`, `crash`, `watchdog`.
- **Message:** a fixed phrase. Put the variable parts in `meta`, so events
  can be searched and counted.
- **Meta:** snake_case keys, string values.
- **Level:**
  - `debug`: console only. Use it for anything that fires per frame or per
    transcript bubble.
  - `info`: the steps that reconstruct what happened.
  - `notice`: odd but handled.
  - `error`: something failed.
  - `fault`: should not happen.
  - `error` and `fault` upload within a second or two.

### Never log a location

The server receives arrival timestamps, never where anyone is, and
diagnostics are held to that too. Do not log coordinates, tile or invite
URLs (their query strings carry the destination's coordinates), place names,
destination names, flight numbers, or message text. Log IDs, states, counts, sizes, and
error codes.

Both ends enforce it as a backstop. A key containing a word like `lat`,
`location`, `url` or `destination`, or a value containing `lat=` or `lng=`,
is dropped. This happens in `DiagnosticsCenter.redact` on the device and
again in `receiver.py`. Don't rely on the filter.

## What is recorded automatically

- **Process start:** the build, iOS version and device model, plus a random
  install ID that is not linked to the user's account.
- **Crashes:** a fatal signal writes a prepared line to a marker file from
  the signal handler, and the next launch of that process reports it as
  `crash: Previous launch crashed`. Uncaught Objective-C exceptions are
  logged in full, with the stack, before the process dies. The system's own
  crash report is still produced.
- **Hangs:** a watchdog thread notices a main thread that has not answered
  for 2.5 s. It logs `watchdog: Main thread unresponsive` with the last event
  before the hang, and uploads from its own thread, so the report arrives
  while the app is still frozen.
- **Network failures:** `URLSessionTransport` logs the method, path, and
  status or error code of each failed request.
- **Extension lifecycle:**
  - Every Messages callback.
  - The drawer screen chosen and why.
  - The view, hosting controller and SwiftUI content sizes.

## How it works

`BideKit/Sources/BideKit/Diagnostics/`.

- **Queue:** each process appends to its own `events-<process>.jsonl` in the
  App Group container (`Library/Caches/Diagnostics`). It opens and closes the
  file for each event, so a line is on disk before the call returns. A queue
  over 1 MB takes only errors and faults until it is sent.
- **Upload** (`DiagnosticsUploader`):
  - It seals queues by renaming them to `batch-*` and claims batches by
    renaming them to `sending-*`, so the app and the extension never send
    the same file.
  - It sends 256 KB chunks with `Authorization: Bearer <ingest token>`.
  - On network failure, the unsent part goes back to `batch-*` for next
    time; a 4xx response drops the chunk.
  - Past 4 MB on disk, the oldest batches are deleted unsent.
- **When it uploads:**
  - 5 s after a process starts.
  - When the app comes to the foreground or goes to the background.
  - When the extension becomes active (after 3 s) and when it resigns.
  - After any error.
  - On a hang.

  The app sends whatever the extension left behind.
- **Server:** `backend/diagnostics/receiver.py`, standard-library Python in
  the `bide-diagnostics` container, on 127.0.0.1:8790. Caddy routes
  `https://bide-api.trybide.app/diag/v1/*` to it. It checks the token,
  bounds every field, drops unknown fields and location-like meta, writes
  the day's file, and refuses uploads with 429 once a day passes 200 MB.

```sh
cd backend/diagnostics
docker compose up -d                  # needs .env: BIDE_DIAG_TOKEN, BIDE_DIAG_DATA, UID, GID
curl https://bide-api.trybide.app/diag/v1/health
```

The ingest token is `BideDiagnostics.ingestToken`. Like the Supabase
publishable key, it ships in the app and only keeps casual traffic out. To
rotate it, change both the Swift constant and `.env`. Builds already
installed keep the old token until they update, and their uploads get 401
and are dropped.

## App Store privacy

Uploading diagnostics must be declared in App Store Connect's App Privacy
section, as *Diagnostics → Crash Data* and *Other Diagnostic Data*. Mark them
not linked to the user and not used for tracking.
