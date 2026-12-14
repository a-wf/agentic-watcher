import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { createContext, Script } from 'node:vm';

const packageRoot = new URL('../../', import.meta.url);
const resourceRoot = new URL('Sources/CopilotAgentsMonitoring/Resources/Pet3D/', packageRoot);

test('painted cat and dog asset imports reproduce the shipped modules byte for byte on both runs', () => {
  const root = mkdtempSync(join(tmpdir(), 'pet25d-import-'));
  try {
    const output = join(root, 'Sources/CopilotAgentsMonitoring/Resources/Pet3D');
    const scripts = join(root, 'scripts');
    const importer = join(scripts, 'import-pet25d-assets.mjs');
    mkdirSync(output, { recursive: true });
    mkdirSync(scripts);
    copyFileSync(new URL('scripts/import-pet25d-assets.mjs', packageRoot), importer);
    // The prototype pipeline isn't in the package. Rebuild its classic-script input from
    // the shipped JSON for CI; set PET25D_PROTOTYPE_OUT to also check the original cat export.
    const original = process.env.PET25D_PROTOTYPE_OUT;
    for (const species of ['cat', 'dog']) {
      const input = species === 'cat' && original ? original : join(root, `out-${species}`);
      if (!(species === 'cat' && original)) mkdirSync(input);
      const expected = new Map();
      for (const [part, global] of Object.entries({
        rigs: 'PET_RIGS',
        walk: `${species.toUpperCase()}_WALK`,
        trans: `${species.toUpperCase()}_TRANS`,
        totype: `${species.toUpperCase()}_TOTYPE`,
      })) {
        const module = `pet25d-${species}-${part}.js`;
        const shipped = readFileSync(new URL(module, resourceRoot));
        expected.set(module, shipped);
        if (!(species === 'cat' && original)) {
          const data = /^export default (.+);$/m.exec(shipped.toString());
          assert.ok(data, `${module} must export generated data`);
          writeFileSync(join(input, `${part}.js`), `window.${global} = ${data[1]};\n`);
        }
      }
      for (let run = 1; run <= 2; ++run) {
        execFileSync(process.execPath, [importer, input, species]);
        for (const [module, shipped] of expected) {
          assert.ok(readFileSync(join(output, module)).equals(shipped), `${module} differs on run ${run}`);
        }
      }
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// Run the actual page adapter with a deterministic clock and a minimal engine fake.
// GPU, image decoding, and the renderer-specific output are exercised by the WKWebView smoke test.
const source = readFileSync(new URL('pet25d-page.js', resourceRoot), 'utf8')
  .replace(/^import .* from '\.\/pet25d\.js';$/m, '')
  .replace(/^export async function startPaintedPet/m, 'async function startPaintedPet');
const page = new Script(`${source}\nstartPaintedPet;`, { filename: 'pet25d-page.js' });

async function boot() {
  let pet, frame, disposed = false, time = 0, wall = 10_000;
  const element = {
    addEventListener() {}, removeEventListener() {}, before() {}, after() {}, setAttribute() {}, remove() {},
  };
  const document = { ...element, hidden: false, getElementById: () => element, createElement: () => ({ ...element }) };
  const window = { ...element, innerWidth: 420, innerHeight: 220, matchMedia: () => ({ matches: false }) };
  const context = createContext({
    window, document, Date: { now: () => wall },
    Math: Object.assign(Object.create(Math), { random: () => 0.5 }),
    requestAnimationFrame: next => { frame = next; return 1; },
    cancelAnimationFrame: () => { frame = undefined; },
    Renderer: class {
      gl = { getContextAttributes: () => ({ alpha: true }) };
      dispose() { disposed = true; }
    },
    loadRigs: async () => ({}),
    Pet: class {
      rigs = {};
      drawn = [];
      mode = 'idle';
      tiltStart = -9;
      twitch = {};
      constructor() { pet = this; }
      target() { return { mode: this.mode }; }
      setMode(mode) { this.mode = mode; }
      update(t) { this.t = t; }
      render() {}
      hitCircles() {}
      maxColliders() { return 1; }
    },
  });
  await page.runInContext(context)('cat', async () => ({ rigs: {}, sprites: {} }));
  assert.ok(pet && frame, 'Painted page started drawing');
  frame(0);
  return {
    api: window.pet3dNative, pet, now: () => wall, isDisposed: () => disposed,
    step(ms = 50, elapsed = ms) {
      wall += elapsed;
      time += ms;
      frame?.(time);
    },
  };
}

test('painted bridge rejects stale revisions and uses the original cue and pulse deadlines', async () => {
  const { api, pet, now, step } = await boot();
  assert.equal(api.setPose('work', null, 2), true);
  assert.equal(api.setPose('idle', null, 2), false);
  assert.equal(api.setPose('idle', null, 1), false);
  assert.equal(api.setPose('idle', null, 2.5), false);
  step();
  assert.equal(pet.mode, 'type');

  assert.equal(api.playCue('nod', 400, 1, now()), false);
  assert.equal(api.playCue('nod', 400, 1, now() + 100), false, 'An expired dispatch still consumes its revision');
  assert.equal(api.playCue('nod', 400, 2, now() + 100), true);
  assert.equal(pet.tiltStart, pet.t);
  step(16, 100); // CSS frames can stall while the native deadline continues to pass.
  assert.ok(pet.tiltStart < 0, 'The old cue expired despite having remaining life at send');
  assert.equal(api.playCue('nod', 400, 3, now() + 100), true);
  assert.equal(api.playCue('none', 0, 4, 0), true);
  assert.ok(pet.tiltStart < 0, 'A fresh cancellation is applied without time remaining');

  assert.equal(api.setActivityPulse(true, 400, 1, now()), false);
  assert.equal(api.setActivityPulse(true, 400, 1, now() + 100), false);
  assert.equal(api.setActivityPulse(true, 400, 2, now() + 100), true);
  assert.equal(pet.burst, true);
  step(16, 100);
  assert.equal(pet.burst, false, 'Typing burst expires at the original deadline');
});

test('painted bridge suppresses reactions while held, suppresses pulses in Reduce Motion, and disposes', async () => {
  const { api, pet, now, step, isDisposed } = await boot();
  api.setPose('work', null, 1);
  step();
  assert.equal(api.setActivityPulse(true, 100, 1, now() + 100), true);
  api.setHeld(true);
  assert.equal(pet.burst, false, 'Holding cancels an active typing burst');
  assert.equal(api.playCue('nod', 100, 1, now() + 100), false);
  assert.equal(api.setActivityPulse(true, 100, 2, now() + 100), false);
  api.setHeld(false);
  api.setReducedMotion(true);
  assert.equal(api.setActivityPulse(true, 100, 3, now() + 100), false);
  api.setReducedMotion(false);
  assert.equal(api.playCue('nod', 100, 2, now() + 100), true, 'Releasing restores reactions');

  api.dispose();
  assert.equal(isDisposed(), true);
  for (const [method, args] of Object.entries({
    setActive: [true], setHeld: [false], setReducedMotion: [false], poke: [],
    setPose: ['input', null, 2], playCue: ['none', 0, 3, 0],
    setActivityPulse: [false, 0, 4, 0], dispose: [],
  })) {
    assert.equal(api[method](...args), false, `${method} after disposal`);
  }
});

test('painted bridge maps work postures to typing, input to attentive idle, and neutral/idle to strolling', async () => {
  const { api, pet, step } = await boot();
  let rev = 0;
  const pose = token => {
    assert.equal(api.setPose(token, null, ++rev), true, token);
    step();
  };
  const advanceTwelveSeconds = () => { for (let i = 0; i < 240; ++i) step(); };
  for (const token of ['work', 'review', 'plan_test']) {
    pose(token);
    assert.equal(pet.mode, 'type', token);
    pose('input');
    assert.equal(pet.mode, 'idle');
    assert.ok(pet.pupilTarget > 1, 'Input keeps the pet attentive');
  }
  advanceTwelveSeconds();
  assert.equal(pet.mode, 'idle', 'Input must not stroll as ambient time elapses');
  for (const token of ['neutral', 'idle']) {
    pose(token);
    assert.equal(pet.mode, 'idle', `${token} starts sitting`);
    advanceTwelveSeconds();
    assert.equal(pet.mode, 'walk', `${token} strolls after sitting`);
    pose('input');
  }
});
