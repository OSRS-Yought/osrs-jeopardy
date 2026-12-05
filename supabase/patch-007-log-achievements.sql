-- Patch 007: achievements that come from the game log (Daily Doubles, steals, streaks, comebacks, clue writers).
-- Run once in the Supabase SQL Editor. Safe to run again.
--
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
