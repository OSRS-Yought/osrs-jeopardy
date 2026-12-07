// Viewer skilling (patches 024, 025, 031): people watching a live game sometimes get a tree, rock, fishing spot, impling,
// market stall or (rarely) a crashed star on their screen. Clicking it gathers it: GP to their bank and XP in
// Woodcutting, Mining, Fishing, Hunter or Thieving.
// The database decides everything (whether something spawns, what, the catch, the gap between tries, the window,
// the daily cap, pets); this only asks now and then and shows what it's told. A star is the AFK one: one click and
// it's mined layer by layer on its own. Never on the stream view, never for seated players or the host (play.js).
import { gp, myBank, levelFor, SKILLS } from './app.js?v=1796612671';

const TREES = { tree: 'logs', oak: 'oak logs', willow: 'willow logs', maple: 'maple logs', yew: 'yew logs', magic: 'magic logs' };
const ROCKS = { copper: 'copper', tin: 'tin', iron: 'iron', coal: 'coal', mithril: 'mithril', adamantite: 'adamantite', runite: 'runite' };
const NAMES = { tree: 'Tree', oak: 'Oak tree', willow: 'Willow tree', maple: 'Maple tree', yew: 'Yew tree', magic: 'Magic tree',
  copper: 'Copper rocks', tin: 'Tin rocks', iron: 'Iron rocks', coal: 'Coal rocks', mithril: 'Mithril rocks', adamantite: 'Adamantite rocks',
  runite: 'Runite rocks', fishing: 'Fishing spot', star: 'Crashed star' };
const PETS = { beaver: 'Beaver', rock_golem: 'Rock golem', heron: 'Heron', baby_chinchompa: 'Baby chinchompa', rocky: 'Rocky' };
// Hunter (implings) and Thieving (stalls), patch 031
const IMPS = ['baby', 'young', 'gourmet', 'earth', 'essence', 'eclectic', 'nature', 'magpie', 'ninja', 'dragon', 'lucky'];
IMPS.forEach((k) => { NAMES['imp_' + k] = k[0].toUpperCase() + k.slice(1) + ' impling'; });
const STALLS = { bakery: ["Baker's stall", 'a cake', 'cake'], tea: ['Tea stall', 'a cup of tea', 'tea'], silk: ['Silk stall', 'some silk', 'silk'],
  fur: ['Fur stall', 'some grey wolf fur', 'fur'], fish: ['Fish stall', 'a raw lobster', 'lobster'], silver: ['Silver stall', 'some silver ore', 'silver'],
  spice: ['Spice stall', 'some spice', 'spice'], gem: ['Gem stall', 'an uncut sapphire', 'sapphire'] };
Object.entries(STALLS).forEach(([k, [n]]) => { NAMES['stall_' + k] = n; });
// the picture that floats up with the coins
const lootPic = (node, item) => (node.startsWith('imp_') ? `img/skill/jar_${node.slice(4)}.png` : node.startsWith('stall_') ? `img/skill/loot_${STALLS[node.slice(6)][2]}.png`
  : item ? `img/skill/raw_${item}.png` : null);
