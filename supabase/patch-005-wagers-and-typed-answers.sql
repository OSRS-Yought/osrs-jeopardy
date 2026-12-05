-- Patch 005: players type their own Daily Double wagers, and can type their answer after buzzing in.
-- Run once in the Supabase SQL Editor. Safe to run again.

alter table public.game_players add column if not exists dd_wager bigint;
alter table public.game_players add column if not exists answer_text text;
alter table public.game_players add column if not exists answer_tag text;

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

-- Daily Double wagers and typed answers are said out loud on the show, so they're readable like scores.
grant select (dd_wager, answer_text, answer_tag) on public.game_players to anon, authenticated;

-- Who Drops It?: the clue is just the item name now ("Bottomless compost bucket").
update public.clues
   set clue = upper(left(m[1], 1)) || substr(m[1], 2)
  from (select id as cid, regexp_match(clue, '^This monster is the only one that drops the (.*)\.$') as m
          from public.clues where category = 'Who Drops It?') x
 where id = x.cid and x.m is not null;
