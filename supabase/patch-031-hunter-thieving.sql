-- Patch 031: Hunter and Thieving for viewer skilling (Jeff, Dec 6). Run after 025. Safe to run more than once.
-- Implings to catch (Hunter) and market stalls to steal from (Thieving), with the game's XP per catch / steal (x50 as
-- for the other skills; implings use the Gielinor XP from the wiki's Impling page, stalls the wiki's Stall table).
-- The chance of each kind: trees 28, rocks 24 (+ stars 1.55), fishing 22, implings 12.45, stalls 12 (out of 100).
-- New pets: Baby chinchompa (Hunter) and Rocky (Thieving), same odds as the others (1 in 2,500).

alter table public.skill_pets drop constraint if exists skill_pets_pet_check;
alter table public.skill_pets add constraint skill_pets_pet_check check (pet in ('beaver', 'rock_golem', 'heron', 'baby_chinchompa', 'rocky'));

drop function if exists public.skill_nodes();
create function public.skill_nodes() returns table (node text, skill text, weight numeric, gp int, xp numeric, item text) language sql immutable as $$
  values ('tree', 'woodcutting', 9.92, 500, 25, null), ('oak', 'woodcutting', 7.63, 800, 37.5, null), ('willow', 'woodcutting', 5.34, 1200, 67.5, null),
         ('maple', 'woodcutting', 3.05, 2000, 100, null), ('yew', 'woodcutting', 1.53, 4000, 175, null), ('magic', 'woodcutting', 0.53, 8000, 250, null),
         ('copper', 'mining', 6.8, 500, 17.5, null), ('tin', 'mining', 6.8, 500, 17.5, null), ('iron', 'mining', 5.3, 900, 35, null), ('coal', 'mining', 3.02, 1200, 50, null),
         ('mithril', 'mining', 1.51, 2500, 80, null), ('adamantite', 'mining', 0.45, 4000, 95, null), ('runite', 'mining', 0.12, 10000, 125, null),
         ('fishing', 'fishing', 22, 0, 0, null),
         ('imp_baby', 'hunter', 2.5, 400, 20, 'baby impling jar'), ('imp_young', 'hunter', 2.5, 600, 22, 'young impling jar'),
         ('imp_gourmet', 'hunter', 2.2, 800, 24, 'gourmet impling jar'), ('imp_earth', 'hunter', 2.0, 1000, 27, 'earth impling jar'),
         ('imp_essence', 'hunter', 1.3, 1200, 29, 'essence impling jar'), ('imp_eclectic', 'hunter', 1.2, 1500, 32, 'eclectic impling jar'),
         ('imp_nature', 'hunter', 0.5, 3000, 36, 'nature impling jar'), ('imp_magpie', 'hunter', 0.16, 5000, 216, 'magpie impling jar'),
         ('imp_ninja', 'hunter', 0.065, 6000, 240, 'ninja impling jar'), ('imp_dragon', 'hunter', 0.02, 10000, 300, 'dragon impling jar'),
         ('imp_lucky', 'hunter', 0.005, 15000, 380, 'lucky impling jar'),
         ('stall_bakery', 'thieving', 3.8, 400, 16, 'cake'), ('stall_tea', 'thieving', 2.7, 400, 16, 'cup of tea'), ('stall_silk', 'thieving', 2.5, 700, 24, 'silk'),
         ('stall_fur', 'thieving', 1.2, 1200, 45, 'grey wolf fur'), ('stall_fish', 'thieving', 0.8, 1200, 42, 'raw lobster'),
         ('stall_silver', 'thieving', 0.5, 3000, 205, 'silver ore'), ('stall_spice', 'thieving', 0.35, 2500, 92, 'spice'),
         ('stall_gem', 'thieving', 0.15, 6000, 408, 'uncut sapphire'),
         ('star', 'mining', 1.55, 0, 0, null)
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
  v_roll := random() * 100;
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
  v_pet := case s.skill when 'woodcutting' then 'beaver' when 'mining' then 'rock_golem' when 'fishing' then 'heron' when 'hunter' then 'baby_chinchompa' when 'thieving' then 'rocky' end;
  v_odds := case when s.node = 'star' then 1.0 / 500 else 1.0 / 2500 end;
  if v_pet is not null and random() < v_odds and not exists (select 1 from public.skill_pets where user_id = v_uid and pet = v_pet) then
    insert into public.skill_pets (user_id, pet, game_id) values (v_uid, v_pet, s.game_id);
  else v_pet := null; end if;
  return jsonb_build_object('gp', v_gp, 'xp', s.xp, 'skill', s.skill, 'node', s.node, 'item', s.extra->'item', 'size', s.extra->'size',
                            'dust', s.extra->'dust', 'xp_before', v_before, 'xp_after', v_before + s.xp, 'pet', v_pet);
end $$;

create or replace function public.skill_stats(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'xp', (select jsonb_build_object('woodcutting', coalesce(sum(xp) filter (where skill = 'woodcutting'), 0),
                                     'mining', coalesce(sum(xp) filter (where skill = 'mining'), 0),
                                     'fishing', coalesce(sum(xp) filter (where skill = 'fishing'), 0),
                                     'hunter', coalesce(sum(xp) filter (where skill = 'hunter'), 0),
                                     'thieving', coalesce(sum(xp) filter (where skill = 'thieving'), 0))
             from public.skill_spawns where user_id = p_user and claimed_at is not null),
    'counts', (select coalesce(jsonb_object_agg(k, c), '{}'::jsonb) from (
                 select coalesce(extra->>'item', node) as k, count(*) as c from public.skill_spawns
                  where user_id = p_user and claimed_at is not null group by 1) x),
    'gp', (select coalesce(sum(amount), 0) from public.bank_ledger where user_id = p_user and kind = 'skilling'),
    'pets', (select coalesce(jsonb_agg(pet order by created_at), '[]'::jsonb) from public.skill_pets where user_id = p_user))
$$;

drop function if exists public.skill_hiscores();
create function public.skill_hiscores() returns table (user_id uuid, username text, avatar_url text,
  woodcutting bigint, mining bigint, fishing bigint, hunter bigint, thieving bigint, total bigint, nodes bigint)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.avatar_url,
         coalesce(sum(s.xp) filter (where s.skill = 'woodcutting'), 0), coalesce(sum(s.xp) filter (where s.skill = 'mining'), 0),
         coalesce(sum(s.xp) filter (where s.skill = 'fishing'), 0), coalesce(sum(s.xp) filter (where s.skill = 'hunter'), 0),
         coalesce(sum(s.xp) filter (where s.skill = 'thieving'), 0), coalesce(sum(s.xp), 0), count(*)
    from public.skill_spawns s join public.profiles p on p.id = s.user_id
   where s.claimed_at is not null
   group by p.id, p.username, p.avatar_url
   order by 9 desc limit 100
$$;

revoke execute on function public.skill_nodes() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;
grant execute on function public.skill_stats(uuid), public.skill_hiscores() to anon, authenticated;
