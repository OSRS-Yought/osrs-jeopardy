// Host console: create a game, seat players, build the board, then run it.
import { sb, header, me, esc, gp, qs, toast, watchGame, gameChannel, loadPlayers, clipUrl, avatar, parseGP, R1_VALUES, R2_VALUES, statusChip, BIN, clueTier, STAKES, stakeOf, modeChip, myBank, trophy, spinState, fairPick, isWinner } from './app.js?v=1796627029';
import { boardHTML, podiumsHTML, timerHTML, introHTML, fitClues, creditHTML, tierChip, payoutTableHTML, payoutNowHTML, eventHTML, finalHTML, spinHTML } from './render.js?v=1796627029';
import { info } from './categories.js?v=1796627029';
import { loadPool, buildGame, buildCustom, fillable, forTable, freshen } from './builder.js?v=1796627029';
import { createAudio, mountPanel } from './audio.js?v=1796627029';

await header();
const user = await me();
const audio = createAudio('host');
const main = document.getElementById('main');
const $ = (s) => document.getElementById(s);

if (!user || !['host', 'quizmaster', 'admin'].includes(user.role)) {
  main.innerHTML = `<h1>Host a game</h1><div class="panel empty"><p>Only hosts can open the host console.</p><p class="muted">${user ? 'Ask the admin to make you a host.' : 'Sign in first.'}</p></div>`;
  await new Promise(() => {}); // stop here; nothing below applies
}

const id = qs('id');
if (!id) {
  // Unranked or ranked (patch 009). Without the bank on the database, games are created the old way.
  const econ = (await myBank()) != null;
  // admins only: seasons that are running (qualifiers) or ended and waiting for their championship (patch 021)
  let seasons = [];
  if (econ && user.role === 'admin') { const { data } = await sb.from('seasons').select('*').in('status', ['running', 'ended']).order('id'); seasons = data || []; }
  main.innerHTML = `<div class="host-head"><h1 style="margin:0">Host a game</h1><div id="mine" class="mine-strip" aria-label="Your games"></div></div>
    <div class="newgame"><form id="new" class="newgame-form">
      <div class="panel stack">
        <label for="t">Game name</label><input id="t" type="text" required maxlength="60" placeholder="Friday night trivia">
        ${econ ? `<fieldset class="modepick"><legend>Type of game</legend>
          <label class="modecard"><input type="radio" name="mode" value="unranked" checked><span><strong>Unranked</strong>
            <span class="muted">Free to join. The winner banks 100k and everyone else 25k. Tiers don't move.</span></span></label>
          <label class="modecard"><input type="radio" name="mode" value="ranked"><span><strong>Ranked</strong>
            <span class="muted">Everyone pays the table's buy-in when you start; the pot pays out by place. Counts for tiers.</span></span></label>
          ${seasons.length ? `<label class="modecard"><input type="radio" name="mode" value="qualifier"><span><strong>Qualifier</strong>
            <span class="muted">Admins only. Free; the winner takes a championship seat.</span></span></label>
          <label class="modecard"><input type="radio" name="mode" value="championship"><span><strong>Championship</strong>
            <span class="muted">Admins only. Qualified players play for trophies and prizes.</span></span></label>` : ''}</fieldset>
        ${seasons.length ? `<label id="seasonpick" hidden>Season<select id="season">${seasons.map((x) => `<option value="${x.id}">${esc(x.league)} (${x.status === 'running' ? 'running' : 'ended'})</option>`).join('')}</select></label>` : ''}
        <fieldset class="stakepick" id="stakes" hidden><legend>Table and buy-in</legend>
          ${STAKES.map((k, i) => `<label class="stake"><input type="radio" name="stake" value="${k.id}" ${i === 0 ? 'checked' : ''}>
            ${trophy(k.id, 40)}<span><strong>${k.name}</strong><span class="muted">${gp(k.buy)}</span></span></label>`).join('')}</fieldset>` : ''}
        <label class="check"><input type="checkbox" id="test"> <span>Test game: nothing counts, nobody pays, clues aren't used up</span></label>
        <button class="btn primary" style="align-self:flex-start">Open the lobby</button>
      </div></form>
      <div class="stack newgame-side">${econ ? '<aside class="panel stack" id="paypreview"></aside>' : ''}</div>
    </div>`;
  const pick = () => ({ mode: main.querySelector('[name=mode]:checked')?.value || 'unranked', stake: main.querySelector('[name=stake]:checked')?.value || null });
  const preview = () => {
    if (!econ) return;
    const { mode, stake } = pick(), s = stakeOf(stake);
    $('stakes').hidden = mode !== 'ranked';
    if ($('seasonpick')) $('seasonpick').hidden = !['qualifier', 'championship'].includes(mode);
    if (mode === 'qualifier' || mode === 'championship') {
      const se = seasons.find((x) => x.id === +$('season').value);
      $('paypreview').innerHTML = `<h2 style="margin:0">${esc(se?.league || '')} ${mode === 'championship' ? 'championship' : 'qualifier'}</h2>${eventHTML({ mode }, se)}`;
      return;
    }
    $('paypreview').innerHTML = mode === 'ranked'
      ? `<h2 style="margin:0;display:flex;align-items:center;gap:12px">${trophy(s.id, 48)}${s.name} table · ${gp(s.buy)} buy-in</h2>
        <p class="muted" style="margin:0">What each place takes home. Players see this in the lobby before the game starts.</p>
        ${payoutTableHTML(stake)}
        <p class="muted tiny" style="margin:0">The house adds ${gp(Math.min(Math.floor(s.buy / 10), 25e3))} per player. Buy-ins come out when you start and are refunded if the game is cancelled; players who can't cover it can only watch.</p>`
      : `<h2 style="margin:0">Unranked · free</h2><p class="muted" style="margin:0">Nobody pays. The winner banks 100k and everyone else 25k, whatever the scores (up to 3 paid unranked games per player a day).</p>${payoutTableHTML(null)}`;
  };
  main.querySelectorAll('[name=mode],[name=stake],#season').forEach((r) => r.addEventListener('change', preview));
  preview();
  $('new').addEventListener('submit', async (e) => {
    e.preventDefault();
    const row = { host_id: user.id, title: $('t').value.trim(), is_test: $('test').checked, public_state: { phase: 'lobby' } };
    if (econ) { const { mode, stake } = pick(); row.mode = mode; row.stake = mode === 'ranked' ? stake : null;
      if (mode === 'qualifier' || mode === 'championship') row.season_id = +$('season').value; }
    const { data, error } = await sb.from('games').insert(row).select('id').single();
    if (error) return toast(error.message, 'bad');
    location.href = 'host.html?id=' + data.id;
  });
  const { data: mine } = await sb.from('games').select('*').eq('host_id', user.id).order('created_at', { ascending: false }).limit(20);
  // your games, as a strip beside the title: running ones to continue; finished ones in a small list
  const drawMine = (list) => {
    const run = list.filter((g) => g.status !== 'done'), done = list.filter((g) => g.status === 'done');
    const chip = (g) => `<span class="mine-chip"><a href="host.html?id=${g.id}"><strong>${esc(g.title || 'Untitled')}</strong>${statusChip(g.status, g.is_test)}</a>
      <button class="icon-x" data-del="${g.id}" data-t="${esc(g.title || 'this game')}" aria-label="Delete ${esc(g.title || 'game')}" title="Delete">${BIN}</button></span>`;
    $('mine').innerHTML = (run.length ? `<span class="muted tiny">Continue</span>${run.slice(0, 4).map(chip).join('')}` : '')
      + (done.length ? `<details class="mine-done"><summary>Finished (${done.length})</summary><div class="mine-pop">${done.map((g) => `<a href="host.html?id=${g.id}">${esc(g.title || 'Untitled')}<span class="muted tiny">${new Date(g.created_at).toLocaleDateString(undefined, { month: 'short', day: 'numeric' })}</span></a>`).join('')}</div></details>` : '');
  };
  let mineList = mine || []; drawMine(mineList);
  $('mine').addEventListener('click', async (e) => {
    const b = e.target.closest('[data-del]'); if (!b) return;
    if (!confirm(`Delete "${b.dataset.t}" and everything recorded for it? This can't be undone.`)) return;
    const { error } = await sb.rpc('delete_game', { p_game: b.dataset.del, p_forget_clues: true });
    if (error) return toast(error.message, 'bad');
    mineList = mineList.filter((g) => g.id !== b.dataset.del); drawMine(mineList); toast('Deleted');
  });
  await new Promise(() => {}); // the start page is all there is without a game id
}

// ───────────────────────── state ─────────────────────────
let champSeats = new Set();   // qualified players for this game's season (championships and qualifiers)
let game, st, secrets = null, players = [], pool = null, draft = null, channel = null;
// Quizmasters can build from their own saved boards (My boards, patch 019)
const isQM = ['quizmaster', 'admin'].includes(user?.role);
let source = 'bank', myBoards = null, boardPick = '';
const isMine = (cid) => String(cid || '').startsWith('qm:');
let spinTimer = null, buzzWait = null, buzzTimer = null, finalTimer = null, finalAnswers = [], log = [];
const answers = new Map(); // clue id -> clue (with answer) for this game
const writers = new Map(); // user id -> name, for "Clue by" credits on player-written clues

