// Achievements, worked out from a player's finished (non-test) games, suggestions and hosting.
// Nothing is stored: past games count too, and fixing a rule here re-scores everyone.
import { esc, gp, fmtDate } from './app.js?v=1796627029';

// Tier colours follow the OSRS metals.
export const TIERS = {
  bronze: '#b06f35', iron: '#9a9a9a', steel: '#c7ccd6', mithril: '#5b6fd6',
  adamant: '#4fae63', rune: '#45bfe3', dragon: '#e0463a',
};

const ICON = {
  spawn:  '<path d="M8 1.5 L9.8 6 H14.5 L10.7 8.8 L12.1 13.5 L8 10.6 L3.9 13.5 L5.3 8.8 L1.5 6 H6.2 Z"/>',
  trophy: '<path d="M4 2 H12 V6 A4 4 0 0 1 8 10 A4 4 0 0 1 4 6 Z M7 10 H9 V12.5 H11 V14.5 H5 V12.5 H7 Z M4 3 H1.5 V5 A2.5 2.5 0 0 0 4 7.5 Z M12 3 H14.5 V5 A2.5 2.5 0 0 1 12 7.5 Z"/>',
  skull:  '<path d="M8 1.5 A6 6 0 0 0 2 7.5 C2 9.6 3 10.8 4.5 11.4 V14 H11.5 V11.4 C13 10.8 14 9.6 14 7.5 A6 6 0 0 0 8 1.5 Z M5.6 6.5 A1.4 1.4 0 1 0 5.6 9.3 A1.4 1.4 0 1 0 5.6 6.5 Z M10.4 6.5 A1.4 1.4 0 1 0 10.4 9.3 A1.4 1.4 0 1 0 10.4 6.5 Z" fill-rule="evenodd"/>',
  check:  '<path d="M2 8.5 L6 12.5 L14 3.5 L12.5 2 L6 9.5 L3.5 7 Z"/>',
  bolt:   '<path d="M9.5 1 L3 9 H7.5 L6.5 15 L13 7 H8.5 Z"/>',
  coins:  '<ellipse cx="8" cy="12" rx="5.5" ry="2.2"/><ellipse cx="8" cy="9" rx="5.5" ry="2.2"/><ellipse cx="8" cy="6" rx="5.5" ry="2.2"/>',
  scroll: '<path d="M4 2 H12.5 A1.5 1.5 0 0 1 12.5 5 H11.5 V12.5 A1.5 1.5 0 0 1 10 14 H3.5 A1.5 1.5 0 0 1 3.5 11 H4 Z M6 5.5 H9.5 V6.7 H6 Z M6 8 H9.5 V9.2 H6 Z" fill-rule="evenodd"/>',
  mic:    '<path d="M6 1.5 H10 V8.5 A2 2 0 0 1 6 8.5 Z M3.5 7.5 H4.8 A3.2 3.2 0 0 0 11.2 7.5 H12.5 A4.5 4.5 0 0 1 8.7 11.9 V13.5 H11 V15 H5 V13.5 H7.3 V11.9 A4.5 4.5 0 0 1 3.5 7.5 Z"/>',
  crown:  '<path d="M1 5 L4.5 8.5 L8 2.5 L11.5 8.5 L15 5 L13.5 13 H2.5 Z"/>',
  dice:   '<path d="M3 2 H13 A1 1 0 0 1 14 3 V13 A1 1 0 0 1 13 14 H3 A1 1 0 0 1 2 13 V3 A1 1 0 0 1 3 2 Z M5 3.8 A1.2 1.2 0 1 0 5 6.2 A1.2 1.2 0 1 0 5 3.8 Z M8 6.8 A1.2 1.2 0 1 0 8 9.2 A1.2 1.2 0 1 0 8 6.8 Z M11 9.8 A1.2 1.2 0 1 0 11 12.2 A1.2 1.2 0 1 0 11 9.8 Z" fill-rule="evenodd"/>',
  flame:  '<path d="M8 1 C9 4 12.5 5.5 12.5 9.5 A4.5 4.5 0 0 1 3.5 9.5 C3.5 7.4 4.6 6.2 5.8 5.2 C5.8 6.9 6.6 8 7.6 8.2 C7.1 5.6 7.4 3.2 8 1 Z"/>',
  sword:  '<path d="M13 1.5 H14.5 V3 L7.2 10.3 L5.7 8.8 Z M3.6 8.2 L4.6 7.2 L8.8 11.4 L7.8 12.4 L6.9 11.5 L3.2 15.2 L0.8 12.8 L4.5 9.1 Z"/>',
  cape:   '<path d="M5 1.5 H11 L12.2 3 L14 14.5 H2 L3.8 3 Z M6.3 1.5 L8 4.5 L9.7 1.5 Z" fill-rule="evenodd"/>',
};

