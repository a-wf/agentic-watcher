// Agentic Watcher — painted 2.5D pet page (species with 2.5D assets).
// Same native contract as pet3d.js: no network, storage or pointer handling
// (the native panel routes input); the same frozen `window.pet3dNative`
// commands, return values and ready/hit/error/context messages.
import { Renderer, Pet, loadRigs } from './pet25d.js';

const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pet3d;
function post(message) {
  try { if (handler) handler.postMessage(message); } catch (_) { /* native side gone */ }
}

const GEOMETRY_INTERVAL_MS = 33;
const MAX_FRAME_SECONDS = 0.05;
const POSTURES = Object.freeze(['neutral', 'work', 'review', 'plan_test', 'input', 'idle']);
const CUES = Object.freeze(['greet', 'perk', 'look', 'nod', 'wave_bow', 'wave_bounce']);
// Pet3DCue.maxDuration and Pet3DBridgeCommand.pulseLifetime (as in pet3d.js).
const MAX_LIFE_MS = 2000;
const PULSE_LIFE_MS = 800;
const HOP_SECONDS = 0.45;
// Ambient scheduler: sit, then stroll to a random spot, and repeat.
const SIT_SECONDS = [6, 12];
const STROLL_SECONDS = [3, 6];
const ATTENTIVE_TWITCH_SECONDS = 2;

const between = ([a, b]) => a + Math.random() * (b - a);
const glCanvas = document.getElementById('pet');
const state = {
  active: true,
  reducedMotion: window.matchMedia('(prefers-reduced-motion: reduce)').matches,
  held: false,
  contextLost: false,
  disposed: false,
};

let pet = null;
let renderer = null;
const layers = { under: null, over: null };
let clock = 0;
let viewW = 1;
let viewH = 1;
const hitMessage = { type: 'hit', seq: 0, w: 1, h: 1, c: [] };
let lastRender;
let lastGeometryPost;
let rafId = 0;

// 'ambient' (neutral/idle), 'work' (work/review/plan_test) or 'input'.
let posture = 'ambient';
const stroll = { clock: 0, until: between(SIT_SECONDS), walking: false };
let attentiveTwitchAt = 0;
// The click hop (cues and pulses wait for it, like pet3d's `animation.jump`).
let pokeHopAt = -Infinity;
// The cue being shown (its effects and fixed absolute end) and the pulse end.
let cue = null;
let pulseUntil = 0;
let pulseTwitch = false;

function drawable() {
  return pet !== null && !state.disposed && state.active && !document.hidden && !state.contextLost;
}

function hopping() {
  const dt = clock - pokeHopAt;
  return dt >= 0 && dt < HOP_SECONDS;
}

function setPosture(token) {
  const next = token === 'input' ? 'input' : token === 'neutral' || token === 'idle' ? 'ambient' : 'work';
  if (next === posture) return;
  posture = next;
  stroll.clock = 0;
  stroll.until = between(SIT_SECONDS);
  stroll.walking = false;
  attentiveTwitchAt = clock;
}

// Picks the engine mode for the posture; the engine queues mode requests so
// painted transitions always play out. Never strolls under Reduce Motion
// (a stroll then ends); while held the scheduler pauses and a walk stops in place.
function schedule(dt) {
  if (posture === 'ambient' && !state.held && !state.reducedMotion) {
    stroll.clock += dt;
    if (stroll.clock >= stroll.until) {
      stroll.walking = !stroll.walking;
      stroll.clock = 0;
      stroll.until = between(stroll.walking ? STROLL_SECONDS : SIT_SECONDS);
    }
  }
  if (posture !== 'ambient' || state.reducedMotion) stroll.walking = false;
  const mode = posture === 'work' ? 'type' : stroll.walking ? 'walk' : 'idle';
  if (pet.target().mode !== mode) pet.setMode(mode);

  if (posture === 'input' && !cue) {
    pet.pupilTarget = 1.3;
    pet.pupilUntil = clock + 0.25;
    if (!state.reducedMotion && clock >= attentiveTwitchAt) {
      pet.twitch[Math.random() < 0.5 ? -1 : 1] = clock;
      attentiveTwitchAt = clock + ATTENTIVE_TWITCH_SECONDS;
    }
  }
}

// ---- reactions (cues and pulses never outlive their fixed absolute end)

function cancelCue() {
  if (!cue) return;
  const c = cue;
  cue = null;
  if (!pet) return;
  if (c.hop) pet.jumpStart = -9;
  if (c.tilt) pet.tiltStart = -9;
  if (c.ears) pet.twitch = {};
  if (c.blink) { pet.blinkStart = -9; pet.doubleBlink = false; }
  if (c.pupil) pet.pupilUntil = pet.t;
  if (c.hearts.length) pet.hearts = pet.hearts.filter((h) => !c.hearts.includes(h));
}

function clearPulse() {
  pulseUntil = 0;
  if (!pet) return;
  pet.burst = false;
  if (pulseTwitch) pet.twitch = {};
  pulseTwitch = false;
}

