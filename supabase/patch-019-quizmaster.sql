-- Patch 019: Quizmasters (Jeff, Dec 6 2026). A staff role between host and admin: everything a host can do, plus
-- "My boards": custom boards they write and save to their account, then load when hosting. Each column is a bank
-- category, their own named category (written clues in any rows, the empty rows filled from a bank category they
-- pick), or left empty for a random one. Values stay the standard ladder. Custom boards are for unranked games only.
-- Written clues are readable only by their author and admins; once a game starts, they travel in that game's
-- host-only secrets. Safe to run twice.

-- ── the role ──
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('player', 'host', 'quizmaster', 'admin'));

create or replace function public.is_host() returns boolean
language sql stable security definer set search_path = public as $$
  select public.my_role() in ('host', 'quizmaster', 'admin')
$$;

create or replace function public.is_quizmaster() returns boolean
language sql stable security definer set search_path = public as $$
  select public.my_role() in ('quizmaster', 'admin')
$$;
grant execute on function public.is_quizmaster() to anon, authenticated;

create or replace function public.set_role(p_user uuid, p_role text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_role not in ('player', 'host', 'quizmaster', 'admin') then raise exception 'Bad role'; end if;
  update public.profiles set role = p_role where id = p_user;
end $$;

-- ── saved boards ──
-- data: { round1: [col x6], round2: [col x6], final: {category, clue, answer, notes, source} | null }
--   col: { name, fill, clues: [ {clue, answer, notes, source} | null x5 ] }   (name '' = random; fill = bank category for empty rows)
create table if not exists public.qm_boards (
  id         uuid primary key default gen_random_uuid(),
  owner      uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  title      text not null check (char_length(btrim(title)) between 1 and 80),
  data       jsonb not null default '{}'::jsonb check (pg_column_size(data) < 200000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists qm_boards_owner_idx on public.qm_boards (owner, updated_at desc);
alter table public.qm_boards enable row level security;
drop policy if exists "quizmaster reads own boards"   on public.qm_boards;
drop policy if exists "quizmaster makes boards"       on public.qm_boards;
drop policy if exists "quizmaster edits own boards"   on public.qm_boards;
drop policy if exists "quizmaster deletes own boards" on public.qm_boards;
create policy "quizmaster reads own boards"   on public.qm_boards for select using (owner = auth.uid() or public.is_admin());
create policy "quizmaster makes boards"       on public.qm_boards for insert with check (owner = auth.uid() and public.is_quizmaster());
create policy "quizmaster edits own boards"   on public.qm_boards for update using ((owner = auth.uid() and public.is_quizmaster()) or public.is_admin())
                                                                       with check (owner = auth.uid() or public.is_admin());
create policy "quizmaster deletes own boards" on public.qm_boards for delete using (owner = auth.uid() or public.is_admin());
grant select, insert, update, delete on public.qm_boards to authenticated;

create or replace function public.qm_boards_touch() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
drop trigger if exists qm_boards_touch on public.qm_boards;
create trigger qm_boards_touch before update on public.qm_boards for each row execute function public.qm_boards_touch();

-- ── written clues travel with the game (host-only, like the rest of the secrets) ──
alter table public.game_secrets add column if not exists custom jsonb;   -- clue id -> {category, clue, answer, host_notes, source}

create or replace function public.custom_board_rules() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.custom is not null and new.custom <> '{}'::jsonb then
    if not public.is_quizmaster() then raise exception 'Only quizmasters can host their own boards'; end if;
    if exists (select 1 from public.games g where g.id = new.game_id and g.mode = 'ranked') then
      raise exception 'Boards from My boards are for unranked games'; end if;
  end if;
  return new;
end $$;
drop trigger if exists custom_board_rules on public.game_secrets;
create trigger custom_board_rules before insert or update on public.game_secrets for each row execute function public.custom_board_rules();

-- and a game with a custom board can't be switched to ranked afterwards
create or replace function public.custom_board_unranked() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.mode = 'ranked' and new.mode is distinct from old.mode
     and exists (select 1 from public.game_secrets s where s.game_id = new.id and s.custom is not null and s.custom <> '{}'::jsonb) then
    raise exception 'Boards from My boards are for unranked games';
  end if;
  return new;
end $$;
drop trigger if exists custom_board_unranked on public.games;
create trigger custom_board_unranked before update of mode on public.games for each row execute function public.custom_board_unranked();
