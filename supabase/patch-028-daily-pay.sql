-- Patch 028: the daily board pays GP (Jeff, Dec 6). Needs patches 009 (the bank) and 027. Safe to run more than once.
-- Paid into the bank the moment a player finishes (the Final is settled), as ledger kind 'daily':
--   finishing                25k
--   score bonus              2% of a positive final score, at most 150k
--   streak bonus             10k per day of the current streak (today included), at most 100k
-- And once a day is over, the day's top three (if at least 3 finished): 200k / 100k / 50k (ties share the place's prize each).
-- Day prizes are paid by the first visit of a later day (no scheduler needed). Accepted disputes pay the score-bonus difference.
-- To retune, change daily_pay_rules() and run this file again.

alter table public.bank_ledger drop constraint if exists bank_ledger_kind_check;
alter table public.bank_ledger add constraint bank_ledger_kind_check
  check (kind in ('grant', 'backfill', 'payout', 'buy_in', 'refund', 'purchase', 'sale', 'admin', 'correction', 'prize', 'skilling', 'daily'));

alter table public.daily_runs add column if not exists paid jsonb;     -- {finish, score, streak, place} as paid
create table if not exists public.daily_prizes (day date primary key, paid_at timestamptz not null default now());
alter table public.daily_prizes enable row level security;
revoke all on public.daily_prizes from anon, authenticated;

create or replace function public.daily_pay_rules() returns jsonb language sql immutable as $$
  select '{"finish": 25000, "score_pct": 0.02, "score_max": 150000, "streak_each": 10000, "streak_max": 100000,
           "places": [200000, 100000, 50000], "places_min_players": 3}'::jsonb $$;

create or replace function public.daily_score_bonus(p_score bigint) returns bigint language sql immutable as $$
  select least((public.daily_pay_rules() ->> 'score_max')::bigint,
               floor(greatest(p_score, 0) * (public.daily_pay_rules() ->> 'score_pct')::numeric / 1000) * 1000)::bigint $$;

create or replace function public.daily_streak(p_user uuid, p_day date) returns int
language plpgsql stable security definer set search_path = public as $$
declare n int := 0; d date := p_day;
begin
  while exists (select 1 from daily_runs where user_id = p_user and day = d and finished_at is not null) loop n := n + 1; d := d - 1; end loop;
  return n;
end $$;

-- pay a finished run (once)
create or replace function public.daily_pay(p_user uuid, p_day date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r daily_runs; rules jsonb := public.daily_pay_rules(); fin bigint; sb bigint; st int; stb bigint; pay jsonb;
begin
  select * into r from daily_runs where user_id = p_user and day = p_day for update;
  if not found or r.finished_at is null or r.paid is not null then return r.paid; end if;
  fin := (rules ->> 'finish')::bigint;
  sb := public.daily_score_bonus(r.score);
  st := public.daily_streak(p_user, p_day);
  stb := least((rules ->> 'streak_max')::bigint, st * (rules ->> 'streak_each')::bigint);
  insert into bank_ledger (user_id, amount, kind, note) values (p_user, fin, 'daily', 'Daily board: finished');
  if sb > 0 then insert into bank_ledger (user_id, amount, kind, note) values (p_user, sb, 'daily', 'Daily board: score bonus'); end if;
  if stb > 0 then insert into bank_ledger (user_id, amount, kind, note) values (p_user, stb, 'daily', format('Daily board: %s-day streak', st)); end if;
  pay := jsonb_build_object('finish', fin, 'score', sb, 'streak', stb, 'streak_days', st);
  update daily_runs set paid = pay where user_id = p_user and day = p_day;
  return pay;
end $$;

-- the top three of every finished day not paid yet (last 14 days)
create or replace function public.daily_pay_places() returns void
language plpgsql security definer set search_path = public as $$
declare d date; x record; rules jsonb := public.daily_pay_rules(); prize bigint;
begin
  for d in select distinct day from daily_runs where finished_at is not null and day < public.daily_day() and day >= public.daily_day() - 14
             and day not in (select day from daily_prizes) order by day loop
    perform pg_advisory_xact_lock(hashtext('daily-prizes'), d - date '2000-01-01');
    continue when exists (select 1 from daily_prizes where day = d);
    insert into daily_prizes (day) values (d);
    continue when (select count(*) from daily_runs where day = d and finished_at is not null) < (rules ->> 'places_min_players')::int;
    for x in select user_id, rank() over (order by score desc, case when n_buzz > 0 then react_ms / n_buzz else 99999 end, finished_at) as rk
               from daily_runs where day = d and finished_at is not null loop
      continue when x.rk > 3;
      prize := (rules -> 'places' ->> (x.rk - 1)::int)::bigint;
      insert into bank_ledger (user_id, amount, kind, note)
      values (x.user_id, prize, 'daily', format('Daily board %s: %s place', to_char(d, 'Mon FMDD'), case x.rk when 1 then '1st' when 2 then '2nd' else '3rd' end));
      update daily_runs set paid = coalesce(paid, '{}') || jsonb_build_object('place', x.rk, 'place_gp', prize) where user_id = x.user_id and day = d;
    end loop;
  end loop;
end $$;

-- settling the Final now pays the run
create or replace function public.daily_apply(p daily_plays, p_result text, p_delta bigint, p_given text) returns void
language plpgsql security definer set search_path = public as $$
begin
  update daily_plays set result = p_result, delta = p_delta, given = p_given, resolved_at = now()
   where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  update daily_runs set score = score + p_delta,
         n_right = n_right + (p_result = 'right')::int, n_wrong = n_wrong + (p_result = 'wrong')::int, n_pass = n_pass + (p_result = 'pass')::int,
         react_ms = react_ms + coalesce(p.react_ms, 0), n_buzz = n_buzz + (p.react_ms is not null)::int,
         finished_at = case when p.col = 6 then now() else finished_at end
   where user_id = p.user_id and day = p.day;
  if p.col = 6 then perform public.daily_pay(p.user_id, p.day); end if;
end $$;

-- the first visit of a day also pays the day before's top three
create or replace function public.daily_build_and_pay(d date) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from daily_boards where day = d) then perform public.daily_pay_places(); end if;
  return public.daily_build(d);
