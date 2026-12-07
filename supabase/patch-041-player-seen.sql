-- Patch 041: don't repeat clues to players (Dec 6 2026, Jeff: "it SHOULD look at whether or not a player has seen it
-- ... there will be overlap at some point, it's just going to have to be okay with that"). Run after patch 040.
--  * player_seen: every clue a player has had, from games they were seated in (when the clue was opened, and the
--    Final when it was judged) and from the daily board. Filled in from everything already played, too.
--  * Hosts' boards (js/builder.js) ask players_seen() for the seated players and keep those clues off the board when
--    anything else fits; if not, a seen clue is better than no board. Players who sit down after the board was built
--    get their seen clues swapped out at Start, same categories. Hosts can now get clues they've hosted before.
--  * House boards prefer clues none of the seated players has seen, then less-served ones.
--  * The daily board is one board for everyone, so it can't be per player; what you see there counts for your games.
--  * Watching a game (play-along) doesn't count as seeing its clues.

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
