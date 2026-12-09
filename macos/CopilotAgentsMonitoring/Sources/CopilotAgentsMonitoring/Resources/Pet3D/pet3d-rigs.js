// Original procedural models and their local pose/projection logic. No DOM,
// renderer, external assets or native bridge required to use this module.
// Every pet rests in place (seated, lying or perched) with small
// species-specific idle gestures; it never walks, turns away or drifts.
import * as THREE from './vendor/three.module.js';

export const HIT_CIRCLE_LIMIT = 64; // Pet3DMessageParser.maxCircles
const TAU = 2 * Math.PI;
// Resting three-quarter view, facing right and toward the viewer. A greeting
// toward a desktop pet on the left briefly turns to the mirrored view.
const REST_YAW = -0.9;
const LEFT_YAW = Math.PI + 0.9;
const SIDES = [-1, 1];
const clamp = THREE.MathUtils.clamp;
// Idle gestures repeat on a period that divides the 20π animation clock.
const IDLE_PERIOD = TAU * 10 / 7;

function group(parent, x = 0, y = 0, z = 0) {
  const node = new THREE.Group();
  node.position.set(x, y, z);
  parent.add(node);
  return node;
}

// Front surface (+X) of an origin-centred ellipsoid at height y and depth z.
function front(radii, y, z) {
  return radii[0] * Math.sqrt(Math.max(0, 1 - (y / radii[1]) ** 2 - (z / radii[2]) ** 2));
}

// Their origin is over the contact shadow; +X is forward and +Y is up.
// Coats use soft sheen and a generated grain; no image or model files.

// Vertex colours darken each part's underside a little (soft occlusion).
function shaded(geometry, low = 0.72) {
  const p = geometry.getAttribute('position'), colors = new Float32Array(p.count * 3);
  for (let i = 0; i < p.count; i += 1) {
    colors.fill(low + (1 - low) * smooth((p.getY(i) + 1.15) / 1.75), i * 3, i * 3 + 3);
  }
  geometry.setAttribute('color', new THREE.BufferAttribute(colors, 3));
  return geometry;
}

// A ConeGeometry (y ∈ [-1, 1]) with a blunt tip: radius (1 - s)^CONE_TAPER
// from the base (s = 0) to the tip (s = 1).
const CONE_TAPER = 0.65;
function softCone() {
  const geometry = new THREE.ConeGeometry(1, 2, 18, 6);
  const p = geometry.getAttribute('position');
  for (let i = 0; i < p.count; i += 1) {
    const t = (p.getY(i) + 1) / 2;
    if (t <= 0 || t >= 1) continue;
    const s = (1 - t) ** (CONE_TAPER - 1);
    p.setX(i, p.getX(i) * s);
    p.setZ(i, p.getZ(i) * s);
  }
  geometry.computeVertexNormals();
  return shaded(geometry);
}

// Tileable albedo grain: fur strands, overlapping feathers or scales.
function grain(rig, kind) {
  const W = 128, H = 64, data = new Uint8Array(W * H * 4);
  let seed = 9;
  const noise = () => (seed = (seed * 16807) % 2147483647) / 2147483647 - 0.5;
  for (let j = 0; j < H; j += 1) {
    for (let i = 0; i < W; i += 1) {
      const u = i / W, v = j / H;
      let s;
      if (kind === 'fur') {
        const warp = 2 * Math.sin(TAU * (2 * u + v));
        s = 0.91 + 0.045 * Math.sin(TAU * 29 * u + warp) + 0.03 * Math.sin(TAU * (61 * u + 3 * v)) + 0.05 * noise();
      } else {
        const feather = kind === 'feather', rows = feather ? 12 : 16;
        const row = Math.floor(v * rows), fu = (u * (feather ? 20 : 28) + row * 0.5) % 1, fv = v * rows - row;
        const d = feather ? Math.hypot(fu - 0.5, fv * 0.85) : Math.hypot(fu - 0.5, fv - 0.5);
        s = 0.8 + 0.2 * smooth((0.52 - d) / 0.22) + 0.03 * noise() + (feather ? 0.03 * Math.sin(TAU * 6 * fu) : 0);
      }
      data.set([...Array(3).fill(Math.round(255 * clamp(s, 0, 1))), 255], (j * W + i) * 4);
    }
  }
  const texture = Object.assign(new THREE.DataTexture(data, W, H), {
    wrapS: THREE.RepeatWrapping, wrapT: THREE.RepeatWrapping, colorSpace: THREE.SRGBColorSpace,
    magFilter: THREE.LinearFilter, minFilter: THREE.LinearMipmapLinearFilter, generateMipmaps: true, needsUpdate: true,
  });
  rig.textures.add(texture);
  return texture;
}

function kit(rig) {
  const sphere = shaded(new THREE.SphereGeometry(1, 32, 20));
  const cone = softCone();
  rig.geometries.add(sphere).add(cone);
  let cylinder = null, torus = null;
  function material(color, options = {}) {
    const mat = new THREE.MeshPhysicalMaterial({ color, roughness: 0.8, vertexColors: true, ...options });
    rig.materials.add(mat);
    return mat;
  }
  function mesh(node, geometry, mat, x, y, z, sx = 1, sy = 1, sz = 1) {
    const m = new THREE.Mesh(geometry, mat);
    m.position.set(x, y, z);
    m.scale.set(sx, sy, sz);
    node.add(m);
    return m;
  }
  function ball(node, mat, x, y, z, sx, sy, sz) {
    return mesh(node, sphere, mat, x, y, z, sx, sy, sz);
  }
  function point(node, mat, x, y, z, sx, sy, sz) {
    return mesh(node, cone, mat, x, y, z, sx, sy, sz);
  }
  function rod(node, mat, x, y, z, sx, sy, sz) {
    if (!cylinder) rig.geometries.add(cylinder = shaded(new THREE.CylinderGeometry(1, 1, 2, 24)));
    return mesh(node, cylinder, mat, x, y, z, sx, sy, sz);
  }
  function loop(node, mat, x, y, z, sx, sy, sz) {
    if (!torus) rig.geometries.add(torus = shaded(new THREE.TorusGeometry(1, 0.2, 10, 36)));
    return mesh(node, torus, mat, x, y, z, sx, sy, sz);
  }
  function surface(node, mat, vertices, indices) {
    const geometry = new THREE.BufferGeometry();
    geometry.setAttribute('position', new THREE.Float32BufferAttribute(vertices, 3));
    geometry.setAttribute('color', new THREE.Float32BufferAttribute(new Array(vertices.length).fill(1), 3));
    geometry.setIndex(indices);
    geometry.computeVertexNormals();
    rig.geometries.add(geometry);
    return mesh(node, geometry, mat, 0, 0, 0);
  }
  function hit(node, x, y, z, radius) {
    rig.proxies.push({ node, center: new THREE.Vector3(x, y, z), radius });
  }
  // A screen-fitted hit shell (see createHitProjector) over the unit sphere
  // or soft cone under `node` (usually the mesh, so it follows its transform
  // and breathing). `slots` below the worst case only widens the bulge.
  function shell(node, shape = 'sphere', slots = shellSlots(shape, node.scale, rig.motion.scale)) {
    for (let slot = 0; slot < slots; slot += 1) rig.proxies.push({ node, shape, slot, slots });
    return node;
  }
  // A shell over an invisible ellipsoid spanning several small parts.
  function cover(node, x, y, z, sx, sy, sz, { rotation = [0, 0, 0], slots } = {}) {
    const g = group(node, x, y, z);
    g.scale.set(sx, sy, sz);
    g.rotation.set(...rotation);
    return slots ? shell(g, 'sphere', slots) : shell(g);
  }
  function patch(node, a, b, c, slots) {
    const triangle = [a, b, c].map(v => new THREE.Vector3(...v));
    // Reserve one proxy per possible circle so the existing cap also
    // accounts for wing coverage before any poses have been projected.
    for (let slot = 0; slot < slots; slot += 1) rig.proxies.push({ node, triangle, slot, slots });
  }
  // An ellipsoid with its own hit shell unless `cover: false`.
  function blob(node, mat, x, y, z, sx, sy, sz, { rz = 0, cover = true, slots } = {}) {
    const m = ball(node, mat, x, y, z, sx, sy, sz);
    m.rotation.z = rz;
    return cover === false ? m : shell(m, 'sphere', slots);
  }
  return { material, mesh, ball, point, rod, loop, surface, hit, patch, shell, cover, blob };
}

// Fur coats, glossy two-tone iris and ink, nose and emissive catch-lights.
function palette(rig, k, { coat, dark, light, iris, nose = 0x2a2230, grain: kind = 'fur', sheen = 0.9 }) {
  const map = grain(rig, kind);
  const tint = (hex, t, to = 0xffffff) => new THREE.Color(hex).lerp(new THREE.Color(to), t);
  const fur = hex => k.material(hex, { map, sheen, sheenRoughness: 0.45, sheenColor: tint(hex, 0.6), roughness: 0.86 });
  const glossy = { roughness: 0.2, clearcoat: 1, clearcoatRoughness: 0.05, vertexColors: false };
  const color = {
    coat: fur(coat), dark: fur(dark), light: fur(light),
    iris: k.material(iris, glossy), iris2: k.material(tint(iris, 0.45, 0xfff4cc), glossy),
    ink: k.material(0x14101a, glossy), nose: k.material(nose, { roughness: 0.35, clearcoat: 0.6 }),
    gleam: k.material(0xffffff, { emissive: 0xffffff, emissiveIntensity: 0.9, vertexColors: false }),
  };
  rig.glow = color.coat;
  return color;
}

// Mesh-only breathing: joint hit spheres never sit on a breathing node;
// hit shells on a breathing mesh follow its scale exactly.
function breathe(rig, amount, ...meshes) {
  for (const mesh of meshes) rig.breath.push({ mesh, base: mesh.scale.clone(), amount });
}

// A flat marking on the ellipsoid (C, R): on its front at (y, z = w), or on
// its ±Z flank (`side`) at (y, x = w); `twist` turns it within the surface.
function mark(k, node, mat, C, R, y, w, len, width, { side = 0, twist = 0, thick = 0.012 } = {}) {
  const p = side ? new THREE.Vector3(w, y, side * front([R[2], R[1], R[0]], y, w))
    : new THREE.Vector3(front(R, y, w), y, w);
  const n = new THREE.Vector3(p.x / R[0] ** 2, p.y / R[1] ** 2, p.z / R[2] ** 2).normalize();
  const up = new THREE.Vector3(0, 1, 0).addScaledVector(n, -n.y);
  if (up.lengthSq() < 1e-6) up.set(-1, 0, 0);
  up.normalize();
  p.addScaledVector(n, -thick * 0.4).add(new THREE.Vector3(...C));
  const m = k.ball(node, mat, p.x, p.y, p.z, thick, len, width);
  m.quaternion.setFromRotationMatrix(new THREE.Matrix4().makeBasis(n, up, new THREE.Vector3().crossVectors(n, up)));
  m.rotateX(twist);
  return m;
}

