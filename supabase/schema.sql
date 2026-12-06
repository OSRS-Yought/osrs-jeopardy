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

-- ───────────────────────────── log achievements ─────────────────────────────
-- player_log_facts(user) reads a player's finished, non-test games and returns one small summary per game,
-- plus how the clues they wrote have done. It never returns clue text, answers or clue ids, so anyone can call it.

create index if not exists game_events_game_idx on public.game_events (game_id, id);
create index if not exists clues_suggested_by_idx on public.clues (suggested_by) where suggested_by is not null;

create or replace function public.player_log_facts(p_user uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  g record; ev record;
  v_games jsonb := '[]'::jsonb;
  v_run bigint; v_low bigint; v_amt bigint; v_right boolean; v_dd boolean; v_before bigint;
  v_dd_right int; v_dd_wrong int; v_dd_best bigint; v_allin_right int; v_allin_wrong int; v_allin boolean;
  v_steals int; v_top int; v_streak int; v_best_streak int; v_tb boolean;
  v_cur text; v_other_wrong boolean;
  v_cats jsonb; v_sweep boolean; v_pre_me bigint; v_pre_other bigint; v_others int;
  v_w_played int; v_w_stumped int;
begin
  for g in
    select gm.id, gm.finished_at, gp.seat, gs.board,
           coalesce(gp.seat = nullif(gm.public_state->>'winner_seat', '')::smallint, false) as won
      from public.game_players gp
      join public.games gm on gm.id = gp.game_id and gm.status = 'done' and not gm.is_test
      left join public.game_secrets gs on gs.game_id = gm.id
     where gp.user_id = p_user and gp.seat is not null
     order by gm.finished_at
     limit 1000
  loop
    v_run := 0; v_low := 0; v_dd_right := 0; v_dd_wrong := 0; v_dd_best := 0; v_allin_right := 0; v_allin_wrong := 0;
    v_allin := false; v_steals := 0; v_top := 0; v_streak := 0; v_best_streak := 0; v_tb := false;
    v_cur := null; v_other_wrong := false;

    -- Walk the game in order, keeping this player's running score.
    for ev in select kind, clue_id, user_id, data from public.game_events where game_id = g.id order by id loop
      if ev.kind = 'pick' then
        v_cur := ev.clue_id; v_other_wrong := false; v_allin := false;
      elsif ev.kind = 'adjust' and ev.user_id = p_user then
        v_run := v_run + coalesce((ev.data->>'delta')::bigint, 0);
      elsif ev.kind = 'dd_wager' and ev.user_id = p_user then
        v_before := coalesce((ev.data->>'score_before')::bigint, v_run);   -- older games: worked out from the log
        v_allin := v_before > 0 and coalesce((ev.data->>'wager')::bigint, 0) >= v_before;
      elsif ev.kind = 'judge' then
        v_right := coalesce((ev.data->>'right')::boolean, false);
        if ev.user_id = p_user then
          v_amt := coalesce((ev.data->>'amount')::bigint, 0);
          v_dd := coalesce((ev.data->>'dd')::boolean,
                  exists (select 1 from public.game_events d where d.game_id = g.id and d.kind = 'dd_wager' and d.clue_id = ev.clue_id));
          v_run := v_run + case when v_right then v_amt else -v_amt end;
          v_low := least(v_low, v_run);
          if v_dd then
            if v_right then v_dd_right := v_dd_right + 1; v_dd_best := greatest(v_dd_best, v_amt);
                            if v_allin then v_allin_right := v_allin_right + 1; end if;
            else v_dd_wrong := v_dd_wrong + 1; if v_allin then v_allin_wrong := v_allin_wrong + 1; end if; end if;
          elsif v_right then
            if v_other_wrong and ev.clue_id = v_cur then v_steals := v_steals + 1; end if;
            if v_amt >= 2000000 then v_top := v_top + 1; end if;
          end if;
          if v_right then v_streak := v_streak + 1; v_best_streak := greatest(v_best_streak, v_streak); else v_streak := 0; end if;
        else
          if v_right then v_streak := 0;                       -- someone else scored: streak over
          elsif ev.clue_id = v_cur then v_other_wrong := true; end if;
        end if;
      elsif ev.kind = 'final_judge' and ev.user_id = p_user then
        v_amt := coalesce((ev.data->>'wager')::bigint, 0);
        v_run := v_run + case when coalesce((ev.data->>'right')::boolean, false) then v_amt else -v_amt end;
        v_low := least(v_low, v_run);
      elsif ev.kind = 'tiebreak' and ev.user_id = p_user then
        v_tb := true;
      end if;
    end loop;

    -- Right answers per category (the clue's own category, so "Starts with" boards count toward the real one)
    select coalesce(jsonb_object_agg(cat, n), '{}'::jsonb) into v_cats from (
      select c.category as cat, count(*) as n
        from public.game_events e join public.clues c on c.id = e.clue_id
       where e.game_id = g.id and e.user_id = p_user and e.kind in ('judge', 'final_judge')
         and coalesce((e.data->>'right')::boolean, false)
       group by c.category) x;

    -- Full set: all five clues of one board column answered right by this player
    v_sweep := false;
    if g.board is not null then
      select coalesce(bool_or(n = 5), false) into v_sweep from (
        select r.k, col.ord, count(*) filter (where exists (
                 select 1 from public.game_events e where e.game_id = g.id and e.user_id = p_user and e.kind = 'judge'
                    and e.clue_id = cell.v and coalesce((e.data->>'right')::boolean, false))) as n
          from unnest(array['round1', 'round2']) as r(k)
          cross join lateral jsonb_array_elements(g.board->r.k->'cells') with ordinality as col(cells, ord)
          cross join lateral jsonb_array_elements_text(col.cells) as cell(v)
         group by r.k, col.ord) s;
    end if;

    -- Scores going into the Final (end score with the Final wager undone)
    select max(pre) filter (where user_id = p_user), max(pre) filter (where user_id <> p_user), count(*) filter (where user_id <> p_user)
      into v_pre_me, v_pre_other, v_others
      from (select user_id, score - case when final_correct then coalesce(final_wager, 0)
                                         when final_correct = false then -coalesce(final_wager, 0) else 0 end as pre
              from public.game_players where game_id = g.id and seat is not null) s;

    v_games := v_games || jsonb_build_object(
      'game_id', g.id, 'dd_right', v_dd_right, 'dd_wrong', v_dd_wrong, 'dd_best', v_dd_best,
      'allin_right', v_allin_right, 'allin_wrong', v_allin_wrong, 'steals', v_steals, 'top_right', v_top,
      'best_streak', v_best_streak, 'low', v_low, 'sweep', v_sweep, 'tiebreak_won', v_tb, 'cats', v_cats,
      'clutch', g.won and v_others > 0 and v_pre_me < v_pre_other,
      'runaway', v_others > 0 and v_pre_me > 0 and v_pre_me > 2 * v_pre_other);
  end loop;

  -- Clues this player wrote: how many times one was played, and how many times nobody got it
  select count(*), count(*) filter (where not got) into v_w_played, v_w_stumped from (
    select distinct e.game_id, e.clue_id,
           exists (select 1 from public.game_events r where r.game_id = e.game_id and r.clue_id = e.clue_id
                     and r.kind in ('judge', 'final_judge') and coalesce((r.data->>'right')::boolean, false)) as got
      from public.game_events e
      join public.clues c on c.id = e.clue_id and c.suggested_by = p_user
      join public.games gm on gm.id = e.game_id and gm.status = 'done' and not gm.is_test
     where e.kind in ('pick', 'final_judge')) w;

  return jsonb_build_object('games', v_games, 'written', jsonb_build_object('played', v_w_played, 'stumped', v_w_stumped));
end $$;
grant execute on function public.player_log_facts(uuid) to anon, authenticated;

-- ───────────────────────────── bootstrap ─────────────────────────────
-- After you sign in once with Discord, make yourself admin (replace the username):
--   update public.profiles set role = 'admin' where username = 'yought';

-- ───────────────────────────── ratings (patch 008) ─────────────────────────────
-- Combat Achievement tiers: Easy, Medium, Hard, Elite, Master, Grandmaster.
--
--   rating      < 1100  Easy          1100–1199  Medium       1200–1299  Hard
--   1300–1399   Elite                 1400–1499  Master       1500+      Grandmaster
--
-- How it moves (worked out again from the whole game log every time a real game finishes,
-- so the numbers can be retuned and nothing is lost):
--   * Each judged answer (board clues, Daily Doubles, the Final) is a match between the player and the clue.
--     Right on a clue rated above you gains a lot; wrong on one rated below you costs a lot.
--     The clue moves the other way, a little, so clue tiers correct themselves over time.
--     Clues start from their difficulty percentile: 1000 (easiest) to 1600 (hardest).
--   * At the end of each game, every pair of seated players is a match decided by final score
--     (a tie is a draw), worth up to 12 points in total per player.
--   * New players start at 1200 (Hard). Their first 30 answers move them twice as fast.
--   * Test games never count.
create table if not exists public.ratings (
  user_id     uuid primary key references public.profiles(id) on delete cascade,
  rating      real not null,
  peak        real not null,
  games       integer not null default 0,
  answers     integer not null default 0,
  last_change real,
  updated_at  timestamptz not null default now()
);
alter table public.ratings enable row level security;
drop policy if exists "ratings readable by everyone" on public.ratings;
create policy "ratings readable by everyone" on public.ratings for select using (true);

create table if not exists public.rating_games (
  game_id       uuid not null references public.games(id) on delete cascade,
  user_id       uuid not null references public.profiles(id) on delete cascade,
  rating_before real not null,
  rating_after  real not null,
  from_answers  real not null,     -- change from tonight's answers
  from_placing  real not null,     -- change from where they finished
  finished_at   timestamptz,
  primary key (game_id, user_id)
);
create index if not exists rating_games_user_idx on public.rating_games (user_id, finished_at);
alter table public.rating_games enable row level security;
drop policy if exists "rating history readable by everyone" on public.rating_games;
create policy "rating history readable by everyone" on public.rating_games for select using (true);

-- Clue ratings: hosts only (clue ids aren't public).
create table if not exists public.clue_ratings (
  clue_id     text primary key references public.clues(id) on delete cascade,
  rating      real not null,
  answers     integer not null default 0,
  right_count integer not null default 0
);
alter table public.clue_ratings enable row level security;
drop policy if exists "hosts read clue ratings" on public.clue_ratings;
create policy "hosts read clue ratings" on public.clue_ratings for select using (public.is_host());

grant select on public.ratings, public.rating_games to anon, authenticated;
grant select on public.clue_ratings to authenticated;

create or replace function public.rating_tier(p_rating real) returns smallint
language sql immutable as $$
  select (1 + least(5, greatest(0, floor((p_rating - 1000) / 100))))::smallint
$$;

create or replace function public.recompute_ratings()
returns void language plpgsql volatile security definer set search_path = public as $$
declare
  g record; ev record; p record; q record;
  v_p real; v_q real; v_e real; v_s real; v_kp real; v_n int; v_d real;
begin
  if not (pg_trigger_depth() > 0 or public.is_admin() or session_user in ('postgres', 'supabase_admin')) then  -- session_user: who connected (SQL Editor), not the function owner
    raise exception 'admins only';
  end if;

  drop table if exists _rr; drop table if exists _rc; drop table if exists _rg;
  create temp table _rr (user_id uuid primary key, rating real, peak real, games int default 0, answers int default 0, last_change real);
  create temp table _rc (clue_id text primary key, rating real, answers int default 0, right_count int default 0);
  create temp table _rg (game_id uuid, user_id uuid, rating_before real, rating_after real,
                         from_answers real, from_placing real, finished_at timestamptz, score bigint);

  for g in
    select gm.id, gm.finished_at from public.games gm
     where gm.status = 'done' and not gm.is_test
     order by gm.finished_at nulls first, gm.created_at
  loop
    -- seat everyone; remember where they started tonight
    insert into _rr (user_id, rating, peak)
      select gp.user_id, 1200, 1200 from public.game_players gp
       where gp.game_id = g.id and gp.seat is not null
      on conflict (user_id) do nothing;
    insert into _rg (game_id, user_id, rating_before, rating_after, from_answers, from_placing, finished_at, score)
      select g.id, gp.user_id, r.rating, r.rating, 0, 0, g.finished_at, gp.score
        from public.game_players gp join _rr r on r.user_id = gp.user_id
       where gp.game_id = g.id and gp.seat is not null;

    -- every judged answer: player vs clue
    for ev in
      select e.clue_id, e.user_id, coalesce((e.data->>'right')::boolean, false) as right
        from public.game_events e
       where e.game_id = g.id and e.kind in ('judge', 'final_judge') and e.clue_id is not null
         and e.user_id in (select user_id from _rg where game_id = g.id)
       order by e.id
    loop
      if not exists (select 1 from _rc where clue_id = ev.clue_id) then
        insert into _rc (clue_id, rating)
          values (ev.clue_id, coalesce((select 1000 + 600 * c.pct from public.clues c where c.id = ev.clue_id), 1300));
      end if;
      select rating, answers into v_p, v_n from _rr where user_id = ev.user_id;
      select rating into v_q from _rc where clue_id = ev.clue_id;
      v_e := 1 / (1 + power(10, (v_q - v_p) / 400.0));
      v_s := case when ev.right then 1 else 0 end;
      v_kp := case when v_n < 30 then 32 else 16 end;
      update _rr set rating = rating + v_kp * (v_s - v_e), answers = answers + 1 where user_id = ev.user_id;
      update _rc set rating = rating - 8 * (v_s - v_e), answers = answers + 1,
                     right_count = right_count + v_s::int where clue_id = ev.clue_id;
    end loop;

    update _rg set from_answers = r.rating - _rg.rating_before
      from _rr r where r.user_id = _rg.user_id and _rg.game_id = g.id;

    -- placings: every pair of seated players, by final score, using tonight's starting ratings
    select count(*) into v_n from _rg where game_id = g.id;
    if v_n > 1 then
      for p in select * from _rg where game_id = g.id loop
        v_d := 0;
        for q in select * from _rg where game_id = g.id and user_id <> p.user_id loop
          v_e := 1 / (1 + power(10, (q.rating_before - p.rating_before) / 400.0));
          v_s := case when p.score > q.score then 1 when p.score = q.score then 0.5 else 0 end;
          v_d := v_d + (v_s - v_e);
        end loop;
        update _rg set from_placing = 12.0 / (v_n - 1) * v_d where game_id = g.id and user_id = p.user_id;
      end loop;
      update _rr set rating = rating + x.from_placing
        from _rg x where x.user_id = _rr.user_id and x.game_id = g.id;
    end if;

    update _rg set rating_after = r.rating from _rr r where r.user_id = _rg.user_id and _rg.game_id = g.id;
    update _rr set games = games + 1, peak = greatest(peak, rating), last_change = x.rating_after - x.rating_before
      from _rg x where x.user_id = _rr.user_id and x.game_id = g.id;
  end loop;

  delete from public.rating_games where true;
  delete from public.ratings where true;
  delete from public.clue_ratings where true;
  insert into public.ratings (user_id, rating, peak, games, answers, last_change)
    select r.user_id, r.rating, r.peak, r.games, r.answers, r.last_change
      from _rr r where exists (select 1 from public.profiles pr where pr.id = r.user_id);
  insert into public.rating_games (game_id, user_id, rating_before, rating_after, from_answers, from_placing, finished_at)
    select x.game_id, x.user_id, x.rating_before, x.rating_after, x.from_answers, x.from_placing, x.finished_at
      from _rg x where exists (select 1 from public.profiles pr where pr.id = x.user_id);
  insert into public.clue_ratings (clue_id, rating, answers, right_count)
    select c.clue_id, c.rating, c.answers, c.right_count
      from _rc c where exists (select 1 from public.clues cl where cl.id = c.clue_id);
  drop table _rr; drop table _rc; drop table _rg;
end $$;

-- Work the ratings out again whenever a real game finishes, or a finished one is deleted.
create or replace function public.ratings_after_game() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.recompute_ratings();
  return null;
end $$;

drop trigger if exists games_ratings_on_finish on public.games;
create trigger games_ratings_on_finish after update of status on public.games
  for each row when (new.status = 'done' and old.status is distinct from 'done' and not new.is_test)
  execute function public.ratings_after_game();

drop trigger if exists games_ratings_on_delete on public.games;
create trigger games_ratings_on_delete after delete on public.games
  for each row when (old.status = 'done' and not old.is_test)
  execute function public.ratings_after_game();

-- Nobody calls these directly except an admin (recompute) and the triggers.
revoke execute on function public.recompute_ratings() from anon;
revoke execute on function public.ratings_after_game() from anon, authenticated;

-- Fill in the ratings from every game played so far.
select public.recompute_ratings();
