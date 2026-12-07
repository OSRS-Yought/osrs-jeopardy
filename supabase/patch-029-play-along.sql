-- Patch 029: viewer play-along (Jeff, Dec 6). Needs patches 026 (judge_answer) and 009 (the bank). Safe to run more than once.
-- Anyone signed in watching a live game (not seated, not its host) can type an answer to each clue before it's revealed.
-- One answer per clue, locked in. When the host reveals the answer, a trigger judges every watcher's answer with
-- judge_answer: right adds the clue's value, wrong takes it away, no answer is 0 (like choosing not to buzz).
-- The Final: watchers wager 0 to their play-along score and answer while the Final's 30 seconds run.
-- The answer is never sent before the reveal; watchers only see their own results and the play-along leaderboard.
-- Pay (real games only, when the game finishes; ledger kind 'playalong'): 10k for answering 5+ clues, 1% of a positive
-- score (max 50k), and 50k to the game's top watcher when 3+ watchers answered 5+ clues; at most 150k a day per player.

alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction', 'prize', 'skilling', 'daily', 'playalong'));

create table if not exists public.watch_plays (
  game_id     uuid not null references public.games(id) on delete cascade,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  key         text not null,                -- 'r1:col:row', 'r2:col:row' or 'final'
  clue_id     text,
  value       bigint not null default 0,
  wager       bigint,
  given       text not null,
  answered_at timestamptz not null default now(),
  result      text check (result in ('right', 'wrong', 'void')),
  delta       bigint not null default 0,
  primary key (game_id, user_id, key)
);
create index if not exists watch_plays_open_idx on public.watch_plays (game_id, key) where result is null;
alter table public.watch_plays enable row level security;
revoke all on public.watch_plays from anon, authenticated;

create or replace function public.watch_pay_rules() returns jsonb language sql immutable as $$
  select '{"min_answers": 5, "play": 10000, "score_pct": 0.01, "score_max": 50000, "top": 50000, "top_min_players": 3, "day_cap": 150000}'::jsonb $$;

create or replace function public.watch_score(p_game uuid, p_user uuid) returns bigint language sql stable security definer set search_path = public as
  $$ select coalesce(sum(delta), 0)::bigint from watch_plays where game_id = p_game and user_id = p_user $$;

-- lock in an answer for the clue on screen (or the Final, with a wager)
create or replace function public.watch_answer(p_game uuid, p_given text, p_wager bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); g games; st jsonb; k text; cid text; v bigint := 0; w bigint; sc bigint;
begin
  if uid is null then raise exception 'Sign in to play along'; end if;
  if coalesce(btrim(p_given), '') = '' then raise exception 'Type an answer first'; end if;
  select * into g from games where id = p_game;
  if not found or g.status not in ('round1', 'round2', 'final') then raise exception 'This game isn''t live'; end if;
  if g.host_id = uid or exists (select 1 from game_players where game_id = p_game and user_id = uid and seat is not null) then
    raise exception 'Players and the host can''t play along'; end if;
  st := g.public_state;
  if st ->> 'phase' in ('clue', 'answer') and st -> 'clue' ->> 'text' is not null and st -> 'clue' ->> 'answer' is null then
    k := format('r%s:%s:%s', coalesce(st ->> 'round', '1'), st -> 'clue' ->> 'col', st -> 'clue' ->> 'row');
    cid := st -> 'clue' ->> 'id'; v := coalesce((st -> 'clue' ->> 'value')::bigint, 0);
  elsif st ->> 'phase' = 'final_clue' and not coalesce((st -> 'final' ->> 'locked')::boolean, false) then
    k := 'final'; cid := (select board ->> 'final' from game_secrets where game_id = p_game);
    sc := greatest(public.watch_score(p_game, uid), 0);
    w := coalesce(p_wager, 0);
    if w < 0 or w > sc then raise exception 'Wager between 0 and %', sc; end if;
  else raise exception 'Nothing to answer right now'; end if;
  insert into watch_plays (game_id, user_id, key, clue_id, value, wager, given)
  values (p_game, uid, k, cid, v, w, left(btrim(p_given), 200)) on conflict do nothing;
  if not found then raise exception 'You''ve locked in an answer for this one'; end if;
  return jsonb_build_object('key', k, 'given', left(btrim(p_given), 200), 'wager', w);
end $$;

-- judge everyone's answers to one clue against the answer the host just revealed
create or replace function public.watch_judge(p_game uuid, p_key text, p_answer text) returns void
language plpgsql security definer set search_path = public as $$
declare x watch_plays; c clues; near text[]; ok boolean; amt bigint;
begin
  for x in select * from watch_plays where game_id = p_game and key = p_key and result is null for update loop
    if c.id is distinct from x.clue_id then
      select * into c from clues where id = x.clue_id;
      near := case when c.id is null then '{}' else array(select jsonb_array_elements_text(public.daily_near(c.id))) end;
    end if;
    ok := public.judge_answer(x.given, p_answer, coalesce(c.accept, '{}'), near);
    amt := case when x.key = 'final' then coalesce(x.wager, 0) else x.value end;
    update watch_plays set result = case when ok then 'right' else 'wrong' end, delta = case when ok then amt else -amt end
     where game_id = x.game_id and user_id = x.user_id and key = x.key;
  end loop;
end $$;

