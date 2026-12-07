-- Patch 030: House-hosted "Play now" games (Jeff, Dec 6). Needs patches 026 (judge_answer), 027 (daily helpers), 029. Safe to run twice.
-- No human host: the database runs the game. Players press "Play now" and are seated at an open House table (up to 4 seats);
-- it starts 30 seconds after the 3rd player sits (at once with 4). One round (6 x 5 at 200k-1M, one Daily Double) and a Final.
-- Answers are typed and judged by judge_answer. It pays like an unranked game (winner 100k, others 25k, 3 paid a day).
-- Every page showing the game calls house_step(game) about once a second (and right after the player acts); it makes
-- whatever move is due and does nothing otherwise, so the game runs as long as anyone has it open.
--   pick: the player in control has 20 s to pick a square (patch 018's pick_tile), then the House picks for them;
--   clue: the buzzers open after a reading delay (daily_read_ms); 10 s to buzz; fastest reaction within 450 ms of the first buzz;
--   15 s to type; wrong re-opens the buzzers for everyone else; the answer shows for 5 s;
--   Daily Double: 15 s to wager (none: 0), 20 s to type; Final: 20 s to wager, 30 s to type, answers revealed one by one.
--   A tie for first ends as a tie. A table nobody has open for 10 minutes is abandoned.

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