async function loadAll() {
  const { data, error } = await sb.from('games').select('*').eq('id', id).single();
  if (error) { main.innerHTML = '<p>Game not found.</p>'; throw error; }
  if (data.host_id !== user.id && user.role !== 'admin') { main.innerHTML = '<p>This isn\'t your game.</p>'; throw new Error('not mine'); }
  if (data.house) { main.innerHTML = `<p>This is a House game: it runs itself. <a href="game.html?id=${data.id}">Watch it</a>.</p>`; throw new Error('house game'); }
  game = data; st = data.public_state || { phase: 'lobby' };
  if (game.season_id) {   // championship or qualifier (patch 021): its League, and who's qualified
    const [{ data: se }, { data: cs }] = await Promise.all([sb.from('seasons').select('*').eq('id', game.season_id).single(),
      sb.from('championship_seats').select('user_id').eq('season_id', game.season_id)]);
    game.season = se; champSeats = new Set((cs || []).map((r) => r.user_id));
  }
  const s = await sb.from('game_secrets').select('*').eq('game_id', id).maybeSingle();
  secrets = s.data || null;
  if (secrets) {
    const ids = [...secrets.board.round1.cells.flat(), ...secrets.board.round2.cells.flat(), secrets.board.final];
    if (st.tiebreak?.id) ids.push(st.tiebreak.id);
    const { data: cl } = await sb.from('clues').select('id,category,clue,answer,host_notes,media,source,suggested_by,pct').in('id', ids);
    // Each clue's tier (1–6): its live rating once players have answered it, else its difficulty percentile.
    const { data: cr } = await sb.from('clue_ratings').select('clue_id,rating').in('clue_id', ids);
    const rated = new Map((cr || []).map((r) => [r.clue_id, r.rating]));
    (cl || []).forEach((c) => { c.tier = clueTier(rated.get(c.id), c.pct).n; answers.set(c.id, c); });
    for (const [cid, c] of Object.entries(secrets.custom || {})) answers.set(cid, { ...c, id: cid });   // written on My boards
  }
  players = await loadPlayers(id);
  await loadWriters();
}
// Names of the players who wrote any clue in this game, so reveals can credit them.
async function loadWriters() {
  const ids = [...new Set([...answers.values()].map((c) => c?.suggested_by).filter((u) => u && !writers.has(u)))];
  if (!ids.length) return;
  const { data } = await sb.from('profiles').select('id,username').in('id', ids);
  (data || []).forEach((p) => writers.set(p.id, p.username));
}
// the other right answers, from the host note's "Accept ..." sentence, shown under the answer on the reveal
const alsoOf = (c) => { const m = /\bAccept(?:s|ed)?\s+([^.]+)\.?/i.exec(c?.host_notes || ''); return m ? m[1].trim() : null; };
const byOf = (c) => (c?.suggested_by ? { id: c.suggested_by, name: writers.get(c.suggested_by) || 'a player' } : null);
await loadAll();
channel = await gameChannel(id).catch(() => null);
const sndEl = $('snd');
mountPanel(sndEl, audio, 'host');

async function save(patch = {}) {
  st = { ...st, ...patch };
  const { error } = await sb.from('games').update({ public_state: st }).eq('id', id);
  if (error) toast('Save failed: ' + error.message, 'bad');
  render();
}
const seated = () => players.filter((p) => p.seat).sort((a, b) => a.seat - b.seat);
const active = () => seated().filter((p) => !p.resigned_at);     // still playing (not resigned)
const bySeat = (s) => players.find((p) => p.seat === s);
const roundVals = () => (st.round === 2 ? R2_VALUES : R1_VALUES);
const event = (kind, data = {}, clue_id = null, user_id = null) =>
  sb.from('game_events').insert({ game_id: id, kind, clue_id, user_id, data }).then(() => {});
function note(s) { log.unshift(new Date().toLocaleTimeString() + ' · ' + s); log = log.slice(0, 60); }

async function setScore(p, delta, counters = {}) {
  p.score += delta;
  const upd = { score: p.score };
  for (const [k, v] of Object.entries(counters)) { p[k] = (p[k] || 0) + v; upd[k] = p[k]; }
  await sb.from('game_players').update(upd).eq('game_id', id).eq('user_id', p.user_id);
}

// ───────────────────────── render ─────────────────────────
function render() {
  if (game.status === 'lobby') return renderLobby();
  renderRun();
}

function linksHTML() {
  return `<div class="panel stack links"><button class="btn primary" id="streamview" type="button">Open stream view</button>
    <p class="muted tiny">Share that window in Discord with sound on. Never share this console.</p>
    <div class="row" style="gap:6px"><button class="btn ghost sm" id="copyjoin" type="button">Copy player link</button>
      <button class="btn ghost sm" id="openplayer" type="button">Player view</button></div></div>`;
}

function dangerHTML() {
  if (game.status === 'done' && user.role !== 'admin') return '';
  return `<details class="panel more"><summary>More</summary><div class="stack" style="margin-top:10px">
    <button class="btn bad sm" id="delgame" type="button" style="align-self:flex-start">Delete this game</button>
    <p class="muted tiny">Removes the game, its players and scores, buzzes and log. ${game.is_test ? '' : 'Clues it used go back in your pool.'}</p></div></details>`;
}

// Ranked lobby: who can't cover the buy-in (checked by the database; amounts stay private)
let short = new Set();
async function checkCover() {
  if (game.mode !== 'ranked' || game.is_test) { short = new Set(); return; }
  const { data } = await sb.rpc('lobby_can_cover', { p_game: id });
  const next = new Set((data || []).filter((r) => !r.covers).map((r) => r.user_id));
  if ([...next].join() !== [...short].join()) { short = next; render(); }
}
function payPanelHTML() {
  if (!game.mode || game.mode === 'legacy') return '';
  const n = seated().length;
  return `<div class="panel stack" style="gap:8px"><h2 style="margin:0;font-size:24px">${game.mode === 'championship' ? 'Prizes' : game.mode === 'qualifier' ? 'At stake' : 'Payout'}</h2><div>${modeChip(game)}${game.is_test ? ' <span class="muted tiny">Test game: nobody pays or banks anything</span>' : ''}</div>
    <p class="muted" style="margin:0">${n ? `If it starts now with ${n} player${n > 1 ? 's' : ''}:` : 'Pick players to see the payout.'}</p>${payoutNowHTML(game, n)}
    ${game.mode === 'ranked' ? '<p class="muted tiny" style="margin:0">Buy-ins come out when you start and are refunded in full if the game is cancelled.</p>' : ''}</div>`;
}

