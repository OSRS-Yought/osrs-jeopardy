// The daily board (patch 027): one solo board a day, typed answers judged by the database.
// The database holds the clock: this page only mirrors it (reading delay, 8 s to buzz, 15 s to type, 20 s Daily Double,
// 30 s Final) and asks the database for every step, so leaving or refreshing picks up where it stands.
import { sb, header, me, esc, gp, parseGP, toast, signIn, avatar, myBank } from './app.js?v=1796664812';
import { fitClues } from './render.js?v=1796664812';
import { createAudio, mountPanel } from './audio.js?v=1796664812';

await header();
const user = await me();
const $ = (id) => document.getElementById(id);
const audio = createAudio('daily');
mountPanel($('dsound'), audio, 'daily');
$('dsound').querySelector('details').open = true;
$('sndbtn').addEventListener('click', () => { const p = $('dsound'); p.hidden = !p.hidden; $('sndbtn').setAttribute('aria-expanded', !p.hidden); });
document.addEventListener('click', (e) => { if (!e.target.closest('.dtools')) { $('dsound').hidden = true; $('sndbtn').setAttribute('aria-expanded', 'false'); } });
const fitHeight = () => document.documentElement.style.setProperty('--hdr', ($('top').offsetHeight || 0) + 'px');
fitHeight(); addEventListener('resize', () => { fitHeight(); fitClues($('stage')); });
document.fonts?.ready.then(() => fitClues($('stage')));   // category names are measured in the board font

const BUZZ_MS = 8000, ANSWER_MS = 15000, DD_MS = 20000, FINAL_MS = 30000;
let S = null;          // daily_state()
let cur = null;        // the clue on screen: { col, row, dd, final, category, value, wager, max, clue, t0, read, buzzT, phase, res, review }
let lockUntil = 0, busy = false, lbDay = 0;

const rpc = async (fn, args) => { const { data, error } = await sb.rpc(fn, args); if (error) throw error; return data; };
const pacificDay = (d) => new Date(d + 'T12:00:00').toLocaleDateString(undefined, { weekday: 'long', month: 'short', day: 'numeric' });
const left = (ms) => { const m = Math.max(0, Math.round(ms / 60000)); return m >= 60 ? `${Math.floor(m / 60)}h ${m % 60}m` : `${m}m`; };

async function load() {
  try { S = await rpc('daily_state'); }
  catch (e) {
    $('stage').innerHTML = `<div class="panel dmsg"><h2>The daily board isn't open yet</h2><p class="muted">It opens once the site's next update is on the database.</p></div>`;
    $('bar').hidden = true; $('lb').innerHTML = ''; return;
  }
  $('dday').textContent = pacificDay(S.day);
  if (S.open) resume(S.open);
  render(); leaderboard();
}

// pick up a clue that was open when the page loaded (or after an error)
function resume(o) {
  const now = performance.now(), final = o.col === 6;
  cur = { col: o.col, row: o.row, dd: o.dd, final, category: o.category, value: o.value, wager: o.wager, max: o.max_wager, clue: o.clue, read: o.read_ms };
  if (o.clue == null) { cur.phase = 'wager'; return; }
  cur.t0 = now - o.served_ago;
  if (o.dd || final) { cur.phase = 'answer'; cur.buzzT = cur.t0; if (final) audio.startSong(o.served_ago); }
  else if (o.buzzed_ago != null) { cur.phase = 'answer'; cur.buzzT = now - o.buzzed_ago; }
  else cur.phase = now < cur.t0 + cur.read ? 'read' : 'buzz';
}

// ── drawing ──
function render() {
  const st = S;
  const sc = st.score;
  $('dstats').innerHTML = !st.signed_in ? '' : `<div class="dst"><b class="${sc < 0 ? 'neg' : ''}">${gp(sc)}</b><span>Score</span></div>
    <div class="dst"><b>${st.n_right}<i>/</i>${st.n_wrong}<i>/</i>${st.n_pass}</b><span>Right / wrong / pass</span></div>
    <div class="dst"><b>${st.streak}</b><span>Day streak</span></div>`;
  const stage = $('stage');
  if (cur) stage.innerHTML = clueStage();
  else if (st.finished) stage.innerHTML = summaryHTML() + boardHTML(true);
  else if (st.signed_in && st.final_ready && !st.final) stage.innerHTML = finalIntro();
  else stage.innerHTML = (st.started ? '' : introStrip()) + boardHTML(false);
  renderBar();
  wire();
  fitClues(stage);
  tick();
}

