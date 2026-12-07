// Board builder: picks categories and clues for a game.
// Rules: every answer appears once per board; clues the seated players have already seen are avoided when there's
// anything else to use (patch 041, Jeff Dec 6: "avoid repeat questions to players, not hosts"; some overlap is fine);
// nobody gets a clue they suggested; less-served clues are more likely; Daily Doubles 1 (round one) and 2 (round two).
import { sb, R1_VALUES, R2_VALUES } from './app.js?v=1796627729';

const NO_R1 = new Set();   // every category can go in either round (Name That Track was round two only until Dec 5)
const NO_FINAL = new Set(['Name That Track', 'Anagrams', 'Abbreviations', 'Abbrev. & Slang', 'Fairy Rings', 'Rhyme Time', 'Before & After']);

/** Fetch every active clue (with answers: hosts only) plus derived categories. Who has seen what comes per table (forTable). */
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
  const seen = new Set(), mine = new Set();
  const { data: derived } = await sb.from('derived_categories').select('name,clue_ids');
  await liveRows(clues);
  return { clues, seen, mine, derived: derived || [] };
}

// Clue ratings (patch 008) move clues between rows as they're played: a clue starts at 1000 + 600 x its
// difficulty percentile, so a played clue's rating gives a live percentile. It's blended with the starting one
// by how often it's been answered (full weight at 12 answers; under 4 answers it stays put), and the rows it can
// go in are worked out again with the same bands as pipeline/build_bank.py.
const BANDS = { r1: [[0, .2], [.15, .35], [.3, .5], [.45, .65], [.6, .8]], r2: [[.2, .4], [.35, .55], [.5, .7], [.65, .85], [.8, 1]] };
async function liveRows(clues) {
  const rated = new Map();
  for (let from = 0; ; from += 1000) {
    const { data, error } = await sb.from('clue_ratings').select('clue_id,rating,answers').range(from, from + 999);
    if (error || !data) return;   // no patch 008, or not allowed: keep the starting rows
    data.forEach((r) => rated.set(r.clue_id, r));
    if (data.length < 1000) break;
  }
  for (const c of clues) {
    const r = rated.get(c.id);
    if (!r || r.answers < 4 || c.pct == null || !c.slots) continue;
    const live = Math.min(1, Math.max(0, (r.rating - 1000) / 600)), w = Math.min(1, r.answers / 12);
    c.pct = Math.round((c.pct * (1 - w) + live * w) * 1000) / 1000;
    const vals = { r1: R1_VALUES, r2: R2_VALUES };
    const slots = {};
    for (const k of ['r1', 'r2']) slots[k] = c.slots[k]?.length ? vals[k].filter((v, i) => BANDS[k][i][0] <= c.pct && c.pct <= BANDS[k][i][1]) : [];
    c.slots = slots;
  }
}

/** The pool as a given table sees it: `seen` = clues any of these players has already had (avoided when possible),
 *  `mine` = clues one of them suggested (never served to that table). */
export async function forTable(pool, userIds) {
  const ids = [...new Set(userIds)].filter(Boolean);
  const seen = new Set();
  if (ids.length) {
    const { data, error } = await sb.rpc('players_seen', { p_users: ids });
    if (!error) (data || []).forEach((id) => seen.add(id));   // one array, so PostgREST's row cap doesn't cut it short
  }
  const mine = new Set(pool.clues.filter((c) => c.suggested_by && ids.includes(c.suggested_by)).map((c) => c.id));
  return { ...pool, seen, mine };
}

// prefer what nobody at the table has seen; fall back to seen ones rather than fail
const fresh = (cands, pool) => { const f = cands.filter((c) => !pool.seen.has(c.id)); return f.length ? f : cands; };

/** Swap clues the table has seen for unseen ones in the same category and row, keeping the categories (for when
 *  players sat down after the board was built). Written (My boards) clues stay. Returns how many were swapped. */
