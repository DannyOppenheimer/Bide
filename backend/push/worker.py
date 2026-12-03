"""Sends APNs pushes for changes in a bide to everyone else in it.

Listens on the `bide_push` channel, which the triggers in migrations
20261203120000_push_notifications.sql and 20261203130000_flight_tracking.sql
notify on: someone joined, answered, set off, arrived or left, the plan
changed, or a traveller's flight took off, landed or slipped. Each push shows
a short line ("Sam is coming to Joe's") and carries `content-available`, so
the app refreshes as it arrives. The traveller's own phone gets a silent push
for their flight's progress, so it starts timing the trip out of the airport
as soon as the plane is in.

Every ten minutes it also deletes the bides that are over (see migration
20261203140000_delete_finished_bides.sql).

Environment:

  BIDE_PUSH_DATABASE_URL  postgres URL with access to public.* (superuser)
  APNS_TEAM_ID            Apple Developer team ID
  APNS_KEY_ID             ID of the APNs auth key
  APNS_KEY_PATH           path to that key's .p8 file
  APNS_TOPIC              bundle ID (default app.trybide.bide)

Without a key, it runs dry: it logs what it would send. Notifications raised
while it is down are lost; the apps catch up by polling.
"""

import asyncio
import json
import logging
import os
import time

import httpx
import jwt
import psycopg

CHANNEL = "bide_push"
# How often finished bides are deleted.
SWEEP_EVERY = 10 * 60
DATABASE_URL = os.environ["BIDE_PUSH_DATABASE_URL"]
TEAM_ID = os.environ.get("APNS_TEAM_ID", "")
KEY_ID = os.environ.get("APNS_KEY_ID", "")
KEY_PATH = os.environ.get("APNS_KEY_PATH", "")
TOPIC = os.environ.get("APNS_TOPIC", "app.trybide.bide")

HOSTS = {
    "production": "https://api.push.apple.com",
    "sandbox": "https://api.sandbox.push.apple.com",
}
# Tokens APNs will never deliver to again.
DEAD_TOKEN_REASONS = {"BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"}

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("bide-push")


class APNs:
    """Token-authenticated HTTP/2 client for both APNs environments."""

    def __init__(self):
        self.key = open(KEY_PATH).read() if KEY_PATH and os.path.exists(KEY_PATH) else None
        self.dry_run = not (self.key and TEAM_ID and KEY_ID)
        self.clients = {env: httpx.AsyncClient(http2=True, base_url=url, timeout=15) for env, url in HOSTS.items()}
        self._token = None
        self._minted = 0.0

    def bearer(self) -> str:
        # Apple accepts a token for an hour and rejects minting more than
        # one every 20 minutes.
        if self._token is None or time.time() - self._minted > 40 * 60:
            self._minted = time.time()
            self._token = jwt.encode(
                {"iss": TEAM_ID, "iat": int(self._minted)},
                self.key,
                algorithm="ES256",
                headers={"kid": KEY_ID},
            )
        return self._token

    async def send(self, environment: str, token: str, payload: dict, alert: bool, collapse_id: str):
        """Returns (status, reason)."""
        if self.dry_run:
            log.info("dry run: would send to %s…%s (%s): %s", token[:6], token[-4:], environment, json.dumps(payload))
            return 200, None
        headers = {
            "authorization": f"bearer {self.bearer()}",
            "apns-topic": TOPIC,
            "apns-push-type": "alert" if alert else "background",
            "apns-priority": "10" if alert else "5",
            "apns-collapse-id": collapse_id[:64],
        }
        response = await self.clients[environment].post(f"/3/device/{token}", json=payload, headers=headers)
        reason = None
        if response.content:
            try:
                reason = response.json().get("reason")
            except ValueError:
                reason = response.text[:100]
        return response.status_code, reason


def describe(event: dict, destination: str, name: str):
    """The line shown for an event, or None for a silent refresh."""
    kind = event.get("kind")
    status = event.get("status")
    if kind == "plan":
        return f"The plan for {destination} changed"
    if kind == "departed":
        return f"{name} has set off for {destination}"
    if kind == "flight":
        return describe_flight(event, name)
    if kind == "removed":
        if event.get("status") in ("accepted", "arrived"):
            return f"{name} isn't coming to {destination} any more"
        return None
    if kind in ("joined", "status"):
        if status == "accepted":
            return f"{name} is coming to {destination}"
        if status == "declined":
            return f"{name} can't make it to {destination}"
        if status == "arrived":
            return f"{name} is at {destination}"
        if status == "watching":
            return f"{name} is following your trip to {destination}"
    return None


def describe_flight(event: dict, name: str):
    """The line for a traveller's flight. Lateness rather than times: the
    server does not know the reader's time zone."""
    status = event.get("flight_status")
    old = event.get("old_flight_status")
    if status != old:
        if status == "airborne":
            return f"{name}'s flight has taken off"
        # Polling can miss the landing and see the gate arrival first.
        if status == "landed" or (status == "arrived" and old in ("scheduled", "departed", "airborne")):
            return f"{name} has landed"
        if status == "cancelled":
            return f"{name}'s flight was cancelled"
        if status == "diverted":
            return f"{name}'s flight was diverted"
        return None
    late = event.get("late_minutes") or 0
    old_late = event.get("old_late_minutes") or 0
    if late >= 15:
        return f"{name}'s flight is running {late // 5 * 5} min late"
    if old_late >= 15:
        return f"{name}'s flight is back on time"
    return None


