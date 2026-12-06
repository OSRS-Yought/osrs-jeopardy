// What each category is, for the category introduction.
// blurb: read out and shown on screen. host: judging notes, host console only.
export const CATEGORY_INFO = {
  'Combat Achievements': {
    blurb: 'We give you the name of a Combat Achievement task. You name the boss or raid it belongs to.',
    host: 'Boss or raid name is enough; raid modes count as the raid. Read the task out from the note at the reveal. Check the note for other answers to accept.' },
  'Examine: Items': {
    blurb: 'We\'ll read you an item\'s examine text. What\'s the item?',
    host: 'Item name is enough. Ignore doses, (p++), (i) and colours unless the clue is about that.' },
  'Examine: NPCs': {
    blurb: 'Examine text from an NPC or monster. Who or what is it?',
    host: 'Name is enough. Sir, Lord and so on are optional. No combat level needed.' },
  'Examine: Objects': {
    blurb: 'Examine text from scenery around the world: furniture, rocks, buildings. What are we looking at?',
    host: 'Be generous. Most of these don\'t have a name anyone knows, so take anything that clearly gets it ("the haystack").' },
  'Name That Track': {
    blurb: 'We\'ll play a few seconds of music. Which track is it? The hint tells you where it unlocks.',
    host: 'Hit Play the clip on the big board before you open the buzzers. Close enough on the name is fine.' },
  'What Boss Am I?': {
    blurb: 'One fact about a boss: where it lives, or how much health it has. Name the boss.',
    host: 'The boss is enough. For pairs (Vet\'ion and Calvar\'ion, Venenatis and Spindel) either name counts; the note says.' },
  'Raids': {
    blurb: 'Chambers of Xeric, Theatre of Blood, Tombs of Amascut and The Fractured Archive.',
    host: 'Names of rooms, bosses, places and quests. Close spellings are fine.' },
  'Leagues': {
    blurb: 'Every League so far, from Twisted to Demonic Pacts.',
    host: 'League names can be short ("Trailblazer", "Raging Echoes").' },
  'Collection Log': {
    blurb: 'The book that tracks every unique you\'ve ever gotten.',
    host: 'Numbers must be exact. Search-term clues are the log\'s own Easter eggs.' },
  'RuneScape History': {
    blurb: 'From DeviousMUD to Sailing.',
    host: 'Years must be exact; the note says when a close answer counts.' },
  'Misc.': {
    blurb: 'Odd facts from all over Gielinor.',
    host: 'Anything that clearly names the right thing counts.' },
  'Abbreviations': {
    blurb: 'Letters players type every day. What do they stand for?',
    host: 'They need the thing it stands for. Any common name for it counts; it doesn\'t have to be the wiki name.' },
  'Abbrev. & Slang': {   // retired Dec 5 2026; kept so old games still show their intro
    blurb: 'Stuff players say. What does it actually mean?',
    host: 'They just need the thing it refers to. Doesn\'t have to be the wiki name.' },
  'Anagrams': {
    blurb: 'Scrambled letters. Unscramble them into a name. Spaces can move.',
    host: 'Clue scroll anagrams and NPC names. Has to be the right name; small spelling slips are up to you.' },
  'Before & After': {
    blurb: 'Two things that share a word, mashed into one. Give us the whole thing.',
    host: 'Both halves, shared word said once ("Theatre of Blood Moon"). Half of it doesn\'t count.' },
  'By the Numbers': {
    blurb: 'Every answer here is a number.',
    host: 'Exact unless you say otherwise. If you\'ll take rounded answers, decide before the first clue.' },
  'Drop Rates': {
    blurb: 'We give you a monster and one of its uniques. What\'s the drop rate?',
    host: 'Exact, like 1/512, unless you decide up front to take close answers.' },
  'Who Drops It?': {
    blurb: 'Here\'s a unique. What drops it?',
    host: 'Monster name. Any version of it counts.' },
  'Fairy Rings': {
    blurb: 'A three-letter fairy ring code. Where does it take you?',
    host: 'The place, or any landmark from the notes under the answer that clearly pins it down.' },
  'High Alch': {
    blurb: 'Here\'s what an item high alchs for. What\'s the item?',
    host: 'Has to be the exact item. Each value here belongs to one item only.' },
  'Lore': {
    blurb: 'Gods, history and characters from the story of Gielinor.',
    host: 'Name is enough; spelling slips are fine.' },
  'The Name\'s the Same': {
    blurb: 'Two different things with the same name. What\'s the name?',
    host: 'One name that covers both.' },
  'Quests': {
    blurb: 'We describe a quest or where it starts. Which quest is it? Words from the title are blanked out.',
    host: 'Quest name. Part numbers count when there\'s a sequel (Desert Treasure I vs II).' },
  'What Year?': {
    blurb: 'What year did it come out in Old School?',
    host: 'Exact year. OSRS launched February 2013, so nothing\'s earlier.' },
  'Rhyme Time': {
    blurb: 'Every answer is two words that rhyme.',
    host: 'Both words, and they have to rhyme. A synonym that breaks the rhyme is wrong.' },
  'What Level?': {
    blurb: 'What level do you need?',
    host: 'Exact level. Boosts don\'t matter.' },
  'Who Said It?': {
    blurb: 'Somebody says this line in the game. Who?',
    host: 'Character\'s name; titles are optional.' },
};

export function info(name) {
  if (CATEGORY_INFO[name]) return CATEGORY_INFO[name];
  const m = /^Starts with (\w)$/.exec(name || '');
  if (m) return {
    blurb: `Every answer starts with ${m[1]}. Clues come from all over the game, and each one shows the category it came from.`,
    host: 'Judge each clue by the rules of the category shown in front of it.' };
  return { blurb: '', host: '' };
}
