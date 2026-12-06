-- Patch 014: resigning (Jeff, Dec 5 2026).
-- A seated player can resign mid-game (rounds and the Final). Their podium goes dark and they can't buzz.
-- Ranked: they forfeit their whole buy-in; the places they drop to would have paid goes to the winner.
-- Unranked: they get nothing from the game. With one player left the host's console ends the game and they win.
-- Players who resigned get no end-of-game drops. Safe to run twice. Needs patches 009 and 013.

alter table public.game_players add column if not exists resigned_at timestamptz;
grant select (resigned_at) on public.game_players to anon, authenticated;   -- game_players is read column by column

create or replace function public.resign(p_game uuid) returns void language plpgsql security definer set search_path = public as $$
declare g public.games;
begin
  select * into g from public.games where id = p_game;
  if g.id is null then raise exception 'No such game'; end if;
  if g.status not in ('round1', 'round2', 'final') then raise exception 'You can only resign while the game is being played'; end if;
  if exists (select 1 from public.game_players where game_id = p_game and user_id = auth.uid() and resigned_at is not null) then
    raise exception 'You already resigned from this game';
  end if;
  update public.game_players set resigned_at = now()
   where game_id = p_game and user_id = auth.uid() and seat is not null;
  if not found then raise exception 'You''re not playing in this game'; end if;
end $$;
grant execute on function public.resign(uuid) to authenticated;

-- no buzzing after resigning
create or replace function public.buzz_not_resigned() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from public.game_players where game_id = new.game_id and user_id = new.user_id and resigned_at is not null) then
    raise exception 'You resigned from this game';
  end if;
  return new;
end $$;
drop trigger if exists buzz_not_resigned on public.buzzes;
create trigger buzz_not_resigned before insert on public.buzzes for each row execute function public.buzz_not_resigned();

