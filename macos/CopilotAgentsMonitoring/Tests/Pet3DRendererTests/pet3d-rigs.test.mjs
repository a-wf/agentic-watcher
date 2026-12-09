import assert from 'node:assert/strict';
import test from 'node:test';
import * as THREE from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/vendor/three.module.js';
import {
  advancePet, applyPetPose, createHitProjector, createPetAnimation, createPetCamera,
  createPetRig, disposePetRig, playPetCue, pokePet, resizePetCamera, setPetPosture,
} from '../../Sources/CopilotAgentsMonitoring/Resources/Pet3D/pet3d-rigs.js';
import { boot } from './native-interaction-fixture.mjs';

const SPECIES = ['cat', 'dog', 'dragon', 'wolf', 'tiger', 'spider', 'owl'];
const WIDTH = 240, HEIGHT = 200, MARGIN = 12;
const camera = createPetCamera();
resizePetCamera(camera, WIDTH, HEIGHT);

// Measure a characteristic articulation, not the common breathing/head sway.
const gesture = {
  cat: ['tail flick', rig => rig.tail.at(-1).joint.rotation.z, 0.14],
  dog: ['head tilt', rig => rig.head.rotation.x, 0.18],
  wolf: ['chin lift', rig => rig.head.rotation.z, 0.22],
  tiger: ['yawn', rig => rig.jaw.rotation.z, 0.30],
  dragon: ['wing stretch', rig => rig.wings[0].inner.rotation.x, 0.30],
  spider: ['leg tap', rig => {
    const y = leg => rig.legs[leg].ankle.getWorldPosition(new THREE.Vector3()).y;
    return y(1) - y(0); // Differencing removes whole-body breathing.
  }, 0.045],
  owl: ['head swivel', rig => rig.head.rotation.y, 0.90],
};

function css(v) {
  v.project(camera);
  return v.set((v.x + 1) * WIDTH / 2, (1 - v.y) * HEIGHT / 2, v.z);
}

function meshes(root) {
  const result = [];
  root.traverse(node => { if (node.isMesh) result.push(node); });
  return result;
}

