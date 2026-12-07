// Sound: per-person settings, music clues, the Final song (uploaded by the admin), and synthesized sound effects.
// Settings live in this browser only.
import { clipUrl } from './app.js?v=1796621476';

const KEY = 'osrsj-audio-v2';
export const FINAL_SONG = 'site/final-song.mp3';     // storage path the admin page uploads to

export function defaults(where) {
  return {
    master: 0.8,
    clips: { on: true, vol: 1 },       // music clues
    theme: { on: true, vol: 0.7 },     // Final song
    sfx: { on: true, vol: 0.6 },       // game sounds: buzzers, right/wrong, Daily Double…
    ui: { on: true, vol: 0.35 },       // button clicks
    // contestants normally hear the big board through the Discord stream, so music stays off on their own device by default
    local: where !== 'player',
  };
}

function load(where) {
  const d = defaults(where);
  try {
    const s = JSON.parse(localStorage.getItem(KEY + '-' + where) || 'null');
    if (s) return { ...d, ...s, clips: { ...d.clips, ...s.clips }, theme: { ...d.theme, ...s.theme }, sfx: { ...d.sfx, ...s.sfx }, ui: { ...d.ui, ...s.ui } };
  } catch (e) { /* storage unavailable: defaults */ }
  return d;
}

// Each effect: list of [frequency Hz, start s, length s, wave, gain]
const FX = {
  click:   [[1800, 0, 0.03, 'square', 0.05]],
  tick:    [[1320, 0, .035, 'square', .07]],
  levelUp: [[523, 0, .12, 'triangle', .2], [659, .12, .12, 'triangle', .2], [784, .24, .12, 'triangle', .2], [1047, .36, .45, 'triangle', .22], [784, .36, .45, 'sine', .1]],
  landed:  [[523, 0, .09, 'triangle', .2], [784, .08, .09, 'triangle', .2], [1047, .16, .35, 'triangle', .22]],
  join:    [[523, 0, .09, 'triangle', .2], [659, .08, .09, 'triangle', .2], [784, .16, .16, 'triangle', .2]],
  pick:    [[740, 0, .07, 'square', .08], [988, .06, .12, 'square', .08]],
  dd:      [[392, 0, .08, 'square', .1], [494, .07, .08, 'square', .1], [587, .14, .08, 'square', .1], [784, .21, .08, 'square', .1],
            [587, .32, .6, 'triangle', .18], [784, .32, .6, 'triangle', .18], [988, .32, .6, 'triangle', .18]],
  open:    [[880, 0, .08, 'triangle', .18], [1320, .07, .12, 'triangle', .18]],
  press:   [[180, 0, .07, 'square', .12]],
  lockout: [[110, 0, .18, 'sawtooth', .08]],
  buzzIn:  [[660, 0, .35, 'sine', .18], [990, 0, .35, 'sine', .14], [1320, 0, .35, 'sine', .1]],
  right:   [[784, 0, .1, 'triangle', .2], [988, .09, .1, 'triangle', .2], [1175, .18, .28, 'triangle', .22]],
  wrong:   [[311, 0, .16, 'square', .09], [233, .15, .3, 'square', .09]],
  timeUp:  [[220, 0, .3, 'square', .08], [196, .25, .4, 'square', .08]],
  wager:   [[1568, 0, .06, 'triangle', .14], [2093, .05, .12, 'triangle', .12]],
  locked:  [[196, 0, .9, 'sine', .2], [294, 0, .9, 'sine', .12], [392, 0, .9, 'sine', .08]],
  roundEnd:[[784, 0, .14, 'triangle', .18], [659, .13, .14, 'triangle', .18], [523, .26, .3, 'triangle', .2]],
  gameOver:[[523, 0, .12, 'square', .1], [659, .12, .12, 'square', .1], [784, .24, .12, 'square', .1], [1047, .36, .5, 'triangle', .2],
            [784, .36, .5, 'triangle', .12], [659, .36, .5, 'triangle', .1]],
  reveal:  [[1047, 0, .08, 'sine', .12], [1319, .07, .2, 'sine', .12]],
};

