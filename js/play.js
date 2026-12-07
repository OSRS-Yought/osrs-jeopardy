// Contestant page, spectator page and big-board view (?view=board) for one game.
import { sb, header, me, esc, gp, qs, toast, signIn, spinState, watchGame, gameChannel, loadPlayers, timeLeft, avatar, parseGP, crowns, nameLink, ratingsMap, myBank, modeChip, stakeOf } from './app.js?v=1796627029';
import { boardHTML, podiumsHTML, clueHTML, finalHTML, spinHTML, statusLine, introHTML, fitClues, resultsHTML, resultCards, gameLogStats, payoutNowHTML } from './render.js?v=1796627029';
import { createSkilling } from './skilling.js?v=1796627029';
import { createAudio, mountPanel } from './audio.js?v=1796627029';
import { setDropHold, flushDrops, watchGameDrops } from './drops.js?v=1796627029';
import { createStage } from './stage.js?v=1796627029';
import { portrait } from './character.js?v=1796627029';

const id = qs('id');
const bigBoard = qs('view') === 'board';
if (bigBoard) {
  document.body.classList.add('bigboard');
  const fs = document.createElement('button');
  fs.id = 'fs'; fs.className = 'btn ghost sm'; fs.textContent = 'Full screen';
  fs.addEventListener('click', () => document.documentElement.requestFullscreen?.().catch(() => {}));
  document.body.appendChild(fs);
}
await header();
const user = await me();

let game = null, players = [], st = {}, stage3d = null, pending = null;   // pending: my first click on a square (I'm picking)   // stage3d: the stream view's characters (js/stage.js)
const armSeen = new Map();          // seq -> performance.now() when this browser first learned buzzers were armed
let lockoutUntil = 0, myBuzzSeq = 0, lastPlayNonce = null;

const $ = (s) => document.getElementById(s);
if (!id) { $('stage').innerHTML = '<p>No game picked. <a href="./">Back to the games list</a>.</p>'; throw new Error('no id'); }

async function loadGame() {
  const { data, error } = await sb.from('games').select('*').eq('id', id).maybeSingle();
  if (error || !data) { $('stage').innerHTML = '<p>That game doesn\'t exist.</p>'; throw error || new Error('missing'); }
  game = data; st = data.public_state || {};
  if (game.season_id) game.season = (await sb.from('seasons').select('*').eq('id', game.season_id).maybeSingle()).data;   // championship or qualifier
}
await loadGame();
players = await loadPlayers(id);
const crownMap = await crowns();
const ratings = await ratingsMap();
const bank = user ? await myBank() : null;   // null: not signed in, or no bank on the database yet
$('title').innerHTML = (game.house ? '<img src="img/quizmaster.png" alt="" class="qm-title" title="Hosted by the Quiz Master">' : '') + esc(game.title || 'Game') + (game.is_test ? ' <span class="testtag">TEST</span>' : '')
  + (game.house ? ' <span class="muted qm-by">hosted by the Quiz Master</span>' : '');
$('title').classList.toggle('qm-row', !!game.house);
const where = bigBoard ? 'board' : (user && players.some((x) => x.user_id === user.id) ? 'player' : 'spectator');
const audio = createAudio(where);
// Browsers keep a page silent until someone clicks it once. Pages that play music (the stream view, spectators)
// show a button until then, so the host can't go live with a silent stream window.
const gate = document.createElement('button');
gate.className = 'sound-gate'; gate.type = 'button'; gate.textContent = 'Click to turn on sound';
gate.hidden = true; (document.querySelector('main .row') || document.body).appendChild(gate);
const showGate = () => { gate.hidden = audio.unlocked || !audio.settings.local || audio.settings.master <= 0; };
gate.addEventListener('click', () => setTimeout(showGate, 50));
audio.onBlocked = () => { gate.hidden = false; };
audio.onUnlock = () => setTimeout(showGate, 50);
setTimeout(showGate, 400);
mountPanel($('sound-panel'), audio, where);
if (!bigBoard) {   // everyone else: the sound settings open from the Sound button at the top instead of sitting under the game
  $('sound-panel').querySelector('details').open = true;
  const sndOpen = (on) => { document.body.classList.toggle('snd-open', on); $('sndbtn').setAttribute('aria-expanded', on); };
  $('sndbtn').addEventListener('click', (e) => { e.stopPropagation(); sndOpen(!document.body.classList.contains('snd-open')); });
  document.addEventListener('click', (e) => { if (!e.target.closest('#sound-panel')) sndOpen(false); });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') sndOpen(false); });
}
if (bigBoard) {   // the stream: show the sound settings (and the pointer) only while the mouse moves
  let idle = null;
  const wake = () => { document.body.classList.add('pointer-active'); clearTimeout(idle); idle = setTimeout(() => document.body.classList.remove('pointer-active'), 2500); };
  window.addEventListener('pointermove', wake, { passive: true }); window.addEventListener('pointerdown', wake, { passive: true });
}
// Opened or reloaded during the Final: join the song where it should be (the timer id carries the host's start time).
if (st.phase === 'final_clue' && !st.final?.locked && /^f\d+$/.test(st.timer?.id || '')) audio.startSong(Math.max(0, Date.now() - +st.timer.id.slice(1)));
if (!bigBoard && user && !game.house && (game.host_id === user.id || user.role === 'admin')) {
  const b = document.createElement('a');
  b.className = 'btn primary sm host-link'; b.style.textDecoration = 'none'; b.textContent = 'Open stream view';
  b.href = 'game.html?id=' + id + '&view=board'; b.target = 'osrsj-stream-' + id;
  $('acts').prepend(b);
  const h = document.createElement('a');
  h.className = 'btn ghost sm host-link'; h.style.textDecoration = 'none'; h.textContent = 'Host console'; h.href = 'host.html?id=' + id;
  b.after(h);
}
lastPlayNonce = st.play_nonce || 0;
let prev = JSON.parse(JSON.stringify(st));

const mine = () => players.find((p) => user && p.user_id === user.id);
const mySeat = () => (mine()?.resigned_at ? null : mine()?.seat || null);   // a player who resigned just watches

function noteArm() {
  const seq = st.armed_seq;
  if (seq && !armSeen.has(seq)) armSeen.set(seq, performance.now());
}

