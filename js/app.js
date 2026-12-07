// Shared helpers: Supabase client, sign-in, header, formatting.
import { createClient } from 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/+esm';
import { SUPABASE_URL, SUPABASE_KEY } from './config.js?v=1796624668';

export const sb = createClient(SUPABASE_URL, SUPABASE_KEY, {
  auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true },
});

export const R1_VALUES = [200000, 400000, 600000, 800000, 1000000];
export const R2_VALUES = [400000, 800000, 1200000, 1600000, 2000000];

export const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

export function gp(v) {
  if (v == null) return '–';
  const neg = v < 0, a = Math.abs(v);
  let s;
  if (a >= 1e9) s = (a / 1e9).toFixed(a % 1e9 ? 2 : 0).replace(/\.?0+$/, '') + 'B';
  else if (a >= 1e6) s = (a / 1e6).toFixed(2).replace(/\.?0+$/, '') + 'M';
  else if (a >= 1e3) s = Math.round(a / 1e3) + 'k';
  else s = String(a);
  return (neg ? '−' : '') + s;
}

export const qs = (k) => new URLSearchParams(location.search).get(k);

let _me = undefined;
/** Signed-in user's profile row, or null. Cached per page load. */
export async function me() {
  if (_me !== undefined) return _me;
  const { data: { session } } = await sb.auth.getSession();
  if (!session) return (_me = null);
  const { data } = await sb.from('profiles').select('*').eq('id', session.user.id).maybeSingle();
  _me = data || null;
  if (_me) sb.from('profiles').update({ last_seen: new Date().toISOString() }).eq('id', _me.id).then(() => {});
  return _me;
}

export async function signIn() {
  await sb.auth.signInWithOAuth({ provider: 'discord', options: { redirectTo: location.href.split('#')[0] } });
}
export async function signOut() { await sb.auth.signOut(); location.reload(); }

export function avatar(url, name, size = 28) {
  return url
    ? `<img class="av" src="${esc(url)}" alt="" width="${size}" height="${size}" referrerpolicy="no-referrer">`
    : `<span class="av av-blank" style="width:${size}px;height:${size}px;font-size:${Math.max(12, Math.round(size * 0.45))}px" aria-hidden="true">${esc((name || '?')[0].toUpperCase())}</span>`;
}

// ── hiscore crowns: gold, silver and bronze for the top three by lifetime winnings ──
export const CROWN = { 1: ['#F5BD1F', '#FFE27A', '#9a6a00', 'Gold crown: #1 on the hiscores'],
                2: ['#C3CCDA', '#F2F5FA', '#6b7385', 'Silver crown: #2 on the hiscores'],
                3: ['#CD7F32', '#EFB07A', '#7a4512', 'Bronze crown: #3 on the hiscores'] };
export function crown(rank, size = 18) {
  const c = CROWN[rank]; if (!c) return '';
  return `<svg class="crown" width="${size}" height="${size}" viewBox="0 0 16 16" role="img" aria-label="${c[3]}"><title>${c[3]}</title>`
    + `<path d="M1 5 L4.5 8.5 L8 2.5 L11.5 8.5 L15 5 L13.5 13 H2.5 Z" fill="${c[0]}" stroke="${c[2]}" stroke-width="1" stroke-linejoin="round"/>`
    + `<rect x="2.5" y="11" width="11" height="2" fill="${c[2]}" opacity=".45"/><path d="M5 9.5 L8 5 L11 9.5" fill="none" stroke="${c[1]}" stroke-width="1"/>`
    + `<circle cx="8" cy="2.4" r="1.3" fill="${c[1]}" stroke="${c[2]}" stroke-width=".6"/></svg>`;
}
let _crowns;
/** Map of user id -> 1, 2 or 3 for the hiscore leaders (only players who are up overall). */
export async function crowns() {
  if (_crowns) return _crowns;
  const { data } = await sb.from('hiscores').select('user_id,lifetime_gp').gt('lifetime_gp', 0).order('lifetime_gp', { ascending: false }).limit(3);
  _crowns = new Map((data || []).map((r, i) => [r.user_id, i + 1]));
  return _crowns;
}
/** A player's name linking to their profile, with their crown if they have one. */
export function nameLink(userId, name, crownMap, { av = null, size = 22 } = {}) {
  const r = crownMap?.get(userId);
  return `<a class="plink" href="profile.html?id=${esc(userId)}">${av !== null ? avatar(av, name, size) : ''}<span>${esc(name)}</span>${r ? crown(r, Math.round(size * .8)) : ''}</a>`;
}

