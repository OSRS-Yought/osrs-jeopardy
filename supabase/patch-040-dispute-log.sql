-- Patch 040: the changes log tells the truth about daily disputes (Dec 6 2026, Jeff: "this thing lies").
-- An accepted dispute changes the player's daily score (the clue's value back, twice: the wrong answer's minus goes
-- and the right answer's plus comes) and, if their run was already paid, their bank (the score bonus difference).
-- The log only looked for game-payout money, so it said "no money changed". Now each ruling records
-- {score, bank} in its details, and the rulings already made get theirs filled in from the plays and the ledger.

create or replace function public.admin_daily_rule(p_user uuid, p_day date, p_col int, p_row int, p_accept boolean, p_add boolean default false) returns void
language plpgsql security definer set search_path = public as $$
declare p daily_plays; r daily_runs; extra bigint := 0;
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
      extra := greatest(0, public.daily_score_bonus(r.score - 2 * p.delta) - coalesce((r.paid ->> 'score')::bigint, 0));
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
  values ('daily_dispute', p_user, jsonb_build_object('day', p_day, 'col', p_col, 'row', p_row, 'given', p.given, 'clue_id', p.clue_id,
            'added', p_accept and p_add, 'score', case when p_accept then -2 * p.delta else 0 end,
            'money', case when extra > 0 then jsonb_build_object(p_user::text, extra) else '{}'::jsonb end),
          case when p_accept then 'Daily answer accepted' else 'Daily answer refused' end);
end $$;

-- the rulings already in the log: score from the play, bank from the bonus line written in the same moment
update admin_audit a
   set details = a.details || jsonb_build_object(
         'score', case when a.note = 'Daily answer accepted' then coalesce((
             select 2 * dp.delta from daily_plays dp
              where dp.user_id = a.user_id and dp.day = (a.details ->> 'day')::date
                and dp.col = (a.details ->> 'col')::int and dp.row = (a.details ->> 'row')::int and dp.disputed = 'accepted'), 0) else 0 end,
         'money', coalesce((
             select jsonb_build_object(a.user_id::text, sum(l.amount)) from bank_ledger l
              where l.user_id = a.user_id and l.kind = 'daily' and l.note = 'Daily board: score bonus (answer accepted)'
                and l.created_at between a.created_at - interval '5 seconds' and a.created_at + interval '5 seconds'
             having sum(l.amount) > 0), '{}'::jsonb))
 where a.action = 'daily_dispute' and not (a.details ? 'score');
