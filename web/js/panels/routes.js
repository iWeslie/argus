/* =====================================================================
   ARGUS — panel 'routes'  ·  SOURCE / EXTRACTION ROUTES
   A 6 x 4 routing table: rows are the kinds of detail pulled out of a
   paper (equation, settings, inputs, assumptions, page refs, missing),
   columns are the route each detail travels  PAPER → EXTRACT → CODE → CHECK.
   Every row carries one token. Tokens are bound to real agent jobs:
     read  dispatch on a queued paper   → PAPER   (reading the source)
     read  dispatch on a read paper     → EXTRACT
     build dispatch                     → CODE
     review dispatch                    → CHECK
   While the fiber is in flight the cell fades in (pink underline = dispatch);
   once the job lands the cell is lit and the underline tracks the agent's
   real progress. On 'complete' the cell flashes (inverse video; pink when a
   review fails) and the token hands off to the next column. A token that
   clears CHECK closes the route (row wash + a glint running PAPER → CHECK).
   A lane left waiting > 0.9 s adopts an in-flight job no other lane carries,
   so the table keeps tracking the agents between dispatch bursts.
   Cross-link: reads PL.stage.selected / .hover (outline / dim outline on the
   lane's live cell); hover a row → 'hover', click → 'select' (again → clear).
   Type stays >= 7 px: narrow tables switch to short row labels instead.
   Expanded: in-flight detail per row, closure strip, dwell stats, column
   occupancy, closures / 10 s and a transition log — all seeded on boot by
   walking each lane backwards with the sim's job model. The closure strips
   and occupancy show / emit the shared time crosshair ('xhair'). Portrait
   overlays stack table, detail, log and stats at full width.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const ROWS = PL.DATA.ROUTES;
  const COLS = PL.DATA.ROUTE_COLS;
  const VERB = [null].concat(PL.DATA.ROUTE_VERBS); // EXTRACT/CODE/CHECK verbs
  const NC = COLS.length, NR = ROWS.length;
  const HOLD = 0.45;        // s a finished cell holds before the token hands off
  const STRIP_S = 120;      // closure strip window (expanded)
  const clamp = PL.clamp;

  /* ------------------------------------------------------------ state */
  const lanes = [];
  const trans = [];         // transition log (newest last)
  const dwell = [0, 0, 0, 0].map(() => ({ n: 0, mean: 0 }));
  const closedHist = new Float32Array(18); // routed per 10 s bucket, last 3 min
  let closedTotal = 0, histBucket = -1;
  /* selection (contract): PL.stage.selected is the single source of truth and persists until
     cleared; hover is transient. Bus events are the fallback when the overlay is not running. */
  let busSel = -1, busHov = -1;
  function selPaper() { if (PL.selected) return PL.selected(); const st = PL.stage; return st && typeof st.selected === 'number' ? st.selected : busSel; }
  function hovPaper() { if (PL.hovered) return PL.hovered(); const st = PL.stage; return st && typeof st.hover === 'number' ? st.hover : busHov; }
  /* shared time crosshair (bus 'xhair'): drawn on the closure strips / occupancy (expanded) */
  let xhExt = null, xhOwn = null, xhLast = 0;
  function emitXhair(age) {
    if (PL.emitXhair) { PL.emitXhair(age, 'routes'); return; }
    const now = performance.now();
    if (age != null && now - xhLast < 33) return;
    xhLast = now;
    PL.bus.emit('xhair', { age, source: 'routes' });
  }
  const xhAge = () => (xhOwn != null ? xhOwn : xhExt);
  const F = (v) => Math.max(7, v);   // canvas text floor (CSS px)
  // row labels when the PAPER column cannot hold the long forms at 7 px
  const ROWS_SHORT = ['equat.', 'setting', 'inputs', 'assum.', 'pg refs', 'missing'];
  const R0 = PL.mulberry32(0x5e11);

  function mkLane(r) {
    return {
      // numeric fields that later hold fractions start as doubles (-0), so lanes keep one shape
      r, col: Math.floor(R0() * 3), u: -0, phase: 'wait', since: -R0() * 4,
      agent: -1, paper: -1, role: '', task: '', t0: -0, doneT: -0, enterT: -0,
      lit: new Float32Array(NC), flash: new Float32Array(NC), bad: new Float32Array(NC), act: new Float32Array(NC),
      spark: -1, sparkT: -0, sparkTo: -1, sweep: -0, closed: 0, marks: [], ping: -0,
    };
  }
  for (let r = 0; r < NR; r++) lanes.push(mkLane(r));

  // column occupancy history (tokens in a column, sampled every 0.5 s, 60 s window)
  const OCC_N = 120;
  const occ = [0, 1, 2, 3].map(() => new Uint8Array(OCC_N));
  let occI = 0, occAcc = 0;

  /* Pre-session history. The sim's warm-up emits no events, so the 3 minutes before boot
     are reconstructed by walking every lane BACKWARDS from its state at boot with the sim's
     own job model (idle wait 0.4–3.6 s, transit 1.1–1.8 s, work 3.5–9.5 s, x1.3 for CODE,
     20 % of CHECKs fail). One walk yields consistent transitions, closures, dwell means and
     column occupancy, so the expanded view is fully populated from the first frame. */
  const ROLE_OF = ['read', 'read', 'build', 'review'];
  function seedHistory() {
    const T0 = -STRIP_S * 1.5;
    const ev = [], busy = [], dw = [];
    for (const L of lanes) {
      const r = PL.mulberry32(0x7a11 + L.r * 977);
      let c = L.col, t;
      if (L.agent >= 0) {
        // bound at boot: back out when its job was dispatched, then how long it waited
        const a = sim.agents[L.agent];
        const bindT = sim.t - clamp(a.progress) * (a.dur || 5) - (a.travel || 1.4);
        L.enterT = bindT; L.t0 = bindT;
        busy.push({ c, s: bindT, e: Infinity });
        t = bindT - (0.4 + r() * 3.2);
      } else t = L.since;
      L.since = t;
      while (t > T0) {
        // how the token arrived in column c at time t: the previous column's job finished
        const pc = c > 0 ? c - 1 : NC - 1;
        const doneT = t - HOLD;
        const travel = 1.1 + r() * 0.7, work = (3.5 + r() * 6) * (pc === 2 ? 1.3 : 1);
        const bindT = doneT - travel - work;
        const role = ROLE_OF[pc];
        const ags = sim.agents.filter((a) => a.role === role);
        const ag = ags[Math.floor(r() * ags.length)].i;
        const paper = Math.floor(r() * sim.papers.length);
        const task = PL.pick(PL.DATA.TASKS[role], r);
        const ok = pc < NC - 1 || r() < 0.8;
        const base = { r: L.r, paper, agent: ag, task };
        if (c === 0) { L.marks.unshift(t); L.closed++; closedTotal++; ev.push(Object.assign({ t, from: NC - 1, to: NC, kind: 'route' }, base)); }
        else ev.push(Object.assign({ t, from: pc, to: c, kind: 'hand' }, base));
        ev.push(Object.assign({ t: doneT, from: pc, to: pc, kind: ok ? 'done' : 'fail' }, base));
        ev.push(Object.assign({ t: bindT, from: pc, to: pc, kind: 'bind' }, base));
        busy.push({ c: pc, s: bindT, e: t });
        dw.push({ t: doneT, c: pc, d: travel + work });
        t = bindT - (0.4 + r() * 3.2); c = pc;
      }
    }
    // transitions (newest last)
    ev.sort((a, b) => a.t - b.t);
    trans.length = 0;
    for (const e of ev.slice(-60)) trans.push(e);
    // dwell means, same running estimator as live
    dw.sort((a, b) => a.t - b.t);
    for (const s of dw) { const D = dwell[s.c]; D.n++; D.mean += (s.d - D.mean) / Math.min(D.n, 24); }
    // closures per 10 s bucket (index length-1 is the bucket sim.t is in)
    closedHist.fill(0);
    for (const L of lanes) for (const m of L.marks) { const idx = closedHist.length - 1 + Math.floor(m / 10) - Math.floor(sim.t / 10); if (idx >= 0 && idx < closedHist.length) closedHist[idx]++; }
    histBucket = Math.floor(sim.t / 10);
    // column occupancy samples every 0.5 s (k = 0 oldest)
    for (let c = 0; c < NC; c++) for (let k = 0; k < OCC_N; k++) {
      const tk = sim.t - (OCC_N - k) * 0.5;
      let n = 0; for (const b of busy) if (b.c === c && b.s <= tk && tk < b.e) n++;
      occ[c][k] = n;
    }
    occI = 0;
  }

  function targetCol(role, paper) {
    if (role === 'read') { const p = sim.papers[paper]; return p && p.stage >= 1 ? 1 : 0; }
    if (role === 'build') return 2;
    if (role === 'review') return 3;
    return -1;
  }
  function pickLane(col) {
    let best = null, bs = -1e9;
    for (const L of lanes) {
      if (L.agent >= 0 || L.phase === 'done') continue;
      let s = L.col === col ? 100 : L.col < col ? 60 + L.col * 6 : 20;
      s += Math.min(25, sim.t - L.since);
      if (s > bs) { bs = s; best = L; }
    }
    return best;
  }
  let quiet = false;
  function pushTrans(L, from, to, kind) {
    if (quiet) return;
    trans.push({ t: sim.t, r: L.r, from, to, kind, paper: L.paper, agent: L.agent, task: L.task });
    if (trans.length > 60) trans.shift();
  }
  function bind(L, a, col, state) {
    const from = L.col;
    if (col > from && L.phase === 'wait') { L.spark = from; L.sparkTo = col; L.sparkT = 0; }
    if (col !== from) { L.lit[from] = Math.max(L.lit[from], 0.6); }
    L.col = col; L.agent = a.i; L.paper = a.paper; L.role = a.role; L.task = a.task;
    L.t0 = a.t0 != null ? a.t0 : sim.t; L.phase = state === 'working' ? 'work' : 'travel';
    // dwell is measured from the job's real dispatch, also for jobs adopted mid-way
    L.enterT = state === 'working' ? sim.t - clamp(a.progress) * (a.dur || 5) - (a.travel || 1.4) : sim.t;
    L.u = state === 'working' ? a.progress : 0; L.ping = 1;
    pushTrans(L, from, col, state === 'working' ? 'adopt' : 'bind');
  }
  /* A lane that has waited ADOPT_S picks up an in-flight job no other lane carries
     (same column first, otherwise the nearest column ahead), so the table keeps
     tracking the agents between bursts of dispatches instead of going quiet. */
  const ADOPT_S = 0.9;
  function adopt() {
    let bound = null;
    for (const L of lanes) {
      if (L.agent >= 0 || L.phase !== 'wait' || sim.t - L.since < ADOPT_S) continue;
      if (!bound) { bound = new Set(); for (const K of lanes) if (K.agent >= 0) bound.add(K.agent); }
      let best = null, bs = -1;
      for (const a of sim.agents) {
        if (bound.has(a.i) || a.paper < 0 || (a.state !== 'dispatch' && a.state !== 'working')) continue;
        const col = targetCol(a.role, a.paper);
        if (col < L.col) continue;
        const sc = (col === L.col ? 10 : 6 - (col - L.col)) + (a.state === 'dispatch' ? 1 : 0) - (a.state === 'working' ? a.progress : 0);
        if (sc > bs) { bs = sc; best = { a, col }; }
      }
      if (best) { bind(L, best.a, best.col, best.a.state); bound.add(best.a.i); }
    }
  }
  function finish(L, ok) {
    L.phase = 'done'; L.doneT = sim.t; L.u = 1;
    L.flash[L.col] = 1; if (!ok) L.bad[L.col] = 1;
    const c = L.col, d = sim.t - L.enterT;
    if (d > 0 && d < 60) { const D = dwell[c]; D.n++; D.mean += (d - D.mean) / Math.min(D.n, 24); }
    pushTrans(L, c, c, ok ? 'done' : 'fail');
    L.agent = -1;
  }
  function advance(L) {
    const c = L.col;
    // when the panel was hidden (frames paused) the hand-off is back-dated to when it was due,
    // so the lane can adopt a job straight away once visible again
    const tA = Math.min(sim.t, L.doneT + HOLD);
    L.lit[c] = 1;
    if (c < NC - 1) {
      L.spark = c; L.sparkTo = c + 1; L.sparkT = 0;
      L.col = c + 1; L.phase = 'wait'; L.since = tA; L.u = 0;
      pushTrans(L, c, c + 1, 'hand');
    } else {
      L.closed++; closedTotal++; L.marks.push(tA); if (L.marks.length > 80) L.marks.shift();
      const b = Math.floor(sim.t / 10); if (b !== histBucket) rollHist(b); closedHist[closedHist.length - 1]++;
      L.sweep = 1; for (let k = 0; k < NC; k++) L.lit[k] = Math.max(L.lit[k], 0.35 + 0.65 * (k / (NC - 1)));
      L.col = 0; L.phase = 'wait'; L.since = tA; L.u = 0;
      pushTrans(L, NC - 1, NC, 'route');
    }
  }
  function rollHist(b) {
    if (histBucket < 0) { histBucket = b; return; }
    const steps = Math.min(closedHist.length, b - histBucket);
    for (let s = 0; s < steps; s++) { closedHist.copyWithin(0, 1); closedHist[closedHist.length - 1] = 0; }
    histBucket = b;
  }

  /* ------------------------------------------------------------ bus */
  function onDispatch(e) {
    const col = targetCol(e.role, e.paper);
    if (col < 0) return;
    const L = pickLane(col);
    if (!L) return;
    bind(L, sim.agents[e.agent], col, 'dispatch');
  }
  function onComplete(e) {
    for (const L of lanes) if (L.agent === e.agent) finish(L, e.ok !== false);
  }
  function onLand(e) {
    for (const L of lanes) if (L.agent === e.agent) { L.phase = 'work'; L.ping = 1; }
  }

  /* ------------------------------------------------------------ simulation of the table (per frame) */
  function step(dt) {
    const k1 = Math.exp(-dt / 2.4), k2 = Math.exp(-dt / 0.55), k3 = Math.exp(-dt / 0.9);
    if (dt > 0) adopt();
    for (const L of lanes) {
      if (L.agent >= 0) {
        const a = sim.agents[L.agent];
        if (!a || a.paper !== L.paper || (a.state !== 'dispatch' && a.state !== 'working')) finish(L, true);
        else if (a.state === 'dispatch') { L.phase = 'travel'; L.u = clamp((sim.t - L.t0) / (a.travel || 1.4)); }
        else { L.phase = 'work'; L.u = clamp(a.progress); }
      }
      if (L.phase === 'done' && sim.t - L.doneT > HOLD) advance(L);
      for (let c = 0; c < NC; c++) {
        L.lit[c] *= k1; L.flash[c] *= k2; L.bad[c] *= k3;
        const on = c === L.col && L.phase !== 'wait' ? 1 : 0;
        L.act[c] = on ? Math.min(1, L.act[c] + dt * 7) : L.act[c] * Math.exp(-dt * 6);
      }
      L.sweep = Math.max(0, L.sweep - dt / 0.85);
      L.ping *= Math.exp(-dt / 0.5);
      if (L.spark >= 0) { L.sparkT += dt / 0.38; if (L.sparkT >= 1) L.spark = -1; }
    }
    const b = Math.floor(sim.t / 10); if (b !== histBucket) rollHist(b);
    occAcc += dt;
    if (occAcc >= 0.5) {
      occAcc -= 0.5;
      for (let c = 0; c < NC; c++) { let n = 0; for (const L of lanes) if (L.col === c && L.phase !== 'wait') n++; occ[c][occI] = n; }
      occI = (occI + 1) % OCC_N;
    }
  }
  // seed the table from whatever the agents are doing right now (after sim warm-up)
  function seed() {
    quiet = true;
    for (const a of sim.agents) {
      if (a.state !== 'dispatch' && a.state !== 'working') continue;
      const col = targetCol(a.role, a.paper);
      if (col < 0) continue;
      const L = pickLane(col);
      if (L) { L.spark = -1; L.lit.fill(0); bind(L, a, col, a.state); L.ping = 0; L.spark = -1; }
    }
    quiet = false;
    seedHistory();
  }

  /* ------------------------------------------------------------ drawing helpers */
  let ctx = null, curFont = '';
  function font(sz, wt) { const f = PL.font(sz, wt); if (f !== curFont) { ctx.font = f; curFont = f; } }
  function text(s, x, y, sz, wt, col, align) { font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align || 'left'; ctx.fillText(s, x, y); }
  const LS = new Map();   // letter-spacing strings per size (built once)
  const lsOf = (sz) => { const k = Math.round(sz * 100); let v = LS.get(k); if (v === undefined) { v = (sz * 0.09).toFixed(2) + 'px'; LS.set(k, v); } return v; };
  function label(s, x, y, sz, col, align) { ctx.letterSpacing = lsOf(sz); text(s, x, y, sz, 500, col, align); ctx.letterSpacing = '0px'; }
  function rect(x, y, w, h, col) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h); }
  function hline(x0, x1, y, col) { ctx.fillStyle = col; ctx.fillRect(x0, Math.round(y), x1 - x0, 1); }
  function vline(x, y0, y1, col) { ctx.fillStyle = col; ctx.fillRect(Math.round(x), y0, 1, y1 - y0); }
  const grey = PL.grey;
  function fit(s, maxW) { if (ctx.measureText(s).width <= maxW) return s; let t = s; while (t.length > 1 && ctx.measureText(t + '…').width > maxW) t = t.slice(0, -1); return t + '…'; }
  /* fit() for the table cells, memoised per (string, font, width): measureText allocates a TextMetrics */
  const FITC = new Map();
  let fitN = 0;
  PL.bus.on('fontsready', () => { FITC.clear(); fitN = 0; });
  function fitC(s, maxW, sz, wt) {
    let m = FITC.get(s);
    if (m === undefined) { if (fitN > 400) { FITC.clear(); fitN = 0; } m = new Map(); FITC.set(s, m); fitN++; }
    const k = Math.round(sz * 100) * 1000 + wt;
    let e = m.get(k);
    if (e === undefined || e.w !== maxW) { font(sz, wt); const out = fit(s, maxW); if (e === undefined) { e = { w: maxW, out }; m.set(k, e); } else { e.w = maxW; e.out = out; } }
    return e.out;
  }
  const pink = (a) => PL.rgba(PL.C.pink || '#e9a5b0', a);

  /* ------------------------------------------------------------ table */
  // draws the 6 x 4 table into [x, y, w, h]; returns geometry for the expanded extras
  /* table geometry depends on (x0, w, h, ex) only: computed on change, not per frame */
  const TL = { x0: NaN, w: -1, h: -1, ex: null, font: null, fs: 7, rows: ROWS, colX: [], boxWs: [], headH: 0, pitch: 0, boxH: 0, pad: 0, ulH: 0, ulW: 0, ulGap: 0 };
  const GEO = { rows: ROWS.map(() => ({ y: 0, cy: 0 })), pitch: 0, headH: 0, fs: 0, boxH: 0, right: 0 };
  function tableLayout(x0, w, h, ex) {
    let fs = ex ? clamp(h / 24, 9.5, 12.5) : clamp(h / 11.4, 7, 9.5);
    // columns: equal pitch like the reference when the longest label fits, otherwise
    // proportional to content (narrow layouts). Type never goes below 7 px: the row labels
    // switch to short forms first, then the type shrinks only down to that floor.
    const CH = [9, 7, 6, 7].map((n, c) => n + (ex && c ? 4 : 0));
    const gapMin = ex ? 16 : 5;
    const padOf = (f) => Math.max(3, Math.round(f * 0.45));
    const need = (f) => CH.map((n) => n * 0.6 * f + 2 * padOf(f));
    const total = (r) => r.reduce((a, b) => a + b, 0) + NC * gapMin;
    let req = need(fs), rows = ROWS;
    if (total(req) > w) { rows = ROWS_SHORT; CH[0] = 7; req = need(fs); }
    const colX = [], boxWs = [];
    if (req.every((r) => r + gapMin <= w / NC)) {
      for (let c = 0; c < NC; c++) { colX.push(x0 + c * w / NC); boxWs.push(Math.round(Math.max(req[c], (w / NC) * (ex ? 0.84 : 0.8)))); }
    } else {
      let tot = total(req);
      if (tot > w) { fs = Math.max(7, fs * (w - NC * gapMin) / (tot - NC * gapMin)); req = need(fs); tot = total(req); }
      const extra = Math.max(0, w - tot), sr = tot - NC * gapMin;
      let x = x0;
      for (let c = 0; c < NC; c++) { const bw = req[c] + extra * 0.6 * req[c] / sr; colX.push(x); boxWs.push(Math.round(bw)); x += bw + gapMin + extra * 0.4 / NC; }
    }
    const headH = Math.round(ex ? fs * 2.6 : fs * 1.75);
    const pitch = (h - headH) / NR;
    const boxH = Math.round(clamp(pitch * (ex ? 0.5 : 0.6), fs + 1, fs * 2.4));
    TL.x0 = x0; TL.w = w; TL.h = h; TL.ex = ex; TL.font = PL.FONT;
    TL.fs = fs; TL.rows = rows; TL.colX = colX; TL.boxWs = boxWs; TL.headH = headH; TL.pitch = pitch; TL.boxH = boxH;
    TL.pad = padOf(fs);
    TL.ulH = ex ? 2 : (pitch > 15 ? 2 : 1.5);
    TL.ulW = Math.max(6, Math.round(Math.min(...boxWs) * 0.22));
    TL.ulGap = ex ? 3 : Math.max(1.5, Math.min(3, pitch - boxH - TL.ulH - 2) * 0.6);
  }
  function drawTable(x0, y0, w, h, ex) {
    if (TL.x0 !== x0 || TL.w !== w || TL.h !== h || TL.ex !== ex || TL.font !== PL.FONT) tableLayout(x0, w, h, ex);
    const fs = TL.fs, rows = TL.rows, colX = TL.colX, boxWs = TL.boxWs, headH = TL.headH, pitch = TL.pitch, boxH = TL.boxH;
    const pad = TL.pad, ulH = TL.ulH, ulW = TL.ulW, ulGap = TL.ulGap;
    const tNow = PL.time.real;
    const sp = selPaper(), hp = hovPaper();
    ctx.textBaseline = 'middle';

    // header
    for (let c = 0; c < NC; c++) {
      let n = 0; for (const L of lanes) if (L.col === c && L.phase !== 'wait') n++;
      const hx = colX[c] + pad;
      label(COLS[c], hx, y0 + headH * 0.42, F(fs * 0.93), n ? '#8e8e8e' : PL.C.dim);
      if (ex && boxWs[c] > (COLS[c].length + 8) * 0.62 * fs) text(n ? `${n} live` : 'idle', colX[c] + boxWs[c], y0 + headH * 0.42, F(fs * 0.78), 400, n ? PL.C.fg2 : PL.C.faint, 'right');
    }
    if (ex) hline(x0, x0 + w, y0 + headH - Math.round(fs * 0.5), '#1c1c1c');

    const geo = GEO;
    geo.pitch = pitch; geo.headH = headH; geo.fs = fs; geo.boxH = boxH; geo.right = x0 + w;
    for (let r = 0; r < NR; r++) {
      const L = lanes[r];
      const ry = y0 + headH + r * pitch;
      const by = Math.round(ry + (pitch - boxH - ulGap - ulH) * 0.5);
      geo.rows[r].y = ry; geo.rows[r].cy = by + boxH / 2;
      const selected = L.paper >= 0 && L.paper === sp && (L.agent >= 0 || L.phase === 'done');

      // route closure: a faint wash on the row (the travelling glint is drawn over the cells)
      if (L.sweep > 0) rect(x0, by - 1, w, boxH + 2, grey(1, 0.04 * L.sweep));
      const hovered = L.paper >= 0 && L.paper === hp && L.agent >= 0;
      if (hovered) rect(x0, by - 2, w, boxH + 4, 'rgba(255,255,255,0.03)');
      for (let c = 0; c < NC; c++) {
        const bx = Math.round(colX[c]), boxW = boxWs[c];
        const act = L.act[c], lit = L.lit[c], fl = L.flash[c], bad = L.bad[c];
        const isCur = c === L.col;
        // box: faint base, trail, active fill, completion flash
        let g = 0.072 + 0.06 * lit + (0.205 - 0.06 * lit) * act;
        if (isCur && L.phase === 'travel') g = 0.072 + 0.13 * L.u * act + 0.03 * (0.5 + 0.5 * Math.sin(tNow * 18));
        g += 0.52 * fl * fl;
        rect(bx, by, boxW, boxH, grey(g));
        if (bad > 0.01) rect(bx, by, boxW, boxH, pink(0.55 * bad));
        if (ex && isCur && act > 0.5) { ctx.strokeStyle = grey(0.42, act); ctx.lineWidth = 1; ctx.strokeRect(bx + 0.5, by + 0.5, boxW - 1, boxH - 1); }
        // text
        const s = c === 0 ? rows[r] : VERB[c];
        let col, wt = 400;
        if (fl > 0.45) { col = '#0c0c0c'; wt = 700; }
        else if (bad > 0.3) { col = PL.C.pink; wt = 700; }
        else if (act > 0.5) { col = '#f4f4f4'; wt = 700; }
        else col = grey((c === 0 ? 0.5 : 0.36) + 0.3 * lit + 0.15 * act);
        if (c === 0 && selected) col = '#f4f4f4';
        const s2 = ex && act > 0.5 && c > 0 && L.paper >= 0 && boxW > (s.length + 5) * 0.6 * fs + 2 * pad ? `${s} ${sim.papers[L.paper].id}` : s;
        text(fitC(s2, boxW - pad - 1, fs, wt), bx + pad, by + boxH / 2 + 0.5, fs, wt, col);
        // underline (progress marker)
        if (isCur) {
          const uy = by + boxH + ulGap;
          if (L.phase === 'wait') {
            const a = 0.32 + 0.22 * Math.sin(tNow * 3.2 + r * 1.7);
            rect(bx, uy, ulW, ulH, grey(0.75, a));
          } else if (L.phase === 'travel') {
            const a = 0.55 + 0.45 * Math.sin(tNow * 16 + r);
            rect(bx + (boxW - ulW) * 0.12 * L.u, uy, ulW, ulH, pink(a));
          } else {
            const ux = bx + (boxW - ulW) * L.u;
            rect(ux, uy, ulW, ulH, L.phase === 'done' ? '#ffffff' : '#eeeeee');
            if (ex) { rect(bx, uy + ulH + 1, boxW, 1, '#1e1e1e'); rect(bx, uy + ulH + 1, ux - bx + ulW, 1, '#555'); }
          }
        }
      }
      // handoff spark between cells
      if (L.spark >= 0 && L.sparkTo > L.spark) {
        const ax = colX[L.spark] + boxWs[L.spark], bxx = colX[L.sparkTo];
        const e = PL.easeInOut(clamp(L.sparkT));
        const sx = ax + (bxx - ax) * e;
        const cy = by + boxH / 2;
        rect(ax, Math.round(cy), Math.max(0, sx - ax), 1, grey(0.5, 0.45 * (1 - e)));
        rect(sx - 7, Math.round(cy), 7, 1, grey(1, 0.5));
        rect(sx - 2, Math.round(cy) - 0.5, 2, 2, '#ffffff');
      }
      if (selected) { ctx.strokeStyle = '#f0f0f0'; ctx.lineWidth = 1; ctx.strokeRect(Math.round(colX[L.col]) - 1.5, by - 1.5, boxWs[L.col] + 3, boxH + 3); }
      else if (hovered) { ctx.strokeStyle = '#6a6a6a'; ctx.lineWidth = 1; ctx.strokeRect(Math.round(colX[L.col]) - 1.5, by - 1.5, boxWs[L.col] + 3, boxH + 3); }
      // route closure glint: a short bright hairline that runs PAPER -> CHECK along the
      // underline track and dies out at the right edge ("runnable source")
      if (L.sweep > 0) {
        const e = PL.easeInOut(1 - L.sweep);
        const gy = Math.round(by + boxH + ulGap + ulH * 0.5);
        const hx = x0 + e * (colX[NC - 1] + boxWs[NC - 1] - x0);
        const len = Math.min(48, w * 0.16), a = Math.min(1, L.sweep * 2.2);
        rect(Math.max(x0, hx - len), gy, Math.min(len, hx - x0), 1, grey(1, 0.16 * a));
        rect(Math.max(x0, hx - len * 0.35), gy, Math.min(len * 0.35, hx - x0), 1, grey(1, 0.42 * a));
        rect(Math.round(hx) - 2, gy - 0.5, 2, 2, grey(1, a));
      }
    }
    return geo;
  }

  /* ------------------------------------------------------------ expanded extras */
  /* per-lane detail: agent · paper · task · routed count · closure strip (last STRIP_S s).
     geo.rows[r].cy gives each lane's line (aligned to the table in landscape, own rows in portrait) */
  let stripGeo = null;
  function drawDetail(x0, y0, w, geo) {
    const fs = geo.fs * 0.92;
    const lfs = F(fs * 0.93);
    const stripW = Math.max(geo.portrait ? 90 : 160, w * (geo.portrait ? 0.3 : 0.32));
    const cAgent = x0, cPaper = x0 + fs * 5.2, cTask = x0 + fs * 11.5, cStrip = x0 + w - stripW, cN = cStrip - fs * 3.4;
    const hy = y0 + geo.headH * 0.42;
    label('AGENT', cAgent, hy, lfs, PL.C.dim);
    label('PAPER', cPaper, hy, lfs, PL.C.dim);
    if (cN - cTask > fs * 8) label('TASK', cTask, hy, lfs, PL.C.dim);
    label('ROUTED', cN, hy, lfs, PL.C.dim, 'right');
    label(geo.portrait ? `CLOSED / ${STRIP_S}s` : `CLOSURES / ${STRIP_S}s`, cStrip, hy, lfs, PL.C.dim);
    const sw = x0 + w - cStrip;
    stripGeo = { x0: cStrip, x1: cStrip + sw, y0: geo.rows[0].cy - geo.boxH, y1: geo.rows[NR - 1].cy + geo.boxH };
    for (let r = 0; r < NR; r++) {
      const L = lanes[r], cy = geo.rows[r].cy;
      const live = L.agent >= 0 || L.phase === 'done';
      if (live && L.paper >= 0) {
        const a = sim.agents[L.agent] || null;
        text(a ? a.id : '--', cAgent, cy, fs, 700, a && a.state === 'dispatch' ? PL.C.pink : '#e8e8e8');
        if (a) text(a.role, cAgent + fs * 1.8, cy, F(fs * 0.85), 400, a.color);
        const p = sim.papers[L.paper];
        text(p.id, cPaper, cy, fs, 500, PL.C.fg2);
        text(`v${p.version}`, cPaper + fs * 2.4, cy, F(fs * 0.8), 400, PL.C.faint);
        if (cN - cTask > fs * 8) { font(fs, 400); text(fit(L.task || '', cN - cTask - fs * 4), cTask, cy, fs, 400, PL.C.fg2); }
      } else {
        text('--', cAgent, cy, fs, 400, PL.C.faint);
        if (cN - cTask > fs * 8) text(L.phase === 'wait' ? `waiting · ${COLS[L.col].toLowerCase()}` : '', cTask, cy, fs, 400, PL.C.faint);
      }
      text(String(L.closed), cN, cy, fs, 500, L.sweep > 0.2 ? '#ffffff' : PL.C.fg2, 'right');
      // closure strip: ticks over the last STRIP_S seconds
      hline(cStrip, cStrip + sw, cy + geo.boxH * 0.5, '#1d1d1d');
      for (let s2 = 0; s2 <= STRIP_S; s2 += 30) vline(cStrip + sw * (1 - s2 / STRIP_S), cy + geo.boxH * 0.5 - 2, cy + geo.boxH * 0.5 + 1, '#2a2a2a');
      for (const m of L.marks) {
        const age = sim.t - m; if (age > STRIP_S) continue;
        const x = cStrip + sw * (1 - age / STRIP_S);
        const fresh = Math.exp(-age / 3);
        rect(Math.round(x), cy - geo.boxH * 0.55, 1, geo.boxH * 1.05, grey(0.45 + 0.55 * fresh, 0.75 + 0.25 * fresh));
      }
      // current progress dot on the strip's right edge
      if (L.agent >= 0) rect(cStrip + sw - 2, cy - 1, 3, 3, L.phase === 'travel' ? PL.C.pink : '#dcdcdc');
    }
    // shared time crosshair across the strips
    const age = xhAge();
    if (age != null && age <= STRIP_S) {
      const x = Math.round(cStrip + sw * (1 - age / STRIP_S));
      vline(x, stripGeo.y0, stripGeo.y1, xhOwn != null ? 'rgba(255,255,255,0.5)' : 'rgba(255,255,255,0.26)');
      if (xhOwn != null) text(`-${age.toFixed(1)}s`, x - 3, stripGeo.y0 - fs * 0.2, F(fs * 0.8), 500, '#e8e8e8', 'right');
    }
  }

  /* transition log (newest first) */
  function drawLog(x0, y0, lw, h, fs) {
    const lh = fs * 1.72;
    label('TRANSITIONS', x0, y0 + fs * 0.6, F(fs * 0.93), PL.C.dim);
    hline(x0, x0 + lw, y0 + fs * 1.5, '#1c1c1c');
    const n = Math.max(0, Math.floor((h - fs * 2.6) / lh));
    const list = trans.slice(-n).reverse();
    const narrow = lw < fs * 34;
    const cRow = x0 + fs * 5.4, cP = x0 + fs * (narrow ? 10.6 : 11.6), cTxt = x0 + fs * (narrow ? 13.8 : 15);
    for (let k = 0; k < list.length; k++) {
      const e = list[k];
      const y = y0 + fs * 2.6 + k * lh + lh * 0.5;
      const age = sim.t - e.t;
      const top = k === 0;
      const base = top ? '#f2f2f2' : grey(clamp(0.72 - k * 0.04, 0.32, 0.72));
      text(`-${age.toFixed(1)}s`.padStart(7), x0, y, fs, 400, PL.C.faint);
      text(narrow ? ROWS_SHORT[e.r] : ROWS[e.r].padEnd(9), cRow, y, fs, top ? 700 : 400, base);
      const p = e.paper >= 0 ? sim.papers[e.paper].id : '---';
      text(p, cP, y, fs, 400, PL.C.fg2);
      let s2, col = base;
      if (e.kind === 'bind') s2 = `${e.to < e.from ? 'new token → ' : e.to > e.from ? COLS[e.from].toLowerCase() + ' → ' : ''}${COLS[e.to].toLowerCase()}  · agent ${PL.pad(e.agent + 1)} dispatch`, col = top ? PL.C.pink : PL.rgba(PL.C.pink, 0.7);
      else if (e.kind === 'adopt') s2 = `${e.to > e.from ? COLS[e.from].toLowerCase() + ' → ' : ''}${COLS[e.to].toLowerCase()}  · picks up agent ${PL.pad(e.agent + 1)} job`, col = top ? '#e8e8e8' : base;
      else if (e.kind === 'hand') s2 = `${COLS[e.from].toLowerCase()} → ${COLS[e.to].toLowerCase()}  handoff`;
      else if (e.kind === 'done') s2 = `${COLS[e.from].toLowerCase()} complete`;
      else if (e.kind === 'fail') s2 = `${COLS[e.from].toLowerCase()} mismatch → further review`, col = PL.C.pink;
      else s2 = 'route closed  · runnable source';
      font(fs, 400); text(fit(s2, x0 + lw - cTxt), cTxt, y, fs, 400, col);
    }
  }

  /* column dwell · occupancy heat strip (60 s) · closures per 10 s (3 min) */
  let occGeo = null;
  function drawStats(rx, y0, rw, h, fs) {
    const sec = (title, y, right) => { label(title, rx, y, F(fs * 0.93), PL.C.dim); if (right) text(right, rx + rw, y, F(fs * 0.9), 700, '#f2f2f2', 'right'); hline(rx, rx + rw, y + fs * 0.9, '#1c1c1c'); };
    let y = y0 + fs * 0.6;
    sec('MEAN DWELL / COLUMN', y);
    let maxD = 1; for (const D of dwell) maxD = Math.max(maxD, D.mean);
    const bx = rx + fs * 6.5, bw = rw - fs * 11.5;
    for (let c = 0; c < NC; c++) {
      const yy = y + fs * 2.3 + c * fs * 1.55;
      text(COLS[c], rx, yy, F(fs * 0.88), 500, PL.C.fg2);
      rect(bx, Math.round(yy) - 1, bw, 3, '#191919');
      rect(bx, Math.round(yy) - 1, bw * dwell[c].mean / maxD, 3, '#a0a0a0');
      text(dwell[c].n ? dwell[c].mean.toFixed(1) + 's' : '—', rx + rw, yy, F(fs * 0.88), 400, PL.C.fg2, 'right');
    }
    y += fs * 2.3 + NC * fs * 1.55 + fs * 0.6;
    sec('COLUMN OCCUPANCY / 60s', y);
    const cellW = bw / OCC_N, oh = Math.max(5, Math.round(fs * 0.95));
    for (let c = 0; c < NC; c++) {
      const yy = y + fs * 2.2 + c * (oh + 4);
      text(COLS[c], rx, yy + oh / 2, F(fs * 0.8), 400, PL.C.dim);
      for (let k = 0; k < OCC_N; k++) {
        const v = occ[c][(occI + k) % OCC_N];
        if (!v) { rect(bx + k * cellW, yy + oh / 2 - 0.5, Math.ceil(cellW), 1, '#1a1a1a'); continue; }
        rect(bx + k * cellW, yy, Math.ceil(cellW), oh, grey(0.16 + Math.min(1, v / 3) * 0.62));
      }
      const cur = occ[c][(occI + OCC_N - 1) % OCC_N];
      text(String(cur), rx + rw, yy + oh / 2, F(fs * 0.85), cur ? 700 : 400, cur ? '#e8e8e8' : PL.C.faint, 'right');
    }
    occGeo = { x0: bx, x1: bx + bw, y0: y + fs * 2.2, y1: y + fs * 2.2 + NC * (oh + 4) - 4 };
    const age = xhAge();
    if (age != null && age <= OCC_N * 0.5) vline(Math.round(bx + bw * (1 - age / (OCC_N * 0.5))), occGeo.y0 - 2, occGeo.y1 + 2, xhOwn != null ? 'rgba(255,255,255,0.5)' : 'rgba(255,255,255,0.26)');
    y += fs * 2.2 + NC * (oh + 4) + fs * 0.8;
    sec('ROUTES CLOSED / 10s', y, String(closedTotal));
    const cy0 = y + fs * 1.8;
    const chH = clamp(y0 + h - cy0 - fs * 1.4, 10, fs * 7);
    let hm = 3; for (const v of closedHist) hm = Math.max(hm, v);
    const cw = bw / closedHist.length;
    rect(bx, Math.round(cy0 + chH), bw, 1, '#262626');
    for (let k = 0; k < closedHist.length; k++) {
      const v = closedHist[k], bh = Math.round((v / hm) * chH);
      rect(Math.round(bx + k * cw + 1), cy0 + chH - bh, Math.max(1, Math.round(cw - 2)), bh, k === closedHist.length - 1 ? '#e6e6e6' : '#6a6a6a');
    }
    text(hm.toFixed(0), bx - fs * 0.6, cy0 + fs * 0.3, F(fs * 0.75), 400, PL.C.faint, 'right');
    text('-3m', bx, cy0 + chH + fs * 0.8, F(fs * 0.75), 400, PL.C.faint);
    text('now', bx + bw, cy0 + chH + fs * 0.8, F(fs * 0.75), 400, PL.C.faint, 'right');
  }
  const statsHeight = (fs) => fs * (0.6 + 2.3 + NC * 1.55 + 0.6 + 2.2 + 0.8 + 1.8 + 7 + 1.6) + NC * (Math.max(5, Math.round(fs * 0.95)) + 4);

  /* ------------------------------------------------------------ panel */
  let cv = null, footTxt = '';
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
  let setMeta = null, metaL = -1, metaC = -1, metaW = -1, metaEx = null;

  PL.panel('routes', {
    fps: 30,
    init(api) {
      cv = PL.panelCanvas(api.body);
      setMeta = metaFitter(api);
      api.foot.textContent = footTxt = 'papers → equations → runnable source';
      PL.bus.on('dispatch', onDispatch);
      PL.bus.on('land', onLand);
      PL.bus.on('complete', onComplete);
      PL.bus.on('select', (e) => { busSel = e && typeof e.paper === 'number' ? e.paper : -1; });
      PL.bus.on('hover', (e) => { busHov = e && typeof e.paper === 'number' ? e.paper : -1; });
      PL.bus.on('xhair', (e) => { xhExt = e && e.source !== 'routes' && typeof e.age === 'number' ? e.age : null; });
      seed();
      // hover a live row -> highlight its paper everywhere; click -> select (again -> clear)
      // offsetX/Y are canvas-relative: no layout read per mouse move
      const laneAt = (ev) => {
        const x = ev.offsetX, y = ev.offsetY;
        const g = cv._geo; if (!g || x > g.right) return -1;
        for (let k = 0; k < NR; k++) if (Math.abs(y - g.rows[k].cy) < g.pitch / 2) return k;
        return -1;
      };
      let hovEmit = -1;
      const setHover = (k) => {
        const p = k >= 0 && lanes[k].paper >= 0 && (lanes[k].agent >= 0 || lanes[k].phase === 'done') ? lanes[k].paper : -1;
        cv.canvas.style.cursor = p >= 0 ? 'pointer' : '';
        if (p !== hovEmit) { hovEmit = p; PL.bus.emit('hover', { paper: p, source: 'routes' }); }
      };
      cv.canvas.addEventListener('mousemove', (ev) => {
        setHover(laneAt(ev));
        // closure strips / occupancy share the time crosshair (expanded)
        const x = ev.offsetX, y = ev.offsetY;
        const sg = api.expanded && stripGeo, og = api.expanded && occGeo;
        if (sg && x >= sg.x0 && x <= sg.x1 && y >= sg.y0 && y <= sg.y1) { xhOwn = (1 - (x - sg.x0) / (sg.x1 - sg.x0)) * STRIP_S; emitXhair(xhOwn); }
        else if (og && x >= og.x0 && x <= og.x1 && y >= og.y0 - 3 && y <= og.y1 + 3) { xhOwn = (1 - (x - og.x0) / (og.x1 - og.x0)) * OCC_N * 0.5; emitXhair(xhOwn); }
        else if (xhOwn != null) { xhOwn = null; emitXhair(null); }
      });
      cv.canvas.addEventListener('mouseleave', () => { setHover(-1); if (xhOwn != null) { xhOwn = null; emitXhair(null); } });
      cv.canvas.addEventListener('click', (ev) => {
        const k = laneAt(ev);
        if (k < 0 || lanes[k].paper < 0) return;
        let p = lanes[k].paper;
        if (p === selPaper()) p = -1;           // click the selected row again to clear
        PL.bus.emit('select', { paper: p, source: 'routes' });
        api.invalidate();
      });
    },
    expand(on, api) { if (!on) { stripGeo = null; occGeo = null; } api.invalidate(); },
    frame(dt, t, api) {
      step(dt);
      ctx = cv.ctx; curFont = '';
      const w = cv.w, h = cv.h, ex = api.expanded;
      ctx.clearRect(0, 0, w, h);
      if (!ex) {
        cv._geo = drawTable(0, 0, w, h, false);
      } else if (w >= 560 && w / h >= 0.8) {
        // landscape: table | per-lane detail, then transition log | column stats
        const tw = Math.round(w * 0.52);
        const th = Math.round(h * 0.5);
        cv._geo = drawTable(0, 0, tw, th, true);
        cv._geo.right = w;
        drawDetail(tw + 28, 0, w - tw - 28, cv._geo);
        hline(0, w, th + 10, '#1c1c1c');
        const fs = clamp(h / 64, 9, 11.5), lw = Math.round(w * 0.58);
        drawLog(0, th + 24, lw - 16, h - th - 24, fs);
        drawStats(lw + 8, th + 24, w - lw - 8, h - th - 24, fs);
      } else {
        // portrait (phone / tall overlay): everything stacked at full width
        const fs = clamp(Math.min(w / 36, h / 64), 9, 11);
        const th = Math.round(clamp(h * 0.26, 150, 300));
        cv._geo = drawTable(0, 0, w, th, true);
        const dTop = th + 12;
        const lh = fs * 1.75, headH = fs * 2;
        const dGeo = { fs: cv._geo.fs, boxH: cv._geo.boxH, headH, portrait: true, rows: [] };
        for (let r = 0; r < NR; r++) dGeo.rows.push({ cy: dTop + headH + (r + 0.5) * lh });
        hline(0, w, dTop - 6, '#1c1c1c');
        drawDetail(0, dTop, w, dGeo);
        const bTop = dTop + headH + NR * lh + 14;
        hline(0, w, bTop - 6, '#1c1c1c');
        const sh = Math.max(fs * 12, Math.min(statsHeight(fs), h - bTop - fs * 9));   // the log keeps >= 3 rows
        drawLog(0, bTop, w, h - bTop - sh - 8, fs);
        drawStats(0, h - sh, w, sh, fs);
      }
      // header meta: live tokens + closed routes
      let live = 0; for (const L of lanes) if (L.agent >= 0) live++;
      if (live !== metaL || closedTotal !== metaC || w !== metaW || ex !== metaEx) {
        metaL = live; metaC = closedTotal; metaW = w; metaEx = ex;
        setMeta([`${live}/${NR} LIVE · ${closedTotal} routed`, `${live}/${NR} LIVE`, `${live}/${NR}`], w);
      }
    },
  });
})();
