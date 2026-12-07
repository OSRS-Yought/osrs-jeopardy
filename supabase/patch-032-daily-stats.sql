-- Patch 032: daily board stats (Jeff, Dec 6). Needs 027 and 028. Safe to run more than once.
-- daily_hiscores(): everyone who has finished a daily board: days played, current and longest streak, best score,
--   average score, wins (1st on a day), GP the daily paid them. For the Hiscores page's Daily tab.
-- daily_history(user): one row per finished day, newest first: score, rank that day (of how many), right/wrong/pass, paid.
--   For the profile's Daily tab. Only finished runs, like the leaderboards (nothing here a leaderboard doesn't show).

create or replace function public.daily_hiscores() returns jsonb
language sql stable security definer set search_path = public as $$
  with runs as (select user_id, day, score from daily_runs where finished_at is not null),
       ranked as (select r.*, rank() over (partition by day order by score desc, case when n_buzz > 0 then react_ms / n_buzz else 99999 end, finished_at) as rk
                    from daily_runs r where finished_at is not null),
       isl as (select user_id, day, day - (row_number() over (partition by user_id order by day))::int as grp from runs),
       streaks as (select user_id, grp, count(*) as len, max(day) as last_day from isl group by user_id, grp),
       per as (select user_id, count(*) as days, max(score) as best, round(avg(score))::bigint as avg from runs group by user_id)
  select coalesce(jsonb_agg(x order by x.longest desc, x.days desc), '[]'::jsonb) from (
    select p.user_id, pr.username as name, pr.avatar_url, p.days, p.best, p.avg,
           (select max(len) from streaks s where s.user_id = p.user_id) as longest,
           coalesce((select len from streaks s where s.user_id = p.user_id and s.last_day >= public.daily_day() - 1 order by last_day desc limit 1), 0) as current,
           (select count(*) from ranked k where k.user_id = p.user_id and k.rk = 1 and k.day < public.daily_day()) as wins,
           (select coalesce(sum(amount), 0) from bank_ledger l where l.user_id = p.user_id and l.kind = 'daily') as gp
      from per p join profiles pr on pr.id = p.user_id
     order by longest desc limit 200) x $$;

create or replace function public.daily_history(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  with ranked as (select r.*, rank() over (partition by day order by score desc, case when n_buzz > 0 then react_ms / n_buzz else 99999 end, finished_at) as rk,
                         count(*) over (partition by day) as players
                    from daily_runs r where finished_at is not null)
  select coalesce(jsonb_agg(jsonb_build_object('day', day, 'score', score, 'rank', rk, 'players', players, 'n_right', n_right, 'n_wrong', n_wrong,
           'n_pass', n_pass, 'paid', coalesce((paid ->> 'finish')::bigint, 0) + coalesce((paid ->> 'score')::bigint, 0) + coalesce((paid ->> 'streak')::bigint, 0)
                                    + coalesce((paid ->> 'place_gp')::bigint, 0)) order by day desc), '[]'::jsonb)
    from ranked where user_id = p_user $$;

revoke execute on function public.daily_hiscores(), public.daily_history(uuid) from public;
grant execute on function public.daily_hiscores(), public.daily_history(uuid) to anon, authenticated;
