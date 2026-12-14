// Mesh-skinned 2.5D pet engine (WebGL2).
// Each pose is a set of textured triangle meshes deformed by smooth bone weights (CPU skinning);
// legs are 2-bone IK chains whose feet stay planted during stance, so nothing cracks or slides.
// The v5 dog uses pretransformed raster-part quads in that path, not deformable limbs or invented eyes.
// Images arrive as data: URLs inside first-party modules and are decoded with createImageBitmap
// (no <img>, so the page CSP keeps img-src 'none').
const PETS = ["cat", "dog"];
const VIEWS = { idle: "front", walk: "walk", type: "type" };
const DEG = Math.PI / 180;
const DOG_CUTOUT = "dog-v5";
const isDogCutout = (rig) => rig && rig.d.cutout === DOG_CUTOUT;
// A source sprite may be exposed for several action frames (dog walk: 3, turn: 4).
const clipFps = (rig, fallback) => rig && rig.d.fps > 0 ? rig.d.fps / (rig.d.exposureFrames || 1) : fallback;
// Transition timing (s, frames/s). Painted clips play quick like a real cat; dissolves only hide the hand-over.
const MOTION = {
  clipFps: 20, // walk <-> sit clip (11 frames)
  turnFps: 22, // U-turn: 7 frames toward the viewer + 7 away
  typeFps: 16, // idle <-> type in-betweens (4 frames)
  dissolve: 0.16, // clip <-> live mesh
  typeDissolve: 0.1,
  settle: 0.1, // walk frame -> first clip frame
  fade: 0.3, // fallback when a pet has no clip
  stopRate: 8, // walk blend fall-off before a U-turn (1/s)
  startRate: 6, // walk blend ramp-up (1/s)
};
const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
const frac = (x) => x - Math.floor(x);
const ease = (x) => x * x * (3 - 2 * x);
const hash = (n) => frac(Math.sin(n * 127.1 + 311.7) * 43758.5453);
const backOut = (x) => 1 + 2.7 * Math.pow(x - 1, 3) + 1.7 * Math.pow(x - 1, 2);

// ---- 2D affine matrices [a, b, c, d, e, f]: (x, y) -> (a x + c y + e, b x + d y + f)
const IDENT = [1, 0, 0, 1, 0, 0];
const mul = (m, n) => [
  m[0] * n[0] + m[2] * n[1], m[1] * n[0] + m[3] * n[1],
  m[0] * n[2] + m[2] * n[3], m[1] * n[2] + m[3] * n[3],
  m[0] * n[4] + m[2] * n[5] + m[4], m[1] * n[4] + m[3] * n[5] + m[5],
];
const apply = (m, x, y) => [m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]];
// translate(pivot + d) · rotate(r) · scale(sx, sy) · translate(-pivot)
function local(px, py, o) {
  const c = Math.cos(o.r || 0), s = Math.sin(o.r || 0), sx = o.sx ?? 1, sy = o.sy ?? 1;
  const a = c * sx, b = s * sx, cc = -s * sy, d = c * sy;
  return [a, b, cc, d, px + (o.dx || 0) - (a * px + cc * py), py + (o.dy || 0) - (b * px + d * py)];
}
const angleOf = (m) => Math.atan2(m[1], m[0]);
const wrap = (a) => Math.atan2(Math.sin(a), Math.cos(a));

// ---- WebGL
const VS = `#version 300 es
in vec2 aPos; in vec2 aUv;
uniform mat3 uView, uModel, uLocal;
out vec2 vUv; out vec2 vEye;
void main() {
  vec3 e = uLocal * vec3(aPos, 1.0);
  vEye = e.xy; vUv = aUv;
  vec3 c = uView * (uModel * vec3(e.xy, 1.0));
  gl_Position = vec4(c.xy, 0.0, 1.0);
}`;
const FS = `#version 300 es
precision highp float;
uniform sampler2D uTex;
uniform float uAlpha;
uniform vec4 uEllipse;   // eye clip in eye space: cx, cy, rx, ry (rx <= 0 disables)
uniform vec3 uLid;       // lid edge y, middle sag, enabled
in vec2 vUv; in vec2 vEye;
out vec4 outColor;
void main() {
  vec4 c = texture(uTex, vUv);
  if (uEllipse.z > 0.0) {
    float r = length((vEye - uEllipse.xy) / uEllipse.zw);
    c *= 1.0 - smoothstep(0.94, 1.0, r);
  }
  if (uLid.z > 0.0) {
    float x = (vEye.x - uEllipse.x) / max(uEllipse.z, 1.0);
    float edge = uLid.x + uLid.y * (1.0 - x * x);
    float inside = edge - vEye.y;
    c *= smoothstep(-1.2, 1.2, inside);
    c.rgb *= mix(0.25, 1.0, smoothstep(0.0, 4.0, inside));
  }
  outColor = c * uAlpha;
}`;

class Renderer {
  constructor(canvas) {
    const gl = canvas.getContext("webgl2", {
      alpha: true, premultipliedAlpha: true, antialias: true, powerPreference: "low-power", preserveDrawingBuffer: false,
    });
    if (!gl) throw new Error("WebGL2 unavailable");
    this.gl = gl;
    this.cv = canvas;
    this.owned = { textures: [], buffers: [], arrays: [] };
    const sh = (type, src) => {
      const s = gl.createShader(type);
      gl.shaderSource(s, src);
      gl.compileShader(s);
      if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(s));
      return s;
    };
    const p = gl.createProgram();
    gl.attachShader(p, sh(gl.VERTEX_SHADER, VS));
    gl.attachShader(p, sh(gl.FRAGMENT_SHADER, FS));
    gl.bindAttribLocation(p, 0, "aPos");
    gl.bindAttribLocation(p, 1, "aUv");
    gl.linkProgram(p);
    if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p));
    this.prog = p;
    this.u = {};
    for (const n of ["uView", "uModel", "uLocal", "uTex", "uAlpha", "uEllipse", "uLid"]) this.u[n] = gl.getUniformLocation(p, n);
    gl.useProgram(p);
    gl.uniform1i(this.u.uTex, 0);
    gl.enable(gl.BLEND);
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  }

  // `bitmap` comes from decodeImage, already premultiplied. WebGL ignores the unpack flag for an
  // ImageBitmap in some engines and honours it in others; with premultiplied data both agree.
  texture(bitmap) {
    const gl = this.gl;
    const t = gl.createTexture();
    this.owned.textures.push(t);
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, bitmap);
    gl.generateMipmap(gl.TEXTURE_2D);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return t;
  }

  dispose() {
    const gl = this.gl, o = this.owned;
    if (!gl) return;
    this.gl = null;
    if (!gl.isContextLost()) {
      for (const t of o.textures) gl.deleteTexture(t);
      for (const b of o.buffers) gl.deleteBuffer(b);
      for (const a of o.arrays) gl.deleteVertexArray(a);
      gl.deleteProgram(this.prog);
      const lose = gl.getExtension("WEBGL_lose_context");
      if (lose) lose.loseContext();
    }
    o.textures.length = o.buffers.length = o.arrays.length = 0;
  }

  mesh(pos, uvs, tris, dynamic) {
    const gl = this.gl;
    const vao = gl.createVertexArray();
    this.owned.arrays.push(vao);
    gl.bindVertexArray(vao);
    const pb = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, pb);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(pos), dynamic ? gl.DYNAMIC_DRAW : gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
    const ub = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, ub);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(uvs), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(1);
    gl.vertexAttribPointer(1, 2, gl.FLOAT, false, 0, 0);
    const ib = gl.createBuffer();
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, ib);
    gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint32Array(tris), gl.STATIC_DRAW);
    gl.bindVertexArray(null);
    this.owned.buffers.push(pb, ub, ib);
    return { vao, pb, count: tris.length };
  }

  quad(box) {
    const [x, y, w, h] = box;
    return this.mesh([x, y, x + w, y, x + w, y + h, x, y + h], [0, 0, 1, 0, 1, 1, 0, 1], [0, 1, 2, 0, 2, 3], false);
  }

  begin() {
    const gl = this.gl;
    gl.viewport(0, 0, this.cv.width, this.cv.height);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
  }

  // m is a 2D affine [a,b,c,d,e,f] -> column-major mat3
  static mat3(m) { return [m[0], m[1], 0, m[2], m[3], 0, m[4], m[5], 1]; }

  draw(mesh, tex, o) {
    const gl = this.gl, u = this.u;
    gl.uniformMatrix3fv(u.uView, false, Renderer.mat3(o.view));
    gl.uniformMatrix3fv(u.uModel, false, Renderer.mat3(o.model || IDENT));
    gl.uniformMatrix3fv(u.uLocal, false, Renderer.mat3(o.local || IDENT));
    gl.uniform1f(u.uAlpha, o.alpha ?? 1);
    gl.uniform4fv(u.uEllipse, o.ellipse || [0, 0, 0, 0]);
    gl.uniform3fv(u.uLid, o.lid || [0, 0, 0]);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.bindVertexArray(mesh.vao);
    if (o.positions) {
      gl.bindBuffer(gl.ARRAY_BUFFER, mesh.pb);
      gl.bufferSubData(gl.ARRAY_BUFFER, 0, o.positions);
    }
    gl.drawElements(gl.TRIANGLES, mesh.count, gl.UNSIGNED_INT, 0);
    gl.bindVertexArray(null);
  }
}

