"""What the flights worker decides, without the network or the database.

Kept apart from worker.py so it can be tested with nothing installed:

    python3 -m unittest discover -s backend/flights

FlightAware's AeroAPI describes a flight with scheduled, estimated and actual
times for four events: out (leaves the gate), off (takes off), on (lands) and
in (reaches the gate). Bide cares about the gate arrival; the rest decide the
status and how often to look again.
"""

from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from typing import Optional
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

# When only a landing time is known, the gate is about this far behind it.
TAXI_IN = timedelta(minutes=7)

# AeroAPI's /flights/{ident} reaches this far either side of today.
LOOKBACK = timedelta(days=10)
LOOKAHEAD = timedelta(days=2)

# Statuses after which the flight is not looked up again.
FINAL = {"arrived", "cancelled"}
# Give up on a flight this long after it was due at the gate.
GIVE_UP_AFTER = timedelta(hours=12)


@dataclass(frozen=True)
class Flight:
    """One flight as Bide stores it on a participant row."""

    status: str
    origin: Optional[str]
    origin_name: Optional[str]
    destination: Optional[str]
    destination_name: Optional[str]
    departs_at: Optional[datetime]
    departs_scheduled_at: Optional[datetime]
    arrives_at: Optional[datetime]
    arrives_scheduled_at: Optional[datetime]
    terminal: Optional[str]
    gate: Optional[str]
    baggage_claim: Optional[str]


def parse_time(value) -> Optional[datetime]:
    if not value:
        return None
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None


def clip(value, limit: int) -> Optional[str]:
    if value is None:
        return None
    text = str(value).strip()
    return text[:limit] or None


def first(*values):
    return next((value for value in values if value is not None), None)


def local_departure_date(raw: dict) -> Optional[date]:
    """The scheduled departure's date at the departure airport."""
    departs = parse_time(first(raw.get("scheduled_out"), raw.get("scheduled_off")))
    if departs is None:
        return None
    zone_name = (raw.get("origin") or {}).get("timezone")
    try:
        zone = ZoneInfo(zone_name) if zone_name else timezone.utc
    except (ZoneInfoNotFoundError, ValueError):
        zone = timezone.utc
    return departs.astimezone(zone).date()


def pick(flights: list, on: date) -> Optional[dict]:
    """The flight departing on `on`, local time, among a flight number's
    flights on several days. Two on one day (rare) means the earlier."""
    matches = [raw for raw in flights if local_departure_date(raw) == on]
    if not matches:
        return None
    return min(matches, key=lambda raw: parse_time(first(raw.get("scheduled_out"), raw.get("scheduled_off")))
               or datetime.max.replace(tzinfo=timezone.utc))


def status_of(raw: dict) -> str:
    if raw.get("cancelled"):
        return "cancelled"
    # A diverted flight's gate arrival is at the wrong airport.
    if raw.get("diverted"):
        return "diverted"
    if raw.get("actual_in"):
        return "arrived"
    if raw.get("actual_on"):
        return "landed"
    if raw.get("actual_off"):
        return "airborne"
    if raw.get("actual_out"):
        return "departed"
    return "scheduled"


def airport_code(airport: Optional[dict]) -> Optional[str]:
    if not airport:
        return None
    return clip(first(airport.get("code_iata"), airport.get("code")), 8)


def describe(raw: dict) -> Flight:
    """Reduces an AeroAPI flight to what Bide keeps."""
    landed = parse_time(first(raw.get("actual_on"), raw.get("estimated_on")))
    arrives = first(
        parse_time(raw.get("actual_in")),
        parse_time(raw.get("estimated_in")),
        landed + TAXI_IN if landed else None,
        parse_time(raw.get("scheduled_in")),
    )
    scheduled_on = parse_time(raw.get("scheduled_on"))
    arrives_scheduled = first(
        parse_time(raw.get("scheduled_in")),
        scheduled_on + TAXI_IN if scheduled_on else None,
    )
    origin = raw.get("origin") or {}
    destination = raw.get("destination") or {}
    return Flight(
        status=status_of(raw),
        origin=airport_code(origin),
        origin_name=clip(origin.get("name"), 120),
        destination=airport_code(destination),
        destination_name=clip(destination.get("name"), 120),
        departs_at=first(
            parse_time(raw.get("actual_out")),
            parse_time(raw.get("estimated_out")),
            parse_time(raw.get("scheduled_out")),
            parse_time(raw.get("actual_off")),
            parse_time(raw.get("estimated_off")),
            parse_time(raw.get("scheduled_off")),
        ),
        departs_scheduled_at=first(parse_time(raw.get("scheduled_out")), parse_time(raw.get("scheduled_off"))),
        arrives_at=arrives,
        arrives_scheduled_at=arrives_scheduled,
        terminal=clip(raw.get("terminal_destination"), 16),
        gate=clip(raw.get("gate_destination"), 16),
        baggage_claim=clip(raw.get("baggage_claim"), 16),
    )


def lookup_window(on: date, now: datetime) -> Optional[tuple]:
    """The (start, end) dates to ask AeroAPI about, end exclusive, or None
    while the flight is too far ahead (or behind) for it to answer.

    A day either side of the departure date allows for time zones. The window
    opens the day before departure, when AeroAPI's reach covers all of it."""
    start = max(on - timedelta(days=1), (now - LOOKBACK).date() + timedelta(days=1))
    end = min(on + timedelta(days=2), (now + LOOKAHEAD).date())
    if start >= end or on >= end:
        return None
    return start, end


def interval(status: str, departs_at: Optional[datetime], arrives_at: Optional[datetime],
             now: datetime) -> timedelta:
    """How long to leave a flight before looking again: rarely while it is far
    off, every few minutes as it lands."""
    if status == "scheduled" and departs_at:
        until = departs_at - now
        if until > timedelta(hours=12):
            return timedelta(hours=6)
        if until > timedelta(hours=3):
            return timedelta(hours=2)
        if until > timedelta(minutes=45):
            return timedelta(minutes=30)
        return timedelta(minutes=15)
    if status in ("departed", "airborne") and arrives_at:
        until = arrives_at - now
        if until > timedelta(hours=2):
            return timedelta(minutes=45)
        if until > timedelta(minutes=45):
            return timedelta(minutes=20)
        if until > timedelta(0):
            return timedelta(minutes=10)
        return timedelta(minutes=5)
    if status == "landed":
        return timedelta(minutes=5)
    if status == "diverted":
        return timedelta(hours=1)
    if status == "not_found":
        return timedelta(hours=6)
    # Pending after a failed attempt, or a status without the times it needs.
    return timedelta(minutes=15)


def next_check(status: Optional[str], flight_date: date, checked_at: Optional[datetime],
               departs_at: Optional[datetime], arrives_at: Optional[datetime],
               now: datetime) -> Optional[datetime]:
    """When to look this flight up next, or None to stop."""
    if status is None or status in FINAL:
        return None
    if arrives_at and now > arrives_at + GIVE_UP_AFTER:
        return None
    if status in ("pending", "not_found") and flight_date < (now - timedelta(days=1)).date():
        return None
    if status == "pending" and lookup_window(flight_date, now) is None:
        # Too far ahead: wait for AeroAPI's window to open.
        opens = datetime.combine(flight_date - timedelta(days=1), datetime.min.time(), timezone.utc)
        return max(opens, now)
    if checked_at is None:
        return now
    return checked_at + interval(status, departs_at, arrives_at, now)
