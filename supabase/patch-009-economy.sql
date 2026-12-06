-- Patch 009: the bank, unranked and ranked games.
--
-- Board scores stay what they were (they decide the winner and feed the hiscores). The BANK is separate:
-- GP players earn from games and will spend in the store. Every change is a row in bank_ledger; a balance
-- is the sum of a player's rows. Only these functions and triggers write to it.
--
--   Unranked (free): winner 100k, every other seated player 25k. Doesn't move tiers.
--   Ranked: a metal table with a buy-in, taken from every seated player when the host starts the game
--     (the start is refused if someone can't cover it). Pot = buy-ins + a house top-up of 10% of the buy-in
--     per player, at most 25k each. 2nd gets back 90% of the buy-in, 3rd 60%, 4th 40%, 5th 25%, 6th 15%;
--     1st takes the rest. Ties below 1st share their places' payouts evenly. Cancelled (abandoned or
--     deleted before it finishes): everyone gets the buy-in back. A game finished with fewer than 10 judged
--     answers pays nothing (and refunds any buy-ins), so games can't be opened and closed for free GP.
--   Games from before this patch are "legacy": they keep counting for tiers, and each player gets what
--     an unranked game would have paid (backfilled once).
--   Test games never move money or tiers.
--   Everyone gets a 100k starter grant. Unranked games pay a player for at most 3 games a day (Pacific time),
--   so alt accounts can't farm them. There's no way to move GP between players.
-- Also here, because money is now at stake:
--   * a game's host can't take a seat in their own game (they see the answers); test games excepted;
--   * buzzes faster than 100 ms are refused (faster than a human can react), and each buzz records how long
--     the server saw it take, so the admin page can flag players whose claimed times don't fit.
-- Safe to run twice.

-- ── games: mode, table, buy-in ──
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'games' and column_name = 'mode') then
    alter table public.games add column mode text not null default 'legacy';          -- every existing game is legacy
    alter table public.games alter column mode set default 'unranked';
  end if;
end $$;
alter table public.games add column if not exists stake text;
alter table public.games add column if not exists buy_in bigint not null default 0;
alter table public.games add column if not exists buy_ins_taken boolean not null default false;
alter table public.games add column if not exists paid_out boolean not null default false;
alter table public.games drop constraint if exists games_mode_check;
alter table public.games add constraint games_mode_check check (mode in ('unranked', 'ranked', 'legacy'));
alter table public.games drop constraint if exists games_stake_check;
alter table public.games add constraint games_stake_check
  check (stake is null or stake in ('bronze', 'iron', 'steel', 'black', 'mithril', 'adamant', 'rune', 'dragon'));

create or replace function public.stake_buy_in(p_stake text) returns bigint language sql immutable as $$
  select case p_stake when 'bronze' then 25000 when 'iron' then 50000 when 'steel' then 100000 when 'black' then 250000
    when 'mithril' then 500000 when 'adamant' then 1000000 when 'rune' then 2500000 when 'dragon' then 5000000 end::bigint
$$;

-- Payouts by place (1st, 2nd, ...) for a ranked game with p_n players. The site shows the same numbers.
create or replace function public.ranked_payouts(p_buy bigint, p_n int) returns bigint[] language plpgsql immutable as $$
declare back numeric[] := array[0.9, 0.6, 0.4, 0.25, 0.15]; pot bigint; rest bigint := 0; out bigint[] := array[0::bigint]; i int;
begin
  if p_n < 1 then return '{}'; end if;
  pot := p_n * (p_buy + least(p_buy / 10, 25000));
  for i in 1 .. p_n - 1 loop out := out || round(back[least(i, 5)] * p_buy)::bigint; rest := rest + round(back[least(i, 5)] * p_buy)::bigint; end loop;
  out[1] := pot - rest;
  return out;
end $$;

-- ── the ledger ──
create table if not exists public.bank_ledger (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  amount     bigint not null,
  kind       text not null check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin')),
  game_id    uuid references public.games(id) on delete set null,
  note       text,
  created_at timestamptz not null default now()
);
alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin'));
create index if not exists bank_ledger_user_idx on public.bank_ledger (user_id, created_at);
create index if not exists bank_ledger_game_idx on public.bank_ledger (game_id);
alter table public.bank_ledger enable row level security;
drop policy if exists "see your own bank" on public.bank_ledger;
create policy "see your own bank" on public.bank_ledger for select using (user_id = auth.uid() or public.is_admin());
revoke insert, update, delete on public.bank_ledger from anon, authenticated;
grant select on public.bank_ledger to authenticated;

