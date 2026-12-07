// The stream view's stage: the host at a lectern on the left, each seated player's character standing behind their
// podium, idling with the game's animation. Buzzing in plays Beckon; a right answer Cheer and a wrong one Cry
// (read from score changes, so Daily Doubles and the Final reveal react too); the host nods Yes or shakes No.
// Each character stands behind the prototype's 3D podium (js/podium.js) in its own canvas; the canvases persist
// between updates, and only the podium screens and lights change.
import { esc, gp, avatar, CROWN, tierOf, handFor, spinState, isWinner } from './app.js?v=1796664854';
import { CharView, lookFromRow } from './character.js?v=1796664854';
import { buildPodium, PODIUM } from './podium.js?v=1796664854';

const EMOTE = { buzz: 864, right: 862, cheer: 862, wrong: 860, yes: 855, no: 856, clap: 865, dance: 866, joy: 2109 };
const PLACE = ['', '1st', '2nd', '3rd', '4th', '5th', '6th'], PLACE_COLOR = ['', '#ffd84a', '#e6ecf5', '#f0a868', '#fff', '#fff', '#fff'];
const DEFAULT_LOOK = { body: 0, kits: {}, colors: [], equipped: {}, hides: {} };

export function createStage(el, { sb, hostId, gameId = '', hostNpc = null }) {   // hostNpc: House games' Quiz Master
  const hostHand = hostId || hostNpc ? handFor(gameId + (hostId || hostNpc)) : null;
  let spinCheered = null, built = '', views = new Map(), hostView = null, prevScores = null, prevBuzz = '', hostName = '';
  const looks = new Map();        // user id -> Promise<look>
  const lookOf = (uid) => {
    if (uid === 'npc:' + hostNpc) return Promise.resolve({ npc: hostNpc });
    if (!looks.has(uid)) looks.set(uid, sb.from('characters').select('*').eq('user_id', uid).maybeSingle()
      .then(({ data }) => (data ? lookFromRow(sb, data) : DEFAULT_LOOK)).catch(() => DEFAULT_LOOK));
    return looks.get(uid);
  };
  let hostPodium = null;
  if (hostNpc) hostName = 'Quiz Master';
  if (hostId) sb.from('profiles').select('username').eq('id', hostId).maybeSingle().then(({ data }) => {
    hostName = data?.username || ''; hostPodium?.setName(hostName, hostHand);
  });

  // a character in a slot; falls back to the Discord picture where WebGL isn't available
  async function mount(slot, uid, fallback, podium) {
    const canvas = slot.querySelector('canvas');
    try {
      const r = canvas.getBoundingClientRect();
      const v = await CharView.create(canvas, { width: Math.max(60, Math.round(r.width)), height: Math.max(80, Math.round(r.height)), frame, charZ: -40,
        petAt: { x: PODIUM.W / 2 - 24, y: PODIUM.TOP, z: 14, turn: -0.45, maxH: 52, maxW: 84, fit: true } });   // their pet sits on the podium's top, beside them
      v.add(podium.group);
      v.set(await lookOf(uid));
      return v;
    } catch (e) { canvas.replaceWith(Object.assign(document.createElement('div'), { className: 'char-fallback', innerHTML: fallback })); return null; }
  }
  // A level camera framed on the podium: the podium (with its counter) fills the slot's width and stands on the bottom
  // edge. The canvas is 1.5x the slot's width and reaches a little above the stage (see .pod canvas), so big emotes
  // like Cheer aren't cut off.
  const frame = (w, h) => {
    const d = 600 - (PODIUM.D / 2 + 5), vw = (PODIUM.W + 8) * 1.5, vh = vw * h / w;
    return { fov: 2 * Math.atan(vh / 2 / d) * 180 / Math.PI, camY: vh / 2, aimY: vh / 2, camZ: 600 };
  };
  const fit = () => {
    const pw = el.querySelector('.pod')?.getBoundingClientRect().width;      // the lectern never outsizes the podiums
    if (pw) el.style.setProperty('--podw', pw + 'px');
    for (const [slot, v] of [...[...views.values()].map((x) => [x.slot, x.view]), [el.querySelector('.lectern'), hostView]]) {
      if (!slot || !v) continue;
      const r = slot.querySelector('canvas')?.getBoundingClientRect(); if (r) v.resize(Math.round(r.width), Math.round(r.height));
    }
  };
  new ResizeObserver(() => fit()).observe(el);

  function build(seated) {
    for (const x of views.values()) x.view?.destroy();
    hostView?.destroy(); views = new Map(); hostView = null;
    el.innerHTML = `<div class="rsstage">
      <div class="lectern"><canvas role="img" aria-label="The host"></canvas></div>
      <div class="pods">${seated.map((p) => `<div class="pod" data-seat="${p.seat}"><span class="pod-tag"></span><canvas role="img" aria-label="${esc(p.name)}"></canvas><span class="sr-only pod-text"></span></div>`).join('')}</div></div>`;
    for (const p of seated) {
      const slot = el.querySelector(`.pod[data-seat="${p.seat}"]`), x = { slot, view: null, podium: buildPodium() };
      views.set(p.seat, x);
      mount(slot, p.user_id, `${avatar(p.avatar_url, p.name, 96)}<span class="pod-fb-name">${esc(p.name)}</span><span class="pod-fb-score"></span>`, x.podium).then((v) => { x.view = v; fit(); });
    }
    hostPodium = buildPodium({ host: true }); hostPodium.setScore('HOST'); hostPodium.setName(hostName, hostHand);
    if (hostId || hostNpc) mount(el.querySelector('.lectern'), hostNpc ? 'npc:' + hostNpc : hostId, '', hostPodium).then((v) => { hostView = v; fit(); });
  }

  // End of the game: the winner celebrates (Jump for Joy, Cheer, Dance in turn); everyone else and the host clap
  let endTimer = null;
  function celebrate(st) {
    if (endTimer) return;
    let i = 0;
    const beat = () => {
      for (const [seat, x] of views) {
        if (isWinner(st, seat)) x.view?.play([EMOTE.joy, EMOTE.cheer, EMOTE.dance][i % 3]);
        else if (i < 4) x.view?.play(EMOTE.clap);
      }
      if (i < 4) hostView?.play(EMOTE.clap);
      i++;
    };
    setTimeout(beat, 900); endTimer = setInterval(beat, 4600);
  }

  const FLASH_MS = 2200, flash = new Map(), lockedSeen = new Set(); let flashTimer = null, lastArgs = null;   // green / red podiums after a judgement
  function update(players, st, { crownMap = null, ratings = null, show = true, ending = null } = {}) {
    lastArgs = [players, st, { crownMap, ratings, show, ending }];
    el.hidden = !show;
    if (!show) return;
    const seated = players.filter((p) => p.seat).sort((a, b) => a.seat - b.seat);
    const key = seated.map((p) => p.seat + ':' + p.user_id).join(',');
    if (key !== built) { build(seated); built = key; }
    // the end of the game: results cards above the podiums, places on the podiums' lower screens
    const rs = el.querySelector('.rsstage'), done = st.phase === 'done';
    rs.classList.toggle('ending', done);
    if (done && !rs.querySelector('.end-title')) rs.insertAdjacentHTML('afterbegin', '<div class="end-title">Final standings</div>');
    if (!done) { clearInterval(endTimer); endTimer = null; }
    const buzz = st.clue?.buzz_seat || null, locked = st.clue?.locked || [];
    const sp = st.phase === 'spin' ? spinState(st.spin) : null;   // the first-pick chase (play.js re-renders each hop)
    el.querySelector('.rsstage').classList.toggle('someone-buzzed', !!buzz && !locked.includes(buzz) && ['clue', 'answer'].includes(st.phase));
    for (const p of seated) {
      const x = views.get(p.seat); if (!x) continue;
      const cls = ['pod'];
      if (st.control_seat === p.seat && st.phase === 'board') cls.push('control');
      if (buzz === p.seat) cls.push('buzzed');
      // a wrong answer: red the moment they're locked out (the score update can arrive later), dimmed once the red is over
      if (locked.includes(p.seat) && !lockedSeen.has(`${st.clue?.id}|${p.seat}`)) {
        lockedSeen.add(`${st.clue?.id}|${p.seat}`);
        flash.set(p.seat, { color: 'wrong', until: Date.now() + FLASH_MS });
        clearTimeout(flashTimer); flashTimer = setTimeout(() => update(...lastArgs), FLASH_MS + 50);
      }
      const fl = flash.get(p.seat);
      if (locked.includes(p.seat) && !(fl && fl.until > Date.now())) cls.push('locked');
      if (p.resigned_at) cls.push('resigned');
      x.slot.className = cls.join(' ');
      const answering = buzz === p.seat && !locked.includes(p.seat);
      // no floating tags over the characters' heads: the podium itself says it (Jeff, Dec 6). Yellow = picking the
      // next clue, gold = answering, green / red for a moment after a right / wrong answer; resigned stays dark.
      x.slot.querySelector('.pod-tag').textContent = '';
      const f = flash.get(p.seat), flashing = f && f.until > Date.now() ? f.color : null;
      x.podium.setName(p.name, p.hand); x.podium.setScore(gp(p.score));
      x.podium.light(p.resigned_at ? false : sp ? (sp.seat === p.seat ? (sp.landed ? 'gold' : 'pick') : false)
        : flashing || (answering || (done && isWinner(st, p.seat)) ? 'gold'
        : st.control_seat === p.seat && st.phase === 'board' ? 'pick' : false));
      // the bottom screen: what's happening (plain lettering), else their crown and tier; their place at the end
      const status = p.resigned_at ? 'Resigned' : sp ? (sp.landed && sp.seat === p.seat ? 'Picks first' : null)
        : answering ? 'Answering' : st.control_seat === p.seat && st.phase === 'board' ? 'Picking'
        : st.control_seat === p.seat && st.phase === 'dd' ? 'Daily Double' : null;
      const card = done && ending?.get(p.user_id);
      const rk = crownMap?.get(p.user_id), rt = ratings?.get(p.user_id);
      x.podium.setLower(card ? { text: PLACE[card.place], color: PLACE_COLOR[card.place] }
        : status ? { text: status, color: p.resigned_at ? '#9aa3c9' : '#ffd84a', small: true }
        : { crown: CROWN[rk] ? { fill: CROWN[rk][0], stroke: CROWN[rk][2] } : null, tier: rt != null ? tierOf(rt) : null });
      let pc = x.slot.querySelector('.pod-card');
      if (card && !pc) { pc = Object.assign(document.createElement('div'), { className: 'pod-card' }); x.slot.prepend(pc); }
      if (pc && !card) pc.remove();
      if (card && pc.dataset.html !== card.html) { pc.innerHTML = card.html; pc.dataset.html = card.html; }
      x.slot.querySelector('.pod-text').textContent = `${p.name}: ${gp(p.score)}`;
      const fb = x.slot.querySelector('.pod-fb-score'); if (fb) fb.textContent = gp(p.score);
    }
    // emotes: a new buzz, then score changes (right / wrong) with the host's nod or head shake
    if (sp?.landed && spinCheered !== st.spin.id) { spinCheered = st.spin.id; views.get(sp.seat)?.view?.play(EMOTE.joy); hostView?.play(EMOTE.clap); }
    const bk = buzz ? `${st.clue?.id}|${buzz}` : '';
    if (bk && bk !== prevBuzz) views.get(buzz)?.view?.play(EMOTE.buzz);
    prevBuzz = bk;
    const scores = new Map(seated.map((p) => [p.user_id, p.score]));
    if (prevScores) {
      let up = false, down = false;
      for (const p of seated) {
        const was = prevScores.get(p.user_id);
        if (was == null || was === p.score) continue;
        views.get(p.seat)?.view?.play(p.score > was ? EMOTE.right : EMOTE.wrong);
        const already = flash.get(p.seat);   // a lock-out's red is already running: don't restart it
        if (!(p.score < was && already?.color === 'wrong' && already.until > Date.now()))
          flash.set(p.seat, { color: p.score > was ? 'right' : 'wrong', until: Date.now() + FLASH_MS });
        clearTimeout(flashTimer); flashTimer = setTimeout(() => update(...lastArgs), FLASH_MS + 50);
        views.get(p.seat)?.podium.light(flash.get(p.seat)?.color);
        if (p.score > was) up = true; else down = true;
      }
      if (up || down) hostView?.play(up ? EMOTE.yes : EMOTE.no);
    }
    prevScores = scores;
    if (done && ending) celebrate(st);
  }
  return { update };
}