// kind: 'count' counts games matching test, 'sum' adds up a number per game, 'streak' is wins in a row,
// 'stat' reads a number that isn't per game (suggestions, hosting, hiscore rank).
export const ACHIEVEMENTS = [
  { id: 'spawn',    name: 'Fresh spawn',       desc: 'Play your first game.',                       tier: 'bronze',  icon: 'spawn',  kind: 'count', goal: 1,  test: () => true },
  { id: 'regular',  name: 'Regular',           desc: 'Play 10 games.',                              tier: 'mithril', icon: 'spawn',  kind: 'count', goal: 10, test: () => true },
  { id: 'nolife',   name: 'No-lifer',          desc: 'Play 50 games.',                              tier: 'rune',    icon: 'spawn',  kind: 'count', goal: 50, test: () => true },
  { id: 'gz',       name: 'Gz!',               desc: 'Win a game.',                                 tier: 'bronze',  icon: 'trophy', kind: 'count', goal: 1,  test: (g) => g.won },
  { id: 'hattrick', name: 'Hat trick',         desc: 'Win 3 games.',                                tier: 'adamant', icon: 'trophy', kind: 'count', goal: 3,  test: (g) => g.won },
  { id: 'champ',    name: 'Champion',          desc: 'Win 10 games.',                               tier: 'rune',    icon: 'trophy', kind: 'count', goal: 10, test: (g) => g.won },
  { id: 'roll',     name: 'On a roll',         desc: 'Win 2 games in a row.',                       tier: 'steel',   icon: 'trophy', kind: 'streak', goal: 2 },
  { id: 'flawless', name: 'Flawless',          desc: 'Win a game without a single wrong answer.',   tier: 'rune',    icon: 'check',  kind: 'count', goal: 1,  test: (g) => g.won && g.wrong === 0 && g.correct > 0 },
  { id: 'sit',      name: 'Sit',               desc: 'Lose a game.',                                tier: 'bronze',  icon: 'skull',  kind: 'count', goal: 1,  test: (g) => !g.won && g.players > 1 },
  { id: 'lumby',    name: 'Lumbridge respawn', desc: 'Finish a game below zero.',                   tier: 'iron',    icon: 'skull',  kind: 'count', goal: 1,  test: (g) => g.score < 0 },
  { id: 'knowall',  name: 'Know-it-all',       desc: 'Get 10 answers right in one game.',           tier: 'adamant', icon: 'check',  kind: 'count', goal: 1,  test: (g) => g.correct >= 10 },
  { id: 'century',  name: 'Century',           desc: 'Get 100 answers right in total.',             tier: 'rune',    icon: 'check',  kind: 'sum',   goal: 100, val: (g) => g.correct },
  { id: 'final',    name: 'Final answer',      desc: 'Get a Final right.',                          tier: 'steel',   icon: 'scroll', kind: 'count', goal: 1,  test: (g) => g.finalRight },
  { id: 'bigbrain', name: 'Big brain',         desc: 'Get 5 Finals right.',                         tier: 'rune',    icon: 'scroll', kind: 'count', goal: 5,  test: (g) => g.finalRight },
  { id: 'quick',    name: 'Quick draw',        desc: 'Win a buzz in under 300 ms.',                 tier: 'steel',   icon: 'bolt',   kind: 'count', goal: 1,  test: (g) => g.reaction != null && g.reaction < 300 },
  { id: 'tick',     name: 'Tick perfect',      desc: 'Win a buzz in under 200 ms.',                 tier: 'dragon',  icon: 'bolt',   kind: 'count', goal: 1,  test: (g) => g.reaction != null && g.reaction < 200 },
  { id: 'bank',     name: 'Bank\'s open',      desc: 'Finish a game with 5M or more.',              tier: 'mithril', icon: 'coins',  kind: 'count', goal: 1,  test: (g) => g.score >= 5e6 },
  { id: 'maxcash',  name: 'Max cash',          desc: 'Finish a game with 10M or more.',             tier: 'dragon',  icon: 'coins',  kind: 'count', goal: 1,  test: (g) => g.score >= 1e7 },
  { id: 'banksit',  name: 'Bank standing',     desc: 'Win 50M across all your games.',              tier: 'rune',    icon: 'coins',  kind: 'sum',   goal: 5e7, val: (g) => g.score, money: true },
  // From the game log (patch 007). Games from before the log got these details are read as best the log allows.
  { id: 'dd1',      name: 'Double or nothing', desc: 'Get a Daily Double right.',                   tier: 'bronze',  icon: 'dice',   kind: 'sum',   goal: 1,  val: (g) => g.ddRight, log: true },
  { id: 'dd5',      name: 'Double trouble',    desc: 'Get 5 Daily Doubles right.',                  tier: 'mithril', icon: 'dice',   kind: 'sum',   goal: 5,  val: (g) => g.ddRight, log: true },
  { id: 'bigdd',    name: 'Big stack',         desc: 'Win 2M or more on one Daily Double.',         tier: 'adamant', icon: 'dice',   kind: 'count', goal: 1,  test: (g) => g.ddBest >= 2e6, log: true },
  { id: 'stake',    name: 'Staked it all',     desc: 'Bet your whole score on a Daily Double and get it right.', tier: 'rune', icon: 'dice', kind: 'sum', goal: 1, val: (g) => g.allinRight, log: true },
  { id: 'cleaned',  name: 'Cleaned',           desc: 'Bet your whole score on a Daily Double and lose it.',      tier: 'iron', icon: 'skull', kind: 'sum', goal: 1, val: (g) => g.allinWrong, log: true },
  { id: 'ks',       name: 'Kill steal',        desc: 'Get a clue right after someone else got it wrong.', tier: 'steel', icon: 'sword', kind: 'sum', goal: 1, val: (g) => g.steals, log: true },
  { id: 'ks10',     name: 'Serial KSer',       desc: 'Steal 10 clues.',                             tier: 'adamant', icon: 'sword',  kind: 'sum',   goal: 10, val: (g) => g.steals, log: true },
  { id: 'streak',   name: 'Hot streak',        desc: 'Get 5 clues right in a row with nobody else scoring in between.', tier: 'adamant', icon: 'flame', kind: 'count', goal: 1, test: (g) => g.bestStreak >= 5, log: true },
  { id: 'topdrop',  name: 'Big drop',          desc: 'Get a 2M clue right.',                        tier: 'mithril', icon: 'coins',  kind: 'sum',   goal: 1,  val: (g) => g.topRight, log: true },
  { id: 'fullset',  name: 'Full set',          desc: 'Get all five clues in one category right in one game.', tier: 'dragon', icon: 'check', kind: 'count', goal: 1, test: (g) => g.sweep, log: true },
  { id: 'comeback', name: 'Back from Lumbridge', desc: 'Win a game after dropping below zero.',    tier: 'dragon',  icon: 'flame',  kind: 'count', goal: 1,  test: (g) => g.won && g.low < 0, log: true },
  { id: 'clutch',   name: 'Final hit',         desc: 'Win a game you were trailing going into the Final.', tier: 'rune', icon: 'scroll', kind: 'count', goal: 1, test: (g) => g.clutch, log: true },
  { id: 'runaway',  name: 'Runaway',           desc: 'Go into the Final with more than double anyone else\'s score.', tier: 'adamant', icon: 'trophy', kind: 'count', goal: 1, test: (g) => g.runaway, log: true },
  { id: 'sudden',   name: 'Sudden death',      desc: 'Win a tiebreaker.',                           tier: 'steel',   icon: 'bolt',   kind: 'count', goal: 1,  test: (g) => g.tiebreakWon, log: true },
  { id: 'cape',     name: 'Skillcape',         desc: 'Get 25 answers right in a single category.',  tier: 'rune',    icon: 'cape',   kind: 'stat',  goal: 25, stat: 'bestCat', note: 'bestCatName', log: true },
  { id: 'quest',    name: 'Quest giver',       desc: 'Suggest a clue.',                             tier: 'bronze',  icon: 'scroll', kind: 'stat',  goal: 1,  stat: 'submitted' },
  { id: 'lore',     name: 'Lorekeeper',        desc: 'Get a clue you suggested into the game.',     tier: 'adamant', icon: 'scroll', kind: 'stat',  goal: 1,  stat: 'accepted' },
  { id: 'wom',      name: 'Wise Old Man',      desc: 'Get 10 clues you suggested into the game.',   tier: 'dragon',  icon: 'scroll', kind: 'stat',  goal: 10, stat: 'accepted' },
  { id: 'pub',      name: 'Published',         desc: 'Have a clue you wrote played in a game.',     tier: 'mithril', icon: 'scroll', kind: 'stat',  goal: 1,  stat: 'writtenPlayed', log: true },
  { id: 'stumper',  name: 'Stumper',           desc: 'Write a clue nobody gets right in a game.',   tier: 'rune',    icon: 'scroll', kind: 'stat',  goal: 1,  stat: 'writtenStumped', log: true },
  { id: 'host',     name: 'Quizmaster',        desc: 'Host a game.',                                tier: 'steel',   icon: 'mic',    kind: 'stat',  goal: 1,  stat: 'hosted' },
  { id: 'crowned',  name: 'Crowned',           desc: 'Be in the top 3 on the hiscores.',            tier: 'rune',    icon: 'crown',  kind: 'stat',  goal: 1,  stat: 'top3', now: true },
  { id: 'king',     name: 'Top of the charts', desc: 'Hold the gold crown: #1 on the hiscores.',    tier: 'dragon',  icon: 'crown',  kind: 'stat',  goal: 1,  stat: 'top1', now: true },
];