function introStrip() {
  return `<div class="dintro">${S.signed_in ? 'Pick any square to start. The buzzer opens once you\'ve had time to read; then 8 seconds to buzz, 15 to type.'
    : 'Sign in with Discord to play today\'s board.'}</div>`;
}

function boardHTML(review) {
  const done = new Map(S.tiles.map((t) => [t.col + ':' + t.row, t]));
  let h = S.cats.map((c) => `<div class="cat">${esc(c)}</div>`).join('');
  for (let r = 0; r < 5; r++) for (let c = 0; c < 6; c++) {
    const t = done.get(c + ':' + r), v = S.values[r];
    if (!t) {
      h += S.signed_in && !review ? `<button class="cell" data-col="${c}" data-row="${r}" aria-label="${esc(S.cats[c])} for ${gp(v)}">${gp(v)}</button>` : `<div class="cell${review ? ' taken' : ''}">${review ? '' : gp(v)}</div>`;
      continue;
    }
    const mark = t.result === 'right' ? '✓' : t.result === 'wrong' ? '✗' : '–';
    const inner = `<span class="dm">${mark}</span><small>${t.result === 'pass' ? 'Pass' : (t.delta > 0 ? '+' : '') + gp(t.delta)}${t.dd ? ' · DD' : ''}</small>`;
    h += review ? `<button class="cell done ${t.result}" data-rev="${c}:${r}" aria-label="${esc(S.cats[c])} for ${gp(v)}: ${t.result}. Show the clue">${inner}</button>`
      : `<div class="cell done ${t.result}" aria-label="${t.result}">${inner}</div>`;
  }
  return `<div class="board dboard" role="grid" aria-label="Today's board">${h}</div>`;
}

function finalIntro() {
  return `<div class="clue-screen dfinal"><div class="clue-meta"><span>Final</span><span>${gp(S.score)}</span></div>
    <div class="dd-banner">FINAL</div><div class="clue-text" style="margin-top:2vh">${esc(S.final_cat)}</div>
    <p class="muted" style="margin-top:2vh">You'll wager first${S.score > 0 ? ` (up to ${gp(S.score)})` : ' (your score is below zero, so your wager is 0)'}, then get 30 seconds to type.</p>
    <button class="btn primary" id="gofinal" style="margin-top:1vh">Play the Final</button></div>`;
}

function summaryHTML() {
  const f = S.final;
  return `<div class="dsum"><div><span class="muted">Today's score</span><b class="${S.score < 0 ? 'neg' : ''}">${gp(S.score)}</b></div>
    <div id="myrank"><span class="muted">Rank</span><b>…</b></div>
    <div><span class="muted">Final</span><b>${f ? (f.result === 'right' ? '✓ ' : '✗ ') + gp(f.delta) : '–'}</b></div>
    ${S.paid ? `<div><span class="muted">Paid to your bank</span><b>${gp(S.paid.finish + S.paid.score + S.paid.streak + (S.paid.place_gp || 0))}</b></div>` : ''}
    <div><span class="muted">Next board in</span><b>${left(S.next_ms)}</b></div>
    ${S.paid ? `<p class="muted">${payLine(S.paid)}</p>` : ''}
    <p class="muted">Click a square to see its clue and answer${f ? `, or <button class="linkbtn" data-rev="6:0">the Final</button>` : ''}.</p></div>`;
}

// "25k for finishing, 120k score bonus, 30k for a 3-day streak"
function payLine(p) {
  const bits = [`${gp(p.finish)} for finishing`];
  if (p.score) bits.push(`${gp(p.score)} score bonus`);
  if (p.streak) bits.push(`${gp(p.streak)} for a ${p.streak_days}-day streak`);
  if (p.place_gp) bits.push(`${gp(p.place_gp)} for ${['', '1st', '2nd', '3rd'][p.place]} place`);
  return bits.join(', ') + (p.place_gp ? '' : '. The top three of the day win 200k / 100k / 50k once the day is over.');
}

