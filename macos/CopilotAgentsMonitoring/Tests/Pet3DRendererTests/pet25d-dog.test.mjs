import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createContext, Script } from 'node:vm';
import { test } from 'node:test';

const resourceRoot = new URL('../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/', import.meta.url);

function moduleData(file) {
  const source = readFileSync(new URL(file, resourceRoot), 'utf8');
  const start = source.indexOf('export default ');
  assert.notEqual(start, -1, `${file} exports generated data`);
  const json = source.slice(start + 'export default '.length).trim().replace(/;$/, '');
  return JSON.parse(json);
}

const dogData = {
  rigs: moduleData('pet25d-dog-rigs.js'),
  walk: moduleData('pet25d-dog-walk.js'),
  trans: moduleData('pet25d-dog-trans.js'),
  totype: moduleData('pet25d-dog-totype.js'),
};

const bootSource = readFileSync(new URL('pet-boot.js', resourceRoot), 'utf8')
  .replace(/\bimport\s*\(/g, 'importModule(');

async function boot(species) {
  const imports = [];
  const started = [];
  const fallbacks = [];
  const files = Object.fromEntries(['cat', 'dog'].flatMap(pet =>
    ['rigs', 'walk', 'trans', 'totype'].map(part => [`./pet25d-${pet}-${part}.js`, `pet25d-${pet}-${part}.js`]),
  ));
  const context = createContext({
    window: { pet3dSpecies: species },
    importModule: async path => {
      imports.push(path);
      if (path === './pet25d-page.js') {
        return {
          startPaintedPet: async (selected, loadAssets) => {
            started.push({ species: selected, assets: await loadAssets() });
          },
        };
      }
      if (path === './pet3d.js') {
        fallbacks.push(path);
        return {};
      }
      if (files[path]) return { default: moduleData(files[path]) };
      throw new Error(`Unexpected module import: ${path}`);
    },
  });
  await new Script(`(async () => {\n${bootSource}\n})()`, { filename: 'pet-boot.js' }).runInContext(context);
  return { imports, started, fallbacks };
}

test('dog boot registers the nested full-turn action with its painted rigs and clips', async () => {
  const result = await boot('dog');
  assert.deepEqual(result.imports, [
    './pet25d-page.js',
    './pet25d-dog-rigs.js',
    './pet25d-dog-walk.js',
    './pet25d-dog-trans.js',
    './pet25d-dog-totype.js',
  ]);
  assert.deepEqual(result.fallbacks, []);
  assert.equal(result.started.length, 1);
  assert.equal(result.started[0].species, 'dog');
  assert.deepEqual(Object.keys(result.started[0].assets.rigs).sort(), ['dog_front', 'dog_type']);
  assert.deepEqual(Object.keys(result.started[0].assets.sprites).sort(),
    ['dog_totype', 'dog_trans', 'dog_turn', 'dog_walk']);
  assert.equal(result.started[0].assets.sprites.dog_walk.frames.length, dogData.walk.frames.length);
  assert.equal(result.started[0].assets.sprites.dog_turn.frames.length, dogData.walk.turn.frames.length);
  assert.equal(result.started[0].assets.sprites.dog_turn.fullTurn, true);
  assert.equal(result.started[0].assets.sprites.dog_trans.frames.length, dogData.trans.frames.length);
  assert.equal(result.started[0].assets.sprites.dog_totype.frames.length, dogData.totype.frames.length);
});

test('cat stays painted while unsupported painted species retain the procedural fallback', async () => {
  const cat = await boot('cat');
  assert.deepEqual(cat.imports, [
    './pet25d-page.js',
    './pet25d-cat-rigs.js',
    './pet25d-cat-walk.js',
    './pet25d-cat-trans.js',
    './pet25d-cat-totype.js',
  ]);
  assert.deepEqual(cat.fallbacks, []);
  assert.equal(cat.started[0].species, 'cat');
  assert.deepEqual(Object.keys(cat.started[0].assets.sprites).sort(), ['cat_totype', 'cat_trans', 'cat_walk']);

  const wolf = await boot('wolf');
  assert.deepEqual(wolf.imports, ['./pet3d.js']);
  assert.deepEqual(wolf.fallbacks, ['./pet3d.js']);
  assert.deepEqual(wolf.started, []);
});

test('dog v5 assets keep canonical layer composition, baked registrations, exposure timing, and endpoints', async () => {
  assert.deepEqual(Object.keys(dogData.rigs).sort(), ['dog_front', 'dog_type']);
  const expectedLayers = {
    dog_front: ['tail', 'far', 'far_fold', 'near_toes', 'body', 'haunch', 'foreleg_L', 'foreleg_R', 'head'],
    dog_type: ['tail', 'far', 'far_fold', 'near_toes', 'body', 'haunch', 'keyboard', 'mouse',
      'foreleg_L', 'foreleg_R', 'head'],
  };
  for (const [key, names] of Object.entries(expectedLayers)) {
    const rig = dogData.rigs[key];
    assert.equal(rig.state, key === 'dog_front' ? 'idle' : 'type');
    assert.equal(rig.cutout, 'dog-v5');
    assert.equal(rig.w, 900);
    assert.equal(rig.h, 900);
    assert.equal(rig.headPx, 422);
    assert.deepEqual(rig.ground, [460, 820]);
    assert.deepEqual(rig.layers.map(layer => layer.name), names,
      `${key} layers preserve manifest back-to-front order without duplicate paw overlays`);
    assert.deepEqual(rig.bones.map(bone => bone.name), names);
    for (const [index, layer] of rig.layers.entries()) {
      assert.deepEqual(layer.box, [0, 0, 900, 900], `${key}.${layer.name} uses the canonical full-canvas quad`);
      assert.deepEqual(layer.verts, [0, 0, 900, 0, 900, 900, 0, 900],
        `${key}.${layer.name} has no extra rest transform`);
      assert.equal(layer.bi.length, layer.bw.length);
      assert.ok(layer.bw.every((weight, i) => weight === 0 || layer.bi[i] === index),
        `${key}.${layer.name} is bound only to its corresponding rigid bone`);
    }
    for (const bone of rig.bones) {
      assert.equal(bone.parent, -1, `${key}.${bone.name} is independent at rest`);
      assert.deepEqual(bone.tail, bone.head, `${key}.${bone.name} has a zero-rest pivot`);
      if (bone.anim) {
        assert.equal(bone.anim.type, 'dogCutoutRotate');
        assert.ok(Math.abs(Math.sin(bone.anim.phase)) < 1e-9,
          `${key}.${bone.name} has a zero-rest delta, not an inherited pre-rotation`);
        assert.ok(bone.anim.period > 0);
      }
    }
  }
  assert.deepEqual(dogData.rigs.dog_front.bones
    .filter(bone => bone.anim).map(bone => bone.name), ['tail', 'head']);
  assert.deepEqual(dogData.rigs.dog_type.bones
    .filter(bone => bone.anim).map(bone => bone.name), ['tail', 'foreleg_L', 'foreleg_R', 'head']);
  for (const clip of [dogData.walk, dogData.walk.turn, dogData.trans, dogData.totype]) {
    assert.equal(clip.cutout, 'dog-v5');
    assert.equal(clip.w, 900);
    assert.equal(clip.h, 900);
    assert.equal(clip.groundX, 460);
    assert.equal(clip.groundY, 820);
    assert.equal(clip.headPx, 422);
  }
  assert.equal(dogData.walk.frames.length, 8);
  assert.equal(dogData.walk.turn.frames.length, 6);
  assert.equal(dogData.walk.turn.fullTurn, true);
  assert.equal(dogData.trans.frames.length, 32);
  assert.equal(dogData.totype.frames.length, 12);
  assert.equal(dogData.walk.fps, 24);
  assert.equal(dogData.walk.exposureFrames, 3);
  assert.equal(dogData.walk.turn.fps, 24);
  assert.equal(dogData.walk.turn.exposureFrames, 4);
  assert.equal(dogData.trans.fps, 24);
  assert.equal(dogData.totype.fps, 24);
  assert.equal(dogData.walk.registration.length, dogData.walk.frames.length);
  assert.equal(dogData.walk.turn.registration.length, dogData.walk.turn.frames.length);
  assert.equal(dogData.walk.period, 1);
  assert.equal(dogData.walk.speed, 100);
  assert.equal(dogData.trans.frames.at(-1), dogData.totype.frames[0],
    'WalkToSit neutral endpoint is the same authored raster as IdleToType frame zero');

  const { pet, rigs } = await loadDogEngine();
  for (const key of ['dog_front', 'dog_type']) {
    const restMatrices = pet.pose(rigs[key], 0, { time: 0, strength: 1 });
    for (const [index, matrix] of restMatrices.entries()) {
      assert.deepEqual(Array.from(matrix), [1, 0, 0, 1, 0, 0],
        `${key}.${expectedLayers[key][index]} has identity placement at rest`);
    }
  }

  for (const [name, clip] of Object.entries({
    walk: dogData.walk,
    turn: dogData.walk.turn,
    trans: dogData.trans,
    totype: dogData.totype,
  })) {
    for (const [index, frame] of clip.frames.entries()) {
      assert.match(frame, /^data:image\/webp;base64,/, `${name} frame ${index}`);
      const bytes = Buffer.from(frame.slice(frame.indexOf(',') + 1), 'base64');
      assert.ok(bytes.length > 12, `${name} frame ${index} has image data`);
      assert.equal(bytes.toString('ascii', 0, 4), 'RIFF', `${name} frame ${index} RIFF header`);
      assert.equal(bytes.toString('ascii', 8, 12), 'WEBP', `${name} frame ${index} WebP header`);
    }
  }
});

test('dog loader fails closed when a required v5 cutout action is missing or misregistered', async () => {
  await assert.rejects(
    loadDogEngine({ spriteOverrides: { dog_turn: undefined } }),
    /Unsupported dog cutout pack/,
  );
  const wrongGround = structuredClone(dogData.rigs);
  wrongGround.dog_front.ground = [460, 819];
  await assert.rejects(loadDogEngine({ rigsData: wrongGround }), /Unsupported dog cutout pack/);
  const wrongHeadCalibration = structuredClone(dogData.rigs);
  wrongHeadCalibration.dog_type.headPx = 311;
  await assert.rejects(loadDogEngine({ rigsData: wrongHeadCalibration }), /Unsupported dog cutout pack/);
});

function makeEngineContext() {
  const context2D = {
    setTransform() {},
    clearRect() {},
    drawImage() {},
    getImageData(_x, _y, width, height) {
      return { data: new Uint8ClampedArray(width * height * 4) };
    },
  };
  const canvas = () => ({ width: 1, height: 1, getContext: () => context2D });
  const context = createContext({
    document: { createElement: canvas },
    window: { devicePixelRatio: 1 },
    Blob,
    atob,
    createImageBitmap: async () => ({ close() {} }),
  });
  const source = readFileSync(new URL('pet25d.js', resourceRoot), 'utf8')
    .replace(/\nexport \{[\s\S]*?\};\s*$/, '')
    + '\nglobalThis.engine = { Pet, loadRigs, MOTION };';
  const engine = new Script(source, { filename: 'pet25d.js' }).runInContext(context);
  return { context, engine };
}

async function loadDogEngine({ rigsData = dogData.rigs, spriteOverrides = {} } = {}) {
  const { engine } = makeEngineContext();
  const renderer = {
    cv: { width: 420, height: 220, clientWidth: 420, clientHeight: 220 },
    mesh: () => ({}),
    quad: () => ({}),
    texture: () => ({}),
  };
  const rigs = await engine.loadRigs(renderer, rigsData, {
    dog_walk: dogData.walk,
    dog_turn: dogData.walk.turn,
    dog_trans: dogData.trans,
    dog_totype: dogData.totype,
    ...spriteOverrides,
  });
  const pet = new engine.Pet(renderer, rigs, {
    under: { getContext: () => ({}) },
    over: { getContext: () => ({}) },
  }, { pet: 'dog', mode: 'idle' });
  const draws = [];
  pet.drawShadow = () => {};
  pet.drawSprite = (rig, root, index = null, alpha = 1) => {
    draws.push({ kind: 'sprite', key: rig.key, index, alpha, root: [...root] });
  };
  pet.drawRig = (rig, _time, root, alpha = 1) => {
    draws.push({ kind: 'rig', key: rig.d.key, alpha, root: [...root] });
  };
  return { engine, pet, rigs, draws };
}

test('dog walk and turn use action exposure, mirrored full-turn playback, and real direction handoffs', async () => {
  const { engine, pet, rigs, draws } = await loadDogEngine();
  assert.equal(pet.pet, 'dog');
  assert.ok(rigs.dog_walk.sprite);
  assert.ok(rigs.dog_turn.sprite);
  assert.equal(rigs.dog_turn.d.fps, 24);
  assert.equal(rigs.dog_turn.d.exposureFrames, 4);

  pet.setMode('walk');
  let transition = pet.trans;
  assert.equal(transition.kind, 'stand');
  assert.equal(transition.clip.key, 'dog_trans');
  const standStart = transition.t0;
  pet.t = standStart + engine.MOTION.settle + 0.5 / 24;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).key, 'dog_trans');
  assert.equal(draws.at(-1).index, 31, 'standing begins at the neutral end of WalkToSit');
  pet.t = standStart + engine.MOTION.settle + 31.5 / 24;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).index, 0, 'reverse playback reaches frame zero before live walking');
  pet.t = standStart + engine.MOTION.settle + 32 / 24 + 0.001;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'walk');
  assert.equal(pet.trans, null);
  assert.equal(pet.walkBlend, 0);

  pet.x = 0.5;
  pet.dir = 1;
  pet.walkBlend = 1;
  pet.walkPhase = 0;
  pet.targetX = 0.8;
  const startX = pet.x;
  pet.update(1, 0.1);
  assert.ok(pet.x > startX, 'walk advances in the requested direction');
  assert.ok(Math.abs(pet.walkPhase - (0.1 / dogData.walk.period) * pet.walkBlend) < 1e-9);
  const renderedSpeed = ((pet.x - startX) * rendererWidth(pet)) / 0.1;
  assert.ok(Math.abs(renderedSpeed - pet.walkSpeedPx(rigs.dog_walk) * pet.walkBlend) < 1e-9,
    'walk root uses the declared logical travel rate');

  pet.walkPhase = 0;
  pet.targetX = pet.x - 0.05;
  pet.update(2, 0.1);
  transition = pet.trans;
  assert.equal(transition.kind, 'uturn');
  assert.equal(transition.clip.key, 'dog_turn');
  pet.t = transition.t0 + 0.34;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).key, 'dog_turn');
  assert.equal(draws.at(-1).index, 2, 'four source ticks per frame produce six action frames per second');
  assert.equal(transition.flip, -1);
  assert.ok(draws.at(-1).root[0] < 0, 'the first travel direction mirrors the full-turn sprite');
  assert.equal(pet.dir, 1, 'direction remains unchanged until the full turn completes');
  pet.t = transition.t0 + 0.99;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).index, 5);
  pet.t = transition.t0 + 1;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.trans, null);
  assert.equal(pet.dir, -1, 'direction changes only after the complete six-frame turn');

  pet.walkPhase = 0;
  pet.targetX = pet.x + 0.05;
  pet.update(3, 0.1);
  transition = pet.trans;
  assert.equal(transition.kind, 'uturn');
  assert.equal(transition.clip.key, 'dog_turn');
  pet.t = transition.t0 + 0.34;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).index, 2);
  assert.equal(transition.flip, 1);
  assert.ok(draws.at(-1).root[0] > 0, 'the reverse travel direction uses the opposite sprite mirror');
  pet.t = transition.t0 + 1;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.dir, 1);
});