// Big glossy eye: rim, two-tone iris, pupil ([w, h] of r), two catch-lights;
// it squashes vertically to blink.
function eye(rig, k, head, c, R, y, z, r, side, { splay = 0.5, pupil = [0.55, 0.6], out = 0, shell = false } = {}) {
  const socket = group(head, front(R, y, z) - r * 0.3 + out, y, side * z);
  socket.rotation.y = -side * splay;
  const e = group(socket);
  k.ball(e, c.ink, 0, r * 0.05, 0, r * 0.5, r * 1.04, r * 1.02);
  k.ball(e, c.iris, r * 0.14, -r * 0.02, 0, r * 0.4, r * 0.86, r * 0.84);
  k.ball(e, c.iris2, r * 0.22, -r * 0.3, 0, r * 0.34, r * 0.46, r * 0.62);
  k.ball(e, c.ink, r * 0.36, 0, 0, r * 0.22, r * pupil[1], r * pupil[0]);
  k.ball(e, c.gleam, r * 0.5, r * 0.36, -r * 0.3, r * 0.1, r * 0.25, r * 0.22);
  k.ball(e, c.gleam, r * 0.48, -r * 0.36, r * 0.26, r * 0.08, r * 0.1, r * 0.1);
  if (shell) k.cover(e, r * 0.06, r * 0.04, 0, r * 0.56, r * 1.05, r * 1.03);
  rig.eyes.push(e);
}

function ears(rig, k, head, c, kind, y, z) {
  const lining = k.material(kind === 'wolf' ? 0xcdb7b2 : 0xf2b0ad, { roughness: 0.6, sheen: 0.5, sheenColor: 0xffffff });
  for (const side of SIDES) {
    const ear = group(head, -0.035, y, side * z);
    ear.rotation.x = side * 0.25;
    let pitch;
    if (kind === 'flop') {
      pitch = -0.38;
      k.shell(k.ball(ear, c.dark, 0, -0.15, side * 0.04, 0.14, 0.245, 0.07));
      k.ball(ear, c.coat, 0, 0, side * 0.01, 0.1, 0.08, 0.075);
    } else if (kind === 'round') {
      pitch = 0.1;
      k.ball(ear, c.coat, 0, 0.08, 0, 0.1, 0.125, 0.115);
      k.ball(ear, c.dark, -0.025, 0.085, 0, 0.085, 0.13, 0.115);
      k.ball(ear, c.light, 0.07, 0.085, 0, 0.04, 0.08, 0.075);
      k.cover(ear, -0.008, 0.083, 0, 0.11, 0.133, 0.117);
    } else {
      const wolfish = kind === 'wolf', h = wolfish ? 0.17 : 0.115, w = wolfish ? 0.1 : 0.115;
      pitch = wolfish ? 0.12 : -0.12;
      k.shell(k.point(ear, c.coat, 0, h * 0.74, 0, w, h, w * 0.72), 'cone');
      k.point(ear, lining, w * 0.42, h * 0.64, 0, w * 0.6, h * 0.76, w * 0.42);
      k.point(ear, c.light, w * 0.62, h * 0.3, 0, w * 0.3, h * 0.55, w * 0.22).rotation.z = -0.25;
    }
    rig.ears.push({ node: ear, pitch, roll: side * 0.25, side, floppy: kind === 'flop' });
  }
}

// Rigid links follow a two-bone joint, so a raised or tucked paw changes
// contact points rather than spinning detached primitives about their centres.
function leg(rig, k, c, x, y, z, { upper, lower, thigh, shin, paw, bend, fan = 0, reach, restX = 0, side = 1, spider = false, toes = false, knee: kneeShell = false, slots = [] }) {
  const base = group(rig.body, x, y, z);
  const hip = group(base);
  const knee = group(hip, upper);
  const ankle = group(knee, lower);
  const links = [
    k.ball(hip, c.coat, upper * 0.44, 0, 0, upper * 0.70, thigh, thigh * 0.94),
    k.ball(knee, spider ? c.dark : c.coat, 0, 0, 0, shin * 1.12, shin * 1.16, shin * 1.06),
    k.ball(knee, c.coat, lower * 0.47, 0, 0, lower * 0.62, shin, shin * 0.94),
    k.ball(ankle, spider ? c.dark : c.light, paw[0] * 0.26, 0, 0, ...paw),
  ];
  if (toes) {
    for (const t of [-1, 0, 1]) {
      k.ball(ankle, c.light, paw[0] * (0.92 - 0.1 * t * t), paw[1] * 0.22, t * paw[2] * 0.5,
        paw[1] * 0.6, paw[1] * 0.7, paw[2] * 0.33);
    }
  }
  if (spider) {
    // Pale bands; hit spheres a little wider than the leg, overlapping
    // across its full width.
    for (const [node, at, r] of [[hip, upper * 0.62, thigh], [knee, lower * 0.3, shin], [knee, lower * 0.7, shin * 0.9]]) {
      k.ball(node, c.light, at, 0, 0, 0.012, r * 1.1, r * 1.06);
    }
    for (const u of [0.22, 0.6]) k.hit(hip, upper * u, 0, 0, thigh * 1.55);
    for (const u of [0, 0.31, 0.62, 0.91]) k.hit(knee, lower * u, 0, 0, shin * (u ? 1.69 : 1.63));
    k.hit(ankle, paw[0] * 0.3, 0, 0, paw[0] * 1.25);
  } else {
    // `knee`: a heavy knee proud of both links; `slots`: [upper, lower].
    k.shell(links[0], 'sphere', slots[0]);
    if (kneeShell) k.shell(links[1]);
    k.shell(links[2], 'sphere', slots[1]);
    k.shell(links[3]);
  }
  rig.legs.push({ base, hip, knee, ankle, upper, lower, bend, fan, reach, restX, side, floor: paw[1], x, y });
}

// Index 0 is the far front leg while resting (facing right), 1 the near one.
function frontLegs(rig, k, c, x, y, z, spec) {
  for (const side of SIDES) leg(rig, k, c, x, y, side * z, { ...spec, side, toes: true });
}

// Each link: [length, radius, pitch (+ is down), yaw (+ curls toward +Z)].
function chain(rig, k, c, anchor, links, { marks = [], markMat = c.dark, tip = false } = {}) {
  let parent = group(rig.body, ...anchor), previous = 0;
  for (let i = 0; i < links.length; i += 1) {
    const [length, radius, pitch, yaw = 0] = links[i];
    const joint = group(parent, -previous);
    const link = k.ball(joint, marks.includes(i) ? markMat : c.coat,
      -length * 0.45, 0, 0, length * 0.72, radius, radius * 0.94);
    // A tip's broad base already covers the (slender) last link.
    if (!tip || i < links.length - 1) k.shell(link);
    rig.tail.push({ joint, pitch, yaw });
    parent = joint;
    previous = length;
  }
  if (tip) {
    const spade = k.point(parent, c.light, -previous, 0, 0, 0.085, 0.13, 0.047);
    spade.rotation.z = Math.PI / 2;
    k.shell(spade, 'cone', 3);
  }
}

// Soft fur tufts on a cheek: cones pointing out from ±Z and a little down.
function cheekTufts(k, node, mat, x, z, ys, size = 1) {
  for (const side of SIDES) {
    for (let i = 0; i < ys.length; i += 1) {
      const tuft = k.point(node, mat, x, ys[i], side * z, 0.045 * size, 0.07 * size, 0.035 * size);
      tuft.rotation.x = side * (1.75 + 0.45 * i);
      k.shell(tuft, 'cone');
    }
  }
}

// Silver tabby kitten sitting tucked up, tail wrapped round its paws.
function cat(rig, k) {
  const c = palette(rig, k, { coat: 0x9ea9bb, dark: 0x58647e, light: 0xf8efe4, iris: 0x92cf6a, nose: 0xe88d9e });
  const b = rig.body;
  k.blob(b, c.coat, -0.08, 0.27, 0, 0.33, 0.27, 0.31);
  breathe(rig, 0.02,
    k.blob(b, c.coat, 0.05, 0.50, 0, 0.22, 0.27, 0.23, { rz: -0.22 }),
    k.blob(b, c.light, 0.17, 0.48, 0, 0.10, 0.23, 0.16, { rz: -0.22, cover: false }));
  for (const z of [-0.07, 0, 0.07]) {
    k.point(b, c.light, 0.25 - Math.abs(z) * 0.5, 0.40, z, 0.045, 0.065, 0.035).rotation.set(z * 3, 0, Math.PI + 0.45);
  }
  const haunch = [0.23, 0.19, 0.12];
  for (const side of SIDES) {
    const at = [-0.06, 0.22, side * 0.22];
    k.blob(b, c.coat, ...at, ...haunch);
    k.blob(b, c.light, 0.14, 0.045, side * 0.23, 0.10, 0.045, 0.07);
    for (const [x, t] of [[-0.11, 0.35], [-0.01, 0.15], [0.08, -0.05]]) {
      mark(k, b, c.dark, at, haunch, 0.06, x + 0.06, 0.07, 0.016, { side, twist: t });
    }
  }
  frontLegs(rig, k, c, 0.16, 0.40, 0.095,
    { upper: 0.195, lower: 0.195, thigh: 0.075, shin: 0.064, paw: [0.088, 0.05, 0.072], bend: 1, restX: 0.035 });
  const R = [0.31, 0.29, 0.34];
  const h = rig.head = group(b, 0.19, 0.96);
  k.blob(h, c.coat, 0, 0, 0, ...R);
  for (const [z, t] of [[-0.075, -0.4], [0, 0], [0.075, 0.4]]) mark(k, h, c.dark, [0, 0, 0], R, 0.19, z, 0.055, 0.014, { twist: t });
  cheekTufts(k, h, c.coat, 0, 0.33, [-0.06, -0.15]);
  for (const side of SIDES) {
    k.blob(h, c.coat, 0.02, -0.10, side * 0.21, 0.17, 0.14, 0.14);
    for (const y of [0.07, 0]) mark(k, h, c.dark, [0, 0, 0], R, y, -0.1, 0.05, 0.013, { side, twist: 1.35 });
    k.ball(h, c.light, front(R, -0.10, 0.065) - 0.045, -0.10, side * 0.065, 0.075, 0.062, 0.075);
    eye(rig, k, h, c, R, 0.02, 0.135, 0.10, side, { splay: 0.42, pupil: [0.42, 0.7], shell: true });
    for (const o of [-1, 1]) {
      k.shell(k.ball(h, c.light, 0.26, -0.1 + o * 0.022, side * 0.18, 0.004, 0.004, 0.1)).rotation.set(-side * o * 0.12, -side * 0.3, 0);
    }
  }
  k.ball(h, c.nose, front(R, -0.04, 0) - 0.012, -0.04, 0, 0.032, 0.026, 0.044);
  k.ball(h, c.light, 0.22, -0.18, 0, 0.075, 0.05, 0.07);
  k.hit(h, 0.24, -0.11, 0, 0.12);
  ears(rig, k, h, c, 'cat', 0.20, 0.17);
  chain(rig, k, c, [-0.38, 0.07, 0], [
    [0.13, 0.072, 0, 1.25], [0.13, 0.07, 0, 0.5], [0.13, 0.067, 0, 0.5], [0.13, 0.064, 0, 0.45],
    [0.13, 0.06, 0, 0.4], [0.12, 0.056, -0.1, 0.35], [0.11, 0.052, -0.25, 0.3],
  ], { marks: [1, 3, 6] });
}