function clueStage() {
  const c = cur;
  const meta = `<div class="clue-meta"><span>${esc(c.final ? 'Final · ' + c.category : c.category)}</span><span>${c.dd || c.final ? (c.wager != null ? 'Wager ' + gp(c.wager) : c.final ? '' : 'Daily Double') : gp(c.value)}</span></div>`;
  if (c.phase === 'wager') {
    return `<div class="clue-screen">${meta}<div class="dd-banner">${c.final ? 'FINAL' : 'DAILY<br>DOUBLE'}</div>
      ${c.final ? `<div class="clue-text" style="margin-top:2vh">${esc(c.category)}</div>` : ''}</div>`;
  }
  if (c.phase === 'result') {
    const r = c.res, ok = r.result === 'right';
    const verdict = ok ? `Right! +${gp(r.delta)}` : r.result === 'pass' ? (c.timedOut ? "Time's up" : 'Passed') : r.given ? `Wrong ${gp(r.delta)}` : `Time's up ${gp(r.delta)}`;
    const disp = r.result === 'wrong' && r.given
      ? r.disputed ? `<p class="dnote">${r.disputed === 'open' ? 'Sent to an admin to check.' : r.disputed === 'accepted' ? 'An admin gave you this one.' : 'An admin checked: it stays wrong.'}</p>`
        : `<button class="linkbtn" id="dispute" type="button">I was right</button>` : '';
    return `<div class="clue-screen dres ${r.result}">${meta}<div class="clue-text">${esc(r.clue || c.clue)}</div>
      ${c.review ? '' : `<div class="dverdict">${verdict}</div>`}
      <div class="clue-answer">${esc(r.answer)}</div>${r.also ? `<div class="clue-also">Also right: ${esc(r.also)}</div>` : ''}
      ${r.given ? `<p class="said"><span>You typed:</span> ${esc(r.given)}</p>` : ''}${disp}
      ${c.final && !c.review && r.paid ? `<p class="dpaid">+${gp(r.paid.finish + r.paid.score + r.paid.streak)} to your bank</p>` : ''}</div>`;
  }
  const bar = `<div class="timerbar dtimer${c.phase === 'read' ? ' reading' : ''}" aria-hidden="true"><i id="tbar"></i></div>`;
  const note = c.phase === 'read' ? '<p class="dnote">Reading…</p>' : c.phase === 'buzz' ? '<p class="dnote"><span class="armed-dot"></span>Buzzer open</p>' : '';
  return `<div class="clue-screen">${meta}<div class="clue-text">${esc(c.clue)}</div>${note}${bar}</div>`;
}

function renderBar() {
  const bar = $('bar');
  bar.hidden = S.finished && !cur;                      // finished: the board review takes the room
  if (!S.signed_in) { bar.innerHTML = `<button class="btn primary" id="si" style="margin:auto">Sign in with Discord to play</button>`; $('si').addEventListener('click', signIn); return; }
  if (!bar.querySelector('#me-buzz')) bar.innerHTML = '<div id="me-buzz"></div><div id="me-type"></div>';
  const c = cur, ph = c?.phase;
  let cls = 'buzzer idle', label = 'BUZZ', live = false;
  if (ph === 'read') { cls = 'buzzer'; live = true; label = performance.now() < lockUntil ? 'WAIT' : 'BUZZ'; if (performance.now() < lockUntil) cls += ' locked'; }
  else if (ph === 'buzz') { cls = performance.now() < lockUntil ? 'buzzer locked' : 'buzzer armed'; live = true; }
  else if (ph === 'answer') { cls = 'buzzer won'; label = c.dd || c.final ? (c.final ? 'FINAL' : 'DD') : 'YOU'; }
  bar.classList.toggle('answering', ph === 'answer');
  $('me-buzz').hidden = ph === 'result' || ph === 'wager' || (!c && !S.started);
  $('me-buzz').innerHTML = `<button class="${cls}" id="buzz" ${live ? '' : 'disabled'} aria-label="Buzz in (or press Space)">${label}</button>`;
  let t = '';
  if (!c) t = `<div class="typed"><span>${S.finished ? 'All done for today. Come back tomorrow!' : S.final_ready && !S.final ? 'The board is clear. On to the Final.' : 'Pick a square on the board.'}</span></div>`;
  else if (ph === 'wager') t = `<form class="typed" id="wf" autocomplete="off"><label for="wv">Your wager: 0 to ${gp(c.max)}</label>
      <div class="row"><input id="wv" type="text" inputmode="decimal" placeholder="e.g. 500k" required><button class="btn primary">Lock in</button></div></form>`;
  else if (ph === 'read' || ph === 'buzz') t = `<div class="typed"><span>${ph === 'read' ? 'Read the clue. The buzzer opens in a moment.' : 'Know it? Buzz in (Space). Not sure? Pass: no gain, no loss.'}</span>
      <div class="row"><button class="btn ghost" id="pass" type="button">Pass</button></div></div>`;
  else if (ph === 'answer') t = `<form class="typed" id="af" autocomplete="off"><label for="ans">Type your answer</label>
      <div class="row"><input id="ans" type="text" maxlength="200" autocapitalize="off" spellcheck="false"><button class="btn primary">Submit</button></div></form>`;
  else if (ph === 'result') t = `<div class="typed"><div class="row"><button class="btn primary" id="cont" type="button">${c.review ? 'Back to the board' : c.final ? 'See how you did' : 'Back to the board'}</button><span class="muted">or press Enter</span></div></div>`;
  const keepVal = $('ans')?.value;
  $('me-type').innerHTML = t;
  if (keepVal && $('ans')) $('ans').value = keepVal;
}

