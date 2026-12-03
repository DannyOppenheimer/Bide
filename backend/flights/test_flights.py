"""Tests for flights.py: python3 -m unittest discover -s backend/flights"""

import unittest
from datetime import date, datetime, timedelta, timezone

import flights

UTC = timezone.utc


def at(text: str) -> datetime:
    return datetime.fromisoformat(text).replace(tzinfo=UTC)


# Shaped like AeroAPI's /flights/{ident} entries, trimmed to the fields used.
EVENING_FLIGHT = {
    "ident": "UAL123",
    "cancelled": False,
    "diverted": False,
    "origin": {"code": "KJFK", "code_iata": "JFK", "name": "John F Kennedy Intl",
               "timezone": "America/New_York"},
    "destination": {"code": "KSFO", "code_iata": "SFO", "name": "San Francisco Intl",
                    "timezone": "America/Los_Angeles"},
    # 21:30 in New York on 3 December is 02:30 UTC on the 4th.
    "scheduled_out": "2026-12-04T02:30:00Z",
    "estimated_out": "2026-12-04T02:50:00Z",
    "actual_out": None,
    "scheduled_off": "2026-12-04T02:45:00Z",
    "actual_off": None,
    "scheduled_on": "2026-12-04T08:35:00Z",
    "estimated_on": "2026-12-04T08:55:00Z",
    "actual_on": None,
    "scheduled_in": "2026-12-04T08:45:00Z",
    "estimated_in": "2026-12-04T09:05:00Z",
    "actual_in": None,
    "terminal_destination": "3",
    "gate_destination": "F12",
    "baggage_claim": "4",
}


class PickTests(unittest.TestCase):

    def test_matches_the_departure_date_where_the_flight_leaves(self):
        next_day = dict(EVENING_FLIGHT, scheduled_out="2026-12-05T02:30:00Z")
        picked = flights.pick([next_day, EVENING_FLIGHT], date(2026, 12, 3))
        self.assertIs(picked, EVENING_FLIGHT)

    def test_utc_date_does_not_count(self):
        self.assertIsNone(flights.pick([EVENING_FLIGHT], date(2026, 12, 4)))

    def test_unknown_time_zone_falls_back_to_utc(self):
        raw = dict(EVENING_FLIGHT, origin={"code": "XXXX", "timezone": "Not/AZone"})
        self.assertEqual(flights.local_departure_date(raw), date(2026, 12, 4))


class DescribeTests(unittest.TestCase):

    def test_scheduled_flight(self):
        flight = flights.describe(EVENING_FLIGHT)
        self.assertEqual(flight.status, "scheduled")
        self.assertEqual(flight.origin, "JFK")
        self.assertEqual(flight.destination, "SFO")
        self.assertEqual(flight.arrives_at, at("2026-12-04T09:05:00"))
        self.assertEqual(flight.arrives_scheduled_at, at("2026-12-04T08:45:00"))
        self.assertEqual(flight.departs_at, at("2026-12-04T02:50:00"))
        self.assertEqual(flight.departs_scheduled_at, at("2026-12-04T02:30:00"))
        self.assertEqual((flight.terminal, flight.gate, flight.baggage_claim), ("3", "F12", "4"))

    def test_actual_times_win(self):
        raw = dict(EVENING_FLIGHT, actual_out="2026-12-04T02:55:00Z", actual_off="2026-12-04T03:10:00Z",
                   actual_on="2026-12-04T09:00:00Z", actual_in="2026-12-04T09:12:00Z")
        flight = flights.describe(raw)
        self.assertEqual(flight.status, "arrived")
        self.assertEqual(flight.arrives_at, at("2026-12-04T09:12:00"))
        self.assertEqual(flight.departs_at, at("2026-12-04T02:55:00"))

    def test_progress(self):
        cases = [
            ({"actual_out": "2026-12-04T02:55:00Z"}, "departed"),
            ({"actual_out": "x", "actual_off": "2026-12-04T03:10:00Z"}, "airborne"),
            ({"actual_off": "x", "actual_on": "2026-12-04T09:00:00Z"}, "landed"),
            ({"cancelled": True}, "cancelled"),
            ({"diverted": True, "actual_in": "2026-12-04T09:12:00Z"}, "diverted"),
        ]
        for changes, expected in cases:
            self.assertEqual(flights.status_of(dict(EVENING_FLIGHT, **changes)), expected)

    def test_landing_time_stands_in_for_a_missing_gate_time(self):
        raw = dict(EVENING_FLIGHT, estimated_in=None, scheduled_in=None)
        flight = flights.describe(raw)
        self.assertEqual(flight.arrives_at, at("2026-12-04T08:55:00") + flights.TAXI_IN)
        self.assertEqual(flight.arrives_scheduled_at, at("2026-12-04T08:35:00") + flights.TAXI_IN)

    def test_missing_airports_and_long_values(self):
        raw = dict(EVENING_FLIGHT, origin=None, destination={"code": "KSFO"}, gate_destination="G" * 40)
        flight = flights.describe(raw)
        self.assertIsNone(flight.origin)
        self.assertEqual(flight.destination, "KSFO")
        self.assertEqual(len(flight.gate), 16)


