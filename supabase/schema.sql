-- OSRS Jeopardy — Supabase schema
-- Run once in the Supabase SQL editor (Dashboard → SQL → New query → paste → Run).
--
-- Security model
--   * Clue text AND answers are readable by hosts/admins only. Contestants and spectators never
--     receive a clue until the host reveals it, so nobody can pre-read the board and look things up.
--   * The live board everyone sees lives in games.public_state, written by the host's console.
--   * Daily Double positions live in game_secrets (host-only).
--   * Final answers are written by each contestant into their own row and are visible to the host;
--     the host copies them into public_state when revealing.
--   * Roles: 'player' (default), 'host', 'admin'. Only admins change roles.

-- ───────────────────────────── profiles ─────────────────────────────
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  discord_id  text unique,
  username    text not null check (char_length(btrim(username)) between 1 and 32),
  avatar_url  text,
  role        text not null default 'player' check (role in ('player', 'host', 'admin')),
  created_at  timestamptz not null default now(),
  last_seen   timestamptz not null default now()
);
-- ───────────────────────────── helpers ─────────────────────────────
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.profiles where id = auth.uid()), 'anon')
$$;

create or replace function public.is_host() returns boolean
language sql stable security definer set search_path = public as $$
  select public.my_role() in ('host', 'admin')
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select public.my_role() = 'admin'
$$;

alter table public.profiles enable row level security;

create policy "profiles readable by everyone" on public.profiles for select using (true);
create policy "users update own profile"      on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());
-- Users may only touch these columns; roles change only through set_role() below.
-- (column limits for profiles are set in the grants section at the end)

create or replace function public.set_role(p_user uuid, p_role text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_role not in ('player','host','admin') then raise exception 'Bad role'; end if;
  update public.profiles set role = p_role where id = p_user;
end $$;

-- New Discord login → profile row
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, discord_id, username, avatar_url)
  values (
    new.id,
    new.raw_user_meta_data->>'provider_id',
    coalesce(new.raw_user_meta_data->'custom_claims'->>'global_name',
             new.raw_user_meta_data->>'full_name',
             new.raw_user_meta_data->>'name', 'Adventurer'),
    new.raw_user_meta_data->>'avatar_url'
  )
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

