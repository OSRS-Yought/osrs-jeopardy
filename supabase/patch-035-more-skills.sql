-- Patch 035: nine more watcher skills, and skill capes need a 99 (Jeff, Dec 6). Run after 031. Safe to run more than once.
-- New nodes (XP per action from the wiki, x50 like the other skills):
--   Runecraft: altars (a full inventory of 28 essence, Air 5 ... Death 10, Blood 23.8 XP each); Herblore: potions to mix
--   (Attack 25 ... Saradomin brew 180); Smithing: a bar on an anvil, hammered 3 times into a platebody (5 bars: 62.5 ... 375);
--   Cooking: raw fish on a range (Shrimps 30 ... Anglerfish 230; 1 in 5 burns, nothing for it); Prayer: bones to bury
--   (4.5 ... Superior dragon 150); Crafting: gems to cut (Opal 15 ... Onyx 167.5; opal, jade and red topaz can smash,
--   1 in 4, for 3.8 / 5 / 6.3 XP); Firemaking: logs to light (40 ... Magic 303.8); Fletching: bows to string
--   (Longbow 10 ... Magic longbow 91.5); Construction: planks into furniture (Crude wooden chair 58 ... Mahogany table 840).
-- About half the spawns are the old five skills, half the new nine. New pets: Rift guardian (Runecraft), Phoenix (Firemaking).
-- Skill capes and hoods for these 14 skills can only be bought at level 99 in that skill (13,034,431 XP), like the game.

alter table public.skill_pets drop constraint if exists skill_pets_pet_check;
alter table public.skill_pets add constraint skill_pets_pet_check
  check (pet in ('beaver', 'rock_golem', 'heron', 'baby_chinchompa', 'rocky', 'rift_guardian', 'phoenix'));

