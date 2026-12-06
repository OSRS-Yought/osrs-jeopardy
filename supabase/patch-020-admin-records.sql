-- Patch 020: admin record editing with an audit log (Jeff, Dec 5 2026 to-do).
--  * admin_fix_game: correct a finished game's scores and/or winner. Money follows: ranked games re-run the payout
--    rules on the corrected result; unranked games keep who was inside the daily limit and move the 100k win.
--    Each affected player gets one 'correction' line in their bank for the difference, with the admin's reason.
--    Ratings and tiers are worked out again.
--  * admin_void_game: the game didn't count. Every player's money from it nets back to zero (buy-ins included),
--    drops earned in it are taken back, and it leaves the hiscores and ratings (status 'abandoned', voided_at set).
--  * admin_bank_adjust now writes to the audit log too.
--  * admin_audit: who changed what, before and after, and why. Admins read it; players see their bank lines.
-- The ledger stays append-only. Safe to run twice.

alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction'));

alter table public.games add column if not exists voided_at timestamptz;
alter table public.games add column if not exists void_note text;

create table if not exists public.admin_audit (
  id         bigint generated always as identity primary key,
  admin_id   uuid default auth.uid() references public.profiles(id) on delete set null,
  action     text not null,                 -- fix_game, void_game, bank_adjust
  game_id    uuid references public.games(id) on delete set null,
  user_id    uuid references public.profiles(id) on delete set null,
  details    jsonb,
  note       text not null,
  created_at timestamptz not null default now()
);
create index if not exists admin_audit_time_idx on public.admin_audit (created_at desc);
alter table public.admin_audit enable row level security;
drop policy if exists "admins read the audit log" on public.admin_audit;
create policy "admins read the audit log" on public.admin_audit for select using (public.is_admin());
revoke insert, update, delete on public.admin_audit from anon, authenticated;
grant select on public.admin_audit to authenticated;

-- What each player banked from one finished game: payouts plus any corrections
create or replace function public.game_banked(p_game uuid) returns table (user_id uuid, amount bigint)
language sql stable security definer set search_path = public as $$
  select b.user_id, sum(b.amount)::bigint from public.bank_ledger b
    join public.games g on g.id = b.game_id and g.status = 'done'
   where b.game_id = p_game and b.kind in ('payout', 'correction') group by b.user_id
$$;