class WindowTests(unittest.TestCase):

    def test_tomorrow_is_in_reach(self):
        now = at("2026-12-03T12:00:00")
        self.assertEqual(flights.lookup_window(date(2026, 12, 4), now), (date(2026, 12, 3), date(2026, 12, 5)))

    def test_further_ahead_is_not(self):
        now = at("2026-12-03T12:00:00")
        self.assertIsNone(flights.lookup_window(date(2026, 12, 5), now))

    def test_today_reaches_back_a_day(self):
        now = at("2026-12-03T12:00:00")
        self.assertEqual(flights.lookup_window(date(2026, 12, 3), now), (date(2026, 12, 2), date(2026, 12, 5)))


class NextCheckTests(unittest.TestCase):

    now = at("2026-12-03T12:00:00")

    def check(self, status, *, flight_date=date(2026, 12, 3), checked_at=None, departs_at=None, arrives_at=None):
        return flights.next_check(status, flight_date, checked_at, departs_at, arrives_at, self.now)

    def test_a_new_flight_is_looked_up_at_once(self):
        self.assertEqual(self.check("pending"), self.now)

    def test_a_flight_far_ahead_waits_for_the_window(self):
        due = self.check("pending", flight_date=date(2026, 12, 10))
        self.assertEqual(due, at("2026-12-09T00:00:00"))

    def test_finished_flights_are_left_alone(self):
        for status in ("arrived", "cancelled", None):
            self.assertIsNone(self.check(status, checked_at=self.now))

    def test_gives_up_on_a_flight_long_overdue(self):
        self.assertIsNone(self.check("airborne", checked_at=self.now, arrives_at=self.now - timedelta(hours=13)))

    def test_gives_up_on_an_unknown_flight_once_its_day_is_gone(self):
        self.assertIsNone(self.check("not_found", flight_date=date(2026, 12, 1), checked_at=self.now))

    def test_checks_more_often_as_the_flight_nears(self):
        checked = self.now - timedelta(minutes=1)

        def gap(status, **times):
            return self.check(status, checked_at=checked, **times) - checked

        self.assertEqual(gap("scheduled", departs_at=self.now + timedelta(hours=20)), timedelta(hours=6))
        self.assertEqual(gap("scheduled", departs_at=self.now + timedelta(hours=5)), timedelta(hours=2))
        self.assertEqual(gap("scheduled", departs_at=self.now + timedelta(hours=1)), timedelta(minutes=30))
        self.assertEqual(gap("scheduled", departs_at=self.now + timedelta(minutes=20)), timedelta(minutes=15))
        self.assertEqual(gap("airborne", arrives_at=self.now + timedelta(hours=4)), timedelta(minutes=45))
        self.assertEqual(gap("airborne", arrives_at=self.now + timedelta(hours=1)), timedelta(minutes=20))
        self.assertEqual(gap("airborne", arrives_at=self.now + timedelta(minutes=20)), timedelta(minutes=10))
        self.assertEqual(gap("landed"), timedelta(minutes=5))

    def test_a_typical_flight_costs_about_twenty_lookups(self):
        # Booked six hours out, three hours in the air, looked up as due.
        departs = self.now + timedelta(hours=6)
        arrives = departs + timedelta(hours=3)
        clock, checked, lookups, status = self.now, None, 0, "pending"
        while True:
            due = flights.next_check(status, date(2026, 12, 3), checked,
                                     departs, arrives, clock)
            if due is None:
                break
            clock, checked, lookups = due, due, lookups + 1
            status = ("scheduled" if clock < departs else
                      "airborne" if clock < arrives - flights.TAXI_IN else
                      "landed" if clock < arrives else "arrived")
        self.assertLess(lookups, 25)


if __name__ == "__main__":
    unittest.main()