export function freshen(game, pool) {
  const cats = categoriesOf(pool);
  const onBoard = new Set(game.clues.keys()), answers = new Set([...game.clues.values()].map((c) => norm(c.answer)));
  let n = 0;
  for (const round of [1, 2]) {
    const key = round === 1 ? 'r1' : 'r2', values = round === 1 ? R1_VALUES : R2_VALUES, R = game['round' + round];
    R.cells.forEach((col, i) => col.forEach((id, row) => {
      if (!pool.seen.has(id) || String(id).startsWith('qm:')) return;
      const cands = (cats.get(R.categories[i]) || []).filter((c) => c.slots?.[key]?.includes(values[row]) && !pool.seen.has(c.id)
        && !pool.mine.has(c.id) && !onBoard.has(c.id) && !answers.has(norm(c.answer)));
      if (!cands.length) return;
      const pick = weightedPick(cands);
      answers.delete(norm(game.clues.get(id)?.answer)); game.clues.delete(id);
      col[row] = pick.id; game.clues.set(pick.id, pick); onBoard.add(pick.id); answers.add(norm(pick.answer)); n++;
    }));
  }
  return n;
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
export function pickColumn(list, round, usedAnswers, seen, mine = new Set()) {
  const key = round === 1 ? 'r1' : 'r2';
  const values = round === 1 ? R1_VALUES : R2_VALUES;
  const out = [];
  const taken = new Set();
  // fill the scarcest value first so a rare top-row clue isn't spent lower down
  const order = values.map((v, i) => [i, list.filter((c) => c.slots?.[key]?.includes(v)).length]).sort((a, b) => a[1] - b[1]).map((x) => x[0]);
  for (const i of order) {
    const v = values[i];
    const cands = list.filter((c) => c.slots?.[key]?.includes(v) && !mine.has(c.id) && !taken.has(c.id)
      && !usedAnswers.has(norm(c.answer)) && ![...taken].some((t) => norm(list.find((x) => x.id === t)?.answer) === norm(c.answer)));
    if (!cands.length) return null;
    const unseen = cands.filter((c) => !seen.has(c.id));
    const pick = weightedPick(unseen.length ? unseen : cands);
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
      const col = pickColumn(cats.get(name) || [], round, usedAnswers, pool.seen, pool.mine);
      if (!col) return false;
      col.forEach((c) => usedAnswers.add(norm(c.answer)));
      usedCats.add(name); famCount.set(fam, 1);
      cols.push(col); names.push(name);
      return true;
    };
    for (const name of want) if (name && cols.length < 6 && !tryCat(name)) throw new Error(`Couldn't fill "${name}" for round ${round} (not enough clues at every value).`);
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
    for (const c of list) if (c.pct >= 0.8 && !pool.mine?.has(c.id) && !usedAnswers.has(norm(c.answer))) finals.push(c);
  }
  if (!finals.length) throw new Error('No Final clue left.');
  game.final = weightedPick(fresh(finals, pool));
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
    if (pickColumn(list, round, new Set(), pool.seen, pool.mine)) out.push(name);
  }
  return out.sort();
}

/**
 * Build a game from a Quizmaster's saved board (My boards). data = { round1: [col x6], round2: [col x6], final }
 *   col = { name, fill, clues: [ {clue, answer, notes, source} | null x5 ] }
 * A column keeps its place: written rows are used as they are, empty rows come from the bank category in `fill`
 * (or the column's own name when that's a bank category), and an empty column is a random bank category.
 * The Final is the written one, or a random bank Final. Written clues get ids "qm:<board>:<round>:<col>:<row>" and
 * are returned in `custom` (they go into the game's host-only secrets). Values are the standard ladder.
 */
