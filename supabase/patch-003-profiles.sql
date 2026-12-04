-- Patch 003: profiles. Players can rename themselves; wins count the actual winner (tiebreakers included).
alter table public.profiles drop constraint if exists profiles_username_len;
alter table public.profiles add constraint profiles_username_len check (char_length(btrim(username)) between 1 and 32) not valid;
grant update (username, avatar_url, last_seen) on public.profiles to authenticated;

create or replace view public.hiscores
with (security_invoker = true) as
select p.id as user_id, p.username, p.avatar_url,
       count(*)                                            as games_played,
       sum(gp.score)                                       as lifetime_gp,
       max(gp.score)                                       as best_game_gp,
       count(*) filter (where gp.seat = nullif(g.public_state->>'winner_seat', '')::smallint) as wins,
       sum(gp.correct_count)                               as correct,
       sum(gp.wrong_count)                                 as wrong,
       min(gp.best_reaction_ms)                            as fastest_buzz_ms,
       count(*) filter (where gp.final_correct)            as finals_correct
  from public.game_players gp
  join public.games g on g.id = gp.game_id and g.status = 'done' and not g.is_test
  join public.profiles p on p.id = gp.user_id
 where gp.seat is not null
 group by p.id, p.username, p.avatar_url;
