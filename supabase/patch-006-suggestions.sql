-- Patch 006: players suggest clues; clues remember who suggested them.
-- Run once in the Supabase SQL Editor. Safe to run again.

create table if not exists public.suggestions (
  id          bigint generated always as identity primary key,
  user_id     uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  category    text not null check (char_length(btrim(category)) between 1 and 60),
  clue        text not null check (char_length(btrim(clue)) between 3 and 500),
  answer      text not null check (char_length(btrim(answer)) between 1 and 150),
  note        text check (note is null or char_length(note) <= 500),
  status      text not null default 'pending' check (status in ('pending', 'accepted', 'rejected')),
  review_note text,
  clue_id     text references public.clues(id) on delete set null,
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz
);
create index if not exists suggestions_user_idx on public.suggestions (user_id, created_at desc);
alter table public.suggestions enable row level security;

-- Suggestions hold answers, so only the person who wrote one, and admins, can read it.
drop policy if exists "suggest a clue"            on public.suggestions;
drop policy if exists "see your own suggestions"  on public.suggestions;
drop policy if exists "withdraw a pending one"    on public.suggestions;
drop policy if exists "admins review suggestions" on public.suggestions;
create policy "suggest a clue"            on public.suggestions for insert to authenticated
  with check (user_id = auth.uid() and status = 'pending');
create policy "see your own suggestions"  on public.suggestions for select using (user_id = auth.uid() or public.is_admin());
create policy "withdraw a pending one"    on public.suggestions for delete using (user_id = auth.uid() and status = 'pending');
create policy "admins review suggestions" on public.suggestions for update using (public.is_admin()) with check (public.is_admin());

-- Players only fill in the clue fields; status and review fields are the admin's.
revoke insert, update on public.suggestions from anon, authenticated;
grant  insert (category, clue, answer, note) on public.suggestions to authenticated;
grant  update (status, review_note, clue_id, reviewed_at) on public.suggestions to authenticated;
grant  select, delete on public.suggestions to authenticated;

-- At most 20 suggestions per player per day.
create or replace function public.suggestion_limit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.suggestions
       where user_id = new.user_id and created_at > now() - interval '1 day') >= 20 then
    raise exception 'That''s 20 suggestions today. Thanks! Try again tomorrow.';
  end if;
  new.category := btrim(new.category); new.clue := btrim(new.clue); new.answer := btrim(new.answer);
  new.note := nullif(btrim(coalesce(new.note, '')), '');
  return new;
end $$;
drop trigger if exists suggestion_limit on public.suggestions;
create trigger suggestion_limit before insert on public.suggestions for each row execute function public.suggestion_limit();

-- Public counts for achievements (no clue text, no answers).
create or replace function public.suggestion_counts(p_user uuid)
returns table (submitted bigint, accepted bigint)
language sql stable security definer set search_path = public as $$
  select count(*), count(*) filter (where status = 'accepted') from public.suggestions where user_id = p_user
$$;
grant execute on function public.suggestion_counts(uuid) to anon, authenticated;

-- Who suggested a clue: the board builder skips a player's own clues when they're playing.
alter table public.clues add column if not exists suggested_by uuid references public.profiles(id) on delete set null;
