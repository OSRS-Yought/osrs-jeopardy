// Viewer skilling (patches 024, 025, 031): people watching a live game sometimes get a tree, rock, fishing spot, impling,
// market stall or (rarely) a crashed star on their screen. Clicking it gathers it: GP to their bank and XP in
// Woodcutting, Mining, Fishing, Hunter or Thieving.
// The database decides everything (whether something spawns, what, the catch, the gap between tries, the window,
// the daily cap, pets); this only asks now and then and shows what it's told. A star is the AFK one: one click and
// it's mined layer by layer on its own. Never on the stream view, never for seated players or the host (play.js).
import { gp, myBank, levelFor, SKILLS, me } from './app.js?v=1796617142';

const TREES = { tree: 'logs', oak: 'oak logs', willow: 'willow logs', maple: 'maple logs', yew: 'yew logs', magic: 'magic logs' };
const ROCKS = { copper: 'copper', tin: 'tin', iron: 'iron', coal: 'coal', mithril: 'mithril', adamantite: 'adamantite', runite: 'runite' };
const NAMES = { tree: 'Tree', oak: 'Oak tree', willow: 'Willow tree', maple: 'Maple tree', yew: 'Yew tree', magic: 'Magic tree',
  copper: 'Copper rocks', tin: 'Tin rocks', iron: 'Iron rocks', coal: 'Coal rocks', mithril: 'Mithril rocks', adamantite: 'Adamantite rocks',
  runite: 'Runite rocks', fishing: 'Fishing spot', star: 'Crashed star' };
const PETS = { beaver: 'Beaver', rock_golem: 'Rock golem', heron: 'Heron', baby_chinchompa: 'Baby chinchompa', rocky: 'Rocky', rift_guardian: 'Rift guardian', phoenix: 'Phoenix' };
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
// the nine production skills (patch 035): name, verb, picture, an overlay (the bar on the anvil, the fish on the range),
// how many clicks, the game's message and what floats up with the coins
const cap = (w) => w[0].toUpperCase() + w.slice(1);
const an = (w) => (/^[aeiou]/i.test(w) ? 'an ' : 'a ') + w;
const POTS = { attack: 'attack potion', strength: 'strength potion', defence: 'defence potion', prayer: 'prayer potion', super_attack: 'super attack potion',
  super_strength: 'super strength potion', super_restore: 'super restore potion', super_defence: 'super defence potion', ranging: 'ranging potion',
  magic: 'magic potion', sara_brew: 'Saradomin brew', super_combat: 'super combat potion' };
const BONES = { bones: 'Bones', big: 'Big bones', babydragon: 'Babydragon bones', dragon: 'Dragon bones', wyvern: 'Wyvern bones', dagannoth: 'Dagannoth bones', superior: 'Superior dragon bones' };
const LOGN = { logs: 'Logs', oak: 'Oak logs', willow: 'Willow logs', maple: 'Maple logs', yew: 'Yew logs', magic: 'Magic logs' };
const BOWN = { normal: 'Longbow', oak: 'Oak longbow', willow: 'Willow longbow', maple: 'Maple longbow', yew: 'Yew longbow', magic: 'Magic longbow' };
const BUILDS = { crude_chair: ['crude wooden chair', 'plank'], bookcase: ['wooden bookcase', 'plank'], oak_chair: ['oak chair', 'oak'], oak_table: ['oak dining table', 'oak'],
  oak_larder: ['oak larder', 'oak'], mahogany_table: ['mahogany table', 'mahogany'] };