test('dog walk-to-type and reverse transitions pass through exact v5 action boundaries', async () => {
  const { engine, pet, rigs, draws } = await loadDogEngine();
  pet.x = 0.5;
  pet.dir = 1;
  pet.walkBlend = 1;
  pet.walkPhase = 0.5;
  pet.setMode('walk');
  const stand = pet.trans;
  pet.t = stand.t0 + engine.MOTION.settle + 32 / 24 + 0.001;
  pet.renderTransition(stand, pet.t);
  assert.equal(pet.mode, 'walk');

  pet.walkPhase = 0.5;
  pet.walkBlend = 1;
  pet.setMode('type');
  let transition = pet.trans;
  assert.equal(transition.kind, 'sit');
  assert.equal(transition.then, 'type');
  assert.equal(transition.clip.key, 'dog_trans');
  const sitStart = transition.t0;
  const prepare = (1 - 0.5) * rigs.dog_walk.d.walk.period;
  for (const [actionFrame, expected] of [[11.5, 11], [12.5, 12], [31.5, 31]]) {
    pet.t = sitStart + prepare + actionFrame / 24;
    draws.length = 0;
    pet.renderTransition(transition, pet.t);
    assert.equal(draws.at(-1).key, 'dog_trans');
    assert.equal(draws.at(-1).index, expected);
    assert.equal(draws.at(-1).alpha, 1, 'cutout action frames do not dissolve into duplicate silhouettes');
  }
  pet.t = sitStart + prepare + 32 / 24 + 0.001;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'idle');
  assert.equal(pet.trans.kind, 'totype');
  assert.equal(pet.trans.clip.key, 'dog_totype');
  assert.equal(pet.trans.fwd, true, 'walk-to-type queues the idle-to-type action');
  assert.ok(draws.some(draw => draw.kind === 'rig' && draw.key === 'dog_front'),
    'the final walk-to-sit endpoint hands to the live neutral rig');

  transition = pet.trans;
  pet.t = transition.t0 + engine.MOTION.settle + 11.5 / 24;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).key, 'dog_totype');
  assert.equal(draws.at(-1).index, 11);
  pet.t = transition.t0 + engine.MOTION.settle + 12 / 24 + 0.001;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'type');
  assert.equal(pet.trans, null);
  assert.ok(draws.some(draw => draw.kind === 'rig' && draw.key === 'dog_type'));

  pet.setMode('idle');
  transition = pet.trans;
  assert.equal(transition.kind, 'totype');
  assert.equal(transition.fwd, false);
  pet.t = transition.t0 + engine.MOTION.settle + 0.5 / 24;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).index, 11, 'reverse typing starts at its authored final frame');
  pet.t = transition.t0 + engine.MOTION.settle + 12 / 24 + 0.001;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'idle');
  assert.equal(pet.trans, null);

  pet.setMode('walk');
  transition = pet.trans;
  assert.equal(transition.kind, 'stand');
  assert.equal(transition.clip, rigs.dog_trans);
  pet.t = transition.t0 + engine.MOTION.settle + 32 / 24 + 0.001;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'walk', 'the reverse walk handoff returns to live walking');

  pet.walkPhase = 0;
  pet.walkBlend = 1;
  pet.setMode('type');
  transition = pet.trans;
  assert.equal(transition.kind, 'sit');
  pet.t = transition.t0 + 32 / 24 + 0.001;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'idle');
  assert.equal(pet.trans.kind, 'totype');
  transition = pet.trans;
  pet.t = transition.t0 + engine.MOTION.settle + 12 / 24 + 0.001;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'type');

  pet.setMode('walk');
  transition = pet.trans;
  assert.equal(transition.kind, 'totype');
  assert.equal(transition.fwd, false);
  assert.equal(transition.then, 'walk', 'type-to-walk queues the reverse idle-to-type action first');
  pet.t = transition.t0 + engine.MOTION.settle + 12 / 24 + 0.001;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'idle');
  assert.equal(pet.trans.kind, 'stand');
  pet.t = pet.trans.t0 + engine.MOTION.settle + 32 / 24 + 0.001;
  pet.renderTransition(pet.trans, pet.t);
  assert.equal(pet.mode, 'walk', 'type-to-walk completes through idle and reverse WalkToSit');
});

