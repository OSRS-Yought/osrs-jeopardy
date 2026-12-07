-- Patch 036: pets on the podium (Dec 6 2026). Run after patch 035.
-- A player can have one of their skilling pets out. It sits on their podium on the stage, beside them on the
-- Character page and their profile, playing its own idle animation from the game. Only pets you own (skill_pets)
-- can be out; set_pet(null) puts it away. It needs a saved character (the Character page saves that first). Changing your pet is free and doesn't touch the rest of your character.

alter table public.characters add column if not exists pet text;

create or replace function public.set_pet(p_pet text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  if p_pet is not null and not exists (select 1 from public.skill_pets where user_id = auth.uid() and pet = p_pet) then
    raise exception 'You don''t have that pet yet';
  end if;
  -- not a new row: the first save of a character is free, and a row made here would make it look like a change
  update public.characters set pet = p_pet, updated_at = now() where user_id = auth.uid();
  if not found then raise exception 'Save your character first'; end if;
end $$;

revoke execute on function public.set_pet(text) from public, anon;
grant execute on function public.set_pet(text) to authenticated;