// Golden puppy sitting square: floppy ears, collar and tag, wagging tail.
function dog(rig, k) {
  const c = palette(rig, k, { coat: 0xdca368, dark: 0xa8693f, light: 0xfff0d8, iris: 0x6a3f24 });
  const b = rig.body;
  k.blob(b, c.coat, -0.10, 0.28, 0, 0.35, 0.28, 0.33);
  breathe(rig, 0.022,
    k.blob(b, c.coat, 0.05, 0.50, 0, 0.25, 0.29, 0.26, { rz: -0.18 }),
    k.blob(b, c.light, 0.19, 0.47, 0, 0.12, 0.25, 0.19, { rz: -0.18, cover: false }));
  for (const side of SIDES) {
    k.blob(b, c.coat, -0.08, 0.21, side * 0.23, 0.25, 0.19, 0.13);
    k.blob(b, c.light, 0.15, 0.05, side * 0.25, 0.115, 0.05, 0.085);
  }
  const neck = group(b, 0.10, 0.70);
  neck.rotation.z = -0.3;
  k.loop(neck, k.material(0xd8505a, { roughness: 0.45, clearcoat: 0.4 }), 0, 0, 0, 0.22, 0.22, 0.2).rotation.x = Math.PI / 2;
  for (const side of SIDES) k.hit(neck, -0.07, 0, side * 0.205, 0.085);
  k.ball(neck, k.material(0xf4c74f, { roughness: 0.25, metalness: 0.7, vertexColors: false }), 0.26, -0.07, 0, 0.018, 0.045, 0.045);
  frontLegs(rig, k, c, 0.19, 0.42, 0.125,
    { upper: 0.205, lower: 0.205, thigh: 0.088, shin: 0.075, paw: [0.105, 0.056, 0.088], bend: 1, restX: 0.04 });
  const R = [0.32, 0.29, 0.33];
  const h = rig.head = group(b, 0.22, 0.93);
  k.blob(h, c.coat, 0, 0, 0, ...R);
  k.blob(h, c.light, 0.24, -0.10, 0, 0.15, 0.11, 0.155);
  k.ball(h, c.light, 0.17, -0.17, 0, 0.11, 0.06, 0.12);
  k.cover(h, 0.388, -0.048, 0, 0.056, 0.048, 0.072);
  k.ball(h, c.ink, 0.385, -0.05, 0, 0.05, 0.042, 0.068);
  k.ball(h, c.gleam, 0.425, -0.03, -0.02, 0.012, 0.01, 0.02);
  k.ball(h, c.ink, 0.375, -0.11, 0, 0.006, 0.03, 0.006);
  rig.tongue = { mesh: k.shell(k.ball(h, k.material(0xee8193, { roughness: 0.4, clearcoat: 0.5 }), 0.31, -0.2, 0.02, 0.045, 0.055, 0.04)), base: 0.055 };
  for (const [z, a] of [[-0.03, -0.4], [0.03, 0.4]]) k.shell(k.point(h, c.coat, 0.02, 0.29, z, 0.04, 0.06, 0.03), 'cone').rotation.set(a, 0, 0.3);
  for (const side of SIDES) {
    k.blob(h, c.coat, 0.04, -0.10, side * 0.22, 0.15, 0.12, 0.12);
    mark(k, h, c.dark, [0, 0, 0], R, 0.16, side * 0.12, 0.022, 0.035);
    eye(rig, k, h, c, R, 0.04, 0.135, 0.098, side, { splay: 0.48, pupil: [0.62, 0.66], shell: true });
  }
  ears(rig, k, h, c, 'flop', 0.15, 0.24);
  chain(rig, k, c, [-0.44, 0.13, 0], [
    [0.11, 0.068, -0.55], [0.10, 0.06, -0.3], [0.09, 0.052, -0.15], [0.08, 0.045, -0.05],
  ], { marks: [3], markMat: c.light });
}

// Young wolf sitting tall: cream ruff, white mask, bushy tail.
function wolf(rig, k) {
  const c = palette(rig, k, { coat: 0x7d8da4, dark: 0x48566d, light: 0xeef1f3, iris: 0xf3b443 });
  const b = rig.body;
  k.blob(b, c.coat, -0.13, 0.28, 0, 0.33, 0.28, 0.30);
  breathe(rig, 0.02,
    k.blob(b, c.coat, 0.03, 0.58, 0, 0.22, 0.36, 0.24, { rz: -0.16 }),
    k.blob(b, c.light, 0.15, 0.58, 0, 0.12, 0.29, 0.19, { rz: -0.16, cover: false }));
  k.blob(b, c.dark, -0.12, 0.52, 0, 0.21, 0.16, 0.22, { rz: 0.3 });
  for (let i = 0; i < 5; i += 1) {
    const a = (i - 2) * 0.62, x = 0.06 + 0.17 * Math.cos(a), z = 0.2 * Math.sin(a);
    k.blob(b, c.light, x, 0.74, z, 0.12, 0.12, 0.11);
    k.point(b, c.light, x + 0.04 * Math.cos(a), 0.63, z * 1.1, 0.05, 0.075, 0.04)
      .rotation.set(Math.sin(a) * 0.6, 0, Math.PI + 0.3 * Math.cos(a));
  }
  for (const side of SIDES) {
    k.blob(b, c.coat, -0.11, 0.23, side * 0.21, 0.24, 0.2, 0.12);
    k.blob(b, c.light, 0.10, 0.05, side * 0.24, 0.115, 0.05, 0.075);
  }
  frontLegs(rig, k, c, 0.15, 0.48, 0.10,
    { upper: 0.235, lower: 0.235, thigh: 0.075, shin: 0.062, paw: [0.098, 0.055, 0.078], bend: 1, restX: 0.04 });
  const R = [0.28, 0.26, 0.29];
  const h = rig.head = group(b, 0.20, 1.10);
  k.blob(h, c.coat, 0, 0, 0, ...R);
  k.blob(h, c.coat, 0.24, -0.075, 0, 0.17, 0.095, 0.115, { rz: -0.08 });
  k.blob(h, c.light, 0.22, -0.13, 0, 0.15, 0.05, 0.095, { cover: false });
  k.cover(h, 0.408, -0.053, 0, 0.048, 0.042, 0.058);
  k.ball(h, c.ink, 0.405, -0.055, 0, 0.042, 0.036, 0.055);
  k.ball(h, c.gleam, 0.435, -0.04, -0.015, 0.01, 0.008, 0.016);
  mark(k, h, c.dark, [0, 0, 0], R, 0.16, 0, 0.09, 0.03);
  cheekTufts(k, h, c.light, -0.02, 0.29, [-0.08, -0.17], 1.15);
  for (const side of SIDES) {
    k.blob(h, c.light, 0.06, -0.09, side * 0.19, 0.15, 0.12, 0.11);
    mark(k, h, c.light, [0, 0, 0], R, 0.12, side * 0.09, 0.035, 0.045);
    eye(rig, k, h, c, R, 0.04, 0.12, 0.088, side, { splay: 0.5, pupil: [0.48, 0.52], shell: true });
  }
  ears(rig, k, h, c, 'wolf', 0.15, 0.14);
  chain(rig, k, c, [-0.40, 0.18, 0.02], [
    [0.15, 0.085, 0.3, 0.9], [0.15, 0.115, -0.2, 0.3], [0.14, 0.125, -0.1, 0.25],
    [0.13, 0.11, -0.05, 0.2], [0.12, 0.075, 0, 0.1],
  ], { marks: [4], markMat: c.light });
}

// Tapered modeled stripe ribbons just above the coat ellipsoid. Widths,
// bends and lengths vary, following the contour rather than floating off it.
function stripe(k, node, mat, center, radii, x, angle, sweep, width, curl) {
  const v = [], indices = [];
  for (let i = 0; i <= 10; i += 1) {
    const t = i / 10, a = angle + t * sweep;
    const half = width * (0.03 + 0.97 * Math.sin(Math.PI * t) ** 0.65);
    for (const d of SIDES) {
      const u = x + curl * (t - 0.5) + Math.sin(TAU * t) * 0.031 + d * half;
      const round = Math.sqrt(1 - u * u);
      v.push(center[0] + radii[0] * u * 1.017,
        center[1] + radii[1] * Math.cos(a) * round * 1.017,
        center[2] + radii[2] * Math.sin(a) * round * 1.017);
    }
    if (i < 10) indices.push(i * 2, i * 2 + 1, i * 2 + 2, i * 2 + 1, i * 2 + 3, i * 2 + 2);
  }
  k.surface(node, mat, v, indices);
}