function worldMatrices(root) {
  const result = [];
  root.traverse(node => result.push(node.matrixWorld.toArray()));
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
  test(`${species}: mesh and shadow framing through idle, hop, hold, greetings and reduced motion`, t => {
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
    const start = { ...frame('initial rest', 0) };
    const rootAt = rig.root.position.clone(), headYaw = rig.head.rotation.y;
    const restingOrientation = rig.root.getWorldQuaternion(new THREE.Quaternion());
    const currentOrientation = new THREE.Quaternion();
    const [gestureName, measure, range] = gesture[species];
    let lowest = measure(rig), highest = lowest;
    let articulated = false;
    // Longer than one idle-gesture period: the pet stays where it sits.
    for (let i = 1; i <= 160; i++) {
      const pose = frame(`idle at ${(i * 0.08).toFixed(2)}s`, 0.08);
      assert.equal(pose.x, start.x, 'Idle never travels');
      assert.equal(pose.yaw, start.yaw, 'Idle never turns away');
      assert.ok(rig.root.position.equals(rootAt), 'No translational drift');
      assert.ok(rig.root.getWorldQuaternion(currentOrientation).equals(restingOrientation),
        `Rendered root orientation stays at rest on idle frame ${i}`);
      articulated ||= Math.abs(rig.head.rotation.y - headYaw) > 0.05;
      const value = measure(rig);
      lowest = Math.min(lowest, value);
      highest = Math.max(highest, value);
    }
    assert.ok(articulated, 'Subtle idle articulation sampled');
    assert.ok(highest - lowest >= range, `Expected a distinct ${gestureName}, saw range ${highest - lowest}`);

    const bodyHeight = rig.body.position.y;
    pokePet(animation, false);
    frame('hop ascent', 0.10);
    let pose = frame('hop apex', 0.10);
    assert.ok(pose.hop > 0.95 && rig.body.position.y > bodyHeight + 0.20);
    assert.equal(pose.x, start.x, 'Hop stays in place');
    for (let i = 0; i < 3; i++) pose = frame(`hop landing ${i}`, 0.08);
    assert.equal(pose.hop, 0);

    const heldX = pose.x;
    frame('hold entry', 0.10, false, true);
    pose = frame('fully held', 0.10, false, true);
    assert.equal(pose.held, 1);
    assert.equal(pose.x, heldX);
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
    for (const kind of ['greet', 'wave_bow', 'wave_bounce']) {
      assert.ok(playPetCue(animation, kind, 1.8));
      for (let i = 1; i <= 37; i++) frame(`${kind} at ${(i * 0.05).toFixed(2)}s`, 0.05);
    }
  });

  test(`${species}: a hop and greeting return to the same-time resting pose`, t => {
    const rig = createPetRig(species), control = createPetRig(species);
    t.after(() => { disposePetRig(rig); disposePetRig(control); });
    const animation = createPetAnimation(rig), idle = createPetAnimation(control);
    function advance(count) {
      for (let i = 0; i < count; i++) {
        applyPetPose(rig, advancePet(rig, animation, 0.05));
        applyPetPose(control, advancePet(control, idle, 0.05));
        assert.deepEqual(rig.root.position.toArray(), control.root.position.toArray(), 'No reaction moves the root');
      }
    }

    pokePet(animation, false);
    advance(4);
    assert.ok(animation.pose.hop > 0.95 && rig.body.position.y > control.body.position.y + 0.20);
    advance(10);
    assert.deepEqual(worldMatrices(rig.root), worldMatrices(control.root), 'Hop settles without residual offsets');

    assert.equal(playPetCue(animation, 'wave_bow', 1.8), true);
    advance(9);
    assert.notEqual(rig.root.rotation.y, control.root.rotation.y, 'Greeting briefly turns the rig');
    advance(32);
    assert.equal(animation.cue, null);
    assert.deepEqual(worldMatrices(rig.root), worldMatrices(control.root), 'Greeting restores neutral orientation and joints');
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

function projectedMeshTriangles(parts, visibleSidesOnly = false) {
  const triangles = [];
  for (const mesh of parts) {
    const { index } = mesh.geometry, positions = mesh.geometry.getAttribute('position');
    const vertices = Array.from({ length: positions.count }, (_, i) =>
      css(new THREE.Vector3().fromBufferAttribute(positions, i).applyMatrix4(mesh.matrixWorld)));
    for (let i = 0; i < (index?.count ?? positions.count); i += 3) {
      const a = vertices[index ? index.getX(i) : i];
      const b = vertices[index ? index.getX(i + 1) : i + 1];
      const c = vertices[index ? index.getX(i + 2) : i + 2];
      if (visibleSidesOnly) {
        // CSS Y points down, so a CCW front face has negative signed area.
        const area = cross(a, b, c) * Math.sign(mesh.matrixWorld.determinant());
        if (area === 0 || (area > 0 && mesh.material.side === THREE.FrontSide) ||
          (area < 0 && mesh.material.side === THREE.BackSide)) continue;
      }
      triangles.push({
        points: [a, b, c],
        minX: Math.min(a.x, b.x, c.x), maxX: Math.max(a.x, b.x, c.x),
        minY: Math.min(a.y, b.y, c.y), maxY: Math.max(a.y, b.y, c.y),
      });
    }
  }
  return triangles;
}

for (const species of ['dragon', 'spider']) {
  test(`${species}: large gaps within the real wing or leg span are not hittable`, t => {
    const rig = createPetRig(species);
    t.after(() => disposePetRig(rig));
    const project = createHitProjector();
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

    function* restingPoses() {
      const animation = createPetAnimation(rig);
      // Sample an entire idle-gesture period without overriding the default camera or yaw.
      for (let i = 0; i <= 90; i++) {
        const pose = advancePet(rig, animation, i === 0 ? 0 : 0.1);
        if (i % 15 === 0) yield pose;
      }
    }

    function* frontalGreetingPoses() {
      const animation = createPetAnimation(rig);
      for (let i = 0; i < 320; i++) {
        // Only a greeting turns the resting pet; frontal views spread the appendages.
        if (!animation.cue) playPetCue(animation, 'wave_bow', 2);
        const pose = advancePet(rig, animation, 0.04);
        if (Math.abs(Math.cos(pose.yaw)) < 0.22) yield pose;
      }
    }

    function verifyGaps(view, poses) {
      const clearance = 7;
      let gaps = 0, occupied = 0;
      const wrongHits = [];
      for (const pose of poses) {
        applyPetPose(rig, pose);
        const circles = project(rig, camera, WIDTH, HEIGHT);
        const points = [];
        visitVertices(limbs, ({ x, y }) => points.push({ x, y }));
        const hull = convexHull(points);
        assert.ok(hull.length >= 3);
        const xs = hull.map(p => p.x), ys = hull.map(p => p.y);
        const triangles = projectedMeshTriangles(body);
        for (let x = Math.ceil(Math.min(...xs)); x < Math.max(...xs); x += 3) {
          for (let y = Math.ceil(Math.min(...ys)); y < Math.max(...ys); y += 3) {
            const point = { x, y };
            if (hull.some((p, j) => cross(p, hull[(j + 1) % hull.length], point) <= 0)) continue;
            if (visibleAt(x, y)) { occupied++; continue; }
            // Require an actual clear disk: eight ray samples on its rim can miss
            // thin horns or membranes inside the disk or between the rays.
            const adjacent = triangles.some(({ points, minX, maxX, minY, maxY }) =>
              x >= minX - clearance && x <= maxX + clearance &&
              y >= minY - clearance && y <= maxY + clearance &&
              distanceToTriangle(point, points) <= clearance);
            if (adjacent) continue;
            gaps++;
            if (hits(circles, x, y)) wrongHits.push({ x, y, time: pose.time.toFixed(2), yaw: pose.yaw.toFixed(3) });
          }
        }
      }
      assert.ok(gaps >= 5 && occupied >= 5, `${view}: Expected genuine openings and visible model: ${gaps} / ${occupied}`);
      t.diagnostic(`${view}: ${gaps} clear samples at >${clearance}px from the mesh; ${occupied} occupied samples`);
      assert.equal(wrongHits.length, 0, `${view}: Hit ${wrongHits.length}/${gaps} large gaps, e.g. ${JSON.stringify(wrongHits.slice(0, 6))}`);
    }

    verifyGaps('resting view', restingPoses());
    verifyGaps('frontal greeting', frontalGreetingPoses());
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
  // Idle includes the wing stretch (~2.2-3.8 s into each 8.98 s period);
  // greeting frames sample the turn through a frontal view and back.
  const frames = [
    ['idle', 0], ['idle', 3], ['idle', 7],
    ...[0.12, 0.2, 0.28, 0.36, 0.44, 1.0, 1.56, 1.64, 1.72, 1.8, 1.88].map(at => ['greet', at]),
    ['hop', 0], ['hop', 3], ['held', 0], ['held', 7],
  ];
  for (const [kind, at] of frames) {
    const anim = createPetAnimation(rig);
    if (kind === 'greet') playPetCue(anim, 'wave_bow', 2);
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
  const groups = ['idle', 'greet', 'hop', 'held', 'tip', 'edge', 'interior', 'narrow ≤2px'];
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
  if (cross(a, b, c) !== 0 && (sides.every(side => side >= 0) || sides.every(side => side <= 0))) return 0;
  return Math.min(...[[a, b], [b, c], [c, a]].map(([start, end]) => {
    const dx = end.x - start.x, dy = end.y - start.y;
    const u = Math.max(0, Math.min(1, ((p.x - start.x) * dx + (p.y - start.y) * dy) / (dx * dx + dy * dy || 1)));
    return Math.hypot(p.x - (start.x + u * dx), p.y - (start.y + u * dy));
  }));
}

function compareSilhouette(parts, circles, maxSlop, maxMiss = 0) {
  // Sample CSS pixel centers, independently of the proxy's mesh/joint mapping.
  // The ground contact shadow isn't interactive; the owl's perch is.
  const visible = new Uint8Array(WIDTH * HEIGHT);
  const routed = new Uint8Array(visible.length);
  const boxSize = 8, columns = Math.ceil(WIDTH / boxSize), rows = Math.ceil(HEIGHT / boxSize);
  const nearby = Array.from({ length: columns * rows }, () => []);
  const box = value => Math.floor(value / boxSize);
  const triangles = projectedMeshTriangles(parts, true);
  for (const triangle of triangles) {
    const { points: [a, b, c], minX, maxX, minY, maxY } = triangle;
    for (let y = Math.max(0, Math.ceil(minY - 0.5)); y < HEIGHT && y + 0.5 <= maxY; y++) {
      for (let x = Math.max(0, Math.ceil(minX - 0.5)); x < WIDTH && x + 0.5 <= maxX; x++) {
        const index = y * WIDTH + x;
        if (visible[index]) continue;
        const p = { x: x + 0.5, y: y + 0.5 };
        const ab = cross(a, b, p), bc = cross(b, c, p), ca = cross(c, a, p);
        if ((ab >= 0 && bc >= 0 && ca >= 0) || (ab <= 0 && bc <= 0 && ca <= 0)) visible[index] = 1;
      }
    }
    for (let row = Math.max(0, box(minY - maxSlop)); row < rows && row <= box(maxY + maxSlop); row++) {
      for (let col = Math.max(0, box(minX - maxSlop)); col < columns && col <= box(maxX + maxSlop); col++) {
        nearby[row * columns + col].push(triangle);
      }
    }
  }
  for (let i = 0; i < circles.length; i += 3) {
    const [cx, cy, radius] = circles.slice(i, i + 3);
    for (let y = Math.max(0, Math.ceil(cy - radius - 0.5)); y < HEIGHT && y + 0.5 <= cy + radius; y++) {
      for (let x = Math.max(0, Math.ceil(cx - radius - 0.5)); x < WIDTH && x + 0.5 <= cx + radius; x++) {
        if (Math.hypot(x + 0.5 - cx, y + 0.5 - cy) <= radius) routed[y * WIDTH + x] = 1;
      }
    }
  }
  let occupied = 0, misses = 0, escaped = 0, firstMiss, firstEscape;
  for (let y = 0; y < HEIGHT; y++) {
    for (let x = 0; x < WIDTH; x++) {
      const i = y * WIDTH + x;
      if (visible[i]) {
        occupied++;
        if (!routed[i]) {
          if (maxMiss > 0 && circles.some((cx, j) => j % 3 === 0 &&
            Math.hypot(x + 0.5 - cx, y + 0.5 - circles[j + 1]) <= circles[j + 2] + maxMiss)) continue;
          misses++;
          firstMiss ??= `${x + 0.5}, ${y + 0.5}`;
        }
      } else if (routed[i]) {
        const p = { x: x + 0.5, y: y + 0.5 };
        const candidates = nearby[Math.floor(y / boxSize) * columns + Math.floor(x / boxSize)];
        if (candidates.some(({ points, minX, maxX, minY, maxY }) =>
          p.x >= minX - maxSlop && p.x <= maxX + maxSlop &&
          p.y >= minY - maxSlop && p.y <= maxY + maxSlop &&
          distanceToTriangle(p, points) <= maxSlop)) continue;
        escaped++;
        if (!firstEscape) {
          let distance = Infinity;
          for (const { points } of triangles) distance = Math.min(distance, distanceToTriangle(p, points));
          firstEscape = `${p.x}, ${p.y} (${distance.toFixed(2)}px)`;
        }
      }
    }
  }
  return { occupied, misses, escaped, firstMiss, firstEscape };
}

test('spider: the abdomen stays hittable at both breathing extrema in neutral and verified idle', t => {
  const rig = createPetRig('spider'), project = createHitProjector();
  t.after(() => disposePetRig(rig));
  const body = meshes(rig.body);
  const abdomen = rig.breath.find(({ mesh }) => !mesh.isMesh)?.mesh;
  assert.ok(abdomen && meshes(abdomen).length > 1, 'Include both the abdomen and its markings');
  const isAbdomen = new Set(meshes(abdomen));
  const ray = new THREE.Raycaster(), screen = new THREE.Vector2();
  const point = (x, y) => {
    ray.setFromCamera(screen.set(2 * x / WIDTH - 1, 1 - 2 * y / HEIGHT), camera);
    return ray.intersectObjects(body, false)[0]?.object;
  };
  const legPoints = [];
  function verify(label, pose) {
    applyPetPose(rig, pose);
    verifyFrame(rig, meshes(rig.root), project, label);
    const circles = project(rig, camera, WIDTH, HEIGHT);
    const result = compareSilhouette(body, circles, 6.13, 1);
    assert.equal(result.misses, 0, `${label}: >1px miss, first ${result.firstMiss}`);
    assert.equal(result.escaped, 0, `${label}: >6.13px overshoot, first ${result.firstEscape}`);

    // Demand visible abdomen rays, including points close to its exposed edge.
    // The rest of the model cannot satisfy the abdomen sample floors.
    const bounds = { left: Infinity, right: -Infinity, top: Infinity, bottom: -Infinity };
    visitVertices([...isAbdomen], ({ x, y }) => {
      bounds.left = Math.min(bounds.left, x); bounds.right = Math.max(bounds.right, x);
      bounds.top = Math.min(bounds.top, y); bounds.bottom = Math.max(bounds.bottom, y);
    });
    let exposed = 0, edge = 0;
    for (let y = Math.ceil(bounds.top); y < bounds.bottom; y += 2) {
      for (let x = Math.ceil(bounds.left); x < bounds.right; x += 2) {
        if (!isAbdomen.has(point(x, y))) continue;
        exposed++;
        if ([point(x - 2, y), point(x + 2, y), point(x, y - 2), point(x, y + 2)]
          .some(mesh => !isAbdomen.has(mesh))) edge++;
        assert.ok(circles.some((cx, j) => j % 3 === 0 &&
          Math.hypot(x - cx, y - circles[j + 1]) <= circles[j + 2] + 1), `${label}: abdomen miss at (${x}, ${y})`);
      }
    }
    assert.ok(exposed >= 100 && edge >= 10, `${label}: meaningful abdomen sample ${exposed}/${edge}`);

    legPoints.length = 0;
    visitVertices(rig.legs.flatMap(({ base }) => meshes(base)), ({ x, y }) => legPoints.push({ x, y }));
    const hull = convexHull(legPoints);
    const triangles = projectedMeshTriangles(body);
    let gaps = 0;
    for (let y = Math.ceil(Math.min(...hull.map(p => p.y))); y < Math.max(...hull.map(p => p.y)); y += 3) {
      for (let x = Math.ceil(Math.min(...hull.map(p => p.x))); x < Math.max(...hull.map(p => p.x)); x += 3) {
        const p = { x, y };
        if (hull.some((a, i) => cross(a, hull[(i + 1) % hull.length], p) <= 0)) continue;
        if (triangles.some(({ points, minX, maxX, minY, maxY }) =>
          x >= minX - 7 && x <= maxX + 7 && y >= minY - 7 && y <= maxY + 7 &&
          distanceToTriangle(p, points) <= 7)) continue;
        gaps++;
        assert.equal(hits(circles, x, y), false, `${label}: a clear leg gap routed at (${x}, ${y})`);
      }
    }
    assert.ok(gaps >= 5, `${label}: must inspect genuine leg gaps`);
    t.diagnostic(`${label}: ${exposed} abdomen rays (${edge} near edge), ${gaps} clear leg gaps`);
  }

  for (const posture of ['neutral', 'idle']) {
    const animation = createPetAnimation(rig);
    assert.ok(setPetPosture(animation, posture));
    const times = [Math.PI / 2, 3 * Math.PI / 2].map(phase => phase / rig.motion.breath);
    for (const [index, time] of times.entries()) {
      while (animation.time < time - 1e-8) advancePet(rig, animation, Math.min(0.1, time - animation.time));
      const pose = animation.pose;
      assert.equal(pose.rest, posture === 'idle' ? 1 : 0);
      verify(`${posture} ${index === 0 ? 'inhaled' : 'exhaled'}`, pose);
      assert.ok(index === 0 ? abdomen.scale.x > 1.02 : abdomen.scale.x < 0.98,
        'The actual abdomen mesh must reach both sides of its breathing range');
    }
  }
});

for (const species of SPECIES) {
  test(`${species}: hit circles cover the sampled silhouette without excessive overshoot`, t => {
    const rig = createPetRig(species), project = createHitProjector();
    t.after(() => disposePetRig(rig));
    const parts = meshes(rig.root).filter(mesh => mesh.parent !== rig.root || !mesh.material.transparent);
    const animation = createPetAnimation(rig);
    const failures = [];
    function sample(label) {
      applyPetPose(rig, animation.pose);
      const circles = project(rig, camera, WIDTH, HEIGHT);
      const { occupied, misses, escaped, firstMiss, firstEscape } = compareSilhouette(parts, circles, 6.13);
      assert.ok(occupied > 0 && circles.length > 0 && circles.length / 3 <= 64, `${label}: nonempty model and <=64 circles`);
      if (misses || escaped) failures.push(`${label}: ${misses}/${occupied} visible points missed` +
        `${firstMiss ? ` (first ${firstMiss})` : ''}; ${escaped} hits >6.13px outside the mesh` +
        `${firstEscape ? ` (first ${firstEscape})` : ''}`);
    }
    function advance(count, held = false) {
      for (let i = 0; i < count; i++) advancePet(rig, animation, 0.1, false, held);
    }
    sample('rest');
    for (let i = 1; i <= 3; i++) {
      advance(23);
      sample(`idle ${i}`);
    }
    pokePet(animation, false);
    advance(2);
    sample('hop apex');
    advance(2, true);
    sample('held');
    advance(2);
    for (const kind of ['greet', 'wave_bow', 'wave_bounce']) {
      assert.ok(playPetCue(animation, kind, 1.8));
      advance(2);
      sample(`${kind} entry`);
      advance(7);
      sample(`${kind} midpoint`);
    }
    assert.equal(failures.length, 0, failures.join('\n'));
  });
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
  const { cat, tiger, dog, wolf, dragon, spider, owl } = rigs;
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
  assert.ok(owl.flaps.length === 2 && owl.legs.length === 0, 'Owl has folded wings, not legs');
  assert.ok(meshes(owl.root).filter(mesh => mesh.parent === owl.root).length > 1, 'Owl perch beside the shadow');
  assert.ok(meshes(dog.body).some(mesh => mesh.geometry.type === 'TorusGeometry'), 'Puppy has a modeled collar');
  assert.ok(meshes(tiger.head).some(mesh => mesh.geometry.type === 'BufferGeometry'), 'Stripe surfaces extend onto the face');
  assert.ok(spider.eyes.length > cat.eyes.length, 'Spider has extra modeled eyes');
  const signature = (root, exclude = []) => {
    const inverse = root.matrixWorld.clone().invert();
    return meshes(root).filter(mesh => !exclude.includes(mesh)).map(mesh => {
      const placement = inverse.clone().multiply(mesh.matrixWorld).elements.map(n => n.toFixed(4));
      return [mesh.geometry.type, ...placement].join(',');
    }).sort().join(';');
  };
  const faces = Object.values(rigs).map(rig => signature(rig.head));
  const bodies = Object.values(rigs).map(rig => signature(rig.body, meshes(rig.head)));
  assert.equal(new Set(faces).size, SPECIES.length, 'Faces differ even without color or overall placement');
  assert.equal(new Set(bodies).size, SPECIES.length, 'Bodies differ even without faces, color or overall placement');
});

test('unknown species tokens fall back to cat, not resource names', () => {
  for (const token of [undefined, 'Cat', 'dog.js', 'constructor', 'cat/../dragon', {}]) {
    const rig = createPetRig(token);
    try { assert.equal(rig.species, 'cat'); }
    finally { disposePetRig(rig); }
  }
});

const resourceKinds = [
  ['geometries', THREE.BufferGeometry, 'isBufferGeometry'],
  ['materials', THREE.Material, 'isMaterial'],
  ['textures', THREE.Texture, 'isTexture'],
];

function trackResources(t) {
  const resources = new Map();
  for (const [kind, Base, flag] of resourceKinds) {
    const { prototype } = Base;
    assert.equal(Object.getOwnPropertyDescriptor(prototype, flag), undefined,
      `${Base.name}: expected the constructor to assign ${flag} on the instance`);
    // The vendored base constructors assign these flags immediately after
    // super(). Observe there, before a subclass or caller can dispose the
    // resource, including internal allocations and clones never in the rig.
    Object.defineProperty(prototype, flag, {
      configurable: true,
      set(value) {
        Object.defineProperty(this, flag, { value, writable: true, enumerable: true, configurable: true });
        const record = { kind, disposals: 0 };
        resources.set(this, record);
        this.addEventListener('dispose', () => { record.disposals++; });
      },
    });
    t.after(() => { delete prototype[flag]; });
  }
  return resources;
}

function assertLiveResources(rig, resources) {
  for (const [kind] of resourceKinds) {
    assert.ok(rig[kind].size > 0, `${rig.species}: expected live ${kind}`);
    for (const resource of rig[kind]) {
      const record = resources.get(resource);
      assert.equal(record?.kind, kind, `${rig.species}: missed creation of ${resource.constructor.name}`);
      assert.equal(record.disposals, 0, `${rig.species}: disposed live ${resource.constructor.name} ${resource.uuid}`);
    }
  }
}

function assertDisposedResources(resources, phase) {
  for (const [resource, record] of resources) {
    assert.equal(record.disposals, 1, `${phase}: ${resource.constructor.name} ${resource.uuid} dispose count`);
  }
}

test('all species use valid procedural geometry and dispose created resources exactly once', t => {
  const resources = trackResources(t);
  for (const species of SPECIES) {
    const rig = createPetRig(species);
    const scene = new THREE.Scene().add(rig.root);
    const owned = new Set([...rig.geometries, ...rig.materials, ...rig.textures]);
    const coat = rig.glow;
    assert.ok(coat.isMeshPhysicalMaterial && coat.sheen > 0, `${species}: light-reactive coat`);
    assert.ok(coat.map?.isDataTexture && meshes(rig.body).some(mesh => mesh.material === coat),
      `${species}: visible coat uses generated grain`);
    assert.ok(coat.map.image.data.some((value, index, data) => index % 4 === 0 && value !== data[0]),
      `${species}: grain modulates the coat instead of using a flat texel`);
    for (const mesh of meshes(rig.root)) {
      assert.ok(owned.has(mesh.geometry) && owned.has(mesh.material), `${species}: mesh resources tracked`);
      if (mesh.material.map) {
        assert.ok(owned.has(mesh.material.map) && mesh.material.map.isDataTexture, `${species}: only owned in-memory maps`);
        assert.equal(mesh.geometry.getAttribute('uv').count, mesh.geometry.getAttribute('position').count,
          `${species}: mapped geometry has per-vertex UVs`);
      }
    }
    for (const geometry of rig.geometries) {
      const position = geometry.getAttribute('position');
      assert.ok(position?.count >= 3 && position.itemSize === 3, `${species}: ${geometry.type} positions`);
      for (const attribute of Object.values(geometry.attributes)) {
        assert.equal(attribute.count, position.count, `${species}: ${geometry.type} attribute length`);
        assert.ok(attribute.array.every(Number.isFinite), `${species}: ${geometry.type} finite attributes`);
      }
      const index = geometry.getIndex();
      assert.equal((index?.count ?? position.count) % 3, 0, `${species}: ${geometry.type} complete triangles`);
      if (index) assert.ok(index.array.every(n => n >= 0 && n < position.count), `${species}: ${geometry.type} index bounds`);
    }
    try {
      assertLiveResources(rig, resources);
      disposePetRig(rig);
      disposePetRig(rig);
      assertDisposedResources(resources, species);
      assert.equal(scene.children.length, 0);
      assert.equal(rig.root.children.length, 0);
      assert.deepEqual(createHitProjector()(rig, camera, WIDTH, HEIGHT), []);
    } finally { disposePetRig(rig); }
  }
});

function speciesScript(species) {
  return `Object.defineProperty(window, 'pet3dSpecies', { value: ${JSON.stringify(species)} });`;
}

test('animated species page replacements dispose every created resource exactly once', t => {
  const resources = trackResources(t);
  const pages = [];
  function disposePage(page) {
    page.window.pet3dNative.dispose();
    assert.equal(page.rig.root.parent, null, `${page.rig.species}: detached from the scene`);
    assertDisposedResources(resources, `after disposing ${page.rig.species}`);
  }

  try {
    for (const species of [...SPECIES, 'owl', 'cat']) {
      const previous = pages.at(-1);
      if (previous) disposePage(previous);
      const page = boot(speciesScript(species));
      pages.push(page);
      assert.equal(page.rig.species, species);
      assertLiveResources(page.rig, resources);
      const height = page.rig.body.position.y;
      page.window.pet3dNative.poke();
      page.advance(100);
      page.advance(200);
      assert.ok(page.rig.body.position.y > height, `${species}: animated before replacement`);
      assertLiveResources(page.rig, resources);
    }
    disposePage(pages.at(-1));
  } finally {
    for (const page of pages) page.window.pet3dNative.dispose();
  }
  assertDisposedResources(resources, 'after repeated page teardown');
});

test('failed page startup disposes every created resource before boot returns', t => {
  const resources = trackResources(t);
  const rendererError = new Error('WebGL fixture startup failure');
  assert.throws(() => boot(speciesScript('owl'), { rendererError }), error => error === rendererError);
  assert.deepEqual(new Set([...resources.values()].map(({ kind }) => kind)),
    new Set(resourceKinds.map(([kind]) => kind)), 'The failing boot created all three resource kinds');
  assertDisposedResources(resources, 'after failed renderer startup');
});