// ---- rig: bones, skinned layers, eye overlays, leg chains
class Rig {
  constructor(d) {
    this.d = d;
    this.key = d.key;
    this.bones = d.bones;
    this.index = Object.fromEntries(d.bones.map((b, i) => [b.name, i]));
    this.legs = Object.entries(d.legs || {}).map(([name, L]) => this.prepLeg(name, L));
  }

  async load(R) {
    const layers = await Promise.all(this.d.layers.map((L) => decodeImage(L.tex)));
    const overlays = [];
    for (const e of this.d.eyes) for (const k of ["iris", "pupil", "hl", "lid"]) if (e[k]) overlays.push(e[k]);
    const eyes = await Promise.all(overlays.map((o) => decodeImage(o.tex)));
    this.d.layers.forEach((L, i) => {
      L.mesh = R.mesh(L.verts, L.uvs, L.tris, true);
      L.texture = R.texture(layers[i]);
      L.out = new Float32Array(L.verts.length);
    });
    overlays.forEach((o, i) => {
      o.mesh = R.quad(o.box);
      o.texture = R.texture(eyes[i]);
      eyes[i].close();
    });
    // Hit circles from the rest pose: every layer's texture painted into its box.
    this.colliders = alphaColliders(this.d.w, this.d.h, (ctx) => {
      this.d.layers.forEach((L, i) => ctx.drawImage(layers[i], L.box[0], L.box[1], L.box[2], L.box[3]));
    });
    for (const b of layers) b.close();
  }

  prepLeg(name, L) {
    const up = this.index[`${name}_up`], lo = this.index[`${name}_lo`], paw = this.index[`${name}_paw`];
    const B = this.bones, h = B[up].head, k = B[up].tail, a = B[lo].tail;
    const W = this.d.walk, f = this.d.facing, front = name[0] === "f";
    const cross = (a[0] - h[0]) * (k[1] - h[1]) - (a[1] - h[1]) * (k[0] - h[0]);
    const fwd = (W.fwd && (front ? W.fwd.f : W.fwd.h)) || 0;
    return {
      name, up, lo, paw, phase: L.phase, front,
      side: Math.sign(cross) || 1,
      l1: Math.hypot(k[0] - h[0], k[1] - h[1]), l2: Math.hypot(a[0] - k[0], a[1] - k[1]),
      rest: a,
      // Foot travel is centred under the hip (front feet a little ahead); the ankle keeps its
      // rest height above the paw's lowest pixel.
      center: h[0] + f * fwd * W.stride,
      groundY: a[1] + (this.d.ground[1] - L.bottom),
    };
  }

  // Ankle target in rig space for walk phase p (phase 0 of a leg = touchdown).
  legTarget(leg, p) {
    const W = this.d.walk, D = W.duty, S = W.stride, f = this.d.facing;
    const ph = frac(p + leg.phase);
    const td = leg.center + (f * S) / 2;
    if (ph < D) return { x: td - f * (ph / D) * S, y: leg.groundY, swing: 0 };
    const s = (ph - D) / (1 - D), e = 0.5 - 0.5 * Math.cos(Math.PI * s);
    const lift = (leg.front ? W.lift.f : W.lift.h) * Math.sin(Math.PI * s);
    return { x: td - f * S * (1 - e), y: leg.groundY - lift, swing: Math.sin(Math.PI * s) };
  }

  // Two-bone IK: [rUp, rLo, rPaw] (relative to rest) plus a hip slide [dx, dy] in parent space
  // when the target is slightly out of reach (the pinned skin above the hip absorbs it).
  solveLeg(leg, parentM, target, pawDelta) {
    const B = this.bones, h = B[leg.up].head, k = B[leg.up].tail, a = B[leg.lo].tail;
    let [Hx, Hy] = apply(parentM, h[0], h[1]);
    const rho = angleOf(parentM);
    const reach = leg.l1 + leg.l2 - 0.5, far = Math.hypot(target.x - Hx, target.y - Hy);
    let sx = 0, sy = 0;
    if (far > reach) {
      const m = Math.min(far - reach, this.d.walk.reach ?? 10) / far;
      const wx = (target.x - Hx) * m, wy = (target.y - Hy) * m;
      Hx += wx; Hy += wy;
      sx = Math.cos(-rho) * wx - Math.sin(-rho) * wy;
      sy = Math.sin(-rho) * wx + Math.cos(-rho) * wy;
    }
    const dx = target.x - Hx, dy = target.y - Hy;
    const d = clamp(Math.hypot(dx, dy), Math.abs(leg.l1 - leg.l2) + 1, reach);
    const base = Math.atan2(dy, dx);
    const A = Math.acos(clamp((leg.l1 * leg.l1 + d * d - leg.l2 * leg.l2) / (2 * leg.l1 * d), -1, 1));
    const kneeA = base + leg.side * A;
    const Kx = Hx + leg.l1 * Math.cos(kneeA), Ky = Hy + leg.l1 * Math.sin(kneeA);
    const Tx = Hx + d * Math.cos(base), Ty = Hy + d * Math.sin(base);
    const rUp = wrap(kneeA - Math.atan2(k[1] - h[1], k[0] - h[0]) - rho);
    const rLo = wrap(Math.atan2(Ty - Ky, Tx - Kx) - Math.atan2(a[1] - k[1], a[0] - k[0]) - rho - rUp);
    return { r: [rUp, rLo, wrap(pawDelta - rho - rUp - rLo)], slide: [sx, sy] };
  }

  skin(L, mats) {
    const v = L.verts, bi = L.bi, bw = L.bw, out = L.out;
    for (let i = 0, n = v.length / 2; i < n; i++) {
      const x = v[2 * i], y = v[2 * i + 1];
      let X = 0, Y = 0;
      for (let j = 0; j < 4; j++) {
        const w = bw[4 * i + j];
        if (!w) continue;
        const m = mats[bi[4 * i + j]];
        X += w * (m[0] * x + m[2] * y + m[4]);
        Y += w * (m[1] * x + m[3] * y + m[5]);
      }
      out[2 * i] = X;
      out[2 * i + 1] = Y;
    }
    return out;
  }
}

