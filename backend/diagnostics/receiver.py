"""Receives Bide diagnostics and appends them to daily JSONL files.

POST /diag/v1/events   {"events": [...]}  with  Authorization: Bearer <token>
GET  /diag/v1/health   200 "ok"

Standard library only, so it runs on a bare python image. Configuration
comes from the environment:

  BIDE_DIAG_TOKEN        required; matches BideDiagnostics.ingestToken
  BIDE_DIAG_DIR          where daily files go (default /data)
  BIDE_DIAG_PORT         listen port (default 8790)
  BIDE_DIAG_RETAIN_DAYS  days of files kept (default 30)
  BIDE_DIAG_DAILY_MB     per-day cap; past it, uploads get 429 (default 200)

The app already drops anything that looks like location data before it
stores an event. This drops it again, because the privacy commitment is that
the server never holds a location, and a client bug should not be able to
break it. See docs/diagnostics.md.
"""

import hmac
import json
import os
import re
import sys
import threading
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TOKEN = os.environ.get("BIDE_DIAG_TOKEN", "")
DATA_DIR = Path(os.environ.get("BIDE_DIAG_DIR", "/data"))
PORT = int(os.environ.get("BIDE_DIAG_PORT", "8790"))
RETAIN_DAYS = int(os.environ.get("BIDE_DIAG_RETAIN_DAYS", "30"))
DAILY_BYTES = int(os.environ.get("BIDE_DIAG_DAILY_MB", "200")) * 1024 * 1024

MAX_BODY = 2 * 1024 * 1024
MAX_EVENTS = 5000

LEVELS = {"debug", "info", "notice", "error", "fault"}
PROCESSES = {"app", "messages", "widgets"}
STRING_FIELDS = {
    "lvl": 16, "proc": 16, "cat": 64, "msg": 1000,
    "launch": 64, "install": 64, "build": 64, "os": 64, "device": 64,
}

# Mirrors DiagnosticsCenter.locationWords in BideKit.
LOCATION_WORDS = {
    "lat", "lng", "lon", "long", "latitude", "longitude",
    "coord", "coords", "coordinate", "coordinates", "geo",
    "location", "position", "heading", "speed", "accuracy", "altitude",
    "url", "query", "destination", "place", "address", "flight",
}
CAMEL = re.compile(r"([a-z])([A-Z])")
SPLIT = re.compile(r"[^a-z0-9]+")

write_lock = threading.Lock()
last_prune = 0.0


def location_like(key: str, value: str) -> bool:
    words = SPLIT.split(CAMEL.sub(r"\1_\2", key).lower())
    if any(word in LOCATION_WORDS for word in words):
        return True
    lowered = value.lower()
    return "lat=" in lowered or "lng=" in lowered


def clean(event, received_ms: int):
    """The event with only known fields, bounded, and nothing location-like."""
    if not isinstance(event, dict):
        return None
    out = {}
    for key, limit in STRING_FIELDS.items():
        value = event.get(key)
        if isinstance(value, str):
            out[key] = value[:limit]
    if out.get("lvl") not in LEVELS or out.get("proc") not in PROCESSES:
        return None
    if "msg" not in out:
        return None

    t = event.get("t")
    out["t"] = int(t) if isinstance(t, (int, float)) else received_ms
    seq = event.get("seq")
    out["seq"] = int(seq) if isinstance(seq, (int, float)) else 0
    out["recv"] = received_ms

    meta = event.get("meta")
    if isinstance(meta, dict):
        kept = {}
        for key, value in list(meta.items())[:30]:
            if not isinstance(key, str) or not isinstance(value, str):
                continue
            if location_like(key, value):
                continue
            kept[key[:64]] = value[:2000]
        out["meta"] = kept
    else:
        out["meta"] = {}
    return out


def prune(now: float) -> None:
    global last_prune
    if now - last_prune < 3600:
        return
    last_prune = now
    cutoff = (datetime.now(timezone.utc) - timedelta(days=RETAIN_DAYS)).strftime("%Y-%m-%d")
    for path in DATA_DIR.glob("*.jsonl"):
        if path.stem < cutoff:
            path.unlink(missing_ok=True)


class Handler(BaseHTTPRequestHandler):
    server_version = "bide-diagnostics"
    sys_version = ""

    def log_message(self, fmt, *args):
        # One line per request on stdout, without client addresses.
        sys.stdout.write("%s %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S"), fmt % args))

    def address_string(self):
        return "-"

    def reply(self, status: int, body: bytes = b"") -> None:
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):
        if self.path == "/diag/v1/health":
            self.reply(200, b"ok")
        else:
            self.reply(404)

    def do_POST(self):
        if self.path != "/diag/v1/events":
            return self.reply(404)

        supplied = self.headers.get("Authorization", "")
        if not TOKEN or not hmac.compare_digest(supplied, "Bearer " + TOKEN):
            return self.reply(401)

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self.reply(400)
        if length <= 0 or length > MAX_BODY:
            return self.reply(413)

        try:
            payload = json.loads(self.rfile.read(length))
        except (ValueError, UnicodeDecodeError):
            return self.reply(400)
        events = payload.get("events") if isinstance(payload, dict) else None
        if not isinstance(events, list) or len(events) > MAX_EVENTS:
            return self.reply(400)

        now = time.time()
        received_ms = int(now * 1000)
        lines = []
        for event in events:
            cleaned = clean(event, received_ms)
            if cleaned is not None:
                lines.append(json.dumps(cleaned, separators=(",", ":"), sort_keys=True))
        if not lines:
            return self.reply(204)

        data = ("\n".join(lines) + "\n").encode()
        day = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        path = DATA_DIR / f"{day}.jsonl"
        with write_lock:
            if path.exists() and path.stat().st_size + len(data) > DAILY_BYTES:
                return self.reply(429)
            with path.open("ab") as file:
                file.write(data)
            prune(now)
        self.reply(204)


def main() -> None:
    if not TOKEN:
        sys.exit("BIDE_DIAG_TOKEN is not set")
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"bide-diagnostics listening on :{PORT}, writing to {DATA_DIR}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