function wire() {
  document.querySelectorAll('[data-col]').forEach((b) => b.addEventListener('click', () => open(+b.dataset.col, +b.dataset.row)));
  document.querySelectorAll('[data-rev]').forEach((b) => b.addEventListener('click', () => review(b.dataset.rev)));
  $('gofinal')?.addEventListener('click', () => open(6, 0));
  $('dispute')?.addEventListener('click', dispute);
  wireBar();
}
function wireBar() {
  $('buzz')?.addEventListener('pointerdown', (e) => { e.preventDefault(); buzz(); });
  $('pass')?.addEventListener('click', () => pass(false));
  $('cont')?.addEventListener('click', cont);
  $('af')?.addEventListener('submit', (e) => { e.preventDefault(); answer(); });
  $('wf')?.addEventListener('submit', (e) => { e.preventDefault(); wager(); });
  if (cur?.phase === 'answer') $('ans')?.focus();
  if (cur?.phase === 'wager') $('wv')?.focus();
  if (cur?.phase === 'result') $('cont')?.focus({ preventScroll: true });
}

// ── timers (the database keeps the real ones, with 2 s of grace) ──
let raf = 0;
function tick() {
  cancelAnimationFrame(raf);
  const c = cur;
  if (!c || !['read', 'buzz', 'answer'].includes(c.phase)) return;
  const now = performance.now(), el = $('tbar');
  if (lockUntil && now >= lockUntil) { lockUntil = 0; renderBar(); wireBar(); }
  if (c.phase === 'read') {
    const p = Math.min(1, (now - c.t0) / c.read);
    if (el) el.style.width = (p * 100) + '%';
    if (p >= 1) { c.phase = 'buzz'; c.openT = now; audio.fx('open'); render(); return; }
  } else if (c.phase === 'buzz') {
    const end = c.t0 + c.read + BUZZ_MS, p = (end - now) / BUZZ_MS;
    if (el) el.style.width = Math.max(0, p * 100) + '%';
    if (now >= end) { pass(true); return; }
  } else {
    const lim = c.final ? FINAL_MS : c.dd ? DD_MS : ANSWER_MS, end = c.buzzT + lim, p = (end - now) / lim;
    if (el) el.style.width = Math.max(0, p * 100) + '%';
    if (now >= end) { audio.fx('timeUp'); answer(); return; }
  }
  raf = requestAnimationFrame(tick);
}

// ── actions ──
async function guard(fn) {
  if (busy) return; busy = true;
  try { await fn(); } catch (e) { toast(e.message || String(e), 'bad'); cur = null; await load(); } finally { busy = false; }
}

function open(col, row) {
  guard(async () => {
    const o = await rpc('daily_open', { p_col: col, p_row: row });
    S.started = true;
    cur = { col, row, dd: o.dd, final: col === 6, category: o.category, value: o.value, max: o.max_wager };
    if (o.dd || col === 6) { cur.phase = 'wager'; audio.fx(o.dd ? 'dd' : 'reveal'); }
    else { cur.clue = o.clue; cur.read = o.read_ms; cur.t0 = performance.now(); cur.phase = 'read'; }
    render();
    if (innerWidth < 900) $('stage').scrollIntoView({ block: 'start', behavior: 'smooth' });
  });
}

function wager() {
  const v = parseGP($('wv').value);
  if (!Number.isFinite(v) || v < 0 || v > cur.max) { toast(`Wager between 0 and ${gp(cur.max)}`, 'bad'); return; }
  guard(async () => {
    const o = await rpc('daily_wager', { p_wager: v });
    audio.fx('wager');
    Object.assign(cur, { wager: v, clue: o.clue, t0: performance.now(), buzzT: performance.now(), phase: 'answer' });
    if (cur.final) audio.startSong(0);
    render();
  });
}

