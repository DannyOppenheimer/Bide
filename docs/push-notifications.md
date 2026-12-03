# Push notifications

When someone joins, answers, sets off, arrives or leaves a bide, or its plan
changes, everyone else in it gets a push at once. The push shows a short
line, such as "Sam is coming to Joe's", and carries `content-available`, so
the app refreshes on arrival, whether it is open, in the background, or has
to be woken. ETA updates alone push nothing: they come every few minutes from
every traveller, and the apps poll for them while open.

A flight is the exception: when someone's flight takes off, lands, is
cancelled or diverted, or its lateness moves by a 15-minute step, everyone
else gets a push ("Sam's flight is running 25 min late"), and the traveller's
own phone gets a silent one so it switches what it tracks. See
docs/flights.md.

## How it fits together

1. **Database:** triggers on `participants` and `bides` (migration
   `20261203120000_push_notifications.sql`) raise `pg_notify('bide_push', …)`.
   The payload is identifiers, statuses and a display name, never a location.
2. **Worker** (`backend/push/worker.py`, container `bide-push`): listens on
   that channel, looks up the bide's other participants and their devices,
   and sends through APNs with token authentication. It drops tokens that
   APNs reports dead. Every ten minutes it also runs
   `delete_finished_bides()`, which deletes bides six hours past due that
   nobody is still on the way to (see backend/README.md).
3. **App** (`Bide/App/Services/PushController.swift`):
   - Asks for notification permission after sign-in, and registers with APNs
     either way.
   - Stores the token with the `register_device` RPC. Debug builds register
     it as `sandbox`; TestFlight and App Store builds as `production`.
   - Refreshes on every push.

## Setting it up

### Apple Developer account (once)

1. **Enable the capability:** Certificates, Identifiers & Profiles →
   Identifiers → `app.trybide.bide` → enable **Push Notifications** and save.
   This invalidates the current provisioning profiles; the next Codemagic
   build fetches new ones (`fetch-signing-files --create`).
2. **Create the key:** Keys → **+** → name it "Bide APNs" and tick
   **Apple Push Notifications service (APNs)**.
   - Download the `.p8`. Apple offers it only once.
   - Note the **Key ID**. The team ID is `FYL86KHVDH`.
3. **Store the key** on the server, outside the repo, readable by uid 1000:
   ```sh
   mkdir -p ~/selfhost/bide/secrets
   mv ~/Downloads/AuthKey_XXXXXXXXXX.p8 ~/selfhost/bide/secrets/
   chmod 644 ~/selfhost/bide/secrets/AuthKey_XXXXXXXXXX.p8
   ```

### Server

1. **Apply the migration** (additive: a column, an RPC and two triggers):
   ```sh
   docker exec -i bide-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
     < backend/supabase/migrations/20261203120000_push_notifications.sql
   docker exec bide-db psql -U postgres -c "notify pgrst, 'reload schema'"
   ```
   The second command makes PostgREST see the new `register_device` RPC.
2. **Write `backend/push/.env`**, which is git-ignored:
   ```sh
   BIDE_PUSH_DATABASE_URL=postgresql://postgres:<POSTGRES_PASSWORD from ~/selfhost/bide/.env>@bide-db:5432/postgres
   APNS_TEAM_ID=FYL86KHVDH
   APNS_KEY_ID=XXXXXXXXXX
   APNS_KEY_FILE=/home/danny/selfhost/bide/secrets/AuthKey_XXXXXXXXXX.p8
   ```
   Without the three `APNS_` lines the worker runs dry and logs what it would
   send.
3. **Start it:**
   ```sh
   cd backend/push && docker compose up -d --build
   docker logs -f bide-push
   ```

## Checking it

`docker logs bide-push` prints a line per change: the kind of change, the
bide, and how many devices it reached. On the phones, `backend/diagnostics/bide-logs -c push`
shows registration and every push-driven refresh.

A push sent to the wrong environment fails with `BadDeviceToken`, and the
worker drops that token. The phone registers it again on its next launch.
That only happens if a build's environment and its registration disagree,
which the `#if DEBUG` switch in `PushController` prevents.
