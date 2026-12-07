// Characters: built in the browser from the game's own models (exported by tools/avatar/export_models.mjs into
// models/), drawn with three.js: smooth shading, the game's draw order, and animation smoothing between keyframes.
//   const view = await CharView.create(canvas, { width, height, turn: true });
//   await view.set({ body: 0, kits: {}, equipped: { 4: drawId, ... }, hides: { 4: [6] } });
//   view.play(864, () => view.play(808, null, true));
// Credit: models and animations are Jagex's (see the site footer).
import * as THREE from 'https://cdn.jsdelivr.net/npm/three@0.187.0/build/three.module.js';

const BASE = new URL('../models/', import.meta.url).href;
const MV = 9;   // bump when the models are re-exported, so browsers fetch the new files
const KIT_SLOT = { 0: 8, 1: 11, 2: 4, 3: 6, 4: 9, 5: 7, 6: 10 };          // body part -> equipment slot
export const DEFAULT_KITS = [[0, 10, 18, 26, 33, 36, 42], [46, 296, 56, 61, 67, 70, 79]];   // male, female (296: clean-shaven; heads need a jaw kit to close the chin)
// Player colours, from the game client: each body colour slot (hair, torso, legs, feet, skin) replaces a placeholder
// colour in the models with the chosen palette entry; hair and torso also have a second shade.
const u16 = (a) => a.map((v) => v & 0xffff);
export const COLOR_FIND = u16([6798, 8741, 25238, 4626, 4550]);
export const COLOR_FIND2 = u16([-10304, 9104, -1, -1, -1]);
export const PALETTES = [
  [6798, 107, 10283, 16, 4797, 7744, 5799, 4634, -31839, 22433, 2983, -11343, 8, 5281, 10438, 3650, -27322, -21845, 200, 571, 908, 21830, 28946, -15701, -14010],
  [8741, 12, -1506, -22374, 7735, 8404, 1701, -27106, 24094, 10153, -8915, 4783, 1341, 16578, -30533, 25239, 8, 5281, 10438, 3650, -27322, -21845, 200, 571, 908, 21830, 28946, -15701, -14010],
  [25238, 8742, 12, -1506, -22374, 7735, 8404, 1701, -27106, 24094, 10153, -8915, 4783, 1341, 16578, -30533, 8, 5281, 10438, 3650, -27322, -21845, 200, 571, 908, 21830, 28946, -15701, -14010],
  [4626, 11146, 6439, 12, 4758, 10270],
  [4550, 4537, 5681, 5673, 5790, 6806, 8076, 4574, 17050, 0, 127, -31821, -17991]].map(u16);
const PALETTES2 = [
  [6554, 115, 10304, 28, 5702, 7756, 5681, 4510, -31835, 22437, 2859, -11339, 16, 5157, 10446, 3658, -27314, -21965, 472, 580, 784, 21966, 28950, -15697, -14002],
  [9104, 10275, 7595, 3610, 7975, 8526, 918, -26734, 24466, 10145, -6882, 5027, 1457, 16565, -30545, 25486, 24, 5392, 10429, 3673, -27335, -21957, 192, 687, 412, 21821, 28835, -15460, -14019], [], [], []].map(u16);
/** CSS colour for a palette entry (for the editor's swatches) */
export function swatch(slot, i) { const [r, g, b] = hsl2rgb(PALETTES[slot][i]); return `rgb(${[r, g, b].map((v) => Math.round(v * 255)).join(',')})`; }
export const SLOT_NAMES = ['Head', 'Cape', 'Neck', 'Weapon', 'Body', 'Shield', 'Arms', 'Legs', 'Hair', 'Hands', 'Feet', 'Jaw'];

let assets = null;
async function json(name) { const r = await fetch(BASE + name + '.json?v=' + MV); if (!r.ok) throw new Error('Missing ' + name); return r.json(); }
export async function loadAssets() {
  if (!assets) assets = Promise.all([...['items', 'kits', 'textures', 'anims'].map(json), json('stances').catch(() => ({})), json('npcs').catch(() => ({}))]).then(([items, kits, textures, anims, stances, npcs]) => {
    for (const a of Object.values(anims)) a.maps = a.frames.map((fr) => { const m = new Map(); fr.ids.forEach((id, i) => m.set(id, [fr.x[i], fr.y[i], fr.z[i]])); return m; });
    return { items, kits, textures, anims, stances, npcs, models: new Map() };
  });
  return assets;
}

