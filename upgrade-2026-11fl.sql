-- 2026-11fl · Notification emails pause from 10 pm to 10 am; last night's come as one summary at 10 am
-- Before (2026-11ei): emails were checked from 9 am to 10 pm India time, and a notification made at night was never
-- emailed (only notifications under 3 hours old are). Ones from after 6 am went out one by one at 9 am.
-- Now:
--   - Nothing is emailed from 10 pm to 10 am India time.
--   - From 10 am, each person gets ONE "Overnight summary" email listing what came in from 9:50 pm to 10 am and is still
--     unread (the 10 minutes before 10 pm are included in case those hadn't gone out yet). As before, nothing is sent while
--     they're in the workspace: the summary goes once they've been away for a few minutes, with whatever is still unread.
--   - Single emails during the day work as before (2 to 7 minutes after the notification, if it's still unread).
-- Run in Supabase › SQL editor, then deploy the new google-sync. Safe to run more than once. Needs upgrade-2026-11ei.sql.

create or replace function public.mail_due() returns boolean
language sql stable security definer set search_path = public as $$
  select
    -- only in the day: 10 am to 10 pm India time (quiet from 10 pm to 10 am)
    (now() at time zone 'Asia/Kolkata')::time between time '10:00' and time '21:59:59'
    and (
      -- a notification unread for 2 minutes (and under 3 hours), for someone not seen in the workspace for 6 minutes
      (exists (select 1 from public.mail_sender where id = 1 and refresh_token <> '')
       and exists (select 1 from public.notifications n
                   where n.is_read = false and n.emailed_at is null and n.email_status = ''
                     and n.created_at < now() - interval '2 minutes' and n.created_at > now() - interval '3 hours'
                     and not exists (select 1 from public.presence p where p.user_id = n.user_id and p.last_seen_at > now() - interval '6 minutes')))
      -- (2026-11fl) or an overnight summary is due: something unread from last night (9:50 pm to 10 am India time),
      -- for someone not seen in the workspace for 6 minutes
      or (exists (select 1 from public.mail_sender where id = 1 and refresh_token <> '')
          and exists (select 1 from public.notifications n
                      where n.is_read = false and n.emailed_at is null and n.email_status = ''
                        and n.created_at > (((now() at time zone 'Asia/Kolkata')::date - 1) + time '21:50') at time zone 'Asia/Kolkata'
                        and n.created_at < (((now() at time zone 'Asia/Kolkata')::date) + time '10:00') at time zone 'Asia/Kolkata'
                        and not exists (select 1 from public.presence p where p.user_id = n.user_id and p.last_seen_at > now() - interval '6 minutes')))
      -- or an inbox whose Gmail push has lapsed still needs its replies checked
      or exists (select 1 from public.google_links where scopes like '%gmail.readonly%' and (gmail_watch_until is null or gmail_watch_until < now()))
      or exists (select 1 from public.mail_sender where id = 1 and refresh_token <> '' and scopes like '%gmail.readonly%'
                 and (watch_until is null or watch_until < now()))
    );
$$;
revoke all on function public.mail_due() from public, anon, authenticated;

-- check (read-only): the job is still every 5 minutes, and whether an email is due right now
select jobname, schedule from cron.job where jobname = 'tcipher-mail-due';
select public.mail_due() as email_due_now;
