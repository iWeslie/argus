/* =====================================================================
   ARGUS — SYSTEM panels (left rail)
     procs   SYSTEM / PROCESS TABLE  htop-style table. Click a header to
             sort (click again to flip); values + ranks refresh together
             once a second and re-ranked rows pulse back in. Spawned
             processes flash green, exiting ones fade out pink (state Z).
             Click a row to pin it (details in the footer); a process that
             works on a paper (--paper Pnn) also selects that paper on the
             ring, and rows working on a paper selected elsewhere are marked.
     cores   CPU / CORE LOAD         total readout + sparkline, segmented
             per-core meters (E/P clusters, GHz, peak hold) and a
             core x time heatmap that scrolls continuously.
     memory  MEMORY / PRESSURE       stacked area (wired / app / compressed /
             cached) over 30 s, pressure gauge, gc reclaim marks, numbers.
     host    HOST / LIVE TELEMETRY   REAL browser telemetry (PL.sim.host +
             a few direct probes): FPS / frame / heap meters (+ event-loop
             lag when expanded) and a paged key-value grid that types in.
   Time windows grow with the recorded history (min 10-20 s) so charts are
   full from boot instead of half empty.
   Reads PL.sim.{procs,cores,mem,series,host,cpu}; bus: 'proc', 'gc', 'select' (listens + emits).
   Derived locally (deterministic, documented): load averages (EWMA of
   cpu x cores + runnable), usr/sys split + context switches, the
   cores[].hist feed (pushed here at 4 Hz on sim ticks) and its backfill,
   gc marks muted during warm-up (recovered from drops in memParts.cached),
   the pressure history (sim formula over memParts).
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const clamp = PL.clamp, lerp = PL.lerp;
  const now = () => performance.now() / 1000;

  /* ================================================================ shared */
  const PANELS = ['procs', 'cores', 'memory', 'host'];
  const ALL = ':is(' + PANELS.map((id) => `[data-panel="${id}"]`).join(',') + ')';
  const PR = '[data-panel="procs"]', HS = '[data-panel="host"]';
  const CSS = `
${ALL} .sx-v{color:var(--fg2)}
${ALL} .sx-v.b{color:#f4f4f4;font-weight:700}
${ALL} .sx-k{color:var(--dim)}
${ALL} .sx-sep{color:var(--faint)}
${ALL} .g{color:var(--green)} ${ALL} .p{color:var(--pink)} ${ALL} .a{color:var(--amber)} ${ALL} .l{color:var(--lav)}
${ALL} .sx-dot{display:inline-block;width:4px;height:4px;margin-right:5px;vertical-align:1px;background:var(--green);opacity:.25}
${PR} .sx-tab{position:absolute;inset:0;display:flex;flex-direction:column;font-size:8.5px;line-height:11px;--rh:11px;--gap:4px}
${PR}.expanded .sx-tab{font-size:11px;line-height:17px;--rh:17px}
${PR} .sx-meas{position:absolute;left:0;top:0;visibility:hidden;white-space:pre;pointer-events:none}
${PR} .sx-hd,${PR} .sx-row{display:grid;grid-template-columns:var(--cols);column-gap:var(--gap);align-items:center}
${PR} .sx-hd{flex:none;height:13px;line-height:12px;font-size:7.5px;letter-spacing:.07em;color:var(--dim);border-bottom:1px solid var(--line);margin-bottom:2px;user-select:none}
${PR}.expanded .sx-hd{height:22px;line-height:21px;font-size:9.5px;margin-bottom:4px}
${PR} .sx-hd>span{cursor:pointer;white-space:nowrap;overflow:hidden;transition:color .15s}
${PR} .sx-hd>span.r{text-align:right} ${PR} .sx-hd>span.c{text-align:center}
${PR} .sx-hd>span:hover{color:var(--fg2)}
${PR} .sx-hd>span.on{color:var(--fg)}
${PR} .sx-hd em{font-style:normal;color:var(--fg2)}
${PR} .sx-rows{position:relative;flex:1 1 auto;min-height:0;overflow:hidden}
${PR} .sx-row{position:absolute;left:0;right:0;top:0;height:var(--rh);white-space:nowrap;color:var(--dim);cursor:pointer;will-change:transform,opacity}
${PR} .sx-row:hover{background:rgba(255,255,255,.04)}
${PR} .sx-row.sel{background:rgba(255,255,255,.075);box-shadow:inset 1px 0 0 #e8e8e8}
${PR} .sx-row.pp{box-shadow:inset 2px 0 0 rgba(232,232,232,.5)}
${PR} .sx-row.pp .c-name .nm{color:#f4f4f4}
${PR} .sx-c{overflow:hidden;min-width:0}
${PR} .sx-c.r{text-align:right} ${PR} .sx-c.c{text-align:center}
${PR} .c-pid{color:var(--faint)}
${PR} .c-user{color:var(--dim);text-overflow:ellipsis}
${PR} .c-pri{color:var(--faint)}
${PR} .c-name{color:var(--fg2);text-overflow:ellipsis}
${PR} .c-name .ar{color:var(--faint);font-weight:400}
${PR} .sx-row.hi .c-name .ar,${PR} .sx-row.top .c-name .ar{color:var(--dim)}
${PR} .sx-row.lo .c-name{color:var(--dim)}
${PR} .sx-row.hi .c-name,${PR} .sx-row.hi .c-cpu b{color:var(--fg)}
${PR} .sx-row.top .c-name,${PR} .sx-row.top .c-cpu b{color:#f4f4f4;font-weight:700}
${PR} .c-s{color:var(--faint)}
${PR} .sx-row.run .c-s{color:var(--fg2)}
${PR} .c-cpu{position:relative}
${PR} .c-cpu b{position:relative;font-weight:400;color:var(--fg2)}
${PR} .c-cpu i{position:absolute;left:0;top:2px;bottom:2px;width:100%;background:rgba(255,255,255,.075);transform-origin:0 50%;transform:scaleX(0);transition:transform .85s cubic-bezier(.25,.6,.3,1)}
${PR}.expanded .c-cpu i{top:3px;bottom:3px}
${PR} .sx-row.ov .c-cpu i{background:rgba(255,255,255,.15)}
${PR} .c-spark canvas{display:block}
${PR} .sx-row.sp .c-name,${PR} .sx-row.sp .c-pid,${PR} .sx-row.sp .c-cpu b,${PR} .sx-row.sp .c-s{color:var(--green)}
${PR} .sx-row.sp .c-cpu i{background:rgba(169,219,192,.16)}
${PR} .sx-row.gh .sx-c,${PR} .sx-row.gh .c-cpu b{color:var(--pink)}
${PR} .sx-row.gh .c-name{text-decoration:line-through;text-decoration-color:rgba(233,165,176,.55)}
${PR} .sx-row.gh .c-cpu i{background:rgba(233,165,176,.13)}
${HS} .hx{position:absolute;inset:0;display:flex;flex-direction:column}
${HS} .hx-m{position:relative;flex:none;height:26px;margin-bottom:6px}
${HS} .hx-m canvas{position:absolute;inset:0;width:100%;height:100%;display:block}
${HS} .hx-kv{position:relative;flex:1 1 auto;min-height:0;overflow:hidden;display:grid;grid-template-columns:repeat(var(--hc,2),minmax(0,1fr));grid-auto-rows:var(--hr,10px);column-gap:12px;align-content:start;font-size:8.5px;line-height:var(--hr,10px)}
${HS}.expanded .hx-kv{font-size:11px;column-gap:28px;border-top:1px solid var(--line);padding-top:8px}
${HS} .hx-i{display:grid;grid-template-columns:8.6ch minmax(0,1fr);min-width:0;white-space:nowrap;border-bottom:1px solid transparent}
${HS}.expanded .hx-i{border-bottom-color:#181818}
${HS} .hx-i .k{font-size:7.5px;letter-spacing:.06em;color:var(--dim);overflow:hidden}
${HS}.expanded .hx-i .k{font-size:9.5px}
${HS} .hx-i .v{color:var(--fg);overflow:hidden;text-overflow:ellipsis}
${HS} .hx-i .v.g{color:var(--green)} ${HS} .hx-i .v.p{color:var(--pink)} ${HS} .hx-i .v.a{color:var(--amber)} ${HS} .hx-i .v.d{color:var(--dim)}
${HS} .hx-err{display:none;flex:none;margin-top:10px;border-top:1px solid var(--line);padding-top:8px;font-size:10px;line-height:15px;max-height:30%;overflow:hidden}
${HS}.expanded .hx-err{display:block}
${HS} .hx-err .hd{font-size:9.5px;letter-spacing:.08em;color:var(--dim);margin-bottom:4px}
`;
  function injectCSS() {
    if (document.getElementById('css-system')) return;
    const s = document.createElement('style');
    s.id = 'css-system';
    s.textContent = CSS;
    document.head.appendChild(s);
  }

  const setText = (el, s) => { if (el && el._t !== s) { el._t = s; el.textContent = s; } };
  const setHTML = (el, s) => { if (el && el._h !== s) { el._h = s; el.innerHTML = s; } };
  const K = (s) => `<span class="sx-k">${s}</span>`;
  const V = (s, c) => `<span class="sx-v${c ? ' ' + c : ''}">${s}</span>`;
  const SEP = '<span class="sx-sep"> · </span>';
  /** header / title / footer / body widths, cached by a ResizeObserver: per-frame code never reads layout
   *  (a read right after other panels wrote text would force a synchronous style + layout pass) */
  function geom(api) {
    if (api._sg) return api._sg;
    const g = (api._sg = { hw: 0, tw: 0, fw: 0, bw: 0, bh: 0 });
    const measure = () => {
      g.hw = api.header ? api.header.clientWidth : 0;
      g.tw = api.title ? api.title.scrollWidth : 0;
      g.fw = api.foot ? api.foot.clientWidth : 0;
      g.bw = api.body ? api.body.clientWidth : 0;
      g.bh = api.body ? api.body.clientHeight : 0;
    };
    if (window.ResizeObserver) { const ro = new ResizeObserver(measure); for (const e of [api.header, api.title, api.foot, api.body]) if (e) ro.observe(e); }
    window.addEventListener('resize', measure);
    PL.bus.on('fontsready', measure);
    measure();
    return g;
  }
  /** devicePixelRatio changes (window dragged to another display) fire no resize: re-arm a resolution query */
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
  /* shared time crosshair (bus 'xhair' {age: s before now | null, source}): a panel hovering a time axis
     emits it, every other time-series panel draws a dim 1px line at that age */
  const XH = { age: null, src: '', t: -9, lastEmit: 0, mine: '' };
  PL.bus.on('xhair', (e) => { XH.age = e && typeof e.age === 'number' && isFinite(e.age) ? e.age : null; XH.src = (e && e.source) || ''; XH.t = PL.time.real; if (XH.src !== XH.mine) XH.mine = ''; });
  /** age to draw for panel `src` (null = none): ignores its own emits and stale ones */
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

  function xhLine(ctx, x, y0, y1) { ctx.fillStyle = 'rgba(236,236,236,0.3)'; ctx.fillRect(Math.round(x), y0, 1, y1 - y0); }
  const uptime = () => (PL.uptime ? PL.uptime() : PL.time.real);
  /** pick the longest meta variant that fits beside the (un-truncated) title */
  function fitMeta(api, variants) {
    const g = geom(api);
    const hw = g.hw, tw = g.tw;
    const avail = Math.min(hw - tw - 10, hw * 0.55 - 2);
    const adv = 8 * 0.6 + 8 * 0.04; // .pm: 8px mono + .04em tracking
    const px = (v) => v.replace(/<[^>]+>/g, '').replace(/&[a-z]+;/g, '_').length * adv + (v.split('sx-dot').length - 1) * 9; // dot = 4px + 5px margin
    let pick = ''; // nothing fits: keep the title whole rather than truncating it
    for (const v of variants) { if (px(v) <= avail) { pick = v; break; } }
    setHTML(api.meta, pick);
    return pick;
  }
  /** footer: longest variant that fits the panel width (8px mono, .03em tracking) */
  function fitFoot(api, variants) {
    const g = geom(api);
    const w = g.fw || g.bw;
    const adv = 8 * 0.6 + 8 * 0.03;
    let pick = variants[variants.length - 1];
    for (const v of variants) { if (v.replace(/<[^>]+>/g, '').replace(/&[a-z]+;/g, '_').length * adv <= w) { pick = v; break; } }
    setHTML(api.foot, pick);
  }
  const grp = (n) => String(Math.round(n)).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  const fmtCpu = (v) => (v >= 999.95 ? String(Math.round(v)) : v.toFixed(1));
  const fmtMem = (mb) => (mb < 999.5 ? Math.round(mb) + 'M' : mb < 10235 ? (mb / 1024).toFixed(2) + 'G' : (mb / 1024).toFixed(1) + 'G');
  const fmtTime = (s, long) => {
    s = Math.max(0, s);
    if (s < 3600) {
      const m = Math.floor(s / 60), r = s - m * 60;
      return m + ':' + (r < 10 ? '0' : '') + r.toFixed(long ? 2 : 1);
    }
    const h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60;
    if (h >= 100) return h + 'h' + PL.pad(m) + 'm';
    return h + 'h' + PL.pad(m) + ':' + PL.pad(Math.floor(s) % 60);
  };
  /** device-pixel snap function for a dpr (one closure per dpr, reused every frame) */
  const _snappers = new Map();
  const snapper = (dpr) => { let f = _snappers.get(dpr); if (!f) { f = (v) => Math.round(v * dpr) / dpr; _snappers.set(dpr, f); } return f; };
  /* ---- allocation-free colour / font strings for per-frame canvas work (alpha keyed at 1/1000, the
     precision PL.rgba strings carry in practice; font strings keyed on size in 1/100 px + weight) */
  const _rgba = Object.create(null);
  const rgbStr = (hex, a) => rgbq(hex, Math.round(a * 1000));
  /** the same with alpha as an integer in 1/1000 (hot loops: an integer argument is never boxed) */
  function rgbq(hex, q) {
    let t = _rgba[hex];
    if (t === undefined) t = _rgba[hex] = [];
    q = q > 0 ? (q < 1000 ? q : 1000) : 0;
    return t[q] || (t[q] = PL.rgba(hex, q / 1000));
  }
  const _fonts = new Map();
  let _fontFam = null;
  function font(sz, wt) {
    if (PL.FONT !== _fontFam) { _fontFam = PL.FONT; _fonts.clear(); }
    const key = Math.round(sz * 100) * 16 + ((wt || 400) / 100 | 0);
    let f = _fonts.get(key);
    if (f === undefined) { f = PL.font(sz, wt); _fonts.set(key, f); }
    return f;
  }
  const _istr = [];
  /** String(n) for small non-negative integers, memoised */
  const istr = (n) => (n >= 0 && n < 65536 && n === Math.floor(n) ? _istr[n] || (_istr[n] = String(n)) : String(n));
  /** v.toFixed(d) memoised on the rounded value (labels that change only when the shown digits do) */
  const _fx = [new Map(), new Map(), new Map(), new Map()];
  function fx(v, d) {
    const m = _fx[d], key = Math.round(v * (d === 0 ? 1 : d === 1 ? 10 : d === 2 ? 100 : 1000));
    let s = m.get(key);
    if (s === undefined) { s = v.toFixed(d); if (m.size > 20000) m.clear(); m.set(key, s); }
    return s;
  }
  const zoneCol = (v) => (v < 0.5 ? PL.C.green : v < 0.75 ? PL.C.amber : PL.C.pink);
  const zoneCls = (v) => (v < 0.5 ? 'g' : v < 0.75 ? 'a' : 'p');

  /** polyline of `n` samples (get(k), k=0 oldest) anchored to the right edge of [x, x+w].
   *  slots = how many samples span the full width; frac = sub-sample scroll (0..1). */
  function seriesPath(ctx, n, get, x, y, w, h, lo, hi, slots, frac) {
    if (n < 2) return null;
    const step = w / Math.max(1, slots - 1);
    const span = hi - lo || 1;
    const pts = new Float32Array(n * 2);
    for (let k = 0; k < n; k++) {
      pts[k * 2] = x + w - (n - 1 - k + (frac || 0)) * step;
      pts[k * 2 + 1] = y + h - clamp((get(k) - lo) / span) * h;
    }
    return pts;
  }
  function strokePts(ctx, pts, color, lw, fill, baseY) {
    if (!pts) return;
    const n = pts.length / 2;
    if (fill) {
      ctx.beginPath();
      ctx.moveTo(pts[0], baseY);
      for (let k = 0; k < n; k++) ctx.lineTo(pts[k * 2], pts[k * 2 + 1]);
      ctx.lineTo(pts[(n - 1) * 2], baseY);
      ctx.closePath();
      ctx.fillStyle = fill;
      ctx.fill();
    }
    ctx.beginPath();
    for (let k = 0; k < n; k++) k ? ctx.lineTo(pts[k * 2], pts[k * 2 + 1]) : ctx.moveTo(pts[0], pts[1]);
    ctx.strokeStyle = color;
    ctx.lineWidth = lw || 1;
    ctx.lineJoin = 'round';
    ctx.stroke();
  }
  /** dotted horizontal hairline */
  function dotted(ctx, x0, x1, y, color, on = 1, off = 2) {
    ctx.fillStyle = color;
    for (let x = x0; x < x1; x += on + off) ctx.fillRect(x, y, Math.min(on, x1 - x), 1);
  }

  /* ---------------------------------------------------------------- load averages
     Unix-style EWMA (1 / 5 / 15 min) of (cpu x cores + 0.1 x runnable procs),
     sampled on every 4 Hz sim tick; seeded from series.cpu so it starts warm. */
  const LOAD = { v: null, tick: -1 };
  function updLoad() {
    if (LOAD.v && LOAD.tick === sim.tick) return LOAD.v;
    const n = sim.cores.length || 1;
    let run = 0;
    for (const p of sim.procs) if (p.state === 'R') run++;
    const x = (sim.cpu || 0) * n + 0.1 * run;
    if (!LOAD.v) {
      const S = sim.series.cpu, cnt = Math.min(S.count, S.n);
      let a = 0, b = 0, na = 0;
      for (let k = 0; k < cnt; k++) { const v = S.last(k); b += v; if (k < 60) { a += v; na++; } }
      const m1 = na ? a / na : sim.cpu || 0.3, m5 = cnt ? b / cnt : m1;
      LOAD.v = [m1 * n + 0.1 * run, m5 * n * 0.96 + 0.42, m5 * n * 0.9 + 0.77];
    } else {
      const steps = clamp(sim.tick - LOAD.tick, 1, 40);
      const T = [60, 300, 900];
      for (let j = 0; j < 3; j++) { const e = Math.exp((-0.25 * steps) / T[j]); LOAD.v[j] = LOAD.v[j] * e + x * (1 - e); }
    }
    LOAD.tick = sim.tick;
    return LOAD.v;
  }
  /** usr / sys split and context switches, derived deterministically from sim.cpu */
  function cpuSplit() {
    const c = (sim.cpu || 0) * 100, t = sim.t;
    const usr = c * (0.76 + 0.07 * PL.noise1(t * 0.21, 71));
    const nP = sim.procs.length;
    const ctx = (5200 + 61000 * (sim.cpu || 0) + nP * 140) * (1 + 0.14 * PL.noise1(t * 0.8, 72));
    return { usr, sys: c - usr, idle: 100 - c, ctx, irq: (900 + 5200 * (sim.cpu || 0)) * (1 + 0.2 * PL.noise1(t * 1.3, 73)) };
  }

  /* ================================================================ PROCS */
  const PORDER = ['pid', 'user', 'pri', 'name', 'cpu', 'pmem', 'mem', 'thr', 's', 'time', 'spark'];
  const PCOL = {
    pid:   { lab: 'PID',  w: 5, al: 'r', def: 1,  key: (p) => p.pid },
    user:  { lab: 'USER', w: 10, al: 'l', def: 1, key: (p) => p.user, ex: true },
    pri:   { lab: 'PRI',  w: 3, al: 'r', def: -1, key: (p) => p.prio, ex: true },
    name:  { lab: 'NAME', w: 0, al: 'l', def: 1,  key: (p) => p.name.toLowerCase() },
    cpu:   { lab: 'CPU%', w: 5, al: 'r', def: -1, key: (p) => p.cpu },
    pmem:  { lab: 'MEM%', w: 4, al: 'r', def: -1, key: (p) => p.mem, ex: true },
    mem:   { lab: 'MEM',  w: 5, al: 'r', def: -1, key: (p) => p.mem },
    thr:   { lab: 'THR',  w: 3, al: 'r', def: -1, key: (p) => p.thr },
    s:     { lab: 'S',    w: 1, al: 'c', def: 1,  key: (p) => p.state },
    time:  { lab: 'TIME', w: 7, al: 'r', def: -1, key: (p) => cpuTime(p) },
    spark: { lab: 'HIST', w: 0, al: 'l', def: -1, key: (p) => p.cpu },
  };
  const GHOST_T = 1.7, FLASH_T = 2.2;
  const P = {
    rows: new Map(), pool: [], ghosts: new Map(), flash: new Map(), t0: new Map(), list: [],
    sortKey: 'cpu', sortDir: -1, sel: -1, paperSel: -1, ownPaper: -1, cap: 1, rowH: 11, tick: -1, sortTick: -99, topPid: -1,
    needLayout: true, dirtySort: true, snap: true, last: 0, ver: 0, colSet: new Set(), sparkW: 0, dpr: 1,
  };

  function procsInit(api) {
    P.api = api;
    const tab = (P.tab = PL.el('div', 'sx-tab', api.body));
    P.meas = PL.el('span', 'sx-meas', tab, '0000000000');
    const hd = (P.hdEl = PL.el('div', 'sx-hd', tab));
    P.hd = {};
    for (const k of PORDER) {
      const d = PCOL[k];
      const s = PL.el('span', d.al === 'r' ? 'r' : d.al === 'c' ? 'c' : '', hd);
      s.dataset.k = k;
      s.title = k === 'spark' ? 'CPU history (sorts by CPU%)' : 'sort by ' + d.lab;
      P.hd[k] = s;
    }
    P.rowsEl = PL.el('div', 'sx-rows', tab);
    hd.addEventListener('click', (e) => {
      const s = e.target.closest('span[data-k]');
      if (!s) return;
      let k = s.dataset.k;
      if (k === 'spark') k = 'cpu';
      if (k === P.sortKey) P.sortDir = -P.sortDir;
      else { P.sortKey = k; P.sortDir = PCOL[k].def; }
      procsHeader();
      P.dirtySort = true;
      api.invalidate();
    });
    P.rowsEl.addEventListener('click', (e) => {
      const el = e.target.closest('.sx-row');
      if (!el) return;
      const pid = +el.dataset.pid;
      P.sel = P.sel === pid ? -1 : pid;
      // processes that work on a paper (claude --paper Pnn, extract.py --paper Pnn) select it on the ring
      const R0 = P.rows.get(pid), pp = R0 && R0.p && P.sel === pid ? procPaper(R0.p) : -1;
      if (pp >= 0) { P.ownPaper = pp; PL.bus.emit('select', { paper: pp, source: 'procs' }); }
      else if (P.ownPaper >= 0) { if (P.paperSel === P.ownPaper) PL.bus.emit('select', { paper: -1, source: 'procs' }); P.ownPaper = -1; }
      for (const R of P.rows.values()) rowClass(R);
      procsText();
    });
    PL.bus.on('select', (e) => {
      P.paperSel = e && typeof e.paper === 'number' ? e.paper : -1;
      for (const R of P.rows.values()) rowClass(R);
      procsText();
    });
    PL.bus.on('proc', (d) => {
      if (!d || !d.proc) return;
      const t = now();
      if (d.kind === 'spawn') { P.flash.set(d.proc.pid, t); P.t0.set(d.proc.pid, d.proc.time); }
      else if (d.kind === 'exit') {
        P.ghosts.set(d.proc.pid, { p: d.proc, t0: t });
        P.flash.delete(d.proc.pid);
        const R = P.rows.get(d.proc.pid);
        if (R) { rowClass(R); setText(R.txt.s, 'Z'); rowSpark(R); } // exits show immediately, in place
      }
      // a hidden panel gets no frame(): bound the event-fed maps here too (frame() normally sweeps
      // ghosts after GHOST_T with a fade; this only catches the ones nobody drew)
      for (const [pid, g] of P.ghosts) if (t - g.t0 > GHOST_T + 2) { P.ghosts.delete(pid); P.t0.delete(pid); }
      if (P.flash.size > 64) for (const [pid, f] of P.flash) if (t - f > FLASH_T) P.flash.delete(pid);
      if (P.t0.size > 96) { const live = new Set(sim.procs.map((p) => p.pid)); for (const pid of P.t0.keys()) if (!live.has(pid) && !P.ghosts.has(pid)) P.t0.delete(pid); }
    });
    if (window.ResizeObserver) new ResizeObserver(() => { P.needLayout = true; }).observe(api.body);
    PL.bus.on('fontsready', () => { P.needLayout = true; });
    procsHeader();
  }

  function procsHeader() {
    for (const k of PORDER) {
      const on = k === P.sortKey;
      let lab = PCOL[k].lab;
      if (k === 'spark') lab = P.api && P.api.expanded ? (P.sparkW >= 140 ? 'CPU HISTORY · 7.5 s' : 'CPU · 7.5 s') : 'HIST';
      if (k === 'name' && P.api && P.api.expanded) lab = 'COMMAND';
      setHTML(P.hd[k], on ? `${lab}<em>${P.sortDir < 0 ? '↓' : '↑'}</em>` : lab);
      P.hd[k].classList.toggle('on', on);
    }
  }

  function procsLayout() {
    const api = P.api, ex = api.expanded;
    P.dpr = Math.min(2, window.devicePixelRatio || 1);
    P.rowH = ex ? 17 : 11;
    const W = P.rowsEl.clientWidth || api.body.clientWidth;
    const cw = P.meas.getBoundingClientRect().width / 10 || 5.1;
    const gap = ex ? 14 : 4;
    let cols = PORDER.filter((k) => ex || !PCOL[k].ex);
    const sparkW = ex ? Math.round(clamp(W * 0.17, 90, 240)) : Math.round(clamp(W * 0.105, 22, 44));
    const nameMin = (ex ? 20 : 9) * cw;
    const wOf = (k) => (k === 'spark' ? sparkW : k === 'name' ? nameMin : Math.ceil(PCOL[k].w * cw + 0.5));
    const need = () => cols.reduce((s, k) => s + wOf(k), 0) + gap * (cols.length - 1);
    for (const k of ['time', 'thr', 'spark', 's', 'pid', 'mem']) { if (need() <= W) break; cols = cols.filter((c) => c !== k); }
    P.colSet = new Set(cols);
    P.sparkW = P.colSet.has('spark') ? sparkW : 0;
    const tpl = cols.map((k) => (k === 'name' ? 'minmax(0,1fr)' : wOf(k) + 'px')).join(' ');
    P.tab.style.setProperty('--cols', tpl);
    P.tab.style.setProperty('--gap', gap + 'px');
    for (const k of PORDER) P.hd[k].style.display = P.colSet.has(k) ? '' : 'none';
    const H = P.rowsEl.clientHeight;
    P.cap = Math.max(1, Math.floor((H + 1) / P.rowH));
    P.ver++;
    for (const R of P.rows.values()) rowCols(R);
    for (const R of P.pool) R.ver = -1;
    procsHeader();
    P.needLayout = false;
    P.dirtySort = true;
    P.snap = true;
  }

  function rowMake() {
    const el = PL.el('div', 'sx-row', P.rowsEl);
    const R = { el, cell: {}, txt: {}, pid: -1, p: null, y: 0, ty: 0, a: 0, ta: 1, rank: 0, leaving: false, cls: '', bg: '', op: '', tf: '', ver: -1, barV: -1, yq: NaN, oq: NaN };
    for (const k of PORDER) {
      const d = PCOL[k];
      const s = PL.el('span', 'sx-c c-' + k + (d.al === 'r' ? ' r' : d.al === 'c' ? ' c' : ''), el);
      R.cell[k] = s;
      if (k === 'cpu') { R.bar = PL.el('i', null, s); R.txt.cpu = PL.el('b', null, s); }
      else if (k === 'spark') { R.cv = PL.el('canvas', null, s); R.ctx = R.cv.getContext('2d'); }
      else if (k === 'name') { R.txt.name = PL.el('span', 'nm', s); R.txt.args = PL.el('span', 'ar', s); }
      else R.txt[k] = s;
    }
    return R;
  }
  function rowCols(R) {
    if (R.ver === P.ver) return;
    R.ver = P.ver;
    for (const k of PORDER) R.cell[k].style.display = P.colSet.has(k) ? '' : 'none';
    if (P.sparkW) {
      const w = P.sparkW, h = P.rowH - (P.api.expanded ? 5 : 3), d = P.dpr;
      R.cv.width = Math.round(w * d); R.cv.height = Math.round(h * d);
      R.cv.style.width = w + 'px'; R.cv.style.height = h + 'px';
      R.sw = w; R.sh = h;
    }
    R.sparkSig = '';
  }
  function rowAlloc(pid) {
    const R = P.pool.pop() || rowMake();
    R.el.style.display = '';
    R.pid = pid; R.el.dataset.pid = pid;
    R.cls = ''; R.bg = '_'; R.op = ''; R.tf = ''; R.yq = NaN; R.oq = NaN; R.barV = -1; R.sparkSig = '';
    for (const k in R.txt) R.txt[k]._t = undefined;
    rowCols(R);
    return R;
  }
  function rowFree(R) {
    P.rows.delete(R.pid);
    R.el.style.display = 'none';
    R.pid = -1; R.p = null;
    P.pool.push(R);
  }

  function procsSort() {
    const list = sim.procs.slice(); // exiting (ghost) rows are re-inserted in place below
    const key = PCOL[P.sortKey].key, dir = P.sortDir;
    const cmp = (a, b) => { const x = key(a), y = key(b); return x < y ? -dir : x > y ? dir : a.pid - b.pid; };
    list.sort(cmp); // strict order, like top: values and ranks refresh together once per second
    // exiting processes keep their on-screen slot while they fade out
    const gh = [];
    for (const g of P.ghosts.values()) gh.push({ p: g.p, i: P.list.indexOf(g.p) });
    gh.sort((a, b) => a.i - b.i);
    for (const g of gh) list.splice(g.i < 0 ? list.length : Math.min(g.i, list.length), 0, g.p);
    P.list = list;
    procsAssign();
  }
  /** bind the first `cap` entries of P.list to rows (rows glide to their rank) */
  function procsAssign() {
    const list = P.list;
    let top = null;
    for (const p of sim.procs) if (!top || p.cpu > top.cpu) top = p;
    P.topPid = top ? top.pid : -1;
    const cap = Math.min(P.cap, list.length);
    const seen = new Set();
    for (let r = 0; r < cap; r++) {
      const p = list[r];
      seen.add(p.pid);
      let R = P.rows.get(p.pid);
      if (!R) { R = rowAlloc(p.pid); R.y = r * P.rowH; R.a = 0; R.fresh = true; P.rows.set(p.pid, R); R.el.title = `${p.name} · pid ${p.pid} · ${p.user}`; }
      // rows re-rank instantly (no crossing glides) and pulse back in so the change still reads
      if (!R.fresh && R.ty !== r * P.rowH && !P.snap) {
        const d = Math.abs(r - R.rank); // the further a row jumps, the stronger it re-pulses (climbers read most)
        R.y = r * P.rowH; R.a = Math.min(R.a, d <= 1 ? 0.78 : d <= 3 ? (r < R.rank ? 0.5 : 0.62) : r < R.rank ? 0.25 : 0.45);
      }
      R.p = p; R.rank = r; R.ty = r * P.rowH; R.ta = 1; R.leaving = false;
    }
    for (const [pid, R] of Array.from(P.rows)) if (!seen.has(pid)) { if (P.snap || R.a < 0.05 || !P.ghosts.has(pid)) rowFree(R); else { R.leaving = true; R.ta = 0; } }
    if (P.sel >= 0 && !sim.procs.some((p) => p.pid === P.sel) && !P.ghosts.has(P.sel)) P.sel = -1;
  }

  function rowClass(R) {
    const p = R.p;
    if (!p) return;
    const ghost = P.ghosts.has(R.pid);
    let c = 'sx-row ' + (p.cpu >= 50 ? 'hi' : p.cpu >= 6 ? 'md' : 'lo');
    if (R.pid === P.topPid && !ghost) c += ' top';
    if (p.state === 'R') c += ' run';
    if (p.cpu > 100) c += ' ov';
    if (ghost) c += ' gh';
    else if (P.flash.has(R.pid)) c += ' sp';
    if (R.pid === P.sel) c += ' sel';
    else if (P.paperSel >= 0 && !ghost && procPaper(p) === P.paperSel) c += ' pp';
    if (c !== R.cls) { R.cls = c; R.el.className = c; R.sparkSig = ''; }
  }

  /** believable command lines for the expanded table (stable per pid) */
  const ARGS = {
    kernel_task: [''], launchd: [''], WindowServer: ['-daemon'], claude: ['--agent read --paper P{p}', '--agent build --method M{m}', '--agent review --scene {s}', 'code --resume lab'],
    node: ['scripts/render-figs.mjs', 'server.js --port 8080', 'node_modules/.bin/vite build', 'workers/extract.js --queue papers'],
    python3: ['-m pytest tests/ -n 8 -q', 'train.py --cfg neural_projection/v3', 'solve.py --grid 256 --cfl 0.5', 'extract.py --paper P{p} --pages all', 'validate.py --scene {s} --tol 2.5e-3', '-m ipykernel_launcher -f kernel-{p}.json'],
    pytest: ['-x tests/test_mass_conservation.py', '-k stability --maxfail 3'], 'pytest-worker': ['gw{n} --dist loadscope'], ipykernel: ['-f ~/.local/share/jupyter/kernel-{p}.json'],
    cargo: ['build --release -j 10', 'test --workspace'], rustc: ['--crate-name solver --edition 2021 -C opt-level=3', '--crate-name mac_grid src/lib.rs'],
    clang: ['-O2 -c kernels/advect.c', '-O3 -march=native -c poisson.c'], cc1plus: ['-O3 -std=c++20 solver.cpp'], ld64: ['-o build/solver -dead_strip', '-o build/libmac.dylib'],
    ffmpeg: ['-i frames/%04d.png -c:v libx264 diff_{s}.mp4', '-r 60 -i field_%05d.exr -pix_fmt yuv420p out.mp4'], git: ['fetch --all --prune', 'diff --stat HEAD~1', 'gc --auto'], rg: ['-n "solve_poisson" src/', '--files-with-matches "cfl"'],
    'Chrome Helper (GPU)': ['--type=gpu-process'], 'Chrome Helper (Renderer)': ['--type=renderer --lang=en-US'], mds_stores: [''], mdworker_shared: ['-s mdworker -c MDSImporterWorker'],
    postgres: ['-D /usr/local/var/postgres'], 'redis-server': ['*:6379'], uvicorn: ['api:app --port 8000 --workers 4'], nginx: ['-g "daemon off;"'], 'docker-vmm': ['--vm lab-0 --cpus 6'], containerd: ['--config /etc/containerd/config.toml'],
    coreaudiod: [''], bluetoothd: [''], syslogd: [''], cfprefsd: ['agent'], trustd: [''], nsurlsessiond: [''], tensorboard: ['--logdir runs/ --port 6006'], 'jupyter-lab': ['--no-browser --port 8888'], ollama: ['serve'], sshd: ['-D'], zsh: ['-l'], tmux: ['new -s lab'],
    nvcc: ['-arch=sm_90 -O3 kernels/advect.cu', '-arch=sm_90 --use_fast_math poisson.cu'], make: ['-j10 all', '-C build test'], esbuild: ['src/index.ts --bundle --minify'], tsc: ['-p tsconfig.json --noEmit'],
  };
  function procArgs(p) {
    const list = ARGS[p.name];
    if (!list) return '';
    const a = list[p.pid % list.length];
    return a.replace('{p}', PL.pad((p.pid % 64) + 1)).replace('{m}', PL.pad((p.pid % 11) + 1)).replace('{s}', PL.pad((p.pid % 28) + 1)).replace('{n}', p.pid % 16);
  }
  /** paper index a process works on (from its command line), else -1 */
  function procPaper(p) {
    const m = /--paper P(\d+)/.exec(procArgs(p));
    return m ? +m[1] - 1 : -1;
  }
  /** short-lived (spawned) processes report CPU time accumulated since they spawned */
  function cpuTime(p) {
    if (!p.ttl) return p.time;
    if (!P.t0.has(p.pid)) P.t0.set(p.pid, p.time - Math.min(p.time, (p.cpu / 100) * 0.6));
    return Math.max(0, p.time - P.t0.get(p.pid));
  }
  function fillRow(R) {
    const p = R.p, t = R.txt, ghost = P.ghosts.has(R.pid);
    setText(t.pid, String(p.pid));
    if (P.colSet.has('user')) setText(t.user, p.user);
    if (P.colSet.has('pri')) setText(t.pri, String(p.prio));
    setText(t.name, p.name);
    setText(t.args, P.api.expanded ? ' ' + procArgs(p) : '');
    setText(t.cpu, fmtCpu(p.cpu));
    if (P.colSet.has('pmem')) setText(t.pmem, ((p.mem / ((sim.mem.total || 64) * 1024)) * 100).toFixed(1));
    setText(t.mem, fmtMem(p.mem));
    setText(t.thr, String(p.thr));
    setText(t.s, ghost ? 'Z' : p.state);
    setText(t.time, fmtTime(cpuTime(p), P.api.expanded));
    const bv = Math.round(Math.min(1, p.cpu / 100) * 200) / 200;
    if (bv !== R.barV) { R.barV = bv; R.bar.style.transform = `scaleX(${bv})`; }
    rowClass(R);
    rowSpark(R);
  }

  function rowSpark(R) {
    if (!P.sparkW || !R.p) return;
    const s = R.p.spark, n = Math.min(s.n, s.count);
    const sig = s.i + ':' + n + ':' + R.cls + ':' + R.sw;
    if (sig === R.sparkSig) return;
    R.sparkSig = sig;
    const ctx = R.ctx, d = P.dpr, w = R.sw, h = R.sh;
    ctx.setTransform(d, 0, 0, d, 0, 0);
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = '#1d1d1d';
    ctx.fillRect(0, h - 1, w, 1);
    if (n < 2) return;
    let mx = 25;
    for (let k = 0; k < n; k++) mx = Math.max(mx, s.last(k));
    const ghost = R.cls.includes(' gh'), sp = R.cls.includes(' sp'), top = R.cls.includes(' top'), hi = R.cls.includes(' hi');
    const col = ghost ? PL.C.pink : sp ? PL.C.green : top ? '#ededed' : hi ? '#bcbcbc' : '#8a8a8a';
    const pts = seriesPath(ctx, n, (k) => s.last(n - 1 - k), 0, 1, w - 1, h - 2, 0, mx * 1.04, s.n, 0);
    strokePts(ctx, pts, col, 1, rgbStr(ghost ? PL.C.pink : sp ? PL.C.green : '#ffffff', ghost || sp ? 0.16 : top ? 0.14 : 0.07), h - 1);
    ctx.fillStyle = col;
    ctx.fillRect(pts[(n - 1) * 2] - 1, pts[(n - 1) * 2 + 1] - 1, 2, 2);
  }

  function procsText() {
    const api = P.api, L = updLoad();
    let cpu = 0, mem = 0, thr = 0, run = 0;
    for (const p of sim.procs) { cpu += p.cpu; mem += p.mem; thr += p.thr; if (p.state === 'R') run++; }
    const la = V(L[0].toFixed(2) + ' ' + L[1].toFixed(2) + ' ' + L[2].toFixed(2));
    fitMeta(api, [
      `${V(sim.procs.length)} procs${SEP}load ${la}`,
      `${V(sim.procs.length)}${SEP}load ${la}`,
      `load ${la}`,
      la,
      `load ${V(L[0].toFixed(2))}`,
    ]);
    let sp = null;
    if (P.sel >= 0) sp = sim.procs.find((p) => p.pid === P.sel) || (P.ghosts.get(P.sel) || {}).p || null;
    if (sp) {
      const ghost = P.ghosts.has(sp.pid);
      const spp = procPaper(sp);
      const id = `${V('▸ ' + sp.pid, 'b')} ${V(PL.esc(sp.name), ghost ? 'p' : '')}${spp >= 0 ? ' ' + K('→') + ' ' + V('P' + PL.pad(spp + 1), 'b') : ''}`;
      fitFoot(api, [
        `${id}${SEP}${K('user')} ${V(PL.esc(sp.user))}${SEP}${K('pri')} ${V(sp.prio)}${SEP}${K('cpu')} ${V(fmtCpu(sp.cpu) + '%')}${SEP}${K('res')} ${V(fmtMem(sp.mem))}${SEP}${K('thr')} ${V(sp.thr)}${SEP}${K('time')} ${V(fmtTime(cpuTime(sp), true))}`,
        `${id}${SEP}${V(PL.esc(sp.user))}${SEP}${K('cpu')} ${V(fmtCpu(sp.cpu) + '%')}${SEP}${K('res')} ${V(fmtMem(sp.mem))}${SEP}${K('thr')} ${V(sp.thr)}`,
        `${id}${SEP}${V(fmtCpu(sp.cpu) + '%')}${SEP}${V(fmtMem(sp.mem))}`,
        id,
      ]);
    } else {
      // Σ cpu is shown against the machine's capacity (cores x 100 %, like top), so it reads next to CPU / CORE LOAD
      const cap = (sim.cores.length || 1) * 100;
      const sc = `${V(cpu.toFixed(0) + '%')}${K(' / ' + cap + '%')}`;
      fitFoot(api, [
        `${K('Σ cpu')} ${sc}${SEP}${K('res')} ${V((mem / 1024).toFixed(1) + ' GB')}${SEP}${K('thr')} ${V(grp(thr))}${SEP}${K('run')} ${V(run)}${SEP}${K('procs')} ${V(sim.procs.length)}`,
        `${K('Σ cpu')} ${sc}${SEP}${K('res')} ${V((mem / 1024).toFixed(1) + ' GB')}${SEP}${K('thr')} ${V(grp(thr))}${SEP}${K('run')} ${V(run)}`,
        `${K('Σ cpu')} ${sc}${SEP}${K('res')} ${V((mem / 1024).toFixed(1) + ' GB')}${SEP}${K('run')} ${V(run)}`,
        `${K('Σ')} ${sc}${SEP}${V((mem / 1024).toFixed(1) + ' GB')}${SEP}${K('run')} ${V(run)}`,
        `${K('Σ')} ${V(cpu.toFixed(0) + '%')}${SEP}${V((mem / 1024).toFixed(1) + ' GB')}`,
      ]);
    }
  }

  function procsFrame() {
    const t = now();
    const rdt = Math.min(0.1, Math.max(0, t - (P.last || t)));
    P.last = t;
    if (P.needLayout) procsLayout();
    let tickNew = false;
    if (sim.tick !== P.tick) { P.tick = sim.tick; tickNew = true; updLoad(); }
    P.ft = t; P.compact = false;
    if (P.ghosts.size) P.ghosts.forEach(ghostSweep);
    const compact = P.compact;
    if (compact && !P.dirtySort) { P.list = P.list.filter((p) => P.ghosts.has(p.pid) || sim.procs.includes(p)); procsAssign(); }
    let refresh = false;
    // top-style refresh: order + values update together once per second (4 sim ticks)
    if (P.dirtySort || (tickNew && sim.tick - P.sortTick >= 4)) { procsSort(); P.sortTick = sim.tick; P.dirtySort = false; refresh = true; }
    P.ky = 1 - Math.exp(-rdt * 22); P.ka = 1 - Math.exp(-rdt * 9); P.ft = t; P.refresh = refresh;
    P.rows.forEach(procsRow); // live Map iteration (deleting the visited row is safe): no per-frame array
    P.snap = false;
    if (refresh) procsText();
  }
  /** a ghost (exited process) whose fade is over leaves the table */
  function ghostSweep(g, pid) {
    if (P.ft - g.t0 <= GHOST_T) return;
    P.ghosts.delete(pid); P.t0.delete(pid); P.compact = true;
    const R = P.rows.get(pid);
    if (R) { R.a = 0; R.ta = 0; R.leaving = true; }
  }
  /** one row's glide / fade / tint: styles are written only when their (quantised) value changes, and the
   *  strings are built only then (transform at 1/100 px, opacity at 1/1000, tints from a table) */
  function procsRow(R) {
    const t = P.ft;
    if (P.snap) { R.y = R.ty; R.a = R.ta; }
    else {
      R.y += (R.ty - R.y) * P.ky; if (Math.abs(R.ty - R.y) < 0.06) R.y = R.ty;
      R.a += (R.ta - R.a) * P.ka; if (Math.abs(R.ta - R.a) < 0.01) R.a = R.ta;
    }
    if (R.leaving && R.a <= 0.01) { rowFree(R); return; }
    if ((P.refresh || R.fresh) && !R.leaving) { R.fresh = false; fillRow(R); }
    let op = R.a, bg = '';
    const g = P.ghosts.get(R.pid);
    if (g) {
      const u = clamp((t - g.t0) / GHOST_T);
      op *= 1 - PL.smooth(0.35, 1, u);
      bg = rgbStr('#e9a5b0', 0.14 * (1 - u));
    } else {
      const f = P.flash.get(R.pid);
      if (f != null) {
        const u = (t - f) / FLASH_T;
        if (u >= 1) { P.flash.delete(R.pid); rowClass(R); rowSpark(R); }
        else bg = rgbStr('#a9dbc0', 0.22 * Math.pow(1 - u, 1.6));
      }
    }
    const yq = Math.round(R.y * 100);
    if (yq !== R.yq) { R.yq = yq; R.el.style.transform = `translate3d(0,${(yq / 100).toFixed(2)}px,0)`; }
    const oq = Math.round(op * 1000);
    if (oq !== R.oq) { R.oq = oq; R.el.style.opacity = (oq / 1000).toFixed(3); }
    if (bg !== R.bg) { R.bg = bg; R.el.style.background = bg; }
  }

  PL.panel('procs', {
    fps: 30,
    init(api) { injectCSS(); procsInit(api); },
    frame() { procsFrame(); },
    expand() { P.needLayout = true; },
  });

  /* ================================================================ CORES */
  const CO = { peak: null, tick: -1, pushT: 0, myI: -1, ext: false, last: 0, pal: null, segPal: null, segN: 0,
    // per-frame caches: readout string / width, deck sparkline + expanded aggregate paths, heat signature, cluster labels
    pq: NaN, pf: '', ps: '', pw: 0, xs: null, aggN: -1, aggL: '', fq: [], fs: [],
    spk: { tick: -1, m: 0, sw: 0, y0: 0, y1: 0, i: -1, pts: null, fill: null, line: null },
    agg: { tick: -1, i: -1, cnt: 0, span: 0, x0: 0, x1: 0, y0: 0, y1: 0, fill: null, line: null },
    hs: { tick: -1, ow: 0, oh: 0, n: 0, ex: false, hi: -1 },
    grp: [{ band: -1, fq: NaN, ex: false, lab: '' }, { band: -1, fq: NaN, ex: false, lab: '' }] };

  function heatPalette() {
    const a = PL.hexToRgb(PL.C.amber).map((x) => x * 255);
    const out = [];
    for (let i = 0; i < 64; i++) {
      const v = i / 63;
      if (v < 0.86) { const g = Math.round(22 + 206 * Math.pow(v / 0.86, 1.2)); out.push(`rgb(${g},${g},${g})`); }
      else { const u = (v - 0.86) / 0.14; out.push(`rgb(${Math.round(lerp(228, a[0], u))},${Math.round(lerp(228, a[1], u))},${Math.round(lerp(228, a[2], u))})`); }
    }
    return out;
  }
  function backfillHist() {
    const S = sim.series.cpu;
    for (const c of sim.cores) {
      if (c.hist.count > 0) continue;
      const N = c.hist.n;
      for (let k = 0; k < N; k++) {
        const back = N - 1 - k;
        const base = back < S.count ? S.last(back) : sim.cpu || 0.3;
        let v = base * (c.kind === 'E' ? 0.72 : 1.08) + 0.2 * PL.noise1(k * 0.33, 300 + c.id) + 0.1 * PL.noise1(k * 1.3, 400 + c.id);
        if (PL.noise1(k * 0.12, 500 + c.id) > 0.5) v += 0.42;
        const w = PL.smooth(N - 8, N - 1, k);
        c.hist.push(clamp(lerp(v, c.load, w), 0.02, 1));
      }
    }
  }
  function pushHist() {
    const c0 = sim.cores[0];
    if (!c0 || CO.ext) return;
    if (CO.myI >= 0 && c0.hist.i !== CO.myI) { CO.ext = true; return; } // sim feeds hist itself now
    for (const c of sim.cores) c.hist.push(c.load);
    CO.myI = c0.hist.i;
  }

  function coresText(api) {
    const cores = sim.cores;
    let nE = 0, fE = 0, fP = 0;
    for (const c of cores) { if (c.kind === 'E') { nE++; fE += c.freq; } else fP += c.freq; }
    const nP = cores.length - nE;
    const avg = (fE + fP) / (cores.length || 1);
    const pe = `${V(nP)}P${nE ? ' + ' + V(nE) + 'E' : ''}`;
    fitMeta(api, [`${V(cores.length)} cores${SEP}${pe}${SEP}${V(avg.toFixed(2))} GHz`, `${pe}${SEP}${V(avg.toFixed(2))} GHz`, `${V(avg.toFixed(2))} GHz`]);
    const s = cpuSplit();
    const u = `${K('usr')} ${V(s.usr.toFixed(1))}${SEP}${K('sys')} ${V(s.sys.toFixed(1))}${SEP}${K('idle')} ${V(s.idle.toFixed(1))}`;
    fitFoot(api, [`${u}${SEP}${K('ctx')} ${V(PL.si(s.ctx, 1) + '/s')}${SEP}${K('irq')} ${V(PL.si(s.irq, 1) + '/s')}`, `${u}${SEP}${K('ctx')} ${V(PL.si(s.ctx, 1) + '/s')}`, u]);
  }

  const GRID_G = [0, 0.25, 0.5, 0.75, 1], GRID_L = ['0%', '25%', '50%', '75%', '100%'];
  const _ago = [];
  /** '−Ns' / 'now' axis labels, memoised */
  const agoLab = (s) => _ago[s] || (_ago[s] = s ? `−${s}s` : 'now');
  const _coreLab = { E: [], P: [] };
  const coreLab = (k, i) => _coreLab[k][i] || (_coreLab[k][i] = k + i);
  /** E / P cluster bracket under the meters + its label (label strings cached per shown value / width) */
  function clusterBracket(ctx, C, gi, k, x0, x1, f, brY, ex) {
    ctx.fillStyle = '#3a3a3a';
    ctx.fillRect(x0, brY, x1 - x0, 1);
    ctx.fillRect(x0, brY - 2, 1, 2);
    ctx.fillRect(x1 - 1, brY - 2, 1, 2);
    ctx.font = font(ex ? 9.5 : 7, 500);
    const sp = x1 - x0;
    const band = ex ? (sp >= 116 ? 3 : sp >= 64 ? 2 : sp >= 30 ? 1 : 0) : sp > 46 ? 2 : sp > 22 ? 1 : 0;
    const fq = band === 1 ? Math.round(f * 10) : Math.round(f * 100);
    const G = CO.grp[gi];
    if (G.band !== band || G.fq !== fq || G.ex !== ex) {
      G.band = band; G.fq = fq; G.ex = ex;
      G.lab = band === 3 ? `${k}-CLUSTER  ${f.toFixed(2)} GHz` : band === 2 ? `${k} ${f.toFixed(2)}GHz` : band === 1 ? `${k} ${f.toFixed(1)}` : k;
    }
    ctx.fillStyle = k === 'P' ? C.fg2 : C.dim;
    ctx.fillText(G.lab, x0, brY + (ex ? 13 : 8));
  }
  function coresDraw(api) {
    const cv = CO.cv, ctx = cv.ctx, W = cv.w, H = cv.h, dpr = cv.dpr, ex = api.expanded;
    const snap = snapper(dpr), C = PL.C;
    CO.xh = null;
    ctx.clearRect(0, 0, W, H);
    const cores = sim.cores, n = cores.length;
    if (!n || W < 40 || H < 30) return;
    const frac = clamp((sim.t - CO.pushT) / 0.25, 0, 1);
    let nE = 0, fE = 0, fP = 0;
    for (let q = 0; q < cores.length; q++) { const c = cores[q]; if (c.kind === 'E') { nE++; fE += c.freq; } else fP += c.freq; }
    const nP = n - nE;
    const L = updLoad();

    /* ---------- geometry
       landscape: readout | meters on top, then aggregate history + heatmap.
       portrait (phone, expanded): readout across the top (numbers in a right-hand column), then
       full-width meters, aggregate history and heatmap stacked. mTop = top of the meter band. */
    let topH, LW, heatY, heatH, midY = 0, midH = 0, mTop = 0;
    const port = ex && (W < 560 || W < H * 0.8);
    if (port) {
      LW = W;
      mTop = 128;
      topH = Math.round(clamp(H * 0.24, 130, 220));
      midY = mTop + topH + 30; midH = Math.round(clamp(H * 0.14, 60, 150));
      heatY = midY + midH + 46; heatH = H - heatY - 18; // room for the time labels + heat title
    } else if (ex) {
      topH = Math.round(clamp(H * 0.36, 150, 320));
      LW = Math.round(clamp(W * 0.22, 190, 300));
      midY = topH + 34; midH = Math.round(clamp(H * 0.2, 70, 200));
      heatY = midY + midH + 46; heatH = H - heatY - 18; // room for the time labels + heat title
    } else {
      topH = Math.round(clamp(H * 0.53, 30, 150));
      LW = Math.round(clamp(W * 0.27, 60, 104));
      heatY = topH + (H > 120 ? 9 : 6); heatH = H - heatY;
    }
    const labH = ex ? 34 : 10;
    const barBot = mTop + topH - labH;
    const LG = ex ? 34 : 10;
    const grpGap = nE && nP ? (ex ? 6 : 2) : 0;
    const rh = (heatH - grpGap) / n;
    const rowY = (i) => heatY + i * rh + (cores[i].kind === 'P' && nE ? grpGap : 0);

    /* ---------- readout */
    ctx.textBaseline = 'alphabetic';
    ctx.textAlign = 'left';
    ctx.font = font(ex ? 10 : 7, 500);
    ctx.fillStyle = C.dim;
    ctx.fillText(ex ? 'TOTAL CPU' : 'TOTAL', 0, ex ? 11 : 7);
    const big = ex ? 58 : Math.round(clamp(Math.min(topH * 0.36, LW * 0.27), 12, 30));
    const yBig = (ex ? 16 : 9) + Math.round(big * 0.84);
    const pct = (sim.cpu || 0) * 100;
    const bf = font(big, 700);
    ctx.font = bf;
    ctx.fillStyle = '#f4f4f4';
    // the readout string and its width change only when the shown digit does
    const pq = Math.round(pct * 10);
    if (CO.pq !== pq || CO.pf !== bf) { CO.pq = pq; CO.pf = bf; CO.ps = pct.toFixed(1); CO.pw = ctx.measureText(CO.ps).width; }
    const ps = CO.ps;
    ctx.fillText(ps, 0, yBig);
    const pw = CO.pw;
    ctx.font = font(Math.max(7, Math.round(big * 0.42)), 500);
    ctx.fillStyle = C.dim;
    ctx.fillText('%', pw + 2, yBig);
    const S = sim.series.cpu, cnt = Math.min(S.count, S.n);
    if (!ex) {
      // aggregate sparkline between the readout and the bar baseline (changes per 4 Hz sample: cached path)
      const sy0 = yBig + 5, sy1 = barBot;
      if (sy1 - sy0 >= 6) {
        const sw = LW - 4, m = Math.min(cnt, Math.max(8, Math.floor(sw)));
        ctx.fillStyle = '#262626';
        ctx.fillRect(0, sy1, sw, 1);
        const SK = CO.spk;
        if (SK.tick !== CO.tick || SK.m !== m || SK.sw !== sw || SK.y0 !== sy0 || SK.y1 !== sy1 || SK.i !== S.i) {
          SK.tick = CO.tick; SK.m = m; SK.sw = sw; SK.y0 = sy0; SK.y1 = sy1; SK.i = S.i;
          const pts = seriesPath(ctx, m, (k) => S.last(m - 1 - k), 0, sy0, sw, sy1 - sy0 - 1, 0, 1, Math.floor(sw), 0);
          SK.pts = pts; SK.fill = null; SK.line = null;
          if (pts) {
            const f = (SK.fill = new Path2D()), l = (SK.line = new Path2D());
            f.moveTo(pts[0], sy1);
            for (let k = 0; k < m; k++) f.lineTo(pts[k * 2], pts[k * 2 + 1]);
            f.lineTo(pts[(m - 1) * 2], sy1); f.closePath();
            for (let k = 0; k < m; k++) k ? l.lineTo(pts[k * 2], pts[k * 2 + 1]) : l.moveTo(pts[0], pts[1]);
          }
        }
        if (SK.pts) {
          ctx.fillStyle = 'rgba(255,255,255,0.075)'; ctx.fill(SK.fill);
          ctx.strokeStyle = '#cfcfcf'; ctx.lineWidth = 1; ctx.lineJoin = 'round'; ctx.stroke(SK.line);
          ctx.fillStyle = '#f4f4f4'; ctx.fillRect(SK.pts[(m - 1) * 2] - 1, SK.pts[(m - 1) * 2 + 1] - 1, 2, 2);
        }
      }
      ctx.font = font(7, 400);
      ctx.fillStyle = C.dim;
      ctx.fillText('load', 0, topH - 1);
      ctx.fillStyle = C.fg2;
      ctx.fillText(fx(L[0], 2), 22, topH - 1);
    } else {
      // expanded readout: usr / sys / idle stacked bar + key numbers (portrait: numbers in a right-hand column)
      const s = cpuSplit();
      let y = yBig + 22;
      const bw = port ? Math.round(W * 0.42) : LW - 30;
      ctx.fillStyle = '#1a1a1a'; ctx.fillRect(0, y, bw, 8);
      const uw = (bw * s.usr) / 100, sw2 = (bw * s.sys) / 100;
      ctx.fillStyle = '#e4e4e4'; ctx.fillRect(0, y, uw, 8);
      ctx.fillStyle = '#7c7c7c'; ctx.fillRect(uw, y, sw2, 8);
      const cx0 = port ? Math.round(W * 0.5) : 0, cx1 = port ? W : bw;
      y = port ? 11 : y + 22;
      const rows = [['usr', s.usr.toFixed(1) + ' %'], ['sys', s.sys.toFixed(1) + ' %'], ['idle', s.idle.toFixed(1) + ' %'], ['load avg', L.map((v) => v.toFixed(2)).join(cx1 - cx0 >= 190 ? '  ' : ' ')], ['ctx switch', PL.si(s.ctx, 1) + ' /s'], ['interrupts', PL.si(s.irq, 1) + ' /s']];
      for (const [k, v] of rows) {
        if (y > (port ? mTop - 12 : topH - 4)) break;
        ctx.font = font(10, 400); ctx.fillStyle = C.dim; ctx.fillText(k, cx0, y);
        ctx.fillStyle = C.fg; ctx.textAlign = 'right'; ctx.fillText(v, cx1, y); ctx.textAlign = 'left';
        y += 15;
      }
    }

    /* ---------- per-core segmented meters */
    const bx0 = port ? 34 : LW + (ex ? 36 : 10), bxW = W - bx0;
    const gg = nE && nP ? (ex ? (port ? 12 : 22) : 6) : 0;
    const slot = (bxW - gg) / n;
    const bw = Math.max(2, Math.round(slot * (ex ? 0.56 : 0.64)));
    const showFreq = slot >= (ex ? 26 : 18);
    const showIdx = slot >= 18; // expanded per-core ids / load numbers (9 px, 3 chars)
    const fH = showFreq ? (ex ? 16 : 9) : 0;
    const segH = ex ? 3 : 2, sg = 1;
    const barTop = mTop + (ex ? 14 : 1) + fH;
    const nseg = Math.max(4, Math.floor((barBot - barTop + sg) / (segH + sg)));
    const barH = nseg * (segH + sg) - sg;
    if (CO.segN !== nseg) {
      // segment colours as hex: a lit segment's alpha is baked into a cached rgba() string (the same paint as
      // colour + globalAlpha) instead of setting globalAlpha per segment
      CO.segN = nseg; CO.segPal = [];
      for (let s = 0; s < nseg; s++) {
        const l = (s + 0.5) / nseg;
        if (l > 0.86) CO.segPal.push(C.amber);
        else { const g = Math.round(96 + 140 * Math.pow(l / 0.86, 0.9)); const hh = (g < 16 ? '0' : '') + g.toString(16); CO.segPal.push('#' + hh + hh + hh); }
      }
    }
    // meter x per core (device-pixel snapped), computed once per frame
    if (!CO.xs || CO.xs.length !== n) CO.xs = new Float64Array(n);
    const XS = CO.xs;
    for (let i = 0; i < n; i++) XS[i] = Math.round((bx0 + i * slot + (cores[i].kind === 'P' && nE ? gg : 0) + (slot - bw) / 2) * dpr) / dpr;
    // hover: nearest bar (meters) or row (heatmap)
    let hov = -1;
    if (CO.mx >= 0) {
      if (CO.my >= mTop && CO.my <= mTop + topH && CO.mx >= bx0 - 6) {
        let best = 1e9;
        for (let i = 0; i < n; i++) { const d = Math.abs(XS[i] + bw / 2 - CO.mx); if (d < best && d <= slot) { best = d; hov = i; } }
      } else if (CO.my >= heatY && CO.my <= heatY + heatH && heatH >= 6) {
        for (let i = 0; i < n; i++) if (CO.my >= rowY(i) && CO.my < rowY(i) + rh + grpGap * 0.5) hov = i;
      }
    }
    CO.hov = hov;
    ctx.font = font(ex ? 9 : 7, 400);
    ctx.textAlign = 'center';
    for (let i = 0; i < n; i++) {
      const c = cores[i], x = XS[i], isE = c.kind === 'E';
      const lv = c.load * nseg;
      for (let s = 0; s < nseg; s++) {
        const y = barBot - (s + 1) * (segH + sg) + sg;
        let lit = lv - s;
        lit = lit < 0 ? 0 : lit > 1 ? 1 : lit;
        ctx.fillStyle = lit <= 0.02 ? '#1b1b1b' : rgbq(CO.segPal[s], Math.round((isE ? 0.78 : 1) * (0.3 + 0.7 * lit) * 1000));
        ctx.fillRect(x, y, bw, segH);
      }
      const pk = CO.peak[i];
      const py = Math.round((barBot - pk * barH) * dpr) / dpr - 1;
      ctx.fillStyle = pk > 0.86 ? C.amber : '#bdbdbd';
      ctx.fillRect(x - (ex ? 2 : 1), py, bw + (ex ? 4 : 2), 1);
      if (showFreq) {
        ctx.fillStyle = c.freq > (isE ? 2.2 : 4.0) ? C.fg2 : C.faint;
        const fq = Math.round(c.freq * 10);
        if (CO.fq[i] !== fq) { CO.fq[i] = fq; CO.fs[i] = c.freq.toFixed(1); }
        ctx.fillText(CO.fs[i], x + bw / 2, barTop - (ex ? 6 : 3));
      }
      if (ex && showIdx) {
        ctx.fillStyle = isE ? C.faint : C.dim;
        ctx.fillText(coreLab(isE ? 'E' : 'P', isE ? i + 1 : i - nE + 1), x + bw / 2, barBot + 13);
        ctx.fillStyle = C.fg2;
        ctx.fillText(istr(Math.round(c.load * 100)), x + bw / 2, barTop - (showFreq ? 20 : 6));
      }
    }
    if (ex) { ctx.font = font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = 'right'; ctx.fillText(showFreq ? 'GHz' : '', bx0 - 8, barTop - 6); }
    // cluster brackets + labels
    ctx.textAlign = 'left';
    const brY = barBot + (ex ? 19 : 3);
    if (nE) clusterBracket(ctx, C, 0, 'E', XS[0], XS[nE - 1] + bw, fE / nE, brY, ex);
    if (nP) clusterBracket(ctx, C, 1, 'P', XS[nE], XS[n - 1] + bw, fP / nP, brY, ex);

    /* ---------- expanded: aggregate history chart */
    if (ex && midH > 20) {
      const x0 = 34, x1 = W, y0 = midY, y1 = midY + midH;
      ctx.font = font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = 'left';
      // the window grows with the recorded history (min 20 s, max the 45 s ring) so the chart is full from boot
      const span = clamp(cnt - 1 + frac, 79, S.n - 1);
      const spanS = Math.round(span / 4);
      if (CO.aggN !== spanS) { CO.aggN = spanS; CO.aggL = 'AGGREGATE · ' + spanS + ' s'; }
      ctx.fillText(CO.aggL, 0, y0 - 10);
      ctx.font = font(9, 400);
      for (let gi = 0; gi < 5; gi++) {
        const g = GRID_G[gi];
        const y = snap(y1 - g * (y1 - y0));
        if (g === 0) { ctx.fillStyle = '#333'; ctx.fillRect(x0, y, x1 - x0, 1); } else dotted(ctx, x0, x1, y, '#232323', 1, 3);
        ctx.fillStyle = C.faint; ctx.textAlign = 'right'; ctx.fillText(GRID_L[gi], x0 - 6, y + 3);
      }
      ctx.textAlign = 'center';
      const tstep = span / 4 > 32 ? 10 : 5;
      for (let s = 0; s * 4 <= span; s += tstep) {
        const x = x1 - ((s * 4) / span) * (x1 - x0);
        if (s && x < x0 + 22) break;
        ctx.fillStyle = '#2e2e2e'; ctx.fillRect(snap(x) - (s ? 0 : 1), y1 + 1, 1, 3);
        ctx.fillStyle = C.faint; ctx.fillText(agoLab(s), clamp(x, x0 + 12, x1 - 12), y1 + 13);
      }
      ctx.save(); ctx.beginPath(); ctx.rect(x0, y0 - 2, x1 - x0, y1 - y0 + 3); ctx.clip();
      if (span === 79 || span === S.n - 1) {
        // the window is at a clamp bound: the trace only translates between samples, so it is built once
        // per sample (scroll offset 0) and drawn shifted by the sub-sample offset
        const AG = CO.agg, w1 = x1 - x0 - 1, step = w1 / span;
        if (AG.tick !== CO.tick || AG.i !== S.i || AG.cnt !== cnt || AG.span !== span || AG.x0 !== x0 || AG.x1 !== x1 || AG.y0 !== y0 || AG.y1 !== y1) {
          AG.tick = CO.tick; AG.i = S.i; AG.cnt = cnt; AG.span = span; AG.x0 = x0; AG.x1 = x1; AG.y0 = y0; AG.y1 = y1;
          const pts = seriesPath(ctx, cnt, (k) => S.last(cnt - 1 - k), x0, y0, w1, y1 - y0, 0, 1, span + 1, 0);
          AG.fill = AG.line = null;
          if (pts) {
            const f = (AG.fill = new Path2D()), l = (AG.line = new Path2D());
            f.moveTo(pts[0], y1);
            for (let k = 0; k < cnt; k++) f.lineTo(pts[k * 2], pts[k * 2 + 1]);
            f.lineTo(pts[(cnt - 1) * 2], y1); f.closePath();
            for (let k = 0; k < cnt; k++) k ? l.lineTo(pts[k * 2], pts[k * 2 + 1]) : l.moveTo(pts[0], pts[1]);
          }
        }
        if (AG.fill) {
          ctx.translate(-frac * step, 0);
          ctx.fillStyle = 'rgba(255,255,255,0.06)'; ctx.fill(AG.fill);
          ctx.strokeStyle = '#e0e0e0'; ctx.lineWidth = 1.25; ctx.lineJoin = 'round'; ctx.stroke(AG.line);
        }
      } else {
        // the window is still growing (first ~30 s after boot): the trace rescales every frame
        const pts = seriesPath(ctx, cnt, (k) => S.last(cnt - 1 - k), x0, y0, x1 - x0 - 1, y1 - y0, 0, 1, span + 1, frac);
        strokePts(ctx, pts, '#e0e0e0', 1.25, 'rgba(255,255,255,0.06)', y1);
      }
      ctx.restore();
      // shared time crosshair: hovering this axis emits it; another panel's age is drawn here
      const step = (x1 - x0 - 1) / span; // px per 0.25 s sample
      if (CO.mx >= x0 && CO.mx <= x1 && CO.my >= y0 && CO.my <= y1) {
        CO.xh = ((x1 - 1 - CO.mx) / step) * 0.25;
        ctx.fillStyle = 'rgba(244,244,244,0.5)'; ctx.fillRect(snap(CO.mx), y0, 1, y1 - y0);
        const k = clamp(Math.round(cnt - 1 - (x1 - 1 - CO.mx) / step + frac), 0, cnt - 1);
        ctx.font = font(9.5, 700); ctx.fillStyle = '#f4f4f4'; ctx.textAlign = CO.mx > x1 - 80 ? 'right' : 'left';
        ctx.fillText(`${Math.round(S.last(cnt - 1 - k) * 100)}%  −${CO.xh.toFixed(1)}s`, CO.mx + (CO.mx > x1 - 80 ? -6 : 6), y0 + 10);
      }
      const xa = xhAge('cores');
      if (xa != null && xa <= span * 0.25) xhLine(ctx, x1 - 1 - (xa / 0.25) * step, y0, y1);
    }

    // hovered core: outline its meter and replace the cluster labels with a readout
    if (hov >= 0) {
      const c = cores[hov], x = XS[hov];
      ctx.strokeStyle = 'rgba(236,236,236,0.6)'; ctx.lineWidth = 1;
      ctx.strokeRect(x - 2.5, barBot - barH - 2.5, bw + 5, barH + 5);
      const lab = `${c.kind}${c.kind === 'E' ? hov + 1 : hov - nE + 1}  ${Math.round(c.load * 100)}%  ${c.freq.toFixed(2)} GHz  pk ${Math.round(CO.peak[hov] * 100)}%`;
      ctx.clearRect(bx0 - 2, brY - 3, W - bx0 + 2, labH - (brY - barBot) + (ex ? 3 : 5));
      ctx.fillStyle = '#e8e8e8'; ctx.fillRect(x, brY, bw, 1);
      ctx.font = font(ex ? 10 : 7, 700); ctx.fillStyle = '#f4f4f4'; ctx.textAlign = 'left';
      ctx.fillText(lab, bx0, brY + (ex ? 13 : 8));
    }

    /* ---------- core x time heatmap */
    if (heatH >= 6) {
      const N = 64, cw = (W - LG) / N;
      const gx = cw >= 3.2 ? 1 : dpr >= 2 && cw >= 1.8 ? 0.5 : 0, gy = rh >= 3 ? 1 : dpr >= 2 && rh >= 1.8 ? 0.5 : 0;
      const pal = CO.pal;
      // history tiles change only on sim ticks: render them once per tick into an
      // offscreen canvas, then blit with a device-pixel-snapped scroll offset
      const Wh = W - LG, ow = Math.max(1, Math.round(Wh * dpr)), oh = Math.max(1, Math.round(heatH * dpr));
      if (!CO.heat) { CO.heat = document.createElement('canvas'); CO.hctx = CO.heat.getContext('2d'); }
      const HS = CO.hs;
      if (CO.heatSig !== 'ok' || HS.tick !== CO.tick || HS.ow !== ow || HS.oh !== oh || HS.n !== n || HS.ex !== ex || HS.hi !== cores[0].hist.i) {
        CO.heatSig = 'ok'; HS.tick = CO.tick; HS.ow = ow; HS.oh = oh; HS.n = n; HS.ex = ex; HS.hi = cores[0].hist.i;
        const off = CO.heat, o = CO.hctx;
        if (off.width !== ow || off.height !== oh) { off.width = ow; off.height = oh; }
        o.setTransform(dpr, 0, 0, dpr, 0, 0);
        o.clearRect(0, 0, Wh, heatH);
        // (per tick: 64 tiles × cores, so the snapping / ring reads are inlined, nothing boxed per tile)
        for (let i = 0; i < n; i++) {
          const y0 = i * rh + (cores[i].kind === 'P' && nE ? grpGap : 0);
          const ys = Math.round(y0 * dpr) / dpr, hh = Math.max(1 / dpr, Math.round((y0 + rh) * dpr) / dpr - ys - gy);
          const h = cores[i].hist, ha = h.a, hi0 = h.i, hn = h.n;
          for (let k = 0; k < N; k++) {
            const xL = Wh - (N - k) * cw;
            const xs = Math.round(xL * dpr) / dpr, xe = Math.round((xL + cw) * dpr) / dpr - gx;
            if (xe < -cw) continue;
            const v = ha ? ha[(hi0 + k) % hn] : h.get(k); // PL.Series ring read (get(k)), inlined
            o.fillStyle = pal[((v < 0 ? 0 : v > 1 ? 1 : v) * 63 + 0.5) | 0];
            o.fillRect(xs, ys, Math.max(1 / dpr, xe - xs), hh);
          }
        }
      }
      ctx.save();
      ctx.beginPath(); ctx.rect(LG, heatY, W - LG, heatH); ctx.clip();
      const shift = Math.round(frac * cw * dpr) / dpr;
      ctx.drawImage(CO.heat, 0, 0, ow, oh, LG - shift, heatY, ow / dpr, oh / dpr);
      const xr = W - shift;
      if (W - xr > 0.4) {
        const xs = Math.round(xr * dpr) / dpr;
        for (let i = 0; i < n; i++) {
          const y0 = heatY + i * rh + (cores[i].kind === 'P' && nE ? grpGap : 0);
          const ys = Math.round(y0 * dpr) / dpr, hh = Math.max(1 / dpr, Math.round((y0 + rh) * dpr) / dpr - ys - gy);
          const v = cores[i].load;
          ctx.fillStyle = pal[((v < 0 ? 0 : v > 1 ? 1 : v) * 63 + 0.5) | 0];
          ctx.fillRect(xs, ys, W - xs, hh);
        }
      }
      ctx.restore();
      if (hov >= 0) {
        const y0 = snap(rowY(hov)) - 1.5, hh = Math.max(2, snap(rh)) + 2;
        ctx.strokeStyle = 'rgba(236,236,236,0.7)'; ctx.lineWidth = 1;
        ctx.strokeRect(snap(LG) - 1.5, y0, W - LG + 1, hh);
      }
      // shared time crosshair (one column = one 0.25 s tick)
      if (CO.mx >= LG && CO.my >= heatY && CO.my <= heatY + heatH) CO.xh = ((W - CO.mx) / cw) * 0.25;
      {
        const xa = xhAge('cores');
        if (xa != null && xa <= N * 0.25) xhLine(ctx, W - (xa / 0.25) * cw, heatY, heatY + heatH);
      }
      // gutter: cluster brackets (and per-core labels when there is room)
      ctx.font = font(ex ? 9 : 7, 500);
      ctx.textAlign = 'left';
      for (let gi = 0; gi < 2; gi++) {
        if (gi === 0 ? !nE : !nP) continue;
        const k = gi === 0 ? 'E' : 'P', a = gi === 0 ? 0 : nE, b = gi === 0 ? nE - 1 : n - 1;
        const y0 = heatY + a * rh + (k === 'P' && nE ? grpGap : 0), y1 = heatY + (b + 1) * rh + (k === 'P' && nE ? grpGap : 0) - 1;
        ctx.fillStyle = '#3a3a3a';
        ctx.fillRect(LG - 4, snap(y0), 1, Math.max(1, y1 - y0));
        if (ex && rh >= 9) {
          ctx.fillStyle = k === 'P' ? C.dim : C.faint;
          for (let i = a; i <= b; i++) ctx.fillText(coreLab(k, i - a + 1), 0, heatY + i * rh + (k === 'P' && nE ? grpGap : 0) + rh / 2 + 3);
        } else if (y1 - y0 >= 7) {
          ctx.fillStyle = k === 'P' ? C.dim : C.faint;
          ctx.fillText(k, 0, (y0 + y1) / 2 + 2.5);
        }
      }
      if (ex) {
        ctx.font = font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = 'left';
        ctx.fillText('PER-CORE HISTORY · 16 s', 0, heatY - 12);
        ctx.font = font(9, 400); ctx.textAlign = 'center';
        for (let s = 0; s <= 16; s += 4) { const x = xr - s * 4 * cw; if (x < LG + 8) continue; ctx.fillStyle = '#2e2e2e'; ctx.fillRect(snap(x), heatY + heatH + 2, 1, 4); ctx.fillStyle = C.faint; ctx.fillText(agoLab(s), clamp(x, LG + 12, W - 12), heatY + heatH + 15); }
        // legend ramp
        const lx = W - 150, ly = heatY - 19;
        for (let i = 0; i < 64; i++) { ctx.fillStyle = pal[i]; ctx.fillRect(lx + 30 + i * 1.5, ly, 1.6, 6); }
        ctx.fillStyle = C.faint; ctx.textAlign = 'right'; ctx.fillText('0%', lx + 26, ly + 6); ctx.textAlign = 'left'; ctx.fillText('100%', lx + 30 + 98, ly + 6);
      }
    }
  }

  PL.panel('cores', {
    // scrolls with time: redrawn every display frame (cached paths + strings keep frame() ≈ 0.1 ms), so it
    // moves sub-pixel smoothly next to the 60 fps stage instead of in 2-frame steps
    fps: 60,
    init(api) {
      injectCSS();
      CO.api = api;
      CO.cv = PL.panelCanvas(api.body);
      CO.mx = CO.my = -1;
      const cvs = CO.cv.canvas;
      cvs.addEventListener('mousemove', (e) => { const r = cvs.getBoundingClientRect(); CO.mx = e.clientX - r.left; CO.my = e.clientY - r.top; });
      cvs.addEventListener('mouseleave', () => { CO.mx = CO.my = -1; });
      CO.peak = new Float32Array(sim.cores.length);
      for (let i = 0; i < sim.cores.length; i++) CO.peak[i] = sim.cores[i].load;
      CO.pal = heatPalette();
      backfillHist();
      CO.tick = sim.tick; CO.pushT = sim.t;
      coresText(api);
    },
    frame(dt, t, api) {
      const tr = now(), rdt = Math.min(0.1, Math.max(0, tr - (CO.last || tr)));
      CO.last = tr;
      let txt = false;
      if (sim.tick !== CO.tick) { CO.tick = sim.tick; CO.pushT = sim.t; pushHist(); updLoad(); txt = true; }
      const cores = sim.cores;
      for (let i = 0; i < cores.length; i++) CO.peak[i] = Math.max(cores[i].load, CO.peak[i] - rdt * (PL.time.paused ? 0 : 0.11));
      coresDraw(api);
      if (txt) coresText(api); // DOM writes after the canvas work, so ctx.font never forces a style pass
      xhEmit('cores', CO.xh);
    },
    expand() { CO.segN = 0; },
  });

  /* ================================================================ MEMORY */
  const ME = { marks: [], tick: -1, pushT: 0, pat: null, patDpr: 0 };
  const LAYERS = [
    { k: 'wired', lab: 'wired', fill: 'rgba(255,255,255,0.15)', edge: '#767676' },
    { k: 'app', lab: 'app', fill: 'rgba(236,236,236,0.3)', edge: '#ededed' },
    { k: 'compressed', lab: 'compr', pat: 'hatch', edge: '#bcbcbc' },
    { k: 'cached', lab: 'cached', pat: 'dots', edge: '#5c5c5c' },
  ];

  function memPatterns(ctx, dpr) {
    if (ME.pat && ME.patDpr === dpr) return ME.pat;
    const mk = (s, draw) => {
      const c = document.createElement('canvas');
      c.width = c.height = Math.round(s * dpr);
      const g = c.getContext('2d');
      g.scale(dpr, dpr);
      draw(g, s);
      const p = ctx.createPattern(c, 'repeat');
      if (p.setTransform && window.DOMMatrix) p.setTransform(new DOMMatrix().scale(1 / dpr));
      return p;
    };
    ME.pat = {
      hatch: mk(4, (g, s) => { g.fillStyle = 'rgba(30,30,30,0.9)'; g.fillRect(0, 0, s, s); g.fillStyle = 'rgba(196,196,196,0.8)'; for (let i = 0; i < s; i++) g.fillRect(i, s - 1 - i, 1, 1); }),
      dots: mk(3, (g) => { g.fillStyle = 'rgba(150,150,150,0.55)'; g.fillRect(1, 1, 1, 1); }),
    };
    ME.patDpr = dpr;
    return ME.pat;
  }
  function swatch(ctx, x, y, w, h, L, pat) {
    if (L.pat) { ctx.fillStyle = pat[L.pat]; ctx.fillRect(x, y, w, h); ctx.fillStyle = L.edge; ctx.fillRect(x, y, w, 1); }
    else { ctx.fillStyle = L.fill; ctx.fillRect(x, y, w, h); ctx.fillStyle = L.edge; ctx.fillRect(x, y, w, 1); }
  }
  function gauge(ctx, x, y, w, h, v, segW, gap, snap) {
    const dpr = ME.cv ? ME.cv.dpr : 1;
    const n = Math.max(4, Math.floor((w + gap) / (segW + gap)));
    const lit = v * n;
    for (let s = 0; s < n; s++) {
      const pos = (s + 0.5) / n, col = pos < 0.5 ? PL.C.green : pos < 0.75 ? PL.C.amber : PL.C.pink; // zoneCol
      const xs = Math.round((x + s * (segW + gap)) * dpr) / dpr;                                       // snap
      let l = lit - s;
      l = l < 0 ? 0 : l > 1 ? 1 : l;
      // colour × alpha as one cached rgba() string (same paint as colour + globalAlpha, nothing boxed per segment)
      ctx.fillStyle = rgbq(col, l <= 0.02 ? 130 : Math.round((0.35 + 0.65 * l) * 1000));
      ctx.fillRect(xs, y, segW, h);
    }
    // zone thresholds
    ctx.fillStyle = '#4c4c4c';
    for (let ti = 0; ti < 2; ti++) { const th = ti ? 0.75 : 0.5; const tx = snap(x + th * n * (segW + gap) - gap / 2 - 0.5); ctx.fillRect(tx, y - 2, 1, 1); ctx.fillRect(tx, y + h + 1, 1, 1); }
  }

  /** gc events fired during the sim warm-up are muted, so recover their marks from the recorded
   *  history: a reclaim is the only thing that drops `cached` by more than ~0.16 GB in one tick. */
  function backfillGc() {
    const c = sim.series.memParts.cached, N = c.n, cnt = Math.min(c.count, N);
    for (let k = N - cnt + 1; k < N; k++) {
      const drop = c.get(k - 1) - c.get(k);
      if (drop > 0.3) ME.marks.push({ tick: sim.tick - 1 - (N - 1 - k), freed: drop, est: true });
    }
  }

  function memText(api) {
    const m = sim.mem;
    const used = m.app + m.wired + m.compressed;
    const pz = V(Math.round(m.pressure * 100) + '%', zoneCls(m.pressure));
    // "used" is a size, pressure a separate (sim) ratio: keep the two visibly apart
    fitMeta(api, [`${V(used.toFixed(1))} / ${m.total} GB${SEP}${K('pressure')} ${pz}`, `${V(used.toFixed(1))} / ${m.total} GB${SEP}${pz}`, `${V(used.toFixed(1))} GB${SEP}${pz}`, pz]);
    const last = ME.marks[ME.marks.length - 1];
    const gcs = `${K('gc')} ${V('×' + m.gcCount)}${last ? ` ${V('−' + last.freed.toFixed(1) + ' GB', 'g')}` : ''}`;
    const swc = swapHot() ? 'a' : '';
    fitFoot(api, [
      `${K('free')} ${V(m.free.toFixed(1) + ' GB')}${SEP}${K('swap')} ${V(m.swap.toFixed(2), swc)} / ${m.swapTotal} GB${SEP}${gcs}`,
      `${K('free')} ${V(m.free.toFixed(1) + ' GB')}${SEP}${K('swap')} ${V(m.swap.toFixed(1), swc)} / ${m.swapTotal} GB${SEP}${K('gc')} ${V('×' + m.gcCount)}`,
      `${K('free')} ${V(m.free.toFixed(1) + ' GB')}${SEP}${K('swap')} ${V(m.swap.toFixed(1), swc)}${SEP}${K('gc')} ${V('×' + m.gcCount)}`,
      `${K('free')} ${V(m.free.toFixed(1) + ' GB')}${SEP}${K('gc')} ${V('×' + m.gcCount)}`,
    ]);
  }
  /** swap ≥ 75 % full is a warning (amber) */
  const swapHot = () => sim.mem.swap / (sim.mem.swapTotal || 1) >= 0.75;

  /* The stacked area changes only on the 4 Hz sim tick and otherwise scrolls. Once the 30 s window is full,
     each layer is built once per tick into Path2D at scroll offset 0 — the live point (always equal to the
     newest sample: the sim records memParts when it updates sim.mem) moved one sample past the right edge —
     and drawn translated by the sub-tick offset under the same clip. The pattern layers get the opposite
     offset on their pattern matrix so the hatch / dots stay put on screen, exactly as when the polygons were
     re-traced every frame. While the window is still growing (first ~13 s after boot) it rescales every
     frame and is traced directly. Text and its widths are cached per value. */
  const MEM_N = 122;
  const MXS = new Float64Array(MEM_N), MB = [0, 1, 2, 3, 4].map(() => new Float64Array(MEM_N));
  const MC = { tick: -1, i: -1, cnt: 0, cx1: NaN, cy1: NaN, ch: NaN, sx: NaN, total: NaN, fill: [null, null, null, null], line: [null, null, null, null] };
  const PM = window.DOMMatrix ? new DOMMatrix() : null; // pattern matrix, reused
  const PM2 = { a: 1, b: 0, c: 0, d: 1, e: 0, f: 0 };    // growing-window index -> x matrix (DOMMatrix2DInit), reused
  const MG = { tick: -1, i: -1, cnt: 0, cy1: NaN, ch: NaN, total: NaN, fill: [null, null, null, null], line: [null, null, null, null] };
  const MHV = { wired: 0, app: 0, compressed: 0, cached: 0, age: 0 }; // hovered sample, reused
  const QG = [0.25, 0.5, 0.75], QG5 = [0, 0.25, 0.5, 0.75, 1], TH2 = [0.5, 0.75];
  const _pct = [];
  const pctLab = (v) => { const q = Math.round(v * 100); return q >= 0 && q <= 1000 ? _pct[q] || (_pct[q] = q + '%') : q + '%'; };
  /** layer boundaries of sample j (recorded k = k0 + j, or the live point j === cnt) into MB[*][j]; x into MXS[j] */
  function memPoint(j, cnt, k0, N, x, cy1, ch, total, m, parts) {
    const k = k0 + j, live = j === cnt;
    const wd = live ? m.wired : parts.wired.get(k), ap = live ? m.app : parts.app.get(k), cp = live ? m.compressed : parts.compressed.get(k), cc = live ? m.cached : parts.cached.get(k);
    MXS[j] = x;
    MB[0][j] = cy1; MB[1][j] = cy1 - (wd / total) * ch; MB[2][j] = cy1 - ((wd + ap) / total) * ch;
    MB[3][j] = cy1 - ((wd + ap + cp) / total) * ch; MB[4][j] = cy1 - ((wd + ap + cp + cc) / total) * ch;
  }
  /** one layer's band polygon + top edge from MXS / MB (M points) into a path-like target */
  function memLayer(fp, sp, li, M) {
    const lo = MB[li], hi = MB[li + 1];
    fp.moveTo(MXS[0], hi[0]);
    for (let k = 1; k < M; k++) fp.lineTo(MXS[k], hi[k]);
    for (let k = M - 1; k >= 0; k--) fp.lineTo(MXS[k], lo[k]);
    fp.closePath();
    for (let k = 0; k < M; k++) k ? sp.lineTo(MXS[k], hi[k]) : sp.moveTo(MXS[k], hi[k]);
  }
  function memDraw(api) {
    const cv = ME.cv, ctx = cv.ctx, W = cv.w, H = cv.h, dpr = cv.dpr, ex = api.expanded;
    const snap = snapper(dpr), C = PL.C;
    ME.xh = null;
    ctx.clearRect(0, 0, W, H);
    if (W < 40 || H < 24) return;
    const pat = memPatterns(ctx, dpr);
    const m = sim.mem, parts = sim.series.memParts;
    const used = m.app + m.wired + m.compressed, pr = m.pressure;
    const frac = clamp((sim.t - ME.pushT) / 0.25, 0, 1);
    let hv = null; // hovered sample (else live values)
    ctx.textBaseline = 'alphabetic';

    /* ---------- pressure row */
    const gTop = 0;
    if (!ex) {
      ctx.font = font(7, 500); ctx.fillStyle = C.dim; ctx.textAlign = 'left';
      ctx.fillText('PRESSURE', 0, gTop + 7);
      ctx.font = font(8, 700); ctx.fillStyle = zoneCol(pr); ctx.textAlign = 'right';
      ctx.fillText(pctLab(pr), W, gTop + 7.5);
      gauge(ctx, 44, gTop + 2, W - 44 - 26, 5, pr, 2, 1, snap);
    }

    /* ---------- layout */
    const top = ex ? 26 : 15;
    const NW = ex ? Math.round(clamp(W * 0.3, 250, 400)) : Math.round(clamp(W * 0.4, 84, 140));
    const cx0 = ex ? 40 : 0, cx1 = W - NW - (ex ? 36 : 9), cy0 = top + (ex ? 10 : 1), cy1 = H - (ex ? 22 : 1);
    const cw = cx1 - cx0, ch = cy1 - cy0;

    /* ---------- stacked area chart */
    if (cw > 20 && ch > 8) {
      const N = parts.app.n, total = m.total;
      // recorded samples only (not the ring's constructor fill); the time window grows with them
      // (min 10 s, max the 30 s ring) so the chart is full from boot and scrolls continuously
      const cnt = Math.max(2, Math.min(parts.app.count, N)), k0 = N - cnt;
      const span = clamp(cnt - 1 + frac, Math.min(39, cnt - 1 + frac), N - 1), sx = cw / span;
      ME.span = span;
      // grid
      for (let gi = 0; gi < 3; gi++) dotted(ctx, cx0, cx1, snap(cy1 - ((QG[gi] * total) / total) * ch), '#202020', 1, 3);
      ctx.fillStyle = '#2a2a2a'; ctx.fillRect(cx0, snap(cy0), cw, 1);
      ctx.fillStyle = '#333'; ctx.fillRect(cx0, snap(cy1), cw, 1);
      if (ex) {
        ctx.font = font(9, 400); ctx.textAlign = 'right'; ctx.fillStyle = C.faint;
        if (ME.axT !== total) { ME.axT = total; ME.axL = QG5.map((g) => Math.round(g * total) + (g === 1 ? ' GB' : '')); }
        for (let gi = 0; gi < 5; gi++) ctx.fillText(ME.axL[gi], cx0 - 6, snap(cy1 - ((QG5[gi] * total) / total) * ch) + 3);
        ctx.textAlign = 'center';
        for (let s = 0; s * 4 <= span; s += 5) { const x = cx1 - s * 4 * sx; if (s && x < cx0 + 20) break; ctx.fillStyle = '#2e2e2e'; ctx.fillRect(snap(x) - (s ? 0 : 1), cy1 + 2, 1, 4); ctx.fillStyle = C.faint; ctx.fillText(agoLab(s), clamp(x, cx0 + 12, cx1 - 12), cy1 + 16); }
      }
      const M = cnt + 1;
      const steady = cnt === N; // window full: between ticks the chart only translates
      ctx.save();
      ctx.beginPath(); ctx.rect(cx0, cy0 - 1, cw, ch + 2); ctx.clip();
      if (steady) {
        if (MC.tick !== ME.tick || MC.i !== parts.app.i || MC.cnt !== cnt || MC.cx1 !== cx1 || MC.cy1 !== cy1 || MC.ch !== ch || MC.sx !== sx || MC.total !== total) {
          MC.tick = ME.tick; MC.i = parts.app.i; MC.cnt = cnt; MC.cx1 = cx1; MC.cy1 = cy1; MC.ch = ch; MC.sx = sx; MC.total = total;
          for (let j = 0; j < M; j++) memPoint(j, cnt, k0, N, j === cnt ? cx1 + sx : cx1 - (N - 1 - (k0 + j)) * sx, cy1, ch, total, m, parts);
          for (let li = 0; li < 4; li++) { const f = (MC.fill[li] = new Path2D()), l = (MC.line[li] = new Path2D()); memLayer(f, l, li, M); }
        }
        const d = frac * sx;
        ctx.save();
        ctx.translate(-d, 0);
        if (PM) { PM.a = PM.d = 1 / dpr; PM.e = d; pat.hatch.setTransform(PM); pat.dots.setTransform(PM); }
        for (let li = 0; li < 4; li++) {
          const L = LAYERS[li];
          ctx.fillStyle = L.pat ? pat[L.pat] : L.fill;
          ctx.fill(MC.fill[li]);
          ctx.strokeStyle = li === 2 ? '#f0f0f0' : L.edge; // top of "compressed" = memory used
          ctx.lineWidth = li === 2 ? 1.25 : 1;
          ctx.stroke(MC.line[li]);
        }
        if (PM) { PM.e = 0; pat.hatch.setTransform(PM); pat.dots.setTransform(PM); }
        ctx.restore();
      } else {
        // window still growing (first ~13 s after boot): the oldest sample stays on the left edge and the trace
        // rescales every frame (x = cx0 + j·sx). Built once per tick in sample-index space (x = j, the live
        // point one index past the newest sample) and mapped per frame with addPath(…, matrix): only the
        // geometry is scaled, never the stroke pen, and the patterns stay anchored to the canvas.
        MC.tick = -1;
        if (MG.tick !== ME.tick || MG.i !== parts.app.i || MG.cnt !== cnt || MG.cy1 !== cy1 || MG.ch !== ch || MG.total !== total) {
          MG.tick = ME.tick; MG.i = parts.app.i; MG.cnt = cnt; MG.cy1 = cy1; MG.ch = ch; MG.total = total;
          for (let j = 0; j < M; j++) memPoint(j, cnt, k0, N, j, cy1, ch, total, m, parts);
          for (let li = 0; li < 4; li++) { const f = (MG.fill[li] = new Path2D()), l = (MG.line[li] = new Path2D()); memLayer(f, l, li, M); }
        }
        PM2.a = sx; PM2.e = cx0;
        for (let li = 0; li < 4; li++) {
          const L = LAYERS[li];
          const f = new Path2D(), l = new Path2D();
          f.addPath(MG.fill[li], PM2); l.addPath(MG.line[li], PM2);
          ctx.fillStyle = L.pat ? pat[L.pat] : L.fill;
          ctx.fill(f);
          ctx.strokeStyle = li === 2 ? '#f0f0f0' : L.edge;
          ctx.lineWidth = li === 2 ? 1.25 : 1;
          ctx.stroke(l);
        }
        const x0s = cx1 - (N - 1 - k0 + frac) * sx;
        if (x0s > cx0 + 2) {
          ctx.fillStyle = '#2e2e2e';
          for (let y = cy0; y < cy1; y += 4) ctx.fillRect(snap(x0s), y, 1, 2);
        }
      }
      // gc reclaim marks
      let lastLab = -1e9;
      const newest = sim.tick - 1;
      const gf = font(ex ? 9.5 : 7, 500);
      for (let q = 0; q < ME.marks.length; q++) {
        const g = ME.marks[q];
        const age = newest - g.tick;
        if (age < -1 || age + frac > span) continue;
        const x = snap(cx1 - (age + frac) * sx);
        const a = 1 - (age / N) * 0.55;
        ctx.globalAlpha = a;
        ctx.fillStyle = C.green;
        for (let y = cy0; y < cy1; y += 3) ctx.fillRect(x, y, 1, 2);
        ctx.fillRect(x - 2, cy0, 5, 1);
        ctx.font = gf;
        if (g.lf !== gf) { g.lf = gf; g.gl = ex ? `gc −${g.freed.toFixed(1)} GB` : `−${g.freed.toFixed(1)} GB`; g.gw = ctx.measureText(g.gl).width; }
        const gl = g.gl, gw = g.gw;
        const flip = x + 3 + gw > cx1;
        const l0 = flip ? x - 3 - gw : x + 3;
        if (cw > 70 && l0 > lastLab + 6) { // never overlap the previous mark's label
          ctx.textAlign = 'left';
          ctx.fillText(gl, l0, cy0 + (ex ? 11 : 7));
          lastLab = l0 + gw;
        }
        ctx.globalAlpha = 1;
      }
      ctx.restore();
      // hover crosshair: inspect any recorded sample
      hv = null;
      if (ME.mx >= cx0 && ME.mx <= cx1 && ME.my >= cy0 - 4 && ME.my <= cy1 + 4) {
        let j = 0, best = 1e9;
        for (let q = 0; q < M; q++) { const xq = q === cnt ? cx1 : cx1 - (N - 1 - (k0 + q) + frac) * sx; const d = Math.abs(xq - ME.mx); if (d < best) { best = d; j = q; } }
        const xj = j === cnt ? cx1 : cx1 - (N - 1 - (k0 + j) + frac) * sx;
        memPoint(j, cnt, k0, N, xj, cy1, ch, total, m, parts);
        const live = j === cnt, k = k0 + j;
        hv = MHV;
        hv.wired = live ? m.wired : parts.wired.get(k); hv.app = live ? m.app : parts.app.get(k);
        hv.compressed = live ? m.compressed : parts.compressed.get(k); hv.cached = live ? m.cached : parts.cached.get(k);
        hv.age = live ? 0 : (N - 1 - k + frac) * 0.25;
        ME.xh = hv.age;
        const x = snap(xj);
        ctx.fillStyle = 'rgba(244,244,244,0.55)'; ctx.fillRect(x, cy0, 1, ch);
        ctx.fillStyle = '#f4f4f4';
        for (let li = 1; li <= 4; li++) ctx.fillRect(x - 1, snap(MB[li][j]) - 1, 3, 3);
        ctx.font = font(ex ? 9.5 : 7, 700);
        const tag = hv.age < 0.05 ? 'now' : `−${hv.age.toFixed(1)}s`;
        const tw = ctx.measureText(tag).width;
        const tx = clamp(x - tw / 2 - 2, cx0, cx1 - tw - 4);
        ctx.fillStyle = 'rgba(16,16,16,0.92)'; ctx.fillRect(tx, cy1 - (ex ? 14 : 10), tw + 4, ex ? 13 : 9);
        ctx.fillStyle = '#f4f4f4'; ctx.textAlign = 'left'; ctx.fillText(tag, tx + 2, cy1 - (ex ? 4 : 3));
      } else {
        const xa = xhAge('memory');
        if (xa != null && xa <= span * 0.25) xhLine(ctx, cx1 - (xa / 0.25) * sx, cy0, cy1);
      }
      // "used" value tag at the right edge
      if (cw > 90 && ch > 22 && !hv) {
        const y = clamp(cy1 - (used / total) * ch, cy0 + 8, cy1 - 2);
        const uf = font(ex ? 10 : 7, 700);
        ctx.font = uf;
        ctx.textAlign = 'right';
        const uq = Math.round(used * 10);
        if (ME.uq !== uq || ME.uf !== uf) { ME.uq = uq; ME.uf = uf; ME.us = used.toFixed(1) + ' GB'; ME.uw = ctx.measureText(ME.us).width; }
        const s = ME.us, tw = ME.uw;
        ctx.fillStyle = 'rgba(16,16,16,0.85)';
        ctx.fillRect(cx1 - tw - 5, y - (ex ? 10 : 7), tw + 4, ex ? 12 : 8);
        ctx.fillStyle = '#f4f4f4';
        ctx.fillText(s, cx1 - 2, y - 1);
      }
    }

    /* ---------- numbers / legend */
    const nx = W - NW;
    if (!ex) {
      // the rows' strings change with the 4 Hz values (or the hovered sample): rebuilt only then
      const R = memRows(hv, m, top, H, C);
      const rh = R.rh, list = R.list;
      let y = top + 1;
      for (let i = 0; i < list.length; i++) {
        const r = list[i];
        const by = Math.round(y + rh * 0.5 + 3);
        if (r.sum) { ctx.fillStyle = '#2a2a2a'; ctx.fillRect(nx, Math.round(y), NW, 1); }
        if (r.L) {
          swatch(ctx, nx, by - 6, 7, 6, r.L, pat);
          ctx.font = font(7.5, 400); ctx.fillStyle = C.dim; ctx.textAlign = 'left';
          ctx.fillText(r.L.lab, nx + 11, by);
          ctx.font = font(8, 500); ctx.fillStyle = C.fg2; ctx.textAlign = 'right';
          ctx.fillText(r.vs, W, by);
        } else {
          ctx.font = font(7.5, r.sum ? 500 : 400); ctx.fillStyle = r.sum ? C.fg2 : C.dim; ctx.textAlign = 'left';
          ctx.fillText(r.k, nx, by);
          ctx.font = font(8, r.sum ? 700 : 500); ctx.fillStyle = r.c || (r.sum ? '#f4f4f4' : C.fg2); ctx.textAlign = 'right';
          ctx.fillText(r.vs, W, by);
        }
        y += rh;
      }
      // leftover height (tall rails): biggest resident processes, cross-linked to the process table
      const room = H - y - 12;
      if (room >= 40) {
        ctx.fillStyle = '#2a2a2a'; ctx.fillRect(nx, Math.round(y + 4), NW, 1);
        ctx.font = font(7, 500); ctx.fillStyle = C.dim; ctx.textAlign = 'left';
        ctx.fillText('TOP RESIDENT', nx, Math.round(y + 14));
        y += 19;
        const k = Math.min(10, Math.floor((H - y) / 11));
        const top = topResident(k);
        const mx = top.length ? top[0].mem : 1;
        for (let i = 0; i < top.length; i++) {
          const p = top[i];
          const hot = p.pid === P.sel; // cross-link: the row pinned in the process table
          ctx.fillStyle = '#1a1a1a'; ctx.fillRect(nx, Math.round(y + 7), NW, 1);
          ctx.fillStyle = hot ? '#f4f4f4' : 'rgba(236,236,236,0.45)'; ctx.fillRect(nx, Math.round(y + 7), Math.max(1, NW * (p.mem / mx)), 1);
          ctx.font = font(7.5, hot ? 700 : 400); ctx.fillStyle = hot ? '#f4f4f4' : C.fg2; ctx.textAlign = 'left';
          ctx.fillText(TOPR.name[i], nx, Math.round(y + 5));
          ctx.fillStyle = C.dim; ctx.textAlign = 'right'; ctx.fillText(TOPR.mem[i], W, Math.round(y + 5));
          y += 11;
        }
      }
    } else {
      memExpandedSide(ctx, nx, NW, W, H, used, pr, pat, snap);
      // legend row over the chart
      ctx.font = font(9.5, 500); ctx.textAlign = 'left';
      let lx = cx0;
      ctx.fillStyle = C.dim; ctx.fillText('RESIDENT · 30 s', 0, 10);
      lx = cx0 + 110;
      const short = cx1 - lx < 470; // portrait: legend labels shorten, items that do not fit are dropped
      for (let i = 0; i < 4; i++) {
        const L = LAYERS[LEG_ORDER[i]];
        const lab = short ? L.lab : L.k, iw = 17 + ctx.measureText(lab).width;
        if (lx + iw > cx1) break;
        swatch(ctx, lx, 3, 12, 8, L, pat);
        ctx.fillStyle = C.fg2; ctx.fillText(lab, lx + 17, 10);
        lx += iw + (short ? 12 : 18);
      }
      const gl = short ? 'gc' : 'gc reclaim';
      if (lx + 6 + ctx.measureText(gl).width <= cx1) { ctx.fillStyle = C.green; ctx.fillRect(lx, 3, 1, 8); ctx.fillStyle = C.fg2; ctx.fillText(gl, lx + 6, 10); }
    }
  }
  const LEG_ORDER = [1, 0, 2, 3];
  /** deck number rows: rebuilt when the sim ticks, the hovered sample changes or the layout does */
  const MR = { tick: -1, hv: false, hvKey: NaN, top: NaN, H: NaN, swc: null, rh: 0, list: null };
  function memRows(hv, m, top, H, C) {
    const hvKey = hv ? Math.round(hv.age * 4) * 1e6 + Math.round((hv.app + hv.wired + hv.compressed) * 100) : NaN;
    const swc = swapHot() ? C.amber : null;
    if (MR.list && MR.tick === ME.tick && MR.hv === !!hv && (!hv || MR.hvKey === hvKey) && MR.top === top && MR.H === H && MR.swc === swc) return MR;
    MR.tick = ME.tick; MR.hv = !!hv; MR.hvKey = hvKey; MR.top = top; MR.H = H; MR.swc = swc;
    const src = hv || m;
    const u2 = src.app + src.wired + src.compressed;
    const rows = [
      { L: LAYERS[1], vs: src.app.toFixed(1) }, { L: LAYERS[0], vs: src.wired.toFixed(1) }, { L: LAYERS[2], vs: src.compressed.toFixed(1) }, { L: LAYERS[3], vs: src.cached.toFixed(1) },
      { sum: true, k: hv ? (hv.age < 0.05 ? 'used·now' : `@−${hv.age.toFixed(0)}s`) : 'used', vs: u2.toFixed(1) + '/' + m.total + ' GB' },
      { k: 'swap', vs: m.swap.toFixed(2) + '/' + m.swapTotal.toFixed(0) + ' GB', c: swc },
    ];
    const avail = H - top;
    const rh = clamp(avail / rows.length, 9, 12.5);
    const fit = Math.floor((avail + 1) / rh);
    let list = rows;
    if (fit < rows.length) list = rows.filter((r) => r.k !== 'swap');
    if (fit < list.length) list = list.filter((r) => r.L !== LAYERS[3]);
    if (fit < list.length) list = list.filter((r) => !r.sum);
    MR.rh = rh; MR.list = list;
    return MR;
  }
  /** biggest resident processes (+ their row strings), recomputed once per sim tick */
  const TOPR = { tick: -1, k: -1, list: [], name: [], mem: [], name26: [], pid: [] };
  function topResident(k) {
    if (TOPR.tick === sim.tick && TOPR.k === k) return TOPR.list;
    TOPR.tick = sim.tick; TOPR.k = k;
    TOPR.list = sim.procs.slice().sort((a, b) => b.mem - a.mem).slice(0, k);
    TOPR.name = TOPR.list.map((p) => (p.name.length > 14 ? p.name.slice(0, 13) + '…' : p.name));
    TOPR.name26 = TOPR.list.map((p) => p.name.slice(0, 26));
    TOPR.mem = TOPR.list.map((p) => fmtMem(p.mem));
    TOPR.pid = TOPR.list.map((p) => String(p.pid));
    return TOPR.list;
  }

  const MX = { tick: -1, total: NaN, sq: NaN, s: '', sw: 0, sf: '', tot: '', prs: '', swp: '', spanN: -1, spanL: '', tab: null, rq: NaN, rs: '' };
  const PH = { tick: -1, i: -1, x: NaN, w: NaN, y1: NaN, ph: NaN, sx: NaN, total: NaN, fill: null, line: null };
  function memExpandedSide(ctx, x, w, W, H, used, pr, pat, snap) {
    const m = sim.mem, C = PL.C, parts = sim.series.memParts;
    if (MX.tick !== ME.tick || MX.total !== m.total) {
      // every number on this side changes on the 4 Hz tick: format them there
      MX.tick = ME.tick; MX.total = m.total;
      MX.tot = `/ ${m.total} GB`;
      MX.prs = Math.round(pr * 100) + '%';
      MX.swp = `${m.swap.toFixed(2)} / ${m.swapTotal} GB`;
      MX.tab = [
        [LAYERS[1], 'app memory', m.app.toFixed(2) + ' GB'], [LAYERS[0], 'wired', m.wired.toFixed(2) + ' GB'], [LAYERS[2], 'compressed', m.compressed.toFixed(2) + ' GB'], [LAYERS[3], 'cached files', m.cached.toFixed(2) + ' GB'],
        [null, 'free', m.free.toFixed(2) + ' GB'], [null, 'compression', ''], [null, 'gc reclaims', String(m.gcCount)],
      ];
    }
    let y = 10;
    ctx.textAlign = 'left';
    ctx.font = font(9.5, 500); ctx.fillStyle = C.dim; ctx.fillText('MEMORY USED', x, y);
    y += 40;
    const bf = font(40, 700);
    ctx.font = bf; ctx.fillStyle = '#f4f4f4';
    const uq = Math.round(used * 10);
    if (MX.sq !== uq || MX.sf !== bf) { MX.sq = uq; MX.sf = bf; MX.s = used.toFixed(1); MX.sw = ctx.measureText(MX.s).width; }
    ctx.fillText(MX.s, x, y);
    const sw = MX.sw;
    ctx.font = font(13, 500); ctx.fillStyle = C.dim; ctx.fillText(MX.tot, x + sw + 8, y);
    y += 26;
    y = gaugeRow(ctx, x, y, w, W, 'PRESSURE', pr, MX.prs, true, false, snap, C);
    y = gaugeRow(ctx, x, y, w, W, 'SWAP', m.swap / m.swapTotal, MX.swp, false, swapHot(), snap, C);

    /* pressure history: the sim's own formula, recomputed from the recorded parts; the line takes the
       colour of the zone it is in (clipped per band), thresholds dotted. Cached + translated like the chart. */
    const ph = Math.round(clamp(H * 0.12, 46, 104));
    if (H - y > ph + 200) {
      const span = ME.span || 39, frac = clamp((sim.t - ME.pushT) / 0.25, 0, 1);
      const N = parts.app.n, cnt = Math.max(2, Math.min(parts.app.count, N));
      const spanN = Math.round(span / 4);
      if (MX.spanN !== spanN) { MX.spanN = spanN; MX.spanL = `PRESSURE · ${spanN} s`; }
      ctx.font = font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = 'left';
      ctx.fillText(MX.spanL, x, y);
      ctx.font = font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = 'right';
      if (w >= 330) ctx.fillText('(app + wired + compressed) / total', W, y);
      else if (w >= 200) ctx.fillText('(app+wired+compr) / total', W, y);
      y += 9;
      const y0 = y, y1 = y + ph;
      const zc0 = C.green, zc1 = C.amber, zc2 = C.pink;
      for (let zi = 0; zi < 3; zi++) { const a = ZA[zi], b = ZB[zi]; ctx.fillStyle = rgbStr(zi === 0 ? zc0 : zi === 1 ? zc1 : zc2, 0.035); ctx.fillRect(x, y1 - b * ph, w, (y1 - a * ph) - (y1 - b * ph)); }
      for (let ti = 0; ti < 2; ti++) dotted(ctx, x, x + w, snap(y1 - TH2[ti] * ph), '#3a3a3a', 1, 2);
      ctx.fillStyle = '#333'; ctx.fillRect(x, snap(y1), w, 1);
      const sx = w / span, steady = cnt === N;
      const prAt = (k) => clamp(((parts.app.get(k) + parts.wired.get(k) + parts.compressed.get(k)) / m.total) * 1.05);
      if (!steady || PH.tick !== ME.tick || PH.i !== parts.app.i || PH.x !== x || PH.w !== w || PH.y1 !== y1 || PH.ph !== ph || PH.sx !== sx || PH.total !== m.total) {
        // steady: points at scroll offset 0 with the live point one sample right; growing: as drawn this frame
        PH.tick = steady ? ME.tick : -1; PH.i = parts.app.i; PH.x = x; PH.w = w; PH.y1 = y1; PH.ph = ph; PH.sx = sx; PH.total = m.total;
        const f0 = steady ? 0 : frac, xl = steady ? x + w + sx : x + w;
        const fill = (PH.fill = new Path2D()), line = (PH.line = new Path2D());
        let x0p = 0;
        for (let j = 0; j < cnt; j++) {
          const k = N - cnt + j, px = x + w - (N - 1 - k + f0) * sx, py = y1 - prAt(k) * ph;
          if (j === 0) { x0p = px; fill.moveTo(px, y1); line.moveTo(px, py); } else line.lineTo(px, py);
          fill.lineTo(px, py);
        }
        fill.lineTo(xl, y1 - clamp(pr) * ph); line.lineTo(xl, y1 - clamp(pr) * ph);
        fill.lineTo(xl, y1); fill.closePath();
        PH.x0p = x0p;
      }
      const d = steady ? frac * sx : 0;
      ctx.save();
      ctx.beginPath(); ctx.rect(x, y0 - 2, w, ph + 3); ctx.clip();
      ctx.save(); ctx.translate(-d, 0);
      ctx.fillStyle = 'rgba(255,255,255,0.045)'; ctx.fill(PH.fill);
      ctx.restore();
      for (let zi = 0; zi < 3; zi++) {
        const a = ZA[zi], b = ZB[zi];
        ctx.save();
        ctx.beginPath(); ctx.rect(x, y1 - b * ph - (b === 1 ? 2 : 0), w, (y1 - a * ph) - (y1 - b * ph) + (b === 1 ? 2 : 0)); ctx.clip();
        ctx.translate(-d, 0);
        ctx.strokeStyle = zi === 0 ? zc0 : zi === 1 ? zc1 : zc2; ctx.lineWidth = 1.25; ctx.lineJoin = 'round'; ctx.stroke(PH.line);
        ctx.restore();
      }
      ctx.restore();
      ctx.fillStyle = zoneCol(pr); ctx.fillRect(x + w - 2, y1 - clamp(pr) * ph - 1.5, 3, 3);
      ctx.font = font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = 'left';
      ctx.fillText('75', x + 3, snap(y1 - 0.75 * ph) - 3); ctx.fillText('50', x + 3, snap(y1 - 0.5 * ph) - 3);
      y = y1 + 24;
    }

    const ratio = 2.1 + 0.6 * (0.5 + 0.5 * PL.noise1(sim.t * 0.05, 81));
    const rq = Math.round(ratio * 100);
    if (MX.rq !== rq) { MX.rq = rq; MX.rs = '×' + ratio.toFixed(2); }
    const tab = MX.tab;
    tab[5][2] = MX.rs;
    for (let i = 0; i < tab.length; i++) {
      const L = tab[i][0], k = tab[i][1], v = tab[i][2];
      if (L) swatch(ctx, x, y - 8, 10, 8, L, pat);
      ctx.font = font(10, 400); ctx.fillStyle = C.dim; ctx.textAlign = 'left'; ctx.fillText(k, x + (L ? 16 : 0), y);
      ctx.fillStyle = C.fg; ctx.textAlign = 'right'; ctx.fillText(v, W, y);
      y += 16;
    }
    y += 14;
    if (y < H - 40) {
      ctx.font = font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = 'left'; ctx.fillText('TOP RESIDENT', x, y);
      ctx.font = font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = 'right'; ctx.fillText('RES', W, y);
      y += 14;
      const k = clamp(Math.floor((H - y + 6) / 13), 0, 24);
      const top = topResident(k);
      const mx = top.length ? top[0].mem : 1;
      for (let i = 0; i < top.length; i++) {
        const p = top[i];
        const hot = p.pid === P.sel;
        ctx.fillStyle = hot ? '#262626' : '#1a1a1a'; ctx.fillRect(x, y - 7, w, 9);
        ctx.fillStyle = hot ? 'rgba(244,244,244,0.4)' : 'rgba(222,222,222,0.2)'; ctx.fillRect(x, y - 7, w * (p.mem / mx), 9);
        ctx.font = font(9.5, hot ? 700 : 400); ctx.fillStyle = hot ? '#f4f4f4' : C.fg2; ctx.textAlign = 'left'; ctx.fillText(TOPR.name26[i], x + 4, y);
        ctx.fillStyle = C.dim; ctx.textAlign = 'right'; ctx.fillText(TOPR.pid[i], W - 54, y);
        ctx.fillStyle = C.fg; ctx.textAlign = 'right'; ctx.fillText(TOPR.mem[i], W - 4, y);
        y += 13;
      }
    }
  }
  const ZA = [0, 0.5, 0.75], ZB = [0.5, 0.75, 1];
  /** label + value + gauge (zoned) or bar; returns the next y */
  function gaugeRow(ctx, x, y, w, W, lab, v, txt, zoned, warn, snap, C) {
    ctx.font = font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = 'left'; ctx.fillText(lab, x, y);
    ctx.font = font(10, 700); ctx.fillStyle = zoned ? zoneCol(v) : warn ? C.amber : C.fg; ctx.textAlign = 'right'; ctx.fillText(txt, W, y);
    y += 7;
    if (zoned) gauge(ctx, x, y, w, 8, v, 3, 1, snap);
    else { ctx.fillStyle = '#1b1b1b'; ctx.fillRect(x, y, w, 8); ctx.fillStyle = warn ? C.amber : '#bcbcbc'; ctx.fillRect(x, y, w * clamp(v), 8); }
    return y + 26;
  }

  PL.panel('memory', {
    // scrolls with time: redrawn every display frame (cached paths + strings keep frame() ≈ 0.1 ms), so it
    // moves sub-pixel smoothly next to the 60 fps stage instead of in 2-frame steps
    fps: 60,
    init(api) {
      injectCSS();
      ME.api = api;
      ME.cv = PL.panelCanvas(api.body);
      ME.mx = ME.my = -1;
      const cvs = ME.cv.canvas;
      cvs.addEventListener('mousemove', (e) => { const r = cvs.getBoundingClientRect(); ME.mx = e.clientX - r.left; ME.my = e.clientY - r.top; });
      cvs.addEventListener('mouseleave', () => { ME.mx = ME.my = -1; });
      ME.tick = sim.tick; ME.pushT = sim.t;
      backfillGc();
      PL.bus.on('gc', (d) => { ME.marks.push({ tick: sim.tick, freed: (d && d.freed) || 0 }); if (ME.marks.length > 24) ME.marks.shift(); });
      memText(api);
    },
    frame(dt, t, api) {
      let txt = false;
      if (sim.tick !== ME.tick) {
        ME.tick = sim.tick; ME.pushT = sim.t;
        const N = sim.series.memParts.app.n;
        ME.marks = ME.marks.filter((g) => sim.tick - 1 - g.tick <= N + 2);
        txt = true;
      }
      memDraw(api);
      if (txt) memText(api);
      xhEmit('memory', ME.xh);
    },
  });

  /* ================================================================ HOST (real telemetry) */
  const mq = (q) => { try { return window.matchMedia && window.matchMedia(q).matches; } catch (e) { return false; } };
  const PROBE = { lagSer: new PL.Series(120, 0), browser: '—', longOK: false, longN: 0, longMax: 0, lag: 0, lagMax: 0, gl: null, started: false };
  try {
    const b = navigator.userAgentData && navigator.userAgentData.brands;
    const real = b && b.find((x) => !/not.?a.?brand/i.test(x.brand) && x.brand !== 'Chromium');
    if (real) PROBE.browser = `${real.brand.replace('Google ', '')} ${real.version}`;
    else {
      const mm = navigator.userAgent.match(/(Firefox|Edg|Chrome|Version)\/(\d+)/);
      if (mm) PROBE.browser = (mm[1] === 'Version' ? 'Safari' : mm[1] === 'Edg' ? 'Edge' : mm[1]) + ' ' + mm[2];
    }
  } catch (e) { /* keep — */ }
  /** real, cheap runtime probes: long tasks (PerformanceObserver) + event-loop lag (500 ms timer lateness) */
  function startProbes() {
    if (PROBE.started) return;
    PROBE.started = true;
    try {
      if (window.PerformanceObserver && (PerformanceObserver.supportedEntryTypes || []).includes('longtask')) {
        new PerformanceObserver((list) => { for (const e of list.getEntries()) { PROBE.longN++; PROBE.longMax = Math.max(PROBE.longMax, e.duration); } }).observe({ type: 'longtask', buffered: true });
        PROBE.longOK = true;
      }
    } catch (e) { PROBE.longOK = false; }
    let exp = performance.now() + 500;
    setInterval(() => {
      const t = performance.now(), lag = Math.max(0, t - exp);
      PROBE.lag = PROBE.lag * 0.6 + lag * 0.4;
      PROBE.lagMax = Math.max(PROBE.lagMax * 0.98, lag);
      PROBE.lagSer.push(lag); // raw per-sample lateness (the readout shows the smoothed value)
      exp = t + 500;
    }, 500);
  }
  function glCaps() {
    if (PROBE.gl) return PROBE.gl;
    const st = PL.stage, gl = st && st.ready && st.gl;
    if (!gl) return null;
    try {
      const ver = String(gl.getParameter(gl.VERSION) || '').match(/WebGL\s*([\d.]+)/i);
      const sl = String(gl.getParameter(gl.SHADING_LANGUAGE_VERSION) || '').match(/([\d.]+)/);
      PROBE.gl = { ver: ver ? ver[1] : '?', sl: sl ? sl[1] : '?', tex: gl.getParameter(gl.MAX_TEXTURE_SIZE), samples: gl.getParameter(gl.MAX_SAMPLES), ext: (gl.getSupportedExtensions() || []).length, vary: gl.getParameter(gl.MAX_VARYING_VECTORS) };
    } catch (e) { PROBE.gl = { ver: '?', sl: '?', tex: 0, samples: 0, ext: 0, vary: 0 }; }
    return PROBE.gl;
  }
  function navTiming() {
    try {
      const n = performance.getEntriesByType('navigation')[0];
      if (n && n.loadEventEnd > 0) return { dcl: n.domContentLoadedEventEnd, load: n.loadEventEnd };
      const t = performance.timing;
      if (t && t.loadEventEnd > 0) return { dcl: t.domContentLoadedEventEnd - t.navigationStart, load: t.loadEventEnd - t.navigationStart };
    } catch (e) { /* — */ }
    return null;
  }
  function assets() {
    try {
      const r = performance.getEntriesByType('resource');
      let bytes = 0;
      for (const e of r) bytes += e.transferSize || e.encodedBodySize || 0;
      return { n: r.length, bytes };
    } catch (e) { return null; }
  }
  const dash = '—';
  /** "Apple, ANGLE Metal Renderer: Apple M4" -> "Apple M4 · Metal"; strips D3D noise on Windows */
  const cleanGpu = (s) => {
    if (!s) return s;
    const m = s.match(/ANGLE\s+([\w.]+)\s+Renderer:\s*(.+)$/i);
    if (m) return m[2].trim() + ' · ' + m[1];
    return s.replace(/\(0x[0-9a-f]+\)/gi, '').replace(/\b[vp]s_\d+_\d+\b/g, '').replace(/,\s*D3D\d+.*$/i, '').replace(/^([^,]+),\s*(?=\1)/, '').replace(/\s{2,}/g, ' ').trim();
  };
  const gamut = () => (mq('(color-gamut: rec2020)') ? 'rec2020' : mq('(color-gamut: p3)') ? 'P3' : 'sRGB');
  /* each v(h) returns [text, colorClass, shortText] — shortText is used when the column is narrow */
  const HITEMS = [
    { k: 'GPU', wide: true, v: (h) => [h.gpu ? cleanGpu(h.gpu) : dash, h.gpu ? '' : 'd'] },
    { k: 'CORES', v: (h) => [h.cores ? h.cores + ' logical' : dash, '', h.cores ? String(h.cores) : dash] },
    { k: 'DEV MEM', v: (h) => [h.deviceMemory ? (h.deviceMemory >= 8 ? '≥ 8 GB' : h.deviceMemory + ' GB') : dash] },
    { k: 'VIEWPORT', v: (h) => [h.viewportW ? `${h.viewportW}×${h.viewportH}` : dash] },
    { k: 'DPR', v: (h) => [h.dpr ? (+h.dpr).toFixed(2) + '×' : dash] },
    { k: 'LOOP LAG', v: () => [`${PROBE.lag.toFixed(1)} ms · max ${PROBE.lagMax.toFixed(0)}`, PROBE.lag > 50 ? 'p' : PROBE.lag > 12 ? 'a' : '', PROBE.lag.toFixed(1) + ' ms'] },
    { k: 'LONGTASK', v: () => (PROBE.longOK ? [`${PROBE.longN}${PROBE.longN ? ' · max ' + PROBE.longMax.toFixed(0) + ' ms' : ' · none'}`, PROBE.longN ? 'a' : 'g', String(PROBE.longN)] : ['unsupported', 'd', 'n/a']) },
    { k: 'STAGE', v: (h) => (h.stage ? [`${h.stage.w}×${h.stage.h} px`, '', `${h.stage.w}×${h.stage.h}`] : ['no WebGL2', 'p']) },
    { k: 'QUALITY', v: (h) => (h.stage ? [`${h.stage.quality} · ${(+h.stage.dpr || 1).toFixed(1)}× dpr`, '', h.stage.quality] : [dash, 'd']) },
    { k: 'HDR BUF', v: (h) => (h.stage ? (h.stage.hdr ? ['RGBA16F', 'g', 'fp16'] : ['RGBA8', 'a']) : [dash, 'd']) },
    { k: 'MSAA', v: (h) => (h.stage ? [h.stage.samples > 1 ? h.stage.samples + '× samples' : 'off', '', h.stage.samples > 1 ? h.stage.samples + '×' : 'off'] : [dash, 'd']) },
    { k: 'HEAP LIM', v: (h) => (h.heapLimit ? [PL.bytes(h.heapLimit, 1)] : [dash, 'd']) },
    { k: 'ERRORS', v: (h) => { const e = h.errors != null ? h.errors : PL.errors.length; return [e ? e + ' module' + (e > 1 ? 's' : '') : '0 · clean', e ? 'p' : 'g', String(e)]; } },
    { k: 'NETWORK', wide: true, v: (h) => [h.connType ? `${h.connType}${h.downlink != null ? ' · ' + h.downlink + ' Mb/s' : ''}${h.rtt != null ? ' · rtt ' + h.rtt + ' ms' : ''}` : 'connection info unavailable', h.connType ? '' : 'd'] },
    { k: 'ONLINE', v: (h) => (h.online == null ? [dash, 'd'] : h.online ? ['online', 'g'] : ['offline', 'p']) },
    { k: 'BATTERY', v: (h) => (h.battery ? [`${Math.round(h.battery.level * 100)}%${h.battery.charging ? ' · charging' : ''}`, h.battery.level < 0.2 && !h.battery.charging ? 'a' : h.battery.charging ? 'g' : '', `${Math.round(h.battery.level * 100)}%${h.battery.charging ? ' chg' : ''}`] : [dash, 'd']) },
    { k: 'SCREEN', v: (h) => [h.screenW ? `${h.screenW}×${h.screenH}` : dash] },
    { k: 'COLOR', v: (h) => [h.colorDepth ? `${h.colorDepth}-bit ${gamut()}` : dash, '', h.colorDepth ? `${h.colorDepth}b ${gamut()}` : dash] },
    { k: 'BOOT', v: () => { const n = navTiming(); return n ? [`DCL ${n.dcl.toFixed(0)} · load ${n.load.toFixed(0)} ms`, '', `${n.load.toFixed(0)} ms`] : [dash, 'd']; } },
    { k: 'ASSETS', v: () => { const a = assets(); return a ? [`${a.n} file${a.n === 1 ? '' : 's'}${a.bytes ? ' · ' + PL.bytes(a.bytes, 1) : ''}`, '', `${a.n} file${a.n === 1 ? '' : 's'}`] : [dash, 'd']; } },
    { k: 'WEBGL', v: () => { const g = glCaps(); return g ? [`${g.ver} · GLSL ES ${g.sl}`, '', g.ver] : [dash, 'd']; } },
    { k: 'MAX TEX', v: () => { const g = glCaps(); return g ? [`${g.tex} px · ${g.samples}× msaa`, '', String(g.tex)] : [dash, 'd']; } },
    { k: 'GL EXT', v: () => { const g = glCaps(); return g ? [`${g.ext} extensions`, '', String(g.ext)] : [dash, 'd']; } },
    { k: 'FONT', v: () => { let ok = false; try { ok = document.fonts && document.fonts.check('10px "JetBrains Mono"'); } catch (e) { ok = false; } return ok ? ['JetBrains Mono', '', 'JetBrains'] : ['fallback mono', 'a', 'fallback']; } },
    { k: 'TIMEZONE', v: (h) => [h.tz || dash, '', h.tz ? h.tz.split('/').pop().replace(/_/g, ' ') : dash] },
    { k: 'LANGUAGE', v: (h) => [h.lang || dash] },
    { k: 'PLATFORM', v: (h) => [h.platform || dash] },
    { k: 'BROWSER', v: () => [PROBE.browser, '', PROBE.browser.split(' ')[0]] },
    { k: 'UPTIME', v: () => [PL.hhmmss(uptime())] }, // same clock as the header UPTIME
    { k: 'INPUT', v: () => [`${mq('(pointer: fine)') ? 'fine' : mq('(pointer: coarse)') ? 'coarse' : 'none'} · ${navigator.maxTouchPoints || 0} touch`, '', mq('(pointer: fine)') ? 'fine' : 'coarse'] },
    { k: 'MOTION', v: () => [mq('(prefers-reduced-motion: reduce)') ? 'reduced' : 'full'] },
    { k: 'HDR DISP', v: () => (mq('(dynamic-range: high)') ? ['high dynamic range', 'g', 'HDR'] : ['standard range', '', 'SDR']) },
  ];
  const HO = { page: 0, pages: [[]], pageT0: 0, hover: false, els: [], rows: 1, cols: 2, needLayout: true, pulse: 0, lastUp: -1, errSig: '' };

  function hostLayout(api) {
    const ex = api.expanded;
    const H = api.body.clientHeight, W = api.body.clientWidth;
    HO.rowH = ex ? 26 : 10;
    HO.cols = ex ? (W >= 1000 ? 4 : W >= 560 ? 3 : 2) : W >= 180 ? 2 : 1; // narrower: fewer columns beat truncated values
    HO.mH = ex ? Math.round(clamp(H * 0.4, 140, 420)) : H >= 220 ? 46 : H >= 130 ? 34 : 26;
    if (ex) {
      hostErrors(api); // fill the error block first so its height is real
      // tall expanded panels: give the meters whatever the key/value grid (at 36 px rows) leaves over
      let rows = 0, c = 0;
      for (const it of HITEMS) { if (it.wide && HO.cols > 1) { if (c) { rows++; c = 0; } rows++; } else if (++c >= HO.cols) { c = 0; rows++; } }
      if (c) rows++;
      const spare = H - HO.mH - 6 - (HO.errEl.offsetHeight + 10) - 9 - rows * 36;
      if (spare > 0) HO.mH = Math.round(Math.min(HO.mH + spare, H * 0.55));
    }
    // short rail (e.g. 1366×768): fewer than two key/value rows would fit, so the grid would page 1/17
    // through one clipped row. Give the whole body to the three live meters instead (all probes on expand).
    HO.gridOff = !ex && H - HO.mH - 6 < 20;
    if (HO.gridOff) HO.mH = H;
    HO.grid.style.display = HO.gridOff ? 'none' : '';
    HO.mwrap.style.marginBottom = HO.gridOff ? '0' : '';
    HO.mwrap.style.height = HO.mH + 'px';
    HO.mcv.dirty = true;
    if (HO.gridOff) {
      HO.pages = [[]]; HO.page = 0; HO.needLayout = false;
      hostPage(false);
      fitMeta(api, ['<span class="sx-dot"></span><span class="sx-v">real</span> · 2 Hz', '<span class="sx-dot"></span><span class="sx-v">real</span>', '<span class="sx-dot"></span>']);
      HO.dot = api.meta.querySelector('.sx-dot');
      return;
    }
    const colW = (W - (HO.cols - 1) * (ex ? 28 : 12)) / HO.cols;
    const cw = ex ? 11 * 0.6 : 8.5 * 0.6;
    HO.vch = Math.max(4, Math.floor((colW - 8.6 * cw - 2) / cw));
    HO.grid.style.setProperty('--hc', HO.cols);
    HO.grid.style.setProperty('--hr', HO.rowH + 'px');
    const kvH = HO.grid.clientHeight - (ex ? 9 : 0);
    // rows needed for a single page; if it fits, spread rows to use the height (no paging)
    let need = 0, c0 = 0;
    for (const it of HITEMS) {
      if (it.wide && HO.cols > 1) { if (c0) { need++; c0 = 0; } need++; }
      else if (++c0 >= HO.cols) { c0 = 0; need++; }
    }
    if (c0) need++;
    if (!ex && need * 10 <= kvH) { HO.rowH = Math.min(14, Math.floor(kvH / need)); HO.grid.style.setProperty('--hr', HO.rowH + 'px'); }
    if (ex && need * 22 <= kvH) { HO.rowH = Math.min(36, Math.floor(kvH / need)); HO.grid.style.setProperty('--hr', HO.rowH + 'px'); }
    HO.rows = Math.max(1, Math.floor((kvH + 1) / HO.rowH));
    // paginate (wide items take a full row)
    const pages = [];
    let cur = [], row = 0, col = 0;
    const R = HO.rows, Cn = HO.cols;
    for (let i = 0; i < HITEMS.length; i++) {
      const it = HITEMS[i];
      if (it.wide && Cn > 1) {
        if (col > 0) { row++; col = 0; }
        if (row >= R) { pages.push(cur); cur = []; row = 0; }
        cur.push({ i, row, col: 0, wide: true });
        row++;
      } else {
        if (row >= R) { pages.push(cur); cur = []; row = 0; col = 0; }
        cur.push({ i, row, col, wide: false });
        if (++col >= Cn) { col = 0; row++; }
      }
    }
    if (cur.length) pages.push(cur);
    HO.pages = pages;
    HO.page = Math.min(HO.page, pages.length - 1);
    HO.needLayout = false;
    hostPage(false);
    fitMeta(api, ['<span class="sx-dot"></span><span class="sx-v">real</span> · 2 Hz', '<span class="sx-dot"></span><span class="sx-v">real</span>', '<span class="sx-dot"></span>']);
    HO.dot = api.meta.querySelector('.sx-dot');
  }
  function hostPage(type) {
    const pg = HO.pages[HO.page] || [];
    while (HO.els.length < pg.length) {
      const el = PL.el('div', 'hx-i', HO.grid);
      const k = PL.el('span', 'k', el), v = PL.el('span', 'v', el);
      HO.els.push({ el, k, v, cls: '' });
    }
    HO.els.forEach((E, j) => {
      const it = pg[j];
      if (!it) { E.el.style.display = 'none'; E.item = -1; return; }
      E.el.style.display = '';
      E.el.style.gridRow = String(it.row + 1);
      E.el.style.gridColumn = it.wide ? '1 / -1' : String(it.col + 1);
      E.item = it.i;
      setText(E.k, HITEMS[it.i].k);
    });
    HO.pageT0 = type ? now() : -10;
  }
  function hostValues() {
    const h = sim.host || {}, t = now();
    for (let j = 0; j < HO.els.length; j++) {
      const E = HO.els[j];
      if (E.item < 0) continue;
      const it = HITEMS[E.item];
      let r = E.r;
      if (!r || E.rItem !== E.item || t - (E.rT || 0) > 0.25) {
        try { r = it.v(h); } catch (e) { r = [dash, 'd']; }
        E.r = r; E.rItem = E.item; E.rT = t;
        // strings derived from the probe result are built when it is re-read (4 Hz), not every frame
        E.full = String(r[0] == null ? dash : r[0]);
        E.short = r[2] ? String(r[2]) : '';
        E.clsN = 'v' + (r[1] ? ' ' + r[1] : '');
      }
      let full = E.full;
      if (E.short && !it.wide && full.length > HO.vch) full = E.short;
      const u = clamp((t - HO.pageT0 - j * 0.035) / 0.3);
      const txt = u >= 1 ? full : full.slice(0, Math.ceil(full.length * u)) + (u > 0 ? '▌' : '');
      setText(E.v, txt);
      const cls = E.clsN;
      if (cls !== E.cls) { E.cls = cls; E.v.className = cls; }
      if (it.k === 'GPU' && E.el.title !== full) E.el.title = full;
    }
  }
  function hostMeters(api) {
    const cv = HO.mcv, ctx = cv.ctx, W = cv.w, H = cv.h, ex = api.expanded, C = PL.C, h = sim.host || {}, S = sim.series;
    const snap = snapper(cv.dpr);
    ctx.clearRect(0, 0, W, H);
    if (W < 60) return;
    const heapOK = h.heapUsed != null;
    const fps = h.fps != null ? h.fps : PL.time.fps, ms = h.frameMs != null ? h.frameMs : PL.time.frameMs;
    const meters = [
      { lab: 'FPS', val: fps.toFixed(0), unit: 'fps', ser: S.fps, lo: () => 0, hi: (mx) => Math.max(66, mx * 1.08), ref: 60, refLab: '60 fps', col: fps < 30 ? C.pink : fps < 50 ? C.amber : '#f4f4f4', sub: 'display loop' },
      { lab: 'FRAME', val: ms.toFixed(1), unit: 'ms', ser: S.frameMs, lo: () => 0, hi: (mx) => Math.max(18, mx * 1.2), ref: 16.7, refLab: '16.7 ms budget', col: ms > 16.7 ? C.amber : '#f4f4f4', sub: 'main-thread work / frame' },
      { lab: 'HEAP', val: heapOK ? (h.heapUsed / 1048576).toFixed(0) : dash, unit: heapOK ? 'MB' : '', ser: heapOK ? S.heap : null, lo: (mn) => mn * 0.92, hi: (mx) => mx * 1.06 + 0.5, col: '#f4f4f4', sub: heapOK ? `JS heap · limit ${PL.bytes(h.heapLimit || 0, 1)}` : 'JS heap · not exposed' },
    ];
    // expanded: a 4th real probe, event-loop lag (lateness of a 500 ms timer)
    if (ex) meters.push({ lab: 'LOOP', val: PROBE.lag.toFixed(1), unit: 'ms', ser: PROBE.lagSer, lo: () => 0, hi: (mx) => Math.max(8, mx * 1.2), ref: 16.7, refLab: '1 frame', col: PROBE.lag > 50 ? C.pink : PROBE.lag > 12 ? C.amber : '#f4f4f4', sub: W >= 1100 ? 'event-loop lag · 500 ms timer' : 'event-loop lag' });
    // phone-width expanded: the four meters go 2 × 2 instead of four ~70 px slivers
    const nm = meters.length, grid2 = ex && W < 560 && nm === 4;
    const gap = ex ? (grid2 ? 18 : 28) : 9, cols = grid2 ? 2 : nm, rowsN = grid2 ? 2 : 1;
    const mw = (W - gap * (cols - 1)) / cols, ch = (H - gap * (rowsN - 1)) / rowsN;
    ctx.textBaseline = 'alphabetic';
    meters.forEach((M, i) => {
      const col = i % cols, row = (i / cols) | 0;
      const x = snap(col * (mw + gap)), oy = row * (ch + gap);
      if (col) { ctx.fillStyle = '#222'; ctx.fillRect(snap(x - gap / 2), oy + 1, 1, ch - 2); }
      if (row && !col) { ctx.fillStyle = '#222'; ctx.fillRect(0, snap(oy - gap / 2), W, 1); }
      const ser = M.ser, cnt = ser ? Math.min(ser.count, ser.n) : 0;
      let mn = Infinity, mx = -Infinity;
      for (let k = 0; k < cnt; k++) { const v = ser.last(k); if (v < mn) mn = v; if (v > mx) mx = v; }
      if (!cnt) { mn = 0; mx = 1; }
      const lo = M.lo(mn), hi = M.hi(mx);
      let sx, sy, sw, sh, slots = 0;
      if (ex) {
        ctx.textAlign = 'left';
        ctx.font = font(10, 500); ctx.fillStyle = C.dim; ctx.fillText(M.lab, x, oy + 11);
        const lw = ctx.measureText(M.lab).width + 22;
        ctx.font = font(9, 400); ctx.fillStyle = C.faint;
        if (lw + ctx.measureText(M.sub).width <= mw) ctx.fillText(M.sub, x + lw, oy + 11);
        ctx.font = font(30, 700); ctx.fillStyle = M.col; ctx.fillText(M.val, x, oy + 46);
        const vw = ctx.measureText(M.val).width;
        ctx.font = font(11, 500); ctx.fillStyle = C.dim; ctx.fillText(M.unit, x + vw + 6, oy + 46);
        sx = x + 34; sy = oy + 60; sw = mw - 34; sh = ch - 60 - 16;
        ctx.font = font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = 'right';
        ctx.fillText(hi.toFixed(hi < 20 ? 1 : 0), sx - 6, sy + 4);
        ctx.fillText(lo.toFixed(lo < 20 && lo > 0 ? 1 : 0), sx - 6, sy + sh);
        ctx.textAlign = 'center';
        // window grows with the real samples recorded so far (min 10 s, max the 60 s ring)
        slots = cnt ? clamp(cnt, 21, ser.n) : ser ? ser.n : 120;
        ctx.fillText(`−${Math.round((slots - 1) / 2)}s`, sx + 12, oy + ch - 2); ctx.fillText('now', sx + sw - 10, oy + ch - 2);
      } else {
        ctx.textAlign = 'left';
        ctx.font = font(7, 500); ctx.fillStyle = C.dim; ctx.fillText(M.lab, x, 7);
        const vf = H >= 30 ? 13 : 11;
        ctx.font = font(vf, 700); ctx.fillStyle = M.col; ctx.fillText(M.val, x, H - 3);
        const vw = ctx.measureText(M.val).width;
        ctx.font = font(7, 400); ctx.fillStyle = C.dim;
        const uw = M.unit ? ctx.measureText(M.unit).width : 0;
        const tw = Math.max(26, vw + 2 + uw);
        if (vw + 2 + uw <= mw * 0.48) ctx.fillText(M.unit, x + vw + 2, H - 3);
        sx = x + Math.min(mw * 0.5, tw + 5); sy = 2; sw = x + mw - sx; sh = H - 4;
      }
      // frame + reference line
      ctx.fillStyle = '#262626'; ctx.fillRect(sx, snap(sy + sh), sw, 1);
      if (M.ref != null && M.ref > lo && M.ref < hi) {
        const ry = snap(sy + sh - ((M.ref - lo) / (hi - lo)) * sh);
        dotted(ctx, sx, sx + sw, ry, '#3a3a3a', 1, 2);
        if (ex) { ctx.font = font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = 'left'; ctx.fillText(M.refLab, sx + 4, ry - 4); }
      }
      if (!cnt) {
        ctx.font = font(ex ? 10 : 7, 400); ctx.fillStyle = C.faint; ctx.textAlign = 'center';
        ctx.fillText('n/a', sx + sw / 2, sy + sh / 2 + 3);
        return;
      }
      if (!ex) slots = clamp(cnt, 12, clamp(Math.floor(sw / 1.25), 16, ser.n));
      const m = Math.min(cnt, slots);
      const pts = seriesPath(ctx, m, (k) => ser.last(m - 1 - k), sx, sy, sw - 1, sh - 1, lo, hi, slots, 0);
      strokePts(ctx, pts, M.col === '#f4f4f4' ? '#d4d4d4' : M.col, ex ? 1.25 : 1, rgbStr(M.col === '#f4f4f4' ? '#ffffff' : M.col, 0.07), sy + sh);
      if (pts) { ctx.fillStyle = M.col; ctx.fillRect(pts[(m - 1) * 2] - 1, pts[(m - 1) * 2 + 1] - 1, 2, 2); }
      // shared time crosshair (these are real 2 Hz samples: one slot = 0.5 s)
      const xa = xhAge('host');
      if (xa != null) { const xx = sx + sw - 1 - (xa / 0.5) * ((sw - 1) / Math.max(1, slots - 1)); if (xx >= sx) xhLine(ctx, xx, sy, sy + sh); }
    });
    HO.xhDrawn = xhAge('host') != null;
  }
  function hostErrors(api) {
    if (!api.expanded) return;
    const sig = PL.errors.length + ':' + (PL.errors[PL.errors.length - 1] || {}).label;
    if (sig === HO.errSig) return;
    HO.errSig = sig;
    const rows = PL.errors.slice(-8).map((e) => `<div><span class="p">${PL.esc(e.label)}</span> <span class="sx-k">${PL.esc(e.message).slice(0, 160)}</span></div>`).join('');
    HO.errEl.innerHTML = `<div class="hd">MODULE ERRORS · PL.errors</div>${rows || '<div class="g">no module errors · every stage module and panel is running</div>'}`;
  }

  PL.panel('host', {
    fps: 20,
    init(api) {
      injectCSS();
      startProbes();
      glCaps(); // GL queries can stall on a busy pipeline: take them once at boot, not on a page flip
      HO.api = api;
      const wrap = PL.el('div', 'hx', api.body);
      HO.mwrap = PL.el('div', 'hx-m', wrap);
      HO.mcv = PL.fitCanvas(PL.el('canvas', null, HO.mwrap), { host: HO.mwrap });
      HO.grid = PL.el('div', 'hx-kv', wrap);
      HO.errEl = PL.el('div', 'hx-err', wrap);
      api.body.addEventListener('mouseenter', () => { HO.hover = true; });
      api.body.addEventListener('mouseleave', () => { HO.hover = false; });
      api.body.addEventListener('click', () => { if (HO.pages.length > 1) { HO.page = (HO.page + 1) % HO.pages.length; hostPage(true); } });
      if (window.ResizeObserver) new ResizeObserver(() => { HO.needLayout = true; }).observe(api.body);
      HO.dot = null;
    },
    frame(dt, t, api) {
      if (HO.needLayout) hostLayout(api);
      const tr = now();
      const h = sim.host || {};
      const upd = h.uptime != null ? h.uptime : -1;
      const fresh = upd !== HO.lastUp;
      if (fresh) { HO.lastUp = upd; HO.pulse = tr; }
      if (HO.pages.length > 1 && !HO.hover && !api.expanded && tr - HO.pageT0 > 5.5) {
        if (HO.pageT0 < 0) HO.pageT0 = tr;
        else { HO.page = (HO.page + 1) % HO.pages.length; hostPage(true); }
      }
      if (fresh || HO.mcv.dirty || HO.xhDrawn || xhAge('host') != null) { HO.mcv.dirty = false; hostMeters(api); }
      hostValues();
      hostErrors(api);
      // meta: live pulse + sample rate; footer: provenance + page
      const pu = clamp(1 - (tr - HO.pulse) / 0.45);
      const oq = Math.round((0.22 + 0.78 * pu) * 100);
      if (HO.dot && HO.dot._oq !== oq) { HO.dot._oq = oq; HO.dot.style.opacity = (oq / 100).toFixed(2); }
      const np = HO.pages.length;
      // the footer only changes with the page (or the footer width): re-fit it only then
      const fk = np * 1000 + HO.page, fw = geom(api).fw;
      if (HO.fk !== fk || HO.fw !== fw) {
        HO.fk = fk; HO.fw = fw;
        const pg = np > 1 ? SEP + K('page') + ' ' + V(HO.page + 1 + '/' + np) : SEP + V(HITEMS.length) + ' ' + K('probes');
        fitFoot(api, [`${K('measured in this browser')}${SEP}${V('not simulated')}${pg}`, `${K('in-browser')}${SEP}${V('not simulated')}${pg}`, `${V('real')}${pg}`]);
      }
    },
    expand() { HO.needLayout = true; HO.mcv && (HO.mcv.dirty = true); HO.errSig = ''; },
  });

  // read-only handle for verification scripts
  PL.system = { P, CO, ME, HO };

  // text widths cached with their strings were measured with whatever font was live: re-measure once the
  // web font has loaded (the font string itself does not change)
  PL.bus.on('fontsready', () => { CO.pq = NaN; ME.uq = NaN; MX.sq = NaN; for (const g of ME.marks) g.lf = null; });

  // moving the window to a display with another pixel ratio: re-fit every backing store
  watchDpr(() => {
    P.needLayout = true;
    for (const o of [CO.cv, ME.cv, HO.mcv]) if (o && o.resize) o.resize();
    if (HO.mcv) HO.mcv.dirty = true;
    ME.pat = null; CO.heatSig = '';
  });
})();