// ── one model file: see export_models.mjs for the layout ──
async function model(id) {
  const A = await loadAssets();
  if (!A.models.has(id)) A.models.set(id, (async () => {
    const r = await fetch(`${BASE}models/${id}.bin.gz?v=${MV}`);
    if (!r.ok) throw new Error('Missing model ' + id);
    let buf = await r.arrayBuffer();
    const head = new Uint8Array(buf, 0, 2);
    if (head[0] === 0x1f && head[1] === 0x8b) buf = await new Response(new Blob([buf]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer();
    const v = new DataView(buf); let o = 4;
    const nv = v.getUint16(o, true); o += 2; const nf = v.getUint16(o, true); o += 2; const flags = v.getUint8(o); o += 1;
    const i16 = (n) => { const a = new Int16Array(n); for (let i = 0; i < n; i++, o += 2) a[i] = v.getInt16(o, true); return a; };
    const u16 = (n) => { const a = new Uint16Array(n); for (let i = 0; i < n; i++, o += 2) a[i] = v.getUint16(o, true); return a; };
    const u8 = (n) => { const a = new Uint8Array(buf.slice(o, o + n)); o += n; return a; };
    const x = i16(nv), y = i16(nv), z = i16(nv), skin = u8(nv), a = u16(nf), b = u16(nf), c = u16(nf), color = u16(nf), pri = u8(nf), type = u8(nf);
    const tex = flags & 1 ? i16(nf) : null;
    const alpha = flags & 2 ? u8(nf) : null;             // see-through faces (the level-up fireworks): 0 solid .. 255 invisible
    return { nv, nf, x, y, z, skin, a, b, c, color, pri, type, tex, alpha };
  })());
  return A.models.get(id);
}

// game colour (HSL in 16 bits) -> sRGB, with the game's brightness curve
function hsl2rgb(hsl, brightness = 0.7) {
  const h = ((hsl >> 10) & 63) / 64 + 0.5 / 64, s = ((hsl >> 7) & 7) / 8 + 0.5 / 8, l = (hsl & 127) / 128;
  const c = (1 - Math.abs(2 * l - 1)) * s, x = c * (1 - Math.abs(((h * 6) % 2) - 1)), m = l - c / 2;
  const [r, g, b] = [[c, x, 0], [x, c, 0], [0, c, x], [0, x, c], [x, 0, c], [c, 0, x]][Math.floor(h * 6) % 6];
  return [r + m, g + m, b + m].map((q) => Math.pow(Math.max(0, Math.min(1, q)), brightness));
}
const toLinear = (v) => (v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4));

/** Build one character's geometry: kits for every body part not covered, then worn items.
 *  look = { body: 0|1, kits: { part: kitId }, equipped: { slot: drawId }, hides: { slot: [slots it covers] } } */
export async function buildCharacter(look) {
  const A = await loadAssets();
  const body = look.body ? 1 : 0;
  const slots = new Array(12).fill(null);
  DEFAULT_KITS[body].forEach((def, part) => {
    const want = look.kits && part in look.kits ? look.kits[part] : def;
    const k = want == null ? null : A.kits[want];
    if (k && Math.floor(k.part / 7) === body) slots[KIT_SLOT[k.part % 7]] = { kit: k };
  });
  for (const [slot, drawId] of Object.entries(look.equipped || {})) {
    const it = A.items[drawId];
    if (!it) continue;
    slots[+slot] = { item: it, slot: +slot };
    for (const h of look.hides?.[slot] || []) if (h !== +slot) slots[h] = null;
  }
  const parts = [];
  // an NPC (look.npc = 'quizmaster'; models/npcs.json from tools/avatar/export_npc.mjs): its own models and recolours, no kits
  const npc = look.npc && A.npcs[look.npc];
  if (npc) { for (const id of npc.models) parts.push({ m: await model(id), rc: npc.rc, rt: npc.rt || [], off: 0, hand: false }); slots.fill(null); }
  for (const [slotNo, s] of slots.entries()) {
    if (!s) continue;
    if (look.only && !(s.kit && look.only.includes(s.kit.part % 7))) continue;   // only these body parts (the Makeover's tiles)
    if (s.kit) for (const id of s.kit.models) parts.push({ m: await model(id), rc: s.kit.rc, rt: [], off: 0, hand: false });
    if (s.item) {
      const ids = body && s.item.f.length ? s.item.f : s.item.m, off = body && s.item.f.length ? s.item.fo : s.item.mo;
      for (const [i, id] of ids.entries()) parts.push({ m: await model(id), rc: s.item.rc, rt: s.item.rt, off: i === 0 ? off : 0, hand: slotNo === 3 || slotNo === 5 });
    }
  }
  // the player's colours: placeholder -> chosen palette entry (applied after the item's own recolours, like the game)
  const body2 = new Map();
  (look.colors || []).forEach((ci, slot) => {
    if (ci == null || PALETTES[slot]?.[ci] == null) return;
    body2.set(COLOR_FIND[slot], PALETTES[slot][ci]);
    if (COLOR_FIND2[slot] !== 0xffff && PALETTES2[slot][ci] != null) body2.set(COLOR_FIND2[slot], PALETTES2[slot][ci]);
  });
  for (let slot = 0; slot < 2; slot++) if (!body2.has(COLOR_FIND2[slot])) body2.set(COLOR_FIND2[slot], PALETTES2[slot][0]);   // second shade follows colour 0 by default
  // merge: vertices, faces (offset), skins -> bone groups, colours after the item's recolours
  let nv = 0, nf = 0;
  for (const p of parts) { nv += p.m.nv; nf += p.m.nf; }
  const base = new Float32Array(nv * 3), faces = new Uint32Array(nf * 3), cols = new Float32Array(nf * 3);
  const pri = new Uint8Array(nf), flat = new Uint8Array(nf), hand = new Uint8Array(nf), groups = [];
  const alpha = parts.some((p) => p.m.alpha) ? new Uint8Array(nf) : null;
  let vo = 0, fo = 0;
  for (const p of parts) {
    const m = p.m, rc = new Map(p.rc), rt = new Map(p.rt);
    for (let i = 0; i < m.nv; i++) {
      base[3 * (vo + i)] = m.x[i]; base[3 * (vo + i) + 1] = m.y[i] + p.off; base[3 * (vo + i) + 2] = m.z[i];
      (groups[m.skin[i]] ||= []).push(vo + i);
    }
    for (let f = 0; f < m.nf; f++) {
      const F = fo + f;
      faces[3 * F] = m.a[f] + vo; faces[3 * F + 1] = m.b[f] + vo; faces[3 * F + 2] = m.c[f] + vo;
      let col = m.color[f];
      if (m.tex && m.tex[f] >= 0) { const t = rt.get(m.tex[f]) ?? m.tex[f]; col = A.textures[t] ?? col; }
      else { if (rc.has(col)) col = rc.get(col); if (body2.has(col)) col = body2.get(col); }
      const [r, g, b] = hsl2rgb(col);
      cols[3 * F] = toLinear(r); cols[3 * F + 1] = toLinear(g); cols[3 * F + 2] = toLinear(b);
      pri[F] = Math.min(11, m.pri[f]); flat[F] = m.type[f] === 1 || m.type[f] === 3 ? 1 : 0; hand[F] = p.hand ? 1 : 0;
      if (alpha && m.alpha) alpha[F] = m.alpha[f];
    }
    vo += m.nv; fo += m.nf;
  }
  // an NPC's own size (Rocky and the Phoenix are drawn smaller than their models): applied after animating, like the game
  const sc = npc ? { xz: (npc.sx || 128) / 128, y: (npc.sy || 128) / 128 } : null;
  return { nv, nf, base, faces, cols, pri, flat, hand, groups, alpha, sc, idle: npc?.idle };
}

// ── the game's bone transforms (origin / translate / rotate / scale) ──
function applyTransform(V, groups, type, map, dx, dy, dz, o) {
  if (type === 0) {
    let n = 0, sx = 0, sy = 0, sz = 0;
    for (const g of map) for (const v of groups[g] || []) { sx += V[3 * v]; sy += V[3 * v + 1]; sz += V[3 * v + 2]; n++; }
    o.x = dx + (n ? sx / n : 0); o.y = dy + (n ? sy / n : 0); o.z = dz + (n ? sz / n : 0);
  } else if (type === 1) {
    for (const g of map) for (const v of groups[g] || []) { V[3 * v] += dx; V[3 * v + 1] += dy; V[3 * v + 2] += dz; }
  } else if (type === 2) {
    const ax = dx * 8 * Math.PI / 1024, ay = dy * 8 * Math.PI / 1024, az = dz * 8 * Math.PI / 1024;
    const sX = Math.sin(ax), cX = Math.cos(ax), sY = Math.sin(ay), cY = Math.cos(ay), sZ = Math.sin(az), cZ = Math.cos(az);
    for (const g of map) for (const v of groups[g] || []) {
      let x = V[3 * v] - o.x, y = V[3 * v + 1] - o.y, z = V[3 * v + 2] - o.z, t;
      if (dz) { t = sZ * y + cZ * x; y = cZ * y - sZ * x; x = t; }
      if (dx) { t = cX * y - sX * z; z = sX * y + cX * z; y = t; }
      if (dy) { t = sY * z + cY * x; z = cY * z - sY * x; x = t; }
      V[3 * v] = x + o.x; V[3 * v + 1] = y + o.y; V[3 * v + 2] = z + o.z;
    }
  } else if (type === 3) {
    for (const g of map) for (const v of groups[g] || []) {
      V[3 * v] = (V[3 * v] - o.x) * dx / 128 + o.x; V[3 * v + 1] = (V[3 * v + 1] - o.y) * dy / 128 + o.y; V[3 * v + 2] = (V[3 * v + 2] - o.z) * dz / 128 + o.z;
    }
  }
}
// keyframe A blended toward B by t; rotations take the short way round
function pose(c, anim, ia, ib, t, out) {
  out.set(c.base);
  const A = anim.maps[ia], B = anim.maps[ib], fm = anim.fm, o = { x: 0, y: 0, z: 0 };
  const ids = t > 0 ? [...new Set([...A.keys(), ...B.keys()])].sort((p, q) => p - q) : [...A.keys()];
  for (const id of ids) {
    const type = fm.types[id], def = type === 3 ? [128, 128, 128] : [0, 0, 0];
    const a = A.get(id) || def, b = B.get(id) || def;
    const v = t > 0 ? (type === 2 ? a.map((p, k) => p + ((((b[k] - p) % 256) + 384) % 256 - 128) * t) : a.map((p, k) => p + (b[k] - p) * t)) : a;
    applyTransform(out, c.groups, type, fm.maps[id], v[0], v[1], v[2], o);
  }
}

// ── animation and drawing, shared by a view's character and its extras (a pet, the level-up fireworks) ──
// A "figure" is { c (built geometry), P (posed vertices), mesh, seq, frame, t, loop, done, pace, idleSeq, ... }.
function startSeq(fig, seq, done, loop) {
  fig.pace ??= 0.88 + Math.random() * 0.24; fig.phase ??= Math.random() * 6.283;
  fig.seq = seq; fig.loop = loop; fig.done = done; fig.frame = 0; fig.t = performance.now();
  const n = fig.anims?.[seq]?.frames.length;
  if (loop && n) fig.frame = Math.floor(Math.random() * n);
}
// step the animation to `now` and pose it; false when there is nothing to draw this frame
function advance(fig, now) {
  if (!fig.c) return false;
  const anim = fig.anims?.[fig.seq];
  if (!anim) return false;
  const k = fig.loop ? fig.pace || 1 : 1;
  let len = anim.lengths[fig.frame] * 20 * k;                 // frame lengths are client cycles of 20 ms
  while (now - fig.t >= len) {
    fig.t += len; fig.frame++;
    if (fig.frame >= anim.frames.length) {
      if (fig.loop) fig.frame = 0;
      else { fig.frame = anim.frames.length - 1; fig.t = now; const cb = fig.done; fig.done = null; if (cb) cb(); else startSeq(fig, fig.idleSeq || 808, null, true); return false; }
    }
    len = anim.lengths[fig.frame] * 20 * k;
  }
  const last = fig.frame === anim.frames.length - 1, next = last ? (fig.loop ? 0 : fig.frame) : fig.frame + 1;
  pose(fig.c, anim, fig.frame, next, next !== fig.frame ? Math.min(1, (now - fig.t) / len) : 0, fig.P);
  return true;
}
// a mesh for a built figure: vertex colours, with an alpha channel when it has see-through faces
function figureMesh(c, material) {
  const geo = new THREE.BufferGeometry(), n = c.nf * 9, cs = c.alpha ? 4 : 3;
  geo.setAttribute('position', new THREE.BufferAttribute(new Float32Array(n), 3));
  geo.setAttribute('normal', new THREE.BufferAttribute(new Float32Array(n), 3));
  geo.setAttribute('color', new THREE.BufferAttribute(new Float32Array(c.nf * 3 * cs), cs));
  return new THREE.Mesh(geo, material);
}
function prepare(fig, c) {
  Object.assign(fig, { c, P: new Float32Array(c.base.length), VN: new Float32Array(c.base.length), fn: new Float32Array(c.nf * 3),
    depth: new Float32Array(c.nf), order: new Int32Array(c.nf), buckets: [...Array(12)].map(() => []) });
}
// the game's face order: priorities 0-9 in turn, far to near; 10 and 11 slot in by depth before groups 0, 3, 5.
// Writes the posed faces into fig.mesh in that order; returns how many faces were written.
function paint(fig, camera, hideHands) {
  const c = fig.c, P = fig.P, VN = fig.VN, F = c.faces, fn = fig.fn, d = fig.depth, B = fig.buckets, order = fig.order;
  const kx = c.sc?.xz || 1, ky = c.sc?.y || 1;
  const X = (v) => P[3 * v] * kx, Y = (v) => -P[3 * v + 1] * ky, Z = (v) => -P[3 * v + 2] * kx;
  VN.fill(0);
  for (let f = 0; f < c.nf; f++) {
    const a = F[3 * f], b = F[3 * f + 1], e = F[3 * f + 2];
    const ux = X(b) - X(a), uy = Y(b) - Y(a), uz = Z(b) - Z(a), vx = X(e) - X(a), vy = Y(e) - Y(a), vz = Z(e) - Z(a);
    let nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx; const l = Math.hypot(nx, ny, nz) || 1;
    fn[3 * f] = nx / l; fn[3 * f + 1] = ny / l; fn[3 * f + 2] = nz / l;
    if (!c.flat[f]) for (const v of [a, b, e]) { VN[3 * v] += fn[3 * f]; VN[3 * v + 1] += fn[3 * f + 1]; VN[3 * v + 2] += fn[3 * f + 2]; }
  }
  for (const b of B) b.length = 0;
  // depth as the camera sees it: the turn (mesh rotation) and the camera's own position count, as in the game,
  // which sorts after turning the model. Sorting in the model's own space put side-on parts (shoulder pads,
  // capes) in the wrong order whenever the character turned.
  camera.updateMatrixWorld();
  const th = fig.mesh.rotation.y, cs = Math.cos(th), sn = Math.sin(th), mp = fig.mesh.position;
  const cp = camera.position, cd = camera.getWorldDirection(fig._dir ||= new THREE.Vector3());
  const VD = fig._vd && fig._vd.length >= c.nv ? fig._vd : (fig._vd = new Float32Array(c.nv));
  for (let v = 0; v < c.nv; v++) {
    const x = X(v), z = Z(v), wx = x * cs + z * sn + mp.x, wz = -x * sn + z * cs + mp.z;
    VD[v] = (wx - cp.x) * cd.x + (Y(v) + mp.y - cp.y) * cd.y + (wz - cp.z) * cd.z;
  }
  for (let f = 0; f < c.nf; f++) {
    if (hideHands && c.hand[f]) continue;                       // weapon and shield go away during emotes
    d[f] = (VD[F[3 * f]] + VD[F[3 * f + 1]] + VD[F[3 * f + 2]]) / 3;
    B[c.pri[f]].push(f);
  }
  for (const b of B) b.sort((p, q) => d[q] - d[p]);
  const avg = (...gs) => { let n = 0, t = 0; for (const g of gs) for (const f of B[g]) { t += d[f]; n++; } return n ? t / n : 0; };
  const a12 = avg(1, 2), a34 = avg(3, 4), a68 = avg(6, 8), tail = B[10].concat(B[11]);
  let ti = 0, k = 0; const nextD = () => (ti < tail.length ? d[tail[ti]] : -1e9);
  for (let p = 0; p < 10; p++) {
    const lim = p === 0 ? a12 : p === 3 ? a34 : p === 5 ? a68 : null;
    if (lim != null) while (nextD() > lim) order[k++] = tail[ti++];
    for (const f of B[p]) order[k++] = f;
  }
  while (ti < tail.length) order[k++] = tail[ti++];
  const geo = fig.mesh.geometry, pos = geo.attributes.position.array, nor = geo.attributes.normal.array, col = geo.attributes.color.array;
  const cw = c.alpha ? 4 : 3;
  for (let i = 0; i < k; i++) {
    const f = order[i];
    for (let j = 0; j < 3; j++) {
      const v = F[3 * f + j], q = 9 * i + 3 * j, w = cw * (3 * i + j);
      pos[q] = X(v); pos[q + 1] = Y(v); pos[q + 2] = Z(v);
      let nx = fn[3 * f], ny = fn[3 * f + 1], nz = fn[3 * f + 2];
      if (!c.flat[f]) {
        // smooth normal, unless this corner's average points away from the face: two-sided cloth (banners, capes)
        // shares corners between its front and back faces, their normals cancel and the leftover lights it black
        const l = Math.hypot(VN[3 * v], VN[3 * v + 1], VN[3 * v + 2]);
        if (l > 1e-6) { const sx = VN[3 * v] / l, sy = VN[3 * v + 1] / l, sz = VN[3 * v + 2] / l;
          if (sx * nx + sy * ny + sz * nz > 0.25) { nx = sx; ny = sy; nz = sz; } }
      }
      nor[q] = nx; nor[q + 1] = ny; nor[q + 2] = nz;
      col[w] = c.cols[3 * f]; col[w + 1] = c.cols[3 * f + 1]; col[w + 2] = c.cols[3 * f + 2];
      if (cw === 4) col[w + 3] = 1 - c.alpha[f] / 255;
    }
  }
  geo.setDrawRange(0, k * 3);
  geo.attributes.position.needsUpdate = true; geo.attributes.normal.needsUpdate = true; geo.attributes.color.needsUpdate = true;
  geo.computeBoundingSphere();
  return k;
}

/** A canvas showing one character. opts: width, height, turn (slow left-right turn), camY, camZ, aimY, fov,
 *  petAt: { x, y, z, turn } where the look's pet sits (the stage puts it on the podium's top) */
export class CharView {
  static async create(canvas, opts = {}) { const v = new CharView(canvas, opts); v.anims = (await loadAssets()).anims; return v; }
  constructor(canvas, opts) {
    this.opts = { width: 300, height: 430, turn: false, camY: 112, camZ: 600, aimY: 112, fov: 24, ...opts };
    const { width, height } = this.opts;
    this.renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true, preserveDrawingBuffer: !!this.opts.preserve });
    this.renderer.setPixelRatio(Math.min(2, devicePixelRatio || 1) * 1.5);
    this.renderer.setSize(width, height, false);
    this.scene = new THREE.Scene();
    this.scene.add(new THREE.HemisphereLight(0xdfe6ff, 0x3a3550, 1.5));
    const sun = new THREE.DirectionalLight(0xffffff, 2.2); sun.position.set(-0.4, 1.0, 1.3); this.scene.add(sun);
    const rim = new THREE.DirectionalLight(0x8fb0ff, 1.2); rim.position.set(0.6, 0.8, -1); this.scene.add(rim);
    this.camera = new THREE.PerspectiveCamera(this.opts.fov, width / height, 10, 5000);
    this.camera.position.set(0, this.opts.camY, this.opts.camZ); this.camera.lookAt(0, this.opts.aimY, 0);
    this.applyFrame();
    // no depth test inside the character: the game draws faces in its own order (painter's), so decals and
    // overlapping pieces (shirt details, amulets over armour) come out right
    this.material = new THREE.MeshLambertMaterial({ vertexColors: true, side: THREE.FrontSide, depthTest: false, depthWrite: true });
    this.c = null; this.alive = true;
    this.pet = null; this.fx = null;          // extras: { key, c, P, mesh, seq, ... } drawn after the character
    if (!this.opts.still) requestAnimationFrame((t) => this.tick(t));
  }
  async set(look) {
    this.extent = null; this._measure = 40;
    const c = await buildCharacter(look);
    if (this.mesh) { this.scene.remove(this.mesh); this.mesh.geometry.dispose(); }
    this.mesh = figureMesh(c, this.material); this.mesh.renderOrder = 0; this.mesh.position.z = this.opts.charZ || 0; this.scene.add(this.mesh);
    prepare(this, c);
    // the weapon's stance (two-handed swords, banners, staves...: stances.json from export_stances.mjs) is the idle pose; an NPC has its own
    const was = this.idleSeq;
    this.idleSeq = c.idle || (await loadAssets()).stances?.[look.equipped?.[3]] || 808;
    if (!this.anims?.[this.idleSeq]) this.idleSeq = 808;
    if (this.seq == null || this.seq === was) this.play(this.idleSeq, null, true);
    if (this.opts.petAt) await this.setPet(look.pet || null);
  }
  /** The look's pet (a key of models/npcs.json without 'pet_', e.g. 'beaver'), sitting at opts.petAt with its idle animation */
  async setPet(key) {
    if ((this.pet?.key || null) === key) return;
    if (this.pet) { this.scene.remove(this.pet.mesh); this.pet.mesh.geometry.dispose(); this.pet = null; }
    const A = await loadAssets();
    if (!key || !A.npcs['pet_' + key]) return;
    const c = await buildCharacter({ npc: 'pet_' + key }), at = this.opts.petAt || { x: 60, y: 0, z: 30 };
    // transparent (at full opacity) so it's drawn after the podium's glass counter, which is transparent too and would cover it
    this._petMat ||= new THREE.MeshLambertMaterial({ vertexColors: true, side: THREE.FrontSide, depthTest: false, depthWrite: true, transparent: true, opacity: 1 });
    const fig = { key, anims: this.anims };
    fig.mesh = figureMesh(c, this._petMat); fig.mesh.renderOrder = 2; fig.mesh.position.set(at.x, at.y, at.z); fig.mesh.rotation.y = at.turn ?? -0.35;
    prepare(fig, c); fig.idleSeq = this.anims[c.idle] ? c.idle : null;
    // its size at rest: a model that sits off the ground (the Heron's) is stood on the surface, and with at.maxH / at.maxW
    // big pets (Rock golem, Rift guardian, the Heron's wings) shrink to fit beside you; small ones keep the game's size
    if (fig.idleSeq) pose(c, this.anims[fig.idleSeq], 0, 0, 0, fig.P); else fig.P.set(c.base);
    let lo = 1e9, hi = -1e9, wide = 0;
    for (let i = 0; i < fig.P.length; i += 3) {
      const y = -fig.P[i + 1] * (c.sc?.y || 1); if (y < lo) lo = y; if (y > hi) hi = y;
      wide = Math.max(wide, Math.abs(fig.P[i]) * (c.sc?.xz || 1), Math.abs(fig.P[i + 2]) * (c.sc?.xz || 1));
    }
    // at.fit (the podiums): every pet is sized into the same box, so a Phoenix and a Heron read as the same kind of thing
    const kH = at.maxH ? at.maxH / Math.max(1, hi - lo) : 1, kW = at.maxW ? at.maxW / Math.max(1, 2 * wide) : 1;
    const k = at.fit ? Math.min(kH, kW) : Math.min(1, kH, kW);
    c.sc = { xz: (c.sc?.xz || 1) * k, y: (c.sc?.y || 1) * k };
    fig.mesh.position.y = at.y - lo * k + (key === 'heron' ? (at.fit ? 4 : 16) : 0);   // the Heron follower flies (wings out), so it hovers
    if (fig.idleSeq) startSeq(fig, fig.idleSeq, null, true);
    this.pet = fig; this.scene.add(fig.mesh);
  }
  /** The game's level-up fireworks around the character: kind 'levelup' | '99' | 'max'. Resolves when they finish. */
  async burst(kind = 'levelup') {
    const A = await loadAssets(), key = 'fx_' + kind;
    if (!A.npcs[key]) return;
    const c = await buildCharacter({ npc: key });
    if (this.fx) { this.scene.remove(this.fx.mesh); this.fx.mesh.geometry.dispose(); }
    this._fxMat ||= new THREE.MeshLambertMaterial({ vertexColors: true, transparent: true, side: THREE.DoubleSide, depthTest: false, depthWrite: false });
    const fig = { key, anims: this.anims };
    fig.mesh = figureMesh(c, this._fxMat); fig.mesh.renderOrder = 3; fig.mesh.position.z = this.opts.charZ || 0;
    prepare(fig, c); this.fx = fig; this.scene.add(fig.mesh);
    return new Promise((done) => startSeq(fig, c.idle, () => {
      if (this.fx === fig) { this.scene.remove(fig.mesh); fig.mesh.geometry.dispose(); this.fx = null; }
      done();
    }, false));
  }
  resize(width, height) {
    if (width < 2 || height < 2 || (width === this.opts.width && height === this.opts.height)) return;
    Object.assign(this.opts, { width, height });
    this.renderer.setSize(width, height, false);
    this.camera.aspect = width / height; this.camera.updateProjectionMatrix();
    this.applyFrame();
  }
  // opts.frame(width, height) -> { fov, camY, camZ, aimY }: a camera worked out from the canvas size (the stage's podiums)
  applyFrame() {
    if (!this.opts.frame) return;
    const f = this.opts.frame(this.opts.width, this.opts.height, this.extent);
    this.camera.fov = f.fov; this.camera.position.set(0, f.camY, f.camZ); this.camera.lookAt(0, f.aimY, 0); this.camera.updateProjectionMatrix();
  }
  /** Something else in the character's scene (the stage's podium); opts.charZ moves the character back behind it */
  add(obj) { this.scene.add(obj); }
  // Idle loops start at a random point and run at each character's own pace (0.88-1.12x), so a row of characters
  // never breathes in step (Jeff, Dec 6). Emotes play from the start at the game's speed.
  play(seq, done, loop = false) {   // an animation we don't have keeps the idle going (an unknown one froze the whole view, pet too)
    if (!this.anims?.[seq]) { done?.(); return; }
    startSeq(this, seq, done, loop); }
  destroy() { this.alive = false; this.renderer.dispose(); }
  tick(now) {
    if (!this.alive) return;
    requestAnimationFrame((t) => this.tick(t));
    if (!this.c) return;
    const moved = advance(this, now);
    if (this.opts.turn) this.mesh.rotation.y = Math.sin(now / 1800 + (this.phase || 0)) * 0.9;     // the appearance screen's slow turn
    for (const x of [this.pet, this.fx]) if (x && advance(x, now)) paint(x, this.camera, false);   // the pet keeps going whatever the character does
    if (!moved) { this.renderer.render(this.scene, this.camera); return; }
    if (this.fx && this.opts.turn) this.fx.mesh.rotation.y = this.mesh.rotation.y;
    this.draw(this.seq !== (this.idleSeq || 808));
  }
  draw(hideHands) {
    const k = paint(this, this.camera, hideHands);
    // how tall the look is (a banner or a staff reaches well above the head): measured over the first frames after
    // set(), so a camera that frames by it (the store's try-on) can back off to fit the whole thing
    if (this._measure > 0) {
      this._measure--;
      const pos = this.mesh.geometry.attributes.position.array;
      let lo = 1e9, hi = -1e9; for (let i = 1; i < k * 9; i += 3) { const y = pos[i]; if (y < lo) lo = y; if (y > hi) hi = y; }
      const e = this.extent;
      if (!e || hi > e.top + 4 || lo < e.bottom - 4) { this.extent = { top: Math.max(hi, e?.top ?? -1e9), bottom: Math.min(lo, e?.bottom ?? 1e9) }; this.applyFrame(); }
    }
    this.renderer.render(this.scene, this.camera);
  }
}

