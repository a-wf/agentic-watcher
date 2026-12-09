import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { createContext, Script } from 'node:vm';
import * as THREE from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/vendor/three.module.js';
import * as rigs from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d-rigs.js';

const source = readFileSync(new URL('../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d.js', import.meta.url), 'utf8');
const body = source.indexOf('const handler =');
assert.ok(body > 0, 'Production page body after ES module imports');
const page = new Script(source.slice(body), { filename: 'pet3d.js' });
const readExpiry = new Script('({ cue: animation.cue?.until ?? null, glow: cueGlowUntil, pulse: pulseUntil })');

// Run the complete production page body and all real rig methods. Replace
// only DOM/WebGL/timing boundaries, not the page API or the animation logic.
function mount(species, { stallOnStart = 0 } = {}) {
  let animation, rig, frame, clock = 0, wallClock = 1_800_000_000_000, draws = 0;
  const teardown = [];
  class WebGLRenderer {
    setClearColor() {}
    setPixelRatio() {}
    setSize() {}
    setAnimationLoop(callback) { frame = callback; }
    render() { draws++; }
    getContext() { return { getContextAttributes: () => ({ alpha: true }) }; }
    dispose() { teardown.push('renderer'); }
    forceContextLoss() { teardown.push('context'); }
  }
  const messages = [], outbound = [], effects = [];
  const record = name => function () { effects.push(name); };
  const recordMethods = name => new Proxy({}, {
    get: (_, method) => record(`${name}.${String(method)}`),
    set: () => { effects.push(`${name} write`); return true; },
  });
  const element = () => {
    const listeners = new Map();
    return {
      addEventListener(type, listener) { listeners.set(type, listener); },
      removeEventListener(type, listener) {
        if (listeners.get(type) === listener) listeners.delete(type);
      },
      emit(type) { listeners.get(type)?.(); },
      listenerCount: () => listeners.size,
    };
  };
  const canvas = { ...element(), remove() { teardown.push('canvas'); } };
  const document = { ...element(), hidden: false, getElementById: () => canvas };
  Object.defineProperty(document, 'cookie', { set: record('cookie write') });
  const window = {
    ...element(), innerWidth: 240, innerHeight: 200, pet3dSpecies: species,
    matchMedia: () => ({ matches: false }),
    webkit: { messageHandlers: { pet3d: { postMessage(message) {
      messages.push(message.type);
      outbound.push(JSON.parse(JSON.stringify(message)));
    } } } },
    fetch: record('fetch'), XMLHttpRequest: record('XMLHttpRequest'), WebSocket: record('WebSocket'),
    navigator: { sendBeacon: record('sendBeacon') },
    localStorage: recordMethods('localStorage'), sessionStorage: recordMethods('sessionStorage'),
    indexedDB: recordMethods('indexedDB'), console: recordMethods('console'),
  };
  const context = createContext({
    ...rigs, ...window, THREE: { ...THREE, WebGLRenderer }, window, document,
    Date: { now: () => wallClock },
    createPetRig: token => (rig = rigs.createPetRig(token)),
    createPetAnimation: pet => (animation = rigs.createPetAnimation(pet)),
    // Execute the real start functions, with an optional page-thread pause
    // after the preflight deadline check but before it sets the expiry.
    playPetCue: (...args) => { wallClock += stallOnStart; return rigs.playPetCue(...args); },
    pulsePet: (...args) => { wallClock += stallOnStart; return rigs.pulsePet(...args); },
  });
  page.runInContext(context);
  function advance(count = 1, ms = 100) {
    for (let i = 0; i < count; i++) {
      clock += ms;
      wallClock += ms;
      frame?.(clock);
    }
  }
  function play(token, ms, rev, deadline = token === 'none' ? 0 : wallClock + ms) {
    return window.pet3dNative.playCue(token, ms, rev, deadline);
  }
  function pulse(on, rev, ms = on ? 800 : 0, deadline = on ? wallClock + ms : 0) {
    return window.pet3dNative.setActivityPulse(on, ms, rev, deadline);
  }
  return {
    api: window.pet3dNative, rig, animation, play, pulse, advance, messages, outbound, effects, draws: () => draws,
    expiry: () => ({ ...readExpiry.runInContext(context) }),
    now: () => wallClock, transit: ms => { wallClock += ms; },
    setHidden(hidden) { document.hidden = hidden; document.emit('visibilitychange'); },
    listenerCount: () => window.listenerCount() + document.listenerCount() + canvas.listenerCount(),
    teardown,
  };
}

