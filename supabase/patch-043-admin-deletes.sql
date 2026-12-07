-- Patch 043: only the admin deletes games (Jeff, Dec 6: hosts can't delete games any more, finished or not).
-- Same function as before with the host's exception taken out. Run in the SQL Editor; safe to run twice.

create or replace function public.delete_game(p_game uuid, p_forget_clues boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare v_host uuid; v_test boolean; v_used text[];
begin
  if not public.is_admin() then raise exception 'Only the admin can delete games'; end if;
  if not exists (select 1 from public.games where id = p_game) then raise exception 'No such game'; end if;
  select host_id, is_test into v_host, v_test from public.games where id = p_game;
  if p_forget_clues and not v_test then
    select array_agg(distinct clue_id) into v_used
      from public.game_events where game_id = p_game and clue_id is not null and kind in ('pick', 'final_judge');
    if v_used is not null then
      update public.clues set served_count = greatest(served_count - 1, 0) where id = any(v_used);
      if v_host is not null then delete from public.host_seen where host_id = v_host and clue_id = any(v_used); end if;
      delete from public.player_seen ps using public.game_players gp      -- patch 041: the players' seen list too
        where gp.game_id = p_game and ps.user_id = gp.user_id and ps.clue_id = any(v_used);
    end if;
  end if;
  delete from public.games where id = p_game;
end $$;