drop function if exists public.skill_nodes();
create function public.skill_nodes() returns table (node text, skill text, weight numeric, gp int, xp numeric, item text) language sql immutable as $$
  values ('tree', 'woodcutting', 4.96, 500, 25, null),
         ('oak', 'woodcutting', 3.815, 800, 37.5, null),
         ('willow', 'woodcutting', 2.67, 1200, 67.5, null),
         ('maple', 'woodcutting', 1.525, 2000, 100, null),
         ('yew', 'woodcutting', 0.765, 4000, 175, null),
         ('magic', 'woodcutting', 0.265, 8000, 250, null),
         ('copper', 'mining', 3.4, 500, 17.5, null),
         ('tin', 'mining', 3.4, 500, 17.5, null),
         ('iron', 'mining', 2.65, 900, 35, null),
         ('coal', 'mining', 1.51, 1200, 50, null),
         ('mithril', 'mining', 0.755, 2500, 80, null),
         ('adamantite', 'mining', 0.225, 4000, 95, null),
         ('runite', 'mining', 0.06, 10000, 125, null),
         ('fishing', 'fishing', 11.0, 0, 0, null),
         ('imp_baby', 'hunter', 1.25, 400, 20, 'baby impling jar'),
         ('imp_young', 'hunter', 1.25, 600, 22, 'young impling jar'),
         ('imp_gourmet', 'hunter', 1.1, 800, 24, 'gourmet impling jar'),
         ('imp_earth', 'hunter', 1.0, 1000, 27, 'earth impling jar'),
         ('imp_essence', 'hunter', 0.65, 1200, 29, 'essence impling jar'),
         ('imp_eclectic', 'hunter', 0.6, 1500, 32, 'eclectic impling jar'),
         ('imp_nature', 'hunter', 0.25, 3000, 36, 'nature impling jar'),
         ('imp_magpie', 'hunter', 0.08, 5000, 216, 'magpie impling jar'),
         ('imp_ninja', 'hunter', 0.0325, 6000, 240, 'ninja impling jar'),
         ('imp_dragon', 'hunter', 0.01, 10000, 300, 'dragon impling jar'),
         ('imp_lucky', 'hunter', 0.0025, 15000, 380, 'lucky impling jar'),
         ('stall_bakery', 'thieving', 1.9, 400, 16, 'cake'),
         ('stall_tea', 'thieving', 1.35, 400, 16, 'cup of tea'),
         ('stall_silk', 'thieving', 1.25, 700, 24, 'silk'),
         ('stall_fur', 'thieving', 0.6, 1200, 45, 'grey wolf fur'),
         ('stall_fish', 'thieving', 0.4, 1200, 42, 'raw lobster'),
         ('stall_silver', 'thieving', 0.25, 3000, 205, 'silver ore'),
         ('stall_spice', 'thieving', 0.175, 2500, 92, 'spice'),
         ('stall_gem', 'thieving', 0.075, 6000, 408, 'uncut sapphire'),
         ('rc_air', 'runecraft', 1.5, 600, 140, 'air rune'),
         ('rc_mind', 'runecraft', 1.0, 700, 154.0, 'mind rune'),
         ('rc_water', 'runecraft', 0.8, 800, 168, 'water rune'),
         ('rc_earth', 'runecraft', 0.7, 900, 182.0, 'earth rune'),
         ('rc_fire', 'runecraft', 0.6, 1000, 196, 'fire rune'),
         ('rc_body', 'runecraft', 0.3, 1200, 210.0, 'body rune'),
         ('rc_cosmic', 'runecraft', 0.2, 1800, 224, 'cosmic rune'),
         ('rc_chaos', 'runecraft', 0.15, 2200, 238.0, 'chaos rune'),
         ('rc_nature', 'runecraft', 0.1, 3000, 252, 'nature rune'),
         ('rc_law', 'runecraft', 0.07, 3500, 266.0, 'law rune'),
         ('rc_death', 'runecraft', 0.05, 5000, 280, 'death rune'),
         ('rc_blood', 'runecraft', 0.02, 9000, 666.4, 'blood rune'),
         ('herb_attack', 'herblore', 1.2, 300, 25, 'attack potion'),
         ('herb_strength', 'herblore', 0.9, 500, 50, 'strength potion'),
         ('herb_defence', 'herblore', 0.7, 600, 75, 'defence potion'),
         ('herb_prayer', 'herblore', 0.8, 1500, 87.5, 'prayer potion'),
         ('herb_super_attack', 'herblore', 0.5, 1200, 100, 'super attack'),
         ('herb_super_strength', 'herblore', 0.4, 1600, 125, 'super strength'),
         ('herb_super_restore', 'herblore', 0.3, 2500, 142.5, 'super restore'),
         ('herb_super_defence', 'herblore', 0.25, 1800, 150, 'super defence'),
         ('herb_ranging', 'herblore', 0.2, 2500, 162.5, 'ranging potion'),
         ('herb_magic', 'herblore', 0.15, 2200, 172.5, 'magic potion'),
         ('herb_sara_brew', 'herblore', 0.12, 3500, 180, 'saradomin brew'),
         ('herb_super_combat', 'herblore', 0.06, 6000, 150, 'super combat potion'),
         ('smith_bronze', 'smithing', 1.6, 400, 62.5, 'bronze platebody'),
         ('smith_iron', 'smithing', 1.2, 800, 125, 'iron platebody'),
         ('smith_steel', 'smithing', 0.9, 1200, 187.5, 'steel platebody'),
         ('smith_mithril', 'smithing', 0.6, 2000, 250, 'mithril platebody'),
         ('smith_adamant', 'smithing', 0.4, 3500, 312.5, 'adamant platebody'),
         ('smith_rune', 'smithing', 0.15, 9000, 375, 'rune platebody'),
         ('cook_shrimps', 'cooking', 1.4, 300, 30, 'cooked shrimps'),
         ('cook_sardine', 'cooking', 1.0, 400, 40, 'cooked sardine'),
         ('cook_trout', 'cooking', 1.0, 600, 70, 'cooked trout'),
         ('cook_salmon', 'cooking', 0.8, 800, 90, 'cooked salmon'),
         ('cook_lobster', 'cooking', 0.7, 1200, 120, 'cooked lobster'),
         ('cook_swordfish', 'cooking', 0.5, 1600, 140, 'cooked swordfish'),
         ('cook_monkfish', 'cooking', 0.3, 1800, 150, 'cooked monkfish'),
         ('cook_shark', 'cooking', 0.2, 3000, 210, 'cooked shark'),
         ('cook_anglerfish', 'cooking', 0.1, 5000, 230, 'cooked anglerfish'),
         ('bones_bones', 'prayer', 1.8, 100, 4.5, 'bones'),
         ('bones_big', 'prayer', 1.4, 300, 15, 'big bones'),
         ('bones_babydragon', 'prayer', 0.8, 800, 30, 'babydragon bones'),
         ('bones_dragon', 'prayer', 0.7, 2500, 72, 'dragon bones'),
         ('bones_wyvern', 'prayer', 0.3, 2500, 72, 'wyvern bones'),
         ('bones_dagannoth', 'prayer', 0.2, 4000, 125, 'dagannoth bones'),
         ('bones_superior', 'prayer', 0.08, 9000, 150, 'superior dragon bones'),
         ('gem_opal', 'crafting', 0.9, 200, 15, 'opal'),
         ('gem_jade', 'crafting', 0.8, 300, 20, 'jade'),
         ('gem_red_topaz', 'crafting', 0.7, 400, 25, 'red topaz'),
         ('gem_sapphire', 'crafting', 0.9, 600, 50, 'sapphire'),
         ('gem_emerald', 'crafting', 0.7, 900, 67.5, 'emerald'),
         ('gem_ruby', 'crafting', 0.5, 1300, 85, 'ruby'),
         ('gem_diamond', 'crafting', 0.3, 2500, 107.5, 'diamond'),
         ('gem_dragonstone', 'crafting', 0.12, 5000, 137.5, 'dragonstone'),
         ('gem_onyx', 'crafting', 0.02, 15000, 167.5, 'onyx'),
         ('fm_logs', 'firemaking', 1.8, 300, 40, 'lit logs'),
         ('fm_oak', 'firemaking', 1.4, 500, 60, 'lit oak logs'),
         ('fm_willow', 'firemaking', 1.0, 800, 90, 'lit willow logs'),
         ('fm_maple', 'firemaking', 0.6, 1300, 135, 'lit maple logs'),
         ('fm_yew', 'firemaking', 0.4, 2500, 202.5, 'lit yew logs'),
         ('fm_magic', 'firemaking', 0.15, 5000, 303.8, 'lit magic logs'),
         ('fletch_normal', 'fletching', 1.2, 200, 10, 'longbow'),
         ('fletch_oak', 'fletching', 1.0, 400, 25, 'oak longbow'),
         ('fletch_willow', 'fletching', 0.9, 700, 41.5, 'willow longbow'),
         ('fletch_maple', 'fletching', 0.6, 1100, 58.2, 'maple longbow'),
         ('fletch_yew', 'fletching', 0.4, 2000, 75, 'yew longbow'),
         ('fletch_magic', 'fletching', 0.15, 4000, 91.5, 'magic longbow'),
         ('con_crude_chair', 'construction', 1.1, 500, 58, 'crude wooden chair'),
         ('con_bookcase', 'construction', 0.8, 900, 115, 'wooden bookcase'),
         ('con_oak_chair', 'construction', 0.7, 1000, 120, 'oak chair'),
         ('con_oak_table', 'construction', 0.5, 1800, 240, 'oak dining table'),
         ('con_oak_larder', 'construction', 0.3, 3500, 480, 'oak larder'),
         ('con_mahogany_table', 'construction', 0.12, 8000, 840, 'mahogany table'),
         ('star', 'mining', 1.0, 0, 0, null)