const METAL = { bronze: 'bronze', iron: 'iron', steel: 'steel', mithril: 'mithril', adamant: 'adamantite', rune: 'runite' };
function meta(node) {
  const [pre, ...rest] = node.split('_'), k = rest.join('_');
  if (pre === 'rc') return { kind: 'altar', name: `${cap(k)} altar`, verb: 'craft runes', pic: node, ok: `You bind the temple's power into ${k} runes.`, loot: `rune_${k}.png`, snd: 'pick' };
  if (pre === 'herb') return { kind: 'potion', name: cap(POTS[k]), verb: 'mix it', pic: node, ok: `You mix the ingredients into ${an(POTS[k])}.`, loot: `pot_${k}.png`, snd: 'pick' };
  if (pre === 'smith') return { kind: 'anvil', name: `${cap(METAL[k])} bar on an anvil`, verb: 'hammer it (3 times)', pic: 'anvil', ovl: `bar_${k}.png`, clicks: 3,
    ok: `You hammer the ${METAL[k] === 'adamantite' ? 'adamant' : METAL[k] === 'runite' ? 'rune' : METAL[k]} and make a platebody.`, loot: `plate_${k}.png`, snd: 'mine' };
  if (pre === 'cook') return { kind: 'range', name: `Raw ${k} by a range`, verb: 'cook it', pic: 'range', ovl: `raw_${k}.png`, ok: `You successfully cook ${k === 'shrimps' ? 'some shrimps' : an(k)}.`,
    bad: `You accidentally burn the ${k}.`, loot: `cooked_${k}.png`, badLoot: 'burnt_fish.png', snd: 'pick' };
  if (pre === 'bones') return { kind: 'bones', name: BONES[k], verb: 'bury them', pic: node, ok: 'You dig a hole in the ground... You bury the bones.', snd: 'pick' };
  if (pre === 'gem') { const g = k.replace('_', ' '); return { kind: 'gem', name: `Uncut ${g}`, verb: 'cut it', pic: node, ok: `You cut the ${g}.`, bad: `You mis-hit the chisel and smash the ${g} to pieces!`, loot: `cut_${k}.png`, badLoot: 'crushed_gem.png', snd: 'pick' }; }
  if (pre === 'fm') return { kind: 'logs', name: LOGN[k], verb: 'light them', pic: node, ok: 'The fire catches and the logs begin to burn.', after: 'fire', snd: 'pick' };
  if (pre === 'fletch') return { kind: 'bow', name: `${BOWN[k]} (u)`, verb: 'string it', pic: node, ok: 'You add a string to the bow.', loot: `bow_${k}.png`, snd: 'pick' };
  if (pre === 'con') { const [b, m] = BUILDS[k]; return { kind: 'plank', name: `${cap(m === 'plank' ? 'plank' : m + ' plank')}s`, verb: `build ${an(b)}`, pic: `con_${m}`, ok: `You build ${an(b)}.`, loot: `build_${k}.png`, snd: 'pick' }; }
  return null;
}
const kindOf = (node) => (node in TREES ? 'tree' : node === 'fishing' ? 'fish' : node === 'star' ? 'star' : node.startsWith('imp_') ? 'imp' : node.startsWith('stall_') ? 'stall' : 'rock');
const catchLine = (fish) => (fish === 'shrimps' ? 'You catch some shrimps.' : fish === 'anglerfish' ? 'You catch an anglerfish.' : `You catch a ${fish}.`);
const coins = (n) => (n >= 10000 ? '10000' : n >= 1000 ? '1000' : '250');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const reduced = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

// A level-up's jingle (sounds/jingles, tools/fetch_jingles.py): each skill has a plain one and a grander one, played here
// on every 10th level and at 99 (the game plays it when a level unlocks something). Hunter alternates odd and even levels.
const jingleFor = (skill, lvl) => (skill === 'hunter' ? (lvl % 2 ? 'hunter' : 'hunter_even') : lvl === 99 || lvl % 10 === 0 ? skill + '_big' : skill);

