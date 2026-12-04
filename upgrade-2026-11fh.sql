-- upgrade-2026-11fh: outside testers.
-- Someone from outside the company who tests a project gets their own login (invited by an admin in Admin › Users ›
-- Outside testers). After signing in they see only the tester portal: a form to report a bug, suggestion or question on
-- the projects they were given, and the reports THEY sent, with a simple status and the replies the team sends them.
--
-- How a tester is kept out of everything else (the same approach as the client portal, upgrade-2026-11bt):
-- - A tester login is a profile with tester_for set (the team member their reports go to). Such a profile is ALWAYS
--   "inactive" as a staff account (enforced below), so every existing rule, list, live channel and job that needs an
--   active staff member leaves it out. Access to the tester portal is a separate switch: tester_active.
-- - Testers get no direct access to any table. They read and write only through the tester_* functions below, which
--   return only tickets the tester created themselves.
-- - Their reports are tickets with channel 'Tester', assigned to tester_for, with no client set: they never appear in
--   a client's portal. The assignee can hand them on to anyone in the team as usual; the tester isn't told who.
-- - Team comments on a tester's ticket are internal unless sent with "Reply to tester" (comments.client_visible).
-- - From a signed-in session nobody (not even an admin) can change tester_for, tester_projects or tester_active; only
--   the admin-users function (server side) does that.
-- - A tester only ever receives notifications from the functions here, never from the staff app.
--
-- Needs upgrade-2026-11bt.sql (client portal) first. Run in Supabase › SQL Editor. Safe to run more than once.
-- Changes no existing data.

-- ---------- columns ----------
alter table public.profiles add column if not exists tester_for uuid references public.profiles(id) on delete set null;
alter table public.profiles add column if not exists tester_projects uuid[] not null default '{}';
alter table public.profiles add column if not exists tester_active boolean not null default false;
create index if not exists profiles_tester on public.profiles (tester_for) where tester_for is not null;
create index if not exists tickets_tester on public.tickets (created_by, updated_at desc) where channel = 'Tester';

-- ---------- a tester login can never be a staff (or client) login ----------
create or replace function public.profiles_tester_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  -- from a signed-in session (the app), these never change; the admin-users function (server key) sets them
  if auth.uid() is not null then
    if tg_op = 'UPDATE' then
      new.tester_for := old.tester_for; new.tester_projects := old.tester_projects; new.tester_active := old.tester_active;
    else
      new.tester_for := null; new.tester_projects := '{}'; new.tester_active := false;
    end if;
  end if;
  if new.tester_for is not null then
    new.is_active := false; new.is_admin := false; new.role_id := null; new.vertical := null; new.permissions := null;
    new.client_id := null; new.portal_active := false;
  end if;
  return new;
end $$;
drop trigger if exists profiles_tester_guard on public.profiles;
create trigger profiles_tester_guard before insert or update on public.profiles for each row execute function public.profiles_tester_guard();

-- the signed-in person, if they're an outside tester with access turned on
create or replace function public.tester_me()
returns uuid language sql stable security definer set search_path = public as $$
  select p.id from public.profiles p where p.id = auth.uid() and p.tester_for is not null and p.tester_active
$$;
revoke execute on function public.tester_me() from public, anon;
grant execute on function public.tester_me() to authenticated;

-- ---------- notifications to clients and testers only come from their portal's functions ----------
create or replace function public.notifications_client_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or coalesce(current_setting('tc.portal', true), '') = 'on' then return new; end if;
  if exists (select 1 from public.profiles where id = new.user_id and (client_id is not null or tester_for is not null)) then return null; end if;
  return new;
end $$;

create or replace function public.tester_notify(p_user uuid, p_title text, p_body text, p_ticket uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.profiles where id = p_user and tester_for is not null and tester_active) then return; end if;
  perform set_config('tc.portal', 'on', true);
  insert into public.notifications (user_id, title, body, tbl, entity_id) values (p_user, left(p_title, 200), left(coalesce(p_body, ''), 300), 'tickets', p_ticket);
  perform set_config('tc.portal', 'off', true);
end $$;
revoke execute on function public.tester_notify(uuid, text, text, uuid) from public, anon, authenticated;

