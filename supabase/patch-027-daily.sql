-- Patch 027: the daily board (Jeff, Dec 6). Needs patch 026 (judge_answer). Safe to run more than once.
-- One board a day (Pacific), the same for everyone: 6 categories x 5 clues at round-one values, one Daily Double, a Final.
-- Played solo, one try per player per day. Everything is decided here, never in the browser:
--   * the board is built by the first player to open the page that day (daily_build), from clues not used in the last
--     180 days; categories with audio (Name That Track) and Fairy Rings are left out;
--   * a clue's text is sent only when the player opens its square, and its answer only once it's settled;
--   * the buzzer opens after a reading delay (1 s + 0.25 s a word, at most 7 s); then 8 s to buzz, or it's a pass (no score);
--     after buzzing, 15 s to type; a Daily Double gives 20 s, the Final 30 s; every deadline is checked here
--     (with 2 s of grace for the connection); leaving the page doesn't stop the clock;
--   * typed answers are judged by judge_answer (patch 026); right adds the value, wrong takes it away;
--   * a player who thinks the judge got it wrong can dispute; an admin can give the points back and add their
--     wording to the clue's accepted answers.

create table if not exists public.daily_boards (
  day        date primary key,
  board      jsonb not null,          -- {cats[6], values[5], tiles[6][5]{id, near[]}, dd[col,row], final{id, cat, near[]}, ids[]}
  created_at timestamptz not null default now()
);
create table if not exists public.daily_runs (
  user_id     uuid not null references public.profiles(id) on delete cascade,
  day         date not null,
  score       bigint not null default 0,
  n_right     int not null default 0,
  n_wrong     int not null default 0,
  n_pass      int not null default 0,
  react_ms    bigint not null default 0,   -- total reaction time over buzzed clues (ties: faster wins)
  n_buzz      int not null default 0,
  started_at  timestamptz not null default now(),
  finished_at timestamptz,
  primary key (user_id, day)
);
create index if not exists daily_runs_day_idx on public.daily_runs (day, score desc) where finished_at is not null;
create table if not exists public.daily_plays (
  user_id     uuid not null,
  day         date not null,
  col         smallint not null check (col between 0 and 6),   -- 6 = the Final
  row         smallint not null check (row between 0 and 4),
  clue_id     text not null,
  value       bigint not null,
  dd          boolean not null default false,
  read_ms     int not null,
  served_at   timestamptz,                -- when the clue text was sent (Daily Double / Final: after the wager)
  wager       bigint,
  buzzed_at   timestamptz,
  react_ms    int,
  given       text,
  result      text check (result in ('right', 'wrong', 'pass')),
  delta       bigint not null default 0,
  resolved_at timestamptz,
  disputed    text check (disputed in ('open', 'accepted', 'rejected')),
  primary key (user_id, day, col, row),
  foreign key (user_id, day) references public.daily_runs (user_id, day) on delete cascade
);
create unique index if not exists daily_one_open on public.daily_plays (user_id) where resolved_at is null;
create index if not exists daily_disputes_idx on public.daily_plays (disputed) where disputed = 'open';

alter table public.daily_boards enable row level security;   -- no policies: only the functions below touch these
alter table public.daily_runs enable row level security;
alter table public.daily_plays enable row level security;
revoke all on public.daily_boards, public.daily_runs, public.daily_plays from anon, authenticated;

-- ── helpers (internal) ──
create or replace function public.daily_day() returns date language sql stable as
  $$ select (now() at time zone 'America/Los_Angeles')::date $$;

-- the category's other answers that a typo of this answer could land on (judge_answer's "others")
create or replace function public.daily_near(p_id text) returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(distinct public.judge_norm(o.answer)), '[]'::jsonb)
    from public.clues x join public.clues o on o.category = x.category and o.id <> x.id and o.active
     and abs(length(o.answer) - length(x.answer)) <= 4
   where x.id = p_id $$;