/**
 * games: this player's finished games, any order: { date, score, won, players, correct, wrong, reaction, finalRight,
 *        and from the game log: ddRight, ddBest, allinRight, allinWrong, steals, topRight, bestStreak, low, sweep, clutch, runaway, tiebreakWon }
 * stats: { submitted, accepted, hosted, top3, top1, bestCat, bestCatName, writtenPlayed, writtenStumped, noLog }
 * noLog: the game-log function isn't on the database yet, so log achievements are left out.
 * Returns each achievement with { got, date, have } (have = progress toward goal).
 */
export function computeAchievements(games, stats) {
  const gs = games.slice().sort((a, b) => (a.date || 0) - (b.date || 0));
  return ACHIEVEMENTS.filter((a) => !(a.log && stats.noLog)).map((a) => {
    let have = 0, date = null;
    if (a.kind === 'count' || a.kind === 'sum') {
      for (const g of gs) {
        have += a.kind === 'count' ? (a.test(g) ? 1 : 0) : (a.val(g) || 0);
        if (have >= a.goal && !date) date = g.date;
      }
    } else if (a.kind === 'streak') {
      let run = 0;
      for (const g of gs) { run = g.won ? run + 1 : 0; if (run > have) have = run; if (run >= a.goal && !date) date = g.date; }
    } else have = stats[a.stat] || 0;
    const got = have >= a.goal;
    return { ...a, got, date: got ? date : null, have: Math.min(have, a.goal), noteText: a.note ? stats[a.note] || '' : '' };
  });
}