async function loadRigs(R, data, sprites = {}) {
  // Fail closed on unsupported/incomplete dog packs instead of silently using
  // cat timing, IK or the sit clip as a turn. Legacy cat packs are unchanged.
  if (data.dog_front?.cutout || data.dog_type?.cutout) {
    const required = [data.dog_front, data.dog_type, sprites.dog_walk, sprites.dog_turn, sprites.dog_trans, sprites.dog_totype];
    if (required.some((d) => !d || d.cutout !== DOG_CUTOUT || d.w !== 900 || d.h !== 900
        || !Number.isFinite(d.headPx) || d.headPx <= 0 || d.headPx !== data.dog_front.headPx
        || !Number.isFinite(d.fps) || d.fps <= 0
        || (d.ground ? d.ground[0] !== 460 || d.ground[1] !== 820 : d.groundX !== 460 || d.groundY !== 820))
        || sprites.dog_turn.fullTurn !== true) throw new Error("Unsupported dog cutout pack");
    for (const d of [data.dog_front, data.dog_type]) {
      if (!d.bones?.length || !d.layers?.length || d.bones.some((b) => b.parent !== -1 || (b.anim
          && (b.anim.type !== "dogCutoutRotate" || !(b.anim.period > 0)
            || !Number.isFinite(b.anim.amp) || !Number.isFinite(b.anim.phase)
            || !Array.isArray(b.anim.limits) || b.anim.limits.length !== 2
            || !b.anim.limits.every(Number.isFinite))))) throw new Error("Unsupported dog cutout motion");
    }
    for (const sp of required.slice(2)) {
      if (!sp.frames?.length || (sp.exposureFrames != null && !(sp.exposureFrames > 0))) throw new Error("Invalid dog cutout clip");
    }
  }
  const rigs = {};
  for (const [key, d] of Object.entries(data)) {
    rigs[key] = new Rig(d);
    await rigs[key].load(R);
  }
  for (const [key, sp] of Object.entries(sprites)) if (sp && sp.frames) rigs[key] = await spriteRig(key, sp);
  return rigs;
}

// A pre-rendered flipbook that plugs into the same pet state machine as the mesh rigs.
async function spriteRig(key, sp) {
  const frames = await Promise.all(sp.frames.map((src) => decodeImage(src)));
  const colliders = frames.map((f) => alphaColliders(sp.w, sp.h, (ctx) => ctx.drawImage(f, 0, 0, sp.w, sp.h)));
  return {
    key, sprite: true, frames, legs: [], colliders,
    d: { key, state: "walk", facing: sp.facing, w: sp.w, h: sp.h, ground: [sp.groundX, sp.groundY],
         headPx: sp.headPx, shadow: sp.shadow, walk: sp.period ? { period: sp.period, speed: sp.speed } : null,
         seatCx: sp.seatCx, cx: sp.cx, turnMid: sp.turnMid,
         cutout: sp.cutout, fps: sp.fps, exposureFrames: sp.exposureFrames, fullTurn: sp.fullTurn },
  };
}

// ---- images: data:image/webp;base64 -> ImageBitmap (premultiplied, see Renderer.texture)
const DATA_PREFIX = "data:image/webp;base64,";
async function decodeImage(url) {
  if (typeof url !== "string" || !url.startsWith(DATA_PREFIX)) throw new Error("unsupported image");
  const bin = atob(url.slice(DATA_PREFIX.length)), bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return createImageBitmap(new Blob([bytes], { type: "image/webp" }), { premultiplyAlpha: "premultiply" });
}

// ---- hit colliders: a coarse alpha grid in asset px, flat [x, y, r, ...]
const HIT_CIRCLE_LIMIT = 64; // Pet3DMessageParser.maxCircles
const COLLIDER_MAX = 48, COLLIDER_COVER = 0.35, COLLIDER_ALPHA = 64, MASK_PX = 160;
let maskCanvas = null;
function alphaColliders(w, h, paint) {
  const k = Math.min(1, MASK_PX / Math.max(w, h));
  const mw = Math.max(1, Math.round(w * k)), mh = Math.max(1, Math.round(h * k));
  maskCanvas = maskCanvas || document.createElement("canvas");
  maskCanvas.width = mw;
  maskCanvas.height = mh;
  const ctx = maskCanvas.getContext("2d", { willReadFrequently: true });
  ctx.setTransform(mw / w, 0, 0, mh / h, 0, 0);
  ctx.clearRect(0, 0, w, h);
  paint(ctx);
  const px = ctx.getImageData(0, 0, mw, mh).data;
  const sx = mw / w, sy = mh / h;
  let cell = Math.max(w, h) / 10;
  for (let tries = 0; tries < 16; tries++, cell *= 1.15) {
    const out = [];
    for (let y = 0; y < h; y += cell) {
      for (let x = 0; x < w; x += cell) {
        const x0 = Math.floor(x * sx), x1 = Math.min(mw, Math.max(x0 + 1, Math.ceil((x + cell) * sx)));
        const y0 = Math.floor(y * sy), y1 = Math.min(mh, Math.max(y0 + 1, Math.ceil((y + cell) * sy)));
        let n = 0, on = 0;
        for (let j = y0; j < y1; j++) for (let i = x0; i < x1; i++, n++) if (px[(j * mw + i) * 4 + 3] >= COLLIDER_ALPHA) on++;
        if (n && on / n >= COLLIDER_COVER) out.push(x + cell / 2, y + cell / 2, 0.75 * cell);
      }
    }
    if (out.length / 3 <= COLLIDER_MAX) return out;
  }
  return [];
}

// ---- pet behaviour
class Pet {
  constructor(R, rigs, layers, opts = {}) {
    this.R = R;
    this.rigs = rigs;
    this.under = layers.under.getContext("2d");
    this.over = layers.over.getContext("2d");
    this.canvases = [R.cv, layers.under, layers.over];
    this.pet = this.validPet(opts.pet || "cat");
    this.mode = this.validMode(opts.mode || "idle");
    this.pending = null;
    this.trans = null;
    this.x = 0.5;
    this.dir = -1;
    this.targetX = null;
    this.walkPhase = 0;
    this.walkBlend = 0;
    this.mouse = null;
    this.look = [0, 0];
    this.pupil = 1;
    this.pupilTarget = 1;
    this.pupilUntil = 0;
    this.blinkAt = 1.5;
    this.blinkStart = -9;
    this.doubleBlink = false;
    this.twitch = {};
    this.nextTwitch = 2;
    this.tiltStart = -9;
    this.nextTilt = 5;
    this.jumpStart = -9;
    this.hearts = [];
    this.auto = false;
    this.faceFlip = 1;
    this.autoNext = 0;
    this.frozen = opts.freeze || null;
    this.t = 0;
    this.flip = 1;
    // Host controls: calm (Reduce Motion), halt (held in place), burst (faster typing).
    this.calm = false;
    this.halt = false;
    this.burst = false;
    this.boost = 0;
    this.tapClock = 0;
    // The dog starts each live action at its authored neutral endpoint. Cat
    // motion continues using the original global/tap clocks.
    this.cutoutClock = 0;
    // What the last render() drew: { rig, index, root, alpha } (hit circles follow the most opaque).
    this.drawn = [];
  }

  validPet(p) { return PETS.includes(p) && (this.rigFor(p, "idle") || this.rigFor(p, "walk")) ? p : "cat"; }
  validMode(m) { return Object.hasOwn(VIEWS, m) ? m : "idle"; }
  rigFor(pet, mode) {
    return this.rigs[`${pet}_${VIEWS[mode]}`] || null;
  }
  rig(pet = this.pet, mode = this.mode) {
    return this.rigFor(pet, mode) || this.rigFor(pet, "idle") || Object.values(this.rigs)[0];
  }
  target() {
    const tr = this.trans;
    return this.pending || (tr ? { pet: tr.to.pet, mode: tr.then || tr.to.mode } : { pet: this.pet, mode: this.mode });
  }

