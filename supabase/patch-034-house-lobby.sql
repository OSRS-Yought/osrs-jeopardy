-- Patch 034: House lobbies close (Jeff, Dec 6: "when a house game lobby gets opened, it never closes"). Needs 030.
-- * A seated player who closes the page is taken off the table after a minute (their page stops checking in:
--   game_players.seen_at, refreshed every 20 s by house_step).
-- * A lobby that hasn't reached 3 players after 20 minutes closes ("Not enough players joined"), and so does one that
--   nobody has had open for 3 minutes. Started House games nobody has open for 10 minutes are abandoned, as before.
-- * house_sweep() does the tidying; Play now and the home page call it, so stale tables vanish from the games list.
-- Safe to run more than once.

alter table public.game_players add column if not exists seen_at timestamptz;
grant select (seen_at) on public.game_players to anon, authenticated;

create or replace function public.house_sweep() returns void
language plpgsql security definer set search_path = public as $$
begin
  update games set status = 'abandoned',
         public_state = jsonb_set(public_state, '{house}', coalesce(public_state -> 'house', '{}') || '{"closed": "Not enough players joined"}')
   where house and status = 'lobby'
     and (created_at < now() - interval '20 minutes'
          or coalesce((public_state -> 'house' ->> 'at')::timestamptz, created_at) < now() - interval '3 minutes');
  update games set status = 'abandoned', public_state = public_state - 'house'
   where house and status in ('round1', 'round2', 'final')
     and coalesce((public_state -> 'house' ->> 'at')::timestamptz, created_at) < now() - interval '10 minutes';
end $$;

-- house_step, with the check-ins and the lobby rules in front of the old engine (renamed house_step_engine)
do $$ begin
  if exists (select 1 from pg_proc where proname = 'house_step' and pronamespace = 'public'::regnamespace)
     and not exists (select 1 from pg_proc where proname = 'house_step_engine' and pronamespace = 'public'::regnamespace) then
    alter function public.house_step(uuid) rename to house_step_engine;
  end if;
end $$;
revoke execute on function public.house_step_engine(uuid) from public, anon, authenticated;

create or replace function public.house_step(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare g games; n int;
begin
  update game_players set seen_at = now()
   where game_id = p_game and user_id = auth.uid() and (seen_at is null or seen_at < now() - interval '20 seconds');
  select * into g from games where id = p_game;
  if not found or not g.house then return; end if;
  if g.status = 'lobby' then
    -- players whose page has gone quiet leave the table
    delete from game_players where game_id = p_game and seat is not null and coalesce(seen_at, joined_at) < now() - interval '60 seconds';
    select count(*) into n from game_players where game_id = p_game and seat is not null;
    if n = 0 then delete from games where id = p_game; return; end if;
    if g.created_at < now() - interval '20 minutes' and n < 3 then
      update games set status = 'abandoned',
             public_state = jsonb_set(public_state, '{house}', coalesce(public_state -> 'house', '{}') || '{"closed": "Not enough players joined"}')
       where id = p_game;
      return;
    end if;
  end if;
  perform public.house_step_engine(p_game);
end $$;

create or replace function public.house_join() returns uuid
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); gid uuid; seat_n int;
begin
  if uid is null then raise exception 'Sign in to play'; end if;
  select g.id into gid from games g join game_players p on p.game_id = g.id and p.user_id = uid and p.seat is not null and p.resigned_at is null
   where g.house and g.status in ('lobby', 'round1', 'final') order by g.created_at desc limit 1;
  if gid is not null then update game_players set seen_at = now() where game_id = gid and user_id = uid; return gid; end if;
  perform pg_advisory_xact_lock(hashtext('house-join'));
  perform public.house_sweep();
  -- seats left by players who closed the page are free again
  delete from game_players p using games g where g.id = p.game_id and g.house and g.status = 'lobby' and p.seat is not null
     and coalesce(p.seen_at, p.joined_at) < now() - interval '60 seconds';
  select g.id into gid from games g where g.house and g.status = 'lobby'
     and (select count(*) from game_players p where p.game_id = g.id and p.seat is not null) < 4 order by g.created_at limit 1;
  if gid is null then
    insert into games (host_id, title, status, mode, house, public_state)
    values (null, 'Play now', 'lobby', 'unranked', true, jsonb_build_object('phase', 'lobby', 'house', jsonb_build_object('at', public.house_ms(0))))
    returning id into gid;
  end if;
  select min(s) into seat_n from generate_series(1, 4) s where s not in (select seat from game_players where game_id = gid and seat is not null);
  insert into game_players (game_id, user_id, seat, seen_at) values (gid, uid, seat_n, now())
    on conflict (game_id, user_id) do update set seat = excluded.seat, seen_at = now();
  perform public.house_step(gid);
  return gid;
end $$;

revoke execute on function public.house_sweep(), public.house_step(uuid), public.house_join() from public, anon;
grant execute on function public.house_sweep(), public.house_step(uuid), public.house_join() to authenticated;
