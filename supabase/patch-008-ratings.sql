-- Patch 008: ratings. Players and clues share one scale, shown as six tiers named after the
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
-- Safe to run twice.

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
