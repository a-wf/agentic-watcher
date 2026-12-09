// Agentic Watcher — experimental local procedural 3D pet.
// No network, storage or pointer handling: the native panel routes input.
// Reactions arrive only as fixed tokens (setPose / playCue) and a boolean
// (setActivityPulse), each with a revision; a cue and a pulse on also carry
// their remaining life and absolute native deadline (numbers only), get one
// fixed end at receipt and never outlive it. Nothing is sent back except the existing
// ready/hit/error messages and each call's own true/false result.
import * as THREE from './vendor/three.module.js';
import {
  createPetRig, disposePetRig, createPetAnimation, advancePet, pokePet, applyPetPose,
  createPetCamera, resizePetCamera, createHitProjector,
  setPetPosture, playPetCue, cancelPetCue, clearPetCueGlow, pulsePet, clearPetPulse, MAX_CUE_SECONDS,
} from './pet3d-rigs.js';

const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.pet3d;
function post(message) {
  try { if (handler) handler.postMessage(message); } catch (_) { /* native side gone */ }
}

const GEOMETRY_INTERVAL_MS = 33;
const canvas = document.getElementById('pet');
const state = {
  active: true,
  reducedMotion: window.matchMedia('(prefers-reduced-motion: reduce)').matches,
  held: false,
  contextLost: false,
  disposed: false,
};

// This immutable document-start token comes from the native enum. The rig
// module also checks it against its fixed set; no dynamic resource paths.
const rig = createPetRig(window.pet3dSpecies);
let renderer;
try {
  renderer = new THREE.WebGLRenderer({
    canvas,
    alpha: true,               // clear alpha 0: transparent where nothing is drawn
    premultipliedAlpha: true,  // matches Core Animation compositing of the web layer
    antialias: true,
    powerPreference: 'low-power',
    preserveDrawingBuffer: false,
  });
} catch (error) {
  disposePetRig(rig);
  post({ type: 'error', message: 'WebGL renderer unavailable' });
  throw error;
}
renderer.setClearColor(0x000000, 0);
renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
// Hue-preserving tone mapping keeps the soft coat colours and bright
// catch-lights from clipping (alpha is unaffected).
renderer.toneMapping = THREE.NeutralToneMapping;
renderer.toneMappingExposure = 1.05;

const camera = createPetCamera();
const scene = new THREE.Scene();
// Warm key from the upper front, cool rim from behind for a soft edge
// highlight that separates the silhouette from any desktop, gentle fill.
scene.add(rig.root, new THREE.HemisphereLight(0xfff1df, 0x4a4250, 1.5));
const keyLight = new THREE.DirectionalLight(0xfff0dc, 2.6);
keyLight.position.set(2.5, 4, 3.5);
const rimLight = new THREE.DirectionalLight(0xc8dcff, 2.2);
rimLight.position.set(-3, 2.5, -4);
const fillLight = new THREE.DirectionalLight(0xffe4cc, 0.6);
fillLight.position.set(-3, 0.5, 3);
scene.add(keyLight, rimLight, fillLight);
const animation = createPetAnimation(rig);
const projectHit = createHitProjector();

let viewW = 1;
let viewH = 1;
const hitMessage = { type: 'hit', seq: 0, w: 1, h: 1, c: null };
let lastRender;
let lastGeometryPost;

function drawable() {
  return !state.disposed && state.active && !document.hidden && !state.contextLost;
}

function frame(time) {
  if (!drawable()) return;
  const dt = lastRender === undefined ? 0 : (time - lastRender) / 1000;
  lastRender = Number.isFinite(time) ? time : undefined;
  expireReactions();
  applyPetPose(rig, advancePet(rig, animation, dt, state.reducedMotion, state.held));
  renderer.render(scene, camera);
  if (lastGeometryPost === undefined || time - lastGeometryPost >= GEOMETRY_INTERVAL_MS) {
    hitMessage.seq = (hitMessage.seq + 1) % 1000000000;
    hitMessage.w = viewW;
    hitMessage.h = viewH;
    hitMessage.c = projectHit(rig, camera, viewW, viewH);
    post(hitMessage);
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
    renderer.setAnimationLoop(frame);
  } else {
    renderer.setAnimationLoop(null);
  }
}

