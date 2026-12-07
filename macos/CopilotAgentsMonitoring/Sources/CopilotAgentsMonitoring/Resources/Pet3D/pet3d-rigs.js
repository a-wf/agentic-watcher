// Original procedural models and their local pose/projection logic. No DOM,
// renderer, external assets or native bridge required to use this module.
import * as THREE from './vendor/three.module.js';

export const HIT_CIRCLE_LIMIT = 64; // Pet3DMessageParser.maxCircles
const TAU = 2 * Math.PI;
const RIGHT_YAW = -0.50;
const LEFT_YAW = Math.PI + 0.50;
const SIDES = [-1, 1];
const lerp = THREE.MathUtils.lerp;
const clamp = THREE.MathUtils.clamp;

function group(parent, x = 0, y = 0, z = 0) {
  const node = new THREE.Group();
  node.position.set(x, y, z);
  parent.add(node);
  return node;
}

// Their origin is over the contact shadow; +X is forward and +Y is up.
function kit(rig) {
  const sphere = new THREE.SphereGeometry(1, 20, 12);
  const cone = new THREE.ConeGeometry(1, 2, 10);
  rig.geometries.add(sphere).add(cone);
  function material(color, options = {}) {
    const mat = new THREE.MeshStandardMaterial({ color, roughness: 0.78, ...options });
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
  function surface(node, mat, vertices, indices) {
    const geometry = new THREE.BufferGeometry();
    geometry.setAttribute('position', new THREE.Float32BufferAttribute(vertices, 3));
    geometry.setIndex(indices);
    geometry.computeVertexNormals();
    rig.geometries.add(geometry);
    return mesh(node, geometry, mat, 0, 0, 0);
  }
  function hit(node, x, y, z, radius) {
    rig.proxies.push({ node, center: new THREE.Vector3(x, y, z), radius });
  }
  function patch(node, a, b, c, slots) {
    const triangle = [a, b, c].map(v => new THREE.Vector3(...v));
    // Reserve one proxy per possible circle so the existing cap also
    // accounts for wing coverage before any poses have been projected.
    for (let slot = 0; slot < slots; slot += 1) rig.proxies.push({ node, triangle, slot, slots });
  }
  return { material, mesh, ball, point, surface, hit, patch };
}

function palette(rig, k, coat, dark, light, iris) {
  const color = {
    coat: k.material(coat), dark: k.material(dark), light: k.material(light),
    iris: k.material(iris, { roughness: 0.32 }),
    ink: k.material(0x1c1827, { roughness: 0.42 }),
    gleam: k.material(0xfff9ee),
  };
  rig.glow = color.coat;
  return color;
}

function eye(rig, k, head, c, x, y, z, radius, side) {
  const socket = group(head, x, y, z);
  socket.rotation.y = -side * 0.62;
  k.ball(socket, c.dark, 0, 0, 0, radius * 0.39, radius * 1.14, radius * 1.09);
  const lid = group(socket, radius * 0.25);
  k.ball(lid, c.iris, 0, 0, 0, radius * 0.33, radius, radius * 0.91);
  k.ball(lid, c.ink, radius * 0.29, 0, 0, radius * 0.18, radius * 0.81, radius * 0.51);
  k.ball(lid, c.gleam, radius * 0.44, radius * 0.36, -side * radius * 0.18,
    radius * 0.08, radius * 0.20, radius * 0.20);
  rig.eyes.push(lid);
}

function ears(rig, k, head, c, kind, y, z) {
  const lining = k.material(kind === 'wolf' ? 0xa79292 : 0xe4a3a0);
  for (const side of SIDES) {
    const ear = group(head, -0.035, y, side * z);
    ear.rotation.x = side * 0.25;
    let pitch;
    if (kind === 'flop') {
      pitch = -0.38;
      k.ball(ear, c.dark, 0, -0.12, side * 0.035, 0.125, 0.26, 0.077);
      k.ball(ear, c.light, 0.079, -0.18, side * 0.055, 0.032, 0.14, 0.05);
      k.hit(ear, 0, -0.06, side * 0.03, 0.12);
      k.hit(ear, 0, -0.24, side * 0.04, 0.095);
    } else if (kind === 'round') {
      pitch = 0.1;
      k.ball(ear, c.dark, 0, 0.073, 0, 0.096, 0.132, 0.106);
      k.ball(ear, c.light, 0.075, 0.090, 0, 0.035, 0.076, 0.061);
      k.hit(ear, 0, 0.085, 0, 0.105);
    } else {
      const height = kind === 'wolf' ? 0.168 : 0.143;
      pitch = kind === 'wolf' ? 0.12 : -0.1;
      k.point(ear, c.coat, 0, height * 0.74, 0, 0.079, height, 0.105);
      k.point(ear, lining, 0.048, height * 0.61, 0, 0.04, height * 0.67, 0.065);
      k.hit(ear, 0, height * 0.44, 0, 0.091);
      k.hit(ear, 0, height * 1.22, 0, 0.043);
    }
    rig.ears.push({ node: ear, pitch, side, floppy: kind === 'flop' });
  }
}

// Rigid links follow a two-bone joint, so the gait changes contact points
// rather than spinning detached primitives about their centers.
function leg(rig, k, c, x, y, z, { upper, lower, thigh, shin, paw, bend, fan = 0, reach, side = 1, spider = false }) {
  const base = group(rig.body, x, y, z);
  const hip = group(base);
  const knee = group(hip, upper);
  const ankle = group(knee, lower);
  k.ball(hip, c.coat, upper * 0.44, 0, 0, upper * 0.70, thigh, thigh * 0.94);
  k.ball(knee, c.dark, 0, 0, 0, shin * 1.15, shin * 1.20, shin * 1.08);
  k.ball(knee, spider ? c.coat : c.dark, lower * 0.47, 0, 0, lower * 0.62, shin, shin * 0.94);
  k.ball(ankle, spider ? c.dark : c.light, paw[0] * 0.26, 0, 0, ...paw);
  if (spider) {
    for (const u of [0.18, 0.51, 0.85]) k.hit(hip, upper * u, 0, 0, thigh * (u < 0.8 ? 1.04 : 0.9));
    for (const u of [0.12, 0.39, 0.66, 0.94]) k.hit(knee, lower * u, 0, 0, shin * (u < 0.4 ? 1.10 : 0.98));
  } else {
    for (const u of [0.29, 0.75]) k.hit(hip, upper * u, 0, 0, thigh * (u < 0.5 ? 0.99 : 0.87));
    for (const u of [0.24, 0.73]) k.hit(knee, lower * u, 0, 0, shin);
    k.hit(ankle, paw[0] * 0.29, 0, 0, Math.min(paw[0], Math.max(paw[1] * 1.40, paw[2] * 0.79)));
  }
  rig.legs.push({ base, hip, knee, ankle, upper, lower, bend, fan, reach, side, floor: paw[1], x, y });
}

function quadruped(rig, k, c, front, rear) {
  for (const [spec, x, z, bend] of [[front, front.x, front.z, -1], [rear, rear.x, rear.z, 1]]) {
    for (const side of SIDES) leg(rig, k, c, x, spec.y, side * z, { ...spec, bend, side });
  }
}

function chain(rig, k, c, anchor, lengths, radii, pitches, markings = [], tip = false) {
  let parent = group(rig.body, ...anchor);
  for (let i = 0; i < lengths.length; i += 1) {
    const length = lengths[i], radius = radii[i];
    const joint = group(parent, i === 0 ? 0 : -lengths[i - 1]);
    k.ball(joint, markings.includes(i) ? c.dark : c.coat,
      -length * 0.45, 0, 0, length * 0.72, radius, radius * 0.94);
    k.hit(joint, -length * 0.44, 0, 0, Math.max(radius * 0.92, length * 0.38));
    rig.tail.push({ joint, pitch: pitches[i] });
    parent = joint;
  }
  if (tip) {
    const end = -lengths[lengths.length - 1];
    k.point(parent, c.light, end, 0, 0, 0.085, 0.13, 0.047).rotation.z = Math.PI / 2;
    k.hit(parent, end, 0, 0, 0.07);
  }
}

function cat(rig, k) {
  const c = palette(rig, k, 0x8b99b1, 0x435375, 0xf1e4d5, 0xa5d8a0);
  const b = rig.body;
  k.ball(b, c.coat, -0.08, 0.62, 0, 0.56, 0.30, 0.29);
  k.ball(b, c.light, 0.29, 0.61, 0, 0.25, 0.27, 0.23);
  k.ball(b, c.dark, -0.24, 0.82, 0, 0.29, 0.11, 0.22);
  for (const x of [-0.41, -0.13, 0.15, 0.37]) k.hit(b, x, 0.63, 0, x === 0.37 ? 0.22 : 0.267);
  const h = rig.head = group(b, 0.48, 0.92);
  k.ball(h, c.coat, 0, 0, 0, 0.26, 0.235, 0.274);
  for (const side of SIDES) {
    eye(rig, k, h, c, 0.19, 0.055, side * 0.154, 0.060, side);
    k.ball(h, c.light, 0.164, -0.081, side * 0.086, 0.12, 0.087, 0.122);
    for (const offset of [-1, 0, 1]) {
      k.ball(h, c.gleam, 0.161, -0.078 + offset * 0.023, side * 0.221, 0.075, 0.006, 0.009)
        .rotation.z = offset * 0.20;
    }
  }
  k.ball(h, k.material(0xd18599), 0.272, -0.045, 0, 0.037, 0.029, 0.054);
  k.hit(h, 0.00, 0, 0, 0.233);
  k.hit(h, 0.20, -0.061, 0, 0.107);
  ears(rig, k, h, c, 'cat', 0.166, 0.156);
  quadruped(rig, k, c,
    { x: 0.30, y: 0.53, z: 0.17, upper: 0.25, lower: 0.26, thigh: 0.084, shin: 0.060, paw: [0.102, 0.059, 0.075] },
    { x: -0.40, y: 0.53, z: 0.17, upper: 0.24, lower: 0.27, thigh: 0.114, shin: 0.066, paw: [0.099, 0.058, 0.078] });
  chain(rig, k, c, [-0.57, 0.71, 0],
    [0.15, 0.14, 0.13, 0.13, 0.12, 0.11, 0.10], [0.074, 0.071, 0.067, 0.062, 0.056, 0.051, 0.043],
    [-0.58, -0.30, -0.40, -0.36, -0.31, -0.36, -0.29], [5, 6]);
}

function dog(rig, k) {
  const c = palette(rig, k, 0xbf8553, 0x674438, 0xf8dcb4, 0xffbc71);
  const b = rig.body;
  k.ball(b, c.coat, -0.14, 0.53, 0, 0.60, 0.29, 0.31);
  k.ball(b, c.coat, 0.27, 0.56, 0, 0.39, 0.37, 0.37);
  k.ball(b, c.light, 0.44, 0.54, 0, 0.25, 0.28, 0.28);
  k.ball(b, c.dark, -0.33, 0.73, 0, 0.32, 0.13, 0.24);
  for (const [x, r] of [[-0.51, 0.23], [-0.25, 0.27], [0.01, 0.30], [0.30, 0.34], [0.52, 0.24]]) k.hit(b, x, 0.56, 0, r);
  const h = rig.head = group(b, 0.48, 0.92);
  k.ball(h, c.coat, 0, 0, 0, 0.30, 0.267, 0.285);
  k.ball(h, c.light, 0.235, -0.076, 0, 0.226, 0.132, 0.208);
  k.ball(h, c.ink, 0.421, -0.042, 0, 0.078, 0.065, 0.126);
  k.ball(h, c.dark, 0.28, -0.178, 0, 0.143, 0.023, 0.147);
  k.hit(h, 0, 0.014, 0, 0.259);
  k.hit(h, 0.29, -0.061, 0, 0.15);
  for (const side of SIDES) eye(rig, k, h, c, 0.20, 0.069, side * 0.169, 0.056, side);
  ears(rig, k, h, c, 'flop', 0.158, 0.238);
  quadruped(rig, k, c,
    { x: 0.29, y: 0.43, z: 0.22, upper: 0.21, lower: 0.19, thigh: 0.128, shin: 0.105, paw: [0.143, 0.072, 0.103] },
    { x: -0.48, y: 0.45, z: 0.19, upper: 0.22, lower: 0.21, thigh: 0.144, shin: 0.096, paw: [0.131, 0.069, 0.10] });
  chain(rig, k, c, [-0.66, 0.68, 0], [0.15, 0.14, 0.13, 0.11, 0.095],
    [0.091, 0.083, 0.072, 0.057, 0.042], [-0.55, -0.27, -0.19, 0.04, 0.19], [4]);
}

function wolf(rig, k) {
  const c = palette(rig, k, 0x60748c, 0x35445b, 0xcad8dd, 0xffd87f);
  const b = rig.body;
  k.ball(b, c.coat, -0.15, 0.81, 0, 0.64, 0.28, 0.285);
  k.ball(b, c.coat, 0.31, 0.92, 0, 0.38, 0.36, 0.33).rotation.z = 0.40;
  k.ball(b, c.light, 0.51, 0.96, 0, 0.23, 0.37, 0.24).rotation.z = -0.35;
  k.ball(b, c.dark, 0.01, 1.07, 0, 0.50, 0.13, 0.229).rotation.z = 0.20;
  for (const [x, y, r] of [[-0.55, 0.80, 0.23], [-0.26, 0.82, 0.26], [0.03, 0.86, 0.27], [0.31, 0.93, 0.32], [0.51, 1.02, 0.25]]) k.hit(b, x, y, 0, r);
  const h = rig.head = group(b, 0.54, 1.19);
  k.ball(h, c.coat, 0, 0, 0, 0.284, 0.23, 0.247);
  k.point(h, c.coat, 0.20, -0.061, 0, 0.18, 0.27, 0.191).rotation.z = -Math.PI / 2 - 0.18;
  k.ball(h, c.light, 0.215, -0.145, 0, 0.222, 0.064, 0.127);
  k.ball(h, c.ink, 0.452, -0.094, 0, 0.067, 0.060, 0.083);
  k.hit(h, 0, 0.0, 0, 0.227);
  k.hit(h, 0.235, -0.075, 0, 0.132);
  k.hit(h, 0.402, -0.101, 0, 0.077);
  for (const side of SIDES) {
    k.point(h, c.light, -0.118, -0.123, side * 0.193, 0.12, 0.20, 0.095).rotation.z = 1.03;
    eye(rig, k, h, c, 0.18, 0.043, side * 0.161, 0.048, side);
  }
  ears(rig, k, h, c, 'wolf', 0.151, 0.156);
  quadruped(rig, k, c,
    { x: 0.33, y: 0.80, z: 0.20, upper: 0.39, lower: 0.39, thigh: 0.106, shin: 0.077, paw: [0.128, 0.065, 0.091] },
    { x: -0.51, y: 0.74, z: 0.19, upper: 0.36, lower: 0.36, thigh: 0.141, shin: 0.077, paw: [0.115, 0.064, 0.083] });
  chain(rig, k, c, [-0.67, 0.84, 0], [0.18, 0.18, 0.17, 0.17, 0.14],
    [0.097, 0.135, 0.146, 0.116, 0.062], [0.51, 0.15, 0.13, 0.09, -0.21], [3, 4]);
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

function tiger(rig, k) {
  const c = palette(rig, k, 0xe68c36, 0x452933, 0xffe8c4, 0xffc85c);
  const stripes = k.material(0x3a2633, { side: THREE.DoubleSide });
  const b = rig.body;
  const bodyCenter = [-0.16, 0.70, 0], bodyRadii = [0.88, 0.38, 0.37];
  k.ball(b, c.coat, ...bodyCenter, ...bodyRadii);
  k.ball(b, c.light, -0.04, 0.55, 0, 0.65, 0.223, 0.344);
  k.ball(b, c.coat, 0.47, 0.75, 0, 0.407, 0.40, 0.391);
  for (const side of SIDES) {
    for (const [x, start, length, width, curl] of [
      [-0.66, 0.04, 2.03, 0.061, 0.21], [-0.39, 0.16, 1.88, 0.056, -0.14],
      [-0.14, 0.01, 1.83, 0.07, 0.14], [0.10, 0.19, 1.55, 0.057, -0.19],
    ]) stripe(k, b, stripes, bodyCenter, bodyRadii, x, side * start, side * length, width, curl);
    stripe(k, b, stripes, [0.47, 0.75, 0], [0.407, 0.40, 0.391], -0.10, 0, side * 1.83, 0.107, 0.30);
  }
  for (const [x, r] of [[-0.79, 0.255], [-0.55, 0.33], [-0.24, 0.36], [0.11, 0.37], [0.46, 0.38], [0.68, 0.26]]) k.hit(b, x, 0.72, 0, r);
  const h = rig.head = group(b, 0.76, 1.01);
  k.ball(h, c.coat, 0, 0, 0, 0.331, 0.291, 0.341);
  for (const side of SIDES) {
    k.ball(h, c.light, 0.064, -0.117, side * 0.224, 0.223, 0.164, 0.162);
    k.ball(h, c.light, 0.246, -0.096, side * 0.12, 0.145, 0.11, 0.143);
    eye(rig, k, h, c, 0.25, 0.049, side * 0.203, 0.057, side);
    stripe(k, h, stripes, [0, 0, 0], [0.331, 0.291, 0.341], 0.10, side * 0.05, side * 0.74, 0.123, -0.31);
    stripe(k, h, stripes, [0, 0, 0], [0.331, 0.291, 0.341], 0.31, side * 0.88, side * 0.60, 0.103, 0.28);
    k.hit(h, 0.078, -0.116, side * 0.22, 0.147);
  }
  k.ball(h, c.ink, 0.344, -0.057, 0, 0.060, 0.047, 0.103);
  k.hit(h, 0, 0.016, 0, 0.282);
  k.hit(h, 0.285, -0.081, 0, 0.12);
  ears(rig, k, h, c, 'round', 0.193, 0.217);
  quadruped(rig, k, c,
    { x: 0.49, y: 0.61, z: 0.25, upper: 0.29, lower: 0.28, thigh: 0.163, shin: 0.110, paw: [0.167, 0.083, 0.119] },
    { x: -0.65, y: 0.62, z: 0.24, upper: 0.29, lower: 0.29, thigh: 0.194, shin: 0.109, paw: [0.158, 0.080, 0.113] });
  chain(rig, k, c, [-0.94, 0.74, 0],
    [0.18, 0.16, 0.16, 0.15, 0.14, 0.13, 0.10], [0.115, 0.109, 0.105, 0.094, 0.085, 0.078, 0.062],
    [0.33, 0.08, -0.12, -0.19, -0.21, -0.30, -0.37], [1, 3, 5, 6]);
}

function membrane(k, node, color, points, triangles, slots = 2) {
  k.surface(node, color, points.flat(), triangles.flat());
  for (const [a, b, c] of triangles) k.patch(node, points[a], points[b], points[c], slots);
}

function dragon(rig, k) {
  const c = palette(rig, k, 0x428b80, 0x255563, 0xfaad78, 0xf9dd7d);
  const web = k.material(0xcf746d, { side: THREE.DoubleSide });
  const tipWeb = k.material(0xe18a73, { side: THREE.DoubleSide });
  const b = rig.body;
  k.ball(b, c.coat, -0.19, 0.64, 0, 0.69, 0.35, 0.31);
  k.ball(b, c.coat, 0.39, 0.82, 0, 0.32, 0.45, 0.26).rotation.z = -0.34;
  k.ball(b, c.light, 0.53, 0.76, 0, 0.22, 0.32, 0.21).rotation.z = -0.36;
  for (const [x, y, r] of [[-0.65, 0.66, 0.28], [-0.35, 0.65, 0.31], [-0.04, 0.66, 0.30], [0.25, 0.76, 0.29], [0.43, 0.93, 0.26]]) k.hit(b, x, y, 0, r);
  for (let i = 0; i < 5; i += 1) {
    const x = -0.71 + i * 0.18, y = 1.02 - (i - 2) ** 2 * 0.033;
    k.point(b, c.dark, x, y, 0, 0.118, 0.15, 0.087).rotation.z = 0.29;
  }
  const h = rig.head = group(b, 0.51, 1.16);
  k.ball(h, c.coat, 0, 0.03, 0, 0.286, 0.246, 0.241);
  k.ball(h, c.coat, 0.237, -0.067, 0, 0.221, 0.111, 0.184);
  k.ball(h, c.light, 0.222, -0.142, 0, 0.217, 0.068, 0.16);
  k.hit(h, 0, 0.026, 0, 0.236);
  k.hit(h, 0.257, -0.073, 0, 0.135);
  for (const side of SIDES) {
    const horn = group(h, -0.127, 0.218, side * 0.143);
    horn.rotation.z = 0.52;
    horn.rotation.x = side * 0.27;
    k.point(horn, c.light, 0, 0.084, 0, 0.086, 0.187, 0.077);
    k.hit(horn, 0, 0.066, 0, 0.076);
    k.hit(horn, 0, 0.182, 0, 0.046);
    k.ball(h, c.dark, 0.362, -0.010, side * 0.109, 0.030, 0.019, 0.027);
    eye(rig, k, h, c, 0.156, 0.090, side * 0.151, 0.060, side);
    const inner = group(b, 0.10, 0.91, side * 0.229);
    const outer = group(inner, 0.16, 0.07, side * 0.57);
    membrane(k, inner, web, [
      [0.11, 0, 0], [0.16, 0.07, side * 0.57],
      [-0.34, 0.07, side * 0.57], [-0.48, -0.02, side * 0.065],
    ], [[0, 1, 2], [0, 2, 3]], 3);
    membrane(k, outer, tipWeb, [
      [0, 0, 0], [-0.085, -0.036, side * 0.49], [-0.26, -0.051, side * 0.33],
      [-0.42, -0.037, side * 0.37], [-0.50, 0, 0],
    ], [[0, 1, 2], [0, 2, 4], [2, 3, 4]]);
    k.ball(inner, c.coat, 0.137, 0.039, side * 0.294, 0.040, 0.045, 0.322);
    k.ball(outer, c.dark, -0.044, -0.021, side * 0.227, 0.034, 0.035, 0.274).rotation.y = -side * 0.16;
    k.ball(outer, c.light, 0, 0.007, 0, 0.056, 0.05, 0.056);
    rig.wings.push({ inner, outer, side });
  }
  quadruped(rig, k, c,
    { x: 0.37, y: 0.55, z: 0.193, upper: 0.26, lower: 0.25, thigh: 0.126, shin: 0.087, paw: [0.124, 0.067, 0.092] },
    { x: -0.57, y: 0.54, z: 0.19, upper: 0.25, lower: 0.25, thigh: 0.163, shin: 0.087, paw: [0.127, 0.067, 0.102] });
  chain(rig, k, c, [-0.72, 0.67, 0], [0.19, 0.17, 0.16, 0.14, 0.13, 0.11, 0.09],
    [0.145, 0.125, 0.105, 0.084, 0.070, 0.057, 0.044], [0.01, -0.11, -0.18, -0.23, -0.28, -0.29, -0.25], [2, 4, 6], true);
}

function spider(rig, k) {
  const c = palette(rig, k, 0x765b93, 0x3c3156, 0xdfa5a8, 0xffc477);
  const b = rig.body;
  k.ball(b, c.coat, -0.37, 0.63, 0, 0.53, 0.414, 0.423).rotation.z = -0.15;
  k.ball(b, c.dark, -0.43, 0.94, 0, 0.307, 0.108, 0.287);
  k.ball(b, c.light, -0.36, 0.969, 0, 0.161, 0.085, 0.108).rotation.z = -0.20;
  k.ball(b, c.light, -0.58, 0.950, 0, 0.070, 0.053, 0.061);
  k.hit(b, -0.60, 0.66, 0, 0.313);
  k.hit(b, -0.34, 0.65, 0, 0.399);
  k.hit(b, -0.08, 0.61, 0, 0.31);
  const h = rig.head = group(b, 0.247, 0.50);
  k.ball(h, c.coat, 0, 0, 0, 0.351, 0.272, 0.309);
  k.hit(h, 0, 0, 0, 0.27);
  k.hit(h, 0.219, -0.049, 0, 0.16);
  for (const side of SIDES) {
    eye(rig, k, h, c, 0.258, 0.063, side * 0.122, 0.086, side);
    eye(rig, k, h, c, 0.16, 0.126, side * 0.226, 0.048, side);
    k.ball(h, c.light, 0.28, -0.128, side * 0.082, 0.090, 0.078, 0.068);
  }
  // Splayed pairs start at the front body, not the abdomen. Separate links
  // and small joint proxies leave the visible wedges between the feet empty.
  for (let i = 0; i < 4; i += 1) {
    for (const side of SIDES) leg(rig, k, c, 0.40 - i * 0.158, 0.48, side * 0.204, {
      upper: 0.423, lower: 0.51, thigh: 0.067, shin: 0.063,
      paw: [0.071, 0.046, 0.051], bend: -1, fan: -side * (0.34 + i * 0.77),
      reach: [0.71, 0.77, 0.78, 0.745][i], side, spider: true,
    });
  }
}

const SPECIES = new Map([
  ['cat',    [cat,    { scale: 1.13, travel: 0.20, stride: 0.117, lift: 0.076, weight: 0.018, wag: 0.12, pace: 2.4 }]],
  ['dog',    [dog,    { scale: 0.99, travel: 0.20, stride: 0.121, lift: 0.083, weight: 0.021, wag: 0.35, pace: 2.5 }]],
  ['wolf',   [wolf,   { scale: 0.97, travel: 0.18, stride: 0.155, lift: 0.101, weight: 0.020, wag: 0.09, pace: 2.2 }]],
  ['tiger',  [tiger,  { scale: 0.72, travel: 0.16, stride: 0.169, lift: 0.100, weight: 0.036, wag: 0.10, pace: 1.8 }]],
  ['dragon', [dragon, { scale: 0.82, travel: 0.17, stride: 0.104, lift: 0.088, weight: 0.025, wag: 0.15, pace: 1.9 }]],
  ['spider', [spider, { scale: 1.03, travel: 0.20, stride: 0.065, lift: 0.125, weight: 0.014, wag: 0,    pace: 3.0 }]],
]);

export function createPetRig(requestedSpecies) {
  const species = SPECIES.has(requestedSpecies) ? requestedSpecies : 'cat';
  const [build, motion] = SPECIES.get(species);
  const root = new THREE.Group();
  root.scale.setScalar(motion.scale);
  const rig = {
    species, motion, root, body: group(root), head: null, glow: null,
    legs: [], tail: [], eyes: [], ears: [], wings: [], proxies: [],
    geometries: new Set(), materials: new Set(), disposed: false,
  };
  const k = kit(rig);
  build(rig, k);
  // Faint ground contact, not a hit target and not lifted by the hop.
  const disc = new THREE.CircleGeometry(1, 36);
  const shade = new THREE.MeshBasicMaterial({ color: 0x000000, transparent: true, opacity: 0.14, depthWrite: false });
  rig.geometries.add(disc);
  rig.materials.add(shade);
  const shadowWidth = species === 'tiger' ? 1.20 : species === 'spider' ? 0.99 : 0.91;
  k.mesh(root, disc, shade, -0.04, 0.005, 0, shadowWidth, species === 'spider' ? 0.67 : 0.43).rotation.x = -Math.PI / 2;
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
  rig.geometries.clear();
  rig.materials.clear();
  for (const items of [rig.legs, rig.tail, rig.eyes, rig.ears, rig.wings, rig.proxies]) items.length = 0;
  rig.body = rig.head = rig.glow = null;
}

export function createPetAnimation(rig) {
  return {
    // `flash`: manual click glow; `cueFlash`: a reaction cue's glow under
    // Reduce Motion (separate, so ending a cue never cuts a click glow).
    time: 0, cycle: 0, jump: -1, held: 0, flash: 0, cueFlash: 0,
    posture: 'neutral', weights: { work: 0, review: 0, plan_test: 0, input: 0, idle: 0 }, cue: null, pulse: 0,
    pose: {
      time: 0, x: -rig.motion.travel, yaw: RIGHT_YAW, step: 0, phase: 0, bob: 0, hop: 0, held: 0, flash: 0,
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

function bump(u, from, to) {
  return Math.sin(Math.PI * clamp((u - from) / (to - from), 0, 1));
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

const REST = 3.6;
const WALK = 2.05;
const TURN = 0.53;
const HALF_CYCLE = REST + WALK + TURN;
function smooth(t) {
  const u = clamp(t, 0, 1);
  return u * u * (3 - 2 * u);
}

// All transforms come from the pose, not from accumulated positions or
// Euler changes. Hold/hop stop the local walk clock; the native panel is
// never moved by this phase. Reduce Motion keeps the last exact pose.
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
  // Input requested and a verified idle stand still; the others keep walking.
  const settle = Math.max(w.input, w.idle);
  anim.held = clamp(anim.held + (held ? 1 : -1) * dt * 6.5, 0, 1);
  // 20π is a common period of the idle harmonics below.
  anim.time = (anim.time + dt) % (TAU * 10);
  if (!held && anim.held === 0 && anim.jump < 0 && !cue && settle < 0.5) {
    anim.cycle = (anim.cycle + dt) % (2 * HALF_CYCLE);
  }
  const dir = anim.cycle < HALF_CYCLE ? 1 : -1;
  const t = anim.cycle % HALF_CYCLE - REST;
  const travel = smooth(t / WALK);
  const walk = smooth(t / 0.25) * smooth((WALK - t) / 0.29);
  const turn = smooth((t - WALK) / TURN);
  const m = rig.motion;
  pose.time = anim.time;
  pose.x = dir * m.travel * (2 * travel - 1);
  pose.yaw = dir > 0 ? lerp(RIGHT_YAW, LEFT_YAW, turn) : lerp(LEFT_YAW, RIGHT_YAW + TAU, turn);
  pose.held = anim.held;
  pose.hop = anim.jump >= 0 ? Math.sin(Math.PI * anim.jump / 0.44) : 0;
  pose.phase = Math.max(0, t) * TAU * m.pace / WALK;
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
    // Face the desktop pet (left: calmer bow, right: livelier bounce).
    const target = kind === 'wave_bow' ? LEFT_YAW : RIGHT_YAW;
    const toward = smooth(u / 0.2) * (1 - smooth((u - 0.8) / 0.2));
    pose.yaw += Math.atan2(Math.sin(target - pose.yaw), Math.cos(target - pose.yaw)) * toward;
  }
  // The front leg nearer the camera on the side it faces (fixed per cue).
  pose.waveLeg = kind === 'wave_bow' ? 0 : kind === 'wave_bounce' ? 1 : Math.cos(pose.yaw) > 0 ? 1 : 0;
  pose.step = walk * (1 - Math.max(pose.held, pose.hop, settle, e));
  pose.bob = Math.sin(pose.time * 1.8) * 0.009
    + m.weight * pose.step * Math.abs(Math.sin(pose.phase));
  return pose;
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

// Front left/right, then rear left/right. Longer animals use a four-beat
// walk; the cat uses a small diagonal trot and the spider alternates quartets.
const WALK_OFFSETS = [0.5, 0, 0.75, 0.25];

export function applyPetPose(rig, p) {
  if (rig.disposed) return;
  const { time, step, phase, bob, hop, held } = p;
  const wave = p.wave || 0, bow = p.bow || 0, bounce = p.bounce || 0, nod = p.nod || 0, look = p.look || 0;
  const perk = p.perk || 0, pulse = p.pulse || 0, focus = p.focus || 0, tilt = p.tilt || 0;
  const scan = p.scan || 0, alert = p.alert || 0, rest = p.rest || 0;
  rig.root.position.x = p.x;
  rig.root.rotation.y = p.yaw;
  rig.body.position.y = bob + 0.25 * hop + 0.11 * held + 0.12 * bounce + 0.025 * perk - 0.03 * rest;
  rig.body.rotation.z = 0.12 * held - 0.045 * hop - 0.08 * bow + 0.03 * alert - 0.02 * rest;
  rig.head.rotation.z = Math.sin(time * 1.3) * 0.048 + Math.sin(phase * 2) * step * rig.motion.weight - 0.13 * held
    - 0.22 * bow - 0.22 * nod + 0.10 * perk + 0.09 * alert - 0.07 * focus - 0.05 * rest;
  rig.head.rotation.y = Math.sin(time * 0.9) * (0.075 - 0.04 * step)
    + 0.32 * look + 0.20 * scan * Math.sin(time * 0.8) + 0.05 * pulse * Math.sin(time * 16);
  rig.head.rotation.x = 0.15 * tilt;
  const blink = time % (TAU / 1.2);
  const eyeOpen = Math.min(1, 0.21 + Math.abs(blink - 3.7) * 12);
  for (const eye of rig.eyes) eye.scale.y = eyeOpen;
  for (const e of rig.ears) {
    e.node.rotation.z = e.pitch + e.side * Math.sin(time * 2.2) * 0.055 +
      (e.floppy ? Math.sin(phase + e.side) * step * 0.24 + held * 0.19 : 0.03 * hop) +
      0.10 * (perk + alert) + 0.08 * pulse;
  }
  for (let i = 0; i < rig.tail.length; i += 1) {
    const link = rig.tail[i];
    link.joint.rotation.z = link.pitch + Math.sin(time * 1.7 - i * 0.47) * 0.068 - 0.045 * held;
    link.joint.rotation.y = Math.sin(time * (rig.species === 'dog' ? 5.4 : 2.1) - i * 0.42) * rig.motion.wag;
  }
  for (const w of rig.wings) {
    const flex = Math.sin(time * 2.0);
    w.inner.rotation.x = -w.side * (0.34 + 0.15 * flex + 0.21 * step + 0.20 * hop - 0.24 * held
      + 0.12 * (wave + bounce) * Math.sin(time * 9));
    w.outer.rotation.x = -w.side * (0.26 + 0.14 * Math.sin(time * 2.0 - 0.7) + 0.17 * step - 0.38 * held);
  }
  // Front legs are indices 0 (far while facing right) and 1 (near).
  const waveLeg = p.waveLeg === 0 ? 0 : 1;
  for (let i = 0; i < rig.legs.length; i += 1) {
    const l = rig.legs[i];
    const spider = l.reach !== undefined;
    const offset = spider ? ((i >> 1) + i % 2) % 2 * Math.PI
      : rig.species === 'cat' ? (i === 1 || i === 2 ? Math.PI : 0) : WALK_OFFSETS[i] * TAU;
    const beat = phase + offset;
    const toeUp = Math.max(0, Math.sin(beat)) * step * rig.motion.lift;
    const stride = -Math.cos(beat) * step * rig.motion.stride;
    const tuck = 0.095 * hop + 0.05 * bounce + held * (0.090 + 0.024 * Math.sin(time * 3.0 + i));
    const raise = i === waveLeg ? wave * (0.15 + 0.03 * Math.sin(time * 11)) : 0;
    const reachOut = i === waveLeg ? wave * 0.06 : 0;
    l.base.rotation.y = l.fan + (spider ? l.side * (stride * 2.1 + held * 0.12) : 0);
    plant(l, (spider ? l.reach + stride - tuck * 0.45 : stride + l.bend * tuck * 0.30) + reachOut,
      l.floor - l.y - bob + toeUp + tuck + raise);
  }
  rig.glow.emissive.setRGB(0.36 * p.flash, 0.23 * p.flash, 0.08 * p.flash);
  rig.root.updateMatrixWorld(true);
}

// Orthographic framing keeps the silhouette scale constant during turns.
// At the native 240×200 size, the tall wings, low spider legs, turned tail,
// hop/held rise and contact shadow all share the same fixed framing.
export function createPetCamera() {
  const camera = new THREE.OrthographicCamera(-1, 1, 1, -1, 0.1, 20);
  camera.position.set(0, 1.89, 6);
  camera.lookAt(0, 0.78, 0);
  camera.updateMatrixWorld(true);
  return camera;
}

export function resizePetCamera(camera, width, height) {
  const halfHeight = 1.65;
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

// Reuses vectors and the flat output for the life of the scene. Consumers
// should copy the returned array only if retaining it across projections.
export function createHitProjector() {
  const a = new THREE.Vector3(), b = new THREE.Vector3(), c = new THREE.Vector3();
  const wing = { x: 0, y: 0, r: 0 };
  const circles = [];
  function css(out, point, node, camera, width, height) {
    out.copy(point).applyMatrix4(node.matrixWorld).project(camera);
    out.set((out.x + 1) * width * 0.5, (1 - out.y) * height * 0.5, out.z);
  }
  function tenth(n) { return Math.round(n * 10) / 10; }
  function validPoint(p) {
    return Number.isFinite(p.x) && Number.isFinite(p.y) && Number.isFinite(p.z) && p.z >= -1 && p.z <= 1;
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