function heart() {
  const t = pet.t, r = pet.box();
  const h = { t0: t, x: r.x + r.w * (0.35 + Math.random() * 0.3), y: r.y + r.h * 0.12, s: 0.8 + Math.random() * 0.5 };
  pet.hearts.push(h);
  return h;
}

// Fixed cue choreography on the engine's own gestures. Reduce Motion keeps
// only a blink (and the pupil change of `perk`): no hop, hearts, tilt or ears.
function startCue(token, end) {
  const t = pet.t, calm = state.reducedMotion;
  const c = { until: end, hop: false, tilt: false, ears: false, blink: false, pupil: false, hearts: [] };
  const blink = (double) => { pet.blinkStart = t; pet.doubleBlink = double; c.blink = true; };
  const hop = () => { pet.jumpStart = t; c.hop = true; };
  const tilt = () => { pet.tiltStart = t; c.tilt = true; };
  switch (token) {
    case 'greet':
      if (calm) { blink(false); break; }
      hop();
      c.hearts.push(heart(), heart());
      break;
    case 'perk':
      pet.pupilTarget = 1.4;
      pet.pupilUntil = t + 1.2;
      c.pupil = true;
      if (!calm) { pet.twitch = { '-1': t, 1: t + 0.08 }; c.ears = true; }
      break;
    case 'look':
      if (!calm) tilt();
      blink(true);
      break;
    case 'nod':
      if (calm) blink(false); else tilt();
      break;
    case 'wave_bow':
      if (!calm) tilt();
      blink(false);
      break;
    case 'wave_bounce':
      if (calm) blink(false); else hop();
      break;
    default:
      return false;
  }
  cue = c;
  return true;
}

function expireReactions() {
  const now = Date.now();
  if (cue && !(now < cue.until)) cancelCue();
  if (pulseUntil && !(now < pulseUntil)) clearPulse();
}

// ---- frame loop

function postGeometry() {
  hitMessage.seq = (hitMessage.seq + 1) % 1000000000;
  hitMessage.w = viewW;
  hitMessage.h = viewH;
  pet.hitCircles(hitMessage.c);
  post(hitMessage);
}

function frame(time) {
  rafId = 0;
  if (!drawable()) return;
  rafId = requestAnimationFrame(frame);
  const dt = lastRender === undefined ? 0 : Math.min(MAX_FRAME_SECONDS, Math.max(0, (time - lastRender) / 1000));
  lastRender = Number.isFinite(time) ? time : undefined;
  clock += dt;
  expireReactions();
  schedule(dt);
  pet.update(clock, dt);
  pet.render();
  if (lastGeometryPost === undefined || time - lastGeometryPost >= GEOMETRY_INTERVAL_MS) {
    postGeometry();
    lastGeometryPost = lastRender;
  }
}

let running = false;
function syncRunning() {
  const run = drawable();
  if (run === running) return;
  running = run;
  if (run) {
    lastRender = lastGeometryPost = undefined;
    rafId = requestAnimationFrame(frame);
  } else if (rafId) {
    cancelAnimationFrame(rafId);
    rafId = 0;
  }
}

function resize() {
  viewW = Math.max(1, window.innerWidth);
  viewH = Math.max(1, window.innerHeight);
}
function preventDefault(event) { event.preventDefault(); }
function onContextLost(event) {
  event.preventDefault();
  state.contextLost = true;
  syncRunning();
  post({ type: 'context', state: 'lost' });
}

window.addEventListener('resize', resize);
window.addEventListener('contextmenu', preventDefault);
window.addEventListener('dragstart', preventDefault);
document.addEventListener('visibilitychange', syncRunning);
glCanvas.addEventListener('webglcontextlost', onContextLost);

function dispose() {
  if (state.disposed) return false;
  state.disposed = true;
  syncRunning();
  window.removeEventListener('resize', resize);
  window.removeEventListener('contextmenu', preventDefault);
  window.removeEventListener('dragstart', preventDefault);
  document.removeEventListener('visibilitychange', syncRunning);
  glCanvas.removeEventListener('webglcontextlost', onContextLost);
  release();
}

function release() {
  if (pet) {
    for (const rig of Object.values(pet.rigs)) if (rig.sprite) for (const f of rig.frames) f.close();
    pet.drawn.length = 0;
    pet = null;
  }
  if (renderer) { renderer.dispose(); renderer = null; }
  for (const c of [layers.under, glCanvas, layers.over]) if (c) c.remove();
}

// ---- native bridge (same shape and semantics as pet3d.js)

// Per-command revisions: anything not newer than the last applied is stale.
const revisions = { setPose: 0, playCue: 0, setActivityPulse: 0 };
function fresh(command, rev) {
  if (state.disposed || !Number.isSafeInteger(rev) || rev <= revisions[command]) return false;
  revisions[command] = rev;
  return true;
}

