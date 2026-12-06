-- Patch 016: let pages read game_players.resigned_at (patch 014 added the column, but game_players only lets
-- players read the columns it names, so the host console's player list was refused and the page hung on Loading).
-- Safe to run twice.
grant select (resigned_at) on public.game_players to anon, authenticated;
