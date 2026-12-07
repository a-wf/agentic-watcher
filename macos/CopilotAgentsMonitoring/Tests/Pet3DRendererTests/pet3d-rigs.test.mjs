import assert from 'node:assert/strict';
import test from 'node:test';
import * as THREE from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/vendor/three.module.js';
import {
  advancePet, applyPetPose, createHitProjector, createPetAnimation, createPetCamera,
  createPetRig, disposePetRig, pokePet, resizePetCamera,
} from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d-rigs.js';

const SPECIES = ['cat', 'dog', 'dragon', 'wolf', 'tiger', 'spider'];
const WIDTH = 240, HEIGHT = 200, MARGIN = 12;
const camera = createPetCamera();
resizePetCamera(camera, WIDTH, HEIGHT);

function css(v) {
  v.project(camera);
  return v.set((v.x + 1) * WIDTH / 2, (1 - v.y) * HEIGHT / 2, v.z);
}

function meshes(root) {
  const result = [];
  root.traverse(node => { if (node.isMesh) result.push(node); });
  return result;
}

function visitVertices(parts, visit) {
  const v = new THREE.Vector3();
  for (const mesh of parts) {
    const positions = mesh.geometry.getAttribute('position');
    for (let i = 0; i < positions.count; i++) {
      visit(css(v.fromBufferAttribute(positions, i).applyMatrix4(mesh.matrixWorld)));
    }
  }
}

function hits(circles, x, y) {
  for (let i = 0; i < circles.length; i += 3) {
    if (Math.hypot(x - circles[i], y - circles[i + 1]) <= circles[i + 2]) return true;
  }
  return false;
}

function verifyFrame(rig, parts, project, label) {
  visitVertices(parts, ({ x, y, z }) => {
    if (!(x >= MARGIN && x <= WIDTH - MARGIN && y >= MARGIN && y <= HEIGHT - MARGIN && z >= -1 && z <= 1)) {
      assert.fail(`${rig.species} ${label}: clipped or inside ${MARGIN}px margin (${x}, ${y}, ${z})`);
    }
  });
  const circles = project(rig, camera, WIDTH, HEIGHT);
  assert.ok(circles.length > 0 && circles.length % 3 === 0 && circles.length / 3 <= 64, label);
  for (let i = 0; i < circles.length; i += 3) {
    const [x, y, r] = circles.slice(i, i + 3);
    assert.ok(Number.isFinite(x) && Number.isFinite(y) && Number.isFinite(r) && r > 0, label);
  }
  for (const x of [4, WIDTH - 4]) {
    for (const y of [4, HEIGHT - 4]) assert.equal(hits(circles, x, y), false, `${label}: corner (${x}, ${y})`);
  }
  // Compare current world-space joint anchors with the native-facing circles,
  // independent of their radius calculations, ordering, or skipped wing patches.
  for (const { node, center } of rig.proxies) {
    if (!center) continue;
    const { x, y } = css(node.localToWorld(center.clone()));
    let found = false;
    for (let i = 0; i < circles.length; i += 3) {
      if (Math.hypot(circles[i] - x, circles[i + 1] - y) <= 0.075) { found = true; break; }
    }
    assert.ok(found && hits(circles, x, y), `${label}: missing current joint proxy at (${x}, ${y})`);
  }
}