for (const species of ['cat', 'dog', 'dragon', 'wolf', 'tiger', 'spider', 'owl']) {
  test(`${species}: page keeps latest reactions, expires/cancels them, and respects pause and Reduce Motion`, t => {
    const { api, rig, animation, play, pulse, advance, messages, draws } = mount(species);
    t.after(() => api.dispose());
    assert.equal(rig.species, species);
    assert.deepEqual(messages, ['ready']);
    advance();

    assert.equal(api.setPose('review', 0, 9), true);
    assert.equal(api.setPose('work', 0, 8), false);
    assert.equal(api.setPose('session-specific-content', 0, 10), false);
    advance(4);
    assert.ok(rig.head.rotation.x > 0.1, 'Newest verified posture articulates the head');

    assert.equal(play('wave_bow', 1800, 11), true);
    advance(5);
    assert.ok(animation.pose.wave > 0.5);
    assert.equal(animation.pose.waveLeg, 0);
    assert.equal(play('wave_bounce', 60_000, 13), true);
    assert.equal(play('none', 0, 12), false, 'Older cancel must not clear a newer cue');
    assert.equal(play('wave_bow', 1800, 13), false, 'Equal revision must not replay');
    assert.equal(pulse(true, 14), false, 'Keyboard must not interrupt a cue');
    advance(8);
    assert.ok(animation.pose.wave > 0.5 && animation.pose.bounce > 0);
    assert.equal(animation.pose.waveLeg, 1);
    advance(13);
    assert.equal(animation.pose.wave, 0, 'Oversized cue duration is bounded');
    assert.equal(animation.pose.bounce, 0);
    assert.equal(animation.cue, null, 'Prior cue is not queued after expiry');

    assert.equal(play('look', 1600, 15), true);
    advance(6);
    assert.ok(animation.pose.look > 0.5);
    api.setHeld(true);
    assert.equal(play('nod', 1100, 16), false);
    advance();
    assert.equal(animation.pose.look, 0, 'Manual hold preempts the visible cue');
    api.setHeld(false);
    advance(3);
    assert.equal(animation.cue, null);

    assert.equal(play('nod', 1100, 17), true);
    advance(2);
    assert.ok(animation.pose.nod > 0);
    const beforePause = draws();
    api.setActive(false);
    assert.equal(play('perk', 1100, 18), false, 'Do not start cues on an inactive page');
    assert.equal(pulse(true, 19), false);
    assert.equal(play('none', 0, 20), true, 'Native can clear a cue during the pause');
    advance(25);
    assert.equal(draws(), beforePause, 'No paused render or catch-up');
    api.setActive(true);
    advance();
    assert.equal(animation.pose.nod, 0);
    assert.equal(animation.pose.perk, 0, 'Pause rejects and never queues a cue');

    assert.equal(pulse(true, 21), true);
    assert.equal(pulse(false, 20), false);
    advance();
    assert.ok(animation.pose.pulse > 0.5, 'Only a fresh boolean pulse affects the rig');
    assert.equal(pulse(false, 22), true);
    advance();
    assert.equal(animation.pose.pulse, 0);

    const matrices = () => {
      const result = [];
      rig.root.traverse(node => result.push(node.matrixWorld.toArray()));
      return result;
    };
    const frozen = matrices();
    api.setReducedMotion(true);
    assert.equal(pulse(true, 23), false);
    assert.equal(play('greet', 1600, 24), true);
    advance();
    assert.ok(rig.glow.emissive.r > 0, 'Verified cue substitutes a still glow');
    assert.deepEqual(matrices(), frozen, 'No transform may change under Reduce Motion');
    advance(5);
    assert.equal(rig.glow.emissive.r, 0);
    assert.deepEqual(matrices(), frozen);
    api.setReducedMotion(false);
    advance();
    assert.equal(animation.pose.wave, 0, 'Reduce Motion cue does not replay after resume');
    assert.equal(animation.pose.pulse, 0);
    assert.ok(messages.every(type => type === 'hit' || type === 'ready'), 'Reactions add no outbound message types');
  });
}