$$;

create or replace function public.skill_spawn(p_game uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); g public.games; s public.skill_spawns; v_roll numeric; v_acc numeric := 0; n record; f record;
  v_gp int; v_xp int; v_extra jsonb; v_size int; v_ms int := 20000;
begin
  if v_uid is null then return null; end if;
  select * into g from public.games where id = p_game;
  if g.id is null or g.is_test or g.status not in ('round1', 'round2', 'final') or g.host_id = v_uid then return null; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = v_uid and seat is not null and resigned_at is null) then return null; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where user_id = v_uid and node <> 'none' and claimed_at is null and expires_at > now()
   order by created_at desc limit 1;
  if s.id is not null then
    return jsonb_build_object('id', s.id, 'node', s.node, 'size', s.extra->'size', 'ms', (extract(epoch from s.expires_at - now()) * 1000)::int);
  end if;
  if exists (select 1 from public.skill_spawns where user_id = v_uid and created_at > now() - interval '45 seconds') then return null; end if;
  if public.skill_today(v_uid) >= 25000 then return null; end if;
  if random() < 0.5 then
    insert into public.skill_spawns (user_id, game_id, node, expires_at) values (v_uid, p_game, 'none', now());
    return null;
  end if;
  v_roll := random() * (select sum(weight) from public.skill_nodes());
  for n in select * from public.skill_nodes() loop
    v_acc := v_acc + n.weight;
    exit when v_roll < v_acc;
  end loop;
  if n.node = 'fishing' then
    v_roll := random() * 100; v_acc := 0;
    for f in select * from public.skill_fish() loop v_acc := v_acc + f.weight; exit when v_roll < v_acc; end loop;
    v_gp := f.gp; v_xp := round(f.xp * 50); v_extra := jsonb_build_object('item', f.fish);
  elsif n.node = 'star' then
    v_roll := random();   -- the game's crash odds: size 6 25%, 7 30%, 8 25%, 9 20%
    v_size := case when v_roll < .25 then 6 when v_roll < .55 then 7 when v_roll < .80 then 8 else 9 end;
    v_gp := v_size * 3 * 250; v_xp := v_size * 3 * 32 * 50; v_extra := jsonb_build_object('size', v_size, 'dust', v_size * 3);
    v_ms := 60000;   -- stars stay up a minute (it's the AFK one)
  else
    v_gp := n.gp; v_xp := round(n.xp * 50);
    if n.item is not null then v_extra := jsonb_build_object('item', n.item); end if;
    -- some actions can go wrong, like in the game: food burns, semi-precious gems can be smashed (a little XP for it)
    if (n.skill = 'cooking' and random() < 0.2) or (n.node in ('gem_opal', 'gem_jade', 'gem_red_topaz') and random() < 0.25) then
      v_gp := 0; v_xp := case n.node when 'gem_opal' then 190 when 'gem_jade' then 250 when 'gem_red_topaz' then 315 else 0 end;   -- 3.8 / 5 / 6.3 XP x50
      v_extra := coalesce(v_extra, '{}'::jsonb) || jsonb_build_object('fail', true);
    end if;
  end if;
  insert into public.skill_spawns (user_id, game_id, node, skill, gp, xp, extra, expires_at)
    values (v_uid, p_game, n.node, n.skill, v_gp, v_xp, v_extra, now() + make_interval(secs => v_ms / 1000)) returning * into s;
  return jsonb_build_object('id', s.id, 'node', s.node, 'size', v_extra->'size', 'ms', v_ms);
end $$;

drop function if exists public.skill_claim(bigint);
create function public.skill_claim(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); s public.skill_spawns; v_gp int; v_before bigint; v_pet text; v_odds numeric;
begin
  if v_uid is null then return jsonb_build_object('gp', 0); end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where id = p_id and user_id = v_uid for update;
  if s.id is null or s.node = 'none' or s.claimed_at is not null or now() > s.expires_at + interval '2 seconds'
     or now() < s.created_at + interval '800 milliseconds' then return jsonb_build_object('gp', 0); end if;
  v_gp := least(s.gp, greatest(0, 25000 - public.skill_today(v_uid)))::int;
  select coalesce(sum(xp), 0) into v_before from public.skill_spawns where user_id = v_uid and skill = s.skill and claimed_at is not null;
  update public.skill_spawns set claimed_at = now() where id = s.id;
  if v_gp > 0 then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      values (v_uid, v_gp, 'skilling', s.game_id, initcap(coalesce(s.extra->>'item', case s.node when 'star' then 'Stardust' else s.node end)));
  end if;
  -- the skill's pet, very rarely (a star's more likely: it's a lot of mining)
  v_pet := case s.skill when 'woodcutting' then 'beaver' when 'mining' then 'rock_golem' when 'fishing' then 'heron' when 'hunter' then 'baby_chinchompa' when 'thieving' then 'rocky' when 'runecraft' then 'rift_guardian' when 'firemaking' then 'phoenix' end;
  v_odds := case when s.node = 'star' then 1.0 / 500 else 1.0 / 2500 end;
  if v_pet is not null and random() < v_odds and not exists (select 1 from public.skill_pets where user_id = v_uid and pet = v_pet) then
    insert into public.skill_pets (user_id, pet, game_id) values (v_uid, v_pet, s.game_id);
  else v_pet := null; end if;
  return jsonb_build_object('gp', v_gp, 'xp', s.xp, 'skill', s.skill, 'node', s.node, 'item', s.extra->'item', 'size', s.extra->'size',
                            'dust', s.extra->'dust', 'fail', coalesce((s.extra->>'fail')::boolean, false), 'xp_before', v_before, 'xp_after', v_before + s.xp, 'pet', v_pet);
end $$;

-- XP per skill for any number of skills
create or replace function public.skill_stats(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'xp', (select coalesce(jsonb_object_agg(skill, x), '{}'::jsonb) from (select skill, sum(xp) as x from public.skill_spawns
             where user_id = p_user and claimed_at is not null and skill is not null group by skill) q),
    'counts', (select coalesce(jsonb_object_agg(k, c), '{}'::jsonb) from (
                 select coalesce(extra->>'item', node) as k, count(*) as c from public.skill_spawns
                  where user_id = p_user and claimed_at is not null and not coalesce((extra->>'fail')::boolean, false) group by 1) x),
    'gp', (select coalesce(sum(amount), 0) from public.bank_ledger where user_id = p_user and kind = 'skilling'),
    'pets', (select coalesce(jsonb_agg(pet order by created_at), '[]'::jsonb) from public.skill_pets where user_id = p_user))
$$;

drop function if exists public.skill_hiscores();
create function public.skill_hiscores() returns table (user_id uuid, username text, avatar_url text, xp jsonb, total bigint, nodes bigint)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.avatar_url, jsonb_object_agg(q.skill, q.x), sum(q.x)::bigint, sum(q.n)::bigint
    from (select user_id, skill, sum(xp) as x, count(*) as n from public.skill_spawns where claimed_at is not null and skill is not null group by 1, 2) q
    join public.profiles p on p.id = q.user_id
   group by p.id, p.username, p.avatar_url
   order by 5 desc limit 200
$$;

-- ── skill capes need a 99 ──
create or replace function public.cape_skill(p_item text) returns text language sql immutable as $$
  select case regexp_replace(p_item, '-(cape|hood)(-t)?$', '')
    when 'woodcutting' then 'woodcutting' when 'mining' then 'mining' when 'fishing' then 'fishing' when 'hunter' then 'hunter'
    when 'thieving' then 'thieving' when 'runecraft' then 'runecraft' when 'herblore' then 'herblore' when 'smithing' then 'smithing'
    when 'cooking' then 'cooking' when 'prayer' then 'prayer' when 'crafting' then 'crafting' when 'firemaking' then 'firemaking'
    when 'fletching' then 'fletching' when 'construct' then 'construction' end
  where p_item ~ '-(cape|hood)(-t)?$' $$;

create or replace function public.cape_needs_99() returns trigger
language plpgsql security definer set search_path = public as $$
declare sk text := public.cape_skill(new.item_id); x bigint;
begin
  if new.how <> 'bought' or sk is null then return new; end if;
  select coalesce(sum(xp), 0) into x from skill_spawns where user_id = new.user_id and skill = sk and claimed_at is not null;
  if x < 13034431 then raise exception 'You need 99 % to buy that. Train it by skilling while you watch games.', initcap(sk); end if;
  return new;
end $$;
drop trigger if exists owned_items_cape_99 on public.owned_items;
create trigger owned_items_cape_99 before insert on public.owned_items for each row execute function public.cape_needs_99();

revoke execute on function public.skill_nodes(), public.cape_needs_99() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;
grant execute on function public.skill_stats(uuid), public.skill_hiscores(), public.cape_skill(text) to anon, authenticated;