for (const species of SPECIES) {
  test(`${species}: real mesh and shadow framing through idle, gait, turns, hop, hold and reduced motion`, t => {
    const rig = createPetRig(species);
    t.after(() => disposePetRig(rig));
    assert.equal(rig.species, species);
    const parts = meshes(rig.root);
    assert.ok(meshes(rig.body).length > 0);
    assert.ok(parts.some(mesh => mesh.parent === rig.root), 'Include the ground shadow in framing');
    const animation = createPetAnimation(rig), project = createHitProjector();
    const frame = (label, dt, reduced = false, held = false) => {
      const pose = advancePet(rig, animation, dt, reduced, held);
      applyPetPose(rig, pose);
      verifyFrame(rig, parts, project, label);
      return pose;
    };
    const start = { ...frame('initial idle', 0) };
    let walked = false, turned = false, returned = false;
    let walkJointMoved = false;
    const initialKnee = rig.legs[0].knee.rotation.z;
    for (let i = 1; i <= 160; i++) {
      const pose = frame(`cycle at ${(i * 0.08).toFixed(2)}s`, 0.08);
      walked ||= pose.step > 0.9 && pose.x > start.x + 0.1;
      walkJointMoved ||= pose.step > 0.9 && Math.abs(rig.legs[0].knee.rotation.z - initialKnee) > 0.1;
      turned ||= pose.step === 0 && Math.abs(Math.cos(pose.yaw)) < 0.2;
      returned ||= turned && pose.step > 0.9 && pose.x < 0;
    }
    assert.ok(walked && walkJointMoved && turned && returned, 'Both directions, gait articulation and turns sampled');

    const cycle = animation.cycle;
    const bodyHeight = rig.body.position.y;
    pokePet(animation, false);
    frame('hop ascent', 0.10);
    let pose = frame('hop apex', 0.10);
    assert.ok(pose.hop > 0.95 && rig.body.position.y > bodyHeight + 0.20);
    assert.equal(animation.cycle, cycle, 'Hop suspends local travel');
    for (let i = 0; i < 3; i++) pose = frame(`hop landing ${i}`, 0.08);
    assert.equal(pose.hop, 0);

    const heldX = pose.x;
    frame('hold entry', 0.10, false, true);
    pose = frame('fully held', 0.10, false, true);
    assert.equal(pose.held, 1);
    assert.equal(pose.x, heldX);
    assert.equal(pose.step, 0);
    assert.ok(rig.body.rotation.z > 0.1, 'Held body has visible tilt');
    frame('hold release', 0.10);
    pose = frame('released', 0.10);
    assert.equal(pose.held, 0);

    // Jump before freezing to catch a reset-to-idle instead of an exact pose freeze.
    pokePet(animation, false);
    pose = frame('mid-hop before freeze', 0.1);
    assert.ok(pose.hop > 0);
    const snapshot = () => parts.map(mesh => mesh.matrixWorld.toArray());
    const transforms = snapshot(), frozenHits = [...project(rig, camera, WIDTH, HEIGHT)];
    const time = animation.time;
    frame('paused (no elapsed time)', 0);
    assert.deepEqual(snapshot(), transforms);

    pokePet(animation, true);
    frame('reduced-motion glow', 0.10, true, true);
    assert.ok(rig.glow.emissive.r > 0 && rig.glow.emissive.g > 0);
    for (let i = 0; i < 5; i++) frame(`reduce-motion glow decay ${i}`, 0.10, true, true);
    assert.equal(rig.glow.emissive.r, 0);
    assert.equal(animation.time, time);
    assert.deepEqual(snapshot(), transforms, 'Reduced motion must not move even during poke/hold');
    assert.deepEqual(project(rig, camera, WIDTH, HEIGHT), frozenHits);
    frame('motion resumes', 0.10);
    assert.notDeepEqual(snapshot(), transforms);
  });
}

function cross(a, b, c) {
  return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
}

function convexHull(points) {
  const sorted = points.sort((a, b) => a.x - b.x || a.y - b.y);
  function half(vertices) {
    const edge = [];
    for (const v of vertices) {
      while (edge.length >= 2 && cross(edge.at(-2), edge.at(-1), v) <= 0) edge.pop();
      edge.push(v);
    }
    return edge.slice(0, -1);
  }
  return [...half(sorted), ...half(sorted.reverse())];
}