const kindOf = (node) => (node in TREES ? 'tree' : node === 'fishing' ? 'fish' : node === 'star' ? 'star' : node.startsWith('imp_') ? 'imp' : node.startsWith('stall_') ? 'stall' : 'rock');
const catchLine = (fish) => (fish === 'shrimps' ? 'You catch some shrimps.' : fish === 'anglerfish' ? 'You catch an anglerfish.' : `You catch a ${fish}.`);
const coins = (n) => (n >= 10000 ? '10000' : n >= 1000 ? '1000' : '250');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const reduced = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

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
  function credit() {
    const cr = document.querySelector('footer.credit');
    if (cr && !cr.dataset.skill) { cr.dataset.skill = '1'; cr.insertAdjacentHTML('afterbegin', 'Skilling pictures from the <a href="https://oldschool.runescape.wiki/">Old School RuneScape Wiki</a>. '); }
  }
  function show(s) {
    const kind = kindOf(s.node), el = document.createElement('button');
    const pic = kind === 'star' ? `star${s.size || 6}` : s.node;
    el.type = 'button'; el.className = 'skill-node ' + kind;
    const verb = kind === 'tree' ? 'chop it' : kind === 'fish' ? 'fish here' : kind === 'imp' ? 'catch it' : kind === 'stall' ? 'steal from it' : 'mine it';
    el.setAttribute('aria-label', `${NAMES[s.node]}: click to ${verb}`); el.title = `${NAMES[s.node]}: click to ${verb}`;
    el.innerHTML = `<img src="img/skill/${pic}.webp" alt="" draggable="false">`;
    // in the margin beside the page when there's room for it, else low in a corner (over the edge of the podiums)
    const main = document.querySelector('main') || document.body, r = main.getBoundingClientRect(), W = innerWidth, H = innerHeight;
    const left = Math.random() < 0.5, half = 70, room = left ? r.left : W - r.right;
    const x = room >= half * 2 + 10 ? (left ? room / 2 : W - room / 2) : (left ? half + 8 + Math.random() * 40 : W - half - 8 - Math.random() * 40);
    const y = room >= half * 2 + 10 ? H * (0.3 + Math.random() * 0.4) : H * (0.72 + Math.random() * 0.1);
    el.style.left = x + 'px'; el.style.top = y + 'px';
    document.body.appendChild(el); credit();
    node = { el, s };
    const life = Math.max(1000, s.ms || 20000);
    el.style.setProperty('--life', (life / 1000) + 's');
    const gone = setTimeout(() => leave(el, 'fade'), life);
    el.addEventListener('click', async () => {
      if (el.disabled) return; el.disabled = true; clearTimeout(gone);
      el.classList.add('working');
      onSound(kind === 'tree' ? 'chop' : kind === 'fish' || kind === 'imp' || kind === 'stall' ? 'pick' : 'mine');
      let got = { gp: 0 };
      try { const { data } = await sb.rpc('skill_claim', { p_id: s.id }); got = typeof data === 'number' ? { gp: data } : (data || { gp: 0 }); } catch {}
      if (!(got.gp > 0 || got.xp > 0)) return leave(el, 'fade');
      refreshBank();
      if (kind === 'star') return mineStar(el, got);
      onSound('coins');
      if (kind === 'tree') setTimeout(() => onSound('treeFall'), 250);
      say(kind === 'tree' ? `You get some ${TREES[s.node]}.` : kind === 'fish' ? catchLine(got.item)
        : kind === 'imp' ? 'You manage to catch the impling and squeeze it into a jar.' : kind === 'stall' ? `You steal ${STALLS[s.node.slice(6)][1]}.`
        : `You manage to mine some ${ROCKS[s.node]}.`);
      float(el, got.gp, lootPic(s.node, kind === 'fish' ? got.item : null));
      xpDrop(el, got);
      if (kind === 'tree') el.querySelector('img').src = 'img/skill/stump.webp';
      leave(el, kind === 'tree' ? 'stump' : kind === 'imp' ? 'fade' : 'mined');
      after(got);
    });
  }
  // the AFK one: the star is mined a layer at a time, three stardust a layer, until it's gone
  async function mineStar(el, got) {
    el.classList.remove('working'); el.classList.add('mining');
    const size = Number(got.size) || 6, dust = Number(got.dust) || size * 3, perGp = Math.round((got.gp || 0) / dust), perXp = Math.round((got.xp || 0) / dust);
    say('You start mining the star.');
    let n = 0;
    for (let layer = size; layer >= 1; layer--) {
      el.querySelector('img').src = `img/skill/star${layer}.webp`;
      for (let k = 0; k < 3 && n < dust; k++) {
        await sleep(reduced() ? 600 : 1800);
        n++; onSound('mine');
        float(el, perGp, 'img/skill/stardust.png'); xpDrop(el, { skill: 'mining', xp: perXp });
        say(`You manage to mine some stardust. (${n})`);
      }
    }
    say(`The star has been mined: ${n} stardust.`);
    leave(el, 'mined');
    after(got);
  }
  // a level up and a pet, like the game's messages
  function after(got) {
    const name = SKILLS[got.skill];
    if (name && got.xp_after != null) {
      const a = levelFor(Number(got.xp_before) || 0), b = levelFor(Number(got.xp_after) || 0);
      if (b > a) setTimeout(() => { onSound('levelUp'); banner(`img/skill/icon_${got.skill}.png`, `Congratulations, you just advanced a ${name} level.`, `Your ${name} level is now ${b}.`); }, 400);
    }
    if (got.pet) setTimeout(() => { onSound('levelUp'); banner(`img/skill/pet_${got.pet}.webp`, 'You have a funny feeling like you\'re being followed.', `${PETS[got.pet] || 'A pet'} joined your collection log.`, true); }, 2600);
  }
  function refreshBank() { const w = document.getElementById('who-bank'); if (w) myBank().then((b) => { if (b != null) w.innerHTML = `<span class="sr-only">Bank </span>${gp(b)}`; }); }
  function leave(el, how) {
    el.classList.add('leave', how);
    setTimeout(() => el.remove(), how === 'stump' ? 1800 : 600);
    if (node?.el === el) node = null;
  }
  function float(el, amount, icon) {
    const r = el.getBoundingClientRect(), f = document.createElement('div');
    f.className = 'skill-gp';
    f.innerHTML = `${icon ? `<img class="skill-item" src="${icon}" alt="">` : ''}<img src="img/skill/coins_${coins(amount)}.png" alt="" width="30" height="${amount >= 10000 ? 29 : 21}">+${gp(amount)}`;
    f.style.left = (r.left + r.width / 2) + 'px'; f.style.top = r.top + 'px';
    document.body.appendChild(f); setTimeout(() => f.remove(), 2500);
  }
  // the game's XP drop: the skill icon and the XP, drifting up
  function xpDrop(el, got) {
    if (!(got.xp > 0) || !SKILLS[got.skill]) return;
    const r = el.getBoundingClientRect(), f = document.createElement('div');
    f.className = 'skill-xp'; f.innerHTML = `<img src="img/skill/icon_${got.skill}.png" alt="">${Number(got.xp).toLocaleString()} xp`;
    f.style.left = (r.left + r.width / 2) + 'px'; f.style.top = (r.top + 36) + 'px';
    document.body.appendChild(f); setTimeout(() => f.remove(), 2500);
  }
  function say(text) {
    let box = document.getElementById('skill-msg');
    if (!box) { box = Object.assign(document.createElement('div'), { id: 'skill-msg', className: 'skill-msg' }); box.setAttribute('role', 'status'); document.body.appendChild(box); }
    box.textContent = text; box.classList.add('show'); clearTimeout(box._t); box._t = setTimeout(() => box.classList.remove('show'), 3500);
  }
  function banner(img, line1, line2, pet) {
    const b = document.createElement('div');
    b.className = 'skill-banner' + (pet ? ' pet' : ''); b.setAttribute('role', 'status');
    b.innerHTML = `<img src="${img}" alt=""><div><div class="l1">${line1}</div><div class="l2">${line2}</div></div>`;
    document.body.appendChild(b); setTimeout(() => b.classList.add('out'), pet ? 6500 : 4500); setTimeout(() => b.remove(), pet ? 7200 : 5200);
  }
  return {
    /** run while this viewer is eligible (play.js calls it on every render) */
    set(eligible) {
      if (eligible && !on) { on = true; timer = setTimeout(tick, window.__skillFirstMs ?? 20000 + Math.random() * 20000); }   // (test harness can shorten the first wait)
      if (!eligible && on) { on = false; clearTimeout(timer); timer = null; if (node && !node.el.classList.contains('mining')) leave(node.el, 'fade'); }
    },
  };
}
