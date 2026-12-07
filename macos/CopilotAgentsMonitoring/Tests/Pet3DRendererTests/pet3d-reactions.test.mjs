import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { Script } from 'node:vm';
import * as THREE from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/vendor/three.module.js';
import * as rigs from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d-rigs.js';

const source = readFileSync(new URL('../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d.js', import.meta.url), 'utf8');
const body = source.indexOf('const handler =');
assert.ok(body > 0, 'Production page body after ES module imports');
const page = new Script(source.slice(body), { filename: 'pet3d.js' });

// Run the complete production page body and all real rig methods. Replace
// only DOM/WebGL/timing boundaries, not the page API or the animation logic.
function mount(species) {
  let animation, rig, frame, clock = 0, wallClock = 1_800_000_000_000, draws = 0;
  class WebGLRenderer {
    setClearColor() {}
    setPixelRatio() {}
    setSize() {}
    setAnimationLoop(callback) { frame = callback; }
    render() { draws++; }
    getContext() { return { getContextAttributes: () => ({ alpha: true }) }; }
    dispose() {}
    forceContextLoss() {}
  }
  const messages = [];
  const element = { addEventListener() {}, removeEventListener() {}, remove() {} };
  const document = { ...element, hidden: false, getElementById: () => element };
  const window = {
    ...element, innerWidth: 240, innerHeight: 200, pet3dSpecies: species,
    matchMedia: () => ({ matches: false }),
    webkit: { messageHandlers: { pet3d: { postMessage: message => messages.push(message.type) } } },
  };
  page.runInNewContext({
    ...rigs, THREE: { ...THREE, WebGLRenderer }, window, document,
    Date: { now: () => wallClock },
    createPetRig: token => (rig = rigs.createPetRig(token)),
    createPetAnimation: pet => (animation = rigs.createPetAnimation(pet)),
  });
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
  return {
    api: window.pet3dNative, rig, animation, play, advance, messages, draws: () => draws,
    now: () => wallClock, transit: ms => { wallClock += ms; },
  };
}

for (const species of ['cat', 'dog', 'dragon', 'wolf', 'tiger', 'spider']) {
  test(`${species}: page keeps latest reactions, expires/cancels them, and respects pause and Reduce Motion`, t => {
    const { api, rig, animation, play, advance, messages, draws } = mount(species);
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
    assert.equal(api.setActivityPulse(true, 0, 14), false, 'Keyboard must not interrupt a cue');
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
    assert.equal(api.setActivityPulse(true, 0, 19), false);
    assert.equal(play('none', 0, 20), true, 'Native can clear a cue during the pause');
    advance(25);
    assert.equal(draws(), beforePause, 'No paused render or catch-up');
    api.setActive(true);
    advance();
    assert.equal(animation.pose.nod, 0);
    assert.equal(animation.pose.perk, 0, 'Pause rejects and never queues a cue');

    assert.equal(api.setActivityPulse(true, 0, 21), true);
    assert.equal(api.setActivityPulse(false, 0, 20), false);
    advance();
    assert.ok(animation.pose.pulse > 0.5, 'Only a fresh boolean pulse affects the rig');
    assert.equal(api.setActivityPulse(false, 0, 22), true);
    advance();
    assert.equal(animation.pose.pulse, 0);

    const matrices = () => {
      const result = [];
      rig.root.traverse(node => result.push(node.matrixWorld.toArray()));
      return result;
    };
    const frozen = matrices();
    api.setReducedMotion(true);
    assert.equal(api.setActivityPulse(true, 0, 23), false);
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

test('cue expiry includes transit and frame stalls; dispatch cannot resurrect a clipping below 200 ms', t => {
  const { api, animation, play, advance, transit, now } = mount('cat');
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

  assert.equal(api.setActivityPulse(true, 0, 1, 0), true);
  advance(1, 10);
  assert.ok(animation.pose.pulse > 0);
  transit(800);
  advance(1, 0);
  assert.equal(animation.pose.pulse, 0, 'Boolean pulse ends on page even if animation time stalled');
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
