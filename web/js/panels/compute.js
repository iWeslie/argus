/* =====================================================================
   ARGUS — COMPUTE panels (right rail)
     gpu        GPU / TENSOR CORES        132-SM heatmap (66 TPC pairs, hottest
                SM marked), util / tensor readouts + 45 s trace, VRAM meter,
                temp (amber > 78 °C, throttle) / power / SM clock / fan rows.
                Expanded: big SM grid with values, VRAM breakdown, live
                kernel table (incl. kernels of the methods agents are building),
                GPU processes (from the process table) and 45 s history charts.
     tokens     MODEL / TOKEN STREAM      tokens/s + trace, context-window meter
                (cached prefix in lavender, compaction flashes), cache-hit,
                TTFT, and a live transcript that types itself in: newest word
                bright + lavender birth tint, older words step down to faint,
                subword token boundaries under the newest words, tool calls.
                Headers follow real 'dispatch' events, tool results follow
                real 'outcome' events (green match / pink further review).
     attention  ATTENTION / HEAD ACTIVITY 12 x 12 layer x head heatmap (eases
                sim.attn.v toward attn.tgt each frame), focused head bracketed
                + leader into a 16 x 16 causal token->token pattern for that
                head (diagonal band + sink / stripe columns, evolving).
                Hover a head to preview it, click to pin.
     training   TRAINING / LOSS CURVE     whole-run loss (raw envelope + EMA)
                and eval val-loss on a log axis, lr schedule dashed on a
                secondary scale, epoch ticks, loss-spike marks, best-val
                marker, grad-norm trace with clip line, hover crosshair.
   Reads PL.sim.{gpu,model,attn,train,series,agents,papers,procs};
   bus: 'dispatch', 'outcome', 'select'.  Writes sim.attn.v (interpolation).
   Derived locally (deterministic): tensor history, TTFT variation, request
   counter, transcript sentences (from paper / method / equation data), head
   types + token patterns, pre-window training history (same loss/lr law as
   sim.js, with warm-up), kernel table, VRAM breakdown, GPU process memory.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const clamp = PL.clamp, lerp = PL.lerp, damp = PL.damp, noise1 = PL.noise1;
  const now = () => performance.now() / 1000;

  /* ================================================================ shared: css + text */
  const IDS = ['gpu', 'tokens', 'attention', 'training'];
  const ALL = ':is(' + IDS.map((id) => `[data-panel="${id}"]`).join(',') + ')';
  const CSS = `
${ALL} .cx-k{color:var(--dim)}
${ALL} .cx-v{color:var(--fg2)}
${ALL} .cx-v.b{color:#f4f4f4;font-weight:700}
${ALL} .cx-sep{color:var(--faint)}
${ALL} .cx-l{color:var(--lav)} ${ALL} .cx-a{color:var(--amber)} ${ALL} .cx-p{color:var(--pink)} ${ALL} .cx-g{color:var(--green)}
:is([data-panel="gpu"],[data-panel="attention"],[data-panel="training"]) > .pb canvas.fill{cursor:crosshair}
${ALL}.expanded > .pf{font-size:10px;margin-top:10px}
${ALL}.expanded > .ph .pm{font-size:10px}
`;
  function injectCSS() {
    if (document.getElementById('css-compute')) return;
    const s = document.createElement('style');
    s.id = 'css-compute';
    s.textContent = CSS;
    document.head.appendChild(s);
  }
  const setHTML = (el, s) => { if (el && el._h !== s) { el._h = s; el.innerHTML = s; } };
  const K = (s) => `<span class="cx-k">${s}</span>`;
  const V = (s, c) => `<span class="cx-v${c ? ' ' + c : ''}">${s}</span>`;
  const SEP = '<span class="cx-sep"> · </span>';
  const plain = (v) => v.replace(/<[^>]+>/g, '').replace(/&[a-z]+;/g, '_');
  /** header / title / footer / body widths cached by a ResizeObserver: per-frame code never reads layout */
  function geom(api) {
    if (api._cg) return api._cg;
    const g = (api._cg = { hw: 0, tw: 0, fw: 0, bw: 0 });
    const measure = () => {
      g.hw = api.header ? api.header.clientWidth : 0;
      g.tw = api.title ? api.title.scrollWidth : 0;
      g.fw = api.foot ? api.foot.clientWidth : 0;
      g.bw = api.body ? api.body.clientWidth : 0;
    };
    if (window.ResizeObserver) { const ro = new ResizeObserver(measure); for (const e of [api.header, api.title, api.foot, api.body]) if (e) ro.observe(e); }
    window.addEventListener('resize', measure);
    PL.bus.on('fontsready', measure);
    measure();
    return g;
  }
  /** devicePixelRatio changes fire no resize event: watch a resolution query (re-armed after each change) */
  function watchDpr(fn) {
    PL.bus.on('dpr', fn);                 // core.js re-fits PL.fitCanvas canvases and emits 'dpr'
    if (PL.refitCanvases || !window.matchMedia) return;
    const arm = () => {                   // fallback for an older core without the 'dpr' event
      try {
        const m = window.matchMedia(`(resolution: ${window.devicePixelRatio || 1}dppx)`);
        const h = () => { fn(); arm(); };
        if (m.addEventListener) m.addEventListener('change', h, { once: true }); else if (m.addListener) m.addListener(h);
      } catch (e) { /* no resolution media queries */ }
    };
    arm();
  }
  /* shared time crosshair (bus 'xhair' {age: s before now | null, source}) */
  const XH = { age: null, src: '', t: -9, lastEmit: 0, mine: '' };
  PL.bus.on('xhair', (e) => { XH.age = e && typeof e.age === 'number' && isFinite(e.age) ? e.age : null; XH.src = (e && e.source) || ''; XH.t = PL.time.real; if (XH.src !== XH.mine) XH.mine = ''; });
  const xhAge = (src) => (XH.age != null && XH.src !== src ? XH.age : null);
  function xhEmit(src, age) {
    // clears only what this panel set (a null from a panel that isn't hovered must not wipe another's)
    if (age == null) {
      if (XH.mine === src) { XH.mine = ''; if (PL.emitXhair) PL.emitXhair(null, src); else PL.bus.emit('xhair', { age: null, source: src }); }
      return;
    }
    XH.mine = src;
    if (PL.emitXhair) { PL.emitXhair(age, src); return; } // core throttles to 30 / s
    const t = performance.now();
    if (t - XH.lastEmit < 33) return;
    XH.lastEmit = t;
    PL.bus.emit('xhair', { age, source: src });
  }

  /** dim 1px crosshair at the age another panel is hovering; spx = px per second, xr = x of "now" */
  function xhDraw(src, ctx, xr, spx, y0, y1, xmin) {
    const a = xhAge(src);
    if (a == null) return;
    const x = Math.round(xr - a * spx);
    if (x < xmin) return;
    ctx.fillStyle = 'rgba(236,236,236,0.3)'; ctx.fillRect(x, y0, 1, y1 - y0);
  }
  const uptime = () => (PL.uptime ? PL.uptime() : PL.time.real);
  /** in-flight vocabulary shared by every panel: BUSY = dispatching + working agents (sim.stats, fallback: agent states) */
  function busyCount() {
    const st = sim.stats || {};
    if (typeof st.busy === 'number') return st.busy;
    let n = 0; for (const a of sim.agents) if (a.state === 'dispatch' || a.state === 'working') n++;
    return n;
  }
  function inFlight() {
    const st = sim.stats || {};
    if (typeof st.dispatching === 'number') return st.dispatching;
    let n = 0; for (const a of sim.agents) if (a.state === 'dispatch') n++;
    return n;
  }
  /** longest meta variant that fits beside the un-truncated title */
  function fitMeta(api, variants) {
    const g = geom(api);
    const hw = g.hw, tw = g.tw;
    const fs = api.expanded ? 10 : 8;
    const avail = Math.min(hw - tw - 10, hw * 0.55 - 2);
    const adv = fs * 0.6 + fs * 0.04;
    let pick = '';
    for (const v of variants) if (plain(v).length * adv <= avail) { pick = v; break; }
    setHTML(api.meta, pick);
  }
  /** footer: longest variant that fits the panel width */
  function fitFoot(api, variants) {
    const g = geom(api);
    const w = g.fw || g.bw;
    const fs = api.expanded ? 10 : 8;
    const adv = fs * 0.6 + fs * 0.03;
    let pick = variants[variants.length - 1];
    for (const v of variants) if (plain(v).length * adv <= w) { pick = v; break; }
    setHTML(api.foot, pick);
  }
  const grp = (n) => String(Math.round(n)).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  const pad3 = (n) => PL.pad(n, 3);
  const hl = (l, h) => `L${PL.pad(l + 1)}·H${PL.pad(h + 1)}`; // same format as the stage overlay

  /* ================================================================ shared: canvas atoms
     TEXT FLOOR: no canvas text in these panels renders below 7 CSS px (layouts drop or abbreviate
     labels instead); T / L / tw clamp the size so measurements and drawing always agree. */
  const FLOOR = 7;
  function T(ctx, s, x, y, size, weight, color, align) {
    if (size < FLOOR) size = FLOOR;
    ctx.font = PL.font(size, weight);
    ctx.fillStyle = color;
    ctx.textAlign = align || 'left';
    ctx.fillText(s, x, y);
  }
  const LSP = new Map();   // letter-spacing strings per size (built once)
  const lsOf = (sz) => { const k = Math.round(sz * 100); let v = LSP.get(k); if (v === undefined) { v = (sz * 0.09).toFixed(2) + 'px'; LSP.set(k, v); } return v; };
  /** uppercase instrument label with tracking */
  function L(ctx, s, x, y, size, color, align) {
    if (size < FLOOR) size = FLOOR;
    ctx.font = PL.font(size, 500);
    ctx.fillStyle = color || PL.C.dim;
    ctx.textAlign = align || 'left';
    ctx.letterSpacing = lsOf(size);
    ctx.fillText(s, align === 'right' ? x + size * 0.09 : x, y);
    ctx.letterSpacing = '0px';
  }
  /* text widths, cached per (string, size, weight): measureText allocates a TextMetrics object per call,
     and the deck layouts measure the same labels / readouts every frame. Bounded; cleared on font load. */
  const TWC = new Map();
  let twN = 0;
  PL.bus.on('fontsready', () => { TWC.clear(); twN = 0; });
  function tw(ctx, s, size, weight) {
    const sz = Math.max(FLOOR, size), wt = weight || 400;
    ctx.font = PL.font(sz, wt);
    let m = TWC.get(s);
    if (m === undefined) { if (twN > 1500) { TWC.clear(); twN = 0; } m = new Map(); TWC.set(s, m); twN++; }
    const k = Math.round(sz * 100) * 1000 + wt;
    let v = m.get(k);
    if (v === undefined) { v = ctx.measureText(s).width; m.set(k, v); }
    return v;
  }
  /* memoised number formatting: slot i keeps its last input and string, so a readout that did not
     change between frames costs no allocation (the strings were rebuilt every frame) */
  const MV = new Float64Array(96).fill(NaN), MS = new Array(96).fill('');
  function mfix(i, v, d) { if (MV[i] !== v) { MV[i] = v; MS[i] = v.toFixed(d); } return MS[i]; }
  function mfn(i, v, fn) { if (MV[i] !== v) { MV[i] = v; MS[i] = fn(v); } return MS[i]; }
  /* device-pixel snap shared by the four panels (DPRc is set at the start of each draw) */
  let DPRc = 2;
  const SNAP = (v) => Math.round(v * DPRc) / DPRc;
  /** big readout + small unit; returns the total width */
  function big(ctx, s, unit, x, y, size, color, align) {
    const us = Math.max(FLOOR, Math.round(size * 0.4));
    const w = tw(ctx, s, size, 700), uw = unit ? tw(ctx, unit, us, 500) + 2 : 0;
    const x0 = align === 'right' ? x - w - uw : x;
    T(ctx, s, x0, y, size, 700, color || '#f4f4f4');
    if (unit) T(ctx, unit, x0 + w + 2, y, us, 500, PL.C.dim);
    return w + uw;
  }
  function dotted(ctx, x0, x1, y, color, on = 1, off = 2) {
    ctx.fillStyle = color;
    for (let x = x0; x < x1; x += on + off) ctx.fillRect(x, y, Math.min(on, x1 - x), 1);
  }
  function dottedV(ctx, x, y0, y1, color, on = 1, off = 2) {
    ctx.fillStyle = color;
    for (let y = y0; y < y1; y += on + off) ctx.fillRect(x, y, 1, Math.min(on, y1 - y));
  }
  function brackets(ctx, x, y, w, h, len, color, t = 1) {
    ctx.fillStyle = color;
    ctx.fillRect(x, y, len, t); ctx.fillRect(x, y, t, len);
    ctx.fillRect(x + w - len, y, len, t); ctx.fillRect(x + w - t, y, t, len);
    ctx.fillRect(x, y + h - t, len, t); ctx.fillRect(x, y + h - len, t, len);
    ctx.fillRect(x + w - len, y + h - t, len, t); ctx.fillRect(x + w - t, y + h - len, t, len);
  }
  /** polyline of n samples of a ring series (ser.get(k0 + k), k = 0 oldest) anchored right; slots = samples per
   *  full width; frac = sub-sample scroll. Points go into pooled buffers (two per length, so the previous
   *  polyline of the same length stays valid while the next one is built). */
  const PTS = new Map();
  function sPts(n, ser, k0, x, y, w, h, lo, hi, slots, frac) {
    if (n < 2) return null;
    const step = w / Math.max(1, slots - 1), span = hi - lo || 1;
    let pool = PTS.get(n);
    if (!pool) { pool = { i: 0, a: new Float32Array(n * 2), b: new Float32Array(n * 2) }; PTS.set(n, pool); }
    pool.i ^= 1;
    const pts = pool.i ? pool.a : pool.b;
    const A = ser.a, N = ser.n, base = ser.i + k0, fr = frac || 0;
    for (let k = 0; k < n; k++) {
      let u = (A[(base + k) % N] - lo) / span;
      u = u < 0 ? 0 : u > 1 ? 1 : u;
      pts[k * 2] = x + w - (n - 1 - k + fr) * step;
      pts[k * 2 + 1] = y + h - u * h;
    }
    return pts;
  }
  function sStroke(ctx, pts, color, lw, fill, baseY) {
    if (!pts) return;
    const n = pts.length / 2;
    if (fill) {
      ctx.beginPath(); ctx.moveTo(pts[0], baseY);
      for (let k = 0; k < n; k++) ctx.lineTo(pts[k * 2], pts[k * 2 + 1]);
      ctx.lineTo(pts[(n - 1) * 2], baseY); ctx.closePath();
      ctx.fillStyle = fill; ctx.fill();
    }
    ctx.beginPath();
    for (let k = 0; k < n; k++) k ? ctx.lineTo(pts[k * 2], pts[k * 2 + 1]) : ctx.moveTo(pts[0], pts[1]);
    ctx.strokeStyle = color; ctx.lineWidth = lw || 1; ctx.lineJoin = 'round'; ctx.stroke();
  }
  function endDot(ctx, pts, color, s = 2) {
    if (!pts) return;
    const n = pts.length / 2;
    ctx.fillStyle = color;
    ctx.fillRect(pts[(n - 1) * 2] - s / 2, pts[(n - 1) * 2 + 1] - s / 2, s, s);
  }
  /** segmented meter. col(i, n) -> css for lit segment i */
  function segBar(ctx, x, y, w, h, f, o) {
    const seg = o.seg || 2, gap = o.gap != null ? o.gap : 1, sn = o.sn || ((v) => v);
    const n = Math.max(1, Math.floor((w + gap) / (seg + gap)));
    const pitch = (w + gap) / n;
    for (let i = 0; i < n; i++) {
      const x0 = sn(x + i * pitch), x1 = sn(x + (i + 1) * pitch - gap);
      const lit = clamp(f * n - i);
      if (lit <= 0.001) { ctx.globalAlpha = 1; ctx.fillStyle = o.off || '#1d1d1d'; }
      else { ctx.globalAlpha = 0.3 + 0.7 * lit; ctx.fillStyle = o.col ? o.col(i, n) : '#d4d4d4'; }
      ctx.fillRect(x0, y, Math.max(0.5, x1 - x0), h);
    }
    ctx.globalAlpha = 1;
  }
  /** grey ramp for heatmaps (index 0..63) */
  const GREY = [];
  for (let i = 0; i < 64; i++) { const g = Math.round(26 + 222 * Math.pow(i / 63, 1.1)); GREY.push(`rgb(${g},${g},${g})`); }
  const gcol = (v) => GREY[(clamp(v) * 63 + 0.5) | 0];
  /* rgb(...) strings cached by their 24-bit value; hex -> [r, g, b] cached per hex */
  const RGBS = new Map(), HEXRGB = new Map();
  const rgbOf = (hex) => { let v = HEXRGB.get(hex); if (!v) { v = PL.hexToRgb(hex); HEXRGB.set(hex, v); } return v; };
  function rgbStr(r, g, b) { const k = (r << 16) | (g << 8) | b; let v = RGBS.get(k); if (v === undefined) { v = `rgb(${r},${g},${b})`; RGBS.set(k, v); } return v; }
  const mix = (a, b, t) => { const A = rgbOf(a), B = rgbOf(b); return rgbStr(Math.round(lerp(A[0], B[0], t) * 255), Math.round(lerp(A[1], B[1], t) * 255), Math.round(lerp(A[2], B[2], t) * 255)); };
  const greyMix = (g, hex, t) => { const B = rgbOf(hex); return rgbStr(Math.round(lerp(g, B[0], t) * 255), Math.round(lerp(g, B[1], t) * 255), Math.round(lerp(g, B[2], t) * 255)); };
  function track(st, cvs) {
    st.mx = st.my = -1;
    cvs.addEventListener('mousemove', (e) => { const r = cvs.getBoundingClientRect(); st.mx = e.clientX - r.left; st.my = e.clientY - r.top; });
    cvs.addEventListener('mouseleave', () => { st.mx = st.my = -1; });
  }
  /** framed chart for expanded views: title, dotted grid with left labels, x labels. Returns the plot rect. */
  function chartFrame(ctx, r, o, sn) {
    const C = PL.C, fs = o.fs || 9;
    if (o.title) L(ctx, o.title, r.x, r.y + fs, fs, C.dim);
    if (o.right) T(ctx, o.right, r.x + r.w, r.y + fs, fs, 400, o.rightC || C.fg2, 'right');
    const top = r.y + (o.title ? fs + 9 : 2), bot = r.y + r.h - (o.xl ? fs + 7 : 0);
    const gx = r.x + (o.gut != null ? o.gut : 34);
    const P = { x: gx, y: top, w: r.x + r.w - gx, h: bot - top };
    const map = o.map || ((v) => (v - o.lo) / (o.hi - o.lo));
    ctx.font = PL.font(fs - 0.5, 400);
    for (const v of o.ticks || []) {
      const y = sn(P.y + P.h - map(v) * P.h);
      if (y < P.y - 0.5 || y > P.y + P.h + 0.5) continue;
      dotted(ctx, P.x, P.x + P.w, y, '#242424', 1, 3);
      T(ctx, o.fmt ? o.fmt(v) : String(v), P.x - 6, y + 3, fs - 0.5, 400, C.faint, 'right');
    }
    ctx.fillStyle = '#333'; ctx.fillRect(P.x, sn(P.y + P.h), P.w, 1);
    ctx.fillStyle = '#262626'; ctx.fillRect(sn(P.x), P.y, 1, P.h);
    if (o.xl) for (const [f, s] of o.xl) {
      const x = P.x + f * P.w;
      ctx.fillStyle = '#333'; ctx.fillRect(sn(x), sn(P.y + P.h) + 1, 1, 3);
      T(ctx, s, clamp(x, P.x + 14, P.x + P.w - 14), P.y + P.h + fs + 5, fs - 0.5, 400, C.faint, 'center');
    }
    return P;
  }
  /** full-length local mirror of a sim series; history older than the sim's buffer is backfilled deterministically */
  function mirror(src, seed, lo, hi, amp) {
    const n = src.n, cnt = Math.min(src.count, n), out = new PL.Series(n, 0);
    const first = cnt ? src.get(n - cnt) : (lo + hi) / 2;
    for (let k = 0; k < n - cnt; k++) {
      const back = n - cnt - k;
      const e = 1 - Math.exp(-back / 14);
      // slow, damped-looking wander (the sim's own signals are exponentially smoothed)
      out.push(clamp(first + amp * e * (0.8 * noise1(k * 0.045, seed) + 0.3 * noise1(k * 0.13, seed + 1) + 0.06 * noise1(k * 0.6, seed + 2)), lo, hi));
    }
    for (let k = 0; k < cnt; k++) out.push(src.get(n - cnt + k));
    return out;
  }

  /* ================================================================ GPU */
  const GP = { cv: null, api: null, mx: -1, my: -1, tick: -1, pushT: -0, frac: -0, util: null, temp: null, tens: null, pow: null, hov: -1, flash: new Float32Array(66), last: -0, txt: false, xh: null };
  const GPU_PROC = { python3: 6, ipykernel: 3, ollama: 4, tensorboard: 0.4, 'jupyter-lab': 0.3, 'pytest-worker': 1.2, 'Chrome Helper (GPU)': 0.5, WindowServer: 0.35, ffmpeg: 0.6, nvcc: 0.2 };
  const KERNELS = [
    ['sm90_xmma_gemm_bf16bf16_bf16f32_f32_tn_n_tilesize128x256x64_warpgroupsize2x1x1', 0.25, '132×2×1', 96],
    ['flash_fwd_kernel<Flash_fwd_kernel_traits<128,128,64,4,bf16>>', 0.17, '8×32×16', 47],
    ['flash_bwd_dq_dk_dv_loop_seqk_parallel_kernel<128,bf16>', 0.12, '8×32×16', 88],
    ['cutlass::Kernel<cutlass_90_tensorop_bf16_s16816gemm_256x128_32x3_tn>', 0.09, '66×4×1', 72],
    ['ncclDevKernel_AllReduce_Sum_bf16_RING_LL', 0.07, '24×1×1', 214],
    ['triton_red_fused_native_layer_norm_0', 0.05, '4096×1×1', 18],
    ['vectorized_elementwise_kernel<4,GeluCUDAKernelImpl>', 0.04, '2048×1×1', 12],
    ['multi_tensor_apply_kernel<AdamFunctor<bf16>>', 0.03, '320×1×1', 34],
    ['at::native::reduce_kernel<512,1,ReduceOp<float>>', 0.025, '1024×1×1', 9],
  ];
  const MKERN = ['advect', 'project', 'jacobi', 'p2g', 'g2p', 'step'];

  function gpuInit(api) {
    GP.api = api;
    GP.cv = PL.panelCanvas(api.body);
    track(GP, GP.cv.canvas);
    const S = sim.series;
    GP.util = mirror(S.gpu, 801, 0.05, 0.99, 0.18);
    GP.temp = mirror(S.gpuTemp, 802, 30, 90, 4);
    GP.tens = new PL.Series(GP.util.n, 0);
    GP.pow = new PL.Series(GP.util.n, 0);
    for (let k = 0; k < GP.util.n; k++) {
      const u = GP.util.get(k);
      GP.tens.push(clamp(u * 0.92 + 0.04 * noise1(k * 0.3, 5)));
      GP.pow.push(120 + u * 540 + 14 * noise1(k * 0.2, 9));
    }
    GP.tick = sim.tick; GP.pushT = sim.t;
    // a job landing on its paper launches work: pulse the TPC pair it is scheduled on
    PL.bus.on('land', (d) => { if (d && d.paper >= 0) GP.flash[(d.paper * 7 + d.agent * 11) % 66] = 1; });
    gpuText(api);
  }
  function gpuTicks() {
    if (sim.tick === GP.tick) return;
    const m = clamp(sim.tick - GP.tick, 1, GP.util.n), S = sim.series, g = sim.gpu;
    for (let k = m - 1; k >= 0; k--) {
      const u = S.gpu.last(k);
      GP.util.push(u); GP.temp.push(S.gpuTemp.last(k));
      GP.tens.push(k === 0 ? g.tensor : clamp(u * 0.92));
      GP.pow.push(k === 0 ? g.power : 120 + u * 540);
    }
    GP.tick = sim.tick; GP.pushT = sim.t;
    GP.txt = true; // footer / meta are written after the canvas pass
  }
  const kernRate = () => 18000 + sim.gpu.util * 46000 * (1 + 0.08 * noise1(sim.t * 0.6, 811));
  function gpuText(api) {
    const g = sim.gpu;
    fitMeta(api, [`${V(g.name)}${SEP}${V(g.memTotal)} GB HBM3`, V(g.name), V(g.name.split(' ')[0])]);
    const thr = g.temp > 78;
    const base = `${K('mem')} ${V(grp(g.memClock))} MHz${SEP}${K('kern')} ${V(PL.si(kernRate(), 1))}/s`;
    fitFoot(api, [
      `${base}${SEP}${K('pcie')} ${V('5.0')} ×16${SEP}${K('ecc')} ${V('0')}${thr ? SEP + V('THERMAL THROTTLE', 'cx-a') : ''}`,
      `${base}${SEP}${K('ecc')} ${V('0')}${thr ? SEP + V('THROTTLE', 'cx-a') : ''}`,
      `${base}${thr ? SEP + V('THROTTLE', 'cx-a') : ''}`,
      base,
    ]);
  }
  /** pitch for the 12 x 11 SM grid (columns paired into TPCs) inside maxW x maxH */
  function heatFit(maxW, maxH) {
    let gap = 1, tg = 1;
    let p = Math.min((maxH + gap) / 11, (maxW + gap - 5 * tg) / 12);
    if (p >= 18) { gap = 2; tg = 4; p = Math.min((maxH + gap) / 11, (maxW + gap - 5 * tg) / 12); }
    else if (p < 5) { tg = 0; p = Math.min((maxH + gap) / 11, (maxW + gap) / 12); }
    return { p, gap, tg, w: 12 * p - gap + 5 * tg, h: 11 * p - gap };
  }
  /* SM grid cell boxes, per column / row (12 + 11 snaps instead of 4 per cell; no per-cell arrays) */
  const SMX = new Float64Array(12), SMW = new Float64Array(12), SMY = new Float64Array(11), SMH = new Float64Array(11);
  const NUM100 = []; for (let i = 0; i <= 100; i++) NUM100.push(String(i));
  function drawSM(ctx, x, y, hf, sn, o) {
    const g = sim.gpu, sm = g.sm, C = PL.C, thr = g.temp > 78;
    const p = hf.p, gap = hf.gap, tg = hf.tg;
    for (let c = 0; c < 12; c++) { const xc = x + c * p + (c >> 1) * tg; SMX[c] = sn(xc); SMW[c] = sn(xc + p - gap) - SMX[c]; }
    for (let r = 0; r < 11; r++) { SMY[r] = sn(y + r * p); SMH[r] = sn(y + r * p + p - gap) - SMY[r]; }
    let hot = 0;
    for (let k = 1; k < sm.length; k++) if (sm[k] > sm[hot]) hot = k;
    let hov = -1;
    const mx = GP.mx, my = GP.my;
    const vals = o && o.values && p >= 22;
    for (let k = 0; k < 132; k++) {
      const r = (k / 12) | 0, c = k % 12;
      const x0 = SMX[c], y0 = SMY[r], w = SMW[c], h = SMH[r];
      const v = sm[k];
      // top of the ramp held at ~#dcdcdc so the white hottest / hover outlines stay the brightest marks
      ctx.fillStyle = thr && v > 0.86 ? greyMix(0.2 + 0.7 * v, C.amber, 0.55) : gcol(0.03 + 0.85 * Math.pow(v, 1.8));
      ctx.fillRect(x0, y0, Math.max(1, w), Math.max(1, h));
      if (mx >= x0 - tg && mx < x0 + w + gap && my >= y0 && my < y0 + h + gap) hov = k;
      if (vals) {
        const sv = NUM100[Math.max(0, Math.min(100, Math.round(v * 100)))];
        T(ctx, sv, x0 + w / 2, y0 + h / 2 + 3.5, Math.min(10, p * 0.36), 500, 0.03 + 0.85 * Math.pow(v, 1.8) > 0.5 ? 'rgba(0,0,0,0.72)' : 'rgba(255,255,255,0.4)', 'center');
      }
    }
    // hottest SM: crisp outline one pixel outside the cell
    {
      const r = (hot / 12) | 0, c = hot % 12;
      ctx.strokeStyle = thr ? C.amber : '#f4f4f4'; ctx.lineWidth = 1;
      ctx.strokeRect(SMX[c] - 1.5, SMY[r] - 1.5, SMW[c] + 3, SMH[r] + 3);
    }
    if (hov >= 0) {
      const r = (hov / 12) | 0, c = hov % 12;
      const x0 = SMX[c], y0 = SMY[r], w = SMW[c], h = SMH[r];
      ctx.strokeStyle = 'rgba(240,240,240,0.9)'; ctx.lineWidth = 1;
      ctx.strokeRect(x0 - 1.5, y0 - 1.5, w + 3, h + 3);
      // crosshair ticks on the grid edges
      ctx.fillStyle = '#9a9a9a';
      ctx.fillRect(x0, y - 3, w, 1); ctx.fillRect(x - 3, y0, 1, h);
    }
    // TPC launch pulses
    for (let t = 0; t < 66; t++) {
      const f = GP.flash[t];
      if (f < 0.03) continue;
      const r = (t / 6) | 0, c = (t % 6) * 2;
      const x0 = SMX[c], y0 = SMY[r];
      ctx.globalAlpha = Math.min(1, f * 1.1);
      ctx.strokeStyle = '#f4f4f4'; ctx.lineWidth = 1;
      ctx.strokeRect(x0 - 1.5, y0 - 1.5, SMX[c + 1] + SMW[c + 1] - x0 + 3, SMY[r] + SMH[r] - y0 + 3);
      ctx.globalAlpha = 1;
    }
    GP.hov = hov;
    return hot;
  }
  /* the four readout rows: reused objects, value strings re-formatted only when the value changes */
  const GROWS = [{ k: 'TEMP', v: '', c: '', viz: 'temp' }, { k: 'POWER', v: '', c: '', viz: 'power' }, { k: 'SM CLK', v: '', c: '', viz: 'clock' }, { k: 'FAN', v: '', c: '', viz: 'fan' }];
  const fmtTempC = (v) => v.toFixed(1) + '°C', fmtW = (v) => v + ' W', fmtPct = (v) => v + '%';
  function gpuRows() {
    const g = sim.gpu, C = PL.C, thr = g.temp > 78, R = GROWS;
    R[0].v = mfn(0, g.temp, fmtTempC); R[0].c = thr ? C.amber : C.fg;
    R[1].v = mfn(1, Math.round(g.power), fmtW); R[1].c = C.fg;
    R[2].v = mfn(2, g.clock, grp); R[2].c = thr ? C.amber : C.fg;
    R[3].v = mfn(3, Math.round(g.fan * 100), fmtPct); R[3].c = C.fg;
    return R;
  }
  function gpuViz(ctx, kind, x, y, w, h, sn) {
    const g = sim.gpu, C = PL.C;
    if (kind === 'temp') {
      // auto-ranged around the last 45 s (≥ 8 °C span) so small thermal drifts stay visible
      const S = GP.temp, n = S.n;
      let mn = 1e9, mxv = -1e9;
      for (let k = 0; k < n; k++) { const v = S.get(k); if (v < mn) mn = v; if (v > mxv) mxv = v; }
      const mid = (mn + mxv) / 2, span = Math.max(8, (mxv - mn) * 1.3);
      const lo = mid - span / 2, hi = mid + span / 2;
      const ty = sn(y + h - ((78 - lo) / (hi - lo)) * h);
      const inR = ty >= y - 1 && ty <= y + h + 1;
      if (inR) dotted(ctx, x, x + w, ty, 'rgba(232,203,152,0.4)', 1, 2);
      const pts = sPts(n, S, 0, x, y, w, h, lo, hi, n, GP.frac);
      ctx.save(); ctx.beginPath(); ctx.rect(x, y - 2, w, h + 3); ctx.clip();
      sStroke(ctx, pts, '#b8b8b8', 1);
      if (ty > y - 2) { ctx.beginPath(); ctx.rect(x, y - 2, w, Math.min(h + 3, ty - y + 2)); ctx.clip(); sStroke(ctx, pts, C.amber, 1); }
      ctx.restore();
      endDot(ctx, pts, g.temp > 78 ? C.amber : '#f4f4f4');
    } else if (kind === 'power') {
      SEGO.sn = sn; SEGO.col = PWR_COL;
      segBar(ctx, x, y + h - 4, w, 4, g.power / g.powerCap, SEGO);
    } else if (kind === 'clock') {
      const lo = 1000, hi = 2000, f = clamp((g.clock - lo) / (hi - lo));
      dotted(ctx, x, x + w, sn(y + h - 2), '#3a3a3a', 1, 2);
      ctx.fillStyle = '#2c2c2c'; ctx.fillRect(sn(x + w * 0.98), y + h - 5, 1, 5); // boost ceiling
      ctx.fillStyle = '#9a9a9a'; ctx.fillRect(x, sn(y + h - 2), w * f, 1);
      ctx.fillStyle = g.temp > 78 ? C.amber : '#f4f4f4'; ctx.fillRect(sn(x + w * f) - 1, y + h - 5, 2, 5);
    } else if (kind === 'fan') {
      SEGO.sn = sn; SEGO.col = FAN_COL;
      segBar(ctx, x, y + h - 4, w, 4, g.fan, SEGO);
    }
  }
  function kvRows(ctx, rows, x, y0, w, pitch, sn, fs, nRows) {
    fs = fs || 7.5;
    const labW = Math.round(fs * 3.9), valW = Math.round(fs * 4.6);
    const nr = nRows == null ? rows.length : Math.min(nRows, rows.length);
    for (let i = 0; i < nr; i++) {
      const it = rows[i], y = y0 + i * pitch;
      L(ctx, it.k, x, y, fs - 1, PL.C.dim);
      T(ctx, it.v, x + labW + valW, y, fs, 500, it.c, 'right');
      const vx = x + labW + valW + 6, vw = x + w - vx;
      if (vw >= 14) gpuViz(ctx, it.viz, vx, y - fs + 1.5, vw, fs - 1.5, sn);
    }
  }
  function gpuReadout(ctx, x, w, size, sn) {
    const g = sim.gpu, C = PL.C;
    L(ctx, 'UTIL', x, 7, 7);
    const yb = 9 + Math.round(size * 0.8);
    big(ctx, mfix(4, g.util * 100, 1), '%', x, yb, size);
    const showT = w >= 96;
    if (showT) {
      L(ctx, 'TENSOR', x + w, 7, 7, C.dim, 'right');
      big(ctx, mfix(5, g.tensor * 100, 1), '%', x + w, yb, Math.max(9, Math.round(size * 0.5)), '#cfcfcf', 'right');
    }
    return yb;
  }
  function gpuSpark(ctx, x, y, w, h) {
    const S = GP.util, n = S.n, m = Math.min(n, Math.max(16, Math.floor(w * 1.2)));
    ctx.fillStyle = '#262626'; ctx.fillRect(x, y + h, w, 1);
    const tp = sPts(m, GP.tens, n - m, x, y, w - 2, h, 0, 1, m, GP.frac);
    sStroke(ctx, tp, '#555', 1);
    const pts = sPts(m, S, n - m, x, y, w - 2, h, 0, 1, m, GP.frac);
    sStroke(ctx, pts, '#d6d6d6', 1, 'rgba(255,255,255,0.07)', y + h);
    endDot(ctx, pts, '#f4f4f4');
    xhDraw('gpu', ctx, x + w - 2, ((w - 2) / Math.max(1, m - 1)) * 4, y, y + h, x);
  }
  const fmtGB = (v) => ` / ${v} GB`;
  const VRAM_COL = (i, n) => (i / n > 0.9 ? PL.C.amber : '#d6d6d6');
  const PWR_COL = (i, n) => (i / n > 0.86 ? PL.C.amber : '#d2d2d2'), FAN_COL = () => '#a8a8a8';
  const SEGO = { seg: 2, gap: 1, sn: SNAP, col: null };   // reused segBar options
  function gpuVram(ctx, x, y, w, sn) {
    const g = sim.gpu, C = PL.C;
    L(ctx, 'VRAM', x, y + 6, 6.5);
    const tot = mfn(6, g.memTotal, fmtGB);
    T(ctx, mfix(7, g.memUsed, 1), x + w - tw(ctx, tot, 7, 400), y + 6, 7.5, 500, C.fg, 'right');
    T(ctx, tot, x + w, y + 6, 7, 400, C.dim, 'right');
    const f = g.memUsed / g.memTotal;
    SEGO.sn = sn; SEGO.col = VRAM_COL;
    segBar(ctx, x, y + 9, w, 4, f, SEGO);
  }
  const PCT100 = NUM100.map((v) => v + '%'), MAXS = [];
  function heatHeader(ctx, x, y, w, hot) {
    const C = PL.C, g = sim.gpu;
    if (GP.hov >= 0) {
      T(ctx, `SM ${pad3(GP.hov)}`, x, y, 7, 700, '#f4f4f4');
      T(ctx, `TPC ${PL.pad(GP.hov >> 1)}  ${Math.round(g.sm[GP.hov] * 100)}%`, x + w, y, 7, 500, C.fg2, 'right');
      return;
    }
    const s = PCT100[Math.max(0, Math.min(100, Math.round(g.sm[hot] * 100)))], m = MAXS[hot] || (MAXS[hot] = `max ${pad3(hot)} `);
    const sw = tw(ctx, s, 7, 500), mw = tw(ctx, m, 6.5, 400);
    T(ctx, s, x + w, y, 7, 500, g.temp > 78 ? C.amber : '#f4f4f4', 'right');
    T(ctx, m, x + w - sw, y, 6.5, 400, C.dim, 'right');
    const lab = w - sw - mw >= 44 ? 'SM × 132' : w - sw - mw >= 20 ? '132' : '';
    if (lab) L(ctx, lab, x, y, 6.5);
  }

  function gpuDraw(api) {
    const cv = GP.cv, ctx = cv.ctx, W = cv.w, H = cv.h;
    DPRc = cv.dpr;
    const sn = SNAP;
    ctx.clearRect(0, 0, W, H);
    if (W < 70 || H < 44) return;
    GP.frac = clamp((sim.t - GP.pushT) / 0.25, 0, 1);
    if (api.expanded) return gpuExpanded(ctx, W, H, sn);
    const rows = gpuRows();
    if (W >= H * 1.5) {
      /* ---- wide: readout column | SM grid */
      const hdr = 10;
      const hf = heatFit(Math.round(W * 0.45), H - hdr);
      const hx = sn(W - hf.w), hy = sn(H - hf.h);
      const hot = drawSM(ctx, hx, hy, hf, sn);
      heatHeader(ctx, hx, hy - 4, hf.w, hot);
      const LW = hx - 14;
      const size = Math.round(clamp(Math.min(H * 0.2, LW * 0.17), 12, 24));
      const yb = gpuReadout(ctx, 0, LW, size, sn);
      const rowH = 9.5;
      let nk = 4, sh = 0;
      for (; nk >= 0; nk--) { sh = H - (yb + 6) - 15 - nk * rowH - 6; if (sh >= 10) break; }
      nk = Math.max(0, nk);
      const sy = yb + 6;
      if (sh >= 6) gpuSpark(ctx, 0, sy, LW, Math.min(sh, 26));
      const vy = sy + Math.min(sh, 26) + 4;
      gpuVram(ctx, 0, vy, LW, sn);
      const ky = vy + 15 + 4 + 7;
      const pitch = nk > 1 ? Math.min(11, (H - 1 - ky) / (nk - 1)) : rowH;
      kvRows(ctx, rows, 0, ky, LW, pitch, sn, 0, nk);
    } else {
      /* ---- tall: readout + trace on top, SM grid | rows, VRAM at the bottom */
      const size = Math.round(clamp(Math.min(H * 0.15, W * 0.12), 12, 26));
      const yb = gpuReadout(ctx, 0, W, size, sn);
      const sh = clamp(H * 0.1, 8, 22);
      gpuSpark(ctx, 0, yb + 5, W, sh);
      const top = yb + 5 + sh + 14, bot = H - 19;
      const hf = heatFit(W * 0.6, bot - top);
      const hot = drawSM(ctx, 0, sn(top), hf, sn);
      heatHeader(ctx, 0, top - 4, hf.w, hot);
      const kx = hf.w + 12, kw = W - kx;
      if (kw >= 60) {
        const fs = 7.5, pitch = Math.min(22, (hf.h - 2) / 4);
        kvRows(ctx, rows, kx, top + 7 + (hf.h - pitch * 3 - 7) / 2, kw, pitch, sn, fs);
      }
      gpuVram(ctx, 0, H - 14, W, sn);
    }
  }

  function gpuKernels() {
    const t = sim.t, g = sim.gpu;
    const list = KERNELS.map(([name, share, grid, us], i) => ({ name, grid, share: share * (1 + 0.4 * noise1(t * 0.23, 820 + i)), us: us * (1 + 0.18 * noise1(t * 0.5, 840 + i)), occ: clamp(0.38 + 0.52 * g.util + 0.08 * noise1(t * 0.4, 860 + i)), m: false }));
    for (const a of sim.agents) {
      if (a.state !== 'working' || (a.role !== 'build' && a.role !== 'review')) continue;
      const p = sim.papers[a.paper]; if (!p) continue;
      const meth = PL.DATA.METHODS[p.method];
      list.push({ name: `${meth}::${MKERN[(p.i + a.i) % MKERN.length]}_kernel<256>  ${p.id}`, grid: `${64 + (p.i % 4) * 32}×${8 + (a.i % 3) * 8}×1`, share: 0.03 + 0.05 * a.progress, us: 20 + 140 * (0.5 + 0.5 * noise1(t * 0.3, 870 + a.i)), occ: clamp(0.45 + 0.4 * g.util), m: true, col: a.color });
    }
    let tot = 0; for (const k of list) tot += k.share;
    for (const k of list) k.share /= tot;
    return list.sort((a, b) => b.share - a.share);
  }
  function gpuProcs() {
    const g = sim.gpu, rows = [];
    let wsum = 0;
    for (const p of sim.procs) {
      const w = GPU_PROC[p.name]; if (!w) continue;
      const ww = w * (0.4 + p.mem / 2600);
      rows.push({ p, w: ww }); wsum += ww;
    }
    for (const r of rows) r.gb = (g.memUsed - 1.2) * r.w / (wsum || 1);
    return rows.sort((a, b) => b.gb - a.gb);
  }
  /* ---- expanded GPU, assembled from rect-based blocks (landscape or portrait arrangement) */
  function gxReadouts(ctx, x0, y0, w, h, sn) {
    const g = sim.gpu, C = PL.C, thr = g.temp > 78, X = x0 + w;
    L(ctx, 'UTILIZATION', x0, y0 + 10, 10);
    big(ctx, (g.util * 100).toFixed(1), '%', x0, y0 + 66, 56);
    L(ctx, 'TENSOR CORES', x0, y0 + 92, 9);
    big(ctx, (g.tensor * 100).toFixed(1), '%', x0, y0 + 118, 24, '#d8d8d8');
    const sx = x0 + w * 0.5;
    L(ctx, 'SM ACTIVE', sx, y0 + 92, 9);
    let act = 0; for (let k = 0; k < 132; k++) if (g.sm[k] > 0.25) act++;
    big(ctx, String(act), '/132', sx, y0 + 118, 24, '#d8d8d8');
    const rows = [
      ['TEMP', g.temp.toFixed(1) + ' °C', thr ? C.amber : C.fg],
      ['HOTSPOT', (g.temp + 7.4 + 1.5 * noise1(sim.t * 0.4, 880)).toFixed(1) + ' °C', g.temp + 7.4 > 85 ? C.amber : C.fg2],
      ['HBM TEMP', (g.temp - 6 + 0.3 * g.util * 10).toFixed(1) + ' °C', C.fg2],
      ['POWER', `${Math.round(g.power)} / ${g.powerCap} W`, g.power / g.powerCap > 0.86 ? C.amber : C.fg],
      ['SM CLOCK', grp(g.clock) + ' MHz', thr ? C.amber : C.fg],
      ['MEM CLOCK', grp(g.memClock) + ' MHz', C.fg2],
      ['FAN', Math.round(g.fan * 100) + ' %', C.fg2],
      ['PCIe', `Gen5 ×16 · ${(8 + 30 * g.util * (0.7 + 0.3 * noise1(sim.t, 881))).toFixed(1)} GB/s`, C.fg2],
      ['NVLINK', `18 links · ${Math.round(120 + 600 * g.util * (0.6 + 0.4 * noise1(sim.t * 0.7, 882)))} GB/s`, C.fg2],
      ['KERNELS', PL.si(kernRate(), 1) + ' launches/s', C.fg2],
      ['ECC', '0 corr · 0 uncorr', C.fg2],
      ['THROTTLE', thr ? 'thermal · −' + Math.round((g.temp - 78) * 40) + ' MHz' : 'none', thr ? C.amber : C.green],
    ];
    const bot = y0 + h, vramH = 112;
    let y = y0 + 148;
    for (const [k, v, c] of rows) {
      if (y > bot - vramH) break;
      L(ctx, k, x0, y, 9);
      T(ctx, v, X, y, 10.5, 500, c, 'right');
      ctx.fillStyle = '#181818'; ctx.fillRect(x0, sn(y + 5), w, 1);
      y += 18;
    }
    // VRAM breakdown (weights fixed, kv cache follows the model's context use)
    const vy = y + 16;
    L(ctx, 'VRAM', x0, vy, 9);
    T(ctx, `${g.memUsed.toFixed(1)} / ${g.memTotal} GB`, X, vy, 10.5, 500, C.fg, 'right');
    const kv = clamp((sim.model.ctxUsed / sim.model.ctxMax) * 16, 2, 16);
    const wts = 26.4, rest = Math.max(0, g.memUsed - wts - kv);
    const parts = [['weights', wts, '#e0e0e0'], ['kv cache', kv, C.lav], ['activations', rest * 0.72, '#8c8c8c'], ['workspace', rest * 0.28, '#4e4e4e']];
    let x = x0; const by = vy + 8;
    ctx.fillStyle = '#1b1b1b'; ctx.fillRect(x0, by, w, 9);
    for (const [, v, c] of parts) { const ww = (v / g.memTotal) * w; ctx.fillStyle = c; ctx.fillRect(sn(x), by, Math.max(1, sn(x + ww) - sn(x) - 1), 9); x += ww; }
    let ly = by + 24;
    for (const [k, v, c] of parts.concat([['free', g.memTotal - g.memUsed, '#1b1b1b']])) {
      ctx.fillStyle = c; ctx.fillRect(x0, ly - 7, 7, 7);
      if (k === 'free') { ctx.strokeStyle = '#3a3a3a'; ctx.strokeRect(x0 + 0.5, ly - 6.5, 6, 6); }
      T(ctx, k, x0 + 12, ly, 9.5, 400, C.dim);
      T(ctx, v.toFixed(1) + ' GB', X, ly, 9.5, 500, C.fg2, 'right');
      ly += 14;
    }
    // per-GPC load (SMs partitioned 16/17 per GPC, in grid order)
    ly += 16;
    if (ly + 8 * 13 < bot + 10) {
      L(ctx, 'GPC LOAD', x0, ly, 9); T(ctx, 'mean of SMs', X, ly, 9, 400, C.faint, 'right');
      ly += 15;
      for (let q = 0; q < 8; q++) {
        const a = Math.floor((q * 132) / 8), b = Math.floor(((q + 1) * 132) / 8);
        let s = 0; for (let k = a; k < b; k++) s += g.sm[k];
        const m = s / (b - a);
        T(ctx, 'GPC' + q, x0, ly, 9, 400, C.faint);
        segBar(ctx, x0 + 40, ly - 6, w - 76, 6, m, { seg: 2, gap: 1, sn, col: (i, n) => (i / n > 0.9 ? (thr ? C.amber : '#f0f0f0') : '#bdbdbd') });
        T(ctx, Math.round(m * 100) + '%', X, ly, 9, 500, C.fg2, 'right');
        ly += 13;
      }
    }
  }
  function gxGrid(ctx, bx, by, bw, bh, sn) {
    const g = sim.gpu, C = PL.C, thr = g.temp > 78;
    L(ctx, 'STREAMING MULTIPROCESSORS', bx, by + 10, 10);
    if (bw > 380) T(ctx, '132 SM · 66 TPC · 8 GPC', bx + bw, by + 10, 9.5, 400, C.faint, 'right');
    const gy = by + 40, gx = bx + 30;
    const hf = heatFit(bw - 30, bh - 40 - 46);
    const ox = gx + Math.max(0, (bw - 30 - hf.w) / 2);
    for (let c = 0; c < 12; c++) T(ctx, String(c), ox + c * hf.p + (c >> 1) * hf.tg + (hf.p - hf.gap) / 2, gy - 6, 8.5, 400, C.faint, 'center');
    for (let r = 0; r < 11; r++) T(ctx, pad3(r * 12), ox - 8, gy + r * hf.p + (hf.p - hf.gap) / 2 + 3, 8.5, 400, C.faint, 'right');
    for (let t = 0; t < 6; t++) { const x = ox + t * 2 * hf.p + t * hf.tg; ctx.fillStyle = '#333'; ctx.fillRect(sn(x), gy + hf.h + 6, sn(2 * hf.p - hf.gap), 1); if (hf.p >= 14) T(ctx, 'TPC', x + hf.p - hf.gap / 2, gy + hf.h + 17, 8, 400, '#3e3e3e', 'center'); }
    const hot = drawSM(ctx, sn(ox), gy, hf, sn, { values: true });
    const ly = gy + hf.h + 34;
    const hv = GP.hov >= 0 ? GP.hov : hot;
    const lab = `${GP.hov >= 0 ? 'SM' : 'HOTTEST SM'} ${pad3(hv)} · TPC ${PL.pad(hv >> 1)} · ${(g.sm[hv] * 100).toFixed(1)}%`;
    if (hf.w > 360) {
      for (let i = 0; i < 64; i++) { ctx.fillStyle = GREY[i]; ctx.fillRect(ox + 26 + i * 2, ly - 7, 2, 7); }
      T(ctx, '0%', ox + 22, ly, 9, 400, C.faint, 'right'); T(ctx, '100%', ox + 26 + 132, ly, 9, 400, C.faint);
    }
    T(ctx, lab, ox + hf.w, ly, 10, 700, GP.hov >= 0 ? '#f4f4f4' : thr ? C.amber : C.fg2, 'right');
  }
  function gxKernels(ctx, cx, y0, cw, h, sn) {
    const C = PL.C, X = cx + cw;
    L(ctx, 'KERNELS · LIVE', cx, y0 + 10, 10);
    T(ctx, PL.si(kernRate(), 1) + ' launches/s', X, y0 + 10, 9.5, 400, C.faint, 'right');
    const ks = gpuKernels();
    const hdrY = y0 + 32;
    const cols = { occ: X - 118, us: X - 72, sh: X - 52 };
    L(ctx, 'KERNEL', cx, hdrY, 8.5); L(ctx, 'OCC', cols.occ, hdrY, 8.5, C.dim, 'right'); L(ctx, 'µs', cols.us, hdrY, 8.5, C.dim, 'right'); L(ctx, 'SHARE', X, hdrY, 8.5, C.dim, 'right');
    ctx.fillStyle = '#262626'; ctx.fillRect(cx, hdrY + 5, cw, 1);
    let ky = hdrY + 19;
    const nameW = cols.occ - 34 - cx - 10;
    const shMax = ks.length ? ks[0].share : 1;
    for (const k of ks) {
      if (ky > y0 + h) break;
      ctx.font = PL.font(9.5, k.m ? 500 : 400);
      let s = k.name;
      if (ctx.measureText(s).width > nameW) { while (s.length > 4 && ctx.measureText(s + '…').width > nameW) s = s.slice(0, -1); s += '…'; }
      // kernels of methods the agents are building / checking right now carry the agent's role colour
      if (k.m) { ctx.fillStyle = k.col; ctx.fillRect(cx, ky - 6, 4, 4); }
      T(ctx, s, cx + 10, ky, 9.5, k.m ? 500 : 400, k.m ? '#f0f0f0' : C.fg2);
      T(ctx, Math.round(k.occ * 100) + '%', cols.occ, ky, 9.5, 400, C.dim, 'right');
      T(ctx, k.us.toFixed(0), cols.us, ky, 9.5, 400, C.dim, 'right');
      ctx.fillStyle = '#1d1d1d'; ctx.fillRect(cols.sh, ky - 7, X - cols.sh, 6);
      ctx.fillStyle = k.m ? k.col : '#cfcfcf'; ctx.fillRect(cols.sh, ky - 7, Math.max(1, (X - cols.sh) * (k.share / shMax)), 6);
      ky += 17;
    }
  }
  function gxProcs(ctx, cx, y0, cw, h) {
    const C = PL.C, X = cx + cw;
    let py = y0 + 10;
    L(ctx, 'GPU PROCESSES', cx, py, 10);
    if (cw > 300) T(ctx, 'C compute · G graphics', X, py, 9, 400, C.faint, 'right');
    py += 22;
    L(ctx, 'PID', cx, py, 8.5); L(ctx, 'NAME', cx + 52, py, 8.5); L(ctx, 'T', X - 74, py, 8.5); L(ctx, 'MEM', X, py, 8.5, C.dim, 'right');
    ctx.fillStyle = '#262626'; ctx.fillRect(cx, py + 5, cw, 1);
    py += 19;
    for (const r of gpuProcs()) {
      if (py > y0 + h) break;
      const gfx = r.p.name === 'Chrome Helper (GPU)' || r.p.name === 'WindowServer';
      ctx.font = PL.font(9.5, 400);
      let nm = r.p.name; const nw = X - 84 - (cx + 52);
      if (ctx.measureText(nm).width > nw) { while (nm.length > 3 && ctx.measureText(nm + '…').width > nw) nm = nm.slice(0, -1); nm += '…'; }
      T(ctx, String(r.p.pid), cx, py, 9.5, 400, C.faint);
      T(ctx, nm, cx + 52, py, 9.5, 400, r.p.cpu > 30 ? C.fg : C.fg2);
      T(ctx, gfx ? 'G' : 'C', X - 74, py, 9.5, 400, C.dim);
      T(ctx, r.gb.toFixed(2) + ' GB', X, py, 9.5, 500, C.fg2, 'right');
      py += 16;
    }
  }
  /** the three 45 s history charts; R = [util, temp, power] rects (null = skip). Hovering any of them
   *  puts a synced crosshair through all three and emits the shared 'xhair'. */
  function gxCharts(ctx, R, sn) {
    const g = sim.gpu, C = PL.C, thr = g.temp > 78;
    const n = GP.util.n;
    const plots = [];
    const xlFor = (w) => (w > 260 ? [[0, '−45s'], [1 / 3, '−30s'], [2 / 3, '−15s'], [1, 'now']] : [[0, '−45s'], [1, 'now']]);
    if (R[0]) {
      const r = R[0], narrow = r.w < 240;
      const P = chartFrame(ctx, r, { title: narrow ? 'UTIL / TENSOR' : 'UTIL / TENSOR · 45 s', right: narrow ? (g.util * 100).toFixed(1) + '%' : `${(g.util * 100).toFixed(1)} / ${(g.tensor * 100).toFixed(1)} %`, lo: 0, hi: 1, ticks: [0, 0.25, 0.5, 0.75, 1], fmt: (v) => Math.round(v * 100) + '%', xl: xlFor(r.w) }, sn);
      ctx.save(); ctx.beginPath(); ctx.rect(P.x + 1, P.y - 2, P.w, P.h + 3); ctx.clip();
      sStroke(ctx, sPts(n, GP.tens, 0, P.x, P.y, P.w, P.h, 0, 1, n, GP.frac), '#6c6c6c', 1);
      const p2 = sPts(n, GP.util, 0, P.x, P.y, P.w, P.h, 0, 1, n, GP.frac);
      sStroke(ctx, p2, '#e6e6e6', 1.25, 'rgba(255,255,255,0.06)', P.y + P.h);
      ctx.restore(); endDot(ctx, p2, '#f4f4f4', 3);
      plots.push([P, GP.util, (v) => (v * 100).toFixed(1) + '%', 0, 1]);
    }
    if (R[1]) {
      const r = R[1], narrow = r.w < 240;
      const P = chartFrame(ctx, r, { title: narrow ? 'TEMP · °C' : 'TEMPERATURE · °C', right: g.temp.toFixed(1) + ' °C', rightC: thr ? C.amber : C.fg2, lo: 30, hi: 90, ticks: [30, 45, 60, 75, 90], xl: xlFor(r.w) }, sn);
      const ty = sn(P.y + P.h - ((78 - 30) / 60) * P.h);
      dotted(ctx, P.x, P.x + P.w, ty, 'rgba(232,203,152,0.6)', 3, 3);
      T(ctx, 'throttle 78°', P.x + P.w - 2, ty - 4, 8.5, 400, C.amber, 'right');
      const pts = sPts(n, GP.temp, 0, P.x, P.y, P.w, P.h, 30, 90, n, GP.frac);
      ctx.save(); ctx.beginPath(); ctx.rect(P.x + 1, P.y - 2, P.w, P.h + 3); ctx.clip();
      sStroke(ctx, pts, '#d0d0d0', 1.25, 'rgba(255,255,255,0.05)', P.y + P.h);
      ctx.beginPath(); ctx.rect(P.x, P.y - 2, P.w, ty - P.y + 2); ctx.clip(); sStroke(ctx, pts, C.amber, 1.25);
      ctx.restore(); endDot(ctx, pts, thr ? C.amber : '#f4f4f4', 3);
      plots.push([P, GP.temp, (v) => v.toFixed(1) + ' °C', 30, 90]);
    }
    if (R[2]) {
      const r = R[2];
      const P = chartFrame(ctx, r, { title: 'POWER · W', right: `${Math.round(g.power)} W`, lo: 0, hi: 760, ticks: [0, 200, 400, 600], xl: xlFor(r.w) }, sn);
      const cyy = sn(P.y + P.h - (g.powerCap / 760) * P.h);
      dotted(ctx, P.x, P.x + P.w, cyy, '#6a6a6a', 3, 3);
      T(ctx, 'cap ' + g.powerCap, P.x + P.w - 2, cyy - 4, 8.5, 400, C.dim, 'right');
      const pts = sPts(n, GP.pow, 0, P.x, P.y, P.w, P.h, 0, 760, n, GP.frac);
      ctx.save(); ctx.beginPath(); ctx.rect(P.x + 1, P.y - 2, P.w, P.h + 3); ctx.clip();
      sStroke(ctx, pts, '#d0d0d0', 1.25, 'rgba(255,255,255,0.05)', P.y + P.h);
      ctx.restore(); endDot(ctx, pts, '#f4f4f4', 3);
      plots.push([P, GP.pow, (v) => Math.round(v) + ' W', 0, 760]);
    }
    // crosshair: own hover (bright, synced through all three, with values) or another panel's age (dim)
    let age = null;
    for (const [P] of plots) if (GP.mx >= P.x && GP.mx <= P.x + P.w && GP.my >= P.y && GP.my <= P.y + P.h) age = ((P.x + P.w - GP.mx) / (P.w / (n - 1))) * 0.25;
    if (age != null) {
      GP.xh = age;
      for (const [P, ser, fmt, lo, hi] of plots) {
        const step = P.w / (n - 1), k = clamp(Math.round(n - 1 - GP.frac - age / 0.25), 0, n - 1);
        const x = sn(P.x + P.w - (n - 1 - k + GP.frac) * step), v = ser.get(k);
        ctx.fillStyle = 'rgba(244,244,244,0.5)'; ctx.fillRect(x, P.y, 1, P.h);
        ctx.fillStyle = '#f4f4f4'; ctx.fillRect(x - 1.5, sn(P.y + P.h - clamp((v - lo) / (hi - lo)) * P.h) - 1.5, 3, 3);
        const s2 = `${fmt(v)}  −${age.toFixed(1)}s`, w2 = tw(ctx, s2, 9, 700) + 8;
        const bx = clamp(x + 6, P.x, P.x + P.w - w2);
        ctx.fillStyle = 'rgba(14,14,14,0.92)'; ctx.fillRect(bx, P.y + 2, w2, 14);
        T(ctx, s2, bx + 4, P.y + 12, 9, 700, '#f4f4f4');
      }
    } else for (const [P] of plots) xhDraw('gpu', ctx, P.x + P.w, (P.w / (n - 1)) * 4, P.y, P.y + P.h, P.x);
  }
  /** phone-width expanded readouts: big util, tensor / SM active, a two-column key list and the VRAM split */
  function gxReadoutsPhone(ctx, x0, y0, w, sn) {
    const g = sim.gpu, C = PL.C, thr = g.temp > 78, X = x0 + w;
    L(ctx, 'UTILIZATION', x0, y0 + 10, 9.5);
    big(ctx, (g.util * 100).toFixed(1), '%', x0, y0 + 56, 44);
    let act = 0; for (let k = 0; k < 132; k++) if (g.sm[k] > 0.25) act++;
    L(ctx, 'TENSOR', X, y0 + 10, 9, C.dim, 'right');
    big(ctx, (g.tensor * 100).toFixed(1), '%', X, y0 + 32, 18, '#d8d8d8', 'right');
    L(ctx, 'SM ACTIVE', X, y0 + 46, 9, C.dim, 'right');
    big(ctx, String(act), '/132', X, y0 + 66, 18, '#d8d8d8', 'right');
    const rows = [
      ['TEMP', g.temp.toFixed(1) + ' °C', thr ? C.amber : C.fg], ['POWER', `${Math.round(g.power)} W`, g.power / g.powerCap > 0.86 ? C.amber : C.fg],
      ['SM CLK', grp(g.clock) + ' MHz', thr ? C.amber : C.fg], ['MEM CLK', grp(g.memClock) + ' MHz', C.fg2],
      ['FAN', Math.round(g.fan * 100) + ' %', C.fg2], ['HOTSPOT', (g.temp + 7.4 + 1.5 * noise1(sim.t * 0.4, 880)).toFixed(1) + ' °C', g.temp + 7.4 > 85 ? C.amber : C.fg2],
      ['KERNELS', PL.si(kernRate(), 1) + '/s', C.fg2], ['THROTTLE', thr ? '−' + Math.round((g.temp - 78) * 40) + ' MHz' : 'none', thr ? C.amber : C.green],
    ];
    const half = (w - 20) / 2;
    let y = y0 + 92;
    rows.forEach(([k, v, c], i) => {
      const cx = x0 + (i % 2) * (half + 20), yy = y + Math.floor(i / 2) * 17;
      L(ctx, k, cx, yy, 8.5);
      T(ctx, v, cx + half, yy, 10, 500, c, 'right');
      ctx.fillStyle = '#181818'; ctx.fillRect(cx, sn(yy + 5), half, 1);
    });
    y += Math.ceil(rows.length / 2) * 17 + 14;
    L(ctx, 'VRAM', x0, y, 9);
    T(ctx, `${g.memUsed.toFixed(1)} / ${g.memTotal} GB`, X, y, 10, 500, C.fg, 'right');
    const kv = clamp((sim.model.ctxUsed / sim.model.ctxMax) * 16, 2, 16), wts = 26.4, rest = Math.max(0, g.memUsed - wts - kv);
    const parts = [['weights', wts, '#e0e0e0'], ['kv', kv, C.lav], ['act', rest * 0.72, '#8c8c8c'], ['ws', rest * 0.28, '#4e4e4e']];
    let x = x0; const by = y + 7;
    ctx.fillStyle = '#1b1b1b'; ctx.fillRect(x0, by, w, 8);
    for (const [, v, c] of parts) { const ww = (v / g.memTotal) * w; ctx.fillStyle = c; ctx.fillRect(sn(x), by, Math.max(1, sn(x + ww) - sn(x) - 1), 8); x += ww; }
    let lx = x0; const ly = by + 22;
    for (const [k, v, c] of parts) {
      const s2 = `${k} ${v.toFixed(1)}`, sw = tw(ctx, s2, 8.5, 400);
      if (lx + 10 + sw > X) break;
      ctx.fillStyle = c; ctx.fillRect(lx, ly - 6, 6, 6);
      T(ctx, s2, lx + 10, ly, 8.5, 400, C.dim);
      lx += sw + 22;
    }
    return ly + 6;
  }
  function gpuExpanded(ctx, W, H, sn) {
    if (W >= 880 && W >= H * 1.05) {
      // landscape: readouts | SM grid | kernels / processes, charts along the bottom
      const colA = Math.round(clamp(W * 0.21, 220, 300)), colC = Math.round(clamp(W * 0.3, 280, 430));
      const chartsH = Math.round(clamp(H * 0.25, 120, 210));
      const topH = H - chartsH - 34;
      gxReadouts(ctx, 0, 0, colA, topH, sn);
      gxGrid(ctx, colA + 44, 0, W - colA - colC - 88, topH, sn);
      const half = Math.round(topH * 0.58);
      gxKernels(ctx, W - colC, 0, colC, half, sn);
      gxProcs(ctx, W - colC, half + 18, colC, topH - half - 18);
      const cw = (W - 80) / 3;
      gxCharts(ctx, [0, 1, 2].map((i) => ({ x: i * (cw + 40), y: H - chartsH, w: cw, h: chartsH })), sn);
    } else if (W < 560) {
      // phone: everything stacked at full width; kernels / processes only when height is left over
      let y = gxReadoutsPhone(ctx, 0, 0, W, sn) + 14;
      const gridH = Math.round(clamp((W - 30) * 0.92 + 86, 200, H * 0.42));
      gxGrid(ctx, 0, y, W, gridH, sn);
      y += gridH + 16;
      const left = H - y;
      const nC = left >= 3 * 96 ? 3 : left >= 2 * 90 ? 2 : left >= 90 ? 1 : 0;
      const extra = left - nC * 120;
      if (extra > 180) { gxKernels(ctx, 0, y, W, Math.min(extra - 30, 220), sn); y += Math.min(extra - 30, 220) + 24; }
      const ch = nC ? Math.min(130, (H - y - (nC - 1) * 18) / nC) : 0;
      const R = [null, null, null];
      for (let i = 0; i < nC; i++) R[i] = { x: 0, y: y + i * (ch + 18), w: W, h: ch };
      if (nC) gxCharts(ctx, R, sn);
    } else {
      // portrait: readouts | SM grid, then kernels | processes, charts along the bottom
      const chartsH = Math.round(clamp(H * 0.2, 110, 240));
      const tall = H - chartsH >= 760;
      const r1 = tall ? Math.round(clamp((H - chartsH) * 0.55, 420, 620)) : H - chartsH - 34;
      const colA = Math.round(clamp(W * 0.4, 220, 300));
      gxReadouts(ctx, 0, 0, colA, r1, sn);
      gxGrid(ctx, colA + 28, 0, W - colA - 28, Math.min(r1, (W - colA - 58) * 0.95 + 90), sn);
      if (tall) {
        const r2 = r1 + 26, r2h = H - chartsH - 40 - r2;
        const kw = Math.round(W * 0.58);
        gxKernels(ctx, 0, r2, kw - 18, r2h, sn);
        gxProcs(ctx, kw + 10, r2, W - kw - 10, r2h);
      }
      const cw = (W - 48) / 3;
      gxCharts(ctx, [0, 1, 2].map((i) => ({ x: i * (cw + 24), y: H - chartsH, w: cw, h: chartsH })), sn);
    }
  }

  PL.panel('gpu', {
    fps: 30,
    init(api) { injectCSS(); gpuInit(api); },
    frame(dt, t, api) {
      if (dt > 0) { const e = Math.exp(-dt * 2.2); for (let k = 0; k < 66; k++) GP.flash[k] *= e; }
      GP.xh = null;
      gpuTicks(); gpuDraw(api);
      if (GP.txt) { GP.txt = false; gpuText(api); }
      xhEmit('gpu', GP.xh);
    },
    expand(on, api) { gpuText(api); },
  });

  /* ================================================================ TOKENS */
  const TK = {
    cv: null, api: null, items: [], lines: [], queue: [], acc: -0, cols: 0, fs: -0, cw: -0, brk: false, scroll: -0, nLines: 0,
    ctx: null, pendHdr: null, pendOut: [], sinceHdr: 9, sinceTool: 0, wcur: 0, r: PL.mulberry32(0x70c3a1),
    reqs: 0, ttft: -0, compactT: -99.5, compactN: 0, ctxPrev: -0, hist: null, histAcc: -0, hi: 1, lo: -0, last: -0, reqLog: [], recent: [],
    xh: null, _tt: -0, lastOpen: '', tpsI: -1, tpsPushT: -0, tpsFrac: -0, rdt: 1 / 30,
  };
  const EQS = () => PL.DATA.EQUATIONS.filter((e) => e[0] !== 'CURRENT INDEX');
  const rpick = (arr) => arr[Math.floor(TK.r() * arr.length) % arr.length];
  const tkPaper = () => sim.papers[TK.ctx ? TK.ctx.paper : 0] || sim.papers[0];
  /** draw from a shuffled deck per key so a template never repeats until all were used */
  const DECK = {};
  function deal(key, n) {
    let d = DECK[key];
    if (!d || !d.length || d.n !== n) {
      const last = d && d.last;
      d = PL.shuffle(Array.from({ length: n }, (_, i) => i), TK.r); d.n = n;
      if (d.length > 1 && d[d.length - 1] === last) d.unshift(d.pop());
      DECK[key] = d;
    }
    const i = d.pop(); d.last = i; return i;
  }
  /** sentence generator: opener x body x closer per role (a few hundred combinations each), filled
   *  from the paper / method / equation data of the request in context. Never repeats an opener back to back. */
  function tkSentence(role, p) {
    const r = TK.r, meth = PL.DATA.METHODS[p.method], eq = rpick(EQS());
    const page = 1 + Math.floor(r() * p.pages), res = p.residual.toExponential(1), sc = PL.pad(p.scene + 1);
    const dx = p.eqs * 8, steps = 120 + p.refs * 3, sec = 2 + (p.i % 5), fig = 1 + (p.i % p.figs);
    const dt = (1 / (40 + p.eqs)).toFixed(4), cfl = (0.3 + r() * 0.6).toFixed(2);
    const G = {
      read: [
        [`${p.id} ${p.short.toLowerCase()}`, `Section ${sec} of ${p.id}`, `The appendix of ${p.id}`, `Page ${page}`, `The supplementary material`, `Figure ${fig}`, `The ${p.venue} ${p.year} version`],
        [`states ${eq[1]} as the ${eq[0].toLowerCase()}`, `gives dx = 1/${dx} and a cfl of ${cfl}`, `lists the boundary conditions but omits the damping constant`, `defines the initial condition as a smoothed step of width ${(2 / dx).toFixed(4)}`, `reports second order convergence in space`, `uses u for velocity and q for the advected field`, `fixes the time step at ${dt}`, `cites ${p.refs} works and three of them define the reference scene`],
        [`which we attach as a page reference`, `so it is retained as an unresolved detail`, `and is mapped onto the shared scene schema`, `and is recorded verbatim`, `with ${p.eqs} equations parsed in total`, `before extraction continues`, ''],
      ],
      build: [
        [`The ${meth} implementation`, `The ${meth} port`, `The clean checkout`, `The pressure solve`, `The inner loop of ${meth}`, `Boundary handling`, `The solver kernel`],
        [`keeps the staggered grid layout from the paper`, `uses a preconditioned conjugate gradient with tolerance 1e-6`, `is vectorized and seeded with 1337`, `follows page ${page} with free slip walls and one ghost layer`, `runs at ${dx} by ${dx} with time step ${dt}`, `takes its inputs from the shared reference scene ${sc}`, `is reproducible from the pinned lockfile`],
        [`so every rerun is bit for bit identical`, `as stated in section ${sec}`, `and builds without warnings`, `before it is handed to review`, `in the notation of the paper`, `and keeps the cfl below one`, ''],
      ],
      review: [
        [`Comparing ${meth} against reference scene ${sc}`, `Against the shared scene ${sc}`, `On the ${dx} by ${dx} grid`, `After ${steps} steps`, `For ${p.id}`, `Across two refinements`],
        [`the relative residual is ${res}`, `the max abs difference is ${(p.residual * 2.2).toExponential(1)}`, `mass drift stays under ${(1e-7 * (1 + r() * 9)).toExponential(1)}`, `the measured convergence order is ${(1.6 + r() * 0.5).toFixed(2)}`, `energy decays by ${(r() * 4).toFixed(2)} percent`, `the cfl number peaks at ${cfl}`, `the stability bound ${PL.DATA.EQUATIONS[2][1]} holds at every step`],
        [`which is inside the reported error band`, `consistent with figure ${fig}`, `so the check passes`, `matching the plot on page ${page}`, `and the wake region carries most of the difference`, `with no drift between reruns`, ''],
      ],
      UI: [
        [`Rendering`, `Exporting`, `Laying out`, `Annotating`, `Publishing`],
        [`the difference field for scene ${sc}`, `the comparison sheet for ${p.id}`, `scene thumbnails side by side`, `${eq[0].toLowerCase()} next to the page ${page} excerpt`, `the residual history for ${p.id}`],
        [`with the shared colour scale`, `with page references attached`, `for the review packet`, `at the same input for both methods`, ''],
      ],
    };
    const ANY = [
      `${p.id} is at stage ${p.status} and its ${p.eqs} equations are tracked against the ${meth} reference`,
      `the shared scene ${sc} fixes the inputs so any difference comes from the method itself`,
      `page ${page} is linked next to each number so a reviewer can check the source directly`,
      `residual history for ${p.id} has been flat for the last ${40 + (p.i % 9) * 10} steps so the solver has converged`,
      `nothing in ${p.id} is tuned by hand and every constant is either quoted from the paper or flagged`,
      `the run is deterministic so a second checkout reproduces ${p.id} to the last digit`,
      `${p.figs} reference figures are matched one to one against renders of the clean checkout`,
    ];
    if (r() < 0.2) {
      let s = ANY[deal('any', ANY.length)];
      if (TK.recent.includes(s)) s = ANY[deal('any', ANY.length)];
      TK.recent.push(s); if (TK.recent.length > 16) TK.recent.shift();
      return s;
    }
    const g = G[role] || G.read, key = 'g:' + role;
    let a = deal(key + ':a', g[0].length);
    if (TK.lastOpen === key + a) a = deal(key + ':a', g[0].length);
    TK.lastOpen = key + a;
    const b = deal(key + ':b', g[1].length), c = g[2][deal(key + ':c', g[2].length)];
    return `${g[0][a]} ${g[1][b]}${c ? ' ' + c : ''}`;
  }
  /** the sim's stream vocabulary (DATA.WORDS) is one paragraph; split it into its natural clauses once */
  let CLAUSES = null;
  function clauses() {
    if (CLAUSES) return CLAUSES;
    const W = PL.DATA.WORDS, starts = [0];
    for (let i = 1; i < W.length - 1; i++) {
      const a = W[i], b = W[i + 1];
      if ((a === 'we' && b === 'keep') || (a === 'the' && b === 'solver') || (a === 'mass' && b === 'is')) starts.push(i);
    }
    CLAUSES = [];
    for (let k = 0; k < starts.length; k++) CLAUSES.push(W.slice(starts[k], starts[k + 1] || W.length).join(' '));
    if (CLAUSES.length < 2) { CLAUSES = []; for (let i = 0; i < W.length; i += 12) CLAUSES.push(W.slice(i, i + 12).join(' ')); }
    return CLAUSES;
  }
  function tkProse() { const c = clauses(); return c[TK.wcur++ % c.length]; }
  /** sentence case + full stop, so the transcript reads like model output */
  const sentence = (s) => s.charAt(0).toUpperCase() + s.slice(1) + (/[.)]$/.test(s) ? '' : '.');
  function tkTool(role, p) {
    const r = TK.r, meth = PL.DATA.METHODS[p.method], code = PL.DATA.CODE;
    const T2 = {
      read: [
        [`Read(papers/${p.arxiv}.pdf)`, `${p.pages} pages · ${p.eqs} equations · ${p.figs} figures`],
        [`Grep("boundary", papers/${p.arxiv}.pdf)`, `${2 + Math.floor(r() * 9)} matches on ${1 + Math.floor(r() * 4)} pages`],
        [`WebFetch(arxiv.org/abs/${p.arxiv})`, `${p.venue} ${p.year} · ${p.refs} references`],
      ],
      build: [
        [`Bash(python -m ${meth}.build --seed 1337)`, `built in ${(1 + r() * 9).toFixed(1)}s · 0 warnings`],
        [`Edit(${meth}/solver.py)`, `+${8 + Math.floor(r() * 60)} −${Math.floor(r() * 30)} lines`],
        [`Write(${meth}/scene_${PL.pad(p.scene + 1)}.toml)`, `${12 + Math.floor(r() * 30)} keys · shared inputs`],
        [`Bash(${code[Math.floor(r() * code.length)].split('(')[0].trim()} --dry-run)`, `ok · ${(0.1 + r() * 2).toFixed(2)}s`],
      ],
      review: [
        [`Bash(pytest -q tests/test_${rpick(['mass', 'stability', 'convergence', 'boundary'])}.py)`, `${6 + Math.floor(r() * 30)} passed in ${(0.3 + r() * 3).toFixed(2)}s`],
        [`Bash(python compare.py --scene ${PL.pad(p.scene + 1)} --ref)`, `max |Δ| ${(p.residual * (1 + r())).toExponential(1)} · ${dxCells(p)} cells`],
      ],
      UI: [
        [`Write(figures/${p.id.toLowerCase()}_diff.png)`, `${rpick(['1024×512', '2048×1024', '960×540'])} · ${80 + Math.floor(r() * 400)} KB`],
        [`Write(review/${p.id.toLowerCase()}_sheet.pdf)`, `${2 + Math.floor(r() * 5)} pages · ${p.figs} panels`],
      ],
    };
    const arr = T2[role] || T2.read;
    return arr[deal('t:' + role, arr.length)];
  }
  const dxCells = (p) => grp((p.eqs * 8) * (p.eqs * 8));
  function tkEnq(str, k, paper, cost) {
    const parts = str.split(' ').filter(Boolean);
    parts.forEach((s, i) => TK.queue.push({ s, k, p: paper, first: i === 0, end: i === parts.length - 1, cost }));
  }
  function tkRefill() {
    if (TK.pendHdr && TK.sinceHdr >= 2) {
      const h = TK.pendHdr; TK.pendHdr = null; TK.ctx = h; TK.sinceHdr = 0; TK.reqs++;
      const p = sim.papers[h.paper];
      tkEnq(`▸ ${p.id} · ${h.role} · agent ${PL.pad(h.agent + 1)}`, 1, h.paper, 0.25);
      return;
    }
    if (TK.pendOut.length && TK.sinceHdr >= 1) {
      const o = TK.pendOut.shift(), p = sim.papers[o.paper];
      tkEnq(`● compare_reference(${p.id})`, 2, o.paper, 0.3);
      tkEnq(o.result === 'match' ? `└ match · residual ${p.residual.toExponential(1)}` : `└ further review · residual ${p.residual.toExponential(1)}`, o.result === 'match' ? 3 : 4, o.paper, 0.3);
      TK.sinceTool = 0;
      return;
    }
    const role = TK.ctx ? TK.ctx.role : 'read', p = tkPaper(), x = TK.r();
    if (x < 0.16 && TK.sinceTool >= 2) {
      const [call, res] = tkTool(role, p);
      tkEnq('● ' + call, 2, p.i, 0.3);
      tkEnq('└ ' + res, 3, p.i, 0.3);
      TK.sinceTool = 0;
    } else if (x < 0.29) tkEnq(sentence(tkProse()), 0, p.i, 1);
    else tkEnq(sentence(tkSentence(role, p)), 0, p.i, 1);
    TK.sinceHdr++; TK.sinceTool++;
  }
  function tkLay(it) {
    const cols = TK.cols;
    if (!cols) return;
    it.d = it.s.length > cols ? it.s.slice(0, cols - 1) + '…' : it.s;
    let ln = TK.lines[TK.lines.length - 1];
    const brk = it.k !== 0 && it.first;
    if (!ln || TK.brk || (brk && ln.len) || ln.len + (ln.len ? 1 : 0) + it.d.length > cols) { ln = { items: [], len: 0 }; TK.lines.push(ln); }
    TK.brk = false;
    const col = ln.len ? ln.len + 1 : 0;
    ln.items.push({ it, col });
    ln.len = col + it.d.length;
    if (it.k !== 0 && it.end) TK.brk = true;
  }
  function tkRelayout() {
    TK.lines = []; TK.brk = false;
    for (const it of TK.items) tkLay(it);
    TK.nLines = TK.lines.length; TK.scroll = 0;
  }
  function tkEmit(q, t) {
    const it = { s: q.s, k: q.k, p: q.p, first: q.first, end: q.end, t, u: uptime(), d: '', tk: null };
    TK.items.push(it);
    tkLay(it);
    if (TK.items.length > 900) { TK.items.splice(0, 300); tkRelayout(); }
    if (TK.lines.length > 600) TK.lines.splice(0, TK.lines.length - 400);
  }
  function tkInit(api) {
    TK.api = api;
    TK.cv = PL.panelCanvas(api.body);
    track(TK, TK.cv.canvas);
    PL.bus.on('fontsready', () => { TK.fs = 0; TK.cols = 0; });
    const M = sim.model;
    TK.reqs = Math.round(M.total / 14300);
    TK.ttft = M.ttft; TK.ctxPrev = M.ctxUsed;
    const w = sim.agents.find((a) => a.state === 'working') || sim.agents[0];
    const a0 = sim.agents[(w.i + 5) % 12];
    TK.pendHdr = { agent: a0.i, paper: (w.paper + 23) % 64, role: a0.role };
    // pre-roll so the transcript is already mid-flight at boot (ends on the agent that is working now)
    const t0 = PL.time.t, NP = 460, u0 = uptime();
    for (let k = 0; k < NP; k++) {
      if (!TK.queue.length) {
        // let a few earlier requests "arrive" during the pre-roll so the transcript has structure
        if (k > 0 && k % 48 === 0) {
          const last = k + 48 >= NP;
          const a = last ? w : sim.agents[((k / 48) * 5 + w.i) % 12 | 0];
          TK.pendHdr = { agent: a.i, paper: a.paper >= 0 ? a.paper : (k * 7) % 64, role: a.role };
        }
        tkRefill();
      }
      const q = TK.queue.shift();
      TK.items.push({ s: q.s, k: q.k, p: q.p, first: q.first, end: q.end, t: t0 - (NP - k) * 0.1, u: u0 - (NP - k) * 0.1, d: '', tk: null });
    }
    for (const a of sim.agents) if (a.state !== 'idle' && a.paper >= 0) TK.reqLog.push({ t: t0 - (a.progress || 0) * (a.dur || 4), u: u0 - (a.progress || 0) * (a.dur || 4), agent: a.i, paper: a.paper, role: a.role, tok0: a.tokens - (a.progress || 0) * 4000, tok: 0, ttft: M.ttft * (0.8 + 0.45 * TK.r()), done: false, ok: true });
    TK.reqLog.sort((a, b) => a.t - b.t);
    const S = sim.series.tps;
    TK.hist = new PL.Series(240, 0);
    const base = S.mean() || M.tps;
    for (let k = 0; k < 240; k++) TK.hist.push(Math.max(0, base * (1 + 0.28 * noise1(k * 0.11, 901) + 0.1 * noise1(k * 0.7, 902)) * (1 - Math.exp(-(240 - k) / 12)) + M.tps * Math.exp(-(240 - k) / 12)));
    PL.bus.on('dispatch', (d) => {
      if (!d || d.paper < 0) return;
      TK.pendHdr = { agent: d.agent, paper: d.paper, role: d.role };
      const a = sim.agents[d.agent];
      TK.reqLog.push({ t: PL.time.t, u: uptime(), agent: d.agent, paper: d.paper, role: d.role, tok0: a ? a.tokens : 0, tok: 0, ttft: TK.ttft * (0.8 + 0.45 * TK.r()), done: false, ok: true });
      if (TK.reqLog.length > 40) TK.reqLog.shift();
    });
    PL.bus.on('complete', (d) => {
      if (!d) return;
      for (let k = TK.reqLog.length - 1; k >= 0; k--) { const q = TK.reqLog[k]; if (q.agent === d.agent && !q.done) { q.done = true; q.ok = d.ok !== false; const a = sim.agents[d.agent]; if (a) q.tok = a.tokens - q.tok0; break; } }
    });
    PL.bus.on('outcome', (d) => { if (d && d.paper >= 0) { TK.pendOut.push(d); if (TK.pendOut.length > 2) TK.pendOut.shift(); } });
    tkText(api);
  }
  function tkUpdate(dt, rdt) {
    const M = sim.model;
    if (dt > 0) {
      const rate = clamp(M.tps / 1300, 2.2, 14);
      TK.acc = Math.min(TK.acc + dt * rate, 3);
      let guard = 0;
      while (TK.acc >= 1 && guard++ < 24) {
        if (!TK.queue.length) tkRefill();
        const q = TK.queue.shift();
        tkEmit(q, PL.time.t);
        TK.acc -= q.cost;
      }
      const busy = busyCount() / 12;
      TK.ttft = damp(TK.ttft, M.ttft * (0.72 + 0.6 * busy) * (1 + 0.16 * noise1(sim.t * 0.35, 903)), 1.5, dt);
      if (M.ctxUsed < TK.ctxPrev - 20000) { TK.compactT = PL.time.t; TK.compactN++; }
      TK.ctxPrev = M.ctxUsed;
      TK.histAcc += dt;
      while (TK.histAcc >= 0.5) { TK.histAcc -= 0.5; TK.hist.push(M.tps); }
    }
    TK.scroll = damp(TK.scroll, 0, 9, rdt);
    if (TK.scroll < 0.05) TK.scroll = 0;
  }
  function tkText(api) {
    const M = sim.model;
    fitMeta(api, [`${V(M.name)}${SEP}${V(Math.round(M.ctxMax / 1000))}k ctx`, V(M.name), V(M.name.replace('claude-', ''))]);
    const tot = `${K('Σ')} ${V(PL.si(M.total, 2))} tok`, cost = `${V('$' + M.cost.toFixed(2))}`;
    const inf = `${K('busy')} ${V(busyCount())}${K('/12')}`; // BUSY = dispatching + working (shared vocabulary)
    fitFoot(api, [`${tot}${SEP}${cost}${SEP}${inf}${SEP}${V(grp(TK.reqs))} ${K('req')}`, `${tot}${SEP}${cost}${SEP}${inf}`, `${tot}${SEP}${cost}`, tot]);
  }
  /** subword token split for the tokenizer underline (deterministic per word) */
  function tkSplit(s) {
    if (s.length <= 4) return [s.length];
    let h = 2166136261;
    for (let i = 0; i < s.length; i++) h = Math.imul(h ^ s.charCodeAt(i), 16777619);
    const out = []; let i = 0;
    while (i < s.length) {
      const rem = s.length - i;
      if (rem <= 5) { out.push(rem); break; }
      const seg = 2 + ((h >>> (i * 3)) & 3);
      out.push(seg); i += seg;
    }
    return out;
  }
  function tkStream(ctx, x, y, w, h, fs, lh, ex) {
    const C = PL.C;
    if (TK.fs !== fs) { TK.fs = fs; TK.cw = tw(ctx, '0000000000', fs, 400) / 10; }
    const cols = Math.max(8, Math.floor((w - (ex ? 66 : 0)) / TK.cw));
    if (cols !== TK.cols) { TK.cols = cols; tkRelayout(); }
    if (TK.lines.length > TK.nLines) { TK.scroll = Math.min(TK.scroll + (TK.lines.length - TK.nLines) * lh, lh * 2.5); }
    TK.nLines = TK.lines.length;
    const x0 = x + (ex ? 66 : 0);
    const nVis = Math.ceil(h / lh) + 2;
    const first = Math.max(0, TK.lines.length - nVis);
    // newest prose word + prose ranks
    let visWords = 0;
    for (let li = first; li < TK.lines.length; li++) for (const e of TK.lines[li].items) if (e.it.k === 0) visWords++;
    const tnow = PL.time.t, sel = PL.selected ? PL.selected() : PL.stage && typeof PL.stage.selected === 'number' ? PL.stage.selected : -1;
    ctx.save();
    ctx.beginPath(); ctx.rect(x - 2, y, w + 4, h); ctx.clip();
    ctx.textAlign = 'left';
    let rank = 0, lastX = x0, lastY = y + h - lh * 0.35;
    const fRegular = PL.font(fs, 400), fBold = PL.font(fs, 700);
    let cA = -1, cF = '', cC = '';   // last alpha / font / colour set: skip redundant context writes per word
    for (let li = TK.lines.length - 1; li >= first; li--) {
      const ln = TK.lines[li];
      const b = TK.lines.length - 1 - li;
      const by = y + h - lh * 0.35 - b * lh + TK.scroll;
      if (by < y - 2) break;
      const topFade = clamp((by - y - fs * 0.9) / (lh * 1.2), 0, 1);
      if (topFade <= 0.01) continue;
      if (li === TK.lines.length - 1) { lastX = x0 + ln.len * TK.cw; lastY = by; }
      for (let e = ln.items.length - 1; e >= 0; e--) {
        const { it, col } = ln.items[e];
        const age = tnow - it.t;
        let a = (0.4 + 0.6 * clamp(age / 0.09)) * topFade, color, font = fRegular;
        if (it.k === 0) {
          const f = visWords > 1 ? rank / (visWords - 1) : 0;
          const gl = 0.93 - 0.62 * Math.pow(f, 0.6);
          const lavT = Math.pow(clamp(1 - age / 0.55), 2) * 0.8;
          color = lavT > 0.02 ? greyMix(gl, C.lav, lavT) : PL.grey(gl);
          if (rank === 0) { font = fBold; color = lavT > 0.02 ? greyMix(0.98, C.lav, lavT * 0.45) : '#f8f8f8'; a = topFade; }
          if (rank < (ex ? 22 : 12) && it.d.length > 1) {
            // tokenizer view: one hairline per subword token under the newest words
            const segs = it.tk || (it.tk = tkSplit(it.d));
            let c0 = 0;
            if (cC !== C.lav) { ctx.fillStyle = C.lav; cC = C.lav; }
            const ua = 0.5 * (1 - rank / (ex ? 22 : 12)) * a;
            if (ua !== cA) { ctx.globalAlpha = ua; cA = ua; }
            for (const sg of segs) { ctx.fillRect(x0 + (col + c0) * TK.cw + 0.5, by + 2, sg * TK.cw - 1.5, 1); c0 += sg; }
          }
          rank++;
        } else if (it.k === 1) {
          color = it.p === sel ? C.pink : C.lav; font = fBold;
          a *= 0.95;
        } else if (it.k === 2) {
          color = it.s === '●' ? C.green : C.fg2;
          if (it.s === '●') font = fBold;
        } else {
          color = it.s === '└' ? C.faint : it.k === 3 ? C.green : C.pink;
          if (it.s !== '└') a *= 0.82;
        }
        if (it.k !== 0 && rank > 0) a *= clamp(1 - (rank / Math.max(1, visWords)) * 0.6, 0.35, 1);
        // paper focus: with a paper selected anywhere, the transcript keeps its lines and dims everyone else's
        if (sel >= 0 && it.p !== sel) a *= 0.38;
        if (a !== cA) { ctx.globalAlpha = a; cA = a; }
        if (font !== cF) { ctx.font = font; cF = font; }
        if (color !== cC) { ctx.fillStyle = color; cC = color; }
        ctx.fillText(it.d, x0 + col * TK.cw, by);
      }
      if (ex) {
        const hd = ln.items[0] && ln.items[0].it;
        if (hd && hd.k === 1 && hd.first) {
          ctx.globalAlpha = topFade; cA = topFade;
          T(ctx, PL.hhmmss(hd.u != null ? hd.u : uptime() - (PL.time.t - hd.t)), x, by, fs - 2, 400, C.faint); // header UPTIME clock
          cF = ''; cC = '';
        }
      }
    }
    ctx.globalAlpha = 1;
    // caret
    const on = (PL.time.real % 1) < 0.55;
    ctx.fillStyle = C.lav;
    ctx.globalAlpha = on ? 0.9 : 0.18;
    ctx.fillRect(lastX + TK.cw * 0.45, lastY - fs * 0.78, Math.max(2, TK.cw * 0.7), fs * 0.98);
    ctx.globalAlpha = 1;
    ctx.restore();
  }
  let tkCached = 0;
  const TK_COL = (i, n) => ((i + 0.5) / n < tkCached ? PL.C.lav : '#d4d4d4');
  function tkCtxBar(ctx, x, y, w, h, sn) {
    const M = sim.model, C = PL.C;
    const used = M.ctxUsed / M.ctxMax;
    tkCached = used * M.cacheHit;
    const flash = clamp(1 - (PL.time.t - TK.compactT) / 2.5);
    SEGO.sn = sn; SEGO.col = TK_COL;
    segBar(ctx, x, y, w, h, used, SEGO);
    if (flash > 0) { ctx.globalAlpha = flash * 0.5; ctx.fillStyle = C.amber; ctx.fillRect(x, y + h + 1, w, 1); ctx.globalAlpha = 1; }
  }
  const si1 = (v) => PL.si(v, 1), siK = (q) => PL.si(q * 100, 1);
  const ctxK = (q) => (q / 10).toFixed(1) + 'k', ctxMaxK = (q) => ` / ${q}k`, msS = (q) => q + 'ms';
  function tkDraw(api) {
    const cv = TK.cv, ctx = cv.ctx, W = cv.w, H = cv.h, C = PL.C, M = sim.model;
    DPRc = cv.dpr;
    const sn = SNAP;
    ctx.clearRect(0, 0, W, H);
    if (W < 70 || H < 40) return;
    if (api.expanded) return tkExpanded(ctx, W, H, sn);
    const S = sim.series.tps, n = Math.min(S.count, S.n);
    let mx = 0, mn = 1e12; for (let k = 0; k < n; k++) { const v = S.last(k); if (v > mx) mx = v; if (v < mn) mn = v; }
    // auto-range (≥ 2k tok/s span) so the trace shows the texture of the last 6 s
    const span = Math.max(2000, (mx - mn) * 1.4), mid = (mx + mn) / 2;
    if (!TK.hi || TK.hi === 1) { TK.lo = mid - span / 2; TK.hi = mid + span / 2; }
    // eased per real second (was a fixed 1/30 s step per draw at 30 fps)
    TK.lo = damp(TK.lo, Math.max(0, mid - span / 2), 2, TK.rdt); TK.hi = damp(TK.hi, mid + span / 2, 2, TK.rdt);
    const wide = W >= H * 1.5;
    const L0 = wide ? Math.round(W * 0.44) : W;
    // ---- tokens / s
    L(ctx, 'TOKENS / S', 0, 6.5, 6.5);
    const size = Math.round(clamp(Math.min(H * 0.19, W * 0.085), 12, 20));
    const yb = 8 + Math.round(size * 0.82);
    // readouts re-formatted only when the shown digits change (tok/s is quantised to the 0.1k it prints)
    const bw = big(ctx, M.tps >= 1000 && M.tps < 1e6 ? mfn(8, Math.round(M.tps / 100), siK) : mfn(12, M.tps, si1), '', 0, yb, size);
    const sx = bw + 8, sw = L0 - sx;
    if (sw > 20) {
      const m = Math.min(n, Math.floor(sw * 1.5));
      ctx.fillStyle = '#262626'; ctx.fillRect(sx, yb, sw, 1);
      // sub-sample scroll (30 Hz samples, drawn every display frame): the newest sample enters at the
      // right edge and drifts left until the next one arrives, like the GPU traces
      const pts = sPts(m, S, S.n - m, sx, yb - size * 0.75, sw - 2, size * 0.75 - 1, TK.lo, TK.hi, m, TK.tpsFrac);
      sStroke(ctx, pts, C.lav, 1, 'rgba(186,180,236,0.08)', yb);
      endDot(ctx, pts, '#f4f4f4');
      xhDraw('tokens', ctx, sx + sw - 2, ((sw - 2) / Math.max(1, m - 1)) * 30, yb - size * 0.75, yb, sx); // 30 Hz samples
    }
    // ---- context / cache / ttft block
    const rx = wide ? L0 + 12 : 0, rw = W - rx;
    const ry = wide ? 0 : yb + 7;
    const compact = PL.time.t - TK.compactT < 3;
    L(ctx, compact ? 'COMPACTED' : 'CONTEXT', rx, ry + 6.5, 6.5, compact ? C.amber : C.dim);
    const cs = mfn(9, Math.round(M.ctxUsed / 100), ctxK), ms = mfn(10, Math.round(M.ctxMax / 1000), ctxMaxK);
    T(ctx, ms, rx + rw, ry + 6.5, 7, 400, C.dim, 'right');
    T(ctx, cs, rx + rw - tw(ctx, ms, 7, 400), ry + 6.5, 7.5, 500, C.fg, 'right');
    tkCtxBar(ctx, rx, ry + 10, rw, 4, sn);
    const r3 = ry + 23;
    L(ctx, 'CACHE', rx, r3, 6.5);
    T(ctx, PCT100[Math.max(0, Math.min(100, Math.round(M.cacheHit * 100)))], rx + tw(ctx, 'CACHE', 6.5, 500) + 8, r3, 7.5, 500, C.lav);
    const tt = mfn(11, Math.round(TK.ttft), msS);
    T(ctx, tt, rx + rw, r3, 7.5, 500, C.fg, 'right');
    L(ctx, 'TTFT', rx + rw - tw(ctx, tt, 7.5, 500) - 5, r3, 6.5, C.dim, 'right');
    // ---- transcript
    const top = sn((wide ? Math.max(yb, r3) : r3) + 5);
    dotted(ctx, 0, W, top, '#2a2a2a', 1, 2);
    tkStream(ctx, 0, top + 2, W, H - top - 2, 8.5, 11.5, false);
  }
  /* ---- expanded tokens, assembled from blocks (landscape: left column + transcript; portrait: stacked) */
  function tkxHead(ctx, x, y, w, chartH, sn) {
    const C = PL.C, M = sim.model, X = x + w;
    L(ctx, 'TOKENS / S', x, y + 10, 10);
    const bs = w < 330 ? 40 : 48;
    const bw = big(ctx, PL.si(M.tps, 2), 'tok/s', x, y + 58, bs);
    // Σ / cost sit right of the big readout only when both fit; else the long cost drops, else they move below it
    const sig = `Σ ${PL.si(M.total, 2)}`, costL = `$${M.cost.toFixed(2)} · $${(M.tps * 0.000015 * 60).toFixed(2)}/min`, costS = `$${M.cost.toFixed(2)}`;
    const room = X - (x + bw + 14);
    let dy = 0;
    if (tw(ctx, sig, 13, 500) <= room && tw(ctx, costS, 10.5, 400) <= room) {
      T(ctx, sig, X, y + 30, 13, 500, C.fg2, 'right');
      T(ctx, tw(ctx, costL, 10.5, 400) <= room ? costL : costS, X, y + 50, 10.5, 400, C.dim, 'right');
    } else {
      const line = `${sig} tok · ${tw(ctx, `${sig} tok · ${costL}`, 10.5, 400) <= w ? costL : costS}`;
      T(ctx, line, x, y + 78, 10.5, 400, C.fg2);
      dy = 18;
    }
    const hn = TK.hist.n;
    let hmx = 1000; for (let k = 0; k < hn; k++) hmx = Math.max(hmx, TK.hist.get(k));
    const hi = Math.ceil((hmx * 1.15) / 5000) * 5000;
    const ticks = []; for (let v = 0; v <= hi; v += hi / 4) ticks.push(v);
    const P = chartFrame(ctx, { x, y: y + 80 + dy, w, h: chartH }, { title: 'THROUGHPUT · 2 min', right: 'tok/s', lo: 0, hi, ticks, fmt: (v) => PL.si(v, 0), xl: [[0, '−120s'], [0.5, '−60s'], [1, 'now']] }, sn);
    const frac = clamp(TK.histAcc / 0.5);
    const pts = sPts(hn, TK.hist, 0, P.x, P.y, P.w, P.h, 0, hi, hn, frac);
    ctx.save(); ctx.beginPath(); ctx.rect(P.x + 1, P.y - 2, P.w, P.h + 3); ctx.clip();
    sStroke(ctx, pts, C.lav, 1.25, 'rgba(186,180,236,0.08)', P.y + P.h);
    ctx.restore(); endDot(ctx, pts, '#f4f4f4', 3);
    // crosshair: one sample per 0.5 s
    const step = P.w / (hn - 1);
    if (TK.mx >= P.x && TK.mx <= P.x + P.w && TK.my >= P.y && TK.my <= P.y + P.h) {
      const k = clamp(Math.round(hn - 1 - frac - (P.x + P.w - TK.mx) / step), 0, hn - 1);
      const xx = sn(P.x + P.w - (hn - 1 - k + frac) * step), v = TK.hist.get(k);
      TK.xh = (hn - 1 - k + frac) * 0.5;
      ctx.fillStyle = 'rgba(244,244,244,0.5)'; ctx.fillRect(xx, P.y, 1, P.h);
      const s2 = `${PL.si(v, 1)} tok/s  −${TK.xh.toFixed(1)}s`, w2 = tw(ctx, s2, 9, 700) + 8, bx = clamp(xx + 6, P.x, P.x + P.w - w2);
      ctx.fillStyle = 'rgba(14,14,14,0.92)'; ctx.fillRect(bx, P.y + 2, w2, 14);
      T(ctx, s2, bx + 4, P.y + 12, 9, 700, '#f4f4f4');
    } else xhDraw('tokens', ctx, P.x + P.w, step * 2, P.y, P.y + P.h, P.x);
    return y + 80 + dy + chartH;
  }
  function tkxAgents(ctx, x, y, w, rowH, ncol) {
    const C = PL.C, M = sim.model;
    L(ctx, 'AGENT STREAMS', x, y, 9.5);
    const fl = inFlight(), bz = busyCount();
    T(ctx, w >= 300 ? `${bz}/12 busy · ${fl} in flight` : `${bz}/12 busy`, x + w, y, 9.5, 400, C.dim, 'right');
    void M;
    y += 18;
    const per = Math.ceil(12 / ncol), gap = 28, cw = (w - gap * (ncol - 1)) / ncol;
    for (const a of sim.agents) {
      const c = Math.floor(a.i / per), cx = x + c * (cw + gap), X = cx + cw;
      const yy = y + (a.i % per) * rowH;
      T(ctx, a.id, cx, yy, 9.5, 400, C.faint);
      T(ctx, a.role, cx + 22, yy, 9.5, 400, a.color);
      const bx = cx + 74, bwid = cw - 74 - 92;
      ctx.fillStyle = '#1b1b1b'; ctx.fillRect(bx, yy - 7, bwid, 6);
      ctx.fillStyle = a.color; ctx.globalAlpha = a.state === 'working' ? 0.9 : 0.35;
      ctx.fillRect(bx, yy - 7, Math.max(1, bwid * clamp(a.rate / 2600)), 6);
      ctx.globalAlpha = 1;
      T(ctx, PL.si(a.rate, 1) + '/s', X - 40, yy, 9.5, 500, a.state === 'working' ? C.fg : C.dim, 'right');
      T(ctx, a.state === 'working' ? 'work' : a.state === 'dispatch' ? 'disp' : a.state, X, yy, 9, 400, a.state === 'dispatch' ? C.pink : a.state === 'working' ? C.fg2 : C.faint, 'right');
    }
    return y + per * rowH;
  }
  function tkxContext(ctx, x, y, w, sn, H) {
    const C = PL.C, M = sim.model, X = x + w;
    L(ctx, 'CONTEXT WINDOW', x, y, 9.5);
    T(ctx, `${grp(M.ctxUsed)} / ${grp(M.ctxMax)}`, X, y, 10, 500, C.fg, 'right');
    y += 8;
    const used = M.ctxUsed / M.ctxMax, sys = 9200 / M.ctxMax, cached = Math.max(0, used * M.cacheHit - sys);
    ctx.fillStyle = '#1b1b1b'; ctx.fillRect(x, y, w, 10);
    const parts = [['system', sys, '#8a8a8a'], ['cached', cached, C.lav], ['fresh', Math.max(0, used - sys - cached), '#e0e0e0']];
    let xx = x;
    for (const [, f, c] of parts) { const ww = f * w; ctx.fillStyle = c; ctx.fillRect(sn(xx), y, Math.max(0, sn(xx + ww) - sn(xx) - 1), 10); xx += ww; }
    if (PL.time.t - TK.compactT < 2.5) { ctx.globalAlpha = clamp(1 - (PL.time.t - TK.compactT) / 2.5); ctx.fillStyle = C.amber; ctx.fillRect(x, y + 12, w, 1); ctx.globalAlpha = 1; }
    y += 24;
    let lx = x;
    for (const [k, f, c] of parts.concat([['free', 1 - used, '#1b1b1b']])) {
      const s = `${k} ${PL.si(f * M.ctxMax, 1)}`, sw = tw(ctx, s, 9, 400);
      if (lx + 10 + sw > X + 2) { lx = x; y += 14; }
      ctx.fillStyle = c; ctx.fillRect(lx, y - 6, 6, 6);
      if (k === 'free') { ctx.strokeStyle = '#3a3a3a'; ctx.strokeRect(lx + 0.5, y - 5.5, 5, 5); }
      T(ctx, s, lx + 10, y, 9, 400, C.dim);
      lx += sw + 22;
    }
    y += 22;
    const kv = [
      ['CACHE HIT', Math.round(M.cacheHit * 100) + ' %', C.lav], ['TTFT', Math.round(TK.ttft) + ' ms', C.fg],
      ['REQUESTS', grp(TK.reqs), C.fg2], ['COMPACTIONS', String(TK.compactN), TK.compactN ? C.amber : C.fg2],
      ['AVG OUT', grp(M.total / Math.max(1, TK.reqs)) + ' tok', C.fg2], ['FREE', grp(M.ctxMax - M.ctxUsed), C.fg2],
    ];
    for (let i = 0; i < kv.length; i++) {
      const cx = x + (i % 2) * (w / 2 + 8), cy = y + Math.floor(i / 2) * 17;
      if (cy > H - 4) break;
      L(ctx, kv[i][0], cx, cy, 8.5);
      T(ctx, kv[i][1], cx + w / 2 - 8, cy, 10, 500, kv[i][2], 'right');
    }
    return y + 3 * 17;
  }
  function tkxRequests(ctx, tx, ry, w, H) {
    const C = PL.C, X = tx + w;
    ctx.fillStyle = '#262626'; ctx.fillRect(tx, ry - 12, w, 1);
    L(ctx, 'RECENT REQUESTS', tx, ry + 4, 10);
    T(ctx, `${grp(TK.reqs)} total`, X, ry + 4, 9.5, 400, C.faint, 'right');
    ry += 24;
    // column set by width: TIME / ROLE / TITLE drop out as it narrows (phone keeps agent, paper, ttft, tokens, status)
    const narrow = w < 420;
    const cx = narrow ? { agent: tx, role: tx + 24, paper: tx + 72, ttft: X - 122, out: X - 62, st: X }
      : { time: tx, agent: tx + 74, role: tx + 116, paper: tx + 180, title: tx + 236, ttft: X - 170, out: X - 92, st: X };
    const showT = !narrow && X - 170 - 60 - (tx + 236) >= 90;
    const head = [['TIME', 'time'], ['AGENT', 'agent'], ['ROLE', 'role'], ['PAPER', 'paper'], ['TITLE', 'title'], ['TTFT', 'ttft', 1], ['OUT TOK', 'out', 1], ['STATUS', 'st', 1]];
    for (const [lab, k, r] of head) { if (cx[k] == null || (k === 'title' && !showT)) continue; L(ctx, narrow && k === 'agent' ? 'AG' : lab, cx[k], ry, 8.5, C.dim, r ? 'right' : 'left'); }
    ctx.fillStyle = '#222'; ctx.fillRect(tx, ry + 5, w, 1);
    ry += 19;
    const rows = Math.max(0, Math.floor((H - ry + 12) / 16));
    const list = TK.reqLog.slice(-rows).reverse();
    const sel = PL.selected ? PL.selected() : PL.stage && typeof PL.stage.selected === 'number' ? PL.stage.selected : -1;
    for (const q of list) {
      const a = sim.agents[q.agent], p = sim.papers[q.paper];
      const tok = q.done ? q.tok : a ? a.tokens - q.tok0 : 0;
      const live = !q.done;
      if (q.paper === sel) { ctx.fillStyle = 'rgba(233,165,176,0.08)'; ctx.fillRect(tx, ry - 11, w, 15); ctx.fillStyle = C.pink; ctx.fillRect(tx, ry - 11, 1, 15); }
      if (cx.time != null) T(ctx, PL.hhmmss(q.u != null ? q.u : uptime() - (PL.time.t - q.t)), cx.time, ry, 9.5, 400, C.faint);
      T(ctx, PL.pad(q.agent + 1), cx.agent, ry, 9.5, 400, C.fg2);
      T(ctx, q.role, cx.role, ry, 9.5, 400, PL.DATA.ROLE_COLOR[q.role] || C.fg2);
      T(ctx, p ? p.id : '—', cx.paper, ry, 9.5, 500, q.paper === sel ? C.pink : C.fg);
      if (showT) {
        ctx.font = PL.font(9.5, 400);
        let s2 = p ? p.title : ''; const tw2 = cx.ttft - 60 - cx.title;
        if (ctx.measureText(s2).width > tw2) { while (s2.length > 4 && ctx.measureText(s2 + '…').width > tw2) s2 = s2.slice(0, -1); s2 += '…'; }
        T(ctx, s2, cx.title, ry, 9.5, 400, C.dim);
      }
      T(ctx, Math.round(q.ttft) + ' ms', cx.ttft, ry, 9.5, 400, C.fg2, 'right');
      T(ctx, grp(Math.max(0, tok)), cx.out, ry, 9.5, 500, live ? '#f4f4f4' : C.fg2, 'right');
      T(ctx, live ? 'streaming' : q.ok ? 'done' : 'flagged', cx.st, ry, 9.5, live ? 500 : 400, live ? C.lav : q.ok ? C.green : C.pink, 'right');
      ry += 16;
      if (ry > H + 2) break;
    }
  }
  function tkxTranscript(ctx, tx, y, w, h) {
    const C = PL.C;
    L(ctx, 'TRANSCRIPT · LIVE', tx, y + 10, 10);
    if (w > 560) T(ctx, 'newest token bright · subword boundaries underlined', tx + w, y + 10, 9.5, 400, C.faint, 'right');
    dotted(ctx, tx, tx + w, y + 20, '#2a2a2a', 1, 2);
    tkStream(ctx, tx, y + 26, w, h - 26, 12, 18, true);
  }
  function tkExpanded(ctx, W, H, sn) {
    if (W >= 880 && W >= H * 1.05) {
      const LW = Math.round(clamp(W * 0.3, 300, 420));
      let y = tkxHead(ctx, 0, 0, LW, 150, sn) + 38;
      const rowH = clamp((H - y - 18 - 190) / 12, 12, 17);
      y = tkxAgents(ctx, 0, y, LW, rowH, 1) + 18;
      tkxContext(ctx, 0, y, LW, sn, H);
      const tx = LW + 48, reqH = Math.round(clamp(H * 0.26, 120, 220));
      tkxTranscript(ctx, tx, 0, W - tx, H - reqH - 18);
      tkxRequests(ctx, tx, H - reqH, W - tx, H);
    } else if (W < 560) {
      // phone: head, context, agent streams, transcript, recent requests, all full width
      let y = tkxHead(ctx, 0, 0, W, 96, sn) + 30;
      y = tkxContext(ctx, 0, y, W, sn, H) + 12;
      y = tkxAgents(ctx, 0, y, W, 15, 1) + 16;
      let reqH = Math.round(clamp(H * 0.2, 110, 200));
      if (H - reqH - 18 - y < 110) reqH = 0;
      tkxTranscript(ctx, 0, y, W, H - (reqH ? reqH + 18 : 0) - y);
      if (reqH) tkxRequests(ctx, 0, H - reqH, W, H);
    } else {
      const half = Math.round((W - 32) / 2);
      const b1 = tkxHead(ctx, 0, 0, half, 130, sn);
      tkxContext(ctx, half + 32, 10, W - half - 32, sn, H);
      let y = b1 + 34;
      y = tkxAgents(ctx, 0, y, W, 16, W >= 560 ? 2 : 1) + 18;
      let reqH = Math.round(clamp(H * 0.24, 120, 230));
      if (H - reqH - 18 - y < 120) reqH = 0; // short box: the transcript wins
      tkxTranscript(ctx, 0, y, W, H - (reqH ? reqH + 18 : 0) - y);
      if (reqH) tkxRequests(ctx, 0, H - reqH, W, H);
    }
  }
  PL.panel('tokens', {
    // drawn every display frame (≈0.15 ms at deck size): the tokens/s trace scrolls continuously and the
    // transcript's line scroll eases at the display rate instead of in 2-frame steps
    fps: 60,
    init(api) { injectCSS(); tkInit(api); },
    frame(dt, t, api) {
      const tr = now(), rdt = Math.min(0.1, Math.max(0, tr - (TK.last || tr))); TK.last = tr;
      const tps = sim.series.tps;
      if (tps.i !== TK.tpsI) { TK.tpsI = tps.i; TK.tpsPushT = sim.t; }
      TK.tpsFrac = clamp((sim.t - TK.tpsPushT) * 30, 0, 1);
      TK.rdt = rdt;
      tkUpdate(dt, rdt);
      TK.xh = null;
      tkDraw(api);
      if ((TK._tt = (TK._tt || 0) + rdt) > 0.25) { TK._tt = 0; tkText(api); } // DOM after canvas
      xhEmit('tokens', TK.xh);
    },
    expand(on, api) { TK.cols = 0; tkText(api); },
  });

  /* ================================================================ ATTENTION */
  const AT = {
    cv: null, api: null, mx: -1, my: -1, hov: -1, pin: -1, cur: -1, bx: 0, by: 0, init: false,
    pat: new Float32Array(256), prev: new Float32Array(256), blend: 1, ent: 0, sink: 0, pmax: 1,
    info: [], lh: [], tick: -1, pushT: -0, last: -0, phov: -1,
    txt: false, _tt: -0, type: '', smn: -0, smx: -0, sInit: false,
  };
  const HTYPES = [['previous', 'local', 'positional', 'local', 'previous'], ['induction', 'local', 'copy', 'stripe', 'induction'], ['sink', 'broad', 'retrieval', 'sink', 'stripe']];
  function headInfo(l, h) {
    const k = l * 12 + h;
    if (AT.info[k]) return AT.info[k];
    const r = PL.mulberry32(0xa77e0 + l * 131 + h * 17);
    const grpI = l < 4 ? 0 : l < 8 ? 1 : 2;
    const type = HTYPES[grpI][Math.floor(r() * 5)];
    const I = { type, seed: 1200 + k, band: 2.6, w: 1.2, off: 0, sinkS: 0.5 + 0.6 * r(), temp: 1.5, stripes: [] };
    I.temp = 1;   // (literal 1.5: the field is a double from the start; 'broad' heads store 1.7)
    const ns = 1 + Math.floor(r() * 3);
    for (let s = 0; s < ns; s++) I.stripes.push({ c: 1 + Math.floor(r() * 12), s: 0.6 + 1.0 * r() });
    switch (type) {
      case 'previous': I.off = 1; I.w = 0.45; I.band = 3.6; break;
      case 'local': I.w = 1.1 + 1.3 * r(); I.band = 2.4; break;
      case 'positional': I.w = 0.55; I.band = 2.0; I.stripes.push({ c: 2, s: 1.6 }); break;
      case 'induction': I.off = 3 + Math.floor(r() * 4); I.w = 0.5; I.band = 3.2; I.sinkS += 0.4; break;
      case 'copy': I.w = 0.4; I.band = 3.8; break;
      case 'stripe': I.band = 1.2; I.w = 1; for (const s of I.stripes) s.s += 1.2; break;
      case 'sink': I.band = 1.0; I.w = 1.6; I.sinkS = 3.4; break;
      case 'broad': I.band = 0.7; I.w = 5; I.temp = 1.7; break;
      case 'retrieval': I.band = 0.8; I.w = 1.2; for (const s of I.stripes) s.s += 1.8; break;
    }
    return (AT.info[k] = I);
  }
  /** 16 x 16 causal attention pattern for head (l,h) at sim time t; rows softmax over j <= i.
   *  Results go to HP_OUT (ent, sink, pmax) / HP.type; scratch rows and stripe tables are reused. */
  const HP_ROW = new Float64Array(16), HP_SC = new Int32Array(8), HP_SS = new Float64Array(8), HP_OUT = new Float64Array(3);
  const HP = { type: '' };
  function headPattern(l, h, t, out) {
    const I = headInfo(l, h), sd = I.seed;
    const w = I.w * (1 + 0.25 * noise1(t * 0.13, sd + 1));
    const temp = I.temp * (1 + 0.12 * noise1(t * 0.11, sd + 2));
    const ns = Math.min(8, I.stripes.length);
    for (let k = 0; k < ns; k++) {
      const st = I.stripes[k];
      HP_SC[k] = clamp(Math.round(st.c + 1.6 * noise1(t * 0.06 + k * 7.1, sd + 3)), 0, 15);
      HP_SS[k] = st.s * (0.75 + 0.25 * noise1(t * 0.5 + k, sd + 4));
    }
    let ent = 0, sink = 0, pmax = 0;
    const row = HP_ROW, band = I.band, off = I.off, sinkS = I.sinkS, w2 = 2 * w * w, s5 = sd + 5;
    for (let i = 0; i < 16; i++) {
      let mx = -1e9;
      for (let j = 0; j <= i; j++) {
        const d = i - j - off;
        let lg = band * Math.exp(-(d * d) / w2);
        if (j === 0) lg += sinkS;
        for (let k = 0; k < ns; k++) if (j === HP_SC[k]) lg += HP_SS[k];
        // lg += 0.4 * PL.noise1(t * 0.35 + i * 0.91 + j * 1.37, sd + 5), inlined (same arithmetic):
        // as a call it boxed its double argument and result 136 times per frame
        const nx = t * 0.35 + i * 0.91 + j * 1.37, ni = Math.floor(nx), nf = nx - ni, nu = nf * nf * (3 - 2 * nf);
        let h0 = Math.imul(ni ^ Math.imul(s5, 0x27d4eb2d), 0x85ebca6b); h0 ^= h0 >>> 13; h0 = Math.imul(h0, 0xc2b2ae35); h0 ^= h0 >>> 16;
        let h1 = Math.imul((ni + 1) ^ Math.imul(s5, 0x27d4eb2d), 0x85ebca6b); h1 ^= h1 >>> 13; h1 = Math.imul(h1, 0xc2b2ae35); h1 ^= h1 >>> 16;
        lg += 0.4 * (((h0 >>> 0) / 4294967296 * 2 - 1) * (1 - nu) + ((h1 >>> 0) / 4294967296 * 2 - 1) * nu);
        lg /= temp;
        row[j] = lg; if (lg > mx) mx = lg;
      }
      let sum = 0;
      for (let j = 0; j <= i; j++) { row[j] = Math.exp(row[j] - mx); sum += row[j]; }
      for (let j = 0; j < 16; j++) {
        const p = j <= i ? row[j] / sum : -1;
        out[i * 16 + j] = p;
        if (p > 0) { ent -= p * Math.log(p); if (i >= 3 && p > pmax) pmax = p; }
      }
      sink += row[0] / sum;
    }
    HP_OUT[0] = ent / 16; HP_OUT[1] = sink / 16; HP_OUT[2] = Math.max(pmax, 0.05); HP.type = I.type;
  }
  function atInit(api) {
    AT.api = api;
    // every head's descriptor up front: the first focus on a head then never changes an object shape mid-run
    for (let l = 0; l < 12; l++) for (let h = 0; h < 12; h++) headInfo(l, h);
    AT.cv = PL.panelCanvas(api.body);
    track(AT, AT.cv.canvas);
    AT.cv.canvas.addEventListener('click', () => {
      if (AT.hov >= 0) AT.pin = AT.pin === AT.hov ? -1 : AT.hov;
      else AT.pin = -1;
    });
    // layer x time history (4 Hz, 24 s), backfilled from the current state
    // History: run the sim's own attention process (4 Hz retarget with p = 0.12, targets rand^2.6,
    // eased at 2.4/s) forward from the current state with a seeded stream, then play it backwards in
    // time, so the backfill has the live texture and ends exactly at the current state.
    const A = sim.attn, r = PL.mulberry32(0xa77e5);
    const v = Float32Array.from(A.v), tg = Float32Array.from(A.tgt), e = Math.exp(-2.4 * 0.25);
    const means = [];
    for (let k = 0; k < 96; k++) {
      const row = new Float32Array(12);
      for (let l = 0; l < 12; l++) { let s = 0; for (let h = 0; h < 12; h++) s += v[l * 12 + h]; row[l] = s / 12; }
      means.push(row);
      for (let i = 0; i < 144; i++) { if (r() < 0.12) tg[i] = Math.pow(r(), 2.6); v[i] = tg[i] + (v[i] - tg[i]) * e; }
      if (r() < 0.1) tg[Math.floor(r() * 144)] = 1;
    }
    for (let l = 0; l < 12; l++) {
      const s = new PL.Series(96, 0);
      for (let k = 95; k >= 0; k--) s.push(means[k][l]);
      AT.lh.push(s);
    }
    AT.tick = sim.tick; AT.pushT = sim.t;
    atText(api);
  }
  function atUpdate(dt, rdt) {
    const A = sim.attn;
    if (dt > 0) for (let k = 0; k < 144; k++) A.v[k] = damp(A.v[k], A.tgt[k], 2.4, dt);
    if (sim.tick !== AT.tick) {
      const m = clamp(sim.tick - AT.tick, 1, 96);
      for (let l = 0; l < 12; l++) {
        let s = 0; for (let h = 0; h < 12; h++) s += A.v[l * 12 + h];
        for (let k = 0; k < m; k++) AT.lh[l].push(s / 12);
      }
      AT.tick = sim.tick; AT.pushT = sim.t;
      AT.txt = true; // written after the canvas pass
    }
    const f = A.focus || { l: 5, h: 3 };
    const focus = AT.pin >= 0 ? AT.pin : AT.hov >= 0 ? AT.hov : f.l * 12 + f.h;
    if (focus !== AT.cur) {
      AT.prev.set(AT.pat); AT.blend = AT.cur < 0 ? 1 : 0; AT.cur = focus;
      if (!AT.init) { AT.bx = focus % 12; AT.by = (focus / 12) | 0; AT.init = true; }
    }
    headPattern((focus / 12) | 0, focus % 12, sim.t, AT.pat);
    AT.ent = HP_OUT[0]; AT.sink = HP_OUT[1]; AT.pmax = damp(AT.pmax, HP_OUT[2], 4, rdt); AT.type = HP.type;
    AT.blend = Math.min(1, AT.blend + rdt / 0.35);
    AT.bx = damp(AT.bx, focus % 12, 14, rdt); AT.by = damp(AT.by, (focus / 12) | 0, 14, rdt);
  }
  function atText(api) {
    const A = sim.attn;
    let act = 0; for (let k = 0; k < 144; k++) if (A.v[k] > 0.5) act++;
    fitMeta(api, [`${V(act)}${K('/144 active')}`, `${V(act)}${K('/144')}`]);
    const f = AT.cur >= 0 ? AT.cur : A.focus.l * 12 + A.focus.h;
    const I = headInfo((f / 12) | 0, f % 12);
    fitFoot(api, [
      `${K('entropy')} ${V(AT.ent.toFixed(2))} ${K('nats')}${SEP}${K('sink')} ${V(Math.round(AT.sink * 100) + '%')}${SEP}${K('type')} ${V(I.type)}${SEP}${V('12L × 12H')}`,
      `${K('entropy')} ${V(AT.ent.toFixed(2))}${SEP}${K('sink')} ${V(Math.round(AT.sink * 100) + '%')}${SEP}${K('type')} ${V(I.type)}`,
      `${K('H')} ${V(AT.ent.toFixed(2))}${SEP}${K('sink')} ${V(Math.round(AT.sink * 100) + '%')}${SEP}${K('type')} ${V(I.type)}`,
      `${K('H')} ${V(AT.ent.toFixed(2))}${SEP}${K('sink')} ${V(Math.round(AT.sink * 100) + '%')}`,
    ]);
  }
  /** heatmap of sim.attn.v at (x,y) with pitch p; returns hovered index */
  function atHeat(ctx, x, y, p, gap, sn, ex) {
    const A = sim.attn, C = PL.C;
    let hov = -1;
    for (let l = 0; l < 12; l++) for (let h = 0; h < 12; h++) {
      const k = l * 12 + h, v = A.v[k];
      const x0 = sn(x + h * p), y0 = sn(y + l * p), w = sn(x + h * p + p - gap) - x0, hh = sn(y + l * p + p - gap) - y0;
      ctx.fillStyle = gcol(0.03 + 0.97 * Math.pow(v, 0.85));
      ctx.fillRect(x0, y0, Math.max(1, w), Math.max(1, hh));
      if (ex && p >= 24) T(ctx, String(Math.round(v * 100)), x0 + w / 2, y0 + hh / 2 + 3.5, 9, 500, v > 0.55 ? 'rgba(0,0,0,0.7)' : 'rgba(255,255,255,0.32)', 'center');
      if (AT.mx >= x0 && AT.mx < x0 + p && AT.my >= y0 && AT.my < y0 + p) hov = k;
    }
    void C;
    return hov;
  }
  function atFocus(ctx, x, y, p, gap, sn, hcol) {
    const C = PL.C;
    const fx = x + AT.bx * p, fy = y + AT.by * p, s = p - gap;
    const col = hcol || C.pink;
    brackets(ctx, sn(fx - 2) - 0.0, sn(fy - 2), sn(s + 4), sn(s + 4), Math.max(2, Math.round(p * 0.38)), col);
    // row / column guides: hairlines just outside the grid, the length of one cell
    ctx.globalAlpha = 0.7;
    ctx.fillStyle = col;
    ctx.fillRect(sn(x - 3), sn(fy), 1, Math.max(1, sn(s)));
    ctx.fillRect(sn(fx), sn(y - 3), Math.max(1, sn(s)), 1);
    ctx.globalAlpha = 1;
    return { fx, fy, s };
  }
  function atPattern(ctx, x, y, q, sn, ex, labels) {
    const C = PL.C, pat = AT.pat, prev = AT.prev, b = AT.blend;
    const inv = 1 / Math.pow(AT.pmax, 0.55);
    let hov = -1;
    for (let i = 0; i < 16; i++) for (let j = 0; j < 16; j++) {
      const x0 = sn(x + j * q), y0 = sn(y + i * q), w = sn(x + j * q + q - (q >= 4 ? 1 : 0)) - x0, hh = sn(y + i * q + q - (q >= 4 ? 1 : 0)) - y0;
      if (j > i) {
        // causal mask: masked keys as faint dots
        ctx.fillStyle = '#1c1c1c';
        ctx.fillRect(sn(x0 + w / 2 - 0.5), sn(y0 + hh / 2 - 0.5), 1, 1);
        continue;
      }
      const pv = pat[i * 16 + j], pp = prev[i * 16 + j];
      const v = lerp(pp > 0 ? pp : 0, pv, b);
      const d = clamp(Math.pow(Math.max(0, v), 0.55) * inv);
      ctx.fillStyle = gcol(0.04 + 0.96 * d);
      ctx.fillRect(x0, y0, Math.max(1, w), Math.max(1, hh));
      if (AT.mx >= x0 && AT.mx < x0 + q && AT.my >= y0 && AT.my < y0 + q) hov = i * 16 + j;
    }
    // argmax per query row: a tiny pink tick on the strongest key
    if (q >= 4) {
      ctx.fillStyle = C.pink;
      for (let i = 1; i < 16; i++) {
        let bj = 0, bv = -1;
        for (let j = 0; j <= i; j++) if (pat[i * 16 + j] > bv) { bv = pat[i * 16 + j]; bj = j; }
        ctx.globalAlpha = 0.85;
        ctx.fillRect(sn(x + bj * q), sn(y + i * q + q - 1 - (q >= 4 ? 1 : 0)), Math.max(1, sn(q - 1)), 1);
      }
      ctx.globalAlpha = 1;
    }
    if (hov >= 0) {
      const i = hov >> 4, j = hov & 15;
      ctx.strokeStyle = 'rgba(240,240,240,0.9)'; ctx.lineWidth = 1;
      ctx.strokeRect(sn(x + j * q) - 1.5, sn(y + i * q) - 1.5, sn(q) + 2, sn(q) + 2);
    }
    void labels; void ex;
    return hov;
  }
  /** last 16 prose words of the token stream (cross-link: the pattern is over the live transcript) */
  function atTokens() {
    const out = [];
    for (let k = TK.items.length - 1; k >= 0 && out.length < 16; k--) if (TK.items[k].k === 0) out.push(TK.items[k].s);
    while (out.length < 16) out.push('·');
    return out.reverse();
  }
  const HLS = [];   // 'L01·H01' head labels, built once
  const hlc = (l, h) => HLS[l * 12 + h] || (HLS[l * 12 + h] = hl(l, h));
  const AT_ROWS = [0, 5, 11], AT_COLS = [5, 11];
  const AT_ITEMS = [['TYPE', '', ''], ['ENTROPY', '', ''], ['SINK', '', ''], ['PEAK', '', '']], AT_FIRST = ['', '', ''], AT_SROWS = [AT_FIRST, null, null, null];
  const fx2 = (v) => v.toFixed(2);
  function atDraw(api) {
    const cv = AT.cv, ctx = cv.ctx, W = cv.w, H = cv.h, C = PL.C, A = sim.attn;
    DPRc = cv.dpr;
    const sn = SNAP;
    ctx.clearRect(0, 0, W, H);
    if (W < 80 || H < 24) return;
    if (api.expanded) return atExpanded(ctx, W, H, sn);
    // short rails (e.g. 1366×768 gives a 48 px body): no axis row, the two grids use the full height and
    // the readouts become one line each; taller: axis labels on top, two-line readouts, layer × time strip
    const short = H < 72;
    const top = short ? 0 : 11, gut = short ? 0 : 14, marg = 9, gap = short ? 8 : 12;
    const readW = W >= 200 ? Math.round(clamp(W * 0.24, 58, 78)) : 0;
    let S = Math.min(H - top, (W - gut - marg - gap - (readW ? readW + 8 : 0)) / 2);
    S = Math.floor(S);
    const p = S / 12, q = S / 16;
    const hx = gut, hy = top, px = gut + S + marg + gap, py = top;
    if (!short) {
      for (const l of AT_ROWS) T(ctx, NUM100[l + 1], gut - 4, hy + l * p + p / 2 + 2.5, 7, 400, C.faint, 'right');
      L(ctx, 'HEAD', hx, 7, 7, C.faint);
      for (const h of AT_COLS) T(ctx, NUM100[h + 1], hx + h * p + p / 2, 7, 7, 400, C.faint, 'center');
    }
    const hov = atHeat(ctx, hx, hy, p, p >= 6 ? 1 : 0.5, sn, false);
    AT.hov = hov;
    // layer marginals (mean activity per layer)
    for (let l = 0; l < 12; l++) {
      let m = 0; for (let h = 0; h < 12; h++) m += A.v[l * 12 + h]; m /= 12;
      const isF = l === ((AT.cur / 12) | 0);
      ctx.fillStyle = isF ? '#e8e8e8' : '#5a5a5a';
      ctx.fillRect(sn(hx + S + 3), sn(hy + l * p + p * 0.3), Math.max(1, sn(m * (marg - 3))), Math.max(1, sn(p * 0.4)));
    }
    const fcol = AT.pin >= 0 ? '#f4f4f4' : C.pink;
    const F = atFocus(ctx, hx, hy, p, p >= 6 ? 1 : 0.5, sn, fcol);
    // leader: focused head -> its pattern
    {
      const yL = sn(clamp(F.fy + F.s / 2, py + 2, py + S - 2));
      ctx.globalAlpha = 0.55; ctx.fillStyle = fcol;
      const x0 = sn(F.fx + F.s + 3), xm = sn(hx + S + marg + 2);
      if (xm > x0) dotted(ctx, x0, xm, sn(F.fy + F.s / 2), fcol, 1, 2);
      ctx.fillRect(xm, Math.min(yL, sn(F.fy + F.s / 2)), 1, Math.abs(yL - sn(F.fy + F.s / 2)) + 1);
      ctx.fillRect(xm, yL, px - 3 - xm, 1);
      ctx.globalAlpha = 1;
    }
    // pattern
    const ph = atPattern(ctx, px, py, q, sn, false);
    const fl = (AT.cur / 12) | 0, fh = AT.cur % 12;
    if (!short) {
      if (ph >= 0) {
        const i = ph >> 4, j = ph & 15, v = AT.pat[ph];
        T(ctx, `q${PL.pad(i)}→k${PL.pad(j)}`, px, 7, 7, 700, '#f4f4f4');
        T(ctx, v.toFixed(2), px + S, 7, 7, 500, C.fg2, 'right');
      } else {
        T(ctx, hlc(fl, fh), px, 7, 7.5, 700, fcol);
        if (S >= 64) T(ctx, mfn(13, A.v[AT.cur], fx2), px + S, 7, 7, 500, C.fg2, 'right');
      }
    }
    // readout column (row arrays reused; value strings re-formatted only when they change)
    if (readW) {
      const rx = px + S + 9, rw = W - rx;
      let top2 = 0; for (let k = 1; k < 144; k++) if (A.v[k] > A.v[top2]) top2 = k;
      const items = AT_ITEMS;
      items[0][1] = AT.type || ''; items[0][2] = C.fg;
      items[1][1] = mfn(14, AT.ent, fx2); items[1][2] = C.fg2;
      items[2][1] = PCT100[Math.max(0, Math.min(100, Math.round(AT.sink * 100)))]; items[2][2] = C.fg2;
      const it3 = items[3];
      if (AT.pin >= 0) { it3[0] = 'PINNED'; it3[1] = 'click ✕'; it3[2] = '#f4f4f4'; }
      else if (AT.hov >= 0) { it3[0] = 'PREVIEW'; it3[1] = 'click pin'; it3[2] = C.fg2; }
      else { it3[0] = 'PEAK'; it3[1] = hlc((top2 / 12) | 0, top2 % 12); it3[2] = C.fg2; }
      if (short) {
        // focused head first (it replaces the label row above the pattern), then one line per readout
        if (ph >= 0) { AT_FIRST[0] = `q${PL.pad(ph >> 4)}→k${PL.pad(ph & 15)}`; AT_FIRST[1] = AT.pat[ph].toFixed(2); AT_FIRST[2] = '#f4f4f4'; }
        else { AT_FIRST[0] = hlc(fl, fh); AT_FIRST[1] = mfn(13, A.v[AT.cur], fx2); AT_FIRST[2] = fcol; }
        const rows = AT_SROWS;
        rows[1] = items[0]; rows[2] = items[1]; rows[3] = items[2];
        const pitch = Math.max(10, Math.min(13, H / rows.length));
        for (let i = 0; i < rows.length; i++) {
          const yy = Math.round(pitch * i + pitch * 0.5 + 3);
          if (yy > H) break;
          if (i === 0) { T(ctx, rows[0][0], rx, yy, 7.5, 700, rows[0][2]); T(ctx, rows[0][1], W, yy, 7, 500, C.fg2, 'right'); continue; }
          L(ctx, rows[i][0] === 'ENTROPY' && rw < 74 ? 'ENT' : rows[i][0], rx, yy, 7, C.dim);
          T(ctx, rows[i][1], W, yy, 7.5, 500, rows[i][2], 'right');
        }
      } else {
        const pitch = Math.min(22, S / 4);
        const two = pitch >= 17; // label above value, else label + value on one line
        for (let i = 0; i < items.length; i++) {
          const yy = py + i * pitch;
          if (yy + (two ? 15 : 8) > H) break;
          const lc = i === 3 && AT.pin >= 0 ? '#bdbdbd' : C.dim;
          let s2 = items[i][1];
          if (two) {
            L(ctx, items[i][0], rx, yy + 7, 7, lc);
            while (s2.length > 2 && tw(ctx, s2, 7, 500) > rw) s2 = s2.slice(0, -1);   // measured at the label font, as before
            T(ctx, s2, rx, yy + 16, 7.5, 500, items[i][2]);
          } else {
            L(ctx, items[i][0] === 'ENTROPY' ? 'ENT' : items[i][0], rx, yy + 8, 7, lc);
            T(ctx, s2, W, yy + 8, 7.5, 500, items[i][2], 'right');
          }
        }
      }
    }
    // tall: layer x time strip under the grids
    const sy = top + S + 14, shh = H - sy;
    if (shh >= 30) {
      L(ctx, 'LAYER × TIME · 24 s', 0, sy + 1, 7);
      atStrip(ctx, gut, sy + 5, W - gut, shh - 5, sn);
    }
  }
  function atStrip(ctx, x, y, w, h, sn) {
    const n = 96, rh = h / 12, cw = w / (n - 1);
    const frac = clamp((sim.t - AT.pushT) / 0.25, 0, 1);
    // contrast-stretch over the visible window (eased so the scale never jumps)
    let mn = 1, mx = 0;
    for (let l = 0; l < 12; l++) for (let k = 0; k < n; k++) { const v = AT.lh[l].get(k); if (v < mn) mn = v; if (v > mx) mx = v; }
    if (!AT.sInit) { AT.sInit = true; AT.smn = mn; AT.smx = mx; }
    AT.smn = lerp(AT.smn, mn, 0.05); AT.smx = lerp(AT.smx, mx, 0.05);
    const lo = AT.smn, inv = 1 / Math.max(0.05, AT.smx - AT.smn);
    ctx.save(); ctx.beginPath(); ctx.rect(x, y, w, h); ctx.clip();
    for (let l = 0; l < 12; l++) {
      const s = AT.lh[l];
      const y0 = sn(y + l * rh), y1 = sn(y + (l + 1) * rh) - (rh >= 3 ? 1 : 0);
      for (let k = 0; k < n; k++) {
        const x0 = sn(x + w - (n - 1 - k + frac) * cw), x1 = sn(x + w - (n - 2 - k + frac) * cw);
        ctx.fillStyle = gcol(0.04 + 0.86 * Math.pow(clamp((s.get(k) - lo) * inv), 1.3));
        ctx.fillRect(x0, y0, Math.max(0.5, x1 - x0 - (cw >= 3 ? 1 : 0)), Math.max(0.5, y1 - y0));
      }
    }
    ctx.restore();
    const fl = (AT.cur / 12) | 0;
    ctx.fillStyle = PL.C.pink; ctx.fillRect(sn(x - 4), sn(y + fl * rh + rh / 2 - 0.5), 2, 1);
    xhDraw('attention', ctx, x + w, cw * 4, y, y + h, x); // one column per 0.25 s tick
  }
  function atTopHeads(ctx, lx, y, listW, bot, fcol) {
    const C = PL.C, A = sim.attn, X = lx + listW;
    L(ctx, 'TOP HEADS', lx, y + 10, 10);
    const order = Array.from({ length: 144 }, (_, k) => k).sort((a, b) => A.v[b] - A.v[a]);
    y += 34;
    L(ctx, 'HEAD', lx, y, 8.5); L(ctx, 'TYPE', lx + 64, y, 8.5); L(ctx, 'ACT', X, y, 8.5, C.dim, 'right');
    ctx.fillStyle = '#262626'; ctx.fillRect(lx, y + 5, listW, 1);
    y += 19;
    for (let r = 0; r < 14 && y < bot; r++) {
      const k = order[r], v = A.v[k], I = headInfo((k / 12) | 0, k % 12), isF = k === AT.cur;
      T(ctx, hl((k / 12) | 0, k % 12), lx, y, 9.5, isF ? 700 : 400, isF ? fcol : C.fg2);
      T(ctx, I.type, lx + 64, y, 9.5, 400, C.dim);
      const bx = lx + 140, bw = listW - 140 - 40;
      ctx.fillStyle = '#1c1c1c'; ctx.fillRect(bx, y - 7, bw, 6);
      ctx.fillStyle = isF ? fcol : '#cfcfcf'; ctx.fillRect(bx, y - 7, Math.max(1, bw * v), 6);
      T(ctx, v.toFixed(2), X, y, 9.5, 500, C.fg, 'right');
      y += 17;
    }
    return y;
  }
  function atTypes(ctx, lx, y, w, bot, fcol) {
    const C = PL.C, X = lx + w;
    if (y > bot - 30) return;
    L(ctx, 'HEAD TYPES', lx, y, 9); y += 16;
    const cnt = {};
    for (let k = 0; k < 144; k++) { const t = headInfo((k / 12) | 0, k % 12).type; cnt[t] = (cnt[t] || 0) + 1; }
    const ent = Object.entries(cnt).sort((a, b) => b[1] - a[1]);
    for (const [t, c] of ent) {
      if (y > bot) break;
      T(ctx, t, lx, y, 9.5, 400, t === AT.type ? '#f4f4f4' : C.dim);
      ctx.fillStyle = t === AT.type ? fcol : '#4a4a4a'; ctx.fillRect(lx + 90, y - 6, Math.min(c * 3, w - 120), 5);
      T(ctx, String(c), X, y, 9.5, 400, C.fg2, 'right');
      y += 14;
    }
  }
  function atDistance(ctx, px, y0, PS, y1, sn, fcol) {
    const C = PL.C;
    if (y1 - y0 < 34) return;
    const hist = new Float32Array(16);
    let hm = 0;
    for (let d = 0; d < 16; d++) {
      let s = 0; for (let i = d; i < 16; i++) s += Math.max(0, AT.pat[i * 16 + i - d]);
      hist[d] = s / (16 - d); if (hist[d] > hm) hm = hist[d];
    }
    L(ctx, 'MASS BY DISTANCE  i − j', px, y0, 8.5);
    const by = y0 + 8, bh = y1 - by - 12, bw = PS / 16;
    let pk = 0; for (let d = 1; d < 16; d++) if (hist[d] > hist[pk]) pk = d;
    for (let d = 0; d < 16; d++) {
      const h = (hist[d] / (hm || 1)) * bh;
      ctx.fillStyle = d === pk ? fcol : '#8a8a8a';
      ctx.fillRect(sn(px + d * bw), sn(by + bh - h), Math.max(1, sn(bw - 2)), Math.max(1, sn(h)));
    }
    ctx.fillStyle = '#333'; ctx.fillRect(px, sn(by + bh) + 1, PS, 1);
    for (const d of [0, 5, 10, 15]) T(ctx, String(d), px + d * bw + bw / 2 - 1, by + bh + 11, 8.5, 400, C.faint, 'center');
  }
  /** phone-width expanded attention: heat map, pattern (with token labels), readouts, top heads and the
   *  layer × time strip stacked at full width */
  function atExpandedPhone(ctx, W, H, sn) {
    const C = PL.C, A = sim.attn;
    const stripH = Math.round(clamp(H * 0.14, 70, 130));
    const hx = 30, hy = 34;
    const p = Math.floor(Math.min((W - hx - 36) / 12, (H * 0.27) / 12));
    const S = 12 * p;
    L(ctx, 'LAYER × HEAD · MEAN ACTIVATION', 0, 10, 9.5);
    for (let i = 0; i < 12; i++) {
      if (p >= 17 || i % 2 === 0) T(ctx, p >= 17 ? 'H' + PL.pad(i + 1) : String(i + 1), hx + i * p + (p - 1) / 2, hy - 7, 8.5, 400, C.faint, 'center');
      if (p >= 11 || i % 2 === 0) T(ctx, 'L' + PL.pad(i + 1), hx - 5, hy + i * p + p / 2 + 3, 8.5, 400, C.faint, 'right');
    }
    AT.hov = atHeat(ctx, hx, hy, p, p >= 8 ? 2 : 1, sn, true);
    for (let l = 0; l < 12; l++) {
      let m = 0; for (let h = 0; h < 12; h++) m += A.v[l * 12 + h]; m /= 12;
      ctx.fillStyle = l === ((AT.cur / 12) | 0) ? '#e8e8e8' : '#5e5e5e';
      ctx.fillRect(hx + S + 5, sn(hy + l * p + p * 0.32), Math.max(1, m * 28), Math.max(2, sn(p * 0.34)));
    }
    const fcol = AT.pin >= 0 ? '#f4f4f4' : C.pink;
    atFocus(ctx, hx, hy, p, p >= 8 ? 2 : 1, sn, fcol);
    // pattern over the last 16 words of the live transcript
    const toks = atTokens();
    const fl = (AT.cur / 12) | 0, fh = AT.cur % 12;
    const ly = hy + S + 26;
    T(ctx, hl(fl, fh), 0, ly, 11, 700, fcol);
    T(ctx, `${AT.type} · ${A.v[AT.cur].toFixed(2)}`, tw(ctx, hl(fl, fh), 11, 700) + 10, ly, 10, 400, C.fg2);
    const px = 64, py = ly + 12;
    const q = Math.floor(Math.min((W - px - 4) / 16, (H - stripH - 40 - py - 110) / 16));
    const PS = 16 * q, lfs = Math.min(8.5, q * 0.72), every = lfs >= 7 ? 1 : 2;
    for (let i = 0; i < 16; i += every) {
      let s2 = toks[i]; while (s2.length > 9) s2 = s2.slice(0, -1);
      T(ctx, s2, px - 5, py + i * q + q / 2 + 3, Math.max(7, lfs), 400, i === 15 ? '#f4f4f4' : C.dim, 'right');
    }
    for (let j = 0; j < 16; j += every) {
      let s2 = toks[j]; while (s2.length > 8) s2 = s2.slice(0, -1);
      ctx.save(); ctx.translate(px + j * q + q / 2 + 3, py + PS + 5); ctx.rotate(Math.PI / 2);
      T(ctx, s2, 0, 0, Math.max(7, lfs), 400, C.dim); ctx.restore();
    }
    const ph = atPattern(ctx, px, py, q, sn, true);
    let y = py + PS + 58;
    if (ph >= 0) T(ctx, `q ${toks[ph >> 4]} → k ${toks[ph & 15]}  ${AT.pat[ph].toFixed(3)}`, 0, y, 10, 700, '#f4f4f4');
    else T(ctx, `entropy ${AT.ent.toFixed(2)} nats · sink ${Math.round(AT.sink * 100)}%${AT.pin >= 0 ? ' · pinned' : ''}`, 0, y, 9.5, 400, C.dim);
    y += 18;
    const room = H - stripH - 34 - y;
    if (room > 150) atTopHeads(ctx, 0, y, W, H - stripH - 34, fcol);
    else if (room >= 46) atDistance(ctx, 0, y + 6, W, Math.min(y + 6 + 110, H - stripH - 30), sn, fcol);
    const sy = H - stripH;
    L(ctx, 'LAYER ACTIVITY × TIME · 24 s', 0, sy - 10, 9.5);
    for (let l = 0; l < 12; l += (stripH - 16) / 12 >= 9 ? 1 : 2) T(ctx, 'L' + PL.pad(l + 1), 24, sy + (l + 0.5) * (stripH - 16) / 12 + 3, 8.5, 400, l === fl ? fcol : C.faint, 'right');
    atStrip(ctx, 30, sy, W - 30, stripH - 16, sn);
    for (const s2 of [0, 12, 24]) T(ctx, s2 ? `−${s2}s` : 'now', clamp(W - (s2 / 24) * (W - 30), 44, W - 12), H - 2, 8.5, 400, C.faint, 'center');
  }
  function atExpanded(ctx, W, H, sn) {
    const C = PL.C, A = sim.attn;
    if (W < 560) return atExpandedPhone(ctx, W, H, sn);
    const portrait = W < 880 || W < H * 1.05;
    const stripH = Math.round(portrait ? clamp(H * 0.17, 100, 180) : clamp(H * 0.24, 110, 210));
    const topH = H - stripH - 40;
    const listW = portrait ? 0 : Math.round(clamp(W * 0.22, 240, 330));
    // heat pitch p and pattern pitch q = 0.75 p give two squares of equal size
    const p = portrait
      ? Math.floor(Math.min((W - 30 - 54 - 74 - 4) / 24, (H * 0.34) / 12))
      : Math.floor(Math.min((topH - 60) / 12, (W - listW - 40 - 30 - 54 - 60 - 90) / 24));
    const q = p * 0.75;
    const S = 12 * p, PS = 16 * q;
    const hx = 30, hy = 40;
    L(ctx, 'LAYER × HEAD · MEAN ACTIVATION', 0, 10, 10);
    for (let i = 0; i < 12; i++) {
      T(ctx, 'H' + PL.pad(i + 1), hx + i * p + (p - 1) / 2, hy - 8, 8.5, 400, C.faint, 'center');
      T(ctx, 'L' + PL.pad(i + 1), hx - 6, hy + i * p + p / 2 + 3, 8.5, 400, C.faint, 'right');
    }
    AT.hov = atHeat(ctx, hx, hy, p, 2, sn, true);
    // marginals: layer means (right), head means (below)
    for (let l = 0; l < 12; l++) {
      let m = 0; for (let h = 0; h < 12; h++) m += A.v[l * 12 + h]; m /= 12;
      ctx.fillStyle = l === ((AT.cur / 12) | 0) ? '#e8e8e8' : '#5e5e5e';
      ctx.fillRect(hx + S + 6, sn(hy + l * p + p * 0.32), Math.max(1, m * 40), Math.max(2, sn(p * 0.34)));
    }
    for (let h = 0; h < 12; h++) {
      let m = 0; for (let l = 0; l < 12; l++) m += A.v[l * 12 + h]; m /= 12;
      ctx.fillStyle = h === AT.cur % 12 ? '#e8e8e8' : '#5e5e5e';
      ctx.fillRect(sn(hx + h * p + p * 0.32), hy + S + 6, Math.max(2, sn(p * 0.34)), Math.max(1, m * 34));
    }
    const fcol = AT.pin >= 0 ? '#f4f4f4' : C.pink;
    const F = atFocus(ctx, hx, hy, p, 2, sn, fcol);
    // pattern with token labels (the last 16 words of the live transcript)
    const px = hx + S + 54 + 74, py = hy;
    const toks = atTokens();
    const fl = (AT.cur / 12) | 0, fh = AT.cur % 12;
    T(ctx, hl(fl, fh), px, 10, 11, 700, fcol);
    T(ctx, `${AT.type} · ${A.v[AT.cur].toFixed(2)}`, px + tw(ctx, hl(fl, fh), 11, 700) + 10, 10, 10, 400, C.fg2);
    if (PS > 300) T(ctx, 'query ↓ · key →', px + PS, 10, 9, 400, C.faint, 'right');
    const lfs = Math.min(8.5, q * 0.7), every = lfs >= 7 ? 1 : 2;
    for (let i = 0; i < 16; i += every) {
      let s = toks[i]; while (s.length > 10) s = s.slice(0, -1);
      T(ctx, s, px - 6, py + i * q + q / 2 + 3, Math.max(7, lfs), 400, i === 15 ? '#f4f4f4' : C.dim, 'right');
    }
    for (let j = 0; j < 16; j += every) {
      let s = toks[j]; while (s.length > 9) s = s.slice(0, -1);
      ctx.save(); ctx.translate(px + j * q + q / 2 + 3, py + PS + 6); ctx.rotate(Math.PI / 2);
      T(ctx, s, 0, 0, Math.max(7, lfs), 400, C.dim); ctx.restore();
    }
    {
      const yL = clamp(F.fy + F.s / 2, py + 4, py + PS - 4), xm = hx + S + 54;
      ctx.globalAlpha = 0.5; ctx.fillStyle = fcol;
      dotted(ctx, sn(F.fx + F.s + 4), xm, sn(F.fy + F.s / 2), fcol, 1, 2);
      ctx.fillRect(sn(xm), sn(Math.min(yL, F.fy + F.s / 2)), 1, Math.abs(yL - (F.fy + F.s / 2)) + 1);
      dotted(ctx, sn(xm), px - 66, sn(yL), fcol, 1, 2);
      ctx.globalAlpha = 1;
    }
    const ph = atPattern(ctx, px, py, q, sn, true);
    const sy0 = py + PS + 74;
    if (ph >= 0) T(ctx, `q ${toks[ph >> 4]} → k ${toks[ph & 15]}  ${AT.pat[ph].toFixed(3)}`, px, sy0, 10, 700, '#f4f4f4');
    else {
      const room = (portrait ? W : W - listW - 24) - px;
      const long = `entropy ${AT.ent.toFixed(2)} nats · sink ${Math.round(AT.sink * 100)}% · ${AT.pin >= 0 ? 'pinned (click to release)' : 'hover a head to preview · click to pin'}`;
      T(ctx, tw(ctx, long, 9.5, 400) <= room ? long : `entropy ${AT.ent.toFixed(2)} · sink ${Math.round(AT.sink * 100)}%${AT.pin >= 0 ? ' · pinned' : ''}`, px, sy0, 9.5, 400, C.dim);
    }
    if (!portrait) {
      atDistance(ctx, px, py + PS + 100, PS, H - stripH - 30, sn, fcol);
      atTypes(ctx, W - listW, atTopHeads(ctx, W - listW, 0, listW, topH, fcol) + 10, listW, topH, fcol);
    } else {
      // portrait: distance histogram under the heat map, then top heads | head types
      const dy = hy + S + 74;
      const dh = clamp(topH - dy - 300, 50, 120);
      atDistance(ctx, hx, dy, S, dy + dh, sn, fcol);
      const ry = Math.max(dy + dh + 24, sy0 + 30);
      const lw = Math.round(W * 0.56);
      atTopHeads(ctx, 0, ry, lw, topH, fcol);
      atTypes(ctx, lw + 32, ry + 10, W - lw - 32, topH, fcol);
    }
    // layer x time strip
    const sy = H - stripH;
    L(ctx, 'LAYER ACTIVITY × TIME · 24 s', 0, sy - 10, 10);
    for (let l = 0; l < 12; l++) T(ctx, 'L' + PL.pad(l + 1), 24, sy + (l + 0.5) * (stripH - 16) / 12 + 3, 8.5, 400, l === ((AT.cur / 12) | 0) ? fcol : C.faint, 'right');
    atStrip(ctx, 30, sy, W - 30, stripH - 16, sn);
    for (const s of [0, 6, 12, 18, 24]) T(ctx, s ? `−${s}s` : 'now', clamp(W - (s / 24) * (W - 30), 44, W - 12), H - 2, 8.5, 400, C.faint, 'center');
  }
  PL.panel('attention', {
    fps: 30,
    init(api) { injectCSS(); atInit(api); },
    frame(dt, t, api) {
      const tr = now(), rdt = Math.min(0.1, Math.max(0, tr - (AT.last || tr))); AT.last = tr;
      atUpdate(dt, rdt);
      atDraw(api);
      if (AT.txt || (AT._tt = (AT._tt || 0) + rdt) > 0.5) { AT._tt = 0; AT.txt = false; atText(api); }
    },
    expand(on, api) { atText(api); },
  });

  /* ================================================================ TRAINING
     Whole-run history is bounded: once it holds CAP buckets, neighbouring buckets fold pairwise (mean
     loss / val / lr / grad, min / max loss envelope, last EMA) and the stride doubles, so memory and the
     per-sample aggregation stay O(CAP) however long the page runs. The last RN raw samples (72 s at
     5 Hz) are kept separately at full resolution for the RECENT / GRAD NORM charts. */
  const DSTEP = 25, EVAL = 20, CLIP = 1.5, CAP = 8192, RN = 360; // one sim sample per 25 steps; eval every 20 samples (500 steps)
  const TR = {
    cv: null, api: null, mx: -1, my: -1, n: 0, cap: 0, stride: 1, fill: 0, raw: 0, ema: 0, acc: null,
    loss: null, lmin: null, lmax: null, val: null, lr: null, gn: null, sm: null,
    rl: new PL.Series(RN, 0), rv: new PL.Series(RN, 0), rg: new PL.Series(RN, 0), rs: new PL.Series(RN, 0),
    _i: false, easing: true, force: true, draws: 0, dw: -1, dh: -1, dmx: -2, dmy: -2, dex: null, pushT: -0, frac: -0,
    lastStep: 0, agg: null, aggRaw: -1, aggCols: -1, lo: 0.3, hi: 2.2, spikes: [], bests: [], bestStep: 0, bestK: 0, best: 9, last: 0, xh: null,
  };
  const TRK = ['loss', 'lmin', 'lmax', 'val', 'lr', 'gn', 'sm'];
  function trGrow() {
    const cap = Math.min(CAP, Math.max(1024, TR.cap * 2));
    for (const k of TRK) { const a = new Float32Array(cap); if (TR[k]) a.set(TR[k].subarray(0, TR.n)); TR[k] = a; }
    TR.cap = cap;
  }
  /** halve the whole-run history: pairs of buckets merge, the stride doubles, event indices follow */
  function trFold() {
    const h = TR.n >> 1;
    for (let i = 0; i < h; i++) {
      const a = 2 * i, b = a + 1;
      TR.loss[i] = (TR.loss[a] + TR.loss[b]) / 2; TR.val[i] = (TR.val[a] + TR.val[b]) / 2;
      TR.lr[i] = (TR.lr[a] + TR.lr[b]) / 2; TR.gn[i] = (TR.gn[a] + TR.gn[b]) / 2;
      TR.lmin[i] = Math.min(TR.lmin[a], TR.lmin[b]); TR.lmax[i] = Math.max(TR.lmax[a], TR.lmax[b]); TR.sm[i] = TR.sm[b];
    }
    TR.n = h; TR.stride *= 2; TR.fill = 0;
    for (const e of TR.spikes) e.k >>= 1;
    for (const e of TR.bests) e.k >>= 1;
    TR.bestK >>= 1;
  }
  function trPush(l, v, lr, gn) {
    const sIdx = TR.raw++, step = sIdx * DSTEP;
    const prevEma = sIdx ? TR.ema : l;
    TR.ema = sIdx ? prevEma * 0.85 + l * 0.15 : l;
    TR.rl.push(l); TR.rv.push(v); TR.rg.push(gn); TR.rs.push(TR.ema);
    if (TR.fill === 0) {
      if (TR.n >= TR.cap) trGrow();
      const k = TR.n++;
      TR.lmin[k] = l; TR.lmax[k] = l;
      TR.acc = { l: 0, v: 0, lr: 0, gn: 0 };
    }
    const k = TR.n - 1, A = TR.acc;
    A.l += l; A.v += v; A.lr += lr; A.gn += gn; TR.fill++;
    TR.loss[k] = A.l / TR.fill; TR.val[k] = A.v / TR.fill; TR.lr[k] = A.lr / TR.fill; TR.gn[k] = A.gn / TR.fill;
    if (l < TR.lmin[k]) TR.lmin[k] = l;
    if (l > TR.lmax[k]) TR.lmax[k] = l;
    TR.sm[k] = TR.ema;
    if (sIdx > 8 && l > prevEma + 0.14) { TR.spikes.push({ k, step, v: l, ema: prevEma }); if (TR.spikes.length > 200) TR.spikes.shift(); }
    if (v < TR.best) { if (v < TR.best - 0.003) { TR.bests.push({ k, step, v }); if (TR.bests.length > 40) TR.bests.shift(); } TR.best = v; TR.bestStep = step; TR.bestK = k; }
    if (TR.fill >= TR.stride) { TR.fill = 0; if (TR.n >= CAP) trFold(); }
    TR.aggRaw = -1;
  }
  /** step of whole-run bucket k (its last sample) */
  const trStep = (k) => Math.min(TR.raw - 1, k * TR.stride + TR.stride - 1) * DSTEP;
  function trAnalytic(st, r) {
    const x = st / 12400;
    const l = Math.max(0.05, 0.35 + 1.6 * Math.exp(-x * 3.2) + (0.03 + 0.06 * Math.exp(-x * 6)) * PL.gauss(r));
    const lr = 3e-4 * (0.5 + 0.5 * Math.cos(Math.min(x, 3) * 1.2)) * Math.min(1, (st + DSTEP) / 750);
    return [l, l + 0.06 + 0.04 * Math.abs(PL.gauss(r)), lr, Math.max(0.1, 0.9 + 0.35 * PL.gauss(r) + 1.4 * Math.exp(-st / 900))];
  }
  function trInit(api) {
    TR.api = api;
    TR.cv = PL.panelCanvas(api.body);
    track(TR, TR.cv.canvas);
    const T0 = sim.train, S = sim.series;
    const N0 = Math.min(S.loss.count, S.loss.n);
    const first = T0.step - (N0 - 1) * DSTEP;
    const r = PL.mulberry32(0x7a11e);
    for (let st = 0; st < first; st += DSTEP) trPush(...trAnalytic(st, r));
    for (let k = 0; k < N0; k++) { const i = S.loss.n - N0 + k; trPush(S.loss.get(i), S.valLoss.get(i), S.lr.get(i), S.gradNorm.get(i)); }
    TR.lastStep = T0.step;
    trText(api);
  }
  function trUpdate() {
    const T0 = sim.train, S = sim.series;
    if (T0.step === TR.lastStep) return false;
    const m = Math.round((T0.step - TR.lastStep) / DSTEP);
    const r = PL.mulberry32(T0.step);
    for (let k = m - 1; k >= 0; k--) {
      if (k < S.loss.n) trPush(S.loss.last(k), S.valLoss.last(k), S.lr.last(k), S.gradNorm.last(k));
      else trPush(...trAnalytic(T0.step - k * DSTEP, r));
    }
    TR.lastStep = T0.step;
    return true;
  }
  function trText(api) {
    const T0 = sim.train;
    fitMeta(api, [`${V(T0.run)}`, V(T0.run.split('/').pop())]);
    const st = `${K('step')} ${V(grp(T0.step))}`, ep = `${K('epoch')} ${V(T0.epoch)}`;
    fitFoot(api, [
      `${st}${SEP}${ep}${SEP}${V(PL.si(T0.tokensSeen, 2))} ${K('tok')}${SEP}${K('lr')} ${V(T0.lr.toExponential(2))}`,
      `${st}${SEP}${ep}${SEP}${K('lr')} ${V(T0.lr.toExponential(2))}`,
      `${st}${SEP}${ep}`,
    ]);
  }
  /** per-column aggregates of the whole run for a plot `cols` wide (≤ CAP buckets, recomputed per sample) */
  function trAgg(cols) {
    cols = Math.max(2, Math.floor(cols));
    if (TR.aggRaw === TR.raw && TR.aggCols === cols && TR.agg) return TR.agg;
    TR.aggRaw = TR.raw; TR.aggCols = cols;
    const n = TR.n, c = Math.min(cols, n);
    // buffers are reused while the column count holds (recomputed at 5 Hz, one per sample)
    let A = TR.agg;
    if (!A || A.mn.length < c) A = TR.agg = { c, mn: new Float32Array(cols), mx: new Float32Array(cols), sm: new Float32Array(cols), lr: new Float32Array(cols), lo: 9, hi: 0, lrHi: 0, evK: new Int32Array(64), evV: new Float32Array(64), evN: 0 };
    A.c = c; A.lo = 9; A.hi = 0; A.lrHi = 0;
    for (let i = 0; i < c; i++) {
      const a = Math.floor((i * n) / c), b = Math.max(a + 1, Math.floor(((i + 1) * n) / c));
      let mn = 9, mx = 0, lr = 0;
      for (let k = a; k < b; k++) { if (TR.lmin[k] < mn) mn = TR.lmin[k]; if (TR.lmax[k] > mx) mx = TR.lmax[k]; lr += TR.lr[k]; }
      A.mn[i] = mn; A.mx[i] = mx; A.sm[i] = TR.sm[b - 1]; A.lr[i] = lr / (b - a);
      if (mn < A.lo) A.lo = mn;
      if (mx > A.hi) A.hi = mx;
      if (A.lr[i] > A.lrHi) A.lrHi = A.lr[i];
    }
    // eval points: mean val over each 500-step window (fewer buckets per window once the history has folded)
    const ew = Math.max(1, Math.round(EVAL / TR.stride));
    let ne = 0;
    for (let e = ew; e <= n; e += ew) {
      let s2 = 0; for (let k = e - ew; k < e; k++) s2 += TR.val[k];
      const v = s2 / ew;
      if (ne >= A.evK.length) { const k2 = new Int32Array(ne * 2), v2 = new Float32Array(ne * 2); k2.set(A.evK); v2.set(A.evV); A.evK = k2; A.evV = v2; }
      A.evK[ne] = e - 1; A.evV[ne] = v; ne++;
      if (v < A.lo) A.lo = v;
    }
    A.evN = ne;
    return A;
  }
  /** 1 / 2 / 5 × 10^k tick spacing giving about `n` intervals over [0, max] */
  function niceStep(max, n) {
    const raw = Math.max(1e-9, max / n), p = Math.pow(10, Math.floor(Math.log10(raw))), m = raw / p;
    return (m <= 1.5 ? 1 : m <= 3 ? 2 : m <= 7 ? 5 : 10) * p;
  }
  const fmtSteps = (v) => (v >= 1e6 ? +(v / 1e6).toFixed(2) + 'M' : v >= 1e3 ? +(v / 1e3).toFixed(1) + 'k' : String(Math.round(v)));
  const LOGT = [0.1, 0.15, 0.2, 0.25, 0.3, 0.35, 0.4, 0.5, 0.6, 0.7, 0.8, 1, 1.25, 1.5, 2, 2.5, 3, 4, 5];
  const LOGT_S = [0.1, 0.2, 0.3, 0.4, 0.5, 0.7, 1, 1.5, 2, 3, 5]; // compact set: labels stay ≤ 3 chars
  /** main chart: whole run, log-y loss + eval val, lr dashed on a secondary scale */
  const LOGT_STR = new Map();
  for (const v of LOGT) LOGT_STR.set(v, String(v));
  for (const v of LOGT_S) LOGT_STR.set(v, String(v));
  const TR_LEG = [['lr', 'dash', '#5c5c5c'], ['val', 'sq', ''], ['loss', 'line', '#e8e8e8']];
  const DASH_EX = [4, 4], DASH_DK = [2, 2], DASH_NONE = [];
  function trChart(ctx, P, sn, ex, rdt) {
    const C = PL.C, A = trAgg(P.w);
    const loT = A.lo * 0.93, hiT = A.hi * 1.06;
    TR.lo = TR.lo === 0.3 && !TR._i ? loT : damp(TR.lo, loT, 3, rdt);
    TR.hi = TR.hi === 2.2 && !TR._i ? hiT : damp(TR.hi, hiT, 3, rdt);
    TR._i = true;
    const llo = Math.log(TR.lo), lhi = Math.log(TR.hi);
    // still easing toward the auto range by a visible amount (> 0.05 px)? The panel redraws every frame
    // only while it is; the sub-0.05 px remainder is applied with the next sample's redraw.
    TR.easing = (P.h * (Math.abs(llo - Math.log(loT)) + Math.abs(lhi - Math.log(hiT)))) / (lhi - llo) > 0.05;
    const yOf = (v) => P.y + P.h - ((Math.log(Math.max(v, 1e-3)) - llo) / (lhi - llo)) * P.h;
    const xOf = (k) => P.x + (TR.n > 1 ? (k / (TR.n - 1)) * P.w : 0);
    // inlined forms of yOf / xOf for the per-column loops (no doubles across calls)
    const yB = P.y + P.h, yK = P.h / (lhi - llo), xK = TR.n > 1 ? P.w / (TR.n - 1) : 0;
    const fs = ex ? 9 : 7;
    // log grid
    let lastY = 1e9;
    const LT = ex ? LOGT : LOGT_S;
    for (let t = 0; t < LT.length; t++) {
      const v = LT[t];
      if (v < TR.lo || v > TR.hi) continue;
      const y = sn(yOf(v));
      if (lastY - y < (ex ? 22 : 11)) continue;
      lastY = y;
      dotted(ctx, P.x, P.x + P.w, y, ex ? '#242424' : '#202020', 1, ex ? 3 : 2);
      T(ctx, LOGT_STR.get(v), P.x - (ex ? 6 : 3), y + (ex ? 3 : 2.5), fs, 400, C.faint, 'right');
    }
    ctx.fillStyle = '#2e2e2e'; ctx.fillRect(P.x, sn(P.y + P.h), P.w, 1);
    // epoch ticks every 2000 steps
    const steps = Math.max(1, (TR.raw - 1) * DSTEP), eps = Math.floor(steps / 2000);
    const epx = (P.w * 2000) / steps;
    const every = Math.max(1, Math.ceil((ex ? 30 : 7) / epx));
    let labX = -1e9;
    for (let e = 1; e <= eps; e++) {
      if (e % every) continue;
      const x = sn(P.x + (e * 2000 / steps) * P.w);
      ctx.fillStyle = '#3a3a3a'; ctx.fillRect(x, sn(P.y + P.h) - 2, 1, 3);
      if (ex) {
        dottedV(ctx, x, P.y, P.y + P.h - 3, '#1e1e1e', 1, 3);
        const lab = 'ep ' + (e + 1);
        if (x - labX > tw(ctx, lab, 8.5, 400) + 14 && x < P.x + P.w - 190) { T(ctx, lab, x + 3, P.y + 9, 8.5, 400, '#454545'); labX = x; }
      }
    }
    ctx.save(); ctx.beginPath(); ctx.rect(P.x, P.y - 2, P.w + 2, P.h + 3); ctx.clip();
    // lr (secondary scale 0 .. lrHi)
    const lrHi = A.lrHi * 1.12 || 3.3e-4;
    ctx.beginPath();
    for (let i = 0; i < A.c; i++) { const x = P.x + ((i + 0.5) / A.c) * P.w, y = P.y + P.h - (A.lr[i] / lrHi) * P.h * 0.92; i ? ctx.lineTo(x, y) : ctx.moveTo(x, y); }
    ctx.setLineDash(ex ? DASH_EX : DASH_DK); ctx.strokeStyle = ex ? '#5c5c5c' : '#4e4e4e'; ctx.lineWidth = 1; ctx.stroke(); ctx.setLineDash(DASH_NONE);
    // loss raw envelope + EMA
    ctx.fillStyle = 'rgba(255,255,255,0.10)';
    for (let i = 0; i < A.c; i++) {
      const x0 = sn(P.x + (i / A.c) * P.w), x1 = sn(P.x + ((i + 1) / A.c) * P.w);
      const mxv = A.mx[i], mnv = A.mn[i];
      const y0 = yB - (Math.log(mxv > 1e-3 ? mxv : 1e-3) - llo) * yK, y1 = yB - (Math.log(mnv > 1e-3 ? mnv : 1e-3) - llo) * yK;
      ctx.fillRect(x0, y0, Math.max(0.5, x1 - x0), Math.max(0.75, y1 - y0));
    }
    ctx.beginPath();
    for (let i = 0; i < A.c; i++) {
      const smv = A.sm[i];
      const x = P.x + ((i + 0.5) / A.c) * P.w, y = yB - (Math.log(smv > 1e-3 ? smv : 1e-3) - llo) * yK;
      i ? ctx.lineTo(x, y) : ctx.moveTo(x, y);
    }
    ctx.strokeStyle = '#e8e8e8'; ctx.lineWidth = ex ? 1.5 : 1; ctx.lineJoin = 'round'; ctx.stroke();
    // eval val-loss: line + square markers (thinned to keep ≥ 6 px spacing)
    const evN = A.evN, evK = A.evK, evV = A.evV;
    if (evN > 1) {
      ctx.beginPath();
      for (let i = 0; i < evN; i++) {
        const v = evV[i];
        const x = P.x + evK[i] * xK, y = yB - (Math.log(v > 1e-3 ? v : 1e-3) - llo) * yK;
        i ? ctx.lineTo(x, y) : ctx.moveTo(x, y);
      }
      ctx.strokeStyle = PL.rgba(C.lav, 0.75); ctx.lineWidth = 1; ctx.stroke();
      const sp = (P.w / Math.max(1, evN));
      const evEvery = Math.max(1, Math.ceil((ex ? 9 : 6) / sp));
      ctx.fillStyle = C.lav;
      const ms = ex ? 3 : 2;
      for (let i = evN - 1; i >= 0; i -= evEvery) {
        const v = evV[i];
        ctx.fillRect(sn(P.x + evK[i] * xK - ms / 2), sn(yB - (Math.log(v > 1e-3 ? v : 1e-3) - llo) * yK - ms / 2), ms, ms);
      }
    }
    ctx.restore();
    // loss spikes (pink ticks along the top) + best val marker
    ctx.fillStyle = C.pink;
    ctx.globalAlpha = 0.8;
    for (let i = 0; i < TR.spikes.length; i++) { const x = sn(P.x + TR.spikes[i].k * xK); ctx.fillRect(x, P.y, 1, ex ? 5 : 3); }
    ctx.globalAlpha = 1;
    {
      const x = xOf(TR.bestK), y = yOf(TR.best);
      ctx.strokeStyle = C.lav; ctx.lineWidth = 1;
      ctx.strokeRect(sn(x) - 2.5, sn(y) - 2.5, 5, 5);
      if (ex) T(ctx, `best val ${TR.best.toFixed(4)} @ ${grp(TR.bestStep)}`, x - 6, y + 16, 9, 400, C.lav, 'right');
    }
    // current point
    {
      const k = TR.n - 1, x = xOf(k), y = yOf(TR.sm[k]);
      ctx.fillStyle = '#f4f4f4'; ctx.fillRect(sn(x) - 1.5, sn(y) - 1.5, 3, 3);
    }
    // legend (on a knockout so spike ticks / curves never run through the words)
    {
      const ly = P.y + (ex ? 12 : 7), fsz = ex ? 9 : 7;
      let x = P.x + P.w - 2;
      const items = TR_LEG;
      items[1][2] = C.lav;
      let lw = 0; for (let i = 0; i < items.length; i++) lw += tw(ctx, items[i][0], fsz, 400) + 3 + (ex ? 24 : 13);
      if (ex || P.x + P.w - lw > P.x + 40) { ctx.fillStyle = 'rgba(16,16,16,0.88)'; ctx.fillRect(P.x + P.w - lw - 2, ly - fsz - 1, lw + 4, fsz + 4); }
      ctx.textAlign = 'right';
      for (let i = 0; i < items.length; i++) {
        const s2 = items[i][0], kind = items[i][1], c = items[i][2];
        T(ctx, s2, x, ly, fsz, 400, C.dim, 'right');
        x -= tw(ctx, s2, fsz, 400) + 3;
        const sw = ex ? 12 : 7;
        if (kind === 'line') { ctx.fillStyle = c; ctx.fillRect(x - sw, ly - fsz * 0.35, sw, 1); }
        else if (kind === 'sq') { ctx.fillStyle = c; ctx.fillRect(x - sw / 2 - 1, ly - fsz * 0.35 - 1, 2, 2); ctx.fillRect(x - sw, ly - fsz * 0.35, sw, 1); }
        else { ctx.fillStyle = c; ctx.fillRect(x - sw, ly - fsz * 0.35, 2, 1); ctx.fillRect(x - sw + 4, ly - fsz * 0.35, 2, 1); if (ex) ctx.fillRect(x - sw + 8, ly - fsz * 0.35, 2, 1); }
        x -= sw + (ex ? 12 : 6);
        if (!ex && x < P.x + 40) break;
      }
    }
    // hover crosshair
    if (TR.mx >= P.x && TR.mx <= P.x + P.w && TR.my >= P.y - 4 && TR.my <= P.y + P.h + 4) {
      const k = clamp(Math.round(((TR.mx - P.x) / P.w) * (TR.n - 1)), 0, TR.n - 1);
      const x = sn(xOf(k));
      ctx.fillStyle = 'rgba(232,232,232,0.45)'; ctx.fillRect(x, P.y, 1, P.h);
      ctx.fillStyle = '#f4f4f4'; ctx.fillRect(x - 1.5, sn(yOf(TR.sm[k])) - 1.5, 3, 3);
      ctx.fillStyle = C.lav; ctx.fillRect(x - 1, sn(yOf(TR.val[k])) - 1, 2, 2);
      const s2 = ex || P.w >= 200 ? `${grp(trStep(k))}  ${TR.sm[k].toFixed(3)}  ${TR.val[k].toFixed(3)}${ex ? '  ' + TR.lr[k].toExponential(1) : ''}` : `${fmtSteps(trStep(k))} ${TR.sm[k].toFixed(3)}`;
      const f2 = ex ? 10 : 7;
      const w = tw(ctx, s2, f2, 500) + 8;
      const bx = clamp(x + 6, P.x, P.x + P.w - w);
      ctx.fillStyle = 'rgba(14,14,14,0.92)'; ctx.fillRect(bx, P.y + P.h - (ex ? 22 : 12), w, ex ? 18 : 11);
      T(ctx, s2, bx + 4, P.y + P.h - (ex ? 9 : 4), f2, 500, '#f0f0f0');
    }
  }
  /** grad-norm trace over the last m raw samples (full-resolution recent ring) */
  function trGrad(ctx, x, y, w, h, n, sn, ex) {
    const C = PL.C, lo = 0, hi = 2.4, R = TR.rg;
    const cy = sn(y + h - (CLIP / hi) * h);
    dotted(ctx, x, x + w, cy, ex ? 'rgba(232,203,152,0.55)' : 'rgba(232,203,152,0.35)', 1, 2);
    const m = Math.min(n, R.count, RN);
    const pts = sPts(m, R, RN - m, x, y, w - 2, h, lo, hi, m, ex ? TR.frac : 0);
    ctx.save(); ctx.beginPath(); ctx.rect(x, y - 1, w, h + 2); ctx.clip();
    sStroke(ctx, pts, '#a8a8a8', 1);
    ctx.beginPath(); ctx.rect(x, y - 1, w, cy - y + 1); ctx.clip();
    sStroke(ctx, pts, C.amber, 1);
    ctx.restore();
    endDot(ctx, pts, sim.train.gradNorm > CLIP ? C.amber : '#f4f4f4');
  }
  /* readout rows reused; the value strings are re-formatted only when the sim values change (5 Hz) */
  const TR_ITEMS = [['LOSS', '', '#f4f4f4', 700], ['VAL', '', '', 500], ['BEST VAL', '', '', 500], ['‖∇‖', '', '', 500]];
  function trItems() {
    const C = PL.C, T0 = sim.train, it = TR_ITEMS;
    it[0][1] = mfix(20, T0.loss, 4);
    it[1][1] = mfix(21, T0.valLoss, 4); it[1][2] = C.lav;
    it[2][1] = mfix(22, T0.bestVal, 4); it[2][2] = C.fg2;
    it[3][1] = mfix(23, T0.gradNorm, 2); it[3][2] = T0.gradNorm > CLIP ? C.amber : C.fg2;
    return it;
  }
  const siAt = (v) => '@' + PL.si(v, 1);
  function trReadouts(ctx, cells, x, y, w, cols, sn) {
    const C = PL.C;
    const items = trItems();
    const cw = w / cols;
    for (let i = 0; i < Math.min(cells, items.length); i++) {
      const cx = x + (i % cols) * cw, cy = y + Math.floor(i / cols) * 21;
      L(ctx, items[i][0], cx, cy + 7, 7);
      if (i === 3) {
        const vs = items[i][1], vw = tw(ctx, vs, 8.5, 500);
        T(ctx, vs, cx, cy + 17, 8.5, 500, items[i][2]);
        const gx = cx + vw + 5, gw = cw - vw - 9;
        if (gw > 14) trGrad(ctx, gx, cy + 9, gw, 9, Math.floor(gw * 1.4), sn);
      } else {
        T(ctx, items[i][1], cx, cy + 17, i ? 8.5 : 9.5, items[i][3], items[i][2]);
        if (i === 2) {
          const vw = tw(ctx, items[i][1], 8.5, 500), at = mfn(24, TR.bestStep, siAt);
          if (vw + 4 + tw(ctx, at, 7, 400) <= cw - 6) T(ctx, at, cx + vw + 4, cy + 17, 7, 400, C.faint);
        }
      }
    }
  }
  /** one line of readouts for short rails: label + value pairs, as many as fit */
  function trReadLine(ctx, W) {
    const items = trItems();
    let x = 0;
    for (let i = 0; i < items.length; i++) {
      const k = items[i][0], v = items[i][1], c = items[i][2], wt = items[i][3];
      const lw = tw(ctx, k, 7, 500) + k.length * 0.63, vw = tw(ctx, v, 8, wt);
      if (x + lw + 3 + vw > W) break;
      L(ctx, k, x, 8, 7);
      T(ctx, v, x + lw + 3, 8, 8, wt, c);
      x += lw + 3 + vw + 10;
    }
  }
  const TRP = { x: 0, y: 0, w: 0, h: 0 };   // deck plot rect, reused
  function trDraw(api, rdt) {
    const cv = TR.cv, ctx = cv.ctx, W = cv.w, H = cv.h;
    DPRc = cv.dpr;
    const sn = SNAP;
    ctx.clearRect(0, 0, W, H);
    if (W < 80 || H < 26 || TR.n < 2) return;
    if (api.expanded) return trExpanded(ctx, W, H, sn, rdt);
    const gut = 15;
    if (H < 64) {
      // short rail (e.g. 1366×768): one readout line, the whole-run curve fills the rest
      trReadLine(ctx, W);
      const P = TRP; P.x = gut; P.y = 14; P.w = W - gut - 1; P.h = H - 15;
      if (P.h >= 10) trChart(ctx, P, sn, false, rdt);
      return;
    }
    const wide = W >= H * 1.5 && W >= 200;
    const cols = wide ? 4 : 2, rowsH = wide ? 21 : 42;
    trReadouts(ctx, 4, 0, 0, W, cols, sn);
    const P = TRP; P.x = gut; P.y = rowsH + 6; P.w = W - gut - 1; P.h = H - rowsH - 8;
    if (P.h < 16) return;
    trChart(ctx, P, sn, false, rdt);
  }
  function trxReadouts(ctx, x0, y0, W, cols) {
    const C = PL.C, T0 = sim.train;
    const items = [
      ['LOSS', T0.loss.toFixed(4), '#f4f4f4', 34], ['VAL LOSS', T0.valLoss.toFixed(4), C.lav, 34],
      ['BEST VAL', `${T0.bestVal.toFixed(4)}`, C.fg, 22], ['GAP', (T0.valLoss - T0.loss).toFixed(4), C.fg2, 22],
      ['LR', T0.lr.toExponential(2), C.fg2, 22], ['GRAD NORM', T0.gradNorm.toFixed(3), T0.gradNorm > CLIP ? C.amber : C.fg2, 22],
      ['STEP', grp(T0.step), C.fg2, 22], ['EPOCH', String(T0.epoch), C.fg2, 22],
    ];
    const cw = W / cols;
    items.forEach(([k, v, c, s2], i) => {
      const x = x0 + (i % cols) * cw, y = y0 + Math.floor(i / cols) * 64;
      const size = Math.min(s2, Math.floor((cw - 14) / (v.length * 0.62)));
      L(ctx, k, x, y + 10, 9.5);
      big(ctx, v, '', x, y + 20 + 34 * 0.85, size, c);
    });
    return y0 + Math.ceil(items.length / cols) * 64 - 6;
  }
  function trxMain(ctx, x, y, w, h, sn, rdt) {
    const T0 = sim.train, n1 = Math.max(1, (TR.raw - 1) * DSTEP);
    // round step ticks (1 / 2 / 5 × 10^k), never crowding the right edge
    const nt = w > 520 ? 5 : 3, st = niceStep(n1, nt), xl = [];
    for (let v = 0; v <= n1 + 1e-6; v += st) if (v === 0 || (n1 - v) / n1 * (w - 74) > 46) xl.push([v / n1, fmtSteps(v)]);
    const P = chartFrame(ctx, { x, y, w: w - 34, h }, { title: 'LOSS · WHOLE RUN · LOG SCALE', right: w > 520 ? `${grp(TR.raw * DSTEP)} steps · ${PL.si(T0.tokensSeen, 2)} tokens` : `${grp(TR.raw * DSTEP)} steps`, lo: 0, hi: 1, ticks: [], gut: 40, xl }, sn);
    trChart(ctx, P, sn, true, rdt);
    // lr secondary axis labels
    const A = trAgg(P.w), lrHi = A.lrHi * 1.12 || 3.3e-4;
    for (const f of [0, 0.5, 1]) T(ctx, (f ? (lrHi * f).toExponential(0) : '0'), P.x + P.w + 4, P.y + P.h - f * P.h * 0.92 + 3, 8.5, 400, '#4e4e4e');
  }
  /** shared crosshair for the 72 s charts (0.2 s per raw sample) */
  function trxXhair(ctx, R, n, sn) {
    const step = R.w / Math.max(1, n - 1);
    if (TR.mx >= R.x && TR.mx <= R.x + R.w && TR.my >= R.y && TR.my <= R.y + R.h) {
      TR.xh = ((R.x + R.w - TR.mx) / step + TR.frac) * 0.2;
      ctx.fillStyle = 'rgba(244,244,244,0.5)'; ctx.fillRect(sn(TR.mx), R.y, 1, R.h);
      T(ctx, `−${TR.xh.toFixed(1)}s`, clamp(TR.mx + 5, R.x, R.x + R.w - 40), R.y + 10, 9, 700, '#f4f4f4');
      return true;
    }
    return false;
  }
  function trxRecent(ctx, rx, y, w, h, sn) {
    const C = PL.C;
    const n = Math.min(RN, TR.rl.count), o = RN - n;
    let lo = 9, hi = 0; for (let k = o; k < RN; k++) { lo = Math.min(lo, TR.rl.get(k), TR.rv.get(k)); hi = Math.max(hi, TR.rl.get(k), TR.rv.get(k)); }
    lo = Math.floor(lo * 20) / 20; hi = Math.ceil(hi * 20) / 20 + 0.05;
    const ticks = []; for (let v = lo; v <= hi + 1e-6; v += (hi - lo) / 4) ticks.push(+v.toFixed(3));
    const R = chartFrame(ctx, { x: rx, y, w, h }, { title: 'RECENT · 72 s · LINEAR', right: w > 260 ? 'raw + ema' : '', lo, hi, ticks, fmt: (v) => v.toFixed(2), xl: [[0, '−72s'], [0.5, '−36s'], [1, 'now']] }, sn);
    ctx.save(); ctx.beginPath(); ctx.rect(R.x + 1, R.y - 2, R.w, R.h + 3); ctx.clip();
    sStroke(ctx, sPts(n, TR.rl, o, R.x, R.y, R.w, R.h, lo, hi, n, TR.frac), 'rgba(255,255,255,0.25)', 1);
    sStroke(ctx, sPts(n, TR.rv, o, R.x, R.y, R.w, R.h, lo, hi, n, TR.frac), PL.rgba(C.lav, 0.55), 1);
    const pe = sPts(n, TR.rs, o, R.x, R.y, R.w, R.h, lo, hi, n, TR.frac);
    sStroke(ctx, pe, '#ececec', 1.5);
    ctx.restore(); endDot(ctx, pe, '#f4f4f4', 3);
    if (!trxXhair(ctx, R, n, sn)) xhDraw('training', ctx, R.x + R.w - TR.frac * (R.w / Math.max(1, n - 1)), (R.w / Math.max(1, n - 1)) * 5, R.y, R.y + R.h, R.x);
  }
  function trxGrad(ctx, rx, y, w, h, sn) {
    const C = PL.C, T0 = sim.train;
    const R = chartFrame(ctx, { x: rx, y, w, h }, { title: 'GRAD NORM · CLIP ' + CLIP.toFixed(1), right: T0.gradNorm.toFixed(3), rightC: T0.gradNorm > CLIP ? C.amber : C.fg2, lo: 0, hi: 2.4, ticks: [0, 0.5, 1, 1.5, 2], fmt: (v) => v.toFixed(1), xl: [[0, '−72s'], [1, 'now']] }, sn);
    trGrad(ctx, R.x + 1, R.y, R.w - 1, R.h, RN, sn, true);
    let clip = 0; const n = Math.min(RN, TR.rg.count); for (let k = RN - n; k < RN; k++) if (TR.rg.get(k) > CLIP) clip++;
    const cs = `clipped ${Math.round((clip / Math.max(1, n)) * 100)}% of steps`, cw2 = tw(ctx, cs, 9, 400);
    ctx.fillStyle = 'rgba(14,14,14,0.88)'; ctx.fillRect(R.x + R.w - cw2 - 4, R.y + R.h - 16, cw2 + 4, 13);
    T(ctx, cs, R.x + R.w, R.y + R.h - 6, 9, 400, C.amber, 'right');
    if (!trxXhair(ctx, R, n, sn)) xhDraw('training', ctx, R.x + R.w - TR.frac * (R.w / Math.max(1, n - 1)), (R.w / Math.max(1, n - 1)) * 5, R.y, R.y + R.h, R.x);
  }
  function trxEvents(ctx, rx, y, w, bot, ncol) {
    const C = PL.C;
    L(ctx, 'EVENTS', rx, y, 10); y += 18;
    const ev = [];
    for (const sp of TR.spikes.slice(-6)) ev.push([sp.step, `loss spike ${sp.v.toFixed(3)} · +${(sp.v - sp.ema).toFixed(2)} over ema`, C.pink]);
    for (const b of TR.bests.slice(-3)) ev.push([b.step, `new best val ${b.v.toFixed(4)}`, C.lav]);
    const cur = (TR.raw - 1) * DSTEP;
    for (let e = 0; e < 3; e++) { const st = (Math.floor(cur / 2000) - e) * 2000; if (st > 0) ev.push([st, `epoch ${Math.floor(st / 2000) + 1} start`, C.fg2]); }
    for (let c = 0; c < 3; c++) { const st = (Math.floor(cur / 1000) - c) * 1000; if (st > 0) ev.push([st + 1, `checkpoint step_${PL.pad(st, 6)}.pt · ${(2.1 + 0.002 * (st / 1000)).toFixed(2)} GB`, C.dim]); }
    ev.sort((a, b) => b[0] - a[0]);
    const per = Math.max(1, Math.floor((bot - y + 15) / 15)), cw = w / ncol;
    ev.slice(0, per * ncol).forEach(([st, s2, c], i) => {
      const cx = rx + Math.floor(i / per) * cw, yy = y + (i % per) * 15;
      T(ctx, grp(st), cx + 52, yy, 9.5, 400, C.faint, 'right');
      ctx.font = PL.font(9.5, 400);
      let t2 = s2; const room = cw - 70;
      if (ctx.measureText(t2).width > room) { while (t2.length > 4 && ctx.measureText(t2 + '…').width > room) t2 = t2.slice(0, -1); t2 += '…'; }
      T(ctx, t2, cx + 62, yy, 9.5, 400, c);
    });
  }
  function trExpanded(ctx, W, H, sn, rdt) {
    if (W >= 880 && W >= H * 1.05) {
      const top = trxReadouts(ctx, 0, 0, W, 8) + 16;
      const right = Math.round(clamp(W * 0.3, 280, 420));
      trxMain(ctx, 0, top, W - right - 6, H - top, sn, rdt);
      const rx = W - right, rh = (H - top - 40) / 3;
      trxRecent(ctx, rx, top, right, rh, sn);
      trxGrad(ctx, rx, top + rh + 20, right, rh, sn);
      trxEvents(ctx, rx, top + 2 * (rh + 20) + 12, right, H - 4, 1);
    } else {
      const top = trxReadouts(ctx, 0, 0, W, 4) + 16;
      const evH = H > 900 ? 120 : 70, sideH = Math.round(clamp(H * 0.2, 110, 220));
      const mainH = H - top - sideH - evH - 40;
      trxMain(ctx, 0, top, W, mainH, sn, rdt);
      const y2 = top + mainH + 24, hw = (W - 30) / 2;
      trxRecent(ctx, 0, y2, hw, sideH, sn);
      trxGrad(ctx, hw + 30, y2, hw, sideH, sn);
      trxEvents(ctx, 0, y2 + sideH + 26, W, H - 4, W >= 640 ? 2 : 1);
    }
  }
  // window moved to a display with another pixel ratio: re-fit every backing store
  watchDpr(() => { for (const o of [GP.cv, TK.cv, AT.cv, TR.cv]) if (o && o.resize) o.resize(); TK.fs = 0; TK.cols = 0; });

  // read-only handle for debugging / verification scripts
  PL.compute = { GP, TK, AT, TR, _refill: () => tkRefill(), _trPush: (l, v, lr, gn) => trPush(l, v, lr, gn) };

  PL.bus.on('fontsready', () => { TR.force = true; });
  PL.panel('training', {
    // polled every display frame but redrawn only when something on it moved: a new sample (5 Hz), the
    // eased y range, the pointer, a resize; the expanded view (scrolling 72 s charts) draws every frame.
    // Easing therefore runs at the display rate while an idle chart costs nothing.
    fps: 60,
    init(api) { injectCSS(); trInit(api); },
    frame(dt, t, api) {
      const upd = trUpdate();
      if (upd) TR.pushT = sim.t;
      const cv = TR.cv, ex = api.expanded;
      if (upd || TR.easing || ex || TR.force || cv.dirty || cv.w !== TR.dw || cv.h !== TR.dh || TR.mx !== TR.dmx || TR.my !== TR.dmy || ex !== TR.dex) {
        const tr = now(), rdt = Math.min(0.1, Math.max(0, tr - (TR.last || tr))); TR.last = tr;
        TR.force = false; cv.dirty = false; TR.dw = cv.w; TR.dh = cv.h; TR.dmx = TR.mx; TR.dmy = TR.my; TR.dex = ex;
        TR.frac = ex ? clamp((sim.t - TR.pushT) / 0.2, 0, 1) : 0;
        TR.xh = null;
        TR.draws++;
        trDraw(api, rdt);
      }
      if (upd) trText(api); // DOM after canvas
      xhEmit('training', TR.xh);
    },
    expand(on, api) { trText(api); },
  });
})();
