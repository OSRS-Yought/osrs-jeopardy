-- Patch 024: viewer skilling (Jeff, Dec 5 idea; built Dec 6).
-- Someone signed in who is watching a live game (not seated, not the host, not a test game) sometimes gets a tree or
-- rock on their screen. Clicking it chops or mines it and the GP goes straight to their bank. Everything is decided
-- here, never on the page: whether something spawns and what, a gap of 45 s between tries, one node at a time,
-- 20 s to click it, no instant (bot) clicks, and at most 25k a day (Pacific). Safe to run more than once.

alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction', 'prize', 'skilling'));

create table if not exists public.skill_spawns (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  game_id     uuid not null references public.games(id) on delete cascade,
  node        text not null,                 -- 'none' records a try that found nothing (it still counts for the gap)
  gp          int not null default 0,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null,
  claimed_at  timestamptz
);
create index if not exists skill_spawns_user_time on public.skill_spawns (user_id, created_at desc);
alter table public.skill_spawns enable row level security;   -- no policies: only the two functions below touch it
revoke all on public.skill_spawns from anon, authenticated;

-- what can appear, how often (weights add up to 100) and what it pays
create or replace function public.skill_nodes() returns table (node text, weight numeric, gp int) language sql immutable as $$
  values ('tree', 18, 500), ('oak', 14, 800), ('willow', 10, 1200), ('maple', 6, 2000), ('yew', 3, 4000), ('magic', 1, 8000),
         ('copper', 14, 500), ('tin', 14, 500), ('iron', 10, 900), ('coal', 6, 1200), ('mithril', 3, 2500),
         ('adamantite', 0.8, 4000), ('runite', 0.2, 10000)
$$;

create or replace function public.skill_today(p_user uuid) returns bigint language sql stable security definer set search_path = public as $$
  select coalesce(sum(amount), 0) from public.bank_ledger
   where user_id = p_user and kind = 'skilling'
     and (created_at at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date
$$;

-- The page asks now and then; returns {id, node, gp, ms} when something spawned, else null.
create or replace function public.skill_spawn(p_game uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); g public.games; s public.skill_spawns; v_roll numeric; v_acc numeric := 0; n record;
begin
  if v_uid is null then return null; end if;
  select * into g from public.games where id = p_game;
  if g.id is null or g.is_test or g.status not in ('round1', 'round2', 'final') or g.host_id = v_uid then return null; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = v_uid and seat is not null and resigned_at is null) then return null; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  -- one at a time: an unclaimed node that's still up comes back as it is (a refresh doesn't make a new one)
  select * into s from public.skill_spawns where user_id = v_uid and node <> 'none' and claimed_at is null and expires_at > now()
   order by created_at desc limit 1;
  if s.id is not null then
    return jsonb_build_object('id', s.id, 'node', s.node, 'gp', s.gp, 'ms', (extract(epoch from s.expires_at - now()) * 1000)::int);
  end if;
  if exists (select 1 from public.skill_spawns where user_id = v_uid and created_at > now() - interval '45 seconds') then return null; end if;
  if public.skill_today(v_uid) >= 25000 then return null; end if;
  -- half the tries find nothing
  if random() < 0.5 then
    insert into public.skill_spawns (user_id, game_id, node, expires_at) values (v_uid, p_game, 'none', now());
    return null;
  end if;
  v_roll := random() * 100;
  for n in select * from public.skill_nodes() loop
    v_acc := v_acc + n.weight;
    if v_roll < v_acc then
      insert into public.skill_spawns (user_id, game_id, node, gp, expires_at) values (v_uid, p_game, n.node, n.gp, now() + interval '20 seconds')
        returning * into s;
      return jsonb_build_object('id', s.id, 'node', s.node, 'gp', s.gp, 'ms', 20000);
    end if;
  end loop;
  return null;
end $$;

-- Clicking it: returns the GP banked (0 if it had gone, was clicked too fast, or the day's cap is reached).
create or replace function public.skill_claim(p_id bigint) returns int
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); s public.skill_spawns; v_gp int;
begin
  if v_uid is null then return 0; end if;
  perform pg_advisory_xact_lock(hashtext('skill:' || v_uid::text));
  select * into s from public.skill_spawns where id = p_id and user_id = v_uid for update;
  if s.id is null or s.node = 'none' or s.claimed_at is not null or now() > s.expires_at + interval '2 seconds'
     or now() < s.created_at + interval '800 milliseconds' then return 0; end if;
  v_gp := least(s.gp, greatest(0, 25000 - public.skill_today(v_uid)))::int;
  update public.skill_spawns set claimed_at = now() where id = s.id;
  if v_gp > 0 then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note) values (v_uid, v_gp, 'skilling', s.game_id, initcap(s.node));
  end if;
  return v_gp;
end $$;

revoke execute on function public.skill_today(uuid), public.skill_nodes() from public, anon, authenticated;
revoke execute on function public.skill_spawn(uuid), public.skill_claim(bigint) from public, anon;
grant execute on function public.skill_spawn(uuid), public.skill_claim(bigint) to authenticated;