-- tell the team member a tester reports to (admins if that person's account is off)
create or replace function public.tester_notify_team(p_tester uuid, p_title text, p_body text, p_ticket uuid, p_also uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare ids uuid[];
begin
  select array_agg(distinct x) into ids from unnest(array[(select tester_for from public.profiles where id = p_tester), p_also]) x
  where x is not null and exists (select 1 from public.profiles q where q.id = x and q.is_active);
  if ids is null then select array_agg(id) into ids from public.profiles where is_admin and is_active; end if;
  insert into public.notifications (user_id, title, body, tbl, entity_id)
  select x, left(p_title, 200), left(coalesce(p_body, ''), 300), 'tickets', p_ticket from unnest(coalesce(ids, '{}')) x;
end $$;
revoke execute on function public.tester_notify_team(uuid, text, text, uuid, uuid) from public, anon, authenticated;

-- ---------- keep the tester posted: status changes and replies sent to them ----------
create or replace function public.ticket_portal_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status is distinct from old.status and new.client_visible then
    -- a client's ticket (unchanged from 2026-11bt)
    if new.client_id is not null and public.portal_client() is null then
      perform public.portal_notify(new.client_id,
        case new.status when 'Resolved' then 'Resolved: ' when 'Closed' then 'Closed: ' when 'Waiting on client' then 'We need your input: ' else 'Update: ' end || new.title,
        'Status: ' || case new.status when 'Open' then 'Received' when 'Waiting on client' then 'Waiting on you' else new.status end, 'tickets', new.id);
    end if;
    -- an outside tester's report (2026-11fh)
    if new.channel = 'Tester' and new.created_by is not null and public.tester_me() is null then
      perform public.tester_notify(new.created_by,
        case new.status when 'Resolved' then 'Fixed, please retest: ' when 'Closed' then 'Closed: ' when 'Waiting on client' then 'We need your input: ' else 'Update: ' end || new.title,
        'Status: ' || case new.status when 'Open' then 'Received' when 'In progress' then 'Being worked on' when 'Waiting on client' then 'Waiting on you'
          when 'Resolved' then 'Fixed: please retest' else new.status end, new.id);
    end if;
  end if;
  return new;
end $$;

create or replace function public.comment_portal_reply()
returns trigger language plpgsql security definer set search_path = public as $$
declare t record;
begin
  if new.tbl <> 'tickets' or not new.client_visible then return new; end if;
  if exists (select 1 from public.profiles where id = new.author_id and (client_id is not null or tester_for is not null)) then return new; end if;
  select * into t from public.tickets where id = new.entity_id;
  if not found or not t.client_visible then return new; end if;
  if t.client_id is not null then
    perform public.portal_notify(t.client_id, 'Reply from the team: ' || t.title, left(new.body, 140), 'tickets', t.id);
  elsif t.channel = 'Tester' and t.created_by is not null then
    perform public.tester_notify(t.created_by, 'Reply from the team: ' || t.title, left(new.body, 140), t.id);
  end if;
  return new;
end $$;

-- ---------- what the tester portal reads ----------
-- the same shape as portal_overview, so the portal pages can show it
create or replace function public.tester_overview()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare me uuid := public.tester_me(); p record;
begin
  if me is null then raise exception 'This page is for outside testers.' using errcode = '42501'; end if;
  select * into p from public.profiles where id = me;
  return jsonb_build_object(
    'tester', true,
    'me', jsonb_build_object('id', p.id, 'name', p.full_name, 'email', p.email, 'phone', coalesce(p.phone, ''), 'email_notifications', p.email_notifications),
    'client', jsonb_build_object('id', null, 'name', ''),
    'owner', (select jsonb_build_object('name', o.full_name, 'email', o.email, 'phone', coalesce(o.phone, ''), 'title', coalesce(o.title, ''))
              from public.profiles o where o.id = p.tester_for and o.is_active),
    'projects', coalesce((select jsonb_agg(jsonb_build_object('id', pr.id, 'name', pr.name) order by pr.name)
      from public.projects pr where pr.id = any (p.tester_projects)), '[]'::jsonb),
    'tickets', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'title', t.title, 'kind', t.kind, 'status', t.status, 'priority', t.priority,
        'project', pr.name, 'project_id', t.project_id, 'created_at', t.created_at, 'updated_at', t.updated_at, 'opened_by', p.full_name, 'from_portal', true,
        'replies', (select count(*) from public.comments cm where cm.tbl = 'tickets' and cm.entity_id = t.id and (cm.client_visible or cm.author_id = me)),
        'last_reply_at', (select max(cm.created_at) from public.comments cm where cm.tbl = 'tickets' and cm.entity_id = t.id and (cm.client_visible or cm.author_id = me)))
        order by t.updated_at desc)
      from public.tickets t left join public.projects pr on pr.id = t.project_id
      where t.created_by = me and t.channel = 'Tester' and t.client_visible), '[]'::jsonb),
    'meetings', '[]'::jsonb, 'requests', '[]'::jsonb, 'releases', '[]'::jsonb, 'proposals', '[]'::jsonb, 'files', '[]'::jsonb);