export function badge(a, size = 52) {
  const c = TIERS[a.tier];
  return `<svg class="ach-badge${a.got ? '' : ' locked'}" width="${size}" height="${size}" viewBox="0 0 20 20" aria-hidden="true">
    <rect x="1" y="1" width="18" height="18" rx="4" fill="#0a1450" stroke="${c}" stroke-width="1.6"/>
    <g transform="translate(2 2)" fill="${c}">${ICON[a.icon]}</g></svg>`;
}

export function achievementsHTML(list) {
  const got = list.filter((a) => a.got).length;
  const order = list.slice().sort((a, b) => (b.got - a.got) || (b.got ? (b.date || 0) - (a.date || 0) : (b.have / b.goal) - (a.have / a.goal)));
  const card = (a) => {
    const prog = !a.got && a.goal > 1 && a.have > 0 ? Math.min(100, Math.round((100 * Math.max(0, a.have)) / a.goal)) : 0;
    return `<div class="ach${a.got ? ' got' : ''}">${badge(a)}
      <div class="ach-t"><strong>${esc(a.name)}</strong> <span class="ach-tier" style="color:${TIERS[a.tier]}">${a.tier}</span>
        <div class="ach-d">${esc(a.desc)}</div>
        <div class="ach-s">${a.got ? (a.now ? 'Right now' : a.date ? 'Unlocked ' + fmtDate(a.date) : 'Unlocked')
          : a.goal > 1 ? `${a.noteText ? esc(a.noteText) + ' · ' : ''}${a.money ? gp(Math.max(0, a.have)) : a.have} / ${a.money ? gp(a.goal) : a.goal}` : 'Locked'}${a.got && a.noteText ? ' · ' + esc(a.noteText) : ''}</div>
        ${prog ? `<div class="ach-bar" aria-hidden="true"><i style="width:${prog}%"></i></div>` : ''}</div></div>`;
  };
  // Unlocked ones, then the six closest to unlocking; the rest fold away.
  const shown = got + Math.min(6, list.length - got);
  return `<p class="muted" style="margin:-4px 0 12px">${got} of ${list.length} unlocked</p>
    <div class="ach-grid">${order.slice(0, shown).map(card).join('')}</div>
    ${list.length > shown ? `<details class="ach-more"><summary>Show all ${list.length}</summary><div class="ach-grid">${order.slice(shown).map(card).join('')}</div></details>` : ''}`;
}