for (const species of ['dragon', 'spider']) {
  test(`${species}: large gaps within the real wing or leg span are not hittable`, t => {
    const rig = createPetRig(species);
    t.after(() => disposePetRig(rig));
    const animation = createPetAnimation(rig), project = createHitProjector();
    const body = meshes(rig.body); // Exclude the deliberately non-interactive ground shadow.
    const limbs = species === 'dragon'
      ? rig.wings.flatMap(wing => meshes(wing.inner))
      : rig.legs.flatMap(leg => meshes(leg.base));
    const ray = new THREE.Raycaster();
    const screen = new THREE.Vector2();
    function visibleAt(x, y) {
      ray.setFromCamera(screen.set(2 * x / WIDTH - 1, 1 - 2 * y / HEIGHT), camera);
      return ray.intersectObjects(body, false).length !== 0;
    }

    let gaps = 0, occupied = 0;
    const wrongHits = [];
    for (let i = 0; i < 160; i++) {
      const pose = advancePet(rig, animation, 0.08);
      if (Math.abs(Math.cos(pose.yaw)) >= 0.22) continue; // Frontal/rear turns spread the appendages.
      applyPetPose(rig, pose);
      const circles = project(rig, camera, WIDTH, HEIGHT);
      const points = [];
      visitVertices(limbs, ({ x, y }) => points.push({ x, y }));
      const hull = convexHull(points);
      assert.ok(hull.length >= 3);
      const xs = hull.map(p => p.x), ys = hull.map(p => p.y);
      for (let x = Math.ceil(Math.min(...xs)); x < Math.max(...xs); x += 3) {
        for (let y = Math.ceil(Math.min(...ys)); y < Math.max(...ys); y += 3) {
          if (hull.some((p, j) => cross(p, hull[(j + 1) % hull.length], { x, y }) <= 0)) continue;
          if (visibleAt(x, y)) { occupied++; continue; }
          // Sample an eight-direction ring around the point. Ignore thin gaps
          // and the intentionally approximate soft edges of the hit silhouette.
          const clear = Array.from({ length: 8 }, (_, k) => k * Math.PI / 4)
            .every(a => !visibleAt(x + 7 * Math.cos(a), y + 7 * Math.sin(a)));
          if (!clear) continue;
          gaps++;
          if (hits(circles, x, y)) wrongHits.push({ x, y, yaw: pose.yaw.toFixed(3) });
        }
      }
    }
    assert.ok(gaps >= 5 && occupied >= 5, `Expected genuine openings and visible model: ${gaps} / ${occupied}`);
    assert.equal(wrongHits.length, 0, `Hit ${wrongHits.length}/${gaps} large gaps, e.g. ${JSON.stringify(wrongHits.slice(0, 6))}`);
  });
}

function visitDragonWingFrames(t, check) {
  const rig = createPetRig('dragon');
  t.after(() => disposePetRig(rig));
  const body = meshes(rig.body);
  const membranes = rig.wings.flatMap(({ inner }) => meshes(inner)).filter(mesh => mesh.geometry.type === 'BufferGeometry');
  assert.equal(membranes.length, 4, 'Both pairs of articulated membrane meshes are present');
  const triangles = membranes.flatMap(mesh => {
    const { index } = mesh.geometry, positions = mesh.geometry.getAttribute('position');
    return Array.from({ length: index.count / 3 }, (_, faceIndex) => ({
      mesh, faceIndex, vertices: [0, 1, 2].map(i => new THREE.Vector3()
        .fromBufferAttribute(positions, index.getX(faceIndex * 3 + i))),
    }));
  });
  const ray = new THREE.Raycaster(), screen = new THREE.Vector2();
  function front(x, y) {
    ray.setFromCamera(screen.set(2 * x / WIDTH - 1, 1 - 2 * y / HEIGHT), camera);
    return ray.intersectObjects(body, false)[0];
  }
  const project = createHitProjector();
  const bodyOnly = { ...rig, proxies: rig.proxies.filter(proxy => !proxy.triangle) };
  const projectBodyOnly = createHitProjector();
  const frames = [
    ['idle', 0], ['idle', 7],
    ...[5.68, 5.80, 5.92, 6.04, 6.16, 11.86, 11.98, 12.10, 12.22, 12.34].map(at => ['turn', at]),
    ['hop', 0], ['hop', 5.92], ['held', 0], ['held', 12.10],
  ];
  for (const [kind, at] of frames) {
    const anim = createPetAnimation(rig);
    for (let elapsed = 0; elapsed < at - 0.00001; ) {
      const dt = Math.min(0.1, at - elapsed);
      advancePet(rig, anim, dt);
      elapsed += dt;
    }
    if (kind === 'hop') pokePet(anim, false);
    for (let i = 0; i < 2; i++) advancePet(rig, anim, kind === 'hop' || kind === 'held' ? 0.1 : 0, false, kind === 'held');
    if (kind === 'hop') assert.ok(anim.pose.hop > 0.95);
    if (kind === 'held') assert.equal(anim.pose.held, 1);
    applyPetPose(rig, anim.pose);
    const projected = triangles.map(({ mesh, faceIndex, vertices }) => ({
      mesh, faceIndex, points: vertices.map(v => css(mesh.localToWorld(v.clone()))),
    }));
    check({
      kind, label: `${kind}@${at}s yaw=${anim.pose.yaw.toFixed(3)}`, projected, front,
      circles: project(rig, camera, WIDTH, HEIGHT), bodyCircles: projectBodyOnly(bodyOnly, camera, WIDTH, HEIGHT),
    });
  }
}