  setPet(pet) { this.request(this.validPet(pet), this.target().mode); }
  setMode(mode) { this.request(this.target().pet, this.validMode(mode)); }
  request(pet, mode) {
    const tr = this.trans;
    // Painted clips can't be retargeted mid-way, so queue the request until the clip has played out.
    if (tr && (tr.swapped || tr.clip || tr.kind === "flip")) { this.pending = { pet, mode }; return; }
    this.pending = null;
    if (tr) {
      if (pet === this.pet && this.rig(pet, mode) === this.rig()) {
        this.trans = null;
        if (mode !== this.mode) this.enterMode(mode);
        return;
      }
      const kind = pet !== this.pet ? "puff" : tr.kind;
      if (kind !== tr.kind) { tr.kind = kind; tr.t0 = this.t; }
      tr.to = { pet, mode };
      tr.then = null;
      return;
    }
    if (pet === this.pet && mode === this.mode) return;
    if (pet !== this.pet) { this.trans = { kind: "puff", t0: this.t, swapped: false, to: { pet, mode } }; return; }
    if (this.rig(pet, mode) === this.rig()) { this.enterMode(mode); return; }
    if (this.calm && isDogCutout(this.rig()) && isDogCutout(this.rig(pet, mode))) {
      this.enterMode(mode);
      return;
    }
    this.trans = this.planTransition(pet, mode);
  }
  // walk <-> idle plays the painted turn+sit clip; walk <-> type goes through idle; idle <-> type cross-dissolves.
  planTransition(pet, mode) {
    const clip = this.rigs[`${pet}_trans`], t0 = this.t, to = { pet, mode };
    const from = this.mode;
    if (this.calm) return { kind: "fade", t0, swapped: false, to };
    if (clip && from === "walk") {
      return { kind: "sit", clip, t0, swapped: false, to: { pet, mode: "idle" }, then: mode === "idle" ? null : mode };
    }
    if (clip && mode === "walk") {
      if (from !== "idle") {
        const tr = this.planTransition(pet, "idle");
        tr.then = "walk";
        return tr;
      }
      return { kind: "stand", clip, t0, swapped: false, to };
    }
    const tt = this.rigs[`${pet}_totype`];
    if (tt && from === "idle" && mode === "type") return { kind: "totype", clip: tt, fwd: true, t0, swapped: false, to };
    if (tt && from === "type" && mode === "idle") return { kind: "totype", clip: tt, fwd: false, t0, swapped: false, to };
    return { kind: "fade", t0, swapped: false, to };
  }
  enterMode(mode) {
    this.mode = mode;
    this.targetX = null;
    if (isDogCutout(this.rig())) {
      this.cutoutClock = 0;
    }
  }
  poke() {
    const t = this.t;
    this.blinkStart = t;
    this.doubleBlink = false;
    this.twitch = { "-1": t, 1: t + 0.08 };
    this.pupilTarget = 1.4;
    this.pupilUntil = t + 1.2;
    if (this.calm) return;
    this.jumpStart = t;
    this.tiltStart = t;
    const r = this.box();
    this.hearts.push({ t0: t, x: r.x + r.w * (0.35 + Math.random() * 0.3), y: r.y + r.h * 0.12, s: 0.8 + Math.random() * 0.5 });
  }

  // ---- geometry (css px)
  size() { return [this.R.cv.clientWidth, this.R.cv.clientHeight]; }
  // Every pose is scaled so the head has the same on-screen size (headPx = head width in asset px).
  // The width cap is shared by all of a pet's rigs so clips and meshes keep matching sizes in narrow windows.
  scaleFor(rig) {
    const [W, H] = this.size();
    const head = (r) => (H * 0.3) / (r.d.headPx || 300);
    const pet = (rig.d.key || "").split("_")[0];
    let k = 1;
    for (const [key, r] of Object.entries(this.rigs)) {
      if (key.startsWith(`${pet}_`) || r === rig) k = Math.min(k, (W * 0.8) / r.d.w / head(r));
    }
    return head(rig) * k;
  }
  groundY() { return this.size()[1] * 0.92; }
  margin(rig = this.rig()) {
    const W = this.size()[0], s = this.scaleFor(rig);
    if (!(W > 0)) return 0.5;
    const reach = Math.max(rig.d.ground[0], rig.d.w - rig.d.ground[0]) * s + 12;
    return Math.min(0.5, reach / W);
  }
  flipFor(rig) { return rig.d.state === "walk" ? rig.d.facing * this.dir : this.faceFlip; }
  // Screen x of the sprite anchor that puts the clip's seated cat exactly over the mesh rig's cat.
  clipAnchor(clip, mesh, meshX, flip) {
    const W = this.size()[0];
    const centre = meshX * W + flip * (mesh.d.bboxCx - mesh.d.ground[0]) * this.scaleFor(mesh);
    return (centre - flip * (clip.d.seatCx - clip.d.ground[0]) * this.scaleFor(clip)) / W;
  }
  clipMeshX(clip, mesh, clipX, flip) {
    const W = this.size()[0];
    const centre = clipX * W + flip * (clip.d.seatCx - clip.d.ground[0]) * this.scaleFor(clip);
    return (centre - flip * (mesh.d.bboxCx - mesh.d.ground[0]) * this.scaleFor(mesh)) / W;
  }
  box(rig = this.rig()) {
    const s = this.scaleFor(rig), W = this.size()[0];
    const gx = this.x * W, gy = this.groundY();
    const flip = this.flipFor(rig);
    const left = flip < 0 ? rig.d.w - rig.d.ground[0] : rig.d.ground[0];
    return { x: gx - left * s, y: gy - rig.d.ground[1] * s, w: rig.d.w * s, h: rig.d.ground[1] * s };
  }
  walkSpeedPx(rig) {
    const W = rig.d.walk;
    if (W && W.speed) return W.speed * this.scaleFor(rig);
    return W ? (W.stride / (W.duty * W.period)) * this.scaleFor(rig) : 90;
  }
  pickTarget() {
    if (this.frozen) { this.targetX = this.x; return; }
    const m = this.margin(this.rig(this.pet, "walk")), span = 1 - 2 * m;
    if (span <= 0) { this.targetX = 0.5; return; }
    let tx = m + Math.random() * span;
    if (Math.abs(tx - this.x) < span * 0.3) tx = this.x > 0.5 ? tx - span * 0.45 : tx + span * 0.45;
    this.targetX = clamp(tx, m, 1 - m);
  }

  // ---- per-bone animation (rig px / radians)
  boneAnim(rig, b, t, cutoutMotion) {
    const o = { r: 0, dx: 0, dy: 0, sx: 1, sy: 1 };
    const a = b.anim;
    if (!a) return o;
    if (isDogCutout(rig)) {
      const motion = cutoutMotion || { time: this.cutoutClock, strength: 1 };
      const sampled = Math.floor(motion.time * rig.d.fps + 1e-8) / rig.d.fps;
      const phase = 2 * Math.PI * sampled / a.period + a.phase;
      const strength = this.calm ? 0 : motion.strength;
      const angle = clamp(Math.sin(phase) * a.amp, a.limits[0], a.limits[1]);
      // Only the v5 manifest's rotation delta. Layers already contain their
      // masks/placement; no root bob, rest offset or accelerated tap clock.
      o.r = Math.abs(angle) < 1e-12 ? 0 : angle * DEG * strength;
      return o;
    }
    const wp = this.walkPhase, wb = this.walkBlend, look = this.look;
    switch (a.type) {
      case "root": {
        const k = (a.breathe ?? 1) * (this.calm ? 0.35 : 1);
        o.sy = 1 + 0.012 * k * Math.sin(t * 2.1) * (1 - wb);
        o.sx = 1 - 0.005 * k * Math.sin(t * 2.1) * (1 - wb);
        const bob = rig.d.walk ? rig.d.walk.bob : 0;
        o.dy = wb * ((rig.d.walk ? rig.d.walk.crouch || 0 : 0) - bob * (0.5 + 0.5 * Math.cos(4 * Math.PI * (wp - 0.12))));
        o.r = wb * 1.2 * DEG * Math.sin(2 * Math.PI * wp);
        break;
      }
      case "head": {
        const k = a.amp ?? 3;
        o.r = (k * Math.sin(t * 0.7) + 0.8 * Math.sin(t * 1.9)) * DEG * (1 - 0.6 * wb);
        // look is in screen space; this.flip mirrors the rig, so the roll is mirrored back.
        o.r += (look[1] * (a.lookY ?? 6) * rig.d.facing * -1 + look[0] * (a.lookX ?? 0)) * this.flip * DEG;
        o.r += wb * 1.6 * DEG * Math.sin(4 * Math.PI * wp + 1.2);
        const dt = t - this.tiltStart;
        if (a.tilt && dt >= 0 && dt < 1.6) o.r += a.tilt * DEG * Math.sin(Math.min(1, dt / 0.25) * Math.PI / 2) * (dt < 1.2 ? 1 : 1 - (dt - 1.2) / 0.4);
        break;
      }
      case "tail": {
        const k = (a.amp ?? 5) * (this.calm ? 0.35 : 1), f = a.freq ?? 1.7, i = a.i ?? 0;
        o.r = (k * Math.sin(t * f - i * 0.65) + 0.35 * k * Math.sin(t * f * 2.3 + 1 - i * 0.5)) * DEG;
        o.r += wb * k * 0.7 * DEG * Math.sin(2 * Math.PI * wp - i * 0.7);
        break;
      }
      case "ear": {
        const s = a.side, dt = t - (this.twitch[s] ?? -9);
        o.r = s * 1.2 * DEG * Math.sin(t * 0.9 + s);
        if (dt >= 0 && dt < 0.45) o.r += s * 12 * DEG * Math.sin((dt / 0.45) * Math.PI * 2) * (1 - dt / 0.45);
        break;
      }
      case "tap": {
        const ts = tapState(this.tapClock, a.phase, this.boost);
        o.dy = -a.lift * ts.lift;
        o.r = ts.lift * (a.rot ?? 4) * DEG;
        break;
      }
      case "mouse": {
        const busy = 1 - Math.max(typingGate(this.tapClock), this.boost) * 0.7;
        o.r = busy * (a.amp ?? 3) * DEG * (Math.sin(t * 1.3) + 0.4 * Math.sin(t * 3.1));
        break;
      }
      case "pendulum":
        o.r = (4 * Math.sin(t * 1.7 + 0.5) + wb * 8 * Math.sin(4 * Math.PI * wp - 0.8)) * DEG;
        break;
    }
    return o;
  }