export function createSkilling({ sb, gameId, onSound = () => {}, onLevel = () => {} }) {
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
    const M = meta(s.node), kind = M ? M.kind : kindOf(s.node), el = document.createElement('button');
    const pic = M ? M.pic : kind === 'star' ? `star${s.size || 6}` : s.node;
    el.type = 'button'; el.className = 'skill-node ' + kind;
    const verb = M ? M.verb : kind === 'tree' ? 'chop it' : kind === 'fish' ? 'fish here' : kind === 'imp' ? 'catch it' : kind === 'stall' ? 'steal from it' : 'mine it';
    const nm = M ? M.name : NAMES[s.node];
    el.setAttribute('aria-label', `${nm}: click to ${verb}`); el.title = `${nm}: click to ${verb}`;
    el.innerHTML = `<img src="img/skill/${pic}.webp" alt="" draggable="false">${M?.ovl ? `<img class="skill-ovl" src="img/skill/${M.ovl}" alt="" draggable="false">` : ''}`;
    let hits = 0;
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
      if (el.disabled) return;
      if (M?.clicks && ++hits < M.clicks) {            // the anvil: a few hammer blows first
        onSound(M.snd); el.classList.remove('working'); void el.offsetWidth; el.classList.add('working'); return;
      }
      el.disabled = true; clearTimeout(gone);
      el.classList.add('working');
      onSound(M ? M.snd : kind === 'tree' ? 'chop' : kind === 'fish' || kind === 'imp' || kind === 'stall' ? 'pick' : 'mine');
      let got = { gp: 0 };
      try { const { data } = await sb.rpc('skill_claim', { p_id: s.id }); got = typeof data === 'number' ? { gp: data } : (data || { gp: 0 }); } catch {}
      if (M && got.fail) {                              // burnt food, a smashed gem: no coins (a smashed gem still gives a little XP)
        onSound('wrong'); say(M.bad || 'That didn\'t go well.');
        if (M.badLoot) float(el, 0, `img/skill/${M.badLoot}`, true);
        xpDrop(el, got); leave(el, 'fade'); after(got); return;
      }
      if (!(got.gp > 0 || got.xp > 0)) return leave(el, 'fade');
      if (M) {
        refreshBank(); onSound('coins'); say(M.ok);
        float(el, got.gp, M.loot ? `img/skill/${M.loot}` : null); xpDrop(el, got);
        if (M.after === 'fire') { el.querySelector('img').src = 'img/skill/fire.webp'; return (leave(el, 'stump'), after(got)); }
        leave(el, 'mined'); after(got); return;
      }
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
      if (b > a) setTimeout(() => levelUp(got.skill, b), 400);
    }
    if (got.pet) setTimeout(() => { onSound('levelUp'); banner(`img/skill/pet_${got.pet}.webp`, 'You have a funny feeling like you\'re being followed.', `${PETS[got.pet] || 'A pet'} joined your collection log.`, true); }, 2600);
  }
  function refreshBank() { const w = document.getElementById('who-bank'); if (w) myBank().then((b) => { if (b != null) w.innerHTML = `<span class="sr-only">Bank </span>${gp(b)}`; }); }
  function leave(el, how) {
    el.classList.add('leave', how);
    setTimeout(() => el.remove(), how === 'stump' ? 1800 : 600);
    if (node?.el === el) node = null;
  }
  function float(el, amount, icon, noCoins = false) {
    const r = el.getBoundingClientRect(), f = document.createElement('div');
    f.className = 'skill-gp';
    f.innerHTML = `${icon ? `<img class="skill-item" src="${icon}" alt="">` : ''}${noCoins ? '' : `<img src="img/skill/coins_${coins(amount)}.png" alt="" width="30" height="${amount >= 10000 ? 29 : 21}">+${gp(amount)}`}`;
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
  // Only the person who levelled sees it (Jeff, Dec 6): their own character in a little window with the game's fireworks
  // (the 99 ones at 99, the max ones once all 14 watcher skills are 99), the jingle, and the game's message.
  let lookP = null;
  async function myLook(m) {
    lookP ||= (async () => {
      const u = await me(); if (!u) return null;
      const { data } = await sb.from('characters').select('*').eq('user_id', u.id).maybeSingle();
      return data ? m.lookFromRow(sb, data) : { body: 0, kits: {}, colors: [], equipped: {}, hides: {} };
    })();
    return lookP;
  }
  async function allMaxed() {
    try { const u = await me(); const { data } = await sb.rpc('skill_stats', { p_user: u.id });
      return Object.keys(SKILLS).every((k) => levelFor(Number(data?.xp?.[k]) || 0) >= 99); } catch { return false; }
  }
  async function levelUp(skill, lvl) {
    const name = SKILLS[skill], top = lvl >= 99, kind = top ? ((await allMaxed()) ? 'max' : '99') : 'levelup';
    onLevel(jingleFor(skill, lvl));
    const b = document.createElement('div');
    b.className = 'skill-banner lvl' + (top ? ' l99' : ''); b.setAttribute('role', 'status');
    b.innerHTML = `<canvas class="lvl-cv" aria-hidden="true"></canvas><div>
      <div class="l1"><img class="lvl-ic" src="img/skill/icon_${skill}.png" alt=""> Congratulations, you just advanced a ${name} level.</div>
      <div class="l2">Your ${name} level is now ${lvl}.</div>
      ${top ? `<div class="l3">${kind === 'max' ? 'Every watcher skill is 99. ' : ''}You can now buy the <a href="store.html?q=${encodeURIComponent(name.toLowerCase() + ' cape')}">${name} cape</a> in the Store.</div>` : ''}</div>`;
    document.body.appendChild(b);
    const cv = b.querySelector('canvas'), t0 = performance.now();
    let shown = top ? 9000 : 4500;
    try {
      if (reduced()) throw new Error('still');
      const m = await import('./character.js?v=1796617142');
      const view = await m.CharView.create(cv, { width: 130, height: 160, camY: 120, aimY: 118, camZ: 860, fov: 20 });
      await view.set(await myLook(m));
      await view.burst(kind === 'levelup' ? 'levelup' : kind === 'max' ? 'max' : '99');
      shown = Math.max(shown, performance.now() - t0 + 1500);
      setTimeout(() => view.destroy(), shown - (performance.now() - t0) + 900);
    } catch { cv.replaceWith(Object.assign(document.createElement('img'), { src: `img/skill/icon_${skill}.png`, alt: '' })); }
    const left = Math.max(0, shown - (performance.now() - t0));
    setTimeout(() => b.classList.add('out'), left); setTimeout(() => b.remove(), left + 700);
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