end $$;

-- daily_state: as in patch 027, plus what today's run paid and the previous days' prizes
create or replace function public.daily_state() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid(); d date := public.daily_day(); b jsonb; r daily_runs; p daily_plays; c clues;
  tiles jsonb := '[]'; fin jsonb := null; open jsonb := null; streak int := 0; n_done int := 0;
begin
  b := public.daily_build_and_pay(d);
  if uid is not null then
    perform public.daily_settle(uid);
    select * into r from daily_runs where user_id = uid and day = d;
    for p in select * from daily_plays where user_id = uid and day = d and resolved_at is not null loop
      if p.col = 6 then fin := public.daily_reveal(p); else tiles := tiles || public.daily_reveal(p); n_done := n_done + 1; end if;
    end loop;
    select * into p from daily_plays where user_id = uid and resolved_at is null;
    if found then
      select * into c from clues where id = p.clue_id;
      open := jsonb_build_object('col', p.col, 'row', p.row, 'dd', p.dd, 'value', p.value, 'wager', p.wager,
        'category', case when p.col = 6 then b -> 'final' ->> 'cat' else b -> 'cats' ->> p.col end,
        'max_wager', case when p.col = 6 then greatest(coalesce(r.score, 0), 0) else greatest(coalesce(r.score, 0), 1000000) end,
        'clue', case when p.served_at is not null then c.clue end, 'read_ms', p.read_ms,
        'served_ago', case when p.served_at is not null then (extract(epoch from now() - p.served_at) * 1000)::int end,
        'buzzed_ago', case when p.buzzed_at is not null then (extract(epoch from now() - p.buzzed_at) * 1000)::int end);
    end if;
    streak := public.daily_streak(uid, case when r.finished_at is not null then d else d - 1 end);
  end if;
  return jsonb_build_object('day', d, 'cats', b -> 'cats', 'values', b -> 'values', 'final_cat', b -> 'final' ->> 'cat',
    'signed_in', uid is not null, 'started', r.user_id is not null, 'score', coalesce(r.score, 0),
    'n_right', coalesce(r.n_right, 0), 'n_wrong', coalesce(r.n_wrong, 0), 'n_pass', coalesce(r.n_pass, 0),
    'finished', r.finished_at is not null, 'tiles', tiles, 'final', fin, 'open', open, 'final_ready', n_done = 30,
    'streak', streak, 'paid', r.paid, 'rules', public.daily_pay_rules(),
    'next_ms', (extract(epoch from ((d + 1)::timestamp at time zone 'America/Los_Angeles') - now()) * 1000)::bigint);
end $$;