test('owl page visibility stops drawing and expires cues; disposal is terminal', t => {
  const { api, rig, animation, play, advance, draws, messages, setHidden, listenerCount, teardown } = mount('owl');
  t.after(() => api.dispose());
  advance();
  assert.equal(play('wave_bow', 800, 1), true);
  advance(2);
  assert.ok(animation.pose.wave > 0);
  const beforePause = draws(), beforeMessages = messages.length, time = animation.time;

  setHidden(true);
  api.setActive(true);
  assert.equal(play('look', 1000, 2), false);
  advance(20);
  assert.equal(draws(), beforePause);
  assert.equal(messages.length, beforeMessages, 'No hit geometry posted while hidden');
  assert.equal(animation.time, time);

  setHidden(false);
  advance();
  assert.equal(draws(), beforePause + 1);
  assert.equal(animation.time, time, 'Resume does not catch up hidden time');
  assert.equal(animation.pose.wave, 0);
  assert.equal(animation.pose.look, 0, 'Neither expired nor rejected cues replay');
  advance();
  assert.ok(animation.time > time, 'Normal frame time resumes');

  assert.ok(listenerCount() > 0);
  const beforeDisposal = draws();
  api.dispose();
  api.dispose();
  assert.deepEqual(teardown, ['renderer', 'context', 'canvas']);
  assert.equal(listenerCount(), 0);
  assert.equal(rig.root.children.length, 0);
  setHidden(true);
  setHidden(false);
  api.setActive(true);
  assert.equal(play('look', 1000, 3), false);
  advance(3);
  assert.equal(draws(), beforeDisposal);
});

test('replacing animated species pages disposes each live geometry, material, and texture exactly once', t => {
  const species = ['cat', 'owl', 'spider', 'dragon', 'dog', 'wolf', 'tiger', 'owl', 'cat'];
  const history = [];
  function verifyDisposed({ page, counts }) {
    const { rig } = page;
    assert.equal(rig.root.parent, null, `${rig.species}: detached from the production scene`);
    assert.equal(rig.root.children.length, 0);
    assert.equal(rig.geometries.size + rig.materials.size + rig.textures.size, 0);
    assert.deepEqual(page.teardown, ['renderer', 'context', 'canvas']);
    for (const [resource, count] of counts) assert.equal(count, 1, `${rig.species}: ${resource.type} ${resource.uuid}`);
  }
  for (const name of species) {
    // Native species replacement tears down the old document and starts a
    // new page with a fixed species; there is no in-page species change API.
    const previous = history.at(-1);
    previous?.page.api.dispose();
    const page = mount(name);
    t.after(() => page.api.dispose());
    if (previous) verifyDisposed(previous);
    const { rig, api, animation, advance, play } = page;
    assert.equal(rig.species, name);

    const counts = new Map();
    // Observe actual Three.js dispose events. Include resources reached
    // through meshes as well as tracked collections to catch broken ownership.
    function observe(resource) {
      if (counts.has(resource)) return;
      assert.ok(history.every(entry => !entry.counts.has(resource)), `${name}: reused an earlier page's resource`);
      counts.set(resource, 0);
      resource.addEventListener('dispose', () => counts.set(resource, counts.get(resource) + 1));
    }
    function capture() {
      const kinds = [new Set(rig.geometries), new Set(rig.materials), new Set(rig.textures)];
      rig.root.traverse(node => {
        if (!node.isMesh) return;
        kinds[0].add(node.geometry);
        for (const mat of [node.material].flat()) {
          kinds[1].add(mat);
          for (const value of Object.values(mat)) if (value?.isTexture) kinds[2].add(value);
        }
      });
      for (const [index, collection] of kinds.entries()) {
        assert.ok(collection.size > 0, `${name}: nonempty owned resource class ${index}`);
        collection.forEach(observe);
      }
    }
    capture();
    const initial = rig.head.matrixWorld.toArray();
    advance(2);
    api.poke();
    advance(2);
    assert.ok(animation.pose.hop > 0.95 && page.draws() >= 4, `${name}: page must animate before replacement`);
    assert.notDeepEqual(rig.head.matrixWorld.toArray(), initial);
    advance(3);
    assert.ok(play('wave_bow', 1800, 1));
    advance(4);
    assert.ok(animation.pose.wave > 0.5);
    capture();
    const hits = page.outbound.filter(message => message.type === 'hit');
    assert.ok(hits.length >= 4 && rig.proxies.length > 0 && rig.proxies.length <= 64);
    for (const { c } of hits) assert.ok(c.length > 0 && c.length % 3 === 0 && c.length / 3 <= 64);
    for (const count of counts.values()) assert.equal(count, 0, `${name}: no resources disposed before teardown`);
    history.push({ page, counts });
  }
  history.at(-1).page.api.dispose();
  for (const entry of history) {
    entry.page.api.dispose();
    verifyDisposed(entry);
  }
});