// A timed command's end is fixed once, at receipt, as an absolute time: the
// earlier of its native deadline and receipt + remaining life (capped).
// 0 means expired on the way or malformed: dropped.
function endAtReceipt(remainingMs, deadlineMs, maxMs) {
  if (typeof remainingMs !== 'number' || typeof deadlineMs !== 'number') return 0;
  if (!Number.isFinite(remainingMs) || !Number.isFinite(deadlineMs) || !(remainingMs > 0)) return 0;
  const now = Date.now();
  const end = Math.min(deadlineMs, now + Math.min(remainingMs, maxMs));
  return Number.isFinite(end) && now < end ? end : 0;
}

function setHeld(value) {
  state.held = value === true;
  if (!pet) return;
  pet.halt = state.held;
  if (state.held) {
    // Stop in place; direct input outranks every reaction cue.
    pet.walkBlend = 0;
    pet.targetX = null;
    pet.jumpStart = -9;
    pokeHopAt = -Infinity;
    cancelCue();
    clearPulse();
  }
}

window.pet3dNative = Object.freeze({
  setActive(value) {
    if (state.disposed) return false;
    state.active = value === true;
    syncRunning();
  },
  setReducedMotion(value) {
    if (state.disposed) return false;
    state.reducedMotion = value === true;
    if (pet) pet.calm = state.reducedMotion;
    if (state.reducedMotion) clearPulse();
  },
  setHeld(value) {
    if (state.disposed) return false;
    setHeld(value);
  },
  poke() {
    if (state.disposed) return false;
    if (!drawable() || state.held) return;
    cancelCue();
    clearPulse();
    pet.poke();
    if (!state.reducedMotion) pokeHopAt = pet.t;
  },
  setPose(token, _unused, rev) {
    if (!fresh('setPose', rev) || typeof token !== 'string' || !POSTURES.includes(token)) return false;
    setPosture(token);
    return true;
  },
  playCue(token, remainingMs, rev, deadlineMs) {
    if (!fresh('playCue', rev) || typeof token !== 'string') return false;
    if (token === 'none') { cancelCue(); return true; }
    if (!CUES.includes(token)) return false;
    const end = endAtReceipt(remainingMs, deadlineMs, MAX_LIFE_MS);
    // Never expired, nor over a press, drag or click hop, or while paused.
    if (!(end > 0) || !drawable() || state.held || hopping()) return false;
    cancelCue();
    clearPulse();
    if (!startCue(token, end)) return false;
    // Reached its end while starting: withdrawn before any frame shows it.
    if (!(Date.now() < end)) { cancelCue(); return false; }
    return true;
  },
  setActivityPulse(value, remainingMs, rev, deadlineMs) {
    if (!fresh('setActivityPulse', rev)) return false;
    if (value !== true) { clearPulse(); return true; }
    const end = endAtReceipt(remainingMs, deadlineMs, PULSE_LIFE_MS);
    if (!(end > 0) || !drawable() || state.held || state.reducedMotion || hopping()) return false;
    // A playing cue keeps the stage (as pet3d's pulsePet).
    if (cue) return false;
    clearPulse();
    if (pet.mode === 'type' && !pet.trans) {
      pet.burst = true;
    } else {
      pet.twitch[Math.random() < 0.5 ? -1 : 1] = pet.t;
      pulseTwitch = true;
    }
    pulseUntil = end;
    if (!(Date.now() < end)) { clearPulse(); return false; }
    return true;
  },
  dispose,
});

// Loads and decodes every asset, renders the first frame, then reports ready.
// Any failure is reported as an error (the native side fails closed).
export async function startPaintedPet(species, loadAssets) {
  try {
    layers.under = document.createElement('canvas');
    layers.over = document.createElement('canvas');
    for (const c of [layers.under, layers.over]) c.setAttribute('aria-hidden', 'true');
    glCanvas.before(layers.under);
    glCanvas.after(layers.over);
    const { rigs: rigData, sprites } = await loadAssets();
    if (state.disposed) return release();
    renderer = new Renderer(glCanvas);
    const rigs = await loadRigs(renderer, rigData, sprites);
    if (state.disposed) {
      for (const rig of Object.values(rigs)) if (rig.sprite) for (const f of rig.frames) f.close();
      return release();
    }
    pet = new Pet(renderer, rigs, layers, { pet: species, mode: 'idle' });
    pet.calm = state.reducedMotion;
    setHeld(state.held);
    if (state.contextLost) return;
    resize();
    pet.update(clock, 0);
    pet.render();
    const gl = renderer.gl;
    const attributes = (gl && gl.getContextAttributes()) || {};
    post({
      type: 'ready',
      webgl: 'webgl2',
      alpha: attributes.alpha === true,
      w: viewW,
      h: viewH,
      colliders: Math.max(1, pet.maxColliders()),
    });
    syncRunning();
  } catch (_) {
    post({ type: 'error', message: 'Painted pet failed to load' });
    if (!state.disposed) dispose();
  }
}