  pose(rig, t, cutoutMotion) {
    const B = rig.bones, mats = new Array(B.length), wb = this.walkBlend;
    const ik = {};
    for (let i = 0; i < B.length; i++) {
      const b = B[i];
      const parent = b.parent >= 0 ? mats[b.parent] : IDENT;
      const o = this.boneAnim(rig, b, t, cutoutMotion);
      const leg = rig.legs.find((L) => L.up === i);
      if (leg && wb > 0) {
        const tg = rig.legTarget(leg, this.walkPhase);
        const [rx, ry] = apply(parent, leg.rest[0], leg.rest[1]);
        const target = { x: rx + (tg.x - rx) * wb, y: ry + (tg.y - ry) * wb };
        const flex = rig.d.facing * (rig.d.walk.flex || 0) * DEG * tg.swing * wb;
        const sol = rig.solveLeg(leg, parent, target, flex);
        ik[leg.up] = sol.r[0] * wb; ik[leg.lo] = sol.r[1] * wb; ik[leg.paw] = sol.r[2] * wb;
        o.dx = (o.dx || 0) + sol.slide[0];
        o.dy = (o.dy || 0) + sol.slide[1];
      }
      if (ik[i] !== undefined) o.r += ik[i];
      mats[i] = mul(parent, local(b.head[0], b.head[1], o));
    }
    return mats;
  }

  blinkAmount(t) {
    const f = this.frozen;
    if (f && f.blink != null) return f.blink;
    const d = (t - this.blinkStart) / 0.11;
    const one = (x) => (x < 1 ? ease(x) : x < 2 ? ease(2 - x) : 0);
    if (d < 0) return 0;
    if (d < 2) return one(d);
    if (this.doubleBlink && d >= 2.6 && d < 4.6) return one(d - 2.6);
    return 0;
  }

  rootMatrix(rig, pop = 1, squashX = 1, x = null, dy = 0) {
    const s = this.scaleFor(rig), W = this.size()[0];
    let jump = 0;
    const dj = this.t - this.jumpStart;
    if (!(isDogCutout(rig) && this.calm) && dj >= 0 && dj < 0.45) jump = -Math.sin((dj / 0.45) * Math.PI) * 24;
    this.flip = this.flipFor(rig);
    return mul(
      [s * pop * squashX * this.flip, 0, 0, s * pop, (x ?? this.x) * W, this.groundY() + jump + dy],
      [1, 0, 0, 1, -rig.d.ground[0], -rig.d.ground[1]],
    );
  }

  drawRig(rig, t, root, alpha = 1, cutoutMotion = null) {
    const R = this.R, dpr = this.dpr, cw = R.cv.width, ch = R.cv.height;
    const view = mul([(2 * dpr) / cw, 0, 0, (-2 * dpr) / ch, -1, 1], root);
    const mats = this.pose(rig, t, cutoutMotion);
    this.drawn.push({ rig, index: -1, root, alpha });
    const hide = (this.frozen && this.frozen.hide) || [];
    const eyesAfter = rig.d.eyesAfter || "body";
    for (const L of rig.d.layers) {
      if (!hide.includes(L.name)) R.draw(L.mesh, L.texture, { view, positions: rig.skin(L, mats), alpha });
      if (L.name === eyesAfter && !hide.includes("eyes")) for (const e of rig.d.eyes) this.drawEye(rig, e, mats, view, t, alpha);
    }
  }

  drawEye(rig, e, mats, view, t, alpha) {
    const R = this.R, model = mats[rig.index[e.parent]];
    const ell = [e.cx, e.cy, e.rx * 0.97, e.ry * 0.97];
    R.draw(e.iris.mesh, e.iris.texture, { view, model, alpha });
    const ps = this.pupil, cat = rig.key.startsWith("cat");
    const sx = cat ? 1 + (ps - 1) * 0.9 : ps, sy = cat ? 1 + (ps - 1) * 0.25 : ps;
    const side = rig.d.state === "walk" ? 0.35 : 1;
    const lx = this.look[0] * e.rx * 0.22 * side * this.flip;
    const ly = this.look[1] * e.ry * 0.14;
    const lp = mul([1, 0, 0, 1, e.pcx + lx, e.pcy + ly], mul([sx, 0, 0, sy, 0, 0], [1, 0, 0, 1, -e.pcx, -e.pcy]));
    R.draw(e.pupil.mesh, e.pupil.texture, { view, model, local: lp, ellipse: ell, alpha });
    if (e.hl) R.draw(e.hl.mesh, e.hl.texture, { view, model, alpha });
    const close = this.blinkAmount(t);
    if (close > 0.01) {
      const edge = e.cy - e.ry - 6 + close * (2 * e.ry + 12);
      R.draw(e.lid.mesh, e.lid.texture, {
        view, model, alpha,
        ellipse: [e.cx, e.cy, e.rx * 1.18, e.ry * 1.12],
        lid: [edge - 6 * close, 9 * close, 1],
      });
    }
  }

  drawShadow(rig, k) {
    const ctx = this.under, s = this.scaleFor(rig), W = this.size()[0];
    const w = (rig.d.shadow || rig.d.w * 0.34) * s * k;
    ctx.fillStyle = "rgba(20,20,40,0.17)";
    ctx.beginPath();
    ctx.ellipse(this.x * W, this.groundY() - 2, Math.max(w, 1), 9 * k, 0, 0, Math.PI * 2);
    ctx.fill();
  }

  // Walk flipbook painted over the 3D rig's poses; the root matrix keeps the feet on the ground line.
  drawSprite(rig, root, index = null, alpha = 1) {
    const frames = rig.frames, n = frames.length;
    const i = index ?? Math.floor(frac(this.walkPhase) * n) % n, frame = frames[i];
    this.drawn.push({ rig, index: i, root, alpha });
    const d = this.dpr, ctx = this.under;
    ctx.save();
    ctx.globalAlpha = alpha;
    ctx.setTransform(d * root[0], d * root[1], d * root[2], d * root[3], d * root[4], d * root[5]);
    ctx.drawImage(frame, 0, 0, rig.d.w, rig.d.h);
    ctx.restore();
  }

  drawPuff(p) {
    const ctx = this.over, r = this.box(), cx = r.x + r.w / 2, cy = r.y + r.h * 0.55;
    for (let i = 0; i < 16; i++) {
      const a = (i / 16) * Math.PI * 2 + hash(i) * 0.4;
      const d = (0.15 + 0.85 * ease(p)) * r.h * (0.28 + 0.18 * hash(i + 3));
      const rad = r.h * (0.07 + 0.06 * hash(i + 9)) * (1 - p * 0.55) * Math.min(1, p * 6);
      ctx.globalAlpha = clamp(1.25 - p * 1.25, 0, 1);
      ctx.fillStyle = i % 3 ? "#ffffff" : "#e8e6f4";
      ctx.strokeStyle = "rgba(120,115,150,0.35)";
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.arc(cx + Math.cos(a) * d, cy + Math.sin(a) * d * 0.8, rad, 0, Math.PI * 2);
      ctx.fill();
      ctx.stroke();
    }
    ctx.globalAlpha = clamp(1 - p * 1.4, 0, 1);
    ctx.fillStyle = "#fff";
    ctx.beginPath();
    ctx.arc(cx, cy, r.h * 0.3 * Math.sin(Math.min(1, p * 2) * Math.PI), 0, Math.PI * 2);
    ctx.fill();
    ctx.globalAlpha = 1;
  }

