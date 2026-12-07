// Viewer skilling (patch 024): people watching a live game sometimes get a tree or rock on their screen. Clicking it
// chops or mines it and the GP goes to their bank. The database decides everything (whether something spawns, what,
// the gap between tries, the 20 s window, the daily cap); this only asks now and then and shows what it's told.
// Never on the stream view, never for seated players or the host (play.js decides who runs it).
import { gp, myBank } from './app.js?v=1796604701';

const TREES = { tree: 'logs', oak: 'oak logs', willow: 'willow logs', maple: 'maple logs', yew: 'yew logs', magic: 'magic logs' };
const ROCKS = { copper: 'copper', tin: 'tin', iron: 'iron', coal: 'coal', mithril: 'mithril', adamantite: 'adamantite', runite: 'runite' };
const NAMES = { tree: 'Tree', oak: 'Oak tree', willow: 'Willow tree', maple: 'Maple tree', yew: 'Yew tree', magic: 'Magic tree',
  copper: 'Copper rocks', tin: 'Tin rocks', iron: 'Iron rocks', coal: 'Coal rocks', mithril: 'Mithril rocks', adamantite: 'Adamantite rocks', runite: 'Runite rocks' };

export function createSkilling({ sb, gameId, onSound = () => {} }) {
  let on = false, timer = null, node = null, busy = false;
  const wait = () => 50000 + Math.random() * 30000;   // the database refuses tries closer than 45 s anyway
  async function tick() {
    timer = null;
    if (!on) return;
    if (!node && !busy && document.visibilityState === 'visible') {
      busy = true;
      try { const { data } = await sb.rpc('skill_spawn', { p_game: gameId }); if (data?.node && on) show(data); } catch {}
      busy = false;
    }
    if (on) timer = setTimeout(tick, wait());
  }
  function show(s) {
    const tree = s.node in TREES, el = document.createElement('button');
    el.type = 'button'; el.className = 'skill-node ' + (tree ? 'tree' : 'rock');
    el.setAttribute('aria-label', `${NAMES[s.node]}: click to ${tree ? 'chop it' : 'mine it'}`);
    el.title = `${tree ? 'Chop down' : 'Mine'} ${NAMES[s.node]}`;
    el.innerHTML = `<img src="img/skill/${s.node}.webp" alt="" draggable="false">`;
    // in the margin beside the page when there's room for it, else low in a corner (over the edge of the podiums)
    const main = document.querySelector('main') || document.body, r = main.getBoundingClientRect(), W = innerWidth, H = innerHeight;
    const left = Math.random() < 0.5, half = tree ? 70 : 60, room = left ? r.left : W - r.right;
    const x = room >= half * 2 + 10 ? (left ? room / 2 : W - room / 2) : (left ? half + 8 + Math.random() * 40 : W - half - 8 - Math.random() * 40);
    const y = room >= half * 2 + 10 ? H * (0.3 + Math.random() * 0.4) : H * (0.72 + Math.random() * 0.1);
    el.style.left = x + 'px'; el.style.top = y + 'px';
    document.body.appendChild(el);
    node = { el, s };
    const cr = document.querySelector('footer.credit');
    if (cr && !cr.dataset.skill) { cr.dataset.skill = '1'; cr.insertAdjacentHTML('afterbegin', 'Tree and rock pictures from the <a href="https://oldschool.runescape.wiki/">Old School RuneScape Wiki</a>. '); }
    const gone = setTimeout(() => leave(el, 'fade'), Math.max(1000, s.ms || 20000));
    el.style.setProperty('--life', ((s.ms || 20000) / 1000) + 's');
    el.addEventListener('click', async () => {
      if (el.disabled) return; el.disabled = true; clearTimeout(gone);
      el.classList.add('working');
      let got = 0;
      try { const { data } = await sb.rpc('skill_claim', { p_id: s.id }); got = Number(data) || 0; } catch {}
      if (got > 0) {
        onSound('wager');
        say(tree ? `You get some ${TREES[s.node]}.` : `You manage to mine some ${ROCKS[s.node]}.`, `+${gp(got)}`, el);
        if (tree) el.querySelector('img').src = 'img/skill/stump.webp';
        const w = document.getElementById('who-bank'); if (w) myBank().then((b) => { if (b != null) w.innerHTML = `<span class="sr-only">Bank </span>${gp(b)}`; });
        leave(el, tree ? 'stump' : 'mined');
      } else leave(el, 'fade');
    });
  }
  function leave(el, how) {
    el.classList.add('leave', how);
    setTimeout(() => el.remove(), how === 'stump' ? 1800 : 600);
    if (node?.el === el) node = null;
  }
  function say(text, amount, el) {
    const r = el.getBoundingClientRect(), f = document.createElement('div');
    // the coin stack grows with the amount, like coins in the inventory
    const stack = /k$/i.test(amount) && parseFloat(amount.slice(1)) >= 10 ? '10000' : /k$/i.test(amount) ? '1000' : '250';
    f.className = 'skill-gp'; f.innerHTML = `<img src="img/skill/coins_${stack}.png" alt="" width="30" height="${stack === '10000' ? 29 : 21}">${amount}`;
    f.style.left = (r.left + r.width / 2) + 'px'; f.style.top = r.top + 'px';
    document.body.appendChild(f); setTimeout(() => f.remove(), 2500);
    let box = document.getElementById('skill-msg');
    if (!box) { box = Object.assign(document.createElement('div'), { id: 'skill-msg', className: 'skill-msg' }); box.setAttribute('role', 'status'); document.body.appendChild(box); }
    box.textContent = text; box.classList.add('show'); clearTimeout(box._t); box._t = setTimeout(() => box.classList.remove('show'), 3500);
  }
  return {
    /** run while this viewer is eligible (play.js calls it on every render) */
    set(eligible) {
      if (eligible && !on) { on = true; timer = setTimeout(tick, window.__skillFirstMs ?? 20000 + Math.random() * 20000); }   // (test harness can shorten the first wait)
      if (!eligible && on) { on = false; clearTimeout(timer); timer = null; if (node) leave(node.el, 'fade'); }
    },
  };
}
