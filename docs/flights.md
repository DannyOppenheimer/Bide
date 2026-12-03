# Flights

Someone travelling to a bide by air chooses **Flying** as their travel mode
and gives their flight number and the day it departs. Everyone in the bide
then sees an arrival that follows the flight: delays before take-off, a slow
or fast flight in the air, and the time from the gate to the destination.

## What happens when

| Stage | The traveller's phone | The server |
| --- | --- | --- |
| Entering the flight | Asks how they get to the airport, unless they are at one, and how they leave the arrival airport, unless the destination is at it; and whether they check a bag. | Stores the number, date and the two modes on their `participants` row and marks it `pending`. |
| Looking it up | Shows "Looking up UA 123". | `backend/flights` asks FlightAware for the flight and writes its airports, times, terminal, gate and baggage claim. |
| Before take-off | Tracks the trip to the departure airport with MapKit and says when to leave: two hours before departure (three if international), plus the trip. Only setting off is recorded. | Polls the flight more often as departure nears and moves the arrival with every delay. |
| In the air | Tracks nothing. The phone may be offline. | Polls every 5–45 minutes; the arrival follows FlightAware's estimate. |
| Landed | Tracks the trip from where they are to the destination, starting once the exit allowance has run from the gate arrival. | Stops polling twelve hours after arrival. |

The arrival while the flight is underway is
`gate arrival + flight_egress_seconds`, set by a trigger (`apply_flight`)
whenever either changes. `flight_egress_seconds` is worked out on the phone:

- 15 minutes to get off and out,
- 20 more with a checked bag,
- 30 more for customs, when the two airports are in different countries,
- plus MapKit's trip from the arrival airport to the destination.

The airports' coordinates and countries come from MapKit on the phone, looked
up by the code FlightAware gives. The server never has them. Until the phone
has sent an egress, the trigger allows 30 minutes.

Everyone else sees the flight on the traveller's row ("UA 123 · 25 min late",
"UA 123 · bags at 4") and gets a push when it takes off, lands, is cancelled
or diverted, or its lateness changes by a 15-minute step.

## Privacy

The flight number and date, the flight's public schedule, and the two travel
modes are the only things about a person's whereabouts the server holds. They
are on that person's participant row and go with it: when they change mode
(the trigger clears every `flight_*` column), leave the bide, or the bide is
deleted. Nothing stores a position, the aircraft's or the traveller's. Logs
and diagnostics never contain a flight number or an airport.

## FlightAware AeroAPI

The lookup is server-side on purpose: the API key stays on the server, and
the traveller's phone is offline in the air.

- **Plan:** Personal. It allows non-commercial use only and has no alerts, so
  the worker polls. A flight typically costs about 16 lookups from entry to
  landing. Watch usage on the AeroAPI portal.
- **Call:** `GET /flights/{ident}?ident_type=designator&start=…&end=…`, for
  the departure day. AeroAPI looks about 10 days back and 2 days ahead; a
  flight entered further ahead waits, at no cost, until the day before.
- **Refusals:** a 401, 403 or 429 pauses every lookup for 30 minutes.

## Setting it up

1. **The key** is in `~/selfhost/bide/secrets/flightaware-key.txt`, the key
   alone. The container runs as uid 1000 and mounts it read-only. Keep it
   unwritable by others:
   ```sh
   chmod 644 ~/selfhost/bide/secrets/flightaware-key.txt
   ```
2. **Apply the migrations**, in order:
   ```sh
   for f in 20261203130000_flight_tracking 20261203140000_delete_finished_bides; do
     docker exec -i bide-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
       < backend/supabase/migrations/$f.sql
   done
   docker exec bide-db psql -U postgres -c "notify pgrst, 'reload schema'"
   ```
3. **Write `backend/flights/.env`**, which is git-ignored:
   ```sh
   BIDE_FLIGHTS_DATABASE_URL=postgresql://postgres:<POSTGRES_PASSWORD from ~/selfhost/bide/.env>@bide-db:5432/postgres
   AEROAPI_KEY_FILE=/home/danny/selfhost/bide/secrets/flightaware-key.txt
   ```
4. **Start it**, and rebuild the push worker, which sends the flight pushes
   and deletes finished bides:
   ```sh
   (cd backend/flights && docker compose up -d --build)
   (cd backend/push && docker compose up -d --build)
   docker logs -f bide-flights
   ```

## Checking it

`docker logs bide-flights` prints a line per lookup: the flight's status and
how many rows it updated, never which flight. The logic is tested
without the network:

```sh
cd backend/flights && python3 -m unittest -v
```

`backend/run-tests.sh` covers the trigger, the privacy rules and the cleanup.