// ── rendering ──
let ddShown = null;
// ── end of game: results cards. Extra numbers load once; the cards swap tonight/lifetime every 12 s. ──
let results = null, resultsLoading = false, resultsTimer = null;
async function loadResults() {
  if (results || resultsLoading) return;
  resultsLoading = true;
  try {
    players = await loadPlayers(id);   // final scores
    const uids = players.filter((p) => p.seat).map((p) => p.user_id);
    const [{ data: ev }, { data: hs }, { data: rt }, { data: rg }] = await Promise.all([
      sb.from('game_events').select('kind, clue_id, user_id, data').eq('game_id', id).in('kind', ['pick', 'judge', 'dd_wager']).order('id'),
      sb.from('hiscores').select('*').order('lifetime_gp', { ascending: false }),
      sb.from('ratings').select('user_id,rating').in('user_id', uids),            // patch 008; empty without it
      sb.from('rating_games').select('user_id,rating_before,rating_after').eq('game_id', id),
    ]);
    const life = new Map((hs || []).map((r, i) => [r.user_id, { ...r, rank: i + 1 }]));
    const tonight = new Map((rg || []).map((r) => [r.user_id, r.rating_after - r.rating_before]));
    const rating = new Map((rt || []).map((r) => [r.user_id, { rating: r.rating, change: tonight.get(r.user_id) ?? null }]));
    // What each player banked, from the ledger (it knows about the daily unranked cap and games too short to pay)
    const { data: bk, error: bkErr } = ['unranked', 'ranked'].includes(game.mode) && !game.is_test ? await sb.rpc('game_banked', { p_game: id }) : { data: null, error: true };
    const banked = bkErr ? new Map() : new Map((bk || []).map((r) => [r.user_id, Number(r.amount)]));
    results = { stats: gameLogStats(ev || []), life, rating, isTest: !!game.is_test, banked, buyIn: game.mode === 'ranked' ? game.buy_in : 0 };
  } catch (e) { results = { stats: new Map(), life: new Map(), rating: new Map(), isTest: !!game.is_test }; }
  resultsLoading = false;
  render();
}
function resultsCycle(on) {
  if (on && !resultsTimer) { document.body.dataset.rside = 'game'; resultsTimer = setInterval(() => { document.body.dataset.rside = document.body.dataset.rside === 'game' ? 'life' : 'game'; }, 12000); }
  if (!on && resultsTimer) { clearInterval(resultsTimer); resultsTimer = null; delete document.body.dataset.rside; }
}

