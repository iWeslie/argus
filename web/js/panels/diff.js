/* =====================================================================
   ARGUS — panel: SHARED SCENE / DIFFERENCE FIELD
   The same input scene rendered by the paper's REFERENCE and by our
   IMPLEMENTATION, as two dot-grid heatmaps of a smooth evolving field.
   The implementation carries a local difference blob (pink) that drifts and
   breathes; its strength comes from the paper under review: while a REVIEW
   agent works it converges, then the 'outcome' either collapses it (match)
   or leaves it hot (review). Under the maps: per-column profile bars
   (reference | implementation) with the difference share capped in pink.
   The selected paper (PL.stage.selected; persists until cleared) is shown
   while a selection exists; otherwise the live review (the last review job
   to land) is compared.
   Expanded: a third signed DIFF map + colour scale, metrics (L2, L∞, PSNR,
   SSIM), residual history against the 2.5e-3 assert, the method's 14
   scene-pair thumbnails and a cell inspector. Portrait (phone / tall
   overlay): REF | IMPL, then DIFF | metrics, then history and scenes.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const { clamp, lerp, TAU } = PL;

  const PINK = [233, 165, 176];
  const LAV = [186, 180, 236];

  const S = {
    api: null, cv: null, ctx: null, L: null,
    live: -1, liveAgent: -1,
    paper: -1, scene: null, prevScene: null, wipe: 0.5,   // (set to 1 below: a double field from the start)
    A: 0.4, l2: 3e-3, ref: null, imp: null, dif: null, mag: null,
    hist: new PL.Series(240, 3e-3), histAcc: -0,
    meta: '', foot: '', lastReal: -0, hover: null, t: -0, mc: [], bg: '#101010',
    // assigned later; declared so the state object keeps one shape (numbers start as doubles)
    blobSeed: -0, dmax: 0.02, footFit: 0, footL: null, footR: null, footP: null, footM: -1, kick: -0, hlo: null, hhi: null,
    metaSc: -1, metaEx: '', metaW: -1, metaX: null, setMeta: null,
  };

  S.wipe = 1;

  /* ------------------------------------------------------------ scene fields */
  function makeScene(s) {
    const r = PL.mulberry32(7001 + s * 131);
    const blobs = [];
    for (let k = 0; k < 6; k++) {
      blobs.push({ x: 0.1 + 0.8 * r(), y: 0.1 + 0.8 * r(), ax: 0.06 + 0.14 * r(), ay: 0.05 + 0.12 * r(), wx: 0.05 + 0.13 * r(), wy: 0.04 + 0.11 * r(), p: r() * TAU, s2: Math.pow(0.1 + 0.16 * r(), 2), a: (k === 0 ? 1 : r() < 0.3 ? -1 : 1) * (0.22 + 0.34 * r()) });
    }
    const waves = [];
    for (let k = 0; k < 2; k++) waves.push({ kx: (1 + Math.floor(r() * 4)) * TAU * 0.5, ky: (1 + Math.floor(r() * 3)) * TAU * 0.5, w: 0.1 + 0.3 * r(), p: r() * TAU, a: 0.06 + 0.07 * r() });
    return { s, blobs, waves, base: 0.4 + 0.12 * r() };
  }
  function sceneVal(sc, x, y, t) {
    let v = sc.base;
    for (const b of sc.blobs) {
      const cx = b.x + b.ax * Math.sin(t * b.wx + b.p), cy = b.y + b.ay * Math.sin(t * b.wy + b.p * 1.7);
      const dx = x - cx, dy = y - cy;
      v += b.a * Math.exp(-(dx * dx + dy * dy) / b.s2);
    }
    for (const w of sc.waves) v += w.a * Math.sin(w.kx * x + w.p + t * w.w) * Math.cos(w.ky * y - t * w.w * 0.7);
    return clamp(v, 0, 1);
  }
  const hash = (i, s) => { let h = Math.imul(i ^ Math.imul(s, 0x27d4eb2d), 0x85ebca6b); h ^= h >>> 13; h = Math.imul(h, 0xc2b2ae35); h ^= h >>> 16; return (h >>> 0) / 4294967296; };

  /* ------------------------------------------------------------ context: which paper is being compared */
  /* selection (contract): PL.stage.selected is the single source of truth and persists until
     cleared; the bus is the fallback when the overlay is not running */
  let busSel = -1;
  function selPaper() { if (PL.selected) return PL.selected(); const st = PL.stage; return st && typeof st.selected === 'number' ? st.selected : busSel; }
  function shownPaper() {
    const sp = selPaper();
    return sp >= 0 && sp < PL.sim.papers.length ? sp : S.live;
  }
  function pickLive() {
    const sim = PL.sim;
    const a = sim.agents.find((x) => x.role === 'review' && x.state !== 'idle' && x.paper >= 0);
    if (a) { S.live = a.paper; S.liveAgent = a.i; return; }
    const done = sim.papers.filter((p) => p.result);
    const p = done.length ? done.reduce((b, x) => (x.touched > b.touched ? x : b)) : sim.papers[0];
    S.live = p.i; S.liveAgent = -1;
  }
  function setPaper(i) {
    if (i === S.paper || i < 0) return;
    const p = PL.sim.papers[i];
    const sc = p.scene;
    S.paper = i;
    if (!S.scene || S.scene.s !== sc) {
      S.prevScene = S.scene;
      S.scene = makeScene(sc);
      S.wipe = S.prevScene ? 0 : 1;
    }
    S.blobSeed = (i * 0.37) % 1;
  }
  function targetA() {
    const sim = PL.sim;
    const p = sim.papers[S.paper];
    if (!p) return 0.3;
    const a = p.agent >= 0 ? sim.agents[p.agent] : null;
    if (a && a.role === 'review') return lerp(0.85, 0.3, clamp(a.progress)); // converging while checked
    if (p.result === 'review') return 0.92;
    if (p.result === 'match') return 0.2;
    return 0.45;
  }
  function targetL2() {
    const sim = PL.sim;
    const p = sim.papers[S.paper];
    if (!p) return 3e-3;
    const a = p.agent >= 0 ? sim.agents[p.agent] : null;
    if (a && a.role === 'review') return Math.pow(10, lerp(-1.5, Math.log10(p.residual), clamp(a.progress)));
    return p.residual;
  }

  /* ------------------------------------------------------------ field evaluation
     The scene field is separable: blob centres and wave phases depend on t only, the Gaussian of
     each blob factors into a column and a row term and each wave into a sin(x) column term times a
     cos(y) row term. So a whole grid costs (cols + rows) transcendentals per term instead of
     cols × rows, and no double crosses a call boundary per cell (no boxed heap numbers). */
  const MAXC = 64;
  const EXB = new Float64Array(6 * MAXC), EYB = new Float64Array(6 * MAXC), WSX = new Float64Array(4 * MAXC), WCY = new Float64Array(4 * MAXC);
  let CUR = new Float32Array(0), PRV = new Float32Array(0);
  function sceneGrid(sc, t, cols, rows, out) {
    const nb = Math.min(6, sc.blobs.length), nw = Math.min(4, sc.waves.length);
    for (let b = 0; b < nb; b++) {
      const B = sc.blobs[b];
      const cx = B.x + B.ax * Math.sin(t * B.wx + B.p), cy = B.y + B.ay * Math.sin(t * B.wy + B.p * 1.7);
      for (let i = 0; i < cols; i++) { const dx = (i + 0.5) / cols - cx; EXB[b * MAXC + i] = B.a * Math.exp(-(dx * dx) / B.s2); }
      for (let j = 0; j < rows; j++) { const dy = (j + 0.5) / rows - cy; EYB[b * MAXC + j] = Math.exp(-(dy * dy) / B.s2); }
    }
    for (let k = 0; k < nw; k++) {
      const W = sc.waves[k];
      for (let i = 0; i < cols; i++) WSX[k * MAXC + i] = W.a * Math.sin(W.kx * ((i + 0.5) / cols) + W.p + t * W.w);
      for (let j = 0; j < rows; j++) WCY[k * MAXC + j] = Math.cos(W.ky * ((j + 0.5) / rows) - t * W.w * 0.7);
    }
    const base = sc.base;
    for (let j = 0; j < rows; j++) {
      for (let i = 0; i < cols; i++) {
        let v = base;
        for (let b = 0; b < nb; b++) v += EXB[b * MAXC + i] * EYB[b * MAXC + j];
        for (let k = 0; k < nw; k++) v += WSX[k * MAXC + i] * WCY[k * MAXC + j];
        out[j * cols + i] = v < 0 ? 0 : v > 1 ? 1 : v;
      }
    }
  }
  function evaluate(t) {
    const L = S.L;
    const cols = L.cols, rows = L.rows;
    const N = cols * rows;
    if (!S.ref || S.ref.length !== N) { S.ref = new Float32Array(N); S.imp = new Float32Array(N); S.dif = new Float32Array(N); S.mag = new Float32Array(N); }
    if (CUR.length < N) { CUR = new Float32Array(N); PRV = new Float32Array(N); }
    const sc = S.scene, ps = S.prevScene;
    const A = S.A;
    const ref = S.ref, imp = S.imp, dif = S.dif, mag = S.mag;
    sceneGrid(sc, t, cols, rows, CUR);
    if (ps) sceneGrid(ps, t, cols, rows, PRV);
    // the local difference blob drifts on a slow Lissajous path
    const bs = S.blobSeed || 0;
    const cx = 0.55 + 0.27 * Math.sin(t * 0.13 + bs * TAU), cy = 0.5 + 0.26 * Math.sin(t * 0.17 + 1.3 + bs * 4);
    const rx = 0.13 + 0.035 * Math.sin(t * 0.41), ry = 0.17 + 0.04 * Math.cos(t * 0.33);
    const wipeRow = S.wipe * (rows + 3) - 1.5;
    const tq = Math.floor(t * 3), seed = tq + S.paper * 97;
    let mx = 0;
    for (let j = 0; j < rows; j++) {
      const y = (j + 0.5) / rows;
      let wmix = 1;
      if (ps) { wmix = wipeRow - j; wmix = wmix < 0 ? 0 : wmix > 1 ? 1 : wmix; }
      for (let i = 0; i < cols; i++) {
        const x = (i + 0.5) / cols;
        const k = j * cols + i;
        let v = CUR[k];
        if (wmix < 1) { const pv = PRV[k]; v = pv + (v - pv) * wmix; }
        const dx = (x - cx) / rx, dy = (y - cy) / ry;
        const g = Math.exp(-(dx * dx + dy * dy)) * (0.78 + 0.22 * Math.sin(9 * x + 7 * y + 1.3 * t));
        // tiny numerical speckle: implementations never match bit-for-bit
        let h = Math.imul(k ^ Math.imul(seed, 0x27d4eb2d), 0x85ebca6b); h ^= h >>> 13; h = Math.imul(h, 0xc2b2ae35); h ^= h >>> 16;
        const nz = ((h >>> 0) / 4294967296 - 0.5) * 0.016 * (0.3 + A);
        const d = A * g;
        let iv = v * (1 - 0.32 * d) - 0.05 * d + nz;
        iv = iv < 0 ? 0 : iv > 1 ? 1 : iv;
        ref[k] = v; imp[k] = iv; dif[k] = iv - v; mag[k] = d;
        const ad = iv - v < 0 ? v - iv : iv - v;
        if (ad > mx) mx = ad;
      }
    }
    S.dmax = Math.max(0.02, mx);
  }

  /* ------------------------------------------------------------ layout */
  /* integer device-pixel cell pitch: every dot the same size, every gap the same width
     (fractional pitches beat against the pixel grid and show up as moire banding) */
  function fitGrid(avail, target, minN, maxN, dpr) {
    let p = Math.max(2, Math.round(target * dpr));
    let n = Math.floor((avail * dpr) / p);
    if (n > maxN) { p = Math.ceil((avail * dpr) / maxN); n = Math.floor((avail * dpr) / p); }
    if (n < minN) { p = Math.max(2, Math.floor((avail * dpr) / minN)); n = Math.max(1, Math.floor((avail * dpr) / p)); }
    return { n, p: p / dpr, size: (n * p) / dpr };
  }
  function layout() {
    const { cv, api } = S;
    const w = cv.w, h = cv.h, ex = api.expanded, dpr = cv.dpr;
    const snap = (v) => Math.round(v * dpr) / dpr;
    const portrait = ex && (w < 560 || w / h < 0.8);
    const L = { ex, w, h, portrait, labs: undefined, capW: undefined };
    let slotW;
    const bgm = getComputedStyle(api.root).backgroundColor;
    if (bgm) S.bg = bgm;
    if (portrait) {
      // REF | IMPL on top, column means, then DIFF | colour scale + metrics, history, scenes
      L.lab = 14; L.gap = 14; L.maps = 3; L.labFs = 9;
      slotW = (w - L.gap) / 2;
      const gx = fitGrid(slotW, 8, 14, 40, dpr), gy = fitGrid(clamp(slotW * 0.64, 70, h * 0.2), 7, 10, 30, dpr);
      L.cols = gx.n; L.rows = gy.n; L.mapW = gx.size; L.mapH = gy.size;
      L.mapX = [0, snap(w - L.mapW), 0];
      const y0 = snap(L.lab + 4);
      L.histY = y0 + L.mapH + 22; L.histH = 34; L.histW = w;
      const dY = snap(L.histY + L.histH + 26);
      L.mapYs = [y0, y0, dY];
      L.scale = { x: L.mapX[1], y: dY, w: L.mapW };
      L.metrics = { x: L.mapX[1], y: dY + 52, w: L.mapW, rowH: 15, yMax: h };
      const mEnd = L.metrics.y + 9 * L.metrics.rowH;
      // the residual history takes whatever the scene thumbnails (2 rows, ~0.62 aspect) leave over
      const tw7 = (w - 48) / 7, scenesH = 10 + 2 * (tw7 * 0.62 + 26) + 8;
      const rY = Math.max(mEnd, dY + L.mapH + 14) + 14;
      L.resid = { x: 0, y: rY, w, h: clamp(h - rY - 30 - 46 - scenesH, 48, 170) };
      L.textY = L.resid.y + L.resid.h + 30;
      L.scenesY = L.textY + 46;
    } else if (ex) {
      L.lab = 16; L.gap = 18;
      L.maps = 3;
      slotW = (w - L.gap * 2) / 3;
      const mh = clamp(Math.min(h * 0.52, slotW * 0.62), 120, h - 220);
      const gx = fitGrid(slotW, 10, 20, 56, dpr), gy = fitGrid(mh, 9, 12, 34, dpr);
      L.cols = gx.n; L.rows = gy.n; L.mapW = gx.size; L.mapH = gy.size;
      const y0 = snap(L.lab + 4);
      L.mapYs = [y0, y0, y0];
      L.histY = y0 + L.mapH + 34; L.histH = clamp(h * 0.14, 50, 110);
      L.textY = L.histY + L.histH + 30;
      L.scenesY = L.textY + 56;
      L.labFs = 9;
    } else {
      // deck: labels and caption never below 7 px; the maps take what is left
      L.lab = clamp(h * 0.09, 9, 11); L.gap = clamp(w * 0.04, 6, 14);
      L.maps = 2;
      slotW = (w - L.gap) / 2;
      L.capFs = clamp(h * 0.075, 7, 8.5);
      const textH = L.capFs + 3, histH = clamp(h * 0.14, 9, 18);
      const y0 = snap(L.lab + 3);
      L.mapYs = [y0, y0];
      const mh = Math.max(20, h - y0 - 4 - histH - 5 - textH);
      const gx = fitGrid(slotW, 5.2, 10, 30, dpr), gy = fitGrid(mh, 4.3, 7, 22, dpr);
      L.cols = gx.n; L.rows = gy.n; L.mapW = gx.size; L.mapH = gy.size;
      // whatever the integer pitch leaves over goes to the histogram, which ends where the text starts
      L.histY = y0 + L.mapH + 4; L.histH = Math.max(histH, h - textH - 5 - L.histY);
      L.textY = h - 1.5;
      L.labFs = clamp(L.lab * 0.78, 7, 8.5);
    }
    if (!portrait) {
      // maps flush left / right; the integer-pitch remainder widens the gutters
      const gapR = L.maps > 1 ? (w - L.maps * L.mapW) / (L.maps - 1) : 0;
      L.mapX = [];
      for (let k = 0; k < L.maps; k++) L.mapX.push(snap(k * (L.mapW + gapR)));
      L.histW = ex ? L.mapX[1] + L.mapW : w;
    }
    L.mapY = L.mapYs[0];
    S.L = L;
    S.footFit = 0;
  }

  /* ------------------------------------------------------------ drawing */
  const setLS = (ctx, v) => { if ('letterSpacing' in ctx) ctx.letterSpacing = v; };
  const expo = (v, d = 1) => { if (!(v > 0)) return '0'; const e = Math.floor(Math.log10(v)); return (v / Math.pow(10, e)).toFixed(d) + 'e' + e; };
  /* expo(v, 1) / 'L2 ' + expo(v) memoised on the digits they print (S.l2 changes every frame, the text rarely) */
  const EXPC = new Map(), L2C = new Map(), L2W = new Map();
  function expoKey(v) { if (!(v > 0)) return -1e9; const e = Math.floor(Math.log10(v)); return e * 1000 + Math.round((v / Math.pow(10, e)) * 10); }
  function expoC(v) { const k = expoKey(v); let s = EXPC.get(k); if (s === undefined) { s = expo(v); EXPC.set(k, s); } return s; }
  function l2Str(v) { const k = expoKey(v); let s = L2C.get(k); if (s === undefined) { s = 'L2 ' + expo(v); L2C.set(k, s); } return s; }
  PL.bus.on('fontsready', () => { L2W.clear(); if (S.L) { S.L.labs = undefined; S.L.capW = undefined; } });
  const RGBA1 = new Map();
  function rgba1(r, g, b) { const k = (r << 16) | (g << 8) | b; let v = RGBA1.get(k); if (v === undefined) { v = `rgba(${r},${g},${b},1)`; RGBA1.set(k, v); } return v; }

  /* cell colours, packed ABGR for ImageData */
  const pack = (r, g, b) => 0xff000000 | ((b | 0) << 16) | ((g | 0) << 8) | (r | 0);
  function cellRGB(kind, k) {
    if (kind === 2) {
      const s = clamp(S.dif[k] / S.dmax, -1, 1);
      const a = Math.pow(Math.abs(s), 0.8);
      const c = s >= 0 ? LAV : PINK; // impl brighter -> lavender, darker -> pink
      return pack(24 + (c[0] - 24) * a, 24 + (c[1] - 24) * a, 24 + (c[2] - 24) * a);
    }
    const v = kind === 0 ? S.ref[k] : S.imp[k];
    const g = Math.round(30 + 222 * Math.pow(v, 0.95));
    if (kind === 0) return pack(g, g, g);
    const d = Math.pow(clamp(S.mag[k] * 1.45), 0.85);
    if (d < 0.03) return pack(g, g, g);
    const br = 0.45 + 0.55 * (g / 248);
    return pack(lerp(g, Math.min(255, PINK[0] * br + 22), d), lerp(g, PINK[1] * br * 0.82, d), lerp(g, PINK[2] * br * 0.86, d));
  }
  /* one texel per cell, scaled up without smoothing, then the gaps are cut back in with the
     panel colour: a dot grid in ~2·(cols+rows) draw calls instead of cols·rows */
  function mapCanvas(kind) {
    const { cols, rows } = S.L;
    let m = S.mc[kind];
    if (!m || m.c.width !== cols || m.c.height !== rows) {
      const c = document.createElement('canvas');
      c.width = cols; c.height = rows;
      const x = c.getContext('2d');
      const img = x.createImageData(cols, rows);
      m = S.mc[kind] = { c, x, img, u: new Uint32Array(img.data.buffer) };
    }
    const n = cols * rows;
    for (let k = 0; k < n; k++) m.u[k] = cellRGB(kind, k);
    m.x.putImageData(m.img, 0, 0);
    return m.c;
  }
  let DPR = 2;
  const snap = (v) => Math.round(v * DPR) / DPR;   // device-pixel snap (DPR set per frame)
  function cutGaps(x0, y0, w, h, cols, rows, fill) {
    // gaps trail each cell: cell i keeps [i·p, i·p + p·fill), so every cell has the same size
    const { ctx } = S;
    const dpr = DPR;
    const px = w / cols, py = h / rows;
    const cw = Math.max(1 / dpr, snap(px * fill)), ch = Math.max(1 / dpr, snap(py * fill));
    ctx.fillStyle = S.bg;
    for (let i = 0; i < cols; i++) {
      const a = snap(x0 + i * px) + cw, b = i === cols - 1 ? x0 + w + 1 : snap(x0 + (i + 1) * px);
      if (b > a) ctx.fillRect(a, y0 - 1, b - a, h + 2);
    }
    for (let j = 0; j < rows; j++) {
      const a = snap(y0 + j * py) + ch, b = j === rows - 1 ? y0 + h + 1 : snap(y0 + (j + 1) * py);
      if (b > a) ctx.fillRect(x0 - 1, a, w + 2, b - a);
    }
    // texel edges that do not fall on a device pixel can leave a sliver at the left/top
    ctx.fillRect(x0 - 2, y0 - 2, w + 4, 2);
    ctx.fillRect(x0 - 2, y0 - 2, 2, h + 4);
  }
  function drawMap(kind, x0, y0) {
    const { ctx, L } = S;
    const { cols, rows, mapW, mapH } = L;
    const px = mapW / cols, py = mapH / rows;
    const fill = L.ex ? 0.8 : 0.76;
    const dx = Math.round(x0 * S.cv.dpr) / S.cv.dpr, dy = Math.round(y0 * S.cv.dpr) / S.cv.dpr;
    ctx.imageSmoothingEnabled = false;
    ctx.drawImage(mapCanvas(kind), dx, dy, mapW, mapH);
    cutGaps(dx, dy, mapW, mapH, cols, rows, fill);
    // inspector crosshair
    if (S.hover) {
      const { i, j } = S.hover;
      ctx.strokeStyle = 'rgba(255,255,255,0.9)';
      ctx.lineWidth = 1;
      ctx.strokeRect(snap(x0 + i * px) + 0.5, snap(y0 + j * py) + 0.5, snap(px) - 1, snap(py) - 1);
      ctx.fillStyle = 'rgba(255,255,255,0.06)';
      ctx.fillRect(x0, y0 + j * py, mapW, py);
      ctx.fillRect(x0 + i * px, y0, px, mapH);
    }
  }
  const CS = { cr: new Float32Array(MAXC), ci: new Float32Array(MAXC), cd: new Float32Array(MAXC) };   // reused
  function columnStats() {
    const { cols, rows } = S.L;
    const cr = CS.cr, ci = CS.ci, cd = CS.cd, ref = S.ref, imp = S.imp, mag = S.mag;
    for (let i = 0; i < cols; i++) {
      let a = 0, b = 0, d = 0;
      for (let j = 0; j < rows; j++) { const k = j * cols + i; a += ref[k]; b += imp[k]; d += mag[k]; }
      cr[i] = a / rows; ci[i] = b / rows; cd[i] = d / rows;
    }
    return CS;
  }
  function drawHist(cs) {
    const { ctx, L } = S;
    const { cols, mapW } = L;
    const y1 = L.histY + L.histH;
    const px = mapW / cols;
    const bw = Math.max(1, px * 0.8);
    const dpr = DPR;
    // shared, slowly adapting range for both profiles: the skyline keeps its relief whatever the scene's mean
    let lo = 1, hi = 0;
    for (let i = 0; i < cols; i++) { lo = Math.min(lo, cs.cr[i], cs.ci[i]); hi = Math.max(hi, cs.cr[i], cs.ci[i]); }
    if (S.hlo == null) { S.hlo = lo; S.hhi = hi; }
    S.hlo = lerp(S.hlo, lo, 0.08); S.hhi = lerp(S.hhi, hi, 0.08);
    const span = Math.max(0.08, S.hhi - S.hlo), base = S.hlo - span * 0.22;
    for (let m = 0; m < 2; m++) {
      const x0 = L.mapX[m];
      const arr = m === 0 ? cs.cr : cs.ci;
      for (let i = 0; i < cols; i++) {
        const v = clamp((arr[i] - base) / (span * 1.22));
        const hh = Math.max(1, v * L.histH * 0.72);
        const x = snap(x0 + i * px + (px - bw) / 2);
        ctx.fillStyle = PL.rgba('#cdcdcd', 0.5 + 0.4 * v);
        ctx.fillRect(x, snap(y1 - hh), snap(bw), snap(hh));
        if (m === 1 && cs.cd[i] > 0.01) {
          const cap = Math.min(L.histH * 0.27, cs.cd[i] * L.histH * 1.8);
          ctx.fillStyle = PL.rgba('#e9a5b0', clamp(0.35 + cs.cd[i] * 2.5, 0, 0.95));
          ctx.fillRect(x, snap(y1 - hh - cap - 1), snap(bw), snap(cap));
        }
      }
    }
    ctx.fillStyle = 'rgba(255,255,255,0.08)';
    ctx.fillRect(0, snap(y1) + 0.5, L.ex ? L.histW : L.w, 1 / dpr);
  }

  function draw() {
    const { ctx, L } = S;
    const sim = PL.sim;
    const p = sim.papers[S.paper];
    ctx.clearRect(0, 0, L.w, L.h);
    ctx.textBaseline = 'alphabetic';
    // map labels
    ctx.font = PL.font(L.labFs, 500); setLS(ctx, '0.09em');
    // labels + caption width measured once per layout (measureText allocates a TextMetrics)
    if (L.labs === undefined) {
      L.labs = ['REFERENCE', 'IMPLEMENTATION', 'DIFFERENCE  Δ = impl − ref'];
      if (ctx.measureText(L.labs[1]).width > L.mapW + 2) { L.labs[0] = 'REF'; L.labs[1] = 'IMPL'; }
      if (ctx.measureText(L.labs[2]).width > L.mapW + 2) L.labs[2] = 'DIFF  Δ = impl − ref';
    }
    const labs = L.labs;
    for (let k = 0; k < L.maps; k++) {
      const hot = k === 1 ? clamp(S.A - 0.3) : 0;
      ctx.fillStyle = k === 1 && hot > 0 ? rgba1(lerp(124, 233, hot) | 0, lerp(124, 165, hot) | 0, lerp(124, 176, hot) | 0) : 'rgb(124,124,124)';
      ctx.fillText(labs[k], L.mapX[k], L.mapYs[k] - (L.ex ? 5 : 4));
    }
    setLS(ctx, '0px');
    for (let k = 0; k < L.maps; k++) drawMap(k, L.mapX[k], L.mapYs[k]);
    const cs = columnStats();
    drawHist(cs);
    // caption
    ctx.font = PL.font(L.ex ? 10 : L.capFs, 700); setLS(ctx, '0.07em');
    ctx.fillStyle = 'rgb(176,176,176)';
    ctx.fillText('SAME INPUT / LOCAL DIFFERENCE', 0, L.textY);
    if (L.capW === undefined) L.capW = ctx.measureText('SAME INPUT / LOCAL DIFFERENCE').width;
    const capW = L.capW;
    setLS(ctx, '0px');
    if (!L.ex) {
      ctx.font = PL.font(L.capFs, 400);
      ctx.textAlign = 'right';
      const bad = p && (p.result === 'review' || S.l2 > 2.5e-3);
      ctx.fillStyle = bad ? PL.C.pink : 'rgb(110,110,110)';
      const l2s = l2Str(S.l2);
      let l2w = L2W.get(l2s);
      if (l2w === undefined) { l2w = ctx.measureText(l2s).width; L2W.set(l2s, l2w); }
      if (L.w - capW - 8 > l2w) ctx.fillText(l2s, L.w, L.textY);
      ctx.textAlign = 'left';
    } else {
      drawExpanded(cs, p);
    }
  }

  function drawExpanded(cs, p) {
    const { ctx, L } = S;
    const sim = PL.sim;
    // colour scale under the DIFF map (portrait: beside it)
    const x0 = L.scale ? L.scale.x : L.mapX[2], y0 = L.scale ? L.scale.y : L.mapY + L.mapH + 12, w = L.mapW;
    const steps = 64;
    for (let k = 0; k < steps; k++) {
      const s = (k / (steps - 1)) * 2 - 1;
      const a = Math.pow(Math.abs(s), 0.8), c = s >= 0 ? LAV : PINK;
      ctx.fillStyle = `rgb(${(24 + (c[0] - 24) * a) | 0},${(24 + (c[1] - 24) * a) | 0},${(24 + (c[2] - 24) * a) | 0})`;
      ctx.fillRect(x0 + (k / steps) * w, y0, w / steps + 0.5, 6);
    }
    ctx.font = PL.font(8.5, 400); ctx.fillStyle = 'rgba(255,255,255,0.45)';
    ctx.fillText('−' + S.dmax.toFixed(3), x0, y0 + 18);
    ctx.textAlign = 'center'; ctx.fillText('0', x0 + w / 2, y0 + 18);
    ctx.textAlign = 'right'; ctx.fillText('+' + S.dmax.toFixed(3), x0 + w, y0 + 18);
    ctx.textAlign = 'left';
    ctx.fillStyle = 'rgba(255,255,255,0.3)';
    ctx.fillText('impl darker', x0, y0 + 30); ctx.textAlign = 'right'; ctx.fillText('impl brighter', x0 + w, y0 + 30); ctx.textAlign = 'left';
    // histogram labels
    ctx.font = PL.font(8.5, 500); setLS(ctx, '0.08em'); ctx.fillStyle = 'rgba(255,255,255,0.4)';
    ctx.fillText(L.portrait ? 'COL MEAN · REF' : 'COLUMN MEAN · REFERENCE', L.mapX[0], L.histY - 8);
    ctx.fillText(L.portrait ? 'COL MEAN · IMPL' : 'COLUMN MEAN · IMPLEMENTATION', L.mapX[1], L.histY - 8);
    setLS(ctx, '0px');
    // legend for the pink caps: at the right of the IMPL histogram's title (portrait: under the histogram)
    const lgX = L.portrait ? L.mapX[1] : L.mapX[1] + L.mapW - 92, lgY = L.portrait ? L.histY + L.histH + 14 : L.histY - 8;
    ctx.fillStyle = PL.C.pink; ctx.fillRect(lgX, lgY - 6, 6, 6);
    ctx.font = PL.font(8.5, 400); ctx.fillStyle = 'rgba(233,165,176,0.8)';
    ctx.fillText('local Δ share', lgX + 10, lgY);
    ctx.font = PL.font(9, 400); ctx.fillStyle = 'rgba(255,255,255,0.35)';
    ctx.fillText(L.portrait ? 'schematic fields · same seed / input / resolution' : 'schematic fields · same seed, same input, same resolution', 0, L.textY + 16);

    drawScenes(p);
    // metrics block (right column under the colour scale)
    const mx0 = L.metrics ? L.metrics.x : L.mapX[2], my = L.metrics ? L.metrics.y : y0 + 48, rowH = L.metrics ? L.metrics.rowH : 17;
    const l2 = S.l2, linf = l2 * (2.6 + 0.6 * S.A);
    const psnr = 20 * Math.log10(1 / Math.max(1e-9, linf));
    const ssim = clamp(1 - 0.18 * S.A * S.A - l2 * 4, 0, 1);
    const a = p && p.agent >= 0 ? sim.agents[p.agent] : null;
    const m = p ? sim.methods[p.method] : null;
    const rows = [
      ['PAPER', p ? `${p.id} v${p.version}` : '—', 0.85],
      ['METHOD', m ? `${m.id} ${PL.DATA.METHODS[m.i]}` : '—', 0.7],
      ['SCENE', p ? `${PL.pad(p.scene + 1)} / 28` : '—', 0.7],
      ['CHECKED BY', a ? `A${PL.pad(a.i + 1)} ${a.role} ${Math.round(a.progress * 100)}%` : selPaper() === S.paper ? 'selected' : 'idle', 0.6],
      ['L2', expo(l2, 2), l2 > 2.5e-3 ? -1 : 0.95],
      ['L∞', expo(linf, 2), 0.7],
      ['PSNR', psnr.toFixed(1) + ' dB', 0.7],
      ['SSIM', ssim.toFixed(4), 0.7],
      ['STATUS', p ? (p.result || p.status) : '—', p && p.result === 'review' ? -1 : p && p.result === 'match' ? -2 : 0.6],
    ];
    let y = my;
    for (const [k, v, al] of rows) {
      if (!L.portrait && y > L.h - 70) break;
      ctx.font = PL.font(8.5, 500); setLS(ctx, '0.08em'); ctx.fillStyle = 'rgba(255,255,255,0.38)';
      ctx.fillText(k, mx0, y); setLS(ctx, '0px');
      ctx.font = PL.font(L.portrait ? 9.5 : 10.5, 500); ctx.textAlign = 'right';
      ctx.fillStyle = al === -1 ? PL.C.pink : al === -2 ? PL.C.green : `rgba(255,255,255,${al})`;
      let vs = v;
      while (vs.length > 4 && ctx.measureText(vs).width > w - ctx.measureText(k).width - 14) vs = vs.slice(0, -2) + '…';
      ctx.fillText(vs, mx0 + w, y); ctx.textAlign = 'left';
      y += rowH;
    }
    // residual history (log) vs. the assert threshold from the workspace
    const R = L.resid;
    const hx = R ? R.x : mx0, hy = R ? R.y : y + 6, hw = R ? R.w : w, hh = R ? R.h : Math.max(30, L.h - hy - 22);
    if (hh > 24) {
      const lo = -5.5, hi = -1;
      const Y = (v) => hy + hh - ((Math.log10(Math.max(1e-6, v)) - lo) / (hi - lo)) * hh;
      // decade labels live in a gutter at the right, so the newest samples never run under them
      ctx.font = PL.font(8, 400);
      const gut = Math.ceil(ctx.measureText('1e-5').width) + 8, pw = hw - gut;
      ctx.fillStyle = 'rgba(255,255,255,0.03)'; ctx.fillRect(hx, hy, pw, hh);
      ctx.textAlign = 'right';
      for (let e = -5; e <= -1; e++) {
        const gy = Math.round(Y(Math.pow(10, e))) + 0.5;
        ctx.fillStyle = 'rgba(255,255,255,0.06)'; ctx.fillRect(hx, gy, pw, 1);
        ctx.fillStyle = 'rgba(255,255,255,0.3)'; ctx.fillText('1e' + e, hx + hw, gy + 3);
      }
      ctx.textAlign = 'left';
      const ty = Y(2.5e-3);
      ctx.fillStyle = 'rgba(233,165,176,0.45)';
      for (let x = hx; x < hx + pw; x += 6) ctx.fillRect(x, ty, Math.min(3, hx + pw - x), 1);
      ctx.font = PL.font(8, 400); ctx.fillStyle = 'rgba(233,165,176,0.7)';
      ctx.fillText('assert r < 2.5e-3', hx + 4, ty - 4);
      ctx.beginPath();
      const H = S.hist;
      for (let k = 0; k < H.n; k++) { const x = hx + (k / (H.n - 1)) * (pw - 3), yy = Y(H.get(k)); k ? ctx.lineTo(x, yy) : ctx.moveTo(x, yy); }
      ctx.strokeStyle = 'rgba(255,255,255,0.75)'; ctx.lineWidth = 1; ctx.stroke();
      // live head
      const ly = Y(H.last());
      ctx.fillStyle = H.last() > 2.5e-3 ? PL.C.pink : '#f0f0f0';
      ctx.fillRect(hx + pw - 5, ly - 2, 4, 4);
      ctx.font = PL.font(8, 400); ctx.fillStyle = 'rgba(255,255,255,0.35)';
      ctx.fillText('L2 · last 24 s · log', hx, hy + hh + 12);
    }
    // cell inspector line
    if (S.hover) {
      const { i, j } = S.hover, k = j * L.cols + i;
      ctx.font = PL.font(10, 400); ctx.fillStyle = 'rgba(255,255,255,0.85)';
      const sp = L.portrait ? ' ' : '   ';
      const s = `cell (${PL.pad(i, 2)}, ${PL.pad(j, 2)})${sp}ref ${S.ref[k].toFixed(3)}${sp}impl ${S.imp[k].toFixed(3)}${sp}Δ ${(S.dif[k] >= 0 ? '+' : '−') + Math.abs(S.dif[k]).toFixed(4)}`;
      ctx.fillText(s, 0, L.textY + 34);
    }
  }

  /* expanded: the method's 14 reference scenes as thumbnails, state from PL.sim.methods[m].kind */
  const thumbCache = new Map();
  function thumb(sceneIdx) {
    if (thumbCache.has(sceneIdx)) return thumbCache.get(sceneIdx);
    const sc = makeScene(sceneIdx), cols = 12, rows = 8, a = new Float32Array(cols * rows);
    for (let j = 0; j < rows; j++) for (let i = 0; i < cols; i++) a[j * cols + i] = sceneVal(sc, (i + 0.5) / cols, (j + 0.5) / rows, 40);
    const c = document.createElement('canvas');
    c.width = cols; c.height = rows;
    const x = c.getContext('2d');
    const img = x.createImageData(cols, rows);
    const u = new Uint32Array(img.data.buffer);
    for (let k = 0; k < a.length; k++) { const g = Math.round(30 + 200 * a[k]); u[k] = pack(g, g, g); }
    x.putImageData(img, 0, 0);
    const t = { a, cols, rows, c };
    thumbCache.set(sceneIdx, t);
    return t;
  }
  function drawScenes(p) {
    const { ctx, L } = S;
    if (!p) return;
    const m = PL.sim.methods[p.method];
    const x0 = 0, y0 = L.scenesY, w = L.histW;
    const avail = L.h - y0 - (L.portrait ? 6 : 30);
    if (avail < 50) return;
    // the paper's scene decides which half of the 28 reference scenes is shown; each tile's state
    // comes from the method's index cell, which covers the scene pair (s, s + 14)
    const off = p.scene >= 14 ? 14 : 0;
    ctx.font = PL.font(8.5, 500); setLS(ctx, '0.08em'); ctx.fillStyle = 'rgba(255,255,255,0.4)';
    const head = `${m.id} · REFERENCE SCENES ${PL.pad(off + 1)}–${PL.pad(off + 14)}`;
    const tail = ' · STATE PER PAIR (s, s+14)';
    ctx.fillText(head + (ctx.measureText(head + tail).width <= w ? tail : ''), x0, y0);
    setLS(ctx, '0px');
    const n = 14, dpr = S.cv.dpr;
    const snap = (v) => Math.round(v * dpr) / dpr;
    // integer device-pixel pitch for the 12 x 8 thumbnail grids (no moire), remainder to the gutters
    const tw0 = (w - 8 * (n / 2 - 1)) / (n / 2);
    const tw = (Math.floor((tw0 * dpr) / 12) * 12) / dpr;
    const th = (Math.floor((Math.min((avail - 40) / 2, tw * 0.62) * dpr) / 8) * 8) / dpr;
    const gap = (w - tw * (n / 2)) / (n / 2 - 1);
    const cur = p.scene % 14;
    for (let k = 0; k < n; k++) {
      const col = k % 7, row = Math.floor(k / 7);
      const x = snap(x0 + col * (tw + gap)), y = snap(y0 + 10 + row * (th + 26));
      const T = thumb(k + off);
      const kind = m.kind[k];
      ctx.imageSmoothingEnabled = false;
      ctx.globalAlpha = kind === 0 ? 0.35 : 1;
      ctx.drawImage(T.c, x, y, tw, th);
      ctx.globalAlpha = 1;
      cutGaps(x, y, tw, th, T.cols, T.rows, 0.72);
      const c = kind === 2 ? PL.C.green : kind === 3 ? PL.C.pink : kind === 1 ? '#8a8a8a' : '#333';
      const fl = m.flash[k];
      ctx.fillStyle = c; ctx.globalAlpha = 0.55 + 0.45 * fl;
      ctx.fillRect(x, y + th + 3, tw, 2);
      ctx.globalAlpha = 1;
      ctx.font = PL.font(8.5, k === cur ? 700 : 400);
      ctx.fillStyle = k === cur ? '#f0f0f0' : 'rgba(255,255,255,0.45)';
      ctx.fillText(PL.pad(k + 1 + off), x, y + th + 15);
      // the state word only when the tile is wide enough (the coloured bar above carries it anyway)
      if (tw >= 64) {
        ctx.textAlign = 'right';
        ctx.fillStyle = kind === 3 ? PL.C.pink : kind === 2 ? 'rgba(169,219,192,0.8)' : 'rgba(255,255,255,0.3)';
        ctx.fillText(['—', 'partial', 'match', 'mismatch'][kind], x + tw, y + th + 15);
        ctx.textAlign = 'left';
      }
      if (k === cur) { ctx.strokeStyle = 'rgba(255,255,255,0.85)'; ctx.lineWidth = 1; ctx.strokeRect(x - 2.5, y - 2.5, tw + 5, th + 5); }
    }
  }

  /* ------------------------------------------------------------ dom: footer + css */
  function injectCSS() {
    if (document.getElementById('css-diff')) return;
    const st = document.createElement('style');
    st.id = 'css-diff';
    st.textContent = `
[data-panel="diff"] > .pf{display:flex;justify-content:space-between;gap:8px}
[data-panel="diff"] > .pf .df-l{color:var(--faint);overflow:hidden;text-overflow:ellipsis}
[data-panel="diff"] > .pf .df-a{cursor:pointer;transition:color .2s}
[data-panel="diff"] > .pf .df-a:hover{color:var(--fg)}
[data-panel="diff"] > .pf .df-r{color:var(--dim);flex:none}
[data-panel="diff"] canvas.fill{cursor:crosshair}`;
    document.head.appendChild(st);
  }
  function buildFoot(api) {
    const f = api.foot;
    f.textContent = '';
    const l = (S.footL = PL.el('span', 'df-l', f));
    l.appendChild(document.createTextNode('schematic fields · '));
    const a = PL.el('span', 'df-a', l, 'inspect source');
    a.title = 'select this paper everywhere';
    a.addEventListener('click', () => { if (S.paper >= 0) PL.bus.emit('select', { paper: S.paper, source: 'diff' }); });
    S.footR = PL.el('span', 'df-r', f, '');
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

  /* ------------------------------------------------------------ panel */
  PL.panel('diff', {
    fps: 30,
    init(api) {
      S.api = api;
      S.setMeta = metaFitter(api);
      injectCSS();
      buildFoot(api);
      S.cv = PL.panelCanvas(api.body);
      S.ctx = S.cv.ctx;
      pickLive();
      setPaper(S.live);
      S.A = targetA(); S.l2 = targetL2();
      for (let k = 0; k < S.hist.n; k++) S.hist.push(S.l2 * (1 + 0.06 * Math.sin(k * 0.21)));
      PL.bus.on('land', (d) => { if (d.role === 'review') { S.live = d.paper; S.liveAgent = d.agent; } });
      PL.bus.on('outcome', (d) => { if (d.paper === S.paper) S.kick = d.result === 'review' ? 1 : 0.4; });
      PL.bus.on('select', (d) => { busSel = d && typeof d.paper === 'number' ? d.paper : -1; });
      const c = S.cv.canvas;
      // offsetX/Y are canvas-relative: no layout read per mouse move
      c.addEventListener('mousemove', (e) => {
        const L = S.L;
        if (!L) return;
        const x = e.offsetX, y = e.offsetY;
        S.hover = null;
        for (let k = 0; k < L.maps; k++) {
          const lx = x - L.mapX[k], ly = y - L.mapYs[k];
          if (lx >= 0 && ly >= 0 && lx < L.mapW && ly < L.mapH) { S.hover = { i: Math.floor((lx / L.mapW) * L.cols), j: Math.floor((ly / L.mapH) * L.rows) }; break; }
        }
      });
      c.addEventListener('mouseleave', () => { S.hover = null; });
      // click: select the compared paper everywhere (click again to clear)
      c.addEventListener('click', () => { if (S.paper >= 0) PL.bus.emit('select', { paper: S.paper === selPaper() ? -1 : S.paper, source: 'diff' }); });
      S.lastReal = PL.time.real;
      S.t = 40 + (S.paper % 7) * 3;
    },
    expand() { S.cv.resize(); S.cv.dirty = true; },
    frame(dt, t, api) {
      const now = PL.time.real;
      const rdt = Math.min(0.1, Math.max(0, now - S.lastReal));
      S.lastReal = now;
      if (S.cv.dirty || !S.L) { S.cv.dirty = false; layout(); }
      DPR = S.cv.dpr;
      // between reviews the last compared paper stays up (S.live only moves on a review 'land')
      setPaper(shownPaper());
      S.t += dt * 0.9;
      if (S.wipe < 1) S.wipe = Math.min(1, S.wipe + rdt / 0.7);
      if (S.wipe >= 1) S.prevScene = null;
      // amplitude + residual follow the paper's review state; an outcome kicks it once
      let tA = targetA();
      if (S.kick) { tA = Math.max(tA, S.kick); S.kick = Math.max(0, S.kick - rdt * 0.6); }
      S.A = PL.damp(S.A, tA + 0.05 * Math.sin(S.t * 0.7), 2.2, rdt);
      S.l2 = Math.exp(PL.damp(Math.log(S.l2), Math.log(Math.max(1e-6, targetL2() * (1 + 0.08 * Math.sin(S.t * 1.7)))), 2.5, rdt));
      S.histAcc += dt;
      if (S.histAcc > 0.1) { S.histAcc = 0; S.hist.push(S.l2); }
      evaluate(S.t);
      // meta + footer
      const p = PL.sim.papers[S.paper];
      if (p) {
        // meta / footer strings are rebuilt only when what they show changes
        const ex = expoC(S.l2);
        if (p.scene !== S.metaSc || ex !== S.metaEx || S.cv.w !== S.metaW || api.expanded !== S.metaX) {
          S.metaSc = p.scene; S.metaEx = ex; S.metaW = S.cv.w; S.metaX = api.expanded;
          const sc = PL.pad(p.scene + 1);
          S.setMeta([`scene ${sc}/28 · L2 ${ex}`, `scene ${sc}/28`, `S${sc}/28`, `S${sc}`], S.cv.w);
        }
        if (p !== S.footP || p.method !== S.footM) {
          S.footP = p; S.footM = p.method;
          const f = `${p.id} · ${PL.sim.methods[p.method].id}`;
          if (f !== S.foot) { S.foot = f; S.footR.textContent = f; S.footFit = 0; }
        }
        if (!S.footFit) {
          // the caption wins: drop the paper/method tag when both don't fit on one line
          S.footFit = 1;
          S.footR.style.display = '';
          const l = S.footL;
          if (l) {
            // fractional widths: scrollWidth rounds away sub-pixel overflow that still triggers the ellipsis
            const rg = document.createRange();
            const over = () => { rg.selectNodeContents(l); return rg.getBoundingClientRect().width > l.getBoundingClientRect().width + 0.25; };
            l.firstChild.nodeValue = 'schematic fields · ';
            if (over()) S.footR.style.display = 'none';
            if (over()) l.firstChild.nodeValue = 'schematic · ';
          }
        }
      }
      draw();
    },
  });
})();
