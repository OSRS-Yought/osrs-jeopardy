// Draws the public game state. Shared by the contestant page, the big board and the host console.
import { esc, gp, handScale, spinState, isWinner, avatar, timeLeft, crown, TIERS, tierBadge, tierOf, STAKES, stakeOf, rankedPayouts, UNRANKED_WIN, UNRANKED_PLAY } from './app.js?v=1796665003';

// pick: the square the player in control locked in ({ col, row }, from games.board_pick); pickable: this is that
// player's own board, so squares are buttons (data-pcol); pending: their first click, waiting for the second.
export function boardHTML(st, { clickable = false, ddMarks = [], pick = null, pickable = false, pending = null } = {}) {
  if (!st.categories) return '';
  const cats = st.categories.map((c) => `<div class="cat">${esc(c)}</div>`).join('');
  let cells = '';
  for (let r = 0; r < 5; r++) {
    for (let c = 0; c < 6; c++) {
      const taken = st.taken?.[c]?.[r];
      const v = st.values[r];
      const dd = ddMarks.some(([x, y]) => x === c && y === r);
      const picked = pick && pick.col === c && pick.row === r, wait = pending && pending.col === c && pending.row === r;
      const label = taken ? '' : wait ? `${gp(v)}<small>Click again to lock in</small>` : gp(v);
      const cls = `cell${dd ? ' dd-mark' : ''}${picked ? ' picked' : ''}${wait ? ' pending' : ''}`;
      cells += clickable && !taken
        ? `<button class="${cls}" data-col="${c}" data-row="${r}" aria-label="${esc(st.categories[c])} for ${gp(v)}${dd ? ', Daily Double' : ''}${picked ? ', the player\'s pick' : ''}">${label}</button>`
        : pickable && !taken
        ? `<button class="${cls}" data-pcol="${c}" data-prow="${r}" aria-label="${esc(st.categories[c])} for ${gp(v)}${wait ? ', click again to lock it in' : ''}">${label}</button>`
        : `<div class="${cls}${taken ? ' taken' : ''}">${label}</div>`;
    }
  }
  return `<div class="board" role="grid" aria-label="Round ${st.round} board">${cats}${cells}</div>`;
}

// portraits: user id -> a still of their character (shown in place of the Discord picture)
export function podiumsHTML(players, st, { crownMap = null, links = false, ratings = null, portraits = null } = {}) {
  const seated = players.filter((p) => p.seat).sort((a, b) => a.seat - b.seat);
  const locked = st.clue?.locked || [];
  const sp = st.phase === 'spin' ? spinState(st.spin) : null;
  return `<div class="podiums">${seated.map((p) => {
    const cls = ['podium'];
    const answering = st.clue?.buzz_seat === p.seat && !locked.includes(p.seat) && ['clue', 'answer'].includes(st.phase);
    const picking = sp ? sp.seat === p.seat && !sp.landed : st.control_seat === p.seat && st.phase === 'board';
    const first = sp?.landed && sp.seat === p.seat;
    if (picking) cls.push('control');
    if (answering || first) cls.push('buzzed');
    if (locked.includes(p.seat)) cls.push('locked');
    if (p.resigned_at) cls.push('resigned');
    // the podium's bottom section says what's happening (plain lettering; names are the handwriting)
    const status = p.resigned_at ? ['res', 'Resigned'] : first ? ['first', 'Picks first'] : answering ? ['ans', 'Answering']
      : picking && !sp ? ['pick', 'Picking'] : st.phase === 'dd' && st.control_seat === p.seat ? ['ans', 'Daily Double'] : null;
    const r = crownMap?.get(p.user_id);
    const rt = ratings?.get(p.user_id), t = rt != null ? tierOf(rt) : null;
    const pic = portraits?.get(p.user_id);
    const nm = `${pic ? `<img class="pchar" src="${pic}" alt="" width="40" height="40">` : avatar(p.avatar_url, p.name, 24)}<span>${esc(p.name)}</span>${r ? crown(r, 20) : ''}${t ? tierBadge(t, { size: 15 }) : ''}`;
    return `<div class="${cls.join(' ')}"><div class="pname">${links ? `<a class="plink" href="profile.html?id=${esc(p.user_id)}" target="_blank" rel="noopener">${nm}</a>` : nm}</div>
      <div class="score${p.score < 0 ? ' neg' : ''}">${gp(p.score)}</div>${status ? `<div class="pstatus ${status[0]}">${status[1]}</div>` : ''}</div>`;
  }).join('')}</div>`;
}