test('dog v5 motion pins rest layers and props while rotating only authored parts', async () => {
  const { pet, rigs } = await loadDogEngine();
  const idle = rigs.dog_front;
  const type = rigs.dog_type;
  const boneIndex = (rig, name) => rig.bones.findIndex(bone => bone.name === name);
  const near = (a, b) => Math.abs(a - b) < 1e-9;
  const transformed = (matrix, point) => [
    matrix[0] * point[0] + matrix[2] * point[1] + matrix[4],
    matrix[1] * point[0] + matrix[3] * point[1] + matrix[5],
  ];

  const idleAtRest = pet.pose(idle, 0, { time: 0, strength: 1 });
  const idleLater = pet.pose(idle, 1 / 24, { time: 1 / 24, strength: 1 });
  for (const name of ['far', 'far_fold', 'near_toes', 'body', 'haunch', 'foreleg_L', 'foreleg_R']) {
    const index = boneIndex(idle, name);
    assert.deepEqual(Array.from(idleLater[index]), Array.from(idleAtRest[index]),
      `${name} remains pinned at its authored idle position`);
  }

  const typingAtRest = pet.pose(type, 0, { time: 0, strength: 1 });
  const typingTap = pet.pose(type, 0.25, { time: 0.25, strength: 1 });
  for (const name of ['keyboard', 'mouse']) {
    const index = boneIndex(type, name);
    assert.notEqual(index, -1, `${name} is present in the typing rig`);
    assert.deepEqual(Array.from(typingTap[index]), Array.from(typingAtRest[index]),
      `${name} stays fixed while the dog types`);
  }
  for (const name of ['foreleg_L', 'foreleg_R']) {
    const index = boneIndex(type, name);
    const restAngle = Math.atan2(typingAtRest[index][1], typingAtRest[index][0]);
    const tapAngle = Math.atan2(typingTap[index][1], typingTap[index][0]);
    assert.notEqual(tapAngle, restAngle, `${name} has an authored type rotation`);
    assert.ok(transformed(typingTap[index], type.bones[index].head).every((value, i) =>
      near(value, transformed(typingAtRest[index], type.bones[index].head)[i])),
    `${name} rotates around its world pivot`);
  }
  const leftAngle = Math.atan2(typingTap[boneIndex(type, 'foreleg_L')][1],
    typingTap[boneIndex(type, 'foreleg_L')][0]);
  const rightAngle = Math.atan2(typingTap[boneIndex(type, 'foreleg_R')][1],
    typingTap[boneIndex(type, 'foreleg_R')][0]);
  assert.ok(leftAngle * rightAngle < 0, 'typing forelegs tap in opposite directions');
});

