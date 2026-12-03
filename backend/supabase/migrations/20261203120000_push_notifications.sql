-- Push notifications.
--
-- 1. Devices register their APNs token, and which APNs server it belongs to.
-- 2. Every change other participants should hear about at once raises a
--    `bide_push` notification. backend/push listens for it and sends APNs
--    pushes to everyone else in the bide.
--
-- The notification carries identifiers and statuses only. As everywhere in
-- this schema, nothing here is a participant's location.


-- 1. Device registration -----------------------------------------------------

alter table public.devices
  add column if not exists apns_environment text not null default 'production'
    check (apns_environment in ('production', 'sandbox'));

comment on column public.devices.apns_environment is
  'APNs server for the token: sandbox for builds run from Xcode, production for TestFlight and the App Store.';

-- Security definer because a phone's token moves to whoever signs in on it,
-- and the update policy would refuse to take over another account's row.
create or replace function public.register_device(p_apns_token text, p_environment text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := (select auth.uid());
begin
  if v_user_id is null then
    raise exception 'register_device needs a signed-in user' using errcode = '42501';
  end if;
  if p_environment not in ('production', 'sandbox') then
    raise exception 'unknown APNs environment: %', p_environment using errcode = '22023';
  end if;
  if p_apns_token !~ '^[0-9a-f]{32,200}$' then
    raise exception 'not an APNs device token' using errcode = '22023';
  end if;

  insert into public.devices (user_id, apns_token, apns_environment)
  values (v_user_id, p_apns_token, p_environment)
  on conflict (apns_token) do update
    set user_id = excluded.user_id,
        apns_environment = excluded.apns_environment,
        updated_at = now();
end;
$$;

comment on function public.register_device(text, text) is
  'Routes pushes for this device token to the caller, taking it over from any earlier account.';

revoke execute on function public.register_device(text, text) from public, anon;
grant execute on function public.register_device(text, text) to authenticated;


-- 2. Change notifications ----------------------------------------------------
--
-- Kinds:
--   joined    a participant row was added (status says how they answered)
--   status    a participant's answer or arrival changed
--   departed  a participant set off (left_at was first recorded)
--   removed   a participant left the bide
--   plan      the destination or time changed
--
-- ETA updates alone raise nothing: they come every few minutes from every
-- traveller, and the apps poll for them while open.

create or replace function public.notify_participant_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_kind text;
  v_row public.participants;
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
  else
    return null;
  end if;

  perform pg_notify('bide_push', json_build_object(
    'kind', v_kind,
    'bide_id', v_row.bide_id,
    'user_id', v_row.user_id,
    'status', v_row.status,
    'old_status', case when tg_op = 'UPDATE' then old.status end,
    'name', v_row.display_name
  )::text);
  return null;
end;
$$;

drop trigger if exists participants_notify_push on public.participants;
create trigger participants_notify_push
  after insert or update or delete on public.participants
  for each row execute function public.notify_participant_change();

create or replace function public.notify_plan_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.destination_name is distinct from old.destination_name
     or new.lat is distinct from old.lat
     or new.lng is distinct from old.lng
     or new.scheduled_for is distinct from old.scheduled_for then
    perform pg_notify('bide_push', json_build_object(
      'kind', 'plan',
      'bide_id', new.id,
      -- Whoever made the change is told nothing about it.
      'user_id', (select auth.uid())
    )::text);
  end if;
  return null;
end;
$$;

drop trigger if exists bides_notify_push on public.bides;
create trigger bides_notify_push
  after update on public.bides
  for each row execute function public.notify_plan_change();

revoke execute on function public.notify_participant_change() from public, anon, authenticated;
revoke execute on function public.notify_plan_change() from public, anon, authenticated;
