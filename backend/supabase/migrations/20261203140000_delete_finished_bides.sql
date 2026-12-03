-- Deleting bides that are over.
--
-- Nothing deleted a shared bide: no one person may (it is everyone's plan), so
-- each stayed forever, with who met whom, where and when. The apps stopped
-- showing it six hours after it was due; now the server deletes it too, and
-- with it every participant row, flight numbers included.
--
-- A bide is over once both are true:
--
--   * it is more than six hours past its scheduled time (or its creation, for
--     an ASAP bide), which is when the apps stop showing it; and
--   * nobody is still on the way to it. Someone is on the way if they have
--     accepted and either
--       - set off, or are flying, and their row changed in the last 24 hours:
--         a traveller's phone writes an ETA every few minutes; or
--       - are flying, the flight has not arrived or been cancelled, and it
--         departs no earlier than yesterday. backend/flights may leave a row
--         alone for days before a flight far in the future.
--
-- BideState.isExpired in BideKit applies the same rule, so the apps and the
-- server agree on when a bide ends. backend/push runs this every ten minutes.
--
-- Deleting the bide, not its participant rows one by one, is deliberate: the
-- push worker ignores a removal from a bide that no longer exists, so nobody is
-- told "Sam isn't coming any more" about a meetup that simply finished.

create or replace function public.delete_finished_bides()
returns integer
language sql
security definer
set search_path = ''
as $$
  with finished as (
    delete from public.bides b
     where coalesce(b.scheduled_for, b.created_at) < now() - interval '6 hours'
       and not exists (
         select 1
           from public.participants p
          where p.bide_id = b.id
            and p.status = 'accepted'
            and (
              (p.updated_at > now() - interval '24 hours'
                 and (p.left_at is not null or p.mode = 'flying'))
              or (p.mode = 'flying'
                    and p.flight_status in ('pending', 'scheduled', 'departed', 'airborne', 'landed')
                    and p.flight_date >= (now() - interval '1 day')::date)
            )
       )
    returning 1
  )
  select count(*)::integer from finished;
$$;

comment on function public.delete_finished_bides() is
  'Deletes bides six hours past due that nobody is still travelling to. Returns how many. Run by backend/push.';

revoke execute on function public.delete_finished_bides() from public, anon, authenticated;