// The lobby, on one screen: who plays | the board | start. The board builds itself once the clue bank is
// loaded; each category is a dropdown to pin a different one, and Shuffle re-rolls everything not pinned.
const pins = { 1: [null, null, null, null, null, null], 2: [null, null, null, null, null, null] };
function renderLobby() {
  const count = seated().length;
  checkCover();
  main.innerHTML = `<div class="lobby-head"><h1>${esc(game.title || 'Game')}${game.is_test ? ' <span class="testtag">TEST</span>' : ''}</h1>${modeChip(game)}
      <span class="lobby-links"><button class="btn primary sm" id="streamview" type="button" title="Share that window in Discord with sound on. Never share this console.">Open stream view</button>
        <button class="btn ghost sm" id="copyjoin" type="button">Copy player link</button><button class="btn ghost sm" id="openplayer" type="button">Player view</button></span></div>
  <div class="lobby3">
    <section class="panel stack" aria-labelledby="st1"><h2 id="st1">1 · Who plays</h2>
      <p class="muted tiny" style="margin:0">Everyone in the lobby. Tick 1 to 6.</p>
      <ul class="plist">${players.map((p) => { const q = champSeats.has(p.user_id), barred = (game.mode === 'championship' && !q) || (game.mode === 'qualifier' && q);
        return `<li>${avatar(p.avatar_url, p.name)}<span style="flex:1;min-width:0">${esc(p.name)}${short.has(p.user_id) ? ' <span class="short" title="Not enough in the bank for this table">Can\'t cover the buy-in</span>' : ''}${game.season_id && q ? ' <span class="qual">Qualified</span>' : ''}</span>
        <label class="check" style="align-items:center"><input type="checkbox" data-seat="${p.user_id}" ${p.seat ? 'checked' : ''} ${(!p.seat && count >= 6) || (!p.seat && barred && !game.is_test) ? 'disabled' : ''} aria-label="${esc(p.name)} plays"></label></li>`; }).join('') || '<li class="muted">Nobody yet. Share the player link.</li>'}</ul>
      <div class="row" style="margin-top:auto"><button class="btn ghost sm" id="refresh">Refresh list</button>
        ${game.is_test && !players.some((p) => p.user_id === user.id) ? '<button class="btn ghost sm" id="joinme">Add me (test games)</button>' : ''}</div></section>
    <section class="panel stack" aria-labelledby="st2"><h2 id="st2">2 · The board</h2>
      ${pool ? buildControls() : `<p class="muted" style="margin:0">Loads the clue bank (hosts only) and builds a board. Clues the players at the table have already seen are kept off it where possible.</p><button class="btn primary" id="loadpool" style="align-self:flex-start">Load clue bank</button>`}</section>
    <section class="panel stack" aria-labelledby="st3"><h2 id="st3">3 · Start</h2>
      ${payPanelHTML()}
      <ul class="ready"><li class="${count ? 'ok' : ''}">${count ? `${count} player${count > 1 ? 's' : ''} ticked` : 'Tick at least one player'}</li><li class="${draft ? 'ok' : ''}">${draft ? 'Board built' : 'Build a board'}</li></ul>
      <button class="btn primary start-btn" id="start" ${draft && count ? '' : 'disabled'}>Start the game</button>
      <div class="lobby-foot"><div id="side-snd"></div>${game.status === 'done' && user.role !== 'admin' ? '' : '<button class="btn ghost sm del-link" id="delgame" type="button">Delete game</button>'}</div></section>
  </div>`;
  $('side-snd').appendChild(sndEl);
  main.querySelectorAll('[data-seat]').forEach((cb) => cb.addEventListener('change', () => toggleSeat(cb.dataset.seat, cb.checked)));
  $('refresh').addEventListener('click', async () => { players = await loadPlayers(id); render(); });
  $('joinme')?.addEventListener('click', async () => {
    const { error } = await sb.from('game_players').insert({ game_id: id, user_id: user.id });
    if (error) return toast(error.message, 'bad');
    players = await loadPlayers(id); render();
  });
  $('loadpool')?.addEventListener('click', async (e) => {
    e.target.disabled = true; e.target.textContent = 'Loading…';
    try { pool = await loadPool(user.id, (n) => (e.target.textContent = `Loading… ${n} clues`)); } catch (err) { toast(err.message, 'bad'); }
    if (pool && source === 'bank') doBuild(); else render();
  });
  $('build')?.addEventListener('click', doBuild);
  $('shuffle')?.addEventListener('click', () => { pins[1].fill(null); pins[2].fill(null); doBuild(); });
  main.querySelectorAll('select[data-r]').forEach((sel) => sel.addEventListener('change', () => { pins[sel.dataset.r][+sel.dataset.i] = sel.value || null; doBuild(); }));
  main.querySelectorAll('[data-src]').forEach((b) => b.addEventListener('click', async () => {
    source = b.dataset.src; draft = null; render();
    if (source === 'mine' && !myBoards) {
      const { data, error } = await sb.from('qm_boards').select('id,title,data').eq('owner', user.id).order('updated_at', { ascending: false });
      if (error) toast(error.message, 'bad');
      myBoards = data || []; boardPick ||= myBoards[0]?.id || ''; render();
    }
    if (source === 'bank' && pool) doBuild();
  }));
  $('myboard')?.addEventListener('change', (e) => { boardPick = e.target.value; });
  $('start')?.addEventListener('click', startGame);
}

let fill1 = null, fill2 = null;
function buildControls() {
  fill1 ??= fillable(pool, 1); fill2 ??= fillable(pool, 2);
  const pickSrc = isQM ? `<div class="tabs" role="tablist" aria-label="Board source" style="margin:0"><button role="tab" data-src="bank" aria-selected="${source === 'bank'}">From the bank</button><button role="tab" data-src="mine" aria-selected="${source === 'mine'}">From my boards</button></div>` : '';
  if (isQM && source === 'mine') {
    const ranked = game.mode === 'ranked' && !game.is_test;
    if (ranked) return pickSrc + '<p class="muted" style="margin:0">Boards from My boards are for unranked games. Make an unranked game to use one.</p>';
    if (!myBoards) return pickSrc + '<p class="muted" style="margin:0">Loading your boards…</p>';
    if (!myBoards.length) return pickSrc + '<p class="muted" style="margin:0">You haven\'t saved any boards yet. Make one in <a href="boards.html" target="_blank" rel="noopener">My boards</a>.</p>';
    return `${pickSrc}<label style="display:grid;gap:4px;max-width:420px">Your board<select id="myboard">${myBoards.map((b) => `<option value="${esc(b.id)}" ${b.id === boardPick ? 'selected' : ''}>${esc(b.title)}</option>`).join('')}</select></label>
      <p class="muted tiny" style="margin:0">Your written clues stay where you put them; empty rows and columns come from the bank (kept clear of clues the players at the table have seen).</p>
      <button class="btn primary" id="build" style="align-self:flex-start">${draft ? 'Rebuild board' : 'Build board'}</button>
      ${draft ? previewHTML() : ''}`;
  }
  // a category tile: the drafted category shows; open it to pin a different one (or go back to random)
  const tile = (r, i, list) => {
    const now = draft?.['round' + r]?.categories?.[i], pin = pins[r][i];
    // shrink the name to fit its tile: the longest word sets the size (container units in the CSS)
    const label = pin || now || 'Random', w = Math.max(6, ...label.split(/\s+/).map((x) => x.length));
    return `<div class="cat-cell" style="--w:${w}"><select class="cat-tile${pin ? ' pinned' : ''}" data-r="${r}" data-i="${i}" aria-label="Round ${r === 1 ? 'one' : 'two'}, category ${i + 1}${now ? ': ' + esc(now) : ''}">
      <option value="">${pin ? 'Random' : esc(now || 'Random')}</option>${list.map((n) => `<option ${pin === n ? 'selected' : ''}>${esc(n)}</option>`).join('')}</select></div>`;
  };
  return `${pickSrc}
    <div class="lobby-round"><span>Round one</span><div class="cat-row">${[0, 1, 2, 3, 4, 5].map((i) => tile(1, i, fill1)).join('')}</div></div>
    <div class="lobby-round"><span>Round two</span><div class="cat-row">${[0, 1, 2, 3, 4, 5].map((i) => tile(2, i, fill2)).join('')}</div></div>
    ${draft ? `<div class="lobby-final"><span>Final</span><strong>${esc(draft.final.category)}</strong></div>` : ''}
    <p class="muted tiny" style="margin:0">Open a category to pick a different one; gold ones are pinned. ${pool.clues.length} clues loaded${seated().length ? `; ${tableSeen} of them already seen by the players at the table, kept off the board where possible` : ''}.</p>
    <button class="btn ghost sm" id="shuffle" style="align-self:flex-start;margin-top:auto">Shuffle the rest</button>`;
}

// boards are built around what the seated players have already seen (patch 041); builtFor remembers who that was
let builtFor = '', tableSeen = 0;
const seatedKey = () => seated().map((p) => p.user_id).sort().join(',');
async function doBuild() {
  try {
    const key = seatedKey(), forT = await forTable(pool, seated().map((p) => p.user_id));
    if (isQM && source === 'mine') {
      boardPick = $('myboard')?.value || boardPick;
      const b = myBoards.find((x) => x.id === boardPick);
      if (!b) throw new Error('Pick one of your boards.');
      draft = buildCustom(forT, b.data || {}, b.id, user.id);
    } else draft = buildGame(forT, { round1: pins[1].slice(), round2: pins[2].slice() });
    draft.clues.forEach((c, k) => answers.set(k, c));
    if (draft.final) answers.set(draft.final.id, draft.final);
    builtFor = key; tableSeen = forT.seen.size;
  } catch (err) { toast(err.message, 'bad'); draft = null; }
  loadWriters().then(render);
  render();
}

function previewHTML() {
  const col = (r) => draft['round' + r].categories.map((c) => `<li>${esc(c)}</li>`).join('');
  return `<div class="row" style="align-items:flex-start;gap:30px"><div><strong>Round one</strong><ol>${col(1)}</ol></div>
    <div><strong>Round two</strong><ol>${col(2)}</ol></div>
    <div><strong>Final</strong><p style="margin:6px 0">${esc(draft.final.category)}</p></div></div>`;
}

// Seating runs one change at a time from fresh data: two quick ticks used to both take seat 1 (Dec 6).
// The database refuses a taken seat too (patch 022).
let seatQueue = Promise.resolve();
function toggleSeat(userId, on) {
  main.querySelectorAll('[data-seat]').forEach((cb) => { cb.disabled = true; });
  seatQueue = seatQueue.then(async () => {
    players = await loadPlayers(id);
    const used = new Set(seated().map((p) => p.seat));
    let seat = null;
    if (on) { for (let s = 1; s <= 6; s++) if (!used.has(s)) { seat = s; break; } if (!seat) return toast('Six contestants max.', 'bad'); }
    const { error } = await sb.from('game_players').update({ seat }).eq('game_id', id).eq('user_id', userId);
    if (error) toast(error.message, 'bad');
  }).catch((e) => toast(e.message, 'bad')).finally(async () => { players = await loadPlayers(id); render(); });
}