-- the Final's answer comes back with what the run paid
create or replace function public.daily_answer(p_given text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; c clues; b jsonb; near jsonb; ok boolean; amt bigint;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('late', true, 'paid', (select paid from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
  end if;
  if p.served_at is null or not (p.dd or p.col = 6 or p.buzzed_at is not null) then raise exception 'Buzz in first'; end if;
  select * into c from clues where id = p.clue_id;
  select board into b from daily_boards where day = p.day;
  near := case when p.col = 6 then b -> 'final' -> 'near' else b -> 'tiles' -> p.col -> p.row -> 'near' end;
  ok := public.judge_answer(left(coalesce(p_given, ''), 200), c.answer, coalesce(c.accept, '{}'),
          array(select jsonb_array_elements_text(coalesce(near, '[]'))));
  amt := coalesce(p.wager, p.value);
  perform public.daily_apply(p, case when ok then 'right' else 'wrong' end, case when ok then amt else -amt end, left(btrim(coalesce(p_given, '')), 200));
  select * into p from daily_plays where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  return jsonb_build_object('late', false, 'score', (select score from daily_runs where user_id = uid and day = p.day),
           'paid', (select paid from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
end $$;

-- an accepted dispute on a finished run pays the score bonus it now earns
create or replace function public.admin_daily_rule(p_user uuid, p_day date, p_col int, p_row int, p_accept boolean, p_add boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays; r daily_runs; extra bigint;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into p from daily_plays where user_id = p_user and day = p_day and col = p_col and row = p_row and disputed = 'open' for update;
  if not found then raise exception 'No open dispute there'; end if;
  if p_accept then
    update daily_plays set result = 'right', delta = -p.delta, disputed = 'accepted'
     where user_id = p_user and day = p_day and col = p_col and row = p_row;
    select * into r from daily_runs where user_id = p_user and day = p_day for update;
    update daily_runs set score = score - 2 * p.delta, n_right = n_right + 1, n_wrong = n_wrong - 1 where user_id = p_user and day = p_day;
    if r.paid is not null then
      extra := public.daily_score_bonus(r.score - 2 * p.delta) - coalesce((r.paid ->> 'score')::bigint, 0);
      if extra > 0 then
        insert into bank_ledger (user_id, amount, kind, note) values (p_user, extra, 'daily', 'Daily board: score bonus (answer accepted)');
        update daily_runs set paid = paid || jsonb_build_object('score', (r.paid ->> 'score')::bigint + extra) where user_id = p_user and day = p_day;
      end if;
    end if;
    if p_add and p.given is not null then
      update clues set accept = accept || p.given where id = p.clue_id and not (p.given = any(accept));
    end if;
  else
    update daily_plays set disputed = 'rejected' where user_id = p_user and day = p_day and col = p_col and row = p_row;
  end if;
  insert into admin_audit (action, user_id, details, note)
  values ('daily_dispute', p_user, jsonb_build_object('day', p_day, 'col', p_col, 'row', p_row, 'given', p.given, 'clue_id', p.clue_id, 'added', p_accept and p_add),
          case when p_accept then 'Daily answer accepted' else 'Daily answer refused' end);
end $$;

-- the leaderboard says what each place won
create or replace function public.daily_leaderboard(p_day date default null) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.rank), '[]'::jsonb) from (
    select r.user_id, pr.username as name, pr.avatar_url, r.score, r.n_right, r.n_wrong, r.n_pass,
           case when r.n_buzz > 0 then (r.react_ms / r.n_buzz)::int end as avg_ms, (r.paid ->> 'place_gp')::bigint as prize,
           rank() over (order by r.score desc, case when r.n_buzz > 0 then r.react_ms / r.n_buzz else 99999 end, r.finished_at) as rank
      from daily_runs r join profiles pr on pr.id = r.user_id
     where r.day = coalesce(p_day, public.daily_day()) and r.finished_at is not null
     order by rank limit 100) x $$;

revoke execute on function public.daily_pay_rules(), public.daily_score_bonus(bigint), public.daily_streak(uuid, date), public.daily_pay(uuid, date),
  public.daily_pay_places(), public.daily_build_and_pay(date), public.daily_apply(public.daily_plays, text, bigint, text) from public, anon, authenticated;
grant execute on function public.daily_state(), public.daily_leaderboard(date) to anon, authenticated;
grant execute on function public.daily_answer(text), public.admin_daily_rule(uuid, date, int, int, boolean, boolean) to authenticated;
