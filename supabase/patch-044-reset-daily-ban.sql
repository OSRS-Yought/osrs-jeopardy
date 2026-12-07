-- Patch 044: the admin can reset a player's daily board, and ban or unban a player (Jeff, Dec 7).
-- Run in the SQL Editor; safe to run twice.

-- ── Reset today's daily board for one player ──
-- Deletes their run and every clue they played today, and takes back what finishing paid them (finish, score bonus,
-- streak, and any score bonus from an accepted dispute), so they can play today's board again from the start.
-- Only today: earlier days have been ranked and their prizes paid.
create or replace function public.admin_daily_reset(p_user uuid) returns bigint
language plpgsql security definer set search_path = public as $$
declare d date := public.daily_day(); r daily_runs; back bigint := 0;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into r from daily_runs where user_id = p_user and day = d for update;
  if not found then raise exception 'They haven''t started today''s board'; end if;
  select coalesce(sum(amount), 0) into back from bank_ledger
    where user_id = p_user and kind = 'daily' and created_at >= r.started_at and note like 'Daily board: %';
  if back <> 0 then
    insert into bank_ledger (user_id, amount, kind, note) values (p_user, -back, 'correction', 'Daily board reset by the admin');
  end if;
  delete from daily_plays where user_id = p_user and day = d;
  delete from daily_runs where user_id = p_user and day = d;
  insert into admin_audit (action, user_id, details, note)
  values ('daily_reset', p_user, jsonb_build_object('day', d, 'score', r.score, 'finished', r.finished_at is not null, 'money', -back),
          'Daily board reset');
  return back;
end $$;
revoke all on function public.admin_daily_reset(uuid) from public, anon;
grant execute on function public.admin_daily_reset(uuid) to authenticated;

-- ── Bans ──
-- A ban signs the player out and stops them signing back in (Supabase Auth's own ban), takes them out of any lobby
-- they're waiting in, and refuses new seats, daily boards, play-along answers and suggestions straight away (their
-- current sign-in can last up to an hour before it runs out). Games already played, scores and bank stay as they are.
alter table public.profiles add column if not exists banned_at timestamptz;

create or replace function public.is_banned(p_user uuid) returns boolean language sql stable security definer set search_path = public as
  $$ select exists (select 1 from profiles where id = p_user and banned_at is not null) $$;

create or replace function public.refuse_banned() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_banned(new.user_id) then raise exception 'This account is banned'; end if;
  return new;
end $$;

do $$ declare t text; begin
  foreach t in array array['game_players', 'daily_runs', 'daily_plays', 'watch_plays'] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists %I on public.%I', t || '_refuse_banned', t);
      execute format('create trigger %I before insert on public.%I for each row execute function public.refuse_banned()', t || '_refuse_banned', t);
    end if;
  end loop;
end $$;

-- suggestions name their writer in suggested_by
create or replace function public.refuse_banned_suggestion() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_banned(new.suggested_by) then raise exception 'This account is banned'; end if;
  return new;
end $$;
do $$ begin
  if exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'suggestions' and column_name = 'suggested_by') then
    drop trigger if exists suggestions_refuse_banned on public.suggestions;
    create trigger suggestions_refuse_banned before insert on public.suggestions for each row execute function public.refuse_banned_suggestion();
  end if;
end $$;

-- Supabase Auth's ban column and sessions (guarded so the function still builds where auth looks different)
create or replace function public.auth_ban(p_user uuid, p_on boolean) returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'auth' and table_name = 'users' and column_name = 'banned_until') then
    execute 'update auth.users set banned_until = $2 where id = $1'
      using p_user, case when p_on then now() + interval '100 years' else null end;
  end if;
  if p_on and to_regclass('auth.sessions') is not null then
    execute 'delete from auth.sessions where user_id = $1' using p_user;   -- signs them out everywhere (refresh tokens go with it)
  end if;
end $$;
revoke all on function public.auth_ban(uuid, boolean) from public, anon, authenticated;

create or replace function public.admin_ban(p_user uuid, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_user = auth.uid() then raise exception 'You can''t ban yourself'; end if;
  if (select role from profiles where id = p_user) = 'admin' then raise exception 'Take their admin role away first'; end if;
  if nullif(trim(p_reason), '') is null then raise exception 'Give a reason (only admins see it)'; end if;
  update profiles set banned_at = now(), role = 'player' where id = p_user;
  if not found then raise exception 'No such player'; end if;
  delete from game_players gp using games g where gp.game_id = g.id and gp.user_id = p_user and g.status = 'lobby';
  perform public.auth_ban(p_user, true);
  insert into admin_audit (action, user_id, details, note) values ('ban', p_user, '{}', trim(p_reason));
end $$;

create or replace function public.admin_unban(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  update profiles set banned_at = null where id = p_user;
  perform public.auth_ban(p_user, false);
  insert into admin_audit (action, user_id, details, note) values ('unban', p_user, '{}', 'Ban lifted');
end $$;
revoke all on function public.admin_ban(uuid, text), public.admin_unban(uuid) from public, anon;
grant execute on function public.admin_ban(uuid, text), public.admin_unban(uuid) to authenticated;
