// The show-style podium from the avatar prototype, drawn in the character's own scene so the character stands
// behind it: wood side columns with two light bars and a pale blue panel each, a dark centre with three blue screens
// (score, the name in handwriting, a blank lower screen), a glass counter with a silver edge and a lit base.
// Buzzing in turns the bars and base gold and brings a warm light up on the front.
import * as THREE from 'https://cdn.jsdelivr.net/npm/three@0.187.0/build/three.module.js';

export const PODIUM = { W: 150, H: 84, D: 54, B: 8, TOP: 8 + 84 + 3.5 };   // game units, like the character

function screenTexture(w, h, drawFn) {
  const cv = document.createElement('canvas'); cv.width = w; cv.height = h;
  const tex = new THREE.CanvasTexture(cv); tex.colorSpace = THREE.SRGBColorSpace; tex.anisotropy = 4;
  let last = null;
  const redraw = (...a) => { const k = JSON.stringify(a); if (k === last) return; last = k; drawFn(cv.getContext('2d'), w, h, ...a); tex.needsUpdate = true; };
  return { tex, redraw };
}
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
  const name = screenTexture(512, 280, (x, w, h, text) => { blueScreen(x, w, h);
    x.textAlign = 'center'; x.textBaseline = 'middle';
    fitFont(x, text, '{}px "Segoe Print", "Bradley Hand", "Comic Sans MS", cursive', 88, w - 40);
    x.fillStyle = '#fff'; x.fillText(text, w / 2, h / 2 + 4); });
  const lower = screenTexture(64, 32, (x, w, h) => blueScreen(x, w, h));
  lower.redraw();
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
    light(on) { bar.color.set(on ? 0xffd24a : IDLE_BAR); glow.color.set(on ? 0xffc23a : IDLE_GLOW); warm.intensity = on ? 9000 : 0; },
    setScore: (t) => score.redraw(t),
    setName: (t) => name.redraw(t),
  };
}
