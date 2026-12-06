-- Patch 013: earned drops and the collection log (Jeff, Dec 5 2026).
-- Rolled live in the database as the host records answers, so a page can't fake a roll. Never in test games.
-- Nothing on the site says how anything is earned; the collection log only shows what a player has.
--
--   Steal (right after someone else was wrong on the same clue) ... a Rogue piece, 1 in 8
--   5 right in a row (10, 15...) .................................. a Pyromancer piece, 1 in 4
--   3 wrong in a row (6, 9...) .................................... a Jester, Silly jester or Clown piece, 1 in 10
--   Right answer in the Misc. category ............................ a random event outfit piece, 1 in 6
--   Finish below zero ............................................. a Mourner piece, 1 in 5
--   Win from last place going into the Final ...................... Cape of Legends
--   Host: every 2nd real game hosted .............................. the next tuxedo piece; Top hat & monocle at 20
--   In season (real calendar, Pacific time), every real game ...... the winner always gets a holiday piece,
--                                                                   everyone else seated 1 in 3
-- Always a piece the player doesn't have yet; a full set means no drop. A game that's deleted, abandoned or
-- finishes with under 10 judged answers takes its drops back. Earned items go into owned_items too, so they can be
-- worn; they can't be sold. Safe to run twice. Needs patches 010 and 012.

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
      if p.seat = v_win or public.drop_roll(1.0 / 3) then perform public.drop_award(p.user_id, new.id, 'season', null, v_season); end if;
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