  drawHearts() {
    const ctx = this.over;
    this.hearts = this.hearts.filter((h) => this.t - h.t0 < 1.4);
    for (const h of this.hearts) {
      const k = (this.t - h.t0) / 1.4, s = 14 * h.s * (0.6 + 0.4 * Math.min(1, k * 5));
      ctx.save();
      ctx.translate(h.x + 8 * Math.sin(k * 9), h.y - 60 * k);
      ctx.globalAlpha = 1 - k;
      ctx.fillStyle = "#ff5c8a";
      ctx.beginPath();
      ctx.moveTo(0, s * 0.35);
      ctx.bezierCurveTo(-s, -s * 0.4, -s * 0.45, -s * 1.1, 0, -s * 0.45);
      ctx.bezierCurveTo(s * 0.45, -s * 1.1, s, -s * 0.4, 0, s * 0.35);
      ctx.fill();
      ctx.restore();
    }
  }

  // ---- simulation
  update(t, dt) {
    this.t = t;
    const f = this.frozen;
    const [W, H] = this.size();
    if (!(W > 0 && H > 0)) return;
    if (!f) { const m = this.margin(); this.x = clamp(this.x, m, 1 - m); }
    let lk = [0, 0];
    if (f && f.look) lk = f.look;
    else if (this.mouse) {
      const r = this.box();
      lk = [clamp((this.mouse[0] - (r.x + r.w / 2)) / (r.w * 0.8), -1, 1), clamp((this.mouse[1] - (r.y + r.h * 0.3)) / (r.h * 0.6), -1, 1)];
      if (this.mode === "walk") lk = [lk[0] * 0.4, lk[1] * 0.5];
    } else if (this.mode !== "walk") lk = [0.5 * Math.sin(t * 0.37), 0.3 * Math.sin(t * 0.53)];
    const k = 1 - Math.exp(-dt * 8);
    this.look = this.look.map((v, i) => v + (lk[i] - v) * k);

    if (f && f.pupil != null) this.pupil = f.pupil;
    else {
      if (t > this.pupilUntil) {
        let target = this.mode === "type" ? 0.85 : 1;
        if (this.mouse) {
          const r = this.box(), d = Math.hypot(this.mouse[0] - (r.x + r.w / 2), this.mouse[1] - (r.y + r.h * 0.3));
          if (d < r.h * 0.45) target = 1.3;
        }
        if (!f && Math.random() < dt / 7) { this.pupilTarget = 0.6; this.pupilUntil = t + 1.5; } else this.pupilTarget = target;
      }
      this.pupil += (this.pupilTarget - this.pupil) * (1 - Math.exp(-dt * 6));
    }
    this.boost += ((this.burst ? 1 : 0) - this.boost) * (1 - Math.exp(-dt * 12));
    this.tapClock += dt * (1 + 0.8 * this.boost);
    if (isDogCutout(this.rig())) {
      if (this.halt && isDogCutout(this.trans?.clip)) this.trans.t0 += dt;
      if (!this.trans && !this.halt && !this.calm) {
        this.cutoutClock += dt;
      }
    }

    if (!f) {
      if (t > this.blinkAt) { this.blinkStart = t; this.doubleBlink = Math.random() < 0.25; this.blinkAt = t + 2.2 + Math.random() * 4; }
      if (t > this.nextTwitch) { const s = Math.random() < 0.5 ? -1 : 1; this.twitch[s] = t; this.nextTwitch = t + 2 + Math.random() * 4; }
      if (t > this.nextTilt) { this.tiltStart = t; this.nextTilt = t + 6 + Math.random() * 6; }
    }

    // IK walking derives travel from planted feet; sprite packs provide their
    // authored (or, for the cutout dog, explicitly estimated) travel speed instead.
    if (f) {
      this.walkPhase = f.walk ?? 0;
      this.walkBlend = this.mode === "walk" ? (f.blend ?? 1) : 0;
    } else if (this.mode === "walk" && !this.trans && !this.halt) {
      const rig = this.rig(), m = this.margin();
      if (this.targetX == null) this.pickTarget();
      this.targetX = clamp(this.targetX, m, 1 - m);
      const dx = this.targetX - this.x, want = Math.sign(dx) || this.dir;
      if (want !== this.dir) {
        const turn = this.rigs[`${this.pet}_turn`];
        if (isDogCutout(turn) && turn.d.fullTurn) {
          // The dog has a complete left-to-right action, not the cat's
          // half-turn mirrored around the front frame. Finish the current
          // stride before playing it once at its own exposure rate.
          this.trans = { kind: "uturn", clip: turn, t0: t, swapped: false, to: { pet: this.pet, mode: this.mode } };
        } else {
          // Turn around in place: settle the legs, then flip through a squash.
          this.walkBlend = Math.max(0, this.walkBlend - dt * MOTION.stopRate);
          if (this.walkBlend === 0) {
            const clip = this.rigs[`${this.pet}_trans`];
            this.trans = clip
              ? { kind: "uturn", clip, t0: t, swapped: false, to: { pet: this.pet, mode: this.mode } }
              : { kind: "flip", t0: t, swapped: false, to: { pet: this.pet, mode: this.mode } };
          }
        }
      } else {
        this.walkBlend = Math.min(1, this.walkBlend + dt * MOTION.startRate);
        const speed = (this.walkSpeedPx(rig) * this.walkBlend) / W;
        if (Math.abs(dx) <= speed * dt) { this.x = this.targetX; this.targetX = null; if (!this.auto) this.pickTarget(); }
        else this.x += this.dir * speed * dt;
        this.walkPhase += (dt / rig.d.walk.period) * this.walkBlend;
      }
    } else {
      this.walkBlend = Math.max(0, this.walkBlend - dt * 4);
    }

    if (this.auto && !f && !this.trans && t > this.autoNext) {
      const next = { idle: ["walk", "type"], walk: ["idle", "type"], type: ["idle", "walk"] }[this.mode] ?? ["walk", "type"];
      const m = next[Math.random() < 0.5 ? 0 : 1];
      this.setMode(m);
      this.autoNext = t + (m === "walk" ? 7 : 5 + Math.random() * 5);
    }
  }

  render() {
    this.drawn.length = 0;
    const dpr = (this.dpr = window.devicePixelRatio || 1);
    const [W, H] = this.size();
    if (!(W > 0 && H > 0)) return;
    for (const c of this.canvases) {
      if (c.width !== Math.round(W * dpr) || c.height !== Math.round(H * dpr)) {
        c.width = Math.round(W * dpr);
        c.height = Math.round(H * dpr);
      }
    }
    for (const ctx of [this.under, this.over]) {
      ctx.setTransform(1, 0, 0, 1, 0, 0);
      ctx.clearRect(0, 0, ctx.canvas.width, ctx.canvas.height);
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    }
    this.R.begin();
    const t = this.t;
    let pop = 1, sq = 1, puff = -1;
    const tr = this.trans;
    if (tr && (tr.kind === "sit" || tr.kind === "stand" || tr.kind === "fade" || tr.kind === "uturn" || tr.kind === "totype")) { this.renderTransition(tr, t); this.drawHearts(); return; }
    if (tr) {
      const dur = tr.kind === "puff" ? 0.75 : tr.kind === "flip" ? 0.3 : 0.4;
      const p = clamp((t - tr.t0) / dur, 0, 1);
      if (!tr.swapped && p >= 0.5) {
        if (tr.kind === "flip") this.dir = -this.dir;
        else { this.pet = tr.to.pet; this.enterMode(tr.to.mode); }
        tr.swapped = true;
        this.blinkStart = t;
        const m = this.margin();
        this.x = clamp(this.x, m, 1 - m);
      }
      if (tr.kind === "puff") { puff = p; pop = p < 0.5 ? 1 - ease(p / 0.5) : backOut(clamp((p - 0.5) / 0.5, 0, 1)); }
      else sq = Math.max(0.02, Math.abs(Math.cos(p * Math.PI)));
      if (p >= 1) this.finishTransition();
    }
    const rig = this.rig();
    this.drawShadow(rig, Math.max(0.05, pop * sq));
    if (pop > 0.01) {
      const root = this.rootMatrix(rig, pop, sq);
      if (rig.sprite) this.drawSprite(rig, root);
      else this.drawRig(rig, t, root);
    }
    if (puff >= 0) this.drawPuff(puff);
    this.drawHearts();
  }