// Striped cub lying like a sphinx, big front paws forward; it yawns.
function tiger(rig, k) {
  const c = palette(rig, k, { coat: 0xf28c38, dark: 0x2e2130, light: 0xfff4e4, iris: 0xd4e27c, nose: 0xe28a86 });
  const stripes = k.material(0x2e2130, { side: THREE.DoubleSide, roughness: 0.85, sheen: 0.5, sheenColor: 0x806070 });
  const b = rig.body;
  const bodyCenter = [-0.14, 0.28, 0], bodyRadii = [0.50, 0.26, 0.31];
  const chestCenter = [0.24, 0.32, 0], chestRadii = [0.23, 0.26, 0.29];
  k.blob(b, c.coat, ...bodyCenter, ...bodyRadii);
  breathe(rig, 0.025, k.blob(b, c.light, -0.02, 0.16, 0, 0.40, 0.11, 0.26, { cover: false }));
  k.blob(b, c.coat, ...chestCenter, ...chestRadii);
  k.blob(b, c.light, 0.38, 0.28, 0, 0.11, 0.17, 0.2, { cover: false });
  for (const side of SIDES) {
    k.blob(b, c.coat, -0.40, 0.24, side * 0.2, 0.22, 0.2, 0.15);
    k.blob(b, c.light, -0.20, 0.055, side * 0.3, 0.14, 0.055, 0.085);
    for (const [x, start, length, width, curl] of [
      [-0.62, 0.04, 1.9, 0.07, 0.2], [-0.30, 0.16, 1.8, 0.065, -0.14],
      [0.0, 0.01, 1.7, 0.075, 0.14], [0.30, 0.19, 1.5, 0.06, -0.19],
    ]) stripe(k, b, stripes, bodyCenter, bodyRadii, x, side * start, side * length, width, curl);
    stripe(k, b, stripes, chestCenter, chestRadii, -0.15, 0, side * 1.6, 0.1, 0.3);
  }
  frontLegs(rig, k, c, 0.34, 0.24, 0.17,
    { upper: 0.19, lower: 0.21, thigh: 0.10, shin: 0.085, paw: [0.14, 0.07, 0.11], bend: 1, restX: 0.30, knee: true });
  const R = [0.31, 0.28, 0.33];
  const h = rig.head = group(b, 0.50, 0.60);
  k.blob(h, c.coat, 0, 0, 0, ...R);
  cheekTufts(k, h, c.light, 0, 0.34, [-0.06, -0.16], 1.1);
  for (const side of SIDES) {
    k.blob(h, c.light, 0.05, -0.11, side * 0.22, 0.17, 0.13, 0.14);
    k.ball(h, c.light, front(R, -0.09, 0.075) - 0.05, -0.09, side * 0.075, 0.085, 0.07, 0.085);
    mark(k, h, c.light, [0, 0, 0], R, 0.15, side * 0.11, 0.03, 0.04);
    eye(rig, k, h, c, R, 0.05, 0.13, 0.095, side, { splay: 0.48, pupil: [0.5, 0.56], shell: true });
    stripe(k, h, stripes, [0, 0, 0], R, 0.10, side * 0.05, side * 0.74, 0.12, -0.31);
    stripe(k, h, stripes, [0, 0, 0], R, 0.31, side * 0.88, side * 0.60, 0.10, 0.28);
  }
  k.ball(h, c.nose, front(R, -0.03, 0) - 0.005, -0.03, 0, 0.04, 0.032, 0.06);
  k.hit(h, 0.24, -0.08, 0, 0.12);
  const jaw = rig.jaw = group(h, 0.15, -0.15, 0);
  k.shell(k.ball(jaw, c.light, 0.10, -0.02, 0, 0.12, 0.05, 0.10));
  k.ball(jaw, k.material(0x9c4a55, { roughness: 0.5 }), 0.08, 0.015, 0, 0.07, 0.03, 0.08);
  ears(rig, k, h, c, 'round', 0.20, 0.21);
  chain(rig, k, c, [-0.62, 0.22, 0], [
    [0.16, 0.075, 0.55, 0.45], [0.15, 0.07, -0.35, 0.35], [0.14, 0.066, -0.2, 0.3],
    [0.13, 0.062, -0.1, 0.25], [0.12, 0.06, -0.25, 0.15], [0.11, 0.064, -0.3, 0.05],
  ], { marks: [1, 3, 5] });
}

function membrane(k, node, color, points, triangles, slots = 2) {
  k.surface(node, color, points.flat(), triangles.flat());
  for (const [a, b, c] of triangles) k.patch(node, points[a], points[b], points[c], slots);
}

// Chubby baby dragon sitting up: horn nubs, folded wings, spade tail.
function dragon(rig, k) {
  const c = palette(rig, k, { coat: 0x4aa194, dark: 0x286170, light: 0xffbe8c, iris: 0xf6d465, grain: 'scale', sheen: 0.5 });
  const webby = { side: THREE.DoubleSide, roughness: 0.6, sheen: 0.6, sheenColor: 0xffd2b8 };
  const web = k.material(0xe08a7c, webby);
  const tipWeb = k.material(0xeea086, webby);
  const plate = k.material(0xf0a46e, { roughness: 0.5, clearcoat: 0.4 });
  const b = rig.body;
  k.blob(b, c.coat, -0.14, 0.29, 0, 0.35, 0.29, 0.33, { slots: 1 });
  breathe(rig, 0.02,
    k.blob(b, c.coat, 0.04, 0.58, 0, 0.24, 0.33, 0.25, { rz: -0.18 }),
    k.blob(b, c.light, 0.17, 0.53, 0, 0.12, 0.28, 0.19, { rz: -0.18, cover: false }));
  for (const [x, y] of [[0.235, 0.37], [0.272, 0.50], [0.283, 0.63]]) {
    k.ball(b, plate, x, y, 0, 0.03, 0.012, 0.13).rotation.z = -0.18;
  }
  for (const [x, y, rz] of [[-0.05, 0.90, 0.5], [-0.18, 0.77, 0.75], [-0.31, 0.60, 1.0]]) {
    k.point(b, c.dark, x, y, 0, 0.05, 0.07, 0.035).rotation.z = rz;
  }
  k.hit(b, -0.32, 0.61, 0, 0.07);
  for (const side of SIDES) {
    k.blob(b, c.coat, -0.10, 0.24, side * 0.23, 0.25, 0.22, 0.13);
    // One circle per hind foot; the claw tips stay within its 1 px margin.
    k.blob(b, c.dark, 0.13, 0.05, side * 0.26, 0.12, 0.05, 0.08, { slots: 1 });
    for (const dz of [-0.035, 0, 0.035]) {
      k.point(b, c.light, dz ? 0.205 : 0.225, 0.03, side * 0.26 + dz, 0.016, 0.03, 0.016).rotation.z = -Math.PI / 2;
    }
    const inner = group(b, -0.06, 0.80, side * 0.19);
    const outer = group(inner, 0.10, 0.05, side * 0.46);
    // Three strips per inner triangle, two per tip one (24 proxies), keep
    // each strip's circle within its clearance cap.
    membrane(k, inner, web, [
      [0.08, 0, 0], [0.10, 0.05, side * 0.46],
      [-0.30, 0.05, side * 0.46], [-0.40, -0.02, side * 0.06],
    ], [[0, 1, 2], [0, 2, 3]], 3);
    membrane(k, outer, tipWeb, [
      [0, 0, 0], [-0.07, -0.03, side * 0.40], [-0.22, -0.04, side * 0.27],
      [-0.36, -0.03, side * 0.30], [-0.40, 0, 0],
    ], [[0, 1, 2], [0, 2, 4], [2, 3, 4]], 2);
    k.ball(inner, c.coat, 0.09, 0.025, side * 0.23, 0.034, 0.038, 0.25);
    k.ball(outer, c.dark, -0.035, -0.015, side * 0.20, 0.03, 0.03, 0.22).rotation.y = -side * 0.16;
    k.ball(outer, c.light, 0, 0, 0, 0.05, 0.045, 0.05);
    // Bones stand proud of the membrane edges.
    k.hit(outer, 0, 0, 0, 0.065);
    k.hit(outer, -0.045, -0.02, side * 0.22, 0.06);
    k.hit(outer, -0.068, -0.03, side * 0.38, 0.05);
    k.hit(inner, 0.095, 0.03, side * 0.3, 0.085);
    // A point on the inner membrane's trailing edge, where its strips thin out.
    k.hit(inner, -0.36, 0.008, side * 0.22, 0.06);
    rig.wings.push({ inner, outer, side });
  }
  frontLegs(rig, k, c, 0.19, 0.44, 0.12,
    { upper: 0.21, lower: 0.21, thigh: 0.08, shin: 0.066, paw: [0.10, 0.058, 0.08], bend: 1, restX: 0.04, slots: [1, 1] });
  const R = [0.30, 0.27, 0.29];
  const h = rig.head = group(b, 0.25, 1.0);
  // One shell spans the head, ridge spikes and frills.
  k.blob(h, c.coat, 0, 0, 0, ...R, { cover: false });
  k.cover(h, -0.01, 0, 0, 0.315, 0.31, 0.325, { slots: 1 });
  k.blob(h, c.coat, 0.2, -0.08, 0, 0.17, 0.11, 0.17, { slots: 1 });
  k.blob(h, c.light, 0.2, -0.145, 0, 0.16, 0.055, 0.14, { cover: false });
  for (const [x, y] of [[-0.03, 0.26], [-0.13, 0.22]]) k.point(h, c.dark, x, y, 0, 0.035, 0.055, 0.025).rotation.z = 0.5;
  for (const side of SIDES) {
    const horn = group(h, -0.08, 0.2, side * 0.13);
    horn.rotation.z = 0.6;
    horn.rotation.x = side * 0.3;
    k.point(horn, c.light, 0, 0.075, 0, 0.055, 0.1, 0.05);
    k.hit(horn, 0, 0.08, 0, 0.098);
    k.point(h, plate, -0.06, -0.04, side * 0.27, 0.035, 0.085, 0.018).rotation.set(side * 1.75, 0, 0.9);
    k.point(h, plate, -0.1, 0.05, side * 0.25, 0.03, 0.07, 0.016).rotation.set(side * 1.6, 0, 1.1);
    k.ball(h, c.ink, 0.355, -0.04, side * 0.055, 0.018, 0.014, 0.02);
    eye(rig, k, h, c, R, 0.06, 0.13, 0.1, side, { splay: 0.52, pupil: [0.26, 0.74], shell: true });
  }
  chain(rig, k, c, [-0.44, 0.14, 0], [
    [0.17, 0.10, 0.2, 0.8], [0.15, 0.085, -0.15, 0.35], [0.14, 0.07, -0.05, 0.3],
    [0.13, 0.058, -0.05, 0.25], [0.11, 0.047, -0.1, 0.2], [0.09, 0.038, -0.2, 0.2],
  ], { marks: [1, 3, 5], tip: true });
}

