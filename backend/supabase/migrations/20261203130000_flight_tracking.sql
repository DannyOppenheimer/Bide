-- Flying as a travel mode.
--
-- Someone flying gives their flight number and the date it departs. backend/flights
-- looks the flight up with FlightAware and writes its public schedule and status
-- into the same row; a trigger turns the gate arrival into the person's
-- `eta_timestamp`. The phone adds the time from the gate to the destination
-- (`flight_egress_seconds`), which it works out from the arrival airport and the
-- destination, never from where the person is.
--
-- The privacy exception (see CLAUDE.md and backend/README.md): a flight number
-- and date say where somebody will be, so the server holds them, and the
-- flight's airports and times, only while the row exists. Nothing here is a
-- participant's own position, and nothing stores the aircraft's.


-- 1. The mode -----------------------------------------------------------------

alter table public.participants drop constraint participants_mode_check;
alter table public.participants
  add constraint participants_mode_check
    check (mode in ('driving', 'walking', 'cycling', 'transit', 'flying'));

comment on column public.participants.mode is
  'Travel mode. Ground modes set the re-anchor cadence (5 min driving and transit, 10 min walking and cycling); flying takes its arrival from the flight.';


-- 2. Columns ------------------------------------------------------------------

alter table public.participants
  -- What the traveller enters. Written by their own devices.
  add column flight_number text
    check (flight_number ~ '^[A-Z0-9]{2}[A-Z]?[0-9]{1,4}[A-Z]?$'),
  add column flight_date date,
  add column flight_access_mode text
    check (flight_access_mode in ('driving', 'walking', 'cycling', 'transit')),
  add column flight_egress_mode text
    check (flight_egress_mode in ('driving', 'walking', 'cycling', 'transit')),
  add column flight_checked_bag boolean not null default false,
  add column flight_egress_seconds integer
    check (flight_egress_seconds between 0 and 86400),
  -- What FlightAware says. Written by backend/flights.
  add column flight_status text
    check (flight_status in ('pending', 'not_found', 'scheduled', 'departed', 'airborne',
                             'landed', 'arrived', 'cancelled', 'diverted')),
  add column flight_checked_at timestamptz,
  add column flight_from text check (char_length(flight_from) <= 8),
  add column flight_from_name text check (char_length(flight_from_name) <= 120),
  add column flight_to text check (char_length(flight_to) <= 8),
  add column flight_to_name text check (char_length(flight_to_name) <= 120),
  add column flight_departs_at timestamptz,
  add column flight_departs_scheduled_at timestamptz,
  add column flight_arrives_at timestamptz,
  add column flight_arrives_scheduled_at timestamptz,
  add column flight_terminal text check (char_length(flight_terminal) <= 16),
  add column flight_gate text check (char_length(flight_gate) <= 16),
  add column flight_baggage_claim text check (char_length(flight_baggage_claim) <= 16);

comment on column public.participants.flight_number is
  'Airline designator and number, such as UA123. Privacy exception: held only while this row exists. Never logged.';
comment on column public.participants.flight_date is
  'Departure date in the departure airport''s time zone, as the traveller entered it.';
comment on column public.participants.flight_access_mode is
  'How they get to the departure airport. Null when they were already there.';
comment on column public.participants.flight_egress_mode is
  'How they get from the arrival airport to the destination. Null when the destination is at the airport.';
comment on column public.participants.flight_egress_seconds is
  'Gate to destination: getting off, bags, customs, then the trip. Worked out on the phone from the arrival airport and the destination.';
comment on column public.participants.flight_status is
  'pending until backend/flights has looked the flight up, then FlightAware''s progress. Written only by backend/flights.';
comment on column public.participants.flight_arrives_at is
  'Best estimate of gate arrival: actual, else estimated, else scheduled. eta_timestamp follows it.';


-- 3. Keeping the row consistent -------------------------------------------------
--
-- * A row that is not flying holds no flight data at all.
-- * A new flight number or date starts the lookup again: the old flight's
--   status, times and the ETA drawn from them no longer describe anything.
-- * When the flight's arrival or the egress time changes, the ETA is
--   recomputed. Otherwise the phone's own write stands: after the gate
--   arrival, it times the trip out of the airport itself.

