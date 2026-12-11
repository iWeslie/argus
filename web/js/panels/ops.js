/* =====================================================================
   ARGUS — ops deck · four instrument panels in one file
     'pipeline'  PIPELINE / PAPER STATES   the 64 papers as a micro-kanban
     'latency'   LATENCY / HISTOGRAM       request latency distribution
     'netio'     NETWORK / PACKET FLOW     mirrored rx/tx flow + connections
     'bus'       EVENT BUS / TRACE         swimlane timeline of PL.bus

   PIPELINE  six columns (PL.DATA.STAGES). Every paper is one square that
     lives in its stage column in arrival order; when a paper changes stage
     (polled from PL.sim.papers, mirrored by 'status') it slides across with
     a fading trail. Done squares are green (match) / pink (review), papers
     with an agent attached carry a role-colour outline (pink + blinking
     while the job is still in transit, brightening while it is worked on).
     'dispatch' / 'land' / 'outcome' pulse the square once. Hover a square:
     id + title in the header, 'hover' + 'select' on the bus (leaving
     restores the previous selection, click pins it). 'select' from anywhere
     (PL.stage.selected) outlines + tags the square. Tall / expanded: a
     cumulative-flow diagram; expanded: cards with title / agent / progress,
     dwell times per stage, a transition log and a paper detail card.
   LATENCY  48-bin histogram of PL.sim.latency (eased bars, peak-hold ticks,
     CDF trace), p50/p95/p99 markers, dashed pink SLO line, readouts and a
     p99 sparkline (series.p99) with the SLO. Hover a bin for its count.
     Expanded: axes, stats table (mean/σ/p90/p99.9/apdex/burn) and a 45 s
     latency heatmap (one 4 Hz histogram slice per column; slices before boot
     are reconstructed from the p50/p95 series as log-normals).
   NETIO  series.rx (up) / series.tx (down) on a shared log scale with decade
     grid, sub-tick smooth scrolling, drop markers ('net.drops' increments) and
     a hover crosshair; compact connection table (top 4 by smoothed rate,
     calm re-ordering, ESTAB bright, others dim). Expanded: every connection
     with local/remote, share bars, per-connection history and totals.
   BUS  one lane per event type, marks at their sim time scrolling over the
     last 30 s (60 s expanded) from a '*' subscription on PL.bus. dispatch →
     land pairs are joined (in-flight jobs draw a live transit line), phases
     cut across all lanes, lane LEDs flash on arrival. The 34 s before boot
     are reconstructed with the sim's own job model (agents that are working
     at boot get their real job joined to the present). Expanded: lane counts
     + rates, land → complete spans, labels for sparse lanes and a tail log.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const DATA = PL.DATA;
  const clamp = PL.clamp;
  const lerp = PL.lerp;
  const STAGES = DATA.STAGES;

  /* ================================================================ shared kit */
  let C = null;
  function colors() {
    if (C) return C;
    const c = PL.C || {};
    C = {
      fg: c.fg || '#e8e8e8', fg2: c.fg2 || '#bcbcbc', dim: c.dim || '#7c7c7c', faint: c.faint || '#4c4c4c',
      ghost: c.ghost || '#262626', line: c.line || '#222222', panel: c.panel || '#101010',
      pink: c.pink || '#e9a5b0', pink2: c.pink2 || '#b46a78', green: c.green || '#a9dbc0', green2: c.green2 || '#5e9b7c',
      lav: c.lav || '#bab4ec', amber: c.amber || '#e8cb98', red: c.red || '#ff6b74', hi: '#f4f4f4',
    };
    return C;
  }
  /* ---- allocation-free colour strings. Panels redraw up to 60 times a second; building an rgba() string
     per fill made most of their garbage. Alpha is keyed at the 1/1000 step the strings always carried
     (toFixed(3)), so every string is exactly what it was, built once and reused. */
  const _rgb = Object.create(null);
  /** hex + alpha -> rgba() string */
  const ca = (hex, a) => caq(hex, Math.round(a * 1000));
  /** the same with alpha already as an integer in 1/1000 (hot loops pass Math.round(a * 1000): an integer
   *  argument is never boxed, a fractional one is whenever the call is not inlined) */
  function caq(hex, q) {
    let t = _rgb[hex];
    if (t === undefined) { const [r, g, b] = PL.hexToRgb(hex); t = _rgb[hex] = { p: `rgba(${Math.round(r * 255)},${Math.round(g * 255)},${Math.round(b * 255)},`, s: [] }; }
    q = q > 0 ? (q < 1000 ? q : 1000) : 0;
    return t.s[q] || (t.s[q] = t.p + (q / 1000).toFixed(3) + ')');
  }
  const _grey = new Map();
  /** PL.grey(v, a), memoised on (level in 1/255, alpha in 1/1000) */
  const grey = (v, a) => greyq(Math.round(v * 255), a === undefined ? 1000 : Math.round(a * 1000));
  /** the same keyed by integers (level 0..255, alpha 0..1000) */
  function greyq(vq, aq) {
    vq = vq > 0 ? (vq < 255 ? vq : 255) : 0; aq = aq > 0 ? (aq < 1000 ? aq : 1000) : 0;
    const key = (vq << 10) | aq;
    let s = _grey.get(key);
    if (s === undefined) { s = PL.grey(vq / 255, aq / 1000); _grey.set(key, s); }
    return s;
  }
  const _istr = [];
  /** String(n) for small non-negative integers, memoised (labels that change only when the number does) */
  const istr = (n) => (n >= 0 && n < 65536 && n === Math.floor(n) ? _istr[n] || (_istr[n] = String(n)) : String(n));
  /** fmtAgo with the formatted strings memoised (0.1 s steps under 10 s, then seconds, then minutes) */
  const _ago = new Map();
  function fmtAgoC(s) {
    const key = s < 10 ? Math.round(s * 10) : s < 600 ? 100 + Math.round(s) : 1000 + Math.round(s / 60);
    let v = _ago.get(key);
    if (v === undefined) { v = fmtAgo(s); _ago.set(key, v); }
    return v;
  }
  const ROLE_COL = (role) => (DATA.ROLE_COLOR && DATA.ROLE_COLOR[role]) || '#e4e4e4';
  const DASH22 = [2, 2], NODASH = [];
  /** device-pixel snap: moving marks / grid lines step by one device pixel instead of one CSS pixel */
  const snapD = (x, dpr) => Math.round(x * dpr) / dpr;

  /** tiny canvas pen: cached font / letter-spacing, crisp rects, monospace fitting.
   *  TEXT FLOOR: nothing renders below 7 CSS px (FLOOR); layouts drop or abbreviate labels instead,
   *  and cw / tw / fit measure with the same floored size so placement and drawing agree. */
  const FLOOR = 7;
  const PENS = [];
  PL.bus.on('fontsready', () => { for (const p of PENS) { p.cwc.clear(); p.f = ''; } });
  /** truncations are memoised per string (the same remote / title / event text is cut every frame) */
  const FITC = new Map();
  /** Size / font / letter-spacing / advance caches use small-integer keys (size in 1/100 px, weight / 100):
   *  no string is built or parsed per call. They are keyed on the pen's type scale k and the font family
   *  and are dropped when either changes. */
  const zq = (sz) => Math.round(sz * 100);
  class Pen {
    /** k: type scale for compact panels on large screens (1 = design size); applied after the floor */
    constructor(cv) {
      this.cv = cv; this.f = ''; this.l = -1; this.k = 1; this._k = NaN; this._ff = null;
      this.cwc = new Map(); this.pxc = new Map(); this.fc = new Map(); this.lsc = new Map(); this.lss = new Map();
      PENS.push(this);
    }
    get ctx() { return this.cv.ctx; }
    sync() { if (this.k !== this._k || PL.FONT !== this._ff) { this._k = this.k; this._ff = PL.FONT; this.pxc.clear(); this.fc.clear(); this.cwc.clear(); this.lsc.clear(); } }
    begin() {
      const x = this.cv.ctx;
      this.f = ''; this.l = -1; this.ls(0);
      x.setTransform(this.cv.dpr, 0, 0, this.cv.dpr, 0, 0);
      x.globalAlpha = 1; x.textBaseline = 'middle'; x.textAlign = 'left'; x.lineCap = 'butt'; x.lineJoin = 'miter';
      x.clearRect(0, 0, this.cv.w, this.cv.h);
      return x;
    }
    px(sz) {
      this.sync();
      const q = zq(sz);
      let v = this.pxc.get(q);
      if (v === undefined) { v = +((sz < FLOOR ? FLOOR : sz) * this.k).toFixed(2); this.pxc.set(q, v); }
      return v;
    }
    font(sz, wt) {
      this.sync();
      const q = zq(sz) * 16 + ((wt || 400) / 100 | 0);
      let f = this.fc.get(q);
      if (f === undefined) { f = PL.font(this.px(sz), wt || 400); this.fc.set(q, f); }
      if (f !== this.f) { this.cv.ctx.font = f; this.f = f; }
    }
    ls(px) {
      if (px === this.l) return;
      let s = '0px';
      if (px) { const q = zq(px); s = this.lss.get(q); if (s === undefined) { s = px.toFixed(2) + 'px'; this.lss.set(q, s); } }
      this.cv.ctx.letterSpacing = s; this.l = px;
    }
    text(s, x, y, sz, wt, col, align) { this.font(sz, wt); const c = this.cv.ctx; c.fillStyle = col; c.textAlign = align || 'left'; c.fillText(s, x, y); }
    /** uppercase label with instrument letter-spacing */
    label(s, x, y, sz, col, align, wt) {
      const q = zq(sz);
      let sp = this.lsc.get(q);
      if (sp === undefined) { sp = +(this.px(sz) * 0.08).toFixed(2); this.lsc.set(q, sp); }
      this.ls(sp); this.text(s, x, y, sz, wt || 500, col, align); this.ls(0);
    }
    /** advance width of one glyph (monospace) at size/weight/letter-spacing factor */
    cw(sz, wt, lsk) {
      const z = this.px(sz);
      const key = (zq(z) * 16 + ((wt || 400) / 100 | 0)) * 16 + Math.round((lsk || 0) * 100);
      let v = this.cwc.get(key);
      if (v === undefined) { this.font(sz, wt); this.ls(0); v = this.cv.ctx.measureText('0000000000').width / 10 + (lsk ? z * lsk : 0); this.cwc.set(key, v); }
      return v;
    }
    tw(s, sz, wt, lsk) { return s.length * this.cw(sz, wt, lsk); }
    /** truncate to fit maxW (monospace) */
    fit(s, maxW, sz, wt, lsk) {
      const n = Math.floor(maxW / this.cw(sz, wt, lsk));
      if (s.length <= n) return s;
      if (n <= 1) return '';
      let e = FITC.get(s);
      if (e === undefined) { if (FITC.size > 4000) FITC.clear(); e = []; FITC.set(s, e); }
      return e[n] || (e[n] = s.slice(0, n - 1) + '…');
    }
    rect(x, y, w, h, col) { const c = this.cv.ctx; c.fillStyle = col; c.fillRect(x, y, w, h); }
    /** 1px outline hugging the integer rect [x,y,w,h] from outside by `o` px */
    box(x, y, w, h, col, o) {
      o = o || 0; const c = this.cv.ctx; c.strokeStyle = col; c.lineWidth = 1;
      c.strokeRect(Math.round(x - o) - 0.5, Math.round(y - o) - 0.5, Math.round(w + 2 * o) + 1, Math.round(h + 2 * o) + 1);
    }
    hl(x0, x1, y, col) { if (x1 > x0) this.rect(Math.round(x0), Math.round(y), Math.round(x1) - Math.round(x0), 1, col); }
    vl(x, y0, y1, col) { if (y1 > y0) this.rect(Math.round(x), Math.round(y0), 1, Math.round(y1) - Math.round(y0), col); }
    /** vl at a device-pixel-snapped x: lines that scroll with time step one device pixel, not one CSS pixel */
    vlD(x, y0, y1, col) { if (y1 > y0) this.rect(snapD(x, this.cv.dpr), Math.round(y0), 1, Math.round(y1) - Math.round(y0), col); }
    dashV(x, y0, y1, col, on, off) { const c = this.cv.ctx; c.fillStyle = col; x = Math.round(x); for (let y = Math.round(y0); y < y1; y += on + off) c.fillRect(x, y, 1, Math.min(on, y1 - y)); }
    dashVD(x, y0, y1, col, on, off) { const c = this.cv.ctx; c.fillStyle = col; x = snapD(x, this.cv.dpr); for (let y = Math.round(y0); y < y1; y += on + off) c.fillRect(x, y, 1, Math.min(on, y1 - y)); }
    dashH(x0, x1, y, col, on, off) { const c = this.cv.ctx; c.fillStyle = col; y = Math.round(y); for (let x = Math.round(x0); x < x1; x += on + off) c.fillRect(x, y, Math.min(on, x1 - x), 1); }
    line(x0, y0, x1, y1, col, lw) { const c = this.cv.ctx; c.strokeStyle = col; c.lineWidth = lw || 1; c.beginPath(); c.moveTo(x0, y0); c.lineTo(x1, y1); c.stroke(); }
  }

  /** header / title widths cached by a ResizeObserver: per-frame code never reads layout (a read right
   *  after other panels wrote text would force a synchronous style + layout pass) */
  function geom(api) {
    if (api._og) return api._og;
    const g = (api._og = { hw: 0, tw: 0, ver: 0 });
    const measure = () => { g.hw = api.header ? api.header.clientWidth : 0; g.tw = api.title ? api.title.scrollWidth : 120; g.ver++; };
    if (window.ResizeObserver) { const ro = new ResizeObserver(measure); for (const e of [api.header, api.title]) if (e) ro.observe(e); }
    window.addEventListener('resize', measure);
    PL.bus.on('fontsready', measure);
    measure();
    return g;
  }
  /** header meta (.pm): the room the title leaves; `s` is a string or [long, …, short] variants (the longest
   *  that fits is used, so the informative part is never cut mid-word); writes only on change */
  function setMeta(api, s, color) {
    const g = geom(api);
    const room = Math.max(40, g.hw - g.tw - 12);
    if (api._mv !== g.ver) { api._mv = g.ver; api.meta.style.maxWidth = room + 'px'; }
    if (Array.isArray(s)) {
      const adv = 8 * 0.6 + 8 * 0.04; // .pm: 8 px mono + .04em tracking
      let pick = s[s.length - 1];
      for (const v of s) if (v.length * adv <= room) { pick = v; break; }
      s = pick;
    }
    if (api.meta._t !== s) { api.meta._t = s; api.meta.textContent = s; }
    const c = color || '';
    if (api.meta._c !== c) { api.meta._c = c; api.meta.style.color = c; }
  }
  /** Feeding setMeta builds fresh variant arrays + template strings, so panels build them only when `key`
   *  (a number, string or object identity covering every input) or the header geometry changed.
   *  A panel that calls setMeta without a key (hover readouts) resets api._mk so the keyed path re-runs. */
  function metaKey(api, key) {
    const g = geom(api);
    if (api._mk === key && api._mkv === g.ver) return false;
    api._mk = key; api._mkv = g.ver;
    return true;
  }
  /* shared time crosshair (bus 'xhair' {age: s before now | null, source}) */
  const XH = { age: null, src: '', mine: '', lastEmit: 0 };
  PL.bus.on('xhair', (e) => { XH.age = e && typeof e.age === 'number' && isFinite(e.age) ? e.age : null; XH.src = (e && e.source) || ''; if (XH.src !== XH.mine) XH.mine = ''; });
  const xhAge = (src) => (XH.age != null && XH.src !== src ? XH.age : null);
  function xhEmit(src, age) {
    if (age == null) {
      if (XH.mine === src) { XH.mine = ''; if (PL.emitXhair) PL.emitXhair(null, src); else PL.bus.emit('xhair', { age: null, source: src }); }
      return;
    }
    XH.mine = src;
    if (PL.emitXhair) { PL.emitXhair(age, src); return; }
    const t = performance.now();
    if (t - XH.lastEmit < 33) return;
    XH.lastEmit = t;
    PL.bus.emit('xhair', { age, source: src });
  }
  /** in-flight vocabulary shared by every panel: IN FLIGHT = agents dispatching (fibers in transit) */
  function inFlight() {
    const st = sim.stats || {};
    if (typeof st.dispatching === 'number') return st.dispatching;
    let n = 0; for (const a of sim.agents) if (a.state === 'dispatch') n++;
    return n;
  }
  /** shared pulse envelope (core.js PL.pulseEnv: 80 ms attack, ~600 ms decay) so one event reacts in
   *  every panel at the same instant with the same shape */
  const env = (age) => (PL.pulseEnv ? PL.pulseEnv(age) : age < 0 ? 0 : age < 0.08 ? age / 0.08 : Math.exp(-(age - 0.08) / 0.2));
  /** footer made of reusable spans: parts = [[text, color|null], ...] */
  function setFoot(api, parts) {
    const f = api.foot;
    if (!f._sp) f._sp = [];
    while (f._sp.length < parts.length) f._sp.push(PL.el('span', null, f));
    for (let k = 0; k < f._sp.length; k++) {
      const sp = f._sp[k], p = parts[k];
      const txt = p ? p[0] : '', col = p && p[1] ? p[1] : '';
      if (sp._t !== txt) { sp._t = txt; sp.textContent = txt; }
      if (sp._c !== col) { sp._c = col; sp.style.color = col; }
    }
  }
  /** pointer tracking relative to the panel body */
  function trackPointer(api) {
    const ptr = { x: -1, y: -1, in: false, click: false };
    const b = api.body;
    b.addEventListener('pointermove', (e) => { const r = b.getBoundingClientRect(); ptr.x = e.clientX - r.left; ptr.y = e.clientY - r.top; ptr.in = true; api.invalidate(); });
    b.addEventListener('pointerleave', () => { ptr.in = false; api.invalidate(); });
    b.addEventListener('click', () => { ptr.click = true; api.invalidate(); });
    return ptr;
  }
  /** currently selected paper (overlay keeps PL.stage.selected; fall back to the last 'select') */
  let busSel = -1;
  PL.bus.on('select', (e) => { if (e && typeof e.paper === 'number') busSel = e.paper; });
  const selectedPaper = () => (PL.selected ? PL.selected() : PL.stage && typeof PL.stage.selected === 'number' ? PL.stage.selected : busSel);
  const stageHover = () => (PL.hovered ? PL.hovered() : PL.stage && typeof PL.stage.hover === 'number' ? PL.stage.hover : -1);
  const fmtRate = (v) => (v >= 1e9 ? (v / 1e9).toFixed(1) + 'G' : v >= 1e7 ? (v / 1e6).toFixed(0) + 'M' : v >= 1e6 ? (v / 1e6).toFixed(1) + 'M' : v >= 1e4 ? (v / 1e3).toFixed(0) + 'k' : v >= 1e3 ? (v / 1e3).toFixed(1) + 'k' : v.toFixed(0));
  const fmtBps = (v) => (v >= 1e9 ? (v / 1e9).toFixed(2) + ' GB/s' : v >= 1e6 ? (v / 1e6).toFixed(v >= 1e8 ? 0 : 1) + ' MB/s' : (v / 1e3).toFixed(0) + ' kB/s');
  const fmtBytes = (v) => (v >= 1e12 ? (v / 1e12).toFixed(2) + ' TB' : v >= 1e9 ? (v / 1e9).toFixed(2) + ' GB' : v >= 1e6 ? (v / 1e6).toFixed(1) + ' MB' : (v / 1e3).toFixed(0) + ' kB');
  /** Local FIFO copy of a PL.Series. Its not-yet-recorded head (zeros from before the sim's warm-up)
   *  is filled by `synth(k)` (the sim's own process re-run locally) or, without one, by time-reflecting
   *  the recorded part. */
  function mirrorSeries(ser, synth, skip) {
    const n = ser.n, m = new PL.Series(n, 0);
    let first = 0; while (first < n && !(ser.get(first) > 0)) first++;
    // recording started inside the window: its first `skip` samples are a ramp-up (e.g. percentiles of a
    // half-filled sample window) and are reconstructed too, so the joint doesn't read as an event
    if (skip && synth && first > 0 && first < n) first = Math.min(n, first + skip);
    for (let k = 0; k < n; k++) {
      if (k < first && first < n) {
        if (synth) { m.push(synth(k)); continue; }
        const span = n - first;
        m.push(ser.get(first + ((first - k - 1) % span)));
      } else m.push(ser.get(k));
    }
    return m;
  }
  /** append the `steps` newest samples of ser to its mirror */
  function mirrorPush(m, ser, steps) { for (let j = Math.min(steps, ser.n) - 1; j >= 0; j--) m.push(ser.last(j)); }
  const fmtAgo = (s) => (s < 10 ? s.toFixed(1) + 's' : s < 600 ? Math.round(s) + 's' : Math.round(s / 60) + 'm');

  /* ================================================================ PIPELINE / PAPER STATES */
  (function pipelinePanel() {
    const NS = STAGES.length;
    const LBL = ['QUEUED', 'READ', 'EXTRACT', 'BUILD', 'VALIDATE', 'DONE'];
    const LBL_S = ['QUEUE', 'READ', 'EXTR', 'BUILD', 'VALID', 'DONE'];
    const TONE = [0.3, 0.38, 0.45, 0.53, 0.62, 0.5];
    const P = sim.papers;
    const CFD_DT = 0.5, CFD_N = 360;
    let cv = null, pen = null, ptr = null;
    const items = [];
    const trans = [];          // {t, paper, from, to, agent}
    const doneT = [];          // sim time of each arrival in 'done' (last 60 s)
    const cfd = [];            // Uint8Array(NS) per CFD_DT, newest last
    let cfdAcc = 0, cfdT = 0, ordSeq = 0, bootT = 0, lastReal = 0, cfdVer = 0;
    let L = null, layoutKey = '';
    let hover = -1, xhOwn = null;
    let lastMove = null, footAcc = 9;
    const STAGE_S = ['queue', 'read', 'extr', 'build', 'valid', 'done'];

    const CNT = new Uint8Array(NS);
    /** per-stage counts into `out` (default: a shared scratch array; copy it to keep it) */
    function counts(out) { const c = out || CNT; c.fill(0); for (let i = 0; i < P.length; i++) c[P[i].stage]++; return c; }
    // per-frame scratch, hoisted so frame() allocates nothing
    const BYCOL = [[], [], [], [], [], []];
    const LIVE = new Uint8Array(NS);
    const colSub = [0, 1, 2, 3, 4, 5].map(() => ({ k: -1, d: '', a: '', b: '' })); // expanded column sub-captions
    /** selection / hover outline (+ id tag in the deck) */
    function markItem(i, strong, Lo, c, w, h) {
      if (i < 0 || i >= P.length) return;
      const o = items[i];
      const x = Math.round(o.x), y = Math.round(o.y);
      pen.box(x, y, o.w, Lo.sh, strong ? c.hi : grey(0.55), Lo.chip ? 1 : strong ? 2 : 1);
      if (!Lo.chip && strong) {
        const id = P[i].id;
        const tw = pen.tw(id, 7, 700) + 4, th = pen.px(7) + 3;
        let tx = x + o.w + 4;
        if (tx + tw > w) tx = x - 4 - tw;
        const ty = clamp(y + Lo.sh / 2, th / 2, h - th / 2);
        pen.rect(tx - 1, ty - th / 2, tw + 1, th, 'rgba(16,16,16,0.92)');
        pen.text(id, tx + 1, ty + 0.5, 7, 700, c.hi);
      }
    }
    /** insertion sort on arrival order (ord is unique; columns hold ≤ 64 squares) */
    function sortByOrd(a) {
      for (let i = 1; i < a.length; i++) {
        const v = a[i], k = v.ord;
        let j = i - 1;
        while (j >= 0 && a[j].ord > k) { a[j + 1] = a[j]; j--; }
        a[j + 1] = v;
      }
    }

    function seed() {
      const r = PL.mulberry32(0x91be);
      items.length = 0;
      for (const p of P) {
        items.push({ i: p.i, col: p.stage, ord: p.i, enterT: sim.t - (1.5 + r() * 38), x: NaN, y: NaN, fx: 0, fy: 0, tx: NaN, ty: NaN,
          t0: -99, dur: 0.4, cross: false, moving: false, snap: true, arrive: 0, flash: 0, flashC: '#ffffff', pulse: 0, pulseC: '#ffffff', disp: 0, ver: p.version,
          w: 0, dT: 0, pT: 0, fT: 0 }); // every field up front: one stable shape, so per-frame number stores stay in place
      }
      ordSeq = P.length;
      // cumulative flow before boot: today's distribution with a slow drift that fades in toward the present
      const cur = counts(new Uint8Array(NS));
      for (let k = CFD_N - 1; k >= 1; k--) {
        const c = new Uint8Array(NS);
        const fade = clamp(k / 60);
        let sum = 0;
        for (let s = 0; s < NS; s++) { c[s] = Math.max(0, Math.round(cur[s] + fade * 3.6 * PL.fbm1(k * 0.03 + s * 11.7, 700 + s, 2))); sum += c[s]; }
        let d = P.length - sum;
        for (const s of [5, 0, 4, 1, 3, 2]) { if (!d) break; const nv = Math.max(0, c[s] + d); d -= nv - c[s]; c[s] = nv; }
        cfd.push(c);
      }
      cfd.push(cur);
      cfdVer++;
    }

    function poll() {
      for (let q = 0; q < P.length; q++) { // indexed loops in per-frame code: no iterator objects before the JIT optimises
        const p = P[q], o = items[p.i];
        if (p.version !== o.ver) o.ver = p.version;
        if (p.stage === o.col) continue;
        o.col = p.stage; o.ord = ++ordSeq; o.enterT = sim.t; o.cross = true;
      }
      while (doneT.length && doneT[0] < sim.t - 60) doneT.shift();
    }

    function layout(w, h, ex, cnt) {
      let maxC = 0; for (let s = 0; s < NS; s++) maxC = Math.max(maxC, cnt[s]);
      const cap = Math.max(ex ? 18 : 20, Math.ceil(maxC / 4) * 4);
      const kk = pen.k;
      const key = `${w}x${h}:${ex ? 1 : 0}:${cap}:${kk}`;
      if (key === layoutKey && L) return L;
      layoutKey = key;
      const o = { ex, w, h, cap, narrow: ex && w < 560 };
      o.gapC = ex ? (o.narrow ? 6 : 14) : w < 215 ? 3 : 5;
      o.colW = (w - o.gapC * (NS - 1)) / NS;
      o.cw = Math.floor(o.colW);
      o.colX = [];
      for (let s = 0; s < NS; s++) o.colX.push(Math.round(s * (o.colW + o.gapC)));
      // deck header: label + count on one row, or stacked when the columns are too narrow
      let need = 0;
      for (let s = 0; s < NS; s++) need = Math.max(need, pen.tw(LBL_S[s], 6.6, 500, 0.08) + pen.tw('00', 8, 700) + 4);
      o.twoRow = !ex && need > o.cw;
      o.hdrH = ex ? 44 : Math.round((o.twoRow ? 23 : 14) * kk);
      // phone (narrow expanded): the bottom stacks CFD over the transition log, so it takes half the height
      o.botH = o.narrow ? Math.round(clamp(h * 0.46, 250, 420)) : ex ? Math.round(clamp(h * 0.34, 150, 300)) : h >= 132 ? Math.round(clamp(h * 0.2, 22, 40)) : 0;
      o.gy0 = o.hdrH + (ex ? 10 : 4);
      o.gy1 = h - (o.botH ? o.botH + (ex ? 48 : 8) : 0);
      const avail = o.gy1 - o.gy0;
      if (ex) {
        // cards: one per row with the full title while a column fits, else 2–4 per row (decided per column)
        o.chip = true; o.per = 1; o.gx = 4; o.gy = 3;
        o.sh = clamp(Math.floor((avail + o.gy) / 22) - o.gy, 13, 18);
        o.sw = o.cw;
      } else {
        // biggest square that fits the capacity, preferring grids that fill the column width
        const smax = clamp(Math.floor((h - o.gy0) / 9), 7, 10);
        let best = null;
        for (let sz = 3; sz <= smax; sz++) {
          const gap = sz >= 5 ? 2 : 1;
          const per = Math.max(1, Math.floor((o.cw + gap) / (sz + gap)));
          if (Math.ceil(cap / per) * (sz + gap) - gap > avail) continue;
          const cover = (per * (sz + gap) - gap) / o.cw;
          const score = sz - (cover < 0.86 ? 1.5 : 0);
          if (!best || score >= best.score) best = { score, sz, gap, per };
        }
        if (!best) best = { sz: 3, gap: 1, per: Math.max(1, Math.floor((o.cw + 1) / 4)) };
        o.chip = false; o.per = best.per; o.gx = best.gap; o.gy = best.gap; o.sw = best.sz; o.sh = best.sz;
      }
      o.px = o.sw + o.gx; o.py = o.sh + o.gy;
      o.rows = Math.max(1, Math.floor((avail + o.gy) / o.py));
      L = o;
      for (const it of items) it.snap = true;
      return o;
    }

    function throughput() {
      const el = sim.t - bootT;
      if (el >= 20) return doneT.length * 60 / Math.min(60, el);
      // first seconds: blend toward the review agents' cycle (transit + work + idle ≈ 9.4 s, ~70 % duty)
      const busy = sim.agents.reduce((n, a) => n + (a.role === 'review' && a.state !== 'idle' ? 1 : 0), 0);
      const prior = busy * (60 / 9.4) * 0.7;
      return lerp(prior, doneT.length * 60 / Math.max(el, 1), el / 20);
    }

    /* -------------------------------------------------- square / chip */
    let itemNow = 0; // frame time for drawItem (a module variable: a double argument would be boxed per call)
    function drawItem(o, p, Lo, hl) {
      const c = colors(), now = itemNow;
      const x = Math.round(o.x), y = Math.round(o.y), sw = Math.round(o.w || Lo.sw), sh = Lo.sh;
      const a = p.agent >= 0 ? sim.agents[p.agent] : null;
      const working = a && a.state === 'working';
      const transit = a && a.state === 'dispatch';
      const s = o.col;
      // only done squares / expanded cards use `fresh`, only agent-attached ones `blink`
      const fresh = s === NS - 1 || Lo.chip ? Math.exp(-(sim.t - o.enterT) / 10) : 0;
      const blink = a ? 0.5 + 0.5 * Math.sin(now * 6.2 + p.i * 1.71) : 0;
      let fill = null, edge = null;
      if (s === NS - 1) {
        const hue = p.result === 'review' ? c.pink : c.green;
        fill = ca(hue, 0.42 + 0.5 * fresh);
      } else if (s === 0) {
        edge = grey(o.ver > 1 ? 0.42 : 0.3);
      } else fill = grey(TONE[s]);
      if (working) fill = ca('#f2f2f2', 0.62 + 0.38 * blink);

      const ctx = pen.ctx;
      if (Lo.chip) {
        // expanded card: tone plate · state bar · id · title · agent / result · progress
        const bg = s === NS - 1 ? ca(p.result === 'review' ? c.pink : c.green, 0.1 + 0.12 * fresh) : grey(0.075 + 0.02 * s);
        pen.rect(x, y, sw, sh, working ? grey(0.16) : bg);
        pen.rect(x, y, 2, sh, fill || edge || grey(0.3));
        const fs = clamp(sh * 0.56, 7.5, 10);
        const cy = y + sh / 2 + 0.5;
        const idCol = working || hl ? c.hi : s === 0 ? c.dim : c.fg2;
        pen.text(p.id, x + 6, cy, fs, working ? 700 : 500, idCol);
        let right = x + sw - 4;
        let tag = '', tagCol = c.dim;
        if (a) { tag = (transit ? '→' : '') + 'a' + a.id; tagCol = transit ? c.pink : ROLE_COL(a.role); }
        else if (s === NS - 1) { tag = p.result || ''; tagCol = p.result === 'review' ? c.pink : c.green; }
        else if (o.ver > 1) { tag = 'v' + o.ver; tagCol = c.faint; }
        if (tag && sw > 70) { pen.text(tag, right, cy, fs * 0.9, 600, tagCol, 'right'); right -= pen.tw(tag, fs * 0.9, 600) + 6; }
        const tx0 = x + 6 + pen.tw(p.id, fs, 700) + 6;
        if (right - tx0 > 24) pen.text(pen.fit(p.short.toLowerCase(), right - tx0, fs * 0.9, 400), tx0, cy, fs * 0.9, 400, working ? c.fg2 : c.faint);
        if (working) { pen.rect(x + 2, y + sh - 1, Math.round((sw - 2) * clamp(a.progress)), 1, ROLE_COL(a.role)); }
        if (transit) pen.box(x, y, sw, sh, ca(c.pink, 0.45 + 0.55 * blink), 0);
        else if (working) pen.box(x, y, sw, sh, ca(ROLE_COL(a.role), 0.55), 0);
      } else {
        if (fill) pen.rect(x, y, sw, sh, fill);
        if (o.arrive > 0.02) pen.rect(x, y, sw, sh, ca('#ffffff', o.arrive * 0.9));
        if (edge) { pen.box(x + 1, y + 1, sw - 2, sh - 2, edge, 0); if (o.ver > 1 && sw >= 6) pen.rect(x + (sw >> 1) - 1, y + (sh >> 1) - 1, 2, 2, grey(0.42)); }
        if (working) pen.box(x, y, sw, sh, ca(ROLE_COL(a.role), 0.6 + 0.4 * blink), 1);
        else if (transit) pen.box(x, y, sw, sh, ca(c.pink, 0.35 + 0.65 * (blink > 0.5 ? 1 : 0.25)), 1);
      }
      // one-shot pulses
      if (o.disp > 0.02) pen.box(x, y, sw, sh, ca(c.pink, o.disp), 1 + Math.round((1 - o.disp) * 2));
      if (o.pulse > 0.02) pen.box(x, y, sw, sh, ca(o.pulseC, o.pulse * 0.9), 1 + Math.round((1 - o.pulse) * 3));
      if (o.flash > 0.02) pen.box(x, y, sw, sh, ca(o.flashC, o.flash), 1 + Math.round((1 - o.flash) * 2));
      ctx.globalAlpha = 1;
    }

    /* -------------------------------------------------- cumulative flow diagram */
    /* The bands only change when a CFD sample lands (2 Hz) and otherwise just scroll: they are built once
       per sample into Path2D objects at scroll offset 0 (the newest edge extended one sample past the right
       edge) and drawn translated by the sub-sample offset under the same clip — the same geometry the old
       per-frame lineTo loop produced, without its ~2k boxed coordinates a frame. */
    const CFD_ORDER = [5, 4, 3, 2, 1, 0];
    const CF = { ver: -1, x: NaN, y: NaN, w: NaN, h: NaN, nS: 0, n: 0, fill: [], stroke: [], fc: [], sc: [], lab: [], mid: new Float64Array(NS), bh: new Float64Array(NS) };
    const CF_CUM = new Float64Array(CFD_N), CF_PREV = new Float64Array(CFD_N);
    function cfdPaths(x, y, w, h, nS) {
      const n = Math.min(cfd.length, nS);
      if (CF.ver === cfdVer && CF.x === x && CF.y === y && CF.w === w && CF.h === h && CF.nS === nS) return n;
      CF.ver = cfdVer; CF.x = x; CF.y = y; CF.w = w; CF.h = h; CF.nS = nS; CF.n = n;
      if (n < 2) return n;
      const c = colors();
      const dx = w / (nS - 1), tot = P.length, xr = x + w + 1 + dx;
      const cum = CF_CUM, prev = CF_PREV;
      cum.fill(0);
      for (let oi = 0; oi < CFD_ORDER.length; oi++) {
        const s = CFD_ORDER[oi];
        for (let k = 0; k < n; k++) { prev[k] = cum[k]; cum[k] += cfd[cfd.length - n + k][s]; }
        const f = new Path2D(), st = new Path2D();
        for (let k = 0; k < n; k++) { const xx = x + w - (n - 1 - k) * dx, yy = y + h - (cum[k] / tot) * h; if (k) f.lineTo(xx, yy); else f.moveTo(xx, yy); }
        f.lineTo(xr, y + h - (cum[n - 1] / tot) * h);
        f.lineTo(xr, y + h - (prev[n - 1] / tot) * h);
        for (let k = n - 1; k >= 0; k--) f.lineTo(x + w - (n - 1 - k) * dx, y + h - (prev[k] / tot) * h);
        f.closePath();
        for (let k = 0; k < n; k++) { const xx = x + w - (n - 1 - k) * dx, yy = Math.round(y + h - (cum[k] / tot) * h) + 0.5; if (k) st.lineTo(xx, yy); else st.moveTo(xx, yy); }
        st.lineTo(xr, Math.round(y + h - (cum[n - 1] / tot) * h) + 0.5);
        CF.fill[oi] = f; CF.stroke[oi] = st;
        CF.fc[oi] = s === 5 ? ca(c.green, 0.24) : grey(0.085 + s * 0.045);
        CF.sc[oi] = s === 5 ? ca(c.green, 0.7) : grey(0.24 + s * 0.07);
        CF.mid[oi] = y + h - ((cum[n - 1] + prev[n - 1]) / 2 / tot) * h;
        CF.bh[oi] = (cum[n - 1] - prev[n - 1]) / tot * h;
        CF.lab[oi] = LBL[s] + ' ' + cfd[cfd.length - 1][s];
      }
      return n;
    }
    function drawCFD(x, y, w, h, nS, ex) {
      const c = colors();
      const n = cfdPaths(x, y, w, h, nS);
      if (n < 2) return;
      const dx = w / (nS - 1);
      const frac = cfdAcc / CFD_DT;
      const ctx = pen.ctx;
      ctx.save();
      ctx.beginPath(); ctx.rect(x, y - 1, w + 1, h + 2); ctx.clip();
      ctx.translate(-frac * dx, 0);
      ctx.lineWidth = 1;
      for (let oi = 0; oi < CFD_ORDER.length; oi++) {
        ctx.fillStyle = CF.fc[oi]; ctx.fill(CF.fill[oi]);
        ctx.strokeStyle = CF.sc[oi]; ctx.stroke(CF.stroke[oi]);
      }
      ctx.restore();
      // band labels at the right edge (expanded), on top of every band edge
      if (ex) {
        for (let oi = 0; oi < CFD_ORDER.length; oi++) {
          if (CF.bh[oi] <= 11) continue;
          const s = CFD_ORDER[oi], t = CF.lab[oi], mid = CF.mid[oi];
          const tw = pen.tw(t, 8.5, 500, 0.08);
          pen.rect(x + w - 10 - tw, mid - 6, tw + 6, 12, s === 5 ? 'rgba(20,30,25,0.85)' : 'rgba(16,16,16,0.7)');
          pen.label(t, x + w - 6, mid, 8.5, s === 5 ? c.green : c.fg2, 'right');
        }
      }
      // boot marker
      const bootK = (sim.t - bootT) / CFD_DT;
      const bx = x + w - (bootK + frac) * dx;
      if (bx > x + 2) {
        pen.dashVD(bx, y, y + h, grey(0.35, 0.8), 2, 2);
        if (ex) pen.label('BOOT', bx + 4, y + 6, 7.5, c.faint);
      }
    }

    function drawDetail(x, y, w, p, fs) {
      const c = colors();
      const a = p.agent >= 0 ? sim.agents[p.agent] : null;
      const o = items[p.i];
      pen.text(p.id, x, y, fs * 1.25, 800, c.hi);
      pen.text(pen.fit(p.title, w - pen.tw(p.id, fs * 1.25, 800) - 10, fs, 500), x + pen.tw(p.id, fs * 1.25, 800) + 10, y, fs, 500, c.fg2);
      const rows = [
        ['STAGE', STAGES[p.stage] + (p.stage === NS - 1 && p.result ? ' · ' + p.result : ''), p.stage === NS - 1 ? (p.result === 'review' ? c.pink : c.green) : c.fg2],
        ['DWELL', fmtAgo(Math.max(0, sim.t - o.enterT)), c.fg2],
        ['AGENT', a ? `${a.id} ${a.role} · ${a.state} ${Math.round(clamp(a.progress) * 100)}%` : '—', a ? ROLE_COL(a.role) : c.faint],
        ['SOURCE', `${p.venue} ${p.year} · arXiv ${p.arxiv}`, c.dim],
        ['METHOD', `${sim.methods[p.method].id} ${sim.methods[p.method].name} · scene ${PL.pad(p.scene + 1)}`, c.dim],
        ['RESIDUAL', p.residual.toExponential(1) + `  · v${p.version} · ${p.pages}pp ${p.eqs} eqs`, c.dim],
      ];
      const lh = fs * 1.55;
      for (let k = 0; k < rows.length; k++) {
        const yy = y + lh * 1.25 + k * lh;
        pen.label(rows[k][0], x, yy, fs * 0.82, c.faint);
        pen.text(pen.fit(rows[k][1], w - 80, fs * 0.92, 400), x + 74, yy, fs * 0.92, 400, rows[k][2]);
      }
      return lh * (rows.length + 1.6);
    }

    const LEG = ['queued', 'in stage', 'agent working', 'in transit', 'match', 'review'];
    function legendMark(i, lx, y, c) {
      if (i === 0) pen.box(lx + 1, y - 3, 5, 5, grey(0.4), 0);
      else if (i === 1) pen.rect(lx, y - 4, 7, 7, grey(0.5));
      else if (i === 2) { pen.rect(lx, y - 4, 7, 7, '#f0f0f0'); pen.box(lx, y - 4, 7, 7, ROLE_COL('read'), 1); }
      else if (i === 3) { pen.rect(lx, y - 4, 7, 7, grey(0.45)); pen.box(lx, y - 4, 7, 7, c.pink, 1); }
      else pen.rect(lx, y - 4, 7, 7, ca(i === 4 ? c.green : c.pink, 0.8));
    }
    function drawLegend(x, y, w) {
      const c = colors();
      let lx = x;
      for (let i = 0; i < LEG.length; i++) {
        const t = LEG[i];
        if (lx + 20 + pen.tw(t, 8.5) > x + w) break;
        legendMark(i, lx, y, c); pen.text(t, lx + 13, y, 8.5, 400, c.dim);
        lx += 13 + pen.tw(t, 8.5) + 18;
      }
      const roles = DATA.ROLES;
      lx += 6;
      for (const r of roles) {
        if (lx + 40 > x + w) break;
        pen.rect(lx, y - 0.5, 9, 1, ROLE_COL(r)); pen.text(r, lx + 13, y, 8.5, 400, ROLE_COL(r));
        lx += 13 + pen.tw(r, 8.5) + 14;
      }
    }

    /** the CFD over [x, x+gw] scrolls nS samples of CFD_DT; crosshair: own hover emits, others' age draws */
    function cfdXhair(gx, y0, gw, gh, nS) {
      const span = nS * CFD_DT, frac = cfdAcc / CFD_DT, dx = gw / (nS - 1);
      if (ptr.in && ptr.x >= gx && ptr.x <= gx + gw && ptr.y >= y0 && ptr.y <= y0 + gh) {
        const age = ((gx + gw - ptr.x) / dx) * CFD_DT;
        xhOwn = age;
        pen.vl(ptr.x, y0, y0 + gh, 'rgba(255,255,255,0.5)');
        // counts at that instant
        const k = clamp(Math.round(cfd.length - 1 - (age / CFD_DT - frac)), 0, cfd.length - 1);
        const cc = cfd[k], t2 = `−${fmtAgo(age)} · ` + LBL_S.map((l, i) => l.slice(0, 1) + cc[i]).join(' ');
        const tw2 = pen.tw(t2, 8.5, 500) + 8, tx = clamp(ptr.x + 6, gx, gx + gw - tw2);
        pen.rect(tx, y0 + 2, tw2, 13, 'rgba(14,14,14,0.92)');
        pen.text(t2, tx + 4, y0 + 8.5, 8.5, 500, colors().hi);
      } else {
        const a = xhAge('pipeline');
        if (a != null && a < span) pen.vl(gx + gw - (a / CFD_DT) * dx, y0, y0 + gh, 'rgba(236,236,236,0.3)');
      }
    }
    function drawExpandedBottom(Lo, w, h) {
      const c = colors();
      const y0 = h - Lo.botH;
      drawLegend(0, Lo.gy1 + 15, w);
      const fs = 9.5;
      // phone: CFD across the full width, paper detail + transition log stacked under it
      const cfdW = Lo.narrow ? w : Math.round(w * 0.6);
      const gh = Lo.narrow ? Math.round(clamp(Lo.botH * 0.4, 96, 160)) : Lo.botH - 18;
      pen.label(Lo.narrow ? 'CUMULATIVE FLOW · 3 MIN' : 'CUMULATIVE FLOW · 3 MIN', 0, y0 - 14, 8.5, c.dim);
      const gx = 26, gw = cfdW - gx;
      for (let v = 0; v <= 64; v += 16) {
        const yy = y0 + gh - (v / 64) * gh;
        pen.hl(gx, gx + gw, yy, '#1a1a1a');
        pen.text(String(v), gx - 6, yy, 8, 400, c.faint, 'right');
      }
      drawCFD(gx, y0, gw, gh, CFD_N, true);
      cfdXhair(gx, y0, gw, gh, CFD_N);
      for (let s2 = 0; s2 <= 180; s2 += Lo.narrow ? 60 : 30) {
        const xx = gx + gw - (s2 / (CFD_N * CFD_DT)) * gw;
        pen.vl(xx, y0 + gh, y0 + gh + 3, grey(0.3));
        pen.text(CFD_AX[s2 / 30], xx, y0 + gh + 10, 8, 400, c.faint, s2 === 180 ? 'left' : s2 ? 'center' : 'right');
      }
      // detail (hover / selected) + transition log: right of the CFD, or under it on a phone
      const rx = Lo.narrow ? 0 : cfdW + 28, rw = w - rx;
      let yy = Lo.narrow ? y0 + gh + 34 : y0 - 14;
      const focus = hover >= 0 ? hover : selectedPaper();
      if (focus >= 0 && focus < P.length && (!Lo.narrow || h - yy > 190)) {
        pen.label(hover >= 0 ? 'PAPER · HOVER' : 'PAPER · SELECTED', rx, yy, 8.5, c.dim);
        yy += drawDetail(rx, yy + 16, rw, P[focus], fs) + 6;
      }
      pen.label('TRANSITIONS', rx, yy, 8.5, c.dim);
      if (doneLabN !== doneT.length) { doneLabN = doneT.length; doneLab = `${doneT.length} DONE / 60 S`; }
      pen.label(doneLab, w, yy, 8.5, c.faint, 'right');
      const lh = 14;
      const maxRows = Math.max(0, Math.floor((h - yy - 10) / lh));
      const showAgent = rw >= 300;
      for (let k = 0; k < maxRows && k < trans.length; k++) {
        const tr = trans[trans.length - 1 - k];
        const ly = yy + 16 + k * lh;
        const p = P[tr.paper];
        const al = k === 0 ? 1 : Math.max(0.35, 1 - k * 0.07);
        pen.text(fmtAgoC(Math.max(0, sim.t - tr.t)), rx + 34, ly, fs, 400, ca(c.faint, al), 'right');
        pen.text(p.id, rx + 44, ly, fs, k === 0 ? 800 : 500, ca(tr.paper === focus ? c.hi : c.fg2, al));
        const toCol = tr.to === NS - 1 ? (p.result === 'review' && tr.t >= items[tr.paper].enterT ? c.pink : c.green) : tr.to === 0 ? c.dim : c.fg2;
        pen.text(STAGES[tr.from], rx + 80, ly, fs, 400, ca(c.dim, al));
        pen.text('→', rx + 80 + pen.tw('validate ', fs), ly, fs, 400, ca(c.faint, al));
        pen.text(STAGES[tr.to], rx + 80 + pen.tw('validate → ', fs), ly, fs, k === 0 ? 700 : 400, ca(toCol, al));
        if (tr.agent >= 0 && showAgent) { const a = sim.agents[tr.agent]; pen.text(agentTag(a), w, ly, fs * 0.92, 400, ca(ROLE_COL(a.role), al), 'right'); }
      }
    }
    const CFD_AX = [0, 30, 60, 90, 120, 150, 180].map((s2) => (s2 ? '-' + PL.mmss(s2).replace(/^0/, '') : 'now'));
    let doneLabN = -1, doneLab = '';
    const _aTag = new Map();
    /** 'a<id> <role>' per agent, rebuilt only if the agent's role changes */
    function agentTag(a) {
      let e = _aTag.get(a);
      if (e === undefined || e.role !== a.role) { e = { role: a.role, s: 'a' + a.id + ' ' + a.role }; _aTag.set(a, e); }
      return e.s;
    }

    PL.panel('pipeline', {
      fps: 30,
      init(api) {
        colors();
        cv = PL.panelCanvas(api.body);
        pen = new Pen(cv);
        ptr = trackPointer(api);
        bootT = sim.t; cfdT = sim.t;
        lastReal = PL.time.real;
        seed();
        PL.bus.on('status', (e) => {
          if (!e || !(e.paper >= 0 && e.paper < P.length)) return;
          const p = P[e.paper];
          const from = Math.max(0, STAGES.indexOf(e.from)), to = Math.max(0, STAGES.indexOf(e.to));
          trans.push({ t: sim.t, paper: e.paper, from, to, agent: p.agent });
          if (trans.length > 60) trans.shift();
          if (to === NS - 1) doneT.push(sim.t);
          while (doneT.length && doneT[0] < sim.t - 60) doneT.shift(); // trimmed here: a hidden panel gets no frame()
          lastMove = [`${p.id} ${e.from} → ${e.to}`, `${p.id} → ${e.to}`, `${p.id} → ${STAGE_S[to] || e.to}`];
        });
        // one-shot pulses share core's envelope (PL.pulseEnv) and start on the bus event itself, so the
        // square reacts at the same instant and with the same shape as the stage, feed and bus lanes
        (PL.ops = PL.ops || {}).pipeline = { done60: () => doneT.length, trans: () => trans.length };
        PL.bus.on('dispatch', (e) => { if (e && items[e.paper]) items[e.paper].dT = PL.time.real; });
        PL.bus.on('land', (e) => { if (e && items[e.paper]) { const o = items[e.paper]; o.pT = PL.time.real; o.pulseC = ROLE_COL(e.role); } });
        PL.bus.on('outcome', (e) => { if (e && items[e.paper]) { const o = items[e.paper]; o.fT = PL.time.real; o.flashC = e.result === 'review' ? colors().pink : colors().green; } });
        api.body.addEventListener('pointerleave', () => { if (hover >= 0) leaveHover(); });
        // hover is transient ('hover'); a click selects (clicking the selected paper again clears it)
        api.body.addEventListener('click', () => { if (hover >= 0) PL.bus.emit('select', { paper: hover === selectedPaper() ? -1 : hover, source: 'pipeline' }); });
      },
      expand(on, api) { layoutKey = ''; api.invalidate(); },
      frame(dt, t, api) {
        const c = colors();
        const now = PL.time.real;
        const rdt = Math.min(0.25, Math.max(0, now - lastReal)); lastReal = now;
        poll();
        // CFD on the sim clock: an off-screen gap is filled with the current distribution
        if (sim.t - cfdT > CFD_N * CFD_DT) cfdT = sim.t - CFD_N * CFD_DT;
        if (sim.t - cfdT >= CFD_DT) { const cur = counts(); while (sim.t - cfdT >= CFD_DT) { cfdT += CFD_DT; cfd.push(cur.slice()); } while (cfd.length > CFD_N) cfd.shift(); cfdVer++; }
        cfdAcc = sim.t - cfdT;
        pen.begin();
        const w = cv.w, h = cv.h, ex = api.expanded;
        const k = (pen.k = ex ? 1 : clamp(Math.min(w / 250, h / 100), 1, 1.3)); // compact type grows on big decks
        const cnt = counts();
        const Lo = layout(w, h, ex, cnt);

        // ---- slots + slide animation
        const byCol = BYCOL;
        for (let s = 0; s < NS; s++) byCol[s].length = 0;
        for (let q = 0; q < items.length; q++) { const o = items[q]; byCol[o.col].push(o); }
        const live = LIVE;
        live.fill(0);
        for (let s = 0; s < NS; s++) {
          const arr = byCol[s];
          sortByOrd(arr);
          let per = Lo.per, cwid = Lo.sw;
          if (Lo.chip) {
            per = 1;
            while (per < 4 && Math.ceil(arr.length / per) > Lo.rows) per++;
            cwid = Math.floor((Lo.cw - (per - 1) * Lo.gx) / per);
          }
          const px = cwid + Lo.gx;
          // too many for the grid (rare): compress the rows of this column
          const rowsNeed = Math.ceil(arr.length / per);
          const py = rowsNeed > Lo.rows ? (Lo.gy1 - Lo.gy0 - Lo.sh) / Math.max(1, rowsNeed - 1) : Lo.py;
          for (let k = 0; k < arr.length; k++) {
            const o = arr[k];
            if (P[o.i].agent >= 0) live[s]++;
            o.w = cwid;
            const tx = Lo.colX[s] + (k % per) * px;
            const ty = Lo.gy0 + Math.floor(k / per) * py;
            if (o.snap || isNaN(o.x)) { o.x = o.fx = o.tx = tx; o.y = o.fy = o.ty = ty; o.snap = false; o.cross = false; o.t0 = -99; continue; }
            if (tx !== o.tx || ty !== o.ty) {
              o.fx = o.x; o.fy = o.y; o.tx = tx; o.ty = ty; o.t0 = now;
              o.dur = o.cross ? 0.8 : 0.34; o.moving = o.cross; o.cross = false;
            }
            if (!o.moving && now - o.t0 >= o.dur) { o.x = o.tx; o.y = o.ty; continue; } // settled (most squares)
            let k2 = (now - o.t0) / o.dur;
            k2 = k2 < 0 ? 0 : k2 > 1 ? 1 : k2;
            const e = k2 >= 1 ? 1 : PL.easeInOut(k2);
            o.x = o.fx + (o.tx - o.fx) * e; o.y = o.fy + (o.ty - o.fy) * e;
            if (k2 >= 1 && o.moving) { o.moving = false; o.arrive = 1; }
          }
        }
        for (let q = 0; q < items.length; q++) {
          const o = items[q];
          if (o.arrive) { o.arrive *= Math.exp(-rdt * 4); if (o.arrive < 1e-4) o.arrive = 0; } // drawn only above 0.02
          // envelopes are evaluated only while they can still show: all three are drawn above 0.02, which they
          // fall below by 1.5 s (pulses) / 6 s (outcome flash), so older ones are 0 as far as the frame goes
          const ad = now - o.dT, ap = now - o.pT, af = now - o.fT;
          o.disp = o.dT && ad < 1.5 ? env(ad) : 0; o.pulse = o.pT && ap < 1.5 ? env(ap) : 0;
          o.flash = o.fT && af < 6 ? Math.max(env(af), 0.5 * Math.exp(-af / 1.2)) : 0; // outcomes linger a little longer
        }

        // ---- column chrome: separators, headers, WIP rails, ghost slots
        const lsz = ex ? 9 : 7;
        for (let s = 0; s < NS; s++) {
          const x = Lo.colX[s], cw = Lo.cw;
          if (s > 0) pen.vl(x - Math.ceil(Lo.gapC / 2), 0, Lo.gy1, '#1a1a1a');
          const n = cnt[s];
          const numCol = s === NS - 1 ? c.fg : n ? c.fg : c.faint;
          const ns = istr(n);
          if (ex) {
            pen.label(pen.tw(LBL[s], lsz, 500, 0.08) <= cw ? LBL[s] : LBL_S[s], x, 7, lsz, c.dim);
            pen.text(ns, x, 24, 17, 800, numCol);
            const nW = pen.tw(ns, 17, 800);
            let dwell = 0, dn = 0, nm = 0, nr = 0;
            const col = byCol[s];
            for (let q = 0; q < col.length; q++) { const o = col[q]; dwell += sim.t - o.enterT; dn++; const r = P[o.i].result; if (r === 'match') nm++; else if (r === 'review') nr++; }
            const dws = dn ? fmtAgoC(dwell / dn) : '—';
            const sk = s === NS - 1 ? nm * 4096 + nr : live[s];
            const SB = colSub[s];
            if (SB.k !== sk || SB.d !== dws) {
              SB.k = sk; SB.d = dws;
              SB.a = s === NS - 1 ? `${nm} match · ${nr} review` : `${live[s]} live · dwell ${dws}`;
              SB.b = s === NS - 1 ? SB.a : `${live[s]} live`;
            }
            const room = cw - nW - 10;
            if (pen.tw(SB.a, 9) <= room) pen.text(SB.a, x + nW + 8, 26, 9, 400, c.dim);
            else if (pen.tw(SB.b, 9) <= room) pen.text(SB.b, x + nW + 8, 26, 9, 400, c.dim);
          } else if (Lo.twoRow) {
            const lab = pen.tw(LBL[s], lsz, 500, 0.08) <= cw ? LBL[s] : LBL_S[s];
            pen.label(pen.fit(lab, cw + 2, lsz, 500, 0.08), x, 4.5 * k, lsz, n ? c.dim : c.faint);
            pen.text(ns, x, 14.5 * k, 9, 700, numCol);
          } else {
            const lab = pen.tw(LBL[s], lsz, 500, 0.08) + pen.tw(ns, 8, 700) + 4 <= cw ? LBL[s] : LBL_S[s];
            pen.label(pen.fit(lab, cw - pen.tw(ns, 8, 700) - 3, lsz, 500, 0.08), x, 4.5 * k, lsz, n ? c.dim : c.faint);
            pen.text(ns, x + cw, 5 * k, 8, 700, numCol, 'right');
          }
          // rail: column share of the 64 + live (agent-attached) fraction
          const ry = Lo.hdrH - (ex ? 6 : 2);
          pen.hl(x, x + cw, ry, '#242424');
          if (n) pen.hl(x, x + Math.max(1, Math.round(cw * n / P.length * (ex ? 2.2 : 2.4))) , ry, s === NS - 1 ? ca(c.green, 0.55) : grey(0.42));
          if (s < NS - 1 && Lo.gapC >= 4) pen.text('›', x + cw + Lo.gapC / 2, ry, ex ? 10 : 7, 400, c.faint, 'center');
          // ghost slots (deck): the empty grid gives the column its capacity texture
          if (!Lo.chip) {
            const slots = Lo.rows * Lo.per;
            for (let k = n; k < slots; k++) pen.rect(x + (k % Lo.per) * Lo.px, Lo.gy0 + Math.floor(k / Lo.per) * Lo.py, Lo.sw, Lo.sh, '#151515');
          }
        }

        // ---- hover hit-test (on drawn positions)
        let hv = -1;
        if (ptr.in && ptr.y < Lo.gy1 + 2) {
          for (let q = 0; q < items.length; q++) {
            const o = items[q];
            if (ptr.x >= o.x - 1 && ptr.x <= o.x + o.w + 1 && ptr.y >= o.y - 1 && ptr.y <= o.y + Lo.sh + 1) { hv = o.i; break; }
          }
        }
        if (hv !== hover) {
          if (hv >= 0) { hover = hv; PL.bus.emit('hover', { paper: hv, source: 'pipeline' }); }
          else leaveHover();
          cv.canvas.style.cursor = hv >= 0 ? 'pointer' : '';
        }
        ptr.click = false;

        // ---- slide trails, then squares
        const ctx = pen.ctx;
        for (let q = 0; q < items.length; q++) {
          const o = items[q];
          if (!o.moving) continue;
          const k2 = clamp((now - o.t0) / o.dur);
          const cx0 = o.fx + o.w / 2, cy0 = o.fy + Lo.sh / 2, cx1 = o.x + o.w / 2, cy1 = o.y + Lo.sh / 2;
          const g = ctx.createLinearGradient(cx0, cy0, cx1, cy1);
          g.addColorStop(0, 'rgba(255,255,255,0)');
          g.addColorStop(1, ca('#ffffff', 0.5 * (1 - k2 * 0.6)));
          ctx.strokeStyle = g; ctx.lineWidth = 1;
          ctx.beginPath(); ctx.moveTo(cx0, cy0 + 0.5); ctx.lineTo(cx1, cy1 + 0.5); ctx.stroke();
        }
        const sel = selectedPaper(), sh = stageHover();
        itemNow = now;
        for (let q = 0; q < items.length; q++) { const o = items[q]; if (!o.moving) drawItem(o, P[o.i], Lo, o.i === sel || o.i === hover); }
        for (let q = 0; q < items.length; q++) { const o = items[q]; if (o.moving) drawItem(o, P[o.i], Lo, o.i === sel || o.i === hover); }

        // ---- selection / hover marks (+ id tag in the deck)
        if (sh >= 0 && sh !== sel && sh !== hover) markItem(sh, false, Lo, c, w, h);
        if (sel >= 0) markItem(sel, true, Lo, c, w, h);
        if (hover >= 0 && hover !== sel) markItem(hover, true, Lo, c, w, h);

        // ---- bottom: CFD strip (tall deck) / CFD + detail + transitions (expanded)
        xhOwn = null;
        if (ex) drawExpandedBottom(Lo, w, h);
        else if (Lo.botH) {
          const y0 = h - Lo.botH;
          pen.hl(0, w, y0 - 4, '#1c1c1c');
          drawCFD(0, y0, w, Lo.botH, 120, false);
          cfdXhair(0, y0, w, Lo.botH, 120);
          const lt = 'FLOW · 60 S';
          pen.rect(0, y0 - 9 * k, pen.tw(lt, 7, 500, 0.08) + 6, 9 * k, '#101010');
          pen.label(lt, 0, y0 - 4.5 * k, 7, c.faint);
        }

        xhEmit('pipeline', xhOwn);
        // ---- header meta + footer
        const focus = hover >= 0 ? hover : sel;
        if (focus >= 0 && focus < P.length) { if (metaKey(api, 1e6 + focus * 8 + P[focus].stage)) setMeta(api, [`${P[focus].id} · ${P[focus].title}`, `${P[focus].id} · ${P[focus].short}`, `${P[focus].id} · ${STAGES[P[focus].stage]}`, P[focus].id], c.fg2); }
        else if (lastMove) { if (metaKey(api, lastMove)) setMeta(api, lastMove); }
        else if (metaKey(api, -1 - cnt[NS - 1])) setMeta(api, [`${cnt[NS - 1]} done · ${P.length} papers`, `${cnt[NS - 1]} done`]);
        footAcc += rdt;
        if (footAcc > 0.5) {
          footAcc = 0;
          const wip = cnt[1] + cnt[2] + cnt[3] + cnt[4];
          let liveN = 0, rev = 0, mat = 0;
          for (const p of P) { if (p.agent >= 0) liveN++; if (p.stage === NS - 1) { if (p.result === 'review') rev++; else mat++; } }
          const parts = [['thru ', null], [throughput().toFixed(1), c.fg2], ['/min · wip ', null], [String(wip), c.fg2], [' · live ', null], [String(liveN), c.fg2]];
          if (ex || w >= 228) parts.push([' · done ', null], [String(mat), c.green], [' / ', null], [String(rev), c.pink]);
          setFoot(api, parts);
        }
      },
    });

    function leaveHover() {
      if (hover < 0) return;
      hover = -1;
      PL.bus.emit('hover', { paper: -1, source: 'pipeline' });
    }
  })();

  /* ================================================================ LATENCY / HISTOGRAM */
  (function latencyPanel() {
    const L = sim.latency, S = sim.series;
    const NB = L.bins;
    const HN = S.p99.n;                 // 180 slices = 45 s at 4 Hz
    const disp = new Float32Array(NB), peak = new Float32Array(NB);
    const slices = [];                  // Float32Array(NB) fraction per bin, or null; aligned with S.p99
    let cv = null, pen = null, ptr = null;
    let scale = 0, m50 = 0, m95 = 0, m99 = 0;
    let lastI = -1, tickSimT = 0, lastN = 0, rate = 90;
    let alertT = -99, alertTxt = '', lastReal = 0, footAcc = 9, alerts = 0, xhOwn = null;
    const st = { n: 0, mean: 0, sd: 0, min: 0, max: 0, p90: 0, p999: 0, ok: 1, apdex: 1, burn: 0 };
    let heatCv = null, heatImg = null, heatDirty = true, bootT = 0;
    let M50 = null, M95 = null, M99 = null;   // series mirrors (pre-boot head reconstructed)

    function snapshot() {
      const cnt = Math.min(L.n, L.samples.length);
      const f = new Float32Array(NB);
      if (cnt) for (let b = 0; b < NB; b++) f[b] = L.hist[b] / cnt;
      return f;
    }
    let SORT = null;                    // sorted copy of the sample window (typed numeric sort, reused)
    let statVer = 0;                    // bumped whenever the 4 Hz statistics change (string caches key on it)
    function computeStats() {
      const cnt = Math.min(L.n, L.samples.length);
      if (cnt < 2) return;
      if (!SORT || SORT.length !== cnt) SORT = new Float32Array(cnt);
      const arr = SORT;
      for (let i = 0; i < cnt; i++) arr[i] = L.samples[i];
      arr.sort();
      statVer++;
      let s = 0, s2 = 0, ok = 0, sat = 0, tol = 0;
      const T = L.slo / 2;
      for (let i = 0; i < cnt; i++) { const v = arr[i]; s += v; s2 += v * v; if (v <= L.slo) ok++; if (v <= T) sat++; else if (v <= 4 * T) tol++; }
      st.n = cnt; st.mean = s / cnt; st.sd = Math.sqrt(Math.max(0, s2 / cnt - st.mean * st.mean));
      st.min = arr[0]; st.max = arr[cnt - 1]; st.p90 = arr[Math.floor(cnt * 0.9)]; st.p999 = arr[Math.min(cnt - 1, Math.floor(cnt * 0.999))];
      st.ok = ok / cnt; st.apdex = (sat + tol / 2) / cnt; st.burn = (1 - st.ok) / 0.01;
    }
    /** The 45 s before boot, re-run with the sim's own latency process (log-normal around 70 + 40·busy ms,
     *  2 % slow tail, clipped at binMax; 90 samples/s through the same 800-sample window, read at 4 Hz):
     *  gives the heatmap slices and the missing head of the p50/p95/p99 series. */
    let SY = null;
    /** The 45 s before boot: resampled (bootstrap) from the live 800-sample window with a slow drift, pushed
     *  through the same window at the sim's sample rate and read at 4 Hz. Drawing from the real window keeps
     *  the reconstruction on the sim's current latency model, whatever it is (no step at the boot marker). */
    function synthLatency() {
      const r = PL.mulberry32(0x1a7e);
      const cnt0 = Math.min(L.n, L.samples.length);
      const src = cnt0 ? L.samples.slice(0, cnt0) : Float32Array.from({ length: 64 }, () => 60 + 30 * r());
      const len = L.samples.length, ring = new Float32Array(len);
      const out = { p50: new Float32Array(HN), p95: new Float32Array(HN), p99: new Float32Array(HN), hist: [] };
      let n = 0;
      const draw = (k) => Math.min(src[Math.floor(r() * src.length)] * (1 + 0.08 * PL.noise1(k * 0.03, 313)), L.binMax * 0.999);
      for (let i = 0; i < len; i++) ring[n++ % len] = draw(0);
      const tmp = new Float32Array(len);
      for (let k = 0; k < HN; k++) {
        const m = 22 + (k % 2);                       // 90 / s * 0.25 s
        for (let i = 0; i < m; i++) ring[n++ % len] = draw(k);
        tmp.set(ring); tmp.sort();
        out.p50[k] = tmp[Math.floor(len * 0.5)]; out.p95[k] = tmp[Math.floor(len * 0.95)]; out.p99[k] = tmp[Math.floor(len * 0.99)];
        const f = new Float32Array(NB);
        for (let i = 0; i < len; i++) f[Math.min(NB - 1, Math.floor(ring[i] / L.binMax * NB))] += 1 / len;
        out.hist.push(f);
      }
      return out;
    }
    function backfill() {
      if (!SY) SY = synthLatency();
      for (let k = 0; k < HN; k++) slices.push(SY.hist[k]);
    }
    /** the slowest samples in the window, labelled with a stable synthetic operation per ring slot */
    const OPS = ['model.complete', 'tool.bash', 'tool.read_file', 'tool.edit', 'pdf.extract', 'search.ripgrep', 'pytest.run', 'git.diff', 'fs.write', 'kernel.compile', 'cache.lookup', 'net.fetch'];
    let slowCache = null, slowN = -1;
    /** the 12 slowest (rebuilt once per 4 Hz tick, with their row strings); callers read the first k */
    function slowest() {
      if (slowCache && slowN === lastI) return slowCache;
      slowN = lastI;
      slowCache = slowestRaw(12);
      for (const q of slowCache) { q.agoS = fmtAgo(q.age); q.vS = q.v.toFixed(0) + 'ms'; }
      return slowCache;
    }
    function slowestRaw(k) {
      const cnt = Math.min(L.n, L.samples.length);
      const idx = [];
      for (let i = 0; i < cnt; i++) idx.push(i);
      idx.sort((a, b) => L.samples[b] - L.samples[a]);
      const head = (L.n - 1) % L.samples.length;
      return idx.slice(0, k).map((i) => {
        const age = ((head - i + L.samples.length) % L.samples.length) / Math.max(1, rate);
        let hsh = Math.imul((L.n - ((head - i + L.samples.length) % L.samples.length)) | 0, 0x9e3779b1) >>> 0;
        hsh = (hsh ^ (hsh >>> 15)) >>> 0;
        return { v: L.samples[i], op: OPS[hsh % OPS.length], id: PL.hex(hsh, 6), age };
      });
    }
    function tick() {
      if (S.p99.i === lastI) return;
      const steps = lastI < 0 ? 0 : (S.p99.i - lastI + HN) % HN;
      const gap = sim.t - tickSimT;
      lastI = S.p99.i; tickSimT = sim.t;
      latVer++;
      if (gap > HN * 0.25 * 0.8) {
        // the panel was off-screen for most of the window: rebuild everything from the sim's series
        M50 = mirrorSeries(S.p50, (k) => SY.p50[k]); M95 = mirrorSeries(S.p95, (k) => SY.p95[k]); M99 = mirrorSeries(S.p99, (k) => SY.p99[k]);
        slices.length = 0; backfill(); slices.pop(); slices.push(snapshot());
        lastN = L.n; computeStats(); heatDirty = true;
        m99max = M99.max();
        return;
      }
      mirrorPush(M50, S.p50, steps); mirrorPush(M95, S.p95, steps); mirrorPush(M99, S.p99, steps);
      for (let k = 0; k < Math.max(1, steps); k++) { slices.push(snapshot()); if (slices.length > HN) slices.shift(); }
      const dn = L.n - lastN; lastN = L.n;
      if (steps > 0 && dn > 0) rate = lerp(rate, dn / (0.25 * steps), 0.35);
      computeStats();
      heatDirty = true;
      m99max = M99.max();
    }
    let latVer = 0, m99max = 0;         // data version (4 Hz ticks) and the p99 mirror's max, both per tick
    const ROW_LAB = ['P50', 'P95', 'P99', 'MAX'], ROW_WT = [500, 500, 800, 400];
    let binMaxV = NaN, binMaxS = '', binMaxS2 = '', binMaxGe = '';
    const PCT_LAB = ['0%', '25%', '50%', '75%', '100%'];
    const HEAT_AX = [];
    for (let s2 = 0; s2 <= 45; s2 += 5) HEAT_AX[s2] = s2 ? '-' + s2 + 's' : 'now';
    const LEG_N = ['p50', 'p95', 'p99'];
    /** expanded readouts, rebuilt only when the 4 Hz statistics, the rate or the alert count change */
    const XT = { ver: -1, alerts: -1, rate: NaN, rows: [], dist: '', distN: '', slow: '' };
    function expandedText(c) {
      const r = Math.round(rate);
      if (XT.ver === statVer && XT.alerts === alerts && XT.rate === r) return XT;
      XT.ver = statVer; XT.alerts = alerts; XT.rate = r;
      XT.rows = [
        ['samples', `${st.n}`, c.fg2], ['rate', `${r} req/s`, c.fg2], ['mean', `${st.mean.toFixed(1)} ms`, c.fg2], ['σ', `${st.sd.toFixed(1)} ms`, c.fg2],
        ['min', `${st.min.toFixed(1)} ms`, c.fg2], ['p90', `${st.p90.toFixed(0)} ms`, c.fg2], ['p99.9', `${st.p999.toFixed(0)} ms`, st.p999 > L.slo ? c.amber : c.fg2],
        ['max', `${st.max.toFixed(0)} ms`, st.max > L.slo ? c.amber : c.fg2],
        ['SLO', `≤ ${L.slo} ms · 99%`, c.dim], ['within', (st.ok * 100).toFixed(2) + '%', st.ok < 0.99 ? c.amber : c.green],
        ['burn rate', st.burn.toFixed(2) + '×', st.burn > 1 ? c.amber : c.green], ['apdex T=' + (L.slo / 2) + 'ms', st.apdex.toFixed(3), st.apdex < 0.85 ? c.amber : c.fg2],
        ['alerts', String(alerts), alerts ? c.amber : c.dim],
      ];
      const lastS = (st.n / Math.max(1, rate)).toFixed(1);
      XT.distN = 'DISTRIBUTION · LAST ' + lastS + ' S';
      XT.dist = XT.distN + ' · ' + NB + ' BINS × ' + (L.binMax / NB).toFixed(1) + ' MS';
      XT.slow = 'SLOWEST · LAST ' + (st.n / Math.max(1, rate)).toFixed(0) + ' S';
      return XT;
    }

    function xOf(ms, x0, x1) { return x0 + (ms / L.binMax) * (x1 - x0); }
    const G060 = grey(0.6), G046 = grey(0.46), G034 = grey(0.34), G032 = grey(0.32);

    function drawHist(x0, x1, yTop, yBase, ex, hvBin) {
      const c = colors();
      const ctx = pen.ctx;
      const H = yBase - yTop;
      const pitch = (x1 - x0) / NB;
      const bw = Math.max(1, Math.floor(pitch) - 1);
      const sloB = L.slo / L.binMax * NB;
      for (let b = 0; b < NB; b++) {
        const v = scale > 0 ? disp[b] / scale : 0;
        const bh = Math.round(clamp(v) * H);
        const ms = (b + 0.5) / NB * L.binMax;
        const x = Math.round(x0 + b * pitch);
        let col;
        const v3 = v * 3;
        if (b >= sloB) col = caq(c.amber, Math.round((0.42 + 0.4 * (v3 < 0 ? 0 : v3 > 1 ? 1 : v3)) * 1000));
        else if (ms <= m50) col = G060;
        else if (ms <= m95) col = G046;
        else col = G034;
        if (b === hvBin) col = c.hi;
        if (bh > 0) {
          pen.rect(x, yBase - bh, bw, bh, col);
          pen.rect(x, yBase - bh, bw, 1, b >= sloB ? caq(c.amber, 950) : greyq(Math.round(Math.min(0.92, 0.68 + v * 0.3) * 255), 1000));
        } else pen.rect(x, yBase - 1, bw, 1, '#1d1d1d');
        // peak hold
        const pk = scale > 0 ? clamp(peak[b] / scale) : 0;
        const py = Math.round(yBase - pk * H);
        if (pk > 0.02 && yBase - py > bh + 1) pen.rect(x, py, bw, 1, b >= sloB ? caq(c.amber, 500) : G032);
      }
      // CDF (changes with the 4 Hz histogram: one cached path)
      const cnt = Math.min(L.n, L.samples.length);
      if (cnt > 0) {
        const C = CDFP;
        if (C.ver !== latVer || C.cnt !== cnt || C.x0 !== x0 || C.pitch !== pitch || C.yBase !== yBase || C.H !== H) {
          C.ver = latVer; C.cnt = cnt; C.x0 = x0; C.pitch = pitch; C.yBase = yBase; C.H = H;
          const p = (C.p = new Path2D());
          let cum = 0;
          p.moveTo(x0, yBase);
          for (let b = 0; b < NB; b++) { cum += L.hist[b] / cnt; p.lineTo(x0 + (b + 1) * pitch, yBase - cum * H); }
        }
        ctx.strokeStyle = ex ? 'rgba(232,232,232,0.42)' : 'rgba(232,232,232,0.2)';
        ctx.lineWidth = 1; ctx.stroke(C.p);
      }
    }
    const CDFP = { ver: -1, cnt: 0, x0: NaN, pitch: NaN, yBase: NaN, H: NaN, p: null };

    const MK_NAME = ['SLO', 'p50', 'p95', 'p99'];
    const MK_TAG = ['', '', '', ''], MK_TV = [NaN, NaN, NaN, NaN];  // expanded tags, cached on the rounded value
    const PLACED = new Float64Array(12);                              // [a0, a1, lane] × 4
    function markers(x0, x1, yTop, yBase, tagY, ex, avoidX) {
      const c = colors();
      // SLO first so it keeps the top lane next to its line; a breach is a warning (amber), not review pink
      const sx = Math.round(xOf(L.slo, x0, x1));
      pen.dashV(sx, yTop - (ex ? 6 : 0), yBase, ca(c.amber, 0.85), 2, 2);
      const fs = ex ? 9.5 : 7;
      let np = 0;
      for (let i = 0; i < 4; i++) {
        const v = i === 0 ? L.slo : i === 1 ? m50 : i === 2 ? m95 : m99;
        const col = i === 0 ? c.amber : i === 1 ? grey(0.85) : i === 2 ? grey(0.62) : m99 > L.slo ? c.amber : grey(0.75);
        const wt = i === 0 ? 700 : 600;
        const x = Math.round(xOf(v, x0, x1));
        if (i) pen.vl(x, yTop, yBase, col);
        let tag = MK_NAME[i];
        if (ex) {
          const r = i === 0 ? L.slo : Math.round(v);
          if (MK_TV[i] !== r) { MK_TV[i] = r; MK_TAG[i] = (i === 0 ? 'SLO ' : MK_NAME[i] + ' ') + istr(r); }
          tag = MK_TAG[i];
        }
        const tw = pen.tw(tag, fs, wt);
        const flip = x + tw + 3 > avoidX;
        const a0 = flip ? x - tw - 2 : x + 3, a1 = a0 + tw;
        let lane = 0;
        for (let q = 0; q < np; q++) { if (PLACED[q * 3 + 2] === lane && a0 < PLACED[q * 3 + 1] + 3 && a1 > PLACED[q * 3] - 3) { lane++; q = -1; } }
        PLACED[np * 3] = a0; PLACED[np * 3 + 1] = a1; PLACED[np * 3 + 2] = lane; np++;
        const fz = pen.px(fs), ty = tagY + lane * (fz + 2);
        pen.rect(a0 - 1, ty - fz / 2 - 1, tw + 2, fz + 2, 'rgba(16,16,16,0.88)'); // knockout over bars / CDF
        pen.text(tag, a0, ty, fs, wt, col);
      }
      return sx;
    }

    /* p99 / p50 history: rebuilt per 4 Hz sample into Path2D at scroll offset 0 (one extra sample past
       each end) and drawn translated by the sub-sample offset under a clip, so it scrolls continuously
       without re-tracing ~240 boxed coordinates every frame */
    const SP = { ver: -1, x: NaN, y: NaN, w: NaN, h: NaN, n: 0, p99: null, p50: null };
    function seriesPath(ser, x, y, w, h, n, dx, hi, tail) {
      const p = new Path2D();
      let started = false;
      for (let k = Math.max(0, HN - n - 1); k < HN; k++) {
        const v = ser.get(k);
        if (!(v > 0)) { started = false; continue; }
        const xx = x + w - (HN - 1 - k) * dx, yy = y + h - clamp(v / hi) * h;
        if (!started) { p.moveTo(xx, yy); started = true; } else p.lineTo(xx, yy);
      }
      if (tail) p.lineTo(x + w + dx, y + h - clamp(ser.last() / hi) * h);
      return p;
    }
    function sparkline(x, y, w, h, ex) {
      const c = colors();
      const ctx = pen.ctx;
      const n = ex ? HN : 120;
      const hi = Math.max(L.slo * 1.6, m99max * 1.05);
      const frac = clamp((sim.t - tickSimT) / 0.25);
      const dx = w / (n - 1);
      if (SP.ver !== latVer || SP.x !== x || SP.y !== y || SP.w !== w || SP.h !== h || SP.n !== n) {
        SP.ver = latVer; SP.x = x; SP.y = y; SP.w = w; SP.h = h; SP.n = n;
        SP.p99 = seriesPath(M99, x, y, w, h, n, dx, hi, true);
        SP.p50 = seriesPath(M50, x, y, w, h, n, dx, hi, false);
      }
      pen.dashH(x, x + w, y + h - clamp(L.slo / hi) * h, ca(c.amber, 0.75), 2, 2);
      ctx.save();
      ctx.beginPath(); ctx.rect(x, y - 2, w, h + 4); ctx.clip();
      ctx.translate(-frac * dx, 0);
      ctx.lineWidth = 1;
      ctx.strokeStyle = grey(0.82); ctx.stroke(SP.p99);
      // p50 underneath, fainter
      ctx.strokeStyle = grey(0.38); ctx.stroke(SP.p50);
      ctx.restore();
      const ly = y + h - clamp(M99.last() / hi) * h;
      pen.rect(Math.round(x + w) - 1, Math.round(ly) - 1, 3, 3, M99.last() > L.slo ? c.amber : c.hi);
      // crosshair (0.25 s per sample): own hover returns its age, else another panel's age is drawn
      if (ptr.in && ptr.x >= x && ptr.x <= x + w && ptr.y >= y && ptr.y <= y + h) { pen.vl(ptr.x, y, y + h, 'rgba(255,255,255,0.5)'); return (x + w - ptr.x) / dx * 0.25; }
      const a = xhAge('latency');
      if (a != null && a < (n - 1) * 0.25) pen.vl(x + w - a / 0.25 * dx, y, y + h, 'rgba(236,236,236,0.3)');
      return null;
    }

    function drawHeat(x, y, w, h) {
      const c = colors();
      if (!heatCv) { heatCv = document.createElement('canvas'); heatCv.width = HN; heatCv.height = NB; heatImg = heatCv.getContext('2d').createImageData(HN, NB); }
      if (heatDirty) {
        heatDirty = false;
        const d = heatImg.data;
        const pk = PL.hexToRgb(c.amber);
        const sloB = L.slo / L.binMax * NB;
        let mx = 1e-6;
        for (const f of slices) if (f) for (let b = 0; b < NB; b++) mx = Math.max(mx, f[b]);
        const off = HN - slices.length;
        for (let k = 0; k < HN; k++) {
          const f = k >= off ? slices[k - off] : null;
          for (let b = 0; b < NB; b++) {
            const row = NB - 1 - b;
            const o = (row * HN + k) * 4;
            const v = f ? Math.pow(clamp(f[b] / mx), 0.45) : 0;
            if (b >= sloB) { d[o] = 255 * pk[0] * v; d[o + 1] = 255 * pk[1] * v; d[o + 2] = 255 * pk[2] * v; }
            else { const g = 255 * v * 0.92; d[o] = g; d[o + 1] = g; d[o + 2] = g; }
            d[o + 3] = f ? 255 : 0;
          }
        }
        heatCv.getContext('2d').putImageData(heatImg, 0, 0);
      }
      const ctx = pen.ctx;
      const frac = clamp((sim.t - tickSimT) / 0.25);
      const dx = w / HN;
      // percentile traces: cached per 4 Hz sample at scroll offset 0, drawn translated (see sparkline)
      const HT = HEATP;
      if (HT.ver !== latVer || HT.x !== x || HT.y !== y || HT.w !== w || HT.h !== h) {
        HT.ver = latVer; HT.x = x; HT.y = y; HT.w = w; HT.h = h;
        for (let s = 0; s < 3; s++) {
          const ser = s === 0 ? M50 : s === 1 ? M95 : M99;
          const p = (HT.p[s] = new Path2D());
          let on = false;
          for (let k = 0; k < HN; k++) {
            const v = ser.get(k); if (!(v > 0)) { on = false; continue; }
            const xx = x + (k + 0.5) * dx, yy = y + h - clamp(v / L.binMax) * h;
            if (!on) { p.moveTo(xx, yy); on = true; } else p.lineTo(xx, yy);
          }
        }
      }
      ctx.save();
      ctx.beginPath(); ctx.rect(x, y, w, h); ctx.clip();
      ctx.imageSmoothingEnabled = false;
      ctx.drawImage(heatCv, x - frac * dx, y, w, h);
      ctx.translate(-frac * dx, 0);
      ctx.lineWidth = 1;
      for (let s = 0; s < 3; s++) { ctx.strokeStyle = s === 0 ? 'rgba(255,255,255,0.55)' : s === 1 ? 'rgba(255,255,255,0.35)' : ca(c.amber, 0.7); ctx.stroke(HT.p[s]); }
      ctx.restore();
      pen.dashH(x, x + w, y + h - clamp(L.slo / L.binMax) * h, ca(c.amber, 0.8), 3, 3);
      const bootX = x + w - ((sim.t - bootT) / 0.25 + frac) * dx;
      if (bootX > x + 2) { pen.dashVD(bootX, y, y + h, 'rgba(255,255,255,0.35)', 2, 3); pen.label('BOOT', bootX + 4, y + 8, 7.5, c.faint); }
    }
    const HEATP = { ver: -1, x: NaN, y: NaN, w: NaN, h: NaN, p: [null, null, null] };

    PL.panel('latency', {
      // scrolls with time: redrawn every display frame (cached paths + strings keep frame() ≈ 0.1 ms), so it
      // moves sub-pixel smoothly next to the 60 fps stage instead of in 2-frame steps
      fps: 60,
      init(api) {
        colors();
        cv = PL.panelCanvas(api.body);
        pen = new Pen(cv);
        ptr = trackPointer(api);
        SY = synthLatency();
        M50 = mirrorSeries(S.p50, (k) => SY.p50[k], 40); M95 = mirrorSeries(S.p95, (k) => SY.p95[k], 40); M99 = mirrorSeries(S.p99, (k) => SY.p99[k], 40);
        backfill();
        bootT = sim.t;
        lastI = S.p99.i; lastN = L.n; tickSimT = sim.t; lastReal = PL.time.real;
        for (let b = 0; b < NB; b++) { disp[b] = L.hist[b]; peak[b] = L.hist[b]; }
        scale = Math.max(1, L.histMax);
        m50 = L.p50; m95 = L.p95; m99 = L.p99;
        computeStats();
        m99max = M99.max();
        PL.bus.on('alert', (e) => { if (e && /p99|latency/i.test(e.text || '')) { alertT = PL.time.real; alertTxt = e.text; alerts++; } });
      },
      expand(on, api) { heatDirty = true; api.invalidate(); },
      frame(dt, t, api) {
        const c = colors();
        const now = PL.time.real;
        const rdt = Math.min(0.25, Math.max(0, now - lastReal)); lastReal = now;
        tick();
        // ease toward the 4 Hz histogram; peak-hold decays slowly
        const ke = 1 - Math.exp(-rdt * 9);
        let hmax = 1;
        for (let b = 0; b < NB; b++) {
          disp[b] += (L.hist[b] - disp[b]) * ke;
          peak[b] = Math.max(disp[b], peak[b] - rdt * scale * 0.06);
          hmax = Math.max(hmax, L.hist[b]);
        }
        scale = scale ? PL.damp(scale, hmax * 1.08, 2.5, rdt) : hmax;
        m50 = PL.damp(m50, L.p50, 6, rdt); m95 = PL.damp(m95, L.p95, 6, rdt); m99 = PL.damp(m99, L.p99, 6, rdt);

        pen.begin();
        const w = cv.w, h = cv.h, ex = api.expanded;
        // compact type grows a little on big decks (2K+ screens) instead of leaving empty gutters
        const k = (pen.k = ex ? 1 : clamp(Math.min(w / 250, h / 100), 1, 1.3));
        const alertOn = now - alertT < 3;

        xhOwn = null;
        if (!ex) {
          // histogram (left) | readouts + p99 history (right column). Units live in the column ('ms' header)
          // so values never shrink below the 7 px floor.
          const fs = 7.5;
          const bw = Math.round(clamp(w * 0.29, 60, 96 * k));
          const bx = w - bw;
          const x0 = 0, x1 = bx - 9;
          const yTop = Math.round(12 * k), yBase = Math.round(h - 11 * k);
          const lh = 9.6 * k;
          let hvBin = -1;
          if (ptr.in && ptr.y > yTop - 4 && ptr.y < yBase + 6 && ptr.x < x1 + 2) hvBin = clamp(Math.floor((ptr.x - x0) / ((x1 - x0) / NB)), 0, NB - 1);
          drawHist(x0, x1, yTop, yBase, false, hvBin);
          markers(x0, x1, yTop, yBase, 4 * k, false, x1 + 4);
          pen.vl(bx - 5, 0, h, '#1b1b1b');
          // short decks drop MAX before the p99 history loses its height
          const nRows = yBase - (4 * k + lh * 3.5 + 6) < 14 ? 3 : 4;
          for (let i = 0; i < nRows; i++) {
            const v = i === 0 ? L.p50 : i === 1 ? L.p95 : i === 2 ? L.p99 : st.max || L.max;
            const col = i < 2 ? c.fg2 : i === 2 ? (L.p99 > L.slo ? c.amber : c.hi) : c.dim;
            const yy = 4 * k + i * lh;
            pen.label(ROW_LAB[i], bx, yy, 7, i === 2 && L.p99 > L.slo ? ca(c.amber, 0.8) : c.faint);
            pen.text(istr(Math.round(v)), w, yy, fs, ROW_WT[i], col, 'right');
          }
          const spY = 4 * k + lh * (nRows - 0.5) + 6;
          if (yBase - spY >= 8) xhOwn = sparkline(bx, spY, bw - 3, yBase - spY, false);
          pen.hl(bx, w, yBase, '#2a2a2a');
          pen.text(bw >= 80 * k ? 'p99 ms · 30s' : 'p99 · ms', w, h - 4.5 * k, 7, 400, c.faint, 'right');
          // axis
          pen.hl(x0, x1, yBase, '#2a2a2a');
          for (let ms = 0; ms <= L.binMax; ms += 50) {
            const x = Math.round(xOf(ms, x0, x1));
            pen.vl(x, yBase + 1, yBase + (ms % 100 ? 2 : 3), grey(0.32));
          }
          const step = x1 < 170 ? 300 : 200;
          if (binMaxV !== L.binMax) { binMaxV = L.binMax; binMaxS = L.binMax + 'ms'; binMaxS2 = L.binMax + ' ms'; binMaxGe = '≥' + L.binMax; }
          for (let ms = 0; ms <= L.binMax; ms += step) {
            const x = xOf(ms, x0, x1);
            pen.text(ms === L.binMax ? binMaxS : istr(ms), Math.min(x, x1), h - 4.5 * k, 7, 400, c.faint, ms === 0 ? 'left' : ms === L.binMax ? 'right' : 'center');
          }
          if (hvBin >= 0 && hvBin < NB) {
            const cnt = Math.min(L.n, L.samples.length) || 1;
            const lo = hvBin * L.binMax / NB, hi = lo + L.binMax / NB;
            api._mk = undefined;
            setMeta(api, [`${lo.toFixed(0)}–${hi.toFixed(0)} ms · ${L.hist[hvBin]} · ${(L.hist[hvBin] / cnt * 100).toFixed(1)}%`, `${lo.toFixed(0)}–${hi.toFixed(0)} ms · ${L.hist[hvBin]}`], c.fg2);
          } else if (alertOn) { if (metaKey(api, alertTxt)) setMeta(api, [alertTxt, alertTxt.replace(/ > SLO.*$/, ' > SLO'), 'SLO breach'], c.amber); }
          else { const r = Math.round(rate); if (metaKey(api, r * 4096 + st.n)) setMeta(api, [`${r} req/s · n ${st.n}`, `${r} req/s`]); }
        } else {
          // ---------------- expanded: landscape = histogram + heatmap | readouts column;
          // phone = everything stacked (histogram, heatmap, percentiles, stats in two columns, p99 history)
          const fs = 10;
          const narrow = w < 560;
          const leftW = narrow ? w - 34 : Math.round(w * 0.64);
          const gx = 40, x0 = gx, x1 = leftW;
          const yTop = 34, yBase = narrow ? Math.round(clamp(h * 0.27, 150, 260)) : Math.round(h * 0.5);
          let hvBin = -1;
          if (ptr.in && ptr.y > yTop && ptr.y < yBase + 8 && ptr.x >= x0 && ptr.x < x1) hvBin = Math.floor((ptr.x - x0) / ((x1 - x0) / NB));
          const XTx = expandedText(c);
          if (binMaxV !== L.binMax) { binMaxV = L.binMax; binMaxS = L.binMax + 'ms'; binMaxS2 = L.binMax + ' ms'; binMaxGe = '≥' + L.binMax; }
          pen.label(narrow ? XTx.distN : XTx.dist, x0, 8, 8.5, c.dim);
          // y grid (counts) + right CDF ticks
          const H = yBase - yTop;
          for (let g = 0; g <= 4; g++) {
            const yy = yBase - g / 4 * H;
            pen.hl(x0, x1, yy, g ? '#191919' : '#2a2a2a');
            pen.text(istr(Math.round(scale * g / 4)), x0 - 6, yy, 8.5, 400, c.faint, 'right');
            pen.text(PCT_LAB[g], x1 + 6, yy, 8.5, 400, c.faint, 'left');
          }
          drawHist(x0, x1, yTop, yBase, true, hvBin);
          if (L.hist[NB - 1] > 0) {
            const ox = Math.round(x0 + (NB - 0.5) * (x1 - x0) / NB);
            const oy = yBase - clamp(disp[NB - 1] / scale) * (yBase - yTop);
            pen.text(binMaxGe, ox, oy - 8, 8, 600, c.amber, 'center');
          }
          markers(x0, x1, yTop, yBase, 20, true, x1);
          for (let ms = 0; ms <= L.binMax; ms += 25) {
            const x = Math.round(xOf(ms, x0, x1));
            pen.vl(x, yBase + 1, yBase + (ms % 100 ? 3 : 6), grey(ms % 100 ? 0.25 : 0.4));
            if (ms % (narrow ? 200 : 100) === 0) pen.text(ms === L.binMax ? binMaxS2 : istr(ms), x, yBase + 14, 9, 400, c.dim, ms === 0 ? 'left' : ms === L.binMax ? 'right' : 'center');
          }
          if (hvBin >= 0 && hvBin < NB) {
            const cnt = Math.min(L.n, L.samples.length) || 1;
            const lo = hvBin * L.binMax / NB;
            const bx = Math.round(x0 + (hvBin + 0.5) * (x1 - x0) / NB);
            const s2 = `${lo.toFixed(1)}–${(lo + L.binMax / NB).toFixed(1)} ms · ${L.hist[hvBin]} req · ${(L.hist[hvBin] / cnt * 100).toFixed(1)}%`;
            const tw = pen.tw(s2, 9, 500) + 10;
            const tx = clamp(bx - tw / 2, x0, x1 - tw);
            pen.rect(tx, yTop - 2, tw, 15, 'rgba(14,14,14,0.95)'); pen.box(tx, yTop - 2, tw, 15, '#3a3a3a', 0);
            pen.text(s2, tx + 5, yTop + 5.5, 9, 500, c.hi);
          }
          // heatmap
          const hy0 = yBase + 46, hy1 = narrow ? hy0 + Math.round(clamp(h * 0.16, 90, 170)) : h - 22;
          pen.label(x1 - x0 > 600 ? 'LATENCY OVER TIME · 45 S · ONE 4 HZ HISTOGRAM PER COLUMN' : 'LATENCY OVER TIME · 45 S', x0, hy0 - 14, 8.5, c.dim);
          for (let ms = 0; ms <= L.binMax; ms += 200) { const yy = hy1 - ms / L.binMax * (hy1 - hy0); pen.text(istr(ms), x0 - 6, yy, 8.5, 400, c.faint, 'right'); }
          drawHeat(x0, hy0, x1 - x0, hy1 - hy0);
          pen.box(x0, hy0, x1 - x0, hy1 - hy0, '#262626', 0);
          {
            // crosshair: one column per 0.25 s
            const dx = (x1 - x0) / HN;
            if (ptr.in && ptr.x >= x0 && ptr.x <= x1 && ptr.y >= hy0 && ptr.y <= hy1) { xhOwn = (x1 - ptr.x) / dx * 0.25; pen.vl(ptr.x, hy0, hy1, 'rgba(255,255,255,0.5)'); }
            else { const a = xhAge('latency'); if (a != null && a < 45) pen.vl(x1 - a / 0.25 * dx, hy0, hy1, 'rgba(236,236,236,0.3)'); }
          }
          for (let s2 = 0; s2 <= 45; s2 += 5) {
            const xx = x1 - s2 / 45 * (x1 - x0);
            pen.vl(xx, hy1, hy1 + 3, grey(0.3));
            if (s2 % 15 === 0) pen.text(HEAT_AX[s2], xx, hy1 + 12, 8.5, 400, c.faint, s2 === 45 ? 'left' : s2 ? 'center' : 'right');
          }
          if (x1 - x0 > 600) {
            const lgx = x1 - 200;
            for (let i = 0; i < 3; i++) { pen.rect(lgx + i * 64, hy0 - 15, 12, 1, i === 0 ? 'rgba(255,255,255,0.7)' : i === 1 ? 'rgba(255,255,255,0.45)' : c.amber); pen.text(LEG_N[i], lgx + i * 64 + 16, hy0 - 14.5, 8.5, 500, c.dim); }
          }
          // ---------------- readouts: right column (landscape) or under the heatmap (phone)
          const rx = narrow ? 0 : leftW + 54, rw = w - rx, ry = narrow ? hy1 + 34 : 0;
          pen.label('PERCENTILES', rx, ry + 8, 8.5, c.dim);
          const bsz = clamp(rw / 3 / 3.6, 14, 22);
          for (let i = 0; i < 3; i++) {
            const v = i === 0 ? L.p50 : i === 1 ? L.p95 : L.p99, col = i < 2 ? c.fg : L.p99 > L.slo ? c.amber : c.hi;
            const bx = rx + i * (rw / 3), vs = istr(Math.round(v));
            pen.label(ROW_LAB[i], bx, ry + 26, 8.5, c.faint);
            pen.text(vs, bx, ry + 46, bsz, 800, col);
            pen.text('ms', bx + pen.tw(vs, bsz, 800) + 3, ry + 50, 9, 400, c.faint);
          }
          const tbl = XTx.rows;
          const tlh = 17, cols2 = narrow ? 2 : 1, cw2 = (rw - (cols2 - 1) * 20) / cols2, perCol = Math.ceil(tbl.length / cols2);
          for (let i = 0; i < tbl.length; i++) {
            const row = tbl[i];
            const ci = Math.floor(i / perCol), yy = ry + 78 + (i % perCol) * tlh, cx = rx + ci * (cw2 + 20);
            if (i === 8 && !narrow) pen.hl(rx, w, yy - tlh / 2, '#222');
            pen.text(row[0], cx, yy, narrow ? 9.5 : fs, 400, c.dim);
            pen.text(row[1], cx + cw2, yy, narrow ? 9.5 : fs, 600, row[2], 'right');
          }
          const spY = ry + 78 + perCol * tlh + 18;
          pen.label('P99 / P50 · 45 S', rx, spY, 8.5, c.dim);
          const spH = Math.max(40, Math.min(90, (h - spY) * (narrow ? 0.5 : 0.3)));
          if (spY + 14 + spH < h + 2) {
            const own = sparkline(rx, spY + 14, rw - 30, spH, true);
            if (own != null) xhOwn = own;
            const hi = Math.max(L.slo * 1.6, m99max * 1.05), y1s = spY + 14 + spH;
            pen.text('slo', w, y1s - clamp(L.slo / hi) * spH, 8, 600, c.amber, 'right');
            pen.text(istr(Math.round(M99.last())), w, y1s - clamp(M99.last() / hi) * spH - 1, 8, 700, M99.last() > L.slo ? c.amber : c.hi, 'right');
            pen.text(istr(Math.round(M50.last())), w, y1s - clamp(M50.last() / hi) * spH, 8, 400, c.dim, 'right');
          }
          const sy = spY + 14 + spH + 30;
          const nSlow = Math.max(0, Math.floor((h - sy - 16) / 16));
          if (nSlow > 1) {
            pen.label(XTx.slow, rx, sy, 8.5, c.dim);
            const list = slowest();
            const nl = Math.min(list.length, nSlow, 12);
            const vmax = Math.max(1, list.length ? list[0].v : 1);
            const full = rw >= 330;
            for (let i = 0; i < nl; i++) {
              const q = list[i];
              const yy = sy + 18 + i * 16;
              const over = q.v > L.slo;
              let ox = rx;
              if (full) { pen.text(q.id, rx, yy, 9, 400, c.faint); ox = rx + 52; }
              pen.text(pen.fit(q.op, (full ? 116 : rw - 96), 9, 500), ox, yy, 9, 500, over ? c.fg2 : c.dim);
              if (full) {
                const bx0 = rx + 170, bw = Math.max(20, rw - 170 - 92);
                pen.rect(bx0, yy - 1, bw, 2, '#1a1a1a');
                pen.rect(bx0, yy - 1, Math.max(1, Math.round(bw * q.v / vmax)), 2, over ? ca(c.amber, 0.8) : grey(0.5));
              }
              pen.text(q.agoS, w - 50, yy, 8.5, 400, c.faint, 'right');
              pen.text(q.vS, w, yy, 9, over ? 700 : 400, over ? c.amber : c.fg2, 'right');
            }
          }
          if (alertOn) { if (metaKey(api, -1e9 - alerts)) setMeta(api, [alertTxt, 'SLO breach'], c.amber); }
          else { const r = Math.round(rate); if (metaKey(api, -1 - (r * 4096 + st.n))) setMeta(api, [`${r} req/s · n ${st.n} · binMax ${L.binMax} ms`, `${r} req/s · n ${st.n}`]); }
        }
        xhEmit('latency', xhOwn);
        footAcc += rdt;
        if (footAcc > 0.5) {
          footAcc = 0;
          const parts = [
            ['apdex ', null], [st.apdex.toFixed(2), st.apdex < 0.85 ? c.amber : c.fg2],
            [' · slo ', null], [(st.ok * 100).toFixed(1) + '%', st.ok < 0.99 ? c.amber : c.green],
            [' · burn ', null], [st.burn.toFixed(1) + '×', st.burn > 1 ? c.amber : c.fg2],
          ];
          if (ex || w >= 228) parts.push([' · σ ', null], [st.sd.toFixed(0) + 'ms', c.fg2]);
          setFoot(api, parts);
        }
      },
    });
  })();

  /* ================================================================ NETWORK / PACKET FLOW */
  (function netioPanel() {
    const N = sim.net, S = sim.series;
    const SN = S.rx.n;
    const LO = 2.5e5, HI = 1e8, DEC = Math.log10(HI / LO);
    const lv = (v) => clamp(Math.log10(Math.max(v, LO) / LO) / DEC);
    let cv = null, pen = null, ptr = null;
    let conns = [];
    let order = [], orderAcc = 9;
    let lastI = -1, tickSimT = 0, absTick = 0, lastDrops = 0, lastPkts = 0, pps = 0, lastReal = 0, footAcc = 9;
    const drops = [];               // absTick of each drop
    let peakRx = 0;
    let MRX = null, MTX = null;     // rx / tx mirrors (pre-boot head reconstructed)
    const SYN = { rx: null, tx: null };

    function initConns() {
      let wsum = 0; for (const c of N.conns) wsum += c.w + 0.05;
      conns = N.conns.map((c, k) => ({ k, c, rx: c.rx, tx: c.tx, y: NaN, hist: new PL.Series(120, 0), tot: ((c.w + 0.05) / wsum) * (N.rxTotal + N.txTotal), st: c.state, stT: -99,
        rxS: '', txS: '', totS: '', hp: null, hpVer: -1, hpW: NaN, hpH: NaN, hpX: NaN }));
      order = conns.slice().sort((a, b) => (b.rx + b.tx) - (a.rx + a.tx)).map((o) => o.k);
      connText();
    }
    /** row strings change only on the 4 Hz tick (rates are eased there), so they are formatted there */
    function connText() { for (const o of conns) { o.rxS = fmtRate(o.rx); o.txS = fmtRate(o.tx); o.totS = fmtBytes(o.tot); } }
    let netVer = 0;                 // bumped per 4 Hz tick: cached paths / strings key on it
    function tick() {
      if (S.rx.i === lastI) return;
      let steps = lastI < 0 ? 1 : (S.rx.i - lastI + SN) % SN;
      const gap = sim.t - tickSimT;
      if (gap > SN * 0.25 * 0.8) steps = Math.round(gap / 0.25);
      lastI = S.rx.i; tickSimT = sim.t; absTick += steps;
      if (steps >= SN * 0.8) { MRX = mirrorSeries(S.rx, (k) => SYN.rx[k]); MTX = mirrorSeries(S.tx, (k) => SYN.tx[k]); }
      else { mirrorPush(MRX, S.rx, steps); mirrorPush(MTX, S.tx, steps); }
      for (const o of conns) {
        o.rx = lerp(o.rx, o.c.rx, 0.18); o.tx = lerp(o.tx, o.c.tx, 0.18);
        for (let q = Math.min(steps, o.hist.n); q > 0; q--) o.hist.push(o.c.rx + o.c.tx);
        o.tot += (o.c.rx + o.c.tx) * 0.25 * steps;
        if (o.c.state !== o.st) { o.st = o.c.state; o.stT = PL.time.real; }
      }
      if (N.drops > lastDrops) { for (let d = lastDrops; d < N.drops; d++) drops.push(absTick); lastDrops = N.drops; while (drops.length > 40) drops.shift(); }
      const dp = N.pkts - lastPkts; lastPkts = N.pkts;
      if (steps > 0 && dp >= 0) pps = lerp(pps || dp / (0.25 * steps), dp / (0.25 * steps), 0.3);
      peakRx = MRX.max();
      netVer++;
      connText();
    }
    const score = (o) => o.rx + o.tx;
    /* The flow chart only changes on the 4 Hz tick and otherwise scrolls: the areas are built once per tick
       into Path2D at scroll offset 0 (the newest edge extended one sample past the right edge) and drawn
       translated by the sub-tick offset under the same clip — the old per-frame trace re-built ~720 boxed
       lineTo coordinates every frame. */
    const LRX = new Float64Array(SN), LTX = new Float64Array(SN);   // log-scale level per sample
    const BURST = new Int16Array(SN);                               // sample indices of > 10 MB/s bursts
    const CH = { ver: -1, x0: NaN, x1: NaN, mid: NaN, hh: NaN, nb: 0, rxF: null, rxS: null, txF: null, txS: null, gRx: null, gTx: null, gMid: NaN, gHh: NaN };
    const DEC_D = [1e6, 1e7, 1e8], DEC_LAB = ['1M', '10M', '100M'], DEC_LV = DEC_D.map((d) => lv(d));
    function areaPaths(lvs, sign, x1, mid, hh, dx) {
      const n = SN, xr = x1 + 1 + dx;
      const f = new Path2D(), s = new Path2D();
      f.moveTo(x1 - (n - 1) * dx, mid);
      for (let k = 0; k < n; k++) { const xx = x1 - (n - 1 - k) * dx, yy = mid - sign * lvs[k] * hh; f.lineTo(xx, yy); if (k) s.lineTo(xx, yy); else s.moveTo(xx, yy); }
      const yl = mid - sign * lvs[n - 1] * hh;
      f.lineTo(xr, yl); f.lineTo(xr, mid); f.closePath();
      s.lineTo(xr, yl);
      return [f, s];
    }
    function chartPaths(ctx, x0, x1, mid, hh, dx) {
      if (CH.ver === netVer && CH.x0 === x0 && CH.x1 === x1 && CH.mid === mid && CH.hh === hh) return;
      CH.ver = netVer; CH.x0 = x0; CH.x1 = x1; CH.mid = mid; CH.hh = hh;
      let nb = 0;
      for (let k = 0; k < SN; k++) { const r = MRX.get(k); LRX[k] = lv(r); LTX[k] = lv(MTX.get(k)); if (r > 1e7) BURST[nb++] = k; }
      CH.nb = nb;
      let p = areaPaths(LRX, 1, x1, mid, hh, dx); CH.rxF = p[0]; CH.rxS = p[1];
      p = areaPaths(LTX, -1, x1, mid, hh, dx); CH.txF = p[0]; CH.txS = p[1];
      if (CH.gMid !== mid || CH.gHh !== hh) {
        CH.gMid = mid; CH.gHh = hh;
        // fill fades toward the baseline so the log floor never reads as a solid slab
        const grad = (sign, fillA) => {
          const g = ctx.createLinearGradient(0, mid, 0, mid - sign * hh);
          g.addColorStop(0, 'rgba(232,232,232,0)');
          g.addColorStop(0.35, `rgba(232,232,232,${(fillA * 0.45).toFixed(3)})`);
          g.addColorStop(1, `rgba(232,232,232,${fillA.toFixed(3)})`);
          return g;
        };
        CH.gRx = grad(1, 0.2); CH.gTx = grad(-1, 0.12);
      }
    }
    const HVR = { k: 0, ago: 0, rx: 0, tx: 0 };   // hovered sample (reused)

    function drawChart(x0, y0, x1, y1, ex, hoverX) {
      const c = colors();
      const ctx = pen.ctx;
      const mid = Math.round((y0 + y1) / 2);
      const hh = (y1 - y0) / 2 - 1;
      const n = SN;
      const dx = (x1 - x0) / (n - 1);
      const frac = clamp((sim.t - tickSimT) / 0.25);
      const dpr = cv.dpr;
      chartPaths(ctx, x0, x1, mid, hh, dx);
      // decade grid
      for (let i = 0; i < 3; i++) {
        const yy = DEC_LV[i] * hh, lab = DEC_LAB[i];
        pen.dashH(x0, x1, mid - yy, '#1f1f1f', 1, 2);
        pen.dashH(x0, x1, mid + yy, '#1a1a1a', 1, 2);
        if (ex) { pen.text(lab, x1 + 6, mid - yy, 8.5, 400, c.faint); pen.text(lab, x1 + 6, mid + yy, 8.5, 400, c.faint); }
        else if (mid - yy > y0 + 4 && DEC_D[i] < HI) pen.text(lab, x1 + 3, mid - yy, 7, 400, '#5a5a5a');
      }
      // time grid (every 5 s, scrolling by device pixels)
      for (let k = n - 1; k >= 0; k--) {
        const ab = absTick - (n - 1 - k);
        if (ab % 20) continue;
        const xx = x1 - (n - 1 - k + frac) * dx;
        if (xx < x0) break;
        pen.vlD(xx, y0, y1, '#161616');
      }
      ctx.save();
      ctx.beginPath(); ctx.rect(x0, y0 - 1, x1 - x0 + 1, y1 - y0 + 2); ctx.clip();
      ctx.save();
      ctx.translate(-frac * dx, 0);
      ctx.lineWidth = 1;
      ctx.fillStyle = CH.gRx; ctx.fill(CH.rxF);
      ctx.strokeStyle = 'rgba(232,232,232,0.8)'; ctx.stroke(CH.rxS);
      ctx.fillStyle = CH.gTx; ctx.fill(CH.txF);
      ctx.strokeStyle = 'rgba(232,232,232,0.48)'; ctx.stroke(CH.txS);
      ctx.restore();
      // bursts (> 10 MB/s): bright cap ticks
      for (let q = 0; q < CH.nb; q++) { const k = BURST[q]; pen.rect(snapD(x1 - (n - 1 - k + frac) * dx, dpr), Math.round(mid - LRX[k] * hh) - 1, 1, 2, c.hi); }
      ctx.restore();
      pen.hl(x0, x1 + 1, mid, '#3a3a3a');
      // drops
      let lastLab = 1e9;
      for (let q = drops.length - 1; q >= 0; q--) {
        const k = n - 1 - (absTick - drops[q]);
        if (k < 0) break;
        const xx = snapD(x1 - (n - 1 - k + frac) * dx, dpr);
        if (xx < x0) break;
        pen.rect(xx, mid - 3, 1, 7, c.pink);
        if (ex && lastLab - xx > 34) { pen.text('drop', xx + 3, mid + 8, 8, 500, c.pink); lastLab = xx; }
      }
      // live heads
      pen.rect(Math.round(x1) - 1, Math.round(mid - LRX[n - 1] * hh) - 1, 3, 3, c.hi);
      pen.rect(Math.round(x1) - 1, Math.round(mid + LTX[n - 1] * hh) - 1, 3, 3, c.fg2);
      // shared crosshair from another panel (0.25 s per sample)
      { const a = xhAge('netio'); if (a != null && (hoverX == null || hoverX < x0 || hoverX > x1) && a < (n - 1) * 0.25) pen.vl(x1 - (a / 0.25 - frac) * dx - frac * dx, y0, y1, 'rgba(236,236,236,0.3)'); }
      // hover crosshair
      if (hoverX != null && hoverX >= x0 && hoverX <= x1) {
        const k = clamp(Math.round(n - 1 - frac - (x1 - hoverX) / dx), 0, n - 1);
        const xx = Math.round(x1 - (n - 1 - k + frac) * dx);
        pen.vl(xx, y0, y1, 'rgba(255,255,255,0.35)');
        pen.rect(xx - 1, Math.round(mid - LRX[k] * hh) - 1, 3, 3, c.hi);
        pen.rect(xx - 1, Math.round(mid + LTX[k] * hh) - 1, 3, 3, c.fg2);
        HVR.k = k; HVR.ago = (n - 1 - k + frac) * 0.25; HVR.rx = MRX.get(k); HVR.tx = MTX.get(k);
        return HVR;
      }
      return null;
    }

    const RD = { rx: { v: NaN, s: '' }, tx: { v: NaN, s: '' } };   // readout strings, re-formatted on change
    function readout(x, y, dir, v, ex) {
      const c = colors();
      const fsL = ex ? 9 : 7, fsV = ex ? 13 : 8.2;
      const lab = dir === 'rx' ? '↓ RX' : '↑ TX';
      const R = RD[dir];
      if (R.v !== v) { R.v = v; R.s = fmtBps(v); }
      const val = R.s;
      const wL = pen.tw(lab, fsL, 500, 0.08) + 4, wV = pen.tw(val, fsV, 700);
      pen.rect(x - 2, y - pen.px(fsV) / 2 - 2, wL + wV + 7, pen.px(fsV) + 4, ex ? 'rgba(14,14,14,0.94)' : 'rgba(16,16,16,0.94)');
      pen.label(lab, x, y, fsL, dir === 'rx' ? c.dim : c.faint);
      pen.text(val, x + wL + 2, y + 0.5, fsV, 700, dir === 'rx' ? c.hi : c.fg2);
    }

    const STATE_S = { ESTAB: 'ESTAB', SYN_SENT: 'SYN', TIME_WAIT: 'T_WAIT', CLOSE_WAIT: 'C_WAIT' };
    const NET_AX = [];
    for (let s = 0; s <= 45; s += 5) NET_AX[s] = s ? '-' + s + 's' : 'now';
    const HEAD_N = ['PROTO', 'LOCAL', 'REMOTE', 'STATE', 'RX/S', 'TX/S', 'SHARE', 'HISTORY 30S', 'TOTAL'];
    const HEAD_K = ['proto', 'local', 'remote', 'state', 'rx', 'tx', 'share', 'hist', ''];
    const HEAD_R = [0, 0, 0, 0, 1, 1, 0, 0, 1];
    const IFS = { ver: -1, rows: null };
    /** expanded interface stats: every input changes on the 4 Hz tick, so the strings are built there */
    function ifaceStats(c) {
      if (IFS.ver === netVer && IFS.rows) return IFS.rows;
      IFS.ver = netVer;
      const tcp = conns.filter((o) => o.c.proto === 'tcp').length;
      const states = {};
      for (const o of conns) states[o.c.state] = (states[o.c.state] || 0) + 1;
      IFS.rows = [
        ['rx now', fmtBps(N.rx), c.hi], ['tx now', fmtBps(N.tx), c.fg2], ['rx peak 45s', fmtBps(peakRx), c.fg2],
        ['rx avg 45s', fmtBps(MRX.mean()), c.fg2], ['tx avg 45s', fmtBps(MTX.mean()), c.fg2],
        ['packets/s', PL.si(pps, 1), c.fg2], ['avg packet', '1.40 kB', c.dim], ['packets', PL.si(N.pkts, 2), c.fg2],
        ['drops', String(N.drops), N.drops ? c.pink : c.dim], ['rx total', fmtBytes(N.rxTotal), c.fg2], ['tx total', fmtBytes(N.txTotal), c.fg2],
        ['tcp / udp', `${tcp} / ${conns.length - tcp}`, c.fg2],
        ['states', Object.keys(states).map((k) => `${STATE_S[k] || k} ${states[k]}`).join(' · '), c.dim],
      ];
      return IFS.rows;
    }

    PL.panel('netio', {
      // scrolls with time: redrawn every display frame (cached paths + strings keep frame() ≈ 0.1 ms), so it
      // moves sub-pixel smoothly next to the 60 fps stage instead of in 2-frame steps
      fps: 60,
      init(api) {
        colors();
        cv = PL.panelCanvas(api.body);
        pen = new Pen(cv);
        ptr = trackPointer(api);
        initConns();
        {
          // head before the warm-up: the sim's own rate model (busy share of working agents, bursts)
          const r = PL.mulberry32(0x5e7);
          let bs = 0, bn = 0; for (let k = 0; k < S.active.n; k++) { const v = S.active.get(k); if (v > 0) { bs += v; bn++; } }
          const busy = bn ? bs / bn : 0.7;
          SYN.rx = new Float32Array(SN); SYN.tx = new Float32Array(SN);
          for (let k = 0; k < SN; k++) {
            const b = clamp(busy + 0.15 * PL.noise1(k * 0.05, 919));
            SYN.rx[k] = (2.2e6 + b * 14e6) * (0.5 + r()) + (r() < 0.08 ? 10e6 + r() * 38e6 : 0);
            SYN.tx[k] = (0.4e6 + b * 3.5e6) * (0.5 + r()) + (r() < 0.05 ? 4e6 + r() * 8e6 : 0);
          }
        }
        MRX = mirrorSeries(S.rx, (k) => SYN.rx[k]); MTX = mirrorSeries(S.tx, (k) => SYN.tx[k]);
        // per-connection history before boot: the sim's own split (share × (0.6 + 0.8 r)) of the mirrored totals
        { let wsum = 0; for (const c of N.conns) wsum += c.w + 0.05;
          const r = PL.mulberry32(0x7e7);
          for (const o of conns) { const sh = (o.c.w + 0.05) / wsum; for (let k = MRX.n - o.hist.n; k < MRX.n; k++) o.hist.push((MRX.get(k) + MTX.get(k)) * sh * (0.6 + 0.8 * r())); } }
        lastI = S.rx.i; tickSimT = sim.t; lastDrops = N.drops; lastPkts = N.pkts; lastReal = PL.time.real;
        pps = (N.rx + N.tx) / 1400;
        peakRx = MRX.max();
      },
      expand(on, api) { for (const o of conns) o.y = NaN; api.invalidate(); },
      frame(dt, t, api) {
        const c = colors();
        const now = PL.time.real;
        const rdt = Math.min(0.25, Math.max(0, now - lastReal)); lastReal = now;
        tick();
        // calm re-ordering: every 1.5 s one bottom-up bubble pass; a row only overtakes on a clear (> 25 %) lead
        orderAcc += rdt;
        if (orderAcc > 1.5) {
          orderAcc = 0;
          const next = order.slice();
          for (let i = next.length - 1; i > 0; i--) {
            if (score(conns[next[i]]) > score(conns[next[i - 1]]) * 1.25) { const t2 = next[i]; next[i] = next[i - 1]; next[i - 1] = t2; }
          }
          order = next;
        }
        pen.begin();
        const w = cv.w, h = cv.h, ex = api.expanded;
        const k = (pen.k = ex ? 1 : clamp(Math.min(w / 250, h / 100), 1, 1.3)); // compact type grows on big decks
        let estab = 0; for (let q = 0; q < conns.length; q++) { const cc = conns[q].c; if (cc.state === 'ESTAB' && cc.proto === 'tcp') estab++; } // UDP is stateless
        let hv = null;

        if (!ex) {
          const tall = h > 130;
          const rowH = (tall ? 11 : 10) * k;
          // short decks keep the flow chart ≥ 30 px tall (the rx / tx readouts need it) and list fewer rows
          const nRows = tall ? Math.min(conns.length, Math.max(4, Math.floor((h * 0.5) / rowH) - 1)) : clamp(Math.floor((h - 35 * k) / rowH), 1, 4);
          const tblH = nRows * rowH + (tall ? rowH : 0);
          const chartY1 = h - tblH - 5;
          const gutR = Math.round(pen.tw('10M', 7) + 5); // decade labels sit right of the plot, not on the trace
          hv = drawChart(0, 0, w - 1 - gutR, chartY1, false, ptr.in && ptr.y < chartY1 ? ptr.x : null);
          readout(1, 5 * k, 'rx', hv ? hv.rx : N.rx, false);
          readout(1, chartY1 - 5 * k, 'tx', hv ? hv.tx : N.tx, false);
          pen.hl(0, w, chartY1 + 2, '#1e1e1e');
          // table
          const fs = 7;
          const chw = pen.cw(fs, 400);
          let ty = chartY1 + 5;
          const xTx = w, xRx = w - Math.round(chw * 5 + 5), xSt = xRx - Math.round(chw * 10.5 + 4);
          if (tall) {
            pen.label('PROTO REMOTE', 4, ty + rowH / 2, 7, c.faint);
            pen.label('STATE', xSt, ty + rowH / 2, 7, c.faint);
            pen.label('RX/S', xRx, ty + rowH / 2, 7, c.faint, 'right');
            pen.label('TX/S', xTx, ty + rowH / 2, 7, c.faint, 'right');
            ty += rowH;
          }
          let maxR = 1; for (let q = 0; q < conns.length; q++) maxR = Math.max(maxR, score(conns[q]));
          for (let i = 0; i < order.length; i++) {
            const o = conns[order[i]];
            const target = ty + i * rowH;
            o.y = isNaN(o.y) ? target : PL.damp(o.y, target, 14, rdt);
            if (i >= nRows && o.y > ty + nRows * rowH - 2) continue;
            const yy = o.y + rowH / 2;
            if (yy > h - 2) continue;
            const est = o.c.state === 'ESTAB', udp = o.c.proto === 'udp';
            const fresh = clamp(1 - (now - o.stT) / 1.5);
            const share = score(o) / maxR;
            pen.rect(0, Math.round(o.y) + 1, Math.max(1, Math.round(share * w)), rowH - 2, est ? 'rgba(255,255,255,0.045)' : 'rgba(255,255,255,0.022)');
            pen.rect(0, Math.round(o.y) + 1, 1, rowH - 2, est ? grey(0.5) : grey(0.22));
            pen.text(o.c.proto, 4, yy, fs, 400, est ? c.dim : c.faint);
            pen.text(pen.fit(o.c.remote, xSt - 26, fs, est ? 500 : 400), 4 + chw * 4, yy, fs, est ? 500 : 400, est ? (i === 0 ? c.hi : c.fg2) : c.faint);
            pen.text(udp ? '—' : STATE_S[o.c.state] || o.c.state, xSt, yy, fs, est ? 500 : 400, fresh > 0 && !udp ? ca(c.hi, 0.55 + 0.45 * fresh) : est ? c.dim : c.faint);
            pen.text(o.rxS, xRx, yy, fs, est ? 600 : 400, est ? c.fg2 : c.faint, 'right');
            pen.text(o.txS, xTx, yy, fs, 400, est ? c.dim : c.faint, 'right');
          }
          if (hv) { api._mk = undefined; setMeta(api, [`−${hv.ago.toFixed(1)}s · ↓${fmtRate(hv.rx)} ↑${fmtRate(hv.tx)}`, `↓${fmtRate(hv.rx)} ↑${fmtRate(hv.tx)}`], c.fg2); }
          else if (metaKey(api, conns.length * 256 + estab)) setMeta(api, [`${conns.length} conn · ${estab} estab`, `${estab}/${conns.length} estab`, `${conns.length} conn`]);
        } else {
          // ---------------- expanded (side stats on wide screens, stacked under the chart on narrow ones)
          const fs = 10;
          const wide = w >= 980;
          const sideW = wide ? 250 : 0;
          const cx1 = wide ? w - sideW - 60 : w - 40;
          const chartY0 = 22, chartY1 = Math.round(h * (wide ? 0.46 : 0.3));
          pen.label(wide ? 'PACKET FLOW · 45 S · LOG SCALE · ↓ RX ABOVE / ↑ TX BELOW' : 'PACKET FLOW · 45 S · LOG', 0, 6, 8.5, c.dim);
          hv = drawChart(0, chartY0, cx1, chartY1, true, ptr.in && ptr.y < chartY1 ? ptr.x : null);
          readout(4, chartY0 + 10, 'rx', hv ? hv.rx : N.rx, true);
          readout(4, chartY1 - 10, 'tx', hv ? hv.tx : N.tx, true);
          for (let s = 0; s <= 45; s += 5) {
            const xx = cx1 - s / 45 * cx1;
            pen.vl(xx, chartY1 + 1, chartY1 + 4, grey(0.3));
            if (s % 15 === 0) pen.text(NET_AX[s], xx, chartY1 + 13, 8.5, 400, c.faint, s === 45 ? 'left' : s ? 'center' : 'right');
          }
          // interface stats (strings rebuilt per 4 Hz tick)
          const stats = ifaceStats(c);
          let ty0;
          if (wide) {
            const sx = w - sideW;
            pen.label('INTERFACE · en0', sx, 6, 8.5, c.dim);
            for (let i = 0; i < stats.length; i++) {
              const row = stats[i], yy = 26 + i * 16;
              pen.text(row[0], sx, yy, fs * 0.95, 400, c.dim);
              pen.text(pen.fit(row[1], sideW - 90, fs * 0.95, 600), w, yy, fs * 0.95, 600, row[2], 'right');
            }
            ty0 = chartY1 + 34;
          } else {
            const sy = chartY1 + 34;
            pen.label('INTERFACE · en0', 0, sy, 8.5, c.dim);
            const colW2 = (w - 24) / 2;
            for (let i = 0; i < stats.length; i++) {
              const row = stats[i], cx = i % 2 ? colW2 + 24 : 0, yy = sy + 18 + Math.floor(i / 2) * 16;
              pen.text(row[0], cx, yy, fs * 0.95, 400, c.dim);
              pen.text(pen.fit(row[1], colW2 - 90, fs * 0.95, 600), cx + colW2, yy, fs * 0.95, 600, row[2], 'right');
            }
            ty0 = sy + 18 + Math.ceil(stats.length / 2) * 16 + 18;
          }
          // connection table: columns drop out (local, history, share) as the width shrinks
          const cw1 = pen.cw(fs, 400);
          const C0 = { proto: 0 };
          let x = Math.round(cw1 * 6);
          const showLocal = w >= 900;
          if (showLocal) { C0.local = x; x += Math.round(cw1 * 17); }
          C0.remote = x; const remW = Math.round(cw1 * (w >= 760 ? 26 : 20)); x += remW + 8;
          C0.state = x; x += Math.round(cw1 * 11);
          C0.rx = x + Math.round(cw1 * 6); C0.tx = C0.rx + Math.round(cw1 * 7);
          x = C0.tx + 16;
          const totW = Math.round(cw1 * 9);
          const showShare = w - totW - x >= 90;
          if (showShare) { C0.share = x; x += 90; }
          const histW = w - totW - 16 - x;
          if (histW >= 60) C0.hist = x;
          pen.hl(0, w, ty0 + 8, '#262626');
          for (let i = 0; i < HEAD_N.length; i++) { const hx = i === 8 ? w : C0[HEAD_K[i]]; if (hx != null) pen.label(HEAD_N[i], hx, ty0, 8.5, c.faint, HEAD_R[i] ? 'right' : 'left'); }
          const rowH = clamp((h - ty0 - 22) / conns.length, 15, 34);
          let maxR = 1; for (let q = 0; q < conns.length; q++) maxR = Math.max(maxR, score(conns[q]));
          for (let i = 0; i < order.length; i++) {
            const o = conns[order[i]];
            const target = ty0 + 16 + i * rowH;
            o.y = isNaN(o.y) ? target : PL.damp(o.y, target, 14, rdt);
            const yy = o.y + rowH / 2;
            const est = o.c.state === 'ESTAB', udp = o.c.proto === 'udp';
            const fresh = clamp(1 - (now - o.stT) / 1.5);
            const hot = ptr.in && ptr.y >= o.y && ptr.y < o.y + rowH;
            if (hot) pen.rect(0, Math.round(o.y), w, Math.round(rowH) - 1, 'rgba(255,255,255,0.035)');
            const main = est ? c.fg2 : c.faint;
            pen.text(o.c.proto, 0, yy, fs, 400, est ? c.dim : c.faint);
            if (C0.local != null) pen.text(o.c.local, C0.local, yy, fs, 400, est ? c.dim : c.faint);
            pen.text(pen.fit(o.c.remote, remW, fs, 500), C0.remote, yy, fs, est ? 600 : 400, i === 0 && est ? c.hi : main);
            pen.text(o.c.proto === 'udp' ? '—' : o.c.state, C0.state, yy, fs, 500, fresh > 0 && o.c.proto !== 'udp' ? ca(c.hi, 0.55 + 0.45 * fresh) : est ? c.dim : c.faint);
            pen.text(o.rxS, C0.rx, yy, fs, 600, main, 'right');
            pen.text(o.txS, C0.tx, yy, fs, 400, est ? c.dim : c.faint, 'right');
            const share = score(o) / maxR;
            if (C0.share != null) {
              pen.rect(C0.share, Math.round(yy) - 2, 74, 4, '#191919');
              pen.rect(C0.share, Math.round(yy) - 2, Math.max(1, Math.round(74 * share)), 4, est ? grey(0.55) : grey(0.3));
            }
            // history sparkline (log): one path per connection per 4 Hz tick, in row-local y, drawn at the row
            if (C0.hist != null) {
              const ctx = pen.ctx;
              if (o.hpVer !== netVer || o.hpW !== histW || o.hpH !== rowH || o.hpX !== C0.hist) {
                o.hpVer = netVer; o.hpW = histW; o.hpH = rowH; o.hpX = C0.hist;
                const p = (o.hp = new Path2D());
                const hn = o.hist.n;
                for (let k = 0; k < hn; k++) {
                  const xx = C0.hist + k / (hn - 1) * histW;
                  const y2 = rowH - 3 - lv(o.hist.get(k)) * (rowH - 6);
                  if (k) p.lineTo(xx, y2); else p.moveTo(xx, y2);
                }
              }
              ctx.save(); ctx.translate(0, o.y);
              ctx.strokeStyle = est ? 'rgba(232,232,232,0.6)' : 'rgba(232,232,232,0.25)'; ctx.lineWidth = 1; ctx.stroke(o.hp);
              ctx.restore();
            }
            pen.text(o.totS, w, yy, fs, 400, est ? c.dim : c.faint, 'right');
          }
          if (hv) { api._mk = undefined; setMeta(api, [`−${hv.ago.toFixed(1)}s · ↓ ${fmtBps(hv.rx)} · ↑ ${fmtBps(hv.tx)}`, `↓ ${fmtBps(hv.rx)} · ↑ ${fmtBps(hv.tx)}`], c.fg2); }
          else if (metaKey(api, -1 - (netVer * 4096 + conns.length * 64 + estab))) setMeta(api, [`${conns.length} connections · ${estab} established · ${PL.si(pps, 1)} pkt/s`, `${conns.length} conn · ${estab} estab · ${PL.si(pps, 1)} pkt/s`, `${conns.length} conn · ${estab} estab`]);
        }
        xhEmit('netio', hv ? hv.ago : null);
        footAcc += rdt;
        if (footAcc > 0.5) {
          footAcc = 0;
          const parts = [['Σ ↓', null], [fmtBytes(N.rxTotal), c.fg2], [' ↑', null], [fmtBytes(N.txTotal), c.fg2]];
          if (ex || w >= 228) parts.push([' · ', null], [PL.si(pps, 1), c.fg2], [' pkt/s', null]);
          parts.push([' · drops ', null], [String(N.drops), N.drops ? c.pink : c.fg2]);
          setFoot(api, parts);
        }
      },
    });
  })();

  /* ================================================================ EVENT BUS / TRACE */
  (function busPanel() {
    const LANES = ['dispatch', 'land', 'complete', 'status', 'outcome', 'match', 'log', 'proc', 'gc', 'alert', 'annotate', 'phase'];
    const NL = LANES.length;
    const LI = Object.create(null);
    LANES.forEach((n, i) => { LI[n] = i; });
    const KEEP = 66;
    const evs = [];                      // {t, lane, text, paper, agent, col, a, link, ok, travel}
    const pendD = new Map(), pendL = new Map();
    const ledT = new Float64Array(NL).fill(-99);
    let cv = null, pen = null, ptr = null;
    let latest = null, metaAcc = 9, footAcc = 9, lastReal = 0, hoverEv = null, hoverPaper = -1;
    let bootT = 0;
    // per-frame scratch + memoised labels, hoisted so frame() allocates nothing at deck size
    const LANE_Y = new Float64Array(NL), LANE_N = new Uint16Array(NL), LANE_T = new Float64Array(NL), LANE_LIM = new Float64Array(NL);
    const LANE_COL = new Array(NL).fill(null), LANE_RK = new Float64Array(NL).fill(-1), LANE_RS = new Array(NL).fill('');
    const LANE_STYLE_ARG = { ok: true, to: '', result: 'match', kind: 2 };
    const LANES_UP = LANES.map((s) => s.toUpperCase());
    const LABELLED = new Uint8Array(NL);
    for (const n of ['phase', 'alert', 'gc', 'annotate', 'outcome']) LABELLED[LANES.indexOf(n)] = 1;
    const AX_LAB = [];
    for (let s = 0; s <= 60; s += 10) AX_LAB[s] = s ? `−${s}s` : 'now';
    const FOOT_BINS = new Uint16Array(60);
    let bufN = -1, bufLab = '';
    let pruneT = 0;
    const prune = (v, k, m) => { if (v.t < pruneT) m.delete(k); };
    const _rel = new Map();
    /** '+m:ss' / '−m:ss' relative to boot (time-grid labels), memoised per second */
    function relLabel(rel) { let s = _rel.get(rel); if (s === undefined) { s = (rel < 0 ? '−' : '+') + PL.mmss(Math.abs(rel)); if (_rel.size > 4000) _rel.clear(); _rel.set(rel, s); } return s; }
    const shortOf = (e) => `${e.type} ${e.paper >= 0 ? pid(e.paper) : e.agent >= 0 ? 'a' + aid(e.agent) : e.text.split(' ').slice(0, 2).join(' ')}`;

    const P = sim.papers, A = sim.agents;
    const pid = (i) => (i >= 0 && P[i] ? P[i].id : '—');
    const aid = (i) => (i >= 0 && A[i] ? A[i].id : '—');

    function style(type, d) {
      const c = colors();
      switch (type) {
        case 'dispatch': return [c.pink, 0.95];
        case 'land': return [c.fg, 0.95];
        case 'complete': return d && d.ok === false ? [c.pink, 0.8] : [c.fg2, 0.7];
        case 'status': return d && d.to === 'done' ? [c.green, 0.8] : [c.fg2, 0.55];
        case 'outcome': return d && d.result === 'review' ? [c.pink, 1] : [c.green, 1];
        case 'match': return d && d.kind === 3 ? [c.pink, 0.85] : d && d.kind === 2 ? [c.green, 0.8] : [c.fg2, 0.5];
        case 'log': return [c.fg2, 0.42];
        case 'proc': return d && d.kind === 'exit' ? [c.fg2, 0.3] : [c.fg2, 0.55];
        case 'gc': return [c.amber, 0.9];
        case 'alert': return [d && d.level === 'crit' ? c.red : c.amber, 1];
        case 'annotate': return [c.lav, 0.85];
        case 'phase': return [c.hi, 1];
        default: return [c.fg2, 0.5];
      }
    }
    function describe(type, d) {
      d = d || {};
      switch (type) {
        case 'dispatch': return `${aid(d.agent)} ${d.role || ''} → ${pid(d.paper)}`;
        case 'land': return `${pid(d.paper)} ← ${aid(d.agent)}`;
        case 'complete': return `${aid(d.agent)} done ${pid(d.paper)}${d.ok === false ? ' · mismatch' : ''}`;
        case 'status': return `${pid(d.paper)} ${d.from} → ${d.to}`;
        case 'outcome': return `${pid(d.paper)} ${d.result}`;
        case 'match': return `${sim.methods[d.method] ? sim.methods[d.method].id : 'M?'} scene ${PL.pad((d.scene | 0) + 1)} = ${(+d.value || 0).toFixed(2)}`;
        case 'log': return `${d.seq || ''} ${d.verb || ''} ${d.text || ''}`.trim();
        case 'proc': return `${d.kind || ''} ${d.proc ? d.proc.name + ' ' + d.proc.pid : ''}`.trim();
        case 'gc': return `reclaim ${(+d.freed || 0).toFixed(1)} GB`;
        case 'alert': return d.text || 'alert';
        case 'annotate': return `${d.title || ''}${d.paper >= 0 ? ' @ ' + pid(d.paper) : ''}`;
        case 'phase': return `${PL.pad((d.index | 0) + 1)} ${d.name || ''}`;
        default: return type;
      }
    }
    function add(type, d, t) {
      const lane = LI[type];
      if (lane == null) return null;
      const [col, a] = style(type, d);
      const paper = d && typeof d.paper === 'number' ? d.paper : -1;
      const agent = d && typeof d.agent === 'number' ? d.agent : -1;
      const ev = { t, lane, type, text: describe(type, d), paper, agent, col, a, link: null, done: false, travel: d && d.travel ? d.travel : 0, lt: null, ts: null };
      if (type === 'dispatch' && agent >= 0) pendD.set(agent, ev);
      else if (type === 'land' && agent >= 0) { const dd = pendD.get(agent); if (dd && dd.t <= t) { ev.link = dd; dd.done = true; pendD.delete(agent); } pendL.set(agent, ev); }
      else if (type === 'complete' && agent >= 0) { const ll = pendL.get(agent); if (ll && ll.t <= t) { ev.link = ll; ll.done = true; pendL.delete(agent); } }
      evs.push(ev);
      return ev;
    }

    /** the 34 s before boot, rebuilt with the sim's own job model (see header) */
    function backfill() {
      const r = PL.mulberry32(0xb05e);
      const now = sim.t, T0 = now - 34;
      const raw = [];
      const push = (t, type, d) => { if (t > T0 - 14 && t < now) raw.push([t, type, d]); };
      const FLOW = { read: [[0, 1], [1, 2]], build: [[2, 3], [3, 4]], review: [[4, 5]], UI: [] };
      for (const a of A) {
        let end = now - (0.3 + r() * 1.8);
        if (a.state === 'working' && a.paper >= 0) {
          const land = now - clamp(a.progress) * (a.dur || 6);
          const tr = a.travel || 1.1 + r() * 0.7;
          push(land - tr, 'dispatch', { agent: a.i, paper: a.paper, role: a.role, travel: tr });
          push(land - tr + 0.02, 'log', { seq: '', verb: DATA.ROLE_VERB[a.role], text: a.task, paper: a.paper });
          push(land, 'land', { agent: a.i, paper: a.paper, role: a.role });
          end = land - tr;
        }
        let t = end;
        while (t > T0 - 14) {
          const tc = t - (0.4 + r() * 2.0);
          const work = (3.5 + r() * 6) * (a.role === 'build' ? 1.3 : 1);
          const tl = tc - work, tr = 1.1 + r() * 0.7, td = tl - tr;
          const paper = Math.floor(r() * P.length);
          const ok = a.role !== 'review' || r() < 0.8;
          push(td, 'dispatch', { agent: a.i, paper, role: a.role, travel: tr });
          push(td + 0.02, 'log', { seq: '', verb: DATA.ROLE_VERB[a.role], text: PL.pick(DATA.TASKS[a.role], r), paper });
          push(tl, 'land', { agent: a.i, paper, role: a.role });
          const fl = FLOW[a.role];
          if (fl.length) {
            const [f, to] = fl[Math.floor(r() * fl.length)];
            if (a.role === 'review') {
              push(tc, 'outcome', { paper, result: ok ? 'match' : 'review' });
              push(tc, 'match', { method: Math.floor(r() * 11), scene: Math.floor(r() * 14), value: ok ? 0.78 + r() * 0.22 : 0.5 + r() * 0.5, kind: ok ? 2 : r() < 0.5 ? 3 : 1 });
            }
            push(tc + 0.001, 'status', { paper, from: STAGES[f], to: STAGES[to] });
          }
          push(tc + 0.002, 'complete', { agent: a.i, paper, role: a.role, ok });
          t = td;
        }
      }
      // ambient traffic at the sim's own rates
      const PROCS = DATA.SPAWNABLE;
      for (let t = T0 - 14; t < now; t += 0.25) {
        if (r() < 0.22) { const pidN = 40000 + Math.floor(r() * 9000); const name = PL.pick(PROCS, r); push(t, 'proc', { kind: 'spawn', proc: { name, pid: pidN } }); push(t + 3 + r() * 11, 'proc', { kind: 'exit', proc: { name, pid: pidN } }); }
        if (r() < 0.025) push(t, 'gc', { freed: 0.6 + r() * 2.6 });
      }
      for (let t = T0 - 14 + r() * 2; t < now; t += 1.1 + r() * 1.3) { const role = PL.pick(DATA.ROLES, r); push(t, 'log', { seq: '', verb: DATA.ROLE_VERB[role], text: PL.pick(DATA.TASKS[role], r), paper: Math.floor(r() * P.length) }); }
      for (let t = T0 - 14 + r() * 4; t < now; t += 4.5 + r() * 3) { const eq = PL.pick(DATA.EQUATIONS, r); push(t, 'annotate', { title: eq[0], paper: Math.floor(r() * P.length) }); }
      const ph = DATA.PHASES.length;
      for (let k = 1; k <= 3; k++) { const t = now - k * DATA.PHASE_DUR; const idx = ((sim.phase - k) % ph + ph) % ph; push(t, 'phase', { index: idx, name: DATA.PHASES[idx] }); }
      raw.sort((a, b) => a[0] - b[0]);
      for (const [t, type, d] of raw) add(type, d, t);
      // the current phase started at boot
      add('phase', { index: sim.phase, name: DATA.PHASES[sim.phase] }, now - 0.001);
    }

    PL.panel('bus', {
      // scrolls with time: redrawn every display frame (cached paths + strings keep frame() ≈ 0.1 ms), so it
      // moves sub-pixel smoothly next to the 60 fps stage instead of in 2-frame steps
      fps: 60,
      init(api) {
        colors();
        cv = PL.panelCanvas(api.body);
        pen = new Pen(cv);
        ptr = trackPointer(api);
        bootT = sim.t; lastReal = PL.time.real;
        backfill();
        latest = evs[evs.length - 1] || null;
        PL.bus.on('*', (type, d) => {
          const ev = add(type, d, sim.t);
          if (!ev) return;
          ledT[ev.lane] = PL.time.real;
          latest = ev;
          // retention also runs here: a hidden panel (cinema mode, deck below the fold) gets no frame(),
          // so trimming only while drawing would let the buffer grow without bound (~30k events / hour)
          if (evs[0] && evs[0].t < sim.t - KEEP - 2) { let cut = 0; while (cut < evs.length && evs[cut].t < sim.t - KEEP) cut++; evs.splice(0, cut); }
          if (evs.length > 4000) evs.splice(0, evs.length - 4000);
        });
        (PL.ops = PL.ops || {}).bus = { count: () => evs.length }; // read-only handle for verification scripts
        api.body.addEventListener('pointerleave', () => { if (hoverPaper >= 0) { hoverPaper = -1; PL.bus.emit('hover', { paper: -1, source: 'bus' }); } });
        api.body.addEventListener('click', () => { if (hoverEv && hoverEv.paper >= 0) PL.bus.emit('select', { paper: hoverEv.paper, source: 'bus' }); });
      },
      expand(on, api) { api.invalidate(); },
      frame(dt, t, api) {
        const c = colors();
        const now = PL.time.real;
        const rdt = Math.min(0.25, Math.max(0, now - lastReal)); lastReal = now;
        const T = sim.t;
        // retention
        let cut = 0; while (cut < evs.length && evs[cut].t < T - KEEP) cut++;
        if (cut) evs.splice(0, cut);
        pruneT = T - KEEP;
        pendD.forEach(prune); pendL.forEach(prune);

        pen.begin();
        const w = cv.w, h = cv.h, ex = api.expanded, dpr = cv.dpr;
        const WIN = ex ? 60 : 30;
        const narrow = ex && w < 560; // phone: lanes keep the width, the stats table shrinks to counts
        const right = ex ? (narrow ? 48 : 230) : 6;
        const axisH = ex ? 22 : h > 130 ? 10 : 0;
        // expanded: lanes up to 36 px tall, the rest goes to the tail log
        const logH = ex ? Math.round(Math.max(clamp(h * 0.26, 120, 220), h - 16 - axisH - NL * 36)) : 0;
        const y0 = ex ? 16 : 0, y1 = h - logH - axisH;
        const laneH = (y1 - y0) / NL;
        // lane names never go below 7 px: when lanes are tighter than that, only the hovered lane (or the one
        // that fired last) is named, floating in the gutter; the type grows with the lanes on big screens
        // dense instrument look: name every lane down to a 6.5 px pitch (6 px type), float a single name below that
        const lfs = ex ? 9 : clamp(laneH * 0.9, 6, 9);
        const allLabels = ex || laneH >= 6.5;
        const gut = ex ? (narrow ? 70 : 84) : Math.round(Math.min(w * 0.22, 8 * pen.cw(lfs, 400) + 5));
        const x0 = gut, x1 = w - right, span = x1 - x0;
        // xOf(tt) = x1 - ((T - tt) / WIN) * span, inlined below (marks, links, grid); lane centres yc(ln) = LY[ln]
        const LY = LANE_Y;
        for (let ln = 0; ln < NL; ln++) LY[ln] = Math.round(y0 + (ln + 0.5) * laneH);
        const mh = Math.max(3, Math.min(ex ? 15 : 99, Math.floor(laneH) - (ex ? 6 : 3)));
        const sel = selectedPaper();

        // time grid: every 5 s (aligned to sim time) + boot marker; lines step by device pixels
        const lblEvery = Math.max(1, Math.ceil(56 / (span * 5 / WIN)));
        for (let s = Math.ceil((T - WIN) / 5) * 5; s <= T; s += 5) {
          const xx = x1 - ((T - s) / WIN) * span;
          pen.vlD(xx, y0, y1, '#171717');
          if (ex) {
            const rel = Math.round(s - bootT);
            pen.vl(xx, y1, y1 + 3, grey(0.3));
            if (xx > x0 + 20 && xx < x1 - 30 && Math.round(s / 5) % lblEvery === 0) pen.text(relLabel(rel), xx, y1 + 12, 8.5, 400, c.faint, 'center');
          }
        }
        if (ex) pen.text('now', x1, y1 + 12, 8.5, 400, c.dim, 'right');
        if (T - bootT < WIN) {
          const bx = x1 - ((T - bootT) / WIN) * span;
          pen.dashVD(bx, y0, y1, grey(0.32), 2, 2);
          if (ex) pen.label('BOOT', bx + 4, y1 - 6, 7.5, c.faint);
        }
        // lanes: baselines + labels + LEDs + counts
        const counts = LANE_N, lastT = LANE_T;
        counts.fill(0); lastT.fill(-1e9);
        for (let q = 0; q < evs.length; q++) { const e = evs[q]; if (e.t >= T - WIN) { counts[e.lane]++; lastT[e.lane] = e.t; } }
        let mx = 1; for (let q = 0; q < NL; q++) mx = Math.max(mx, counts[q]);
        if (ex && !LANE_COL[0]) for (let q = 0; q < NL; q++) LANE_COL[q] = style(LANES[q], LANE_STYLE_ARG)[0];
        for (let ln = 0; ln < NL; ln++) {
          const y = LY[ln];
          pen.hl(x0, x1, y, ln % 2 ? '#141414' : '#171717');
          // shared pulse envelope for the onset (same instant / shape as the other panels), short glow after
          const led = Math.max(env(now - ledT[ln]), 0.35 * Math.exp(-(now - ledT[ln]) / 0.8));
          const lab = ex ? LANES_UP[ln] : LANES[ln];
          const labCol = led > 0.05 ? ca('#e8e8e8', 0.35 + 0.65 * led) : counts[ln] ? c.dim : c.faint;
          if (ex) pen.label(narrow ? pen.fit(lab, gut - 4, lfs, 500, 0.08) : lab, 0, y, lfs, labCol);
          else if (allLabels) pen.text(pen.fit(lab, gut - 3, lfs, 400), 0, y + 0.5, lfs, 400, labCol);
          else pen.rect(gut - 5, y, 2, 1, led > 0.05 ? ca('#ffffff', 0.3 + 0.7 * led) : '#2c2c2c');
          pen.rect(x1 + 2, y - 1, 2, 3, led > 0.05 ? ca('#ffffff', 0.25 + 0.75 * led) : '#242424');
          if (ex && narrow) pen.text(istr(counts[ln]), w, y, 9.5, 600, counts[ln] ? c.fg2 : c.faint, 'right');
          else if (ex) {
            const bx = x1 + 22;
            const lc = LANE_COL[ln];
            pen.text(istr(counts[ln]), bx + 28, y, 9.5, 600, counts[ln] ? c.fg2 : c.faint, 'right');
            const rk = counts[ln] * 64 + WIN;
            if (LANE_RK[ln] !== rk) { LANE_RK[ln] = rk; LANE_RS[ln] = (counts[ln] / WIN).toFixed(2); }
            pen.text(LANE_RS[ln], bx + 74, y, 9.5, 400, counts[ln] ? c.dim : c.faint, 'right');
            pen.text(counts[ln] ? fmtAgoC(T - lastT[ln]) : '—', bx + 122, y, 9.5, 400, led > 0.05 ? c.hi : c.dim, 'right');
            pen.rect(bx + 134, y - 2, w - bx - 134, 4, '#171717');
            pen.rect(bx + 134, y - 2, Math.max(counts[ln] ? 1 : 0, Math.round((w - bx - 134) * counts[ln] / mx)), 4, lc === c.fg2 || lc === c.fg ? grey(0.5) : ca(lc, 0.75));
          }
        }
        if (!allLabels) {
          // tight lanes: one floating name for the hovered lane, else the lane that fired last
          const fl = ptr.in && ptr.y >= y0 && ptr.y < y1 ? Math.floor((ptr.y - y0) / laneH) : latest && now - ledT[latest.lane] < 4 ? latest.lane : -1;
          if (fl >= 0 && fl < NL) {
            const yy = clamp(LY[fl], y0 + lfs / 2 + 1, y1 - lfs / 2 - 1), lab = pen.fit(LANES[fl], gut - 9, lfs, 500);
            pen.rect(0, yy - lfs / 2 - 1, pen.tw(lab, lfs, 500) + 2, lfs + 2, '#101010');
            pen.text(lab, 0, yy + 0.5, lfs, 500, c.fg2);
            pen.rect(gut - 5, LY[fl], 3, 1, c.hi);
          }
        }
        if (ex && narrow) pen.label(WIN === 60 ? 'IN 60S' : 'IN 30S', w, 6, 8, c.faint, 'right');
        else if (ex) {
          const bx = x1 + 22;
          pen.label(WIN === 60 ? 'IN 60S' : 'IN 30S', bx + 28, 6, 8, c.faint, 'right');
          pen.label('EV/S', bx + 74, 6, 8, c.faint, 'right');
          pen.label('LAST', bx + 122, 6, 8, c.faint, 'right');
          pen.label('SHARE', bx + 134, 6, 8, c.faint);
          pen.label('LANE', 0, 6, 8, c.faint);
        }
        // phase cuts across every lane
        for (let q = 0; q < evs.length; q++) { const e = evs[q]; if (e.lane === LI.phase && e.t >= T - WIN) pen.vlD(x1 - ((T - e.t) / WIN) * span, y0, y1, 'rgba(255,255,255,0.1)'); }

        const ctx = pen.ctx;
        // links: dispatch → land (and in-flight transits), land → complete spans (expanded)
        ctx.lineWidth = 1;
        for (let q = 0; q < evs.length; q++) {
          const e = evs[q];
          if (e.t < T - WIN - 3) continue;
          if (e.lane === LI.land && e.link) {
            const d = e.link;
            ctx.strokeStyle = caq(c.pink, Math.round((d.paper === sel ? 0.9 : 0.34) * (0.55 + 0.45 * Math.exp(-(T - e.t) / 10)) * 1000));
            ctx.beginPath(); ctx.moveTo(x1 - ((T - d.t) / WIN) * span + 0.5, LY[LI.dispatch] + 0.5); ctx.lineTo(x1 - ((T - e.t) / WIN) * span + 0.5, LY[LI.land] + 0.5); ctx.stroke();
          } else if (e.lane === LI.dispatch && !e.done && T - e.t < 6) {
            const k = clamp((T - e.t) / Math.max(0.3, e.travel || 1.4));
            const xa = x1 - ((T - e.t) / WIN) * span, ya = LY[LI.dispatch];
            const xb = x1, yb = lerp(ya, LY[LI.land], k);
            ctx.setLineDash(DASH22);
            ctx.strokeStyle = ca(c.pink, 0.75);
            ctx.beginPath(); ctx.moveTo(xa + 0.5, ya + 0.5); ctx.lineTo(xb, yb + 0.5); ctx.stroke();
            ctx.setLineDash(NODASH);
          } else if (e.lane === LI.complete && e.link && e.paper >= 0 && (e.paper === sel || (hoverEv && e.paper === hoverEv.paper))) {
            const l = e.link;
            ctx.strokeStyle = 'rgba(232,232,232,0.55)';
            ctx.beginPath(); ctx.moveTo(x1 - ((T - l.t) / WIN) * span + 0.5, LY[LI.land] + 0.5); ctx.lineTo(x1 - ((T - e.t) / WIN) * span + 0.5, LY[LI.complete] + 0.5); ctx.stroke();
          }
        }
        // marks: x snapped to device pixels (they scroll in one-device-pixel steps); colours from the rgba() table
        let best = null, bestD = 6;
        const hvLane = ptr.in && ptr.y >= y0 && ptr.y < y1 ? Math.floor((ptr.y - y0) / laneH) : -1;
        for (let q = 0; q < evs.length; q++) {
          const e = evs[q];
          if (e.t < T - WIN) continue;
          // (arithmetic inlined and alphas passed as integers: this loop runs for every event in the window)
          const x = Math.round((x1 - ((T - e.t) / WIN) * span) * dpr) / dpr;
          if (x < x0) continue;
          const age = T - e.t;
          const fresh = Math.exp(-age / 0.7);
          const y = LY[e.lane];
          const hl = e.paper >= 0 && e.paper === sel;
          const al = e.a * (0.5 + 0.5 * Math.exp(-age / (WIN * 0.45)));
          const hgt = mh + (fresh > 0.2 ? 2 : 0) + (hl ? 2 : 0);
          const wdt = fresh > 0.3 || hl || e.lane === LI.phase || e.lane === LI.alert ? 2 : 1;
          const ry = y - (hgt >> 1);
          if (fresh > 0.05) {
            ctx.fillStyle = caq('#ffffff', Math.round((al > fresh ? al : fresh) * 1000)); ctx.fillRect(x, ry, wdt, hgt);
            ctx.fillStyle = caq(e.col, Math.round((1 - fresh) * al * 1000)); ctx.fillRect(x, ry, wdt, hgt);
          } else { ctx.fillStyle = hl ? c.hi : caq(e.col, Math.round(al * 1000)); ctx.fillRect(x, ry, wdt, hgt); }
          if (hvLane === e.lane) { const d = Math.abs(ptr.x - x); if (d < bestD) { bestD = d; best = e; } }
        }
        // expanded: text for the sparse lanes, newest first, never overlapping the label to its right
        if (ex) {
          const limit = LANE_LIM;
          limit.fill(x1 - 4);
          for (let k = evs.length - 1; k >= 0; k--) {
            const e = evs[k];
            if (e.t < T - WIN) break;
            if (!LABELLED[e.lane]) continue;
            const x = snapD(x1 - ((T - e.t) / WIN) * span, dpr);
            if (e.lt === null) e.lt = e.lane === LI.annotate ? e.text.split(' @ ')[0].toLowerCase() : e.text;
            const room = limit[e.lane] - (x + 5);
            if (room < 40) continue;
            const txt = pen.fit(e.lt, Math.min(170, room - 6), 8, 400);
            pen.text(txt, x + 5, LY[e.lane] - 0.5, 8, 400, ca(e.col, 0.75));
            limit[e.lane] = x - 3;
          }
        }
        // write head
        pen.vl(x1, y0, y1, 'rgba(255,255,255,0.22)');
        // shared time crosshair: hovering the lanes emits it; another panel's age is drawn here
        let xhOwn = null;
        if (ptr.in && ptr.x >= x0 && ptr.x <= x1 && ptr.y >= y0 && ptr.y < y1) xhOwn = ((x1 - ptr.x) / span) * WIN;
        else { const a = xhAge('bus'); if (a != null && a < WIN) pen.vl(x1 - (a / WIN) * span, y0, y1, 'rgba(236,236,236,0.3)'); }
        xhEmit('bus', xhOwn);
        // hover
        if (best !== hoverEv) {
          hoverEv = best;
          const p = best && best.paper >= 0 ? best.paper : -1;
          if (p !== hoverPaper) { hoverPaper = p; PL.bus.emit('hover', { paper: p, source: 'bus' }); }
          cv.canvas.style.cursor = best && best.paper >= 0 ? 'pointer' : '';
        }
        if (best) {
          const x = snapD(x1 - ((T - best.t) / WIN) * span, dpr), y = LY[best.lane];
          pen.box(x - 1, y - (mh >> 1) - 1, 3, mh + 2, c.hi, 1);
          pen.vlD(x, y0, y1, 'rgba(255,255,255,0.12)');
        }
        if (axisH && !ex) {
          for (let s = 0; s <= WIN; s += 10) { const xx = x1 - s / WIN * span; pen.text(AX_LAB[s], xx, h - 4, 7, 400, c.faint, s === WIN ? 'left' : s ? 'center' : 'right'); }
        }
        // expanded: tail log
        if (ex) {
          const ly0 = h - logH + 14;
          pen.hl(0, w, ly0 - 10, '#232323');
          pen.label('TAIL', 0, ly0, 8.5, c.dim);
          if (bufN !== evs.length) { bufN = evs.length; bufLab = `${evs.length} BUFFERED · ${KEEP} S RETENTION`; }
          pen.label(bufLab, w, ly0, 8.5, c.faint, 'right');
          const lh = 15;
          const n = Math.floor((logH - 24) / lh);
          for (let k = 0; k < n && k < evs.length; k++) {
            const e = evs[evs.length - 1 - k];
            const yy = ly0 + 16 + k * lh;
            const al = k === 0 ? 1 : Math.max(0.3, 1 - k * 0.08);
            if (e.ts === null) { const tt = e.t - bootT; e.ts = (tt < 0 ? '-' : '+') + PL.pad(Math.floor(Math.abs(tt)), 4) + '.' + Math.floor(Math.abs(tt) * 10 % 10); }
            pen.text(e.ts, 0, yy, 9.5, 400, ca(c.faint, al * 1.5));
            pen.rect(76, yy - 3, 6, 6, ca(e.col, al * e.a));
            pen.text(LANES[e.lane], 90, yy, 9.5, 500, ca(c.dim, al * 1.3));
            pen.text(pen.fit(e.text, w - 190, 9.5, k ? 400 : 700), 170, yy, 9.5, k ? 400 : 700, ca(k ? c.fg2 : c.hi, al));
          }
        }
        // meta + footer
        metaAcc += rdt;
        if (best) { api._mk = undefined; setMeta(api, [`${best.type} ${best.text} · ${fmtAgo(Math.max(0, T - best.t))} ago`, `${best.type} ${best.text}`, shortOf(best)], c.fg2); }
        else if (metaAcc > 0.2 && latest) { metaAcc = 0; if (metaKey(api, latest)) setMeta(api, [`${latest.type} ${latest.text}`, shortOf(latest), latest.type], latest.lane === LI.dispatch ? c.pink : latest.lane === LI.alert ? c.amber : ''); }
        footAcc += rdt;
        if (footAcc > 0.5) {
          footAcc = 0;
          let n = 0, n5 = 0, peak = 0;
          const bins = FOOT_BINS;
          bins.fill(0);
          for (const e of evs) {
            if (e.t < T - WIN) continue;
            n++; if (e.t >= T - 5) n5++;
            const b = Math.min(WIN - 1, Math.floor(T - e.t));
            if (++bins[b] > peak) peak = bins[b];
          }
          const parts = [['', null], [(n5 / 5).toFixed(1), c.fg2], [' ev/s · ', null], [String(n), c.fg2], [` in ${WIN}s`, null]];
          if (ex || w >= 300) parts.push([' · peak ', null], [String(peak), c.fg2], ['/s', null]);
          // IN FLIGHT = agents dispatching (fibers in transit): the same count the stage HUD shows
          const fl = inFlight();
          if (ex || w >= 200) parts.push([' · in flight ', null], [String(fl), fl ? c.pink : c.fg2]);
          setFoot(api, parts);
        }
      },
    });
  })();
})();
