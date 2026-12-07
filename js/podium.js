// The show-style podium from the avatar prototype, drawn in the character's own scene so the character stands
// behind it: wood side columns with two light bars and a pale blue panel each, a dark centre with three blue screens
// (score, the name in handwriting, a blank lower screen), a glass counter with a silver edge and a lit base.
// Buzzing in turns the bars and base gold and brings a warm light up on the front.
import * as THREE from 'https://cdn.jsdelivr.net/npm/three@0.187.0/build/three.module.js';
import { handScale, loadHand } from './app.js?v=1796664854';

export const PODIUM = { W: 150, H: 84, D: 54, B: 8, TOP: 8 + 84 + 3.5 };   // game units, like the character

function screenTexture(w, h, drawFn) {
  const cv = document.createElement('canvas'); cv.width = w; cv.height = h;
  const tex = new THREE.CanvasTexture(cv); tex.colorSpace = THREE.SRGBColorSpace; tex.anisotropy = 4;
  let last = null;
  const redraw = (...a) => { const k = JSON.stringify(a); if (k === last) return; last = k; drawFn(cv.getContext('2d'), w, h, ...a); tex.needsUpdate = true; };
  return { tex, redraw };
}
const cssLoaded = document.readyState === 'complete' ? Promise.resolve() : new Promise((r) => addEventListener('load', r, { once: true }));
function blueScreen(x, w, h) {
  const g = x.createLinearGradient(0, 0, 0, h); g.addColorStop(0, '#1d4fe0'); g.addColorStop(1, '#0a2a9c');
  x.fillStyle = g; x.fillRect(0, 0, w, h);
  x.fillStyle = 'rgba(255,255,255,.07)'; x.fillRect(0, 0, w, h * 0.45);
}
const fitFont = (x, text, font, size, maxW) => { let s = size; do { x.font = font.replace('{}', s); s -= 2; } while (s > 10 && x.measureText(text).width > maxW); };