// Round plum spider crouched on eight banded legs, heart-marked abdomen.
function spider(rig, k) {
  const c = palette(rig, k, { coat: 0x7d5ea2, dark: 0x3e325c, light: 0xf4adbd, iris: 0x3b3a7a, sheen: 1 });
  const b = rig.body;
  // Abdomen and markings breathe together; the hit sphere is on the body.
  const AR = [0.36, 0.33, 0.34];
  const ab = group(b, -0.32, 0.44);
  ab.rotation.z = -0.15;
  k.ball(ab, c.coat, 0, 0, 0, ...AR);
  k.hit(b, -0.32, 0.44, 0, 0.36);
  breathe(rig, 0.025, ab);
  for (const side of SIDES) {
    k.ball(ab, c.light, 0.08, 0.316, side * 0.05, 0.05, 0.022, 0.055);
    for (const [x, y] of [[0.06, 0.16], [-0.08, 0.15], [-0.21, 0.1]]) {
      for (const s of SIDES) mark(k, ab, c.light, [0, 0, 0], AR, y + s * 0.02, x, 0.03, 0.014, { side, twist: s * 0.8 });
    }
  }
  k.point(ab, c.light, -0.01, 0.322, 0, 0.022, 0.06, 0.085).rotation.z = Math.PI / 2;
  const R = [0.28, 0.24, 0.27];
  const h = rig.head = group(b, 0.08, 0.40);
  k.blob(h, c.coat, 0, 0, 0, ...R, { cover: false });
  k.cover(h, 0.005, 0, 0, 0.29, 0.245, 0.285);
  // The soft fangs and their bases under the eyes, as one shell.
  k.cover(h, front(R, -0.16, 0.045) - 0.005, -0.17, 0, 0.05, 0.07, 0.095);
  for (const side of SIDES) {
    eye(rig, k, h, c, R, 0.05, 0.1, 0.092, side, { splay: 0.3, pupil: [0.62, 0.66] });
    eye(rig, k, h, c, R, 0.19, 0.08, 0.034, side, { splay: 0.35 });
    eye(rig, k, h, c, R, 0.12, 0.175, 0.03, side, { splay: 0.9 });
    k.ball(h, c.light, front(R, -0.07, 0.17) - 0.012, -0.07, side * 0.17, 0.026, 0.03, 0.045);
    k.ball(h, c.coat, front(R, -0.15, 0.045) - 0.01, -0.15, side * 0.045, 0.035, 0.05, 0.032);
    k.point(h, c.light, front(R, -0.15, 0.045) + 0.01, -0.2, side * 0.045, 0.014, 0.025, 0.014).rotation.z = Math.PI;
    const palp = group(h, front(R, -0.12, 0.11) - 0.03, -0.12, side * 0.11);
    k.ball(palp, c.coat, 0.04, -0.02, 0, 0.05, 0.026, 0.026).rotation.z = -0.4;
    k.ball(palp, c.dark, 0.085, -0.045, 0, 0.022, 0.022, 0.022);
    k.hit(palp, 0.055, -0.028, 0, 0.05);
    rig.palps.push({ node: palp, side });
  }
  for (const [x, z, a] of [[-0.05, -0.06, -0.3], [0, 0, 0], [-0.1, 0.05, 0.3], [0.03, 0.07, 0.4], [0.03, -0.08, -0.4]]) {
    k.point(h, c.coat, x, 0.22, z, 0.022, 0.05, 0.022).rotation.set(a, 0, 0.3);
  }
  // Splayed pairs start at the front body, not the abdomen. Separate links
  // and small joint proxies leave the visible wedges between the feet empty.
  for (let i = 0; i < 4; i += 1) {
    for (const side of SIDES) leg(rig, k, c, 0.14 - i * 0.11, 0.38, side * 0.16, {
      upper: 0.36, lower: 0.44, thigh: 0.058, shin: 0.052,
      paw: [0.06, 0.04, 0.045], bend: -1, fan: -side * (0.4 + i * 0.68),
      reach: [0.50, 0.54, 0.54, 0.50][i], side, spider: true,
    });
  }
}

// Round owl perched on a short log: facial disc, ear tufts, folded wings.
function owl(rig, k) {
  const c = palette(rig, k, { coat: 0xa27f61, dark: 0x5f4636, light: 0xf6e8cf, iris: 0xffa531, nose: 0xe7a447, grain: 'feather', sheen: 0.7 });
  const disc = k.material(0xf0dfc2, { roughness: 0.9, sheen: 0.8, sheenColor: 0xffffff });
  const amber = c.nose;
  const bark = k.material(0x76563f, { map: grain(rig, 'fur'), roughness: 0.95 });
  const wood = k.material(0xd9b88b, { roughness: 0.9 });
  const leaf = k.material(0x86bf67, { roughness: 0.6, sheen: 0.4, sheenColor: 0xd8ffc0 });
  // The perch is on the root, so it stays put while the owl hops or is held.
  const r = rig.root;
  k.rod(r, bark, 0, 0.11, 0, 0.11, 0.44, 0.11).rotation.x = Math.PI / 2;
  for (const side of SIDES) k.ball(r, wood, 0, 0.11, side * 0.44, 0.095, 0.095, 0.012);
  k.shell(k.point(r, leaf, -0.07, 0.24, 0.26, 0.035, 0.05, 0.012), 'cone').rotation.z = 0.4;
  k.shell(k.point(r, leaf, -0.04, 0.23, 0.31, 0.03, 0.045, 0.01), 'cone').rotation.z = -0.5;
  for (let i = 0; i < 6; i += 1) k.hit(r, 0, 0.11, -0.36 + i * 0.144, 0.135);
  const b = rig.body;
  // The chest and its flecks breathe together with the body.
  const chest = group(b, 0.13, 0.51);
  const CR = [0.21, 0.29, 0.23];
  k.shell(k.ball(chest, c.light, 0, 0, 0, ...CR));
  for (const [y, z] of [[0.09, -0.07], [0.09, 0.07], [-0.01, 0], [-0.09, -0.09], [-0.09, 0.09], [-0.17, 0]]) {
    for (const s of SIDES) mark(k, chest, c.dark, [0, 0, 0], CR, y, z + s * 0.013, 0.02, 0.016, { twist: s * 0.7 });
  }
  breathe(rig, 0.025, k.blob(b, c.coat, 0, 0.57, 0, 0.32, 0.37, 0.31), chest);
  for (const side of SIDES) {
    k.ball(b, amber, 0.05, 0.225, side * 0.1, 0.06, 0.03, 0.05);
    for (const dz of [-0.03, 0, 0.03]) {
      k.point(b, amber, 0.10, 0.20, side * 0.1 + dz, 0.013, 0.035, 0.013).rotation.z = -Math.PI / 2 - 0.6;
    }
    k.hit(b, 0.07, 0.21, side * 0.1, 0.07);
    const wing = group(b, -0.02, 0.77, side * 0.26);
    k.shell(k.ball(wing, c.coat, -0.06, -0.19, side * 0.03, 0.17, 0.28, 0.075)).rotation.z = 0.25;
    k.shell(k.ball(wing, c.dark, -0.11, -0.34, side * 0.035, 0.11, 0.11, 0.065)).rotation.z = 0.35;
    k.shell(k.ball(wing, c.dark, -0.15, -0.40, side * 0.03, 0.07, 0.07, 0.05)).rotation.z = 0.45;
    for (const [x, y] of [[0.02, -0.1], [-0.03, -0.2], [0.0, -0.28], [-0.07, -0.3]]) {
      k.ball(wing, c.light, x, y, side * 0.1, 0.02, 0.02, 0.012);
    }
    rig.flaps.push({ node: wing, side });
  }
  chain(rig, k, c, [-0.22, 0.34, 0], [[0.12, 0.09, 0.9], [0.10, 0.075, 0.25]], { marks: [1] });
  const R = [0.30, 0.28, 0.33];
  const h = rig.head = group(b, 0.03, 0.99);
  k.blob(h, c.coat, 0, 0, 0, ...R);
  for (const side of SIDES) {
    const at = front(R, -0.01, 0.115);
    k.shell(k.ball(h, c.dark, at - 0.085, -0.01, side * 0.115, 0.09, 0.175, 0.15));
    k.ball(h, disc, at - 0.072, -0.01, side * 0.115, 0.09, 0.16, 0.135);
    eye(rig, k, h, c, R, 0.02, 0.11, 0.1, side, { splay: 0.25, pupil: [0.6, 0.62], out: 0.03, shell: true });
    mark(k, h, c.light, [0, 0, 0], R, 0.15, side * 0.1, 0.03, 0.085, { twist: -side * 0.45 });
    const tuft = group(h, -0.03, 0.22, side * 0.16);
    k.shell(k.point(tuft, c.dark, 0, 0.07, 0, 0.05, 0.09, 0.035), 'cone');
    k.point(tuft, c.coat, 0.025, 0.035, 0, 0.035, 0.06, 0.028);
    rig.ears.push({ node: tuft, pitch: 0.25, roll: side * 0.4, side, floppy: false });
  }
  k.shell(k.point(h, amber, front(R, -0.07, 0) + 0.005, -0.07, 0, 0.035, 0.06, 0.03), 'cone').rotation.z = Math.PI + 0.3;
}

function smooth(t) {
  const u = clamp(t, 0, 1);
  return u * u * (3 - 2 * u);
}

function bump(u, from, to) {
  return Math.sin(Math.PI * clamp((u - from) / (to - from), 0, 1));
}

// Eases in over `ramp` from `from`, holds, and eases out from `to`.
function hold(u, from, to, ramp) {
  return smooth((u - from) / ramp) * (1 - smooth((u - to) / ramp));
}

// The part of the body height that keeps paws planted on the floor.
function grounded(p) {
  return (p.bob || 0) + 0.025 * (p.perk || 0) - 0.03 * (p.rest || 0);
}

function plant(leg, x, y) {
  const { upper: a, lower: b, bend } = leg;
  const distance = clamp(Math.hypot(x, y), Math.abs(a - b) + 0.002, a + b - 0.002);
  const atHip = Math.acos(clamp((a * a + distance * distance - b * b) / (2 * a * distance), -1, 1));
  const atKnee = Math.acos(clamp((distance * distance - a * a - b * b) / (2 * a * b), -1, 1));
  leg.hip.rotation.z = Math.atan2(y, x) - bend * atHip;
  leg.knee.rotation.z = bend * atKnee;
  leg.ankle.rotation.z = -leg.hip.rotation.z - leg.knee.rotation.z;
}

// Paws stay planted at rest; a wave lifts the chosen front paw, and a hop
// or hold tucks them. `lift` adds a per-leg idle tap.
function poseLegs(rig, p, lift = null) {
  const { time, hop, held } = p, wave = p.wave || 0, bounce = p.bounce || 0;
  const ground = grounded(p), waveLeg = p.waveLeg === 0 ? 0 : 1;
  for (let i = 0; i < rig.legs.length; i += 1) {
    const l = rig.legs[i], spider = l.reach !== undefined;
    const tuck = 0.095 * hop + 0.05 * bounce + held * (0.090 + 0.024 * Math.sin(time * 3.0 + i));
    const raise = i === waveLeg ? wave * (0.15 + 0.03 * Math.sin(time * 11)) : 0;
    const reachOut = i === waveLeg ? wave * 0.07 : 0;
    l.base.rotation.y = l.fan + (spider ? l.side * held * 0.12 : 0);
    plant(l, (spider ? l.reach - tuck * 0.45 : l.restX - tuck * 0.3) + reachOut,
      l.floor - l.y - ground + tuck + raise + (lift ? lift[i] : 0));
  }
}

