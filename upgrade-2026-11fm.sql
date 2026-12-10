-- 2026-11fm · At night (10 pm to 10 am) chat messages are still emailed; everything else waits for the 10 am summary
-- Before (2026-11fl): nothing was emailed from 10 pm to 10 am India time; it all came in the 10 am summary.
-- Now: from 10 pm to 10 am, a chat message (direct, group or channel) unread for 2 minutes is emailed as usual, to
-- someone not in the workspace. Task and other notifications still wait for the summary. Gmail reply checks stay day-only.
-- Run in Supabase › SQL editor, then deploy the new google-sync. Safe to run more than once. Needs upgrade-2026-11fl.sql.

create or replace function public.mail_due() returns boolean
language sql stable security definer set search_path = public as $$
  select
    -- (2026-11fm) at night (10 pm to 10 am India time): only a chat message due for an email
    (not ((now() at time zone 'Asia/Kolkata')::time between time '10:00' and time '21:59:59')
     and exists (select 1 from public.mail_sender where id = 1 and refresh_token <> '')
     and exists (select 1 from public.notifications n
                 where n.is_read = false and n.emailed_at is null and n.email_status = '' and n.tbl = 'chat'
                   and n.created_at < now() - interval '2 minutes' and n.created_at > now() - interval '3 hours'
                   and not exists (select 1 from public.presence p where p.user_id = n.user_id and p.last_seen_at > now() - interval '6 minutes')))
    or
    -- in the day: 10 am to 10 pm India time
    ((now() at time zone 'Asia/Kolkata')::time between time '10:00' and time '21:59:59'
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
    ));
$$;
revoke all on function public.mail_due() from public, anon, authenticated;

-- check (read-only)
select (select schedule from cron.job where jobname = 'tcipher-mail-due') as schedule,
       public.mail_due() as email_due_now,
       position('n.tbl = ''chat''' in pg_get_functiondef('public.mail_due()'::regprocedure)) > 0 as night_chat_check;