test('cue expiry includes transit and frame stalls; dispatch cannot resurrect a clipping below 200 ms', t => {
  const { api, animation, play, pulse, advance, transit, now } = mount('cat');
  t.after(() => api.dispose());
  advance();
  const deadline = now() + 200;
  transit(200);
  assert.equal(play('look', 200, 1, deadline), false, 'Expired at page receipt; no animation starts');
  assert.equal(animation.cue, null);
  assert.equal(play('look', 200, 1), false, 'Delayed revision cannot replay with a newer deadline');

  const shortDeadline = now() + 160;
  transit(140);
  assert.equal(play('look', 160, 2, shortDeadline), true);
  assert.equal(animation.cue.duration, 0.020, 'No minimum duration may extend what is left after transit');
  advance(1, 10);
  assert.ok(animation.pose.look > 0, 'Cue is visibly active before the deadline');
  transit(10);
  advance(1, 0);
  assert.equal(animation.cue, null, 'Absolute deadline expires even without a frame-time delta');
  assert.equal(animation.pose.look, 0);

  assert.equal(play('nod', 15, 3, now() + 2000), true);
  assert.equal(animation.cue.duration, 0.015, 'Reported remaining life also bounds cue');
  advance(1, 15);
  assert.equal(animation.cue, null);

  assert.equal(pulse(true, 1), true);
  advance(1, 10);
  assert.ok(animation.pose.pulse > 0);
  transit(800);
  advance(1, 0);
  assert.equal(animation.pose.pulse, 0, 'Pulse ends on page even if animation time stalled');
});

test('opt-out in transit: a pulse can use only the original deadline; a newer clear prevents replay', t => {
  const { api, animation, pulse, advance, now, transit } = mount('cat');
  t.after(() => api.dispose());
  advance();
  const end = now() + 800;
  transit(700); // Time since submit includes the opt-out; no extra 800 ms on receipt.
  assert.equal(pulse(true, 1, 800, end), true);
  advance(1, 20);
  assert.ok(animation.pose.pulse > 0, 'The consented in-flight tail may be visible before expiry');
  transit(80);
  advance(1, 0);
  assert.equal(now(), end);
  assert.equal(animation.pose.pulse, 0);
  assert.equal(pulse(false, 2), true, 'The clear can arrive after the original deadline');
  assert.equal(pulse(true, 1), false, 'An old in-flight command cannot resurrect the pulse after a clear');

  const late = now() + 800;
  transit(810);
  assert.equal(pulse(true, 3, 800, late), false, 'First receipt after deadline must never start a pulse');
  assert.equal(pulse(true, 3), false, 'Rejected revision may not retry with a new deadline');
  advance();
  assert.equal(animation.pulse, 0);
  assert.equal(animation.pose.pulse, 0);

  assert.equal(pulse(true, 4), true);
  advance(1, 20);
  assert.ok(animation.pose.pulse > 0);
  assert.equal(pulse(false, 5), true, 'An early clear ends the pulse without waiting for its deadline');
  advance(1, 0);
  assert.equal(animation.pose.pulse, 0);
});

test('malformed pulse timing fails closed without extending an already active pulse', t => {
  const { api, animation, pulse, advance, transit, now } = mount('cat');
  t.after(() => api.dispose());
  advance();
  assert.equal(pulse(true, 1, 200, now() + 800), true, 'Reported remaining life can also cap the pulse');
  advance(1, 20);
  assert.ok(animation.pose.pulse > 0);
  const future = now() + 800;
  const malformed = [
    [0, future], [-1, future], [NaN, future], [Infinity, future], ['800', future], [undefined, future],
    [800, 0], [800, NaN], [800, Infinity], [800, String(future)], [800, undefined],
  ];
  malformed.forEach(([life, deadline], i) => {
    assert.equal(api.setActivityPulse(true, life, i + 2, deadline), false, `malformed timing case ${i + 1}`);
  });
  transit(180);
  advance(1, 0);
  assert.equal(animation.pose.pulse, 0, 'Invalid calls do not restart or extend the original pulse');

  assert.equal(pulse(true, 20, 2000, now() + 4000), true);
  advance(1, 10);
  assert.ok(animation.pose.pulse > 0);
  transit(790);
  advance(1, 0);
  assert.equal(animation.pose.pulse, 0, 'Even an oversized positive budget is capped at 800 ms');
});