test('dragon: membrane-first ray hits are routed across tips, edges, interiors and narrow poses', t => {
  const totals = new Map();
  const samples = [];
  // Barycentric lattice reaches within 2.5% of the true mesh vertices and edges.
  // Screen-pixel grids alone would miss visibly thin, oblique triangles.
  for (let i = 0; i <= 12; i++) {
    for (let j = 0; j <= 12 - i; j++) {
      samples.push([i, j, 12 - i - j].map(k => 0.025 + 0.925 * k / 12));
    }
  }
  visitDragonWingFrames(t, ({ kind, label, projected, front, circles, bodyCircles }) => {
    for (const { mesh, faceIndex, points: [a, b, c] } of projected) {
      const span = Math.max(Math.hypot(a.x - b.x, a.y - b.y), Math.hypot(b.x - c.x, b.y - c.y),
        Math.hypot(c.x - a.x, c.y - a.y));
      const altitude = Math.abs(cross(a, b, c)) / span;
      if (altitude < 0.01) continue; // Discard effectively degenerate faces only.
      for (const weights of samples) {
        const [u, v, w] = weights;
        const x = a.x * u + b.x * v + c.x * w, y = a.y * u + b.y * v + c.y * w;
        const first = front(x, y);
        // Require true, unoccluded membrane, not ribs, shoulder, body, or another triangle.
        // Requiring coverage beyond the legacy body circles makes this test sensitive to the wing fix.
        if (first?.object !== mesh || first.faceIndex !== faceIndex || hits(bodyCircles, x, y)) continue;
        const feature = Math.max(...weights) > 0.84 ? 'tip' : Math.min(...weights) < 0.1 ? 'edge' : 'interior';
        const keys = [kind, feature, label];
        if (altitude <= 2) keys.push('narrow ≤2px');
        let distance = Infinity;
        for (let i = 0; i < circles.length; i += 3) {
          distance = Math.min(distance, Math.hypot(x - circles[i], y - circles[i + 1]) - circles[i + 2]);
        }
        for (const key of keys) {
          if (!totals.has(key)) totals.set(key, { count: 0, misses: 0, worst: 0, example: '' });
          const total = totals.get(key);
          total.count++;
          if (distance <= 0) continue;
          total.misses++;
          if (distance <= total.worst) continue;
          total.worst = distance;
          total.example = `${label} at (${x.toFixed(2)}, ${y.toFixed(2)}), projected altitude ${altitude.toFixed(2)}px`;
        }
      }
    }
  });
  const groups = ['idle', 'turn', 'hop', 'held', 'tip', 'edge', 'interior', 'narrow ≤2px'];
  const details = ([name, { count, misses, worst, example }]) =>
    `${name}: ${misses}/${count} missed, farthest ${worst.toFixed(2)}px${example ? ` (${example})` : ''}`;
  for (const group of groups) assert.ok(totals.get(group)?.count >= 20, `Insufficient visible ${group} samples`);
  t.diagnostic(groups.map(group => details([group, totals.get(group)])).join('\n'));
  // Up to one CSS pixel of residual error covers a raster edge sample; it
  // does not excuse deeper holes or a systematically missed narrow membrane.
  const failed = [...totals].filter(([, { count, misses, worst }]) => worst > 1 || (count >= 20 && misses / count > 0.05));
  assert.equal(failed.length, 0, failed.map(details).join('\n'));
});

function distanceToTriangle(p, [a, b, c]) {
  const sides = [cross(a, b, p), cross(b, c, p), cross(c, a, p)];
  if (sides.every(side => side >= 0) || sides.every(side => side <= 0)) return 0;
  return Math.min(...[[a, b], [b, c], [c, a]].map(([start, end]) => {
    const dx = end.x - start.x, dy = end.y - start.y;
    const u = Math.max(0, Math.min(1, ((p.x - start.x) * dx + (p.y - start.y) * dy) / (dx * dx + dy * dy || 1)));
    return Math.hypot(p.x - (start.x + u * dx), p.y - (start.y + u * dy));
  }));
}