/** Round one's first pick: the host spins and a light lands on a random player (the podiums do the chase). */
export function spinHTML(st, players) {
  const sp = spinState(st.spin), who = sp?.landed ? players.find((p) => p.seat === sp.seat) : null;
  return `<div class="spin-screen"><div class="spin-title">Who picks first?</div>
    <div class="spin-sub">${!st.spin ? 'The host spins, and it lands on a random player.' : who ? `<strong>${esc(who.name)}</strong> picks first!` : 'Spinning…'}</div></div>`;
}

export function timerHTML(st) {
  if (!st.timer) return '';
  const left = timeLeft(st.timer);
  const pct = Math.max(0, Math.min(100, (left / st.timer.ms) * 100));
  return `<div class="timerbar" aria-hidden="true"><i style="width:${pct}%"></i></div>`;
}

/** The clue's tier (1–6, Easy to Grandmaster) as a small badge for the clue screen. */
export const tierChip = (n) => (n ? tierBadge(TIERS[n - 1], { size: 16, label: true, title: `${TIERS[n - 1].name} clue` }) : '');

export function clueHTML(st, players, { showAnswer = false, answer = '' } = {}) {
  const c = st.clue;
  if (!c) return '';
  const buzzer = c.buzz_seat ? players.find((p) => p.seat === c.buzz_seat) : null;
  if (st.phase === 'dd' && !c.text) {
    return `<div class="clue-screen"><div class="clue-meta"><span>${esc(c.category)}</span><span>${gp(c.value)}</span></div>
      <div class="dd-banner">DAILY<br>DOUBLE</div></div>`;
  }
  const media = c.media_url ? `<p class="muted" style="margin-top:16px">Listen for the 10-second clip</p>` : '';
  const who = buzzer || (c.dd && c.wager != null ? players.find((p) => p.seat === st.control_seat) : null);
  const status = st.armed_seq ? `<p style="margin-top:14px"><span class="armed-dot"></span>Buzzers open</p>`
    : buzzer ? `<p style="margin-top:14px;font-weight:700">${esc(buzzer.name)} buzzed in</p>` : '';
  const said = c.said && who ? `<p class="said"><span>${esc(who.name)}:</span> ${esc(c.said)}</p>` : '';
  const ans = (c.answer || (showAnswer && answer)) ? `<div class="clue-answer">${esc(c.answer || answer)}</div>${c.answer && c.also ? `<div class="clue-also">Also right: ${esc(c.also)}</div>` : ''}${creditHTML(c.answer && c.by)}` : '';
  return `<div class="clue-screen"><div class="clue-meta"><span>${esc(c.category)}</span><span>${tierChip(c.tier)}${c.dd ? 'Daily Double · ' + gp(c.wager) : gp(c.value)}</span></div>
    <div class="clue-text">${esc(c.text)}</div>${media}${said}${ans}${status}${timerHTML(st)}</div>`;
}

// "Clue by <player>" under the answer of a clue a player wrote.
export function creditHTML(by) {
  return by ? `<p class="clue-by">Clue by <strong>${esc(by.name)}</strong></p>` : '';
}

function tiebreakHTML(tb, players, st) {
  if (!tb) return '';
  const winner = tb.answer && st.winner_seat ? players.find((p) => p.seat === st.winner_seat) : null;
  return `<div class="clue-screen tiebreak"><div class="clue-meta"><span>${esc(tb.category)}</span><span>Tiebreaker</span></div>
    <div class="clue-text">${esc(tb.text)}</div>
    ${tb.answer ? `<div class="clue-answer">${esc(tb.answer)}</div>${creditHTML(tb.by)}` : '<p style="margin-top:14px">First tied player to answer it right wins.</p>'}
    ${winner ? `<p style="margin-top:10px;font-weight:700">${esc(winner.name)} wins the tiebreaker</p>` : st.tie && tb.answer ? '<p style="margin-top:10px;font-weight:700">Nobody got it: it\'s a tie</p>' : ''}</div>`;
}

