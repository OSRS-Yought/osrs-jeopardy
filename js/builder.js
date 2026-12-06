// Board builder: picks categories and clues for a game.
// Rules: every answer appears once per board; a host never gets a clue they've already seen as host;
// less-served clues are more likely; music only in round two; Daily Doubles 1 (round one) and 2 (round two).
import { sb, R1_VALUES, R2_VALUES } from './app.js?v=1796573977';

const NO_R1 = new Set();   // every category can go in either round (Name That Track was round two only until Dec 5)
const NO_FINAL = new Set(['Name That Track', 'Anagrams', 'Abbreviations', 'Abbrev. & Slang', 'Fairy Rings', 'Rhyme Time', 'Before & After']);

/** Fetch every active clue (with answers: hosts only) plus derived categories and this host's seen list. */
export async function loadPool(hostId, onProgress = () => {}) {
  const clues = [];
  let cols = 'id,category,clue,answer,host_notes,media,pct,slots,served_count,suggested_by';
  for (let from = 0; ; from += 1000) {
    let { data, error } = await sb.from('clues').select(cols).eq('active', true).order('id').range(from, from + 999);
    if (error && /suggested_by/.test(error.message)) {   // before patch 006 there's no suggested_by column
      cols = cols.replace(',suggested_by', '');
      ({ data, error } = await sb.from('clues').select(cols).eq('active', true).order('id').range(from, from + 999));
    }
    if (error) throw error;
    clues.push(...data);
    onProgress(clues.length);
    if (data.length < 1000) break;
  }
  const seen = new Set();
  for (let from = 0; ; from += 1000) {
    const { data, error } = await sb.from('host_seen').select('clue_id').eq('host_id', hostId).range(from, from + 999);
    if (error) throw error;
    data.forEach((r) => seen.add(r.clue_id));
    if (data.length < 1000) break;
  }
  const { data: derived } = await sb.from('derived_categories').select('name,clue_ids');
  return { clues, seen, derived: derived || [] };
}

/** The pool as a given table sees it: clues suggested by anyone playing are treated as seen, so nobody gets their own clue. */
export function forPlayers(pool, userIds) {
  const ids = new Set(userIds);
  const own = pool.clues.filter((c) => c.suggested_by && ids.has(c.suggested_by));
  if (!own.length) return pool;
  return { ...pool, seen: new Set([...pool.seen, ...own.map((c) => c.id)]) };
}

/** Category name -> list of clues (derived categories reuse clues from other categories). */
export function categoriesOf(pool) {
  const byId = new Map(pool.clues.map((c) => [c.id, c]));
  const cats = new Map();
  for (const c of pool.clues) {
    if (!cats.has(c.category)) cats.set(c.category, []);
    cats.get(c.category).push(c);
  }
  for (const d of pool.derived) {
    const list = d.clue_ids.map((i) => byId.get(i)).filter(Boolean)
      .map((c) => ({ ...c, from: c.category, category: d.name }));
    if (list.length) cats.set(d.name, list);
  }
  return cats;
}

const weight = (c) => 1 / (1 + (c.served_count || 0));
function weightedPick(list) {
  const total = list.reduce((s, c) => s + weight(c), 0);
  let r = Math.random() * total;
  for (const c of list) { r -= weight(c); if (r <= 0) return c; }
  return list[list.length - 1];
}
const norm = (a) => String(a).toLowerCase().replace(/^(the|a|an)\s+/, '').replace(/[^a-z0-9]/g, '');

/** Pick 5 clues for one column, or null if the category can't fill it. */
export function pickColumn(list, round, usedAnswers, seen) {
  const key = round === 1 ? 'r1' : 'r2';
  const values = round === 1 ? R1_VALUES : R2_VALUES;
  const out = [];
  const taken = new Set();
  // fill the scarcest value first so a rare top-row clue isn't spent lower down
  const order = values.map((v, i) => [i, list.filter((c) => c.slots?.[key]?.includes(v)).length]).sort((a, b) => a[1] - b[1]).map((x) => x[0]);
  for (const i of order) {
    const v = values[i];
    const cands = list.filter((c) => c.slots?.[key]?.includes(v) && !seen.has(c.id) && !taken.has(c.id)
      && !usedAnswers.has(norm(c.answer)) && ![...taken].some((t) => norm(list.find((x) => x.id === t)?.answer) === norm(c.answer)));
    if (!cands.length) return null;
    const pick = weightedPick(cands);
    taken.add(pick.id);
    out[i] = pick;
  }
  return out;
}

