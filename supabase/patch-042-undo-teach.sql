-- Patch 042: undo a teach (Dec 6 2026, Jeff taught "fork" for Vorkath's "Vork fork" by mistake). Run after patch 041.
-- admin_undo_teach(audit id): takes the wording that ruling added back off the clue's accepted answers and logs it.
-- The player's answer stays accepted (their score and bank don't change); only future judging is affected.

create or replace function public.admin_undo_teach(p_audit bigint) returns text
language plpgsql security definer set search_path = public as $$
declare a admin_audit; v_given text; v_clue text;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into a from admin_audit where id = p_audit and action = 'daily_dispute' for update;
  if not found or not coalesce((a.details ->> 'added')::boolean, false) then raise exception 'That ruling didn''t teach anything'; end if;
  if coalesce((a.details ->> 'untaught')::boolean, false) then raise exception 'Already undone'; end if;
  v_given := a.details ->> 'given'; v_clue := a.details ->> 'clue_id';
  update clues set accept = array_remove(accept, v_given) where id = v_clue;
  update admin_audit set details = details || '{"untaught": true}' where id = p_audit;
  insert into admin_audit (action, user_id, details, note)
  values ('undo_teach', a.user_id, jsonb_build_object('clue_id', v_clue, 'given', v_given, 'ruling', p_audit), 'Taught answer removed');
  return v_given;
end $$;
revoke execute on function public.admin_undo_teach(bigint) from public, anon;
grant execute on function public.admin_undo_teach(bigint) to authenticated;