end $$;

create or replace function public.tester_ticket(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare me uuid := public.tester_me(); t record;
begin
  if me is null then raise exception 'This page is for outside testers.' using errcode = '42501'; end if;
  select * into t from public.tickets where id = p_id and created_by = me and channel = 'Tester' and client_visible;
  if not found then return null; end if;
  return jsonb_build_object(
    'id', t.id, 'title', t.title, 'kind', t.kind, 'status', t.status, 'priority', t.priority, 'description', coalesce(t.description, ''),
    'project', (select name from public.projects where id = t.project_id), 'created_at', t.created_at, 'updated_at', t.updated_at, 'resolved_at', t.resolved_at,
    'opened_by', (select full_name from public.profiles where id = me),
    'comments', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'body', c.body, 'created_at', c.created_at,
        'author', case when c.author_id = me then 'You' else 'Tcipher team' end, 'mine', c.author_id = me, 'team', c.author_id is distinct from me) order by c.created_at)
      from public.comments c where c.tbl = 'tickets' and c.entity_id = t.id and (c.client_visible or c.author_id = me)), '[]'::jsonb),
    'files', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name, 'size', f.size, 'mime', f.mime, 'path', f.path, 'created_at', f.created_at,
        'by', 'You', 'from_team', false) order by f.created_at)
      from public.files f where f.tbl = 'tickets' and f.entity_id = t.id and f.storage = 'supabase' and f.path like 'tester/' || me::text || '/%'), '[]'::jsonb));
end $$;