function resize() {
  viewW = Math.max(1, window.innerWidth);
  viewH = Math.max(1, window.innerHeight);
  renderer.setSize(viewW, viewH, false);
  resizePetCamera(camera, viewW, viewH);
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
canvas.addEventListener('webglcontextlost', onContextLost);

function dispose() {
  if (state.disposed) return;
  state.disposed = true;
  syncRunning();
  window.removeEventListener('resize', resize);
  window.removeEventListener('contextmenu', preventDefault);
  window.removeEventListener('dragstart', preventDefault);
  document.removeEventListener('visibilitychange', syncRunning);
  canvas.removeEventListener('webglcontextlost', onContextLost);
  disposePetRig(rig);
  scene.clear();
  renderer.dispose();
  renderer.forceContextLoss();
  canvas.remove();
}

// Per-command revisions: anything not newer than the last applied is stale.
const revisions = { setPose: 0, playCue: 0, setActivityPulse: 0 };
function fresh(command, rev) {
  if (state.disposed || !Number.isSafeInteger(rev) || rev <= revisions[command]) return false;
  revisions[command] = rev;
  return true;
}

// A timed command (a cue, a pulse on) carries the life native had left at
// the actual send (ms) and its absolute native deadline on the shared wall
// clock (ms since 1970). Its end is fixed ONCE, at receipt, as an absolute
// time: the earlier of that deadline and receipt + remaining life (never
// more than `maxMs`), so time spent in transit is never added back. Every
// later check and timer uses that same end, so a stalled page thread,
// a slow start or a later frame can only shorten what is shown, never
// extend or restart it. 0 means expired on the way or malformed: dropped.
const MAX_LIFE_MS = MAX_CUE_SECONDS * 1000;
// Fixed life of one keyboard pulse (PULSE_SECONDS; Pet3DBridgeCommand.pulseLifetime).
const PULSE_LIFE_MS = 800;
function endAtReceipt(remainingMs, deadlineMs, maxMs) {
  if (typeof remainingMs !== 'number' || typeof deadlineMs !== 'number') return 0;
  if (!Number.isFinite(remainingMs) || !Number.isFinite(deadlineMs) || !(remainingMs > 0)) return 0;
  const now = Date.now();
  const end = Math.min(deadlineMs, now + Math.min(remainingMs, maxMs));
  return Number.isFinite(end) && now < end ? end : 0;
}
// Absolute end of the shown pulse (the cue keeps its own on `cue.until`).
let pulseUntil = 0;
// Absolute end of a Reduce Motion cue glow (`animation.cueFlash`).
let cueGlowUntil = 0;
// Frame time can run slower than real time (throttled or clamped frames), so
// each timed reaction also ends at its absolute deadline.
function expireReactions() {
  const now = Date.now();
  const cue = animation.cue;
  if (cue && !(now < cue.until)) cancelPetCue(animation);
  // Checked before the pose is advanced, so a glow whose deadline passed
  // before its first frame never renders (a click glow is unaffected).
  if (animation.cueFlash > 0 && !(now < cueGlowUntil)) clearPetCueGlow(animation);
  if (animation.pulse > 0 && !(now < pulseUntil)) clearPetPulse(animation);
}

window.pet3dNative = Object.freeze({
  setActive(value) { state.active = value === true; syncRunning(); },
  setReducedMotion(value) { state.reducedMotion = value === true; },
  setHeld(value) {
    state.held = value === true;
    // Direct input outranks every reaction cue.
    if (state.held) { cancelPetCue(animation); clearPetPulse(animation); }
  },
  poke() { if (drawable() && !state.held) pokePet(animation, state.reducedMotion); },
  setPose(token, _unused, rev) {
    if (!fresh('setPose', rev) || typeof token !== 'string') return false;
    return setPetPosture(animation, token);
  },
  playCue(token, remainingMs, rev, deadlineMs) {
    if (!fresh('playCue', rev) || typeof token !== 'string') return false;
    if (token === 'none') { cancelPetCue(animation); return true; }
    const end = endAtReceipt(remainingMs, deadlineMs, MAX_LIFE_MS);
    // Never expired, nor over a press, drag or click hop, or while paused.
    if (!(end > 0) || !drawable() || state.held || animation.jump >= 0) return false;
    const life = end - Date.now();
    if (!(life > 0) || !playPetCue(animation, token, life / 1000, state.reducedMotion)) return false;
    // The fixed end, never "now + life" again (a pause in between would
    // move it past the deadline).
    if (animation.cue) animation.cue.until = end;
    else cueGlowUntil = end;
    // Reached its end while starting: withdrawn before any frame shows it.
    if (!(Date.now() < end)) { cancelPetCue(animation); cueGlowUntil = 0; return false; }
    return true;
  },
  setActivityPulse(value, remainingMs, rev, deadlineMs) {
    if (!fresh('setActivityPulse', rev)) return false;
    if (value !== true) { clearPetPulse(animation); pulseUntil = 0; return true; }
    // Same immutable end as a cue (bounded by the pulse's own fixed life):
    // one that reaches the page after its native deadline, e.g. after an
    // opt-out whose clear the bridge no longer had to wait for, is dropped.
    const end = endAtReceipt(remainingMs, deadlineMs, PULSE_LIFE_MS);
    if (!(end > 0) || !drawable() || state.held || state.reducedMotion || animation.jump >= 0) return false;
    if (!pulsePet(animation)) return false;
    pulseUntil = end;
    if (!(Date.now() < end)) { clearPetPulse(animation); pulseUntil = 0; return false; }
    return true;
  },
  dispose,
});

resize();
syncRunning();
const gl = renderer.getContext();
const attributes = (gl && gl.getContextAttributes()) || {};
post({
  type: 'ready',
  webgl: typeof WebGL2RenderingContext !== 'undefined' && gl instanceof WebGL2RenderingContext ? 'webgl2' : 'webgl1',
  alpha: attributes.alpha === true,
  w: viewW,
  h: viewH,
  colliders: rig.proxies.length,
});