/** Staff roles: hosts run games; quizmasters also build their own boards (My boards); admins do everything. */
export const canHost = (p) => !!p && ['host', 'quizmaster', 'admin'].includes(p.role);
export const isQuizmaster = (p) => !!p && ['quizmaster', 'admin'].includes(p.role);

/** Renders the site header into #top. */
export async function header() {
  const el = document.getElementById('top');
  if (!el) return;
  const p = await me();
  const links = [`<a href="./">Play</a>`, `<a href="daily.html">Daily</a>`, `<a href="hiscores.html">Hiscores</a>`, `<a href="store.html">Store</a>`];
  if (p) links.push(`<a href="character.html">Character</a>`);
  // staff tools live under one Host menu, so the bar stays short
  const staff = [];
  if (canHost(p)) staff.push(['host.html', 'Host a game', 'Your games and new ones']);
  if (isQuizmaster(p)) staff.push(['boards.html', 'My boards', 'Write your own boards']);
  if (p?.role === 'admin') staff.push(['admin.html', 'Admin', 'Clues, store, players, records']);
  const here = location.pathname.split('/').pop() || 'index.html';
  const menu = (id, label, inner, cls = '') => `<div class="menu ${cls}"><button type="button" class="menu-btn" aria-expanded="false" aria-controls="${id}">${label}</button><div class="menu-pop" id="${id}" hidden>${inner}</div></div>`;
  const hostMenu = staff.length ? menu('m-host', `Host <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true"><path d="M2 4l4 4 4-4" fill="none" stroke="currentColor" stroke-width="2"/></svg>`,
    staff.map(([h, t, sub]) => `<a href="${h}"${h === here ? ' aria-current="page"' : ''}><strong>${t}</strong><span>${sub}</span></a>`).join(''),
    `host-menu${staff.some(([h]) => h === here) ? ' here' : ''}`) : '';
  el.innerHTML = `
    <div class="top-in">
      <a class="brand" href="./"><img src="img/emblem.svg" alt="" width="40" height="40"><span>OSRS Jeopardy</span></a>
      <nav aria-label="Main">${links.join('')}${hostMenu}</nav>
      <div class="who">${menu('m-find', `<svg width="18" height="18" viewBox="0 0 20 20" aria-hidden="true"><circle cx="8.5" cy="8.5" r="6" fill="none" stroke="currentColor" stroke-width="2.4"/><path d="M13 13l5 5" stroke="currentColor" stroke-width="2.6" stroke-linecap="round"/></svg><span class="sr-only">Find a player</span>`,
          `<label class="find-l" for="pfind">Find a player</label><input id="pfind" type="search" autocomplete="off" placeholder="Name" maxlength="32"><div id="pfind-res" class="find-res" role="list"></div>`, 'find-menu')}${p
        ? menu('m-me', `${avatar(p.avatar_url, p.username)}<span class="who-name">${esc(p.username)}</span><span class="who-bank" id="who-bank" hidden></span><svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true"><path d="M2 4l4 4 4-4" fill="none" stroke="currentColor" stroke-width="2"/></svg>`,
            `<a href="profile.html"><strong>Your profile</strong><span>Stats, bank history, collection log</span></a><a href="suggest.html"><strong>Suggest a clue</strong><span>For the clue bank</span></a><button type="button" id="signout"><strong>Sign out</strong></button>`,
            'me-menu')
        : `<button class="btn primary sm" id="signin">Sign in with Discord</button>`}</div>
    </div>`;
  // mark the page you're on
  el.querySelectorAll('nav > a').forEach((a) => {
    const file = a.getAttribute('href').replace('./', 'index.html');
    if (file === here) a.setAttribute('aria-current', 'page');
  });
  // the menus: click to open, click elsewhere or Escape to close
  el.querySelectorAll('.menu').forEach((m) => {
    const btn = m.querySelector('.menu-btn'), pop = m.querySelector('.menu-pop');
    const set = (open) => { btn.setAttribute('aria-expanded', String(open)); pop.hidden = !open; };
    btn.addEventListener('click', (e) => { e.stopPropagation(); const open = pop.hidden; el.querySelectorAll('.menu-pop').forEach((x) => { x.hidden = true; x.previousElementSibling.setAttribute('aria-expanded', 'false'); }); set(open); });
    document.addEventListener('click', (e) => { if (!m.contains(e.target)) set(false); });
    m.addEventListener('keydown', (e) => { if (e.key === 'Escape') { set(false); btn.focus(); } });
  });
  // Jagex's fan content terms: the credit line on every page (the stream view stays clean; the store adds the wiki credit)
  if (!document.querySelector('footer.credit') && !document.body.classList.contains('bigboard')) {
    const f = document.createElement('footer');
    f.className = 'wrap credit muted';
    f.textContent = 'Created using intellectual property belonging to Jagex Limited under the terms of Jagex\'s Fan Content Policy. This content is not endorsed by or affiliated with Jagex.';
    document.body.appendChild(f);
  }
  // player search (any page): profiles whose name contains what's typed
  const findIn = el.querySelector('#pfind'), findRes = el.querySelector('#pfind-res');
  el.querySelector('.find-menu .menu-btn')?.addEventListener('click', () => setTimeout(() => findIn.focus(), 30));
  let findT = null, findN = 0;
  findIn?.addEventListener('input', () => {
    clearTimeout(findT);
    findT = setTimeout(async () => {
      const q = findIn.value.trim(), n = ++findN;
      if (q.length < 2) { findRes.innerHTML = q ? '<p class="muted tiny">Keep typing…</p>' : ''; return; }
      const { data } = await sb.from('profiles').select('id, username, avatar_url').ilike('username', '%' + q.replace(/[\\%_]/g, (c) => '\\' + c) + '%').order('username').limit(10);
      if (n !== findN) return;
      findRes.innerHTML = (data || []).map((r) => `<a role="listitem" href="profile.html?id=${esc(r.id)}">${avatar(r.avatar_url, r.username, 24)}<span>${esc(r.username)}</span></a>`).join('')
        || '<p class="muted tiny">Nobody by that name.</p>';
    }, 200);
  });
  findIn?.addEventListener('keydown', (e) => { if (e.key === 'Enter') { const a = findRes.querySelector('a'); if (a) location.href = a.href; } });
  el.querySelector('#signin')?.addEventListener('click', signIn);
  el.querySelector('#signout')?.addEventListener('click', signOut);
  // collection log pop-ups for your own drops (not on the stream view, which shows everyone's for its game)
  // started a moment after the page loads, so its live connection never competes with the page's own first requests
  if (p && !document.body.classList.contains('bigboard')) setTimeout(() => import('./drops.js?v=1796624668').then((m) => m.watchMyDrops(p.id)).catch(() => {}), 2500);
  if (p) myBank().then((b) => { const w = el.querySelector('#who-bank'); if (w && b != null) { w.hidden = false; w.title = 'Your bank'; w.innerHTML = `<span class="sr-only">Bank </span>${gp(b)}`; } });
}

// ── game status, shown the same way on every page ──
/** Dates everywhere on the site: "Dec 4, 2026". */
export const fmtDate = (d) => (d ? new Date(d).toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: 'numeric' }) : '');

export const STATUS = { lobby: 'Lobby open', round1: 'Round one', round2: 'Round two', final: 'Final', done: 'Finished', abandoned: 'Abandoned' };
/** A small status pill: live games pulse, open lobbies are gold, finished games are quiet. */
export function statusChip(status, isTest = false) {
  const kind = status === 'lobby' ? 'open' : ['round1', 'round2', 'final'].includes(status) ? 'live' : 'over';
  return `<span class="status-chip ${kind}">${kind === 'live' ? '<i aria-hidden="true"></i>' : ''}${esc(STATUS[status] || status)}</span>`
    + (isTest ? ' <span class="testtag">TEST</span>' : '');
}
/** Bin icon for small delete buttons (always paired with a visible or aria label). */
export const BIN = '<svg width="16" height="16" viewBox="0 0 16 16" aria-hidden="true"><path fill="currentColor" d="M6 1h4l1 1h3v2H2V2h3zM3 5h10l-1 10H4zm3 2v6h1V7zm3 0v6h1V7z"/></svg>';

export function toast(msg, kind = '') {
  let t = document.getElementById('toast');
  if (!t) { t = document.createElement('div'); t.id = 'toast'; t.setAttribute('role', 'status'); document.body.appendChild(t); }
  t.textContent = msg; t.className = 'show ' + kind;
  clearTimeout(t._h); t._h = setTimeout(() => (t.className = ''), 3500);
}

export function clipUrl(name) {
  return sb.storage.from('clips').getPublicUrl(name).data.publicUrl;
}

/** Subscribe to a game's row + its players. cb(kind, payload) */
export function watchGame(id, cb) {
  return sb.channel('db-game-' + id)
    .on('postgres_changes', { event: '*', schema: 'public', table: 'games', filter: 'id=eq.' + id }, (p) => cb('game', p.new))
    .on('postgres_changes', { event: '*', schema: 'public', table: 'game_players', filter: 'game_id=eq.' + id }, (p) => cb('players', p))
    .subscribe();
}

/** Private broadcast channel for the host's low-latency signals (arm, play clip). */
export async function gameChannel(id, handlers = {}) {
  await sb.realtime.setAuth();
  const ch = sb.channel('game:' + id, { config: { private: true, broadcast: { self: false } } });
  for (const [ev, fn] of Object.entries(handlers)) ch.on('broadcast', { event: ev }, (m) => fn(m.payload));
  await new Promise((res) => ch.subscribe((s) => { if (s === 'SUBSCRIBED' || s === 'CHANNEL_ERROR' || s === 'TIMED_OUT') res(s); }));
  return ch;
}

// Handwriting for podium names and typed Final answers: each player gets one "hand" per game,
// picked by hashing the game and player ids so every screen agrees. (Google Fonts; loaded on first use.)
export const HANDS = ['Caveat', 'Kalam', 'Patrick Hand', 'Shadows Into Light', 'Indie Flower', 'Gochi Hand',
  'Permanent Marker', 'Covered By Your Grace', 'Nanum Pen Script', 'Gloria Hallelujah'];
const HAND_SCALE = { 'Caveat': 1.15, 'Nanum Pen Script': 1.3, 'Covered By Your Grace': 1.2, 'Shadows Into Light': 1.05, 'Permanent Marker': 0.85, 'Gloria Hallelujah': 0.85 };
export const handScale = (f) => HAND_SCALE[f] || 1;
export function handFor(key) { let h = 2166136261; for (const c of String(key)) { h ^= c.charCodeAt(0); h = Math.imul(h, 16777619); } return HANDS[(h >>> 0) % HANDS.length]; }
export const loadHand = (f) => (document.fonts?.load ? document.fonts.load(`40px "${f}"`).catch(() => []) : Promise.resolve([]));

// First pick (round one): the host spins, a light runs across the podiums, slows, and lands on the host's
// random pick (crypto). Every screen derives the same hops from {seats, winner}; timing starts when a screen
// first sees the spin, like timeLeft().
const spinSeen = new Map();
function spinPlan(n, win) {
  const hops = 4 * n + Math.max(0, win), out = []; let t = 0;
  for (let i = 0; i <= hops; i++) { out.push({ i: i % n, at: t }); const k = i / hops; t += 60 + 620 * k * k * k; }
  return out;
}
export function spinState(spin) {
  if (!spin?.seats?.length) return null;
  if (!spinSeen.has(spin.id)) spinSeen.set(spin.id, Date.now());
  const plan = spinPlan(spin.seats.length, spin.seats.indexOf(spin.winner)), el = Date.now() - spinSeen.get(spin.id);
  let h = 0; while (h + 1 < plan.length && plan[h + 1].at <= el) h++;
  const landed = h === plan.length - 1;
  return { seat: spin.seats[plan[h].i], hop: h, landed, nextIn: landed ? 0 : plan[h + 1].at - el };
}
/** A fair random index 0..n-1 from the browser's crypto source (no modulo bias). */
export function fairPick(n) {
  const a = new Uint32Array(1), lim = Math.floor(0x100000000 / n) * n;
  do crypto.getRandomValues(a); while (a[0] >= lim);
  return a[0] % n;
}

/** Did this seat win? A tiebreaker nobody got ends a game as a tie (Jeff, Dec 6): public_state.tie lists the
 *  co-winners and winner_seat stays empty (patch 023 pays and counts them as winners). */
export const isWinner = (st, seat) => seat != null && (seat === st?.winner_seat || (st?.tie || []).includes(seat));

// Viewer skilling levels (patch 025): the game's XP table, levels 1-99.
const XP_TABLE = (() => { const t = [0, 0]; let pts = 0; for (let l = 1; l < 99; l++) { pts += Math.floor(l + 300 * 2 ** (l / 7)); t[l + 1] = Math.floor(pts / 4); } return t; })();
export const levelFor = (xp) => { let l = 1; while (l < 99 && xp >= XP_TABLE[l + 1]) l++; return l; };
export const xpForLevel = (lvl) => XP_TABLE[Math.max(1, Math.min(99, lvl))];
export const SKILLS = { woodcutting: 'Woodcutting', mining: 'Mining', fishing: 'Fishing', hunter: 'Hunter', thieving: 'Thieving', runecraft: 'Runecraft',
  herblore: 'Herblore', smithing: 'Smithing', cooking: 'Cooking', prayer: 'Prayer', crafting: 'Crafting', firemaking: 'Firemaking', fletching: 'Fletching', construction: 'Construction' };

export async function loadPlayers(gameId) {
  const cols = 'user_id, seat, score, correct_count, wrong_count, buzz_count, best_reaction_ms, final_correct, profiles(username, avatar_url)';
  let { data, error } = await sb.from('game_players').select(cols + ', resigned_at').eq('game_id', gameId).order('joined_at');
  if (error) ({ data, error } = await sb.from('game_players').select(cols).eq('game_id', gameId).order('joined_at'));   // before patches 014/016: no resigned_at
  if (error) throw error;
  return (data || []).map((r) => ({ ...r, name: r.profiles?.username || 'Player', avatar_url: r.profiles?.avatar_url, hand: handFor(gameId + r.user_id) }));
}

/** Countdown helper: returns ms left for a timer object {started, ms} using local receipt time. */
const timerSeen = new Map();
export function timeLeft(timer) {
  if (!timer) return null;
  const key = timer.id;
  if (!timerSeen.has(key)) timerSeen.set(key, performance.now());
  return Math.max(0, timer.ms - (performance.now() - timerSeen.get(key)));
}

/** "500k" -> 500000, "1.2m" -> 1200000, "750,000" -> 750000. Bare numbers under 1,000 need a k or M. Returns NaN if unreadable. */
export function parseGP(input) {
  const s = String(input ?? '').trim().toLowerCase().replace(/[,\s_]/g, '').replace(/gp$/, '');
  const m = /^(\d+(?:\.\d+)?)([kmb])?$/.exec(s);
  if (!m) return NaN;
  const n = parseFloat(m[1]) * ({ k: 1e3, m: 1e6, b: 1e9 }[m[2]] || 1);
  if (!m[2] && n > 0 && n < 1000) return NaN;
  return Math.round(n);
}

// ── Tiers: one 1–6 scale for players and clues, named after the Combat Achievement tiers ──
// Ratings: < 1100 Easy, then a tier every 100 points, 1500+ Grandmaster (see supabase/patch-008-ratings.sql).
export const TIERS = [
  { n: 1, name: 'Easy',        color: '#b07a4f' },
  { n: 2, name: 'Medium',      color: '#9aa4ae' },
  { n: 3, name: 'Hard',        color: '#4f8fd6' },
  { n: 4, name: 'Elite',       color: '#47b06c' },
  { n: 5, name: 'Master',      color: '#d0503f' },
  { n: 6, name: 'Grandmaster', color: '#e8b93a' },
];
export const tierOf = (rating) => TIERS[Math.max(0, Math.min(5, Math.floor((rating - 1000) / 100)))];
/** A clue's tier: its live rating if it has one, else where its difficulty percentile puts it. */
export const clueTier = (rating, pct) => tierOf(rating ?? 1000 + 600 * (pct ?? 0.5));
/** How far a rating is through its tier, 0–1 (Grandmaster counts 1500–1600 as the bar). */
export const tierProgress = (rating) => Math.max(0, Math.min(1, ((rating - 1000) % 100 + 100) % 100 / 100 + (rating >= 1600 ? 1 : 0)));
/** Shield badge with the tier number. With label: the tier name beside it. */
export function tierBadge(t, { size = 18, label = false, title = '' } = {}) {
  if (!t) return '';
  const svg = `<svg class="tier-shield" width="${size}" height="${Math.round(size * 1.15)}" viewBox="0 0 20 23" aria-hidden="true">
    <path d="M10 1 L19 4 V11 C19 16.5 15 20 10 22 C5 20 1 16.5 1 11 V4 Z" fill="${t.color}" stroke="#000" stroke-opacity=".55" stroke-width="1.4"/>
    <path d="M10 3 L17 5.4 V11 C17 15.3 14 18.2 10 19.9" fill="none" stroke="#fff" stroke-opacity=".28" stroke-width="1.2"/>
    <text x="10" y="15.2" text-anchor="middle" font-family="RuneScape Bold, RuneScape, sans-serif" font-size="11" fill="#fff" stroke="#000" stroke-width="2.2" paint-order="stroke">${t.n}</text></svg>`;
  return `<span class="tier${label ? ' with-label' : ''}" style="--tier:${t.color}" title="${esc(title || t.name)}">${svg}${label ? `<span class="tier-name">${t.name}</span>` : ''}</span>`;
}
/** Everyone's rating (patch 008), user id → rating. Empty if the patch isn't on the database yet. */
export async function ratingsMap() {
  const { data } = await sb.from('ratings').select('user_id,rating');
  return new Map((data || []).map((r) => [r.user_id, r.rating]));
}

// ── The bank, unranked and ranked games (patch 009) ──
// Ranked tables, Bronze to Dragon, with the Leagues trophies (Demonic Pacts League art from the wiki) as their icons.
// The database (stake_buy_in / ranked_payouts) uses the same numbers. There is no Black trophy, so there's no Black table
// (the database still accepts 'black' for any game made before this; the site no longer offers it).
export const STAKES = [
  { id: 'bronze', name: 'Bronze', buy: 25e3 }, { id: 'iron', name: 'Iron', buy: 50e3 }, { id: 'steel', name: 'Steel', buy: 100e3 },
  { id: 'mithril', name: 'Mithril', buy: 500e3 }, { id: 'adamant', name: 'Adamant', buy: 1e6 },
  { id: 'rune', name: 'Rune', buy: 2.5e6 }, { id: 'dragon', name: 'Dragon', buy: 5e6 },
];
/** A table's trophy picture. */
export const trophy = (id, h = 20) => `<img class="trophy" src="img/trophies/${esc(id)}.png" alt="" height="${h}" style="height:${h}px">`;
export const stakeOf = (id) => STAKES.find((s) => s.id === id) || (id === 'black' ? { id: 'black', name: 'Black', buy: 250e3, legacy: true } : null);
export const UNRANKED_WIN = 100e3, UNRANKED_PLAY = 25e3;
const BACK = [0.5, 0.25, 0, 0, 0];
/** Payout by place (1st, 2nd, …) for a ranked game: pot = buy-ins + 10% per player (≤25k each); 2nd gets back half the buy-in (a quarter in a 2-player game), 3rd a quarter, 4th and below nothing; 1st the rest. */
export function rankedPayouts(buy, n) {
  if (n < 1) return [];
  const pot = n * (buy + Math.min(Math.floor(buy / 10), 25e3));
  const back = n === 2 ? [0.25] : BACK;   // heads-up games: 2nd gets a quarter back
  const rest = Array.from({ length: n - 1 }, (_, i) => Math.round(back[Math.min(i, 4)] * buy));
  return [pot - rest.reduce((a, x) => a + x, 0), ...rest];
}
/** Small label for a game's type: a metal swatch and "Rune table · 2.5M", or "Unranked". */
export function modeChip(game) {
  if (!game || game.mode === 'legacy' || !game.mode) return '';
  if (game.mode === 'championship' || game.mode === 'qualifier') {
    const L = game.season?.league ? esc(game.season.league) + ' ' : '';
    return `<span class="mode-chip champ">${game.season && game.mode === 'championship' ? `<img src="img/items/${esc(game.season.trophy)}-dragon-trophy.png" alt="" width="18" height="18">` : ''}${L}${game.mode === 'championship' ? 'Championship' : 'Qualifier'}</span>`;
  }
  const s = stakeOf(game.stake);
  return game.mode === 'ranked' && s
    ? `<span class="mode-chip ranked" title="Ranked: ${gp(s.buy)} buy-in">${s.legacy ? '' : trophy(s.id, 18)}${s.name} table · ${gp(s.buy)}</span>`
    : '<span class="mode-chip">Unranked</span>';
}
/** Your bank balance, or null if the bank isn't on the database yet (patch 009). */
export async function myBank() {
  const { data, error } = await sb.rpc('my_bank');
  return error ? null : Number(data);
}