test('dragon: extra wing hits in nearby clear air stay within the 6px silhouette slop', t => {
  // Use actual 2D distance to the rendered membrane geometry, not the
  // projector's fit. 0.13px accounts for rounding two center axes and radius to tenths.
  const limit = 6.13;
  let near = 0, beyond = 0, extra = 0, worst = 0, escaped = 0, example;
  visitDragonWingFrames(t, ({ label, projected, front, circles, bodyCircles }) => {
    const xs = projected.flatMap(({ points }) => points.map(p => p.x));
    const ys = projected.flatMap(({ points }) => points.map(p => p.y));
    for (let x = Math.floor(Math.min(...xs) - 10); x <= Math.max(...xs) + 10; x++) {
      for (let y = Math.floor(Math.min(...ys) - 10); y <= Math.max(...ys) + 10; y++) {
        const distance = Math.min(...projected.map(({ points }) => distanceToTriangle({ x, y }, points)));
        if (distance === 0 || hits(bodyCircles, x, y) || front(x, y)) continue;
        if (distance <= limit) near++;
        else beyond++;
        if (!hits(circles, x, y)) continue;
        extra++;
        if (distance > limit) escaped++;
        if (distance > worst) {
          worst = distance;
          example = `${label} at (${x}, ${y})`;
        }
      }
    }
  });
  assert.ok(near >= 100 && beyond >= 100, `Expected clear air on both sides of slop bound: ${near}/${beyond}`);
  t.diagnostic(`${extra}/${near + beyond} air points routed by wings; farthest ${worst.toFixed(2)}px (${example})`);
  assert.equal(escaped, 0, `${escaped} air points exceeded ${limit}px; farthest ${worst.toFixed(2)}px (${example})`);
});

test('species differ in rendered structure, not just material or animation constants', t => {
  const rigs = Object.fromEntries(SPECIES.map(name => [name, createPetRig(name)]));
  t.after(() => Object.values(rigs).forEach(disposePetRig));
  const { cat, tiger, dog, wolf, dragon, spider } = rigs;
  function localEarY(ear) {
    // Project no palette data: measure the first rendered ear mesh relative to its attachment.
    const mesh = meshes(ear.node)[0];
    const positions = mesh.geometry.getAttribute('position'), v = new THREE.Vector3();
    return Array.from({ length: positions.count }, (_, i) => v.fromBufferAttribute(positions, i).applyMatrix4(mesh.matrix).y);
  }
  assert.ok(dog.ears.every(ear => Math.min(...localEarY(ear)) < -0.30));
  assert.ok(wolf.ears.every(ear => Math.min(...localEarY(ear)) > -0.07 && Math.max(...localEarY(ear)) > 0.25));
  assert.ok(cat.ears.every(ear => meshes(ear.node)[0].geometry.type === 'ConeGeometry'));
  assert.ok(tiger.ears.every(ear => meshes(ear.node)[0].geometry.type === 'SphereGeometry'));
  const shapedSurfaces = rig => meshes(rig.body).filter(mesh => mesh.geometry.type === 'BufferGeometry');
  assert.equal(shapedSurfaces(cat).length, 0);
  assert.ok(shapedSurfaces(tiger).length >= 8, 'Tiger has modeled stripe surfaces');
  assert.ok(dragon.wings.length === 2 && dragon.wings.every(w => meshes(w.outer).length > 0));
  assert.equal(spider.legs.filter(l => meshes(l.base).length > 0).length, 8);
  const signatures = Object.values(rigs).map(rig => meshes(rig.body).map(mesh =>
    [mesh.geometry.type, ...mesh.matrixWorld.elements].join(',')).join(';')
  );
  assert.equal(new Set(signatures).size, SPECIES.length);
});

test('unknown species tokens fall back to cat, not resource names', () => {
  for (const token of [undefined, 'Cat', 'dog.js', 'constructor', 'cat/../dragon', {}]) {
    const rig = createPetRig(token);
    try { assert.equal(rig.species, 'cat'); }
    finally { disposePetRig(rig); }
  }
});

test('repeated teardown disposes each owned geometry and material exactly once for all species', () => {
  for (const species of SPECIES) {
    const rig = createPetRig(species);
    const scene = new THREE.Scene().add(rig.root);
    const owned = new Set([...rig.geometries, ...rig.materials]);
    for (const mesh of meshes(rig.root)) {
      assert.ok(owned.has(mesh.geometry) && owned.has(mesh.material), `${species}: mesh resources tracked`);
    }
    const events = new Map(Array.from(owned, resource => [resource, 0]));
    for (const resource of owned) {
      resource.addEventListener('dispose', () => events.set(resource, events.get(resource) + 1));
    }
    try {
      disposePetRig(rig);
      disposePetRig(rig);
      assert.ok([...events.values()].every(count => count === 1), `${species}: resource leak or double disposal`);
      assert.equal(scene.children.length, 0);
      assert.equal(rig.root.children.length, 0);
      assert.deepEqual(createHitProjector()(rig, camera, WIDTH, HEIGHT), []);
    } finally { disposePetRig(rig); }
  }
});
