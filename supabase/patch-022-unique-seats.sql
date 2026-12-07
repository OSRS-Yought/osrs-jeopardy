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
