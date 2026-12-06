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
           row_number() over (partition by gm.id order by (gp.seat = nullif(gm.public_state->>'winner_seat', '')::smallint) desc nulls last,
                                                           (gp.resigned_at is null) desc, gp.score desc, gp.seat) as place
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
