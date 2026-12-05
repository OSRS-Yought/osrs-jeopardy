// Shared helpers: Supabase client, sign-in, header, formatting.
import { createClient } from 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/+esm';
import { SUPABASE_URL, SUPABASE_KEY } from './config.js?v=1796430630';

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
    : `<span class="av av-blank" style="width:${size}px;height:${size}px" aria-hidden="true">${esc((name || '?')[0].toUpperCase())}</span>`;
}

/** Renders the site header into #top. */
export async function header() {
  const el = document.getElementById('top');
  if (!el) return;
  const p = await me();
  const links = [`<a href="./">Home</a>`, `<a href="./#hiscores">Hiscores</a>`];
  if (p && (p.role === 'host' || p.role === 'admin')) links.push(`<a href="host.html">Host a game</a>`);
  if (p && p.role === 'admin') links.push(`<a href="admin.html">Admin</a>`);
  el.innerHTML = `
    <div class="top-in">
      <a class="brand" href="./"><img src="img/emblem.svg" alt="" width="40" height="40"><span>OSRS Jeopardy</span></a>
      <nav aria-label="Main">${links.join('')}</nav>
      <div class="who">${p
        ? `<a href="profile.html" class="row" style="gap:8px;color:var(--ink);text-decoration:none" title="Your profile">${avatar(p.avatar_url, p.username)}<span class="who-name">${esc(p.username)}</span></a><button class="btn ghost sm" id="signout">Sign out</button>`
        : `<button class="btn primary sm" id="signin">Sign in with Discord</button>`}</div>
    </div>`;
  el.querySelector('#signin')?.addEventListener('click', signIn);
  el.querySelector('#signout')?.addEventListener('click', signOut);
}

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

export async function loadPlayers(gameId) {
  const { data, error } = await sb.from('game_players')
    .select('user_id, seat, score, correct_count, wrong_count, buzz_count, best_reaction_ms, final_correct, profiles(username, avatar_url)')
    .eq('game_id', gameId).order('joined_at');
  if (error) throw error;
  return (data || []).map((r) => ({ ...r, name: r.profiles?.username || 'Player', avatar_url: r.profiles?.avatar_url }));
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
