-- Patch 025: skills, fishing spots, shooting stars and skilling pets for viewer skilling (Jeff, Dec 6). Run after 024.
-- Every claimed node gives XP in its skill (the game's XP per action x 50, so levels move at a watching pace), counted
-- for life: Woodcutting (trees), Mining (rocks, stars), Fishing (spots). Fishing spots don't say what you'll catch.
-- A shooting star is rare and AFK: one click mines it all, layer by layer (it crashes at size 6-9 with the game's
-- odds, 3 stardust a layer, 32 XP per stardust as in the game). Very rare pets: Beaver, Rock golem, Heron.
-- skill_claim now returns jsonb. Safe to run more than once.

alter table public.skill_spawns add column if not exists skill text;
alter table public.skill_spawns add column if not exists xp int not null default 0;
alter table public.skill_spawns add column if not exists extra jsonb;

create table if not exists public.skill_pets (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  pet        text not null check (pet in ('beaver', 'rock_golem', 'heron')),
  game_id    uuid references public.games(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (user_id, pet)
);
alter table public.skill_pets enable row level security;
drop policy if exists skill_pets_read on public.skill_pets;
create policy skill_pets_read on public.skill_pets for select using (true);   -- pets are public, like the collection log
revoke all on public.skill_pets from anon, authenticated;
grant select on public.skill_pets to anon, authenticated;

-- what can appear (weights add up to 100), what it pays, its skill and the game's XP for one action
drop function if exists public.skill_nodes();
create function public.skill_nodes() returns table (node text, skill text, weight numeric, gp int, xp numeric) language sql immutable as $$
  values ('tree', 'woodcutting', 13, 500, 25), ('oak', 'woodcutting', 10, 800, 37.5), ('willow', 'woodcutting', 7, 1200, 67.5),
         ('maple', 'woodcutting', 4, 2000, 100), ('yew', 'woodcutting', 2, 4000, 175), ('magic', 'woodcutting', 0.7, 8000, 250),
         ('copper', 'mining', 9, 500, 17.5), ('tin', 'mining', 9, 500, 17.5), ('iron', 'mining', 7, 900, 35), ('coal', 'mining', 4, 1200, 50),
         ('mithril', 'mining', 2, 2500, 80), ('adamantite', 'mining', 0.6, 4000, 95), ('runite', 'mining', 0.15, 10000, 125),
         ('fishing', 'fishing', 30, 0, 0),          -- the catch is rolled from skill_fish()
         ('star', 'mining', 1.55, 0, 0)             -- size and stardust rolled below
$$;
create or replace function public.skill_fish() returns table (fish text, weight numeric, gp int, xp numeric) language sql immutable as $$
  values ('shrimps', 30, 400, 10), ('sardine', 20, 500, 20), ('trout', 18, 800, 50), ('salmon', 12, 1000, 70), ('lobster', 10, 1500, 90),
         ('swordfish', 6, 2500, 100), ('shark', 3.5, 4000, 110), ('anglerfish', 0.5, 8000, 120)
$$;

-- claims made under patch 024 get their skill and XP
update public.skill_spawns s set skill = n.skill, xp = round(n.xp * 50)
  from public.skill_nodes() n where s.node = n.node and s.skill is null and s.node not in ('none', 'fishing', 'star');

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
  v_pet := case s.skill when 'woodcutting' then 'beaver' when 'mining' then 'rock_golem' when 'fishing' then 'heron' end;
  v_odds := case when s.node = 'star' then 1.0 / 500 else 1.0 / 2500 end;
  if v_pet is not null and random() < v_odds and not exists (select 1 from public.skill_pets where user_id = v_uid and pet = v_pet) then
    insert into public.skill_pets (user_id, pet, game_id) values (v_uid, v_pet, s.game_id);
  else v_pet := null; end if;
  return jsonb_build_object('gp', v_gp, 'xp', s.xp, 'skill', s.skill, 'node', s.node, 'item', s.extra->'item', 'size', s.extra->'size',
                            'dust', s.extra->'dust', 'xp_before', v_before, 'xp_after', v_before + s.xp, 'pet', v_pet);
end $$;

-- anyone's skills, for profiles: XP per skill, what they've gathered, GP made, pets
create or replace function public.skill_stats(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'xp', (select jsonb_build_object('woodcutting', coalesce(sum(xp) filter (where skill = 'woodcutting'), 0),
                                     'mining', coalesce(sum(xp) filter (where skill = 'mining'), 0),
                                     'fishing', coalesce(sum(xp) filter (where skill = 'fishing'), 0))
             from public.skill_spawns where user_id = p_user and claimed_at is not null),
    'counts', (select coalesce(jsonb_object_agg(k, c), '{}'::jsonb) from (
                 select coalesce(extra->>'item', node) as k, count(*) as c from public.skill_spawns
                  where user_id = p_user and claimed_at is not null group by 1) x),
    'gp', (select coalesce(sum(amount), 0) from public.bank_ledger where user_id = p_user and kind = 'skilling'),
    'pets', (select coalesce(jsonb_agg(pet order by created_at), '[]'::jsonb) from public.skill_pets where user_id = p_user))
$$;

-- the skills hiscores: total XP across the three skills
create or replace function public.skill_hiscores() returns table (user_id uuid, username text, avatar_url text,
  woodcutting bigint, mining bigint, fishing bigint, total bigint, nodes bigint)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.avatar_url,
         coalesce(sum(s.xp) filter (where s.skill = 'woodcutting'), 0), coalesce(sum(s.xp) filter (where s.skill = 'mining'), 0),
         coalesce(sum(s.xp) filter (where s.skill = 'fishing'), 0), coalesce(sum(s.xp), 0), count(*)
    from public.skill_spawns s join public.profiles p on p.id = s.user_id
   where s.claimed_at is not null
   group by p.id, p.username, p.avatar_url
   order by 7 desc limit 100
$$;

revoke execute on function public.skill_today(uuid), public.skill_nodes(), public.skill_fish() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;
grant execute on function public.skill_stats(uuid), public.skill_hiscores() to anon, authenticated;