// Recorded effects: play this file in place of the synth version (synth stays as the fallback).
// The game's own sound effects (sounds/osrs/, rendered from the OSRS cache by tools/sfx/synth.py in the data repo);
// anything not listed falls back to the synthesized FX above.
const OSRS = { click: 'click', press: 'press', open: 'open', buzzIn: 'buzzin', right: 'right', wrong: 'wrong', timeUp: 'timeup', lockout: 'lockout',
  wager: 'wager', pick: 'pick', reveal: 'reveal', join: 'join', chop: 'chop', mine: 'mine', coins: 'right', treeFall: 'treefall' };
const FILES = { dd: 'sounds/daily-double.mp3', ...Object.fromEntries(Object.entries(OSRS).map(([k, f]) => [k, `sounds/osrs/${f}.mp3`])) };

export function createAudio(where) {
  let s = load(where);
  let ctx = null, clip = null, song = null, pendingSong = null;
  const buffers = {};
  function loadFiles() {
    for (const [name, url] of Object.entries(FILES)) {
      if (buffers[name] !== undefined) continue;
      buffers[name] = null;
      fetch(url).then((r) => r.arrayBuffer()).then((b) => ctx.decodeAudioData(b)).then((buf) => { buffers[name] = buf; }).catch(() => {});
    }
  }
  const on = (ch) => s[ch].on && s.master > 0;
  const vol = (ch) => s.master * s[ch].vol;
  const musicVol = (ch) => (s.local && on(ch) ? vol(ch) : 0);

  function unlock() {
    try { ctx = ctx || new (window.AudioContext || window.webkitAudioContext)(); if (ctx.state === 'suspended') ctx.resume(); loadFiles(); } catch (e) {}
    // The browser refused the Final song before anyone clicked: start it now, at the point it should have reached.
    if (pendingSong) { const p = pendingSong; pendingSong = null; api.startSong(p.offsetMs + (performance.now() - p.at)); }
    api.onUnlock?.();
  }
  window.addEventListener('pointerdown', unlock, { passive: true });
  window.addEventListener('keydown', unlock, { passive: true });
  // a soft click on every button press
  document.addEventListener('click', (e) => { if (e.target.closest('button, summary, a.btn, [role=tab]')) api.fx('click'); }, true);

  const api = {
    get settings() { return s; },
    /** true once this page may play sound (the browser needs one click or key press first) */
    get unlocked() { return !!ctx && ctx.state === 'running'; },
    set(patch) {
      s = { ...s, ...patch };
      try { localStorage.setItem(KEY + '-' + where, JSON.stringify(s)); } catch (e) {}
      if (clip) clip.volume = musicVol('clips'); if (song) song.volume = musicVol('theme');
    },
    fx(name) {
      const ch = name === 'click' ? 'ui' : 'sfx';
      if (!on(ch) || !ctx) return;
      const v = vol(ch), t0 = ctx.currentTime + 0.005;
      if (buffers[name]) {
        const src = ctx.createBufferSource(), a = ctx.createGain();
        src.buffer = buffers[name]; a.gain.value = v;
        src.connect(a).connect(ctx.destination); src.start(t0);
        return;
      }
      for (const [f, at, len, wave, g] of FX[name] || []) {
        const o = ctx.createOscillator(), a = ctx.createGain();
        o.type = wave; o.frequency.value = f;
        a.gain.setValueAtTime(0.0001, t0 + at);
        a.gain.exponentialRampToValueAtTime(Math.max(0.0002, g * v), t0 + at + 0.008);
        a.gain.exponentialRampToValueAtTime(0.0001, t0 + at + len);
        o.connect(a).connect(ctx.destination); o.start(t0 + at); o.stop(t0 + at + len + 0.05);
      }
    },
    playClip(url) {
      api.stopClip();
      if (!musicVol('clips')) return;
      clip = new Audio(url); clip.volume = musicVol('clips');
      clip.play().catch(() => api.onBlocked?.());
    },
    stopClip() { if (clip) { clip.pause(); clip = null; } },
    /** A level-up: the game's fireworks sound and the skill's jingle (sounds/jingles, from the OSRS wiki), on the game
     *  sounds channel. Skipped while a music clue is playing, so it never talks over a clue. */
    async levelUp(name) {
      if (!on('sfx') || !ctx || (clip && !clip.paused)) return;
      const load = async (n) => (buffers['j:' + n] ||= await fetch(`sounds/jingles/${n}.mp3`).then((r) => r.arrayBuffer()).then((b) => ctx.decodeAudioData(b)).catch(() => null));
      const [fw, jg] = await Promise.all([load('fireworks'), load(name)]);
      const t0 = ctx.currentTime + 0.02, v = vol('sfx');
      for (const [buf, g] of [[fw, 0.8], [jg, 0.9]]) {
        if (!buf) continue;
        const src = ctx.createBufferSource(), a = ctx.createGain();
        src.buffer = buf; a.gain.value = v * g; src.connect(a).connect(ctx.destination); src.start(t0);
      }
    },
    startSong(offsetMs = 0) {
      api.stopSong();
      if (!musicVol('theme')) return;
      song = new Audio(clipUrl(FINAL_SONG) + '?v=' + Math.floor(Date.now() / 600000)); // refreshes within 10 minutes of a new upload
      song.volume = musicVol('theme');
      song.addEventListener('error', () => { song = null; }); // no song uploaded yet: stay silent
      if (offsetMs >= 30000) { song = null; return; }
      if (offsetMs > 300) song.addEventListener('loadedmetadata', () => { try { song.currentTime = offsetMs / 1000; } catch (e) {} }, { once: true });
      const started = performance.now(), el = song;
      song.play().catch((err) => {
        if (song !== el) return;
        song = null;
        if (err?.name === 'NotAllowedError') { pendingSong = { offsetMs, at: started }; api.onBlocked?.(); }
      });
    },
    stopSong() { pendingSong = null; if (song) { song.pause(); song = null; } },
    onBlocked: null,
    onUnlock: null,
  };
  return api;
}