  finishTransition() {
    const tr = this.trans;
    this.trans = null;
    const next = this.pending || (tr && tr.then ? { pet: tr.to.pet, mode: tr.then } : null);
    this.pending = null;
    if (next) this.request(next.pet, next.mode);
  }

  // Painted clip (turn to the viewer + sit, or its reverse) handing over to the live mesh by a short dissolve.
  renderTransition(tr, t) {
    if (isDogCutout(tr.clip)) { this.renderCutoutTransition(tr, t); return; }
    const FPS = clipFps(tr.clip, MOTION.clipFps), X = MOTION.dissolve;
    const e = t - tr.t0;
    if (tr.kind === "fade") {
      const D = MOTION.fade, k = ease(clamp(e / D, 0, 1));
      const a = this.rig(), b = this.rig(tr.to.pet, tr.to.mode);
      if (!tr.faced) {
        // Keep the walk sprite and the mesh facing the same way across the dissolve.
        tr.faced = true;
        if (a.d.state === "walk" && b.d.state !== "walk") this.faceFlip = this.flipFor(a);
        else if (b.d.state === "walk" && a.d.state !== "walk") this.dir = this.faceFlip * b.d.facing;
      }
      // Small anticipation hop so the pose change reads as the cat shifting, not a slide.
      const hop = this.calm ? 0 : -Math.sin(Math.PI * clamp(e / D, 0, 1)) * 10;
      this.drawShadow(k < 0.5 ? a : b, 1);
      this.R.begin();
      const draw = (r, alpha) => {
        const root = this.rootMatrix(r, 1, 1, null, hop);
        if (r.sprite) this.drawSprite(r, root, undefined, alpha); else this.drawRig(r, t, root, alpha);
      };
      draw(a, 1 - k);
      draw(b, k);
      if (e >= D) { this.enterMode(tr.to.mode); this.pet = tr.to.pet; this.finishTransition(); }
      return;
    }
    if (tr.kind === "totype") { this.renderToType(tr, t, e); return; }
    const clip = tr.clip, n = clip.frames.length, T = n / FPS;
    if (tr.kind === "uturn") { this.renderUturn(tr, t, e, clipFps(clip, MOTION.turnFps)); return; }
    const mesh = this.rig(tr.to.pet, "idle");
    if (tr.kind === "sit") {
      if (tr.sx == null) { tr.sx = this.x; tr.flip = this.flipFor(this.rig()); }
      const flip = tr.flip;
      const mx = this.clipMeshX(clip, mesh, tr.sx, flip);
      const saveX = this.x;
      this.x = tr.sx; this.dir = flip * clip.d.facing;
      const sroot = this.rootMatrixSprite(clip, flip);
      this.drawShadow(clip, 1);
      if (e < T) {
        this.drawSprite(clip, sroot, Math.min(n - 1, Math.floor(e * FPS)));
        // Settle the last walk frame into the first turn frame instead of popping.
        const walk = this.rigs[`${tr.to.pet}_walk`];
        if (walk && e < MOTION.settle) {
          if (tr.wi == null) tr.wi = Math.floor(frac(this.walkPhase) * walk.frames.length) % walk.frames.length;
          this.drawSprite(walk, this.rootMatrixSprite(walk, flip), tr.wi, 1 - e / MOTION.settle);
        }
      }
      else {
        const k = ease(clamp((e - T) / X, 0, 1));
        if (!tr.swapped) { tr.swapped = true; this.faceFlip = flip; this.blinkStart = t + 0.2; }
        this.drawSprite(clip, sroot, n - 1, 1 - k);
        this.x = mx;
        this.drawRig(mesh, t, this.rootMatrix(mesh), k);
      }
      this.x = e >= T ? mx : saveX;
      if (e >= T + X) { this.pet = tr.to.pet; this.enterMode("idle"); this.x = mx; this.finishTransition(); }
      return;
    }
    // stand: dissolve mesh -> seated frame, play the clip backwards, then walk.
    const flip = this.faceFlip;
    if (tr.sx == null) tr.sx = this.clipAnchor(clip, mesh, this.x, flip);
    const meshX = this.x;
    this.dir = flip * clip.d.facing;
    this.x = tr.sx;
    const sroot = this.rootMatrixSprite(clip, flip);
    this.drawShadow(clip, 1);
    if (e < X) {
      const k = ease(clamp(e / X, 0, 1));
      this.drawSprite(clip, sroot, n - 1, k);
      this.x = meshX;
      this.drawRig(mesh, t, this.rootMatrix(mesh), 1 - k);
      return;
    }
    this.drawSprite(clip, sroot, Math.max(0, n - 1 - Math.floor((e - X) * FPS)));
    if (e >= X + T) {
      this.pet = tr.to.pet; this.enterMode("walk"); this.walkBlend = 0; this.walkPhase = 0;
      this.finishTransition();
    }
  }
  // Painted in-betweens of the cat reaching for the keyboard, dissolving to/from the two live meshes.
  renderToType(tr, t, e) {
    const clip = tr.clip, n = clip.frames.length, FPS = clipFps(clip, MOTION.typeFps), X = MOTION.typeDissolve, T = n / FPS;
    const idle = this.rig(tr.to.pet, "idle"), type = this.rig(tr.to.pet, "type");
    const [a, b] = tr.fwd ? [idle, type] : [type, idle];
    const flip = this.faceFlip;
    const sroot = this.rootMatrixSprite(clip, flip);
    const frameAt = (u) => { const i = Math.min(n - 1, Math.floor(u * FPS)); return tr.fwd ? i : n - 1 - i; };
    this.drawShadow(e < T / 2 ? a : b, 1);
    if (e < X) {
      const k = ease(e / X);
      this.drawSprite(clip, sroot, tr.fwd ? 0 : n - 1, k);
      this.drawRig(a, t, this.rootMatrix(a), 1 - k);
    } else if (e < X + T) {
      this.drawSprite(clip, sroot, frameAt(e - X));
    } else {
      const k = ease(clamp((e - X - T) / X, 0, 1));
      if (!tr.swapped) { tr.swapped = true; this.pet = tr.to.pet; this.mode = tr.to.mode; }
      this.drawSprite(clip, sroot, tr.fwd ? n - 1 : 0, 1 - k);
      this.drawRig(b, t, this.rootMatrix(b), k);
      if (e >= T + 2 * X) { this.enterMode(tr.to.mode); this.finishTransition(); }
    }
  }