let skilling = null;
function render() {
  // viewer skilling (patch 024): someone signed in watching a live game; not the stream view, a seated player or the host
  const watching = !bigBoard && !!user && game.host_id !== user.id && !mySeat() && !game.is_test && ['round1', 'round2', 'final'].includes(game.status);
  (skilling ||= createSkilling({ sb, gameId: id, onSound: (n) => audio.fx(n), onLevel: (n) => audio.levelUp(n) })).set(watching);
  // Daily Double: remember where the square was on the board, so the card can fly out of it.
  let ddFrom = null, ddBoard = '';
  if (st.phase === 'dd' && st.clue?.id && st.clue.id !== ddShown) {
    ddShown = st.clue.id;
    const cell = $('stage').querySelectorAll('.board .cell')[st.clue.row * 6 + st.clue.col];
    ddFrom = cell ? cell.getBoundingClientRect() : 'none';
    ddBoard = cell ? $('stage').innerHTML : '';
  }
  noteArm();
  // A seated contestant gets the one-screen layout for the whole game, Final and results included.
  document.body.classList.toggle('contestant', !bigBoard && game.status !== 'lobby' && (!!mySeat() || st.phase === 'done' || ['round1', 'round2', 'final'].includes(game.status)));
  document.body.classList.toggle('watching', !bigBoard && !mySeat() && game.status !== 'lobby');
  document.body.classList.toggle('phase-done', st.phase === 'done');
  // Final wager and drawing pad: on wide screens they sit beside the clue instead of under it.
  document.body.classList.toggle('final-side', !bigBoard && (players.find((p) => p.user_id === user?.id)?.score > 0)
    && ['final_category', 'final_clue'].includes(st.phase) && !st.final?.locked);
  const status = { lobby: 'Lobby', round1: 'Round one', round2: 'Round two', final: 'Final', done: 'Finished', abandoned: 'Abandoned' };
  $('status').textContent = status[game.status] || '';
  renderLobby();
  const stage = $('stage');
  if (game.status === 'lobby') {
    const joinAt = location.href.split('?')[0].replace(/^https?:\/\//, '');
    stage.innerHTML = bigBoard ? `<div class="splash"><img src="img/emblem.svg" alt="" width="220" height="220">
        <h1>${esc(game.title || 'OSRS Jeopardy')}</h1>
        <p class="join">Join at <strong style="color:var(--gold)">${esc(joinAt.replace(/game\.html$/, ''))}</strong>, then pick <strong>${esc(game.title || 'this game')}</strong> under Games</p>
        <div class="chips">${players.map((p) => `<span class="chip${p.seat ? ' on' : ''}">${avatar(p.avatar_url, p.name, 28)}${esc(p.name)}</span>`).join('')
          || '<span class="muted">Waiting for players…</span>'}</div></div>` : '';
  }
  else if (st.phase === 'done' && players.some((p) => p.seat)) {
    // the stream shows the end on the stage (results above each podium); everyone else gets the cards
    stage.innerHTML = bigBoard ? '' : resultsHTML(st, players, results || {}); loadResults(); }
  else if (st.phase === 'spin') { stage.innerHTML = spinHTML(st, players); spinTick(); }
  else if (['final_category', 'final_clue', 'final_reveal', 'tiebreak'].includes(st.phase) || (st.phase === 'done' && st.final)) stage.innerHTML = finalHTML(st, players);
  else if (['clue', 'dd', 'answer', 'reveal'].includes(st.phase)) stage.innerHTML = clueHTML(st, players);
  else if (st.phase === 'intro') stage.innerHTML = introHTML(st);
  else if (st.categories) {
    // the player in control picks on their own screen: click a square, click it again to lock it in (patch 018)
    const pickable = !bigBoard && st.phase === 'board' && !!mySeat() && mySeat() === st.control_seat && !game.board_pick && 'board_pick' in game;
    if (!pickable || st.phase !== 'board') pending = null;
    const pick = st.phase === 'board' ? game.board_pick : null, who = pick && players.find((p) => p.seat === pick.seat);
    const line = pickable ? (pending ? 'Click the square again to lock it in, or pick another.' : 'Your pick: click a square, then click it again to lock it in.')
      : pick ? `${who?.name || 'The player'} picked ${st.categories[pick.col]} for ${gp(st.values[pick.row])}.` : statusLine(st, players);
    const houseLine = game.house && st.phase === 'board' && st.timer?.kind === 'pick' && !pick ? ' If nobody picks within 20 seconds, the House picks.' : '';
    stage.innerHTML = boardHTML(st, { pick, pickable, pending }) + `<p class="muted statusline${pickable ? ' yourpick' : ''}" style="margin:10px 0 0">${esc(line + houseLine)}</p>`;
  }
  resultsCycle(st.phase === 'done');
  if (!bigBoard && mySeat() && st.phase === 'board' && ['round1', 'round2'].includes(game.status)) gameTour();
  if (bigBoard) (stage3d ||= createStage($('podiums'), { sb, hostId: game.host_id, gameId: game.id, hostNpc: game.house ? 'quizmaster' : null })).update(players, st, { crownMap, ratings,
    show: game.status !== 'lobby' && players.some((p) => p.seat), ending: st.phase === 'done' && results ? resultCards(st, players, results) : null });
  else { $('podiums').innerHTML = game.status === 'lobby' || st.phase === 'done' ? '' : podiumsHTML(players, st, { crownMap, links: true, ratings, portraits }); loadPortraits(); }
  renderMe();
  const leave = !bigBoard && !!mySeat() && ['round1', 'round2', 'final'].includes(game.status) && st.phase !== 'done';
  $('me-resign').hidden = !leave; if (leave) resignButton();
  fitClues(stage);
  if (ddFrom) ddFlip(stage, stage.querySelector('.clue-screen'), ddFrom, ddBoard);
}

// The game tour: the first time you're seated at a board (js/tour.js remembers it)
let tourStarted = false;
function gameTour() {
  if (tourStarted) return; tourStarted = true;
  import('./tour.js?v=1796627029').then(({ runTour }) => runTour('game', [
    { el: '#stage', title: 'The board', text: 'Six categories, five clues each, worth more further down. Whoever is in control picks the next square. When it\'s you, click a square, then click it again to lock it in.' },
    { el: '#me', title: 'Buzz in', text: 'When a clue is read, the buzzer appears down here and lights up when it\'s open. Tap it or press Space. Buzzing too early locks you out for a quarter of a second.' },
    { el: '#podiums', title: 'Answer and score', text: 'The first to buzz answers, out loud in voice or in the box that appears if you\'re not in voice. A right answer adds the clue\'s value; a wrong one takes it away.' },
  ]));
}

// Stills of seated players' characters for the podiums (made once each; null = no character, keep the Discord picture)
const portraits = new Map(); let portraitsBusy = false;
async function loadPortraits() {
  const need = players.filter((p) => p.seat && !portraits.has(p.user_id));
  if (portraitsBusy || !need.length) return;
  portraitsBusy = true;
  for (const p of need) { try { portraits.set(p.user_id, await portrait(sb, p.user_id)); } catch (e) { portraits.set(p.user_id, null); } }
  portraitsBusy = false; render();
}

// The show's Daily Double reveal: the square spins out from its place on the board to fill the screen,
// over the board. A flat coin-flip spin, so the text never shows mirrored.
function ddFlip(stage, card, from, boardHTMLBefore) {
  if (!card || matchMedia('(prefers-reduced-motion: reduce)').matches) return;
  let backdrop = null;
  if (boardHTMLBefore) {
    backdrop = document.createElement('div'); backdrop.className = 'dd-backdrop'; backdrop.innerHTML = boardHTMLBefore;
    stage.style.position = 'relative'; stage.prepend(backdrop);
  }
  const to = card.getBoundingClientRect();
  const real = from !== 'none';
  const dx = real ? from.left + from.width / 2 - (to.left + to.width / 2) : 0, dy = real ? from.top + from.height / 2 - (to.top + to.height / 2) : 0;
  const sx = real ? from.width / to.width : .08, sy = real ? from.height / to.height : .08;
  const frames = [], N = 40, spins = 2;
  for (let i = 0; i <= N; i++) {
    const t = i / N, p = 1 - Math.pow(1 - t, 3);   // ease out
    const flip = Math.abs(Math.cos(p * spins * Math.PI));
    frames.push({ transform: `translate(${dx * (1 - p)}px, ${dy * (1 - p)}px) scale(${(sx + (1 - sx) * p) * flip}, ${sy + (1 - sy) * p})` });
  }
  card.style.position = 'relative'; card.style.zIndex = 20;
  const anim = card.animate(frames, { duration: 1200, easing: 'linear' });
  anim.finished.then(() => backdrop?.remove(), () => backdrop?.remove());
}
window.addEventListener('resize', () => fitClues($('stage')));
$('stage').addEventListener('click', async (e) => {
  const b = e.target.closest('[data-pcol]'); if (!b) return;
  const col = +b.dataset.pcol, row = +b.dataset.prow;
  if (!pending || pending.col !== col || pending.row !== row) { pending = { col, row }; render(); return; }
  const { error } = await sb.rpc('pick_tile', { p_game: id, p_col: col, p_row: row });
  houseNudge();
  if (error) { toast(error.message, 'bad'); pending = null; render(); return; }
  pending = null; game.board_pick = { seat: mySeat(), col, row }; audio.fx('pick'); render();
});
document.fonts?.ready.then(() => fitClues($('stage')));

// What this game pays, shown before anyone sits down (patch 009)
function lobbyMoneyHTML() {
  if (!game.mode || game.mode === 'legacy') return '';
  const n = players.filter((p) => p.seat).length, s = game.mode === 'ranked' ? stakeOf(game.stake) : null;
  const lines = [];
  if (game.is_test) lines.push('Test game: nobody pays or banks anything.');
  else if (game.mode === 'championship' || game.mode === 'qualifier') { /* the panel says it all */ }
  else if (s) {
    lines.push(`The ${gp(s.buy)} buy-in comes out of your bank when the game starts, and is refunded if it's cancelled.`);
    if (bank != null) lines.push(bank >= s.buy ? `Your bank: ${gp(bank)}, ${gp(bank - s.buy)} after the buy-in.` : `Your bank: ${gp(bank)}. That isn't enough for this table, so you can watch but not play.`);
  } else lines.push('Unranked: free. The winner banks 100k and everyone else 25k.');
  return `<div class="lobby-pay">${modeChip(game)}
    <p class="muted" style="margin:0">${n ? `If it starts now with ${n} player${n > 1 ? 's' : ''}:` : 'Payouts by place show here once the host picks players.'}</p>${n ? payoutNowHTML(game, n) : ''}
    ${lines.map((l) => `<p class="tiny" style="margin:0">${l}</p>`).join('')}</div>`;
}

function renderLobby() {
  const el = $('lobby');
  if (game.house && game.status === 'abandoned' && !bigBoard) {   // patch 034: a House table that didn't fill (or emptied)
    el.classList.remove('hidden');
    el.innerHTML = `<div class="panel lobby-card"><img src="img/quizmaster.png" alt="The Quiz Master" width="64" height="81" class="qm-head">
      <p class="lobby-msg">This table closed${st.house?.closed ? ': ' + esc(st.house.closed.toLowerCase()) : ''}.</p>
      ${user ? '<button class="btn primary" id="house-again">Play now</button>' : ''}<a href="./">Back to the games list</a></div>`;
    $('house-again')?.addEventListener('click', async () => { const { data, error } = await sb.rpc('house_join'); if (error) return toast(error.message, 'bad'); location.href = 'game.html?id=' + data; });
    return;
  }
  if (game.status !== 'lobby' || bigBoard) { el.classList.add('hidden'); return; }
  el.classList.remove('hidden');
  const m = mine();
  const chips = players.map((p) => `<li class="chip${p.seat ? ' on' : ''}">${avatar(p.avatar_url, p.name, 28)}${nameLink(p.user_id, p.name, crownMap)}${p.seat ? '<span class="chip-tag">Playing</span>' : ''}</li>`).join('');
  let msg, action = '';
  if (game.house) {                         // House table (patch 030): seats fill from Play now; it starts on its own
    const seated = players.filter((p) => p.seat).length, left = st.timer?.kind === 'lobby' ? Math.ceil(timeLeft(st.timer) / 1000) : null;
    msg = !user ? 'Sign in to play.' : !m?.seat ? 'This House table is filling up.'
      : seated < 3 ? `Waiting for players: ${seated} of 3<span class="dots" aria-hidden="true"></span>`
      : `Starting in <b id="house-left">${left ?? ''}</b> seconds`;
    action = !user ? `<button class="btn primary" id="join-si">Sign in with Discord</button>`
      : m?.seat ? '<button class="btn ghost sm" id="house-leave">Leave the table</button>' : '<button class="btn primary" id="house-join">Take a seat</button>';
    el.innerHTML = `<div class="panel lobby-card"><img src="img/quizmaster.png" alt="The Quiz Master" width="64" height="81" class="qm-head"><p class="lobby-msg">${msg}</p>${action}
      <p class="muted" style="max-width:52ch;text-align:center;margin:0">The Quiz Master hosts House tables: the game runs itself. One round and a Final, answers typed.
        It starts 30 seconds after the 3rd player sits (at once with 4). Winner 100k, everyone else 25k.</p>
      <ul class="chips">${chips}</ul></div>`;
    $('join-si')?.addEventListener('click', signIn);
    $('house-join')?.addEventListener('click', async () => { const { data, error } = await sb.rpc('house_join'); if (error) return toast(error.message, 'bad'); if (data !== id) location.href = 'game.html?id=' + data; else { players = await loadPlayers(id); render(); } });
    $('house-leave')?.addEventListener('click', async () => { const { error } = await sb.rpc('house_leave', { p_game: id }); if (error) return toast(error.message, 'bad'); location.href = './'; });
    return;
  }
  if (!user) { msg = 'Sign in to join this game.'; action = `<button class="btn primary" id="join-si">Sign in with Discord to join</button>`; }
  else if (!m) { msg = 'This lobby is open.'; action = `<button class="btn primary" id="join">Join this game</button>`; }
  else if (m.seat) msg = `You're picked to play. Waiting for the host to start<span class="dots" aria-hidden="true"></span>`;
  else { msg = `You're in. The host picks who plays<span class="dots" aria-hidden="true"></span>`; action = '<button class="btn ghost sm" id="leave">Leave the lobby</button>'; }
  el.innerHTML = `<div class="panel lobby-card"><img src="img/emblem.svg" alt="" width="64" height="64">
    <p class="lobby-msg">${msg}</p>${action}${lobbyMoneyHTML()}
    <p class="muted lobby-count">${players.length ? `${players.length} joined` : 'Nobody here yet.'}</p>${chips ? `<ul class="chips">${chips}</ul>` : ''}</div>`;
  $('join-si')?.addEventListener('click', signIn);
  $('join')?.addEventListener('click', async () => {
    const { error } = await sb.from('game_players').insert({ game_id: id, user_id: user.id });
    if (error) toast(error.message, 'bad'); else { audio.fx('join'); players = await loadPlayers(id); render(); }
  });
  $('leave')?.addEventListener('click', async () => {
    await sb.from('game_players').delete().eq('game_id', id).eq('user_id', user.id);
    players = await loadPlayers(id); render();
  });
}

// ── my controls: buzzer, typed answer, wagers ──
let finalDraft = { answer: '', drawing: null, typing: false, wagerSent: false };
function renderMe() {
  const el = $('me');
  const seat = mySeat();
  if (!bigBoard && !seat && game.status !== 'lobby') return renderAlong(el);
  if (bigBoard || !seat || game.status === 'lobby') { el.innerHTML = ''; el.dataset.mode = ''; return; }
  const meP = mine();
  if (st.phase === 'final_category' || st.phase === 'final_clue') return renderFinalControls(el, meP);
  if (st.phase === 'final_reveal' || st.phase === 'done') { el.innerHTML = ''; el.dataset.mode = ''; return; }
  const c = st.clue;
  if (st.phase === 'dd' && c?.dd && st.control_seat === seat) {
    const top = st.values?.[4] || 1000000, max = Math.max(meP.score, top);
    const presets = st.values.filter((v) => v <= max).map((v) => [gp(v), v]);
    if (meP.score > 0 && !st.values.includes(meP.score)) presets.push([`All in · ${gp(meP.score)}`, meP.score]);
    return mountWager(el, { key: 'dd:' + c.id, title: 'Daily Double! Your wager', max, presets,
      sentText: 'The host will show the clue.',
      lock: async (v) => { const { error } = await sb.rpc('submit_dd_wager', { p_game: id, p_wager: v }); if (error) { toast(error.message, 'bad'); return false; } houseNudge(); return true; } });
  }
  // Buzzer, plus a text box once it's your turn to answer (for players not in voice chat)
  if (el.dataset.mode !== 'play') { el.innerHTML = '<section class="buzzbar" aria-label="Your buzzer"><div id="me-buzz"></div><div id="me-type"></div></section>'; el.dataset.mode = 'play'; }
  const lockedOut = c?.locked?.includes(seat);
  const won = c?.buzz_seat === seat;
  const armed = !!st.armed_seq && !lockedOut && st.phase === 'clue';
  let cls = 'buzzer', label = 'BUZZ';
  if (won) { cls += ' won'; label = 'YOU'; }
  else if (lockedOut) { cls += ' locked'; label = 'OUT'; }
  else if (armed && performance.now() >= lockoutUntil) cls += ' armed';
  // the buzzer stays in place all game (dim between clues), so nothing jumps around when a clue opens
  const live = c && !c.dd && ['clue', 'answer'].includes(st.phase);
  $('me-buzz').innerHTML = `<button class="${cls}${live ? '' : ' idle'}" id="buzz" ${live ? '' : 'disabled'} aria-label="Buzz in (or press Space)" title="Tap it or press Space. Buzzing early locks you out for a quarter second.">${label}</button>`;
  $('buzz')?.addEventListener('pointerdown', (e) => { e.preventDefault(); press(); });
  const canType = c && ((st.phase === 'answer' && won) || (st.phase === 'clue' && c.dd && c.wager != null && st.control_seat === seat));
  const slot = $('me-type');
  const key = canType ? c.id + ':' + (st.phase === 'answer' ? st.armed_seq_last || 0 : 'dd') : 'off';
  if (slot.dataset.key === key) return;
  slot.dataset.key = key;
  if (!canType) {
    slot.innerHTML = `<div class="typed off"><label for="ta1">${game.house ? 'Buzz in, then type your answer here' : 'Not in voice? Type your answer after you buzz'}</label>
      <div class="row"><input id="ta1" type="text" placeholder="Your answer" disabled style="flex:1"><button class="btn primary" disabled>Send</button></div></div>`;
    return;
  }
  slot.innerHTML = `<form class="typed" id="typed" autocomplete="off">
      <label for="ta1"><strong>Your turn.</strong> ${game.house ? 'Type your answer' : 'Not in voice? Type your answer'}</label>
      <div class="row"><input id="ta1" type="text" maxlength="200" placeholder="Your answer" style="flex:1">
        <button class="btn primary">Send</button></div><p class="muted" id="tsent" aria-live="polite" style="margin:0"></p></form>`;
  $('ta1').focus({ preventScroll: true });
  $('typed').addEventListener('submit', async (e) => {
    e.preventDefault();
    const t = $('ta1').value.trim(); if (!t) return;
    const { error } = await sb.rpc('submit_answer', { p_game: id, p_text: t });
    if (error) toast(error.message, 'bad'); else { $('tsent').textContent = 'Sent: ' + t; houseNudge(); }
  });
}

// Resign: for a player who has to leave mid-game. Their podium goes dark; in ranked they forfeit the whole buy-in.
function resignButton() {
  const slot = $('me-resign');
  if (!slot || slot.dataset.ready) return;
  slot.dataset.ready = '1';
  slot.innerHTML = '<button class="btn ghost danger sm" id="resign" type="button">Leave game</button>';
  $('resign').addEventListener('click', async () => {
    const ranked = game.mode === 'ranked';
    const msg = ranked
      ? `Resign from this game? You forfeit your whole ${gp(game.buy_in || 0)} buy-in and can't come back.`
      : 'Resign from this game? You leave the game for good and get nothing from it.';
    if (!confirm(msg)) return;
    const { error } = await sb.rpc('resign', { p_game: id });
    if (error) return toast(error.message, 'bad');
    toast('You resigned. You can keep watching.');
    players = await loadPlayers(id); render();
  });
}

// One wager panel for Daily Doubles and the Final: quick picks, nudges, or type it.
let wagerState = { key: null, value: null, sent: null };
function mountWager(el, { key, title, max, presets, sentText, lock }) {
  if (wagerState.key !== key) wagerState = { key, value: null, sent: null };
  const mode = 'wager:' + key + (wagerState.sent != null ? ':sent' : '');
  if (el.dataset.mode === mode) return;
  el.dataset.mode = mode;
  if (wagerState.sent != null) {
    el.innerHTML = `<div class="panel wager" style="text-align:center"><div class="muted">Wager locked in</div>
      <div class="wager-amt">${gp(wagerState.sent)}</div><p class="muted" style="margin:0 0 8px">${esc(sentText)}</p>
      <button class="btn ghost sm" id="wchange" type="button">Change it</button></div>`;
    $('wchange').addEventListener('click', () => { wagerState.sent = null; renderMe(); });
    return;
  }
  el.innerHTML = `<form class="panel wager" id="wform" autocomplete="off">
    <div class="wager-top"><strong>${esc(title)}</strong><span class="muted">0 to ${gp(max)}</span></div>
    <div class="wager-amt" id="wamt" aria-live="polite">—</div>
    <div class="wager-quick">${presets.map(([l, v]) => `<button type="button" class="btn ghost" data-wq="${v}">${esc(l)}</button>`).join('')}</div>
    <div class="wager-row"><button type="button" class="btn ghost" data-wn="-100000" aria-label="100k less">−100k</button>
      <input id="wv" type="text" inputmode="decimal" placeholder="Or type it: 650k, 1.2M" aria-label="Wager amount">
      <button type="button" class="btn ghost" data-wn="100000" aria-label="100k more">+100k</button></div>
    <p class="wager-err" id="werr" aria-live="polite"></p>
    <button class="btn primary wager-lock" id="wlock" disabled>Lock in</button></form>`;
  const ok = (v) => Number.isFinite(v) && v >= 0 && v <= max;
  const set = (v, fromInput) => {
    wagerState.value = v;
    $('wamt').textContent = v == null ? '—' : Number.isNaN(v) ? '?' : gp(v);
    $('werr').textContent = v == null || ok(v) ? '' : Number.isNaN(v) ? 'Type it like 500k or 1.2M' : v > max ? `The most you can wager is ${gp(max)}` : 'It can\'t go below zero';
    $('wlock').disabled = !ok(v);
    $('wlock').textContent = ok(v) ? `Lock in ${gp(v)}` : 'Lock in';
    if (!fromInput) $('wv').value = v == null ? '' : gp(v);
    el.querySelectorAll('[data-wq]').forEach((b) => b.classList.toggle('on', +b.dataset.wq === v));
  };
  el.querySelectorAll('[data-wq]').forEach((b) => b.addEventListener('click', () => { audio.fx('click'); set(+b.dataset.wq); }));
  el.querySelectorAll('[data-wn]').forEach((b) => b.addEventListener('click', () => {
    const base = Number.isFinite(wagerState.value) ? wagerState.value : 0;
    audio.fx('click'); set(Math.max(0, Math.min(max, base + +b.dataset.wn)));
  }));
  $('wv').addEventListener('input', () => { const t = $('wv').value.trim(); set(!t ? null : /^0+$/.test(t) ? 0 : parseGP(t), true); });
  $('wform').addEventListener('submit', async (e) => {
    e.preventDefault();
    const v = wagerState.value; if (!ok(v)) return;
    $('wlock').disabled = true;
    if (await lock(v)) { audio.fx('wager'); wagerState.sent = v; renderMe(); } else $('wlock').disabled = false;
  });
  set(wagerState.value);
}

async function press() {
  const seat = mySeat();
  const c = st.clue;
  if (!seat || !c || c.dd || st.phase !== 'clue' || c.locked?.includes(seat)) return;
  const now = performance.now();
  const seq = st.armed_seq;
  if (!seq || !armSeen.has(seq)) { lockoutUntil = now + 250; audio.fx('lockout'); flashLock(); return; } // early: 250 ms lockout, restarts on every early press
  if (now < lockoutUntil) { lockoutUntil = now + 250; audio.fx('lockout'); flashLock(); return; }
  if (myBuzzSeq === seq) return;
  myBuzzSeq = seq;
  audio.fx('press');
  const reaction = Math.round(now - armSeen.get(seq));
  const { error } = await sb.rpc('buzz', { p_game: id, p_seq: seq, p_reaction: Math.min(reaction, 9999) });
  if (error && !/not armed/i.test(error.message)) toast(error.message, 'bad');
  houseNudge(480);
}
function flashLock() { const b = $('buzz'); if (b) { b.className = 'buzzer locked'; setTimeout(render, 260); } }
document.addEventListener('keydown', (e) => {
  if (e.code === 'Space' && !e.repeat && !/INPUT|TEXTAREA|BUTTON/.test(document.activeElement?.tagName || '')) { e.preventDefault(); press(); }
});

function renderFinalControls(el, meP) {
  if (!String(el.dataset.mode).startsWith('wager:final')) el.dataset.mode = 'final';
  const eligible = meP.score > 0;
  if (!eligible) { el.innerHTML = '<p class="muted" style="text-align:center">You need more than zero to play the Final. Enjoy the show.</p>'; return; }
  const f = st.final || {};
  if (st.phase === 'final_category') {
    const q = (k) => Math.floor((meP.score * k) / 10000) * 10000;
    const presets = [['Nothing', 0], [`Quarter · ${gp(q(.25))}`, q(.25)], [`Half · ${gp(q(.5))}`, q(.5)], [`Three quarters · ${gp(q(.75))}`, q(.75)], [`All in · ${gp(meP.score)}`, meP.score]]
      .filter(([, v], i, a) => a.findIndex(([, w]) => w === v) === i);
    return mountWager(el, { key: 'final', title: `Final wager: ${f.category || ''}`, max: meP.score, presets,
      sentText: 'Wait for the clue.',
      lock: async (v) => { const { error } = await sb.rpc('submit_final', { p_game: id, p_wager: v, p_answer: null, p_drawing: null });
        if (error) { toast(error.message, 'bad'); return false; } finalDraft.wagerSent = true; houseNudge(); return true; } });
  }
  if (f.locked) { el.innerHTML = `<p style="text-align:center;font-weight:700">Answers are locked. The host is revealing them now.</p>`; return; }
  if (el.dataset.final === 'on') return; // pad already up; don't wipe the drawing on re-render
  el.dataset.final = 'on';
  el.innerHTML = `<div class="panel stack" style="align-items:center">
    <div class="row"><strong>Write your answer</strong><button class="btn ghost sm" id="mode" type="button">Type instead</button></div>
    <div id="drawwrap" class="stack" style="width:100%;align-items:center">
      <canvas id="pad" class="pad" width="800" height="400" aria-label="Drawing pad for your Final answer"></canvas>
      <button class="btn ghost sm" id="clear" type="button">Clear</button></div>
    <div id="typewrap" class="hidden" style="width:100%;max-width:720px"><label for="ta">Your answer</label>
      <input id="ta" type="text" style="width:100%" maxlength="120" autocomplete="off"></div>
    <p class="muted" style="margin:0">Saved as you go. Whatever is here when time runs out is your answer.</p></div>`;
  const pad = $('pad'), ctx = pad.getContext('2d');
  ctx.lineWidth = 7; ctx.lineCap = 'round'; ctx.lineJoin = 'round'; ctx.strokeStyle = '#F5BD1F';
  let drawing = false, saveT = null;
  const pt = (e) => { const r = pad.getBoundingClientRect(); return [(e.clientX - r.left) * pad.width / r.width, (e.clientY - r.top) * pad.height / r.height]; };
  pad.addEventListener('pointerdown', (e) => { drawing = true; pad.setPointerCapture(e.pointerId); const [x, y] = pt(e); ctx.beginPath(); ctx.moveTo(x, y); });
  pad.addEventListener('pointermove', (e) => { if (!drawing) return; const [x, y] = pt(e); ctx.lineTo(x, y); ctx.stroke(); });
  const end = () => { if (!drawing) return; drawing = false; clearTimeout(saveT); saveT = setTimeout(save, 400); };
  pad.addEventListener('pointerup', end); pad.addEventListener('pointercancel', end);
  $('clear').addEventListener('click', () => { ctx.clearRect(0, 0, pad.width, pad.height); save(); });
  if (game.house) {                     // House games are judged on the typed answer: no drawing pad
    finalDraft.typing = true; $('mode').hidden = true; $('drawwrap').classList.add('hidden'); $('typewrap').classList.remove('hidden');
    el.querySelector('strong').textContent = 'Type your answer'; setTimeout(() => $('ta')?.focus(), 50);
  }
  $('mode').addEventListener('click', () => {
    finalDraft.typing = !finalDraft.typing;
    $('drawwrap').classList.toggle('hidden', finalDraft.typing); $('typewrap').classList.toggle('hidden', !finalDraft.typing);
    $('mode').textContent = finalDraft.typing ? 'Draw instead' : 'Type instead';
    if (finalDraft.typing) $('ta').focus();
  });
  $('ta').addEventListener('input', () => { clearTimeout(saveT); saveT = setTimeout(save, 500); });
  async function save() {
    const blank = !ctx.getImageData(0, 0, pad.width, pad.height).data.some((v, i) => i % 4 === 3 && v);
    const { error } = await sb.rpc('submit_final', { p_game: id, p_wager: null,
      p_answer: $('ta').value.trim() || null, p_drawing: blank ? null : pad.toDataURL('image/png') });
    if (error && !/not open/i.test(error.message)) toast(error.message, 'bad');
  }
}

// ── House games (patch 030): the database runs the game; every signed-in page that has it open calls house_step about
// once a second (and just after the player acts), and the database makes whatever move is due ──
let houseT = null, houseBusy = false;
async function houseStep() {
  if (houseBusy || !game?.house || !user || ['done', 'abandoned'].includes(game.status)) return;
  houseBusy = true;
  try { await sb.rpc('house_step', { p_game: id }); } catch (e) { /* the next tick tries again */ }
  houseBusy = false;
}
function houseNudge(ms = 120) { if (game?.house) setTimeout(houseStep, ms); }
if (game.house && user && !bigBoard) houseT = setInterval(houseStep, 1000);
setInterval(() => { const el = $('house-left'); if (el && st.timer?.kind === 'lobby') el.textContent = Math.ceil(timeLeft(st.timer) / 1000); }, 250);

// ── play-along (patch 029): watchers type an answer to each clue before it's revealed; the database judges them at the reveal ──
let along = null, alongKey = '', alongSent = new Map(), alongBusy = false;   // along: watch_state(); null until loaded, false without patch 029
async function loadAlong() {
  if (bigBoard || mySeat() || along === false) return;
  const { data, error } = await sb.rpc('watch_state', { p_game: id });
  along = error || !data ? false : data;
  alongKey = ''; renderMe();
}
const openKey = () => {
  if (['clue', 'answer'].includes(st.phase) && st.clue?.text && !st.clue.answer) return `r${st.round || 1}:${st.clue.col}:${st.clue.row}`;
  if (st.phase === 'final_clue' && !st.final?.locked) return 'final';
  return null;
};
function renderAlong(el) {
  if (along === null) { el.innerHTML = ''; loadAlong(); return; }
  if (along === false || (!user && st.phase === 'done')) { el.innerHTML = ''; el.dataset.mode = ''; return; }
  const mine = new Map((along.mine || []).map((m) => [m.key, m]));
  alongSent.forEach((v, k) => { if (!mine.has(k)) mine.set(k, v); });
  const k = openKey(), done = st.phase === 'done', me_ = along.me;
  const lastKey = st.clue?.answer ? `r${st.round || 1}:${st.clue.col}:${st.clue.row}` : st.final?.answer ? 'final' : null;
  const last = lastKey ? mine.get(lastKey) : null;
  const view = [k, k && mine.has(k), lastKey, last?.result, me_?.score, me_?.rank, along.count, done, along.paid, (along.top || []).map((t) => t.user_id + t.score).join()].join('|');
  if (el.dataset.mode === 'along' && view === alongKey) return;      // nothing changed: keep what they're typing
  alongKey = view; el.dataset.mode = 'along';
  const score = me_?.score || 0;
  const top = (along.top || []).slice(0, 3).map((t) => `<li class="${t.user_id === user?.id ? 'me' : ''}"><b>${t.rank}</b> ${esc(t.name)} <span class="${t.score < 0 ? 'neg' : ''}">${gp(t.score)}</span></li>`).join('');
  const head = `<div class="al-head"><span class="al-k">Play along</span>${user ? `<span class="al-score ${score < 0 ? 'neg' : ''}">${gp(score)}</span>${me_ ? `<span class="muted">#${me_.rank} of ${along.count}</span>` : ''}` : ''}
    ${top ? `<ol class="al-top" aria-label="Play-along leaderboard">${top}</ol>` : ''}</div>`;
  let body;
  if (!user) body = `<div class="al-body"><span>Sign in to play along: type your answer before the host reveals it.</span><button class="btn primary sm" id="al-si" type="button">Sign in with Discord</button></div>`;
  else if (done) body = `<div class="al-body"><span>${me_ ? `You finished #${me_.rank} of ${along.count} with ${gp(score)}, ${me_.n_right} right.` : 'You didn\'t play along this game.'}</span>
      ${along.paid ? `<b class="al-paid">+${gp(along.paid)} to your bank</b>` : game.is_test && me_ ? '<span class="muted">Test games don\'t pay.</span>' : ''}</div>`;
  else if (k && !mine.has(k)) {
    const fin = k === 'final', max = Math.max(score, 0);
    body = `<form class="al-body" id="al-f" autocomplete="off"><label for="al-a">${fin ? `Your Final: wager 0 to ${gp(max)}, then your answer` : `Your answer for ${gp(st.clue.value)}`}</label>
      <div class="row">${fin ? `<input id="al-w" type="text" inputmode="decimal" placeholder="Wager" aria-label="Wager" style="max-width:120px">` : ''}
        <input id="al-a" type="text" maxlength="200" autocapitalize="off" spellcheck="false" placeholder="Type it before the reveal"><button class="btn primary">Lock in</button></div></form>`;
  } else if (k) body = `<div class="al-body"><span>Locked in: <b>${esc(mine.get(k).given)}</b>${k === 'final' && mine.get(k).wager != null ? ` for ${gp(mine.get(k).wager)}` : ''}. You'll see how you did when the answer's shown.</span></div>`;
  else if (last?.result) body = `<div class="al-body al-${last.result}"><span><b>${last.result === 'right' ? '✓ Right' : '✗ Wrong'} ${last.delta > 0 ? '+' : ''}${gp(last.delta)}</b> · you said ${esc(last.given)}</span></div>`;
  else if (lastKey && st.clue?.answer && !last) body = `<div class="al-body"><span class="muted">You didn't answer that one. Right adds the clue's value, wrong takes it away, no answer is 0.</span></div>`;
  else body = `<div class="al-body"><span class="muted">When a clue is up, type your answer here before the host reveals it.</span></div>`;
  el.innerHTML = `<section class="along" aria-label="Play along">${head}${body}</section>`;
  $('al-si')?.addEventListener('click', signIn);
  $('al-f')?.addEventListener('submit', async (e) => {
    e.preventDefault();
    if (alongBusy) return;
    const given = $('al-a').value.trim(); if (!given) return;
    let wager = null;
    if (k === 'final') { wager = parseGP($('al-w').value || '0'); if (!Number.isFinite(wager) || wager < 0 || wager > Math.max(score, 0)) return toast(`Wager between 0 and ${gp(Math.max(score, 0))}`, 'bad'); }
    alongBusy = true;
    const { data, error } = await sb.rpc('watch_answer', { p_game: id, p_given: given, p_wager: wager });
    alongBusy = false;
    if (error) return toast(error.message, 'bad');
    audio.fx('wager'); alongSent.set(data.key, { key: data.key, given: data.given, wager: data.wager }); alongKey = ''; renderMe();
  });
}

// ── sounds driven by what the host does ──
function sounds(before, now) {
  if (now.play_nonce && now.play_nonce !== lastPlayNonce) { lastPlayNonce = now.play_nonce; if (now.clue?.media_url) audio.playClip(now.clue.media_url); }
  if (now.clue?.id !== before.clue?.id || !now.clue) audio.stopClip();
  if (now.phase === 'dd' && before.phase !== 'dd') audio.fx('dd');
  else if (now.clue && now.clue.id !== before.clue?.id) audio.fx('pick');
  if (now.armed_seq && !before.armed_seq) audio.fx('open');
  if (now.clue?.buzz_seat && now.clue.buzz_seat !== before.clue?.buzz_seat) audio.fx('buzzIn');
  if (now.last && now.last.n !== before.last?.n) audio.fx(now.last.kind === 'right' ? 'right' : now.last.kind === 'wrong' ? 'wrong' : 'timeUp');
  if (now.phase === 'round_end' && before.phase !== 'round_end') audio.fx('roundEnd');
  if (now.phase === 'intro' && (before.phase !== 'intro' || now.intro?.i !== before.intro?.i)) audio.fx('reveal');
  if (now.phase === 'final_clue' && before.phase !== 'final_clue') audio.startSong();
  if ((now.final?.locked && !before.final?.locked) || (before.phase === 'final_clue' && now.phase !== 'final_clue')) { audio.stopSong(); if (now.final?.locked) audio.fx('locked'); }
  if (now.phase === 'final_reveal' && before.phase !== 'final_reveal') audio.fx('reveal');
  else if (now.phase === 'final_reveal' && (now.final?.reveal?.length || 0) > (before.final?.reveal?.length || 0)) audio.fx('reveal');
  if (now.phase === 'done' && before.phase !== 'done') audio.fx('gameOver');
}

// the first-pick spin: re-render at each hop so the light runs across the podiums; a tick per hop, a chime on landing
let spinT = null, spinHop = '';
function spinTick() {
  clearTimeout(spinT);
  const sp = spinState(st.spin); if (!sp) return;
  const k = st.spin.id + ':' + sp.hop;
  if (k !== spinHop) { spinHop = k; audio.fx(sp.landed ? 'landed' : 'tick'); }
  if (!sp.landed) spinT = setTimeout(render, sp.nextIn + 5);
}

// ── live updates ──
// collection log pop-ups wait while a clue is up; the stream shows everyone's drops at this game
const CLUE_UP = new Set(['clue', 'dd', 'answer', 'final_category', 'final_clue']);
setDropHold(() => CLUE_UP.has(st.phase));
if (bigBoard) watchGameDrops(id, (uid) => players.find((p) => p.user_id === uid)?.name || (uid === game?.host_id ? 'The host' : null));
watchGame(id, async (kind, row) => {
  if (kind === 'game') {
    const was = prev;
    game = { ...row, season: game.season }; st = row.public_state || {}; if (st.phase !== 'final_clue') $('me').dataset.final = ''; sounds(prev, st); prev = JSON.parse(JSON.stringify(st)); flushDrops();
    if ((st.clue?.answer && !was.clue?.answer) || (st.final?.answer && !was.final?.answer) || (st.phase === 'done' && was.phase !== 'done')) loadAlong();
  }
  else players = await loadPlayers(id);
  render();
});
if (user) gameChannel(id, {
  arm: ({ seq }) => { if (!armSeen.has(seq)) armSeen.set(seq, performance.now()); if (st.armed_seq !== seq) { st.armed_seq = seq; audio.fx('open'); prev.armed_seq = seq; } renderMe(); },
}).catch(() => {});
setInterval(() => {
  const bar = document.querySelector('.timerbar i');
  if (bar && st.timer) bar.style.width = (timeLeft(st.timer) / st.timer.ms * 100) + '%';
}, 150);
// players can't see timers drift much; a full re-render each second keeps lockout styling honest
setInterval(() => { if (st.phase === 'clue') renderMe(); }, 300);
render();