-- pay watchers when a real game finishes
create or replace function public.watch_pay(p_game uuid) returns void
language plpgsql security definer set search_path = public as $$
declare rules jsonb := public.watch_pay_rules(); x record; amt bigint; today bigint; top_uid uuid; n_ok int;
begin
  if exists (select 1 from bank_ledger where game_id = p_game and kind = 'playalong') then return; end if;
  select count(*) into n_ok from (select user_id from watch_plays where game_id = p_game group by user_id
                                  having count(*) >= (rules ->> 'min_answers')::int) q;
  select user_id into top_uid from watch_plays where game_id = p_game group by user_id
   having count(*) >= (rules ->> 'min_answers')::int and sum(delta) > 0
   order by sum(delta) desc, count(*) filter (where result = 'right') desc, max(answered_at) limit 1;
  for x in select user_id, sum(delta) as score, count(*) as n from watch_plays where game_id = p_game group by user_id
             having count(*) >= (rules ->> 'min_answers')::int loop
    amt := (rules ->> 'play')::bigint
         + least((rules ->> 'score_max')::bigint, floor(greatest(x.score, 0) * (rules ->> 'score_pct')::numeric / 1000) * 1000)::bigint
         + case when x.user_id = top_uid and n_ok >= (rules ->> 'top_min_players')::int then (rules ->> 'top')::bigint else 0 end;
    select coalesce(sum(amount), 0) into today from bank_ledger where user_id = x.user_id and kind = 'playalong'
       and (created_at at time zone 'America/Los_Angeles')::date = (now() at time zone 'America/Los_Angeles')::date;
    amt := least(amt, greatest((rules ->> 'day_cap')::bigint - today, 0));
    if amt > 0 then
      insert into bank_ledger (user_id, amount, kind, game_id, note)
      values (x.user_id, amt, 'playalong', p_game, case when x.user_id = top_uid and n_ok >= (rules ->> 'top_min_players')::int then 'Played along: top watcher' else 'Played along' end);
    end if;
  end loop;
end $$;

-- the host's updates drive the judging: a revealed clue answer, the Final's answer, the end of the game
create or replace function public.watch_on_game() returns trigger
language plpgsql security definer set search_path = public as $$
declare ns jsonb := new.public_state; os jsonb := old.public_state; fa text;
begin
  begin
    if ns -> 'clue' ->> 'answer' is not null and (os -> 'clue' ->> 'answer' is null or os -> 'clue' ->> 'id' is distinct from ns -> 'clue' ->> 'id') then
      perform public.watch_judge(new.id, format('r%s:%s:%s', coalesce(ns ->> 'round', '1'), ns -> 'clue' ->> 'col', ns -> 'clue' ->> 'row'), ns -> 'clue' ->> 'answer');
    end if;
    if ns -> 'final' ->> 'answer' is not null and os -> 'final' ->> 'answer' is null then
      perform public.watch_judge(new.id, 'final', ns -> 'final' ->> 'answer');
    end if;
    if new.status = 'done' and old.status is distinct from 'done' then
      if exists (select 1 from watch_plays where game_id = new.id and key = 'final' and result is null) then  -- the Final's answer never showed: judge it anyway
        select c.answer into fa from game_secrets s join clues c on c.id = s.board ->> 'final' where s.game_id = new.id;
        if fa is not null then perform public.watch_judge(new.id, 'final', fa); end if;
      end if;
      update watch_plays set result = 'void' where game_id = new.id and result is null;   -- clues never revealed
      if not new.is_test then perform public.watch_pay(new.id); end if;
    end if;
  exception when others then
    raise warning 'play-along: %', sqlerrm;   -- never stop the host's update
  end;
  return new;
end $$;
drop trigger if exists watch_on_game on public.games;
create trigger watch_on_game after update of public_state, status on public.games for each row execute function public.watch_on_game();

-- a watcher's own answers in this game, their score and place, and the play-along leaderboard (top 10)
create or replace function public.watch_state(p_game uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with s as (select w.user_id, sum(w.delta) as score, count(*) filter (where w.result = 'right') as n_right, count(*) as n
               from watch_plays w where w.game_id = p_game group by w.user_id),
       r as (select s.*, rank() over (order by s.score desc, s.n_right desc) as rank from s)
  select jsonb_build_object(
    'mine', coalesce((select jsonb_agg(jsonb_build_object('key', key, 'given', given, 'wager', wager, 'result', result, 'delta', delta))
                        from watch_plays where game_id = p_game and user_id = auth.uid()), '[]'::jsonb),
    'me', (select jsonb_build_object('score', score, 'rank', rank, 'n', n, 'n_right', n_right) from r where user_id = auth.uid()),
    'count', (select count(*) from s),
    'paid', (select coalesce(sum(amount), 0) from bank_ledger where game_id = p_game and user_id = auth.uid() and kind = 'playalong'),
    'top', coalesce((select jsonb_agg(jsonb_build_object('user_id', r.user_id, 'name', p.username, 'score', r.score, 'n_right', r.n_right, 'rank', r.rank) order by r.rank)
                       from (select * from r order by rank limit 10) r join profiles p on p.id = r.user_id), '[]'::jsonb)) $$;

revoke execute on function public.watch_pay_rules(), public.watch_score(uuid, uuid), public.watch_judge(uuid, text, text), public.watch_pay(uuid),
  public.watch_on_game() from public, anon, authenticated;
revoke execute on function public.watch_answer(uuid, text, bigint), public.watch_state(uuid) from public, anon;
grant execute on function public.watch_answer(uuid, text, bigint) to authenticated;
grant execute on function public.watch_state(uuid) to anon, authenticated;