create or replace function public.bank_balance(p_user uuid) returns bigint language sql stable security definer set search_path = public as $$
  select coalesce(sum(amount), 0)::bigint from public.bank_ledger where user_id = p_user
$$;
-- Your own balance (anyone can ask only about themselves; the admin about anyone).
create or replace function public.my_bank() returns bigint language sql stable security definer set search_path = public as $$
  select public.bank_balance(auth.uid())
$$;
-- For a ranked lobby: which seated players can cover the buy-in (no amounts shown).
create or replace function public.lobby_can_cover(p_game uuid) returns table (user_id uuid, covers boolean)
language sql stable security definer set search_path = public as $$
  select gp.user_id, public.bank_balance(gp.user_id) >= g.buy_in
    from public.game_players gp join public.games g on g.id = gp.game_id
   where gp.game_id = p_game
$$;
-- What each player banked from one finished game (payout rows only; anyone can see a game's results).
create or replace function public.game_banked(p_game uuid) returns table (user_id uuid, amount bigint)
language sql stable security definer set search_path = public as $$
  select b.user_id, sum(b.amount)::bigint from public.bank_ledger b
    join public.games g on g.id = b.game_id and g.status = 'done'
   where b.game_id = p_game and b.kind = 'payout' group by b.user_id
$$;
create or replace function public.admin_balances() returns table (user_id uuid, balance bigint)
language sql stable security definer set search_path = public as $$
  select p.id, public.bank_balance(p.id) from public.profiles p where public.is_admin()
$$;
create or replace function public.admin_bank_adjust(p_user uuid, p_amount bigint, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Give a reason; the player sees it in their bank history'; end if;
  if p_amount = 0 then raise exception 'Enter an amount'; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (p_user, p_amount, 'admin', trim(p_note));
end $$;

-- ── money moves with the game's status ──
create or replace function public.pay_out(g public.games) returns void language plpgsql security definer set search_path = public as $$
declare v_n int; v_pay bigint[]; v_win smallint; r record; v_place int := 0; v_first int; v_cnt int; v_sum bigint; v_score bigint := null; grp record;
begin
  select count(*) into v_n from public.game_players where game_id = g.id and seat is not null;
  if v_n = 0 then return; end if;
  v_win := nullif(g.public_state->>'winner_seat', '')::smallint;
  if v_win is null then select seat into v_win from public.game_players where game_id = g.id and seat is not null order by score desc, seat limit 1; end if;
  if g.mode = 'unranked' then
    -- at most 3 paid unranked games per player per day (Pacific time)
    insert into public.bank_ledger (user_id, amount, kind, game_id)
      select gp.user_id, case when gp.seat = v_win then 100000 else 25000 end, 'payout', g.id
        from public.game_players gp
       where gp.game_id = g.id and gp.seat is not null
         and (select count(*) from public.bank_ledger b join public.games x on x.id = b.game_id
               where b.user_id = gp.user_id and b.kind = 'payout' and x.mode = 'unranked'
                 and (b.created_at at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date) < 3;
    return;
  end if;
  -- ranked: winner takes place 1; the rest by score, tied players share their places evenly
  v_pay := public.ranked_payouts(g.buy_in, v_n);
  insert into public.bank_ledger (user_id, amount, kind, game_id)
    select user_id, v_pay[1], 'payout', g.id from public.game_players where game_id = g.id and seat = v_win;
  v_place := 2;
  for grp in select score, array_agg(user_id) as users, count(*) as n from public.game_players
              where game_id = g.id and seat is not null and seat <> v_win group by score order by score desc loop
    select coalesce(sum(v_pay[i]), 0) into v_sum from generate_series(v_place, v_place + grp.n - 1) i;
    insert into public.bank_ledger (user_id, amount, kind, game_id) select u, v_sum / grp.n, 'payout', g.id from unnest(grp.users) u;
    v_place := v_place + grp.n;
  end loop;
end $$;

create or replace function public.games_money() returns trigger language plpgsql security definer set search_path = public as $$
declare r record; v_short text;
begin
  if tg_op = 'INSERT' or new.status = 'lobby' then
    -- the table sets the buy-in; nothing else can
    if new.mode = 'ranked' then
      if new.stake is null then raise exception 'A ranked game needs a table (Bronze to Dragon)'; end if;
      new.buy_in := public.stake_buy_in(new.stake);
    else new.stake := null; new.buy_in := 0; end if;
    if tg_op = 'INSERT' then new.buy_ins_taken := false; new.paid_out := false; end if;
    return new;
  end if;
  if (new.mode, coalesce(new.stake, ''), new.buy_in) is distinct from (old.mode, coalesce(old.stake, ''), old.buy_in)
     or new.buy_ins_taken is distinct from old.buy_ins_taken or new.paid_out is distinct from old.paid_out
     or new.is_test is distinct from old.is_test then
    if not (session_user in ('postgres', 'supabase_admin')) then raise exception 'The table and test setting can''t change once the game has started'; end if;
  end if;
  if new.is_test then return new; end if;
  -- leaving the lobby: take the buy-ins (refused if anyone seated can't cover it)
  if old.status = 'lobby' and new.status in ('round1', 'round2', 'final', 'done') and new.mode = 'ranked' and not old.buy_ins_taken then
    select string_agg(p.username, ', ') into v_short
      from public.game_players gp join public.profiles p on p.id = gp.user_id
     where gp.game_id = new.id and gp.seat is not null and public.bank_balance(gp.user_id) < new.buy_in;
    if v_short is not null then raise exception 'Not enough in the bank for the % buy-in: %', initcap(new.stake), v_short; end if;
    insert into public.bank_ledger (user_id, amount, kind, game_id)
      select user_id, -new.buy_in, 'buy_in', new.id from public.game_players where game_id = new.id and seat is not null;
    new.buy_ins_taken := true;
  end if;
  -- finished: pay out once. A game that was never really played (under 10 judged answers) pays nothing,
  -- and a ranked one hands the buy-ins back, so nobody can farm the bank by opening and closing games.
  if new.status = 'done' and old.status <> 'done' and not old.paid_out and new.mode in ('unranked', 'ranked') then
    if (select count(*) from public.game_events where game_id = new.id and kind in ('judge', 'final_judge')) >= 10 then
      perform public.pay_out(new);
    elsif new.buy_ins_taken or (old.status = 'lobby' and new.mode = 'ranked') then
      insert into public.bank_ledger (user_id, amount, kind, game_id, note)
        select user_id, -amount, 'refund', new.id, 'Game ended before it was played' from public.bank_ledger where game_id = new.id and kind = 'buy_in';
    end if;
    new.paid_out := true;
  end if;
  -- abandoned before the end: hand the buy-ins back
  if new.status = 'abandoned' and old.status <> 'abandoned' and old.buy_ins_taken and not old.paid_out then
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      select user_id, -amount, 'refund', new.id, 'Game cancelled' from public.bank_ledger where game_id = new.id and kind = 'buy_in';
    new.paid_out := true;
  end if;
  return new;
end $$;
drop trigger if exists games_money on public.games;
create trigger games_money before insert or update on public.games for each row execute function public.games_money();

-- deleted before it finished: refund (the rows keep no game link, since the game is gone)
create or replace function public.games_money_delete() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.buy_ins_taken and not old.paid_out and not old.is_test then
    insert into public.bank_ledger (user_id, amount, kind, note)
      select user_id, -amount, 'refund', 'Game deleted: ' || coalesce(old.title, 'untitled') from public.bank_ledger where game_id = old.id and kind = 'buy_in';
  end if;
  return old;
end $$;
drop trigger if exists games_money_delete on public.games;
create trigger games_money_delete before delete on public.games for each row execute function public.games_money_delete();

-- ── starter grant: 100k for everyone, now and for every new player ──
create or replace function public.starter_grant() returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.bank_ledger (user_id, amount, kind, note) values (new.id, 100000, 'grant', 'Starter grant');
  return new;
end $$;
drop trigger if exists profiles_starter_grant on public.profiles;
create trigger profiles_starter_grant after insert on public.profiles for each row execute function public.starter_grant();
insert into public.bank_ledger (user_id, amount, kind, note)
select p.id, 100000, 'grant', 'Starter grant' from public.profiles p
 where not exists (select 1 from public.bank_ledger b where b.user_id = p.id and b.kind = 'grant');

-- ── a host never sits at their own table (test games excepted) ──
create or replace function public.host_not_seated() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.seat is not null and exists (select 1 from public.games g where g.id = new.game_id and g.host_id = new.user_id and not g.is_test) then
    raise exception 'The host can''t play in their own game';
  end if;
  return new;
end $$;
drop trigger if exists game_players_host_not_seated on public.game_players;
create trigger game_players_host_not_seated before insert or update of seat on public.game_players
  for each row execute function public.host_not_seated();

-- ── buzz checks: refuse impossible times, and record what the server saw ──
alter table public.games add column if not exists armed_at timestamptz;
alter table public.buzzes add column if not exists server_ms integer;   -- server time from the host arming to this buzz arriving
create or replace function public.games_armed_at() returns trigger language plpgsql as $$
begin
  if coalesce((new.public_state->>'armed_seq')::int, 0) > 0
     and (new.public_state->>'armed_seq') is distinct from (old.public_state->>'armed_seq') then
    new.armed_at := clock_timestamp();
  end if;
  return new;
end $$;
drop trigger if exists games_armed_at on public.games;
create trigger games_armed_at before update on public.games for each row execute function public.games_armed_at();
create or replace function public.buzz(p_game uuid, p_seq integer, p_reaction integer)
returns void language plpgsql security definer set search_path = public as $$
declare v_armed timestamptz;
begin
  if not exists (select 1 from public.game_players
                  where game_id = p_game and user_id = auth.uid() and seat is not null) then
    raise exception 'Not a contestant';
  end if;
  if coalesce((select (public_state->>'armed_seq')::int from public.games where id = p_game), -1) <> p_seq then
    raise exception 'Buzzers are not armed for this clue';
  end if;
  if p_reaction < 100 then raise exception 'Too early'; end if;   -- faster than a person can react
  select armed_at into v_armed from public.games where id = p_game;
  insert into public.buzzes (game_id, clue_seq, user_id, reaction_ms, server_ms)
  values (p_game, p_seq, auth.uid(), p_reaction,
          case when v_armed is null then null else (extract(epoch from clock_timestamp() - v_armed) * 1000)::int end)
  on conflict do nothing;
end $$;
-- Admin: buzz check. For each player, how far their claimed reaction times sit below what the server saw
-- (the gap is normal network lag, a few hundred ms; a player whose gap is far bigger than everyone else's
-- in the same games is claiming times their buzzes didn't take).
create or replace function public.buzz_check() returns table (user_id uuid, username text, buzzes bigint, median_claimed int, median_gap int, games_median_gap int)
language sql stable security definer set search_path = public as $$
  with b as (select b.*, b.server_ms - b.reaction_ms as gap from public.buzzes b where b.server_ms is not null and public.is_admin()),
       g as (select game_id, percentile_cont(0.5) within group (order by gap) as med from b group by game_id)
  select b.user_id, p.username, count(*), percentile_cont(0.5) within group (order by b.reaction_ms)::int,
         percentile_cont(0.5) within group (order by b.gap)::int, percentile_cont(0.5) within group (order by g.med)::int
    from b join g on g.game_id = b.game_id join public.profiles p on p.id = b.user_id
   group by b.user_id, p.username order by 5 desc
$$;

-- ── tiers: only ranked games (and the legacy ones from before this patch) count ──
do $$ declare src text; begin
  select pg_get_functiondef('public.recompute_ratings()'::regprocedure) into src;
  if position('gm.mode in' in src) = 0 then
    src := replace(src, 'where gm.status = ''done'' and not gm.is_test', 'where gm.status = ''done'' and not gm.is_test and gm.mode in (''ranked'', ''legacy'')');
    execute src;
  end if;
end $$;

-- ── backfill: legacy games pay what an unranked game would have ──
insert into public.bank_ledger (user_id, amount, kind, game_id, note)
select gp.user_id,
       case when gp.seat = coalesce(nullif(g.public_state->>'winner_seat', '')::smallint,
                                    (select seat from public.game_players x where x.game_id = g.id and x.seat is not null order by score desc, seat limit 1))
            then 100000 else 25000 end,
       'backfill', g.id, 'Games played before the bank'
  from public.games g join public.game_players gp on gp.game_id = g.id and gp.seat is not null
 where g.mode = 'legacy' and g.status = 'done' and not g.is_test
   and not exists (select 1 from public.bank_ledger b where b.game_id = g.id and b.kind = 'backfill');

grant execute on function public.my_bank(), public.lobby_can_cover(uuid), public.game_banked(uuid), public.ranked_payouts(bigint, int), public.stake_buy_in(text) to anon, authenticated;
revoke execute on function public.bank_balance(uuid), public.pay_out(public.games) from anon, authenticated;
grant execute on function public.admin_bank_adjust(uuid, bigint, text), public.buzz_check(), public.admin_balances() to authenticated;
revoke execute on function public.starter_grant(), public.host_not_seated(), public.games_armed_at() from anon, authenticated;
select public.recompute_ratings();