create or replace function public.pay_out(g public.games) returns void language plpgsql security definer set search_path = public as $$
declare v_n int; v_pay bigint[]; v_win smallint; v_place int; v_sum bigint; v_res int; v_forfeit bigint := 0; grp record;
begin
  select count(*), count(*) filter (where resigned_at is not null) into v_n, v_res from public.game_players where game_id = g.id and seat is not null;
  if v_n = 0 then return; end if;
  v_win := nullif(g.public_state->>'winner_seat', '')::smallint;
  if v_win is null or exists (select 1 from public.game_players where game_id = g.id and seat = v_win and resigned_at is not null) then
    select seat into v_win from public.game_players where game_id = g.id and seat is not null and resigned_at is null order by score desc, seat limit 1;
  end if;
  if g.mode = 'unranked' then
    -- at most 3 paid unranked games per player per day (Pacific time); a player who resigned gets nothing
    insert into public.bank_ledger (user_id, amount, kind, game_id)
      select gp.user_id, case when gp.seat = v_win then 100000 else 25000 end, 'payout', g.id
        from public.game_players gp
       where gp.game_id = g.id and gp.seat is not null and gp.resigned_at is null
         and (select count(*) from public.bank_ledger b join public.games x on x.id = b.game_id
               where b.user_id = gp.user_id and b.kind = 'payout' and x.mode = 'unranked'
                 and (b.created_at at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date) < 3;
    return;
  end if;
  -- ranked: players who resigned take the last places and get nothing (their whole buy-in is forfeit); whatever
  -- those places would have paid goes to the winner. The rest by score, tied players sharing their places evenly.
  v_pay := public.ranked_payouts(g.buy_in, v_n);
  if v_res > 0 then select coalesce(sum(v_pay[i]), 0) into v_forfeit from generate_series(v_n - v_res + 1, v_n) i; end if;
  if v_win is not null then
    insert into public.bank_ledger (user_id, amount, kind, game_id)
      select user_id, v_pay[1] + v_forfeit, 'payout', g.id from public.game_players where game_id = g.id and seat = v_win;
  end if;
  v_place := 2;
  for grp in select score, array_agg(user_id) as users, count(*) as n from public.game_players
              where game_id = g.id and seat is not null and seat is distinct from v_win and resigned_at is null group by score order by score desc loop
    select coalesce(sum(v_pay[i]), 0) into v_sum from generate_series(v_place, v_place + grp.n - 1) i;
    insert into public.bank_ledger (user_id, amount, kind, game_id) select u, v_sum / grp.n, 'payout', g.id from unnest(grp.users) u;
    v_place := v_place + grp.n;
  end loop;
end $$;

-- At the end of a game
create or replace function public.drops_on_finish() returns trigger language plpgsql security definer set search_path = public as $$
declare v_judged int; v_win int; v_season text; p record; v_min bigint; v_hosted int;
begin
  if new.is_test then return null; end if;
  if new.status = 'abandoned' and old.status is distinct from 'abandoned' then perform public.drops_take_back(new.id); return null; end if;
  if not (new.status = 'done' and old.status is distinct from 'done') then return null; end if;
  select count(*) into v_judged from public.game_events where game_id = new.id and kind in ('judge', 'final_judge');
  if v_judged < 10 then perform public.drops_take_back(new.id); return null; end if;
  v_win := nullif(new.public_state->>'winner_seat', '')::int;

  -- below zero
  for p in select user_id from public.game_players where game_id = new.id and seat is not null and resigned_at is null and score < 0 loop
    if public.drop_roll(0.2) then perform public.drop_award(p.user_id, new.id, 'below0', '^Mourner (top|trousers|gloves|boots|cloak)$'); end if;
  end loop;

  -- comeback: the winner was last (or tied last) going into the Final
  if v_win is not null then
    with pre as (
      select gp.seat, gp.user_id, gp.score - coalesce((select sum(case when coalesce((e.data->>'right')::boolean, false)
                then (e.data->>'wager')::bigint else -(e.data->>'wager')::bigint end)
                from public.game_events e where e.game_id = new.id and e.kind = 'final_judge' and e.user_id = gp.user_id), 0) as before_final
        from public.game_players gp where gp.game_id = new.id and gp.seat is not null)
    select min(before_final) into v_min from pre;
    if (select count(*) from public.game_players where game_id = new.id and seat is not null) >= 2
       and exists (select 1 from public.game_events where game_id = new.id and kind = 'final_judge')
       and (select gp.score - coalesce((select sum(case when coalesce((e.data->>'right')::boolean, false)
                then (e.data->>'wager')::bigint else -(e.data->>'wager')::bigint end)
                from public.game_events e where e.game_id = new.id and e.kind = 'final_judge' and e.user_id = gp.user_id), 0)
            from public.game_players gp where gp.game_id = new.id and gp.seat = v_win) <= v_min then
      perform public.drop_award((select user_id from public.game_players where game_id = new.id and seat = v_win), new.id, 'comeback', '^Cape of Legends$');
    end if;
  end if;

  -- holiday season: the winner always, everyone else 1 in 3
  v_season := public.current_season(coalesce(new.finished_at, now()));
  if v_season is not null then
    for p in select user_id, seat from public.game_players where game_id = new.id and seat is not null and resigned_at is null loop
      if p.seat = v_win or public.drop_roll(1.0 / 3) then perform public.drop_award(p.user_id, new.id, 'season', null, v_season); end if;
    end loop;
  end if;

  -- the host: a tuxedo piece every 2nd real game hosted, then the top hat at 20
  select count(*) into v_hosted from public.games g
   where g.host_id = new.host_id and g.status = 'done' and not g.is_test
     and (select count(*) from public.game_events e where e.game_id = g.id and e.kind in ('judge', 'final_judge')) >= 10;
  if v_hosted % 2 = 0 then
    if public.drop_award(new.host_id, new.id, 'host', '^((Dark|Light) tuxedo (jacket|cuffs|trousers|shoes)|(Dark|Light) bow tie)$') is null and v_hosted >= 20 then
      perform public.drop_award(new.host_id, new.id, 'host', '^Top hat & monocle$');
    end if;
  end if;
  return null;
end $$;
drop trigger if exists drops_on_finish on public.games;
create trigger drops_on_finish after update of status on public.games for each row execute function public.drops_on_finish();
