// Collection log pop-ups, in the style of the game's "New item added to your collection log".
//  - Private: on the signed-in player's own screen, for items they receive (watchMyDrops, started by the header).
//  - Stream: on the big board, for anyone at this game ("Iron Danny received: Jester hat"; watchGameDrops).
// Both wait while a clue is live (setDropHold) and show one at a time. Nothing here says how an item was earned.
import { sb, esc } from './app.js?v=1796574169';

const queue = [];
let showing = false, hold = () => false;
const names = new Map();

/** fn() returns true while pop-ups should wait (a clue is on screen). Call flushDrops() when it may have changed. */
export function setDropHold(fn) { hold = fn; }
export function flushDrops() { pump(); }

async function itemName(id) {
  if (!names.has(id)) {
    const { data } = await sb.from('store_items').select('name').eq('id', id).maybeSingle();
    names.set(id, data?.name || id);
  }
  return names.get(id);
}
function holder() {
  let w = document.getElementById('clog-pops');
  if (!w) { w = document.createElement('div'); w.id = 'clog-pops'; w.setAttribute('aria-live', 'polite'); document.body.appendChild(w); }
  return w;
}
async function pump() {
  if (showing || !queue.length || hold()) return;
  showing = true;
  const d = queue.shift();
  const name = await itemName(d.item_id);
  const box = document.createElement('div');
  box.className = 'clog-pop' + (d.who ? ' stream' : '');
  box.innerHTML = `<img class="inv" src="img/items/${esc(d.item_id)}.png" alt="" width="36" height="32" onerror="this.style.visibility='hidden'">
    <div><p class="clog-h">${d.who ? `<strong>${esc(d.who)}</strong> received` : 'New item added to your collection log'}</p><p class="clog-i">${esc(name)}</p></div>`;
  holder().appendChild(box);
  const ms = d.who ? 7000 : 5500;
  setTimeout(() => box.classList.add('out'), ms);
  setTimeout(() => { box.remove(); showing = false; pump(); }, ms + 450);
}

/** The signed-in player's own drops, wherever they are on the site. */
export function watchMyDrops(userId) {
  sb.channel('clog-me-' + userId)
    .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'collection_log', filter: 'user_id=eq.' + userId },
      (p) => { queue.push({ item_id: p.new.item_id }); pump(); })
    .subscribe();
}

/** Everyone's drops in one game, for the stream. whoOf(userId) gives the player's name. */
export function watchGameDrops(gameId, whoOf) {
  sb.channel('clog-game-' + gameId)
    .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'collection_log', filter: 'game_id=eq.' + gameId },
      (p) => { queue.push({ item_id: p.new.item_id, who: whoOf(p.new.user_id) || 'A player' }); pump(); })
    .subscribe();
}

/** A player's collection log for their profile: every earned item, newest first. Readable by anyone. */
export async function collectionLogHTML(userId) {
  const { data, error } = await sb.from('collection_log').select('item_id, created_at, store_items(name)')
    .eq('user_id', userId).order('created_at', { ascending: false });
  if (error) return null;                 // before patch 013 there's no log to show
  if (!data.length) return '<p class="muted" style="margin:0">Nothing in the collection log yet.</p>';
  return `<div class="clog-grid">${data.map((r) => `<div class="clog-slot" title="${esc(r.store_items?.name || r.item_id)}">
      <img class="inv" src="img/items/${esc(r.item_id)}.png" alt="" width="36" height="32" loading="lazy" onerror="this.style.visibility='hidden'">
      <span>${esc(r.store_items?.name || r.item_id)}</span></div>`).join('')}</div>`;
}