for (const kind of ['cue', 'pulse', 'reduce-motion glow']) {
  test(`malformed timing cannot start an idle ${kind} or write its expiry`, t => {
    const { api, animation, rig, advance, now, expiry } = mount('cat');
    t.after(() => api.dispose());
    if (kind === 'reduce-motion glow') api.setReducedMotion(true);
    advance();
    const send = kind === 'pulse'
      ? (life, rev, deadline) => api.setActivityPulse(true, life, rev, deadline)
      : (life, rev, deadline) => api.playCue('look', life, rev, deadline);
    const future = now() + 800;
    const empty = { cue: null, glow: 0, pulse: 0 };
    assert.deepEqual(expiry(), empty);
    const malformed = [
      ['NaN life', NaN, future], ['infinite life', Infinity, future],
      ['missing life', undefined, future], ['zero life', 0, future],
      ['NaN deadline', 800, NaN], ['infinite deadline', 800, Infinity],
      ['missing deadline', 800, undefined], ['zero deadline', 800, 0],
    ];
    malformed.forEach(([label, life, deadline], i) => {
      assert.equal(send(life, i + 1, deadline), false, label);
      // Inspect the actual page state before a render could clean it up.
      assert.deepEqual(expiry(), empty, `${label} cannot set an expiry`);
      assert.equal(animation.cue, null, label);
      assert.equal(animation.pulse, 0, label);
      assert.equal(animation.cueFlash, 0, label);
      advance(1, 10);
      assert.equal(animation.pose.look, 0, label);
      assert.equal(animation.pose.pulse, 0, label);
      assert.equal(rig.glow.emissive.r, 0, label);
    });
    // Same idle page, token, and lane can start a valid command.
    const end = now() + 800;
    assert.equal(send(800, malformed.length + 1, end), true);
    assert.equal(expiry()[kind === 'reduce-motion glow' ? 'glow' : kind], end);
    advance(1, 10);
    if (kind === 'cue') assert.ok(animation.pose.look > 0);
    else if (kind === 'pulse') assert.ok(animation.pose.pulse > 0);
    else assert.ok(rig.glow.emissive.r > 0);
  });
}

for (const stall of [140, 160, 175]) {
  test(`a ${stall} ms stall during cue or pulse application cannot move its 160 ms deadline`, t => {
    for (const kind of ['cue', 'pulse', 'reduce-motion glow']) {
      const { api, animation, rig, play, pulse, advance, now, transit } = mount('cat', { stallOnStart: stall });
      t.after(() => api.dispose());
      advance();
      if (kind === 'reduce-motion glow') api.setReducedMotion(true);
      const end = now() + 160;
      const applied = kind === 'pulse' ? pulse(true, 1, 800, end) : play('look', 800, 1, end);
      assert.equal(applied, stall < 160, kind);
      if (stall < 160) {
        advance(1, 10);
        if (kind === 'pulse') assert.ok(animation.pose.pulse > 0);
        else if (kind === 'cue') assert.ok(animation.pose.look > 0);
        else assert.ok(rig.glow.emissive.r > 0);
        transit(end - now());
      } else {
        assert.equal(animation.cue, null);
        assert.equal(animation.cueFlash, 0);
        assert.equal(animation.pulse, 0);
      }
      advance(1, 0);
      assert.equal(animation.cue, null);
      assert.equal(animation.pose.look, 0);
      assert.equal(animation.pose.pulse, 0);
      assert.equal(rig.glow.emissive.r, 0);
    }
  });
}

test('the renderer emits only existing ready and hit payloads for a pulse, with no side effects', t => {
  const { api, pulse, advance, outbound, effects } = mount('cat');
  t.after(() => api.dispose());
  advance();
  assert.equal(pulse(true, 1), true);
  advance(2);
  assert.equal(pulse(false, 2), true);
  advance(2);
  assert.equal(outbound[0].type, 'ready');
  assert.deepEqual(Object.keys(outbound[0]).sort(), ['alpha', 'colliders', 'h', 'type', 'w', 'webgl']);
  assert.ok(outbound.length > 2);
  for (const message of outbound.slice(1)) {
    assert.equal(message.type, 'hit');
    assert.deepEqual(Object.keys(message).sort(), ['c', 'h', 'seq', 'type', 'w']);
    assert.ok(Array.isArray(message.c) && message.c.length % 3 === 0);
    assert.ok(message.c.every(Number.isFinite), 'Hit geometry contains only numeric circle coordinates');
  }
  assert.deepEqual(effects, [], 'No renderer network, storage or logging API is called');
});

test('Reduce Motion does not render a cue glow for the first time after its absolute deadline', t => {
  const { api, rig, play, advance, now, transit } = mount('cat');
  t.after(() => api.dispose());
  advance();
  api.setReducedMotion(true);
  const deadline = now() + 160;
  transit(140);
  assert.equal(play('greet', 160, 1, deadline), true, 'Still 20 ms left on receipt');
  transit(25);
  advance(1, 0);
  assert.equal(rig.glow.emissive.r, 0, 'The first rendered frame is after the deadline; no glow may start');
});