function family(name) {
  if (name.startsWith('Starts with')) return 'starts';
  if (name.startsWith('Examine')) return 'examine';
  if (name === 'Who Drops It?' || name === 'Drop Rates') return 'drops';
  return name;
}

/**
 * Build a whole game. chosen = { round1: [names or null], round2: [...] } — null slots are filled at random.
 * Returns { round1: {categories, cells}, round2: {...}, final: clue, dd: {round1: [[c,r]], round2: [...]}, clues: Map id->clue }
 */
export function buildGame(pool, chosen = { round1: [], round2: [] }) {
  const cats = categoriesOf(pool);
  const usedAnswers = new Set();
  const usedCats = new Set();
  const game = { dd: {}, clues: new Map() };
  for (const round of [1, 2]) {
    const want = chosen['round' + round] || [];
    const famCount = new Map();
    const cols = [], names = [];
    const tryCat = (name) => {
      if (usedCats.has(name)) return false;
      if (round === 1 && NO_R1.has(name)) return false;
      const fam = family(name);
      if (fam === 'starts' || fam === 'examine' || fam === 'drops') { if (famCount.get(fam)) return false; }
      const col = pickColumn(cats.get(name) || [], round, usedAnswers, pool.seen);
      if (!col) return false;
      col.forEach((c) => usedAnswers.add(norm(c.answer)));
      usedCats.add(name); famCount.set(fam, 1);
      cols.push(col); names.push(name);
      return true;
    };
    for (const name of want) if (name && cols.length < 6 && !tryCat(name)) throw new Error(`Couldn't fill "${name}" for round ${round} (not enough unseen clues at every value).`);
    // "Starts with" has 26 letter variants; count it as one category when drawing at random
    const letters = shuffle([...cats.keys()].filter((n) => n.startsWith('Starts with')));
    const rest = shuffle([...cats.keys()].filter((n) => !n.startsWith('Starts with')).concat(letters.slice(0, 1)));
    rest.push(...letters.slice(1)); // only reached if nothing else can fill the round
    for (const name of rest) { if (cols.length >= 6) break; tryCat(name); }
    if (cols.length < 6) throw new Error(`Only found ${cols.length} categories that could fill round ${round}.`);
    game['round' + round] = { categories: names, cells: cols.map((col) => col.map((c) => c.id)) };
    cols.flat().forEach((c) => game.clues.set(c.id, c));
    game.dd['round' + round] = pickDailyDoubles(round === 1 ? 1 : 2);
  }
  // Final: a hard clue from a category not on the board
  const finals = [];
  for (const [name, list] of cats) {
    if (usedCats.has(name) || NO_FINAL.has(name) || name.startsWith('Starts with')) continue;
    for (const c of list) if (c.pct >= 0.8 && !pool.seen.has(c.id) && !usedAnswers.has(norm(c.answer))) finals.push(c);
  }
  if (!finals.length) throw new Error('No unseen Final clue left.');
  game.final = weightedPick(finals);
  game.clues.set(game.final.id, game.final);
  return game;
}

function pickDailyDoubles(n) {
  const rowW = [0.03, 0.12, 0.28, 0.32, 0.25]; // Daily Doubles hide lower on the board, as on the show
  const out = [];
  while (out.length < n) {
    const col = Math.floor(Math.random() * 6);
    if (out.some(([c]) => c === col)) continue;
    let r = Math.random(), row = 0;
    for (; row < 4; row++) { r -= rowW[row]; if (r <= 0) break; }
    out.push([col, row]);
  }
  return out;
}

function shuffle(a) { for (let i = a.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [a[i], a[j]] = [a[j], a[i]]; } return a; }

/** Categories that could fill a round right now, for the host's pick lists. */
export function fillable(pool, round) {
  const cats = categoriesOf(pool);
  const out = [];
  for (const [name, list] of cats) {
    if (round === 1 && NO_R1.has(name)) continue;
    if (pickColumn(list, round, new Set(), pool.seen)) out.push(name);
  }
  return out.sort();
}
