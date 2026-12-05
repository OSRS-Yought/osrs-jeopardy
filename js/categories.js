// What each category is, for the category introduction.
// blurb: shown on screen to everyone. host: judging notes, host console only.
export const CATEGORY_INFO = {
  'Examine: Items': {
    blurb: 'You get an item\'s examine text. Name the item.',
    host: 'Accept the item\'s name. Dose counts, (p++), (i) and colour variants don\'t matter unless the clue hinges on them.' },
  'Examine: NPCs': {
    blurb: 'You get the examine text of an NPC or monster. Name it.',
    host: 'Accept the name; titles like Sir or Lord are optional. No combat level needed.' },
  'Examine: Objects': {
    blurb: 'You get the examine text of something in the world: scenery, furniture, buildings. Name it.',
    host: 'Judge loosely. Players rarely know these by an exact name, so accept anything that clearly identifies the thing ("the haystack").' },
  'Name That Track': {
    blurb: 'Listen to ten seconds of music. Name the track. The hint says where it unlocks.',
    host: 'Click Play the clip on the big board, then open the buzzers. Accept the track name; small wording slips are fine.' },
  'Abbrev. & Slang': {
    blurb: 'Player shorthand. Tell us what it means.',
    host: 'Accept the thing it refers to (the item, place or boss). The exact wiki name isn\'t required.' },
  'Anagrams': {
    blurb: 'The letters are scrambled. Unscramble them into a name. Spaces may move.',
    host: 'Clue-scroll anagrams and NPC names. The name must be the right one; minor spelling slips are your call.' },
  'Before & After': {
    blurb: 'Two things that share a word, joined into one. Give the whole combined phrase.',
    host: 'Both halves, with the shared word said once ("Theatre of Blood Moon"). Half an answer is wrong.' },
  'By the Numbers': {
    blurb: 'Every answer is a number.',
    host: 'Exact number by default. Rounding (e.g. "13 million") is your call; decide before the first clue and stick to it.' },
  'Drop Rates': {
    blurb: 'We name a monster and one of its unique drops. Give the drop rate, as 1 in something.',
    host: 'Exact denominator ("1/512"), unless you choose to be generous; decide before the first clue.' },
  'Who Drops It?': {
    blurb: 'Name the monster or boss that drops this unique.',
    host: 'Accept the creature\'s name. A variant of the same creature is fine.' },
  'Fairy Rings': {
    blurb: 'Here\'s a three-letter fairy ring code. Tell us where it takes you.',
    host: 'The answer shows region and place. Accept the place, or any landmark from the notes under the answer that clearly pins it down.' },
  'High Alch': {
    blurb: 'You get an item\'s High Level Alchemy value. Name the item.',
    host: 'The exact item. Every value in this category belongs to one item only.' },
  'Lore': {
    blurb: 'Gods, history, places and characters from the stories of Gielinor.',
    host: 'Accept the name; alternate spellings are fine.' },
  'The Name\'s the Same': {
    blurb: 'Two different things share one name. Give the name.',
    host: 'One name that answers both halves.' },
  'Quests': {
    blurb: 'A quest\'s description or where it starts. Name the quest. Words from the title are blanked out.',
    host: 'Accept the quest name. Part numbers matter when there\'s a sequel (Desert Treasure I vs II).' },
  'What Year?': {
    blurb: 'Name the year it arrived in Old School.',
    host: 'Exact year. Old School launched in February 2013, so nothing here is earlier.' },
  'Rhyme Time': {
    blurb: 'Every answer is a pair of rhyming words.',
    host: 'Both words, and they must rhyme as given. A synonym that breaks the rhyme is wrong.' },
  'What Level?': {
    blurb: 'Name the level you need.',
    host: 'Exact level. Whether it\'s boostable doesn\'t matter.' },
  'Who Said It?': {
    blurb: 'A line of dialogue from the game. Name who said it.',
    host: 'Accept the character\'s name; titles are optional.' },
};

export function info(name) {
  if (CATEGORY_INFO[name]) return CATEGORY_INFO[name];
  const m = /^Starts with (\w)$/.exec(name || '');
  if (m) return {
    blurb: `Every answer starts with the letter ${m[1]}. Clues come from all over the game, with their original category shown.`,
    host: 'The clue\'s original category is shown in front of it; judge it by that category\'s rules.' };
  return { blurb: '', host: '' };
}
