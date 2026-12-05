-- Patch 004: delete a game and everything recorded for it.
-- Admin: any game. Host: their own game, unless it's finished (finished games feed the hiscores).
-- Players, scores, buzzes, the event log and the hidden board go with it (foreign keys cascade).
-- p_forget_clues: also un-mark the clues this game used, so the host can be served them again.
create or replace function public.delete_game(p_game uuid, p_forget_clues boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare v_host uuid; v_status text; v_test boolean; v_used text[];
begin
  select host_id, status, is_test into v_host, v_status, v_test from public.games where id = p_game;
  if v_host is null then raise exception 'No such game'; end if;
  if not (public.is_admin() or (v_host = auth.uid() and v_status <> 'done')) then
    raise exception 'Only the admin can delete a finished game';
  end if;
  if p_forget_clues and not v_test then
    select array_agg(distinct clue_id) into v_used
      from public.game_events where game_id = p_game and clue_id is not null and kind in ('pick', 'final_judge');
    if v_used is not null then
      update public.clues set served_count = greatest(served_count - 1, 0) where id = any(v_used);
      delete from public.host_seen where host_id = v_host and clue_id = any(v_used);
    end if;
  end if;
  delete from public.games where id = p_game;
end $$;
grant execute on function public.delete_game(uuid, boolean) to authenticated;

-- Admins can rename any player.
create or replace function public.admin_set_name(p_user uuid, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 32 then raise exception 'Names are 1 to 32 characters'; end if;
  update public.profiles set username = btrim(p_name) where id = p_user;
end $$;
grant execute on function public.admin_set_name(uuid, text) to authenticated;