test('dog walk-to-sit preparation keeps the current blended gait frame cadence', async () => {
  const { pet, rigs, draws } = await loadDogEngine();
  pet.enterMode('walk');
  pet.walkBlend = 0.5;
  pet.walkPhase = 0.5;
  pet.x = 0.5;
  pet.setMode('idle');
  const transition = pet.trans;
  assert.equal(transition.kind, 'sit');

  const walkPeriod = rigs.dog_walk.d.walk.period;
  const walkFrameCount = rigs.dog_walk.frames.length;
  const elapsed = walkPeriod * 0.3;
  pet.t = transition.t0;
  pet.renderTransition(transition, pet.t);
  const startPhase = transition.phase;
  pet.t = transition.t0 + elapsed;
  pet.renderTransition(transition, pet.t);
  const expectedPhase = startPhase + elapsed * pet.walkBlend / walkPeriod;
  const expectedFrame = Math.floor(expectedPhase * walkFrameCount);
  assert.equal(draws.at(-1).key, 'dog_walk');
  assert.equal(draws.at(-1).index, expectedFrame,
    'WalkToSit preparation should advance at the same blend-adjusted gait rate as live walking');

  const expectedPrepare = (1 - startPhase) * walkPeriod / pet.walkBlend;
  assert.ok(Math.abs(transition.prepare - expectedPrepare) < 1e-9,
    'WalkToSit preparation lasts exactly long enough to finish the blended stride');
  pet.t = transition.t0 + expectedPrepare - 1e-6;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).key, 'dog_walk');
  assert.equal(draws.at(-1).index, walkFrameCount - 1,
    'the final preparation instant remains on the last walk frame');

  pet.t = transition.t0 + expectedPrepare;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).key, 'dog_trans');
  assert.equal(draws.at(-1).index, 0,
    'the first transition frame starts exactly when the blended stride completes');
  const expectedFinalX = transition.cutoutStart
    + transition.startDir * pet.walkSpeedPx(rigs.dog_walk) * pet.walkBlend * expectedPrepare / pet.size()[0];
  assert.ok(Math.abs(pet.x - expectedFinalX) < 1e-9,
    'root travel and stride cadence finish at the same preparation boundary');
});

