# OSRS Jeopardy

Jeopardy-style trivia about Old School RuneScape, played over Discord.

- **Site:** static pages served by GitHub Pages (`index.html`, `game.html`, `host.html`, `admin.html`).
- **Backend:** Supabase (Postgres, Discord sign-in, Realtime, Storage). Set it up once by running `supabase/schema.sql` in the Supabase SQL editor; apply any `supabase/patch-*.sql` files in order.
- **Clue bank and music clips are not in this repo**, on purpose: the bank holds every answer. The admin uploads them through `admin.html` straight into the database, where only hosts can read them.

## Pages
- `index.html` — hiscores and open games
- `game.html?id=…` — lobby, buzzer and Final pad for contestants; `&view=board` is the big board to screen-share (it plays the music clips)
- `host.html` — create a game, pick contestants, build the board, run it
- `profile.html?id=…` — a player's stats and game history; your own profile lets you change your display name
- `admin.html` — import the clue bank, upload clips, choose hosts, review flagged clues
