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
