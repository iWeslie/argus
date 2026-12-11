/* =====================================================================
   ARGUS — core
   Global namespace `PL`: math, seeded randomness, formatting, event bus,
   ring-buffer series, canvas helpers, and the module registries that
   main.js drives. No dependencies. Classic script (works from file://).
   ===================================================================== */
(function () {
  'use strict';
  const PL = (window.PL = window.PL || {});
  PL.VERSION = '2.0.0';

  /* ------------------------------------------------------------ math */
  const TAU = (PL.TAU = Math.PI * 2);
  PL.clamp = (v, a = 0, b = 1) => (v < a ? a : v > b ? b : v);
  PL.lerp = (a, b, t) => a + (b - a) * t;
  PL.invLerp = (a, b, v) => (v - a) / (b - a);
  PL.remap = (v, a, b, c, d) => c + ((v - a) / (b - a)) * (d - c);
  PL.smooth = (e0, e1, x) => { const t = PL.clamp((x - e0) / (e1 - e0)); return t * t * (3 - 2 * t); };
  PL.fract = (x) => x - Math.floor(x);
  PL.easeInOut = (t) => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);
  PL.easeOut = (t) => 1 - Math.pow(1 - t, 3);
  PL.wrapAngle = (a) => { a = a % TAU; return a < 0 ? a + TAU : a; };
  /** exponential smoothing that is frame-rate independent: k = "speed" (1/s) */
  PL.damp = (cur, target, k, dt) => target + (cur - target) * Math.exp(-k * dt);

  /* ------------------------------------------------------------ seeded random */
  PL.mulberry32 = function (seed) {
    let a = seed >>> 0;
    return function () {
      a = (a + 0x6d2b79f5) | 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  };
  /** Global stream. Visual modules that need *stable* layouts should create
   *  their own with PL.mulberry32(seed) so they don't depend on call order. */
  PL.rand = PL.mulberry32(0x9e3779b9);
  PL.range = (a, b, r = PL.rand) => a + (b - a) * r();
  PL.randi = (a, b, r = PL.rand) => Math.floor(a + (b - a + 1) * r()); // inclusive
  PL.pick = (arr, r = PL.rand) => arr[Math.floor(r() * arr.length)];
  PL.chance = (p, r = PL.rand) => r() < p;
  PL.gauss = (r = PL.rand) => { let u = 0, v = 0; while (u === 0) u = r(); while (v === 0) v = r(); return Math.sqrt(-2 * Math.log(u)) * Math.cos(TAU * v); };
  PL.shuffle = (arr, r = PL.rand) => { for (let i = arr.length - 1; i > 0; i--) { const j = Math.floor(r() * (i + 1)); [arr[i], arr[j]] = [arr[j], arr[i]]; } return arr; };

  /* smooth 1D value noise in [-1,1]; seed picks an independent lattice */
  const _hash = (i, s) => { let h = Math.imul(i ^ Math.imul(s, 0x27d4eb2d), 0x85ebca6b); h ^= h >>> 13; h = Math.imul(h, 0xc2b2ae35); h ^= h >>> 16; return (h >>> 0) / 4294967296 * 2 - 1; };
  PL.noise1 = (x, seed = 0) => { const i = Math.floor(x), f = x - i, u = f * f * (3 - 2 * f); return _hash(i, seed) * (1 - u) + _hash(i + 1, seed) * u; };
  PL.fbm1 = (x, seed = 0, oct = 3) => { let v = 0, a = 0.5, f = 1; for (let o = 0; o < oct; o++) { v += a * PL.noise1(x * f, seed + o * 17); f *= 2; a *= 0.5; } return v; };

  /* ------------------------------------------------------------ formatting */
  PL.pad = (n, w = 2, c = '0') => String(n).padStart(w, c);
  PL.padR = (s, w, c = ' ') => String(s).padEnd(w, c).slice(0, w);
  PL.fx = (n, d = 1) => (isFinite(n) ? n.toFixed(d) : '—');
  PL.pct = (v, d = 0) => (v * 100).toFixed(d) + '%';
  PL.si = (n, d = 1) => {
    const a = Math.abs(n);
    if (a >= 1e12) return (n / 1e12).toFixed(d) + 'T';
    if (a >= 1e9) return (n / 1e9).toFixed(d) + 'G';
    if (a >= 1e6) return (n / 1e6).toFixed(d) + 'M';
    if (a >= 1e3) return (n / 1e3).toFixed(d) + 'k';
    return n.toFixed(a < 10 && d > 0 ? d : 0);
  };
  PL.bytes = (n, d = 1) => {
    const u = ['B', 'KB', 'MB', 'GB', 'TB']; let i = 0; let v = n;
    while (Math.abs(v) >= 1024 && i < u.length - 1) { v /= 1024; i++; }
    return v.toFixed(i === 0 ? 0 : d) + ' ' + u[i];
  };
  PL.hhmmss = (sec) => { sec = Math.max(0, Math.floor(sec)); return PL.pad(Math.floor(sec / 3600)) + ':' + PL.pad(Math.floor(sec / 60) % 60) + ':' + PL.pad(sec % 60); };
  PL.mmss = (sec) => { sec = Math.max(0, Math.floor(sec)); return PL.pad(Math.floor(sec / 60)) + ':' + PL.pad(sec % 60); };
  PL.hex = (n, w = 4) => (n >>> 0).toString(16).padStart(w, '0').slice(-w);
  PL.esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

  /* ------------------------------------------------------------ event bus
     PL.bus.on(type, fn) -> unsubscribe fn.   type '*' receives (type, data).
     Event catalogue lives in sim.js (header comment). */
  PL.bus = (function () {
    const map = new Map();
    const on = (type, fn) => { if (!map.has(type)) map.set(type, new Set()); map.get(type).add(fn); return () => map.get(type).delete(fn); };
    const once = (type, fn) => { const off = on(type, (d) => { off(); fn(d); }); return off; };
    const emit = (type, data) => {
      const s = map.get(type);
      if (s) for (const fn of [...s]) { try { fn(data); } catch (e) { PL.reportError('bus:' + type, e); } }
      const w = map.get('*');
      if (w) for (const fn of [...w]) { try { fn(type, data); } catch (e) { PL.reportError('bus:*', e); } }
    };
    return { on, once, emit };
  })();

  /* ------------------------------------------------------------ ring-buffer series */
  PL.Series = class Series {
    constructor(n = 240, fill = 0) { this.n = n; this.a = new Float32Array(n).fill(fill); this.i = 0; this.count = 0; }
    push(v) { this.a[this.i] = v; this.i = (this.i + 1) % this.n; if (this.count < this.n) this.count++; return this; }
    /** k = 0 is the oldest sample, n-1 the newest */
    get(k) { return this.a[(this.i + k) % this.n]; }
    last(back = 0) { return this.a[(this.i - 1 - back + this.n * 2) % this.n]; }
    toArray(out) { out = out || new Float32Array(this.n); for (let k = 0; k < this.n; k++) out[k] = this.get(k); return out; }
    min() { let m = Infinity; for (let k = 0; k < this.n; k++) m = Math.min(m, this.a[k]); return m; }
    max() { let m = -Infinity; for (let k = 0; k < this.n; k++) m = Math.max(m, this.a[k]); return m; }
    mean() { let s = 0; for (let k = 0; k < this.n; k++) s += this.a[k]; return s / this.n; }
  };

  /* ------------------------------------------------------------ colors
     Read from CSS custom properties so CSS stays the single source of truth.
     PL.C.pink -> '#e9a5b0';  PL.RGB.pink -> [0.91, 0.65, 0.69] (0..1, for GL). */
  PL.C = {}; PL.RGB = {};
  PL.readColors = function () {
    const cs = getComputedStyle(document.documentElement);
    if (PL._clearFontCache) PL._clearFontCache();   // PL.FONT may change below
    for (const k of ['bg', 'bg2', 'panel', 'panel2', 'line', 'line2', 'line3', 'fg', 'fg2', 'dim', 'faint', 'ghost', 'pink', 'pink2', 'green', 'green2', 'lav', 'amber', 'red']) {
      const v = cs.getPropertyValue('--' + k).trim() || '#ffffff';
      PL.C[k] = v; PL.RGB[k] = PL.hexToRgb(v);
    }
    PL.FONT = cs.getPropertyValue('--font').trim() || 'monospace';
  };
  PL.hexToRgb = (h) => { h = h.replace('#', ''); if (h.length === 3) h = h.split('').map((c) => c + c).join(''); const n = parseInt(h, 16); return [((n >> 16) & 255) / 255, ((n >> 8) & 255) / 255, (n & 255) / 255]; };
  /* colour / font strings are cached: panels call these thousands of times per frame and the fresh strings were
     the largest single source of garbage (≈20 KB/frame -> minor-GC pauses). Alpha is quantised to 1/255. */
  const _rgbaC = new Map(), _greyC = new Map(), _fontC = new Map();
  PL.rgba = (hex, a) => {
    const q = Math.round(PL.clamp(+a) * 255);
    let m = _rgbaC.get(hex);
    if (!m) { m = new Map(); _rgbaC.set(hex, m); }
    let str = m.get(q);
    if (str === undefined) { const [r, g, b] = PL.hexToRgb(hex); str = `rgba(${(r * 255) | 0},${(g * 255) | 0},${(b * 255) | 0},${+(q / 255).toFixed(3)})`; m.set(q, str); }
    return str;
  };
  /** grey level 0..1 -> css */
  PL.grey = (v, a = 1) => {
    const c = Math.round(PL.clamp(v) * 255), q = Math.round(PL.clamp(+a) * 255), k = c * 256 + q;
    let str = _greyC.get(k);
    if (str === undefined) { str = `rgba(${c},${c},${c},${+(q / 255).toFixed(3)})`; _greyC.set(k, str); }
    return str;
  };
  PL.font = (size, weight = 400) => {
    const k = Math.round(size * 100) * 1000 + (+weight || 400);
    let str = _fontC.get(k);
    if (str === undefined) { str = `${weight} ${size}px ${PL.FONT || 'monospace'}`; _fontC.set(k, str); }
    return str;
  };
  PL._clearFontCache = () => _fontC.clear();

  /* ------------------------------------------------------------ canvas helper
     const cv = PL.fitCanvas(canvasEl)  -> { canvas, ctx, w, h, dpr, dirty }
     Keeps the backing store matched to CSS size * devicePixelRatio (capped 2),
     ctx is pre-scaled so you draw in CSS pixels. `cv.dirty` flips true after
     a resize so a panel can re-layout cached geometry.
     Sizes are cached (ResizeObserver), so reading cv.w / cv.h per frame never
     forces a layout. A devicePixelRatio change (window dragged to another
     display, browser zoom) re-fits every canvas and emits bus 'dpr' {dpr}. */
  const _fits = (PL._fits = []);
  PL.fitCanvas = function (canvas, opts = {}) {
    const o = { canvas, ctx: canvas.getContext('2d', { alpha: opts.alpha !== false }), w: 1, h: 1, dpr: 1, dirty: true };
    const host = opts.host || canvas.parentElement || canvas;
    const apply = () => {
      const r = host.getBoundingClientRect();
      // hidden (cinema hides the rails and deck with display:none): keep the backing store as it is, so the
      // way back doesn't reallocate 20 canvases and re-layout every panel on one frame
      if (r.width < 1 || r.height < 1) return;
      const dpr = Math.min(2, window.devicePixelRatio || 1);
      const w = Math.max(1, Math.round(r.width)), h = Math.max(1, Math.round(r.height));
      if (w === o.w && h === o.h && dpr === o.dpr && canvas.width) return;
      o.w = w; o.h = h; o.dpr = dpr;
      canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr);
      o.ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      o.dirty = true;
      if (opts.onResize) opts.onResize(o);
    };
    o.resize = apply;
    if (window.ResizeObserver) new ResizeObserver(apply).observe(host);
    _fits.push(o);
    apply();
    return o;
  };
  /** re-fit every canvas made by PL.fitCanvas (one shared listener instead of one per canvas) */
  PL.refitCanvases = () => { for (const o of _fits) { try { o.resize(); } catch (e) { PL.reportError('fitCanvas', e); } } };
  if (!window.ResizeObserver) window.addEventListener('resize', PL.refitCanvases);
  // devicePixelRatio watch: a resolution media query fires once when the DPR changes (window moved
  // to another display, browser zoom); main.js also polls PL.checkDpr() at 2 Hz as a fallback for
  // environments that don't dispatch media-query changes. Re-arms on every change.
  let _dpr = window.devicePixelRatio || 1, _mq = null;
  const _onMq = () => PL.checkDpr();
  const armDpr = () => {
    if (!window.matchMedia) return;
    if (_mq) { if (_mq.removeEventListener) _mq.removeEventListener('change', _onMq); else if (_mq.removeListener) _mq.removeListener(_onMq); }
    _mq = window.matchMedia(`(resolution: ${_dpr}dppx)`);
    if (_mq.addEventListener) _mq.addEventListener('change', _onMq); else if (_mq.addListener) _mq.addListener(_onMq);
  };
  PL.checkDpr = () => {
    const d = window.devicePixelRatio || 1;
    if (d === _dpr) return false;
    _dpr = d;
    armDpr();
    PL.refitCanvases();
    PL.bus.emit('dpr', { dpr: d });
    return true;
  };
  armDpr();
  /** Create a canvas that fills a panel body (absolute inset 0) and fit it. */
  PL.panelCanvas = function (body, opts) {
    const c = document.createElement('canvas');
    c.className = 'fill';
    body.appendChild(c);
    return PL.fitCanvas(c, Object.assign({ host: body }, opts || {}));
  };

  /* ------------------------------------------------------------ DOM helpers */
  PL.el = (tag, cls, parent, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; if (parent) parent.appendChild(e); return e; };
  PL.$ = (sel, root = document) => root.querySelector(sel);
  PL.$$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));

  /* ------------------------------------------------------------ error isolation
     Every module call goes through PL.safe so one broken module never takes
     the page down. Errors are logged once per label. */
  const _reported = new Set();
  PL.errors = [];
  PL.reportError = (label, e) => {
    if (_reported.has(label)) return;
    _reported.add(label);
    PL.errors.push({ label, message: String(e && e.message || e) });
    console.error('[PL] ' + label + ':', e);
  };
  PL.safe = (label, fn, ...args) => { try { return fn(...args); } catch (e) { PL.reportError(label, e); return undefined; } };

  /* ------------------------------------------------------------ time
     PL.time.t   = simulation seconds (stops while paused, scaled by speed)
     PL.time.real= seconds of animation since boot (sum of frame deltas, each
                   capped at 0.1 s; does not advance while the tab is hidden)
     PL.time.dt  = last frame's sim delta (0 while paused) */
  PL.time = { t: 0, dt: 0, real: 0, rdt: 0, frame: 0, speed: 1, paused: false, fps: 60, frameMs: 16.7 };

  /* ------------------------------------------------------------ the one uptime clock
     PL.uptime() -> seconds the lab session has been up. It is the ONLY uptime on
     screen: the header UPTIME, HOST, transcripts and any relative timestamp use it
     (wall-clock time of day appears only in the header clock). The lab was already
     running when the page opened (a fixed session fiction, PL.UPTIME0); after that
     it advances with real elapsed time, including while the tab is hidden.
     PL.uptimeAt(simT) converts a sim timestamp (sim.t of an event) to that clock. */
  PL.UPTIME0 = 3 * 3600 + 20 * 60 + 34;
  const _uptimeT0 = performance.now();
  PL.uptime = () => PL.UPTIME0 + (performance.now() - _uptimeT0) / 1000;
  PL.uptimeAt = (simT) => PL.uptime() - Math.max(0, (PL.time.t - simT) / (PL.time.speed || 1));

  /* ------------------------------------------------------------ selection / hover
     PL.stage.selected (paper index, -1 = none) is the single source of truth; the
     stage overlay keeps it and it persists until cleared (Esc, empty-space click,
     clicking the selected item again). PL.selected() / PL.hovered() read it and
     fall back to the last bus 'select' / 'hover' when the overlay isn't running. */
  const _focus = { sel: -1, hov: -1 };
  const _paperOf = (d) => (d && Number.isInteger(d.paper) && d.paper >= 0 ? d.paper : -1);
  PL.bus.on('select', (d) => { _focus.sel = _paperOf(d); });
  PL.bus.on('hover', (d) => { _focus.hov = _paperOf(d); });
  PL.selected = () => (PL.stage && Number.isInteger(PL.stage.selected) ? PL.stage.selected : _focus.sel);
  PL.hovered = () => (PL.stage && Number.isInteger(PL.stage.hover) ? PL.stage.hover : _focus.hov);

  /* ------------------------------------------------------------ shared time crosshair
     Bus 'xhair' {age: seconds before now | null, source}. A panel hovering a time
     axis calls PL.emitXhair(age, source) (throttled to 30/s, dedups clears); every
     time-series panel may read PL.xhair {age, source} in frame() and draw a 1px dim
     vertical line at that age, ignoring its own source. */
  PL.xhair = { age: null, source: null, t: -1 };
  PL.bus.on('xhair', (d) => {
    const a = d && d.age != null && isFinite(d.age) ? Math.max(0, +d.age) : null;
    PL.xhair.age = a; PL.xhair.source = a == null ? null : (d && d.source) || null; PL.xhair.t = PL.time.real;
  });
  let _xhT = -1, _xhLast;
  PL.emitXhair = (age, source) => {
    const now = performance.now();
    if (age == null) { if (_xhLast === null) return; _xhLast = null; PL.bus.emit('xhair', { age: null, source }); return; }
    if (now - _xhT < 33) return;
    _xhT = now; _xhLast = age;
    PL.bus.emit('xhair', { age, source });
  };

  /* ------------------------------------------------------------ shared pulse timing
     One envelope for every reaction to the same event, so a dispatch / outcome
     visibly lands in all the panels it touches at the same instant:
       PL.pulse(key)       start (or restart) a pulse now
       PL.pulseV(key)      0..1: linear attack over 80 ms, exponential decay ~600 ms
     Keys pulsed automatically from the bus (see the end of sim.js):
       'paper:<i>'  dispatch / land / outcome on that paper
       'agent:<i>'  dispatch / complete of that agent
       'dispatch', 'land', 'outcome:match', 'outcome:review', 'review' (header count changed) */
  const _pulses = new Map();
  PL.pulse = (key) => { _pulses.set(key, PL.time.real); };
  PL.pulseEnv = (age) => (age < 0 ? 0 : age < 0.08 ? age / 0.08 : Math.exp(-(age - 0.08) / 0.2));
  PL.pulseV = (key) => {
    const t0 = _pulses.get(key);
    if (t0 === undefined) return 0;
    const v = PL.pulseEnv(PL.time.real - t0);
    if (v < 0.004 && PL.time.real - t0 > 0.1) { _pulses.delete(key); return 0; }
    return v;
  };

  /* ------------------------------------------------------------ registries
     PANELS:
       PL.panel('feed', {
         fps: 30,                       // max redraw rate (default 30). 0 = only when you call api.invalidate()
         init(api) {},                  // api = { root, body, foot, meta, header, id, invalidate() }
         frame(dt, t, api) {},          // called at most `fps` times/sec; dt = seconds since this panel's last frame
         expand(isExpanded, api) {},    // optional: panel was enlarged / restored
       })
     STAGE MODULES (WebGL, see stage/gl.js):
       PL.stageModule('ring', { order: 30, init(stage) {}, update(dt, t, stage) {}, draw(stage) {}, resize(stage) {} })
     Both registries are executed by main.js after DOM + fonts are ready. */
  PL.panels = new Map();
  PL.panel = (id, def) => { PL.panels.set(id, def); };
  PL.stageModules = [];
  PL.stageModule = (name, def) => { def.name = name; PL.stageModules.push(def); };

  /* constants describing the shared world geometry (see stage/gl.js) */
  PL.WORLD = {
    R_IN: 1.0,       // inner rail of the turntable ring
    R_BAND0: 1.045,  // band (black data ring) inner edge
    R_BAND1: 1.31,   // band outer edge
    R_OUT: 1.325,    // outer rail (tick ruler)
    R_STREAK0: 1.345,// radial streak field starts here
    R_STREAK1: 2.9,  // ...and can reach this far
    SEG: 64,         // ring is divided into 64 segments, one per paper
  };
})();
