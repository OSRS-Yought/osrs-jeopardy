// Short guided tours: the page darkens around the thing being explained and a card says what it does,
// with Next and Skip. Each tour runs once per browser (remembered in localStorage) unless asked for again.
//   runTour('character', [{ el: '#cv', title, text, before }], { force })
// A step's `el` may be missing or hidden (the buzzer only exists while a clue is up): the card is centred then.
// `before` runs first (e.g. open the Makeover tab) and may return a promise.

const KEY = (name) => `ojTour:${name}`;
export const tourDone = (name) => { try { return localStorage.getItem(KEY(name)) === 'done'; } catch (e) { return false; } };
const markDone = (name) => { try { localStorage.setItem(KEY(name), 'done'); } catch (e) {} };

let active = null;
export async function runTour(name, steps, { force = false } = {}) {
  if (active || (!force && tourDone(name))) return;
  markDone(name);                      // seen once is enough, even if they leave half way
  const root = document.createElement('div');
  root.className = 'tour';
  root.innerHTML = `<div class="tour-spot" aria-hidden="true"></div>
    <div class="tour-card" role="dialog" aria-modal="false" aria-labelledby="tour-h">
      <div class="tour-step"></div><h2 id="tour-h"></h2><p class="tour-text"></p>
      <div class="tour-foot"><span class="tour-dots" aria-hidden="true"></span>
        <button type="button" class="tour-skip">Skip tour</button><button type="button" class="tour-next btn primary">Next</button></div></div>`;
  document.body.appendChild(root);
  active = root;
  const spot = root.querySelector('.tour-spot'), cardEl = root.querySelector('.tour-card');
  let i = 0, target = null;
  const end = () => { root.remove(); active = null; window.removeEventListener('resize', place); window.removeEventListener('scroll', place, true); document.removeEventListener('keydown', key); };
  const key = (e) => { if (e.key === 'Escape') end(); };
  function place() {
    const r = target && target.getBoundingClientRect();
    const show = r && r.width > 4 && r.height > 4;
    root.classList.toggle('centred', !show);
    if (!show) { spot.style.cssText = ''; cardEl.style.cssText = ''; return; }
    const pad = 8;
    Object.assign(spot.style, { left: r.left - pad + 'px', top: r.top - pad + 'px', width: r.width + pad * 2 + 'px', height: r.height + pad * 2 + 'px' });
    // the card goes below the target if it fits, else above, else beside; kept on screen
    const cw = Math.min(400, innerWidth - 24), ch = cardEl.offsetHeight || 200;
    let top = r.bottom + 18, left = r.left + r.width / 2 - cw / 2;
    if (top + ch > innerHeight - 12) top = r.top - ch - 18;
    if (top < 12) { top = Math.max(12, r.top + r.height / 2 - ch / 2); left = r.right + 18 + cw < innerWidth ? r.right + 18 : r.left - cw - 18; }
    left = Math.max(12, Math.min(innerWidth - cw - 12, left)); top = Math.max(12, Math.min(innerHeight - ch - 12, top));
    Object.assign(cardEl.style, { left: left + 'px', top: top + 'px', width: cw + 'px' });
  }
  async function show() {
    const s = steps[i];
    if (s.before) await s.before();
    target = s.el ? document.querySelector(s.el) : null;
    target?.scrollIntoView?.({ block: 'nearest', behavior: 'instant' });
    root.querySelector('.tour-step').textContent = `Step ${i + 1} of ${steps.length}`;
    root.querySelector('#tour-h').textContent = s.title;
    root.querySelector('.tour-text').textContent = s.text;
    root.querySelector('.tour-dots').innerHTML = steps.map((_, k) => `<i class="${k === i ? 'on' : ''}"></i>`).join('');
    root.querySelector('.tour-next').textContent = i === steps.length - 1 ? 'Got it' : 'Next';
    place(); requestAnimationFrame(place);
    root.querySelector('.tour-next').focus({ preventScroll: true });
  }
  root.querySelector('.tour-next').addEventListener('click', () => { if (++i >= steps.length) end(); else show(); });
  root.querySelector('.tour-skip').addEventListener('click', end);
  window.addEventListener('resize', place); window.addEventListener('scroll', place, true); document.addEventListener('keydown', key);
  await show();
}