  // Dog v5 clips share one 900px coordinate system, [460,820] anchor and
  // head scale with both live rigs. Draw one pose only: no overlapping walk
  // frames, cross-fade ghosts, midpoint mirror, or whole-root scale ramp.
  renderCutoutTransition(tr, t) {
    const clip = tr.clip, walk = this.rig(tr.to.pet, "walk");
    const fps = clipFps(clip, MOTION.clipFps), n = clip.frames.length, duration = n / fps;
    const walking = tr.kind === "sit" || tr.kind === "uturn";
    const W = this.size()[0], margin = this.margin(walk);
    if (tr.cutoutStart == null) {
      tr.cutoutStart = this.x;
      tr.startDir = this.dir;
      tr.flip = walking ? this.flipFor(walk) : this.faceFlip;
      tr.phase = frac(this.walkPhase);
      const blend = walking ? clamp(this.walkBlend, 0, 1) : 0;
      // Freeze one cadence for both feet and root throughout preparation.
      // A stopped walk has no remaining stride to advance.
      tr.phaseRate = walking ? blend / walk.d.walk.period : 0;
      tr.prepare = walking ? (tr.phase > 1e-8 && tr.phaseRate > 0 ? (1 - tr.phase) / tr.phaseRate : 0) : MOTION.settle;
      tr.speed = walking ? this.walkSpeedPx(walk) * blend : 0;
      tr.motion = { time: this.cutoutClock, strength: 1 };
    }
    const elapsed = Math.max(0, t - tr.t0);
    if (!this.calm && elapsed < tr.prepare) {
      if (walking) {
        this.x = clamp(tr.cutoutStart + tr.startDir * tr.speed * elapsed / W, margin, 1 - margin);
        const phase = tr.phase + elapsed * tr.phaseRate;
        this.drawShadow(walk, 1);
        this.drawSprite(walk, this.rootMatrixSprite(walk, tr.flip), Math.min(walk.frames.length - 1, Math.floor(phase * walk.frames.length)));
      } else {
        // Bring only the small part deltas back to the authored frame-zero
        // pose before handing over; never fade two silhouettes together.
        const rig = this.rig();
        this.drawShadow(rig, 1);
        this.drawRig(rig, t, this.rootMatrix(rig), 1, { ...tr.motion, strength: 1 - ease(elapsed / tr.prepare) });
      }
      return;
    }
    if (walking && !this.calm) {
      this.x = clamp(tr.cutoutStart + tr.startDir * tr.speed * tr.prepare / W, margin, 1 - margin);
    }
    const e = elapsed - tr.prepare;
    if (!this.calm && e < duration) {
      const index = Math.min(n - 1, Math.floor(Math.max(0, e) * fps));
      const reverse = tr.kind === "stand" || (tr.kind === "totype" && !tr.fwd);
      this.drawShadow(clip, 1);
      this.drawSprite(clip, this.rootMatrixSprite(clip, tr.flip), reverse ? n - 1 - index : index);
      return;
    }
    this.pet = tr.to.pet;
    if (tr.kind === "uturn") {
      this.dir = -tr.startDir;
      this.walkPhase = 0;
      this.walkBlend = 0;
    } else {
      if (tr.kind === "sit") this.faceFlip = tr.flip;
      if (tr.kind === "stand") {
        this.dir = tr.flip * walk.d.facing;
        this.walkPhase = 0;
        this.walkBlend = 0;
      }
      this.enterMode(tr.to.mode);
    }
    this.finishTransition();
    const rig = this.rig();
    this.drawShadow(rig, 1);
    if (rig.sprite) this.drawSprite(rig, this.rootMatrix(rig));
    else this.drawRig(rig, t, this.rootMatrix(rig));
  }

  // Turn around like a real cat: swing the head toward the viewer, then on round to the other side.
  renderUturn(tr, t, e, FPS) {
    const clip = tr.clip;
    // Each species can reach its front-facing standing pose at a different
    // frame. Existing cat assets omit this and retain the original index 6.
    const mid = Number.isInteger(clip.d.turnMid)
      ? clamp(clip.d.turnMid, 0, clip.frames.length - 1) : Math.min(6, clip.frames.length - 1);
    const half = (mid + 1) / FPS, W = this.size()[0], s = this.scaleFor(clip), X = 0.08;
    if (tr.f == null) {
      tr.f = this.flipFor(this.rig(tr.to.pet, "walk"));
      tr.x0 = this.x;
      // Mirror about the frontal frame's centre so the body does not jump at the swap.
      tr.x1 = this.x + (2 * tr.f * (clip.d.cx[mid] - clip.d.ground[0]) * s) / W;
      // Near a wall the mirrored pose would end outside the walk margin: drift back in while turning away.
      const m = this.margin(this.rig(tr.to.pet, "walk"));
      tr.x2 = clamp(tr.x1, m, 1 - m);
    }
    if (e < half) {
      this.x = tr.x0;
      this.drawShadow(clip, 1);
      this.drawSprite(clip, this.rootMatrixSprite(clip, tr.f), Math.min(mid, Math.floor(e * FPS)));
      // Blend out of the walk frame that was showing instead of snapping to the clip's first frame.
      const walk = this.rigs[`${tr.to.pet}_walk`];
      if (walk && e < MOTION.settle) {
        if (tr.wi == null) tr.wi = Math.floor(frac(this.walkPhase) * walk.frames.length) % walk.frames.length;
        this.drawSprite(walk, this.rootMatrixSprite(walk, tr.f), tr.wi, 1 - e / MOTION.settle);
      }
      return;
    }
    if (!tr.swapped) { tr.swapped = true; this.dir = -this.dir; }
    const u = e - half, x = tr.x1 + (tr.x2 - tr.x1) * ease(clamp(u / half, 0, 1));
    this.x = x;
    this.drawShadow(clip, 1);
    this.drawSprite(clip, this.rootMatrixSprite(clip, -tr.f), Math.max(0, mid - Math.floor(u * FPS)));
    if (u < X) {
      this.x = tr.x0;
      this.drawSprite(clip, this.rootMatrixSprite(clip, tr.f), mid, 1 - u / X);
      this.x = x;
    }
    if (u >= half) { this.x = tr.x2; this.walkPhase = 0; this.finishTransition(); }
  }
  rootMatrixSprite(clip, flip) {
    const s = this.scaleFor(clip), W = this.size()[0];
    this.flip = flip;
    // Dog clip/part handoffs must also agree during an intentional click hop.
    // Leave the legacy cat sprite behavior unchanged.
    const dj = this.t - this.jumpStart;
    const jump = isDogCutout(clip) && !this.calm && dj >= 0 && dj < 0.45 ? -Math.sin((dj / 0.45) * Math.PI) * 24 : 0;
    return mul([s * flip, 0, 0, s, this.x * W, this.groundY() + jump], [1, 0, 0, 1, -clip.d.ground[0], -clip.d.ground[1]]);
  }

  hit(x, y) {
    const r = this.box();
    return x > r.x + r.w * 0.1 && x < r.x + r.w * 0.9 && y > r.y && y < r.y + r.h;
  }

  // CSS-px hit circles (flat, tenths) of the most opaque rig/frame drawn by the last render().
  hitCircles(out = []) {
    out.length = 0;
    let best = null;
    for (const d of this.drawn) if (!best || d.alpha > best.alpha) best = d;
    if (!best || !(best.alpha > 0)) return out;
    const c = best.rig.sprite ? best.rig.colliders[best.index] : best.rig.colliders, m = best.root;
    const k = Math.sqrt(Math.abs(m[0] * m[3] - m[1] * m[2]));
    for (let i = 0; i + 2 < c.length && out.length < HIT_CIRCLE_LIMIT * 3; i += 3) {
      const [x, y] = apply(m, c[i], c[i + 1]), r = c[i + 2] * k;
      if (!Number.isFinite(x) || !Number.isFinite(y) || !(r > 0)) { out.length = 0; return out; }
      out.push(Math.round(x * 10) / 10, Math.round(y * 10) / 10, Math.max(0.1, Math.round(r * 10) / 10));
    }
    return out;
  }

  // Most circles hitCircles() can return (the page announces it in `ready`).
  maxColliders() {
    let n = 0;
    for (const r of Object.values(this.rigs)) {
      for (const c of r.sprite ? r.colliders : [r.colliders]) n = Math.max(n, c.length / 3);
    }
    return Math.min(HIT_CIRCLE_LIMIT, n);
  }
}

function typingGate(t) {
  return clamp((Math.sin(t * 0.9) + 0.45 * Math.sin(t * 2.3 + 1) + 0.55) * 3, 0, 1);
}
function tapState(t, phase, boost = 0) {
  const f = 4.2, c = f * t + phase, u = frac(c), cyc = Math.floor(c);
  const g = Math.max(typingGate(t), boost);
  return {
    lift: u < 0.5 ? Math.sin(u * 2 * Math.PI) * g : 0,
    flash: u >= 0.5 && u < 0.72 ? (1 - (u - 0.5) / 0.22) * g : 0,
    jx: hash(cyc + phase * 17) - 0.5,
  };
}

export { Renderer, Rig, Pet, loadRigs, decodeImage, MOTION, PETS, VIEWS, HIT_CIRCLE_LIMIT };