async function startGame() {
  if (!draft) return;
  // players who sat down after the board was built: swap out clues they've already seen (same categories)
  if (seatedKey() !== builtFor) {
    try {
      const forT = await forTable(pool, seated().map((p) => p.user_id));
      const n = freshen(draft, forT);
      draft.clues.forEach((c, k) => answers.set(k, c));
      builtFor = seatedKey(); tableSeen = forT.seen.size;
      if (n) toast(`Swapped ${n} clue${n === 1 ? '' : 's'} someone at the table had already seen.`);
    } catch (e) { /* keep the board as it is */ }
  }
  const writers = new Map(seated().map((p) => [p.user_id, p.name]));
  const own = [...draft.clues.values(), draft.final].find((c) => c?.suggested_by && writers.has(c.suggested_by));
  if (own) return toast(`${writers.get(own.suggested_by)} wrote a clue on this board. Build it again so they don't get their own clue.`, 'bad');
  const board = { round1: draft.round1, round2: draft.round2, final: draft.final.id };
  const custom = draft.custom && Object.keys(draft.custom).length ? draft.custom : null;    // written on My boards
  if (custom && game.mode === 'ranked' && !game.is_test) return toast('Boards from My boards are for unranked games.', 'bad');
  const { error: e1 } = await sb.from('game_secrets').upsert({ game_id: id, board, daily_doubles: draft.dd, ...(custom ? { custom } : {}) });
  if (e1) return toast(e1.message, 'bad');
  secrets = { board, daily_doubles: draft.dd, custom };
  // Starting takes the ranked buy-ins; the database refuses if a seated player can't cover theirs.
  const { error: e2 } = await sb.from('games').update({ status: 'round1', started_at: new Date().toISOString() }).eq('id', id);
  if (e2) return toast(e2.message, 'bad');
  game.status = 'round1';
  await sb.from('game_players').delete().eq('game_id', id).is('seat', null); // lobby watchers who weren't picked
  players = await loadPlayers(id);
  await save(roundState(1, null));   // who picks first is decided by the spin after the categories
  note('Game started');
}

function roundState(round, control) {
  const categories = secrets.board['round' + round].categories;
  return { phase: 'intro', intro: { i: -1, blurbs: categories.map((c) => info(c).blurb) }, round, categories,
    values: round === 1 ? R1_VALUES : R2_VALUES, taken: [0, 1, 2, 3, 4, 5].map(() => [false, false, false, false, false]),
    control_seat: control, clue: null, armed_seq: 0, timer: null };
}

// ───────────────────────── running the game ─────────────────────────
function current() { return st.clue ? answers.get(st.clue.id) : null; }

function renderRun() {
  document.body.classList.add('run');
  ensureLivePoll();
  const c = current();
  let bar = '', visual = '', scroll = false;
  if (st.phase === 'intro') {
    const i = st.intro.i, inf = info(st.categories[i]);
    bar = `<div class="bar-info">${i < 0 ? '<span class="muted">Welcome everyone, then show the categories one at a time.</span>'
        : inf.host ? `<span class="muted">Judging:</span> ${esc(inf.host)}` : ''}</div>
      <div class="bar-btns">${i < 5 ? `<button class="btn primary" id="nextcat">${i < 0 ? 'Show the first category' : 'Next category'}</button>` : ''}
        <button class="btn ${i >= 5 ? 'primary' : 'ghost'}" id="startround">${i >= 5 ? 'Start the round' : 'Skip to the board'}</button></div>`;
    visual = introHTML(st);
  } else if (st.phase === 'spin') {
    const sp = spinState(st.spin), w = sp?.landed ? bySeat(sp.seat) : null;
    bar = `<div class="bar-info">${!st.spin ? '<span>Who picks first? Spin, and it lands on a random player.</span>'
        : w ? `<span><strong>${esc(w.name)}</strong> picks first.</span>` : '<span class="muted">Spinning…</span>'}</div>
      <div class="bar-btns">${!st.spin ? '<button class="btn primary" id="spin">Spin for first pick</button>'
        : `<button class="btn primary" id="startboard" ${w ? '' : 'disabled'}>Go to the board</button>`}</div>`;
    visual = spinHTML(st, players) + podiumsHTML(players, st);
    clearTimeout(spinTimer); if (sp && !sp.landed) spinTimer = setTimeout(render, sp.nextIn + 10);
  } else if (st.phase === 'board') {
    const pk = game.board_pick, who = esc(bySeat(st.control_seat)?.name || 'the player');
    bar = `<div class="bar-info">${pk ? `<span class="pickmsg"><strong>${who}</strong> picked <strong>${esc(st.categories[pk.col])}</strong> for <strong>${gp(st.values[pk.row])}</strong>. Click it to open it.</span>`
        : `<span>Click the square <strong>${who}</strong> picks.</span>`} <span class="muted">Gold outlines are Daily Doubles; only you see them.</span></div>
      <div class="bar-btns"><button class="btn ghost sm" id="endround">End round now</button></div>`;
    visual = boardHTML(st, { clickable: true, ddMarks: secrets.daily_doubles['round' + st.round], pick: pk });
  } else if (['clue', 'dd', 'answer', 'reveal'].includes(st.phase)) ({ bar, visual } = clueControls(c));
  else if (st.phase === 'round_end') {
    bar = `<div class="bar-info"><strong>${st.round === 1 ? 'Round one is done.' : 'Round two is done.'}</strong></div>
      <div class="bar-btns">${st.round === 1 ? '<button class="btn primary" id="r2">Start round two</button>' : '<button class="btn primary" id="fin">Go to the Final</button>'}</div>`;
    visual = boardHTML(st);
  } else if (st.phase?.startsWith('final') || st.phase === 'done' || st.phase === 'tiebreak') { ({ bar, visual } = finalControls()); scroll = true; }
  const keep = { vis: main.querySelector('.visual')?.scrollTop || 0, page: window.scrollY,
    open: [...main.querySelectorAll('details[open]')].map((d) => d.id || d.querySelector('summary')?.textContent) };
  main.innerHTML = `<div class="run-head"><h1>${esc(game.title || 'Game')}${game.is_test ? ' <span class="testtag">TEST</span>' : ''}</h1>
      <span class="muted">${st.phase === 'done' ? 'Finished' : String(st.phase || '').startsWith('final') || st.phase === 'tiebreak' ? 'Final' : st.round === 2 ? 'Round two' : 'Round one'}</span></div>
    <div class="run-grid"><div class="run-left"><div class="bar">${bar}</div><div class="visual${scroll ? ' scroll' : ''}">${visual}</div></div>
    <div class="run-side">${scorePanel()}${linksHTML()}<div class="panel log-panel"><strong>Log</strong><div class="log">${log.map(esc).join('<br>')}</div></div>
      <div id="side-snd"></div>${dangerHTML()}</div></div>`;
  $('side-snd').appendChild(sndEl);
  fitClues(main);
  // a redraw within the same step keeps where you'd scrolled to; a new step starts at the top
  const stepKey = st.phase + '|' + (st.clue?.id || '') + '|' + (st.final?.reveal?.length ?? '');
  if (stepKey === lastStepKey) {
    const v = main.querySelector('.visual'); if (v) v.scrollTop = keep.vis;
    window.scrollTo(0, keep.page);
    main.querySelectorAll('details').forEach((d) => { if (keep.open.includes(d.id || d.querySelector('summary')?.textContent)) d.open = true; });
  }
  lastStepKey = stepKey;
  wire();
}
let lastStepKey = '';