create or replace function public.admin_set_name(p_user uuid, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 32 then raise exception 'Names are 1 to 32 characters'; end if;
  update public.profiles set username = btrim(p_name) where id = p_user;
end $$;

-- ───────────────────────────── clue bank ─────────────────────────────
create table if not exists public.clues (
  id           text primary key,              -- e.g. 'who-said-it:9869893125'
  category     text not null,
  clue         text not null,
  answer       text not null,
  host_notes   text,
  media        jsonb,                         -- {"audio": "<storage path>"} for Name That Track
  pct          real not null,                 -- difficulty percentile within category (0 easy … 1 hard)
  slots        jsonb not null,                -- {"r1": [200000,…], "r2": [400000,…]}
  timeless     boolean not null default true,
  source       text,
  active       boolean not null default true,
  served_count integer not null default 0,
  last_served  timestamptz,
  flag_count   integer not null default 0,
  updated_at   timestamptz not null default now()
);
create index if not exists clues_category_idx on public.clues (category) where active;
alter table public.clues enable row level security;
create policy "hosts read clues"   on public.clues for select using (public.is_host());
create policy "admins write clues" on public.clues for all using (public.is_admin()) with check (public.is_admin());

-- "Starts with ___" letters and any other derived category: list of clue ids
create table if not exists public.derived_categories (
  name     text primary key,                  -- e.g. 'Starts with B'
  clue_ids text[] not null
);
alter table public.derived_categories enable row level security;
create policy "hosts read derived"   on public.derived_categories for select using (public.is_host());
create policy "admins write derived" on public.derived_categories for all using (public.is_admin()) with check (public.is_admin());

-- Which clues each host has already seen as host (never serve them to that host again)
create table if not exists public.host_seen (
  host_id uuid not null references public.profiles(id) on delete cascade,
  clue_id text not null references public.clues(id) on delete cascade,
  seen_at timestamptz not null default now(),
  primary key (host_id, clue_id)
);
alter table public.host_seen enable row level security;
create policy "host reads own seen" on public.host_seen for select using (host_id = auth.uid());

-- Host flags for bad clues
create table if not exists public.clue_flags (
  id         bigint generated always as identity primary key,
  clue_id    text not null references public.clues(id) on delete cascade,
  host_id    uuid not null references public.profiles(id),
  game_id    uuid,
  note       text,
  resolved   boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.clue_flags enable row level security;
create policy "hosts read flags"   on public.clue_flags for select using (public.is_host());
create policy "admins edit flags"  on public.clue_flags for update using (public.is_admin());

-- ───────────────────────────── games ─────────────────────────────
create table if not exists public.games (
  id           uuid primary key default gen_random_uuid(),
  host_id      uuid not null references public.profiles(id),
  title        text,
  status       text not null default 'lobby'
               check (status in ('lobby', 'round1', 'round2', 'final', 'done', 'abandoned')),
  public_state jsonb not null default '{}'::jsonb,   -- everything spectators/contestants may see
  is_test      boolean not null default false,       -- test games stay off the hiscores and don't use up clues
  created_at   timestamptz not null default now(),
  started_at   timestamptz,
  finished_at  timestamptz
);
alter table public.games enable row level security;
create policy "games readable by everyone" on public.games for select using (true);
create policy "hosts create games"         on public.games for insert with check (public.is_host() and host_id = auth.uid());
create policy "host updates own game"      on public.games for update using (host_id = auth.uid() or public.is_admin());

-- Host-only: the full board (clue ids per cell) and Daily Double positions
create table if not exists public.game_secrets (
  game_id uuid primary key references public.games(id) on delete cascade,
  board   jsonb not null,          -- {"round1": {"categories": [...], "cells": [[clue_id,...],...]}, "round2": …, "final": clue_id}
  daily_doubles jsonb not null     -- {"round1": [[col,row]], "round2": [[col,row],[col,row]]}
);
alter table public.game_secrets enable row level security;
create policy "host owns secrets" on public.game_secrets for all
  using (exists (select 1 from public.games g where g.id = game_id and (g.host_id = auth.uid() or public.is_admin())))
  with check (exists (select 1 from public.games g where g.id = game_id and g.host_id = auth.uid()));

-- Lobby: anyone signed in can join a lobby; the host picks who plays (seat not null = contestant)
create table if not exists public.game_players (
  game_id       uuid not null references public.games(id) on delete cascade,
  user_id       uuid not null references public.profiles(id) on delete cascade,
  seat          smallint check (seat between 1 and 6),
  score         bigint not null default 0,
  final_wager   bigint,
  final_answer  text,               -- typed answer
  final_drawing text,               -- PNG data URL from the pencil pad
  final_correct boolean,
  dd_wager      bigint,             -- the Daily Double wager the player with control typed in
  answer_text   text,               -- typed answer, for players not in voice chat
  answer_tag    text,               -- which buzz that answer belongs to (clue id : buzz number)
  correct_count integer not null default 0,
  wrong_count   integer not null default 0,
  buzz_count    integer not null default 0,
  best_reaction_ms integer,
  joined_at     timestamptz not null default now(),
  primary key (game_id, user_id)
);
alter table public.game_players enable row level security;
-- Everyone can see who is in a game and the scores; final answers are hidden by the view below.
create policy "players visible"        on public.game_players for select using (true);
create policy "join a lobby"           on public.game_players for insert
  with check (user_id = auth.uid() and seat is null
              and exists (select 1 from public.games g where g.id = game_id and g.status = 'lobby'));
create policy "leave a lobby"          on public.game_players for delete
  using (user_id = auth.uid() and seat is null);
create policy "host manages players"   on public.game_players for all
  using (exists (select 1 from public.games g where g.id = game_id and (g.host_id = auth.uid() or public.is_admin())));

-- (Final answers are hidden from direct reads in the grants section at the end)

-- Contestant submits their own Final wager/answer while the game is in Final
create or replace function public.submit_final(p_game uuid, p_wager bigint, p_answer text, p_drawing text)
returns void language plpgsql security definer set search_path = public as $$
declare v_score bigint; v_status text; v_locked boolean;
begin
  select status, coalesce((public_state->'final'->>'locked')::boolean, false)
    into v_status, v_locked from public.games where id = p_game;
  if v_status <> 'final' or v_locked then raise exception 'Final is not open'; end if;
  select score into v_score from public.game_players
   where game_id = p_game and user_id = auth.uid() and seat is not null;
  if v_score is null then raise exception 'Not a contestant in this game'; end if;
  if v_score <= 0 then raise exception 'Only contestants above zero play the Final'; end if;
  if p_wager is not null and (p_wager < 0 or p_wager > v_score) then raise exception 'Wager out of range'; end if;
  update public.game_players
     set final_wager   = coalesce(p_wager, final_wager),
         final_answer  = coalesce(p_answer, final_answer),
         final_drawing = coalesce(p_drawing, final_drawing)
   where game_id = p_game and user_id = auth.uid();
end $$;

-- The player with control submits a Daily Double wager while the Daily Double is up.
-- Range: 0 up to their score, or the round's top value if that's higher (the show's rule).
create or replace function public.submit_dd_wager(p_game uuid, p_wager bigint)
returns void language plpgsql security definer set search_path = public as $$
declare v_state jsonb; v_status text; v_seat smallint; v_score bigint; v_top bigint;
begin
  select status, public_state into v_status, v_state from public.games where id = p_game;
  if v_status not in ('round1', 'round2') or v_state->>'phase' <> 'dd' or (v_state->'clue'->>'wager') is not null then
    raise exception 'No Daily Double is waiting for a wager';
  end if;
  select seat, score into v_seat, v_score from public.game_players where game_id = p_game and user_id = auth.uid();
  if v_seat is null or v_seat <> (v_state->>'control_seat')::smallint then raise exception 'Only the player with control wagers'; end if;
  v_top := case when v_status = 'round2' then 2000000 else 1000000 end;
  if p_wager is null or p_wager < 0 or p_wager > greatest(v_score, v_top) then
    raise exception 'Wager must be between 0 and %', greatest(v_score, v_top);
  end if;
  update public.game_players set dd_wager = p_wager where game_id = p_game and user_id = auth.uid();
end $$;
grant execute on function public.submit_dd_wager(uuid, bigint) to authenticated;

-- A contestant types their answer (for players not in voice chat). Only whoever won the buzz,
-- or the player with control during a Daily Double clue. answer_tag ties it to that buzz so old answers never show.
create or replace function public.submit_answer(p_game uuid, p_text text)
returns void language plpgsql security definer set search_path = public as $$
declare v_state jsonb; v_clue jsonb; v_seat smallint; v_tag text;
begin
  select public_state into v_state from public.games where id = p_game;
  v_clue := v_state->'clue';
  select seat into v_seat from public.game_players where game_id = p_game and user_id = auth.uid();
  if v_seat is null or v_clue is null then raise exception 'Not a contestant in this game'; end if;
  if v_state->>'phase' = 'answer' and (v_clue->>'buzz_seat')::smallint = v_seat then
    v_tag := (v_clue->>'id') || ':' || coalesce(v_state->>'armed_seq_last', '0');
  elsif v_state->>'phase' = 'clue' and coalesce((v_clue->>'dd')::boolean, false)
        and (v_state->>'control_seat')::smallint = v_seat and (v_clue->>'wager') is not null then
    v_tag := (v_clue->>'id') || ':dd';
  else
    raise exception 'Buzz in first';
  end if;
  update public.game_players set answer_text = left(btrim(p_text), 200), answer_tag = v_tag
   where game_id = p_game and user_id = auth.uid();
end $$;
grant execute on function public.submit_answer(uuid, text) to authenticated;

-- Host reads everyone's Final submissions
create or replace function public.host_final_answers(p_game uuid)
returns table (user_id uuid, final_wager bigint, final_answer text, final_drawing text)
language sql stable security definer set search_path = public as $$
  select gp.user_id, gp.final_wager, gp.final_answer, gp.final_drawing
    from public.game_players gp join public.games g on g.id = gp.game_id
   where gp.game_id = p_game and (g.host_id = auth.uid() or public.is_admin())
$$;

-- Host marks clues as served (bumps counters, remembers what this host has seen)
create or replace function public.record_served(p_clues text[])
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_host() then raise exception 'Hosts only'; end if;
  update public.clues set served_count = served_count + 1, last_served = now() where id = any(p_clues);
  insert into public.host_seen (host_id, clue_id)
  select auth.uid(), unnest(p_clues) on conflict do nothing;
end $$;

-- Host flags a clue mid-game
create or replace function public.flag_clue(p_clue text, p_game uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_host() then raise exception 'Hosts only'; end if;
  insert into public.clue_flags (clue_id, host_id, game_id, note) values (p_clue, auth.uid(), p_game, p_note);
  update public.clues set flag_count = flag_count + 1 where id = p_clue;
end $$;

-- Every-game event log: picks, buzzes, judgments (feeds stats and difficulty correction later)
create table if not exists public.game_events (
  id         bigint generated always as identity primary key,
  game_id    uuid not null references public.games(id) on delete cascade,
  kind       text not null,          -- 'pick','buzz','judge','dd_wager','final_judge'
  clue_id    text,
  user_id    uuid,
  data       jsonb,
  created_at timestamptz not null default now()
);
alter table public.game_events enable row level security;
create policy "host logs events" on public.game_events for insert
  with check (exists (select 1 from public.games g where g.id = game_id and g.host_id = auth.uid()));
create policy "events readable after game" on public.game_events for select
  using (public.is_host() or exists (select 1 from public.games g where g.id = game_id and g.status = 'done'));

-- Buzzes. Reaction time is measured in each contestant's own browser, from the moment that browser
-- received the host's "arm" signal, so network lag doesn't decide who wins the buzz.
create table if not exists public.buzzes (
  id          bigint generated always as identity primary key,
  game_id     uuid not null references public.games(id) on delete cascade,
  clue_seq    integer not null,          -- increments every time the host arms buzzers
  user_id     uuid not null references public.profiles(id),
  reaction_ms integer not null check (reaction_ms between 0 and 10000),
  created_at  timestamptz not null default now(),
  unique (game_id, clue_seq, user_id)
);
alter table public.buzzes enable row level security;
create policy "host sees buzzes" on public.buzzes for select
  using (exists (select 1 from public.games g where g.id = game_id and (g.host_id = auth.uid() or public.is_admin())));

create or replace function public.buzz(p_game uuid, p_seq integer, p_reaction integer)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.game_players
                  where game_id = p_game and user_id = auth.uid() and seat is not null) then
    raise exception 'Not a contestant';
  end if;
  if coalesce((select (public_state->>'armed_seq')::int from public.games where id = p_game), -1) <> p_seq then
    raise exception 'Buzzers are not armed for this clue';
  end if;
  insert into public.buzzes (game_id, clue_seq, user_id, reaction_ms)
  values (p_game, p_seq, auth.uid(), p_reaction) on conflict do nothing;
end $$;

create or replace function public.delete_game(p_game uuid, p_forget_clues boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare v_host uuid; v_status text; v_test boolean; v_used text[];
begin
  select host_id, status, is_test into v_host, v_status, v_test from public.games where id = p_game;
  if v_host is null then raise exception 'No such game'; end if;
  if not (public.is_admin() or (v_host = auth.uid() and v_status <> 'done')) then
    raise exception 'Only the admin can delete a finished game';
  end if;
  if p_forget_clues and not v_test then
    select array_agg(distinct clue_id) into v_used
      from public.game_events where game_id = p_game and clue_id is not null and kind in ('pick', 'final_judge');
    if v_used is not null then
      update public.clues set served_count = greatest(served_count - 1, 0) where id = any(v_used);
      delete from public.host_seen where host_id = v_host and clue_id = any(v_used);
    end if;
  end if;
  delete from public.games where id = p_game;
end $$;

-- ───────────────────────────── hiscores ─────────────────────────────
create or replace view public.hiscores
with (security_invoker = true) as
select p.id as user_id, p.username, p.avatar_url,
       count(*)                                            as games_played,
       sum(gp.score)                                       as lifetime_gp,
       max(gp.score)                                       as best_game_gp,
       count(*) filter (where gp.seat = nullif(g.public_state->>'winner_seat', '')::smallint) as wins,
       sum(gp.correct_count)                               as correct,
       sum(gp.wrong_count)                                 as wrong,
       min(gp.best_reaction_ms)                            as fastest_buzz_ms,
       count(*) filter (where gp.final_correct)            as finals_correct
  from public.game_players gp
  join public.games g on g.id = gp.game_id and g.status = 'done' and not g.is_test
  join public.profiles p on p.id = gp.user_id
 where gp.seat is not null
 group by p.id, p.username, p.avatar_url;


-- ───────────────────────────── realtime ─────────────────────────────
-- Live board state is pushed by the host over a Realtime broadcast channel ("game:<id>"),
-- and also persisted to games.public_state so late joiners and refreshes catch up.
alter publication supabase_realtime add table public.games;
alter publication supabase_realtime add table public.game_players;
alter publication supabase_realtime add table public.buzzes;

-- Private broadcast channels "game:<id>": signed-in users may listen; only that game's host may send.
-- (Used for the low-latency "arm" signal and timers. Spectators who aren't signed in follow
--  games.public_state through database changes instead.)
create policy "listen to game channels" on realtime.messages for select to authenticated
  using (realtime.topic() like 'game:%');
create policy "host sends on own game channel" on realtime.messages for insert to authenticated
  with check (exists (select 1 from public.games g
                       where realtime.topic() = 'game:' || g.id::text and g.host_id = auth.uid()));

-- ───────────────────────────── storage ─────────────────────────────
-- Music clips: public bucket, files named by an opaque hash so filenames don't give answers away.
insert into storage.buckets (id, name, public) values ('clips', 'clips', true)
  on conflict (id) do nothing;
create policy "admins upload clips" on storage.objects for insert
  with check (bucket_id = 'clips' and public.is_admin());
create policy "admins replace clips" on storage.objects for update
  using (bucket_id = 'clips' and public.is_admin());
create policy "admins list clips" on storage.objects for select
  using (bucket_id = 'clips' and public.is_admin());

-- ───────────────────────────── grants ─────────────────────────────
-- Table access for the API roles. Row-level security above decides which rows each person sees;
-- these lines just let the API reach the tables at all (needed if the project was created with
-- "Grant API access to new tables automatically" unticked).
grant usage on schema public to anon, authenticated;
grant select on all tables in schema public to anon;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage on all sequences in schema public to authenticated;
grant execute on all functions in schema public to anon, authenticated;

-- Column limits, applied after the blanket grants so they stick:
-- users may only edit their own name/avatar (roles change only through set_role)
revoke update on public.profiles from anon, authenticated;
grant  update (username, avatar_url, last_seen) on public.profiles to authenticated;
-- Final answers, wagers and drawings are never readable directly; the host gets them via host_final_answers()
revoke select on public.game_players from anon, authenticated;
grant  select (game_id, user_id, seat, score, final_correct, dd_wager, answer_text, answer_tag, correct_count, wrong_count, buzz_count,
               best_reaction_ms, joined_at) on public.game_players to anon, authenticated;

-- ───────────────────────────── clue suggestions ─────────────────────────────
-- (after the blanket grants above, so its column limits stick)
create table if not exists public.suggestions (
  id          bigint generated always as identity primary key,
  user_id     uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  category    text not null check (char_length(btrim(category)) between 1 and 60),
  clue        text not null check (char_length(btrim(clue)) between 3 and 500),
  answer      text not null check (char_length(btrim(answer)) between 1 and 150),
  note        text check (note is null or char_length(note) <= 500),
  status      text not null default 'pending' check (status in ('pending', 'accepted', 'rejected')),
  review_note text,
  clue_id     text references public.clues(id) on delete set null,
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz
);
create index if not exists suggestions_user_idx on public.suggestions (user_id, created_at desc);
alter table public.suggestions enable row level security;

-- Suggestions hold answers, so only the person who wrote one, and admins, can read it.
drop policy if exists "suggest a clue"            on public.suggestions;
drop policy if exists "see your own suggestions"  on public.suggestions;
drop policy if exists "withdraw a pending one"    on public.suggestions;
drop policy if exists "admins review suggestions" on public.suggestions;
create policy "suggest a clue"            on public.suggestions for insert to authenticated
  with check (user_id = auth.uid() and status = 'pending');
create policy "see your own suggestions"  on public.suggestions for select using (user_id = auth.uid() or public.is_admin());
create policy "withdraw a pending one"    on public.suggestions for delete using (user_id = auth.uid() and status = 'pending');
create policy "admins review suggestions" on public.suggestions for update using (public.is_admin()) with check (public.is_admin());

-- Players only fill in the clue fields; status and review fields are the admin's.
revoke insert, update on public.suggestions from anon, authenticated;
grant  insert (category, clue, answer, note) on public.suggestions to authenticated;
grant  update (status, review_note, clue_id, reviewed_at) on public.suggestions to authenticated;
grant  select, delete on public.suggestions to authenticated;

-- At most 20 suggestions per player per day.
create or replace function public.suggestion_limit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.suggestions
       where user_id = new.user_id and created_at > now() - interval '1 day') >= 20 then
    raise exception 'That''s 20 suggestions today. Thanks! Try again tomorrow.';
  end if;
  new.category := btrim(new.category); new.clue := btrim(new.clue); new.answer := btrim(new.answer);
  new.note := nullif(btrim(coalesce(new.note, '')), '');
  return new;
end $$;
drop trigger if exists suggestion_limit on public.suggestions;
create trigger suggestion_limit before insert on public.suggestions for each row execute function public.suggestion_limit();

-- Public counts for achievements (no clue text, no answers).
create or replace function public.suggestion_counts(p_user uuid)
returns table (submitted bigint, accepted bigint)
language sql stable security definer set search_path = public as $$
  select count(*), count(*) filter (where status = 'accepted') from public.suggestions where user_id = p_user
$$;
grant execute on function public.suggestion_counts(uuid) to anon, authenticated;

-- Who suggested a clue: the board builder skips a player's own clues when they're playing.
alter table public.clues add column if not exists suggested_by uuid references public.profiles(id) on delete set null;

-- ───────────────────────────── bootstrap ─────────────────────────────
-- After you sign in once with Discord, make yourself admin (replace the username):
--   update public.profiles set role = 'admin' where username = 'yought';