create or replace function public.admin_bank_adjust(p_user uuid, p_amount bigint, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admins only'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Give a reason; the player sees it in their bank history'; end if;
  if p_amount = 0 then raise exception 'Enter an amount'; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (p_user, p_amount, 'admin', trim(p_note));
  insert into public.admin_audit (action, user_id, details, note) values ('bank_adjust', p_user, jsonb_build_object('amount', p_amount), trim(p_note));
end $$;

create or replace function public.admin_fix_game(p_game uuid, p_scores jsonb, p_winner_seat int, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare g public.games; v_note text := btrim(coalesce(p_note, '')); v_before jsonb; v_after jsonb; v_money jsonb; v_max bigint;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if v_note = '' then raise exception 'Give a reason; players see it in their bank history'; end if;
  select * into g from public.games where id = p_game for update;
  if g.id is null then raise exception 'That game doesn''t exist'; end if;
  if g.status <> 'done' or g.voided_at is not null then raise exception 'Only finished games can be corrected'; end if;
  if p_winner_seat is null or not exists (select 1 from public.game_players where game_id = p_game and seat = p_winner_seat) then
    raise exception 'Pick a winner from the players'; end if;
  if exists (select 1 from public.game_players where game_id = p_game and seat = p_winner_seat and resigned_at is not null) then
    raise exception 'A player who resigned can''t be the winner'; end if;

  select jsonb_build_object('winner_seat', g.public_state->'winner_seat', 'scores', jsonb_object_agg(user_id::text, score))
    into v_before from public.game_players where game_id = p_game and seat is not null;

  drop table if exists _fix_old; drop table if exists _fix_new;
  create temp table _fix_old on commit drop as
    select user_id, sum(amount)::bigint as amt from public.bank_ledger where game_id = p_game and kind in ('payout', 'correction') group by user_id;

  update public.game_players gp set score = (p_scores->>(gp.user_id::text))::bigint
   where gp.game_id = p_game and gp.seat is not null and p_scores ? gp.user_id::text;
  update public.games set public_state = jsonb_set(public_state, '{winner_seat}', to_jsonb(p_winner_seat)) where id = p_game returning * into g;

  -- the money, if this game paid out in the first place
  create temp table _fix_new (user_id uuid, amt bigint) on commit drop;
  if not g.is_test and g.mode in ('unranked', 'ranked') and exists (select 1 from public.bank_ledger where game_id = p_game and kind = 'payout') then
    if g.mode = 'ranked' then
      select coalesce(max(id), 0) into v_max from public.bank_ledger;
      perform public.pay_out(g);                         -- the normal rules on the corrected result...
      insert into _fix_new select user_id, sum(amount)::bigint from public.bank_ledger where game_id = p_game and kind = 'payout' and id > v_max group by user_id;
      delete from public.bank_ledger where game_id = p_game and kind = 'payout' and id > v_max;   -- ...kept as differences below
    else
      -- unranked: whoever was paid (inside the daily limit) stays paid; the 100k goes to the right winner
      insert into _fix_new select gp.user_id, case when gp.seat = p_winner_seat then 100000 else 25000 end
        from public.game_players gp join _fix_old o on o.user_id = gp.user_id
       where gp.game_id = p_game and gp.seat is not null and gp.resigned_at is null and o.amt > 0;
    end if;
    insert into public.bank_ledger (user_id, amount, kind, game_id, note)
      select coalesce(n.user_id, o.user_id), coalesce(n.amt, 0) - coalesce(o.amt, 0), 'correction', p_game, 'Result corrected: ' || v_note
        from _fix_new n full join _fix_old o on o.user_id = n.user_id
       where coalesce(n.amt, 0) <> coalesce(o.amt, 0);
    select coalesce(jsonb_object_agg(coalesce(n.user_id, o.user_id)::text, coalesce(n.amt, 0) - coalesce(o.amt, 0)), '{}'::jsonb) into v_money
      from _fix_new n full join _fix_old o on o.user_id = n.user_id where coalesce(n.amt, 0) <> coalesce(o.amt, 0);
  end if;

  select jsonb_build_object('winner_seat', p_winner_seat, 'scores', jsonb_object_agg(user_id::text, score))
    into v_after from public.game_players where game_id = p_game and seat is not null;
  insert into public.admin_audit (action, game_id, details, note)
    values ('fix_game', p_game, jsonb_build_object('before', v_before, 'after', v_after, 'money', coalesce(v_money, '{}'::jsonb)), v_note);
  if not g.is_test then perform public.recompute_ratings(); end if;
  return coalesce(v_money, '{}'::jsonb);
end $$;

create or replace function public.admin_void_game(p_game uuid, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare g public.games; v_note text := btrim(coalesce(p_note, '')); v_money jsonb;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if v_note = '' then raise exception 'Give a reason; players see it in their bank history'; end if;
  select * into g from public.games where id = p_game for update;
  if g.id is null then raise exception 'That game doesn''t exist'; end if;
  if g.status <> 'done' or g.voided_at is not null then raise exception 'Only finished games can be voided'; end if;
  -- everyone's money from this game back to zero: payouts, corrections, buy-ins and refunds
  select coalesce(jsonb_object_agg(user_id::text, -net), '{}'::jsonb) into v_money
    from (select user_id, sum(amount)::bigint as net from public.bank_ledger where game_id = p_game group by user_id) x where net <> 0;
  insert into public.bank_ledger (user_id, amount, kind, game_id, note)
    select user_id, -net, 'correction', p_game, 'Game voided: ' || v_note
      from (select user_id, sum(amount)::bigint as net from public.bank_ledger where game_id = p_game group by user_id) x where net <> 0;
  -- out of the hiscores and ratings; drops earned in it are taken back (drops_on_finish on 'abandoned')
  update public.games set status = 'abandoned', voided_at = now(), void_note = v_note where id = p_game;
  insert into public.admin_audit (action, game_id, details, note)
    values ('void_game', p_game, jsonb_build_object('title', g.title, 'mode', g.mode, 'money', v_money), v_note);
  if not g.is_test then perform public.recompute_ratings(); end if;
  return v_money;
end $$;

revoke execute on function public.admin_fix_game(uuid, jsonb, int, text), public.admin_void_game(uuid, text) from public, anon;
grant execute on function public.admin_fix_game(uuid, jsonb, int, text), public.admin_void_game(uuid, text) to authenticated;