test('dog zero-blend walk-to-sit skips preparation and hands off at the exact clip boundary', async () => {
  const { pet, rigs, draws } = await loadDogEngine();
  pet.enterMode('walk');
  pet.walkBlend = 0;
  pet.walkPhase = 0.5;
  pet.x = 0.5;
  pet.setMode('idle');
  const transition = pet.trans;
  assert.equal(transition.kind, 'sit');

  pet.t = transition.t0;
  pet.renderTransition(transition, pet.t);
  assert.equal(transition.prepare, 0);
  assert.equal(draws.at(-1).key, 'dog_trans');
  assert.equal(draws.at(-1).index, 0, 'zero blend starts the authored sit action immediately');

  const fps = transition.clip.d.fps / (transition.clip.d.exposureFrames || 1);
  const duration = transition.clip.frames.length / fps;
  pet.t = transition.t0 + duration - 1e-6;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(draws.at(-1).key, 'dog_trans');
  assert.equal(draws.at(-1).index, transition.clip.frames.length - 1);

  pet.t = transition.t0 + duration;
  draws.length = 0;
  pet.renderTransition(transition, pet.t);
  assert.equal(pet.mode, 'idle');
  assert.equal(pet.trans, null);
  assert.equal(draws.at(-1).key, rigs.dog_front.key);
  assert.equal(pet.x, 0.5, 'zero blend does not add root travel during preparation');
});

function rendererWidth(pet) {
  return pet.R.cv.clientWidth;
}
