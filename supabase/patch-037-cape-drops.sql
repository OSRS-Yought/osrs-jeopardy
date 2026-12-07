-- Patch 037: skillcapes drop at 99 (Dec 6 2026, Jeff: "capes shouldn't be there at all, they drop like a collection log on 99").
-- Run after patch 036.
--  * Every cape of accomplishment leaves the Store (kind 'earned', no price): all 24 skills' capes and hoods, and the
--    Music and Achievement diary capes and hoods ("Drop all the capes, we might add a skill later"). Max and Quest point
--    capes were already earned-only.
--  * Reaching 99 in a watcher skill puts that skill's cape and hood in your collection log and your bank, like any drop.
--    Only you see it pop up (no game id, so the stream doesn't announce it, same as level-ups).
--  * Capes and hoods people already bought: the GP they paid goes back to their bank, they come off, and anyone who
--    already has 99 in that skill gets them back as a drop.
--  * Patch 035's "needs 99 to buy" check goes: there's nothing left to buy.
-- Capes nothing drops yet (Attack, Strength, Magic, Slayer..., Music, Achievement diary) stay in the game, waiting for
-- whatever gives them out later. Safe to run again: everything here is idempotent.

-- the skill a cape or hood belongs to, for the 14 watcher skills (null for the rest)
create or replace function public.cape_skill(p_item text) returns text language sql immutable as $$
  select case regexp_replace(p_item, '-(cape|hood)(-t)?$', '')
    when 'woodcutting' then 'woodcutting' when 'mining' then 'mining' when 'fishing' then 'fishing' when 'hunter' then 'hunter'
    when 'thieving' then 'thieving' when 'runecraft' then 'runecraft' when 'herblore' then 'herblore' when 'smithing' then 'smithing'
    when 'cooking' then 'cooking' when 'prayer' then 'prayer' when 'crafting' then 'crafting' when 'firemaking' then 'firemaking'
    when 'fletching' then 'fletching' when 'construct' then 'construction' end
  where p_item ~ '-(cape|hood)(-t)?$' $$;
-- the item ids for a skill's cape and hood (Construction's are 'construct-', as the game names them "Construct. cape")
create or replace function public.cape_items(p_skill text) returns text[] language sql immutable as $$
  select array[s || '-cape', s || '-hood'] from (select case p_skill when 'construction' then 'construct' else p_skill end as s) x $$;

drop trigger if exists owned_items_cape_99 on public.owned_items;
drop function if exists public.cape_needs_99();

-- every skillcape and hood, and the Music and Achievement diary ones: earned, not sold
update public.store_items set kind = 'earned', price = null, sell = null, updated_at = now()
 where id ~ '^(agility|attack|construct|cooking|crafting|defence|farming|firemaking|fishing|fletching|herblore|hitpoints|hunter|magic|mining|prayer|ranging|runecraft|sailing|slayer|smithing|strength|thieving|woodcutting|music|achievement-diary)-(cape|hood)$';

-- give a player a skill's cape and hood (once); returns how many were new
create or replace function public.cape_award(p_user uuid, p_skill text) returns int
language plpgsql security definer set search_path = public as $$
declare it text; n int := 0;
begin
  foreach it in array public.cape_items(p_skill) loop
    if not exists (select 1 from public.store_items where id = it) then continue; end if;
    insert into public.collection_log (user_id, item_id, game_id, source) values (p_user, it, null, 'skill99') on conflict do nothing;
    if found then n := n + 1; end if;
    insert into public.owned_items (user_id, item_id, how, paid) values (p_user, it, 'earned', 0)
      on conflict (user_id, item_id) do update set how = 'earned', paid = 0;
  end loop;
  return n;
end $$;
revoke execute on function public.cape_award(uuid, text) from public, anon, authenticated;

-- a claim that takes a skill to 99 drops its cape
create or replace function public.skill_spawns_cape() returns trigger
language plpgsql security definer set search_path = public as $$
declare x bigint;
begin
  if new.claimed_at is null or old.claimed_at is not null or new.skill is null or new.user_id is null then return new; end if;
  select coalesce(sum(xp), 0) into x from public.skill_spawns where user_id = new.user_id and skill = new.skill and claimed_at is not null;
  if x >= 13034431 then perform public.cape_award(new.user_id, new.skill); end if;
  return new;
end $$;
drop trigger if exists skill_spawns_cape on public.skill_spawns;
create trigger skill_spawns_cape after update of claimed_at on public.skill_spawns
  for each row execute function public.skill_spawns_cape();

-- capes and hoods already bought: refund what was paid, take them off, then drop the skill ones for anyone with the 99
do $$
declare r record;
begin
  for r in select o.user_id, o.item_id, o.paid, s.name from public.owned_items o join public.store_items s on s.id = o.item_id
            where o.how = 'bought' and s.kind = 'earned' and o.item_id ~ '-(cape|hood)$' loop
    if r.paid > 0 then
      insert into public.bank_ledger (user_id, amount, kind, note) values (r.user_id, r.paid, 'refund', r.name || ' (capes are drops now, not sold)');
    end if;
    delete from public.owned_items where user_id = r.user_id and item_id = r.item_id;
    update public.characters c set equipped = (select coalesce(jsonb_object_agg(k, v), '{}') from jsonb_each(c.equipped) e(k, v) where v #>> '{}' <> r.item_id),
           looks = c.looks - r.item_id
     where c.user_id = r.user_id;
  end loop;
  for r in select user_id, skill from public.skill_spawns where claimed_at is not null and skill is not null
            group by user_id, skill having sum(xp) >= 13034431 loop
    perform public.cape_award(r.user_id, r.skill);
  end loop;
end $$;