/** Build a podium group. host: the lectern version (gold bars, "HOST" on the top screen). */
export function buildPodium({ host = false } = {}) {
  const G = new THREE.Group(), { W, H, D, B } = PODIUM, CW = 32;
  const wood = new THREE.MeshStandardMaterial({ color: 0x4a2817, roughness: 0.45, metalness: 0.15 });
  const dark = new THREE.MeshStandardMaterial({ color: 0x121521, roughness: 0.6 });
  const glass = new THREE.MeshStandardMaterial({ color: 0x1c2230, roughness: 0.15, metalness: 0.7 });
  const box = (w, h, d, m, x, y, z) => { const o = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), m); o.position.set(x, y, z); G.add(o); return o; };
  const IDLE_BAR = host ? 0xffd24a : 0xffffff, IDLE_GLOW = host ? 0xffc23a : 0x8fd2ff;
  // lit base: glowing strip under a dark plinth
  const glow = new THREE.MeshBasicMaterial({ color: IDLE_GLOW });
  box(W - 6, 3, D - 2, glow, 0, 1.5, 0);
  box(W - 14, B - 3, D - 8, dark, 0, 3 + (B - 3) / 2, 0);
  // side columns (wood) with two light bars and a pale blue glass panel each
  const bar = new THREE.MeshBasicMaterial({ color: IDLE_BAR });
  for (const sx of [-1, 1]) {
    const x = sx * (W / 2 - CW / 2);
    box(CW, H, D, wood, x, B + H / 2, 0);
    for (const y of [H - 12, H - 20]) box(CW - 8, 3.2, 1, bar, x, B + y, D / 2 + 0.6);
    const panel = new THREE.Mesh(new THREE.PlaneGeometry(CW - 10, H - 34), new THREE.MeshBasicMaterial({ color: 0x5b86ee }));
    panel.position.set(x, B + (H - 28) / 2, D / 2 + 0.6); G.add(panel);
  }
  // centre: dark frame with three screens
  const MW = W - 2 * CW;
  box(MW, H, D - 6, dark, 0, B + H / 2, -3);
  const score = screenTexture(512, 144, (x, w, h, text) => { blueScreen(x, w, h);
    x.textAlign = 'center'; x.textBaseline = 'middle';
    fitFont(x, text, '800 {}px "Arial Black", Arial, sans-serif', host ? 64 : 92, w - 40);
    x.fillStyle = '#000'; x.fillText(text, w / 2 + 6, h / 2 + 8);
    x.fillStyle = host ? '#f5bd1f' : /^[-−]/.test(text) ? '#ff8a8a' : '#fff'; x.fillText(text, w / 2, h / 2 + 2); });
  const name = screenTexture(512, 280, (x, w, h, text, hand) => { blueScreen(x, w, h);
    x.textAlign = 'center'; x.textBaseline = 'middle';
    fitFont(x, text, `{}px ${hand ? `"${hand}", ` : ''}"Segoe Print", "Bradley Hand", "Comic Sans MS", cursive`, Math.round(88 * handScale(hand)), w - 40);
    x.fillStyle = '#fff'; x.fillText(text, w / 2, h / 2 + 4); });
  // the lower screen: the player's hiscores crown and tier badge during a game; their place at the end
  const lower = screenTexture(512, 144, (x, w, h, what = {}) => { blueScreen(x, w, h);
    x.textAlign = 'center'; x.textBaseline = 'middle';
    if (what.text) {   // plain lettering in the site's RuneScape font (names above are the handwriting)
      fitFont(x, what.text, '{}px "RuneScape Bold", "Arial Black", Arial, sans-serif', what.small ? 64 : 84, w - 48);
      x.fillStyle = '#000'; x.fillText(what.text, w / 2 + 5, h / 2 + 7); x.fillStyle = what.color || '#fff'; x.fillText(what.text, w / 2, h / 2 + 2);
      return;
    }
    const items = [];
    if (what.crown) items.push({ w: 120, draw: (cx) => {                     // the site's crown, 16-unit path
      x.save(); x.translate(cx - 56, h / 2 - 56); x.scale(7, 7);
      const p = new Path2D('M1 5 L4.5 8.5 L8 2.5 L11.5 8.5 L15 5 L13.5 13 H2.5 Z');
      x.fillStyle = what.crown.fill; x.fill(p); x.lineWidth = 1; x.lineJoin = 'round'; x.strokeStyle = what.crown.stroke; x.stroke(p); x.restore(); } });
    if (what.tier) {
      const label = what.tier.name; x.font = '800 54px "Arial Black", Arial, sans-serif';
      items.push({ w: 96 + 16 + x.measureText(label).width, draw: (cx, iw) => {   // tier shield with its number, then the name
        const left = cx - iw / 2;
        x.save(); x.translate(left, h / 2 - 55); x.scale(4.8, 4.8);
        const p = new Path2D('M10 1 L19 4 V11 C19 16.5 15 20 10 22 C5 20 1 16.5 1 11 V4 Z');
        x.fillStyle = what.tier.color; x.fill(p); x.lineWidth = 1.4; x.strokeStyle = 'rgba(0,0,0,.55)'; x.stroke(p); x.restore();
        x.font = '800 58px "Arial Black", Arial, sans-serif'; x.lineWidth = 10; x.strokeStyle = '#000'; x.strokeText(String(what.tier.n), left + 48, h / 2 + 4);
        x.fillStyle = '#fff'; x.fillText(String(what.tier.n), left + 48, h / 2 + 4);
        x.font = '800 54px "Arial Black", Arial, sans-serif'; x.textAlign = 'left';
        x.fillStyle = '#000'; x.fillText(label, left + 112 + 4, h / 2 + 8); x.fillStyle = what.tier.color; x.fillText(label, left + 112, h / 2 + 4);
        x.textAlign = 'center'; } });
    }
    const gap = 30, total = items.reduce((t, it) => t + it.w, 0) + gap * (items.length - 1), sc = Math.min(1, (w - 30) / total);
    x.save(); x.translate(w / 2, h / 2); x.scale(sc, sc); x.translate(-w / 2, -h / 2);
    let cx = w / 2 - total / 2;
    for (const it of items) { it.draw(cx + it.w / 2, it.w); cx += it.w + gap; }
    x.restore();
  });
  lower.redraw({});
  const screen = (t, h, y) => { const m = new THREE.Mesh(new THREE.PlaneGeometry(MW - 10, h), new THREE.MeshBasicMaterial({ map: t.tex })); m.position.set(0, B + y, D / 2 - 2.4); G.add(m); };
  screen(score, 18, H - 12);
  screen(name, 34, H - 42);
  screen(lower, 18, 14);
  // glass counter on top, with a silver edge
  box(W + 8, 3.5, D + 10, glass, 0, B + H + 1.75, 0);
  box(W + 8, 1.2, 1.2, new THREE.MeshStandardMaterial({ color: 0xc9d2e0, metalness: 0.9, roughness: 0.25 }), 0, B + H + 0.6, (D + 10) / 2);
  // buzz light: bars and base go gold, a warm light comes up on the front
  const warm = new THREE.PointLight(0xffc93a, 0, 400); warm.position.set(0, B + H + 30, 120); G.add(warm);
  G.traverse((o) => { o.renderOrder = 1; });     // after the character, with the depth test on, so it stands in front
  return {
    group: G,
    // light(state): false (idle), true or 'gold' (answering / winner), 'pick' (choosing the next clue: yellow),
    // 'right' (green) or 'wrong' (red) for a moment after the host judges
    light(state) {
      const L = { true: [0xffd24a, 0xffc23a, 0xffc93a, 9000], gold: [0xffd24a, 0xffc23a, 0xffc93a, 9000], pick: [0xfff06a, 0xffe14a, 0xfff2a0, 4500],
        right: [0x4dff9a, 0x2fe07a, 0x5bffa8, 9000], wrong: [0xff5a5a, 0xff3b3b, 0xff6060, 9000] }[state];
      bar.color.set(L ? L[0] : IDLE_BAR); glow.color.set(L ? L[1] : IDLE_GLOW); warm.color.set(L ? L[2] : 0xffc93a); warm.intensity = L ? L[3] : 0;
    },
    setScore: (t) => score.redraw(t),
    setName: (t, hand) => {   // the font downloads on first use: draw with the fallback, then again once it's in.
      // fonts.check() says yes to a family it hasn't heard of yet, so before the Google Fonts sheet has loaded it can't be
      // trusted: always wait for the page's stylesheets, load the face, and draw once more
      name.redraw(t, hand, false);
      if (hand) cssLoaded.then(() => loadHand(hand)).then(() => name.redraw(t, hand, true)); },
    setLower: (what) => {
      const ok = !what?.text || !document.fonts?.check || document.fonts.check('40px "RuneScape Bold"');
      lower.redraw({ ...(what || {}), ok }); if (!ok) loadHand('RuneScape Bold').then(() => lower.redraw({ ...what, ok: true })); },
  };
}