// Species idle gestures. `q` fades them out under a hop, hold or cue; `u`
// is the phase within the idle period. They add to the generic pose.
function catIdle(rig, p, q, u) {
  poseLegs(rig, p);
  const flick = q * hold(u, 0.08, 0.30, 0.05);
  for (let i = 4; i < rig.tail.length; i += 1) {
    const joint = rig.tail[i].joint;
    joint.rotation.y += 0.22 * flick * Math.sin(p.time * 6 - i);
    joint.rotation.z -= 0.18 * flick;
  }
  const twitch = q * bump(u, 0.42, 0.47);
  if (rig.ears[1]) rig.ears[1].node.rotation.x += 0.4 * twitch;
  const slowBlink = q * hold(u, 0.70, 0.80, 0.04);
  for (const lid of rig.eyes) lid.scale.y *= 1 - 0.75 * slowBlink;
  rig.head.rotation.x += 0.14 * q * hold(u, 0.55, 0.90, 0.08);
}

function dogIdle(rig, p, q, u) {
  poseLegs(rig, p);
  const tongue = rig.tongue;
  tongue.mesh.scale.y = tongue.base * (1 + 0.25 * Math.sin(p.time * 7));
  const tilt = q * hold(u, 0.15, 0.40, 0.06);
  rig.head.rotation.x += 0.26 * tilt;
  for (const e of rig.ears) e.node.rotation.z += 0.15 * tilt * (e.side > 0 ? 1 : 0.4);
  rig.head.rotation.y -= 0.3 * q * hold(u, 0.60, 0.80, 0.07);
}

function wolfIdle(rig, p, q, u) {
  poseLegs(rig, p);
  const howl = q * hold(u, 0.20, 0.36, 0.07);
  rig.head.rotation.z += 0.32 * howl;
  rig.body.rotation.z += 0.04 * howl;
  for (const e of rig.ears) {
    e.node.rotation.x += e.side * 0.12 * q * Math.sin(p.time * 0.9 + e.side);
    e.node.rotation.z -= 0.25 * howl;
  }
  for (const lid of rig.eyes) lid.scale.y *= 1 - 0.5 * howl;
  rig.head.rotation.y += 0.3 * q * (hold(u, 0.58, 0.68, 0.05) - hold(u, 0.72, 0.82, 0.05));
}

function tigerIdle(rig, p, q, u) {
  poseLegs(rig, p);
  const yawn = q * hold(u, 0.30, 0.44, 0.06);
  rig.jaw.rotation.z = -0.5 * yawn;
  rig.head.rotation.z += 0.2 * yawn;
  for (const lid of rig.eyes) lid.scale.y *= 1 - 0.8 * yawn;
  for (let i = 3; i < rig.tail.length; i += 1) {
    rig.tail[i].joint.rotation.y += 0.12 * Math.sin(p.time * 2.4 - i * 0.6) * (0.5 + 0.5 * q);
  }
  const flick = q * bump(u, 0.72, 0.76);
  for (const e of rig.ears) e.node.rotation.x += 0.3 * flick * e.side;
}

function dragonIdle(rig, p, q, u) {
  poseLegs(rig, p);
  const t = p.time, stretch = q * hold(u, 0.25, 0.42, 0.08);
  const flap = ((p.wave || 0) + (p.bounce || 0)) * Math.sin(t * 9);
  const open = 0.45 * stretch + 0.4 * p.hop + 0.3 * p.held;
  for (const w of rig.wings) {
    w.inner.rotation.x = -w.side * (1.05 - open + 0.04 * Math.sin(t * 2.0) + 0.16 * flap
      + 0.14 * p.held * Math.sin(t * 12));
    w.outer.rotation.x = -w.side * (0.40 - 0.7 * open + 0.05 * Math.sin(t * 2.0 - 0.7));
  }
  rig.head.rotation.z -= 0.08 * q * bump(u, 0.70, 0.78);
}

function spiderIdle(rig, p, q, u) {
  const t = p.time;
  const lift = rig.legs.map((_, i) => 0.012 * q * Math.sin(t * 1.8 + i * 0.9));
  lift[1] += 0.07 * q * (bump(u, 0.10, 0.18) + bump(u, 0.19, 0.27));
  lift[5] += 0.06 * q * bump(u, 0.55, 0.63);
  poseLegs(rig, p, lift);
  for (const palp of rig.palps) {
    palp.node.rotation.z = 0.15 * Math.sin(t * 3.1 + palp.side) * (0.4 + 0.6 * q)
      + 0.3 * ((p.perk || 0) + (p.alert || 0));
  }
  rig.head.rotation.z += 0.05 * q * bump(u, 0.45, 0.55);
}

function owlIdle(rig, p, q, u) {
  const t = p.time;
  rig.head.rotation.y += q * (0.75 * hold(u, 0.10, 0.28, 0.07) - 0.6 * hold(u, 0.50, 0.64, 0.07));
  rig.head.rotation.x += 0.22 * q * hold(u, 0.78, 0.90, 0.05);
  const blink = q * bump(u, 0.40, 0.46);
  for (const lid of rig.eyes) lid.scale.y *= 1 - 0.85 * blink;
  // Wings stay tucked; one rises for a wave, both spread for a hop or hold.
  const bounce = p.bounce || 0;
  for (let i = 0; i < rig.flaps.length; i += 1) {
    const f = rig.flaps[i];
    const wave = i === (p.waveLeg === 0 ? 0 : 1) ? (p.wave || 0) : 0;
    const spread = Math.min(1.1, 0.9 * wave + 0.7 * p.hop + 0.5 * p.held + 0.4 * bounce);
    f.node.rotation.x = -f.side * (1.1 * spread + 0.03 * Math.sin(t * 1.4)
      + 0.12 * Math.sin(t * 14) * Math.max(wave, p.held, bounce));
  }
}

// scale: root size; breath: breathing rate (×0.1 so it stays continuous over
// the 20π clock); wag/wagRate/sway: tail; shadow: [x, length, depth].
const SPECIES = new Map([
  ['cat',    [cat,    { scale: 1.15, breath: 1.6, wag: 0.05, wagRate: 2.1, sway: 0.03, shadow: [-0.04, 0.62, 0.55], idle: catIdle }]],
  ['dog',    [dog,    { scale: 1.18, breath: 2.0, wag: 0.32, wagRate: 5.4, sway: 0.03, shadow: [-0.08, 0.66, 0.50], idle: dogIdle }]],
  ['wolf',   [wolf,   { scale: 1.05, breath: 1.6, wag: 0.06, wagRate: 2.1, sway: 0.04, shadow: [-0.12, 0.70, 0.62], idle: wolfIdle }]],
  ['tiger',  [tiger,  { scale: 1.05, breath: 1.4, wag: 0.08, wagRate: 2.1, sway: 0.05, shadow: [-0.08, 0.95, 0.52], idle: tigerIdle }]],
  ['dragon', [dragon, { scale: 0.95, breath: 1.6, wag: 0.07, wagRate: 2.1, sway: 0.03, shadow: [-0.08, 0.68, 0.58], idle: dragonIdle }]],
  ['spider', [spider, { scale: 1.15, breath: 1.8, wag: 0,    wagRate: 2.1, sway: 0,    shadow: [-0.10, 0.80, 0.75], idle: spiderIdle }]],
  ['owl',    [owl,    { scale: 1.08, breath: 1.4, wag: 0.03, wagRate: 2.1, sway: 0.02, shadow: [0.0,   0.46, 0.55], idle: owlIdle }]],
]);

export function createPetRig(requestedSpecies) {
  const species = SPECIES.has(requestedSpecies) ? requestedSpecies : 'cat';
  const [build, motion] = SPECIES.get(species);
  const root = new THREE.Group();
  root.scale.setScalar(motion.scale);
  const rig = {
    species, motion, root, body: group(root), head: null, glow: null, jaw: null, tongue: null,
    legs: [], tail: [], eyes: [], ears: [], wings: [], flaps: [], palps: [], breath: [], proxies: [],
    geometries: new Set(), materials: new Set(), textures: new Set(), disposed: false,
  };
  const k = kit(rig);
  build(rig, k);
  // Soft ground contact, not a hit target and not lifted by the hop.
  const disc = new THREE.RingGeometry(0, 1, 40, 5);
  const ring = disc.getAttribute('position'), rgba = new Float32Array(ring.count * 4).fill(1);
  for (let i = 0; i < ring.count; i += 1) rgba[i * 4 + 3] = 0.26 * (1 - smooth(Math.hypot(ring.getX(i), ring.getY(i))));
  disc.setAttribute('color', new THREE.BufferAttribute(rgba, 4));
  const shade = new THREE.MeshBasicMaterial({ color: 0x1b130e, vertexColors: true, transparent: true, depthWrite: false });
  rig.geometries.add(disc);
  rig.materials.add(shade);
  const [shadowX, shadowLength, shadowDepth] = motion.shadow;
  k.mesh(root, disc, shade, shadowX, 0.005, 0, shadowLength, shadowDepth).rotation.x = -Math.PI / 2;
  if (rig.proxies.length > HIT_CIRCLE_LIMIT) throw new Error('Too many pet hit proxies');
  applyPetPose(rig, createPetAnimation(rig).pose);
  return rig;
}

export function disposePetRig(rig) {
  if (rig.disposed) return;
  rig.disposed = true;
  rig.root.removeFromParent();
  rig.root.clear();
  for (const geo of rig.geometries) geo.dispose();
  for (const mat of rig.materials) mat.dispose();
  for (const texture of rig.textures) texture.dispose();
  rig.geometries.clear();
  rig.materials.clear();
  rig.textures.clear();
  for (const items of [rig.legs, rig.tail, rig.eyes, rig.ears, rig.wings, rig.flaps, rig.palps, rig.breath, rig.proxies]) {
    items.length = 0;
  }
  rig.body = rig.head = rig.glow = rig.jaw = rig.tongue = null;
}

export function createPetAnimation(rig) {
  return {
    // `flash`: manual click glow; `cueFlash`: a reaction cue's glow under
    // Reduce Motion (separate, so ending a cue never cuts a click glow).
    time: 0, jump: -1, held: 0, flash: 0, cueFlash: 0,
    posture: 'neutral', weights: { work: 0, review: 0, plan_test: 0, input: 0, idle: 0 }, cue: null, pulse: 0,
    pose: {
      // `x` and the resting `yaw` never change: the pet stays where it sits.
      time: 0, x: 0, yaw: REST_YAW, bob: 0, hop: 0, held: 0, flash: 0, quiet: 1,
      focus: 0, tilt: 0, scan: 0, alert: 0, rest: 0,
      wave: 0, waveLeg: 1, bow: 0, bounce: 0, nod: 0, look: 0, perk: 0, pulse: 0,
    },
  };
}

// Native reaction tokens (Pet3DPose / Pet3DCue raw values). Every species
// uses the same generic head, body, ear, wing and front-leg channels, so no
// species needs its own reaction data. Anything else is ignored.
export const PET_POSTURES = Object.freeze(['neutral', 'work', 'review', 'plan_test', 'input', 'idle']);
export const PET_CUES = Object.freeze(['greet', 'perk', 'look', 'nod', 'wave_bow', 'wave_bounce']);
export const MAX_CUE_SECONDS = 2; // Pet3DCue.maxDuration
const POSTURE_KEYS = ['work', 'review', 'plan_test', 'input', 'idle'];
const POSTURE_RATE = 2.5;
const PULSE_SECONDS = 0.8; // Pet3DBridgeCommand.pulseLifetime
const FLASH_DECAY = 2.7; // per second

