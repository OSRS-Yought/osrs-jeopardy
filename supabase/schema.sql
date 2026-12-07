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
create or replace function public.won_seat(ps jsonb, p_seat smallint) returns boolean language sql immutable as $$
  select coalesce(p_seat = nullif(ps->>'winner_seat', '')::smallint, false)
      or coalesce(jsonb_typeof(ps->'tie') = 'array' and ps->'tie' @> to_jsonb(p_seat), false)
$$;
grant execute on function public.won_seat(jsonb, smallint) to anon, authenticated;
create or replace view public.hiscores
with (security_invoker = true) as
select p.id as user_id, p.username, p.avatar_url,
       count(*)                                            as games_played,
       sum(gp.score)                                       as lifetime_gp,
       max(gp.score)                                       as best_game_gp,
       count(*) filter (where public.won_seat(g.public_state, gp.seat)) as wins,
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
           public.won_seat(gm.public_state, gp.seat) as won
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


-- ───────────────────────────── the bank, unranked and ranked games (patch 009) ─────────────────────────────
--
-- Board scores stay what they were (they decide the winner and feed the hiscores). The BANK is separate:
-- GP players earn from games and will spend in the store. Every change is a row in bank_ledger; a balance
-- is the sum of a player's rows. Only these functions and triggers write to it.
--
--   Unranked (free): winner 100k, every other seated player 25k. Doesn't move tiers.
--   Ranked: a metal table with a buy-in, taken from every seated player when the host starts the game
--     (the start is refused if someone can't cover it). Pot = buy-ins + a house top-up of 10% of the buy-in
--     per player, at most 25k each. 2nd gets back 90% of the buy-in, 3rd 60%, 4th 40%, 5th 25%, 6th 15%;
--     1st takes the rest. Ties below 1st share their places' payouts evenly. Cancelled (abandoned or
--     deleted before it finishes): everyone gets the buy-in back. A game finished with fewer than 10 judged
--     answers pays nothing (and refunds any buy-ins), so games can't be opened and closed for free GP.
--   Games from before this patch are "legacy": they keep counting for tiers, and each player gets what
--     an unranked game would have paid (backfilled once).
--   Test games never move money or tiers.
--   Everyone gets a 100k starter grant. Unranked games pay a player for at most 3 games a day (Pacific time),
--   so alt accounts can't farm them. There's no way to move GP between players.
-- Also here, because money is now at stake:
--   * a game's host can't take a seat in their own game (they see the answers); test games excepted;
--   * buzzes faster than 100 ms are refused (faster than a human can react), and each buzz records how long
--     the server saw it take, so the admin page can flag players whose claimed times don't fit.
-- ── games: mode, table, buy-in ──
-- ── games: mode, table, buy-in ──
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'games' and column_name = 'mode') then
    alter table public.games add column mode text not null default 'legacy';          -- every existing game is legacy
    alter table public.games alter column mode set default 'unranked';
  end if;
end $$;
alter table public.games add column if not exists stake text;
alter table public.games add column if not exists buy_in bigint not null default 0;
alter table public.games add column if not exists buy_ins_taken boolean not null default false;
alter table public.games add column if not exists paid_out boolean not null default false;
alter table public.games drop constraint if exists games_mode_check;
alter table public.games add constraint games_mode_check check (mode in ('unranked', 'ranked', 'legacy'));
alter table public.games drop constraint if exists games_stake_check;
alter table public.games add constraint games_stake_check
  check (stake is null or stake in ('bronze', 'iron', 'steel', 'black', 'mithril', 'adamant', 'rune', 'dragon'));

create or replace function public.stake_buy_in(p_stake text) returns bigint language sql immutable as $$
  select case p_stake when 'bronze' then 25000 when 'iron' then 50000 when 'steel' then 100000 when 'black' then 250000
    when 'mithril' then 500000 when 'adamant' then 1000000 when 'rune' then 2500000 when 'dragon' then 5000000 end::bigint
$$;

-- Payouts by place (1st, 2nd, ...) for a ranked game with p_n players. The site shows the same numbers.
create or replace function public.ranked_payouts(p_buy bigint, p_n int) returns bigint[] language plpgsql immutable as $$
declare back numeric[] := array[0.5, 0.25, 0, 0, 0]; pot bigint; rest bigint := 0; out bigint[] := array[0::bigint]; i int;
begin
  if p_n < 1 then return '{}'; end if;
  if p_n = 2 then back[1] := 0.25; end if;   -- heads-up: 2nd gets a quarter back (patch 017)
  pot := p_n * (p_buy + least(p_buy / 10, 25000));
  for i in 1 .. p_n - 1 loop out := out || round(back[least(i, 5)] * p_buy)::bigint; rest := rest + round(back[least(i, 5)] * p_buy)::bigint; end loop;
  out[1] := pot - rest;
  return out;
end $$;

-- ── the ledger ──
create table if not exists public.bank_ledger (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  amount     bigint not null,
  kind       text not null check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin')),
  game_id    uuid references public.games(id) on delete set null,
  note       text,
  created_at timestamptz not null default now()
);
alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin'));
create index if not exists bank_ledger_user_idx on public.bank_ledger (user_id, created_at);
create index if not exists bank_ledger_game_idx on public.bank_ledger (game_id);
alter table public.bank_ledger enable row level security;
drop policy if exists "see your own bank" on public.bank_ledger;
create policy "see your own bank" on public.bank_ledger for select using (user_id = auth.uid() or public.is_admin());
revoke insert, update, delete on public.bank_ledger from anon, authenticated;
grant select on public.bank_ledger to authenticated;

create or replace function public.bank_balance(p_user uuid) returns bigint language sql stable security definer set search_path = public as $$
  select coalesce(sum(amount), 0)::bigint from public.bank_ledger where user_id = p_user
$$;
-- Your own balance (anyone can ask only about themselves; the admin about anyone).
create or replace function public.my_bank() returns bigint language sql stable security definer set search_path = public as $$
  select public.bank_balance(auth.uid())
$$;
-- For a ranked lobby: which seated players can cover the buy-in (no amounts shown).
create or replace function public.lobby_can_cover(p_game uuid) returns table (user_id uuid, covers boolean)
language sql stable security definer set search_path = public as $$
  select gp.user_id, public.bank_balance(gp.user_id) >= g.buy_in
    from public.game_players gp join public.games g on g.id = gp.game_id
   where gp.game_id = p_game
$$;
-- What each player banked from one finished game (payout rows only; anyone can see a game's results).
create or replace function public.game_banked(p_game uuid) returns table (user_id uuid, amount bigint)
language sql stable security definer set search_path = public as $$
  select b.user_id, sum(b.amount)::bigint from public.bank_ledger b
    join public.games g on g.id = b.game_id and g.status = 'done'
   where b.game_id = p_game and b.kind = 'payout' group by b.user_id
$$;
create or replace function public.admin_balances() returns table (user_id uuid, balance bigint)
language sql stable security definer set search_path = public as $$
  select p.id, public.bank_balance(p.id) from public.profiles p where public.is_admin()
$$;
create or replace function public.admin_bank_adjust(p_user uuid, p_amount bigint, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Give a reason; the player sees it in their bank history'; end if;
  if p_amount = 0 then raise exception 'Enter an amount'; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (p_user, p_amount, 'admin', trim(p_note));
end $$;

-- ── money moves with the game's status ──
create or replace function public.pay_out(g public.games) returns void language plpgsql security definer set search_path = public as $$
declare v_n int; v_pay bigint[]; v_win smallint; v_tie boolean; v_place int; v_sum bigint; v_res int; v_forfeit bigint := 0; grp record;
begin
  select count(*), count(*) filter (where resigned_at is not null) into v_n, v_res from public.game_players where game_id = g.id and seat is not null;
  if v_n = 0 then return; end if;
  v_win := nullif(g.public_state->>'winner_seat', '')::smallint;
  -- a tiebreaker nobody got: the tied players share the win (public_state.tie), no single winner
  v_tie := jsonb_typeof(g.public_state->'tie') = 'array' and jsonb_array_length(g.public_state->'tie') >= 2;
  if v_tie then v_win := null;
  elsif v_win is null or exists (select 1 from public.game_players where game_id = g.id and seat = v_win and resigned_at is not null) then
    select seat into v_win from public.game_players where game_id = g.id and seat is not null and resigned_at is null order by score desc, seat limit 1;
  end if;
  if g.mode = 'unranked' then
    -- at most 3 paid unranked games per player per day (Pacific time); a player who resigned gets nothing
    insert into public.bank_ledger (user_id, amount, kind, game_id)
      select gp.user_id, case when gp.seat = v_win or (v_tie and public.won_seat(g.public_state, gp.seat)) then 100000 else 25000 end, 'payout', g.id
        from public.game_players gp
       where gp.game_id = g.id and gp.seat is not null and gp.resigned_at is null
         and (select count(*) from public.bank_ledger b join public.games x on x.id = b.game_id
               where b.user_id = gp.user_id and b.kind = 'payout' and x.mode = 'unranked'
                 and (b.created_at at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date) < 3;
    return;
  end if;
  -- ranked: players who resigned take the last places and get nothing (their whole buy-in is forfeit); whatever
  -- those places would have paid goes to the winner. The rest by score, tied players sharing their places evenly.
  v_pay := public.ranked_payouts(g.buy_in, v_n);
  if v_res > 0 then select coalesce(sum(v_pay[i]), 0) into v_forfeit from generate_series(v_n - v_res + 1, v_n) i; end if;
  if v_win is not null then
    insert into public.bank_ledger (user_id, amount, kind, game_id)
      select user_id, v_pay[1] + v_forfeit, 'payout', g.id from public.game_players where game_id = g.id and seat = v_win;
  end if;
  v_place := case when v_win is null then 1 else 2 end;   -- a tie: the co-winners share places 1.. (and any forfeit)
  for grp in select score, array_agg(user_id) as users, count(*) as n from public.game_players
              where game_id = g.id and seat is not null and seat is distinct from v_win and resigned_at is null group by score order by score desc loop
    select coalesce(sum(v_pay[i]), 0) into v_sum from generate_series(v_place, v_place + grp.n - 1) i;
    if v_place = 1 then v_sum := v_sum + v_forfeit; end if;
    insert into public.bank_ledger (user_id, amount, kind, game_id) select u, v_sum / grp.n, 'payout', g.id from unnest(grp.users) u;
    v_place := v_place + grp.n;
  end loop;
end $$;

create or replace function public.games_money() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; v_short text;
begin
  if tg_op = 'INSERT' or new.status = 'lobby' then
    -- the table sets the buy-in; nothing else can
    if new.mode = 'ranked' then
      if new.stake is null then raise exception 'A ranked game needs a table (Bronze to Dragon)'; end if;
      new.buy_in := public.stake_buy_in(new.stake);
    else new.stake := null; new.buy_in := 0; end if;
    if tg_op = 'INSERT' then new.buy_ins_taken := false; new.paid_out := false; end if;
    return new;
  end if;
  if (new.mode, coalesce(new.stake, ''), new.buy_in) is distinct from (old.mode, coalesce(old.stake, ''), old.buy_in)
     or new.buy_ins_taken is distinct from old.buy_ins_taken or new.paid_out is distinct from old.paid_out
     or new.is_test is distinct from old.is_test then
    if not (session_user in ('postgres', 'supabase_admin')) then raise exception 'The table and test setting can''t change once the game has started'; end if;
  end if;
  if new.is_test then return new; end if;
  -- leaving the lobby: take the buy-ins (refused if anyone seated can't cover it)
  if old.status = 'lobby' and new.status in ('round1', 'round2', 'final', 'done') and new.mode = 'ranked' and not old.buy_ins_taken then
    select string_agg(p.username, ', ') into v_short
      from public.game_players gp join public.profiles p on p.id = gp.user_id
     where gp.game_id = new.id and gp.seat is not null and public.bank_balance(gp.user_id) < new.buy_in;
    if v_short is not null then raise exception 'Not enough in the bank for the % buy-in: %', initcap(new.stake), v_short; end if;
    insert into public.bank_ledger (user_id, amount, kind, game_id)
      select user_id, -new.buy_in, 'buy_in', new.id from public.game_players where game_id = new.id and seat is not null;
    new.buy_ins_taken := true;
  end if;
  -- finished: pay out once. A game that was never really played (under 10 judged answers) pays nothing,
  -- and a ranked one hands the buy-ins back, so nobody can farm the bank by opening and closing games.
  if new.status = 'done' and old.status <> 'done' and not old.paid_out and new.mode in ('unranked', 'ranked') then
    if (select count(*) from public.game_events where game_id = new.id and kind in ('judge', 'final_judge')) >= 10 then
      perform public.pay_out(new);
    elsif new.buy_ins_taken or (old.status = 'lobby' and new.mode = 'ranked') then
      insert into public.bank_ledger (user_id, amount, kind, game_id, note)
        select user_id, -amount, 'refund', new.id, 'Game ended before it was played' from public.bank_ledger where game_id = new.id and kind = 'buy_in';
    end if;
    new.paid_out := true;
  end if;
  -- abandoned before the end: hand the buy-ins back
  if new.status = 'abandoned' and old.status <> 'abandoned' and old.buy_ins_taken and not old.paid_out then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      select user_id, -amount, 'refund', new.id, 'Game cancelled' from public.bank_ledger where game_id = new.id and kind = 'buy_in';
    new.paid_out := true;
  end if;
  return new;
end $$;
drop trigger if exists games_money on public.games;
create trigger games_money before insert or update on public.games for each row execute function public.games_money();

-- deleted before it finished: refund (the rows keep no game link, since the game is gone)
create or replace function public.games_money_delete() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.buy_ins_taken and not old.paid_out and not old.is_test then
    insert into public.bank_ledger (user_id, amount, kind, note)
      select user_id, -amount, 'refund', 'Game deleted: ' || coalesce(old.title, 'untitled') from public.bank_ledger where game_id = old.id and kind = 'buy_in';
  end if;
  return old;
end $$;
drop trigger if exists games_money_delete on public.games;
create trigger games_money_delete before delete on public.games for each row execute function public.games_money_delete();

-- ── starter grant: 100k for everyone, now and for every new player ──
create or replace function public.starter_grant() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.bank_ledger (user_id, amount, kind, note) values (new.id, 100000, 'grant', 'Starter grant');
  return new;
end $$;
drop trigger if exists profiles_starter_grant on public.profiles;
create trigger profiles_starter_grant after insert on public.profiles for each row execute function public.starter_grant();
insert into public.bank_ledger (user_id, amount, kind, note)
select p.id, 100000, 'grant', 'Starter grant' from public.profiles p
 where not exists (select 1 from public.bank_ledger b where b.user_id = p.id and b.kind = 'grant');

-- ── a host never sits at their own table (test games excepted) ──
create or replace function public.host_not_seated() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.seat is not null and exists (select 1 from public.games g where g.id = new.game_id and g.host_id = new.user_id and not g.is_test) then
    raise exception 'The host can''t play in their own game';
  end if;
  return new;
end $$;
drop trigger if exists game_players_host_not_seated on public.game_players;
create trigger game_players_host_not_seated before insert or update of seat on public.game_players
  for each row execute function public.host_not_seated();

-- ── buzz checks: refuse impossible times, and record what the server saw ──
alter table public.games add column if not exists armed_at timestamptz;
alter table public.buzzes add column if not exists server_ms integer;   -- server time from the host arming to this buzz arriving
create or replace function public.games_armed_at() returns trigger language plpgsql as $$
begin
  if coalesce((new.public_state->>'armed_seq')::int, 0) > 0
     and (new.public_state->>'armed_seq') is distinct from (old.public_state->>'armed_seq') then
    new.armed_at := clock_timestamp();
  end if;
  return new;
end $$;
drop trigger if exists games_armed_at on public.games;
create trigger games_armed_at before update on public.games for each row execute function public.games_armed_at();
create or replace function public.buzz(p_game uuid, p_seq integer, p_reaction integer)
returns void language plpgsql security definer set search_path = public as $$
declare v_armed timestamptz;
begin
  if not exists (select 1 from public.game_players
                  where game_id = p_game and user_id = auth.uid() and seat is not null) then
    raise exception 'Not a contestant';
  end if;
  if coalesce((select (public_state->>'armed_seq')::int from public.games where id = p_game), -1) <> p_seq then
    raise exception 'Buzzers are not armed for this clue';
  end if;
  if p_reaction < 100 then raise exception 'Too early'; end if;   -- faster than a person can react
  select armed_at into v_armed from public.games where id = p_game;
  insert into public.buzzes (game_id, clue_seq, user_id, reaction_ms, server_ms)
  values (p_game, p_seq, auth.uid(), p_reaction,
          case when v_armed is null then null else (extract(epoch from clock_timestamp() - v_armed) * 1000)::int end)
  on conflict do nothing;
end $$;
-- Admin: buzz check. For each player, how far their claimed reaction times sit below what the server saw
-- (the gap is normal network lag, a few hundred ms; a player whose gap is far bigger than everyone else's
-- in the same games is claiming times their buzzes didn't take).
create or replace function public.buzz_check() returns table (user_id uuid, username text, buzzes bigint, median_claimed int, median_gap int, games_median_gap int)
language sql stable security definer set search_path = public as $$
  with b as (select b.*, b.server_ms - b.reaction_ms as gap from public.buzzes b where b.server_ms is not null and public.is_admin()),
       g as (select game_id, percentile_cont(0.5) within group (order by gap) as med from b group by game_id)
  select b.user_id, p.username, count(*), percentile_cont(0.5) within group (order by b.reaction_ms)::int,
         percentile_cont(0.5) within group (order by b.gap)::int, percentile_cont(0.5) within group (order by g.med)::int
    from b join g on g.game_id = b.game_id join public.profiles p on p.id = b.user_id
   group by b.user_id, p.username order by 5 desc
$$;

-- ── tiers: only ranked games (and the legacy ones from before this patch) count ──
do $$ declare src text; begin
  select pg_get_functiondef('public.recompute_ratings()'::regprocedure) into src;
  if position('gm.mode in' in src) = 0 then
    src := replace(src, 'where gm.status = ''done'' and not gm.is_test', 'where gm.status = ''done'' and not gm.is_test and gm.mode in (''ranked'', ''legacy'')');
    execute src;
  end if;
end $$;

-- ── backfill: legacy games pay what an unranked game would have ──
insert into public.bank_ledger (user_id, amount, kind, game_id, note)
select gp.user_id,
       case when gp.seat = coalesce(nullif(g.public_state->>'winner_seat', '')::smallint,
                                    (select seat from public.game_players x where x.game_id = g.id and x.seat is not null order by score desc, seat limit 1))
            then 100000 else 25000 end,
       'backfill', g.id, 'Games played before the bank'
  from public.games g join public.game_players gp on gp.game_id = g.id and gp.seat is not null
 where g.mode = 'legacy' and g.status = 'done' and not g.is_test
   and not exists (select 1 from public.bank_ledger b where b.game_id = g.id and b.kind = 'backfill');

grant execute on function public.my_bank(), public.lobby_can_cover(uuid), public.game_banked(uuid), public.ranked_payouts(bigint, int), public.stake_buy_in(text) to anon, authenticated;
revoke execute on function public.bank_balance(uuid), public.pay_out(public.games) from anon, authenticated;
grant execute on function public.admin_bank_adjust(uuid, bigint, text), public.buzz_check(), public.admin_balances() to authenticated;
revoke execute on function public.starter_grant(), public.host_not_seated(), public.games_armed_at() from anon, authenticated;


-- ───────────────────────────── the store, characters, the collection log (patch 010) ─────────────────────────────
create table if not exists public.store_items (
  id        text primary key,
  name      text not null,
  slot      text,
  draw      integer not null,                 -- game item id whose models we draw
  wear      smallint not null,                -- equipment slot (0 head, 1 cape, 2 neck, 3 weapon, 4 body, 5 shield, 7 legs, 9 hands, 10 feet)
  hides     smallint[] not null default '{}', -- body parts it covers (8 hair, 11 jaw, 6 arms...)
  kind      text not null check (kind in ('buy', 'earned', 'variant')),
  price     bigint,
  sell      bigint,
  base      text,
  tradeable boolean,
  season    text check (season is null or season in ('birthday', 'easter', 'pride', 'halloween', 'christmas')),   -- holiday reward (patch 012)
  active    boolean not null default true,
  updated_at timestamptz not null default now()
);
create index if not exists store_items_kind_idx on public.store_items (kind, active);
create table if not exists public.store_kits (
  id     text primary key,
  name   text not null,
  price  bigint not null,
  sell   bigint not null,
  pairs  jsonb not null,                      -- [[base item id, variant item id], ...]
  active boolean not null default true,
  updated_at timestamptz not null default now()
);
create table if not exists public.owned_items (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  item_id    text not null references public.store_items(id) on delete cascade,
  how        text not null check (how in ('bought', 'earned')),
  paid       bigint not null default 0,
  created_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
create table if not exists public.owned_kits (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  kit_id     text not null references public.store_kits(id) on delete cascade,
  paid       bigint not null default 0,
  created_at timestamptz not null default now(),
  primary key (user_id, kit_id)
);
create table if not exists public.collection_log (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  item_id    text not null references public.store_items(id) on delete cascade,
  game_id    uuid references public.games(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
create table if not exists public.characters (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  body       smallint not null default 0 check (body in (0, 1)),   -- 0 = body type A, 1 = body type B
  kits       jsonb not null default '{}',     -- body part -> identity kit id (hair, jaw, torso, arms, hands, legs, feet)
  colors     jsonb not null default '[]',     -- hair, torso, legs, feet, skin
  equipped   jsonb not null default '{}',     -- slot -> item id
  looks      jsonb not null default '{}',     -- base item id -> variant item id (needs the kit)
  updated_at timestamptz not null default now()
);
do $$ begin
  alter table public.store_items enable row level security; alter table public.store_kits enable row level security;
  alter table public.owned_items enable row level security; alter table public.owned_kits enable row level security;
  alter table public.collection_log enable row level security; alter table public.characters enable row level security;
end $$;
drop policy if exists "store readable" on public.store_items;   create policy "store readable" on public.store_items for select using (true);
drop policy if exists "admins edit store" on public.store_items; create policy "admins edit store" on public.store_items for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists "kits readable" on public.store_kits;      create policy "kits readable" on public.store_kits for select using (true);
drop policy if exists "admins edit kits" on public.store_kits;   create policy "admins edit kits" on public.store_kits for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists "owned readable" on public.owned_items;    create policy "owned readable" on public.owned_items for select using (true);
drop policy if exists "owned kits readable" on public.owned_kits; create policy "owned kits readable" on public.owned_kits for select using (true);
drop policy if exists "log readable" on public.collection_log;   create policy "log readable" on public.collection_log for select using (true);
drop policy if exists "characters readable" on public.characters; create policy "characters readable" on public.characters for select using (true);
grant select on public.store_items, public.store_kits, public.owned_items, public.owned_kits, public.collection_log, public.characters to anon, authenticated;
grant insert, update, delete on public.store_items, public.store_kits to authenticated;   -- RLS: admins only

-- ── buying and selling (all bank GP moves go through the ledger) ──
create or replace function public.buy_item(p_item text) returns void language plpgsql security definer set search_path = public as $$
declare it public.store_items;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  select * into it from public.store_items where id = p_item and active;
  if it.id is null or it.kind <> 'buy' or it.price is null then raise exception 'That isn''t for sale'; end if;
  if exists (select 1 from public.owned_items where user_id = auth.uid() and item_id = p_item) then raise exception 'You already have that'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));       -- one purchase at a time per player
  if public.bank_balance(auth.uid()) < it.price then raise exception 'Not enough in the bank for %', it.name; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), -it.price, 'purchase', it.name);
  insert into public.owned_items (user_id, item_id, how, paid) values (auth.uid(), p_item, 'bought', it.price);
end $$;

create or replace function public.sell_item(p_item text) returns void language plpgsql security definer set search_path = public as $$
declare it public.store_items; v_sell bigint;
begin
  select * into it from public.store_items where id = p_item;
  if not exists (select 1 from public.owned_items where user_id = auth.uid() and item_id = p_item and how = 'bought') then
    raise exception 'You can only sell things you bought';
  end if;
  v_sell := coalesce(it.sell, 0);
  delete from public.owned_items where user_id = auth.uid() and item_id = p_item;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), v_sell, 'sale', it.name);
  -- take it (or any look of it) off
  update public.characters c set equipped = (select coalesce(jsonb_object_agg(k, v), '{}') from jsonb_each(c.equipped) e(k, v)
           where v #>> '{}' <> p_item and v #>> '{}' not in (select id from public.store_items where base = p_item)),
         looks = c.looks - p_item, updated_at = now()
   where c.user_id = auth.uid();
end $$;

create or replace function public.buy_kit(p_kit text) returns void language plpgsql security definer set search_path = public as $$
declare k public.store_kits;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  select * into k from public.store_kits where id = p_kit and active;
  if k.id is null then raise exception 'That isn''t for sale'; end if;
  if exists (select 1 from public.owned_kits where user_id = auth.uid() and kit_id = p_kit) then raise exception 'You already have that'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if public.bank_balance(auth.uid()) < k.price then raise exception 'Not enough in the bank for %', k.name; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), -k.price, 'purchase', k.name);
  insert into public.owned_kits (user_id, kit_id, paid) values (auth.uid(), p_kit, k.price);
end $$;

create or replace function public.sell_kit(p_kit text) returns void language plpgsql security definer set search_path = public as $$
declare k public.store_kits; v_variants text[];
begin
  select * into k from public.store_kits where id = p_kit;
  if not exists (select 1 from public.owned_kits where user_id = auth.uid() and kit_id = p_kit) then raise exception 'You don''t have that kit'; end if;
  delete from public.owned_kits where user_id = auth.uid() and kit_id = p_kit;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), k.sell, 'sale', k.name);
  -- drop the looks this kit gave, unless another kit you still own gives the same one
  select array_agg(p->>1) into v_variants from jsonb_array_elements(k.pairs) p;
  update public.characters c set
    looks = (select coalesce(jsonb_object_agg(b, v), '{}') from jsonb_each(c.looks) e(b, v)
              where not (v #>> '{}' = any (v_variants)) or public.has_look(auth.uid(), b, v #>> '{}')),
    updated_at = now()
   where c.user_id = auth.uid();
end $$;

-- Can this player show base item p_base as variant p_variant? (a kit they own pairs the two)
create or replace function public.has_look(p_user uuid, p_base text, p_variant text) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.owned_kits o join public.store_kits k on k.id = o.kit_id
                  where o.user_id = p_user and k.pairs @> jsonb_build_array(jsonb_build_array(p_base, p_variant)))
$$;

-- ── saving a character ──
create or replace function public.save_character(p_body smallint, p_kits jsonb, p_colors jsonb, p_equipped jsonb, p_looks jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare old public.characters; e record; it public.store_items; v_fee bigint := 25000;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  -- gear: only what you own, each in its own slot; a look only with the kit for it
  for e in select key, value #>> '{}' as item from jsonb_each(coalesce(p_equipped, '{}')) loop
    select * into it from public.store_items where id = e.item;
    if it.id is null then raise exception 'Unknown item %', e.item; end if;
    if it.wear::text <> e.key then raise exception '% doesn''t go in that slot', it.name; end if;
    if not exists (select 1 from public.owned_items where user_id = auth.uid() and item_id = it.id) then raise exception 'You don''t own %', it.name; end if;
  end loop;
  if p_equipped ? '5' and exists (select 1 from public.store_items where id = p_equipped->>'3' and slot = '2h') then
    raise exception 'A two-handed weapon leaves no hand for a shield';
  end if;
  for e in select key, value #>> '{}' as item from jsonb_each(coalesce(p_looks, '{}')) loop
    if not public.has_look(auth.uid(), e.key, e.item) then raise exception 'That look needs its kit'; end if;
  end loop;
  select * into old from public.characters where user_id = auth.uid();
  -- the Makeover Mage charges for a new body or features (not for the first character, not for gear)
  if old.user_id is not null and (old.body, old.kits, old.colors) is distinct from (p_body, coalesce(p_kits, '{}'), coalesce(p_colors, '[]')) then
    perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
    if public.bank_balance(auth.uid()) < v_fee then raise exception 'The Makeover Mage charges 25k, and your bank is short'; end if;
    insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), -v_fee, 'purchase', 'Makeover Mage');
  end if;
  insert into public.characters (user_id, body, kits, colors, equipped, looks, updated_at)
  values (auth.uid(), p_body, coalesce(p_kits, '{}'), coalesce(p_colors, '[]'), coalesce(p_equipped, '{}'), coalesce(p_looks, '{}'), now())
  on conflict (user_id) do update set body = excluded.body, kits = excluded.kits, colors = excluded.colors,
    equipped = excluded.equipped, looks = excluded.looks, updated_at = now();
end $$;

grant execute on function public.buy_item(text), public.sell_item(text), public.buy_kit(text), public.sell_kit(text),
  public.save_character(smallint, jsonb, jsonb, jsonb, jsonb) to authenticated;
revoke execute on function public.has_look(uuid, text, text) from anon;

-- ───────────────────────────── seasons and earned drops (patches 012, 013) ─────────────────────────────
alter table public.collection_log add column if not exists source text;
do $$ begin alter publication supabase_realtime add table public.collection_log; exception when duplicate_object then null; end $$;

-- Which holiday it is (Pacific time): Christmas Dec 1 - Jan 6, Halloween Oct 15 - Nov 7, the game's birthday
-- Feb 15 - Mar 7 (launched Feb 22 2013), Easter a week either side of Easter Sunday.
create or replace function public.easter_sunday(y int) returns date language plpgsql immutable as $$
declare a int := y % 19; b int := y / 100; c int := y % 100; d int; e int; f int; g int; h int; i int; k int; l int; m int; mo int; dy int;
begin
  d := b / 4; e := b % 4; f := (b + 8) / 25; g := (b - f + 1) / 3; h := (19 * a + b - d - g + 15) % 30;
  i := c / 4; k := c % 4; l := (32 + 2 * e + 2 * i - h - k) % 7; m := (a + 11 * h + 22 * l) / 451;
  mo := (h + l - 7 * m + 114) / 31; dy := ((h + l - 7 * m + 114) % 31) + 1;
  return make_date(y, mo, dy);