/** Collapsible settings panel. where: 'player' | 'board' | 'spectator' | 'host' | 'daily' */
export function mountPanel(el, audio, where) {
  const s = audio.settings;
  const row = (key, label) => `<div class="row" style="gap:10px">
      <label class="row" style="gap:8px;min-width:200px"><input type="checkbox" data-on="${key}" ${s[key].on ? 'checked' : ''} style="width:20px;height:20px">${label}</label>
      <input type="range" min="0" max="1" step="0.05" value="${s[key].vol}" data-vol="${key}" aria-label="${label} volume" style="flex:1;min-width:120px"></div>`;
  const music = where === 'host' ? '' : `
      <label class="row" style="gap:8px"><input type="checkbox" id="snd-local" ${s.local ? 'checked' : ''} style="width:20px;height:20px">Play music clues and the Final song on this device</label>
      <p class="muted" style="margin:0;font-size:14px">${where === 'board' ? 'This is the big board: keep it on so your Discord stream carries the music.'
        : where === 'player' ? 'Leave it off if you\'re listening to the host\'s Discord stream, or you\'ll hear the music twice.'
        : where === 'daily' ? 'The Final song plays while you answer the Final.' : 'Turn it on if you\'re watching here instead of on the Discord stream.'}</p>
      ${row('clips', 'Music clues')}${row('theme', 'Final song')}`;
  el.innerHTML = `<details class="panel" style="padding:12px 16px"><summary style="cursor:pointer;font-weight:700;min-height:28px">Sound settings</summary>
    <div class="stack" style="margin-top:12px">
      <div class="row" style="gap:10px"><label for="snd-master" style="min-width:200px">Master volume</label>
        <input id="snd-master" type="range" min="0" max="1" step="0.05" value="${s.master}" style="flex:1;min-width:120px"></div>
      ${music}${row('sfx', 'Game sounds')}${row('ui', 'Button clicks')}
      <div><button class="btn ghost sm" id="snd-test" type="button">Test sound</button></div>
    </div></details>`;
  el.querySelector('#snd-local')?.addEventListener('change', (e) => audio.set({ local: e.target.checked }));
  el.querySelector('#snd-master').addEventListener('input', (e) => audio.set({ master: +e.target.value }));
  el.querySelectorAll('[data-on]').forEach((c) => c.addEventListener('change', () =>
    audio.set({ [c.dataset.on]: { ...audio.settings[c.dataset.on], on: c.checked } })));
  el.querySelectorAll('[data-vol]').forEach((r) => r.addEventListener('input', () =>
    audio.set({ [r.dataset.vol]: { ...audio.settings[r.dataset.vol], vol: +r.value } })));
  el.querySelector('#snd-test').addEventListener('click', () => setTimeout(() => audio.fx('right'), 80));
}