function clueControls(c) {
  const cl = st.clue;
  const buzzer = cl.buzz_seat ? bySeat(cl.buzz_seat) : null;
  const ctl = bySeat(st.control_seat);
  let btns = '';
  if (st.phase === 'dd') {
    const max = Math.max(ctl?.score || 0, roundVals()[4]);
    const quick = [...new Set([...roundVals().filter((v) => v <= max), max])];
    const form = `<form id="ddw" class="stack" style="gap:8px;margin-top:8px"><div class="row"><label for="ddv">Wager (0 to ${gp(max)})</label>
      <input id="ddv" type="text" inputmode="decimal" autocomplete="off" required placeholder="e.g. 500k or 1M" style="width:180px">
      <span id="ddp" class="muted" aria-live="polite"></span><button class="btn ghost sm">Use this wager</button></div>
      <div class="row" style="gap:6px">${quick.map((v) => `<button type="button" class="btn ghost xs" data-ddq="${v}">${v === max && max !== roundVals()[4] ? 'All in · ' : ''}${gp(v)}</button>`).join('')}</div></form>`;
    btns = liveDD != null
      ? `<span class="dd-in"><strong>${esc(ctl?.name)}</strong> wagered <span class="amt">${gp(liveDD)}</span></span>
         <button class="btn primary" id="ddgo">Show the clue</button>
         <details class="ddfor"><summary>Change it</summary>${form}</details>`
      : `<span class="muted">Waiting for <strong>${esc(ctl?.name)}</strong> to lock in a wager…</span>
         <details class="ddfor"><summary>Enter it for them</summary>${form}</details>`;
  } else if (st.phase === 'clue' && cl.dd) {
    btns = `<button class="btn good" data-judge="1">${esc(ctl?.name)} is right (+${gp(cl.wager)})</button><button class="btn bad" data-judge="0">Wrong (−${gp(cl.wager)})</button>`;
  } else if (st.phase === 'clue') {
    if (cl.media_url) clipLength(cl.media_url);   // read the clip's length ahead of the press
    btns = `${cl.media_url ? `<button class="btn ghost clipbtn" id="play">${clipLabel(cl.media_url)}</button>` : ''}
      ${st.armed_seq ? '<button class="btn ghost" id="disarm">Close buzzers</button>' : `<button class="btn primary" id="arm">${cl.locked?.length ? 'Re-open buzzers' : 'Open buzzers'}</button>`}
      <button class="btn ghost" id="timeup">Nobody got it: show answer</button>`;
  } else if (st.phase === 'answer') {
    btns = `<button class="btn good" data-judge="1">${esc(buzzer?.name)} is right (+${gp(cl.value)})</button><button class="btn bad" data-judge="0">Wrong (−${gp(cl.value)})</button>`;
  } else if (st.phase === 'reveal') btns = `<button class="btn primary" id="back">Back to the board</button>`;
  const ans = c ? `<div class="bar-ans"><span class="muted">Answer</span> <span class="a">${esc(c.answer)}</span>
      ${c.host_notes ? `<span class="muted note">${esc(c.host_notes)}</span>` : ''}${creditNote(c)}</div>` : '';
  const buzzInfo = (buzzer ? `<div class="bar-buzz">${esc(buzzer.name)} buzzed${cl.reaction != null ? ` in ${cl.reaction} ms` : ''}</div>` : '')
    + (cl.said ? `<div class="bar-said">Typed: <strong>${esc(cl.said)}</strong></div>` : '');
  return {
    bar: `<div class="bar-info">${ans}${buzzInfo}</div><div class="bar-btns">${btns}${isMine(cl.id) ? '' : '<button class="btn ghost sm" id="flag" title="Flag this clue as bad">Flag clue</button>'}</div>`,
    visual: `<div class="clue-screen"><div class="clue-meta"><span>${esc(cl.category)}</span><span>${tierChip(cl.tier)}${cl.dd ? 'Daily Double' + (cl.wager != null ? ' · ' + gp(cl.wager) : '') : gp(cl.value)}</span></div>
      <div class="clue-text">${esc(c?.clue || '')}</div>
      ${st.phase === 'reveal' && c ? `<div class="clue-answer">${esc(c.answer)}</div>${creditHTML(cl.by)}` : ''}${timerHTML(st)}</div>` };
}

const creditNote = (c) => (c?.suggested_by ? `<span class="muted note">Clue by <strong>${esc(byOf(c).name)}</strong>, credited on the reveal</span>` : '');

function scorePanel() {
  return `<div class="panel scores"><strong>Scores</strong><ul class="plist">${seated().map((p) => `<li>
    <div class="srow">${avatar(p.avatar_url, p.name, 22)}<span class="sname">${esc(p.name)}</span>${st.control_seat === p.seat ? '<span class="ctl-badge">control</span>' : ''}
      <strong style="color:${p.score < 0 ? 'var(--bad)' : 'var(--gold)'}">${gp(p.score)}</strong></div>
    <div class="adj"><button class="btn ghost xs" data-adj="${p.seat}" data-d="-200000" aria-label="Take 200k from ${esc(p.name)}">−200k</button>
      <button class="btn ghost xs" data-adj="${p.seat}" data-d="200000" aria-label="Give ${esc(p.name)} 200k">+200k</button>
      ${st.control_seat === p.seat ? '' : `<button class="btn ghost xs" data-ctl="${p.seat}">Give control</button>`}</div></li>`).join('')}</ul></div>`;
}

function wire() {
  main.querySelectorAll('button.cell').forEach((b) => b.addEventListener('click', () => pickCell(+b.dataset.col, +b.dataset.row)));
  $('nextcat')?.addEventListener('click', () => save({ intro: { ...st.intro, i: st.intro.i + 1 } }));
  $('startround')?.addEventListener('click', () => {
    if (st.round === 1 && st.control_seat == null) return save({ phase: 'spin', intro: null, spin: null });
    audio.fx('pick'); save({ phase: 'board', intro: null }); });
  $('spin')?.addEventListener('click', (e) => {
    e.currentTarget.disabled = true;
    const seats = active().map((p) => p.seat).sort((a, b) => a - b);
    const winner = seats[fairPick(seats.length)];
    save({ spin: { id: Date.now().toString(36), seats, winner }, control_seat: winner });
  });
  $('startboard')?.addEventListener('click', () => { audio.fx('pick'); save({ phase: 'board', spin: null }); });
  $('endround')?.addEventListener('click', () => confirm('End this round now?') && endRound());
  $('r2')?.addEventListener('click', startRound2);
  $('fin')?.addEventListener('click', startFinal);
  $('arm')?.addEventListener('click', arm);
  $('disarm')?.addEventListener('click', () => save({ armed_seq: 0, timer: null }));
  $('timeup')?.addEventListener('click', () => reveal('Nobody got it'));
  $('back')?.addEventListener('click', backToBoard);
  $('play')?.addEventListener('click', playClip);
  $('flag')?.addEventListener('click', flag);
  $('ddgo')?.addEventListener('click', () => ddShow(liveDD));
  $('ddw')?.addEventListener('submit', (e) => { e.preventDefault(); ddShow(parseGP($('ddv').value)); });
  $('ddv')?.addEventListener('input', () => { const v = parseGP($('ddv').value); $('ddp').textContent = $('ddv').value.trim() ? (Number.isNaN(v) ? 'Add k or M, e.g. 500k' : '= ' + gp(v)) : ''; });
  main.querySelectorAll('[data-ddq]').forEach((b) => b.addEventListener('click', () => { $('ddv').value = gp(+b.dataset.ddq).replace('−', '-'); $('ddv').dispatchEvent(new Event('input')); }));
  main.querySelectorAll('[data-judge]').forEach((b) => b.addEventListener('click', () => judge(b.dataset.judge === '1')));
  main.querySelectorAll('[data-adj]').forEach((b) => b.addEventListener('click', async () => {
    const p = bySeat(+b.dataset.adj); await setScore(p, +b.dataset.d); event('adjust', { delta: +b.dataset.d }, null, p.user_id); note(`Adjusted ${p.name} by ${gp(+b.dataset.d)}`); render(); }));
  main.querySelectorAll('[data-ctl]').forEach((b) => b.addEventListener('click', () => save({ control_seat: +b.dataset.ctl })));
  wireFinal();
}

async function pickCell(col, row) {
  // the player locked in a different square on their screen: check before opening this one
  const pk = st.phase === 'board' ? game.board_pick : null;
  if (pk && (pk.col !== col || pk.row !== row)
      && !confirm(`${bySeat(pk.seat)?.name || 'The player'} picked ${st.categories[pk.col]} for ${gp(st.values[pk.row])}.\n\nOpen ${st.categories[col]} for ${gp(st.values[row])} instead?`)) return;
  game.board_pick = null;
  const cid = secrets.board['round' + st.round].cells[col][row];
  const c = answers.get(cid);
  const dd = secrets.daily_doubles['round' + st.round].some(([x, y]) => x === col && y === row);
  const clue = { id: cid, col, row, value: st.values[row], category: st.categories[col], dd, tier: c.tier, locked: [], buzz_seat: null,
    text: dd ? null : displayText(c), media_url: c.media?.audio ? clipUrl(c.media.audio) : null, answer: null };
  if (!game.is_test && !isMine(cid)) sb.rpc('record_served', { p_clues: [cid] }).then(() => {});
  event('pick', { col, row, dd, round: st.round }, cid);
  note(`${st.categories[col]} for ${gp(st.values[row])}${dd ? ' (Daily Double)' : ''}`);
  audio.fx(dd ? 'dd' : 'pick');
  if (dd) { liveDD = null; await sb.from('game_players').update({ dd_wager: null }).eq('game_id', id); }
  await save({ phase: dd ? 'dd' : 'clue', clue, armed_seq: 0, timer: null });
}
// How long players get. The Final stays at 30 seconds to match the Final song.
const BUZZ_MS = 10000, ANSWER_MS = 10000, DD_ANSWER_MS = 20000;
const displayText = (c) => (c.from ? `${c.from}: ` : '') + c.clue;

async function ddShow(wager) {
  const ctl = bySeat(st.control_seat);
  const max = Math.max(ctl?.score || 0, roundVals()[4]);
  if (!(wager >= 0 && wager <= max)) return toast(Number.isNaN(wager) ? 'Type the wager like 500k or 1M' : `Wager must be 0 to ${gp(max)}`, 'bad');
  event('dd_wager', { wager, score_before: ctl?.score ?? 0, round: st.round }, st.clue.id, ctl?.user_id);
  await save({ phase: 'clue', clue: { ...st.clue, wager, text: displayText(current()) }, timer: { id: 'dd' + Date.now(), kind: 'answer', ms: DD_ANSWER_MS } });
}

