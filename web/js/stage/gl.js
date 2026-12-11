/* =====================================================================
   ARGUS — WebGL2 stage framework
   - context + HDR MSAA scene target + bloom + final composite (grain,
     vignette, chromatic fringe, soft highlight roll-off)
   - camera: perspective, autopilot "shots" synced to PL.sim.phase with
     S-curve dolly transitions between them, mouse / touch pan, zoom,
     rotate, tilt (pinch + twist on touch) with critically-damped springs
   - shared GPU primitives for modules:
       PL.gfx.Lines      screen-space-width anti-aliased polylines
       PL.gfx.ThinLines  1-px GL_LINES (cheapest, for huge counts)
       PL.gfx.Points     round / ring / square sprites
       PL.gfx.texture*   canvas -> texture helpers
   Module contract (see core.js):
     PL.stageModule(name, { order, init(stage), update(dt, t, stage), draw(stage), resize(stage) })
     optional:
       drawTrail(stage)  long-exposure pass. Called every rendered frame with a persistent
                         half-res HDR buffer bound (additive blend, same camera; inside the
                         call stage.pw/ph/dpr describe that buffer so uRes/uDpr stay
                         consistent). The buffer decays by stage.trailDecay per 1/60 s
                         (frame-rate independent) and is added to the scene before bloom,
                         scaled so a mark held still converges to the intensity you draw;
                         a moving mark leaves an afterimage (~75 ms half-life).
       restoreGL(stage)  rebuild GL objects after a context loss. Without it the module's
                         init() is re-run (its old PL.bus subscriptions are removed first).
       glFree: true      DOM-only module (no GL objects): skipped when the context is restored.
   Quality: LO / MED / HI (stage.quality 0..2). Buffers are allocated once for the
   highest level in reach (max(quality, qualityTarget)); stepping between levels only
   changes the render viewport (all levels keep 4x MSAA), so adaptive switches never
   reallocate and the resolution eases over ~0.3 s instead of popping.
   World: ring centered at origin in the z=0 plane, inner rail radius 1.0
   (see PL.WORLD). +z points toward the default (top-down) camera.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const { clamp, lerp, TAU } = PL;

  /* ================================================================ mat4 (column-major, like GL) */
  const _M4_MUL = new Float32Array(16), _M4_INV = new Float32Array(16);
  const M4 = (PL.M4 = {
    create: () => new Float32Array(16),
    identity(o) { o.fill(0); o[0] = o[5] = o[10] = o[15] = 1; return o; },
    mul(o, a, b) {
      const r = _M4_MUL;   // scratch: o may alias a or b, so compute here then copy
      for (let c = 0; c < 4; c++) for (let rr = 0; rr < 4; rr++) {
        r[c * 4 + rr] = a[rr] * b[c * 4] + a[4 + rr] * b[c * 4 + 1] + a[8 + rr] * b[c * 4 + 2] + a[12 + rr] * b[c * 4 + 3];
      }
      o.set(r); return o;
    },
    perspective(o, fovy, aspect, near, far) {
      const f = 1 / Math.tan(fovy / 2), nf = 1 / (near - far);
      o.fill(0); o[0] = f / aspect; o[5] = f; o[10] = (far + near) * nf; o[11] = -1; o[14] = 2 * far * near * nf; return o;
    },
    lookAt(o, e, c, up) {
      let zx = e[0] - c[0], zy = e[1] - c[1], zz = e[2] - c[2];
      let l = Math.hypot(zx, zy, zz); zx /= l; zy /= l; zz /= l;
      let xx = up[1] * zz - up[2] * zy, xy = up[2] * zx - up[0] * zz, xz = up[0] * zy - up[1] * zx;
      l = Math.hypot(xx, xy, xz) || 1; xx /= l; xy /= l; xz /= l;
      const yx = zy * xz - zz * xy, yy = zz * xx - zx * xz, yz = zx * xy - zy * xx;
      o[0] = xx; o[1] = yx; o[2] = zx; o[3] = 0;
      o[4] = xy; o[5] = yy; o[6] = zy; o[7] = 0;
      o[8] = xz; o[9] = yz; o[10] = zz; o[11] = 0;
      o[12] = -(xx * e[0] + xy * e[1] + xz * e[2]);
      o[13] = -(yx * e[0] + yy * e[1] + yz * e[2]);
      o[14] = -(zx * e[0] + zy * e[1] + zz * e[2]);
      o[15] = 1; return o;
    },
    invert(o, a) {
      const b = a, inv = _M4_INV;
      inv[0] = b[5] * b[10] * b[15] - b[5] * b[11] * b[14] - b[9] * b[6] * b[15] + b[9] * b[7] * b[14] + b[13] * b[6] * b[11] - b[13] * b[7] * b[10];
      inv[4] = -b[4] * b[10] * b[15] + b[4] * b[11] * b[14] + b[8] * b[6] * b[15] - b[8] * b[7] * b[14] - b[12] * b[6] * b[11] + b[12] * b[7] * b[10];
      inv[8] = b[4] * b[9] * b[15] - b[4] * b[11] * b[13] - b[8] * b[5] * b[15] + b[8] * b[7] * b[13] + b[12] * b[5] * b[11] - b[12] * b[7] * b[9];
      inv[12] = -b[4] * b[9] * b[14] + b[4] * b[10] * b[13] + b[8] * b[5] * b[14] - b[8] * b[6] * b[13] - b[12] * b[5] * b[10] + b[12] * b[6] * b[9];
      inv[1] = -b[1] * b[10] * b[15] + b[1] * b[11] * b[14] + b[9] * b[2] * b[15] - b[9] * b[3] * b[14] - b[13] * b[2] * b[11] + b[13] * b[3] * b[10];
      inv[5] = b[0] * b[10] * b[15] - b[0] * b[11] * b[14] - b[8] * b[2] * b[15] + b[8] * b[3] * b[14] + b[12] * b[2] * b[11] - b[12] * b[3] * b[10];
      inv[9] = -b[0] * b[9] * b[15] + b[0] * b[11] * b[13] + b[8] * b[1] * b[15] - b[8] * b[3] * b[13] - b[12] * b[1] * b[11] + b[12] * b[3] * b[9];
      inv[13] = b[0] * b[9] * b[14] - b[0] * b[10] * b[13] - b[8] * b[1] * b[14] + b[8] * b[2] * b[13] + b[12] * b[1] * b[10] - b[12] * b[2] * b[9];
      inv[2] = b[1] * b[6] * b[15] - b[1] * b[7] * b[14] - b[5] * b[2] * b[15] + b[5] * b[3] * b[14] + b[13] * b[2] * b[7] - b[13] * b[3] * b[6];
      inv[6] = -b[0] * b[6] * b[15] + b[0] * b[7] * b[14] + b[4] * b[2] * b[15] - b[4] * b[3] * b[14] - b[12] * b[2] * b[7] + b[12] * b[3] * b[6];
      inv[10] = b[0] * b[5] * b[15] - b[0] * b[7] * b[13] - b[4] * b[1] * b[15] + b[4] * b[3] * b[13] + b[12] * b[1] * b[7] - b[12] * b[3] * b[5];
      inv[14] = -b[0] * b[5] * b[14] + b[0] * b[6] * b[13] + b[4] * b[1] * b[14] - b[4] * b[2] * b[13] - b[12] * b[1] * b[6] + b[12] * b[2] * b[5];
      inv[3] = -b[1] * b[6] * b[11] + b[1] * b[7] * b[10] + b[5] * b[2] * b[11] - b[5] * b[3] * b[10] - b[9] * b[2] * b[7] + b[9] * b[3] * b[6];
      inv[7] = b[0] * b[6] * b[11] - b[0] * b[7] * b[10] - b[4] * b[2] * b[11] + b[4] * b[3] * b[10] + b[8] * b[2] * b[7] - b[8] * b[3] * b[6];
      inv[11] = -b[0] * b[5] * b[11] + b[0] * b[7] * b[9] + b[4] * b[1] * b[11] - b[4] * b[3] * b[9] - b[8] * b[1] * b[7] + b[8] * b[3] * b[5];
      inv[15] = b[0] * b[5] * b[10] - b[0] * b[6] * b[9] - b[4] * b[1] * b[10] + b[4] * b[2] * b[9] + b[8] * b[1] * b[6] - b[8] * b[2] * b[5];
      let det = b[0] * inv[0] + b[1] * inv[4] + b[2] * inv[8] + b[3] * inv[12];
      if (!det) return o.set(inv), o;
      det = 1 / det; for (let i = 0; i < 16; i++) o[i] = inv[i] * det; return o;
    },
    xform(m, x, y, z, w = 1) {
      return [m[0] * x + m[4] * y + m[8] * z + m[12] * w, m[1] * x + m[5] * y + m[9] * z + m[13] * w, m[2] * x + m[6] * y + m[10] * z + m[14] * w, m[3] * x + m[7] * y + m[11] * z + m[15] * w];
    },
  });

  /* ================================================================ GLSL shared header
     Every module shader should start with PL.GLSL.HEAD (it includes #version).
     Uniforms below are set automatically by prog.use(). */
  PL.GLSL = {};
  PL.GLSL.HEAD = `#version 300 es
precision highp float;
precision highp int;
uniform mat4 uViewProj;
uniform vec2 uRes;       // drawing buffer size, device px
uniform float uTime;     // simulation seconds (PL.time.t)
uniform float uRTime;    // real seconds (never pauses)
uniform float uDpr;      // device px per CSS px (after quality scaling)
uniform float uRingRot;  // PL.sim.ringRot (turntable rotation, rad)
uniform vec3 uEye;       // camera position (world)
uniform float uPxWorld;  // world units per device px at the camera target
#define TAU 6.28318530718
#define PI 3.14159265359
float hash11(float p){ p = fract(p*.1031); p *= p+33.33; p *= p+p; return fract(p); }
float hash21(vec2 p){ vec3 p3 = fract(vec3(p.xyx)*.1031); p3 += dot(p3, p3.yzx+33.33); return fract((p3.x+p3.y)*p3.z); }
vec2 rot2(vec2 p, float a){ float c=cos(a), s=sin(a); return vec2(c*p.x - s*p.y, s*p.x + c*p.y); }
`;

  /* ================================================================ stage */
  const stage = (PL.stage = {
    ready: false,
    lost: false,
    canvas: null, gl: null, wrap: null,
    w: 1, h: 1,          // CSS px
    pw: 1, ph: 1,        // device px of the scene render (the drawing buffer can be larger, see quality)
    dpr: 1,              // device px per CSS px of the scene render
    hdr: false,
    samples: 4,          // MSAA samples in use this frame (0 = off)
    quality: 2,          // 2 hi, 1 med, 0 lo
    bloomOn: true,
    bloom: { threshold: 0.62, knee: 0.35, strength: 0.85, radius: 0.85 },
    exposure: 1.0,
    trailDecay: 0.86,    // long-exposure buffer: remaining fraction per 1/60 s
    trailGain: 1.0,
    autopilot: true,
    gpuMs: -1,           // measured GPU ms per stage frame (EMA), -1 = unknown
    refreshHz: 60,       // estimated display / rAF rate
    camSpeed: 0,
    lastShotChange: -1e9,
    t: 0, rt: 0,
    cam: {
      fov: 32 * Math.PI / 180,
      eye: [0, 0, 4], target: [0, 0, 0], up: [0, 1, 0],
      view: M4.identity(M4.create()), proj: M4.identity(M4.create()),
      viewProj: M4.identity(M4.create()), invViewProj: M4.identity(M4.create()),
      // current (sprung) parameters
      p: { tx: 1.4, ty: 0.1, vh: 1.9, roll: 0, pitch: 0, yaw: 0 },
      v: { tx: 0, ty: 0, vh: 0, roll: 0, pitch: 0, yaw: 0 },
      goal: { tx: 1.4, ty: 0.1, vh: 1.9, roll: 0, pitch: 0, yaw: 0 },
      dist: 4,
      pxWorld: 0.002,   // world units per CSS px at target
    },
    pointer: { x: 0, y: 0, inside: false, world: null, down: false },
    modules: [],
    programs: [],
    // fields that used to appear later at runtime are declared here: adding a property to this shared object
    // mid-session invalidated the optimised code of ~60 functions at once (a one-off hitch on first input)
    hover: -1, selected: -1, _lastInput: 0, _lastTilt: 0, lost: false, useMS: false, autoQuality: true,
    qualityTarget: 2, trailPass: false, _trailClear: false, _trailK: 0, hdrFallback: false, maxTex: 0, maxSamples: 0,
    aniso: null, anisoMax: 1, alloc: null, _sizeKey: '',
  });
  const cam = stage.cam;

  /* ---------------------------------------------------------------- shots
     Parameterized around the ring: the screen center sits at angle `a`
     (radians, world) and radius `r` from the ring center; roll = a + d so
     the radial direction points to screen-right (ring center off to the
     left, streaks fanning right) — the composition of the reference.
     Each shot drifts from k0 to k1 over PL.DATA.PHASE_DUR seconds.
     Shots with vh >= 4 are panoramas: on narrow stages vh grows so the whole
     ring (plus some field) always fits the short axis. */
  stage.SHOTS = [
    { name: 'INGEST', k0: { a: 0.10, r: 1.52, vh: 1.95, d: -0.10, pitch: 0, yaw: 0 }, k1: { a: -0.06, r: 1.42, vh: 1.70, d: 0.02, pitch: 0, yaw: 0 } },
    { name: 'EXTRACT', k0: { a: 0.62, r: 1.92, vh: 1.32, d: -0.32, pitch: 0, yaw: 0 }, k1: { a: 0.80, r: 1.97, vh: 1.14, d: -0.42, pitch: 0, yaw: 0 } },
    { name: 'BUILD', k0: { a: 1.75, r: 0.78, vh: 1.55, d: 0.22, pitch: 0, yaw: 0 }, k1: { a: 2.05, r: 0.86, vh: 1.30, d: 0.12, pitch: 0, yaw: 0 } },
    { name: 'VALIDATE', k0: { a: 2.6, r: 0.20, vh: 4.5, d: 0.0, pitch: 0, yaw: 0 }, k1: { a: 3.0, r: 0.12, vh: 4.0, d: 0.0, pitch: 0, yaw: 0 } },
    { name: 'REVIEW', k0: { a: 3.95, r: 1.24, vh: 0.80, d: 0.03, pitch: 0, yaw: 0 }, k1: { a: 4.15, r: 1.21, vh: 0.62, d: 0.07, pitch: 0, yaw: 0 } },
  ];
  let lastPhase = 0;

  const smoother = (x) => x * x * x * (x * (x * 6 - 15) + 10);
  const wrapPi = (x) => { x = (x + Math.PI) % TAU; if (x < 0) x += TAU; return x - Math.PI; };
  /** x + k·TAU closest to ref */
  const nearTo = (x, ref) => x + Math.round((ref - x) / TAU) * TAU;

  /** authored pose of a shot at progress u, in polar terms: {a, r, lvh (log vh), roll, pitch, yaw} */
  function shotPose(phase, u, out) {
    const s = stage.SHOTS[phase | 0] || stage.SHOTS[0];
    const e = PL.easeInOut(clamp(Number.isFinite(u) ? u : 0));
    const K = (key) => lerp(s.k0[key], s.k1[key], e);
    const t = PL.time.t;   // sim time: pausing freezes the camera too (and lets the stage idle)
    // organic breathing on top of the authored path
    const a = K('a') + 0.02 * PL.noise1(t * 0.13, 71);
    let r = K('r') + 0.03 * PL.noise1(t * 0.11, 72);
    let vh = K('vh');
    const asp = stage.w / Math.max(1, stage.h);
    if (vh < 4) {
      // shots are authored for a landscape stage; on tall/narrow stages (phones, stacked layout)
      // widen the view and pull the focus toward the ring so network + band + streaks still share the frame
      if (asp < 1.25) { const q = clamp((1.25 - asp) / 0.6); vh *= 1 + 0.55 * q; r = lerp(r, Math.min(r, 1.25) * 0.82, q); }
    } else {
      vh = Math.max(vh, 4.4 / Math.max(0.35, asp));
    }
    out.a = a; out.r = r;
    out.lvh = Math.log(vh * (1 + 0.025 * PL.noise1(t * 0.09, 73)));
    out.roll = a + K('d') + 0.015 * PL.noise1(t * 0.17, 74);
    // the autopilot never tilts: a tilted camera turns the ring into an ellipse. Depth still reads through
    // parallax of the network's z-spread as the camera dollies. (Manual shift-drag can still tilt.)
    out.pitch = K('pitch');
    out.yaw = K('yaw');
    return out;
  }

  /* ---------------------------------------------------------------- shot transitions
     A phase change (or autopilot re-engaging) starts a dolly from the current pose to
     the live shot pose: interpolated in polar terms (angle around the ring, radius,
     log zoom, roll, tilt) with smootherstep, so the camera travels ALONG the ring with
     zero acceleration at both ends instead of lurching through the centre. Long swings
     take longer and pull back a little at mid-move (a crane, not a whip pan). */
  const curPhase = () => { const ph = PL.sim.phase; return Number.isFinite(ph) ? clamp(ph | 0, 0, stage.SHOTS.length - 1) : 0; };
  const TR = { on: false, pending: false, t0: 0, dur: 3, F: {}, da: 0, dr: 0, bump: 0 };
  const GP = {};
  function beginTransition() {
    const p = cam.p, F = TR.F;
    F.a = Math.atan2(p.ty, p.tx); F.r = Math.hypot(p.tx, p.ty); F.lvh = Math.log(p.vh);
    F.roll = p.roll; F.pitch = p.pitch; F.yaw = p.yaw;
    shotPose(curPhase(), PL.sim.phaseT, GP);
    if (F.r < 0.05) F.a = GP.a;                // the polar angle of the centre is meaningless
    TR.da = wrapPi(GP.a - F.a);
    TR.dr = wrapPi(GP.roll - F.roll);
    const dz = Math.abs(GP.lvh - F.lvh);
    TR.dur = clamp(2.6 + 1.2 * Math.abs(TR.dr) + 0.3 * dz, 2.8, 5.4);
    TR.bump = clamp(0.3 * (Math.abs(TR.dr) - 0.6), 0, 0.4);
    TR.t0 = PL.time.real; TR.on = true; TR.pending = false;
    stage.lastShotChange = TR.t0;
  }
  function autopilotGoal() {
    const ph = curPhase();
    if (ph !== lastPhase) { lastPhase = ph; TR.pending = true; }
    if (TR.pending) beginTransition();
    const G = shotPose(ph, PL.sim.phaseT, GP);
    let a = G.a, r = G.r, lvh = G.lvh, roll = G.roll, pitch = G.pitch, yaw = G.yaw;
    if (TR.on) {
      const u = (PL.time.real - TR.t0) / TR.dur;
      if (u >= 1 || !(u >= 0)) TR.on = false;
      else {
        const s = smoother(u), F = TR.F;
        a = F.a + nearTo(G.a - F.a, TR.da) * s;
        r = lerp(F.r, G.r, s);
        lvh = lerp(F.lvh, G.lvh, s) + TR.bump * 4 * s * (1 - s);
        roll = F.roll + nearTo(G.roll - F.roll, TR.dr) * s;
        pitch = lerp(F.pitch, G.pitch, s);
        yaw = lerp(F.yaw, G.yaw, s);
      }
    }
    const g = cam.goal;
    g.tx = Math.cos(a) * r; g.ty = Math.sin(a) * r; g.vh = Math.exp(lvh);
    g.roll = TR.on ? roll : nearTo(roll, cam.p.roll);   // keep roll continuous (never spin a full turn)
    g.pitch = pitch; g.yaw = yaw;
  }

  /* lens: a 32° perspective camera, except that it never comes closer than CAM_MIN_DIST to the ring plane.
     Zooming in past that narrows the field of view instead (a dolly zoom), so the framing at z = 0 is
     identical but geometry that floats above the plane (the network's z-spread, up to ~0.45) can never
     reach the lens and blow up into huge, expensive, soft strokes at deep zoom. */
  const BASE_FOV = 32 * Math.PI / 180, CAM_MIN_DIST = 2.4;
  function lensFor(vh, out) {
    // smooth max(d0, CAM_MIN_DIST): a hard max put a parallax kink at vh 1.376, inside the shot range
    const d0 = vh / (2 * Math.tan(BASE_FOV / 2)), e = 0.6;
    const dist = 0.5 * (d0 + CAM_MIN_DIST + Math.sqrt((d0 - CAM_MIN_DIST) * (d0 - CAM_MIN_DIST) + e * e));
    out.dist = dist; out.fov = 2 * Math.atan(vh / (2 * dist));
    return out;
  }
  stage.lensFor = (vh) => lensFor(vh, {});

  const CAM_KEYS = ['tx', 'ty', 'roll', 'pitch', 'yaw'];
  /* zoom anchor: while a manual zoom glides, the centre is DERIVED from the sprung zoom every sub-step so the
     world point under the cursor stays under it on every frame (pitch 0 only) */
  const ZA = stage._za = { on: false, sx: 0, sy: 0, wx: 0, wy: 0, k: 18 };
  function anchorCentre(o, vh) {
    const s = vh / stage.h, c = Math.cos(o.roll), sn = Math.sin(o.roll);
    const dx = ZA.sx - stage.w / 2, dy = ZA.sy - stage.h / 2;
    o.tx = ZA.wx - (dx * c + dy * sn) * s; o.ty = ZA.wy - (dx * sn - dy * c) * s;
  }
  function springStep(dt) {
    const p = cam.p, v = cam.v, g = cam.goal;
    const auto = stage.autopilot;
    // stiffness (1/s): autopilot tracks an already-eased goal; manual input glides but stays responsive,
    // and while a drag is in progress the view sticks to the pointer
    const k = auto ? 3.0 : stage.pointer.down ? 22.0 : 10.0;
    // a manual tilt is a temporary look: it levels back to the true top-down circle 1.2 s after the gesture
    if (!auto && g.pitch !== 0 && !stage.pointer.down && PL.time.real - (stage._lastTilt || 0) > 1.2) g.pitch = 0;
    const za = ZA.on && !auto && Math.abs(p.pitch) < 1e-4 && Math.abs(g.pitch) < 1e-4;
    if (ZA.on && !za) ZA.on = false;
    for (const key of CAM_KEYS) {
      if (za && (key === 'tx' || key === 'ty')) continue;
      const x = p[key];
      const a = k * k * (g[key] - x) - 2 * k * v[key];
      v[key] += a * dt;
      if (auto && key === 'roll') v.roll = clamp(v.roll, -0.8, 0.8);
      p[key] += v[key] * dt;
    }
    // zoom in log space so zoom speed feels uniform
    const lx = Math.log(p.vh), lg = Math.log(g.vh);
    const kz = za ? ZA.k : k;
    const a = kz * kz * (lg - lx) - 2 * kz * v.vh;
    v.vh += a * dt; p.vh = Math.exp(lx + v.vh * dt);
    if (za) {
      anchorCentre(p, p.vh); v.tx = v.ty = 0;
      if (Math.abs(lg - Math.log(p.vh)) < 1e-4 && Math.abs(v.vh) < 1e-3) { ZA.on = false; p.vh = g.vh; p.tx = g.tx; p.ty = g.ty; v.vh = 0; }
    }
  }
  const finitePose = (o) => Number.isFinite(o.tx + o.ty + o.vh + o.roll + o.pitch + o.yaw) && o.vh > 0;

  function updateCamera(dt) {
    if (stage.autopilot) autopilotGoal();
    if (!finitePose(cam.goal)) { TR.on = false; shotPose(0, 0, GP); Object.assign(cam.goal, { tx: Math.cos(GP.a) * GP.r, ty: Math.sin(GP.a) * GP.r, vh: Math.exp(GP.lvh), roll: GP.roll, pitch: GP.pitch, yaw: GP.yaw }); }
    // fixed sub-steps: stable for the stiff manual spring and correct after throttled / skipped frames
    for (let rem = Math.min(dt, 0.25); rem > 1e-6; rem -= 1 / 60) springStep(Math.min(rem, 1 / 60));
    if (!finitePose(cam.p)) { Object.assign(cam.p, cam.goal); for (const k in cam.v) cam.v[k] = 0; }
    const p = cam.p, v = cam.v;
    stage.camSpeed = Math.hypot(v.tx, v.ty) / p.vh + Math.abs(v.vh) + 0.5 * Math.abs(v.roll) + 0.5 * Math.abs(v.pitch);
    lensFor(p.vh, cam);   // sets cam.dist and cam.fov
    const T = [p.tx, p.ty, 0];
    const upv = [-Math.sin(p.roll), Math.cos(p.roll), 0];
    const rightv = [Math.cos(p.roll), Math.sin(p.roll), 0];
    // tilt: move the eye toward screen-down (and sideways by yaw) so we look across the plane
    const tiltDir = [-upv[0] * Math.cos(p.yaw) + rightv[0] * Math.sin(p.yaw), -upv[1] * Math.cos(p.yaw) + rightv[1] * Math.sin(p.yaw), 0];
    const cp = Math.cos(p.pitch), sp = Math.sin(p.pitch);
    cam.eye = [T[0] + cam.dist * sp * tiltDir[0], T[1] + cam.dist * sp * tiltDir[1], cam.dist * cp];
    cam.target = T;
    cam.up = upv;
    const aspect = stage.w / stage.h;
    M4.perspective(cam.proj, cam.fov, aspect, cam.dist * 0.04, cam.dist * 12);
    M4.lookAt(cam.view, cam.eye, cam.target, cam.up);
    M4.mul(cam.viewProj, cam.proj, cam.view);
    M4.invert(cam.invViewProj, cam.viewProj);
    cam.pxWorld = p.vh / stage.h;
  }

  /** world -> CSS px of the stage canvas. returns {x, y, depth, visible, behind} */
  stage.project = function (x, y, z = 0) {
    const c = M4.xform(cam.viewProj, x, y, z, 1);
    const behind = c[3] <= 0;
    const nx = c[0] / c[3], ny = c[1] / c[3];
    const sx = (nx * 0.5 + 0.5) * stage.w, sy = (1 - (ny * 0.5 + 0.5)) * stage.h;
    return { x: sx, y: sy, depth: c[2] / c[3], behind, visible: !behind && nx > -1.05 && nx < 1.05 && ny > -1.05 && ny < 1.05 };
  };
  /** CSS px -> world point on the z = zPlane plane (or null) */
  stage.unproject = function (sx, sy, zPlane = 0) {
    const nx = (sx / stage.w) * 2 - 1, ny = 1 - (sy / stage.h) * 2;
    const a = M4.xform(cam.invViewProj, nx, ny, -1, 1), b = M4.xform(cam.invViewProj, nx, ny, 1, 1);
    const p0 = [a[0] / a[3], a[1] / a[3], a[2] / a[3]], p1 = [b[0] / b[3], b[1] / b[3], b[2] / b[3]];
    const dz = p1[2] - p0[2];
    if (Math.abs(dz) < 1e-9) return null;
    const t = (zPlane - p0[2]) / dz;
    if (t < 0) return null;
    return [p0[0] + (p1[0] - p0[0]) * t, p0[1] + (p1[1] - p0[1]) * t, zPlane];
  };
  /** jump the camera to the current shot without the spring fly-over */
  stage.snapToShot = function () {
    TR.on = TR.pending = false; lastPhase = curPhase();
    if (stage.autopilot) autopilotGoal();
    else { shotPose(lastPhase, PL.sim.phaseT, GP); Object.assign(cam.goal, { tx: Math.cos(GP.a) * GP.r, ty: Math.sin(GP.a) * GP.r, vh: Math.exp(GP.lvh), roll: GP.roll, pitch: GP.pitch, yaw: GP.yaw }); }
    Object.assign(cam.p, cam.goal); for (const k in cam.v) cam.v[k] = 0;
    updateCamera(0);
    stage._trailClear = true;
  };
  stage.setShot = function (i) {
    i = Number.isFinite(+i) ? Math.round(+i) : 0;
    PL.sim.setPhase(((i % 5) + 5) % 5); TR.pending = true; stage.setAutopilot(true);
  };
  stage.setAutopilot = function (on) {
    on = !!on;
    if (on && !stage.autopilot) TR.pending = true;
    stage.autopilot = on;
    if (!on) {
      TR.on = TR.pending = false; ZA.on = false; Object.assign(cam.goal, cam.p);
      for (const k of CAM_KEYS) cam.goal[k] = cam.p[k] + cam.v[k] / 10;   // critically damped from (−v/k, v): monotone coast
      cam.goal.vh = cam.p.vh * Math.exp(cam.v.vh / 10);
    }
    PL.bus.emit('autopilot', { on });
  };
  /** true while an autopilot dolly between shots is running */
  stage.inTransition = () => TR.on || TR.pending;

  /* ================================================================ GL helpers */
  function compile(gl, type, src, name) {
    const s = gl.createShader(type);
    gl.shaderSource(s, src); gl.compileShader(s);
    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
      const log = gl.getShaderInfoLog(s);
      const lines = src.split('\n').map((l, i) => PL.pad(i + 1, 3) + ' ' + l).join('\n');
      throw new Error(`[${name}] ${type === gl.VERTEX_SHADER ? 'vertex' : 'fragment'} shader:\n${log}\n${lines}`);
    }
    return s;
  }
  /** stage.program(name, vsSource, fsSource) -> prog with .use(), .u(name) location, .set(name, value) */
  stage.program = function (name, vs, fs) {
    const gl = stage.gl;
    const p = gl.createProgram();
    gl.attachShader(p, compile(gl, gl.VERTEX_SHADER, vs, name));
    gl.attachShader(p, compile(gl, gl.FRAGMENT_SHADER, fs, name));
    gl.linkProgram(p);
    if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error(`[${name}] link: ${gl.getProgramInfoLog(p)}`);
    const locs = new Map();
    const info = new Map();
    const n = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS);
    for (let i = 0; i < n; i++) { const u = gl.getActiveUniform(p, i); const nm = u.name.replace(/\[0\]$/, ''); info.set(nm, u); locs.set(nm, gl.getUniformLocation(p, u.name)); }
    const prog = {
      name, gl: p, info,
      u: (nm) => locs.get(nm),
      has: (nm) => locs.has(nm),
      use() { gl.useProgram(p); stage._setCommon(prog); return prog; },
      /** set by inferred type: number -> float (or int/sampler), array length 2/3/4/16 -> vec/mat, Float32Array long -> float[] */
      set(nm, v) {
        const l = locs.get(nm); if (l == null) return prog;
        const t = info.get(nm).type;
        switch (t) {
          case gl.FLOAT: if (info.get(nm).size > 1) gl.uniform1fv(l, v); else gl.uniform1f(l, v); break;
          case gl.FLOAT_VEC2: gl.uniform2fv(l, v); break;
          case gl.FLOAT_VEC3: gl.uniform3fv(l, v); break;
          case gl.FLOAT_VEC4: gl.uniform4fv(l, v); break;
          case gl.FLOAT_MAT4: gl.uniformMatrix4fv(l, false, v); break;
          case gl.INT: case gl.BOOL: case gl.SAMPLER_2D: case gl.SAMPLER_3D: case gl.SAMPLER_2D_ARRAY: gl.uniform1i(l, v); break;
          default: gl.uniform1f(l, v);
        }
        return prog;
      },
    };
    stage.programs.push(prog);
    return prog;
  };
  stage._setCommon = function (prog) {
    const gl = stage.gl;
    const L = (n) => prog.u(n);
    let l;
    if ((l = L('uViewProj'))) gl.uniformMatrix4fv(l, false, cam.viewProj);
    if ((l = L('uRes'))) gl.uniform2f(l, stage.pw, stage.ph);
    if ((l = L('uTime'))) gl.uniform1f(l, PL.time.t);
    if ((l = L('uRTime'))) gl.uniform1f(l, PL.time.real);
    if ((l = L('uDpr'))) gl.uniform1f(l, stage.dpr);
    if ((l = L('uRingRot'))) gl.uniform1f(l, PL.sim.ringRot);
    if ((l = L('uEye'))) gl.uniform3fv(l, cam.eye);
    if ((l = L('uPxWorld'))) gl.uniform1f(l, cam.pxWorld / stage.dpr);
  };
  /** 'add' (default for light), 'alpha' (premultiplied), 'screen', 'none' */
  stage.blend = function (mode) {
    const gl = stage.gl;
    if (mode === 'none') { gl.disable(gl.BLEND); return; }
    gl.enable(gl.BLEND);
    if (mode === 'alpha') gl.blendFuncSeparate(gl.ONE, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    else if (mode === 'screen') gl.blendFuncSeparate(gl.ONE, gl.ONE_MINUS_SRC_COLOR, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    else gl.blendFuncSeparate(gl.ONE, gl.ONE, gl.ONE, gl.ONE);
  };

  /* ================================================================ textures */
  PL.gfx = {};
  /** upload a 2D canvas as a texture. opts: {mips=true, aniso=true, wrapS, wrapT, filter} */
  PL.gfx.textureFromCanvas = function (canvas, opts = {}) {
    const gl = stage.gl;
    const tex = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, opts.premultiply !== false);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, canvas);
    const mips = opts.mips !== false;
    if (mips) gl.generateMipmap(gl.TEXTURE_2D);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, mips ? gl.LINEAR_MIPMAP_LINEAR : gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, opts.filter || gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, opts.wrapS || gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, opts.wrapT || gl.CLAMP_TO_EDGE);
    if (opts.aniso !== false && stage.aniso) gl.texParameterf(gl.TEXTURE_2D, stage.aniso.TEXTURE_MAX_ANISOTROPY_EXT, Math.min(8, stage.anisoMax));
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    return { tex, w: canvas.width, h: canvas.height, mips };
  };
  /** re-upload a sub-rectangle (x,y,w,h in canvas px) of the source canvas into an existing texture */
  PL.gfx.updateTextureRect = function (t, canvas, x, y, w, h, regenMips = true) {
    const gl = stage.gl;
    x = Math.max(0, Math.floor(x)); y = Math.max(0, Math.floor(y));
    w = Math.min(canvas.width - x, Math.ceil(w)); h = Math.min(canvas.height - y, Math.ceil(h));
    if (w <= 0 || h <= 0) return;
    const ctx = canvas.getContext('2d');
    const img = ctx.getImageData(x, y, w, h);
    gl.bindTexture(gl.TEXTURE_2D, t.tex);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
    gl.texSubImage2D(gl.TEXTURE_2D, 0, x, y, w, h, gl.RGBA, gl.UNSIGNED_BYTE, img.data);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    if (regenMips && t.mips) gl.generateMipmap(gl.TEXTURE_2D);
  };
  /** float data texture (R32F / RGBA32F). For per-frame data like PL.sim.spectrum. */
  PL.gfx.dataTexture = function (w, h, channels = 1, data = null) {
    const gl = stage.gl;
    const tex = gl.createTexture();
    const fmt = channels === 4 ? [gl.RGBA32F, gl.RGBA] : [gl.R32F, gl.RED];
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texImage2D(gl.TEXTURE_2D, 0, fmt[0], w, h, 0, fmt[1], gl.FLOAT, data);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return {
      tex, w, h,
      update(arr) { gl.bindTexture(gl.TEXTURE_2D, tex); gl.texSubImage2D(gl.TEXTURE_2D, 0, 0, 0, w, h, fmt[1], gl.FLOAT, arr); },
      bind(unit) { gl.activeTexture(gl.TEXTURE0 + unit); gl.bindTexture(gl.TEXTURE_2D, tex); return unit; },
    };
  };
  PL.gfx.bindTexture = function (t, unit) { const gl = stage.gl; gl.activeTexture(gl.TEXTURE0 + unit); gl.bindTexture(gl.TEXTURE_2D, t.tex || t); return unit; };

  /* ================================================================ Lines: screen-space width, AA polylines
     const L = new PL.gfx.Lines('network-edges', {
        blend: 'add',                         // 'add' | 'alpha' | 'screen'
        uniforms: 'uniform float uHead;',     // extra GLSL uniform declarations
        xform: 'vec3 xform(vec3 p, vec4 d){ return p; }',            // optional vertex hook (world space)
        shade: 'vec4 shade(vec4 c, vec4 d, float t, float e){ return c; }', // optional fragment hook
     });
     L.add(points, { color:[r,g,b,a] | (t)=>[r,g,b,a], width: px | (t)=>px, seed, param, t0:0, t1:1 })
       points: flat array/Float32Array [x,y,z, x,y,z, ...] (>= 2 points)
       per-vertex data d = (t, widthPx, seed, param)  — t runs t0..t1 along the polyline
     L.upload(); L.draw({ uHead: 0.4 });  L.clear();
     In shade(): c = rgba color, d = data, t = d.x, e = signed edge (-1..1 across the line). */
  PL.gfx.Lines = class Lines {
    constructor(name, o = {}) {
      this.name = name; this.o = o;
      this.blendMode = o.blend || 'add';
      this.verts = []; this.count = 0; this.segs = 0;
      const gl = stage.gl;
      this.prog = stage.program('lines:' + name, PL.GLSL.HEAD + `
uniform float uWidthScale;
${o.uniforms || ''}
in vec3 aP0; in vec3 aP1; in vec2 aCorner; in vec4 aColor; in vec4 aData;
out vec4 vColor; out vec4 vData; out float vEdge; out float vHalf; out float vCov;
${o.xform || 'vec3 xform(vec3 p, vec4 d){ return p; }'}
void main(){
  vec3 p0 = xform(aP0, aData), p1 = xform(aP1, aData);
  vec4 c0 = uViewProj * vec4(p0, 1.0);
  vec4 c1 = uViewProj * vec4(p1, 1.0);
  // keep both ends in front of the camera for the direction computation
  float w0 = max(c0.w, 1e-4), w1 = max(c1.w, 1e-4);
  vec2 s0 = c0.xy / w0 * 0.5 * uRes, s1 = c1.xy / w1 * 0.5 * uRes;
  vec2 dir = s1 - s0; float len = length(dir);
  dir = len > 1e-6 ? dir / len : vec2(1.0, 0.0);
  vec2 nrm = vec2(-dir.y, dir.x);
  float wpx = aData.y * uDpr * uWidthScale;
  float drawW = max(wpx, 1.0);
  vHalf = drawW * 0.5 + 1.0;
  vCov = min(wpx, 1.0);
  vec4 c = aCorner.x < 0.5 ? c0 : c1;
  c.xy += nrm * aCorner.y * vHalf / (0.5 * uRes) * c.w;
  vEdge = aCorner.y; vColor = aColor; vData = aData;
  gl_Position = c;
}`, PL.GLSL.HEAD + `
${o.uniforms || ''}
in vec4 vColor; in vec4 vData; in float vEdge; in float vHalf; in float vCov;
out vec4 fragColor;
${o.shade || 'vec4 shade(vec4 c, vec4 d, float t, float e){ return c; }'}
void main(){
  float dpx = abs(vEdge) * vHalf;
  float aa = clamp(vHalf - 0.5 - dpx, 0.0, 1.0);
  vec4 c = shade(vColor, vData, vData.x, vEdge);
  float a = c.a * aa * vCov;
  if (a <= 0.0005) discard;
  fragColor = vec4(c.rgb * a, a);
}`);
      this.vao = gl.createVertexArray();
      this.vbo = gl.createBuffer();
      this.ibo = gl.createBuffer();
      gl.bindVertexArray(this.vao);
      gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo);
      const stride = 16 * 4;
      const attr = (nm, size, off) => { const l = gl.getAttribLocation(this.prog.gl, nm); if (l < 0) return; gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, size, gl.FLOAT, false, stride, off * 4); };
      attr('aP0', 3, 0); attr('aP1', 3, 3); attr('aCorner', 2, 6); attr('aColor', 4, 8); attr('aData', 4, 12);
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.ibo);
      gl.bindVertexArray(null);
      this.uWidthScale = 1;
    }
    clear() { this.verts.length = 0; this.segs = 0; return this; }
    add(pts, opt = {}) {
      const n = Math.floor(pts.length / 3);
      if (n < 2) return this;
      const colorF = typeof opt.color === 'function' ? opt.color : null;
      const col = colorF ? null : (opt.color || [1, 1, 1, 1]);
      const widthF = typeof opt.width === 'function' ? opt.width : null;
      const wid = widthF ? 0 : (opt.width != null ? opt.width : 1);
      const seed = opt.seed || 0, param = opt.param || 0;
      const t0 = opt.t0 != null ? opt.t0 : 0, t1 = opt.t1 != null ? opt.t1 : 1;
      const V = this.verts;
      for (let i = 0; i < n - 1; i++) {
        const ta = t0 + (t1 - t0) * (i / (n - 1)), tb = t0 + (t1 - t0) * ((i + 1) / (n - 1));
        const ca = colorF ? colorF(ta) : col, cb = colorF ? colorF(tb) : col;
        const wa = widthF ? widthF(ta) : wid, wb = widthF ? widthF(tb) : wid;
        const ax = pts[i * 3], ay = pts[i * 3 + 1], az = pts[i * 3 + 2], bx = pts[i * 3 + 3], by = pts[i * 3 + 4], bz = pts[i * 3 + 5];
        // 4 corners: (end, side)
        for (let k = 0; k < 4; k++) {
          const end = k >> 1, side = (k & 1) ? 1 : -1;
          const c = end ? cb : ca;
          V.push(ax, ay, az, bx, by, bz, end, side, c[0], c[1], c[2], c[3] != null ? c[3] : 1, end ? tb : ta, end ? wb : wa, seed, param);
        }
        this.segs++;
      }
      return this;
    }
    upload() {
      const gl = stage.gl;
      const data = new Float32Array(this.verts);
      gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo);
      gl.bufferData(gl.ARRAY_BUFFER, data, this.o.dynamic ? gl.DYNAMIC_DRAW : gl.STATIC_DRAW);
      const idx = new Uint32Array(this.segs * 6);
      for (let s = 0; s < this.segs; s++) { const b = s * 4; idx.set([b, b + 1, b + 2, b + 2, b + 1, b + 3], s * 6); }
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.ibo);
      gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, idx, this.o.dynamic ? gl.DYNAMIC_DRAW : gl.STATIC_DRAW);
      this.count = this.segs * 6;
      if (!this.o.keep) this.verts = [];
      return this;
    }
    draw(uniforms) {
      if (!this.count) return;
      const gl = stage.gl;
      this.prog.use();
      this.prog.set('uWidthScale', this.uWidthScale);
      if (uniforms) for (const k in uniforms) this.prog.set(k, uniforms[k]);
      stage.blend(this.blendMode);
      gl.bindVertexArray(this.vao);
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, this.ibo);
      gl.drawElements(gl.TRIANGLES, this.count, gl.UNSIGNED_INT, 0);
      gl.bindVertexArray(null);
    }
  };

  /* ================================================================ ThinLines: 1 device-px GL_LINES (huge counts)
     const T = new PL.gfx.ThinLines('dust', { blend, uniforms, xform, shade });
     T.add(points, { color, seed, param, t0, t1 }); T.upload(); T.draw(uniforms); */
  PL.gfx.ThinLines = class ThinLines {
    constructor(name, o = {}) {
      this.name = name; this.o = o; this.blendMode = o.blend || 'add'; this.verts = []; this.count = 0;
      const gl = stage.gl;
      this.prog = stage.program('thin:' + name, PL.GLSL.HEAD + `
${o.uniforms || ''}
in vec3 aPos; in vec4 aColor; in vec4 aData;
out vec4 vColor; out vec4 vData;
${o.xform || 'vec3 xform(vec3 p, vec4 d){ return p; }'}
void main(){ vColor = aColor; vData = aData; gl_Position = uViewProj * vec4(xform(aPos, aData), 1.0); }`, PL.GLSL.HEAD + `
${o.uniforms || ''}
in vec4 vColor; in vec4 vData; out vec4 fragColor;
${o.shade || 'vec4 shade(vec4 c, vec4 d, float t, float e){ return c; }'}
void main(){ vec4 c = shade(vColor, vData, vData.x, 0.0); if (c.a <= 0.0005) discard; fragColor = vec4(c.rgb * c.a, c.a); }`);
      this.vao = gl.createVertexArray(); this.vbo = gl.createBuffer();
      gl.bindVertexArray(this.vao); gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo);
      const stride = 11 * 4;
      const attr = (nm, size, off) => { const l = gl.getAttribLocation(this.prog.gl, nm); if (l < 0) return; gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, size, gl.FLOAT, false, stride, off * 4); };
      attr('aPos', 3, 0); attr('aColor', 4, 3); attr('aData', 4, 7);
      gl.bindVertexArray(null);
    }
    clear() { this.verts.length = 0; return this; }
    add(pts, opt = {}) {
      const n = Math.floor(pts.length / 3); if (n < 2) return this;
      const colorF = typeof opt.color === 'function' ? opt.color : null, col = colorF ? null : (opt.color || [1, 1, 1, 1]);
      const seed = opt.seed || 0, param = opt.param || 0, t0 = opt.t0 || 0, t1 = opt.t1 != null ? opt.t1 : 1;
      const V = this.verts;
      for (let i = 0; i < n - 1; i++) {
        for (let k = 0; k < 2; k++) {
          const j = i + k, t = t0 + (t1 - t0) * (j / (n - 1)), c = colorF ? colorF(t) : col;
          V.push(pts[j * 3], pts[j * 3 + 1], pts[j * 3 + 2], c[0], c[1], c[2], c[3] != null ? c[3] : 1, t, 1, seed, param);
        }
      }
      return this;
    }
    upload() { const gl = stage.gl; gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(this.verts), this.o.dynamic ? gl.DYNAMIC_DRAW : gl.STATIC_DRAW); this.count = this.verts.length / 11; if (!this.o.keep) this.verts = []; return this; }
    draw(uniforms) {
      if (!this.count) return; const gl = stage.gl;
      this.prog.use(); if (uniforms) for (const k in uniforms) this.prog.set(k, uniforms[k]);
      stage.blend(this.blendMode); gl.bindVertexArray(this.vao); gl.drawArrays(gl.LINES, 0, this.count); gl.bindVertexArray(null);
    }
  };

  /* ================================================================ Points: sprites
     const P = new PL.gfx.Points('nodes', { blend, uniforms, xform, shade });
     P.add(x, y, z, { color:[r,g,b,a], size: cssPx, shape: 0 disc | 1 ring | 2 square | 3 square-outline | 4 soft glow, seed, param })
     P.upload(); P.draw(uniforms)
     shade(vec4 c, vec4 d, vec2 uv, float shapeMask) where uv in [-1,1]. */
  PL.gfx.Points = class Points {
    constructor(name, o = {}) {
      this.name = name; this.o = o; this.blendMode = o.blend || 'add'; this.verts = []; this.count = 0;
      const gl = stage.gl;
      this.prog = stage.program('points:' + name, PL.GLSL.HEAD + `
${o.uniforms || ''}
in vec3 aPos; in vec4 aColor; in vec4 aData; // data: size(css px), shape, seed, param
out vec4 vColor; out vec4 vData; out float vSize;
${o.xform || 'vec3 xform(vec3 p, vec4 d){ return p; }'}
${o.size || 'float sizeHook(float s, vec4 d){ return s; }'}
void main(){
  vColor = aColor; vData = aData;
  gl_Position = uViewProj * vec4(xform(aPos, aData), 1.0);
  vSize = max(1.0, sizeHook(aData.x, aData) * uDpr);
  gl_PointSize = vSize + 2.0;
}`, PL.GLSL.HEAD + `
${o.uniforms || ''}
in vec4 vColor; in vec4 vData; in float vSize; out vec4 fragColor;
${o.shade || 'vec4 shade(vec4 c, vec4 d, vec2 uv, float m){ return vec4(c.rgb, c.a * m); }'}
void main(){
  vec2 uv = (gl_PointCoord * 2.0 - 1.0) * (vSize + 2.0) / vSize;
  float px = 2.0 / vSize; // one pixel in uv units
  float shape = vData.y; float m = 0.0;
  float r = length(uv);
  if (shape < 0.5) m = 1.0 - smoothstep(1.0 - px, 1.0 + px, r);
  else if (shape < 1.5) { float ring = max(0.18, 1.6 * px); m = (1.0 - smoothstep(1.0 - px, 1.0 + px, r)) * smoothstep(1.0 - ring - px, 1.0 - ring + px, r); }
  else if (shape < 2.5) { float q = max(abs(uv.x), abs(uv.y)); m = 1.0 - smoothstep(1.0 - px, 1.0 + px, q); }
  else if (shape < 3.5) { float q = max(abs(uv.x), abs(uv.y)); float ring = max(0.2, 1.6 * px); m = (1.0 - smoothstep(1.0 - px, 1.0 + px, q)) * smoothstep(1.0 - ring - px, 1.0 - ring + px, q); }
  else { m = exp(-r * r * 3.5); }
  vec4 c = shade(vColor, vData, uv, m);
  if (c.a <= 0.0005) discard;
  fragColor = vec4(c.rgb * c.a, c.a);
}`);
      this.vao = gl.createVertexArray(); this.vbo = gl.createBuffer();
      gl.bindVertexArray(this.vao); gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo);
      const stride = 11 * 4;
      const attr = (nm, size, off) => { const l = gl.getAttribLocation(this.prog.gl, nm); if (l < 0) return; gl.enableVertexAttribArray(l); gl.vertexAttribPointer(l, size, gl.FLOAT, false, stride, off * 4); };
      attr('aPos', 3, 0); attr('aColor', 4, 3); attr('aData', 4, 7);
      gl.bindVertexArray(null);
    }
    clear() { this.verts.length = 0; return this; }
    add(x, y, z, opt = {}) { const c = opt.color || [1, 1, 1, 1]; this.verts.push(x, y, z, c[0], c[1], c[2], c[3] != null ? c[3] : 1, opt.size || 4, opt.shape || 0, opt.seed || 0, opt.param || 0); return this; }
    upload() { const gl = stage.gl; gl.bindBuffer(gl.ARRAY_BUFFER, this.vbo); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(this.verts), this.o.dynamic ? gl.DYNAMIC_DRAW : gl.STATIC_DRAW); this.count = this.verts.length / 11; if (!this.o.keep) this.verts = []; return this; }
    draw(uniforms) {
      if (!this.count) return; const gl = stage.gl;
      this.prog.use(); if (uniforms) for (const k in uniforms) this.prog.set(k, uniforms[k]);
      stage.blend(this.blendMode); gl.bindVertexArray(this.vao); gl.drawArrays(gl.POINTS, 0, this.count); gl.bindVertexArray(null);
    }
  };

  /* ================================================================ render targets + post
     All targets are allocated for the highest quality level in reach (see checkSize). The
     scene is rendered into the bottom-left pw x ph corner of them; every post pass maps its
     viewport onto that valid sub-rectangle (uScale) and clamps its taps inside it (uMax). */
  let fullTri = null;
  const freshRT = () => ({ key: '', W: 0, H: 0, msFbo: null, msRb: null, msSamples: 0, scene: null, bloom: [], trail: null });
  let RT = freshRT();
  let progPrefilter, progDown, progUp, progComposite, progZero;

  function makeTex(w, h, internal, format, type, filter) {
    const gl = stage.gl, t = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texImage2D(gl.TEXTURE_2D, 0, internal, w, h, 0, format, type, null);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return t;
  }
  function makeTarget(w, h, hdr) {
    const gl = stage.gl;
    const f = hdr ? [gl.RGBA16F, gl.RGBA, gl.HALF_FLOAT] : [gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE];
    const tex = makeTex(w, h, f[0], f[1], f[2], gl.LINEAR);
    const fbo = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
    const ok = gl.isContextLost() || gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
    return { tex, fbo, w, h, ok };
  }
  function freeTarget(t) { if (!t) return; const gl = stage.gl; gl.deleteTexture(t.tex); gl.deleteFramebuffer(t.fbo); }
  function freeTargets() {
    const gl = stage.gl;
    freeTarget(RT.scene); RT.bloom.forEach(freeTarget); freeTarget(RT.trail);
    if (RT.msRb) gl.deleteRenderbuffer(RT.msRb);
    if (RT.msFbo) gl.deleteFramebuffer(RT.msFbo);
    RT.scene = null; RT.bloom = []; RT.trail = null; RT.msFbo = RT.msRb = null; RT.msSamples = 0;
  }
  function clearTarget(t) { const gl = stage.gl; gl.bindFramebuffer(gl.FRAMEBUFFER, t.fbo); gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT); }

  function buildTargets(W, H, wantSamples, wantTrail) {
    const gl = stage.gl;
    for (let attempt = 0; attempt < 2; attempt++) {
      freeTargets();
      RT.scene = makeTarget(W, H, stage.hdr);
      let bw = Math.max(1, W >> 1), bh = Math.max(1, H >> 1);
      for (let i = 0; i < 6 && bw > 4 && bh > 4; i++) { RT.bloom.push(makeTarget(bw, bh, stage.hdr)); bw = Math.max(1, bw >> 1); bh = Math.max(1, bh >> 1); }
      if (stage.hdr && !(RT.scene.ok && RT.bloom.every((b) => b.ok))) {
        // a half-float colour attachment the driver refuses would silently render black: degrade instead
        stage.hdr = false; stage.hdrFallback = true;
        console.warn('[PL] stage: RGBA16F render targets are incomplete on this GPU; falling back to RGBA8 (highlights clip before bloom)');
        continue;
      }
      break;
    }
    const fmt = stage.hdr ? gl.RGBA16F : gl.RGBA8;
    const samples = Math.min(wantSamples, stage.maxSamples || 0);
    if (samples > 1) {
      RT.msRb = gl.createRenderbuffer();
      gl.bindRenderbuffer(gl.RENDERBUFFER, RT.msRb);
      gl.renderbufferStorageMultisample(gl.RENDERBUFFER, samples, fmt, W, H);
      RT.msFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, RT.msFbo);
      gl.framebufferRenderbuffer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.RENDERBUFFER, RT.msRb);
      if (!gl.isContextLost() && gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) { gl.deleteFramebuffer(RT.msFbo); gl.deleteRenderbuffer(RT.msRb); RT.msFbo = RT.msRb = null; }
      else RT.msSamples = samples;
    }
    // long-exposure buffer: half res, float only (8-bit decay would leave stuck residue)
    if (wantTrail && stage.hdr) {
      RT.trail = makeTarget(Math.max(1, W >> 1), Math.max(1, H >> 1), true);
      if (!RT.trail.ok) { freeTarget(RT.trail); RT.trail = null; } else clearTarget(RT.trail);
    }
    RT.W = W; RT.H = H;
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  }

  const POST_VS = `#version 300 es
in vec2 aPos; out vec2 vUv;
void main(){ vUv = aPos * 0.5 + 0.5; gl_Position = vec4(aPos, 0.0, 1.0); }`;

  function buildPost() {
    const gl = stage.gl;
    fullTri = gl.createVertexArray();
    const b = gl.createBuffer();
    gl.bindVertexArray(fullTri); gl.bindBuffer(gl.ARRAY_BUFFER, b);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0); gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
    gl.bindVertexArray(null);
    const mk = (name, fs) => {
      const p = gl.createProgram();
      gl.bindAttribLocation(p, 0, 'aPos');
      gl.attachShader(p, compile(gl, gl.VERTEX_SHADER, POST_VS, name));
      gl.attachShader(p, compile(gl, gl.FRAGMENT_SHADER, fs, name));
      gl.linkProgram(p);
      if (!gl.getProgramParameter(p, gl.LINK_STATUS) && !gl.isContextLost()) throw new Error(name + ': ' + gl.getProgramInfoLog(p));
      const cache = {}; return { p, u: (n) => (n in cache ? cache[n] : (cache[n] = gl.getUniformLocation(p, n))) };
    };
    // every pass samples a source whose valid region is [0, uMax] (uv); vUv*uScale maps the pass viewport onto it
    const SRC = `uniform sampler2D uTex; uniform vec2 uTexel; uniform vec2 uScale; uniform vec2 uMax;
vec3 s(vec2 uv){ return texture(uTex, min(uv, uMax)).rgb; }`;
    // the long-exposure buffer is added inside prefilter + composite (one tap each) instead of in a
    // separate full-resolution blend pass over the scene: same image, trails still bloom
    const TRAIL = `uniform sampler2D uTrail; uniform vec2 uTScale; uniform vec2 uTMax; uniform float uTGain;
vec3 trail(vec2 p){ return texture(uTrail, min(p * uTScale, uTMax)).rgb * uTGain; }`;
    progPrefilter = mk('post:prefilter', `#version 300 es
precision highp float; in vec2 vUv; out vec4 o; ${SRC} ${TRAIL} uniform float uThr; uniform float uKnee;
void main(){
  vec2 uv = vUv * uScale;
  vec3 c = s(uv)*0.5 + (s(uv+uTexel*vec2(-1,-1))+s(uv+uTexel*vec2(1,-1))+s(uv+uTexel*vec2(-1,1))+s(uv+uTexel*vec2(1,1)))*0.125;
  c += trail(vUv);
  float br = max(c.r, max(c.g, c.b));
  float soft = clamp(br - uThr + uKnee, 0.0, 2.0*uKnee); soft = soft*soft/(4.0*uKnee+1e-4);
  float contrib = max(soft, br - uThr) / max(br, 1e-4);
  o = vec4(c * contrib, 1.0);
}`);
    progDown = mk('post:down', `#version 300 es
precision highp float; in vec2 vUv; out vec4 o; ${SRC}
void main(){
  vec2 uv = vUv * uScale;
  vec3 c = s(uv) * 4.0;
  c += s(uv + uTexel*vec2(-1.0,-1.0)); c += s(uv + uTexel*vec2(1.0,-1.0));
  c += s(uv + uTexel*vec2(-1.0,1.0));  c += s(uv + uTexel*vec2(1.0,1.0));
  o = vec4(c / 8.0, 1.0);
}`);
    progUp = mk('post:up', `#version 300 es
precision highp float; in vec2 vUv; out vec4 o; ${SRC} uniform float uRadius;
void main(){
  vec2 uv = vUv * uScale;
  vec2 d = uTexel * uRadius; vec3 c = vec3(0.0);
  c += s(uv + vec2(-d.x*2.0, 0.0)); c += s(uv + vec2(-d.x, d.y))*2.0;
  c += s(uv + vec2(0.0, d.y*2.0)); c += s(uv + vec2(d.x, d.y))*2.0;
  c += s(uv + vec2(d.x*2.0, 0.0)); c += s(uv + vec2(d.x, -d.y))*2.0;
  c += s(uv + vec2(0.0, -d.y*2.0)); c += s(uv + vec2(-d.x, -d.y))*2.0;
  o = vec4(c / 12.0, 1.0);
}`);
    progZero = mk('post:zero', `#version 300 es
precision mediump float; out vec4 o; void main(){ o = vec4(0.0); }`);
    progComposite = mk('post:composite', `#version 300 es
precision highp float; in vec2 vUv; out vec4 o;
uniform sampler2D uScene; uniform sampler2D uBloom; uniform float uBloomK; uniform vec2 uRes; uniform float uTime; uniform float uExposure; uniform float uCAPx;
uniform vec2 uSScale; uniform vec2 uSMax; uniform vec2 uBScale; uniform vec2 uBMax;
${TRAIL}
float h(vec2 p){ vec3 p3 = fract(vec3(p.xyx)*.1031); p3 += dot(p3, p3.yzx+33.33); return fract((p3.x+p3.y)*p3.z); }
vec3 rolloff(vec3 c){ const float k = 0.78; vec3 over = max(c - k, 0.0); return min(c, vec3(k)) + (1.0 - k) * (1.0 - exp(-over / (1.0 - k))); }
void main(){
  vec2 uv = vUv; vec2 cc = uv - 0.5;
  float r2 = dot(cc, cc);
  // subtle chromatic fringe toward the edges (lens feel), defined in OUTPUT pixels so it never grows
  // with resolution: ~uCAPx px per channel along each axis at the corners, nothing at the centre
  vec2 off = cc * (4.0 * r2) * uCAPx / uRes * uSScale;
  vec2 su = uv * uSScale;
  vec3 col;
  col.r = texture(uScene, min(su + off, uSMax)).r; col.g = texture(uScene, min(su, uSMax)).g; col.b = texture(uScene, min(su - off, uSMax)).b;
  col += trail(uv);
  vec3 bl = texture(uBloom, min(uv * uBScale, uBMax)).rgb;
  col += bl * uBloomK;
  col *= uExposure;
  col = rolloff(col);
  // vignette
  col *= mix(1.0, 0.58, smoothstep(0.12, 0.62, r2 * 1.35));
  // film grain (luma-weighted so blacks stay black-ish)
  float g = h(gl_FragCoord.xy + fract(uTime * 7.13) * 917.0) - 0.5;
  col += g * (0.022 + 0.035 * dot(col, vec3(0.333)));
  // ground tone: near-black, never pure 0
  col = max(col, vec3(0.0)) + vec3(0.012);
  o = vec4(col, 1.0);
}`);
  }

  function drawFull(prog) { const gl = stage.gl; gl.useProgram(prog.p); gl.bindVertexArray(fullTri); gl.drawArrays(gl.TRIANGLES, 0, 3); }
  /** bind `src` (texture of size tw x th whose valid region is vw x vh) as the pass source */
  function srcUniforms(prog, tex, tw, th, vw, vh, texelK) {
    const gl = stage.gl;
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.uniform1i(prog.u('uTex'), 0);
    gl.uniform2f(prog.u('uScale'), vw / tw, vh / th);
    gl.uniform2f(prog.u('uMax'), (vw - 0.5) / tw, (vh - 0.5) / th);
    gl.uniform2f(prog.u('uTexel'), texelK / tw, texelK / th);
  }
  const BV = { w: [], h: [] };   // valid (rendered) size of each bloom level this frame

  function postProcess(trailOn) {
    const gl = stage.gl;
    const pw = stage.pw, ph = stage.ph, W = RT.W, H = RT.H;
    gl.disable(gl.BLEND);
    // resolve MSAA (only the rendered corner)
    if (stage.useMS) {
      gl.bindFramebuffer(gl.READ_FRAMEBUFFER, RT.msFbo);
      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, RT.scene.fbo);
      gl.blitFramebuffer(0, 0, pw, ph, 0, 0, pw, ph, gl.COLOR_BUFFER_BIT, gl.NEAREST);
    }
    // long exposure: the decaying trail buffer (unit 2) is added by prefilter + composite
    const T = trailOn ? RT.trail : null;
    gl.activeTexture(gl.TEXTURE2); gl.bindTexture(gl.TEXTURE_2D, T ? T.tex : RT.scene.tex);
    gl.activeTexture(gl.TEXTURE0);
    const trailUniforms = (prog) => {
      gl.uniform1i(prog.u('uTrail'), 2);
      if (T) {
        gl.uniform2f(prog.u('uTScale'), stage._trailVW / T.w, stage._trailVH / T.h);
        gl.uniform2f(prog.u('uTMax'), (stage._trailVW - 0.5) / T.w, (stage._trailVH - 0.5) / T.h);
        gl.uniform1f(prog.u('uTGain'), stage._trailK || 0);
      } else { gl.uniform2f(prog.u('uTScale'), 0, 0); gl.uniform2f(prog.u('uTMax'), 0, 0); gl.uniform1f(prog.u('uTGain'), 0); }
    };
    const B = RT.bloom;
    const bloomOn = stage.bloomOn && B.length > 1;
    if (bloomOn) {
      for (let i = 0; i < B.length; i++) {
        BV.w[i] = Math.max(1, Math.min(B[i].w, Math.ceil(pw / (2 << i))));
        BV.h[i] = Math.max(1, Math.min(B[i].h, Math.ceil(ph / (2 << i))));
      }
      // prefilter into level 0
      gl.bindFramebuffer(gl.FRAMEBUFFER, B[0].fbo); gl.viewport(0, 0, BV.w[0], BV.h[0]);
      gl.useProgram(progPrefilter.p);
      srcUniforms(progPrefilter, RT.scene.tex, W, H, pw, ph, 1);
      gl.uniform1f(progPrefilter.u('uThr'), stage.bloom.threshold + 0.12 * PL.smooth(1.6, 6.0, cam.p.vh)); gl.uniform1f(progPrefilter.u('uKnee'), stage.bloom.knee);
      trailUniforms(progPrefilter);
      drawFull(progPrefilter);
      // down chain
      gl.useProgram(progDown.p);
      for (let i = 1; i < B.length; i++) {
        gl.bindFramebuffer(gl.FRAMEBUFFER, B[i].fbo); gl.viewport(0, 0, BV.w[i], BV.h[i]);
        srcUniforms(progDown, B[i - 1].tex, B[i - 1].w, B[i - 1].h, BV.w[i - 1], BV.h[i - 1], 0.5);
        drawFull(progDown);
      }
      // up chain (additive)
      gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE);
      gl.useProgram(progUp.p);
      gl.uniform1f(progUp.u('uRadius'), stage.bloom.radius);
      for (let i = B.length - 1; i > 0; i--) {
        gl.bindFramebuffer(gl.FRAMEBUFFER, B[i - 1].fbo); gl.viewport(0, 0, BV.w[i - 1], BV.h[i - 1]);
        srcUniforms(progUp, B[i].tex, B[i].w, B[i].h, BV.w[i], BV.h[i], 1);
        drawFull(progUp);
      }
      gl.disable(gl.BLEND);
    }
    // composite to the canvas (full drawing buffer; upsamples the scene when rendering below the allocation)
    const DW = gl.drawingBufferWidth || W, DH = gl.drawingBufferHeight || H;
    gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.viewport(0, 0, DW, DH);
    const C = progComposite;
    gl.useProgram(C.p);
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, RT.scene.tex); gl.uniform1i(C.u('uScene'), 0);
    gl.uniform2f(C.u('uSScale'), pw / W, ph / H);
    gl.uniform2f(C.u('uSMax'), (pw - 0.5) / W, (ph - 0.5) / H);
    gl.activeTexture(gl.TEXTURE1);
    if (bloomOn) {
      gl.bindTexture(gl.TEXTURE_2D, B[0].tex);
      gl.uniform2f(C.u('uBScale'), BV.w[0] / B[0].w, BV.h[0] / B[0].h);
      gl.uniform2f(C.u('uBMax'), (BV.w[0] - 0.5) / B[0].w, (BV.h[0] - 0.5) / B[0].h);
    } else {
      gl.bindTexture(gl.TEXTURE_2D, RT.scene.tex);
      gl.uniform2f(C.u('uBScale'), pw / W, ph / H);
      gl.uniform2f(C.u('uBMax'), (pw - 0.5) / W, (ph - 0.5) / H);
    }
    gl.uniform1i(C.u('uBloom'), 1);
    const far = PL.smooth(1.6, 6.0, cam.p.vh);
    gl.uniform1f(C.u('uBloomK'), bloomOn ? stage.bloom.strength * (1 - 0.5 * far) : 0);
    gl.uniform2f(C.u('uRes'), DW, DH);
    gl.uniform1f(C.u('uTime'), PL.time.real);
    gl.uniform1f(C.u('uExposure'), stage.exposure);
    gl.uniform1f(C.u('uCAPx'), 0.55);
    trailUniforms(C);
    drawFull(C);
    gl.bindVertexArray(null);
    gl.activeTexture(gl.TEXTURE0);
  }

  /* ---------------------------------------------------------------- long exposure (contract: module.drawTrail) */
  const trailMods = [];
  function collectTrailModules() {
    trailMods.length = 0;
    for (const m of stage.modules) if (m.ok && m.trailOk !== false && typeof m.drawTrail === 'function') trailMods.push(m);
    return trailMods.length;
  }
  function drawTrails(rdt) {
    if (!trailMods.length || !RT.trail || stage.trailOn === false) return false;
    const gl = stage.gl, T = RT.trail;
    const tw = Math.max(1, Math.min(T.w, Math.ceil(stage.pw / 2))), th = Math.max(1, Math.min(T.h, Math.ceil(stage.ph / 2)));
    gl.bindFramebuffer(gl.FRAMEBUFFER, T.fbo);
    if (stage._trailClear) { stage._trailClear = false; gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT); }
    gl.viewport(0, 0, tw, th);
    // decay (frame-rate independent): dst *= trailDecay ^ (dt * 60)
    const d = Math.pow(clamp(stage.trailDecay, 0, 0.995), clamp(rdt, 0, 0.25) * 60);
    gl.enable(gl.BLEND); gl.blendColor(0, 0, 0, d);
    gl.blendFuncSeparate(gl.ZERO, gl.CONSTANT_ALPHA, gl.ZERO, gl.CONSTANT_ALPHA);
    drawFull(progZero);
    stage.blend('add');
    const sw = stage.pw, sh = stage.ph, sd = stage.dpr;
    stage.pw = tw; stage.ph = th; stage.dpr = sd * tw / sw;
    stage.trailPass = true;
    for (const m of trailMods) {
      try { m.drawTrail(stage); } catch (e) { m.trailOk = false; PL.reportError('stage:' + m.name + ':drawTrail', e); }
    }
    stage.trailPass = false;
    stage.pw = sw; stage.ph = sh; stage.dpr = sd;
    gl.bindVertexArray(null);
    stage._trailVW = tw; stage._trailVH = th;
    // normalise: a mark redrawn in place every frame converges to the intensity drawn
    stage._trailK = (1 - d) * stage.trailGain;
    return true;
  }

  /* ================================================================ sizing / quality */
  // every level keeps 4x MSAA: toggling the sample count makes ANGLE/Metal build a second set of
  // pipeline states mid-session (a ~0.5 s hitch measured on M4), and LO without MSAA aliases badly
  // On high-density screens (>= 1.75 dppx) every level renders WITHOUT MSAA: lines, points and the ring
  // band are anti-aliased analytically, so at 2x MSAA adds no visible quality while costing ~2x GPU time
  // (measured on a MacBook Air M4: HI 2x no-MSAA 3-6 ms vs MED 1.5x 4xMSAA 5-14 ms, and the 1.5x
  // upscale is what made the stage look soft). Low-density screens keep 4x MSAA at every level.
  const hiDensity = () => (window.devicePixelRatio || 1) >= 1.75;
  const QUALITY = [
    { name: 'LO', dpr: 1.0, get samples() { return hiDensity() ? 0 : 4; } },
    { name: 'MED', dpr: 1.5, get samples() { return hiDensity() ? 0 : 4; } },
    { name: 'HI', dpr: 3.0, get samples() { return hiDensity() ? 0 : 4; } },
  ];
  let sizeDirty = true, cssW = 2, cssH = 2, renderDpr = 0, levelChanged = false;
  /** ?msaa=N debug override of the sample count (all levels) */
  const msaaOverride = () => (PL.params && PL.params.has('msaa') && Number.isFinite(+PL.params.get('msaa')) ? +PL.params.get('msaa') : null);
  let wrapOrigin = null;   // cached client-px origin of the stage padding box (see bindInput)
  stage.setQuality = function (q) {
    q = Number.isFinite(+q) ? Math.trunc(+q) : 1;   // ?q=hi / NaN -> MED, never an undefined level
    stage.quality = ((q % 3) + 3) % 3;
    stage._sizeKey = '';   // legacy flag (sizing is keyed on the allocation now)
    levelChanged = true;
    PL.bus.emit('quality', { level: stage.quality, name: QUALITY[stage.quality].name });
  };
  stage.qualityName = () => (QUALITY[stage.quality] || QUALITY[1]).name;

  function levelDpr(q, w, h) {
    const Q = QUALITY[clamp(q | 0, 0, 2)];
    const dpr = Math.min(Q.dpr, window.devicePixelRatio || 1);
    // keep the backing store below ~ 8.5 Mpx for sanity on very large screens
    return dpr * Math.min(1, Math.sqrt(8.5e6 / (w * h * dpr * dpr)));
  }
  function updateTouchAction() {
    // stacked (scrolling) layout: vertical swipes keep scrolling the page; otherwise the stage owns every gesture
    const el = stage.wrap;
    const v = document.documentElement.scrollHeight > window.innerHeight + 2 ? 'pan-y' : 'none';
    if (el.style.touchAction !== v) el.style.touchAction = v;
  }
  function checkSize(rdt) {
    if (sizeDirty || !RT.scene) {
      // client size = padding box (excludes the 1px border) = exactly what the canvas covers.
      // Read only when the ResizeObserver / DPR watcher flagged a change (no per-frame layout reads).
      sizeDirty = false;
      cssW = Math.max(2, stage.wrap.clientWidth); cssH = Math.max(2, stage.wrap.clientHeight);
      updateTouchAction();
    }
    const w = cssW, h = cssH;
    const tq = stage.qualityTarget != null && Number.isFinite(+stage.qualityTarget) ? clamp(Math.round(+stage.qualityTarget), 0, 2) : stage.quality;
    const allocQ = Math.max(stage.quality, tq);
    const allocDpr = levelDpr(allocQ, w, h);
    const W = Math.max(1, Math.round(w * allocDpr)), H = Math.max(1, Math.round(h * allocDpr));
    const wantS = msaaOverride() != null ? msaaOverride() : QUALITY[allocQ].samples;
    const wantTrail = collectTrailModules() > 0;
    let realloc = false;
    if (`${W}x${H}:${wantS}:${stage.hdr}:${wantTrail}` !== RT.key) {
      stage.canvas.width = W; stage.canvas.height = H;
      buildTargets(W, H, wantS, wantTrail);
      RT.key = `${W}x${H}:${wantS}:${stage.hdr}:${wantTrail}`;   // (hdr may have flipped to the fallback)
      realloc = true;
    }
    const sizeChanged = w !== stage.w || h !== stage.h;
    stage.w = w; stage.h = h;
    // render resolution eases toward the level's dpr inside the allocation (no pop, no realloc)
    const target = Math.min(levelDpr(stage.quality, w, h), allocDpr);
    if (!(renderDpr > 0) || realloc || sizeChanged) renderDpr = target;
    else if (renderDpr !== target) { renderDpr = PL.damp(renderDpr, target, 9, rdt || 1 / 60); if (Math.abs(renderDpr - target) < 0.01) renderDpr = target; }
    renderDpr = Math.min(renderDpr, allocDpr);
    stage.dpr = renderDpr;
    stage.pw = Math.min(W, Math.max(1, Math.round(w * renderDpr)));
    stage.ph = Math.min(H, Math.max(1, Math.round(h * renderDpr)));
    stage.useMS = !!RT.msFbo && (msaaOverride() != null ? msaaOverride() : QUALITY[stage.quality].samples) > 1;
    stage.samples = stage.useMS ? RT.msSamples : 0;
    const al = stage.alloc || (stage.alloc = {});
    al.w = W; al.h = H; al.dpr = allocDpr; al.samples = RT.msSamples;
    if (realloc || sizeChanged || levelChanged) {
      levelChanged = false;
      if (realloc || sizeChanged) stage._trailClear = true;
      for (const m of stage.modules) if (m.ok && m.resize) PL.safe('stage:' + m.name + ':resize', m.resize, stage);
      return true;
    }
    return false;
  }
  function watchSize() {
    const mark = () => { sizeDirty = true; wrapOrigin = null; };
    if (window.ResizeObserver) new ResizeObserver(mark).observe(stage.wrap);
    window.addEventListener('resize', mark);
    // devicePixelRatio changes (window dragged to another screen, browser zoom)
    const watchDpr = () => {
      if (!window.matchMedia) return;
      const mq = window.matchMedia(`(resolution: ${window.devicePixelRatio || 1}dppx)`);
      const on = () => { mark(); if (mq.removeEventListener) mq.removeEventListener('change', on); else mq.removeListener(on); watchDpr(); };
      if (mq.addEventListener) mq.addEventListener('change', on); else mq.addListener(on);
    };
    watchDpr();
    PL.bus.on('dpr', mark);       // core.js re-fits panel canvases on the same change
    // the page's scroll extent settles once panels have rendered
    setTimeout(() => { sizeDirty = true; }, 600);
  }

  /* ---------------------------------------------------------------- GPU cost
     EXT_disjoint_timer_query_webgl2 when available (no stalls); otherwise a 1-px readPixels
     probe, taken only while frames are missing the display rate or before an upgrade. */
  const TQ = { ext: null, pool: [], pending: [], active: null, lastT: -1e9, since: 0 };
  let costT = -1e9;
  const PX = new Uint8Array(4);
  function noteCost(ms, k) { stage.gpuMs = stage.gpuMs < 0 ? ms : stage.gpuMs + (ms - stage.gpuMs) * k; costT = PL.time.real; }
  function tqBegin() {
    const gl = stage.gl, ext = TQ.ext;
    if (!ext || TQ.active || TQ.pending.length > 4) return;
    const q = TQ.pool.pop() || gl.createQuery();
    if (!q) return;
    gl.beginQuery(ext.TIME_ELAPSED_EXT, q); TQ.active = q;
  }
  function tqEnd() { if (!TQ.active) return; stage.gl.endQuery(TQ.ext.TIME_ELAPSED_EXT); TQ.pending.push(TQ.active); TQ.active = null; }
  function tqPoll() {
    const gl = stage.gl;
    if (!TQ.ext && TQ.saved && PL.time.real - TQ.offAt > 30) { TQ.ext = TQ.saved; TQ.saved = null; TQ.since = PL.time.real; TQ.lastT = -1e9; }
    const ext = TQ.ext;
    if (!ext) return;
    if (!TQ.since) TQ.since = PL.time.real;
    while (TQ.pending.length) {
      const q = TQ.pending[0];
      if (!gl.getQueryParameter(q, gl.QUERY_RESULT_AVAILABLE)) break;
      const disjoint = gl.getParameter(ext.GPU_DISJOINT_EXT);
      const ns = gl.getQueryParameter(q, gl.QUERY_RESULT);
      TQ.pending.shift(); TQ.pool.push(q);
      if (!disjoint && ns > 0) { noteCost(ns / 1e6, 0.12); TQ.lastT = PL.time.real; }
    }
    // an extension that never reports (always disjoint / unsupported timing) is as good as none
    if (PL.time.real - Math.max(TQ.lastT, TQ.since) > 4) { TQ.saved = TQ.ext; TQ.offAt = PL.time.real; TQ.ext = null; TQ.pending.length = 0; TQ.active = null; }
  }

  /* ---------------------------------------------------------------- adaptive quality
     - estimates the real display / rAF rate (20th-percentile frame interval per second);
       a cadence well under it with CHEAP frames means the browser caps rAF (30 Hz power
       modes): that is not overload, so it lowers the estimate instead of the quality
     - steps down only when fps < 72% of min(refresh, 60) for 5 s AND the stage's own GPU
       cost explains it; never during a shot transition, within 2 s of a cut, or while the
       camera moves fast; in the stage-only view LO (1x, no MSAA) needs < 28 fps
     - steps up after 6 s at full rate when the measured cost, scaled to the next level,
       fits 80% of the frame budget (GPU time of the stage passes, measured by timer queries); an
       upgrade undone within 25 s blocks upgrades for 60 s */
  const AQ = { slow: 0, good: 0, lastUp: -1e9, blockedUntil: 0, rd: new Float32Array(120), ri: 0, rn: 0, win: 0, lowWins: 0, wantProbe: false, doProbe: false, probeT: -1e9 };
  stage._aq = AQ;   // diagnostics (read-only)
  function adaptQuality(rdt) {
    const now = PL.time.real, fps = PL.time.fps;
    AQ.rd[AQ.ri] = rdt; AQ.ri = (AQ.ri + 1) % AQ.rd.length; AQ.rn = Math.min(AQ.rn + 1, AQ.rd.length);
    AQ.win += rdt;
    const cost = now - costT < 3 ? stage.gpuMs : -1;
    if (AQ.win >= 1 && AQ.rn >= 30) {
      AQ.win = 0;
      const arr = Array.from(AQ.rd.subarray(0, AQ.rn)).sort((a, b) => a - b);
      const hz = 1 / Math.max(1e-3, arr[Math.floor(arr.length * 0.2)]);
      if (hz > stage.refreshHz * 1.12) { stage.refreshHz = Math.min(240, hz); AQ.lowWins = 0; }
      else if (hz < stage.refreshHz * 0.8 && cost >= 0 && cost < 0.45 * 1000 / hz && PL.time.frameMs < 0.45 * 1000 / hz) {
        if (++AQ.lowWins >= 3) { stage.refreshHz = Math.max(20, hz); AQ.lowWins = 0; }
      } else AQ.lowWins = 0;
    }
    if (stage.autoQuality === false) return;
    const target = Math.min(stage.refreshHz, 60), budget = 1000 / target;
    if (!TQ.ext && (fps < 0.9 * target || AQ.wantProbe) && now - AQ.probeT > 0.5) AQ.doProbe = true;
    // 45-52 fps on a 60 Hz panel (every 3rd..7th frame shown twice) is visible judder, not "fine"
    const slow = fps < 0.88 * target && cost >= 0 && cost > 0.45 * (1000 / Math.max(1, fps));
    // a slow spell survives brief good stretches (decays at half rate) but not a sustained full cadence
    AQ.slow = slow ? AQ.slow + rdt : fps >= 0.95 * target ? 0 : Math.max(0, AQ.slow - rdt * 0.5);
    AQ.good = fps >= 0.93 * target ? AQ.good + rdt : 0;
    const calm = !stage.inTransition() && now - stage.lastShotChange > 2 && stage.camSpeed < 0.12;
    if (!calm) return;
    const q = stage.quality;
    const tq = stage.qualityTarget != null && Number.isFinite(+stage.qualityTarget) ? clamp(Math.round(+stage.qualityTarget), 0, 2) : 1;
    if (AQ.fails && now - AQ.lastUp > 120) AQ.fails = 0;   // an upgrade that held for 2 min clears the backoff
    if (AQ.slow > 3 && q > 0) {
      if (q === 1 && tq >= 2 && fps >= 28) return;
      // an upgrade undone within 25 s backs off exponentially (60 / 120 / 240 ... s, max 8 min)
      if (now - AQ.lastUp < 25) { AQ.fails = (AQ.fails || 0) + 1; AQ.blockedUntil = now + 60 * Math.min(8, Math.pow(2, AQ.fails - 1)); }
      stage.setQuality(q - 1); AQ.slow = 0; AQ.good = 0;
    } else if (AQ.good > 6 && q < tq && now > AQ.blockedUntil) {
      if (cost < 0) { AQ.wantProbe = true; return; }      // need a fresh measurement first
      AQ.wantProbe = false;
      // the stage's GPU cost is nearly resolution-independent on Apple GPUs (DVFS + fixed vertex/post work), so
      // predicting cost x (dpr ratio)^2 never passed and one transient spike left the stage at LO/MED for good.
      // Try the level when the current one has headroom; the slow path reverts it (with backoff) if it was wrong.
      if (cost < 0.7 * budget) { stage.setQuality(q + 1); AQ.lastUp = now; AQ.slow = 0; }
      AQ.good = 0;
    }
  }

  /* ================================================================ interaction */
  const ZOOM_MIN = 0.22;
  const zoomMin = () => {
    const texels = (PL.ring && PL.ring.atlasRadial) || 640;   // ring-card atlas texels across the band
    return Math.max(ZOOM_MIN, stage.h * stage.dpr * (PL.WORLD.R_BAND1 - PL.WORLD.R_BAND0) / (texels * 1.3));
  };
  const zoomMax = () => 2 * PL.WORLD.R_STREAK1 * 1.08 / Math.min(1, stage.w / Math.max(1, stage.h));
  stage.zoomLimits = () => [zoomMin(), zoomMax()];
  const _gc = { view: M4.create(), proj: M4.create(), vp: M4.create(), inv: M4.create() };
  /** CSS px -> world (z = 0) for the camera at its GOAL pose (where it is heading, not where it is) */
  function goalUnproject(sx, sy) {
    const p = cam.goal;
    const lens = lensFor(p.vh, {}), dist = lens.dist;
    const upv = [-Math.sin(p.roll), Math.cos(p.roll), 0], rightv = [Math.cos(p.roll), Math.sin(p.roll), 0];
    const td = [-upv[0] * Math.cos(p.yaw) + rightv[0] * Math.sin(p.yaw), -upv[1] * Math.cos(p.yaw) + rightv[1] * Math.sin(p.yaw)];
    const sp = Math.sin(p.pitch), cp = Math.cos(p.pitch);
    const eye = [p.tx + dist * sp * td[0], p.ty + dist * sp * td[1], dist * cp];
    M4.perspective(_gc.proj, lens.fov, stage.w / stage.h, dist * 0.04, dist * 12);
    M4.lookAt(_gc.view, eye, [p.tx, p.ty, 0], upv);
    M4.mul(_gc.vp, _gc.proj, _gc.view); M4.invert(_gc.inv, _gc.vp);
    const nx = (sx / stage.w) * 2 - 1, ny = 1 - (sy / stage.h) * 2;
    const a = M4.xform(_gc.inv, nx, ny, -1, 1), b = M4.xform(_gc.inv, nx, ny, 1, 1);
    const p0 = [a[0] / a[3], a[1] / a[3], a[2] / a[3]], p1 = [b[0] / b[3], b[1] / b[3], b[2] / b[3]];
    const dz = p1[2] - p0[2]; if (Math.abs(dz) < 1e-9) return null;
    const t = -p0[2] / dz; if (t < 0) return null;
    return [p0[0] + (p1[0] - p0[0]) * t, p0[1] + (p1[1] - p0[1]) * t];
  }
  function bindInput() {
    const el = stage.wrap;
    const ptrs = new Map();           // active pointers (touch: fingers)
    let drag = null, pinch = null;
    // one gesture = first pointer down .. last pointer up. If the browser cancels it (it claimed the touch
    // for scrolling / a system gesture) after we had switched the autopilot off, the autopilot comes back.
    const G = { took: false, cancelled: false };
    const takeControl = () => { if (stage.autopilot) { stage.setAutopilot(false); Object.assign(cam.goal, cam.p); for (const k in cam.v) cam.v[k] = 0; if (ptrs.size) G.took = true; } };
    // padding-box origin of the stage in client px, cached: re-read only after a scroll / resize or when a
    // pointer (re)enters, never per pointermove (no forced layout in the input path)
    const toLocal = (cx, cy) => {
      const o = wrapOrigin || (wrapOrigin = (() => { const r = el.getBoundingClientRect(); return [r.left + el.clientLeft, r.top + el.clientTop]; })());
      return [cx - o[0], cy - o[1]];
    };
    window.addEventListener('scroll', () => { wrapOrigin = null; }, { capture: true, passive: true });
    el.addEventListener('pointerenter', () => { wrapOrigin = null; });
    function panBy(dx, dy) {
      const g = cam.goal, s = g.vh / stage.h;
      const c = Math.cos(g.roll), sn = Math.sin(g.roll);
      // screen right = (c, sn), screen up = (-sn, c)
      g.tx += (-dx * c - dy * sn) * s;
      g.ty += (-dx * sn + dy * c) * s;
    }
    function zoomAt(sx, sy, f, kz = 18, fx = sx, fy = sy) {
      const g = cam.goal;
      // the world point the user SEES under (fx, fy) ends up -- and stays, every frame of the glide -- under (sx, sy)
      let w = null;
      if (Math.abs(g.pitch) < 1e-4 && Math.abs(cam.p.pitch) < 1e-4) {
        // map (fx, fy) through the view as the LATEST input left it (several events can arrive between frames)
        const o = { tx: cam.p.tx, ty: cam.p.ty, roll: cam.p.roll };
        if (ZA.on) anchorCentre(o, cam.p.vh);
        const s = cam.p.vh / stage.h, c = Math.cos(o.roll), sn = Math.sin(o.roll), dx = fx - stage.w / 2, dy = fy - stage.h / 2;
        w = [o.tx + (dx * c + dy * sn) * s, o.ty + (dx * sn - dy * c) * s];
      }
      if (w) {
        g.vh = clamp(g.vh * f, zoomMin(), Math.max(zoomMax(), g.vh));
        ZA.on = true; ZA.sx = sx; ZA.sy = sy; ZA.wx = w[0]; ZA.wy = w[1]; ZA.k = kz;
        anchorCentre(g, g.vh);
        return;
      }
      // anchor in GOAL space: the world point that will sit under the cursor once the glide settles
      const before = goalUnproject(sx, sy);
      g.vh = clamp(g.vh * f, zoomMin(), Math.max(zoomMax(), g.vh));
      const after = goalUnproject(sx, sy);
      if (before && after) { g.tx += before[0] - after[0]; g.ty += before[1] - after[1]; }
    }
    stage.zoomBy = (f, sx = stage.w / 2, sy = stage.h / 2) => { takeControl(); zoomAt(sx, sy, f); };
    const pinchState = () => {
      const it = ptrs.values(), a = it.next().value, b = it.next().value;
      return { d: Math.hypot(b.x - a.x, b.y - a.y), ang: Math.atan2(b.y - a.y, b.x - a.x), mx: (a.x + b.x) / 2, my: (a.y + b.y) / 2, engaged: false };
    };
    const startDrag = (id, x, y, rot, touch, engaged) => { drag = { id, x, y, sx: x, sy: y, rot, touch, moved: 0, engaged }; };
    el.addEventListener('pointerdown', (e) => {
      if (e.pointerType === 'mouse' && e.button !== 0 && e.button !== 2) return;
      stage._lastInput = PL.time.real;
      try { el.setPointerCapture(e.pointerId); } catch (err) { /* synthetic / already released */ }
      if (!ptrs.size) { G.took = false; G.cancelled = false; }
      ptrs.set(e.pointerId, { x: e.clientX, y: e.clientY });
      stage.pointer.down = true;
      if (ptrs.size === 1) { startDrag(e.pointerId, e.clientX, e.clientY, e.shiftKey || e.button === 2 || e.altKey, e.pointerType !== 'mouse', false); drag.tilt = e.shiftKey || e.altKey; }
      else if (ptrs.size === 2) { drag = null; pinch = pinchState(); }
      el.classList.add('dragging');
    });
    el.addEventListener('pointermove', (e) => {
      const [lx, ly] = toLocal(e.clientX, e.clientY);
      stage.pointer.x = lx; stage.pointer.y = ly; stage.pointer.inside = true;
      stage._lastInput = PL.time.real;
      const pt = ptrs.get(e.pointerId);
      if (pt) { pt.x = e.clientX; pt.y = e.clientY; }
      if (pinch && ptrs.size >= 2) {
        if (!pt) return;
        const n = pinchState();
        if (!pinch.engaged) {
          // a real two-finger gesture (not two resting fingers) takes the camera
          if (Math.abs(n.d - pinch.d) + Math.hypot(n.mx - pinch.mx, n.my - pinch.my) < 6) return;
          takeControl(); n.engaged = true; pinch = n; return;
        }
        const [mx, my] = toLocal(n.mx, n.my), [pmx, pmy] = toLocal(pinch.mx, pinch.my);
        cam.goal.roll -= wrapPi(n.ang - pinch.ang);
        if (Math.abs(cam.goal.pitch) < 1e-4 && Math.abs(cam.p.pitch) < 1e-4) zoomAt(mx, my, n.d > 4 && pinch.d > 4 ? pinch.d / n.d : 1, 28, pmx, pmy);
        else { panBy(n.mx - pinch.mx, n.my - pinch.my); if (n.d > 4 && pinch.d > 4) zoomAt(mx, my, pinch.d / n.d); }
        n.engaged = true; pinch = n;
        return;
      }
      if (!drag || e.pointerId !== drag.id) return;
      let dx = e.clientX - drag.x, dy = e.clientY - drag.y;
      drag.x = e.clientX; drag.y = e.clientY; drag.moved += Math.abs(dx) + Math.abs(dy);
      if (!drag.engaged) {
        const ox = e.clientX - drag.sx, oy = e.clientY - drag.sy;
        if (drag.touch) {
          if (Math.hypot(ox, oy) < 10) return;           // touch slop (mouse: 3 px)
          // stacked layout (touch-action: pan-y): a vertical swipe is the page's, not ours
          if (el.style.touchAction === 'pan-y' && Math.abs(oy) > Math.abs(ox)) return;
        } else if (drag.moved < 3) return;
        drag.engaged = true;
        takeControl();   // only now: a move the browser cancels a moment later must not stop the autopilot
        dx = e.clientX - drag.sx; dy = e.clientY - drag.sy;   // include the slop: the grabbed point stays under the pointer
      }
      const g = cam.goal;
      if (drag.rot) {
        g.roll -= dx * 0.004;
        if (drag.tilt) { g.pitch = clamp(g.pitch + dy * 0.003, 0, 0.45); stage._lastTilt = PL.time.real; }
      } else {
        // glued drag: catch any zoom glide where it is, then move pose AND goal together (no spring lag)
        if (ZA.on || g.vh !== cam.p.vh) { ZA.on = false; g.vh = cam.p.vh; cam.v.vh = 0; g.tx = cam.p.tx; g.ty = cam.p.ty; }
        panBy(dx, dy); cam.p.tx = g.tx; cam.p.ty = g.ty; cam.v.tx = cam.v.ty = 0;
      }
    });
    const end = (e) => {
      if (!ptrs.has(e.pointerId)) return;
      ptrs.delete(e.pointerId);
      if (e.type === 'pointercancel') G.cancelled = true;
      if (ptrs.size < 2) pinch = null;
      if (ptrs.size === 1 && (!drag || !ptrs.has(drag.id))) {
        // one finger lifted from a pinch: keep panning with the other one, without a jump
        const [id, p] = ptrs.entries().next().value;
        startDrag(id, p.x, p.y, false, true, !stage.autopilot);
      }
      if (!ptrs.size) {
        drag = null; stage.pointer.down = false; el.classList.remove('dragging');
        // the browser took the gesture away (scroll / system gesture): not a decision to fly manually
        if (G.cancelled && G.took && !stage.autopilot) stage.setAutopilot(true);
        G.took = G.cancelled = false;
      }
    };
    el.addEventListener('pointerup', end); el.addEventListener('pointercancel', end);
    el.addEventListener('lostpointercapture', (e) => { if (ptrs.has(e.pointerId)) end({ pointerId: e.pointerId, type: 'pointercancel' }); });
    el.addEventListener('pointerleave', (e) => { if (e.pointerType === 'mouse' || !ptrs.size) stage.pointer.inside = false; });
    el.addEventListener('contextmenu', (e) => e.preventDefault());
    const WHEEL_TICK = 4.000244140625;   // macOS classic mouse-wheel tick (as detected by Mapbox GL)
    el.addEventListener('wheel', (e) => {
      e.preventDefault();
      if (Math.abs(e.deltaY) < 1e-6) return;   // sideways-only swipe: nothing to zoom, and keep the autopilot
      stage._lastInput = PL.time.real;
      takeControl();
      const [sx, sy] = toLocal(e.clientX, e.clientY);
      // normalise to pixels (Firefox reports lines / pages; a 3-line notch ≈ 100 px)
      let d = e.deltaY;
      if (e.deltaMode === 1) d *= 33; else if (e.deltaMode === 2) d *= stage.h;
      let step;
      // trackpad pinch: Chromium sends ctrl+wheel with deltaY = -100·ln(scale), so 0.01 tracks the fingers 1:1
      if (e.ctrlKey) step = d * 0.01;
      // classic mouse wheel on macOS: small 4·N ticks -> a fixed 1.30x per notch
      else if (e.deltaMode === 0 && Math.abs(d % WHEEL_TICK) < 1e-6) step = Math.sign(d) * 0.26 * Math.min(4, Math.abs(d) / WHEEL_TICK);
      // pixel scrolling (trackpad two-finger incl. momentum, 100 px mouse notches ≈ 1.30x)
      else step = d * 0.0026;
      zoomAt(sx, sy, Math.exp(clamp(step, -0.7, 0.7)), e.ctrlKey ? 28 : 18);
    }, { passive: false });
    // Safari (macOS) reports trackpad pinch as GestureEvents instead of ctrl+wheel; without this the
    // pinch would zoom the whole web page. e.scale is cumulative since gesturestart.
    let gScale = 1;
    el.addEventListener('gesturestart', (e) => { e.preventDefault(); gScale = e.scale || 1; takeControl(); }, { passive: false });
    el.addEventListener('gesturechange', (e) => {
      e.preventDefault();
      const s = e.scale || 1;
      if (s > 0 && gScale > 0) { const [sx, sy] = toLocal(e.clientX, e.clientY); zoomAt(sx, sy, gScale / s, 28); }
      gScale = s; stage._lastInput = PL.time.real;
    }, { passive: false });
    el.addEventListener('gestureend', (e) => { e.preventDefault(); gScale = 1; }, { passive: false });
    el.addEventListener('dblclick', () => stage.setAutopilot(true));
    window.addEventListener('wheel', (e) => { if (e.ctrlKey) e.preventDefault(); }, { passive: false });
    for (const t of ['gesturestart', 'gesturechange', 'gestureend']) document.addEventListener(t, (e) => e.preventDefault(), { passive: false });
  }

  /* ================================================================ context loss
     preventDefault() on 'webglcontextlost' promises the browser we restore: on
     'webglcontextrestored' every GL object is rebuilt (post, targets, then each module
     via restoreGL() or a clean re-init). If the core cannot be rebuilt the page reloads
     (all state is synthetic), at most once per 30 s. */
  function getExtensions(gl) {
    const f32 = !!gl.getExtension('EXT_color_buffer_float');
    const f16 = !!gl.getExtension('EXT_color_buffer_half_float');   // older iOS Safari exposes only this one
    stage.hdr = f32 || f16;
    gl.getExtension('EXT_float_blend');
    gl.getExtension('OES_texture_float_linear');
    stage.aniso = gl.getExtension('EXT_texture_filter_anisotropic');
    stage.anisoMax = stage.aniso ? gl.getParameter(stage.aniso.MAX_TEXTURE_MAX_ANISOTROPY_EXT) : 1;
    stage.maxTex = gl.getParameter(gl.MAX_TEXTURE_SIZE);
    stage.maxSamples = gl.getParameter(gl.MAX_SAMPLES) || 0;
    TQ.ext = gl.getExtension('EXT_disjoint_timer_query_webgl2');
    TQ.pool.length = 0; TQ.pending.length = 0; TQ.active = null; TQ.since = 0; TQ.lastT = -1e9;
  }
  /** run a module's init and remember its bus subscriptions (so a context restore can re-run it cleanly) */
  function initModule(m) {
    const bus = PL.bus, on0 = bus.on, subs = [];
    bus.on = function (type, fn) { const off = on0(type, fn); subs.push(off); return off; };
    m.ok = true;
    try { if (m.init) m.init(stage); } catch (e) { m.ok = false; PL.reportError('stage:' + m.name + ':init', e); }
    finally { bus.on = on0; m._subs = subs; }
  }
  function reloadOnce() {
    try { const k = 'pl-gl-reload', t = +sessionStorage.getItem(k) || 0; if (Date.now() - t < 30000) return; sessionStorage.setItem(k, String(Date.now())); } catch (e) { /* storage blocked: reload anyway */ }
    location.reload();
  }
  function onContextRestored() {
    const gl = stage.gl;
    try {
      stage.programs.length = 0;
      getExtensions(gl);
      RT = freshRT();             // old objects belong to the lost context: drop, don't delete
      buildPost();
      sizeDirty = true; renderDpr = 0;
      checkSize(0);
    } catch (e) { PL.reportError('stage:restore', e); reloadOnce(); return; }
    for (const m of stage.modules) {
      if (!m._bootOk || m.glFree) continue;
      if (typeof m.restoreGL === 'function') {
        try { m.restoreGL(stage); m.ok = true; } catch (e) { m.ok = false; PL.reportError('stage:' + m.name + ':restore', e); }
        continue;
      }
      if (m._subs) for (const off of m._subs) PL.safe('stage:' + m.name + ':unsub', off);
      initModule(m);
    }
    resetTrails();
    stage.lost = false;
    PL.bus.emit('glrestored', {});
  }
  function resetTrails() { stage._trailClear = true; for (const m of stage.modules) delete m.trailOk; }

  /* ================================================================ init + frame */
  stage.init = function () {
    const canvas = (stage.canvas = document.getElementById('stage'));
    stage.wrap = document.getElementById('stage-wrap');
    const gl = canvas.getContext('webgl2', { antialias: false, alpha: false, depth: false, stencil: false, premultipliedAlpha: false, preserveDrawingBuffer: false, powerPreference: 'high-performance' });
    if (!gl) {
      stage.wrap.insertAdjacentHTML('beforeend', '<div style="position:absolute;inset:0;display:grid;place-items:center;color:#777;font-size:10px;letter-spacing:.12em">WEBGL2 UNAVAILABLE — PANELS STILL LIVE</div>');
      return false;
    }
    stage.gl = gl;
    getExtensions(gl);
    // start on a sensible quality for the device
    // MED (1.5x, 4x MSAA) is the dashboard default: with 20 live panels sharing the GPU it holds 60 fps
    // on a base Apple M4 at 2x DPR, where HI drops to ~25 fps. Cinema mode upgrades to HI (main.js).
    stage.quality = 2;
    stage.qualityTarget = 2;
    buildPost();
    sizeDirty = true;
    checkSize(0);
    bindInput();
    watchSize();
    canvas.addEventListener('webglcontextlost', (e) => { e.preventDefault(); stage.lost = true; TQ.active = null; TQ.pending.length = 0; });
    canvas.addEventListener('webglcontextrestored', () => PL.safe('stage:restore', onContextRestored));
    // place camera on the first shot immediately (no fly-in from nowhere)
    lastPhase = curPhase(); TR.on = TR.pending = false;
    autopilotGoal(); Object.assign(cam.p, cam.goal);
    updateCamera(0);
    // modules
    stage.modules = PL.stageModules.slice().sort((a, b) => (a.order || 0) - (b.order || 0));
    for (const m of stage.modules) { initModule(m); m._bootOk = m.ok; }
    checkSize(0);                 // allocates the long-exposure buffer now if a module wants one
    stage.ready = true;
    return true;
  };

  /* ---------------------------------------------------------------- frame
     main.js schedules stage frames (skips them while the stage is scrolled away, throttles them
     under a modal and while paused + idle) and passes the time accumulated since the last call.
     Modules get exactly that: PL.time.dt / rdt are swapped to the passed values while they run,
     so module clocks stay correct at any cadence. */
  function withTime(dt, rdt, fn) {
    const T = PL.time, a = T.dt, b = T.rdt;
    T.dt = dt; T.rdt = rdt;
    try { fn(); } finally { T.dt = a; T.rdt = b; }
  }
  function updateModules(dt) {
    for (const m of stage.modules) {
      if (!m.ok || !m.update) continue;
      try { m.update(dt, PL.time.t, stage); } catch (e) { PL.reportError('stage:' + m.name + ':update', e); }
    }
  }
  function renderScene(rdt) {
    const gl = stage.gl;
    tqPoll();
    const t0 = performance.now();
    tqBegin();
    const trailOn = drawTrails(rdt);
    gl.bindFramebuffer(gl.FRAMEBUFFER, stage.useMS ? RT.msFbo : RT.scene.fbo);
    gl.viewport(0, 0, stage.pw, stage.ph);
    gl.clearColor(0.012, 0.012, 0.012, 1);
    gl.clear(gl.COLOR_BUFFER_BIT);
    for (const m of stage.modules) if (m.ok && m.draw) { try { m.draw(stage); } catch (e) { m.ok = false; PL.reportError('stage:' + m.name + ':draw', e); } }
    postProcess(trailOn);
    tqEnd();
    if (AQ.doProbe) {
      AQ.doProbe = false; AQ.probeT = PL.time.real;
      gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, PX);
      noteCost(performance.now() - t0, 0.35);
    }
  }
  stage.frame = function (dt, rdt) {
    if (!stage.ready || stage.lost) return;
    dt = Number.isFinite(dt) ? Math.max(0, dt) : 0;
    rdt = Number.isFinite(rdt) && rdt > 0 ? rdt : 1 / 60;
    checkSize(rdt);
    updateCamera(rdt);
    withTime(dt, rdt, () => { updateModules(dt); renderScene(rdt); });
    // quality decisions only while main.js runs the stage at full cadence (it throttles stage frames
    // while paused + idle and under a modal: those frames say nothing about headroom)
    const throttled = PL.time.paused || (PL.ui && typeof PL.ui.modal === 'function' && PL.ui.modal());
    if (!throttled) adaptQuality(rdt); else { AQ.good = 0; AQ.slow = 0; }
  };
})();
