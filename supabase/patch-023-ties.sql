-- Patch 023: a game can end in a tie (Jeff, Dec 6).
-- A tie for first goes to a tiebreaker clue; if nobody gets it, the game ends tied: public_state.tie lists the
-- co-winners and winner_seat stays empty. Before this, a missing winner fell to the lower seat number.
-- Co-winners: unranked, each banks the winner's 100k; ranked, they share the top places' payouts evenly (and any
-- resigned players' forfeit); each counts a win on the hiscores; season points by shared place (rank, not row number);
-- holiday-season drops treat them as winners. Championships and qualifiers can't end tied (the host draws again).
-- Safe to run more than once.

create or replace function public.won_seat(ps jsonb, p_seat smallint) returns boolean language sql immutable as $$
  select coalesce(p_seat = nullif(ps->>'winner_seat', '')::smallint, false)
      or coalesce(jsonb_typeof(ps->'tie') = 'array' and ps->'tie' @> to_jsonb(p_seat), false)
$$;
grant execute on function public.won_seat(jsonb, smallint) to anon, authenticated;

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