export function setPetPosture(animation, token) {
  if (!PET_POSTURES.includes(token)) return false;
  animation.posture = token;
  return true;
}

// One bounded cue; a new one replaces the current one (no queue). It never
// outlives `seconds` (the life it has left, at most MAX_CUE_SECONDS). With
// Reduce Motion it is only a brief glow, like a click, faded by then too.
export function playPetCue(animation, token, seconds, reducedMotion = false) {
  if (!PET_CUES.includes(token) || !Number.isFinite(seconds) || !(seconds > 0)) return false;
  const life = Math.min(seconds, MAX_CUE_SECONDS);
  animation.pulse = 0;
  if (reducedMotion) {
    animation.cue = null;
    animation.cueFlash = Math.min(0.8, life * FLASH_DECAY);
    return true;
  }
  animation.cueFlash = 0;
  animation.cue = { kind: token, t: 0, duration: life };
  return true;
}

export function cancelPetCue(animation) {
  animation.cue = null;
  animation.cueFlash = 0;
}

// Ends only a Reduce Motion cue glow (the manual click glow is kept).
export function clearPetCueGlow(animation) {
  animation.cueFlash = 0;
}

// "Some key was pressed": a brief ear/head twitch, never while a cue plays.
export function pulsePet(animation) {
  if (animation.cue) return false;
  animation.pulse = 1;
  return true;
}

export function clearPetPulse(animation) {
  animation.pulse = 0;
}

export function finiteFrameDelta(seconds) {
  return Number.isFinite(seconds) ? clamp(seconds, 0, 0.1) : 0;
}

export function pokePet(animation, reducedMotion) {
  // Direct input outranks every reaction cue.
  animation.cue = null;
  animation.cueFlash = 0;
  animation.pulse = 0;
  if (reducedMotion) animation.flash = 1;
  else if (animation.jump < 0) animation.jump = 0;
}

// All transforms come from the pose, not from accumulated positions or
// Euler changes. The pet never travels: `x` stays 0 and the yaw returns to
// rest after a greeting turn. The native panel is never moved by this.
// Reduce Motion keeps the last exact pose.
export function advancePet(rig, anim, seconds, reducedMotion = false, held = false) {
  const dt = finiteFrameDelta(seconds), pose = anim.pose;
  pose.flash = Math.max(anim.flash, anim.cueFlash);
  anim.flash = Math.max(0, anim.flash - dt * FLASH_DECAY);
  anim.cueFlash = Math.max(0, anim.cueFlash - dt * FLASH_DECAY);
  if (reducedMotion) return pose;
  if (held) {
    anim.jump = -1;
    anim.cue = null;
    anim.pulse = 0;
  }
  if (anim.jump >= 0) {
    anim.jump += dt;
    if (anim.jump >= 0.44) anim.jump = -1;
  }
  // Cue clock (bounded) and pulse decay; postures ease in and out.
  let cue = anim.cue;
  if (cue) {
    cue.t += dt;
    if (!(cue.t < cue.duration)) anim.cue = cue = null;
  }
  anim.pulse = Math.max(0, anim.pulse - dt / PULSE_SECONDS);
  const w = anim.weights;
  for (const key of POSTURE_KEYS) {
    const target = anim.posture === key ? 1 : 0;
    w[key] = clamp(w[key] + clamp(target - w[key], -dt * POSTURE_RATE, dt * POSTURE_RATE), 0, 1);
  }
  anim.held = clamp(anim.held + (held ? 1 : -1) * dt * 6.5, 0, 1);
  // 20π is a common period of the idle harmonics and gestures.
  anim.time = (anim.time + dt) % (TAU * 10);
  pose.time = anim.time;
  pose.x = 0;
  pose.yaw = REST_YAW;
  pose.held = anim.held;
  pose.hop = anim.jump >= 0 ? Math.sin(Math.PI * anim.jump / 0.44) : 0;
  const kind = cue ? cue.kind : '';
  const u = cue ? clamp(cue.t / cue.duration, 0, 1) : 0;
  const e = cue ? bump(u, 0, 1) : 0;
  pose.wave = kind === 'greet' || kind === 'wave_bounce' ? e : kind === 'wave_bow' ? bump(u, 0, 0.6) : 0;
  pose.bow = kind === 'wave_bow' ? bump(u, 0.45, 1) : 0;
  pose.bounce = kind === 'wave_bounce' ? Math.abs(Math.sin(3 * Math.PI * u)) * e
    : kind === 'perk' ? 0.35 * Math.abs(Math.sin(2 * Math.PI * u)) * e : 0;
  pose.nod = kind === 'nod' ? Math.max(0, Math.sin(4 * Math.PI * u)) * e : 0;
  pose.look = kind === 'look' ? e : 0;
  pose.perk = kind === 'perk' || kind === 'greet' ? e : 0;
  pose.pulse = anim.pulse;
  pose.focus = w.work;
  pose.tilt = w.review;
  pose.scan = w.plan_test;
  pose.alert = w.input;
  pose.rest = w.idle;
  if (kind === 'wave_bow' || kind === 'wave_bounce') {
    // Face the desktop pet (left: calmer bow, right: livelier bounce), then
    // turn back to rest before the cue ends.
    const target = kind === 'wave_bow' ? LEFT_YAW : REST_YAW;
    const toward = smooth(u / 0.2) * (1 - smooth((u - 0.8) / 0.2));
    pose.yaw += Math.atan2(Math.sin(target - pose.yaw), Math.cos(target - pose.yaw)) * toward;
  }
  // The front leg nearer the camera on the side it faces (fixed per cue).
  pose.waveLeg = kind === 'wave_bow' ? 0 : kind === 'wave_bounce' ? 1 : Math.cos(pose.yaw) > 0 ? 1 : 0;
  // Idle gestures give way to direct input and reactions.
  pose.quiet = 1 - Math.max(pose.held, pose.hop, e);
  pose.bob = Math.sin(pose.time * rig.motion.breath) * 0.006;
  return pose;
}

export function applyPetPose(rig, p) {
  if (rig.disposed) return;
  const { time, hop, held } = p, m = rig.motion;
  const wave = p.wave || 0, bow = p.bow || 0, bounce = p.bounce || 0, nod = p.nod || 0, look = p.look || 0;
  const perk = p.perk || 0, pulse = p.pulse || 0, focus = p.focus || 0, tilt = p.tilt || 0;
  const scan = p.scan || 0, alert = p.alert || 0, rest = p.rest || 0;
  const quiet = p.quiet === undefined ? 1 : p.quiet;
  rig.root.position.x = p.x;
  rig.root.rotation.y = p.yaw;
  rig.body.position.y = grounded(p) + 0.25 * hop + 0.11 * held + 0.12 * bounce;
  rig.body.rotation.z = 0.12 * held - 0.045 * hop - 0.08 * bow + 0.03 * alert - 0.02 * rest;
  rig.head.rotation.z = Math.sin(time * 1.3) * 0.03 - 0.13 * held
    - 0.22 * bow - 0.22 * nod + 0.10 * perk + 0.09 * alert - 0.07 * focus - 0.08 * rest;
  rig.head.rotation.y = Math.sin(time * 0.7) * 0.06
    + 0.32 * look + 0.20 * scan * Math.sin(time * 0.8) + 0.05 * pulse * Math.sin(time * 16);
  rig.head.rotation.x = 0.18 * tilt + Math.sin(time * 0.5) * 0.02;
  const blink = time % (TAU / 1.2);
  const eyeOpen = Math.min(1, 0.21 + Math.abs(blink - 3.7) * 12) * (1 - 0.45 * rest);
  for (const lid of rig.eyes) lid.scale.y = eyeOpen;
  for (const e of rig.ears) {
    e.node.rotation.x = e.roll;
    e.node.rotation.z = e.pitch + e.side * Math.sin(time * 2.2) * 0.04 +
      (e.floppy ? 0.19 * held + 0.12 * hop : 0.03 * hop - 0.08 * rest) +
      0.10 * (perk + alert) + 0.08 * pulse;
  }
  const excite = 1 + 1.2 * Math.max(perk, wave, bounce);
  for (let i = 0; i < rig.tail.length; i += 1) {
    const link = rig.tail[i];
    link.joint.rotation.z = link.pitch + Math.sin(time * 1.7 - i * 0.47) * m.sway - 0.045 * held;
    link.joint.rotation.y = link.yaw + Math.sin(time * m.wagRate - i * 0.42) * m.wag * excite;
  }
  const inhale = Math.sin(time * m.breath) * (1 + 0.5 * rest);
  for (const { mesh, base, amount } of rig.breath) mesh.scale.copy(base).multiplyScalar(1 + amount * inhale);
  m.idle(rig, p, quiet, (time % IDLE_PERIOD) / IDLE_PERIOD);
  rig.glow.emissive.setRGB(0.36 * p.flash, 0.23 * p.flash, 0.08 * p.flash);
  rig.root.updateMatrixWorld(true);
}

// Orthographic framing keeps the scale constant during a greeting turn. It
// is close, so the pet fills most of the 240×200 panel with every pose,
// appendage and the contact shadow still inside it.
export function createPetCamera() {
  const camera = new THREE.OrthographicCamera(-1, 1, 1, -1, 0.1, 20);
  camera.position.set(0, 1.93, 6);
  camera.lookAt(0, 0.82, 0);
  camera.updateMatrixWorld(true);
  return camera;
}

export function resizePetCamera(camera, width, height) {
  const halfHeight = 1.25;
  camera.left = -halfHeight * width / height;
  camera.right = -camera.left;
  camera.top = halfHeight;
  camera.bottom = -halfHeight;
  camera.updateProjectionMatrix();
}

// Maximum distance from the original triangle, in CSS pixels before rounding.
const WING_HIT_SLOP_PX = 6;

function sliceHeight(u, peak, span, height) {
  if (u <= peak) return peak === 0 ? height : height * u / peak;
  return height * (span - u) / (span - peak);
}

