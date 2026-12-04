-- Patch 002: test games. They never reach the hiscores.
alter table public.games add column if not exists is_test boolean not null default false;

create or replace view public.hiscores
with (security_invoker = true) as
select p.id as user_id, p.username, p.avatar_url,
       count(*)                                            as games_played,
       sum(gp.score)                                       as lifetime_gp,
       max(gp.score)                                       as best_game_gp,
       count(*) filter (where gp.score = w.top and gp.score > 0) as wins,
       sum(gp.correct_count)                               as correct,
       sum(gp.wrong_count)                                 as wrong,
       min(gp.best_reaction_ms)                            as fastest_buzz_ms,
       count(*) filter (where gp.final_correct)            as finals_correct
  from public.game_players gp
  join public.games g on g.id = gp.game_id and g.status = 'done' and not g.is_test
  join public.profiles p on p.id = gp.user_id
  join lateral (select max(score) as top from public.game_players x
                 where x.game_id = gp.game_id and x.seat is not null) w on true
 where gp.seat is not null
 group by p.id, p.username, p.avatar_url;