// While a Daily Double waits for a wager, or a contestant may type an answer, check what they've sent.
let livePoll = null, liveDD = null;
function ensureLivePoll() {
  const need = st.phase === 'dd' || st.phase === 'answer' || (st.phase === 'clue' && st.clue?.dd && st.clue?.wager != null);
  if (need && !livePoll) { livePoll = setInterval(pollLive, 800); pollLive(); }
  if (!need && livePoll) { clearInterval(livePoll); livePoll = null; }
}
async function pollLive() {
  const { data } = await sb.from('game_players').select('user_id, seat, dd_wager, answer_text, answer_tag').eq('game_id', id);
  if (!data) return;
  const cl = st.clue;
  if (!cl) return;
  if (st.phase === 'dd') {
    const w = data.find((x) => x.seat === st.control_seat)?.dd_wager ?? null;
    if (w !== liveDD) { liveDD = w; if (w != null) { audio.fx('wager'); note(`${bySeat(st.control_seat)?.name} wagered ${gp(w)}`); } render(); }
    return;
  }
  const seat = st.phase === 'answer' ? cl.buzz_seat : st.control_seat;
  const tag = cl.id + ':' + (st.phase === 'answer' ? (st.armed_seq_last || 0) : 'dd');
  const row = data.find((x) => x.seat === seat && x.answer_tag === tag);
  if (row?.answer_text && row.answer_text !== cl.said) {
    note(`${bySeat(seat)?.name} typed: ${row.answer_text}`);
    await save({ clue: { ...st.clue, said: row.answer_text } });
  }
}

// Buzzers: bump the sequence number, save it (so the buzz RPC accepts it), then broadcast for speed.
async function arm() {
  const seq = (st.armed_seq_last || 0) + 1;
  await save({ armed_seq: seq, armed_seq_last: seq, timer: { id: 'b' + seq, kind: 'buzz', ms: BUZZ_MS } });
  channel?.send({ type: 'broadcast', event: 'arm', payload: { seq } });
  audio.fx('open');
  clearTimeout(buzzTimer);
  buzzTimer = setTimeout(() => { if (st.armed_seq === seq && st.phase === 'clue') reveal("Time's up"); }, BUZZ_MS);
  watchBuzzes(seq);
}

function watchBuzzes(seq) {
  let first = null; const got = new Map();
  const consider = (b) => {
    if (b.clue_seq !== seq || st.armed_seq !== seq) return;
    const p = players.find((x) => x.user_id === b.user_id);
    if (!p?.seat || st.clue.locked.includes(p.seat)) return;
    got.set(b.user_id, b);
    if (!first) { first = performance.now(); setTimeout(decide, 450); } // short window so a faster reaction that arrives a bit later still wins
  };
  const decide = async () => {
    if (st.armed_seq !== seq) return;
    const win = [...got.values()].sort((a, b) => a.reaction_ms - b.reaction_ms)[0];
    const p = players.find((x) => x.user_id === win.user_id);
    clearTimeout(buzzTimer); clearInterval(poll); sub?.unsubscribe();
    for (const b of got.values()) { const q = players.find((x) => x.user_id === b.user_id); if (q) { q.buzz_count = (q.buzz_count || 0) + 1; } }
    const best = Math.min(p.best_reaction_ms ?? 99999, win.reaction_ms);
    await sb.from('game_players').update({ buzz_count: p.buzz_count, best_reaction_ms: best }).eq('game_id', id).eq('user_id', p.user_id);
    p.best_reaction_ms = best;
    event('buzz', { reaction_ms: win.reaction_ms, others: [...got.values()].filter((b) => b !== win).map((b) => b.reaction_ms) }, st.clue.id, p.user_id);
    note(`${p.name} buzzed (${win.reaction_ms} ms)`);
    audio.fx('buzzIn');
    await save({ phase: 'answer', armed_seq: 0, clue: { ...st.clue, buzz_seat: p.seat, reaction: win.reaction_ms, said: null }, timer: { id: 'a' + seq, kind: 'answer', ms: ANSWER_MS } });
  };
  const sub = sb.channel('buzz-' + id + '-' + seq)
    .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'buzzes', filter: 'game_id=eq.' + id }, (m) => consider(m.new))
    .subscribe();
  const poll = setInterval(async () => {   // backup in case a change event is slow or dropped
    if (st.armed_seq !== seq) { clearInterval(poll); sub.unsubscribe(); return; }
    const { data } = await sb.from('buzzes').select('*').eq('game_id', id).eq('clue_seq', seq);
    (data || []).forEach(consider);
  }, 350);
}

async function judge(right) {
  const cl = st.clue;
  const seat = cl.dd ? st.control_seat : cl.buzz_seat;
  const p = bySeat(seat);
  const amt = cl.dd ? cl.wager : cl.value;
  await setScore(p, right ? amt : -amt, right ? { correct_count: 1 } : { wrong_count: 1 });
  event('judge', { right, amount: amt, dd: !!cl.dd, round: st.round, score_after: p.score }, cl.id, p.user_id);
  note(`${p.name} ${right ? 'right' : 'wrong'} (${right ? '+' : '−'}${gp(amt)})`);
  audio.fx(right ? 'right' : 'wrong');
  st.last = { kind: right ? 'right' : 'wrong', n: (st.last?.n || 0) + 1 };
  if (right) return reveal(null, { control_seat: seat });
  if (cl.dd) return reveal(null);
  const locked = [...cl.locked, seat];
  if (active().every((p) => locked.includes(p.seat))) return reveal(null, {}, locked);
  await save({ phase: 'clue', clue: { ...cl, locked, buzz_seat: null, said: null }, timer: null });
  await arm();                      // wrong: the buzzers re-open straight away for everyone still in
}

async function reveal(why, extra = {}, locked) {
  clearTimeout(buzzTimer);
  const c = current();
  if (why) { note(why); audio.fx('timeUp'); st.last = { kind: 'timeup', n: (st.last?.n || 0) + 1 }; }
  await save({ phase: 'reveal', armed_seq: 0, timer: null, clue: { ...st.clue, answer: c.answer, also: alsoOf(c), by: byOf(c), locked: locked || st.clue.locked }, ...extra });
}

async function backToBoard() {
  const taken = st.taken.map((col) => col.slice());
  taken[st.clue.col][st.clue.row] = true;
  const done = taken.every((col) => col.every(Boolean));
  if (done) audio.fx('roundEnd');
  await save({ phase: done ? 'round_end' : 'board', taken, clue: null, timer: null });
}
const endRound = () => save({ phase: 'round_end', clue: null, timer: null });

async function startRound2() {
  const low = active().slice().sort((a, b) => a.score - b.score)[0];
  game.status = 'round2';
  await sb.from('games').update({ status: 'round2' }).eq('id', id);
  await save(roundState(2, low.seat));
  note('Round two');
}

// The play button fills up as the clip plays on the big board (timed here from the press; the board starts it a moment later).
let clipPlay = null;                 // { url, t0 } for the clip playing now
const clipLen = new Map();           // url -> seconds (null while loading)
function clipLength(url) {
  if (clipLen.has(url)) return clipLen.get(url);
  clipLen.set(url, null);
  const a = new Audio(); a.preload = 'metadata';
  a.addEventListener('loadedmetadata', () => { if (isFinite(a.duration)) clipLen.set(url, a.duration); }, { once: true });
  a.src = url;
  return null;
}
function clipProgress(url) {
  if (!clipPlay || clipPlay.url !== url) return null;
  const len = clipLen.get(url) || 10;
  const p = Math.min(1, (performance.now() - clipPlay.t0) / 1000 / len);
  return { p, left: Math.max(0, Math.ceil(len * (1 - p))) };
}
function clipLabel(url) {
  const pr = clipProgress(url);
  if (!pr) return 'Play the clip on the big board';
  return pr.p < 1 ? `Playing on the big board · ${pr.left}s` : 'Play the clip again';
}
function clipTick() {
  const b = $('play'), url = st.clue?.media_url, pr = url && clipProgress(url);
  if (b && pr) {
    b.style.setProperty('--p', pr.p);
    b.classList.toggle('playing', pr.p < 1);
    const t = clipLabel(url); if (b.textContent !== t) b.textContent = t;
  }
  if (pr && pr.p < 1) requestAnimationFrame(clipTick);
}
async function playClip() {
  clipPlay = { url: st.clue?.media_url, t0: performance.now() };
  requestAnimationFrame(clipTick);
  await save({ play_nonce: (st.play_nonce || 0) + 1 });
  channel?.send({ type: 'broadcast', event: 'play', payload: {} });
}

async function flag() {
  const why = prompt('What\'s wrong with this clue? (optional)') ?? null;
  if (why === null) return;
  const { error } = await sb.rpc('flag_clue', { p_clue: st.clue.id, p_game: id, p_note: why || null });
  toast(error ? error.message : 'Flagged. The admin will see it.', error ? 'bad' : '');
}