end $$;
create or replace function public.current_season(p_at timestamptz default now()) returns text language plpgsql stable as $$
declare d date := (p_at at time zone 'America/Los_Angeles')::date; md int := extract(month from d)::int * 100 + extract(day from d)::int;
begin
  if md >= 1201 or md <= 106 then return 'christmas'; end if;
  if md between 1015 and 1107 then return 'halloween'; end if;
  if md between 215 and 307 then return 'birthday'; end if;
  if d between public.easter_sunday(extract(year from d)::int) - 7 and public.easter_sunday(extract(year from d)::int) + 7 then return 'easter'; end if;
  return null;
end $$;

-- Give one piece the player doesn't have from a set (by name pattern) or a season. Returns the item, or null.
create or replace function public.drop_award(p_user uuid, p_game uuid, p_source text, p_names text, p_season text default null)
returns text language plpgsql security definer set search_path = public as $$
declare v_item text;
begin
  select s.id into v_item from public.store_items s
   where s.active and s.kind = 'earned'
     and (p_names is null or s.name ~ p_names) and (p_season is null or s.season = p_season)
     and not exists (select 1 from public.collection_log c where c.user_id = p_user and c.item_id = s.id)
   order by random() limit 1;
  if v_item is null then return null; end if;
  insert into public.collection_log (user_id, item_id, game_id, source) values (p_user, v_item, p_game, p_source) on conflict do nothing;
  insert into public.owned_items (user_id, item_id, how, paid) values (p_user, v_item, 'earned', 0) on conflict do nothing;
  return v_item;
end $$;

-- Undo a game's drops (deleted, abandoned, or too short to count).
create or replace function public.drops_take_back(p_game uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.owned_items o using public.collection_log c
   where c.game_id = p_game and o.user_id = c.user_id and o.item_id = c.item_id and o.how = 'earned';
  delete from public.collection_log where game_id = p_game;
end $$;

-- Odds, with a switch for testing on a local copy: set test.drops_always = 'on' and every roll hits.
create or replace function public.drop_roll(p_odds numeric) returns boolean language sql volatile as $$
  select coalesce(current_setting('test.drops_always', true), '') = 'on' or random() < p_odds
$$;

-- During the game: each judged answer
create or replace function public.drops_on_event() returns trigger language plpgsql security definer set search_path = public as $$
declare g public.games; ev record; v_cur text; v_other_wrong boolean := false; v_streak int := 0; v_wrong int := 0;
        v_right boolean; v_r boolean; v_steal boolean := false; v_cat text;
begin
  if new.kind <> 'judge' or new.user_id is null then return null; end if;
  select * into g from public.games where id = new.game_id;
  if g.id is null or g.is_test or g.status in ('lobby', 'done', 'abandoned') then return null; end if;
  v_right := coalesce((new.data->>'right')::boolean, false);
  -- walk the log up to this answer: the player's streaks, and whether someone else missed this clue first
  for ev in select id, kind, clue_id, user_id, data from public.game_events where game_id = new.game_id and id <= new.id order by id loop
    if ev.kind = 'pick' then v_cur := ev.clue_id; v_other_wrong := false;
    elsif ev.kind = 'judge' then
      v_r := coalesce((ev.data->>'right')::boolean, false);
      if ev.user_id = new.user_id then
        if ev.id = new.id then v_steal := v_r and not coalesce((ev.data->>'dd')::boolean, false) and v_other_wrong and ev.clue_id = v_cur; end if;
        if v_r then v_streak := v_streak + 1; v_wrong := 0; else v_streak := 0; v_wrong := v_wrong + 1; end if;
      elsif v_r then v_streak := 0;
      elsif ev.clue_id = v_cur then v_other_wrong := true;
      end if;
    end if;
  end loop;
  if v_steal and public.drop_roll(1.0 / 8) then
    perform public.drop_award(new.user_id, new.game_id, 'steal', '^Rogue (mask|top|trousers|gloves|boots)$');
  end if;
  if v_right and v_streak > 0 and v_streak % 5 = 0 and public.drop_roll(0.25) then
    perform public.drop_award(new.user_id, new.game_id, 'streak', '^Pyromancer (hood|garb|robe|boots)$');
  end if;
  if not v_right and v_wrong > 0 and v_wrong % 3 = 0 and public.drop_roll(0.1) then
    perform public.drop_award(new.user_id, new.game_id, 'wrong3', '^(Jester (hat|scarf|cape)|Silly jester (hat|top|tights|boots)|Clown (mask|gown|trousers|shoes|bow tie))$');
  end if;
  if v_right then
    select category into v_cat from public.clues where id = new.clue_id;
    if v_cat = 'Misc.' and public.drop_roll(1.0 / 6) then
      perform public.drop_award(new.user_id, new.game_id, 'random_event',
        '^(Mime (mask|top|legs|gloves|boots)|Zombie (mask|shirt|trousers|gloves|boots)|Camo (helmet|top|bottoms)|Lederhosen (hat|top|shorts)|Beekeeper''s (hat|top|legs|gloves|boots)|Frog mask)$');
    end if;
  end if;
  return null;
end $$;
drop trigger if exists drops_on_event on public.game_events;
create trigger drops_on_event after insert on public.game_events for each row execute function public.drops_on_event();

-- At the end of a game
create or replace function public.drops_on_finish() returns trigger language plpgsql security definer set search_path = public as $$
declare v_judged int; v_win int; v_season text; p record; v_min bigint; v_hosted int;
begin
  if new.is_test then return null; end if;
  if new.status = 'abandoned' and old.status is distinct from 'abandoned' then perform public.drops_take_back(new.id); return null; end if;
  if not (new.status = 'done' and old.status is distinct from 'done') then return null; end if;
  select count(*) into v_judged from public.game_events where game_id = new.id and kind in ('judge', 'final_judge');
  if v_judged < 10 then perform public.drops_take_back(new.id); return null; end if;
  v_win := nullif(new.public_state->>'winner_seat', '')::int;

  -- below zero
  for p in select user_id from public.game_players where game_id = new.id and seat is not null and resigned_at is null and score < 0 loop
    if public.drop_roll(0.2) then perform public.drop_award(p.user_id, new.id, 'below0', '^Mourner (top|trousers|gloves|boots|cloak)$'); end if;
  end loop;

  -- comeback: the winner was last (or tied last) going into the Final
  if v_win is not null then
    with pre as (
      select gp.seat, gp.user_id, gp.score - coalesce((select sum(case when coalesce((e.data->>'right')::boolean, false)
                then (e.data->>'wager')::bigint else -(e.data->>'wager')::bigint end)
                from public.game_events e where e.game_id = new.id and e.kind = 'final_judge' and e.user_id = gp.user_id), 0) as before_final
        from public.game_players gp where gp.game_id = new.id and gp.seat is not null)
    select min(before_final) into v_min from pre;
    if (select count(*) from public.game_players where game_id = new.id and seat is not null) >= 2
       and exists (select 1 from public.game_events where game_id = new.id and kind = 'final_judge')
       and (select gp.score - coalesce((select sum(case when coalesce((e.data->>'right')::boolean, false)
                then (e.data->>'wager')::bigint else -(e.data->>'wager')::bigint end)
                from public.game_events e where e.game_id = new.id and e.kind = 'final_judge' and e.user_id = gp.user_id), 0)
            from public.game_players gp where gp.game_id = new.id and gp.seat = v_win) <= v_min then
      perform public.drop_award((select user_id from public.game_players where game_id = new.id and seat = v_win), new.id, 'comeback', '^Cape of Legends$');
    end if;
  end if;

  -- holiday season: the winner always, everyone else 1 in 3
  v_season := public.current_season(coalesce(new.finished_at, now()));
  if v_season is not null then
    for p in select user_id, seat from public.game_players where game_id = new.id and seat is not null and resigned_at is null loop
      if p.seat = v_win or public.won_seat(new.public_state, p.seat::smallint) or public.drop_roll(1.0 / 3) then perform public.drop_award(p.user_id, new.id, 'season', null, v_season); end if;
    end loop;
  end if;

  -- the host: a tuxedo piece every 2nd real game hosted, then the top hat at 20
  select count(*) into v_hosted from public.games g
   where g.host_id = new.host_id and g.status = 'done' and not g.is_test
     and (select count(*) from public.game_events e where e.game_id = g.id and e.kind in ('judge', 'final_judge')) >= 10;
  if v_hosted % 2 = 0 then
    if public.drop_award(new.host_id, new.id, 'host', '^((Dark|Light) tuxedo (jacket|cuffs|trousers|shoes)|(Dark|Light) bow tie)$') is null and v_hosted >= 20 then
      perform public.drop_award(new.host_id, new.id, 'host', '^Top hat & monocle$');
    end if;
  end if;
  return null;
end $$;
drop trigger if exists drops_on_finish on public.games;
create trigger drops_on_finish after update of status on public.games for each row execute function public.drops_on_finish();

create or replace function public.drops_on_delete() returns trigger language plpgsql security definer set search_path = public as $$
begin perform public.drops_take_back(old.id); return old; end $$;
drop trigger if exists drops_on_delete on public.games;
create trigger drops_on_delete before delete on public.games for each row execute function public.drops_on_delete();

revoke execute on function public.drop_award(uuid, uuid, text, text, text), public.drops_take_back(uuid) from public, anon, authenticated;

-- ───────────────────────────── resigning (patch 014) ─────────────────────────────
alter table public.game_players add column if not exists resigned_at timestamptz;
grant select (resigned_at) on public.game_players to anon, authenticated;   -- game_players is read column by column

create or replace function public.resign(p_game uuid) returns void language plpgsql security definer set search_path = public as $$
declare g public.games;
begin
  select * into g from public.games where id = p_game;
  if g.id is null then raise exception 'No such game'; end if;
  if g.status not in ('round1', 'round2', 'final') then raise exception 'You can only resign while the game is being played'; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = auth.uid() and resigned_at is not null) then
    raise exception 'You already resigned from this game';
  end if;
  update public.game_players set resigned_at = now()
   where game_id = p_game and user_id = auth.uid() and seat is not null;
  if not found then raise exception 'You''re not playing in this game'; end if;
end $$;
grant execute on function public.resign(uuid) to authenticated;

-- no buzzing after resigning
create or replace function public.buzz_not_resigned() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.game_players where game_id = new.game_id and user_id = new.user_id and resigned_at is not null) then
    raise exception 'You resigned from this game';
  end if;
  return new;
end $$;
drop trigger if exists buzz_not_resigned on public.buzzes;
create trigger buzz_not_resigned before insert on public.buzzes for each row execute function public.buzz_not_resigned();


select public.recompute_ratings();
-- Patch 018: the player in control picks a square on their own screen (for players not in voice chat).
-- Click a square, click it again to lock it in; the pick shows on the host console, the stream and every player's
-- board, and the host is warned if they open a different square. Once locked it can't be changed (the host can still
-- open whatever they like). The pick clears itself when the host opens a clue, control moves on, or the round ends.
-- Safe to run twice.
alter table public.games add column if not exists board_pick jsonb;   -- { seat, col, row, at }

create or replace function public.pick_tile(p_game uuid, p_col int, p_row int) returns void
language plpgsql security definer set search_path = public as $$
declare g public.games; v_seat smallint;
begin
  select * into g from public.games where id = p_game for update;
  if g.id is null then raise exception 'That game doesn''t exist'; end if;
  if g.status not in ('round1', 'round2') or coalesce(g.public_state->>'phase', '') <> 'board' then
    raise exception 'Squares can only be picked from the board'; end if;
  select seat into v_seat from public.game_players
   where game_id = p_game and user_id = auth.uid() and seat is not null and resigned_at is null;
  if v_seat is null or v_seat is distinct from nullif(g.public_state->>'control_seat', '')::smallint then
    raise exception 'It isn''t your pick'; end if;
  if p_col not between 0 and 5 or p_row not between 0 and 4 then raise exception 'That isn''t a square on the board'; end if;
  if coalesce((g.public_state->'taken'->p_col->>p_row)::boolean, false) then raise exception 'That square has been played'; end if;
  if g.board_pick is not null then raise exception 'You''ve already locked in a pick'; end if;
  update public.games set board_pick = jsonb_build_object('seat', v_seat, 'col', p_col, 'row', p_row, 'at', now()) where id = p_game;
end $$;
revoke all on function public.pick_tile(uuid, int, int) from public, anon;
grant execute on function public.pick_tile(uuid, int, int) to authenticated;

-- the pick only lives while that player is picking from the board
create or replace function public.clear_board_pick() returns trigger language plpgsql as $$
begin
  if new.board_pick is not null and (new.status not in ('round1', 'round2')
      or coalesce(new.public_state->>'phase', '') <> 'board'
      or (new.public_state->>'control_seat') is distinct from (new.board_pick->>'seat')) then
    new.board_pick := null;
  end if;
  return new;
end $$;
drop trigger if exists clear_board_pick on public.games;
create trigger clear_board_pick before update on public.games for each row execute function public.clear_board_pick();
-- Patch 019: Quizmasters (Jeff, Dec 6 2026). A staff role between host and admin: everything a host can do, plus
-- "My boards": custom boards they write and save to their account, then load when hosting. Each column is a bank
-- category, their own named category (written clues in any rows, the empty rows filled from a bank category they
-- pick), or left empty for a random one. Values stay the standard ladder. Custom boards are for unranked games only.
-- Written clues are readable only by their author and admins; once a game starts, they travel in that game's
-- host-only secrets. Safe to run twice.

-- ── the role ──
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('player', 'host', 'quizmaster', 'admin'));

create or replace function public.is_host() returns boolean
language sql stable security definer set search_path = public as $$
  select public.my_role() in ('host', 'quizmaster', 'admin')
$$;

create or replace function public.is_quizmaster() returns boolean
language sql stable security definer set search_path = public as $$
  select public.my_role() in ('quizmaster', 'admin')
$$;
grant execute on function public.is_quizmaster() to anon, authenticated;

