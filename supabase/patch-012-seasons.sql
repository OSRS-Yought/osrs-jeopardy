-- Patch 012: holiday items are seasonal rewards, not store items (Jeff, Dec 5 2026).
-- store_items.season: birthday, easter, pride, halloween or christmas. These come in as kind 'earned' (never sold);
-- they're handed out during their season on the real calendar and logged in the collection log (the drops patch).
-- Anyone who already bought one keeps it and can still sell it back. Safe to run twice.
alter table public.store_items add column if not exists season text
  check (season is null or season in ('birthday', 'easter', 'pride', 'halloween', 'christmas'));
create index if not exists store_items_season_idx on public.store_items (season) where season is not null;