// ───────────────────────── Final ─────────────────────────
async function startFinal() {
  const fc = answers.get(secrets.board.final);
  const eligible = active().filter((p) => p.score > 0).map((p) => p.seat);
  game.status = 'final';
  await sb.from('games').update({ status: 'final' }).eq('id', id);
  await save({ phase: 'final_category', clue: null, timer: null, final: { category: fc.category, tier: fc.tier, eligible, locked: false } });
  note('Final: ' + fc.category);
  pollFinal();
}

async function pollFinal() {
  clearInterval(finalTimer);
  const tick = async () => {
    const { data } = await sb.rpc('host_final_answers', { p_game: id });
    const changed = JSON.stringify(data || []) !== JSON.stringify(finalAnswers);
    finalAnswers = data || [];
    if (changed && st.phase?.startsWith('final')) render();
  };
  await tick();
  finalTimer = setInterval(tick, 2000);
}

function finalControls() {
  const f = st.final || {};
  const fc = answers.get(secrets.board.final);
  const elig = active().filter((p) => f.eligible?.includes(p.seat));
  const row = (p) => finalAnswers.find((a) => a.user_id === p.user_id) || {};
  const ansLine = `<div class="bar-ans"><span class="muted">Answer</span> <span class="a">${esc(fc.answer)}</span>${creditNote(fc)}</div>`;
  if (st.phase === 'final_category') {
    const inN = elig.filter((p) => row(p).final_wager != null).length;
    return {
      bar: `<div class="bar-info"><div><strong>Final: ${esc(f.category)}</strong> · wagers in ${inN} of ${elig.length}</div>${ansLine}</div>
        <div class="bar-btns"><button class="btn primary" id="fclue">Show the clue (30 seconds)</button></div>`,
      visual: `<div class="panel stack"><h2 style="margin:0">Wagers</h2><ul class="plist">${elig.map((p) => `<li>${avatar(p.avatar_url, p.name, 24)}<span style="flex:1">${esc(p.name)}</span>${row(p).final_wager != null ? '<span style="color:var(--ok)">wager in</span>' : '<span class="muted">waiting</span>'}</li>`).join('')}</ul>
        <p class="muted" style="margin:0">Clue: ${esc(fc.clue)}</p></div>` };
  }
  if (st.phase === 'final_clue') {
    const ready = elig.every((p) => f.judged?.[p.seat] != null);
    return {
      bar: `<div class="bar-info">${ansLine}</div><div class="bar-btns">${f.locked
        ? `<button class="btn primary" id="freveal" ${ready ? '' : 'disabled'}>${ready ? 'Start the reveal' : 'Judge every answer first'}</button>`
        : '<span class="muted">Answers lock when the timer runs out.</span>'}</div>`,
      visual: `<div class="clue-screen final-host"><div class="clue-meta"><span>${esc(f.category)}</span><span>${tierChip(f.tier)}Final</span></div>
        <div class="clue-text">${esc(fc.clue)}</div>${timerHTML(st)}</div>${f.locked ? judgeList(elig, row) : ''}` };
  }
  if (st.phase === 'final_reveal' && revealNext()) {
    const nx = revealNext(), p = bySeat(nx.seat), a = row(p);
    const verdict = f.judged?.[nx.seat];
    const order = (f.order || []).map((seat) => { const e = (f.reveal || []).find((r) => r.seat === seat), q = bySeat(seat);
      return `<li>${esc(q?.name || 'Seat ' + seat)} <span class="muted">· ${e?.correct != null ? (e.correct ? 'right' : 'wrong') + ' · ' + gp(e.wager) : e ? 'answer up' : 'waiting'}</span></li>`; }).join('');
    return {
      bar: `<div class="bar-info"><div><strong>Final reveal</strong> · ${esc(p?.name || '')}${nx.step === 'verdict' ? ` was judged <strong style="color:${verdict ? 'var(--ok)' : 'var(--bad)'}">${verdict ? 'right' : 'wrong'}</strong> · wagered ${gp(a.final_wager || 0)}` : ' is next'}</div>${ansLine}</div>
        <div class="bar-btns"><button class="btn primary" id="fstep">${nx.step === 'answer' ? `Show ${esc(p?.name || 'their')}'s answer` : `Show the verdict (${verdict ? 'right' : 'wrong'})`}</button></div>`,
      visual: `${finalHTML(st, players)}<div class="panel stack" style="margin-top:14px"><h2 style="margin:0">Reveal order</h2><p class="muted" style="margin:0">Lowest score first, like the show.</p><ol>${order}</ol></div>` };
  }
  if (st.phase === 'final_reveal' || st.phase === 'done' || st.phase === 'tiebreak') {
    const ranked = active().slice().sort((a, b) => b.score - a.score);
    const tie = ranked.length > 1 && ranked[0].score === ranked[1].score && st.phase !== 'done';
    return {
      bar: `<div class="bar-info"><strong>${st.phase === 'done' ? 'Game over.' : st.phase === 'tiebreak' ? 'Tiebreaker clue is up. Read it out, then pick who got it.' : 'Final results are up.'}</strong>
          ${st.phase === 'done' ? `<span class="muted">${game.is_test ? 'Test game: nothing was saved to the hiscores.' : 'Scores are on the hiscores.'}</span>` : ''}</div>
        <div class="bar-btns">${st.phase === 'done' ? '' : tie && !st.winner_seat && !st.tie
          ? `${st.phase === 'tiebreak' ? '' : '<button class="btn primary" id="tiebreak">Tied for first: play a tiebreaker clue</button>'}`
          : `<button class="btn primary" id="finish">${game.is_test ? 'Finish test game' : 'Finish and save to hiscores'}</button>`}</div>`,
      visual: `${st.final?.reveal ? finalHTML({ ...st, tiebreak: null }, players) : ''}<div class="panel stack"${st.final?.reveal ? ' style="margin-top:14px"' : ''}><h2 style="margin:0">${st.phase === 'done' ? 'Final scores' : 'Standings'}</h2>
        <ol>${ranked.map((p) => `<li>${esc(p.name)} · ${gp(p.score)}${isWinner(st, p.seat) ? (st.tie ? ' · tied for the win' : ' · winner') : ''}</li>`).join('')}</ol>
        ${st.tiebreak ? `<div class="panel" style="background:var(--line)"><div>${esc(st.tiebreak.text)}</div><div class="bar-ans"><span class="muted">Answer</span> <span class="a">${esc(answers.get(st.tiebreak.id)?.answer || '')}</span>${creditNote(answers.get(st.tiebreak.id))}</div>
          <p>First tied player to answer right wins.</p><div class="ctrl">${ranked.filter((p) => p.score === ranked[0].score).map((p) => `<button class="btn good" data-tbwin="${p.seat}">${esc(p.name)} wins it</button>`).join('')}${['championship', 'qualifier'].includes(game.mode) ? '<button class="btn ghost" id="tbagain">Nobody got it: another clue</button>' : '<button class="btn ghost" id="tbtie">Nobody got it: it\'s a tie</button>'}</div></div>` : ''}</div>` };
  }
  return { bar: '', visual: '' };
}

function judgeList(elig, row) {
  return `<div class="final-grid">${elig.map((p) => { const a = row(p); const j = st.final.judged?.[p.seat];
    return `<div class="final-card"><strong>${esc(p.name)}</strong> · wagered ${gp(a.final_wager ?? 0)}
      ${a.final_drawing ? `<img src="${esc(a.final_drawing)}" alt="${esc(p.name)}'s drawing">` : ''}${a.final_answer ? `<p style="font-size:18px">${esc(a.final_answer)}</p>` : ''}
      ${!a.final_drawing && !a.final_answer ? '<p class="muted">No answer</p>' : ''}
      <div class="ctrl"><button class="btn ${j === true ? 'good' : 'ghost'} sm" data-fj="${p.seat}" data-v="1">Right</button><button class="btn ${j === false ? 'bad' : 'ghost'} sm" data-fj="${p.seat}" data-v="0">Wrong</button></div></div>`; }).join('')}</div>
`;
}

function wireFinal() {
  $('fclue')?.addEventListener('click', async () => {
    const fc = answers.get(secrets.board.final);
    if (!game.is_test && !isMine(fc.id)) sb.rpc('record_served', { p_clues: [fc.id] }).then(() => {});
    await save({ phase: 'final_clue', final: { ...st.final, text: fc.clue }, timer: { id: 'f' + Date.now(), kind: 'final', ms: 30000 } });
    setTimeout(async () => { audio.fx('locked'); await save({ final: { ...st.final, locked: true }, timer: null }); await pollFinal(); }, 30500);
  });
  main.querySelectorAll('[data-fj]').forEach((b) => b.addEventListener('click', () =>
    save({ final: { ...st.final, judged: { ...(st.final.judged || {}), [b.dataset.fj]: b.dataset.v === '1' } } })));
  $('freveal')?.addEventListener('click', finalReveal);
  $('fstep')?.addEventListener('click', (e) => { e.currentTarget.disabled = true; finalStep(); });
  $('finish')?.addEventListener('click', finish);
  $('tiebreak')?.addEventListener('click', tiebreak);
  $('tbagain')?.addEventListener('click', tiebreak);
  // a tiebreaker nobody gets ends it as a tie: the tied players share the win (not in championships or qualifiers)
  $('tbtie')?.addEventListener('click', async () => {
    const ranked = active().slice().sort((a, b) => b.score - a.score), tied = ranked.filter((p) => p.score === ranked[0].score).map((p) => p.seat);
    const c = answers.get(st.tiebreak.id);
    event('tiebreak', { tie: tied }, st.tiebreak.id);
    await save({ tie: tied, winner_seat: null, tiebreak: { ...st.tiebreak, answer: c?.answer || '', by: byOf(c) } }); finish(); });
  main.querySelectorAll('[data-tbwin]').forEach((b) => b.addEventListener('click', async () => {
    const c = answers.get(st.tiebreak.id);
    event('tiebreak', { winner_seat: +b.dataset.tbwin }, st.tiebreak.id, bySeat(+b.dataset.tbwin)?.user_id);
    await save({ winner_seat: +b.dataset.tbwin, tiebreak: { ...st.tiebreak, answer: c?.answer || '', by: byOf(c) } }); finish(); }));
}

