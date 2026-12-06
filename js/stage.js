// The stream view's stage: the host at a lectern on the left, each seated player's character standing behind their
// podium, idling with the game's animation. Buzzing in plays Beckon; a right answer Cheer and a wrong one Cry
// (read from score changes, so Daily Doubles and the Final reveal react too); the host nods Yes or shakes No.
// The canvases persist between updates: only the podium text and lights are redrawn.
import { esc, gp, avatar, crown, tierBadge, tierOf } from './app.js?v=1796572556';
import { CharView, lookFromRow } from './character.js?v=1796572556';

const EMOTE = { buzz: 864, right: 862, wrong: 860, yes: 855, no: 856 };
const DEFAULT_LOOK = { body: 0, kits: {}, colors: [], equipped: {}, hides: {} };

export function createStage(el, { sb, hostId }) {
  let built = '', views = new Map(), hostView = null, prevScores = null, prevBuzz = '', hostName = '';
  const looks = new Map();        // user id -> Promise<look>
  const lookOf = (uid) => {
    if (!looks.has(uid)) looks.set(uid, sb.from('characters').select('*').eq('user_id', uid).maybeSingle()
      .then(({ data }) => (data ? lookFromRow(sb, data) : DEFAULT_LOOK)).catch(() => DEFAULT_LOOK));
    return looks.get(uid);
  };
  if (hostId) sb.from('profiles').select('username').eq('id', hostId).maybeSingle().then(({ data }) => {
    hostName = data?.username || ''; const n = el.querySelector('.lectern .lname'); if (n) n.textContent = hostName;
  });

  // a character in a slot; falls back to the Discord picture where WebGL isn't available
  async function mount(slot, uid, fallback) {
    const canvas = slot.querySelector('canvas');
    try {
      const r = canvas.getBoundingClientRect();
      const v = await CharView.create(canvas, { ...camera(r.width, r.height) });
      v.set(await lookOf(uid));
      return v;
    } catch (e) { canvas.replaceWith(Object.assign(document.createElement('div'), { className: 'char-fallback', innerHTML: fallback })); return null; }
  }
  // a low camera looking up, the feet at the bottom (the podium hides the legs). The canvas is wider than the podium
  // and reaches a little above the stage (see .pod canvas) so big emotes like Cheer aren't cut off.
  const camera = (w, h) => ({ width: Math.max(60, Math.round(w)), height: Math.max(80, Math.round(h)), camY: 64, aimY: 149, camZ: 425, fov: 27.2 });
  const fit = () => {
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
      <div class="lectern"><canvas aria-hidden="true"></canvas><div class="lfront"><span class="lhost">Host</span><span class="lname">${esc(hostName)}</span></div></div>
      <div class="pods">${seated.map((p) => `<div class="pod" data-seat="${p.seat}"><span class="pod-tag"></span><canvas role="img" aria-label="${esc(p.name)}"></canvas><div class="pfront"></div></div>`).join('')}</div></div>`;
    for (const p of seated) {
      const slot = el.querySelector(`.pod[data-seat="${p.seat}"]`), x = { slot, view: null };
      views.set(p.seat, x);
      mount(slot, p.user_id, avatar(p.avatar_url, p.name, 96)).then((v) => { x.view = v; fit(); });
    }
    if (hostId) mount(el.querySelector('.lectern'), hostId, '').then((v) => { hostView = v; fit(); });
  }

  function update(players, st, { crownMap = null, ratings = null, show = true } = {}) {
    el.hidden = !show;
    if (!show) return;
    const seated = players.filter((p) => p.seat).sort((a, b) => a.seat - b.seat);
    const key = seated.map((p) => p.seat + ':' + p.user_id).join(',');
    if (key !== built) { build(seated); built = key; }
    const buzz = st.clue?.buzz_seat || null, locked = st.clue?.locked || [];
    el.querySelector('.rsstage').classList.toggle('someone-buzzed', !!buzz && ['clue', 'answer'].includes(st.phase));
    for (const p of seated) {
      const x = views.get(p.seat); if (!x) continue;
      const cls = ['pod'];
      if (st.control_seat === p.seat && st.phase === 'board') cls.push('control');
      if (buzz === p.seat) cls.push('buzzed');
      if (locked.includes(p.seat)) cls.push('locked');
      if (p.resigned_at) cls.push('resigned');
      x.slot.className = cls.join(' ');
      x.slot.querySelector('.pod-tag').textContent = p.resigned_at ? 'Resigned' : buzz === p.seat ? 'Answering' : st.control_seat === p.seat && st.phase === 'board' ? 'Picking' : '';
      const r = crownMap?.get(p.user_id), rt = ratings?.get(p.user_id), t = rt != null ? tierOf(rt) : null;
      x.slot.querySelector('.pfront').innerHTML = `<div class="pname"><span>${esc(p.name)}</span>${r ? crown(r, 22) : ''}${t ? tierBadge(t, { size: 18 }) : ''}</div>
        <div class="score${p.score < 0 ? ' neg' : ''}">${gp(p.score)}</div>`;
    }
    // emotes: a new buzz, then score changes (right / wrong) with the host's nod or head shake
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
        if (p.score > was) up = true; else down = true;
      }
      if (up || down) hostView?.play(up ? EMOTE.yes : EMOTE.no);
    }
    prevScores = scores;
  }
  return { update };
}