create or replace function public.set_role(p_user uuid, p_role text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_role not in ('player', 'host', 'quizmaster', 'admin') then raise exception 'Bad role'; end if;
  update public.profiles set role = p_role where id = p_user;
end $$;

-- ── saved boards ──
-- data: { round1: [col x6], round2: [col x6], final: {category, clue, answer, notes, source} | null }
--   col: { name, fill, clues: [ {clue, answer, notes, source} | null x5 ] }   (name '' = random; fill = bank category for empty rows)
create table if not exists public.qm_boards (
  id         uuid primary key default gen_random_uuid(),
  owner      uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title      text not null check (char_length(btrim(title)) between 1 and 80),
  data       jsonb not null default '{}'::jsonb check (pg_column_size(data) < 200000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists qm_boards_owner_idx on public.qm_boards (owner, updated_at desc);
alter table public.qm_boards enable row level security;
drop policy if exists "quizmaster reads own boards"   on public.qm_boards;
drop policy if exists "quizmaster makes boards"       on public.qm_boards;
drop policy if exists "quizmaster edits own boards"   on public.qm_boards;
drop policy if exists "quizmaster deletes own boards" on public.qm_boards;
create policy "quizmaster reads own boards"   on public.qm_boards for select using (owner = auth.uid() or public.is_admin());
create policy "quizmaster makes boards"       on public.qm_boards for insert with check (owner = auth.uid() and public.is_quizmaster());
create policy "quizmaster edits own boards"   on public.qm_boards for update using ((owner = auth.uid() and public.is_quizmaster()) or public.is_admin())
                                                                       with check (owner = auth.uid() or public.is_admin());
create policy "quizmaster deletes own boards" on public.qm_boards for delete using (owner = auth.uid() or public.is_admin());
grant select, insert, update, delete on public.qm_boards to authenticated;

create or replace function public.qm_boards_touch() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
drop trigger if exists qm_boards_touch on public.qm_boards;
create trigger qm_boards_touch before update on public.qm_boards for each row execute function public.qm_boards_touch();

-- ── written clues travel with the game (host-only, like the rest of the secrets) ──
alter table public.game_secrets add column if not exists custom jsonb;   -- clue id -> {category, clue, answer, host_notes, source}

create or replace function public.custom_board_rules() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.custom is not null and new.custom <> '{}'::jsonb then
    if not public.is_quizmaster() then raise exception 'Only quizmasters can host their own boards'; end if;
    if exists (select 1 from public.games g where g.id = new.game_id and g.mode = 'ranked') then
      raise exception 'Boards from My boards are for unranked games'; end if;
  end if;
  return new;
end $$;
drop trigger if exists custom_board_rules on public.game_secrets;
create trigger custom_board_rules before insert or update on public.game_secrets for each row execute function public.custom_board_rules();

-- and a game with a custom board can't be switched to ranked afterwards
create or replace function public.custom_board_unranked() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.mode = 'ranked' and new.mode is distinct from old.mode
     and exists (select 1 from public.game_secrets s where s.game_id = new.id and s.custom is not null and s.custom <> '{}'::jsonb) then
    raise exception 'Boards from My boards are for unranked games';
  end if;
  return new;
end $$;
drop trigger if exists custom_board_unranked on public.games;
create trigger custom_board_unranked before update of mode on public.games for each row execute function public.custom_board_unranked();
-- Patch 020: admin record editing with an audit log (Jeff, Dec 5 2026 to-do).
--  * admin_fix_game: correct a finished game's scores and/or winner. Money follows: ranked games re-run the payout
--    rules on the corrected result; unranked games keep who was inside the daily limit and move the 100k win.
--    Each affected player gets one 'correction' line in their bank for the difference, with the admin's reason.
--    Ratings and tiers are worked out again.
--  * admin_void_game: the game didn't count. Every player's money from it nets back to zero (buy-ins included),
--    drops earned in it are taken back, and it leaves the hiscores and ratings (status 'abandoned', voided_at set).
--  * admin_bank_adjust now writes to the audit log too.
--  * admin_audit: who changed what, before and after, and why. Admins read it; players see their bank lines.
-- The ledger stays append-only. Safe to run twice.

alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction'));

alter table public.games add column if not exists voided_at timestamptz;
alter table public.games add column if not exists void_note text;

create table if not exists public.admin_audit (
  id         bigint generated always as identity primary key,
  admin_id   uuid default auth.uid() references public.profiles(id) on delete set null,
  action     text not null,                 -- fix_game, void_game, bank_adjust
  game_id    uuid references public.games(id) on delete set null,
  user_id    uuid references public.profiles(id) on delete set null,
  details    jsonb,
  note       text not null,
  created_at timestamptz not null default now()
);
create index if not exists admin_audit_time_idx on public.admin_audit (created_at desc);
alter table public.admin_audit enable row level security;
drop policy if exists "admins read the audit log" on public.admin_audit;
create policy "admins read the audit log" on public.admin_audit for select using (public.is_admin());
revoke insert, update, delete on public.admin_audit from anon, authenticated;
grant select on public.admin_audit to authenticated;

-- What each player banked from one finished game: payouts plus any corrections
create or replace function public.game_banked(p_game uuid) returns table (user_id uuid, amount bigint)
language sql stable security definer set search_path = public as $$
  select b.user_id, sum(b.amount)::bigint from public.bank_ledger b
    join public.games g on g.id = b.game_id and g.status = 'done'
   where b.game_id = p_game and b.kind in ('payout', 'correction') group by b.user_id
$$;

create or replace function public.admin_bank_adjust(p_user uuid, p_amount bigint, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Give a reason; the player sees it in their bank history'; end if;
  if p_amount = 0 then raise exception 'Enter an amount'; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (p_user, p_amount, 'admin', trim(p_note));
  insert into public.admin_audit (action, user_id, details, note) values ('bank_adjust', p_user, jsonb_build_object('amount', p_amount), trim(p_note));
end $$;

create or replace function public.admin_fix_game(p_game uuid, p_scores jsonb, p_winner_seat int, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare g public.games; v_note text := btrim(coalesce(p_note, '')); v_before jsonb; v_after jsonb; v_money jsonb; v_max bigint;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if v_note = '' then raise exception 'Give a reason; players see it in their bank history'; end if;
  select * into g from public.games where id = p_game for update;
  if g.id is null then raise exception 'That game doesn''t exist'; end if;
  if g.status <> 'done' or g.voided_at is not null then raise exception 'Only finished games can be corrected'; end if;
  if p_winner_seat is null or not exists (select 1 from public.game_players where game_id = p_game and seat = p_winner_seat) then
    raise exception 'Pick a winner from the players'; end if;
  if exists (select 1 from public.game_players where game_id = p_game and seat = p_winner_seat and resigned_at is not null) then
    raise exception 'A player who resigned can''t be the winner'; end if;

  select jsonb_build_object('winner_seat', g.public_state->'winner_seat', 'scores', jsonb_object_agg(user_id::text, score))
    into v_before from public.game_players where game_id = p_game and seat is not null;

  drop table if exists _fix_old; drop table if exists _fix_new;
  create temp table _fix_old on commit drop as
    select user_id, sum(amount)::bigint as amt from public.bank_ledger where game_id = p_game and kind in ('payout', 'correction') group by user_id;

  update public.game_players gp set score = (p_scores->>(gp.user_id::text))::bigint
   where gp.game_id = p_game and gp.seat is not null and p_scores ? gp.user_id::text;
  update public.games set public_state = jsonb_set(public_state, '{winner_seat}', to_jsonb(p_winner_seat)) where id = p_game returning * into g;

  -- the money, if this game paid out in the first place
  create temp table _fix_new (user_id uuid, amt bigint) on commit drop;
  if not g.is_test and g.mode in ('unranked', 'ranked') and exists (select 1 from public.bank_ledger where game_id = p_game and kind = 'payout') then
    if g.mode = 'ranked' then
      select coalesce(max(id), 0) into v_max from public.bank_ledger;
      perform public.pay_out(g);                         -- the normal rules on the corrected result...
      insert into _fix_new select user_id, sum(amount)::bigint from public.bank_ledger where game_id = p_game and kind = 'payout' and id > v_max group by user_id;
      delete from public.bank_ledger where game_id = p_game and kind = 'payout' and id > v_max;   -- ...kept as differences below
    else
      -- unranked: whoever was paid (inside the daily limit) stays paid; the 100k goes to the right winner
      insert into _fix_new select gp.user_id, case when gp.seat = p_winner_seat then 100000 else 25000 end
        from public.game_players gp join _fix_old o on o.user_id = gp.user_id
       where gp.game_id = p_game and gp.seat is not null and gp.resigned_at is null and o.amt > 0;
    end if;
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      select coalesce(n.user_id, o.user_id), coalesce(n.amt, 0) - coalesce(o.amt, 0), 'correction', p_game, 'Result corrected: ' || v_note
        from _fix_new n full join _fix_old o on o.user_id = n.user_id
       where coalesce(n.amt, 0) <> coalesce(o.amt, 0);
    select coalesce(jsonb_object_agg(coalesce(n.user_id, o.user_id)::text, coalesce(n.amt, 0) - coalesce(o.amt, 0)), '{}'::jsonb) into v_money
      from _fix_new n full join _fix_old o on o.user_id = n.user_id where coalesce(n.amt, 0) <> coalesce(o.amt, 0);
  end if;

  select jsonb_build_object('winner_seat', p_winner_seat, 'scores', jsonb_object_agg(user_id::text, score))
    into v_after from public.game_players where game_id = p_game and seat is not null;
  insert into public.admin_audit (action, game_id, details, note)
    values ('fix_game', p_game, jsonb_build_object('before', v_before, 'after', v_after, 'money', coalesce(v_money, '{}'::jsonb)), v_note);
  if not g.is_test then perform public.recompute_ratings(); end if;
  return coalesce(v_money, '{}'::jsonb);
end $$;

create or replace function public.admin_void_game(p_game uuid, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare g public.games; v_note text := btrim(coalesce(p_note, '')); v_money jsonb;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if v_note = '' then raise exception 'Give a reason; players see it in their bank history'; end if;
  select * into g from public.games where id = p_game for update;
  if g.id is null then raise exception 'That game doesn''t exist'; end if;
  if g.status <> 'done' or g.voided_at is not null then raise exception 'Only finished games can be voided'; end if;
  -- everyone's money from this game back to zero: payouts, corrections, buy-ins and refunds
  select coalesce(jsonb_object_agg(user_id::text, -net), '{}'::jsonb) into v_money
    from (select user_id, sum(amount)::bigint as net from public.bank_ledger where game_id = p_game group by user_id) x where net <> 0;
  insert into public.bank_ledger (user_id, amount, kind, game_id, note)
    select user_id, -net, 'correction', p_game, 'Game voided: ' || v_note
      from (select user_id, sum(amount)::bigint as net from public.bank_ledger where game_id = p_game group by user_id) x where net <> 0;
  -- out of the hiscores and ratings; drops earned in it are taken back (drops_on_finish on 'abandoned')
  update public.games set status = 'abandoned', voided_at = now(), void_note = v_note where id = p_game;
  insert into public.admin_audit (action, game_id, details, note)
    values ('void_game', p_game, jsonb_build_object('title', g.title, 'mode', g.mode, 'money', v_money), v_note);
  if not g.is_test then perform public.recompute_ratings(); end if;
  return v_money;
end $$;

revoke execute on function public.admin_fix_game(uuid, jsonb, int, text), public.admin_void_game(uuid, text) from public, anon;
grant execute on function public.admin_fix_game(uuid, jsonb, int, text), public.admin_void_game(uuid, text) to authenticated;
-- Patch 021: seasons, championships and qualifiers; more hiscores; the admin economy page (Jeff, Dec 6 2026).
--  * Seasons are named after the Leagues, in order (Twisted, Trailblazer, Shattered Relics, Trailblazer Reloaded,
--    Raging Echoes, Demonic Pacts): one season and one championship per League, so 6 in all. A season is a points
--    race over ranked games: 1st 3 points, 2nd 2, 3rd 1. Everything is behind an admin switch (off).
--  * The championship has 6 seats: the top of the points race (with at least the season's minimum ranked games),
--    less any seats kept for qualifier winners (0-2, the admin's choice). Admins can swap anyone in or out.
--  * Championship and qualifier games: admins only (create, see in the host list), free to play (no buy-in),
--    they count for tiers. The championship pays the season's prizes (House money, ledger kind 'prize') and its
--    League's trophies: Dragon to the champion, Rune 2nd, Adamant 3rd. A qualifier's winner takes a qualifier seat.
--  * hiscore_extras(): steals and collection log size per player. admin_economy(): GP in circulation, money in and
--    out by week, most bought items.
-- Safe to run twice.

-- ── settings: one switch for now ──
create table if not exists public.site_settings (key text primary key, value jsonb not null);
alter table public.site_settings enable row level security;
drop policy if exists "anyone reads settings" on public.site_settings;
create policy "anyone reads settings" on public.site_settings for select using (true);
insert into public.site_settings (key, value) values ('seasons_on', 'false') on conflict (key) do nothing;

-- ── seasons: one per League ──
create table if not exists public.seasons (
  id              smallint primary key,
  league          text not null,
  trophy          text not null,                  -- store id prefix: '<trophy>-dragon-trophy'
  status          text not null default 'upcoming' check (status in ('upcoming', 'running', 'ended', 'crowned')),
  starts_at       timestamptz,
  ends_at         timestamptz,
  min_games       smallint not null default 5,
  qualifier_seats smallint not null default 0 check (qualifier_seats between 0 and 2),
  prizes          bigint[] not null default '{10000000,3000000,1000000}',
  champion        uuid references public.profiles(id) on delete set null
);
alter table public.seasons enable row level security;
drop policy if exists "anyone reads seasons" on public.seasons;
create policy "anyone reads seasons" on public.seasons for select using (true);
insert into public.seasons (id, league, trophy) values
  (1, 'Twisted', 'twisted'), (2, 'Trailblazer', 'trailblazer'), (3, 'Shattered Relics', 'shattered-relics'),
  (4, 'Trailblazer Reloaded', 'trailblazer-reloaded'), (5, 'Raging Echoes', 'raging-echoes'), (6, 'Demonic Pacts', 'demonic-pacts')
on conflict (id) do nothing;

create table if not exists public.championship_seats (
  season_id smallint not null references public.seasons(id) on delete cascade,
  user_id   uuid not null references public.profiles(id) on delete cascade,
  source    text not null check (source in ('points', 'qualifier', 'admin')),
  added_at  timestamptz not null default now(),
  primary key (season_id, user_id)
);
alter table public.championship_seats enable row level security;
drop policy if exists "anyone reads championship seats" on public.championship_seats;
create policy "anyone reads championship seats" on public.championship_seats for select using (true);

-- ── games: two new kinds, tied to a season ──
alter table public.games add column if not exists season_id smallint references public.seasons(id);
alter table public.games drop constraint if exists games_mode_check;
alter table public.games add constraint games_mode_check check (mode in ('unranked', 'ranked', 'legacy', 'qualifier', 'championship'));
alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction', 'prize'));

-- only admins make, see the lobby of, or switch a game to these kinds; each needs a season
create or replace function public.event_games_rules() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.mode in ('qualifier', 'championship') then
    if tg_op = 'INSERT' or new.mode is distinct from old.mode or new.season_id is distinct from old.season_id then
      if not public.is_admin() and session_user not in ('postgres', 'supabase_admin') then raise exception 'Only admins run qualifiers and championships'; end if;
      if new.season_id is null then raise exception 'Pick the season this game belongs to'; end if;
      if new.mode = 'championship' and exists (select 1 from public.games g where g.season_id = new.season_id and g.mode = 'championship'
                                                 and g.status = 'done' and not g.is_test and g.id <> new.id) then
        raise exception 'That season''s championship has already been played'; end if;
    end if;
  elsif tg_op = 'INSERT' or new.mode is distinct from old.mode then
    new.season_id := null;
  end if;
  return new;
end $$;
drop trigger if exists event_games_rules on public.games;
create trigger event_games_rules before insert or update of mode, season_id on public.games for each row execute function public.event_games_rules();

-- seats: a championship seats only its qualified players; a qualifier only players who aren't qualified yet
create or replace function public.event_seat_rules() returns trigger language plpgsql security definer set search_path = public as $$
declare g public.games;
begin
  if new.seat is null or (tg_op = 'UPDATE' and old.seat is not null) then return new; end if;
  select * into g from public.games where id = new.game_id;
  if g.is_test or g.mode not in ('qualifier', 'championship') then return new; end if;
  if g.mode = 'championship' and not exists (select 1 from public.championship_seats where season_id = g.season_id and user_id = new.user_id) then
    raise exception 'Only the season''s qualified players can sit at the championship'; end if;
  if g.mode = 'qualifier' and exists (select 1 from public.championship_seats where season_id = g.season_id and user_id = new.user_id) then
    raise exception 'Already qualified for this championship'; end if;
  return new;
end $$;
drop trigger if exists event_seat_rules on public.game_players;
create trigger event_seat_rules before insert or update of seat on public.game_players for each row execute function public.event_seat_rules();

-- custom boards stay out of these too
create or replace function public.custom_board_rules() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.custom is not null and new.custom <> '{}'::jsonb then
    if not public.is_quizmaster() then raise exception 'Only quizmasters can host their own boards'; end if;
    if exists (select 1 from public.games g where g.id = new.game_id and g.mode in ('ranked', 'qualifier', 'championship')) then
      raise exception 'Boards from My boards are for unranked games'; end if;
  end if;
  return new;
end $$;

-- tiers: qualifiers and championships count, like ranked games
do $$ declare src text; begin
  select pg_get_functiondef('public.recompute_ratings()'::regprocedure) into src;
  if position('''championship''' in src) = 0 and position('gm.mode in (''ranked'', ''legacy'')' in src) > 0 then
    src := replace(src, 'gm.mode in (''ranked'', ''legacy'')', 'gm.mode in (''ranked'', ''legacy'', ''qualifier'', ''championship'')');
    execute src;
  end if;
end $$;

-- ── finishing a qualifier or championship (played: 10+ judged answers) ──
create or replace function public.event_finish() returns trigger language plpgsql security definer set search_path = public as $$
declare s public.seasons; v_win smallint; r record; v_place int := 0; v_tiers text[] := array['dragon', 'rune', 'adamant'];
begin
  if new.status <> 'done' or old.status = 'done' or new.is_test or new.mode not in ('qualifier', 'championship') then return new; end if;
  if (select count(*) from public.game_events where game_id = new.id and kind in ('judge', 'final_judge')) < 10 then return new; end if;
  select * into s from public.seasons where id = new.season_id;
  v_win := nullif(new.public_state->>'winner_seat', '')::smallint;
  -- places: the winner first, then by score; players who resigned last
  for r in select gp.user_id from public.game_players gp where gp.game_id = new.id and gp.seat is not null
            order by (gp.seat = v_win) desc nulls last, (gp.resigned_at is null) desc, gp.score desc, gp.seat loop
    v_place := v_place + 1;
    if new.mode = 'qualifier' then
      if v_place = 1 then insert into public.championship_seats (season_id, user_id, source) values (s.id, r.user_id, 'qualifier') on conflict do nothing; end if;
      exit;
    end if;
    exit when v_place > 3;
    if coalesce(s.prizes[v_place], 0) > 0 then
      insert into public.bank_ledger (user_id, amount, kind, game_id, note)
        values (r.user_id, s.prizes[v_place], 'prize', new.id, s.league || ' championship, ' || (array['1st', '2nd', '3rd'])[v_place]);
    end if;
    if exists (select 1 from public.store_items where id = s.trophy || '-' || v_tiers[v_place] || '-trophy') then
      insert into public.owned_items (user_id, item_id, how) values (r.user_id, s.trophy || '-' || v_tiers[v_place] || '-trophy', 'earned') on conflict do nothing;
      insert into public.collection_log (user_id, item_id, game_id) values (r.user_id, s.trophy || '-' || v_tiers[v_place] || '-trophy', new.id) on conflict do nothing;
    end if;
    if v_place = 1 then update public.seasons set champion = r.user_id, status = 'crowned' where id = s.id; end if;
  end loop;
  return new;
end $$;
drop trigger if exists event_finish on public.games;
create trigger event_finish after update of status on public.games for each row execute function public.event_finish();

-- a championship's prize shows as the game's banked money on the results cards
create or replace function public.game_banked(p_game uuid) returns table (user_id uuid, amount bigint)
language sql stable security definer set search_path = public as $$
  select b.user_id, sum(b.amount)::bigint from public.bank_ledger b
    join public.games g on g.id = b.game_id and g.status = 'done'
   where b.game_id = p_game and b.kind in ('payout', 'correction', 'prize') group by b.user_id
$$;

-- ── the points race ──
create or replace function public.season_standings(p_season smallint)
returns table (user_id uuid, username text, avatar_url text, games bigint, wins bigint, points bigint, eligible boolean, seat text)
language sql stable security definer set search_path = public as $$
  with s as (select * from public.seasons where id = p_season),
  played as (
    select gp.user_id, gm.id as game_id,
           rank() over (partition by gm.id order by public.won_seat(gm.public_state, gp.seat) desc,
                                                (gp.resigned_at is null) desc, gp.score desc) as place
      from public.games gm join public.game_players gp on gp.game_id = gm.id and gp.seat is not null, s
     where gm.mode = 'ranked' and gm.status = 'done' and not gm.is_test
       and s.starts_at is not null and gm.finished_at >= s.starts_at and (s.ends_at is null or gm.finished_at < s.ends_at))
  select p.id, p.username, p.avatar_url, count(*), count(*) filter (where pl.place = 1),
         sum(case pl.place when 1 then 3 when 2 then 2 when 3 then 1 else 0 end),
         count(*) >= (select min_games from s),
         (select c.source from public.championship_seats c where c.season_id = p_season and c.user_id = p.id)
    from played pl join public.profiles p on p.id = pl.user_id
   group by p.id, p.username, p.avatar_url
   order by 6 desc, 5 desc, 4 asc, 2
$$;

-- ── admin controls ──
create or replace function public.admin_seasons_switch(p_on boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  insert into public.site_settings (key, value) values ('seasons_on', to_jsonb(p_on)) on conflict (key) do update set value = excluded.value;
end $$;

create or replace function public.admin_season_start(p_season smallint, p_weeks int) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if exists (select 1 from public.seasons where status = 'running' and id <> p_season) then raise exception 'End the running season first'; end if;
  if (select status from public.seasons where id = p_season) <> 'upcoming' then raise exception 'That season has already been played'; end if;
  if p_weeks not between 1 and 26 then raise exception 'A season runs 1 to 26 weeks'; end if;
  update public.seasons set status = 'running', starts_at = now(), ends_at = now() + make_interval(weeks => p_weeks) where id = p_season;
end $$;

-- ending: the race stops and the top of it takes the seats (the admin can still swap players after)
create or replace function public.admin_season_end(p_season smallint) returns void language plpgsql security definer set search_path = public as $$
declare s public.seasons;
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  select * into s from public.seasons where id = p_season;
  if s.status <> 'running' then raise exception 'That season isn''t running'; end if;
  update public.seasons set status = 'ended', ends_at = least(coalesce(ends_at, now()), now()) where id = p_season;
  insert into public.championship_seats (season_id, user_id, source)
    select p_season, x.user_id, 'points' from public.season_standings(p_season) x
     where x.eligible and x.points > 0 and x.seat is null
     limit greatest(0, 6 - s.qualifier_seats - (select count(*) from public.championship_seats where season_id = p_season))
  on conflict do nothing;
end $$;

create or replace function public.admin_season_set(p_season smallint, p_min_games int, p_qualifier_seats int, p_prizes bigint[], p_weeks int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  update public.seasons set min_games = p_min_games, qualifier_seats = p_qualifier_seats, prizes = p_prizes,
         ends_at = case when status = 'running' and p_weeks is not null then starts_at + make_interval(weeks => p_weeks) else ends_at end
   where id = p_season;
end $$;

create or replace function public.admin_champ_seat(p_season smallint, p_user uuid, p_add boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if p_add then
    if (select count(*) from public.championship_seats where season_id = p_season) >= 6 then raise exception 'The championship has 6 seats: take someone out first'; end if;
    insert into public.championship_seats (season_id, user_id, source) values (p_season, p_user, 'admin') on conflict do nothing;
  else
    delete from public.championship_seats where season_id = p_season and user_id = p_user;
  end if;
  if to_regclass('public.admin_audit') is not null then   -- patch 020's changes log
    execute 'insert into public.admin_audit (action, user_id, note) values ($1, $2, $3)'
      using case when p_add then 'champ_seat_add' else 'champ_seat_remove' end, p_user,
            (select league from public.seasons where id = p_season) || ' championship: ' || case when p_add then 'seat given' else 'seat taken away' end;
  end if;
end $$;

-- ── more hiscores ──
create or replace function public.hiscore_extras()
returns table (user_id uuid, steals bigint, clog bigint) language sql stable security definer set search_path = public as $$
  with st as (
    select e.user_id, count(*) as n
      from public.game_events e join public.games g on g.id = e.game_id and g.status = 'done' and not g.is_test
     where e.kind = 'judge' and coalesce((e.data->>'right')::boolean, false)
       and exists (select 1 from public.game_events w where w.game_id = e.game_id and w.clue_id = e.clue_id and w.kind = 'judge'
                     and w.id < e.id and w.user_id <> e.user_id and not coalesce((w.data->>'right')::boolean, false))
     group by e.user_id),
  cl as (select c.user_id, count(*) as n from public.collection_log c group by c.user_id)
  select coalesce(st.user_id, cl.user_id), coalesce(st.n, 0), coalesce(cl.n, 0) from st full join cl on cl.user_id = st.user_id
$$;

-- ── the admin economy page ──
create or replace function public.admin_economy() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  select jsonb_build_object(
    'circulation', (select coalesce(sum(amount), 0) from public.bank_ledger),
    'players', (select count(distinct user_id) from public.bank_ledger),
    -- the last 8 weeks (Pacific, starting Monday): money made and money spent, and by kind
    'weeks', (select coalesce(jsonb_agg(jsonb_build_object('week', to_char(wk, 'YYYY-MM-DD'), 'in', inn, 'out', outt, 'kinds', kinds) order by wk desc), '[]'::jsonb)
      from (select wk, sum(s) filter (where s > 0) as inn, -sum(s) filter (where s < 0) as outt, jsonb_object_agg(kind, s) as kinds
              from (select date_trunc('week', created_at at time zone 'America/Los_Angeles')::date as wk, kind, sum(amount) as s
                      from public.bank_ledger where created_at > now() - interval '8 weeks' group by 1, 2) k
             group by wk) w),
    'top_items', (select coalesce(jsonb_agg(t), '[]'::jsonb) from (
       select o.item_id as id, i.name, count(*) as n, sum(o.paid) as gp
         from public.owned_items o join public.store_items i on i.id = o.item_id
        where o.how = 'bought' group by o.item_id, i.name order by 3 desc, 4 desc limit 15) t),
    'top_kits', (select coalesce(jsonb_agg(t), '[]'::jsonb) from (
       select o.kit_id as id, k.name, count(*) as n from public.owned_kits o join public.store_kits k on k.id = o.kit_id
        group by o.kit_id, k.name order by 3 desc limit 10) t)
  ) into v;
  return v;
end $$;

grant execute on function public.season_standings(smallint), public.hiscore_extras() to anon, authenticated;
grant execute on function public.admin_seasons_switch(boolean), public.admin_season_start(smallint, int), public.admin_season_end(smallint),
  public.admin_season_set(smallint, int, int, bigint[], int), public.admin_champ_seat(smallint, uuid, boolean), public.admin_economy() to authenticated;
revoke execute on function public.event_finish(), public.event_seat_rules(), public.event_games_rules() from anon, authenticated;
grant select (season_id) on public.games to anon, authenticated;
grant select on public.seasons, public.championship_seats, public.site_settings to anon, authenticated;

-- Patch 022: one player per seat.
-- Two quick ticks in the lobby could give two players the same seat; the stream then drew one podium for both
-- and both showed "control". This refuses a seat someone else in that game already has. (Existing finished games
-- are left alone: a trigger checks new changes only.) Safe to run more than once.
create or replace function public.seat_taken_check() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.seat is null then return new; end if;
  perform pg_advisory_xact_lock(hashtext('seat:' || new.game_id::text));   -- two seatings at once wait their turn
  if exists (select 1 from public.game_players gp
              where gp.game_id = new.game_id and gp.seat = new.seat and gp.user_id <> new.user_id) then
    raise exception 'Seat % is already taken in this game', new.seat;
  end if;
  return new;
end $$;
drop trigger if exists game_players_seat_taken on public.game_players;
create trigger game_players_seat_taken before insert or update of seat on public.game_players
  for each row execute function public.seat_taken_check();
revoke execute on function public.seat_taken_check() from anon, authenticated;

-- Patch 024: viewer skilling (Jeff, Dec 5 idea; built Dec 6).
-- Someone signed in who is watching a live game (not seated, not the host, not a test game) sometimes gets a tree or
-- rock on their screen. Clicking it chops or mines it and the GP goes straight to their bank. Everything is decided
-- here, never on the page: whether something spawns and what, a gap of 45 s between tries, one node at a time,
-- 20 s to click it, no instant (bot) clicks, and at most 25k a day (Pacific). Safe to run more than once.

alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction', 'prize', 'skilling'));

create table if not exists public.skill_spawns (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  game_id     uuid not null references public.games(id) on delete cascade,
  node        text not null,                 -- 'none' records a try that found nothing (it still counts for the gap)
  gp          int not null default 0,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null,
  claimed_at  timestamptz
);
create index if not exists skill_spawns_user_time on public.skill_spawns (user_id, created_at desc);
alter table public.skill_spawns enable row level security;   -- no policies: only the two functions below touch it
revoke all on public.skill_spawns from anon, authenticated;

-- what can appear, how often (weights add up to 100) and what it pays
create or replace function public.skill_nodes() returns table (node text, weight numeric, gp int) language sql immutable as $$
  values ('tree', 18, 500), ('oak', 14, 800), ('willow', 10, 1200), ('maple', 6, 2000), ('yew', 3, 4000), ('magic', 1, 8000),
         ('copper', 14, 500), ('tin', 14, 500), ('iron', 10, 900), ('coal', 6, 1200), ('mithril', 3, 2500),
         ('adamantite', 0.8, 4000), ('runite', 0.2, 10000)
$$;

create or replace function public.skill_today(p_user uuid) returns bigint language sql stable security definer set search_path = public as $$
  select coalesce(sum(amount), 0) from public.bank_ledger
   where user_id = p_user and kind = 'skilling'
     and (created_at at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date
$$;

-- The page asks now and then; returns {id, node, gp, ms} when something spawned, else null.
create or replace function public.skill_spawn(p_game uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); g public.games; s public.skill_spawns; v_roll numeric; v_acc numeric := 0; n record;
begin
  if v_uid is null then return null; end if;
  select * into g from public.games where id = p_game;
  if g.id is null or g.is_test or g.status not in ('round1', 'round2', 'final') or g.host_id = v_uid then return null; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = v_uid and seat is not null and resigned_at is null) then return null; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  -- one at a time: an unclaimed node that's still up comes back as it is (a refresh doesn't make a new one)
  select * into s from public.skill_spawns where user_id = v_uid and node <> 'none' and claimed_at is null and expires_at > now()
   order by created_at desc limit 1;
  if s.id is not null then
    return jsonb_build_object('id', s.id, 'node', s.node, 'gp', s.gp, 'ms', (extract(epoch from s.expires_at - now()) * 1000)::int);
  end if;
  if exists (select 1 from public.skill_spawns where user_id = v_uid and created_at > now() - interval '45 seconds') then return null; end if;
  if public.skill_today(v_uid) >= 25000 then return null; end if;
  -- half the tries find nothing
  if random() < 0.5 then
    insert into public.skill_spawns (user_id, game_id, node, expires_at) values (v_uid, p_game, 'none', now());
    return null;
  end if;
  v_roll := random() * 100;
  for n in select * from public.skill_nodes() loop
    v_acc := v_acc + n.weight;
    if v_roll < v_acc then
      insert into public.skill_spawns (user_id, game_id, node, gp, expires_at) values (v_uid, p_game, n.node, n.gp, now() + interval '20 seconds')
        returning * into s;
      return jsonb_build_object('id', s.id, 'node', s.node, 'gp', s.gp, 'ms', 20000);
    end if;
  end loop;
  return null;
end $$;

-- Clicking it: returns the GP banked (0 if it had gone, was clicked too fast, or the day's cap is reached).
create or replace function public.skill_claim(p_id bigint) returns int
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); s public.skill_spawns; v_gp int;
begin
  if v_uid is null then return 0; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where id = p_id and user_id = v_uid for update;
  if s.id is null or s.node = 'none' or s.claimed_at is not null or now() > s.expires_at + interval '2 seconds'
     or now() < s.created_at + interval '800 milliseconds' then return 0; end if;
  v_gp := least(s.gp, greatest(0, 25000 - public.skill_today(v_uid)))::int;
  update public.skill_spawns set claimed_at = now() where id = s.id;
  if v_gp > 0 then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note) values (v_uid, v_gp, 'skilling', s.game_id, initcap(s.node));
  end if;
  return v_gp;
end $$;

revoke execute on function public.skill_today(uuid), public.skill_nodes() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;

-- Patch 025: skills, fishing spots, shooting stars and skilling pets for viewer skilling (Jeff, Dec 6). Run after 024.
-- Every claimed node gives XP in its skill (the game's XP per action x 50, so levels move at a watching pace), counted
-- for life: Woodcutting (trees), Mining (rocks, stars), Fishing (spots). Fishing spots don't say what you'll catch.
-- A shooting star is rare and AFK: one click mines it all, layer by layer (it crashes at size 6-9 with the game's
-- odds, 3 stardust a layer, 32 XP per stardust as in the game). Very rare pets: Beaver, Rock golem, Heron.
-- skill_claim now returns jsonb. Safe to run more than once.

alter table public.skill_spawns add column if not exists skill text;
alter table public.skill_spawns add column if not exists xp int not null default 0;
alter table public.skill_spawns add column if not exists extra jsonb;

create table if not exists public.skill_pets (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  pet        text not null check (pet in ('beaver', 'rock_golem', 'heron')),
  game_id    uuid references public.games(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (user_id, pet)
);
alter table public.skill_pets enable row level security;
drop policy if exists skill_pets_read on public.skill_pets;
create policy skill_pets_read on public.skill_pets for select using (true);   -- pets are public, like the collection log
revoke all on public.skill_pets from anon, authenticated;
grant select on public.skill_pets to anon, authenticated;

-- what can appear (weights add up to 100), what it pays, its skill and the game's XP for one action
drop function if exists public.skill_nodes();
create function public.skill_nodes() returns table (node text, skill text, weight numeric, gp int, xp numeric) language sql immutable as $$
  values ('tree', 'woodcutting', 13, 500, 25), ('oak', 'woodcutting', 10, 800, 37.5), ('willow', 'woodcutting', 7, 1200, 67.5),
         ('maple', 'woodcutting', 4, 2000, 100), ('yew', 'woodcutting', 2, 4000, 175), ('magic', 'woodcutting', 0.7, 8000, 250),
         ('copper', 'mining', 9, 500, 17.5), ('tin', 'mining', 9, 500, 17.5), ('iron', 'mining', 7, 900, 35), ('coal', 'mining', 4, 1200, 50),
         ('mithril', 'mining', 2, 2500, 80), ('adamantite', 'mining', 0.6, 4000, 95), ('runite', 'mining', 0.15, 10000, 125),
         ('fishing', 'fishing', 30, 0, 0),          -- the catch is rolled from skill_fish()
         ('star', 'mining', 1.55, 0, 0)             -- size and stardust rolled below
$$;
create or replace function public.skill_fish() returns table (fish text, weight numeric, gp int, xp numeric) language sql immutable as $$
  values ('shrimps', 30, 400, 10), ('sardine', 20, 500, 20), ('trout', 18, 800, 50), ('salmon', 12, 1000, 70), ('lobster', 10, 1500, 90),
         ('swordfish', 6, 2500, 100), ('shark', 3.5, 4000, 110), ('anglerfish', 0.5, 8000, 120)
$$;

-- claims made under patch 024 get their skill and XP
update public.skill_spawns s set skill = n.skill, xp = round(n.xp * 50)
  from public.skill_nodes() n where s.node = n.node and s.skill is null and s.node not in ('none', 'fishing', 'star');

create or replace function public.skill_spawn(p_game uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); g public.games; s public.skill_spawns; v_roll numeric; v_acc numeric := 0; n record; f record;
  v_gp int; v_xp int; v_extra jsonb; v_size int; v_ms int := 20000;
begin
  if v_uid is null then return null; end if;
  select * into g from public.games where id = p_game;
  if g.id is null or g.is_test or g.status not in ('round1', 'round2', 'final') or g.host_id = v_uid then return null; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = v_uid and seat is not null and resigned_at is null) then return null; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where user_id = v_uid and node <> 'none' and claimed_at is null and expires_at > now()
   order by created_at desc limit 1;
  if s.id is not null then
    return jsonb_build_object('id', s.id, 'node', s.node, 'size', s.extra->'size', 'ms', (extract(epoch from s.expires_at - now()) * 1000)::int);
  end if;
  if exists (select 1 from public.skill_spawns where user_id = v_uid and created_at > now() - interval '45 seconds') then return null; end if;
  if public.skill_today(v_uid) >= 25000 then return null; end if;
  if random() < 0.5 then
    insert into public.skill_spawns (user_id, game_id, node, expires_at) values (v_uid, p_game, 'none', now());
    return null;
  end if;
  v_roll := random() * 100;
  for n in select * from public.skill_nodes() loop
    v_acc := v_acc + n.weight;
    exit when v_roll < v_acc;
  end loop;
  if n.node = 'fishing' then
    v_roll := random() * 100; v_acc := 0;
    for f in select * from public.skill_fish() loop v_acc := v_acc + f.weight; exit when v_roll < v_acc; end loop;
    v_gp := f.gp; v_xp := round(f.xp * 50); v_extra := jsonb_build_object('item', f.fish);
  elsif n.node = 'star' then
    v_roll := random();   -- the game's crash odds: size 6 25%, 7 30%, 8 25%, 9 20%
    v_size := case when v_roll < .25 then 6 when v_roll < .55 then 7 when v_roll < .80 then 8 else 9 end;
    v_gp := v_size * 3 * 250; v_xp := v_size * 3 * 32 * 50; v_extra := jsonb_build_object('size', v_size, 'dust', v_size * 3);
    v_ms := 60000;   -- stars stay up a minute (it's the AFK one)
  else
    v_gp := n.gp; v_xp := round(n.xp * 50);
  end if;
  insert into public.skill_spawns (user_id, game_id, node, skill, gp, xp, extra, expires_at)
    values (v_uid, p_game, n.node, n.skill, v_gp, v_xp, v_extra, now() + make_interval(secs => v_ms / 1000)) returning * into s;
  return jsonb_build_object('id', s.id, 'node', s.node, 'size', v_extra->'size', 'ms', v_ms);
end $$;

drop function if exists public.skill_claim(bigint);
create function public.skill_claim(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); s public.skill_spawns; v_gp int; v_before bigint; v_pet text; v_odds numeric;
begin
  if v_uid is null then return jsonb_build_object('gp', 0); end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where id = p_id and user_id = v_uid for update;
  if s.id is null or s.node = 'none' or s.claimed_at is not null or now() > s.expires_at + interval '2 seconds'
     or now() < s.created_at + interval '800 milliseconds' then return jsonb_build_object('gp', 0); end if;
  v_gp := least(s.gp, greatest(0, 25000 - public.skill_today(v_uid)))::int;
  select coalesce(sum(xp), 0) into v_before from public.skill_spawns where user_id = v_uid and skill = s.skill and claimed_at is not null;
  update public.skill_spawns set claimed_at = now() where id = s.id;
  if v_gp > 0 then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      values (v_uid, v_gp, 'skilling', s.game_id, initcap(coalesce(s.extra->>'item', case s.node when 'star' then 'Stardust' else s.node end)));
  end if;
  -- the skill's pet, very rarely (a star's more likely: it's a lot of mining)
  v_pet := case s.skill when 'woodcutting' then 'beaver' when 'mining' then 'rock_golem' when 'fishing' then 'heron' end;
  v_odds := case when s.node = 'star' then 1.0 / 500 else 1.0 / 2500 end;
  if v_pet is not null and random() < v_odds and not exists (select 1 from public.skill_pets where user_id = v_uid and pet = v_pet) then
    insert into public.skill_pets (user_id, pet, game_id) values (v_uid, v_pet, s.game_id);
  else v_pet := null; end if;
  return jsonb_build_object('gp', v_gp, 'xp', s.xp, 'skill', s.skill, 'node', s.node, 'item', s.extra->'item', 'size', s.extra->'size',
                            'dust', s.extra->'dust', 'xp_before', v_before, 'xp_after', v_before + s.xp, 'pet', v_pet);
end $$;

-- anyone's skills, for profiles: XP per skill, what they've gathered, GP made, pets
create or replace function public.skill_stats(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'xp', (select jsonb_build_object('woodcutting', coalesce(sum(xp) filter (where skill = 'woodcutting'), 0),
                                     'mining', coalesce(sum(xp) filter (where skill = 'mining'), 0),
                                     'fishing', coalesce(sum(xp) filter (where skill = 'fishing'), 0))
             from public.skill_spawns where user_id = p_user and claimed_at is not null),
    'counts', (select coalesce(jsonb_object_agg(k, c), '{}'::jsonb) from (
                 select coalesce(extra->>'item', node) as k, count(*) as c from public.skill_spawns
                  where user_id = p_user and claimed_at is not null group by 1) x),
    'gp', (select coalesce(sum(amount), 0) from public.bank_ledger where user_id = p_user and kind = 'skilling'),
    'pets', (select coalesce(jsonb_agg(pet order by created_at), '[]'::jsonb) from public.skill_pets where user_id = p_user))
$$;

-- the skills hiscores: total XP across the three skills
create or replace function public.skill_hiscores() returns table (user_id uuid, username text, avatar_url text,
  woodcutting bigint, mining bigint, fishing bigint, total bigint, nodes bigint)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.avatar_url,
         coalesce(sum(s.xp) filter (where s.skill = 'woodcutting'), 0), coalesce(sum(s.xp) filter (where s.skill = 'mining'), 0),
         coalesce(sum(s.xp) filter (where s.skill = 'fishing'), 0), coalesce(sum(s.xp), 0), count(*)
    from public.skill_spawns s join public.profiles p on p.id = s.user_id
   where s.claimed_at is not null
   group by p.id, p.username, p.avatar_url
   order by 7 desc limit 100
$$;

revoke execute on function public.skill_today(uuid), public.skill_nodes(), public.skill_fish() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;
grant execute on function public.skill_stats(uuid), public.skill_hiscores() to anon, authenticated;


-- ───────────────────────────── automatic answer judging (patch 026) ─────────────────────────────
alter table public.clues add column if not exists accept text[] not null default '{}';

create or replace function public.judge_norm(p text, keep_article boolean default false) returns text
language plpgsql immutable as $$
declare s text := lower(coalesce(p, '')); m text[]; toks text[]; i int;
  numw text[] := array['zero','one','two','three','four','five','six','seven','eight','nine','ten','eleven','twelve','thirteen',
                       'fourteen','fifteen','sixteen','seventeen','eighteen','nineteen','twenty'];
begin
  s := replace(replace(s, 'æ', 'ae'), 'œ', 'oe');
  s := translate(s, 'áàâäãåāéèêëēíìîïīóòôöõøōúùûüūýÿñç', 'aaaaaaaeeeeeiiiiioooooooouuuuuyync');
  s := regexp_replace(s, '[’''`´]', '', 'g');
  s := regexp_replace(s, '^\s*(what|who|where|which)\s*(is|are|was|were|s)\y\s*', '');
  s := replace(replace(s, '&', ' and '), '+', ' and ');
  for i in 1..3 loop s := regexp_replace(s, '(\d),(\d{3})', '\1\2', 'g'); end loop;
  loop
    m := regexp_match(s, '(\d+(?:\.\d+)?)\s*([km])\y');
    exit when m is null;
    s := regexp_replace(s, '(\d+(?:\.\d+)?)\s*([km])\y', round(m[1]::numeric * case when m[2] = 'k' then 1000 else 1000000 end)::text);
  end loop;
  s := regexp_replace(s, '\y(\d+)\s+(?:in|out of)\s+(\d+)\y', '\1/\2', 'g');
  s := regexp_replace(s, '\y(about|around|approximately|approx|roughly|circa)\y|~', ' ', 'g');
  s := regexp_replace(s, '(?<=\d)\s*/\s*(?=\d)', '/', 'g');
  s := regexp_replace(s, '[^a-z0-9/ ]+', ' ', 'g');
  s := regexp_replace(s, '(?<!\d)/|/(?!\d)', ' ', 'g');
  s := btrim(regexp_replace(s, '\s+', ' ', 'g'));
  if s = '' then return ''; end if;
  toks := string_to_array(s, ' ');
  if not keep_article then
    while array_length(toks, 1) > 0 and toks[1] in ('the', 'a', 'an') loop toks := toks[2:]; end loop;
    if coalesce(array_length(toks, 1), 0) > 1 and exists (select 1 from unnest(toks) t where t <> 'and') then
      toks := array(select t from unnest(toks) with ordinality u(t, o) where t <> 'and' order by o);
    end if;
  end if;
  if coalesce(array_length(toks, 1), 0) = 0 then return ''; end if;
  if not exists (select 1 from unnest(toks) t where t <> all(numw)) then
    toks := array(select (array_position(numw, t) - 1)::text from unnest(toks) with ordinality u(t, o) order by o);
  end if;
  toks := array(select case t when 'ii' then '2' when 'iii' then '3' when 'iv' then '4' when 'v' then '5' when 'vi' then '6'
                 when 'vii' then '7' when 'viii' then '8' when 'ix' then '9' when 'x' then '10' else t end
                from unnest(toks) with ordinality u(t, o) order by o);
  if array_length(toks, 1) > 1 and toks[array_length(toks, 1)] = 'i' then toks[array_length(toks, 1)] := '1'; end if;
  return array_to_string(toks, ' ');
end $$;

-- Damerau distance (optimal string alignment): insert, delete, substitute, or swap neighbouring letters
create or replace function public.judge_osa(a text, b text) returns int language plpgsql immutable as $$
declare la int := length(a); lb int := length(b); d int[]; i int; j int; c int; w int := lb + 1; v int;
begin
  if la = 0 then return lb; end if;
  if lb = 0 then return la; end if;
  d := array_fill(0, array[(la + 1) * (lb + 1)]);
  for i in 0..la loop d[i * w + 1] := i; end loop;
  for j in 0..lb loop d[j + 1] := j; end loop;
  for i in 1..la loop
    for j in 1..lb loop
      c := case when substr(a, i, 1) = substr(b, j, 1) then 0 else 1 end;
      v := least(d[(i - 1) * w + j + 1] + 1, d[i * w + j] + 1, d[(i - 1) * w + j] + c);
      if i > 1 and j > 1 and substr(a, i, 1) = substr(b, j - 1, 1) and substr(a, i - 1, 1) = substr(b, j, 1) then
        v := least(v, d[(i - 2) * w + j - 1] + 1);
      end if;
      d[i * w + j + 1] := v;
    end loop;
  end loop;
  return d[la * w + lb + 1];
end $$;

create or replace function public.judge_allowed(n int) returns int language sql immutable as $$
  select case when n <= 4 then 0 when n <= 6 then 1 when n <= 12 then 2 else 3 end $$;
create or replace function public.judge_allowed_whole(n int) returns int language sql immutable as $$
  select case when n <= 4 then 0 when n <= 8 then 1 when n <= 16 then 2 else 3 end $$;
create or replace function public.judge_nums(s text) returns text[] language sql immutable as $$
  select coalesce(array(select (regexp_matches(s, '\d+', 'g'))[1]), '{}') $$;

-- same number of words, each within its own allowance (in a longer answer any word may have 1)
create or replace function public.judge_words_close(g text, t text) returns boolean language plpgsql immutable as $$
declare gt text[] := string_to_array(g, ' '); tt text[] := string_to_array(t, ' '); n int; i int; d int; cap int; total int := 0;
begin
  n := coalesce(array_length(tt, 1), 0);
  if coalesce(array_length(gt, 1), 0) <> n or n = 0 then return false; end if;
  for i in 1..n loop
    continue when gt[i] = tt[i];
    if gt[i] ~ '^\d+$' or tt[i] ~ '^\d+$' then return false; end if;
    d := public.judge_osa(gt[i], tt[i]);
    cap := case when n = 1 then public.judge_allowed(length(tt[i])) else greatest(1, public.judge_allowed(length(tt[i]))) end;
    if d > cap then return false; end if;
    total := total + d;
  end loop;
  return total <= greatest(1, public.judge_allowed_whole(length(replace(t, ' ', ''))));
end $$;

create or replace function public.judge_match_one(g text, g_art text, raw text) returns boolean language plpgsql immutable as $$
declare t text := public.judge_norm(raw); ta text; gc text; tc text; tn text[]; gn text[]; m text[]; k int; gw text[];
begin
  if g = '' or t = '' then return false; end if;
  if g = t then return true; end if;
  gc := replace(g, ' ', ''); tc := replace(t, ' ', '');
  if gc = tc then return true; end if;
  tn := public.judge_nums(t); gn := public.judge_nums(g);
  m := regexp_match(t, '^1/(\d+)$');
  if m is not null and g = m[1] then return true; end if;               -- "512" for "1/512"
  if tn is distinct from gn then
    k := coalesce(array_length(tn, 1), 0);
    if not (lower(raw) ~ '\y(about|around|approximately|roughly)\y|~' and coalesce(array_length(gn, 1), 0) > 0
            and coalesce(array_length(gn, 1), 0) = k and tn[1:k - 1] is not distinct from gn[1:k - 1]
            and abs(gn[k]::numeric - tn[k]::numeric) <= 0.1 * tn[k]::numeric) then return false; end if;
    if regexp_replace(g, '[\d/ ]', '', 'g') = regexp_replace(t, '[\d/ ]', '', 'g') then return true; end if;
  end if;
  if public.judge_words_close(g, t) then return true; end if;
  ta := public.judge_norm(raw, true);                                    -- a mistyped "the" in front of "The ..."
  if ta <> t and public.judge_words_close(g_art, ta) then return true; end if;
  gw := string_to_array(g, ' ');
  if ta <> t and array_length(gw, 1) > 1 and public.judge_osa(gw[1], 'the') <= 1
     and public.judge_words_close(array_to_string(gw[2:], ' '), t) then return true; end if;
  if array_length(tn, 1) > 0 or array_length(gw, 1) = array_length(string_to_array(t, ' '), 1) then return false; end if;
  -- words split or joined differently ("Rock golm" / "Rockgolem"): at most one typo, similar length, no one-letter words
  return public.judge_osa(gc, tc) <= 1
     and abs(array_length(gw, 1) - array_length(string_to_array(t, ' '), 1)) <= 1 and length(tc) >= 6
     and abs(length(gc) - length(tc)) <= 1 and not exists (select 1 from unnest(string_to_array(t, ' ')) w where length(w) <= 1);
end $$;

create or replace function public.judge_targets(answer text, accept text[]) returns text[] language sql immutable as $$
  select coalesce(array_agg(x order by o), '{}') from (
    select btrim(x) as x, min(o) as o from unnest(
      array[answer] || coalesce(accept, '{}')
      || case when btrim(answer) ~* '\yi$' and array_length(regexp_split_to_array(btrim(answer), '\s+'), 1) > 1
              then array[regexp_replace(btrim(answer), '\s+i$', '', 'i')] else '{}'::text[] end
      || array[regexp_replace(answer, '\s*\([^)]*\)', '', 'g')]) with ordinality u(x, o)
    where btrim(x) <> '' group by btrim(x)) q
$$;

-- given: what they typed; answer and accept: the clue's; others: the category's answers, normalised (judge_norm)
create or replace function public.judge_answer(given text, answer text, accept text[] default '{}', others text[] default '{}')
returns boolean language plpgsql immutable as $$
declare g text := public.judge_norm(given); g_art text := public.judge_norm(given, true); ts text[] := public.judge_targets(answer, accept);
begin
  if length(replace(g, ' ', '')) < 1 then return false; end if;
  if g = any(coalesce(others, '{}')) and not exists (select 1 from unnest(ts) t where public.judge_norm(t) = g) then return false; end if;
  return exists (select 1 from unnest(ts) t where public.judge_match_one(g, g_art, t));
end $$;

-- the helpers stay internal; the daily board's own functions call judge_answer (it never returns an answer)
revoke execute on function public.judge_norm(text, boolean), public.judge_osa(text, text), public.judge_allowed(int),
  public.judge_allowed_whole(int), public.judge_nums(text), public.judge_words_close(text, text), public.judge_match_one(text, text, text),
  public.judge_targets(text, text[]), public.judge_answer(text, text, text[], text[]) from public, anon, authenticated;


-- ───────────────────────────── the daily board (patch 027) ─────────────────────────────
create table if not exists public.daily_boards (
  day        date primary key,
  board      jsonb not null,          -- {cats[6], values[5], tiles[6][5]{id, near[]}, dd[col,row], final{id, cat, near[]}, ids[]}
  created_at timestamptz not null default now()
);
create table if not exists public.daily_runs (
  user_id     uuid not null references public.profiles(id) on delete cascade,
  day         date not null,
  score       bigint not null default 0,
  n_right     int not null default 0,
  n_wrong     int not null default 0,
  n_pass      int not null default 0,
  react_ms    bigint not null default 0,   -- total reaction time over buzzed clues (ties: faster wins)
  n_buzz      int not null default 0,
  started_at  timestamptz not null default now(),
  finished_at timestamptz,
  primary key (user_id, day)
);
create index if not exists daily_runs_day_idx on public.daily_runs (day, score desc) where finished_at is not null;
create table if not exists public.daily_plays (
  user_id     uuid not null,
  day         date not null,
  col         smallint not null check (col between 0 and 6),   -- 6 = the Final
  row         smallint not null check (row between 0 and 4),
  clue_id     text not null,
  value       bigint not null,
  dd          boolean not null default false,
  read_ms     int not null,
  served_at   timestamptz,                -- when the clue text was sent (Daily Double / Final: after the wager)
  wager       bigint,
  buzzed_at   timestamptz,
  react_ms    int,
  given       text,
  result      text check (result in ('right', 'wrong', 'pass')),
  delta       bigint not null default 0,
  resolved_at timestamptz,
  disputed    text check (disputed in ('open', 'accepted', 'rejected')),
  primary key (user_id, day, col, row),
  foreign key (user_id, day) references public.daily_runs (user_id, day) on delete cascade
);
create unique index if not exists daily_one_open on public.daily_plays (user_id) where resolved_at is null;
create index if not exists daily_disputes_idx on public.daily_plays (disputed) where disputed = 'open';

alter table public.daily_boards enable row level security;   -- no policies: only the functions below touch these
alter table public.daily_runs enable row level security;
alter table public.daily_plays enable row level security;
revoke all on public.daily_boards, public.daily_runs, public.daily_plays from anon, authenticated;

-- ── helpers (internal) ──
create or replace function public.daily_day() returns date language sql stable as
  $$ select (now() at time zone 'America/Los_Angeles')::date $$;

-- the category's other answers that a typo of this answer could land on (judge_answer's "others")
create or replace function public.daily_near(p_id text) returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(distinct public.judge_norm(o.answer)), '[]'::jsonb)
    from public.clues x join public.clues o on o.category = x.category and o.id <> x.id and o.active
     and abs(length(o.answer) - length(x.answer)) <= 4
   where x.id = p_id $$;

create or replace function public.daily_read_ms(p_text text) returns int language sql immutable as
  $$ select least(7000, 1000 + 250 * coalesce(array_length(regexp_split_to_array(btrim(p_text), '\s+'), 1), 0)) $$;

create or replace function public.daily_also(p_notes text) returns text language sql immutable as
  $$ select btrim((regexp_match(coalesce(p_notes, ''), '\mAccept(?:s|ed)?\s+([^.]+)', 'i'))[1]) $$;

create or replace function public.daily_build(d date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  b jsonb; vals bigint[] := array[200000, 400000, 600000, 800000, 1000000];
  recent text[]; used text[] := '{}'; ans text[] := '{}'; cats text[] := '{}'; tiles jsonb := '[]';
  c_ids text[]; c_ans text[]; col jsonb; cat text; v bigint; pick record; ok boolean; fin record;
  no_final text[] := array['Name That Track', 'Anagrams', 'Abbreviations', 'Abbrev. & Slang', 'Fairy Rings', 'Rhyme Time', 'Before & After'];
begin
  select board into b from daily_boards where day = d;
  if found then return b; end if;
  perform pg_advisory_xact_lock(hashtext('daily-board'), d - date '2000-01-01');
  select board into b from daily_boards where day = d;                    -- someone else built it while we waited
  if found then return b; end if;
  select coalesce(array_agg(x), '{}') into recent
    from daily_boards db, jsonb_array_elements_text(db.board -> 'ids') x where db.day between d - 180 and d - 1;

  for cat in select category from clues where active and media is null and category not in ('Name That Track', 'Fairy Rings')
             group by category order by random() loop
    exit when coalesce(array_length(cats, 1), 0) = 6;
    c_ids := '{}'; c_ans := '{}'; ok := true;
    foreach v in array vals loop
      select id, answer into pick from clues c
       where c.category = cat and c.active and c.media is null and c.slots -> 'r1' @> to_jsonb(v)
         and not (c.id = any(used || c_ids)) and not (lower(c.answer) = any(ans || c_ans))
       order by (c.id = any(recent)), random() limit 1;                    -- a recent clue only if nothing else fits
      if not found then ok := false; exit; end if;
      c_ids := c_ids || pick.id; c_ans := c_ans || lower(pick.answer);
    end loop;
    continue when not ok;
    col := '[]';
    foreach cat in array c_ids loop col := col || jsonb_build_object('id', cat, 'near', public.daily_near(cat)); end loop;
    select category into cat from clues where id = c_ids[1];
    cats := cats || cat; tiles := tiles || jsonb_build_array(col); used := used || c_ids; ans := ans || c_ans;
  end loop;
  if coalesce(array_length(cats, 1), 0) < 6 then raise exception 'Not enough clues to build a daily board'; end if;

  select id, category into fin from clues c
   where c.active and c.media is null and not (c.category = any(no_final || cats)) and jsonb_array_length(coalesce(c.slots -> 'r2', '[]')) > 0
     and c.pct between 0.5 and 0.95 and not (lower(c.answer) = any(ans)) and not (c.id = any(used))
   order by (c.id = any(recent)), random() limit 1;
  if not found then raise exception 'No Final clue for the daily board'; end if;

  b := jsonb_build_object('cats', to_jsonb(cats), 'values', to_jsonb(vals), 'tiles', tiles,
         'dd', jsonb_build_array(floor(random() * 6)::int, 2 + floor(random() * 3)::int),
         'final', jsonb_build_object('id', fin.id, 'cat', fin.category, 'near', public.daily_near(fin.id)),
         'ids', to_jsonb(used || fin.id));
  insert into daily_boards (day, board) values (d, b);
  return b;
end $$;

-- settle one play and count it on the run
create or replace function public.daily_apply(p daily_plays, p_result text, p_delta bigint, p_given text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update daily_plays set result = p_result, delta = p_delta, given = p_given, resolved_at = now()
   where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  update daily_runs set score = score + p_delta,
         n_right = n_right + (p_result = 'right')::int, n_wrong = n_wrong + (p_result = 'wrong')::int, n_pass = n_pass + (p_result = 'pass')::int,
         react_ms = react_ms + coalesce(p.react_ms, 0), n_buzz = n_buzz + (p.react_ms is not null)::int,
         finished_at = case when p.col = 6 then now() else finished_at end
   where user_id = p.user_id and day = p.day;
end $$;

-- a play whose time ran out (the player left, or never answered) is settled: no buzz = pass, buzzed or wagered = wrong
create or replace function public.daily_settle(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays; lim int; start timestamptz;
begin
  select * into p from daily_plays where user_id = p_user and resolved_at is null for update;
  if not found then return; end if;
  if p.served_at is null then                                           -- Daily Double / Final waiting for a wager
    if p.day < public.daily_day() then perform public.daily_apply(p, 'pass', 0, null); end if;
    return;
  end if;
  if p.dd or p.col = 6 then start := p.served_at; lim := case when p.col = 6 then 30000 else 20000 end;
  elsif p.buzzed_at is not null then start := p.buzzed_at; lim := 15000;
  else start := p.served_at; lim := p.read_ms + 8000; end if;
  if now() <= start + make_interval(secs => (lim + 2000) / 1000.0) then return; end if;
  if p.dd or p.col = 6 or p.buzzed_at is not null then
    perform public.daily_apply(p, 'wrong', -coalesce(p.wager, p.value), null);
  else
    perform public.daily_apply(p, 'pass', 0, null);
  end if;
end $$;

-- what the player sees once a play is settled
create or replace function public.daily_reveal(p daily_plays) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('col', p.col, 'row', p.row, 'result', p.result, 'delta', p.delta, 'given', p.given, 'dd', p.dd,
           'wager', p.wager, 'answer', c.answer, 'also', public.daily_also(c.host_notes), 'clue', c.clue, 'disputed', p.disputed)
    from clues c where c.id = p.clue_id $$;

-- ── what players call ──
create or replace function public.daily_state() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid(); d date := public.daily_day(); b jsonb; r daily_runs; p daily_plays; c clues;
  tiles jsonb := '[]'; fin jsonb := null; open jsonb := null; streak int := 0; sd date; n_done int := 0;
begin
  b := public.daily_build(d);
  if uid is not null then
    perform public.daily_settle(uid);
    select * into r from daily_runs where user_id = uid and day = d;
    for p in select * from daily_plays where user_id = uid and day = d and resolved_at is not null loop
      if p.col = 6 then fin := public.daily_reveal(p); else tiles := tiles || public.daily_reveal(p); n_done := n_done + 1; end if;
    end loop;
    select * into p from daily_plays where user_id = uid and resolved_at is null;
    if found then
      select * into c from clues where id = p.clue_id;
      open := jsonb_build_object('col', p.col, 'row', p.row, 'dd', p.dd, 'value', p.value, 'wager', p.wager,
        'category', case when p.col = 6 then b -> 'final' ->> 'cat' else b -> 'cats' ->> p.col end,
        'max_wager', case when p.col = 6 then greatest(coalesce(r.score, 0), 0) else greatest(coalesce(r.score, 0), 1000000) end,
        'clue', case when p.served_at is not null then c.clue end, 'read_ms', p.read_ms,
        'served_ago', case when p.served_at is not null then (extract(epoch from now() - p.served_at) * 1000)::int end,
        'buzzed_ago', case when p.buzzed_at is not null then (extract(epoch from now() - p.buzzed_at) * 1000)::int end);
    end if;
    sd := case when r.finished_at is not null then d else d - 1 end;
    while exists (select 1 from daily_runs where user_id = uid and day = sd and finished_at is not null) loop
      streak := streak + 1; sd := sd - 1;
    end loop;
  end if;
  return jsonb_build_object('day', d, 'cats', b -> 'cats', 'values', b -> 'values', 'final_cat', b -> 'final' ->> 'cat',
    'signed_in', uid is not null, 'started', r.user_id is not null, 'score', coalesce(r.score, 0),
    'n_right', coalesce(r.n_right, 0), 'n_wrong', coalesce(r.n_wrong, 0), 'n_pass', coalesce(r.n_pass, 0),
    'finished', r.finished_at is not null, 'tiles', tiles, 'final', fin, 'open', open, 'final_ready', n_done = 30,
    'streak', streak, 'next_ms', (extract(epoch from ((d + 1)::timestamp at time zone 'America/Los_Angeles') - now()) * 1000)::bigint);
end $$;

-- open a square (col 0-5, row 0-4) or the Final (col 6)
create or replace function public.daily_open(p_col int, p_row int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); d date := public.daily_day(); b jsonb; r daily_runs; c clues; cid text; isdd boolean := false; v bigint := 0; rm int;
begin
  if uid is null then raise exception 'Sign in to play the daily board'; end if;
  perform public.daily_settle(uid);
  if exists (select 1 from daily_plays where user_id = uid and resolved_at is null) then raise exception 'Finish the clue you have open first'; end if;
  b := public.daily_build(d);
  insert into daily_runs (user_id, day) values (uid, d) on conflict do nothing;
  select * into r from daily_runs where user_id = uid and day = d;
  if r.finished_at is not null then raise exception 'You''ve played today''s board. Come back tomorrow!'; end if;
  if p_col = 6 then
    if (select count(*) from daily_plays where user_id = uid and day = d and col < 6 and resolved_at is not null) < 30 then
      raise exception 'Clear the board before the Final'; end if;
    cid := b -> 'final' ->> 'id'; p_row := 0;
  elsif p_col between 0 and 5 and p_row between 0 and 4 then
    cid := b -> 'tiles' -> p_col -> p_row ->> 'id'; v := (b -> 'values' ->> p_row)::bigint;
    isdd := (b -> 'dd' ->> 0)::int = p_col and (b -> 'dd' ->> 1)::int = p_row;
  else raise exception 'No such square'; end if;
  if exists (select 1 from daily_plays where user_id = uid and day = d and col = p_col and row = p_row) then raise exception 'You''ve played that one'; end if;
  select * into c from clues where id = cid;
  rm := public.daily_read_ms(c.clue);
  if isdd or p_col = 6 then
    insert into daily_plays (user_id, day, col, row, clue_id, value, dd, read_ms) values (uid, d, p_col, p_row, cid, v, isdd, rm);
    return jsonb_build_object('col', p_col, 'row', p_row, 'dd', isdd, 'value', v,
      'category', case when p_col = 6 then b -> 'final' ->> 'cat' else b -> 'cats' ->> p_col end,
      'max_wager', case when p_col = 6 then greatest(r.score, 0) else greatest(r.score, 1000000) end);
  end if;
  insert into daily_plays (user_id, day, col, row, clue_id, value, read_ms, served_at) values (uid, d, p_col, p_row, cid, v, rm, now());
  return jsonb_build_object('col', p_col, 'row', p_row, 'dd', false, 'value', v, 'category', b -> 'cats' ->> p_col,
    'clue', c.clue, 'read_ms', rm, 'served_ago', 0);
end $$;

create or replace function public.daily_wager(p_wager bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; sc bigint; mx bigint; c clues;
begin
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found or p.served_at is not null or not (p.dd or p.col = 6) then raise exception 'Nothing to wager on'; end if;
  select score into sc from daily_runs where user_id = uid and day = p.day;
  mx := case when p.col = 6 then greatest(sc, 0) else greatest(sc, 1000000) end;
  if p_wager is null or p_wager < 0 or p_wager > mx then raise exception 'Wager between 0 and %', mx; end if;
  update daily_plays set wager = p_wager, served_at = now() where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  select * into c from clues where id = p.clue_id;
  return jsonb_build_object('clue', c.clue, 'wager', p_wager, 'answer_ms', case when p.col = 6 then 30000 else 20000 end);
end $$;

create or replace function public.daily_buzz(p_react int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; gap int;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then                                                     -- too late: it was settled as a pass
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('late', true, 'reveal', public.daily_reveal(p));
  end if;
  if p.dd or p.col = 6 or p.served_at is null or p.buzzed_at is not null then raise exception 'No buzzer on this clue'; end if;
  gap := (extract(epoch from now() - p.served_at) * 1000)::int - p.read_ms;
  if gap < -300 then raise exception 'Too early'; end if;
  update daily_plays set buzzed_at = now(), react_ms = least(greatest(coalesce(p_react, gap), 100), greatest(gap, 100))
   where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  return jsonb_build_object('late', false, 'answer_ms', 15000);
end $$;

create or replace function public.daily_answer(p_given text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; c clues; b jsonb; near jsonb; start timestamptz; lim int; ok boolean; amt bigint; res jsonb;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then                                                     -- time ran out first
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('late', true) || public.daily_reveal(p);
  end if;
  if p.served_at is null or not (p.dd or p.col = 6 or p.buzzed_at is not null) then raise exception 'Buzz in first'; end if;
  select * into c from clues where id = p.clue_id;
  select board into b from daily_boards where day = p.day;
  near := case when p.col = 6 then b -> 'final' -> 'near' else b -> 'tiles' -> p.col -> p.row -> 'near' end;
  ok := public.judge_answer(left(coalesce(p_given, ''), 200), c.answer, coalesce(c.accept, '{}'),
          array(select jsonb_array_elements_text(coalesce(near, '[]'))));
  amt := coalesce(p.wager, p.value);
  perform public.daily_apply(p, case when ok then 'right' else 'wrong' end, case when ok then amt else -amt end, left(btrim(coalesce(p_given, '')), 200));
  select * into p from daily_plays where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  res := jsonb_build_object('late', false, 'score', (select score from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
  return res;
end $$;

-- "I don't know": an unbuzzed clue is a pass; giving up on a Daily Double or Final after wagering loses the wager
create or replace function public.daily_pass() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('score', (select score from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
  end if;
  if p.served_at is null then raise exception 'Make a wager first'; end if;
  if p.dd or p.col = 6 or p.buzzed_at is not null then perform public.daily_apply(p, 'wrong', -coalesce(p.wager, p.value), null);
  else perform public.daily_apply(p, 'pass', 0, null); end if;
  select * into p from daily_plays where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  return jsonb_build_object('score', (select score from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
end $$;

-- "I was right": send a wrong verdict from the last two days to an admin
create or replace function public.daily_dispute(p_day date, p_col int, p_row int) returns void
language plpgsql security definer set search_path = public as $$
begin
  update daily_plays set disputed = 'open'
   where user_id = auth.uid() and day = p_day and col = p_col and row = p_row and result = 'wrong' and given is not null
     and disputed is null and day >= public.daily_day() - 1;
  if not found then raise exception 'That answer can''t be disputed'; end if;
end $$;

-- finished players, best first: score, then faster average buzz, then who finished first
create or replace function public.daily_leaderboard(p_day date default null) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.rank), '[]'::jsonb) from (
    select r.user_id, pr.username as name, pr.avatar_url, r.score, r.n_right, r.n_wrong, r.n_pass,
           case when r.n_buzz > 0 then (r.react_ms / r.n_buzz)::int end as avg_ms,
           rank() over (order by r.score desc, case when r.n_buzz > 0 then r.react_ms / r.n_buzz else 99999 end, r.finished_at) as rank
      from daily_runs r join profiles pr on pr.id = r.user_id
     where r.day = coalesce(p_day, public.daily_day()) and r.finished_at is not null
     order by rank limit 100) x $$;

-- ── admins: disputes ──
create or replace function public.admin_daily_disputes() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('user_id', p.user_id, 'name', pr.username, 'day', p.day, 'col', p.col, 'row', p.row,
            'category', c.category, 'clue', c.clue, 'answer', c.answer, 'accept', c.accept, 'given', p.given, 'amount', -p.delta, 'clue_id', c.id)
            order by p.day, p.resolved_at), '[]'::jsonb)
    from daily_plays p join clues c on c.id = p.clue_id join profiles pr on pr.id = p.user_id where p.disputed = 'open');
end $$;

-- accept: the verdict becomes right (the player gets the amount back twice over: the loss undone plus the win);
-- p_add puts their wording into the clue's accepted answers so the judge takes it from now on
create or replace function public.admin_daily_rule(p_user uuid, p_day date, p_col int, p_row int, p_accept boolean, p_add boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into p from daily_plays where user_id = p_user and day = p_day and col = p_col and row = p_row and disputed = 'open' for update;
  if not found then raise exception 'No open dispute there'; end if;
  if p_accept then
    update daily_plays set result = 'right', delta = -p.delta, disputed = 'accepted'
     where user_id = p_user and day = p_day and col = p_col and row = p_row;
    update daily_runs set score = score - 2 * p.delta, n_right = n_right + 1, n_wrong = n_wrong - 1 where user_id = p_user and day = p_day;
    if p_add and p.given is not null then
      update clues set accept = accept || p.given where id = p.clue_id and not (p.given = any(accept));
    end if;
  else
    update daily_plays set disputed = 'rejected' where user_id = p_user and day = p_day and col = p_col and row = p_row;
  end if;
  insert into admin_audit (action, user_id, details, note)
  values ('daily_dispute', p_user, jsonb_build_object('day', p_day, 'col', p_col, 'row', p_row, 'given', p.given, 'clue_id', p.clue_id, 'added', p_accept and p_add),
          case when p_accept then 'Daily answer accepted' else 'Daily answer refused' end);
end $$;

revoke execute on function public.daily_near(text), public.daily_read_ms(text), public.daily_also(text), public.daily_build(date),
  public.daily_apply(public.daily_plays, text, bigint, text), public.daily_settle(uuid), public.daily_reveal(public.daily_plays)
  from public, anon, authenticated;
revoke execute on function public.daily_state(), public.daily_open(int, int), public.daily_wager(bigint), public.daily_buzz(int),
  public.daily_answer(text), public.daily_pass(), public.daily_dispute(date, int, int), public.daily_leaderboard(date),
  public.admin_daily_disputes(), public.admin_daily_rule(uuid, date, int, int, boolean, boolean) from public, anon;
grant execute on function public.daily_day(), public.daily_state(), public.daily_leaderboard(date) to anon, authenticated;
grant execute on function public.daily_open(int, int), public.daily_wager(bigint), public.daily_buzz(int), public.daily_answer(text),
  public.daily_pass(), public.daily_dispute(date, int, int), public.admin_daily_disputes(), public.admin_daily_rule(uuid, date, int, int, boolean, boolean)
  to authenticated;


-- ───────────────────────────── the daily board pays GP (patch 028) ─────────────────────────────
alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction', 'prize', 'skilling', 'daily'));

alter table public.daily_runs add column if not exists paid jsonb;     -- {finish, score, streak, place} as paid
create table if not exists public.daily_prizes (day date primary key, paid_at timestamptz not null default now());
alter table public.daily_prizes enable row level security;
revoke all on public.daily_prizes from anon, authenticated;

create or replace function public.daily_pay_rules() returns jsonb language sql immutable as $$
  select '{"finish": 25000, "score_pct": 0.02, "score_max": 150000, "streak_each": 10000, "streak_max": 100000,
           "places": [200000, 100000, 50000], "places_min_players": 3}'::jsonb $$;

create or replace function public.daily_score_bonus(p_score bigint) returns bigint language sql immutable as $$
  select least((public.daily_pay_rules() ->> 'score_max')::bigint,
               floor(greatest(p_score, 0) * (public.daily_pay_rules() ->> 'score_pct')::numeric / 1000) * 1000)::bigint $$;

create or replace function public.daily_streak(p_user uuid, p_day date) returns int
language plpgsql stable security definer set search_path = public as $$
declare n int := 0; d date := p_day;
begin
  while exists (select 1 from daily_runs where user_id = p_user and day = d and finished_at is not null) loop n := n + 1; d := d - 1; end loop;
  return n;
end $$;

-- pay a finished run (once)
create or replace function public.daily_pay(p_user uuid, p_day date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r daily_runs; rules jsonb := public.daily_pay_rules(); fin bigint; sb bigint; st int; stb bigint; pay jsonb;
begin
  select * into r from daily_runs where user_id = p_user and day = p_day for update;
  if not found or r.finished_at is null or r.paid is not null then return r.paid; end if;
  fin := (rules ->> 'finish')::bigint;
  sb := public.daily_score_bonus(r.score);
  st := public.daily_streak(p_user, p_day);
  stb := least((rules ->> 'streak_max')::bigint, st * (rules ->> 'streak_each')::bigint);
  insert into bank_ledger (user_id, amount, kind, note) values (p_user, fin, 'daily', 'Daily board: finished');
  if sb > 0 then insert into bank_ledger (user_id, amount, kind, note) values (p_user, sb, 'daily', 'Daily board: score bonus'); end if;
  if stb > 0 then insert into bank_ledger (user_id, amount, kind, note) values (p_user, stb, 'daily', format('Daily board: %s-day streak', st)); end if;
  pay := jsonb_build_object('finish', fin, 'score', sb, 'streak', stb, 'streak_days', st);
  update daily_runs set paid = pay where user_id = p_user and day = p_day;
  return pay;
end $$;

-- the top three of every finished day not paid yet (last 14 days)
create or replace function public.daily_pay_places() returns void
language plpgsql security definer set search_path = public as $$
declare d date; x record; rules jsonb := public.daily_pay_rules(); prize bigint;
begin
  for d in select distinct day from daily_runs where finished_at is not null and day < public.daily_day() and day >= public.daily_day() - 14
             and day not in (select day from daily_prizes) order by day loop
    perform pg_advisory_xact_lock(hashtext('daily-prizes'), d - date '2000-01-01');
    continue when exists (select 1 from daily_prizes where day = d);
    insert into daily_prizes (day) values (d);
    continue when (select count(*) from daily_runs where day = d and finished_at is not null) < (rules ->> 'places_min_players')::int;
    for x in select user_id, rank() over (order by score desc, case when n_buzz > 0 then react_ms / n_buzz else 99999 end, finished_at) as rk
               from daily_runs where day = d and finished_at is not null loop
      continue when x.rk > 3;
      prize := (rules -> 'places' ->> (x.rk - 1)::int)::bigint;
      insert into bank_ledger (user_id, amount, kind, note)
      values (x.user_id, prize, 'daily', format('Daily board %s: %s place', to_char(d, 'Mon FMDD'), case x.rk when 1 then '1st' when 2 then '2nd' else '3rd' end));
      update daily_runs set paid = coalesce(paid, '{}') || jsonb_build_object('place', x.rk, 'place_gp', prize) where user_id = x.user_id and day = d;
    end loop;
  end loop;
end $$;

-- settling the Final now pays the run
create or replace function public.daily_apply(p daily_plays, p_result text, p_delta bigint, p_given text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update daily_plays set result = p_result, delta = p_delta, given = p_given, resolved_at = now()
   where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  update daily_runs set score = score + p_delta,
         n_right = n_right + (p_result = 'right')::int, n_wrong = n_wrong + (p_result = 'wrong')::int, n_pass = n_pass + (p_result = 'pass')::int,
         react_ms = react_ms + coalesce(p.react_ms, 0), n_buzz = n_buzz + (p.react_ms is not null)::int,
         finished_at = case when p.col = 6 then now() else finished_at end
   where user_id = p.user_id and day = p.day;
  if p.col = 6 then perform public.daily_pay(p.user_id, p.day); end if;
end $$;

-- the first visit of a day also pays the day before's top three
create or replace function public.daily_build_and_pay(d date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from daily_boards where day = d) then perform public.daily_pay_places(); end if;
  return public.daily_build(d);
end $$;

-- daily_state: as in patch 027, plus what today's run paid and the previous days' prizes
create or replace function public.daily_state() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid(); d date := public.daily_day(); b jsonb; r daily_runs; p daily_plays; c clues;
  tiles jsonb := '[]'; fin jsonb := null; open jsonb := null; streak int := 0; n_done int := 0;
begin
  b := public.daily_build_and_pay(d);
  if uid is not null then
    perform public.daily_settle(uid);
    select * into r from daily_runs where user_id = uid and day = d;
    for p in select * from daily_plays where user_id = uid and day = d and resolved_at is not null loop
      if p.col = 6 then fin := public.daily_reveal(p); else tiles := tiles || public.daily_reveal(p); n_done := n_done + 1; end if;
    end loop;
    select * into p from daily_plays where user_id = uid and resolved_at is null;
    if found then
      select * into c from clues where id = p.clue_id;
      open := jsonb_build_object('col', p.col, 'row', p.row, 'dd', p.dd, 'value', p.value, 'wager', p.wager,
        'category', case when p.col = 6 then b -> 'final' ->> 'cat' else b -> 'cats' ->> p.col end,
        'max_wager', case when p.col = 6 then greatest(coalesce(r.score, 0), 0) else greatest(coalesce(r.score, 0), 1000000) end,
        'clue', case when p.served_at is not null then c.clue end, 'read_ms', p.read_ms,
        'served_ago', case when p.served_at is not null then (extract(epoch from now() - p.served_at) * 1000)::int end,
        'buzzed_ago', case when p.buzzed_at is not null then (extract(epoch from now() - p.buzzed_at) * 1000)::int end);
    end if;
    streak := public.daily_streak(uid, case when r.finished_at is not null then d else d - 1 end);
  end if;
  return jsonb_build_object('day', d, 'cats', b -> 'cats', 'values', b -> 'values', 'final_cat', b -> 'final' ->> 'cat',
    'signed_in', uid is not null, 'started', r.user_id is not null, 'score', coalesce(r.score, 0),
    'n_right', coalesce(r.n_right, 0), 'n_wrong', coalesce(r.n_wrong, 0), 'n_pass', coalesce(r.n_pass, 0),
    'finished', r.finished_at is not null, 'tiles', tiles, 'final', fin, 'open', open, 'final_ready', n_done = 30,
    'streak', streak, 'paid', r.paid, 'rules', public.daily_pay_rules(),
    'next_ms', (extract(epoch from ((d + 1)::timestamp at time zone 'America/Los_Angeles') - now()) * 1000)::bigint);
end $$;

-- the Final's answer comes back with what the run paid
create or replace function public.daily_answer(p_given text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; c clues; b jsonb; near jsonb; ok boolean; amt bigint;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('late', true, 'paid', (select paid from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
  end if;
  if p.served_at is null or not (p.dd or p.col = 6 or p.buzzed_at is not null) then raise exception 'Buzz in first'; end if;
  select * into c from clues where id = p.clue_id;
  select board into b from daily_boards where day = p.day;
  near := case when p.col = 6 then b -> 'final' -> 'near' else b -> 'tiles' -> p.col -> p.row -> 'near' end;
  ok := public.judge_answer(left(coalesce(p_given, ''), 200), c.answer, coalesce(c.accept, '{}'),
          array(select jsonb_array_elements_text(coalesce(near, '[]'))));
  amt := coalesce(p.wager, p.value);
  perform public.daily_apply(p, case when ok then 'right' else 'wrong' end, case when ok then amt else -amt end, left(btrim(coalesce(p_given, '')), 200));
  select * into p from daily_plays where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  return jsonb_build_object('late', false, 'score', (select score from daily_runs where user_id = uid and day = p.day),
           'paid', (select paid from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
end $$;

-- an accepted dispute on a finished run pays the score bonus it now earns
create or replace function public.admin_daily_rule(p_user uuid, p_day date, p_col int, p_row int, p_accept boolean, p_add boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays; r daily_runs; extra bigint;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into p from daily_plays where user_id = p_user and day = p_day and col = p_col and row = p_row and disputed = 'open' for update;
  if not found then raise exception 'No open dispute there'; end if;
  if p_accept then
    update daily_plays set result = 'right', delta = -p.delta, disputed = 'accepted'
     where user_id = p_user and day = p_day and col = p_col and row = p_row;
    select * into r from daily_runs where user_id = p_user and day = p_day for update;
    update daily_runs set score = score - 2 * p.delta, n_right = n_right + 1, n_wrong = n_wrong - 1 where user_id = p_user and day = p_day;
    if r.paid is not null then
      extra := public.daily_score_bonus(r.score - 2 * p.delta) - coalesce((r.paid ->> 'score')::bigint, 0);
      if extra > 0 then
        insert into bank_ledger (user_id, amount, kind, note) values (p_user, extra, 'daily', 'Daily board: score bonus (answer accepted)');
        update daily_runs set paid = paid || jsonb_build_object('score', (r.paid ->> 'score')::bigint + extra) where user_id = p_user and day = p_day;
      end if;
    end if;
    if p_add and p.given is not null then
      update clues set accept = accept || p.given where id = p.clue_id and not (p.given = any(accept));
    end if;
  else
    update daily_plays set disputed = 'rejected' where user_id = p_user and day = p_day and col = p_col and row = p_row;
  end if;
  insert into admin_audit (action, user_id, details, note)
  values ('daily_dispute', p_user, jsonb_build_object('day', p_day, 'col', p_col, 'row', p_row, 'given', p.given, 'clue_id', p.clue_id, 'added', p_accept and p_add),
          case when p_accept then 'Daily answer accepted' else 'Daily answer refused' end);
end $$;

-- the leaderboard says what each place won
create or replace function public.daily_leaderboard(p_day date default null) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.rank), '[]'::jsonb) from (
    select r.user_id, pr.username as name, pr.avatar_url, r.score, r.n_right, r.n_wrong, r.n_pass,
           case when r.n_buzz > 0 then (r.react_ms / r.n_buzz)::int end as avg_ms, (r.paid ->> 'place_gp')::bigint as prize,
           rank() over (order by r.score desc, case when r.n_buzz > 0 then r.react_ms / r.n_buzz else 99999 end, r.finished_at) as rank
      from daily_runs r join profiles pr on pr.id = r.user_id
     where r.day = coalesce(p_day, public.daily_day()) and r.finished_at is not null
     order by rank limit 100) x $$;

revoke execute on function public.daily_pay_rules(), public.daily_score_bonus(bigint), public.daily_streak(uuid, date), public.daily_pay(uuid, date),
  public.daily_pay_places(), public.daily_build_and_pay(date), public.daily_apply(public.daily_plays, text, bigint, text) from public, anon, authenticated;
grant execute on function public.daily_state(), public.daily_leaderboard(date) to anon, authenticated;
grant execute on function public.daily_answer(text), public.admin_daily_rule(uuid, date, int, int, boolean, boolean) to authenticated;


-- ───────────────────────────── viewer play-along (patch 029) ─────────────────────────────
alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction', 'prize', 'skilling', 'daily', 'playalong'));

create table if not exists public.watch_plays (
  game_id     uuid not null references public.games(id) on delete cascade,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  key         text not null,                -- 'r1:col:row', 'r2:col:row' or 'final'
  clue_id     text,
  value       bigint not null default 0,
  wager       bigint,
  given       text not null,
  answered_at timestamptz not null default now(),
  result      text check (result in ('right', 'wrong', 'void')),
  delta       bigint not null default 0,
  primary key (game_id, user_id, key)
);
create index if not exists watch_plays_open_idx on public.watch_plays (game_id, key) where result is null;
alter table public.watch_plays enable row level security;
revoke all on public.watch_plays from anon, authenticated;

create or replace function public.watch_pay_rules() returns jsonb language sql immutable as $$
  select '{"min_answers": 5, "play": 10000, "score_pct": 0.01, "score_max": 50000, "top": 50000, "top_min_players": 3, "day_cap": 150000}'::jsonb $$;

create or replace function public.watch_score(p_game uuid, p_user uuid) returns bigint language sql stable security definer set search_path = public as
  $$ select coalesce(sum(delta), 0)::bigint from watch_plays where game_id = p_game and user_id = p_user $$;

-- lock in an answer for the clue on screen (or the Final, with a wager)
create or replace function public.watch_answer(p_game uuid, p_given text, p_wager bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); g games; st jsonb; k text; cid text; v bigint := 0; w bigint; sc bigint;
begin
  if uid is null then raise exception 'Sign in to play along'; end if;
  if coalesce(btrim(p_given), '') = '' then raise exception 'Type an answer first'; end if;
  select * into g from games where id = p_game;
  if not found or g.status not in ('round1', 'round2', 'final') then raise exception 'This game isn''t live'; end if;
  if g.host_id = uid or exists (select 1 from game_players where game_id = p_game and user_id = uid and seat is not null) then
    raise exception 'Players and the host can''t play along'; end if;
  st := g.public_state;
  if st ->> 'phase' in ('clue', 'answer') and st -> 'clue' ->> 'text' is not null and st -> 'clue' ->> 'answer' is null then
    k := format('r%s:%s:%s', coalesce(st ->> 'round', '1'), st -> 'clue' ->> 'col', st -> 'clue' ->> 'row');
    cid := st -> 'clue' ->> 'id'; v := coalesce((st -> 'clue' ->> 'value')::bigint, 0);
  elsif st ->> 'phase' = 'final_clue' and not coalesce((st -> 'final' ->> 'locked')::boolean, false) then
    k := 'final'; cid := (select board ->> 'final' from game_secrets where game_id = p_game);
    sc := greatest(public.watch_score(p_game, uid), 0);
    w := coalesce(p_wager, 0);
    if w < 0 or w > sc then raise exception 'Wager between 0 and %', sc; end if;
  else raise exception 'Nothing to answer right now'; end if;
  insert into watch_plays (game_id, user_id, key, clue_id, value, wager, given)
  values (p_game, uid, k, cid, v, w, left(btrim(p_given), 200)) on conflict do nothing;
  if not found then raise exception 'You''ve locked in an answer for this one'; end if;
  return jsonb_build_object('key', k, 'given', left(btrim(p_given), 200), 'wager', w);
end $$;

-- judge everyone's answers to one clue against the answer the host just revealed
create or replace function public.watch_judge(p_game uuid, p_key text, p_answer text) returns void
language plpgsql security definer set search_path = public as $$
declare x watch_plays; c clues; near text[]; ok boolean; amt bigint;
begin
  for x in select * from watch_plays where game_id = p_game and key = p_key and result is null for update loop
    if c.id is distinct from x.clue_id then
      select * into c from clues where id = x.clue_id;
      near := case when c.id is null then '{}' else array(select jsonb_array_elements_text(public.daily_near(c.id))) end;
    end if;
    ok := public.judge_answer(x.given, p_answer, coalesce(c.accept, '{}'), near);
    amt := case when x.key = 'final' then coalesce(x.wager, 0) else x.value end;
    update watch_plays set result = case when ok then 'right' else 'wrong' end, delta = case when ok then amt else -amt end
     where game_id = x.game_id and user_id = x.user_id and key = x.key;
  end loop;
end $$;

-- pay watchers when a real game finishes
create or replace function public.watch_pay(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare rules jsonb := public.watch_pay_rules(); x record; amt bigint; today bigint; top_uid uuid; n_ok int;
begin
  if exists (select 1 from bank_ledger where game_id = p_game and kind = 'playalong') then return; end if;
  select count(*) into n_ok from (select user_id from watch_plays where game_id = p_game group by user_id
                                  having count(*) >= (rules ->> 'min_answers')::int) q;
  select user_id into top_uid from watch_plays where game_id = p_game group by user_id
   having count(*) >= (rules ->> 'min_answers')::int and sum(delta) > 0
   order by sum(delta) desc, count(*) filter (where result = 'right') desc, max(answered_at) limit 1;
  for x in select user_id, sum(delta) as score, count(*) as n from watch_plays where game_id = p_game group by user_id
             having count(*) >= (rules ->> 'min_answers')::int loop
    amt := (rules ->> 'play')::bigint
         + least((rules ->> 'score_max')::bigint, floor(greatest(x.score, 0) * (rules ->> 'score_pct')::numeric / 1000) * 1000)::bigint
         + case when x.user_id = top_uid and n_ok >= (rules ->> 'top_min_players')::int then (rules ->> 'top')::bigint else 0 end;
    select coalesce(sum(amount), 0) into today from bank_ledger where user_id = x.user_id and kind = 'playalong'
       and (created_at at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date;
    amt := least(amt, greatest((rules ->> 'day_cap')::bigint - today, 0));
    if amt > 0 then
      insert into bank_ledger (user_id, amount, kind, game_id, note)
      values (x.user_id, amt, 'playalong', p_game, case when x.user_id = top_uid and n_ok >= (rules ->> 'top_min_players')::int then 'Played along: top watcher' else 'Played along' end);
    end if;
  end loop;
end $$;

-- the host's updates drive the judging: a revealed clue answer, the Final's answer, the end of the game
create or replace function public.watch_on_game() returns trigger
language plpgsql security definer set search_path = public as $$
declare ns jsonb := new.public_state; os jsonb := old.public_state; fa text;
begin
  begin
    if ns -> 'clue' ->> 'answer' is not null and (os -> 'clue' ->> 'answer' is null or os -> 'clue' ->> 'id' is distinct from ns -> 'clue' ->> 'id') then
      perform public.watch_judge(new.id, format('r%s:%s:%s', coalesce(ns ->> 'round', '1'), ns -> 'clue' ->> 'col', ns -> 'clue' ->> 'row'), ns -> 'clue' ->> 'answer');
    end if;
    if ns -> 'final' ->> 'answer' is not null and os -> 'final' ->> 'answer' is null then
      perform public.watch_judge(new.id, 'final', ns -> 'final' ->> 'answer');
    end if;
    if new.status = 'done' and old.status is distinct from 'done' then
      if exists (select 1 from watch_plays where game_id = new.id and key = 'final' and result is null) then  -- the Final's answer never showed: judge it anyway
        select c.answer into fa from game_secrets s join clues c on c.id = s.board ->> 'final' where s.game_id = new.id;
        if fa is not null then perform public.watch_judge(new.id, 'final', fa); end if;
      end if;
      update watch_plays set result = 'void' where game_id = new.id and result is null;   -- clues never revealed
      if not new.is_test then perform public.watch_pay(new.id); end if;
    end if;
  exception when others then
    raise warning 'play-along: %', sqlerrm;   -- never stop the host's update
  end;
  return new;
end $$;
drop trigger if exists watch_on_game on public.games;
create trigger watch_on_game after update of public_state, status on public.games for each row execute function public.watch_on_game();

-- a watcher's own answers in this game, their score and place, and the play-along leaderboard (top 10)
create or replace function public.watch_state(p_game uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with s as (select w.user_id, sum(w.delta) as score, count(*) filter (where w.result = 'right') as n_right, count(*) as n
               from watch_plays w where w.game_id = p_game group by w.user_id),
       r as (select s.*, rank() over (order by s.score desc, s.n_right desc) as rank from s)
  select jsonb_build_object(
    'mine', coalesce((select jsonb_agg(jsonb_build_object('key', key, 'given', given, 'wager', wager, 'result', result, 'delta', delta))
                        from watch_plays where game_id = p_game and user_id = auth.uid()), '[]'::jsonb),
    'me', (select jsonb_build_object('score', score, 'rank', rank, 'n', n, 'n_right', n_right) from r where user_id = auth.uid()),
    'count', (select count(*) from s),
    'paid', (select coalesce(sum(amount), 0) from bank_ledger where game_id = p_game and user_id = auth.uid() and kind = 'playalong'),
    'top', coalesce((select jsonb_agg(jsonb_build_object('user_id', r.user_id, 'name', p.username, 'score', r.score, 'n_right', r.n_right, 'rank', r.rank) order by r.rank)
                       from (select * from r order by rank limit 10) r join profiles p on p.id = r.user_id), '[]'::jsonb)) $$;

revoke execute on function public.watch_pay_rules(), public.watch_score(uuid, uuid), public.watch_judge(uuid, text, text), public.watch_pay(uuid),
  public.watch_on_game() from public, anon, authenticated;
revoke execute on function public.watch_answer(uuid, text, bigint), public.watch_state(uuid) from public, anon;
grant execute on function public.watch_answer(uuid, text, bigint) to authenticated;
grant execute on function public.watch_state(uuid) to anon, authenticated;


-- ───────────────────────────── House-hosted Play now games (patch 030) ─────────────────────────────
alter table public.games add column if not exists house boolean not null default false;
alter table public.games alter column host_id drop not null;
create index if not exists games_house_idx on public.games (status) where house;

create or replace function public.drops_on_finish() returns trigger language plpgsql security definer set search_path = public as $$
declare v_judged int; v_win int; v_season text; p record; v_min bigint; v_hosted int;
begin
  if new.is_test then return null; end if;
  if new.status = 'abandoned' and old.status is distinct from 'abandoned' then perform public.drops_take_back(new.id); return null; end if;
  if not (new.status = 'done' and old.status is distinct from 'done') then return null; end if;
  select count(*) into v_judged from public.game_events where game_id = new.id and kind in ('judge', 'final_judge');
  if v_judged < 10 then perform public.drops_take_back(new.id); return null; end if;
  v_win := nullif(new.public_state->>'winner_seat', '')::int;

  -- below zero
  for p in select user_id from public.game_players where game_id = new.id and seat is not null and resigned_at is null and score < 0 loop
    if public.drop_roll(0.2) then perform public.drop_award(p.user_id, new.id, 'below0', '^Mourner (top|trousers|gloves|boots|cloak)$'); end if;
  end loop;

  -- comeback: the winner was last (or tied last) going into the Final
  if v_win is not null then
    with pre as (
      select gp.seat, gp.user_id, gp.score - coalesce((select sum(case when coalesce((e.data->>'right')::boolean, false)
                then (e.data->>'wager')::bigint else -(e.data->>'wager')::bigint end)
                from public.game_events e where e.game_id = new.id and e.kind = 'final_judge' and e.user_id = gp.user_id), 0) as before_final
        from public.game_players gp where gp.game_id = new.id and gp.seat is not null)
    select min(before_final) into v_min from pre;
    if (select count(*) from public.game_players where game_id = new.id and seat is not null) >= 2
       and exists (select 1 from public.game_events where game_id = new.id and kind = 'final_judge')
       and (select gp.score - coalesce((select sum(case when coalesce((e.data->>'right')::boolean, false)
                then (e.data->>'wager')::bigint else -(e.data->>'wager')::bigint end)
                from public.game_events e where e.game_id = new.id and e.kind = 'final_judge' and e.user_id = gp.user_id), 0)
            from public.game_players gp where gp.game_id = new.id and gp.seat = v_win) <= v_min then
      perform public.drop_award((select user_id from public.game_players where game_id = new.id and seat = v_win), new.id, 'comeback', '^Cape of Legends$');
    end if;
  end if;

  -- holiday season: the winner always, everyone else 1 in 3
  v_season := public.current_season(coalesce(new.finished_at, now()));
  if v_season is not null then
    for p in select user_id, seat from public.game_players where game_id = new.id and seat is not null and resigned_at is null loop
      if p.seat = v_win or public.won_seat(new.public_state, p.seat::smallint) or public.drop_roll(1.0 / 3) then perform public.drop_award(p.user_id, new.id, 'season', null, v_season); end if;
    end loop;
  end if;

  -- the host: a tuxedo piece every 2nd real game hosted, then the top hat at 20 (House games have no host)
  if new.host_id is null then return null; end if;
  select count(*) into v_hosted from public.games g
   where g.host_id = new.host_id and g.status = 'done' and not g.is_test
     and (select count(*) from public.game_events e where e.game_id = g.id and e.kind in ('judge', 'final_judge')) >= 10;
  if v_hosted % 2 = 0 then
    if public.drop_award(new.host_id, new.id, 'host', '^((Dark|Light) tuxedo (jacket|cuffs|trousers|shoes)|(Dark|Light) bow tie)$') is null and v_hosted >= 20 then
      perform public.drop_award(new.host_id, new.id, 'host', '^Top hat & monocle$');
    end if;
  end if;
  return null;
end $$;


-- ── the board: 6 categories x 5 round-one clues (no music, no Fairy Rings, no answer twice), one Daily Double, a Final ──
create or replace function public.house_board() returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare vals bigint[] := array[200000, 400000, 600000, 800000, 1000000]; used text[] := '{}'; ans text[] := '{}'; cats text[] := '{}';
  cells jsonb := '[]'; c_ids text[]; c_ans text[]; cat text; v bigint; pick record; ok boolean; fin text;
  no_final text[] := array['Name That Track', 'Anagrams', 'Abbreviations', 'Abbrev. & Slang', 'Fairy Rings', 'Rhyme Time', 'Before & After'];
begin
  for cat in select category from clues where active and media is null and category not in ('Name That Track', 'Fairy Rings')
             group by category order by random() loop
    exit when coalesce(array_length(cats, 1), 0) = 6;
    c_ids := '{}'; c_ans := '{}'; ok := true;
    foreach v in array vals loop
      select id, answer into pick from clues c
       where c.category = cat and c.active and c.media is null and c.slots -> 'r1' @> to_jsonb(v)
         and not (c.id = any(c_ids)) and not (lower(c.answer) = any(ans || c_ans))
       order by c.served_count + random() * 3 limit 1;                       -- less-served clues first
      if not found then ok := false; exit; end if;
      c_ids := c_ids || pick.id; c_ans := c_ans || lower(pick.answer);
    end loop;
    continue when not ok;
    cats := cats || cat; cells := cells || jsonb_build_array(to_jsonb(c_ids)); used := used || c_ids; ans := ans || c_ans;
  end loop;
  if coalesce(array_length(cats, 1), 0) < 6 then raise exception 'Not enough clues for a House board'; end if;
  select id into fin from clues c
   where c.active and c.media is null and not (c.category = any(no_final || cats)) and jsonb_array_length(coalesce(c.slots -> 'r2', '[]')) > 0
     and c.pct between 0.45 and 0.9 and not (lower(c.answer) = any(ans)) order by c.served_count + random() * 3 limit 1;
  return jsonb_build_object('board', jsonb_build_object('round1', jsonb_build_object('categories', to_jsonb(cats), 'cells', cells), 'final', fin),
    'dd', jsonb_build_object('round1', jsonb_build_array(jsonb_build_array(floor(random() * 6)::int, 1 + floor(random() * 4)::int))));
end $$;

-- ── small helpers ──
create or replace function public.house_ms(p_ms int) returns text language sql stable as
  $$ select to_char((clock_timestamp() + make_interval(secs => p_ms / 1000.0)) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') $$;
create or replace function public.house_due(st jsonb) returns boolean language sql stable as
  $$ select coalesce((st -> 'house' ->> 'until')::timestamptz <= clock_timestamp(), true) $$;
create or replace function public.house_until(st jsonb, p_ms int) returns jsonb language sql stable as
  $$ select jsonb_set(st, '{house}', coalesce(st -> 'house', '{}') || jsonb_build_object('until', public.house_ms(p_ms), 'at', public.house_ms(0))) $$;
create or replace function public.house_timer(p_kind text, p_ms int) returns jsonb language sql volatile as
  $$ select jsonb_build_object('id', p_kind || floor(random() * 1e9)::bigint, 'kind', p_kind, 'ms', p_ms) $$;
create or replace function public.house_last(st jsonb, p_kind text) returns jsonb language sql immutable as
  $$ select jsonb_build_object('kind', p_kind, 'n', coalesce((st -> 'last' ->> 'n')::int, 0) + 1) $$;

-- active = seated and not resigned
create or replace function public.house_active(p_game uuid) returns int[] language sql stable security definer set search_path = public as
  $$ select coalesce(array_agg(seat::int order by seat), '{}') from game_players where game_id = p_game and seat is not null and resigned_at is null $$;

-- a step that changed nothing: refresh the "someone has it open" stamp once a minute (no realtime churn every second)
create or replace function public.house_touch(p_game uuid, st jsonb, old jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if coalesce((old -> 'house' ->> 'at')::timestamptz, '-infinity') < clock_timestamp() - interval '60 seconds' then
    update games set public_state = st where id = p_game;
  end if;
end $$;

-- the end: ties for first stay ties (no tiebreaker in House games)
create or replace function public.house_finish(g games, st jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare top bigint; seats int[];
begin
  select max(score) into top from game_players where game_id = g.id and seat is not null and resigned_at is null;
  select coalesce(array_agg(seat::int order by seat), '{}') into seats from game_players where game_id = g.id and seat is not null and resigned_at is null and score = top;
  st := st || jsonb_build_object('phase', 'done', 'clue', null, 'timer', null, 'armed_seq', 0,
          'winner_seat', case when array_length(seats, 1) = 1 then seats[1] end,
          'tie', case when array_length(seats, 1) > 1 then to_jsonb(seats) end);
  st := st - 'house';
  update games set status = 'done', finished_at = now(), public_state = st where id = g.id;
end $$;

-- open a square: a Daily Double waits for a wager; a clue shows and the buzzers open after the reading delay
create or replace function public.house_open(g games, st jsonb, p_col int, p_row int) returns void
language plpgsql security definer set search_path = public as $$
declare s game_secrets; cid text; c clues; isdd boolean;
begin
  select * into s from game_secrets where game_id = g.id;
  cid := s.board -> 'round1' -> 'cells' -> p_col ->> p_row;
  select * into c from clues where id = cid;
  isdd := exists (select 1 from jsonb_array_elements(s.daily_doubles -> 'round1') d where (d ->> 0)::int = p_col and (d ->> 1)::int = p_row);
  update clues set served_count = served_count + 1, last_served = now() where id = cid;
  insert into game_events (game_id, kind, clue_id, data) values (g.id, 'pick', cid, jsonb_build_object('col', p_col, 'row', p_row, 'dd', isdd, 'round', 1));
  if isdd then update game_players set dd_wager = null where game_id = g.id; end if;
  st := st || jsonb_build_object('phase', case when isdd then 'dd' else 'clue' end, 'armed_seq', 0,
    'timer', case when isdd then public.house_timer('wager', 15000) end,
    'clue', jsonb_build_object('id', cid, 'col', p_col, 'row', p_row, 'value', (st -> 'values' ->> p_row)::bigint, 'category', st -> 'categories' ->> p_col,
      'dd', isdd, 'tier', least(6, greatest(1, 1 + floor(c.pct * 6)::int)), 'locked', '[]'::jsonb, 'buzz_seat', null,
      'text', case when isdd then null else c.clue end, 'media_url', null, 'answer', null));
  st := public.house_until(st, case when isdd then 15000 else public.daily_read_ms(c.clue) end);
  update games set public_state = st where id = g.id;
end $$;

-- open the buzzers (again)
create or replace function public.house_arm(g games, st jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare seq int := coalesce((st ->> 'armed_seq_last')::int, 0) + 1;
begin
  st := st || jsonb_build_object('phase', 'clue', 'armed_seq', seq, 'armed_seq_last', seq, 'timer', public.house_timer('buzz', 10000));
  st := public.house_until(st, 10000);
  update games set public_state = st where id = g.id;
end $$;

-- show the answer for 5 s
create or replace function public.house_reveal(g games, st jsonb, p_timeup boolean, p_extra jsonb default '{}') returns void
language plpgsql security definer set search_path = public as $$
declare c clues;
begin
  select * into c from clues where id = st -> 'clue' ->> 'id';
  st := st || jsonb_build_object('phase', 'reveal', 'armed_seq', 0, 'timer', null,
    'clue', (st -> 'clue') || jsonb_build_object('answer', c.answer, 'also', public.daily_also(c.host_notes))) || p_extra;
  if p_timeup then st := st || jsonb_build_object('last', public.house_last(st, 'timeup')); end if;
  st := public.house_until(st, 5000);
  update games set public_state = st where id = g.id;
end $$;

-- judge a typed answer (or none) from the player who buzzed, or the Daily Double player
create or replace function public.house_judge(g games, st jsonb, p_seat int, p_text text) returns void
language plpgsql security definer set search_path = public as $$
declare c clues; pl game_players; ok boolean; amt bigint; cl jsonb := st -> 'clue'; locked jsonb; act int[];
begin
  select * into c from clues where id = cl ->> 'id';
  select * into pl from game_players where game_id = g.id and seat = p_seat;
  ok := coalesce(btrim(p_text), '') <> '' and public.judge_answer(p_text, c.answer, coalesce(c.accept, '{}'),
          array(select jsonb_array_elements_text(public.daily_near(c.id))));
  amt := case when (cl ->> 'dd')::boolean then coalesce((cl ->> 'wager')::bigint, 0) else (cl ->> 'value')::bigint end;
  update game_players set score = score + case when ok then amt else -amt end,
         correct_count = correct_count + ok::int, wrong_count = wrong_count + (not ok)::int
   where game_id = g.id and seat = p_seat;
  insert into game_events (game_id, kind, clue_id, user_id, data)
  values (g.id, 'judge', c.id, pl.user_id, jsonb_build_object('right', ok, 'amount', amt, 'dd', (cl ->> 'dd')::boolean, 'round', 1, 'score_after', pl.score + case when ok then amt else -amt end));
  st := st || jsonb_build_object('last', public.house_last(st, case when ok then 'right' else 'wrong' end),
                                 'clue', cl || jsonb_build_object('said', coalesce(nullif(btrim(p_text), ''), '(no answer)')));
  if ok then perform public.house_reveal(g, st, false, jsonb_build_object('control_seat', p_seat)); return; end if;
  if (cl ->> 'dd')::boolean then perform public.house_reveal(g, st, false); return; end if;
  locked := coalesce(cl -> 'locked', '[]') || to_jsonb(p_seat);
  st := jsonb_set(st, '{clue,locked}', locked);
  st := jsonb_set(st, '{clue,buzz_seat}', 'null');
  act := public.house_active(g.id);
  if not exists (select 1 from unnest(act) a where not (to_jsonb(a) <@ locked)) then
    perform public.house_reveal(g, st, false); return;
  end if;
  perform public.house_arm(g, st);
end $$;

-- after the answer: back to the board, or on to the Final once it's clear
create or replace function public.house_next(g games, st jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare taken jsonb := st -> 'taken'; s game_secrets; c clues; elig jsonb;
begin
  taken := jsonb_set(taken, array[(st -> 'clue' ->> 'col'), (st -> 'clue' ->> 'row')], 'true');
  st := st || jsonb_build_object('taken', taken, 'clue', null, 'timer', null, 'armed_seq', 0);
  if exists (select 1 from jsonb_array_elements(taken) col, jsonb_array_elements(col) t where t = 'false') then
    st := st || jsonb_build_object('phase', 'board', 'timer', public.house_timer('pick', 20000));
    st := public.house_until(st, 20000);
    update games set public_state = st where id = g.id; return;
  end if;
  -- the Final: players above zero
  select coalesce(jsonb_agg(seat order by seat), '[]') into elig from game_players where game_id = g.id and seat is not null and resigned_at is null and score > 0;
  select * into s from game_secrets where game_id = g.id;
  select * into c from clues where id = s.board ->> 'final';
  if jsonb_array_length(elig) = 0 or c.id is null then perform public.house_finish(g, st); return; end if;
  update clues set served_count = served_count + 1, last_served = now() where id = c.id;
  st := st || jsonb_build_object('phase', 'final_category', 'timer', public.house_timer('wager', 20000),
    'final', jsonb_build_object('category', c.category, 'tier', least(6, greatest(1, 1 + floor(c.pct * 6)::int)), 'eligible', elig, 'locked', false));
  st := public.house_until(st, 20000);
  update games set status = 'final', public_state = st where id = g.id;
end $$;

-- ── the engine: anyone with the game open calls this about once a second ──
create or replace function public.house_step(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare g games; st jsonb; n int; act int[]; s jsonb; pick jsonb; b record; pl game_players; col int; rw int; w bigint; x record; rev jsonb; c clues; ok boolean; fin_id text;
begin
  if not pg_try_advisory_xact_lock(hashtext('house'), hashtext(p_game::text)) then return; end if;   -- someone else is stepping it
  select * into g from games where id = p_game for update;
  if not found or not g.house or g.status in ('done', 'abandoned') then return; end if;
  st := g.public_state;
  -- nobody has had it open for 10 minutes: abandon
  if (st -> 'house' ->> 'at') is not null and (st -> 'house' ->> 'at')::timestamptz < clock_timestamp() - interval '10 minutes' then
    update games set status = 'abandoned', public_state = st - 'house' where id = g.id; return;
  end if;
  st := jsonb_set(st, '{house}', coalesce(st -> 'house', '{}') || jsonb_build_object('at', public.house_ms(0)));

  if g.status = 'lobby' then
    select count(*) into n from game_players where game_id = g.id and seat is not null;
    if n < 3 then
      if (st -> 'house' ->> 'until') is not null then
        st := jsonb_set(st, '{house}', (st -> 'house') - 'until') || jsonb_build_object('timer', null);
        update games set public_state = st where id = g.id;
      else perform public.house_touch(g.id, st, g.public_state); end if;
      return;
    end if;
    if (st -> 'house' ->> 'until') is null and n < 4 then
      st := public.house_until(st, 30000) || jsonb_build_object('timer', public.house_timer('lobby', 30000));
      update games set public_state = st where id = g.id; return;
    end if;
    if n < 4 and not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    -- start: the board, then the first-pick spin
    s := public.house_board();
    insert into game_secrets (game_id, board, daily_doubles) values (g.id, s -> 'board', s -> 'dd')
      on conflict (game_id) do update set board = excluded.board, daily_doubles = excluded.daily_doubles;
    delete from game_players where game_id = g.id and seat is null;
    act := public.house_active(g.id);
    st := st || jsonb_build_object('phase', 'spin', 'round', 1, 'categories', s -> 'board' -> 'round1' -> 'categories',
      'values', '[200000, 400000, 600000, 800000, 1000000]'::jsonb, 'taken', '[[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false]]'::jsonb,
      'control_seat', null, 'clue', null, 'armed_seq', 0, 'timer', null,
      'spin', jsonb_build_object('id', 'h' || floor(random() * 1e9)::bigint, 'seats', to_jsonb(act), 'winner', act[1 + floor(random() * array_length(act, 1))::int]));
    st := public.house_until(st, 9000);
    update games set status = 'round1', started_at = now(), public_state = st where id = g.id; return;
  end if;

  act := public.house_active(g.id);
  if coalesce(array_length(act, 1), 0) <= 1 then perform public.house_finish(g, st); return; end if;   -- everyone else left

  case st ->> 'phase'
  when 'spin' then
    if not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    st := st || jsonb_build_object('phase', 'board', 'control_seat', (st -> 'spin' ->> 'winner')::int, 'timer', public.house_timer('pick', 20000));
    st := public.house_until(st, 20000);
    update games set public_state = st where id = g.id;

  when 'board' then
    -- the player in control left: the leader picks
    if not ((st ->> 'control_seat')::int = any(act)) then
      select seat into n from game_players where game_id = g.id and seat is not null and resigned_at is null order by score desc, seat limit 1;
      st := st || jsonb_build_object('control_seat', n);
      update games set public_state = st where id = g.id; g.public_state := st;
    end if;
    pick := g.board_pick;
    if pick is not null and (pick ->> 'seat')::int = (st ->> 'control_seat')::int then
      perform public.house_open(g, st, (pick ->> 'col')::int, (pick ->> 'row')::int);
    elsif public.house_due(st) then        -- out of time: the House picks the lowest open square in a random column
      select c2.ord - 1, r2.ord - 1 into col, rw
        from jsonb_array_elements(st -> 'taken') with ordinality c2(v, ord), jsonb_array_elements(c2.v) with ordinality r2(t, ord)
       where r2.t = 'false' order by r2.ord, random() limit 1;
      perform public.house_open(g, st, col, rw);
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'dd' then
    select * into pl from game_players where game_id = g.id and seat = (st ->> 'control_seat')::int;
    if pl.dd_wager is null and not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    w := coalesce(pl.dd_wager, 0);
    select * into c from clues where id = st -> 'clue' ->> 'id';
    insert into game_events (game_id, kind, clue_id, user_id, data) values (g.id, 'dd_wager', c.id, pl.user_id, jsonb_build_object('wager', w, 'score_before', pl.score, 'round', 1));
    st := st || jsonb_build_object('phase', 'clue', 'timer', public.house_timer('answer', 20000),
                                   'clue', (st -> 'clue') || jsonb_build_object('wager', w, 'text', c.clue));
    st := public.house_until(st, 20000);
    update games set public_state = st where id = g.id;

  when 'clue' then
    if (st -> 'clue' ->> 'dd')::boolean then                                         -- Daily Double: waiting for the typed answer
      select * into pl from game_players where game_id = g.id and seat = (st ->> 'control_seat')::int;
      if pl.answer_tag = (st -> 'clue' ->> 'id') || ':dd' then perform public.house_judge(g, st, pl.seat, pl.answer_text);
      elsif public.house_due(st) then perform public.house_judge(g, st, pl.seat, null);
      else perform public.house_touch(g.id, st, g.public_state); end if;
      return;
    end if;
    if coalesce((st ->> 'armed_seq')::int, 0) = 0 then                               -- reading: open the buzzers when it's time
      if public.house_due(st) then perform public.house_arm(g, st); else perform public.house_touch(g.id, st, g.public_state); end if;
      return;
    end if;
    -- buzzers open: the fastest reaction among buzzes in the first 450 ms wins
    select min(bz.created_at) as first_at into b from buzzes bz join game_players gp on gp.game_id = bz.game_id and gp.user_id = bz.user_id
     where bz.game_id = g.id and bz.clue_seq = (st ->> 'armed_seq')::int and gp.resigned_at is null
       and not (to_jsonb(gp.seat::int) <@ coalesce(st -> 'clue' -> 'locked', '[]'));
    if b.first_at is not null and clock_timestamp() >= b.first_at + interval '450 milliseconds' then
      select gp.seat, bz.reaction_ms, gp.user_id into x from buzzes bz join game_players gp on gp.game_id = bz.game_id and gp.user_id = bz.user_id
       where bz.game_id = g.id and bz.clue_seq = (st ->> 'armed_seq')::int and gp.resigned_at is null
         and not (to_jsonb(gp.seat::int) <@ coalesce(st -> 'clue' -> 'locked', '[]')) and bz.created_at <= b.first_at + interval '450 milliseconds'
       order by bz.reaction_ms, bz.created_at limit 1;
      update game_players gp set buzz_count = buzz_count + 1 from buzzes bz
       where bz.game_id = g.id and bz.clue_seq = (st ->> 'armed_seq')::int and gp.game_id = g.id and gp.user_id = bz.user_id;
      update game_players set best_reaction_ms = least(coalesce(best_reaction_ms, 99999), x.reaction_ms), answer_text = null, answer_tag = null
       where game_id = g.id and seat = x.seat;
      insert into game_events (game_id, kind, clue_id, user_id, data) values (g.id, 'buzz', st -> 'clue' ->> 'id', x.user_id, jsonb_build_object('reaction_ms', x.reaction_ms));
      st := st || jsonb_build_object('phase', 'answer', 'armed_seq', 0, 'timer', public.house_timer('answer', 15000),
                                     'clue', (st -> 'clue') || jsonb_build_object('buzz_seat', x.seat, 'reaction', x.reaction_ms, 'said', null));
      st := public.house_until(st, 15000);
      update games set public_state = st where id = g.id;
    elsif public.house_due(st) and b.first_at is null then
      perform public.house_reveal(g, st, true);
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'answer' then
    select * into pl from game_players where game_id = g.id and seat = (st -> 'clue' ->> 'buzz_seat')::int;
    if pl.answer_tag = (st -> 'clue' ->> 'id') || ':' || coalesce(st ->> 'armed_seq_last', '0') then perform public.house_judge(g, st, pl.seat, pl.answer_text);
    elsif public.house_due(st) or pl.resigned_at is not null then perform public.house_judge(g, st, pl.seat, null);
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'reveal' then
    if public.house_due(st) then perform public.house_next(g, st); else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'final_category' then
    if public.house_due(st) or not exists (select 1 from game_players where game_id = g.id and seat::int in (select jsonb_array_elements_text(st -> 'final' -> 'eligible')::int)
                                                                       and resigned_at is null and final_wager is null) then
      update game_players set final_wager = 0 where game_id = g.id and final_wager is null and seat is not null;
      select c2.clue into fin_id from game_secrets s2 join clues c2 on c2.id = s2.board ->> 'final' where s2.game_id = g.id;
      st := st || jsonb_build_object('phase', 'final_clue', 'timer', public.house_timer('final', 30000), 'final', (st -> 'final') || jsonb_build_object('text', fin_id));
      st := public.house_until(st, 30500);
      update games set public_state = st where id = g.id;
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'final_clue' then
    if public.house_due(st) then
      select coalesce(jsonb_agg(seat order by score, seat desc), '[]') into rev from game_players
       where game_id = g.id and seat is not null and resigned_at is null and seat::int in (select jsonb_array_elements_text(st -> 'final' -> 'eligible')::int);
      st := st || jsonb_build_object('phase', 'final_reveal', 'timer', null, 'final', (st -> 'final') || jsonb_build_object('locked', true, 'order', rev, 'reveal', '[]'::jsonb, 'answer', null));
      st := public.house_until(st, 2500);
      update games set public_state = st where id = g.id;
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'final_reveal' then
    if not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    rev := coalesce(st -> 'final' -> 'reveal', '[]');
    -- next player in the order who hasn't been revealed
    select (o.v)::int into n from jsonb_array_elements_text(st -> 'final' -> 'order') with ordinality o(v, ord)
     where not exists (select 1 from jsonb_array_elements(rev) r where (r ->> 'seat')::int = (o.v)::int) order by o.ord limit 1;
    if n is null then perform public.house_finish(g, st); return; end if;
    select * into pl from game_players where game_id = g.id and seat = n;
    select c2.* into c from game_secrets s2 join clues c2 on c2.id = s2.board ->> 'final' where s2.game_id = g.id;
    ok := coalesce(btrim(pl.final_answer), '') <> '' and public.judge_answer(pl.final_answer, c.answer, coalesce(c.accept, '{}'),
            array(select jsonb_array_elements_text(public.daily_near(c.id))));
    w := coalesce(pl.final_wager, 0);
    update game_players set score = score + case when ok then w else -w end, final_correct = ok,
           correct_count = correct_count + ok::int, wrong_count = wrong_count + (not ok)::int where game_id = g.id and seat = n;
    insert into game_events (game_id, kind, clue_id, user_id, data) values (g.id, 'final_judge', c.id, pl.user_id, jsonb_build_object('right', ok, 'wager', w));
    rev := rev || jsonb_build_array(jsonb_build_object('seat', n, 'answer', pl.final_answer, 'drawing', null, 'wager', w, 'correct', ok));
    st := st || jsonb_build_object('last', public.house_last(st, case when ok then 'right' else 'wrong' end),
      'final', (st -> 'final') || jsonb_build_object('reveal', rev, 'judged', coalesce(st -> 'final' -> 'judged', '{}') || jsonb_build_object(n::text, ok))
               || case when ok or jsonb_array_length(rev) = jsonb_array_length(st -> 'final' -> 'order') or (st -> 'final' ->> 'answer') is not null
                       then jsonb_build_object('answer', c.answer, 'also', public.daily_also(c.host_notes)) else '{}'::jsonb end);
    st := public.house_until(st, 4000);
    update games set public_state = st where id = g.id;
  else
    perform public.house_touch(g.id, st, g.public_state);
  end case;
end $$;

-- ── Play now: sit at an open House table, or open a new one ──
create or replace function public.house_join() returns uuid
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); gid uuid; seat_n int;
begin
  if uid is null then raise exception 'Sign in to play'; end if;
  -- already at a House table that isn't over: go back to it
  select g.id into gid from games g join game_players p on p.game_id = g.id and p.user_id = uid and p.seat is not null and p.resigned_at is null
   where g.house and g.status in ('lobby', 'round1', 'final') order by g.created_at desc limit 1;
  if gid is not null then return gid; end if;
  perform pg_advisory_xact_lock(hashtext('house-join'));
  -- stale tables nobody has open
  update games set status = 'abandoned' where house and status in ('lobby', 'round1', 'final')
     and coalesce((public_state -> 'house' ->> 'at')::timestamptz, created_at) < clock_timestamp() - interval '10 minutes';
  select g.id into gid from games g where g.house and g.status = 'lobby'
     and (select count(*) from game_players p where p.game_id = g.id and p.seat is not null) < 4 order by g.created_at limit 1;
  if gid is null then
    insert into games (host_id, title, status, mode, house, public_state)
    values (null, 'Play now', 'lobby', 'unranked', true, jsonb_build_object('phase', 'lobby', 'house', jsonb_build_object('at', public.house_ms(0))))
    returning id into gid;
  end if;
  select min(s) into seat_n from generate_series(1, 4) s where s not in (select seat from game_players where game_id = gid and seat is not null);
  insert into game_players (game_id, user_id, seat) values (gid, uid, seat_n)
    on conflict (game_id, user_id) do update set seat = excluded.seat;
  perform public.house_step(gid);
  return gid;
end $$;

-- leave a House table that hasn't started (once it has, players resign as usual)
create or replace function public.house_leave(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from game_players p using games g where g.id = p.game_id and g.id = p_game and g.house and g.status = 'lobby' and p.user_id = auth.uid();
  if not exists (select 1 from game_players where game_id = p_game) then delete from games where id = p_game and house and status = 'lobby'; return; end if;
  perform public.house_step(p_game);
end $$;

revoke execute on function public.house_board(), public.house_ms(int), public.house_due(jsonb), public.house_until(jsonb, int), public.house_timer(text, int),
  public.house_last(jsonb, text), public.house_active(uuid), public.house_finish(games, jsonb), public.house_open(games, jsonb, int, int),
  public.house_arm(games, jsonb), public.house_reveal(games, jsonb, boolean, jsonb), public.house_judge(games, jsonb, int, text),
  public.house_next(games, jsonb), public.house_touch(uuid, jsonb, jsonb) from public, anon, authenticated;
revoke execute on function public.house_step(uuid), public.house_join(), public.house_leave(uuid) from public, anon;
grant execute on function public.house_step(uuid), public.house_join(), public.house_leave(uuid) to authenticated;


-- ───────────────────────────── Hunter and Thieving for viewer skilling (patch 031) ─────────────────────────────
alter table public.skill_pets drop constraint if exists skill_pets_pet_check;
alter table public.skill_pets add constraint skill_pets_pet_check check (pet in ('beaver', 'rock_golem', 'heron', 'baby_chinchompa', 'rocky'));

drop function if exists public.skill_nodes();
create function public.skill_nodes() returns table (node text, skill text, weight numeric, gp int, xp numeric, item text) language sql immutable as $$
  values ('tree', 'woodcutting', 9.92, 500, 25, null), ('oak', 'woodcutting', 7.63, 800, 37.5, null), ('willow', 'woodcutting', 5.34, 1200, 67.5, null),
         ('maple', 'woodcutting', 3.05, 2000, 100, null), ('yew', 'woodcutting', 1.53, 4000, 175, null), ('magic', 'woodcutting', 0.53, 8000, 250, null),
         ('copper', 'mining', 6.8, 500, 17.5, null), ('tin', 'mining', 6.8, 500, 17.5, null), ('iron', 'mining', 5.3, 900, 35, null), ('coal', 'mining', 3.02, 1200, 50, null),
         ('mithril', 'mining', 1.51, 2500, 80, null), ('adamantite', 'mining', 0.45, 4000, 95, null), ('runite', 'mining', 0.12, 10000, 125, null),
         ('fishing', 'fishing', 22, 0, 0, null),
         ('imp_baby', 'hunter', 2.5, 400, 20, 'baby impling jar'), ('imp_young', 'hunter', 2.5, 600, 22, 'young impling jar'),
         ('imp_gourmet', 'hunter', 2.2, 800, 24, 'gourmet impling jar'), ('imp_earth', 'hunter', 2.0, 1000, 27, 'earth impling jar'),
         ('imp_essence', 'hunter', 1.3, 1200, 29, 'essence impling jar'), ('imp_eclectic', 'hunter', 1.2, 1500, 32, 'eclectic impling jar'),
         ('imp_nature', 'hunter', 0.5, 3000, 36, 'nature impling jar'), ('imp_magpie', 'hunter', 0.16, 5000, 216, 'magpie impling jar'),
         ('imp_ninja', 'hunter', 0.065, 6000, 240, 'ninja impling jar'), ('imp_dragon', 'hunter', 0.02, 10000, 300, 'dragon impling jar'),
         ('imp_lucky', 'hunter', 0.005, 15000, 380, 'lucky impling jar'),
         ('stall_bakery', 'thieving', 3.8, 400, 16, 'cake'), ('stall_tea', 'thieving', 2.7, 400, 16, 'cup of tea'), ('stall_silk', 'thieving', 2.5, 700, 24, 'silk'),
         ('stall_fur', 'thieving', 1.2, 1200, 45, 'grey wolf fur'), ('stall_fish', 'thieving', 0.8, 1200, 42, 'raw lobster'),
         ('stall_silver', 'thieving', 0.5, 3000, 205, 'silver ore'), ('stall_spice', 'thieving', 0.35, 2500, 92, 'spice'),
         ('stall_gem', 'thieving', 0.15, 6000, 408, 'uncut sapphire'),
         ('star', 'mining', 1.55, 0, 0, null)
$$;

create or replace function public.skill_spawn(p_game uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); g public.games; s public.skill_spawns; v_roll numeric; v_acc numeric := 0; n record; f record;
  v_gp int; v_xp int; v_extra jsonb; v_size int; v_ms int := 20000;
begin
  if v_uid is null then return null; end if;
  select * into g from public.games where id = p_game;
  if g.id is null or g.is_test or g.status not in ('round1', 'round2', 'final') or g.host_id = v_uid then return null; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = v_uid and seat is not null and resigned_at is null) then return null; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where user_id = v_uid and node <> 'none' and claimed_at is null and expires_at > now()
   order by created_at desc limit 1;
  if s.id is not null then
    return jsonb_build_object('id', s.id, 'node', s.node, 'size', s.extra->'size', 'ms', (extract(epoch from s.expires_at - now()) * 1000)::int);
  end if;
  if exists (select 1 from public.skill_spawns where user_id = v_uid and created_at > now() - interval '45 seconds') then return null; end if;
  if public.skill_today(v_uid) >= 25000 then return null; end if;
  if random() < 0.5 then
    insert into public.skill_spawns (user_id, game_id, node, expires_at) values (v_uid, p_game, 'none', now());
    return null;
  end if;
  v_roll := random() * 100;
  for n in select * from public.skill_nodes() loop
    v_acc := v_acc + n.weight;
    exit when v_roll < v_acc;
  end loop;
  if n.node = 'fishing' then
    v_roll := random() * 100; v_acc := 0;
    for f in select * from public.skill_fish() loop v_acc := v_acc + f.weight; exit when v_roll < v_acc; end loop;
    v_gp := f.gp; v_xp := round(f.xp * 50); v_extra := jsonb_build_object('item', f.fish);
  elsif n.node = 'star' then
    v_roll := random();   -- the game's crash odds: size 6 25%, 7 30%, 8 25%, 9 20%
    v_size := case when v_roll < .25 then 6 when v_roll < .55 then 7 when v_roll < .80 then 8 else 9 end;
    v_gp := v_size * 3 * 250; v_xp := v_size * 3 * 32 * 50; v_extra := jsonb_build_object('size', v_size, 'dust', v_size * 3);
    v_ms := 60000;   -- stars stay up a minute (it's the AFK one)
  else
    v_gp := n.gp; v_xp := round(n.xp * 50);
    if n.item is not null then v_extra := jsonb_build_object('item', n.item); end if;
  end if;
  insert into public.skill_spawns (user_id, game_id, node, skill, gp, xp, extra, expires_at)
    values (v_uid, p_game, n.node, n.skill, v_gp, v_xp, v_extra, now() + make_interval(secs => v_ms / 1000)) returning * into s;
  return jsonb_build_object('id', s.id, 'node', s.node, 'size', v_extra->'size', 'ms', v_ms);
end $$;

drop function if exists public.skill_claim(bigint);
create function public.skill_claim(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); s public.skill_spawns; v_gp int; v_before bigint; v_pet text; v_odds numeric;
begin
  if v_uid is null then return jsonb_build_object('gp', 0); end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where id = p_id and user_id = v_uid for update;
  if s.id is null or s.node = 'none' or s.claimed_at is not null or now() > s.expires_at + interval '2 seconds'
     or now() < s.created_at + interval '800 milliseconds' then return jsonb_build_object('gp', 0); end if;
  v_gp := least(s.gp, greatest(0, 25000 - public.skill_today(v_uid)))::int;
  select coalesce(sum(xp), 0) into v_before from public.skill_spawns where user_id = v_uid and skill = s.skill and claimed_at is not null;
  update public.skill_spawns set claimed_at = now() where id = s.id;
  if v_gp > 0 then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      values (v_uid, v_gp, 'skilling', s.game_id, initcap(coalesce(s.extra->>'item', case s.node when 'star' then 'Stardust' else s.node end)));
  end if;
  -- the skill's pet, very rarely (a star's more likely: it's a lot of mining)
  v_pet := case s.skill when 'woodcutting' then 'beaver' when 'mining' then 'rock_golem' when 'fishing' then 'heron' when 'hunter' then 'baby_chinchompa' when 'thieving' then 'rocky' end;
  v_odds := case when s.node = 'star' then 1.0 / 500 else 1.0 / 2500 end;
  if v_pet is not null and random() < v_odds and not exists (select 1 from public.skill_pets where user_id = v_uid and pet = v_pet) then
    insert into public.skill_pets (user_id, pet, game_id) values (v_uid, v_pet, s.game_id);
  else v_pet := null; end if;
  return jsonb_build_object('gp', v_gp, 'xp', s.xp, 'skill', s.skill, 'node', s.node, 'item', s.extra->'item', 'size', s.extra->'size',
                            'dust', s.extra->'dust', 'xp_before', v_before, 'xp_after', v_before + s.xp, 'pet', v_pet);
end $$;

create or replace function public.skill_stats(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'xp', (select jsonb_build_object('woodcutting', coalesce(sum(xp) filter (where skill = 'woodcutting'), 0),
                                     'mining', coalesce(sum(xp) filter (where skill = 'mining'), 0),
                                     'fishing', coalesce(sum(xp) filter (where skill = 'fishing'), 0),
                                     'hunter', coalesce(sum(xp) filter (where skill = 'hunter'), 0),
                                     'thieving', coalesce(sum(xp) filter (where skill = 'thieving'), 0))
             from public.skill_spawns where user_id = p_user and claimed_at is not null),
    'counts', (select coalesce(jsonb_object_agg(k, c), '{}'::jsonb) from (
                 select coalesce(extra->>'item', node) as k, count(*) as c from public.skill_spawns
                  where user_id = p_user and claimed_at is not null group by 1) x),
    'gp', (select coalesce(sum(amount), 0) from public.bank_ledger where user_id = p_user and kind = 'skilling'),
    'pets', (select coalesce(jsonb_agg(pet order by created_at), '[]'::jsonb) from public.skill_pets where user_id = p_user))
$$;

drop function if exists public.skill_hiscores();
create function public.skill_hiscores() returns table (user_id uuid, username text, avatar_url text,
  woodcutting bigint, mining bigint, fishing bigint, hunter bigint, thieving bigint, total bigint, nodes bigint)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.avatar_url,
         coalesce(sum(s.xp) filter (where s.skill = 'woodcutting'), 0), coalesce(sum(s.xp) filter (where s.skill = 'mining'), 0),
         coalesce(sum(s.xp) filter (where s.skill = 'fishing'), 0), coalesce(sum(s.xp) filter (where s.skill = 'hunter'), 0),
         coalesce(sum(s.xp) filter (where s.skill = 'thieving'), 0), coalesce(sum(s.xp), 0), count(*)
    from public.skill_spawns s join public.profiles p on p.id = s.user_id
   where s.claimed_at is not null
   group by p.id, p.username, p.avatar_url
   order by 9 desc limit 100
$$;

revoke execute on function public.skill_nodes() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;
grant execute on function public.skill_stats(uuid), public.skill_hiscores() to anon, authenticated;


-- ───────────────────────────── daily board stats (patch 032) ─────────────────────────────
create or replace function public.daily_hiscores() returns jsonb
language sql stable security definer set search_path = public as $$
  with runs as (select user_id, day, score from daily_runs where finished_at is not null),
       ranked as (select r.*, rank() over (partition by day order by score desc, case when n_buzz > 0 then react_ms / n_buzz else 99999 end, finished_at) as rk
                    from daily_runs r where finished_at is not null),
       isl as (select user_id, day, day - (row_number() over (partition by user_id order by day))::int as grp from runs),
       streaks as (select user_id, grp, count(*) as len, max(day) as last_day from isl group by user_id, grp),
       per as (select user_id, count(*) as days, max(score) as best, round(avg(score))::bigint as avg from runs group by user_id)
  select coalesce(jsonb_agg(x order by x.longest desc, x.days desc), '[]'::jsonb) from (
    select p.user_id, pr.username as name, pr.avatar_url, p.days, p.best, p.avg,
           (select max(len) from streaks s where s.user_id = p.user_id) as longest,
           coalesce((select len from streaks s where s.user_id = p.user_id and s.last_day >= public.daily_day() - 1 order by last_day desc limit 1), 0) as current,
           (select count(*) from ranked k where k.user_id = p.user_id and k.rk = 1 and k.day < public.daily_day()) as wins,
           (select coalesce(sum(amount), 0) from bank_ledger l where l.user_id = p.user_id and l.kind = 'daily') as gp
      from per p join profiles pr on pr.id = p.user_id
     order by longest desc limit 200) x $$;

create or replace function public.daily_history(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with ranked as (select r.*, rank() over (partition by day order by score desc, case when n_buzz > 0 then react_ms / n_buzz else 99999 end, finished_at) as rk,
                         count(*) over (partition by day) as players
                    from daily_runs r where finished_at is not null)
  select coalesce(jsonb_agg(jsonb_build_object('day', day, 'score', score, 'rank', rk, 'players', players, 'n_right', n_right, 'n_wrong', n_wrong,
           'n_pass', n_pass, 'paid', coalesce((paid ->> 'finish')::bigint, 0) + coalesce((paid ->> 'score')::bigint, 0) + coalesce((paid ->> 'streak')::bigint, 0)
                                    + coalesce((paid ->> 'place_gp')::bigint, 0)) order by day desc), '[]'::jsonb)
    from ranked where user_id = p_user $$;

revoke execute on function public.daily_hiscores(), public.daily_history(uuid) from public;
grant execute on function public.daily_hiscores(), public.daily_history(uuid) to anon, authenticated;


-- ───────────────────────────── judge: possessives and ordinals (patch 033) ─────────────────────────────
-- Needs patch 026. Safe to run more than once.
create or replace function public.judge_norm(p text, keep_article boolean default false) returns text
language plpgsql immutable as $$
declare s text := lower(coalesce(p, '')); m text[]; toks text[]; i int;
  numw text[] := array['zero','one','two','three','four','five','six','seven','eight','nine','ten','eleven','twelve','thirteen',
                       'fourteen','fifteen','sixteen','seventeen','eighteen','nineteen','twenty'];
begin
  s := replace(replace(s, 'æ', 'ae'), 'œ', 'oe');
  s := translate(s, 'áàâäãåāéèêëēíìîïīóòôöõøōúùûüūýÿñç', 'aaaaaaaeeeeeiiiiioooooooouuuuuyync');
  s := regexp_replace(s, '[’''`´]', '', 'g');
  s := regexp_replace(s, '^\s*(what|who|where|which)\s*(is|are|was|were|s)\y\s*', '');
  s := replace(replace(s, '&', ' and '), '+', ' and ');
  for i in 1..3 loop s := regexp_replace(s, '(\d),(\d{3})', '\1\2', 'g'); end loop;
  loop
    m := regexp_match(s, '(\d+(?:\.\d+)?)\s*([km])\y');
    exit when m is null;
    s := regexp_replace(s, '(\d+(?:\.\d+)?)\s*([km])\y', round(m[1]::numeric * case when m[2] = 'k' then 1000 else 1000000 end)::text);
  end loop;
  s := regexp_replace(s, '\y(\d+)\s+(?:in|out of)\s+(\d+)\y', '\1/\2', 'g');
  s := regexp_replace(s, '\y(about|around|approximately|approx|roughly|circa)\y|~', ' ', 'g');
  s := regexp_replace(s, '(?<=\d)\s*/\s*(?=\d)', '/', 'g');
  s := regexp_replace(s, '[^a-z0-9/ ]+', ' ', 'g');
  s := regexp_replace(s, '(?<!\d)/|/(?!\d)', ' ', 'g');
  s := btrim(regexp_replace(s, '\s+', ' ', 'g'));
  if s = '' then return ''; end if;
  toks := string_to_array(s, ' ');
  if not keep_article then
    while array_length(toks, 1) > 0 and toks[1] in ('the', 'a', 'an') loop toks := toks[2:]; end loop;
    if coalesce(array_length(toks, 1), 0) > 1 and exists (select 1 from unnest(toks) t where t <> 'and') then
      toks := array(select t from unnest(toks) with ordinality u(t, o) where t <> 'and' order by o);
    end if;
  end if;
  if coalesce(array_length(toks, 1), 0) = 0 then return ''; end if;
  if not exists (select 1 from unnest(toks) t where t <> all(numw)) then
    toks := array(select (array_position(numw, t) - 1)::text from unnest(toks) with ordinality u(t, o) order by o);
  end if;
  toks := array(select case t when 'ii' then '2' when 'iii' then '3' when 'iv' then '4' when 'v' then '5' when 'vi' then '6'
                 when 'vii' then '7' when 'viii' then '8' when 'ix' then '9' when 'x' then '10' else t end
                from unnest(toks) with ordinality u(t, o) order by o);
  -- ordinals: "First Age" = "1st Age"
  toks := array(select coalesce((array['first','second','third','fourth','fifth','sixth','seventh','eighth','ninth','tenth','eleventh','twelfth','thirteenth',
                                       'fourteenth','fifteenth','sixteenth','seventeenth','eighteenth','nineteenth','twentieth'])[
                  array_position(array['1st','2nd','3rd','4th','5th','6th','7th','8th','9th','10th','11th','12th','13th','14th','15th','16th','17th','18th','19th','20th'], t)], t)
                from unnest(toks) with ordinality u(t, o) order by o);
  if array_length(toks, 1) > 1 and toks[array_length(toks, 1)] = 'i' then toks[array_length(toks, 1)] := '1'; end if;
  return array_to_string(toks, ' ');
end $$;

create or replace function public.judge_answer(given text, answer text, accept text[] default '{}', others text[] default '{}')
returns boolean language plpgsql immutable as $$
declare g text := public.judge_norm(given); g_art text := public.judge_norm(given, true); ts text[] := public.judge_targets(answer, accept);
begin
  if length(replace(g, ' ', '')) < 1 then return false; end if;
  if g = any(coalesce(others, '{}')) and not exists (select 1 from unnest(ts) t where public.judge_norm(t) = g) then return false; end if;
  if exists (select 1 from unnest(ts) t where public.judge_match_one(g, g_art, t)) then return true; end if;
  if btrim(given) ~* '[''’]s$' then
    return public.judge_answer(regexp_replace(btrim(given), '[''’]s$', '', 'i'), answer, accept, others);
  end if;
  return false;
end $$;
revoke execute on function public.judge_norm(text, boolean), public.judge_answer(text, text, text[], text[]) from public, anon, authenticated;


-- ───────────────────────────── House lobbies close (patch 034) ─────────────────────────────
alter table public.game_players add column if not exists seen_at timestamptz;
grant select (seen_at) on public.game_players to anon, authenticated;

create or replace function public.house_sweep() returns void
language plpgsql security definer set search_path = public as $$
begin
  update games set status = 'abandoned',
         public_state = jsonb_set(public_state, '{house}', coalesce(public_state -> 'house', '{}') || '{"closed": "Not enough players joined"}')
   where house and status = 'lobby'
     and (created_at < now() - interval '20 minutes'
          or coalesce((public_state -> 'house' ->> 'at')::timestamptz, created_at) < now() - interval '3 minutes');
  update games set status = 'abandoned', public_state = public_state - 'house'
   where house and status in ('round1', 'round2', 'final')
     and coalesce((public_state -> 'house' ->> 'at')::timestamptz, created_at) < now() - interval '10 minutes';
end $$;

-- house_step, with the check-ins and the lobby rules in front of the old engine (renamed house_step_engine)
do $$ begin
  if exists (select 1 from pg_proc where proname = 'house_step' and pronamespace = 'public'::regnamespace)
     and not exists (select 1 from pg_proc where proname = 'house_step_engine' and pronamespace = 'public'::regnamespace) then
    alter function public.house_step(uuid) rename to house_step_engine;
  end if;
end $$;
revoke execute on function public.house_step_engine(uuid) from public, anon, authenticated;

create or replace function public.house_step(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare g games; n int;
begin
  update game_players set seen_at = now()
   where game_id = p_game and user_id = auth.uid() and (seen_at is null or seen_at < now() - interval '20 seconds');
  select * into g from games where id = p_game;
  if not found or not g.house then return; end if;
  if g.status = 'lobby' then
    -- players whose page has gone quiet leave the table
    delete from game_players where game_id = p_game and seat is not null and coalesce(seen_at, joined_at) < now() - interval '60 seconds';
    select count(*) into n from game_players where game_id = p_game and seat is not null;
    if n = 0 then delete from games where id = p_game; return; end if;
    if g.created_at < now() - interval '20 minutes' and n < 3 then
      update games set status = 'abandoned',
             public_state = jsonb_set(public_state, '{house}', coalesce(public_state -> 'house', '{}') || '{"closed": "Not enough players joined"}')
       where id = p_game;
      return;
    end if;
  end if;
  perform public.house_step_engine(p_game);
end $$;

create or replace function public.house_join() returns uuid
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); gid uuid; seat_n int;
begin
  if uid is null then raise exception 'Sign in to play'; end if;
  select g.id into gid from games g join game_players p on p.game_id = g.id and p.user_id = uid and p.seat is not null and p.resigned_at is null
   where g.house and g.status in ('lobby', 'round1', 'final') order by g.created_at desc limit 1;
  if gid is not null then update game_players set seen_at = now() where game_id = gid and user_id = uid; return gid; end if;
  perform pg_advisory_xact_lock(hashtext('house-join'));
  perform public.house_sweep();
  -- seats left by players who closed the page are free again
  delete from game_players p using games g where g.id = p.game_id and g.house and g.status = 'lobby' and p.seat is not null
     and coalesce(p.seen_at, p.joined_at) < now() - interval '60 seconds';
  select g.id into gid from games g where g.house and g.status = 'lobby'
     and (select count(*) from game_players p where p.game_id = g.id and p.seat is not null) < 4 order by g.created_at limit 1;
  if gid is null then
    insert into games (host_id, title, status, mode, house, public_state)
    values (null, 'Play now', 'lobby', 'unranked', true, jsonb_build_object('phase', 'lobby', 'house', jsonb_build_object('at', public.house_ms(0))))
    returning id into gid;
  end if;
  select min(s) into seat_n from generate_series(1, 4) s where s not in (select seat from game_players where game_id = gid and seat is not null);
  insert into game_players (game_id, user_id, seat, seen_at) values (gid, uid, seat_n, now())
    on conflict (game_id, user_id) do update set seat = excluded.seat, seen_at = now();
  perform public.house_step(gid);
  return gid;
end $$;

revoke execute on function public.house_sweep(), public.house_step(uuid), public.house_join() from public, anon;
grant execute on function public.house_sweep(), public.house_step(uuid), public.house_join() to authenticated;


-- ───────────────────────────── nine more watcher skills, skill capes need a 99 (patch 035) ─────────────────────────────
alter table public.skill_pets drop constraint if exists skill_pets_pet_check;
alter table public.skill_pets add constraint skill_pets_pet_check
  check (pet in ('beaver', 'rock_golem', 'heron', 'baby_chinchompa', 'rocky', 'rift_guardian', 'phoenix'));

drop function if exists public.skill_nodes();
create function public.skill_nodes() returns table (node text, skill text, weight numeric, gp int, xp numeric, item text) language sql immutable as $$
  values ('tree', 'woodcutting', 4.96, 500, 25, null),
         ('oak', 'woodcutting', 3.815, 800, 37.5, null),
         ('willow', 'woodcutting', 2.67, 1200, 67.5, null),
         ('maple', 'woodcutting', 1.525, 2000, 100, null),
         ('yew', 'woodcutting', 0.765, 4000, 175, null),
         ('magic', 'woodcutting', 0.265, 8000, 250, null),
         ('copper', 'mining', 3.4, 500, 17.5, null),
         ('tin', 'mining', 3.4, 500, 17.5, null),
         ('iron', 'mining', 2.65, 900, 35, null),
         ('coal', 'mining', 1.51, 1200, 50, null),
         ('mithril', 'mining', 0.755, 2500, 80, null),
         ('adamantite', 'mining', 0.225, 4000, 95, null),
         ('runite', 'mining', 0.06, 10000, 125, null),
         ('fishing', 'fishing', 11.0, 0, 0, null),
         ('imp_baby', 'hunter', 1.25, 400, 20, 'baby impling jar'),
         ('imp_young', 'hunter', 1.25, 600, 22, 'young impling jar'),
         ('imp_gourmet', 'hunter', 1.1, 800, 24, 'gourmet impling jar'),
         ('imp_earth', 'hunter', 1.0, 1000, 27, 'earth impling jar'),
         ('imp_essence', 'hunter', 0.65, 1200, 29, 'essence impling jar'),
         ('imp_eclectic', 'hunter', 0.6, 1500, 32, 'eclectic impling jar'),
         ('imp_nature', 'hunter', 0.25, 3000, 36, 'nature impling jar'),
         ('imp_magpie', 'hunter', 0.08, 5000, 216, 'magpie impling jar'),
         ('imp_ninja', 'hunter', 0.0325, 6000, 240, 'ninja impling jar'),
         ('imp_dragon', 'hunter', 0.01, 10000, 300, 'dragon impling jar'),
         ('imp_lucky', 'hunter', 0.0025, 15000, 380, 'lucky impling jar'),
         ('stall_bakery', 'thieving', 1.9, 400, 16, 'cake'),
         ('stall_tea', 'thieving', 1.35, 400, 16, 'cup of tea'),
         ('stall_silk', 'thieving', 1.25, 700, 24, 'silk'),
         ('stall_fur', 'thieving', 0.6, 1200, 45, 'grey wolf fur'),
         ('stall_fish', 'thieving', 0.4, 1200, 42, 'raw lobster'),
         ('stall_silver', 'thieving', 0.25, 3000, 205, 'silver ore'),
         ('stall_spice', 'thieving', 0.175, 2500, 92, 'spice'),
         ('stall_gem', 'thieving', 0.075, 6000, 408, 'uncut sapphire'),
         ('rc_air', 'runecraft', 1.5, 600, 140, 'air rune'),
         ('rc_mind', 'runecraft', 1.0, 700, 154.0, 'mind rune'),
         ('rc_water', 'runecraft', 0.8, 800, 168, 'water rune'),
         ('rc_earth', 'runecraft', 0.7, 900, 182.0, 'earth rune'),
         ('rc_fire', 'runecraft', 0.6, 1000, 196, 'fire rune'),
         ('rc_body', 'runecraft', 0.3, 1200, 210.0, 'body rune'),
         ('rc_cosmic', 'runecraft', 0.2, 1800, 224, 'cosmic rune'),
         ('rc_chaos', 'runecraft', 0.15, 2200, 238.0, 'chaos rune'),
         ('rc_nature', 'runecraft', 0.1, 3000, 252, 'nature rune'),
         ('rc_law', 'runecraft', 0.07, 3500, 266.0, 'law rune'),
         ('rc_death', 'runecraft', 0.05, 5000, 280, 'death rune'),
         ('rc_blood', 'runecraft', 0.02, 9000, 666.4, 'blood rune'),
         ('herb_attack', 'herblore', 1.2, 300, 25, 'attack potion'),
         ('herb_strength', 'herblore', 0.9, 500, 50, 'strength potion'),
         ('herb_defence', 'herblore', 0.7, 600, 75, 'defence potion'),
         ('herb_prayer', 'herblore', 0.8, 1500, 87.5, 'prayer potion'),
         ('herb_super_attack', 'herblore', 0.5, 1200, 100, 'super attack'),
         ('herb_super_strength', 'herblore', 0.4, 1600, 125, 'super strength'),
         ('herb_super_restore', 'herblore', 0.3, 2500, 142.5, 'super restore'),
         ('herb_super_defence', 'herblore', 0.25, 1800, 150, 'super defence'),
         ('herb_ranging', 'herblore', 0.2, 2500, 162.5, 'ranging potion'),
         ('herb_magic', 'herblore', 0.15, 2200, 172.5, 'magic potion'),
         ('herb_sara_brew', 'herblore', 0.12, 3500, 180, 'saradomin brew'),
         ('herb_super_combat', 'herblore', 0.06, 6000, 150, 'super combat potion'),
         ('smith_bronze', 'smithing', 1.6, 400, 62.5, 'bronze platebody'),
         ('smith_iron', 'smithing', 1.2, 800, 125, 'iron platebody'),
         ('smith_steel', 'smithing', 0.9, 1200, 187.5, 'steel platebody'),
         ('smith_mithril', 'smithing', 0.6, 2000, 250, 'mithril platebody'),
         ('smith_adamant', 'smithing', 0.4, 3500, 312.5, 'adamant platebody'),
         ('smith_rune', 'smithing', 0.15, 9000, 375, 'rune platebody'),
         ('cook_shrimps', 'cooking', 1.4, 300, 30, 'cooked shrimps'),
         ('cook_sardine', 'cooking', 1.0, 400, 40, 'cooked sardine'),
         ('cook_trout', 'cooking', 1.0, 600, 70, 'cooked trout'),
         ('cook_salmon', 'cooking', 0.8, 800, 90, 'cooked salmon'),
         ('cook_lobster', 'cooking', 0.7, 1200, 120, 'cooked lobster'),
         ('cook_swordfish', 'cooking', 0.5, 1600, 140, 'cooked swordfish'),
         ('cook_monkfish', 'cooking', 0.3, 1800, 150, 'cooked monkfish'),
         ('cook_shark', 'cooking', 0.2, 3000, 210, 'cooked shark'),
         ('cook_anglerfish', 'cooking', 0.1, 5000, 230, 'cooked anglerfish'),
         ('bones_bones', 'prayer', 1.8, 100, 4.5, 'bones'),
         ('bones_big', 'prayer', 1.4, 300, 15, 'big bones'),
         ('bones_babydragon', 'prayer', 0.8, 800, 30, 'babydragon bones'),
         ('bones_dragon', 'prayer', 0.7, 2500, 72, 'dragon bones'),
         ('bones_wyvern', 'prayer', 0.3, 2500, 72, 'wyvern bones'),
         ('bones_dagannoth', 'prayer', 0.2, 4000, 125, 'dagannoth bones'),
         ('bones_superior', 'prayer', 0.08, 9000, 150, 'superior dragon bones'),
         ('gem_opal', 'crafting', 0.9, 200, 15, 'opal'),
         ('gem_jade', 'crafting', 0.8, 300, 20, 'jade'),
         ('gem_red_topaz', 'crafting', 0.7, 400, 25, 'red topaz'),
         ('gem_sapphire', 'crafting', 0.9, 600, 50, 'sapphire'),
         ('gem_emerald', 'crafting', 0.7, 900, 67.5, 'emerald'),
         ('gem_ruby', 'crafting', 0.5, 1300, 85, 'ruby'),
         ('gem_diamond', 'crafting', 0.3, 2500, 107.5, 'diamond'),
         ('gem_dragonstone', 'crafting', 0.12, 5000, 137.5, 'dragonstone'),
         ('gem_onyx', 'crafting', 0.02, 15000, 167.5, 'onyx'),
         ('fm_logs', 'firemaking', 1.8, 300, 40, 'lit logs'),
         ('fm_oak', 'firemaking', 1.4, 500, 60, 'lit oak logs'),
         ('fm_willow', 'firemaking', 1.0, 800, 90, 'lit willow logs'),
         ('fm_maple', 'firemaking', 0.6, 1300, 135, 'lit maple logs'),
         ('fm_yew', 'firemaking', 0.4, 2500, 202.5, 'lit yew logs'),
         ('fm_magic', 'firemaking', 0.15, 5000, 303.8, 'lit magic logs'),
         ('fletch_normal', 'fletching', 1.2, 200, 10, 'longbow'),
         ('fletch_oak', 'fletching', 1.0, 400, 25, 'oak longbow'),
         ('fletch_willow', 'fletching', 0.9, 700, 41.5, 'willow longbow'),
         ('fletch_maple', 'fletching', 0.6, 1100, 58.2, 'maple longbow'),
         ('fletch_yew', 'fletching', 0.4, 2000, 75, 'yew longbow'),
         ('fletch_magic', 'fletching', 0.15, 4000, 91.5, 'magic longbow'),
         ('con_crude_chair', 'construction', 1.1, 500, 58, 'crude wooden chair'),
         ('con_bookcase', 'construction', 0.8, 900, 115, 'wooden bookcase'),
         ('con_oak_chair', 'construction', 0.7, 1000, 120, 'oak chair'),
         ('con_oak_table', 'construction', 0.5, 1800, 240, 'oak dining table'),
         ('con_oak_larder', 'construction', 0.3, 3500, 480, 'oak larder'),
         ('con_mahogany_table', 'construction', 0.12, 8000, 840, 'mahogany table'),
         ('star', 'mining', 1.0, 0, 0, null)
$$;

create or replace function public.skill_spawn(p_game uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); g public.games; s public.skill_spawns; v_roll numeric; v_acc numeric := 0; n record; f record;
  v_gp int; v_xp int; v_extra jsonb; v_size int; v_ms int := 20000;
begin
  if v_uid is null then return null; end if;
  select * into g from public.games where id = p_game;
  if g.id is null or g.is_test or g.status not in ('round1', 'round2', 'final') or g.host_id = v_uid then return null; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = v_uid and seat is not null and resigned_at is null) then return null; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where user_id = v_uid and node <> 'none' and claimed_at is null and expires_at > now()
   order by created_at desc limit 1;
  if s.id is not null then
    return jsonb_build_object('id', s.id, 'node', s.node, 'size', s.extra->'size', 'ms', (extract(epoch from s.expires_at - now()) * 1000)::int);
  end if;
  if exists (select 1 from public.skill_spawns where user_id = v_uid and created_at > now() - interval '45 seconds') then return null; end if;
  if public.skill_today(v_uid) >= 25000 then return null; end if;
  if random() < 0.5 then
    insert into public.skill_spawns (user_id, game_id, node, expires_at) values (v_uid, p_game, 'none', now());
    return null;
  end if;
  v_roll := random() * (select sum(weight) from public.skill_nodes());
  for n in select * from public.skill_nodes() loop
    v_acc := v_acc + n.weight;
    exit when v_roll < v_acc;
  end loop;
  if n.node = 'fishing' then
    v_roll := random() * 100; v_acc := 0;
    for f in select * from public.skill_fish() loop v_acc := v_acc + f.weight; exit when v_roll < v_acc; end loop;
    v_gp := f.gp; v_xp := round(f.xp * 50); v_extra := jsonb_build_object('item', f.fish);
  elsif n.node = 'star' then
    v_roll := random();   -- the game's crash odds: size 6 25%, 7 30%, 8 25%, 9 20%
    v_size := case when v_roll < .25 then 6 when v_roll < .55 then 7 when v_roll < .80 then 8 else 9 end;
    v_gp := v_size * 3 * 250; v_xp := v_size * 3 * 32 * 50; v_extra := jsonb_build_object('size', v_size, 'dust', v_size * 3);
    v_ms := 60000;   -- stars stay up a minute (it's the AFK one)
  else
    v_gp := n.gp; v_xp := round(n.xp * 50);
    if n.item is not null then v_extra := jsonb_build_object('item', n.item); end if;
    -- some actions can go wrong, like in the game: food burns, semi-precious gems can be smashed (a little XP for it)
    if (n.skill = 'cooking' and random() < 0.2) or (n.node in ('gem_opal', 'gem_jade', 'gem_red_topaz') and random() < 0.25) then
      v_gp := 0; v_xp := case n.node when 'gem_opal' then 190 when 'gem_jade' then 250 when 'gem_red_topaz' then 315 else 0 end;   -- 3.8 / 5 / 6.3 XP x50
      v_extra := coalesce(v_extra, '{}'::jsonb) || jsonb_build_object('fail', true);
    end if;
  end if;
  insert into public.skill_spawns (user_id, game_id, node, skill, gp, xp, extra, expires_at)
    values (v_uid, p_game, n.node, n.skill, v_gp, v_xp, v_extra, now() + make_interval(secs => v_ms / 1000)) returning * into s;
  return jsonb_build_object('id', s.id, 'node', s.node, 'size', v_extra->'size', 'ms', v_ms);
end $$;

drop function if exists public.skill_claim(bigint);
create function public.skill_claim(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); s public.skill_spawns; v_gp int; v_before bigint; v_pet text; v_odds numeric;
begin
  if v_uid is null then return jsonb_build_object('gp', 0); end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where id = p_id and user_id = v_uid for update;
  if s.id is null or s.node = 'none' or s.claimed_at is not null or now() > s.expires_at + interval '2 seconds'
     or now() < s.created_at + interval '800 milliseconds' then return jsonb_build_object('gp', 0); end if;
  v_gp := least(s.gp, greatest(0, 25000 - public.skill_today(v_uid)))::int;
  select coalesce(sum(xp), 0) into v_before from public.skill_spawns where user_id = v_uid and skill = s.skill and claimed_at is not null;
  update public.skill_spawns set claimed_at = now() where id = s.id;
  if v_gp > 0 then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      values (v_uid, v_gp, 'skilling', s.game_id, initcap(coalesce(s.extra->>'item', case s.node when 'star' then 'Stardust' else s.node end)));
  end if;
  -- the skill's pet, very rarely (a star's more likely: it's a lot of mining)
  v_pet := case s.skill when 'woodcutting' then 'beaver' when 'mining' then 'rock_golem' when 'fishing' then 'heron' when 'hunter' then 'baby_chinchompa' when 'thieving' then 'rocky' when 'runecraft' then 'rift_guardian' when 'firemaking' then 'phoenix' end;
  v_odds := case when s.node = 'star' then 1.0 / 500 else 1.0 / 2500 end;
  if v_pet is not null and random() < v_odds and not exists (select 1 from public.skill_pets where user_id = v_uid and pet = v_pet) then
    insert into public.skill_pets (user_id, pet, game_id) values (v_uid, v_pet, s.game_id);
  else v_pet := null; end if;
  return jsonb_build_object('gp', v_gp, 'xp', s.xp, 'skill', s.skill, 'node', s.node, 'item', s.extra->'item', 'size', s.extra->'size',
                            'dust', s.extra->'dust', 'fail', coalesce((s.extra->>'fail')::boolean, false), 'xp_before', v_before, 'xp_after', v_before + s.xp, 'pet', v_pet);
end $$;

-- XP per skill for any number of skills
create or replace function public.skill_stats(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'xp', (select coalesce(jsonb_object_agg(skill, x), '{}'::jsonb) from (select skill, sum(xp) as x from public.skill_spawns
             where user_id = p_user and claimed_at is not null and skill is not null group by skill) q),
    'counts', (select coalesce(jsonb_object_agg(k, c), '{}'::jsonb) from (
                 select coalesce(extra->>'item', node) as k, count(*) as c from public.skill_spawns
                  where user_id = p_user and claimed_at is not null and not coalesce((extra->>'fail')::boolean, false) group by 1) x),
    'gp', (select coalesce(sum(amount), 0) from public.bank_ledger where user_id = p_user and kind = 'skilling'),
    'pets', (select coalesce(jsonb_agg(pet order by created_at), '[]'::jsonb) from public.skill_pets where user_id = p_user))
$$;

drop function if exists public.skill_hiscores();
create function public.skill_hiscores() returns table (user_id uuid, username text, avatar_url text, xp jsonb, total bigint, nodes bigint)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.avatar_url, jsonb_object_agg(q.skill, q.x), sum(q.x)::bigint, sum(q.n)::bigint
    from (select user_id, skill, sum(xp) as x, count(*) as n from public.skill_spawns where claimed_at is not null and skill is not null group by 1, 2) q
    join public.profiles p on p.id = q.user_id
   group by p.id, p.username, p.avatar_url
   order by 5 desc limit 200
$$;

-- ── skill capes need a 99 ──
create or replace function public.cape_skill(p_item text) returns text language sql immutable as $$
  select case regexp_replace(p_item, '-(cape|hood)(-t)?$', '')
    when 'woodcutting' then 'woodcutting' when 'mining' then 'mining' when 'fishing' then 'fishing' when 'hunter' then 'hunter'
    when 'thieving' then 'thieving' when 'runecraft' then 'runecraft' when 'herblore' then 'herblore' when 'smithing' then 'smithing'
    when 'cooking' then 'cooking' when 'prayer' then 'prayer' when 'crafting' then 'crafting' when 'firemaking' then 'firemaking'
    when 'fletching' then 'fletching' when 'construct' then 'construction' end
  where p_item ~ '-(cape|hood)(-t)?$' $$;

create or replace function public.cape_needs_99() returns trigger
language plpgsql security definer set search_path = public as $$
declare sk text := public.cape_skill(new.item_id); x bigint;
begin
  if new.how <> 'bought' or sk is null then return new; end if;
  select coalesce(sum(xp), 0) into x from skill_spawns where user_id = new.user_id and skill = sk and claimed_at is not null;
  if x < 13034431 then raise exception 'You need 99 % to buy that. Train it by skilling while you watch games.', initcap(sk); end if;
  return new;
end $$;
drop trigger if exists owned_items_cape_99 on public.owned_items;
create trigger owned_items_cape_99 before insert on public.owned_items for each row execute function public.cape_needs_99();

revoke execute on function public.skill_nodes(), public.cape_needs_99() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;
grant execute on function public.skill_stats(uuid), public.skill_hiscores(), public.cape_skill(text) to anon, authenticated;


-- ───────────────────────────── pets on the podium (patch 036) ─────────────────────────────
alter table public.characters add column if not exists pet text;

create or replace function public.set_pet(p_pet text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  if p_pet is not null and not exists (select 1 from public.skill_pets where user_id = auth.uid() and pet = p_pet) then
    raise exception 'You don''t have that pet yet';
  end if;
  -- not a new row: the first save of a character is free, and a row made here would make it look like a change
  update public.characters set pet = p_pet, updated_at = now() where user_id = auth.uid();
  if not found then raise exception 'Save your character first'; end if;
end $$;

revoke execute on function public.set_pet(text) from public, anon;
grant execute on function public.set_pet(text) to authenticated;


-- ───────────────────────────── capes drop, skillcapes at 99 (patch 037) ─────────────────────────────
-- the skill a cape or hood belongs to, for the 14 watcher skills (null for the rest)
create or replace function public.cape_skill(p_item text) returns text language sql immutable as $$
  select case regexp_replace(p_item, '-(cape|hood)(-t)?$', '')
    when 'woodcutting' then 'woodcutting' when 'mining' then 'mining' when 'fishing' then 'fishing' when 'hunter' then 'hunter'
    when 'thieving' then 'thieving' when 'runecraft' then 'runecraft' when 'herblore' then 'herblore' when 'smithing' then 'smithing'
    when 'cooking' then 'cooking' when 'prayer' then 'prayer' when 'crafting' then 'crafting' when 'firemaking' then 'firemaking'
    when 'fletching' then 'fletching' when 'construct' then 'construction' end
  where p_item ~ '-(cape|hood)(-t)?$' $$;
-- the item ids for a skill's cape and hood (Construction's are 'construct-', as the game names them "Construct. cape")
create or replace function public.cape_items(p_skill text) returns text[] language sql immutable as $$
  select array[s || '-cape', s || '-hood'] from (select case p_skill when 'construction' then 'construct' else p_skill end as s) x $$;

drop trigger if exists owned_items_cape_99 on public.owned_items;
drop function if exists public.cape_needs_99();

-- every skillcape and hood, and the Music and Achievement diary ones: earned, not sold
update public.store_items set kind = 'earned', price = null, sell = null, updated_at = now()
 where id ~ '^(agility|attack|construct|cooking|crafting|defence|farming|firemaking|fishing|fletching|herblore|hitpoints|hunter|magic|mining|prayer|ranging|runecraft|sailing|slayer|smithing|strength|thieving|woodcutting|music|achievement-diary)-(cape|hood)$';

-- give a player a skill's cape and hood (once); returns how many were new
create or replace function public.cape_award(p_user uuid, p_skill text) returns int
language plpgsql security definer set search_path = public as $$
declare it text; n int := 0;
begin
  foreach it in array public.cape_items(p_skill) loop
    if not exists (select 1 from public.store_items where id = it) then continue; end if;
    insert into public.collection_log (user_id, item_id, game_id, source) values (p_user, it, null, 'skill99') on conflict do nothing;
    if found then n := n + 1; end if;
    insert into public.owned_items (user_id, item_id, how, paid) values (p_user, it, 'earned', 0)
      on conflict (user_id, item_id) do update set how = 'earned', paid = 0;
  end loop;
  return n;
end $$;
revoke execute on function public.cape_award(uuid, text) from public, anon, authenticated;

-- a claim that takes a skill to 99 drops its cape
create or replace function public.skill_spawns_cape() returns trigger
language plpgsql security definer set search_path = public as $$
declare x bigint;
begin
  if new.claimed_at is null or old.claimed_at is not null or new.skill is null or new.user_id is null then return new; end if;
  select coalesce(sum(xp), 0) into x from public.skill_spawns where user_id = new.user_id and skill = new.skill and claimed_at is not null;
  if x >= 13034431 then perform public.cape_award(new.user_id, new.skill); end if;
  return new;
end $$;
drop trigger if exists skill_spawns_cape on public.skill_spawns;
create trigger skill_spawns_cape after update of claimed_at on public.skill_spawns
  for each row execute function public.skill_spawns_cape();

-- capes and hoods already bought: refund what was paid, take them off, then drop the skill ones for anyone with the 99
do $$
declare r record;
begin
  for r in select o.user_id, o.item_id, o.paid, s.name from public.owned_items o join public.store_items s on s.id = o.item_id
            where o.how = 'bought' and s.kind = 'earned' and o.item_id ~ '-(cape|hood)$' loop
    if r.paid > 0 then
      insert into public.bank_ledger (user_id, amount, kind, note) values (r.user_id, r.paid, 'refund', r.name || ' (capes are drops now, not sold)');
    end if;
    delete from public.owned_items where user_id = r.user_id and item_id = r.item_id;
    update public.characters c set equipped = (select coalesce(jsonb_object_agg(k, v), '{}') from jsonb_each(c.equipped) e(k, v) where v #>> '{}' <> r.item_id),
           looks = c.looks - r.item_id
     where c.user_id = r.user_id;
  end loop;
  for r in select user_id, skill from public.skill_spawns where claimed_at is not null and skill is not null
            group by user_id, skill having sum(xp) >= 13034431 loop
    perform public.cape_award(r.user_id, r.skill);
  end loop;
end $$;


-- ───────────────────────────── Combat Achievement slayer helmets, sell-back cap (patch 038) ─────────────────────────────
update public.store_items s set price = v.p, sell = (v.p * 0.6)::bigint, updated_at = now()
  from (values ('tztok-slayer-helmet', 5000000::bigint), ('vampyric-slayer-helmet', 10000000), ('tzkal-slayer-helmet', 30000000)) v(id, p)
 where s.id = v.id;

-- Selling back pays 60% of the shelf price, but never more than 60% of what you paid: a price going up (like these
-- helmets) can't be turned into a profit by selling something bought cheap.
create or replace function public.sell_item(p_item text) returns void language plpgsql security definer set search_path = public as $$
declare it public.store_items; v_sell bigint; v_paid bigint;
begin
  select * into it from public.store_items where id = p_item;
  select paid into v_paid from public.owned_items where user_id = auth.uid() and item_id = p_item and how = 'bought';
  if not found then raise exception 'You can only sell things you bought'; end if;
  v_sell := coalesce(it.sell, 0);
  if v_paid > 0 then v_sell := least(v_sell, floor(v_paid * 0.6)::bigint); end if;
  delete from public.owned_items where user_id = auth.uid() and item_id = p_item;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), v_sell, 'sale', it.name);
  -- take it (or any look of it) off
  update public.characters c set equipped = (select coalesce(jsonb_object_agg(k, v), '{}') from jsonb_each(c.equipped) e(k, v)
           where v #>> '{}' <> p_item and v #>> '{}' not in (select id from public.store_items where base = p_item)),
         looks = c.looks - p_item, updated_at = now()
   where c.user_id = auth.uid();
end $$;


-- ───────────────────────────── Chaos Fanatic clue reworded (patch 039) ─────────────────────────────
-- Patch 039: "This boss lurks west of the Lava Maze" also fits the King Black Dragon (Dec 6 2026). The KBD's lair is
-- reached from the Lava Maze Dungeon's western entrance, which the wiki puts west of the Lava Maze in level 42
-- Wilderness, the same spot as the Chaos Fanatic. The Fanatic stands on the surface; the KBD is underground.
-- (First wording named his "chaotic clouds": far too easy, Jeff. This one only rules the dragon out.)
update public.clues
   set clue = 'This boss lurks out in the open, west of the Lava Maze.'
 where id = 'what-boss-am-i:de76394e80';


-- ───────────────────────────── daily disputes in the changes log (patch 040) ─────────────────────────────
create or replace function public.admin_daily_rule(p_user uuid, p_day date, p_col int, p_row int, p_accept boolean, p_add boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays; r daily_runs; extra bigint := 0;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into p from daily_plays where user_id = p_user and day = p_day and col = p_col and row = p_row and disputed = 'open' for update;
  if not found then raise exception 'No open dispute there'; end if;
  if p_accept then
    update daily_plays set result = 'right', delta = -p.delta, disputed = 'accepted'
     where user_id = p_user and day = p_day and col = p_col and row = p_row;
    select * into r from daily_runs where user_id = p_user and day = p_day for update;
    update daily_runs set score = score - 2 * p.delta, n_right = n_right + 1, n_wrong = n_wrong - 1 where user_id = p_user and day = p_day;
    if r.paid is not null then
      extra := greatest(0, public.daily_score_bonus(r.score - 2 * p.delta) - coalesce((r.paid ->> 'score')::bigint, 0));
      if extra > 0 then
        insert into bank_ledger (user_id, amount, kind, note) values (p_user, extra, 'daily', 'Daily board: score bonus (answer accepted)');
        update daily_runs set paid = paid || jsonb_build_object('score', (r.paid ->> 'score')::bigint + extra) where user_id = p_user and day = p_day;
      end if;
    end if;
    if p_add and p.given is not null then
      update clues set accept = accept || p.given where id = p.clue_id and not (p.given = any(accept));
    end if;
  else
    update daily_plays set disputed = 'rejected' where user_id = p_user and day = p_day and col = p_col and row = p_row;
  end if;
  insert into admin_audit (action, user_id, details, note)
  values ('daily_dispute', p_user, jsonb_build_object('day', p_day, 'col', p_col, 'row', p_row, 'given', p.given, 'clue_id', p.clue_id,
            'added', p_accept and p_add, 'score', case when p_accept then -2 * p.delta else 0 end,
            'money', case when extra > 0 then jsonb_build_object(p_user::text, extra) else '{}'::jsonb end),
          case when p_accept then 'Daily answer accepted' else 'Daily answer refused' end);
end $$;

-- the rulings already in the log: score from the play, bank from the bonus line written in the same moment
update admin_audit a
   set details = a.details || jsonb_build_object(
         'score', case when a.note = 'Daily answer accepted' then coalesce((
             select 2 * dp.delta from daily_plays dp
              where dp.user_id = a.user_id and dp.day = (a.details ->> 'day')::date
                and dp.col = (a.details ->> 'col')::int and dp.row = (a.details ->> 'row')::int and dp.disputed = 'accepted'), 0) else 0 end,
         'money', coalesce((
             select jsonb_build_object(a.user_id::text, sum(l.amount)) from bank_ledger l
              where l.user_id = a.user_id and l.kind = 'daily' and l.note = 'Daily board: score bonus (answer accepted)'
                and l.created_at between a.created_at - interval '5 seconds' and a.created_at + interval '5 seconds'
             having sum(l.amount) > 0), '{}'::jsonb))
 where a.action = 'daily_dispute' and not (a.details ? 'score');


-- ───────────────────────────── no repeat clues to players (patch 041) ─────────────────────────────
create table if not exists public.player_seen (
  user_id uuid not null references public.profiles(id) on delete cascade,
  clue_id text not null references public.clues(id) on delete cascade,
  seen_at timestamptz not null default now(),
  primary key (user_id, clue_id)
);
create index if not exists player_seen_clue_idx on public.player_seen (clue_id);
alter table public.player_seen enable row level security;
revoke all on public.player_seen from anon, authenticated;

-- a clue opened in a game: everyone seated has seen it; a Final judged: that player has (test games don't count)
create or replace function public.player_seen_from_event() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.clue_id is null or not exists (select 1 from clues where id = new.clue_id)
     or exists (select 1 from games where id = new.game_id and is_test) then return new; end if;
  if new.kind = 'pick' then
    insert into player_seen (user_id, clue_id)
    select user_id, new.clue_id from game_players where game_id = new.game_id and seat is not null on conflict do nothing;
  elsif new.kind = 'final_judge' and new.user_id is not null then
    insert into player_seen (user_id, clue_id) values (new.user_id, new.clue_id) on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists game_events_player_seen on public.game_events;
create trigger game_events_player_seen after insert on public.game_events for each row execute function public.player_seen_from_event();

create or replace function public.player_seen_from_daily() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from clues where id = new.clue_id) then
    insert into player_seen (user_id, clue_id) values (new.user_id, new.clue_id) on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists daily_plays_player_seen on public.daily_plays;
create trigger daily_plays_player_seen after insert on public.daily_plays for each row execute function public.player_seen_from_daily();

-- everything already played
insert into player_seen (user_id, clue_id, seen_at)
select gp.user_id, e.clue_id, min(e.created_at) from game_events e
  join games g on g.id = e.game_id and not g.is_test
  join game_players gp on gp.game_id = e.game_id and gp.seat is not null
  join clues c on c.id = e.clue_id
 where e.kind = 'pick' group by 1, 2
on conflict do nothing;
insert into player_seen (user_id, clue_id, seen_at)
select e.user_id, e.clue_id, min(e.created_at) from game_events e
  join games g on g.id = e.game_id and not g.is_test join clues c on c.id = e.clue_id
 where e.kind = 'final_judge' and e.user_id is not null group by 1, 2
on conflict do nothing;
insert into player_seen (user_id, clue_id, seen_at)
select d.user_id, d.clue_id, min(coalesce(d.served_at, now())) from daily_plays d join clues c on c.id = d.clue_id group by 1, 2
on conflict do nothing;

-- for a host building a board: every clue any of these players has seen, as one array
create or replace function public.players_seen(p_users uuid[]) returns text[]
language sql stable security definer set search_path = public as $$
  select case when public.is_host() then coalesce(array_agg(distinct clue_id), '{}') end from player_seen where user_id = any(p_users) $$;
revoke execute on function public.players_seen(uuid[]) from public, anon;
grant execute on function public.players_seen(uuid[]) to authenticated;

-- House boards: unseen by the table first
create or replace function public.house_board(p_game uuid) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare vals bigint[] := array[200000, 400000, 600000, 800000, 1000000]; used text[] := '{}'; ans text[] := '{}'; cats text[] := '{}';
  cells jsonb := '[]'; c_ids text[]; c_ans text[]; cat text; v bigint; pick record; ok boolean; fin text;
  who uuid[] := array(select user_id from game_players where game_id = p_game and seat is not null);   -- the table
  no_final text[] := array['Name That Track', 'Anagrams', 'Abbreviations', 'Abbrev. & Slang', 'Fairy Rings', 'Rhyme Time', 'Before & After'];
begin
  for cat in select category from clues where active and media is null and category not in ('Name That Track', 'Fairy Rings')
             group by category order by random() loop
    exit when coalesce(array_length(cats, 1), 0) = 6;
    c_ids := '{}'; c_ans := '{}'; ok := true;
    foreach v in array vals loop
      select id, answer into pick from clues c
       where c.category = cat and c.active and c.media is null and c.slots -> 'r1' @> to_jsonb(v)
         and not (c.id = any(c_ids)) and not (lower(c.answer) = any(ans || c_ans))
       order by exists (select 1 from player_seen ps where ps.clue_id = c.id and ps.user_id = any(who)),   -- unseen by the table first
                c.served_count + random() * 3 limit 1;                       -- then less-served clues
      if not found then ok := false; exit; end if;
      c_ids := c_ids || pick.id; c_ans := c_ans || lower(pick.answer);
    end loop;
    continue when not ok;
    cats := cats || cat; cells := cells || jsonb_build_array(to_jsonb(c_ids)); used := used || c_ids; ans := ans || c_ans;
  end loop;
  if coalesce(array_length(cats, 1), 0) < 6 then raise exception 'Not enough clues for a House board'; end if;
  select id into fin from clues c
   where c.active and c.media is null and not (c.category = any(no_final || cats)) and jsonb_array_length(coalesce(c.slots -> 'r2', '[]')) > 0
     and c.pct between 0.45 and 0.9 and not (lower(c.answer) = any(ans))
   order by exists (select 1 from player_seen ps where ps.clue_id = c.id and ps.user_id = any(who)), c.served_count + random() * 3 limit 1;
  return jsonb_build_object('board', jsonb_build_object('round1', jsonb_build_object('categories', to_jsonb(cats), 'cells', cells), 'final', fin),
    'dd', jsonb_build_object('round1', jsonb_build_array(jsonb_build_array(floor(random() * 6)::int, 1 + floor(random() * 4)::int))));
end $$;
revoke execute on function public.house_board(uuid) from public, anon, authenticated;

-- the House engine, as patch 030 wrote it, building the board for the seated players
create or replace function public.house_step_engine(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare g games; st jsonb; n int; act int[]; s jsonb; pick jsonb; b record; pl game_players; col int; rw int; w bigint; x record; rev jsonb; c clues; ok boolean; fin_id text;
begin
  if not pg_try_advisory_xact_lock(hashtext('house'), hashtext(p_game::text)) then return; end if;   -- someone else is stepping it
  select * into g from games where id = p_game for update;
  if not found or not g.house or g.status in ('done', 'abandoned') then return; end if;
  st := g.public_state;
  -- nobody has had it open for 10 minutes: abandon
  if (st -> 'house' ->> 'at') is not null and (st -> 'house' ->> 'at')::timestamptz < clock_timestamp() - interval '10 minutes' then
    update games set status = 'abandoned', public_state = st - 'house' where id = g.id; return;
  end if;
  st := jsonb_set(st, '{house}', coalesce(st -> 'house', '{}') || jsonb_build_object('at', public.house_ms(0)));

  if g.status = 'lobby' then
    select count(*) into n from game_players where game_id = g.id and seat is not null;
    if n < 3 then
      if (st -> 'house' ->> 'until') is not null then
        st := jsonb_set(st, '{house}', (st -> 'house') - 'until') || jsonb_build_object('timer', null);
        update games set public_state = st where id = g.id;
      else perform public.house_touch(g.id, st, g.public_state); end if;
      return;
    end if;
    if (st -> 'house' ->> 'until') is null and n < 4 then
      st := public.house_until(st, 30000) || jsonb_build_object('timer', public.house_timer('lobby', 30000));
      update games set public_state = st where id = g.id; return;
    end if;
    if n < 4 and not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    -- start: the board, then the first-pick spin
    s := public.house_board(g.id);   -- patch 041: around what the seated players have seen
    insert into game_secrets (game_id, board, daily_doubles) values (g.id, s -> 'board', s -> 'dd')
      on conflict (game_id) do update set board = excluded.board, daily_doubles = excluded.daily_doubles;
    delete from game_players where game_id = g.id and seat is null;
    act := public.house_active(g.id);
    st := st || jsonb_build_object('phase', 'spin', 'round', 1, 'categories', s -> 'board' -> 'round1' -> 'categories',
      'values', '[200000, 400000, 600000, 800000, 1000000]'::jsonb, 'taken', '[[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false],[false,false,false,false,false]]'::jsonb,
      'control_seat', null, 'clue', null, 'armed_seq', 0, 'timer', null,
      'spin', jsonb_build_object('id', 'h' || floor(random() * 1e9)::bigint, 'seats', to_jsonb(act), 'winner', act[1 + floor(random() * array_length(act, 1))::int]));
    st := public.house_until(st, 9000);
    update games set status = 'round1', started_at = now(), public_state = st where id = g.id; return;
  end if;

  act := public.house_active(g.id);
  if coalesce(array_length(act, 1), 0) <= 1 then perform public.house_finish(g, st); return; end if;   -- everyone else left

  case st ->> 'phase'
  when 'spin' then
    if not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    st := st || jsonb_build_object('phase', 'board', 'control_seat', (st -> 'spin' ->> 'winner')::int, 'timer', public.house_timer('pick', 20000));
    st := public.house_until(st, 20000);
    update games set public_state = st where id = g.id;

  when 'board' then
    -- the player in control left: the leader picks
    if not ((st ->> 'control_seat')::int = any(act)) then
      select seat into n from game_players where game_id = g.id and seat is not null and resigned_at is null order by score desc, seat limit 1;
      st := st || jsonb_build_object('control_seat', n);
      update games set public_state = st where id = g.id; g.public_state := st;
    end if;
    pick := g.board_pick;
    if pick is not null and (pick ->> 'seat')::int = (st ->> 'control_seat')::int then
      perform public.house_open(g, st, (pick ->> 'col')::int, (pick ->> 'row')::int);
    elsif public.house_due(st) then        -- out of time: the House picks the lowest open square in a random column
      select c2.ord - 1, r2.ord - 1 into col, rw
        from jsonb_array_elements(st -> 'taken') with ordinality c2(v, ord), jsonb_array_elements(c2.v) with ordinality r2(t, ord)
       where r2.t = 'false' order by r2.ord, random() limit 1;
      perform public.house_open(g, st, col, rw);
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'dd' then
    select * into pl from game_players where game_id = g.id and seat = (st ->> 'control_seat')::int;
    if pl.dd_wager is null and not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    w := coalesce(pl.dd_wager, 0);
    select * into c from clues where id = st -> 'clue' ->> 'id';
    insert into game_events (game_id, kind, clue_id, user_id, data) values (g.id, 'dd_wager', c.id, pl.user_id, jsonb_build_object('wager', w, 'score_before', pl.score, 'round', 1));
    st := st || jsonb_build_object('phase', 'clue', 'timer', public.house_timer('answer', 20000),
                                   'clue', (st -> 'clue') || jsonb_build_object('wager', w, 'text', c.clue));
    st := public.house_until(st, 20000);
    update games set public_state = st where id = g.id;

  when 'clue' then
    if (st -> 'clue' ->> 'dd')::boolean then                                         -- Daily Double: waiting for the typed answer
      select * into pl from game_players where game_id = g.id and seat = (st ->> 'control_seat')::int;
      if pl.answer_tag = (st -> 'clue' ->> 'id') || ':dd' then perform public.house_judge(g, st, pl.seat, pl.answer_text);
      elsif public.house_due(st) then perform public.house_judge(g, st, pl.seat, null);
      else perform public.house_touch(g.id, st, g.public_state); end if;
      return;
    end if;
    if coalesce((st ->> 'armed_seq')::int, 0) = 0 then                               -- reading: open the buzzers when it's time
      if public.house_due(st) then perform public.house_arm(g, st); else perform public.house_touch(g.id, st, g.public_state); end if;
      return;
    end if;
    -- buzzers open: the fastest reaction among buzzes in the first 450 ms wins
    select min(bz.created_at) as first_at into b from buzzes bz join game_players gp on gp.game_id = bz.game_id and gp.user_id = bz.user_id
     where bz.game_id = g.id and bz.clue_seq = (st ->> 'armed_seq')::int and gp.resigned_at is null
       and not (to_jsonb(gp.seat::int) <@ coalesce(st -> 'clue' -> 'locked', '[]'));
    if b.first_at is not null and clock_timestamp() >= b.first_at + interval '450 milliseconds' then
      select gp.seat, bz.reaction_ms, gp.user_id into x from buzzes bz join game_players gp on gp.game_id = bz.game_id and gp.user_id = bz.user_id
       where bz.game_id = g.id and bz.clue_seq = (st ->> 'armed_seq')::int and gp.resigned_at is null
         and not (to_jsonb(gp.seat::int) <@ coalesce(st -> 'clue' -> 'locked', '[]')) and bz.created_at <= b.first_at + interval '450 milliseconds'
       order by bz.reaction_ms, bz.created_at limit 1;
      update game_players gp set buzz_count = buzz_count + 1 from buzzes bz
       where bz.game_id = g.id and bz.clue_seq = (st ->> 'armed_seq')::int and gp.game_id = g.id and gp.user_id = bz.user_id;
      update game_players set best_reaction_ms = least(coalesce(best_reaction_ms, 99999), x.reaction_ms), answer_text = null, answer_tag = null
       where game_id = g.id and seat = x.seat;
      insert into game_events (game_id, kind, clue_id, user_id, data) values (g.id, 'buzz', st -> 'clue' ->> 'id', x.user_id, jsonb_build_object('reaction_ms', x.reaction_ms));
      st := st || jsonb_build_object('phase', 'answer', 'armed_seq', 0, 'timer', public.house_timer('answer', 15000),
                                     'clue', (st -> 'clue') || jsonb_build_object('buzz_seat', x.seat, 'reaction', x.reaction_ms, 'said', null));
      st := public.house_until(st, 15000);
      update games set public_state = st where id = g.id;
    elsif public.house_due(st) and b.first_at is null then
      perform public.house_reveal(g, st, true);
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'answer' then
    select * into pl from game_players where game_id = g.id and seat = (st -> 'clue' ->> 'buzz_seat')::int;
    if pl.answer_tag = (st -> 'clue' ->> 'id') || ':' || coalesce(st ->> 'armed_seq_last', '0') then perform public.house_judge(g, st, pl.seat, pl.answer_text);
    elsif public.house_due(st) or pl.resigned_at is not null then perform public.house_judge(g, st, pl.seat, null);
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'reveal' then
    if public.house_due(st) then perform public.house_next(g, st); else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'final_category' then
    if public.house_due(st) or not exists (select 1 from game_players where game_id = g.id and seat::int in (select jsonb_array_elements_text(st -> 'final' -> 'eligible')::int)
                                                                       and resigned_at is null and final_wager is null) then
      update game_players set final_wager = 0 where game_id = g.id and final_wager is null and seat is not null;
      select c2.clue into fin_id from game_secrets s2 join clues c2 on c2.id = s2.board ->> 'final' where s2.game_id = g.id;
      st := st || jsonb_build_object('phase', 'final_clue', 'timer', public.house_timer('final', 30000), 'final', (st -> 'final') || jsonb_build_object('text', fin_id));
      st := public.house_until(st, 30500);
      update games set public_state = st where id = g.id;
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'final_clue' then
    if public.house_due(st) then
      select coalesce(jsonb_agg(seat order by score, seat desc), '[]') into rev from game_players
       where game_id = g.id and seat is not null and resigned_at is null and seat::int in (select jsonb_array_elements_text(st -> 'final' -> 'eligible')::int);
      st := st || jsonb_build_object('phase', 'final_reveal', 'timer', null, 'final', (st -> 'final') || jsonb_build_object('locked', true, 'order', rev, 'reveal', '[]'::jsonb, 'answer', null));
      st := public.house_until(st, 2500);
      update games set public_state = st where id = g.id;
    else perform public.house_touch(g.id, st, g.public_state); end if;

  when 'final_reveal' then
    if not public.house_due(st) then perform public.house_touch(g.id, st, g.public_state); return; end if;
    rev := coalesce(st -> 'final' -> 'reveal', '[]');
    -- next player in the order who hasn't been revealed
    select (o.v)::int into n from jsonb_array_elements_text(st -> 'final' -> 'order') with ordinality o(v, ord)
     where not exists (select 1 from jsonb_array_elements(rev) r where (r ->> 'seat')::int = (o.v)::int) order by o.ord limit 1;
    if n is null then perform public.house_finish(g, st); return; end if;
    select * into pl from game_players where game_id = g.id and seat = n;
    select c2.* into c from game_secrets s2 join clues c2 on c2.id = s2.board ->> 'final' where s2.game_id = g.id;
    ok := coalesce(btrim(pl.final_answer), '') <> '' and public.judge_answer(pl.final_answer, c.answer, coalesce(c.accept, '{}'),
            array(select jsonb_array_elements_text(public.daily_near(c.id))));
    w := coalesce(pl.final_wager, 0);
    update game_players set score = score + case when ok then w else -w end, final_correct = ok,
           correct_count = correct_count + ok::int, wrong_count = wrong_count + (not ok)::int where game_id = g.id and seat = n;
    insert into game_events (game_id, kind, clue_id, user_id, data) values (g.id, 'final_judge', c.id, pl.user_id, jsonb_build_object('right', ok, 'wager', w));
    rev := rev || jsonb_build_array(jsonb_build_object('seat', n, 'answer', pl.final_answer, 'drawing', null, 'wager', w, 'correct', ok));
    st := st || jsonb_build_object('last', public.house_last(st, case when ok then 'right' else 'wrong' end),
      'final', (st -> 'final') || jsonb_build_object('reveal', rev, 'judged', coalesce(st -> 'final' -> 'judged', '{}') || jsonb_build_object(n::text, ok))
               || case when ok or jsonb_array_length(rev) = jsonb_array_length(st -> 'final' -> 'order') or (st -> 'final' ->> 'answer') is not null
                       then jsonb_build_object('answer', c.answer, 'also', public.daily_also(c.host_notes)) else '{}'::jsonb end);
    st := public.house_until(st, 4000);
    update games set public_state = st where id = g.id;
  else
    perform public.house_touch(g.id, st, g.public_state);
  end case;
end $$;
revoke execute on function public.house_step_engine(uuid) from public, anon, authenticated;


-- ───────────────────────────── undo a teach (patch 042) ─────────────────────────────
create or replace function public.admin_undo_teach(p_audit bigint) returns text
language plpgsql security definer set search_path = public as $$
declare a admin_audit; v_given text; v_clue text;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into a from admin_audit where id = p_audit and action = 'daily_dispute' for update;
  if not found or not coalesce((a.details ->> 'added')::boolean, false) then raise exception 'That ruling didn''t teach anything'; end if;
  if coalesce((a.details ->> 'untaught')::boolean, false) then raise exception 'Already undone'; end if;
  v_given := a.details ->> 'given'; v_clue := a.details ->> 'clue_id';
  update clues set accept = array_remove(accept, v_given) where id = v_clue;
  update admin_audit set details = details || '{"untaught": true}' where id = p_audit;
  insert into admin_audit (action, user_id, details, note)
  values ('undo_teach', a.user_id, jsonb_build_object('clue_id', v_clue, 'given', v_given, 'ruling', p_audit), 'Taught answer removed');
  return v_given;
end $$;
revoke execute on function public.admin_undo_teach(bigint) from public, anon;
grant execute on function public.admin_undo_teach(bigint) to authenticated;

-- ───── Only the admin deletes games (patch 043) ─────
create or replace function public.delete_game(p_game uuid, p_forget_clues boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare v_host uuid; v_test boolean; v_used text[];
begin
  if not public.is_admin() then raise exception 'Only the admin can delete games'; end if;
  if not exists (select 1 from public.games where id = p_game) then raise exception 'No such game'; end if;
  select host_id, is_test into v_host, v_test from public.games where id = p_game;
  if p_forget_clues and not v_test then
    select array_agg(distinct clue_id) into v_used
      from public.game_events where game_id = p_game and clue_id is not null and kind in ('pick', 'final_judge');
    if v_used is not null then
      update public.clues set served_count = greatest(served_count - 1, 0) where id = any(v_used);
      if v_host is not null then delete from public.host_seen where host_id = v_host and clue_id = any(v_used); end if;
      delete from public.player_seen ps using public.game_players gp      -- patch 041: the players' seen list too
        where gp.game_id = p_game and ps.user_id = gp.user_id and ps.clue_id = any(v_used);
    end if;
  end if;
  delete from public.games where id = p_game;
end $$;

-- ───── Reset a daily board, ban players (patch 044) ─────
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