create or replace function public.apply_flight()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_egress integer;
begin
  if new.mode <> 'flying' then
    new.flight_number := null;
    new.flight_date := null;
    new.flight_access_mode := null;
    new.flight_egress_mode := null;
    new.flight_checked_bag := false;
    new.flight_egress_seconds := null;
    new.flight_status := null;
    new.flight_checked_at := null;
    new.flight_from := null;
    new.flight_from_name := null;
    new.flight_to := null;
    new.flight_to_name := null;
    new.flight_departs_at := null;
    new.flight_departs_scheduled_at := null;
    new.flight_arrives_at := null;
    new.flight_arrives_scheduled_at := null;
    new.flight_terminal := null;
    new.flight_gate := null;
    new.flight_baggage_claim := null;
    return new;
  end if;

  if tg_op = 'INSERT'
     or new.flight_number is distinct from old.flight_number
     or new.flight_date is distinct from old.flight_date then
    new.flight_status := case
      when new.flight_number is null or new.flight_date is null then null
      else 'pending'
    end;
    new.flight_checked_at := null;
    new.flight_from := null;
    new.flight_from_name := null;
    new.flight_to := null;
    new.flight_to_name := null;
    new.flight_departs_at := null;
    new.flight_departs_scheduled_at := null;
    new.flight_arrives_at := null;
    new.flight_arrives_scheduled_at := null;
    new.flight_terminal := null;
    new.flight_gate := null;
    new.flight_baggage_claim := null;

    if tg_op = 'UPDATE' and old.flight_arrives_at is not null then
      new.eta_timestamp := null;
      new.baseline_eta := null;
      new.travel_seconds := null;
    end if;

    -- backend/flights looks it up at once rather than on its next round.
    if new.flight_status = 'pending' then
      perform pg_notify('bide_flight', json_build_object(
        'bide_id', new.bide_id,
        'user_id', new.user_id
      )::text);
    end if;
    return new;
  end if;

  if new.flight_arrives_at is not null and (
       new.flight_arrives_at is distinct from old.flight_arrives_at
       or new.flight_arrives_scheduled_at is distinct from old.flight_arrives_scheduled_at
       or new.flight_egress_seconds is distinct from old.flight_egress_seconds
       or new.flight_status is distinct from old.flight_status
     ) then
    -- Half an hour from the gate until the phone has worked out the real figure.
    v_egress := coalesce(new.flight_egress_seconds, 1800);
    new.eta_timestamp := new.flight_arrives_at + make_interval(secs => v_egress);
    -- Delays are graded against the schedule, fixed the first time it is known.
    new.baseline_eta := coalesce(
      old.baseline_eta,
      coalesce(new.flight_arrives_scheduled_at, new.flight_arrives_at) + make_interval(secs => v_egress)
    );
    new.travel_seconds := greatest(0, extract(epoch from new.eta_timestamp - now()))::integer;
  end if;

  return new;
end;
$$;

comment on function public.apply_flight() is
  'Clears flight data from rows that are not flying, restarts the lookup when the flight changes, and derives eta_timestamp from the flight''s arrival.';

revoke execute on function public.apply_flight() from public, anon, authenticated;

drop trigger if exists participants_apply_flight on public.participants;
create trigger participants_apply_flight
  before insert or update on public.participants
  for each row execute function public.apply_flight();


-- 4. Pushes -------------------------------------------------------------------
--
-- Replaces the function from 20261203120000_push_notifications.sql, adding:
--
--   flight    the flight took off, landed, was cancelled or diverted, or its
--             lateness moved into a different 15-minute step.
--
-- `late_minutes` is how far the gate arrival is behind schedule. The worker
-- words it ("running 30 min late"); times would need the reader's time zone.

create or replace function public.notify_participant_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
  v_row public.participants;
  v_late integer;
  v_old_late integer;
begin
  if tg_op = 'INSERT' then
    v_kind := 'joined';
    v_row := new;
  elsif tg_op = 'DELETE' then
    v_kind := 'removed';
    v_row := old;
  elsif new.status is distinct from old.status then
    v_kind := 'status';
    v_row := new;
  elsif old.left_at is null and new.left_at is not null then
    v_kind := 'departed';
    v_row := new;
  elsif new.mode = 'flying' then
    v_late := floor(extract(epoch from new.flight_arrives_at - new.flight_arrives_scheduled_at) / 60);
    v_old_late := floor(extract(epoch from old.flight_arrives_at - old.flight_arrives_scheduled_at) / 60);
    if new.flight_status is distinct from old.flight_status
       and new.flight_status in ('departed', 'airborne', 'landed', 'arrived', 'cancelled', 'diverted') then
      v_kind := 'flight';
    elsif new.flight_status in ('scheduled', 'departed', 'airborne')
          and floor(greatest(v_late, 0) / 15.0) is distinct from floor(greatest(v_old_late, 0) / 15.0) then
      v_kind := 'flight';
    else
      return null;
    end if;
    v_row := new;
  else
    return null;
  end if;

  perform pg_notify('bide_push', json_build_object(
    'kind', v_kind,
    'bide_id', v_row.bide_id,
    'user_id', v_row.user_id,
    'status', v_row.status,
    'old_status', case when tg_op = 'UPDATE' then old.status end,
    'name', v_row.display_name,
    'flight_status', case when v_kind = 'flight' then v_row.flight_status end,
    'old_flight_status', case when v_kind = 'flight' then old.flight_status end,
    'late_minutes', case when v_kind = 'flight' then v_late end,
    'old_late_minutes', case when v_kind = 'flight' then v_old_late end
  )::text);
  return null;
end;
$$;

revoke execute on function public.notify_participant_change() from public, anon, authenticated;