async def wake_traveller(event: dict, db: psycopg.AsyncConnection, apns: APNs) -> None:
    """A silent push to the traveller's own phones: their app stops timing the
    trip to the departure airport once the flight leaves, and starts timing
    the one out of the arrival airport once it lands."""
    if event.get("flight_status") == event.get("old_flight_status"):
        return
    async with db.cursor() as cur:
        await cur.execute(
            "select apns_token, apns_environment from public.devices where user_id = %s",
            (event.get("user_id"),),
        )
        devices = await cur.fetchall()
    bide_id = event.get("bide_id")
    payload = {"aps": {"content-available": 1}, "bide_id": bide_id, "kind": "flight"}
    for token, environment in devices:
        try:
            await apns.send(environment, token, payload, alert=False, collapse_id=f"{bide_id}-flight")
        except httpx.HTTPError as error:
            log.warning("APNs request failed: %s", error)


async def handle(event: dict, db: psycopg.AsyncConnection, apns: APNs) -> None:
    bide_id = event.get("bide_id")
    actor = event.get("user_id")
    if not bide_id:
        return

    async with db.cursor() as cur:
        await cur.execute("select destination_name from public.bides where id = %s", (bide_id,))
        row = await cur.fetchone()
        if row is None:
            return
        destination = row[0]

    if event.get("kind") == "flight":
        await wake_traveller(event, db, apns)

    async with db.cursor() as cur:
        # Everyone else still in it. Someone who declined hears nothing more.
        await cur.execute(
            """
            select d.apns_token, d.apns_environment
              from public.participants p
              join public.devices d on d.user_id = p.user_id
             where p.bide_id = %s
               and p.user_id is distinct from %s
               and p.status <> 'declined'
            """,
            (bide_id, actor),
        )
        devices = await cur.fetchall()

    if not devices:
        log.info("%s %s: nobody else to tell", event.get("kind"), bide_id[:8])
        return

    name = (event.get("name") or "").strip() or "Someone"
    line = describe(event, destination, name)
    aps = {"content-available": 1, "thread-id": bide_id}
    if line:
        aps.update({"alert": {"title": "Bide", "body": line}, "sound": "default"})
    payload = {"aps": aps, "bide_id": bide_id, "kind": event.get("kind")}

    sent = 0
    for token, environment in devices:
        try:
            status, reason = await apns.send(
                environment, token, payload, alert=line is not None, collapse_id=f"{bide_id}-{actor}"
            )
        except httpx.HTTPError as error:
            log.warning("APNs request failed: %s", error)
            continue
        if status == 200:
            sent += 1
        elif status == 410 or reason in DEAD_TOKEN_REASONS:
            async with db.cursor() as cur:
                await cur.execute("delete from public.devices where apns_token = %s", (token,))
            log.info("dropped a dead token (%s)", reason or status)
        else:
            log.warning("APNs refused a push: %s %s", status, reason)
    log.info("%s %s: %s of %s pushed%s", event.get("kind"), bide_id[:8], sent, len(devices),
             "" if line else " (silent)")


async def run(apns: APNs) -> None:
    listener = await psycopg.AsyncConnection.connect(DATABASE_URL, autocommit=True)
    db = await psycopg.AsyncConnection.connect(DATABASE_URL, autocommit=True)
    try:
        await listener.execute(f"listen {CHANNEL}")
        log.info("listening on %s%s", CHANNEL, " (dry run: no APNs key)" if apns.dry_run else "")
        async for notification in listener.notifies():
            try:
                await handle(json.loads(notification.payload), db, apns)
            except Exception:
                log.exception("could not handle %s", notification.payload[:200])
    finally:
        await listener.close()
        await db.close()


async def sweep() -> None:
    """Deletes finished bides every ten minutes, on its own connection."""
    while True:
        try:
            async with await psycopg.AsyncConnection.connect(DATABASE_URL, autocommit=True) as db:
                while True:
                    async with db.cursor() as cur:
                        await cur.execute("select public.delete_finished_bides()")
                        (deleted,) = await cur.fetchone()
                    if deleted:
                        log.info("deleted %s finished bides", deleted)
                    await asyncio.sleep(SWEEP_EVERY)
        except (psycopg.OperationalError, OSError) as error:
            log.warning("sweep lost the database (%s); retrying in a minute", error)
        except psycopg.errors.UndefinedFunction:
            log.error("delete_finished_bides is missing; apply migration 20261203140000")
            return
        await asyncio.sleep(60)


async def main() -> None:
    apns = APNs()
    # Kept referenced so the task is not collected.
    sweeper = asyncio.create_task(sweep())
    delay = 1
    while True:
        try:
            await run(apns)
        except (psycopg.OperationalError, OSError) as error:
            log.warning("database connection lost (%s); retrying in %ss", error, delay)
            await asyncio.sleep(delay)
            delay = min(delay * 2, 60)
        else:
            delay = 1


if __name__ == "__main__":
    asyncio.run(main())