export function buildCustom(pool, data, boardId, ownerId = null) {
  const cats = categoriesOf(pool);
  const usedAnswers = new Set(), usedCats = new Set();
  const game = { dd: {}, clues: new Map(), custom: {} };
  const written = (c) => c && String(c.clue || '').trim() && String(c.answer || '').trim();
  const tierFor = (round, row) => Math.min(6, row + round);          // rows 1-5 read Easy..Master (round two one harder)
  // written answers first, so nothing from the bank repeats them
  for (const round of [1, 2]) for (const col of data['round' + round] || []) for (const c of col?.clues || []) if (written(c)) usedAnswers.add(norm(c.answer));
  if (written(data.final)) usedAnswers.add(norm(data.final.answer));
  const mine = (round, i, row, c, category) => {
    const id = `qm:${boardId}:${round}:${i}:${row}`;
    const clue = { id, category, clue: String(c.clue).trim(), answer: String(c.answer).trim(), host_notes: String(c.notes || '').trim() || null,
      source: String(c.source || '').trim() || null, suggested_by: ownerId, tier: tierFor(round, row), media: null };
    game.custom[id] = clue; game.clues.set(id, clue);
    return id;
  };
  for (const round of [1, 2]) {
    const key = round === 1 ? 'r1' : 'r2', values = round === 1 ? R1_VALUES : R2_VALUES;
    const colsIn = data['round' + round] || [];
    const names = new Array(6).fill(null), cells = new Array(6).fill(null);
    const famCount = new Map();
    // named or written columns, in their places
    colsIn.slice(0, 6).forEach((col, i) => {
      const name = String(col?.name || '').trim(), rows = col?.clues || [];
      const anyWritten = rows.some(written);
      if (!name && !anyWritten) return;
      if (!name) throw new Error(`Round ${round}, column ${i + 1} has clues but no category name.`);
      const fillName = col.fill || (cats.has(name) ? name : null);
      const fillList = fillName ? cats.get(fillName) || [] : [];
      const out = [];
      for (let row = 0; row < 5; row++) {
        if (written(rows[row])) { out.push(mine(round, i, row, rows[row], name)); continue; }
        if (!fillName) throw new Error(`"${name}" (round ${round}) has empty rows. In My boards, pick a bank category to fill them, or write all five.`);
        const cands = fresh(fillList.filter((c) => c.slots?.[key]?.includes(values[row]) && !pool.mine?.has(c.id) && !usedAnswers.has(norm(c.answer))), pool);
        if (!cands.length) throw new Error(`Not enough clues in "${fillName}" to fill the ${values[row] >= 1e6 ? values[row] / 1e6 + 'M' : values[row] / 1e3 + 'k'} row of "${name}".`);
        const pick = weightedPick(cands);
        usedAnswers.add(norm(pick.answer)); game.clues.set(pick.id, pick); out.push(pick.id);
      }
      names[i] = name; cells[i] = out; usedCats.add(name); if (fillName) usedCats.add(fillName);
      famCount.set(family(fillName || name), 1);
    });
    // empty columns: random bank categories, as on a normal board
    const open = names.map((n, i) => (n == null ? i : -1)).filter((i) => i >= 0);
    if (open.length) {
      const letters = shuffle([...cats.keys()].filter((n) => n.startsWith('Starts with')));
      const rest = shuffle([...cats.keys()].filter((n) => !n.startsWith('Starts with')).concat(letters.slice(0, 1)));
      rest.push(...letters.slice(1));
      for (const name of rest) {
        if (!open.length) break;
        if (usedCats.has(name) || (round === 1 && NO_R1.has(name))) continue;
        const fam = family(name);
        if ((fam === 'starts' || fam === 'examine' || fam === 'drops') && famCount.get(fam)) continue;
        const col = pickColumn(cats.get(name) || [], round, usedAnswers, pool.seen, pool.mine);
        if (!col) continue;
        const i = open.shift();
        col.forEach((c) => { usedAnswers.add(norm(c.answer)); game.clues.set(c.id, c); });
        names[i] = name; cells[i] = col.map((c) => c.id); usedCats.add(name); famCount.set(fam, 1);
      }
      if (open.length) throw new Error(`Couldn't find enough bank categories to fill round ${round}.`);
    }
    game['round' + round] = { categories: names, cells };
    game.dd['round' + round] = pickDailyDoubles(round === 1 ? 1 : 2);
  }
  if (written(data.final)) {
    const id = `qm:${boardId}:final`, f = data.final;
    const category = String(f.category || '').trim() || 'Final';
    game.final = { id, category, clue: String(f.clue).trim(), answer: String(f.answer).trim(), host_notes: String(f.notes || '').trim() || null,
      source: String(f.source || '').trim() || null, suggested_by: ownerId, tier: 6, media: null };
    game.custom[id] = game.final;
  } else {
    const finals = [];
    for (const [name, list] of cats) {
      if (usedCats.has(name) || NO_FINAL.has(name) || name.startsWith('Starts with')) continue;
      for (const c of list) if (c.pct >= 0.8 && !pool.mine?.has(c.id) && !usedAnswers.has(norm(c.answer))) finals.push(c);
    }
    if (!finals.length) throw new Error('No Final clue left.');
    game.final = weightedPick(fresh(finals, pool));
  }
  game.clues.set(game.final.id, game.final);
  return game;
}