// Use the longest *projected* edge as the baseline so narrow membranes
// still get a chain along their visible span.
function prepareWingTriangle(out, a, b, c) {
  const ab = Math.hypot(a.x - b.x, a.y - b.y);
  const bc = Math.hypot(b.x - c.x, b.y - c.y);
  const ca = Math.hypot(c.x - a.x, c.y - a.y);
  let span = ab, fromTip = ca, toTip = bc;
  if (bc > ab && bc >= ca) {
    const first = a;
    a = b; b = c; c = first;
    span = bc; fromTip = ab; toTip = ca;
  } else if (ca > ab) {
    const second = b;
    b = a; a = c; c = second;
    span = ca; fromTip = bc; toTip = ab;
  }
  out.span = span;
  if (span === 0) return;
  const dx = (b.x - a.x) / span, dy = (b.y - a.y) / span;
  const tx = c.x - a.x, ty = c.y - a.y;
  const altitude = dx * ty - dy * tx;
  out.ax = a.x; out.ay = a.y; out.dx = dx; out.dy = dy;
  out.height = Math.abs(altitude); out.direction = Math.sign(altitude);
  out.peak = clamp(dx * tx + dy * ty, 0, span);
  out.fromTip = fromTip; out.toTip = toTip;
}

function fitWingCircle(out, slot, slots) {
  const { ax, ay, dx, dy, span, height, direction, peak, fromTip, toTip } = out;
  if (span === 0 || height === 0) return false; // Only exactly degenerate projections.
  const start = span * slot / slots, end = span * (slot + 1) / slots;
  // Center each strip along its length and halfway up the local membrane.
  const mid = (start + end) * 0.5;
  const centerHeight = sliceHeight(mid, peak, span, height) * 0.5;
  out.x = ax + dx * mid - dy * direction * centerHeight;
  out.y = ay + dy * mid + dx * direction * centerHeight;

  const tipWeight = centerHeight / height;
  const bWeight = Math.max(0, (mid - peak * tipWeight) / span);
  const aWeight = Math.max(0, 1 - tipWeight - bWeight);
  const clearance = Math.min(centerHeight, bWeight * height * (span / fromTip), aWeight * height * (span / toTip));

  // The farthest point in a strip is on an end cross-section or at the
  // tip. The disc of radius `clearance` is entirely inside the triangle;
  // cap radial growth from that disc to preserve open notches.
  const halfWidth = Math.max(mid - start, end - mid);
  let needed = Math.hypot(halfWidth, Math.max(centerHeight,
    sliceHeight(start, peak, span, height) - centerHeight, sliceHeight(end, peak, span, height) - centerHeight));
  if (peak > start && peak < end) needed = Math.max(needed, Math.hypot(peak - mid, height - centerHeight));
  out.r = Math.min(needed + 0.15, clearance + WING_HIT_SLOP_PX);
  return true;
}

// Hit shells. An ellipsoid projects to an exact ellipse (semi-axes A ≥ B,
// CSS px), cut into n equal slices along A. Each gets the smallest circle on
// that axis holding it (its end chords are farthest), which leaves the
// ellipse only beside its slice; n is the fewest whose bulge stays small.
// Px: per unit at root scale 1 in the native panel; bulge (+ margin,
// tessellation and rounding stays under 6.1); margin over the outline.
const SHELL_PX = 80, SHELL_MAX_SLOTS = 4, SHELL_BULGE = 4.5, SHELL_MARGIN = 1.0;
const AXES = [new THREE.Vector3(1, 0, 0), new THREE.Vector3(0, 1, 0), new THREE.Vector3(0, 0, 1)];

// Writes [t (centre along A), r] per slice into `out`.
function ellipseSlices(A, B, n, out = null) {
  const e2 = A > 0 ? 1 - (B / A) ** 2 : 0;
  let fits = true;
  for (let i = 0; i < n; i += 1) {
    const from = -A + 2 * A * i / n, to = from + 2 * A / n, t = (from + to) / 2 * e2;
    const reach = x => x * x * e2 - 2 * t * x + t * t + B * B;
    const r = Math.sqrt(Math.max(reach(from), reach(to), 0));
    let bulge = Math.abs(t) + r - A;
    for (let k = 0; k <= 6; k += 1) {
      const x = from + (to - from) * k / 6;
      bulge = Math.max(bulge, Math.sqrt(Math.max(0, r * r - (x - t) ** 2)) - B * Math.sqrt(Math.max(0, 1 - (x / A) ** 2)));
    }
    if (out) { out[i * 3] = t; out[i * 3 + 2] = r; }
    if (Math.min(bulge, r) > SHELL_BULGE) fits = false;
  }
  return fits;
}

function ellipseSliceCount(A, B, max) {
  for (let n = 1; n < max; n += 1) if (ellipseSlices(A, B, n)) return n;
  return max;
}

// Worst-case slots over all views (projected A ≤ largest radius; B between
// the smallest and middle ones). Cones: two slices, three if larger.
function shellSlots(shape, scale, rootScale) {
  const px = SHELL_PX * rootScale;
  if (shape === 'cone') return Math.max(Math.abs(scale.x), Math.abs(scale.z)) * px > 7 ? 3 : 2;
  const [r0, r1, r2] = [scale.x, scale.y, scale.z].map(v => Math.abs(v) * px).sort((p, q) => q - p);
  let slots = 1;
  for (let k = 0; k <= 4; k += 1) slots = Math.max(slots, ellipseSliceCount(r0, r2 + (r1 - r2) * k / 4, SHELL_MAX_SLOTS));
  return slots;
}

// Reuses vectors and the flat output for the life of the scene. Consumers
// should copy the returned array only if retaining it across projections.
export function createHitProjector() {
  const a = new THREE.Vector3(), b = new THREE.Vector3(), c = new THREE.Vector3();
  const wing = { x: 0, y: 0, r: 0 };
  const fit = { n: 0, xyr: new Float64Array(SHELL_MAX_SLOTS * 3) };
  const u = new THREE.Vector3(), v = new THREE.Vector3();
  const circles = [];
  function css(out, point, node, camera, width, height) {
    out.copy(point).applyMatrix4(node.matrixWorld).project(camera);
    out.set((out.x + 1) * width * 0.5, (1 - out.y) * height * 0.5, out.z);
  }
  function tenth(n) { return Math.round(n * 10) / 10; }
  function validPoint(p) {
    return Number.isFinite(p.x) && Number.isFinite(p.y) && Number.isFinite(p.z) && p.z >= -1 && p.z <= 1;
  }
  // The projected ellipse of the unit sphere under `node`, sliced (above).
  function fitEllipsoid({ node, slots }, camera, width, height) {
    css(a, c.set(0, 0, 0), node, camera, width, height);
    if (!validPoint(a)) return false;
    let xx = 0, yy = 0, xy = 0;
    for (const axis of AXES) {
      css(b, axis, node, camera, width, height);
      if (!validPoint(b)) return false;
      const dx = b.x - a.x, dy = b.y - a.y;
      xx += dx * dx; yy += dy * dy; xy += dx * dy;
    }
    const mean = (xx + yy) / 2, spread = Math.hypot((xx - yy) / 2, xy);
    const A = Math.sqrt(mean + spread), B = Math.sqrt(Math.max(0, mean - spread));
    const angle = 0.5 * Math.atan2(2 * xy, xx - yy), cos = Math.cos(angle), sin = Math.sin(angle);
    ellipseSlices(A, B, fit.n = ellipseSliceCount(A, B, slots), fit.xyr);
    for (let i = 0; i < fit.n * 3; i += 3) {
      const t = fit.xyr[i];
      fit.xyr[i] = a.x + cos * t;
      fit.xyr[i + 1] = a.y + sin * t;
    }
    return true;
  }
  // Soft cone: equal slices along its projected axis; each circle reaches
  // the farthest sampled cross-section point (+0.3 px for the sampling).
  function fitCone({ node, slots }, camera, width, height) {
    css(a, c.set(0, -1, 0), node, camera, width, height);
    css(b, AXES[1], node, camera, width, height);
    css(u, c.set(1, -1, 0), node, camera, width, height);
    css(v, c.set(0, -1, 1), node, camera, width, height);
    if (!validPoint(a) || !validPoint(b) || !validPoint(u) || !validPoint(v)) return false;
    const ax = b.x - a.x, ay = b.y - a.y, ux = u.x - a.x, uy = u.y - a.y, vx = v.x - a.x, vy = v.y - a.y;
    fit.n = slots;
    for (let i = 0; i < slots; i += 1) {
      const from = i / slots, to = (i + 1) / slots, mid = (from + to) / 2;
      let reach = 0;
      for (const s of [from, mid, to]) {
        const radius = (1 - s) ** CONE_TAPER, dx = ax * (s - mid), dy = ay * (s - mid);
        for (let k = 0; k < 16; k += 1) {
          const cos = Math.cos(k * TAU / 16), sin = Math.sin(k * TAU / 16);
          reach = Math.max(reach, Math.hypot(dx + radius * (ux * cos + vx * sin), dy + radius * (uy * cos + vy * sin)));
        }
      }
      fit.xyr[i * 3] = a.x + ax * mid;
      fit.xyr[i * 3 + 1] = a.y + ay * mid;
      fit.xyr[i * 3 + 2] = reach + 0.3;
    }
    return true;
  }
  return function project(rig, camera, width, height) {
    circles.length = 0;
    if (rig.disposed || rig.proxies.length > HIT_CIRCLE_LIMIT ||
      !Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height <= 0) return circles;
    const pixelsPerUnit = camera.projectionMatrix.elements[5] * height * 0.5;
    for (const proxy of rig.proxies) {
      const { node, triangle } = proxy;
      let x, y, r;
      if (triangle) {
        if (proxy.slot === 0) {
          css(a, triangle[0], node, camera, width, height);
          css(b, triangle[1], node, camera, width, height);
          css(c, triangle[2], node, camera, width, height);
          if (!validPoint(a) || !validPoint(b) || !validPoint(c)) { circles.length = 0; return circles; }
          prepareWingTriangle(wing, a, b, c);
        }
        if (!fitWingCircle(wing, proxy.slot, proxy.slots)) continue;
        x = wing.x; y = wing.y; r = wing.r;
      } else if (proxy.shape) {
        if (proxy.slot === 0 && !(proxy.shape === 'cone' ? fitCone : fitEllipsoid)(proxy, camera, width, height)) {
          circles.length = 0;
          return circles;
        }
        if (proxy.slot >= fit.n) continue;
        x = fit.xyr[proxy.slot * 3];
        y = fit.xyr[proxy.slot * 3 + 1];
        r = fit.xyr[proxy.slot * 3 + 2] + SHELL_MARGIN;
      } else {
        css(a, proxy.center, node, camera, width, height);
        if (!validPoint(a)) { circles.length = 0; return circles; }
        x = a.x; y = a.y;
        // Proxies attach to rigid joints; the root's uniform scale is the
        // only scaling in their matrix chain.
        const m = node.matrixWorld.elements;
        r = proxy.radius * Math.hypot(m[0], m[1], m[2]) * pixelsPerUnit + 0.55;
      }
      if (!Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(r) || r <= 0) {
        circles.length = 0;
        return circles;
      }
      circles.push(tenth(x), tenth(y), tenth(r));
    }
    return circles;
  };
}