/** Still pictures of looks for the Makeover's tiles: the idle pose's first frame, turned three-quarters like the game's
 *  tiles. Every picture in a set shares one camera (fitted round all their shapes) so the styles keep the same scale. */
export class Snapper {
  static async create(w = 96, h = 72) {
    const s = new Snapper();
    s.view = await CharView.create(document.createElement('canvas'), { width: w, height: h, still: true, preserve: true, fov: 20 });
    return s;
  }
  // the space a look takes up, as a sphere (so the turn doesn't matter)
  async sphere(looks) {
    const A = await loadAssets(), lo = [1e9, 1e9, 1e9], hi = [-1e9, -1e9, -1e9];
    for (const look of looks) {
      const c = await buildCharacter(look), P = new Float32Array(c.base.length);
      pose(c, A.anims[808], 0, 0, 0, P);
      for (let i = 0; i < c.nv; i++) {
        const q = [P[3 * i], -P[3 * i + 1], -P[3 * i + 2]];
        for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], q[k]); hi[k] = Math.max(hi[k], q[k]); }
      }
    }
    const c = lo.map((v, k) => (v + hi[k]) / 2);
    return { c, r: Math.max(8, Math.hypot(hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]) / 2) };
  }
  async shot(look, sph, rot = -0.6) {
    const v = this.view;
    await v.set(look);
    pose(v.c, v.anims[808], 0, 0, 0, v.P);
    v.mesh.rotation.y = rot;
    const [x, y, z] = sph.c, cx = x * Math.cos(rot) + z * Math.sin(rot), cz = -x * Math.sin(rot) + z * Math.cos(rot);
    const d = (sph.r / Math.sin((v.opts.fov / 2) * Math.PI / 180)) * 0.92;
    v.camera.position.set(cx, y + d * 0.18, cz + d); v.camera.lookAt(cx, y, cz);
    v.draw(false);
    return v.renderer.domElement.toDataURL();
  }
}

