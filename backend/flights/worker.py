"""Looks up flights for people flying to a bide and writes what FlightAware says.

Each participant who is flying has a flight number and departure date on their
row. This worker asks FlightAware's AeroAPI about each flight, as often as
flights.next_check says (rarely while it is far off, every few minutes as it
lands), and writes the flight's airports, times and status back to every row
on that flight. A trigger (migration 20261203130000_flight_tracking.sql)
turns the gate arrival into the person's ETA and raises the pushes.

A new or changed flight number raises `bide_flight`, so it is looked up at
once rather than on the next round.

Environment:

  BIDE_FLIGHTS_DATABASE_URL  postgres URL with access to public.* (superuser)
  AEROAPI_KEY_PATH           file holding the AeroAPI key, alone
  AEROAPI_URL                default https://aeroapi.flightaware.com/aeroapi

Without a key it looks nothing up and says so. Never log a flight number with
anything that identifies the person: the flight is the one thing the server
knows about where somebody will be.
"""

import asyncio
import logging
import os
from dataclasses import asdict
from datetime import datetime, timedelta, timezone

import httpx
import psycopg

import flights

CHANNEL = "bide_flight"
DATABASE_URL = os.environ["BIDE_FLIGHTS_DATABASE_URL"]
KEY_PATH = os.environ.get("AEROAPI_KEY_PATH", "")
API_URL = os.environ.get("AEROAPI_URL", "https://aeroapi.flightaware.com/aeroapi")

# How often the worker wakes to see what is due, when nothing wakes it sooner.
ROUND = 60
# After a failed lookup, leave that flight this long.
RETRY_AFTER = timedelta(minutes=5)
# After AeroAPI refuses the key or the account, leave every flight this long.
REFUSED_PAUSE = timedelta(minutes=30)

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("bide-flights")


class Refused(Exception):
    """AeroAPI refused the key or the account (401, 403) or throttled it (429)."""


class AeroAPI:

    def __init__(self):
        self.key = None
        if KEY_PATH and os.path.exists(KEY_PATH):
            self.key = open(KEY_PATH).read().strip() or None
        self.client = httpx.AsyncClient(base_url=API_URL, timeout=20,
                                        headers={"x-apikey": self.key or ""})

    async def flights(self, number: str, start, end) -> list:
        """The flights with this number departing between start and end (dates)."""
        response = await self.client.get(
            f"/flights/{number}",
            params={"ident_type": "designator", "start": start.isoformat(),
                    "end": end.isoformat(), "max_pages": 1},
        )
        if response.status_code in (401, 403, 429):
            # Only the status: the body may echo the request, flight number and all.
            raise Refused(str(response.status_code))
        # An unknown designator comes back as 400 or 404 rather than as no flights.
        if response.status_code in (400, 404):
            return []
        response.raise_for_status()
        return response.json().get("flights") or []


UPDATE = """
update public.participants
   set flight_status = %(status)s,
       flight_checked_at = now(),
       flight_from = %(origin)s,
       flight_from_name = %(origin_name)s,
       flight_to = %(destination)s,
       flight_to_name = %(destination_name)s,
       flight_departs_at = %(departs_at)s,
       flight_departs_scheduled_at = %(departs_scheduled_at)s,
       flight_arrives_at = %(arrives_at)s,
       flight_arrives_scheduled_at = %(arrives_scheduled_at)s,
       flight_terminal = %(terminal)s,
       flight_gate = %(gate)s,
       flight_baggage_claim = %(baggage_claim)s
 where mode = 'flying' and flight_number = %(number)s and flight_date = %(date)s
"""

NOT_FOUND = """
update public.participants
   set flight_status = 'not_found', flight_checked_at = now()
 where mode = 'flying' and flight_number = %(number)s and flight_date = %(date)s
"""

# Everyone on a flight that is still worth asking about. One lookup serves
# them all, however many bides they are in.
ACTIVE = """
select flight_number, flight_date,
       min(flight_status) filter (where flight_status = 'pending') is not null as has_new,
       max(flight_status) as status,
       min(flight_checked_at) as checked_at,
       min(flight_departs_at) as departs_at,
       min(flight_arrives_at) as arrives_at
  from public.participants
 where mode = 'flying'
   and status = 'accepted'
   and flight_number is not null
   and flight_date is not null
   and flight_status not in ('arrived', 'cancelled')
 group by flight_number, flight_date
"""


class Worker:

    def __init__(self, api: AeroAPI):
        self.api = api
        # (number, date) -> when a failed lookup may be tried again.
        self.backoff: dict = {}
        self.paused_until = None

    async def round(self, db: psycopg.AsyncConnection) -> None:
        now = datetime.now(timezone.utc)
        if self.paused_until and now < self.paused_until:
            return

        async with db.cursor() as cur:
            await cur.execute(ACTIVE)
            rows = await cur.fetchall()

        for number, flight_date, has_new, status, checked_at, departs_at, arrives_at in rows:
            # A traveller who has just entered this flight needs it now, even
            # if others on it were looked up a minute ago.
            due = now if has_new else flights.next_check(
                status, flight_date, checked_at, departs_at, arrives_at, now)
            if due is None or due > now:
                continue
            if self.backoff.get((number, flight_date), now) > now:
                continue
            try:
                await self.look_up(db, number, flight_date, now)
            except Refused as error:
                log.error("AeroAPI refused the request (%s); pausing for %s", error, REFUSED_PAUSE)
                self.paused_until = now + REFUSED_PAUSE
                return
            except (httpx.HTTPError, ValueError) as error:
                log.warning("lookup failed (%s); retrying in %s", type(error).__name__, RETRY_AFTER)
                self.backoff[(number, flight_date)] = now + RETRY_AFTER

    async def look_up(self, db, number: str, flight_date, now: datetime) -> None:
        window = flights.lookup_window(flight_date, now)
        if window is None:
            # Not yet within AeroAPI's reach; next_check waits for it.
            return
        found = flights.pick(await self.api.flights(number, *window), flight_date)
        async with db.cursor() as cur:
            if found is None:
                await cur.execute(NOT_FOUND, {"number": number, "date": flight_date})
                log.info("no matching flight; marked %s rows not found", cur.rowcount)
                return
            flight = flights.describe(found)
            await cur.execute(UPDATE, {**asdict(flight), "number": number, "date": flight_date})
            log.info("flight %s; updated %s rows", flight.status, cur.rowcount)


async def run(worker: Worker) -> None:
    listener = await psycopg.AsyncConnection.connect(DATABASE_URL, autocommit=True)
    db = await psycopg.AsyncConnection.connect(DATABASE_URL, autocommit=True)
    try:
        await listener.execute(f"listen {CHANNEL}")
        log.info("listening on %s", CHANNEL)
        while True:
            await worker.round(db)
            # Wakes early when someone enters a new flight.
            async for _ in listener.notifies(timeout=ROUND, stop_after=1):
                pass
    finally:
        await listener.close()
        await db.close()


async def main() -> None:
    api = AeroAPI()
    if api.key is None:
        log.error("no AeroAPI key at %r; not looking any flights up", KEY_PATH)
        while True:
            await asyncio.sleep(3600)
    worker = Worker(api)
    delay = 1
    while True:
        try:
            await run(worker)
        except (psycopg.OperationalError, OSError) as error:
            log.warning("database connection lost (%s); retrying in %ss", error, delay)
            await asyncio.sleep(delay)
            delay = min(delay * 2, 60)
        else:
            delay = 1


if __name__ == "__main__":
    asyncio.run(main())
