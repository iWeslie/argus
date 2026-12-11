/* =====================================================================
   ARGUS — panel: ADVECTION / PARTICLE SOLVER
   A real little particle solver drawn into a float luminance buffer
   (exponential decay = short fading trails, additive = dense areas glow).
   Velocity = mean drift + curl-noise stream function + point vortices
   (one per BUILD agent, strength follows its work) + transient vortices
   injected by 'land' events at the paper's position + a compressible
   source/sink part. Three solver stages cycle every ~4 s (or click):
     ADVECT   particles advect through u (the compressible part clumps them)
     PROJECT  density -> pressure on a coarse grid (shaded), particles are
              pushed down -grad p until the field is divergence-free again
     RESOLVE  particles relax onto a staggered lattice (resolution step)
   meta: n · adaptive dt · CFL, all measured from the live state.
   Expanded: more tracers, quiver overlay, axes, metric sparklines, vortex list
   (side column; portrait overlays put it under the field and the stage tabs).
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const { clamp, lerp, TAU } = PL;

  const MODES = ['ADVECT', 'PROJECT', 'RESOLVE'];
  const MODE_INFO = [
    'semi-Lagrangian transport of passive tracers through u(x, t)',
    'pressure projection: solve ∇²p = ∇·u*, subtract ∇p',
    'resolution step: relax tracers onto the reference lattice',
  ];
  const MODE_DUR = 4.2;
  const PINK = [233, 165, 176];

  const S = {
    api: null, cv: null, ctx: null, root: null, tabs: [],
    mode: 0, modeT: -0, hold: -0, auto: true,
    n: 0, x: null, y: null, ox: null, oy: null, vx: null, vy: null, wgt: null, tx: null, ty: null, life: null,
    A: 3, fw: 1, fh: 1, side: 0, tabH: 13,
    bw: 1, bh: 1, sc: 1, L: null, P: null, img: null, u32: null, off: null, octx: null, cell: null,
    gx: 24, gy: 8, dens: null, pres: null, shade: null, shadeAmt: -0,
    vort: [], tvort: [], t: -0, dt: 0.016, cfl: 0.4, umax: -0, iter: 0, resid: -0, ke: -0, ens: -0,
    lastReal: -0, metaAcc: 1.5, meta: '', bg: 16, lut: null,
    hist: null, buildV: [],
    // fields assigned later, declared here so the state object keeps one shape
    k: null, jump: null, gpx: null, gpy: null, shc: null, shctx: null, shImg: null, shU32: null,
    vgX: 8, vgY: 8, vgU: null, vgV: null, useGrid: false, presOk: false, latRows: 0, latCols: 0,
    portrait: false, below: 0, gapT: 0, fy: 0, frameDt: -0, pinkAge: -0, presRef: -0, gradRef: -0, histAcc: -0,
    tabWrap: null, setMeta: null, _drawnPaused: false, barQ: -1,
  };

  /* ------------------------------------------------------------ field */
  // stream-function modes (curl noise): u = dψ/dy, v = -dψ/dx  -> exactly divergence-free
  const R0 = PL.mulberry32(4242);
  const MODES_PSI = [];
  for (let k = 0; k < 5; k++) {
    MODES_PSI.push({ m: 1 + Math.floor(R0() * 4), n: 1 + Math.floor(R0() * 3), w: (R0() - 0.5) * 0.9, p: R0() * TAU, a: (0.010 + 0.012 * R0()) / (1 + k * 0.35), sx: R0() < 0.5 ? 1 : -1 });
  }
  const SRC = [];
  for (let k = 0; k < 3; k++) SRC.push({ x0: R0(), y0: 0.2 + 0.6 * R0(), wx: 0.05 + 0.08 * R0(), wy: 0.07 + 0.1 * R0(), p: R0() * TAU, s: k === 1 ? 0.32 : -0.42, sig2: 0.018 + 0.012 * R0() });

  /* Allocation-free field evaluation. Everything that depends on t only (mode phases, vortex and
     source positions) goes into Float64Array tables once per step (prepField); the query point and
     the result travel through the scratch array Q, so no double crosses a call boundary in the
     per-tracer loops (a non-inlined call with double arguments / results boxes each one as a heap
     number: that was ~25 KB of garbage per frame). Same formulae as before. */
  const Q = new Float64Array(4);              // [x, y] in -> [u, v] out (Q[2], Q[3])
  const FP = new Float64Array(3);             // A, u0(t), v0(t)
  const NPSI = MODES_PSI.length;
  const PSI_KX = new Float64Array(NPSI), PSI_KY = new Float64Array(NPSI), PSI_PH = new Float64Array(NPSI), PSI_A = new Float64Array(NPSI);
  const VMAX = 64;
  const VX = new Float64Array(VMAX), VY = new Float64Array(VMAX), VG = new Float64Array(VMAX), VC2 = new Float64Array(VMAX);
  const SXs = new Float64Array(SRC.length), SYs = new Float64Array(SRC.length), SEs = new Float64Array(SRC.length), SGs = new Float64Array(SRC.length);
  let nV = 0, nSrc = 0;
  function prepField(t, compress) {
    const A = S.A;
    FP[0] = A; FP[1] = 0.11 + 0.05 * Math.sin(t * 0.13); FP[2] = 0.012 * Math.sin(t * 0.21);
    for (let k = 0; k < NPSI; k++) {
      const md = MODES_PSI[k];
      PSI_KX[k] = (TAU * md.m) / A * md.sx; PSI_KY[k] = TAU * md.n; PSI_PH[k] = md.w * t + md.p; PSI_A[k] = md.a;
    }
    const vs = S.vort;
    nV = 0;
    for (let k = 0; k < vs.length && nV < VMAX; k++) {
      const q = vs[k];
      if (Math.abs(q.g) < 1e-5) continue;
      VX[nV] = q.x; VY[nV] = q.y; VG[nV] = q.g; VC2[nV] = q.c2; nV++;
    }
    nSrc = 0;
    if (compress > 0) {
      for (let k = 0; k < SRC.length; k++) {
        const s = SRC[k];
        SXs[k] = (s.x0 * A + s.wx * A * Math.sin(t * 0.17 + s.p)) % A; SYs[k] = s.y0 + s.wy * Math.sin(t * 0.23 + s.p * 2);
        SEs[k] = s.s * compress; SGs[k] = s.sig2;
      }
      nSrc = SRC.length;
    }
  }
  /** u(Q[0], Q[1]) -> Q[2], Q[3] with the tables of the last prepField */
  function velQ() {
    const x = Q[0], y = Q[1], A = FP[0];
    let u = FP[1], v = FP[2];
    for (let k = 0; k < NPSI; k++) {
      const kx = PSI_KX[k], ky = PSI_KY[k];
      const c = PSI_A[k] * Math.cos(kx * x + ky * y + PSI_PH[k]);
      u += ky * c; v -= kx * c;
    }
    for (let k = 0; k < nV; k++) {
      let dx = x - VX[k], dy = y - VY[k];
      dx -= A * Math.round(dx / A); dy -= Math.round(dy);
      const r2 = dx * dx + dy * dy, c2 = VC2[k];
      const f = (VG[k] * 4 * r2) / ((r2 + c2) * (4 * r2 + c2)); // smoothed point vortex (no exp)
      u -= dy * f; v += dx * f;
    }
    for (let k = 0; k < nSrc; k++) {
      let dx = x - SXs[k], dy = y - SYs[k];
      dx -= A * Math.round(dx / A); dy -= Math.round(dy);
      const z = 1 + (dx * dx + dy * dy) / SGs[k];
      const e = SEs[k] / (z * z * z);
      u += dx * e * 4; v += dy * e * 4;
    }
    Q[2] = u; Q[3] = v;
  }

  /* sampled velocity grid: for the big expanded field it is far cheaper to evaluate u on a
     lattice once per frame and interpolate than to evaluate every tracer analytically */
  function buildVelGrid(t, compress) {
    const nx = S.vgX, ny = S.vgY, A = S.A, U = S.vgU, V = S.vgV;
    prepField(t, compress);
    for (let j = 0; j < ny; j++) {
      const y = j / ny;
      for (let i = 0; i < nx; i++) {
        Q[0] = (i / nx) * A; Q[1] = y;
        velQ();
        U[j * nx + i] = Q[2]; V[j * nx + i] = Q[3];
      }
    }
  }
  /** bilinear sample of the velocity grid at (Q[0], Q[1]) -> Q[2], Q[3] */
  function sampleVelQ() {
    const nx = S.vgX, ny = S.vgY, U = S.vgU, V = S.vgV;
    const fx = (Q[0] / S.A) * nx, fy = Q[1] * ny;
    let i0 = Math.floor(fx), j0 = Math.floor(fy);
    const tx = fx - i0, ty = fy - j0;
    i0 = ((i0 % nx) + nx) % nx; j0 = ((j0 % ny) + ny) % ny;
    const i1 = i0 + 1 === nx ? 0 : i0 + 1, j1 = j0 + 1 === ny ? 0 : j0 + 1;
    const a = j0 * nx + i0, b = j0 * nx + i1, c = j1 * nx + i0, d = j1 * nx + i1;
    const w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty), w01 = (1 - tx) * ty, w11 = tx * ty;
    Q[2] = U[a] * w00 + U[b] * w10 + U[c] * w01 + U[d] * w11;
    Q[3] = V[a] * w00 + V[b] * w10 + V[c] * w01 + V[d] * w11;
  }

  /* ------------------------------------------------------------ vortices (tied to the sim) */
  function updateVortices(dt, t) {
    const ags = PL.sim.agents;
    const A = S.A;
    // persistent vortices: one per build agent; strength follows that agent's work
    let k = 0;
    for (let i = 0; i < ags.length; i++) {
      const a = ags[i];
      if (a.role !== 'build') continue;
      if (S.buildV.length <= k) S.buildV.push({ x: (0.2 + 0.3 * k) * A, y: 0.3 + 0.2 * (k % 2), g: 0, c2: 0.012, ph: k * 2.1, sgn: k % 2 ? -1 : 1, src: -1 });
      const q = S.buildV[k];
      const work = a.state === 'working' ? 0.55 + 0.45 * Math.min(1, a.rate / 2000) : a.state === 'dispatch' ? 0.35 : 0.12;
      q.g = PL.damp(q.g, q.sgn * 0.014 * work, 1.2, dt);
      q.x = ((0.18 + 0.32 * k) * A + 0.18 * A * Math.sin(t * 0.07 + q.ph)) % A;
      q.y = 0.5 + 0.28 * Math.sin(t * 0.11 + q.ph * 1.7);
      q.src = a.paper;
      k++;
    }
    // transient vortices from 'land' events decay away
    for (let j = S.tvort.length - 1; j >= 0; j--) {
      const q = S.tvort[j];
      q.age += dt;
      q.g = q.g0 * Math.exp(-q.age / 2.4) * clamp(q.age / 0.25);
      q.x = (q.x + 0.1 * dt + A) % A;
      if (q.age > 9) S.tvort.splice(j, 1);
    }
    // S.vort = buildV ++ tvort, refilled in place (no fresh array per frame)
    const V = S.vort;
    let n = 0;
    for (let j = 0; j < S.buildV.length; j++) V[n++] = S.buildV[j];
    for (let j = 0; j < S.tvort.length; j++) V[n++] = S.tvort[j];
    if (V.length !== n) V.length = n;
  }
  function onLand(d) {
    if (!S.cv) return;
    const A = S.A;
    const role = d.role;
    const sgn = (d.paper + d.agent) % 2 ? 1 : -1;
    const g0 = sgn * (role === 'build' ? 0.016 : role === 'review' ? 0.011 : 0.008);
    S.tvort.push({ x: ((d.paper + 0.5) / 64) * A, y: 0.18 + 0.64 * PL.fract(d.paper * 0.618 + d.agent * 0.27), g: -0, g0, c2: 0.006, age: -0, role, paper: d.paper });
    if (S.tvort.length > 8) S.tvort.shift();
  }

  /* ------------------------------------------------------------ particles */
  function seedParticles(n) {
    const r = PL.mulberry32(1536 + n);
    const A = S.A;
    const old = S.n ? { x: S.x, y: S.y } : null;
    S.n = n;
    S.x = new Float32Array(n); S.y = new Float32Array(n); S.ox = new Float32Array(n); S.oy = new Float32Array(n);
    S.vx = new Float32Array(n); S.vy = new Float32Array(n); S.tx = new Float32Array(n); S.ty = new Float32Array(n);
    S.wgt = new Float32Array(n); S.life = new Float32Array(n); S.k = new Float32Array(n);
    for (let i = 0; i < n; i++) {
      if (old && i < old.x.length) { S.x[i] = old.x[i] % A; S.y[i] = old.y[i]; }
      else { S.x[i] = r() * A; S.y[i] = r(); }
      S.ox[i] = S.x[i]; S.oy[i] = S.y[i];
      const q = r();
      // mostly faint grey tracers, a handful of bright marker particles
      S.wgt[i] = q < 0.035 ? 2.4 : q < 0.17 ? 0.85 : 0.26 + 0.16 * r();
      S.life[i] = 4 + r() * 18;
      S.k[i] = 0.7 + 0.6 * r();
    }
    if (S.mode === 2) assignLattice();
  }
  function assignLattice() {
    const n = S.n, A = S.A;
    // staggered lattice with ~n sites that fills the field's aspect
    const rows = Math.max(2, Math.round(Math.sqrt(n / A)));
    const cols = Math.ceil(n / rows);
    const idx = new Array(n);
    for (let i = 0; i < n; i++) idx[i] = i;
    idx.sort((a, b) => S.y[a] - S.y[b]);
    for (let r = 0; r < rows; r++) {
      const chunk = idx.slice(r * cols, Math.min(n, (r + 1) * cols));
      if (!chunk.length) break;
      chunk.sort((a, b) => S.x[a] - S.x[b]);
      const m = chunk.length;
      const stag = (r % 2) * 0.5;
      for (let c = 0; c < m; c++) {
        const i = chunk[c];
        S.tx[i] = ((c + 0.25 + stag * 0.5 + (cols - m) * 0.5) / cols) * A;
        S.ty[i] = (r + 0.5) / rows;
      }
    }
    S.latRows = rows; S.latCols = cols;
  }

  /* ------------------------------------------------------------ density / pressure (PROJECT) */
  function computePressure() {
    const gx = S.gx, gy = S.gy, n = S.n;
    const d = S.dens; d.fill(0);
    const A = S.A, X = S.x, Y = S.y;
    // cloud-in-cell deposit (bilinear to the 4 nearest cell centres, periodic): a smooth density
    for (let i = 0; i < n; i++) {
      const fx = (X[i] / A) * gx - 0.5, fy = Y[i] * gy - 0.5;
      let i0 = Math.floor(fx), j0 = Math.floor(fy);
      const tx = fx - i0, ty = fy - j0;
      const i1 = i0 + 1 >= gx ? 0 : i0 + 1, j1 = j0 + 1 >= gy ? 0 : j0 + 1;
      if (i0 < 0) i0 = gx - 1; if (j0 < 0) j0 = gy - 1;
      d[j0 * gx + i0] += (1 - tx) * (1 - ty); d[j0 * gx + i1] += tx * (1 - ty);
      d[j1 * gx + i0] += (1 - tx) * ty; d[j1 * gx + i1] += tx * ty;
    }
    const rho0 = n / (gx * gy);
    const p = S.pres;
    let rs = 0;
    for (let j = 0; j < gy; j++) for (let i = 0; i < gx; i++) {
      // 3x3 smoothing (periodic) -> pressure ~ density excess
      let s = 0, wsum = 0;
      for (let b = -1; b <= 1; b++) for (let a = -1; a <= 1; a++) {
        const w = a === 0 && b === 0 ? 4 : a === 0 || b === 0 ? 2 : 1;
        s += w * d[((j + b + gy) % gy) * gx + ((i + a + gx) % gx)]; wsum += w;
      }
      const v = s / wsum / rho0 - 1;
      p[j * gx + i] = v; rs += v * v;
    }
    S.resid = Math.sqrt(rs / (gx * gy));
    // ∇p at the cell centres by central differences; sampled bilinearly below, so the
    // correction is continuous (no particle pile-up along cell edges)
    const GX = S.gpx, GY = S.gpy;
    const sx = gx / (2 * A), sy = gy / 2;
    for (let j = 0; j < gy; j++) {
      const jm = (j - 1 + gy) % gy, jp = (j + 1) % gy;
      for (let i = 0; i < gx; i++) {
        const im = (i - 1 + gx) % gx, ip = (i + 1) % gx;
        GX[j * gx + i] = (p[j * gx + ip] - p[j * gx + im]) * sx;
        GY[j * gx + i] = (p[jp * gx + i] - p[jm * gx + i]) * sy;
      }
    }
  }
  /** ∇p (bilinear over the cell-centred central differences) at (Q[0], Q[1]) -> Q[2], Q[3] */
  function gradPQ() {
    const gx = S.gx, gy = S.gy;
    const fx = (Q[0] / S.A) * gx - 0.5, fy = Q[1] * gy - 0.5;
    let i0 = Math.floor(fx), j0 = Math.floor(fy);
    const tx = fx - i0, ty = fy - j0;
    i0 = ((i0 % gx) + gx) % gx; j0 = ((j0 % gy) + gy) % gy;
    const i1 = i0 + 1 >= gx ? 0 : i0 + 1, j1 = j0 + 1 >= gy ? 0 : j0 + 1;
    const a = j0 * gx + i0, b = j0 * gx + i1, c = j1 * gx + i0, e = j1 * gx + i1;
    const w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty), w01 = (1 - tx) * ty, w11 = tx * ty;
    const GX = S.gpx, GY = S.gpy;
    Q[2] = GX[a] * w00 + GX[b] * w10 + GX[c] * w01 + GX[e] * w11;
    Q[3] = GY[a] * w00 + GY[b] * w10 + GY[c] * w01 + GY[e] * w11;
  }

  /* ------------------------------------------------------------ step */
  function step(h, fresh) {
    const n = S.n, A = S.A;
    const mode = S.mode;
    const ramp = clamp(S.modeT / 1.5);
    const compress = mode === 0 ? ramp * 1.15 : 0;
    const flowAmt = mode === 0 ? 1 : mode === 1 ? 0.4 : 0;
    const kpF = 0.6 + 0.4 * ramp;
    const X = S.x, Y = S.y, VXa = S.vx, VYa = S.vy, TX = S.tx, TY = S.ty, KK = S.k;
    const useGrid = S.useGrid;
    let umax = 0, ke = 0;
    // the pressure field is rebuilt once per panel frame (first substep): particles move a
    // fraction of a cell between substeps, so re-depositing every substep only multiplied the cost
    if (mode === 1 && (fresh || !S.presOk)) { computePressure(); S.presOk = true; }
    if (flowAmt > 0 && !useGrid) prepField(S.t, compress);
    for (let i = 0; i < n; i++) {
      let x = X[i], y = Y[i];
      let u = 0, v = 0;
      if (flowAmt > 0) {
        Q[0] = x; Q[1] = y;
        if (useGrid) sampleVelQ(); else velQ();
        u = Q[2] * flowAmt; v = Q[3] * flowAmt;
      }
      if (mode === 1) {
        Q[0] = x; Q[1] = y;
        gradPQ();
        const kp = 0.011 * KK[i] * kpF;
        u -= Q[2] * kp; v -= Q[3] * kp;
      }
      if (mode === 2) {
        // critically damped spring to the lattice site (shortest periodic path)
        let dx = TX[i] - x; dx -= A * Math.round(dx / A);
        const dy = TY[i] - y;
        const k = 9 * KK[i], c = 2 * Math.sqrt(k);
        const vx = VXa[i] + (k * dx - c * VXa[i]) * h, vy = VYa[i] + (k * dy - c * VYa[i]) * h;
        VXa[i] = vx; VYa[i] = vy;
        u = VXa[i]; v = VYa[i];
      } else {
        VXa[i] = u; VYa[i] = v;
      }
      x += u * h; y += v * h;
      if (x < 0) x += A; else if (x >= A) x -= A;
      if (y < 0) y += 1; else if (y >= 1) y -= 1;
      X[i] = x; Y[i] = y;
      const sp = u * u + v * v;
      ke += sp;
      if (sp > umax) umax = sp;
    }
    S.umax = Math.sqrt(umax);
    S.ke = 0.5 * ke / n;
    if (mode === 1) S.iter++;
  }
  function respawn() {
    // keep the tracer density even: a few particles per second re-enter at random spots (ADVECT only)
    if (S.mode !== 0) return;
    const A = S.A, n = S.n, life = S.life, X = S.x, Y = S.y, OX = S.ox, OY = S.oy, J = S.jump, fdt = S.frameDt;
    for (let i = 0; i < n; i++) {
      life[i] -= fdt;
      if (life[i] < 0) {
        life[i] = 6 + Math.random() * 16;
        X[i] = OX[i] = Math.random() * A; Y[i] = OY[i] = Math.random();
        J[i] = 1;
      }
    }
  }

  /* ------------------------------------------------------------ buffers */
  function rebuild() {
    const { cv, api } = S;
    const ex = api.expanded;
    S.tabH = ex ? 24 : clamp(Math.round(cv.h * 0.12), 11, 16);
    // portrait overlay (phone / tall): metrics + vortex list go under the field instead of beside it
    S.portrait = ex && (cv.w < 560 || cv.w / cv.h < 0.8);
    S.side = ex && !S.portrait ? clamp(Math.round(cv.w * 0.2), 200, 280) : 0;
    S.below = S.portrait ? Math.round(clamp(cv.h * 0.44, 250, 420)) : 0;
    const gap = ex ? 12 : Math.max(5, Math.round(cv.h * 0.06));
    S.gapT = gap;
    S.fw = Math.max(10, cv.w - (S.side ? S.side + 18 : 0));
    S.fh = Math.max(10, cv.h - S.tabH - gap - (ex ? 16 : 0) - S.below);
    S.fy = 0;
    const oldA = S.A;
    S.A = S.fw / S.fh;
    // buffer resolution: device px, capped
    const maxPix = ex ? 7.5e5 : 6e5;
    S.sc = Math.min(cv.dpr, Math.sqrt(maxPix / (S.fw * S.fh)));
    S.bw = Math.max(4, Math.round(S.fw * S.sc));
    S.bh = Math.max(4, Math.round(S.fh * S.sc));
    S.L = new Float32Array(S.bw * S.bh);
    S.P = new Float32Array(S.bw * S.bh);
    S.off = document.createElement('canvas');
    S.off.width = S.bw; S.off.height = S.bh;
    S.octx = S.off.getContext('2d');
    S.img = S.octx.createImageData(S.bw, S.bh);
    S.u32 = new Uint32Array(S.img.data.buffer);
    // coarse pressure grid ~9 css px cells
    S.gx = clamp(Math.round(S.fw / (ex ? 22 : 10)), 8, 72);
    S.gy = clamp(Math.round(S.fh / (ex ? 22 : 10)), 4, 40);
    S.dens = new Float32Array(S.gx * S.gy); S.pres = new Float32Array(S.gx * S.gy); S.shade = new Float32Array(S.gx * S.gy);
    S.gpx = new Float32Array(S.gx * S.gy); S.gpy = new Float32Array(S.gx * S.gy);
    S.shc = document.createElement('canvas');
    S.shc.width = S.gx; S.shc.height = S.gy;
    S.shctx = S.shc.getContext('2d');
    S.shImg = S.shctx.createImageData(S.gx, S.gy);
    S.shU32 = new Uint32Array(S.shImg.data.buffer);
    // tone curve
    S.lut = new Float32Array(1024);
    for (let k = 0; k < 1024; k++) S.lut[k] = 1 - Math.exp(-(k / 256) * 1.35);
    const n = ex ? clamp(Math.round((S.fw * S.fh) / 140 / 256) * 256, 2048, 6144) : 1536;
    S.vgY = ex ? 48 : 24; S.vgX = Math.max(8, Math.round(S.vgY * S.A));
    S.vgU = new Float32Array(S.vgX * S.vgY); S.vgV = new Float32Array(S.vgX * S.vgY);
    S.useGrid = n > S.vgX * S.vgY * 0.75;
    if (n !== S.n || Math.abs(oldA - S.A) > 1e-3) {
      // rescale existing positions to the new aspect so the flow doesn't jump
      if (S.n) for (let i = 0; i < S.n; i++) S.x[i] *= S.A / oldA;
      seedParticles(n);
    }
    S.jump = new Uint8Array(S.n).fill(1);
    layoutTabs();
  }

  /* ------------------------------------------------------------ render */
  /* RESOLVE: x of the resampling sweep that crosses the settled lattice (field units), -1 when idle */
  function scanX() {
    if (S.mode !== 2 || S.modeT <= 1.2) return -1;
    const A = S.A, span = MODE_DUR - 1.4;
    return (((S.modeT - 1.2) % span) / span) * A * 1.1 - A * 0.05;
  }
  function splat() {
    // the per-tracer loop takes everything as arguments (typed arrays + numbers): no state-object
    // property loads inside it, so its optimised code does not depend on the panel object's shape
    splatCore(S.x, S.y, S.ox, S.oy, S.jump, S.wgt, S.shade, S.L, S.P, S.n, S.bw, S.bh, S.A, S.gx, S.gy,
      S.shadeAmt, S.mode === 1, scanX(), S.mode === 2 ? 0.5 : 0.9);
  }
  function splatCore(X, Y, OX, OY, J, WG, SH, Lb, Pb, n, bw, bh, A, gx, gy, shadeAmt, pinkMode, scan, headK) {
    // head emphasis (headK): strong in ADVECT/PROJECT (dots), lighter once tracers sit on the lattice
    const sx = bw / A, sy = bh;
    for (let i = 0; i < n; i++) {
      const xi = X[i], yi = Y[i];
      const x1 = xi * sx, y1 = yi * sy;
      let x0 = OX[i] * sx, y0 = OY[i] * sy;
      OX[i] = xi; OY[i] = yi;
      if (J[i]) { J[i] = 0; x0 = x1; y0 = y1; }
      const dx = x1 - x0, dy = y1 - y0;
      const len = Math.sqrt(dx * dx + dy * dy);
      if (len > bw * 0.3) { x0 = x1; y0 = y1; } // wrapped
      const steps = Math.min(24, Math.max(1, Math.ceil(len)));
      let w0 = WG[i] * 0.9;
      if (scan >= 0) {
        // RESOLVE: a resampling sweep crosses the settled lattice
        // bright at the sweep front, a short afterglow behind it
        const d = (xi - scan) / (A * 0.026);
        w0 *= 1 + 3.2 * Math.exp(-d * d) + (d < 0 ? 0.9 * Math.exp(d / 4) : 0);
      }
      const w = w0 / Math.sqrt(steps), wh = w0 * 0.5 * headK;
      let pk = 0;
      if (pinkMode) {
        const ci = Math.min(gx - 1, Math.floor((xi / A) * gx)) + Math.min(gy - 1, Math.floor(yi * gy)) * gx;
        const pc = Math.abs(SH[ci]) * 1.1 - 0.3;
        pk = (pc < 0 ? 0 : pc > 1 ? 1 : pc) * shadeAmt;
      }
      for (let s = 1; s <= steps; s++) {
        const f = s / steps;
        const px = x0 + dx * f, py = y0 + dy * f;
        const ix = px | 0, iy = py | 0;
        if (ix < 0 || iy < 0 || ix >= bw - 1 || iy >= bh - 1) continue;
        const fx = px - ix, fy = py - iy;
        // tail -> head ramp, plus a solid head so every tracer reads as a dot with a short tail
        const ww = s === steps ? w * 0.85 + wh : w * (0.25 + 0.6 * f);
        const o = iy * bw + ix;
        const a00 = (1 - fx) * (1 - fy) * ww, a10 = fx * (1 - fy) * ww, a01 = (1 - fx) * fy * ww, a11 = fx * fy * ww;
        Lb[o] += a00; Lb[o + 1] += a10; Lb[o + bw] += a01; Lb[o + bw + 1] += a11;
        if (pk > 0) { Pb[o] += a00 * pk; Pb[o + 1] += a10 * pk; Pb[o + bw] += a01 * pk; Pb[o + bw + 1] += a11 * pk; }
      }
    }
  }
  /* the per-pixel loops live in small functions that only take typed arrays and numbers, so they
     optimise once and stay optimised whatever the panel state object does */
  function resolveGrey(Lb, u32, lut, N, dec) {
    for (let i = 0; i < N; i++) {
      const l = (Lb[i] *= dec);
      u32[i] = l < 0.003 ? 0 : (((lut[l < 3.99 ? (l * 256) | 0 : 1023] * 255) | 0) << 24) | 0xffffff;
    }
  }
  function resolvePink(Lb, Pb, u32, lut, N, dec, decP) {
    const pr = PINK[0], pg = PINK[1], pb = PINK[2];
    for (let i = 0; i < N; i++) {
      const l = (Lb[i] *= dec);
      const p = (Pb[i] *= decP);
      if (l < 0.003) { u32[i] = 0; continue; }
      const k = lut[Math.min(1023, (l * 256) | 0)];
      let r = 255, g = 255, b = 255;
      if (p > 0.002) {
        const q = Math.min(1, p / (l + 0.02));
        r = 255 + (pr - 255) * q; g = 255 + (pg - 255) * q; b = 255 + (pb - 255) * q;
      }
      u32[i] = (((k * 255) | 0) << 24) | ((b | 0) << 16) | ((g | 0) << 8) | (r | 0);
    }
  }
  function resolveBuffer(dt) {
    // float luminance (+ pink share) -> straight-alpha RGBA particle layer
    const N = S.bw * S.bh;
    const tau = S.mode === 2 ? 0.06 : 0.075;
    const dec = Math.exp(-dt / tau), decP = Math.exp(-dt / (tau * 1.4));
    if (S.mode !== 1 && S.pinkAge > 2) resolveGrey(S.L, S.u32, S.lut, N, dec);
    else {
      if (S.mode !== 1 && S.pinkAge > 1.9) S.P.fill(0);
      resolvePink(S.L, S.P, S.u32, S.lut, N, dec, decP);
    }
    S.octx.putImageData(S.img, 0, 0);
  }
  function updateShade(dt) {
    const want = S.mode === 1 ? 1 : 0;
    S.shadeAmt = PL.damp(S.shadeAmt, want, want ? 5 : 3, dt);
    if (S.shadeAmt < 0.005) return;
    const P = S.pres, sh = S.shade, nsh = sh.length;
    if (S.mode === 1) {
      // normalise by the RMS captured as the stage begins, so the shading visibly relaxes as the solve converges
      if (S.modeT < 0.6) S.presRef = Math.max(S.presRef || 0, S.resid);
      const inv = 1 / Math.max(0.05, (S.presRef || S.resid) * 1.6);
      const e = Math.exp(-8 * dt);   // PL.damp(cur, target, 8, dt), inlined
      for (let k = 0; k < nsh; k++) {
        let tg = P[k] * inv; tg = tg < -1 ? -1 : tg > 1.6 ? 1.6 : tg;
        sh[k] = tg + (sh[k] - tg) * e;
      }
    }
    // pressure -> tiny RGBA texture (one texel per cell), drawn scaled with bilinear filtering
    const u = S.shU32;
    for (let k = 0; k < nsh; k++) {
      const v = sh[k];
      u[k] = v >= 0
        ? ((Math.min(46, v * 30) | 0) << 24) | 0x00ffffff
        : ((Math.min(120, -v * 120) | 0) << 24);
    }
    S.shctx.putImageData(S.shImg, 0, 0);
  }
  function drawField() {
    const ctx = S.ctx, fw = S.fw, fh = S.fh;
    const sa = S.shadeAmt;
    if (sa > 0.005) {
      ctx.save();
      ctx.globalAlpha = sa;
      ctx.imageSmoothingEnabled = true;
      ctx.drawImage(S.shc, 0, 0, fw, fh);
      // the pressure grid itself: hairlines on cell boundaries
      ctx.beginPath();
      for (let i = 1; i < S.gx; i++) { const x = Math.round((i / S.gx) * fw) + 0.5; ctx.moveTo(x, 0); ctx.lineTo(x, fh); }
      for (let j = 1; j < S.gy; j++) { const y = Math.round((j / S.gy) * fh) + 0.5; ctx.moveTo(0, y); ctx.lineTo(fw, y); }
      ctx.strokeStyle = 'rgba(255,255,255,0.045)';
      ctx.lineWidth = 1;
      ctx.stroke();
      ctx.restore();
    }
    ctx.imageSmoothingEnabled = S.sc < S.cv.dpr * 0.98;
    ctx.drawImage(S.off, 0, 0, fw, fh);
  }

  function drawOverlay() {
    const { ctx, api } = S;
    const ex = api.expanded;
    const fw = S.fw, fh = S.fh;
    // RESOLVE: the resampling sweep as a hairline
    const sc = scanX();
    if (sc >= 0 && sc <= S.A) {
      const px = Math.round((sc / S.A) * fw) + 0.5;
      const g = ctx.createLinearGradient(0, 0, 0, fh);
      g.addColorStop(0, 'rgba(255,255,255,0)'); g.addColorStop(0.5, 'rgba(255,255,255,0.22)'); g.addColorStop(1, 'rgba(255,255,255,0)');
      ctx.fillStyle = g;
      ctx.fillRect(px - 0.5, 0, 1, fh);
      if (ex) {
        ctx.font = PL.font(8, 400); ctx.fillStyle = 'rgba(255,255,255,0.45)';
        ctx.fillText(`resample x=${(sc / S.A).toFixed(2)}`, px + 5, 12);
      }
    }
    // expanded: quiver, axes, frame
    if (ex) {
      ctx.strokeStyle = 'rgba(255,255,255,0.07)';
      ctx.lineWidth = 1;
      ctx.strokeRect(0.5, 0.5, fw - 1, fh - 1);
      if (S.shadeAmt > 0.05) {
        // projection correction -grad p on a sparse lattice of pressure cells (what PROJECT subtracts).
        // Lengths use the scale captured when the stage began, so arrows shrink as the solve converges.
        const gxs = S.gx, gys = S.gy, cell = fw / gxs;
        const arr = [];
        let ms = 0, cnt = 0;
        for (let j = 1; j < gys; j += 2) for (let i = 1; i < gxs; i += 2) {
          Q[0] = ((i + 0.5) / gxs) * S.A; Q[1] = (j + 0.5) / gys;
          gradPQ();
          const gxp = -Q[2], gyp = -Q[3];
          const m = Math.hypot(gxp, gyp);
          ms += m * m; cnt++;
          arr.push(i, j, gxp, gyp, m);
        }
        const rms = Math.sqrt(ms / Math.max(1, cnt));
        if (S.mode === 1 && S.modeT < 0.5) S.gradRef = Math.max(S.gradRef || 0, rms);
        const ref = Math.max(1e-6, S.gradRef || rms);
        ctx.beginPath();
        for (let k = 0; k < arr.length; k += 5) {
          const m = arr[k + 4];
          if (m < ref * 0.3) continue;
          const L = cell * 1.25 * Math.pow(Math.min(1.6, m / ref), 0.75);
          const ux = arr[k + 2] / m, uy = arr[k + 3] / m;
          const px = ((arr[k] + 0.5) / gxs) * fw, py = ((arr[k + 1] + 0.5) / gys) * fh;
          const ex2 = px + ux * L * 0.5, ey = py + uy * L * 0.5;
          ctx.moveTo(px - ux * L * 0.5, py - uy * L * 0.5); ctx.lineTo(ex2, ey);
          ctx.moveTo(ex2 - ux * 3 - uy * 2, ey - uy * 3 + ux * 2); ctx.lineTo(ex2, ey); ctx.lineTo(ex2 - ux * 3 + uy * 2, ey - uy * 3 - ux * 2);
        }
        ctx.strokeStyle = `rgba(233,165,176,${(0.42 * S.shadeAmt).toFixed(3)})`;
        ctx.lineWidth = 1;
        ctx.stroke();
      }
      // vortex markers
      for (const q of S.vort) {
        if (Math.abs(q.g) < 0.0015 || S.mode === 2) continue;
        const px = (q.x / S.A) * fw, py = q.y * fh;
        const r = 4 + Math.min(10, Math.abs(q.g) * 600);
        ctx.beginPath(); ctx.arc(px, py, r, 0, TAU);
        ctx.strokeStyle = q.role === 'review' ? PL.rgba(PL.C.pink, 0.5) : 'rgba(255,255,255,0.28)';
        ctx.stroke();
        ctx.fillStyle = 'rgba(255,255,255,0.5)';
        ctx.font = PL.font(8, 400);
        ctx.fillText((q.g > 0 ? '+' : '−') + 'Γ', px + r + 3, py + 3);
      }
      // axes
      ctx.font = PL.font(8, 400);
      ctx.fillStyle = 'rgba(255,255,255,0.3)';
      const yt = fh + 11;
      for (let k = 0; k <= 8; k++) {
        const px = (k / 8) * fw;
        ctx.fillRect(Math.round(px) - (k === 8 ? 1 : 0), fh, 1, 3);
        ctx.textAlign = k === 0 ? 'left' : k === 8 ? 'right' : 'center';
        ctx.fillText(((k / 8) * S.A).toFixed(2), px, yt);
      }
      ctx.textAlign = 'left';
    }
  }

  /* expanded side column: metrics + sparklines + vortex list */
  function drawSide() {
    const { ctx, cv } = S;
    // landscape: a column at the right; portrait: a block under the field + tabs, metrics in 2 columns
    const P = S.portrait;
    const x0 = P ? 0 : cv.w - S.side, w = P ? cv.w : S.side;
    const sim = PL.sim;
    const setLS = (v) => { if ('letterSpacing' in ctx) ctx.letterSpacing = v; };
    let y = P ? Math.round(S.fh + 16 + S.gapT + S.tabH + 12) : 4;
    ctx.font = PL.font(8, 500); setLS('0.1em'); ctx.fillStyle = 'rgba(255,255,255,0.4)';
    ctx.fillText('SOLVER STAGE', x0, y + 8); setLS('0px');
    ctx.font = PL.font(16, 700); ctx.fillStyle = '#f2f2f2';
    ctx.fillText(MODES[S.mode], x0, y + 30);
    ctx.font = PL.font(9, 400); ctx.fillStyle = 'rgba(255,255,255,0.45)';
    if (P) { ctx.fillText(MODE_INFO[S.mode].length * 5.5 < w - 110 ? MODE_INFO[S.mode] : '', x0 + 110, y + 30); y += 44; }
    else { wrapText(MODE_INFO[S.mode], x0, y + 46, w, 12); y += 78; }
    const H = S.hist;
    const rows = [
      ['KINETIC ENERGY', H.ke, (v) => v.toExponential(2)],
      ['MAX |u|', H.umax, (v) => v.toFixed(3)],
      ['CFL', H.cfl, (v) => v.toFixed(2)],
      ['|∇·u| RESIDUAL', H.res, (v) => v.toExponential(2)],
      ['ENSTROPHY', H.ens, (v) => v.toExponential(2)],
    ];
    const colW = P ? (w - 16) / 2 : w;
    rows.forEach(([lab, ser, fmt], k) => {
      const mx0 = P ? x0 + (k % 2) * (colW + 16) : x0;
      const my = P ? y + Math.floor(k / 2) * 44 : y + k * 44;
      ctx.font = PL.font(8, 500); setLS('0.08em'); ctx.fillStyle = 'rgba(255,255,255,0.4)';
      ctx.fillText(lab, mx0, my + 8); setLS('0px');
      ctx.font = PL.font(10, 500); ctx.fillStyle = '#e6e6e6'; ctx.textAlign = 'right';
      ctx.fillText(fmt(ser.last()), mx0 + colW, my + 8); ctx.textAlign = 'left';
      // sparkline
      let mn = Infinity, mx = -Infinity;
      for (let k2 = 0; k2 < ser.n; k2++) { const v = ser.get(k2); if (v < mn) mn = v; if (v > mx) mx = v; }
      if (mx - mn < 1e-9) { mx = mn + 1e-9; }
      ctx.beginPath();
      for (let k2 = 0; k2 < ser.n; k2++) {
        const px = mx0 + (k2 / (ser.n - 1)) * colW, py = my + 30 - ((ser.get(k2) - mn) / (mx - mn)) * 16;
        k2 ? ctx.lineTo(px, py) : ctx.moveTo(px, py);
      }
      ctx.strokeStyle = 'rgba(255,255,255,0.55)'; ctx.lineWidth = 1; ctx.stroke();
      ctx.fillStyle = 'rgba(255,255,255,0.08)'; ctx.fillRect(mx0, my + 31, colW, 1);
    });
    y += (P ? Math.ceil(rows.length / 2) : rows.length) * 44;
    // vortex table
    ctx.font = PL.font(8, 500); setLS('0.08em'); ctx.fillStyle = 'rgba(255,255,255,0.4)';
    ctx.fillText('VORTICES · SOURCE', x0, y + 8); setLS('0px');
    y += 20;
    ctx.font = PL.font(9, 400);
    const list = S.vort.filter((q) => Math.abs(q.g) > 0.0008).slice(P ? -6 : -9);
    for (const q of list) {
      if (y > cv.h - (P ? 6 : 30)) break;
      const src = q.paper != null ? q.paper : q.src;
      ctx.fillStyle = q.age != null ? 'rgba(255,255,255,0.75)' : 'rgba(255,255,255,0.5)';
      ctx.fillText(`Γ ${q.g >= 0 ? '+' : '−'}${Math.abs(q.g * 1000).toFixed(1)}e-3`, x0, y);
      ctx.fillStyle = 'rgba(255,255,255,0.35)';
      ctx.fillText(`(${(q.x / S.A).toFixed(2)}, ${q.y.toFixed(2)})`, x0 + 96, y);
      ctx.fillStyle = q.role === 'review' ? PL.C.pink : 'rgba(255,255,255,0.55)';
      ctx.textAlign = 'right';
      ctx.fillText(src >= 0 ? sim.papers[src].id + (q.age != null ? ' ' + (q.role || '') : ' build') : '—', x0 + w, y);
      ctx.textAlign = 'left';
      y += 14;
    }
  }
  function wrapText(s, x, y, w, lh) {
    const { ctx } = S;
    const words = s.split(' ');
    let line = '';
    for (const wd of words) {
      const t = line ? line + ' ' + wd : wd;
      if (ctx.measureText(t).width > w && line) { ctx.fillText(line, x, y); y += lh; line = wd; } else line = t;
    }
    if (line) ctx.fillText(line, x, y);
  }

  /* ------------------------------------------------------------ tabs (DOM) */
  function injectCSS() {
    if (document.getElementById('css-solver')) return;
    const st = document.createElement('style');
    st.id = 'css-solver';
    st.textContent = `
[data-panel="solver"] .sv-tabs{position:absolute;left:0;bottom:0;display:flex;gap:6px;z-index:2}
[data-panel="solver"] .sv-tabs button{position:relative;flex:1 1 0;min-width:0;margin:0;border:0;padding:0 0 0 5px;background:#171717;color:#5d5d5d;
  font:500 7px/1 var(--font);letter-spacing:.1em;text-align:left;cursor:pointer;overflow:hidden;white-space:nowrap;transition:background .25s,color .25s}
[data-panel="solver"] .sv-tabs button:hover{color:#9c9c9c;background:#1c1c1c}
[data-panel="solver"] .sv-tabs button.on{background:#4a4a4a;color:#f0f0f0}
[data-panel="solver"] .sv-tabs button i{position:absolute;left:0;bottom:0;height:1px;width:100%;transform-origin:0 0;transform:scaleX(0);background:rgba(255,255,255,.55)}
[data-panel="solver"] .sv-tabs button b{position:absolute;right:5px;top:50%;transform:translateY(-50%);font-weight:400;color:inherit;opacity:.55;letter-spacing:.04em}
[data-panel="solver"].expanded .sv-tabs{gap:10px}
[data-panel="solver"].expanded .sv-tabs button{font-size:10px;padding-left:10px}
[data-panel="solver"].expanded .sv-tabs button b{right:10px}
[data-panel="solver"] canvas.fill{cursor:crosshair}`;
    document.head.appendChild(st);
  }
  function buildTabs() {
    const wrap = PL.el('div', 'sv-tabs', S.api.body);
    MODES.forEach((m, k) => {
      const b = PL.el('button', null, wrap);
      b.type = 'button';
      PL.el('span', null, b, m);
      const tag = PL.el('b', null, b, '');
      const bar = PL.el('i', null, b);
      b.title = MODE_INFO[k];
      b.addEventListener('click', (e) => { e.stopPropagation(); setMode(k, true); });
      S.tabs.push({ b, bar, tag });
    });
    S.tabWrap = wrap;
  }
  function layoutTabs() {
    if (!S.tabWrap) return;
    S.tabWrap.style.height = S.tabH + 'px';
    S.tabWrap.style.width = S.fw + 'px';
    // deck tab labels grow with the tab height on big screens (never below 7 px); expanded uses the CSS 10 px
    const ex = S.api && S.api.expanded;
    for (const t of S.tabs) t.b.style.fontSize = ex ? '' : clamp(S.tabH * 0.55, 7, 9).toFixed(1) + 'px';
    // portrait: the tabs sit right under the field (axes), the metrics follow below them
    S.tabWrap.style.top = S.portrait ? Math.round(S.fh + 16 + S.gapT) + 'px' : '';
    S.tabWrap.style.bottom = S.portrait ? 'auto' : '';
  }
  function setMode(k, user) {
    if (k === S.mode && !user) return;
    const prev = S.mode;
    S.mode = k; S.modeT = 0;
    if (user) S.hold = 9; // a click pins the stage for a moment before the cycle resumes
    if (k === 2) { assignLattice(); for (let i = 0; i < S.n; i++) { S.vx[i] *= 0.5; S.vy[i] *= 0.5; } }
    if (k === 1) { S.iter = 0; S.gradRef = 0; S.presRef = 0; }
    if (prev === 2 && k === 0) for (let i = 0; i < S.n; i++) S.life[i] = 2 + Math.random() * 20;
    S.tabs.forEach((t, i) => { t.b.classList.toggle('on', i === k); if (i !== k) t.bar.style.transform = 'scaleX(0)'; });
    S.barQ = -1;
  }

  /* header meta: the longest variant that fits beside the untruncated title. Widths come from
     canvas metrics of the computed header fonts (re-read only on resize / expand / late font
     load), so choosing a variant never forces a DOM layout and always restarts from the longest. */
  function metaFitter(api) {
    const mc = document.createElement('canvas').getContext('2d');
    const st = { w: -1, ex: null, tW: 0, txt: null, gap: 8, max: 1e9, fM: '', lsM: 0, cache: new Map() };
    const fontOf = (cs) => `${cs.fontStyle} ${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`;
    const ls = (cs) => parseFloat(cs.letterSpacing) || 0;
    const measure = (s, f, l) => { mc.font = f; return mc.measureText(s).width + l * s.length; };
    PL.bus.on('fontsready', () => { st.w = -1; });
    return function (forms, w) {
      if (!api.meta) return;
      if (w !== st.w || api.expanded !== st.ex) {
        st.w = w; st.ex = api.expanded; st.cache.clear(); st.txt = null;
        const cm = getComputedStyle(api.meta);
        st.fM = fontOf(cm); st.lsM = ls(cm);
        st.tW = api.title ? (() => { const ct = getComputedStyle(api.title); return measure(api.title.textContent, fontOf(ct), ls(ct)); })() : 0;
        st.gap = parseFloat(getComputedStyle(api.header).columnGap) || 8;
        st.max = /%$/.test(cm.maxWidth) ? (parseFloat(cm.maxWidth) / 100) * w : parseFloat(cm.maxWidth) || 1e9;
      }
      if (st.cache.size > 256) st.cache.clear();
      let pick = '';
      for (const s of forms) {
        if (!s) break;
        let mw = st.cache.get(s);
        if (mw == null) { mw = measure(s, st.fM, st.lsM); st.cache.set(s, mw); }
        if (st.tW + st.gap + mw + 1 <= w && mw <= st.max) { pick = s; break; }
      }
      if (pick !== st.txt) { st.txt = pick; api.meta.textContent = pick; }
    };
  }

  function histPush(ser, v) { if (!ser.count) ser.a.fill(v); ser.push(v); }
  /* Run the PROJECT and RESOLVE code paths once at boot, with a zero time step and the render
     buffers cleared afterwards (no visible or simulated effect). Otherwise the first entry into
     each stage, seconds later, finds those branches without type feedback, the optimised code
     bails out, and the per-tracer loops run unoptimised for a while (boxing every double). */
  function warmPaths() {
    const keep = [S.mode, S.modeT, S.shadeAmt, S.umax, S.ke, S.resid, S.iter, S.presRef];
    const presOk = S.presOk;
    S.modeT = 2; S.shadeAmt = 1;
    S.mode = 1; step(0, true); updateShade(1 / 30); updateShade(1 / 30); splat(); resolveBuffer(1 / 30);
    S.mode = 2; assignLattice(); step(0, false); splat(); resolveBuffer(1 / 30);
    S.mode = 0; step(0, false); splat(); resolveBuffer(1 / 30);
    [S.mode, S.modeT, S.shadeAmt, S.umax, S.ke, S.resid, S.iter, S.presRef] = keep;
    S.presOk = presOk;
    S.L.fill(0); S.P.fill(0); S.shade.fill(0); S.jump.fill(1);
  }

  /* ------------------------------------------------------------ panel */
  PL.panel('solver', {
    fps: 30,
    init(api) {
      S.api = api;
      S.root = api.root;
      S.setMeta = metaFitter(api);
      injectCSS();
      S.cv = PL.panelCanvas(api.body);
      S.ctx = S.cv.ctx;
      buildTabs();
      S.hist = { ke: new PL.Series(120), umax: new PL.Series(120), cfl: new PL.Series(120), res: new PL.Series(120), ens: new PL.Series(120) };
      PL.bus.on('land', onLand);
      rebuild();
      S.cv.dirty = false;
      setMode(0, false);
      S.tabs[0].b.classList.add('on');
      // pre-roll so the first frame already shows a developed flow
      S.frameDt = 1 / 30;
      updateVortices(0.5, 0);
      for (let k = 0; k < 40; k++) { S.t += 1 / 30; step(1 / 30, true); }
      warmPaths();
      for (let i = 0; i < S.n; i++) { S.ox[i] = S.x[i]; S.oy[i] = S.y[i]; }
      S.lastReal = PL.time.real;
    },
    expand(on) { S.cv.resize(); S.cv.dirty = true; },
    frame(dt, t, api) {
      const now = PL.time.real;
      const rdt = Math.min(0.1, Math.max(0, now - S.lastReal));
      S.lastReal = now;
      if (S.cv.dirty) { S.cv.dirty = false; rebuild(); }
      const paused = PL.time.paused;
      const sdt = paused ? 0 : Math.min(dt, 0.1);
      S.frameDt = sdt;
      // stage cycle
      if (!paused) {
        S.modeT += sdt;
        if (S.hold > 0) S.hold -= sdt;
        else if (S.modeT > MODE_DUR) setMode((S.mode + 1) % 3, false);
      }
      const prog = S.hold > 0 ? 1 - S.hold / 9 : clamp(S.modeT / MODE_DUR);
      const tb = S.tabs[S.mode];
      // progress hairline: a transform (no layout), written only when its 0.1 % step changes
      const pq = Math.round(prog * 1000);
      if (tb && pq !== S.barQ) { S.barQ = pq; tb.bar.style.transform = 'scaleX(' + pq / 1000 + ')'; }
      // integrate with an adaptive (CFL-limited) step
      if (sdt > 0) {
        updateVortices(sdt, S.t);
        const dx = 1 / 64; // nominal MAC grid: 64 cells across the field height
        if (S.useGrid && S.mode !== 2) buildVelGrid(S.t + sdt * 0.5, S.mode === 0 ? clamp(S.modeT / 1.5) * 1.15 : 0);
        let left = sdt, guard = 0;
        while (left > 1e-6 && guard++ < 8) {
          const nominal = clamp((0.5 * dx) / Math.max(1e-4, S.umax), 1 / 120, 1 / 60);
          const h = Math.min(left, nominal);
          S.t += h;
          step(h, guard === 1);
          S.dt = nominal;
          left -= h;
        }
        S.cfl = (S.umax * S.dt) / dx;
        respawn();
        if (S.mode !== 1) S.resid = PL.damp(S.resid, S.mode === 0 ? 0.22 + 0.1 * Math.sin(S.t) : 0.02, 2, sdt);
        // enstrophy ~ Σ Γ² (vortex part)
        let ens = 0; for (const q of S.vort) ens += q.g * q.g / q.c2;
        S.ens = ens;
        S.histAcc = (S.histAcc || 0) + sdt;
        if (S.histAcc > 0.1) {
          S.histAcc = 0;
          histPush(S.hist.ke, S.ke); histPush(S.hist.umax, S.umax); histPush(S.hist.cfl, S.cfl);
          histPush(S.hist.res, Math.max(1e-6, S.resid)); histPush(S.hist.ens, S.ens);
        }
      }
      updateShade(Math.max(sdt, rdt * 0.5));
      // meta
      S.metaAcc += rdt;
      if (S.metaAcc > 0.25) {
        S.metaAcc = 0;
        S.setMeta([`n=${S.n} · dt=${S.dt.toFixed(3)} · cfl ${S.cfl.toFixed(2)}`, `dt=${S.dt.toFixed(3)} · cfl ${S.cfl.toFixed(2)}`, `cfl ${S.cfl.toFixed(2)}`], S.cv.w);
      }
      if (paused && !S.cv.dirty && S._drawnPaused) return;
      S._drawnPaused = paused;
      // render
      S.pinkAge = S.mode === 1 ? 0 : (S.pinkAge || 0) + rdt;
      if (sdt > 0) splat();
      resolveBuffer(sdt > 0 ? sdt : 0);
      const ctx = S.ctx;
      ctx.clearRect(0, 0, S.cv.w, S.cv.h);
      drawField();
      drawOverlay();
      if (S.side || S.portrait) drawSide();
    },
  });
})();