function buzz() {
  const c = cur, now = performance.now();
  if (!c || busy) return;
  if (c.phase === 'read' || now < lockUntil) { lockUntil = now + 250; audio.fx('lockout'); renderBar(); wireBar(); tick(); return; }   // early: locked out a moment
  if (c.phase !== 'buzz') return;
  const react = Math.round(now - (c.t0 + c.read));
  guard(async () => {
    c.phase = 'answer'; c.buzzT = performance.now(); audio.fx('buzzIn'); render();
    const o = await rpc('daily_buzz', { p_react: react });
    if (o.late) { c.res = o.reveal; c.timedOut = true; c.phase = 'result'; audio.fx('timeUp'); render(); }
  });
}

function pass(timedOut) {
  guard(async () => {
    cancelAnimationFrame(raf);
    const o = await rpc('daily_pass');
    if (timedOut) audio.fx('timeUp');
    cur.res = o; cur.timedOut = timedOut; cur.phase = 'result'; S.score = o.score ?? S.score;
    render();
  });
}

function answer() {
  const given = $('ans')?.value || '';
  guard(async () => {
    cancelAnimationFrame(raf);
    const o = await rpc('daily_answer', { p_given: given });
    audio.stopSong();
    audio.fx(o.result === 'right' ? 'right' : 'wrong');
    cur.res = o; cur.phase = 'result';
    if (o.score != null) S.score = o.score;
    if (o.paid) myBank().then((b) => { const w = $('who-bank'); if (w && b != null) { w.hidden = false; w.innerHTML = `<span class="sr-only">Bank </span>${gp(b)}`; } });
    render();
  });
}

function dispute() {
  const r = cur.res;
  guard(async () => {
    await rpc('daily_dispute', { p_day: S.day, p_col: r.col, p_row: r.row });
    r.disputed = 'open'; toast('Sent to an admin. If they agree, you get the points.'); render();
  });
}

function review(key) {
  const [col, row] = key.split(':').map(Number);
  const t = col === 6 ? S.final : S.tiles.find((x) => x.col === col && x.row === row);
  if (!t) return;
  cur = { col, row, final: col === 6, dd: t.dd, category: col === 6 ? S.final_cat : S.cats[col], value: S.values[row], wager: t.wager, clue: t.clue, res: t, phase: 'result', review: true };
  render();
}

async function cont() {
  const wasFinal = cur?.final && !cur.review;
  cur = null;
  if (wasFinal) audio.fx('gameOver');
  await load();
}

document.addEventListener('keydown', (e) => {
  if (e.repeat) return;
  const typing = e.target.closest?.('input, textarea, select');
  if (e.code === 'Space' && !typing && cur && ['read', 'buzz'].includes(cur.phase)) { e.preventDefault(); buzz(); }
  else if (e.key === 'Enter' && !typing && cur?.phase === 'result') { e.preventDefault(); cont(); }
});

// ── leaderboard ──
document.querySelectorAll('[data-lb]').forEach((b) => b.addEventListener('click', () => {
  lbDay = +b.dataset.lb;
  document.querySelectorAll('[data-lb]').forEach((x) => x.setAttribute('aria-selected', x === b));
  leaderboard();
}));
async function leaderboard() {
  if (!S) return;
  const d = new Date(S.day + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() - lbDay);
  const { data, error } = await sb.rpc('daily_leaderboard', { p_day: d.toISOString().slice(0, 10) });
  if (error) { $('lb').innerHTML = ''; return; }
  const mine = data.find((r) => r.user_id === user?.id);
  if (!lbDay && $('myrank')) $('myrank').querySelector('b').textContent = mine ? `#${mine.rank} of ${data.length}` : '–';
  $('lb').innerHTML = data.map((r) => `<li class="${r.user_id === user?.id ? 'me' : ''}"><span class="rk">${r.rank}</span>${avatar(r.avatar_url, r.name, 24)}
      <a href="profile.html?id=${esc(r.user_id)}">${esc(r.name)}</a><b class="${r.score < 0 ? 'neg' : ''}">${gp(r.score)}</b>
      <small class="muted">${r.n_right} right${r.avg_ms ? ` · ${(r.avg_ms / 1000).toFixed(2)}s buzz` : ''}${r.prize ? ` · <span class="dprize">won ${gp(r.prize)}</span>` : ''}</small></li>`).join('')
    || `<li class="muted">${lbDay ? 'Nobody played yesterday.' : 'Nobody has finished today\'s board yet.'}</li>`;
}

await load();