// The Final reveal goes player by player, lowest score first (like the show):
// show their written answer, then the verdict (their wager lands then), then the next player; standings come last.
function revealNext() {
  const f = st.final || {}, rev = f.reveal || [], last = rev[rev.length - 1];
  if (last && last.correct == null) return { seat: last.seat, step: 'verdict' };
  const seat = (f.order || []).find((x) => !rev.some((r) => r.seat === x));
  return seat ? { seat, step: 'answer' } : null;
}

async function finalReveal() {
  clearInterval(finalTimer);
  await pollFinal(); clearInterval(finalTimer);   // the latest answers, then stop polling
  const order = active().filter((x) => st.final.eligible.includes(x.seat))
    .sort((a, b) => a.score - b.score || b.seat - a.seat).map((p) => p.seat);
  audio.fx('reveal');
  await save({ phase: 'final_reveal', final: { ...st.final, order, reveal: [], answer: null } });
}

async function finalStep() {
  const nx = revealNext(); if (!nx) return;
  const fc = answers.get(secrets.board.final), p = bySeat(nx.seat);
  const a = finalAnswers.find((x) => x.user_id === p.user_id) || {};
  const rev = [...(st.final.reveal || [])];
  if (nx.step === 'answer') {
    rev.push({ seat: p.seat, answer: a.final_answer || null, drawing: a.final_drawing || null });
    audio.fx('reveal');
    return save({ final: { ...st.final, reveal: rev } });
  }
  const right = !!st.final.judged[p.seat], w = a.final_wager || 0;
  await setScore(p, right ? w : -w, right ? { correct_count: 1 } : { wrong_count: 1 });
  await sb.from('game_players').update({ final_correct: right }).eq('game_id', id).eq('user_id', p.user_id);
  event('final_judge', { right, wager: w }, fc.id, p.user_id);
  rev[rev.length - 1] = { ...rev[rev.length - 1], wager: w, correct: right };
  const lastOne = !(st.final.order || []).some((x) => !rev.some((r) => r.seat === x));
  // the right answer comes out with the first correct response, or after the last player
  const out = right || lastOne || st.final.answer;
  await save({ final: { ...st.final, reveal: rev, ...(out ? { answer: fc.answer, also: alsoOf(fc), by: byOf(fc) } : {}) },
               last: { kind: right ? 'right' : 'wrong', n: (st.last?.n || 0) + 1 } });
}

async function tiebreak() {
  if (!pool) pool = await loadPool(user.id);
  const used = new Set(answers.keys()), t = await forTable(pool, seated().map((p) => p.user_id));
  const fresh = pool.clues.filter((c) => !used.has(c.id) && !c.media && !t.mine.has(c.id));
  // a middling clue the tied players haven't seen; failing that, any unused one
  const cands = [fresh.filter((c) => c.pct > 0.4 && c.pct < 0.8 && !t.seen.has(c.id)), fresh.filter((c) => !t.seen.has(c.id)), fresh].find((l) => l.length);
  if (!cands) return toast('No clues left for a tiebreaker.', 'bad');
  const c = cands[fairPick(cands.length)];
  answers.set(c.id, c);
  await loadWriters();
  if (!game.is_test && !isMine(c.id)) sb.rpc('record_served', { p_clues: [c.id] }).then(() => {});
  // The answer stays on the host's side; public_state is readable by everyone.
  await save({ phase: 'tiebreak', tiebreak: { id: c.id, text: c.clue, category: c.category } });
}

async function finish() {
  const ranked = active().slice().sort((a, b) => b.score - a.score);
  // a tie for first is settled by a tiebreaker clue, like the show; without one the top seat used to win by default
  if (!st.winner_seat && !st.tie && ranked.length > 1 && ranked[0].score === ranked[1].score) { toast('Tied for first: play a tiebreaker clue to settle it.', 'bad'); return; }
  const winner = st.tie ? null : st.winner_seat || ranked[0]?.seat;
  const publicTb = st.tiebreak ? { text: st.tiebreak.text, category: st.tiebreak.category, answer: st.tiebreak.answer, by: st.tiebreak.by || null } : null;
  game.status = 'done';
  // status and the winner in ONE update: the database pays out (and works out tiers) as the game turns 'done'
  st = { ...st, phase: 'done', winner_seat: winner, tiebreak: publicTb };
  const { error } = await sb.from('games').update({ status: 'done', finished_at: new Date().toISOString(), public_state: st }).eq('id', id);
  if (error) toast('Save failed: ' + error.message, 'bad');
  render();
  note('Game finished');
  audio.fx('gameOver');
}

// Stream view button (rendered in both the lobby and the running console)
main.addEventListener('click', async (e) => {
  const base = location.href.replace(/host\.html.*$/, '') + 'game.html?id=' + id;
  if (e.target.closest('#copyjoin')) {
    try { await navigator.clipboard.writeText(base); toast('Player link copied. Paste it in Discord.'); }
    catch { prompt('Copy this link:', base); }
    return;
  }
  if (e.target.closest('#openplayer')) { window.open(base, 'osrsj-player-' + id); return; }
  if (e.target.closest('#delgame')) {
    if (!confirm(`Delete "${game.title || 'this game'}" and everything recorded for it? This can't be undone.`)) return;
    const { error } = await sb.rpc('delete_game', { p_game: id, p_forget_clues: true });
    if (error) return toast(error.message, 'bad');
    location.href = 'host.html';
    return;
  }
  if (!e.target.closest('#streamview')) return;
  const url = location.href.replace(/host\.html.*$/, '') + 'game.html?id=' + id + '&view=board';
  const w = window.open(url, 'osrsj-stream-' + id, 'popup,width=1600,height=900');
  if (!w) location.assign(url); // popup blocked: fall back to opening it here
  else w.focus();
});

// ───────────────────────── live updates ─────────────────────────
// A player resigned: play carries on without them; with one player left, the game ends and they win.
const resignSeen = new Set();
let endingByResign = false;
async function onResigns() {
  if (!['round1', 'round2', 'final'].includes(game.status)) return;
  for (const p of seated()) if (p.resigned_at && !resignSeen.has(p.seat)) { resignSeen.add(p.seat); note(`${p.name} resigned`); }
  const left = active();
  if (left.length <= 1 && seated().length >= 2) {
    if (endingByResign) return;
    endingByResign = true;
    st.winner_seat = left[0]?.seat ?? null;
    note(left[0] ? `${left[0].name} is the last one standing` : 'Everyone resigned');
    return finish();
  }
  const cl = st.clue;
  if (st.phase === 'answer' && cl && bySeat(cl.buzz_seat)?.resigned_at) {          // they'd buzzed in: back to the buzzers
    await save({ phase: 'clue', clue: { ...cl, locked: [...(cl.locked || []), cl.buzz_seat], buzz_seat: null, said: null }, timer: null });
    return arm();
  }
  if (bySeat(st.control_seat)?.resigned_at) {                                       // they had control: the leader picks
    const top = left.slice().sort((a, b) => b.score - a.score)[0];
    if (top) return save({ control_seat: top.seat });
  }
}
watchGame(id, async (kind, row) => {
  if (kind === 'players') { players = await loadPlayers(id); render(); onResigns(); }
  // our own game updates come back here too; local state is already current. The one thing that comes from
  // elsewhere is the player's square pick (patch 018).
  if (kind === 'game' && JSON.stringify(row.board_pick ?? null) !== JSON.stringify(game.board_pick ?? null)) {
    game.board_pick = row.board_pick ?? null;
    if (st.phase === 'board') { render(); if (game.board_pick) audio.fx('pick'); }
  }
});
setInterval(() => { const bar = document.querySelector('.timerbar i'); if (bar && st.timer) {
  const t = st.timer; window.__ht ??= {}; window.__ht[t.id] ??= performance.now();
  bar.style.width = Math.max(0, 100 - (performance.now() - window.__ht[t.id]) / t.ms * 100) + '%'; } }, 150);
if (st.phase?.startsWith('final')) pollFinal();
render();