-- ---------- what the tester portal writes ----------
create or replace function public.tester_new_ticket(p_kind text, p_title text, p_details text, p_priority text, p_project uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := public.tester_me(); p record; nid uuid; lead uuid;
begin
  if me is null then raise exception 'This page is for outside testers.' using errcode = '42501'; end if;
  select * into p from public.profiles where id = me;
  if p_kind not in ('Bug', 'Requirement', 'Question') then raise exception 'Pick bug, suggestion or question.' using errcode = '22023'; end if;
  p_title := btrim(coalesce(p_title, ''));
  if char_length(p_title) not between 3 and 200 then raise exception 'Give it a short title (3 to 200 characters).' using errcode = '22023'; end if;
  if char_length(coalesce(p_details, '')) > 8000 then raise exception 'The details are too long (8,000 characters at most).' using errcode = '22023'; end if;
  if p_priority not in ('Low', 'Medium', 'High', 'Critical') then p_priority := 'Medium'; end if;
  -- only the projects they were given; with exactly one, that's the one
  if p_project is null and coalesce(array_length(p.tester_projects, 1), 0) = 1 then p_project := p.tester_projects[1]; end if;
  if p_project is not null and not (p_project = any (p.tester_projects)) then raise exception 'Pick one of your projects.' using errcode = '22023'; end if;
  if p_project is null and coalesce(array_length(p.tester_projects, 1), 0) > 1 then raise exception 'Pick the project.' using errcode = '22023'; end if;
  if (select count(*) from public.tickets where created_by = me and created_at > now() - interval '1 day') >= 150 then
    raise exception 'That’s a lot for one day. Please send the rest tomorrow, or as one list.' using errcode = '22023'; end if;
  select id into lead from public.profiles where id = p.tester_for and is_active;
  insert into public.tickets (title, description, client_id, project_id, priority, status, channel, assignee_id, created_by, kind, client_visible)
  values (p_title, coalesce(p_details, ''), null, p_project, p_priority, 'Open', 'Tester', lead, me, p_kind, true)
  returning id into nid;
  perform public.tester_notify_team(me, coalesce(nullif(p.full_name, ''), 'An outside tester') || ' (outside tester) reported a ' ||
      case p_kind when 'Requirement' then 'suggestion' else lower(p_kind) end || ': ' || p_title,
    coalesce((select name || ' · ' from public.projects where id = p_project), '') || left(coalesce(p_details, ''), 140), nid);
  return nid;
end $$;

create or replace function public.tester_reply(p_ticket uuid, p_body text)
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := public.tester_me(); t record; nid uuid; who text;
begin
  if me is null then raise exception 'This page is for outside testers.' using errcode = '42501'; end if;
  select * into t from public.tickets where id = p_ticket and created_by = me and channel = 'Tester' and client_visible;
  if not found then raise exception 'That item isn’t available.' using errcode = '22023'; end if;
  p_body := btrim(coalesce(p_body, ''));
  if p_body = '' or char_length(p_body) > 4000 then raise exception 'Write a message (4,000 characters at most).' using errcode = '22023'; end if;
  insert into public.comments (tbl, entity_id, body, author_id, client_visible) values ('tickets', t.id, p_body, me, true) returning id into nid;
  -- an answer moves it along; a message on something finished opens it again (e.g. "still broken after the fix")
  if t.status = 'Waiting on client' then update public.tickets set status = 'In progress' where id = t.id;
  elsif t.status in ('Resolved', 'Closed') then update public.tickets set status = 'Open', resolved_at = null where id = t.id;
  else update public.tickets set updated_at = now() where id = t.id; end if;
  select full_name into who from public.profiles where id = me;
  -- whoever has it now, and the person the tester reports to
  perform public.tester_notify_team(me, coalesce(nullif(who, ''), 'The outside tester') || ' replied on ' || t.title, left(p_body, 140), t.id, t.assignee_id);
  return nid;
end $$;

-- record a file the tester uploaded to their own folder (tester/<their id>/...)
create or replace function public.tester_attach(p_ticket uuid, p_path text, p_name text, p_size bigint, p_mime text)
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := public.tester_me(); nid uuid;
begin
  if me is null then raise exception 'This page is for outside testers.' using errcode = '42501'; end if;
  if p_path not like 'tester/' || me::text || '/%' or p_path like '%..%' then raise exception 'That file can’t be added here.' using errcode = '22023'; end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'files' and o.name = p_path) then raise exception 'The upload didn’t finish. Try again.' using errcode = '22023'; end if;
  if not exists (select 1 from public.tickets where id = p_ticket and created_by = me and channel = 'Tester' and client_visible) then raise exception 'That item isn’t available.' using errcode = '22023'; end if;
  if coalesce(p_size, 0) > 52428800 then raise exception 'Files can be up to 50 MB.' using errcode = '22023'; end if;
  insert into public.files (tbl, entity_id, name, path, size, mime, uploaded_by, storage)
  values ('tickets', p_ticket, left(coalesce(nullif(btrim(p_name), ''), 'file'), 200), p_path, coalesce(p_size, 0), left(coalesce(p_mime, ''), 120), me, 'supabase')
  returning id into nid;
  return nid;
end $$;

do $x$ declare f text; begin
  foreach f in array array['tester_overview()', 'tester_ticket(uuid)', 'tester_new_ticket(text, text, text, text, uuid)', 'tester_reply(uuid, text)',
    'tester_attach(uuid, text, text, bigint, text)'] loop
    execute 'revoke execute on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $x$;

-- ---------- files: each tester reads and uploads only in their own folder ----------
drop policy if exists "tester files read" on storage.objects;
create policy "tester files read" on storage.objects for select to authenticated
  using (bucket_id = 'files' and public.tester_me() is not null and name like 'tester/' || auth.uid()::text || '/%');
drop policy if exists "tester files upload" on storage.objects;
create policy "tester files upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'files' and public.tester_me() is not null and name like 'tester/' || auth.uid()::text || '/%');

-- check (read-only)
select (select count(*) from information_schema.columns where table_schema = 'public' and table_name = 'profiles' and column_name in ('tester_for', 'tester_projects', 'tester_active')) as tester_columns,
       (select count(*) from pg_trigger where tgname = 'profiles_tester_guard') as guard,
       (select count(*) from pg_proc where proname like 'tester\_%') as tester_functions;
