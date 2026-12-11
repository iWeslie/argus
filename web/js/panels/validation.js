/* =====================================================================
   ARGUS — panel 'validation'  ·  VALIDATION / SAMPLE BUFFER
   Three scrolling 30 Hz sample buffers straight from PL.sim.series:
     MASS       relative mass drift   (band ±1e-3)
     STABILITY  CFL number            (limit 0.90)
     RESIDUAL   ‖u − u_ref‖ / ‖u_ref‖ (assert r < 2.5e-3, see DATA.CODE)
   1px light traces, labels + unit at left, a live value tag at the right that
   rides the write head, faint baseline, 1 s / 5 s sample ticks that scroll
   with the data, spike markers (hairline drop from the peak, pink while a
   paper under review is in flight), and a capped vertical marker for every
   validation 'outcome' event (pink = further review). Deck view auto-gains
   (eased robust range) like a scope; hover / click a marker cross-links its
   paper ('hover' / 'select'), the selected paper's markers are emphasised.
   Hovering the buffer emits the shared time crosshair (bus 'xhair'); other
   time-series panels' crosshair is drawn as a dim hairline.
   Expanded: calibrated y axes, tolerance lines, per-lane distribution +
   stats in the lane's own units, time axis, outcome labels. Portrait
   (phone / tall overlay): lane headers above full-width traces.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const S = sim.series;
  const clamp = PL.clamp;
  const F = (v) => Math.max(7, v);   // canvas text floor (CSS px)

  /* value domain for each lane (series values are ~0.1..1.1). `val` maps a raw sample to the
     lane's physical unit, `fmtV` formats a value in that unit; stats are computed on val(). */
  const expo1 = (d) => (Math.abs(d) < 1e-12 ? '0' : Math.abs(d).toExponential(1));
  const LANES = [
    { key: 'mass', label: 'MASS', unit: 'Δm/m', lo: 0.04, hi: 1.0,
      val: (v) => (v - 0.5) * 4e-3,
      fmtV: (d) => { if (Math.abs(d) < 1e-9) return '0'; return (d >= 0 ? '+' : '−') + Math.abs(d).toExponential(1); },
      fmtS: (d) => expo1(d),
      tol: [0.25, 0.75], tolTxt: '±1.0e-3', bad: (v) => v < 0.25 || v > 0.75 },
    { key: 'stability', label: 'STABILITY', unit: 'CFL', lo: 0.08, hi: 1.12,
      val: (v) => v * 0.9,
      fmtV: (d) => d.toFixed(3),
      fmtS: (d) => d.toFixed(3),
      tol: [1.0], tolTxt: 'cfl 0.90', bad: (v) => v > 1.0 },
    { key: 'residual', label: 'RESIDUAL', unit: 'rel. L2', lo: 0.05, hi: 1.08, log: true,
      val: (v) => Math.pow(10, -5 + v * 3),
      fmtV: (d) => d.toExponential(1),
      tol: [0.8], tolTxt: 'tol 2.5e-3', bad: (v) => v > 0.8 },
  ];
  for (const L of LANES) L.fmt = (v) => L.fmtV(L.val(v));
  const N = S.mass.n;
  const buf = LANES.map(() => new Float32Array(N));

  /* ------------------------------------------------------------ absolute sample clock
     abs counts every sample the sim has pushed. Between two calls the ring index gives the advance
     exactly, but only modulo N: while the panel is hidden (no frames) whole laps are lost. The sim
     pushes at 30 Hz of sim time, so the laps missed are recovered from sim.t. tickClock() also runs
     in the 'outcome' handler, so markers are stamped with the current sample even while hidden. */
  let abs = N, lastI = S.mass.i, lastT = sim.t;
  function tickClock() {
    const i = S.mass.i, t = sim.t;
    let d = (i - lastI + N) % N;
    const expect = (t - lastT) * 30;
    if (expect > N * 0.5) d += Math.max(0, Math.round((expect - d) / N)) * N;
    lastI = i; lastT = t;
    abs += d;
  }
  /* sub-sample scroll: the buffer is drawn at a fractional display head HD[0] that advances with
     sim time (30 samples / s) and trails the newest sample by ~0.75 sample, so the 30 Hz data
     scrolls continuously at the display rate instead of jumping one sample every other frame.
     HD = [head, sim.t of the last update]; lag = abs - head is kept within [0, 1.5]. */
  const HD = new Float64Array([N - 0.75, sim.t]);
  function tickHead() {
    const st = sim.t, d = st - HD[1];
    HD[1] = st;
    let h = HD[0];
    if (d > 0 && d < 1) {
      h += 30 * d;
      h += (abs - 0.75 - h) * Math.min(1, d);   // slow pull toward the centre of the band
    }
    if (h > abs) h = abs; else if (h < abs - 1.5) h = abs - (Math.abs(abs - 1.5 - h) > 3 ? 0.75 : 1.5);
    HD[0] = h;
  }
  const lagOf = () => abs - HD[0];
  const markers = [];               // {abs, result, paper}
  const mHit = [];                  // on-screen marker x positions (for hover / click)
  const spikeSeen = LANES.map(() => 0), spikeCount = LANES.map(() => 0);
  let glitch = 0;                       // 1 while a paper heading for review is being worked on
  /* selection (contract): PL.stage.selected is the single source of truth and persists until
     cleared; hover is transient. Bus events are the fallback when the overlay is not running. */
  let busSel = -1, busHov = -1;
  function selPaper() { if (PL.selected) return PL.selected(); const st = PL.stage; return st && typeof st.selected === 'number' ? st.selected : busSel; }
  function hovPaper() { if (PL.hovered) return PL.hovered(); const st = PL.stage; return st && typeof st.hover === 'number' ? st.hover : busHov; }
  /* shared time crosshair: own hover (age in s) + the last one another panel emitted */
  let xhOwn = null, xhExt = null, xhLast = 0;
  function emitXhair(age) {
    if (PL.emitXhair) { PL.emitXhair(age, 'validation'); return; }
    const now = performance.now();
    if (age != null && now - xhLast < 33) return;
    xhLast = now;
    PL.bus.emit('xhair', { age, source: 'validation' });
  }
  let geo = null;                       // buffer geometry of the last frame (x0, x1, dx, h)
  const geoObj = { x0: 0, x1: 0, yTop: 0, yBot: 0 };
  function setGeo(x0, x1, yTop, yBot) { geoObj.x0 = x0; geoObj.x1 = x1; geoObj.yTop = yTop; geoObj.yBot = yBot; geo = geoObj; }
  /* text widths: measured once per (string, size, weight) — measureText allocates a TextMetrics */
  const MW = new Map();
  function mw(s, sz, wt) {
    let m = MW.get(s);
    if (!m) { m = new Map(); MW.set(s, m); }
    const k = Math.round(sz * 100) * 1000 + wt;
    let v = m.get(k);
    if (v === undefined) { font(sz, wt); v = ctx.measureText(s).width; m.set(k, v); }
    return v;
  }
  PL.bus.on('fontsready', () => MW.clear());

  /* deck view auto-gain: like a scope's AUTO mode the visible window follows the robust
     (2nd..98th percentile) range of the buffer, eased so it never jumps; single-sample
     spikes are left out of the fit so they read as spikes. The expanded view uses the
     calibrated fixed scale with tolerance lines instead. */
  const gain = LANES.map((L) => ({ lo: L.lo, hi: L.hi, tlo: 0.5, thi: 0.5, at: -1, init: false }));
  const sortBuf = new Float32Array(N);
  function autoRange(li, a, dt) {
    const G = gain[li];
    if (G.at !== abs) {   // the robust range only changes when a sample arrives
      G.at = abs;
      sortBuf.set(a); sortBuf.sort();
      const p0 = sortBuf[Math.floor(N * 0.02)], p1 = sortBuf[Math.floor(N * 0.98)];
      const mid = (p0 + p1) / 2, span = Math.max(0.22, (p1 - p0) * 1.32);
      G.tlo = mid - span / 2; G.thi = mid + span / 2;
    }
    if (!G.init || dt <= 0) { if (!G.init) { G.lo = G.tlo; G.hi = G.thi; G.init = true; } return G; }
    const e = Math.exp(-1.4 * dt);   // PL.damp(cur, target, 1.4, dt)
    G.lo = G.tlo + (G.lo - G.tlo) * e; G.hi = G.thi + (G.hi - G.thi) * e;
    return G;
  }

  /* ------------------------------------------------------------ drawing helpers */
  let ctx = null, curFont = '';
  function font(sz, wt) { const f = PL.font(sz, wt); if (f !== curFont) { ctx.font = f; curFont = f; } }
  function text(s, x, y, sz, wt, col, align) { font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align || 'left'; ctx.fillText(s, x, y); }
  const LS = new Map();   // letter-spacing strings per size (built once)
  const lsOf = (sz) => { const k = Math.round(sz * 100); let v = LS.get(k); if (v === undefined) { v = (sz * 0.09).toFixed(2) + 'px'; LS.set(k, v); } return v; };
  function label(s, x, y, sz, col, align) { ctx.letterSpacing = lsOf(sz); text(s, x, y, sz, 500, col, align); ctx.letterSpacing = '0px'; }
  let dpr = 2;
  const snap = (v) => Math.round(v * dpr) / dpr;   // device-pixel snap: crisp 1 px marks that still move in sub-CSS-px steps
  function rect(x, y, w, h, col) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h); }
  function tw(s, sz, wt) { font(sz, wt); return ctx.measureText(s).width; }
  const grey = PL.grey;
  const pink = (a) => PL.rgba(PL.C.pink || '#e9a5b0', a);
  function dashH(x0, x1, y, col, on, off) { ctx.fillStyle = col; y = Math.round(y); for (let x = x0; x < x1; x += on + off) ctx.fillRect(x, y, Math.min(on, x1 - x), 1); }

  /* ------------------------------------------------------------ lane
     draws one buffer into [x0, x1] x [top, top + hgt]; labels: 'left' (label + unit column at lx),
     or 'none' (the caller draws a header row, portrait) */
  /* per-lane results of the last drawLane (reused objects: no per-frame allocation) */
  const LG = LANES.map(() => ({ a: null, lo: 0, hi: 1, cl: 1.12, y0: 0, y1: 1, spikes: 0, dx: 1, first: 0, yOf: null }));
  for (const g of LG) g.yOf = (v) => g.y1 - clamp((v - g.lo) / (g.hi - g.lo), -0.06, g.cl) * (g.y1 - g.y0);
  /* live readout strings, re-formatted only when the newest sample changes */
  const fmtAt = LANES.map(() => -1), fmtStr = LANES.map(() => '');
  function drawLane(li, x0, x1, top, hgt, lx, ex, fs, dt, labels) {
    const L = LANES[li];
    const a = buf[li];
    const g = LG[li];
    S[L.key].toArray(a);
    const n = N;
    const pad = ex ? Math.max(6, hgt * 0.1) : Math.max(2, hgt * 0.1);
    const y0 = top + pad, y1 = top + hgt - pad;
    const G = ex ? L : autoRange(li, a, dt);
    const lo = G.lo, hi = G.hi, cl = ex ? 1.04 : 1.12;
    g.a = a; g.lo = lo; g.hi = hi; g.cl = cl; g.y0 = y0; g.y1 = y1;
    const yOf = g.yOf;
    const ys = (y1 - y0) / (hi - lo);   // inlined yOf in the per-sample loops
    const dx = (x1 - x0) / (n - 1);
    const now = a[n - 1];
    // sub-sample scroll: sample k sits at x0 + (k + lag) * dx; the newest (lag ≤ 1.5 samples) is
    // clipped at x1 by an interpolated end point
    const lag = lagOf(), kEnd = n - 1 - lag;

    // baseline (the nominal value) + tolerance lines
    rect(x0, Math.round(yOf(0.5)), x1 - x0, 1, '#1f1f1f');
    if (!ex) for (const tv of L.tol) { if (tv > lo && tv < hi) dashH(x0, x1, yOf(tv), PL.rgba(PL.C.pink, 0.2), 2, 5); }
    if (ex) {
      for (const tv of L.tol) dashH(x0, x1, yOf(tv), PL.rgba(PL.C.pink, 0.32), 3, 4);
      text(L.tolTxt, x1 - 2, yOf(L.tol[L.tol.length - 1]) - fs * 0.7, F(fs * 0.8), 400, PL.rgba(PL.C.pink, 0.6), 'right');
      // y ticks
      for (const tv of TICKS) {
        const y = Math.round(yOf(tv));
        rect(x0 - 4, y, 3, 1, '#333');
        text(L.fmt(tv), x0 - 7, y + 0.5, F(fs * 0.75), 400, PL.C.faint, 'right');
      }
    }
    // sample ticks: every 1 s (30 samples) a short tick, every 5 s a faint full-height line
    const first = abs - (n - 1);
    for (let s = Math.ceil((first + lag) / 30) * 30; s <= abs; s += 30) {
      const xf = x0 + (s - first + lag) * dx;
      if (xf > x1 + 0.5) break;
      const x = snap(xf);
      if (s % 150 === 0) rect(x, top + 1, 1, hgt - 2, '#161616');
      rect(x, top + hgt - (ex ? 5 : 3), 1, ex ? 4 : 2, '#2e2e2e');
    }

    // spikes: a single-sample excursion above both neighbours
    let spikes = 0;
    const hot = li === 1 && glitch > 0;
    for (let k = 1; k < n - 1; k++) {
      const ak = a[k];
      const d = ak - Math.max(a[k - 1], a[k + 1]);
      if (d > 0.1) {
        const sAbs = first + k;
        if (sAbs > spikeSeen[li]) { spikeSeen[li] = sAbs; spikeCount[li]++; }
        spikes++;
        if (k > kEnd) continue;   // not scrolled in yet
        let u = (ak - lo) / (hi - lo); u = u < -0.06 ? -0.06 : u > cl ? cl : u;
        const x = snap(x0 + (k + lag) * dx), y = y1 - u * (y1 - y0);
        rect(x, y, 1, y1 + pad * 0.6 - y, hot ? pink(0.5) : grey(0.62, 0.34));
        if (ex) rect(x - 1, Math.round(y) - 1, 3, 2, hot ? PL.C.pink : '#f2f2f2');
        else rect(x, Math.round(y) - 1, 1, 2, hot ? PL.C.pink : '#ffffff');
      }
    }

    // the trace (newest end interpolated at x1)
    ctx.beginPath();
    const kLast = Math.floor(kEnd);
    for (let k = 0; k <= kLast; k++) {
      let u = (a[k] - lo) / (hi - lo); u = u < -0.06 ? -0.06 : u > cl ? cl : u;
      const x = x0 + (k + lag) * dx, y = y1 - u * (y1 - y0);
      if (k === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    }
    const fk = kEnd - kLast, vEnd = kLast + 1 < n ? a[kLast] + (a[kLast + 1] - a[kLast]) * fk : a[kLast];
    const hy = yOf(vEnd);
    ctx.lineTo(x1, hy);
    ctx.lineJoin = 'round'; ctx.lineCap = 'round';
    ctx.lineWidth = ex ? 1.35 : 1.2;
    ctx.strokeStyle = L.bad(now) ? '#e2d0d3' : '#d6d6d6';
    ctx.stroke();
    // newest-sample head (rides the interpolated end of the trace)
    rect(Math.round(x1) - 1, snap(hy) - 1, 3, 3, '#ffffff');

    // live readout at the right: a value tag that rides the write head's height
    const bad = L.bad(now);
    const tfs = F(fs * (ex ? 0.95 : 0.9));
    const ty = clamp(hy, top + tfs * 0.7, top + hgt - tfs * 0.7);
    const tx = Math.round(x1) + 6;
    rect(Math.round(x1) + 2, snap(hy), 3, 1, '#5a5a5a');
    if (Math.abs(ty - hy) > 1) rect(Math.round(x1) + 4, Math.round(Math.min(ty, hy)), 1, Math.abs(Math.round(ty - hy)) + 1, '#3a3a3a');
    if (fmtAt[li] !== abs) { fmtAt[li] = abs; fmtStr[li] = L.fmt(now); }
    text(fmtStr[li], tx, ty + 0.5, tfs, 500, bad ? PL.C.pink : '#e6e6e6');

    // label (+ unit / spike count) at the left; the unit line is dropped when the lane is too short
    if (labels === 'left') {
      const lfs = F(fs * 0.92), ufs = F(fs * 0.8);
      label(L.label, lx, top + lfs * 0.95, lfs, PL.C.dim);
      if (hgt >= lfs * 1.4 + ufs * 1.35) text(L.unit, lx, top + lfs * 1.4 + ufs * 0.75, ufs, 400, PL.C.faint);
      if (ex) {
        text(`${spikeCount[li]} spikes`, lx, top + fs * 3.65, F(fs * 0.82), 400, spikes ? PL.C.fg2 : PL.C.faint);
        text(L.tolTxt, lx, top + fs * 5.0, F(fs * 0.82), 400, PL.rgba(PL.C.pink, 0.7));
      }
    }
    g.spikes = spikes; g.dx = dx; g.first = first;
    return g;
  }
  const TICKS = [0.25, 0.5, 0.75];

  /* distribution + stats (expanded). Stats are computed on the lane's physical values, so μ, σ,
     min and max share one unit; the log-scaled residual reports the geometric mean and σ in dex. */
  function laneStats(li, a) {
    const L = LANES[li], n = a.length;
    let mu = 0, mn = Infinity, mx = -Infinity, sd = 0;
    if (L.log) {
      // log10 of val() is linear in the raw sample: -5 + 3v
      for (let k = 0; k < n; k++) mu += -5 + 3 * a[k];
      mu /= n;
      for (let k = 0; k < n; k++) { const e = -5 + 3 * a[k]; sd += (e - mu) * (e - mu); mn = Math.min(mn, L.val(a[k])); mx = Math.max(mx, L.val(a[k])); }
      sd = Math.sqrt(sd / n);
      return { rows: [['μg', L.fmtV(Math.pow(10, mu))], ['σ', `${sd.toFixed(2)} dex`], ['min', L.fmtV(mn)], ['max', L.fmtV(mx)]], muRaw: (mu + 5) / 3 };
    }
    for (let k = 0; k < n; k++) { const v = L.val(a[k]); mu += v; mn = Math.min(mn, v); mx = Math.max(mx, v); }
    mu /= n;
    for (let k = 0; k < n; k++) { const v = L.val(a[k]); sd += (v - mu) * (v - mu); }
    sd = Math.sqrt(sd / n);
    let muRaw = 0; for (let k = 0; k < n; k++) muRaw += a[k]; muRaw /= n;
    return { rows: [['μ', L.fmtV(mu)], ['σ', L.fmtS(sd)], ['min', L.fmtV(mn)], ['max', L.fmtV(mx)]], muRaw };
  }
  function drawHist(li, x, hw, g, muRaw) {
    const L = LANES[li], a = g.a, bins = 18, hist = new Float32Array(bins);
    for (let k = 0; k < a.length; k++) { const b = Math.floor(clamp((a[k] - L.lo) / (L.hi - L.lo), 0, 0.999) * bins); hist[b]++; }
    let hm = 1; for (const v of hist) hm = Math.max(hm, v);
    const bh = (g.y1 - g.y0) / bins;
    for (let b = 0; b < bins; b++) {
      const y = g.y1 - (b + 1) * bh;
      const ww = (hist[b] / hm) * hw;
      rect(x, Math.round(y) + 1, Math.max(ww, hist[b] ? 1 : 0), Math.max(1, Math.round(bh) - 1), grey(0.25 + 0.4 * hist[b] / hm));
    }
    rect(x, Math.round(g.yOf(muRaw)), hw, 1, '#e0e0e0');
  }
  function drawDist(li, x, w, top, hgt, g, fs) {
    const st = laneStats(li, g.a);
    const hw = Math.min(70, w * 0.4);
    drawHist(li, x, hw, g, st.muRaw);
    const sx = x + hw + 14;
    for (let k = 0; k < st.rows.length; k++) {
      const y = top + fs * 1.1 + k * fs * 1.45;
      text(st.rows[k][0], sx, y, F(fs * 0.85), 400, PL.C.dim);
      text(st.rows[k][1], sx + fs * 3.2, y, F(fs * 0.85), 400, PL.C.fg2);
    }
  }

  /* ------------------------------------------------------------ outcome markers + crosshair */
  const mHitPool = [];
  function drawMarkers(x0, x1, yTop, yBot, fs, ex, labelY) {
    const first = abs - (N - 1), dx = (x1 - x0) / (N - 1), lag = lagOf();
    const sp = selPaper(), hp = hovPaper();
    let inBuf = 0, nh = 0;
    for (let i = 0; i < markers.length; i++) {
      const m = markers[i];
      if (m.abs < first || m.abs > abs) continue;
      inBuf++;
      const xf = x0 + (m.abs - first + lag) * dx;
      if (xf > x1 + 0.25) continue;   // stamped this instant: scrolls in on the next frame
      const x = snap(xf);
      const fresh = Math.exp(-(abs - m.abs) / 30);
      const rev = m.result === 'review';
      const hl = m.paper === sp, hv = m.paper === hp;
      const hit = mHitPool[nh] || (mHitPool[nh] = { x: 0, paper: -1 });
      hit.x = x; hit.paper = m.paper; mHit[nh++] = hit;
      // a hairline per validation outcome; fresh ones brighter, review ones pink
      rect(x, yTop, 1, yBot - yTop, hl ? '#f4f4f4' : hv ? '#9a9a9a' : rev ? pink(0.14 + 0.36 * fresh) : grey(0.2 + 0.22 * fresh, 0.45 + 0.4 * fresh));
      // tiny cap so the event reads as a marker, not a gridline
      rect(x - 1, yTop, 3, 2, hl ? '#f4f4f4' : rev ? pink(0.5 + 0.5 * fresh) : grey(0.35 + 0.5 * fresh));
      if (ex || hl || hv) text(sim.papers[m.paper].id, x + 3, labelY, F(fs * 0.75), rev || hl ? 700 : 400, hl ? '#f4f4f4' : rev ? PL.C.pink : PL.C.dim);
    }
    if (mHit.length !== nh) mHit.length = nh;
    return inBuf;
  }
  function drawXhair(x0, x1, yTop, yBot, fs, ex, axisY) {
    const age = xhOwn != null ? xhOwn : xhExt;
    if (age == null) return;
    const dx = (x1 - x0) / (N - 1);
    const x = Math.round(x1 - age * 30 * dx);
    if (x < x0 || x > x1) return;
    rect(x, yTop, 1, yBot - yTop, xhOwn != null ? 'rgba(255,255,255,0.5)' : 'rgba(255,255,255,0.26)');
    if (xhOwn != null && ex) {
      const s = `-${age.toFixed(2)}s`, fz = F(fs * 0.8);
      const w0 = tw(s, fz, 500) + 6;
      const bx = clamp(x - w0 / 2, x0, x1 - w0);
      rect(bx, axisY - fz * 0.75, w0, fz * 1.5, '#0e0e0e');
      text(s, bx + 3, axisY, fz, 500, '#e8e8e8');
    }
  }

  /* ------------------------------------------------------------ layouts */
  function drawLandscape(w, h, ex, dt) {
    const fs = ex ? clamp(h / 52, 9.5, 12) : clamp(h / 12, 7, 9);
    // left: lane labels · middle: the buffer · right: value tags (+ distribution when expanded)
    const lfs = F(fs * 0.92);
    const labW = mw('STABILITY', lfs, 500) + 9 * lfs * 0.09;
    const lw = ex ? Math.round(clamp(w * 0.11, 110, 170)) : Math.round(Math.max(labW + fs * 1.1, w * 0.2));
    const tagW = Math.ceil(mw('+0.0e-0', F(fs * (ex ? 0.95 : 0.9)), 500)) + 8;
    const distW = ex ? Math.round(clamp(w * 0.17, 150, 260)) : 0;
    const axisH = ex ? fs * 2.2 : 0;
    const x0 = lw, x1 = w - distW - tagW - (ex ? 22 : 2);
    const laneH = (h - axisH) / LANES.length;
    setGeo(x0, x1, 0, h - axisH);

    // buffer region: a barely lighter plate behind the traces + write head
    rect(x0 - 3, 0, x1 - x0 + 6, h - axisH, '#121212');
    rect(Math.round(x1) + 3, 0, 1, h - axisH, '#262626');
    const inBuf = drawMarkers(x0, x1, 0, h - axisH, fs, ex, fs * 0.6);
    const dx = (x1 - x0) / (N - 1);
    for (let li = 0; li < LANES.length; li++) {
      const top = li * laneH;
      if (li > 0 && ex) rect(0, Math.round(top), w, 1, '#1a1a1a');
      const g = drawLane(li, x0, x1, top, laneH, 0, ex, fs, dt, 'left');
      if (ex) drawDist(li, x1 + tagW + 22, distW, top, laneH, g, fs);
    }
    const ay = h - axisH * 0.45;
    if (ex) {
      // time axis
      rect(x0, Math.round(h - axisH + 2), x1 - x0, 1, '#262626');
      const span = (N - 1) / 30;
      for (let s = 0; s <= Math.floor(span); s++) {
        const x = Math.round(x1 - s * 30 * dx);
        rect(x, Math.round(h - axisH + 2), 1, 3, '#3a3a3a');
        if (s % 2 === 0) text(s === 0 ? 'now' : `-${s}s`, x, ay, F(fs * 0.8), 400, PL.C.faint, 'center');
      }
      text(`${N} smp · 30 Hz`, w, ay, F(fs * 0.8), 400, PL.C.dim, 'right');
      text(`${inBuf} outcome${inBuf === 1 ? '' : 's'} in buffer`, 0, ay, F(fs * 0.8), 400, PL.C.faint);
    }
    drawXhair(x0, x1, 0, h - axisH, fs, ex, ay);
  }

  /* portrait (phone / tall overlay): marker id row, then per lane a header line, a full-width
     trace with y ticks, value tag and a narrow histogram, and a stats line; time axis below */
  function drawPortrait(w, h, dt) {
    const fs = clamp(Math.min(w / 34, h / 60), 9, 11);
    const sfs = F(fs * 0.82);
    const markH = Math.round(fs * 1.5), axisH = Math.round(fs * 2.4);
    const laneH = (h - markH - axisH) / LANES.length;
    const tickW = Math.ceil(tw('−1.0e-3', F(fs * 0.75), 400)) + 10;
    const tagW = Math.ceil(tw('+0.0e-0', F(fs * 0.95), 500)) + 8;
    const hw = Math.round(clamp(w * 0.1, 26, 60));
    const x0 = tickW, x1 = w - tagW - hw - 12;
    const headH = fs * 1.7, statH = fs * 1.7;
    setGeo(x0, x1, markH, h - axisH);
    rect(x0 - 3, markH, x1 - x0 + 6, h - axisH - markH, '#121212');
    rect(Math.round(x1) + 3, markH, 1, h - axisH - markH, '#262626');
    const inBuf = drawMarkers(x0, x1, markH, h - axisH, fs, true, markH * 0.45);
    for (let li = 0; li < LANES.length; li++) {
      const L = LANES[li];
      const top = markH + li * laneH;
      if (li > 0) rect(0, Math.round(top), w, 1, '#1a1a1a');
      const tTop = top + headH, tH = laneH - headH - statH;
      const g = drawLane(li, x0, x1, tTop, tH, 0, true, fs, dt, 'none');
      // header: LABEL  unit · n spikes (the tolerance is labelled on its own line)
      const hy = top + headH * 0.55;
      label(L.label, 0, hy, F(fs * 0.92), PL.C.dim);
      let x = tw(L.label, F(fs * 0.92), 500) + L.label.length * F(fs * 0.92) * 0.09 + fs;
      text(L.unit, x, hy, sfs, 400, PL.C.faint); x += tw(L.unit, sfs, 400) + fs;
      const sp = `${spikeCount[li]} spikes`;
      text(sp, x, hy, sfs, 400, g.spikes ? PL.C.fg2 : PL.C.faint);
      // histogram right of the value tag, stats under the trace
      const st = laneStats(li, g.a);
      drawHist(li, w - hw, hw, g, st.muRaw);
      const sy = top + laneH - statH * 0.45;
      const cw = (w - x0) / 4;
      st.rows.forEach(([k, v], j) => {
        const xx = x0 + j * cw;
        text(k, xx, sy, sfs, 400, PL.C.dim);
        text(v, xx + tw(k + ' ', sfs, 400), sy, sfs, 400, PL.C.fg2);
      });
    }
    // time axis
    const dx = (x1 - x0) / (N - 1);
    const ay = h - axisH * 0.4;
    rect(x0, Math.round(h - axisH + 2), x1 - x0, 1, '#262626');
    const span = (N - 1) / 30;
    for (let s = 0; s <= Math.floor(span); s++) {
      const x = Math.round(x1 - s * 30 * dx);
      rect(x, Math.round(h - axisH + 2), 1, 3, '#3a3a3a');
      if (s % 2 === 0) text(s === 0 ? 'now' : `-${s}s`, x, ay, F(fs * 0.8), 400, PL.C.faint, 'center');
    }
    text(`${inBuf} out.`, 0, ay, F(fs * 0.8), 400, PL.C.faint);
    drawXhair(x0, x1, markH, h - axisH, fs, true, ay);
  }

  /* ------------------------------------------------------------ panel */
  let cv = null;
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
  let setMeta = null;
  const META = [`${N} smp · 30 Hz`, '30 Hz'];
  let metaW = -1, metaEx = null;
  PL.panel('validation', {
    // continuous scroll: drawn every display frame (≈0.2 ms at deck size) with a sub-sample offset
    fps: 60,
    init(api) {
      cv = PL.panelCanvas(api.body);
      setMeta = metaFitter(api);
      api.foot.textContent = 'ILLUSTRATIVE / SOURCE CHECK REQUIRED';
      PL.bus.on('select', (e) => { busSel = e && typeof e.paper === 'number' ? e.paper : -1; });
      PL.bus.on('hover', (e) => { busHov = e && typeof e.paper === 'number' ? e.paper : -1; });
      PL.bus.on('xhair', (e) => { xhExt = e && e.source !== 'validation' && typeof e.age === 'number' ? e.age : null; });
      // hover / click an outcome marker -> cross-link the paper (offsetX: no layout read per move)
      const markerAt = (ev) => {
        const x = ev.offsetX;
        let best = -1, bd = 4;
        for (const m of mHit) { const d = Math.abs(m.x - x); if (d <= bd) { bd = d; best = m.paper; } }
        return best;
      };
      let hovEmit = -1;
      const setHover = (p) => { cv.canvas.style.cursor = p >= 0 ? 'pointer' : ''; if (p !== hovEmit) { hovEmit = p; PL.bus.emit('hover', { paper: p, source: 'validation' }); } };
      cv.canvas.addEventListener('mousemove', (ev) => {
        setHover(markerAt(ev));
        // shared time crosshair while the pointer is over the buffer
        const g = geo;
        if (g && ev.offsetX >= g.x0 && ev.offsetX <= g.x1 && ev.offsetY >= g.yTop && ev.offsetY <= g.yBot) {
          xhOwn = ((g.x1 - ev.offsetX) / ((g.x1 - g.x0) / (N - 1))) / 30;
          emitXhair(xhOwn);
        } else if (xhOwn != null) { xhOwn = null; emitXhair(null); }
      });
      cv.canvas.addEventListener('mouseleave', () => { setHover(-1); if (xhOwn != null) { xhOwn = null; emitXhair(null); } });
      cv.canvas.addEventListener('click', (ev) => {
        const p = markerAt(ev); if (p < 0) return;
        PL.bus.emit('select', { paper: p === selPaper() ? -1 : p, source: 'validation' });   // again -> clear
      });
      PL.bus.on('outcome', (e) => {
        tickClock();   // stamp with the current sample even when the panel is hidden (no frames)
        markers.push({ abs, result: e.result, paper: e.paper, t: sim.t });
        if (markers.length > 40) markers.shift();
      });
    },
    expand(on, api) { api.invalidate(); },
    /** debug: sample clock vs. marker ages (sim seconds) — used by the headless checks */
    _dbg() { return { abs, head: HD[0], markers: markers.map((m) => ({ lagS: (abs - m.abs) / 30, ageS: sim.t - m.t })) }; },
    frame(dt, t, api) {
      tickClock();
      tickHead();
      glitch = 0;
      const papers = sim.papers;
      for (let i = 0; i < papers.length; i++) { const p = papers[i]; if (p.agent !== -1 && p.result === 'review') { glitch = 1; break; } }
      ctx = cv.ctx; curFont = ''; dpr = cv.dpr;
      const w = cv.w, h = cv.h, ex = api.expanded;
      ctx.clearRect(0, 0, w, h);
      ctx.textBaseline = 'middle';
      if (ex && (w < 560 || w / h < 0.8)) drawPortrait(w, h, dt);
      else drawLandscape(w, h, ex, dt);
      if (w !== metaW || ex !== metaEx) { metaW = w; metaEx = ex; setMeta(META, w); }
    },
  });
})();