export function finalHTML(st, players) {
  const f = st.final || {};
  if (st.phase === 'tiebreak') return tiebreakHTML(st.tiebreak, players, st);
  if (st.phase === 'final_category') {
    return `<div class="clue-screen"><div class="clue-meta"><span>Final round</span><span>${tierChip(f.tier)}</span></div>
      <p class="muted" style="font-size:20px">The category is</p><div class="clue-text">${esc(f.category)}</div>
      <p class="muted" style="margin-top:20px">Players above zero: make your wager.</p></div>`;
  }
  if (st.phase === 'final_clue') {
    return `<div class="clue-screen"><div class="clue-meta"><span>${esc(f.category)}</span><span>${tierChip(f.tier)}Final</span></div>
      <div class="clue-text">${esc(f.text)}</div>${f.locked ? '<p style="margin-top:16px;font-weight:700">Time\'s up</p>' : ''}${timerHTML(st)}</div>`;
  }
  if (st.phase === 'final_reveal' || st.phase === 'done') {
    // player by player (host.js finalStep): the latest answer in the spotlight, earlier ones in a strip below
    const rev = f.reveal || [], spot = st.phase === 'final_reveal' ? rev[rev.length - 1] : null, earlier = spot ? rev.slice(0, -1) : rev;
    const nameOf = (seat) => players.find((x) => x.seat === seat)?.name || 'Seat ' + seat;
    const scoreOf = (seat) => players.find((x) => x.seat === seat)?.score;
    // a typed answer is written out in that player's hand (app.js handFor), so it lands like a drawn one
    const handOf = (seat) => players.find((x) => x.seat === seat)?.hand;
    const written = (r, big) => `${r.drawing ? `<img src="${esc(r.drawing)}" alt="${esc(nameOf(r.seat) + "'s written answer")}">` : ''}${r.answer && !r.drawing
      ? `<p class="fr-hand${big ? ' big' : ''}" style="font-family:'${esc(handOf(r.seat) || 'Caveat')}', cursive;--hs:${handScale(handOf(r.seat))}">${esc(r.answer)}</p>`
      : r.answer ? `<p class="fr-typed${big ? ' big' : ''}">${esc(r.answer)}</p>` : ''}${!r.drawing && !r.answer ? '<p class="muted fr-typed">No answer</p>' : ''}`;
    const verdict = (r) => r.correct == null ? '' : `<p class="fr-verdict ${r.correct ? 'ok' : 'bad'}">${r.correct ? 'Correct' : 'Wrong'} · ${r.correct ? '+' : '−'}${gp(r.wager || 0)}${scoreOf(r.seat) != null ? ` · now ${gp(scoreOf(r.seat))}` : ''}</p>`;
    const nobody = !(f.order?.length || rev.length) && !(f.eligible?.length);
    const upNext = nobody ? `<p class="muted" style="font-size:20px;margin-top:18px">Nobody was above zero, so nobody played the Final.</p>`
      : st.phase === 'final_reveal' && !spot ? `<p class="muted" style="font-size:20px;margin-top:18px">Here come the answers, lowest score first…</p>` : '';
    return `<div class="panel final-rev"><h2>${esc(f.category)}</h2><p class="clue-text" style="font-size:22px">${esc(f.text || '')}</p>
      ${f.answer ? `<p class="clue-answer" style="font-size:26px">${esc(f.answer)}</p>${f.also ? `<p class="clue-also">Also right: ${esc(f.also)}</p>` : ''}${creditHTML(f.by)}` : ''}
      ${upNext}${spot ? `<div class="fr-spot${spot.correct == null ? '' : spot.correct ? ' ok' : ' bad'}"><div class="fr-name">${esc(nameOf(spot.seat))}</div>${written(spot, true)}${spot.correct == null ? '<p class="fr-verdict wait">…</p>' : verdict(spot)}</div>` : ''}
      ${earlier.length ? `<div class="final-grid${spot ? ' fr-strip' : ''}">${earlier.map((r) => `<div class="final-card"><div class="pname" style="font-weight:700">${esc(nameOf(r.seat))}</div>${written(r)}${verdict(r)}</div>`).join('')}</div>` : ''}
      ${st.tiebreak?.answer ? `<div style="margin-top:16px">${tiebreakHTML(st.tiebreak, players, st)}</div>` : ''}</div>`;
  }
  return '';
}

export function statusLine(st, players) {
  const ctl = players.find((p) => p.seat === st.control_seat);
  switch (st.phase) {
    case 'lobby': return 'Waiting for the host to start.';
    case 'intro': return 'Meet the categories.';
    case 'board': return ctl ? `${ctl.name} picks the next clue.` : 'Pick a clue.';
    case 'spin': { const sp = spinState(st.spin), w = sp?.landed && players.find((p) => p.seat === sp.seat); return w ? `${w.name} picks first.` : st.spin ? 'Spinning for first pick…' : 'Who picks first? The host is about to spin.'; }
    case 'round_end': return st.round === 1 ? 'End of round one.' : 'End of round two. Final coming up.';
    case 'done': return 'Game over.';
    default: return '';
  }
}

export function introHTML(st) {
  const i = st.intro?.i ?? -1;
  const vals = st.values?.length ? st.values : (st.round === 2 ? [400000, 800000, 1200000, 1600000, 2000000] : [200000, 400000, 600000, 800000, 1000000]);
  const cats = st.categories.map((c, k) => k <= i
    ? `<div class="cat${k === i ? ' reveal' : ''}">${esc(c)}</div>`
    : `<div class="cat cat-hidden"><img src="img/emblem.svg" alt="" width="64" height="64"></div>`).join('');
  let cells = '';
  for (let r = 0; r < 5; r++) for (let c = 0; c < 6; c++) cells += `<div class="cell">${gp(vals[r])}</div>`;
  const cap = i < 0
    ? `<div class="intro-cap"><span class="cap-k">${st.round === 2 ? 'Round two' : 'Round one'}</span><span class="cap-n">Here are the categories</span></div>`
    : `<div class="intro-cap"><span class="cap-k">Category ${i + 1} of 6</span><span class="cap-n">${esc(st.categories[i])}</span>${st.intro.blurbs?.[i] ? `<span class="cap-b">${esc(st.intro.blurbs[i])}</span>` : ''}</div>`;
  return `<div class="intro-wrap"><div class="board" aria-label="Categories being revealed">${cats}${cells}</div>${cap}</div>`;
}

// A category name that won't fit its column (one long word like ABBREVIATIONS can't wrap) gets the largest size that does.
function fitCat(el) {
  el.style.fontSize = '';
  // the text's own width against the room inside the padding (scrollWidth never drops below clientWidth, so it can't
  // be compared with a margin); a little air so the letters' shadow clears the edge
  const cs = getComputedStyle(el), room = el.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight) - 4;
  const range = document.createRange(); range.selectNodeContents(el);
  const fits = () => range.getBoundingClientRect().width <= room;
  if (!el.clientWidth || fits()) return;
  const base = parseFloat(getComputedStyle(el).fontSize);
  let lo = 0.4, hi = 1;
  for (let n = 0; n < 7; n++) { const mid = (lo + hi) / 2; el.style.fontSize = (base * mid) + 'px'; if (fits()) lo = mid; else hi = mid; }
  el.style.fontSize = (base * lo) + 'px';
}

// Fit clue text to the screen. On the stream view (fixed height), use the largest size that fits.
// Elsewhere, long clues get a smaller size so a paragraph doesn't fill a phone.
export function fitClues(root) {
  root.querySelectorAll('.board .cat').forEach(fitCat);
  root.querySelectorAll('.clue-screen').forEach((box) => {
    const texts = [...box.querySelectorAll('.clue-text')];
    if (!texts.length) return;
    texts.forEach((t) => { t.style.fontSize = ''; });
    const base = texts.map((t) => parseFloat(getComputedStyle(t).fontSize));
    const scale = (k) => texts.forEach((t, i) => { t.style.fontSize = (base[i] * k) + 'px'; });
    if (getComputedStyle(box).overflowY !== 'hidden') {
      texts.forEach((t, i) => { const len = t.textContent.length; if (len > 110) t.style.fontSize = Math.max(14, base[i] * Math.sqrt(110 / len)) + 'px'; });
      return;
    }
    const fits = () => box.scrollHeight <= box.clientHeight + 1;
    scale(1); if (fits()) return;
    let lo = 0.15, hi = 1;
    for (let n = 0; n < 9; n++) { const mid = (lo + hi) / 2; scale(mid); if (fits()) lo = mid; else hi = mid; }
    scale(lo);
  });
}

// ── end of game: one card per player, gold/silver/bronze crowns, tonight's stats fading to lifetime stats and back ──
// extra: { stats: Map(user_id -> { ddRight, ddAll, steals, biggest }), life: Map(user_id -> hiscores row + rank), isTest }
export function resultsHTML(st, players, extra = {}) {
  const cards = resultCards(st, players, extra);
  const n = cards.size, cols = n <= 4 ? Math.max(1, n) : 3;
  return `<div class="results rows-${n <= 4 ? 1 : 2} cols-${cols}" style="--cols:${cols}"><div class="rtitle">Final standings</div><div class="rgrid">${[...cards.values()].map((c) => c.html).join('')}</div></div>`;
}

/** Each seated player's results card, in finishing order: user id -> { place, html } (the stream's end screen puts
 *  each one above that player's podium). */
export function resultCards(st, players, extra = {}) {
  const seated = players.filter((p) => p.seat);
  const order = seated.slice().sort((a, b) => (b.score - a.score) || (isWinner(st, b.seat) - isWinner(st, a.seat)));
  const placeOf = (p) => (isWinner(st, p.seat) ? 1 : 1 + order.filter((o) => o.score > p.score || (o.score === p.score && isWinner(st, o.seat))).length);
  const ord = (n) => n + (n % 10 === 1 && n % 100 !== 11 ? 'st' : n % 10 === 2 && n % 100 !== 12 ? 'nd' : n % 10 === 3 && n % 100 !== 13 ? 'rd' : 'th');
  const pct = (r, w) => (r + w ? Math.round((100 * r) / (r + w)) + '%' : '–');
  const row = (label, value) => `<div class="rrow"><span>${label}</span><strong>${value}</strong></div>`;
  // What each player banked (patch 009): ranked shows profit or loss against the buy-in
  const bankedTxt = (v, buy) => buy ? `${gp(v)} <span class="${v >= buy ? 'up' : 'down'}">(${v >= buy ? '+' : '−'}${gp(Math.abs(v - buy))})</span>` : `+${gp(v)}`;
  // Tier badge, plus tonight's rating change once the game has counted
  const rtag = (r) => { if (!r) return ''; const t = tierOf(r.rating), c = r.change == null ? '' : Math.round(r.change);
    return `<span class="rtier">${tierBadge(t, { size: 16, title: `${t.name} · rating ${Math.round(r.rating)}` })}${c === '' ? '' : `<span class="${c >= 0 ? 'up' : 'down'}">${c >= 0 ? '▲' : '▼'}${Math.abs(c)}</span>`}</span>`; };
  return new Map(order.map((p) => {
    const place = placeOf(p), g = extra.stats?.get(p.user_id) || {}, l = extra.life?.get(p.user_id);
    const finalTxt = p.final_correct === true ? '<span class="good">Right</span>' : p.final_correct === false ? '<span class="bad">Wrong</span>' : '–';
    const tonight = `<div class="rface rgame"><div class="rlabel">Tonight</div><div class="rbig">${gp(p.score)}</div>
      ${row('Right / wrong', `${p.correct_count || 0} / ${p.wrong_count || 0}`)}${extra.banked?.has(p.user_id) ? '' : row('Accuracy', pct(p.correct_count || 0, p.wrong_count || 0))}
      ${row('Fastest buzz', p.best_reaction_ms != null ? p.best_reaction_ms + ' ms' : '–')}
      ${g.ddAll ? row('Daily Doubles', `${g.ddRight} / ${g.ddAll}`) : ''}${g.steals ? row('Steals', g.steals) : ''}
      ${g.biggest ? row('Biggest clue', gp(g.biggest)) : ''}${row('Final', finalTxt)}
      ${extra.banked?.has(p.user_id) ? row('Banked', bankedTxt(extra.banked.get(p.user_id), extra.buyIn)) : ''}</div>`;
    const lifetime = l
      ? `<div class="rface rlife"><div class="rlabel">Lifetime${extra.isTest ? ' · test games don\'t count' : ''}</div><div class="rbig">${gp(l.lifetime_gp)}</div>
        ${row('Hiscores', '#' + l.rank)}${row('Games / wins', `${l.games_played} / ${l.wins}`)}${row('Accuracy', pct(l.correct || 0, l.wrong || 0))}
        ${row('Best game', gp(l.best_game_gp))}${row('Fastest buzz', l.fastest_buzz_ms != null ? l.fastest_buzz_ms + ' ms' : '–')}
        ${row('Finals right', l.finals_correct || 0)}</div>`
      : `<div class="rface rlife"><div class="rlabel">Lifetime</div><p class="rnone">No saved games yet${extra.isTest ? ': test games don\'t count' : ''}.</p></div>`;
    const card = `<div class="rcard place-${place}">
      <div class="rhead"><span class="ravatar">${avatar(p.avatar_url, p.name, 56)}${place <= 3 ? `<span class="rcrown">${crown(place, 40)}</span>` : ''}</span>
        <div class="rwho"><div class="rname">${esc(p.name)}</div><div class="rplace">${ord(place)}${isWinner(st, p.seat) ? (st.tie ? ' · Tied for the win' : ' · Winner') : ''}${rtag(extra.rating?.get(p.user_id))}</div></div></div>
      <div class="rfaces">${tonight}${lifetime}</div></div>`;
    return [p.user_id, { place, html: card }];
  }));
}

/** Tonight's extras from the game log (readable by anyone once the game is finished). */
export function gameLogStats(events) {
  const ddClues = new Set(events.filter((e) => e.kind === 'dd_wager').map((e) => e.clue_id));
  const out = new Map(), get = (u) => out.get(u) || out.set(u, { ddRight: 0, ddAll: 0, steals: 0, biggest: 0 }).get(u);
  let cur = null, otherWrong = new Set();
  for (const e of events) {
    if (e.kind === 'pick') { cur = e.clue_id; otherWrong = new Set(); continue; }
    if (e.kind !== 'judge' || !e.user_id) continue;
    const right = !!e.data?.right, amt = +e.data?.amount || 0, dd = e.data?.dd ?? ddClues.has(e.clue_id), s = get(e.user_id);
    if (dd) { s.ddAll++; if (right) s.ddRight++; }
    if (right) { s.biggest = Math.max(s.biggest, amt); if (!dd && e.clue_id === cur && [...otherWrong].some((u) => u !== e.user_id)) s.steals++; }
    else if (e.clue_id === cur) otherWrong.add(e.user_id);
  }
  return out;
}

// ── Payouts, shown up front (patch 009) ──
const PLACES = ['1st', '2nd', '3rd', '4th', '5th', '6th'];
/** Full payout table for a game type: rows for 2–6 players, columns for places. stake = null for unranked. */
export function payoutTableHTML(stake) {
  const s = stakeOf(stake);
  const row = (n) => { const pay = s ? rankedPayouts(s.buy, n) : [UNRANKED_WIN, ...Array(n - 1).fill(UNRANKED_PLAY)];
    return `<tr><th scope="row">${n} players</th>${PLACES.map((_, k) => `<td class="${k === 0 ? 'win' : ''}">${k < n ? gp(pay[k]) : ''}</td>`).join('')}</tr>`; };
  return `<table class="paytable"><thead><tr><th scope="col">Players</th>${PLACES.map((p) => `<th scope="col">${p}</th>`).join('')}</tr></thead>
    <tbody>${[2, 3, 4, 5, 6].map(row).join('')}</tbody></table>`;
}
/** Championships and qualifiers (patch 021): what's at stake, from the season (League) the game belongs to. */
export function eventHTML(game, season) {
  const L = esc(season?.league || 'this season\'s');
  if (game.mode === 'qualifier') return `<p class="tiny" style="margin:0">${L} qualifier: free to play and counts for tiers. The winner takes a seat at the ${L} championship.</p>`;
  const prizes = season?.prizes || [];
  return `<ol class="paynow champ">${['dragon', 'rune', 'adamant'].map((t, k) => `<li><span class="pn-place">${PLACES[k]}</span>
      ${season ? `<img src="img/items/${esc(season.trophy)}-${t}-trophy.png" alt="${esc(season.league)} ${t} trophy" width="30" height="30">` : ''}<span class="pn-amt${k === 0 ? ' win' : ''}">${gp(prizes[k] || 0)}</span></li>`).join('')}</ol>
    <p class="tiny" style="margin:0">The ${L} championship: free to play and counts for tiers. Only the season's qualified players can sit; the top three take home the trophies and the House's prize money.</p>`;
}
/** "If it starts now": each place's payout for the current number of seated players, with profit or loss for ranked. */
export function payoutNowHTML(game, n) {
  if (game.mode === 'championship' || game.mode === 'qualifier') return eventHTML(game, game.season);
  if (!n) return '<p class="muted" style="margin:0">Payouts show here once players are seated.</p>';
  const s = game.mode === 'ranked' ? stakeOf(game.stake) : null;
  const pay = s ? rankedPayouts(s.buy, n) : [UNRANKED_WIN, ...Array(n - 1).fill(UNRANKED_PLAY)];
  return `<ol class="paynow">${pay.map((v, k) => { const net = s ? v - s.buy : null;
    return `<li><span class="pn-place">${PLACES[k]}</span><span class="pn-amt${k === 0 ? ' win' : ''}">${gp(v)}</span>${net == null ? '' : `<span class="pn-net ${net >= 0 ? 'up' : 'down'}">${net >= 0 ? '+' : '−'}${gp(Math.abs(net))}</span>`}</li>`; }).join('')}</ol>`;
}