/** A head-and-shoulders still of a player's saved character (the player and spectator pages' podiums), as a data URL;
 *  null when they haven't made one. One shared still renderer. */
let bustSnap = null;
export async function portrait(sb, userId) {
  const { data } = await sb.from('characters').select('*').eq('user_id', userId).maybeSingle();
  if (!data) return null;
  bustSnap ||= Snapper.create(80, 80);
  const snap = await bustSnap, look = await lookFromRow(sb, data);
  return snap.shot(look, { c: [0, 184, 0], r: 32 }, -0.3);   // the head, filling the frame
}

/** The Makeover's categories: the game's own style names, each with its male and female kit
 *  [{ key, name, part, color, rows: [[name, maleKit, femaleKit]] }] */
export const loadMakeover = () => json('makeover');

/** A saved characters row -> what CharView.set() needs (item ids -> the game items to draw, and what they cover). */
export async function lookFromRow(sb, row) {
  const ids = [...new Set([...Object.values(row.equipped || {}), ...Object.values(row.looks || {})])];
  const { data } = ids.length ? await sb.from('store_items').select('id, draw, hides').in('id', ids) : { data: [] };
  const by = new Map((data || []).map((r) => [r.id, r]));
  const equipped = {}, hides = {};
  for (const [slot, id] of Object.entries(row.equipped || {})) {
    const it = by.get(id); if (!it) continue;
    const v = row.looks?.[id] && by.get(row.looks[id]);
    equipped[slot] = (v || it).draw; hides[slot] = it.hides || [];
  }
  return { body: row.body || 0, kits: row.kits || {}, colors: row.colors || [], equipped, hides, pet: row.pet || null };
}