create or replace function public.daily_read_ms(p_text text) returns int language sql immutable as
  $$ select least(7000, 1000 + 250 * coalesce(array_length(regexp_split_to_array(btrim(p_text), '\s+'), 1), 0)) $$;

create or replace function public.daily_also(p_notes text) returns text language sql immutable as
  $$ select btrim((regexp_match(coalesce(p_notes, ''), '\mAccept(?:s|ed)?\s+([^.]+)', 'i'))[1]) $$;

create or replace function public.daily_build(d date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  b jsonb; vals bigint[] := array[200000, 400000, 600000, 800000, 1000000];
  recent text[]; used text[] := '{}'; ans text[] := '{}'; cats text[] := '{}'; tiles jsonb := '[]';
  c_ids text[]; c_ans text[]; col jsonb; cat text; v bigint; pick record; ok boolean; fin record;
  no_final text[] := array['Name That Track', 'Anagrams', 'Abbreviations', 'Abbrev. & Slang', 'Fairy Rings', 'Rhyme Time', 'Before & After'];
begin
  select board into b from daily_boards where day = d;
  if found then return b; end if;
  perform pg_advisory_xact_lock(hashtext('daily-board'), d - date '2000-01-01');
  select board into b from daily_boards where day = d;                    -- someone else built it while we waited
  if found then return b; end if;
  select coalesce(array_agg(x), '{}') into recent
    from daily_boards db, jsonb_array_elements_text(db.board -> 'ids') x where db.day between d - 180 and d - 1;

  for cat in select category from clues where active and media is null and category not in ('Name That Track', 'Fairy Rings')
             group by category order by random() loop
    exit when coalesce(array_length(cats, 1), 0) = 6;
    c_ids := '{}'; c_ans := '{}'; ok := true;
    foreach v in array vals loop
      select id, answer into pick from clues c
       where c.category = cat and c.active and c.media is null and c.slots -> 'r1' @> to_jsonb(v)
         and not (c.id = any(used || c_ids)) and not (lower(c.answer) = any(ans || c_ans))
       order by (c.id = any(recent)), random() limit 1;                    -- a recent clue only if nothing else fits
      if not found then ok := false; exit; end if;
      c_ids := c_ids || pick.id; c_ans := c_ans || lower(pick.answer);
    end loop;
    continue when not ok;
    col := '[]';
    foreach cat in array c_ids loop col := col || jsonb_build_object('id', cat, 'near', public.daily_near(cat)); end loop;
    select category into cat from clues where id = c_ids[1];
    cats := cats || cat; tiles := tiles || jsonb_build_array(col); used := used || c_ids; ans := ans || c_ans;
  end loop;
  if coalesce(array_length(cats, 1), 0) < 6 then raise exception 'Not enough clues to build a daily board'; end if;

  select id, category into fin from clues c
   where c.active and c.media is null and not (c.category = any(no_final || cats)) and jsonb_array_length(coalesce(c.slots -> 'r2', '[]')) > 0
     and c.pct between 0.5 and 0.95 and not (lower(c.answer) = any(ans)) and not (c.id = any(used))
   order by (c.id = any(recent)), random() limit 1;
  if not found then raise exception 'No Final clue for the daily board'; end if;

  b := jsonb_build_object('cats', to_jsonb(cats), 'values', to_jsonb(vals), 'tiles', tiles,
         'dd', jsonb_build_array(floor(random() * 6)::int, 2 + floor(random() * 3)::int),
         'final', jsonb_build_object('id', fin.id, 'cat', fin.category, 'near', public.daily_near(fin.id)),
         'ids', to_jsonb(used || fin.id));
  insert into daily_boards (day, board) values (d, b);
  return b;
end $$;

-- settle one play and count it on the run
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
end $$;

-- a play whose time ran out (the player left, or never answered) is settled: no buzz = pass, buzzed or wagered = wrong
create or replace function public.daily_settle(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays; lim int; start timestamptz;
begin
  select * into p from daily_plays where user_id = p_user and resolved_at is null for update;
  if not found then return; end if;
  if p.served_at is null then                                           -- Daily Double / Final waiting for a wager
    if p.day < public.daily_day() then perform public.daily_apply(p, 'pass', 0, null); end if;
    return;
  end if;
  if p.dd or p.col = 6 then start := p.served_at; lim := case when p.col = 6 then 30000 else 20000 end;
  elsif p.buzzed_at is not null then start := p.buzzed_at; lim := 15000;
  else start := p.served_at; lim := p.read_ms + 8000; end if;
  if now() <= start + make_interval(secs => (lim + 2000) / 1000.0) then return; end if;
  if p.dd or p.col = 6 or p.buzzed_at is not null then
    perform public.daily_apply(p, 'wrong', -coalesce(p.wager, p.value), null);
  else
    perform public.daily_apply(p, 'pass', 0, null);
  end if;
end $$;

-- what the player sees once a play is settled
create or replace function public.daily_reveal(p daily_plays) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('col', p.col, 'row', p.row, 'result', p.result, 'delta', p.delta, 'given', p.given, 'dd', p.dd,
           'wager', p.wager, 'answer', c.answer, 'also', public.daily_also(c.host_notes), 'clue', c.clue, 'disputed', p.disputed)
    from clues c where c.id = p.clue_id $$;

-- ── what players call ──
create or replace function public.daily_state() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid(); d date := public.daily_day(); b jsonb; r daily_runs; p daily_plays; c clues;
  tiles jsonb := '[]'; fin jsonb := null; open jsonb := null; streak int := 0; sd date; n_done int := 0;
begin
  b := public.daily_build(d);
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
    sd := case when r.finished_at is not null then d else d - 1 end;
    while exists (select 1 from daily_runs where user_id = uid and day = sd and finished_at is not null) loop
      streak := streak + 1; sd := sd - 1;
    end loop;
  end if;
  return jsonb_build_object('day', d, 'cats', b -> 'cats', 'values', b -> 'values', 'final_cat', b -> 'final' ->> 'cat',
    'signed_in', uid is not null, 'started', r.user_id is not null, 'score', coalesce(r.score, 0),
    'n_right', coalesce(r.n_right, 0), 'n_wrong', coalesce(r.n_wrong, 0), 'n_pass', coalesce(r.n_pass, 0),
    'finished', r.finished_at is not null, 'tiles', tiles, 'final', fin, 'open', open, 'final_ready', n_done = 30,
    'streak', streak, 'next_ms', (extract(epoch from ((d + 1)::timestamp at time zone 'America/Los_Angeles') - now()) * 1000)::bigint);
end $$;

-- open a square (col 0-5, row 0-4) or the Final (col 6)
create or replace function public.daily_open(p_col int, p_row int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); d date := public.daily_day(); b jsonb; r daily_runs; c clues; cid text; isdd boolean := false; v bigint := 0; rm int;
begin
  if uid is null then raise exception 'Sign in to play the daily board'; end if;
  perform public.daily_settle(uid);
  if exists (select 1 from daily_plays where user_id = uid and resolved_at is null) then raise exception 'Finish the clue you have open first'; end if;
  b := public.daily_build(d);
  insert into daily_runs (user_id, day) values (uid, d) on conflict do nothing;
  select * into r from daily_runs where user_id = uid and day = d;
  if r.finished_at is not null then raise exception 'You''ve played today''s board. Come back tomorrow!'; end if;
  if p_col = 6 then
    if (select count(*) from daily_plays where user_id = uid and day = d and col < 6 and resolved_at is not null) < 30 then
      raise exception 'Clear the board before the Final'; end if;
    cid := b -> 'final' ->> 'id'; p_row := 0;
  elsif p_col between 0 and 5 and p_row between 0 and 4 then
    cid := b -> 'tiles' -> p_col -> p_row ->> 'id'; v := (b -> 'values' ->> p_row)::bigint;
    isdd := (b -> 'dd' ->> 0)::int = p_col and (b -> 'dd' ->> 1)::int = p_row;
  else raise exception 'No such square'; end if;
  if exists (select 1 from daily_plays where user_id = uid and day = d and col = p_col and row = p_row) then raise exception 'You''ve played that one'; end if;
  select * into c from clues where id = cid;
  rm := public.daily_read_ms(c.clue);
  if isdd or p_col = 6 then
    insert into daily_plays (user_id, day, col, row, clue_id, value, dd, read_ms) values (uid, d, p_col, p_row, cid, v, isdd, rm);
    return jsonb_build_object('col', p_col, 'row', p_row, 'dd', isdd, 'value', v,
      'category', case when p_col = 6 then b -> 'final' ->> 'cat' else b -> 'cats' ->> p_col end,
      'max_wager', case when p_col = 6 then greatest(r.score, 0) else greatest(r.score, 1000000) end);
  end if;
  insert into daily_plays (user_id, day, col, row, clue_id, value, read_ms, served_at) values (uid, d, p_col, p_row, cid, v, rm, now());
  return jsonb_build_object('col', p_col, 'row', p_row, 'dd', false, 'value', v, 'category', b -> 'cats' ->> p_col,
    'clue', c.clue, 'read_ms', rm, 'served_ago', 0);
end $$;

create or replace function public.daily_wager(p_wager bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; sc bigint; mx bigint; c clues;
begin
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found or p.served_at is not null or not (p.dd or p.col = 6) then raise exception 'Nothing to wager on'; end if;
  select score into sc from daily_runs where user_id = uid and day = p.day;
  mx := case when p.col = 6 then greatest(sc, 0) else greatest(sc, 1000000) end;
  if p_wager is null or p_wager < 0 or p_wager > mx then raise exception 'Wager between 0 and %', mx; end if;
  update daily_plays set wager = p_wager, served_at = now() where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  select * into c from clues where id = p.clue_id;
  return jsonb_build_object('clue', c.clue, 'wager', p_wager, 'answer_ms', case when p.col = 6 then 30000 else 20000 end);
end $$;

create or replace function public.daily_buzz(p_react int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; gap int;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then                                                     -- too late: it was settled as a pass
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('late', true, 'reveal', public.daily_reveal(p));
  end if;
  if p.dd or p.col = 6 or p.served_at is null or p.buzzed_at is not null then raise exception 'No buzzer on this clue'; end if;
  gap := (extract(epoch from now() - p.served_at) * 1000)::int - p.read_ms;
  if gap < -300 then raise exception 'Too early'; end if;
  update daily_plays set buzzed_at = now(), react_ms = least(greatest(coalesce(p_react, gap), 100), greatest(gap, 100))
   where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  return jsonb_build_object('late', false, 'answer_ms', 15000);
end $$;

create or replace function public.daily_answer(p_given text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays; c clues; b jsonb; near jsonb; start timestamptz; lim int; ok boolean; amt bigint; res jsonb;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then                                                     -- time ran out first
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('late', true) || public.daily_reveal(p);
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
  res := jsonb_build_object('late', false, 'score', (select score from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
  return res;
end $$;

-- "I don't know": an unbuzzed clue is a pass; giving up on a Daily Double or Final after wagering loses the wager
create or replace function public.daily_pass() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); p daily_plays;
begin
  perform public.daily_settle(uid);
  select * into p from daily_plays where user_id = uid and resolved_at is null for update;
  if not found then
    select * into p from daily_plays where user_id = uid order by resolved_at desc nulls last limit 1;
    return jsonb_build_object('score', (select score from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
  end if;
  if p.served_at is null then raise exception 'Make a wager first'; end if;
  if p.dd or p.col = 6 or p.buzzed_at is not null then perform public.daily_apply(p, 'wrong', -coalesce(p.wager, p.value), null);
  else perform public.daily_apply(p, 'pass', 0, null); end if;
  select * into p from daily_plays where user_id = p.user_id and day = p.day and col = p.col and row = p.row;
  return jsonb_build_object('score', (select score from daily_runs where user_id = uid and day = p.day)) || public.daily_reveal(p);
end $$;

-- "I was right": send a wrong verdict from the last two days to an admin
create or replace function public.daily_dispute(p_day date, p_col int, p_row int) returns void
language plpgsql security definer set search_path = public as $$
begin
  update daily_plays set disputed = 'open'
   where user_id = auth.uid() and day = p_day and col = p_col and row = p_row and result = 'wrong' and given is not null
     and disputed is null and day >= public.daily_day() - 1;
  if not found then raise exception 'That answer can''t be disputed'; end if;
end $$;

-- finished players, best first: score, then faster average buzz, then who finished first
create or replace function public.daily_leaderboard(p_day date default null) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.rank), '[]'::jsonb) from (
    select r.user_id, pr.username as name, pr.avatar_url, r.score, r.n_right, r.n_wrong, r.n_pass,
           case when r.n_buzz > 0 then (r.react_ms / r.n_buzz)::int end as avg_ms,
           rank() over (order by r.score desc, case when r.n_buzz > 0 then r.react_ms / r.n_buzz else 99999 end, r.finished_at) as rank
      from daily_runs r join profiles pr on pr.id = r.user_id
     where r.day = coalesce(p_day, public.daily_day()) and r.finished_at is not null
     order by rank limit 100) x $$;

-- ── admins: disputes ──
create or replace function public.admin_daily_disputes() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('user_id', p.user_id, 'name', pr.username, 'day', p.day, 'col', p.col, 'row', p.row,
            'category', c.category, 'clue', c.clue, 'answer', c.answer, 'accept', c.accept, 'given', p.given, 'amount', -p.delta, 'clue_id', c.id)
            order by p.day, p.resolved_at), '[]'::jsonb)
    from daily_plays p join clues c on c.id = p.clue_id join profiles pr on pr.id = p.user_id where p.disputed = 'open');
end $$;

-- accept: the verdict becomes right (the player gets the amount back twice over: the loss undone plus the win);
-- p_add puts their wording into the clue's accepted answers so the judge takes it from now on
create or replace function public.admin_daily_rule(p_user uuid, p_day date, p_col int, p_row int, p_accept boolean, p_add boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into p from daily_plays where user_id = p_user and day = p_day and col = p_col and row = p_row and disputed = 'open' for update;
  if not found then raise exception 'No open dispute there'; end if;
  if p_accept then
    update daily_plays set result = 'right', delta = -p.delta, disputed = 'accepted'
     where user_id = p_user and day = p_day and col = p_col and row = p_row;
    update daily_runs set score = score - 2 * p.delta, n_right = n_right + 1, n_wrong = n_wrong - 1 where user_id = p_user and day = p_day;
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

revoke execute on function public.daily_near(text), public.daily_read_ms(text), public.daily_also(text), public.daily_build(date),
  public.daily_apply(public.daily_plays, text, bigint, text), public.daily_settle(uuid), public.daily_reveal(public.daily_plays)
  from public, anon, authenticated;
revoke execute on function public.daily_state(), public.daily_open(int, int), public.daily_wager(bigint), public.daily_buzz(int),
  public.daily_answer(text), public.daily_pass(), public.daily_dispute(date, int, int), public.daily_leaderboard(date),
  public.admin_daily_disputes(), public.admin_daily_rule(uuid, date, int, int, boolean, boolean) from public, anon;
grant execute on function public.daily_day(), public.daily_state(), public.daily_leaderboard(date) to anon, authenticated;
grant execute on function public.daily_open(int, int), public.daily_wager(bigint), public.daily_buzz(int), public.daily_answer(text),
  public.daily_pass(), public.daily_dispute(date, int, int), public.admin_daily_disputes(), public.admin_daily_rule(uuid, date, int, int, boolean, boolean)
  to authenticated;
