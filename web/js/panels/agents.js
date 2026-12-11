/* =====================================================================
   ARGUS — panel 'agents'  ·  12 AGENTS / DISPATCH
   Two columns x six rows (01–06 | 07–12) exactly like the reference:
     id · role · 8-block segmented progress bar in the role colour
     sub-line  "p12  working" / "p08  dispatch" (dispatch in pink bold)
   Driven by PL.sim.agents[i] (state, progress, paper, travel, t0) and the
   bus: rows flash pink on 'dispatch', white on 'complete' (pink if a review
   came back as mismatch). While a job is in flight (dispatch) the whole bar is
   charged in the role colour (as in the reference) and a white packet walks
   it for the fiber's travel time; once it lands the blocks fill with the
   agent's real progress. Idle agents keep their last bar, dimmed.
   Text never renders below 7 CSS px: on short decks the sub-line folds into a
   state-coloured paper tag at the end of the bar.
   Header meta uses the shared vocabulary: BUSY = dispatching + working,
   IN FLIGHT = dispatching (sim.stats.busy / .dispatching).
   Cross-link: PL.stage.selected outlines the bar of the agent on that paper,
   PL.stage.hover washes its row; hovering a row emits 'hover'. Row flashes
   use the shared PL.pulse envelope ('agent:<i>') so they land with the stage.
   Expanded: task text, paper title, tokens, rate, jobs, per-agent busy
   sparkline (60 s) and a 60 s dispatch / work Gantt for all 12 agents that
   shows and emits the shared time crosshair ('xhair'). Portrait overlays
   (phone / tall) use a one-column list above the Gantt.
   Click a row to select its paper (emits 'select'; again clears).
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const A = sim.agents;
  const NA = A.length;
  const SEGS = 8;
  const GANTT_S = 60;
  const clamp = PL.clamp;

  /* ------------------------------------------------------------ local history (derived from polling sim state) */
  // numeric fields start as doubles (-0) so the objects keep one shape when they first get fractions
  const fx = A.map((a) => ({
    fD: -0, fC: -0, bad: -0, kind: '', // dispatch / complete / mismatch flashes (kind of the last pulse)
    last: a.paper >= 0 ? a.paper : -1, lastProg: +a.progress || -0, prev: a.state,
    spans: [], open: null,          // gantt spans {k:'t'|'w', s, e}
    busy: new PL.Series(60, 0), acc: -0, accT: -0,
    tokPrev: a.tokens, rate: -0,
  }));
  const AKEY = A.map((a, i) => 'agent:' + i);   // PL.pulseV keys, built once
  const PIDS = [];                                // 'p01'.. per paper (+ trailing-space variants)
  const pidOf = (last) => (last >= 0 ? PIDS[last] || (PIDS[last] = 'p' + PL.pad(last + 1)) : 'p--');
  const SPC = new Map();
  const withSp = (s, sp) => { let m = SPC.get(sp); if (!m) { m = new Map(); SPC.set(sp, m); } let v = m.get(s); if (v === undefined) { v = s + sp; m.set(s, v); } return v; };
  /* Pre-session history (called from init, i.e. right after the sim warm-up). The panel only
     sees events from boot on, so the 60 s before it is reconstructed with the sim's own job model
     (idle gap 0.4–2.4 s, transit 1.1–1.8 s, work 3.5–9.5 s, x1.3 for build) and joined seamlessly
     onto whatever each agent is doing at boot. Busy history is then derived from those spans. */
  function seedHistory() {
    for (let i = 0; i < NA; i++) {
      const a = A[i], f = fx[i], r = PL.mulberry32(0xa9e7 + i * 131);
      f.spans.length = 0; f.open = null;
      f.last = a.paper >= 0 ? a.paper : Math.floor(r() * sim.papers.length);
      f.lastProg = a.state === 'idle' ? 1 : a.progress;
      f.tokPrev = a.tokens;
      const t0 = sim.t;
      let curStart = t0;
      if (a.state === 'working') curStart = t0 - clamp(a.progress) * (a.dur || 5);
      else if (a.state === 'dispatch') curStart = t0 - 0.2;
      else curStart = t0 - 0.3 - r() * 1.6;
      const lead = a.state === 'working' ? 1.1 + r() * 0.7 : 0;   // the transit that led into the current job
      const end = curStart - lead;
      let t = t0 - GANTT_S - 12 - r() * 6;
      while (t < end) {
        t += 0.4 + r() * 2.0;
        const tr = 1.1 + r() * 0.7;
        if (t + tr + 1.5 > end) break;
        f.spans.push({ k: 't', s: t, e: t + tr }); t += tr;
        const wk = (3.5 + r() * 6) * (a.role === 'build' ? 1.3 : 1);
        const we = Math.min(t + wk, end - 0.35);
        f.spans.push({ k: 'w', s: t, e: we }); t = we;
      }
      if (a.state === 'working') {
        f.spans.push({ k: 't', s: end, e: curStart });
        f.open = { k: 'w', s: curStart, e: null }; f.spans.push(f.open);
      } else if (a.state === 'dispatch') { f.open = { k: 't', s: curStart, e: null }; f.spans.push(f.open); }
      // busy fraction per second over the last 60 s, from the spans
      for (let k = 0; k < 60; k++) {
        const s0 = t0 - 60 + k, s1 = s0 + 1;
        let b = 0;
        for (const sp of f.spans) if (sp.k === 'w') b += Math.max(0, Math.min(s1, sp.e == null ? t0 : sp.e) - Math.max(s0, sp.s));
        f.busy.push(clamp(b));
      }
    }
  }
  /* cross-link (contract): PL.stage.selected is the single source of truth for the selection and
     persists until cleared; PL.stage.hover is transient. The bus events are only a fallback for
     when the stage overlay is not running (e.g. ?solo=). */
  let busSel = -1, busHov = -1;
  function selPaper() { if (PL.selected) return PL.selected(); const st = PL.stage; return st && typeof st.selected === 'number' ? st.selected : busSel; }
  function hovPaper() { if (PL.hovered) return PL.hovered(); const st = PL.stage; return st && typeof st.hover === 'number' ? st.hover : busHov; }
  const agentPaper = (i) => (A[i].paper >= 0 ? A[i].paper : fx[i].last);
  /* canonical in-flight vocabulary: IN FLIGHT = agents in 'dispatch' (fibers travelling),
     BUSY = dispatching + working. sim.stats carries them; count locally if it does not yet. */
  const CNT = { fl: 0, busy: 0 };   // reused result
  function counts() {
    const st = sim.stats;
    if (st && typeof st.dispatching === 'number' && typeof st.busy === 'number') { CNT.fl = st.dispatching; CNT.busy = st.busy; return CNT; }
    let fl = 0, wk = 0;
    for (const a of A) { if (a.state === 'dispatch') fl++; else if (a.state === 'working') wk++; }
    CNT.fl = fl; CNT.busy = fl + wk;
    return CNT;
  }
  /* shared time crosshair (bus 'xhair' {age, source}); the gantt both shows and emits it */
  let xh = null, xhOwn = null, xhLast = 0;
  function emitXhair(age) {
    if (PL.emitXhair) { PL.emitXhair(age, 'agents'); return; }   // shared throttle (core)
    const now = performance.now();
    if (age != null && now - xhLast < 33) return;
    xhLast = now;
    PL.bus.emit('xhair', { age, source: 'agents' });
  }

  function poll(dt) {
    for (let i = 0; i < NA; i++) {
      const a = A[i], f = fx[i];
      if (a.paper >= 0) f.last = a.paper;
      if (a.state !== 'idle' || a.progress > 0) f.lastProg = a.progress;
      // gantt spans
      const k = a.state === 'dispatch' ? 't' : a.state === 'working' ? 'w' : a.state === 'blocked' ? 'b' : null;
      if (!f.open || f.open.k !== k) {
        if (f.open) { f.open.e = sim.t; f.open = null; }
        if (k) { f.open = { k, s: sim.t, e: null, p: a.paper }; f.spans.push(f.open); }
      }
      while (f.spans.length && f.spans[0].e != null && sim.t - f.spans[0].e > GANTT_S + 5) f.spans.shift();
      // busy fraction per second
      f.acc += a.state === 'working' ? dt : 0; f.accT += dt;
      if (f.accT >= 1) { f.busy.push(clamp(f.acc / f.accT)); f.acc = 0; f.accT = 0; }
      // token rate (smoothed)
      if (dt > 0) { f.rate = PL.damp(f.rate, (a.tokens - f.tokPrev) / dt, 3, dt); }
      f.tokPrev = a.tokens;
      if (PL.pulseV) {
        // one envelope for every panel reacting to this agent's dispatch / complete (core PL.pulse)
        const env = PL.pulseV(AKEY[i]);
        f.fD = f.kind === 'd' ? env : 0; f.fC = f.kind === 'c' ? env : 0;
      } else { const kd = Math.exp(-dt / 0.3); f.fD *= kd; f.fC *= kd; }
      f.bad *= Math.exp(-dt / 1.2);
      f.prev = a.state;
    }
  }

  /* ------------------------------------------------------------ drawing helpers */
  let ctx = null, curFont = '';
  function font(sz, wt) { const f = PL.font(sz, wt); if (f !== curFont) { ctx.font = f; curFont = f; } }
  function text(s, x, y, sz, wt, col, align) { font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align || 'left'; ctx.fillText(s, x, y); }
  const LS = new Map();   // letter-spacing strings per size (built once)
  const lsOf = (sz) => { const k = Math.round(sz * 100); let v = LS.get(k); if (v === undefined) { v = (sz * 0.09).toFixed(2) + 'px'; LS.set(k, v); } return v; };
  function label(s, x, y, sz, col, align) { ctx.letterSpacing = lsOf(sz); text(s, x, y, sz, 500, col, align); ctx.letterSpacing = '0px'; }
  function rect(x, y, w, h, col) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h); }
  /* widths cached per (string, size, weight): measureText allocates a TextMetrics per call */
  const TWC = new Map();
  let twN = 0;
  PL.bus.on('fontsready', () => { TWC.clear(); twN = 0; });
  function tw(s, sz, wt) {
    font(sz, wt);
    let m = TWC.get(s);
    if (m === undefined) { if (twN > 800) { TWC.clear(); twN = 0; } m = new Map(); TWC.set(s, m); twN++; }
    const k = Math.round(sz * 100) * 1000 + wt;
    let v = m.get(k);
    if (v === undefined) { v = ctx.measureText(s).width; m.set(k, v); }
    return v;
  }
  function fit(s, maxW) { if (ctx.measureText(s).width <= maxW) return s; let t = s; while (t.length > 1 && ctx.measureText(t + '…').width > maxW) t = t.slice(0, -1); return t + '…'; }
  const rc = (hex, a) => PL.rgba(hex, a);   // core caches the strings (alpha quantised to 1/255)
  const PINK = () => PL.C.pink || '#e9a5b0';

  /* ------------------------------------------------------------ the 8-block bar
     working  : blocks fill with the job's real progress (bright leading edge)
     dispatch : the whole bar is charged in the role colour (as in the reference)
                and a white packet walks it for the fiber's travel time
     idle     : the last job's bar, dimmed       blocked : empty, amber frame   */
  function drawBar(a, f, x, y, w, h, ex) {
    const gap = w / SEGS > 12 ? 2 : 1;
    const cp = (w + gap) / SEGS, cw = Math.max(1, cp - gap);
    const col = a.color;
    const tNow = PL.time.real;
    let p, dim = 1, head = -1;
    if (a.state === 'working') p = clamp(a.progress);
    else if (a.state === 'dispatch') {
      p = 1;
      const u = clamp((sim.t - (a.t0 != null ? a.t0 : sim.t)) / (a.travel || 1.4));
      head = Math.min(SEGS - 1, Math.floor(u * SEGS));
    } else if (a.state === 'blocked') { p = 0; }
    else { p = clamp(f.lastProg); dim = 0.4; }
    const fill = p * SEGS;
    for (let k = 0; k < SEGS; k++) {
      const cx = Math.round(x + k * cp), cwr = Math.round(x + k * cp + cw) - cx;
      // empty track carries a faint tint of the role colour
      rect(cx, y, cwr, h, '#191919');
      rect(cx, y, cwr, h, rc(col, 0.07));
      const amt = clamp(fill - k, 0, 1);
      if (amt >= 1) {
        // LED block: role colour with a brighter rim and a slightly deeper core
        rect(cx, y, cwr, h, rc(col, 0.92 * dim));
        if (cwr > 4 && h > 4) rect(cx + 1, y + 1, cwr - 2, h - 2, rc('#000000', 0.16));
        if (k === head) rect(cx, y, cwr, h, 'rgba(255,255,255,0.62)');
        else if (head >= 0 && k === head - 1) rect(cx, y, cwr, h, 'rgba(255,255,255,0.2)');
      } else if (amt > 0) {
        const ww = Math.max(1, Math.round(cwr * amt));
        rect(cx, y, ww, h, rc(col, 0.55 * dim));
        if (a.state === 'working') rect(cx + ww - 1, y, 1, h, PL.grey(1, 0.7 + 0.3 * Math.sin(tNow * 9 + a.i)));
      }
      // completion flash
      if (f.fC > 0.02) rect(cx, y, cwr, h, f.bad > 0.3 ? rc(PINK(), 0.6 * f.fC) : PL.grey(1, 0.55 * f.fC));
      // dispatch flash: the freshly charged bar blinks pink once
      if (f.fD > 0.02) rect(cx, y, cwr, h, rc(PINK(), 0.5 * f.fD * f.fD));
    }
    if (a.state === 'blocked') {
      ctx.strokeStyle = rc(PL.C.amber, 0.6); ctx.lineWidth = 1;
      ctx.strokeRect(Math.round(x) + 0.5, y + 0.5, Math.round(w) - 1, h - 1);
    }
    return a.state === 'dispatch' ? 0 : p;
  }

  /* state words; the short forms are used only when the sub-line has to fit a narrow bar */
  const ST_LONG = { dispatch: 'dispatch', working: 'working', blocked: 'blocked', idle: 'idle' };
  const ST_SHORT = { dispatch: 'disp', working: 'work', blocked: 'blkd', idle: 'idle' };
  function subLine(a, f, x, y, fs, short) {
    const pid = pidOf(f.last);
    text(pid, x, y, fs, 400, a.state === 'idle' ? PL.C.faint : '#6d6d6d');
    const sx = x + tw(withSp(pid, short ? ' ' : '  '), fs, 400);
    const st = a.state, word = (short ? ST_SHORT : ST_LONG)[st] || st;
    if (st === 'dispatch') text(word, sx, y, fs, 800, PINK());
    else if (st === 'working') text(word, sx, y, fs, 400, '#8a8a8a');
    else if (st === 'blocked') text(word, sx, y, fs, 700, PL.C.amber);
    else text(word, sx, y, fs, 400, PL.C.faint);
    return sx + tw(withSp(word, '  '), fs, 700);
  }

  /* ------------------------------------------------------------ deck view
     Two columns x six rows as in the reference. Text never goes below 7 CSS px: when a row is
     too short for the bar + a 7px "pNN state" sub-line, the sub-line folds into a paper tag at
     the end of the bar (state carried by its colour: pink dispatch, grey working, faint idle). */
  const hit = [];   // [{x,y,w,h,i}] (objects pooled: no allocation per row per frame)
  const hitPool = [];
  let hitN = 0;
  function hitAdd(x, y, w, h, i) { const n = hitN++; const o = hitPool[n] || (hitPool[n] = { x: 0, y: 0, w: 0, h: 0, i: 0 }); o.x = x; o.y = y; o.w = w; o.h = h; o.i = i; hit[n] = o; }
  let hovRow = -1;  // row under the mouse in this panel
  function drawDeck(w, h) {
    hitN = 0;
    const sp = selPaper(), hp = hovPaper();
    const colGap = Math.max(8, Math.round(w * 0.045));
    const colW = (w - colGap) / 2;
    const rp = h / 6;
    const fs = clamp(Math.min(rp * 0.56, colW / 10.6), 7, 10);
    const sfs = clamp(rp * 0.42, 7, 8.6);
    const bh = Math.round(clamp(rp * 0.36, 4, 11));
    const g2 = rp < 15 ? 1 : 2;
    const twoLine = bh + g2 + sfs * 1.05 <= rp;
    const idW = tw('00', fs, 700), roleW = tw('review', fs, 400);
    const gapA = Math.max(3, fs * 0.6);
    const subW = tw('p00  dispatch', sfs, 800), subWs = tw('p00 disp', sfs, 800);
    const tagW = twoLine ? 0 : tw('p00', 7, 700) + 4;
    for (let i = 0; i < NA; i++) {
      const a = A[i], f = fx[i];
      const c = i < 6 ? 0 : 1, r = i % 6;
      const x = c * (colW + colGap);
      const top = r * rp;
      const blockH = twoLine ? bh + g2 + sfs : bh;
      const by = Math.round(top + (rp - blockH) * (twoLine ? 0.42 : 0.5));
      const cy = by + bh / 2 + 0.5;
      hitAdd(x, top, colW, rp, i);
      // row flashes
      if (f.fD > 0.02) rect(x - 2, top, colW + 4, rp, rc(PINK(), 0.07 * f.fD));
      if (f.fC > 0.02) rect(x - 2, top, colW + 4, rp, PL.grey(1, 0.05 * f.fC));
      const disp = a.state === 'dispatch';
      const ap = agentPaper(i);
      const selected = ap >= 0 && ap === sp;
      const hovered = i === hovRow || (ap >= 0 && ap === hp && a.state !== 'idle');
      if (hovered) rect(x - 2, top, colW + 4, rp, 'rgba(255,255,255,0.035)');
      if (a.live) rect(x - 4, top + 2, 2, rp - 4, PL.C.green); // slot driven by a real Claude Code session (js/live.js)
      text(a.id, x, cy, fs, disp ? 800 : 400, disp || selected ? '#f4f4f4' : hovered ? '#c8c8c8' : a.state === 'idle' ? '#5a5a5a' : '#888');
      text(a.role, x + idW + gapA, cy, fs, 400, a.state === 'idle' ? '#777' : '#bdbdbd');
      const bx = x + idW + gapA + roleW + gapA;
      const bw = colW - (bx - x) - 1 - tagW;
      drawBar(a, f, bx, by, bw, bh, false);
      if (selected) { ctx.strokeStyle = '#e8e8e8'; ctx.lineWidth = 1; ctx.strokeRect(Math.round(bx) - 1.5, by - 1.5, Math.round(bw) + 3, bh + 3); }
      if (twoLine) {
        const yS = by + bh + g2 + sfs * 0.55;
        if (bw >= subW) subLine(a, f, bx, yS, sfs, false);
        else if (bw >= subWs) subLine(a, f, bx, yS, sfs, true);
        else subLine(a, f, x + idW + gapA, yS, sfs, true);
      } else {
        // one-line rows: the paper tag closes the bar, its colour carries the state
        const pid = pidOf(f.last);
        const col = disp ? PINK() : a.state === 'working' ? '#8a8a8a' : a.state === 'blocked' ? PL.C.amber : PL.C.faint;
        text(pid, x + colW, cy, 7, disp ? 800 : 400, selected ? '#f4f4f4' : col, 'right');
      }
    }
  }

  /* ------------------------------------------------------------ expanded view */
  function spark(series, x, y, w, h, col) {
    const n = series.n;
    rect(x, y + h, w, 1, '#222');
    ctx.beginPath();
    for (let k = 0; k < n; k++) {
      const px = x + (k / (n - 1)) * w, py = y + h - series.get(k) * h;
      if (k === 0) ctx.moveTo(px, py); else ctx.lineTo(px, py);
    }
    ctx.lineTo(x + w, y + h); ctx.lineTo(x, y + h); ctx.closePath();
    ctx.fillStyle = rc(col, 0.12); ctx.fill();
    ctx.beginPath();
    for (let k = 0; k < n; k++) {
      const px = x + (k / (n - 1)) * w, py = y + h - series.get(k) * h;
      if (k === 0) ctx.moveTo(px, py); else ctx.lineTo(px, py);
    }
    ctx.strokeStyle = rc(col, 0.85); ctx.lineWidth = 1; ctx.stroke();
  }
  const F = (v) => Math.max(7, v);   // text floor (CSS px)

  /* one agent card (shared by the 2-column landscape grid and the 1-column portrait list) */
  function drawCard(i, x, top, colW, rp, fs, sp, hp, compact) {
    const a = A[i], f = fx[i];
    hitAdd(x, top, colW, rp, i);
    if (top > 0) rect(x, Math.round(top), colW, 1, '#181818');
    if (f.fD > 0.02) rect(x, top + 1, colW, rp - 1, rc(PINK(), 0.08 * f.fD));
    if (f.fC > 0.02) rect(x, top + 1, colW, rp - 1, PL.grey(1, 0.04 * f.fC));
    const disp = a.state === 'dispatch';
    const lh = fs * 1.4;
    const bh = Math.round(clamp(compact ? fs * 0.95 : rp * 0.26, 8, 18));
    const lines = compact ? (rp >= bh + lh * 2.1 + 4 ? 3 : 2) : 3;
    const by = compact ? Math.round(top + Math.max(3, (rp - bh - lh * (lines - 1) - fs * 0.4) * 0.5)) : Math.round(top + rp * 0.2);
    const cy = by + bh / 2 + 0.5;
    if (a.live) rect(x - 5, top + 3, 2, rp - 6, PL.C.green);
    text(a.id, x, cy, fs * 1.2, disp ? 800 : 500, disp ? '#f4f4f4' : a.state === 'idle' ? '#5a5a5a' : '#9a9a9a');
    const idW = tw('00', fs * 1.2, 800);
    rect(x + idW + fs * 0.5, by + 1, 3, bh - 2, a.color);
    text(a.role, x + idW + fs * 1.1, cy, fs, 500, '#cfcfcf');
    // right block (busy sparkline) first so the bar + its readout never run into it
    const sw = compact ? Math.min(90, colW * 0.24) : Math.min(150, colW * 0.24), sx = x + colW - sw;
    const bx = x + idW + fs * 1.1 + tw('review', fs, 500) + fs * 0.9;
    // bar + its readout ("in flight" / "64%") + the right-aligned busy share must not touch
    const pctW = tw('in flight', fs, 500) + fs * 0.8, busyW = tw('100%', F(fs * 0.85), 400) + 6 + fs * 0.9;
    const bw = Math.max(36, Math.min(colW * 0.42, 260, sx - bx - pctW - busyW));
    const p = drawBar(a, f, bx, by, bw, bh, true);
    text(a.state === 'working' ? `${Math.round(p * 100)}%` : disp ? 'in flight' : '—', bx + bw + fs * 0.8, cy, fs, 500, a.state === 'working' ? '#e8e8e8' : disp ? PINK() : PL.C.faint);
    spark(f.busy, sx, by - 2, sw, bh + 2, a.color);
    if (!compact) label('BUSY 60s', sx, by - F(fs * 0.72) * 0.95, F(fs * 0.72), PL.C.faint);
    text(`${Math.round(f.busy.mean() * 100)}%`, sx - 6, cy, F(fs * 0.85), 400, PL.C.fg2, 'right');
    // line 2: tokens · sub-line · task
    const y2 = by + bh + lh * 0.85;
    const subX = compact ? x + idW + fs * 1.1 : bx;
    const ex2 = subLine(a, f, subX, y2, F(fs * 0.9), false);
    font(F(fs * 0.9), 400);
    text(fit(a.task || '—', x + colW - ex2 - fs * 0.4), ex2 + fs * 0.4, y2, F(fs * 0.9), 400, a.state === 'idle' ? PL.C.dim : '#cfcfcf');
    if (!compact) text(`${PL.si(a.tokens, 1)} tok`, x, y2, F(fs * 0.85), 400, PL.C.fg2);
    // line 3: paper title · jobs · rate
    if (lines >= 3) {
      const y3 = y2 + lh;
      const p2 = f.last >= 0 ? sim.papers[f.last] : null;
      const rateS = `${PL.si(Math.max(0, f.rate), 1)}/s`;
      const right = compact ? `${PL.si(a.tokens, 1)} tok · ${a.jobs} job${a.jobs === 1 ? '' : 's'} · ${rateS}` : rateS;
      font(F(fs * 0.85), 400);
      const rW = ctx.measureText(right).width;
      const tx = compact ? subX : bx;
      if (p2) text(fit(`${p2.id} · ${p2.title}`, x + colW - rW - fs * 1.2 - tx), tx, y3, F(fs * 0.85), 400, PL.C.dim);
      if (!compact) text(`${a.jobs} job${a.jobs === 1 ? '' : 's'}`, x, y3, F(fs * 0.85), 400, PL.C.dim);
      text(right, x + colW, y3, F(fs * 0.85), 400, f.rate > 50 ? PL.C.lav : PL.C.faint, 'right');
    }
    const ap = agentPaper(i);
    const selected = ap >= 0 && ap === sp;
    const gx = compact ? x - 6 : x - 8;
    if (selected) rect(gx, top + 4, 2, rp - 8, '#f0f0f0');
    else if (i === hovRow || (ap >= 0 && ap === hp && a.state !== 'idle')) rect(gx, top + 4, 2, rp - 8, '#555');
  }

  /* landscape: 2 x 6 cards over a 60 s gantt.  portrait (phone / tall overlay): 1 x 12 list. */
  function drawExpanded(w, h) {
    hitN = 0;
    const sp = selPaper(), hp = hovPaper();
    const portrait = w < 560 || w / h < 0.8;
    if (!portrait) {
      const fs = clamp(h / 62, 9.5, 12);
      const ganttH = Math.round(h * 0.34);
      const gridH = h - ganttH - fs * 2.2;
      const colGap = Math.round(w * 0.04);
      const colW = (w - colGap) / 2;
      const rp = gridH / 6;
      for (let i = 0; i < NA; i++) drawCard(i, (i < 6 ? 0 : 1) * (colW + colGap), (i % 6) * rp, colW, rp, fs, sp, hp, false);
      drawGantt(0, h - ganttH, w, ganttH, fs);
    } else {
      const fs = clamp(Math.min(w / 34, h / 70), 8.5, 11);
      const ganttH = Math.round(clamp(h * 0.27, 120, 300));
      const hdr = Math.round(F(fs * 0.8) * 1.6);
      const gridH = h - ganttH - fs * 2.4 - hdr;
      const rp = gridH / NA;
      const lfs = F(fs * 0.8), sw = Math.min(90, (w - 6) * 0.24);
      label('AGENT · ROLE · JOB', 6, hdr * 0.45, lfs, PL.C.dim);
      label('BUSY 60s', w - sw, hdr * 0.45, lfs, PL.C.dim);
      ctx.save(); ctx.translate(0, hdr);
      for (let i = 0; i < NA; i++) drawCard(i, 6, i * rp, w - 6, rp, fs, sp, hp, true);
      ctx.restore();
      for (const hb of hit) hb.y += hdr;
      drawGantt(0, h - ganttH, w, ganttH, fs);
    }
  }

  /* 60 s dispatch / work timeline for all 12 agents */
  let gGeo = null;
  function drawGantt(x0, gy0, w, gh, fs) {
    const lfs = F(fs * 0.85);
    const gy = gy0 + lfs * 0.6;
    rect(x0, Math.round(gy - lfs * 1.3), w, 1, '#222');
    label('DISPATCH TIMELINE / 60 s', x0, gy - lfs * 0.2, lfs, PL.C.dim);
    // legend (right aligned, dropped when it would collide with the title)
    const items = [['in flight', PINK()], ['work', '#cfcfcf'], ['blocked', PL.C.amber]];
    const sfs = F(fs * 0.8);
    const labW = (t, sz) => tw(t, sz, 500) + t.length * sz * 0.09;   // label() letter-spacing included
    let lx = x0 + w;
    const titleEnd = x0 + labW('DISPATCH TIMELINE / 60 s', lfs) + lfs * 2.5;
    const legW = items.reduce((s, [t]) => s + labW(t, sfs) + sfs * 2.6, 0);
    if (lx - legW > titleEnd) {
      for (let k = items.length - 1; k >= 0; k--) {
        const [t, c] = items[k];
        const tw0 = labW(t, sfs);
        label(t, lx - tw0, gy - lfs * 0.2, sfs, PL.C.faint);
        const sx0 = lx - tw0 - sfs * 1.4, sy0 = gy - lfs * 0.2 - 2;
        if (t === 'work') {
          // work spans are drawn in the agent's role colour: the swatch shows the four roles
          const rcs = ['read', 'build', 'review', 'UI'].map((r) => (PL.DATA.ROLE_COLOR || {})[r] || '#cfcfcf');
          const sw = sfs / 4;
          rcs.forEach((col, j) => rect(sx0 + j * sw, sy0, Math.max(1, sw - 0.5), 4, col));
        } else rect(sx0, sy0, sfs * 1, 4, c);
        lx -= tw0 + sfs * 2.6;
      }
    }
    const gx0 = x0 + fs * 2.6, gx1 = x0 + w - 2;
    const gTop = gy + fs * 1.0, gBot = gy0 + gh - fs * 1.4;
    const lh = (gBot - gTop) / NA;
    const xOf = (tt) => gx1 - ((sim.t - tt) / GANTT_S) * (gx1 - gx0);
    gGeo = { gx0, gx1, gTop, gBot };
    for (let s = 0; s <= GANTT_S; s += 10) {
      const x = Math.round(xOf(sim.t - s));
      rect(x, gTop, 1, gBot - gTop, '#171717');
      text(s === 0 ? 'now' : `-${s}s`, x, gy0 + gh - fs * 0.5, sfs, 400, PL.C.faint, s === 0 ? 'right' : 'center');
    }
    const idFs = F(Math.min(fs * 0.82, lh * 0.95));
    const every = lh * 1.05 < idFs ? 2 : 1;
    for (let i = 0; i < NA; i++) {
      const a = A[i], f = fx[i];
      const y = gTop + i * lh;
      if (i % every === 0 || a.state === 'dispatch') text(a.id, x0, y + lh / 2, idFs, a.state === 'dispatch' ? 800 : 400, a.state === 'dispatch' ? '#f4f4f4' : PL.C.dim);
      rect(gx0, Math.round(y + lh / 2), gx1 - gx0, 1, '#1a1a1a');
      const sh = Math.max(2, Math.round(lh * 0.5));
      for (const sp of f.spans) {
        const e = sp.e == null ? sim.t : sp.e;
        if (sim.t - e > GANTT_S) continue;
        const xa = Math.max(gx0, xOf(sp.s)), xb = xOf(e);
        if (xb - xa < 0.5) continue;
        const col = sp.k === 't' ? PINK() : sp.k === 'b' ? PL.C.amber : a.color;
        const hh = sp.k === 't' ? Math.max(1, Math.round(sh * 0.4)) : sh;
        rect(xa, Math.round(y + (lh - hh) / 2), xb - xa, hh, sp.k === 'w' ? rc(col, sp.e == null ? 0.95 : 0.6) : col);
        if (sp.k === 'w' && sp.e != null) rect(Math.round(xb) - 1, Math.round(y + (lh - sh) / 2), 1, sh, '#ffffff');
      }
    }
    // shared time crosshair: our own hover, or another time-series panel's
    const age = xhOwn != null ? xhOwn : xh ? xh.age : null;
    if (age != null && age >= 0 && age <= GANTT_S) {
      const x = Math.round(xOf(sim.t - age));
      rect(x, gTop - 2, 1, gBot - gTop + 4, xhOwn != null ? 'rgba(255,255,255,0.55)' : 'rgba(255,255,255,0.28)');
      if (xhOwn != null) text(`-${age.toFixed(1)}s`, x + 4, gTop + 2, sfs, 500, '#e8e8e8');
    }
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
  let setMeta = null, metaB = -1, metaF = -1, metaW = -1, metaEx = null;

  PL.panel('agents', {
    fps: 30,
    init(api) {
      cv = PL.panelCanvas(api.body);
      setMeta = metaFitter(api);
      cv.canvas.style.cursor = 'pointer';
      api.foot.textContent = 'independent jobs / shared event bus';
      seedHistory();
      PL.bus.on('dispatch', (e) => { const f = fx[e.agent]; if (f) { f.fD = 1; f.kind = 'd'; f.last = e.paper; } });
      PL.bus.on('complete', (e) => { const f = fx[e.agent]; if (f) { f.fC = 1; f.kind = 'c'; f.lastProg = 1; if (e.ok === false) f.bad = 1; } });
      PL.bus.on('select', (e) => { busSel = e && typeof e.paper === 'number' ? e.paper : -1; });
      PL.bus.on('hover', (e) => { busHov = e && typeof e.paper === 'number' ? e.paper : -1; });
      PL.bus.on('xhair', (e) => { xh = e && e.source !== 'agents' && typeof e.age === 'number' ? e : null; });
      // offsetX/Y are relative to the canvas (no padding/border): no layout read per mouse move
      const rowAt = (ev) => {
        const x = ev.offsetX, y = ev.offsetY;
        for (const hb of hit) if (x >= hb.x - 2 && x < hb.x + hb.w + 2 && y >= hb.y && y < hb.y + hb.h) return hb.i;
        return -1;
      };
      let hovEmit = -1;
      const setHover = (i) => {
        hovRow = i;
        const p = i >= 0 ? agentPaper(i) : -1;
        if (p !== hovEmit) { hovEmit = p; PL.bus.emit('hover', { paper: p, source: 'agents' }); }
      };
      cv.canvas.addEventListener('mousemove', (ev) => {
        setHover(rowAt(ev));
        // gantt crosshair (expanded only)
        const g = api.expanded && gGeo;
        if (g && ev.offsetX >= g.gx0 && ev.offsetX <= g.gx1 && ev.offsetY >= g.gTop - 4 && ev.offsetY <= g.gBot + 4) {
          xhOwn = ((g.gx1 - ev.offsetX) / (g.gx1 - g.gx0)) * GANTT_S; emitXhair(xhOwn);
        } else if (xhOwn != null) { xhOwn = null; emitXhair(null); }
      });
      cv.canvas.addEventListener('mouseleave', () => { setHover(-1); if (xhOwn != null) { xhOwn = null; emitXhair(null); } });
      cv.canvas.addEventListener('click', (ev) => {
        const i = rowAt(ev);
        if (i < 0) return;
        let p = agentPaper(i);
        if (p < 0) return;
        if (p === selPaper()) p = -1;           // click the selected row again to clear
        PL.bus.emit('select', { paper: p, source: 'agents' });
        api.invalidate();
      });
    },
    expand(on, api) { if (!on) gGeo = null; api.invalidate(); },
    frame(dt, t, api) {
      poll(dt);
      ctx = cv.ctx; curFont = '';
      const w = cv.w, h = cv.h;
      ctx.clearRect(0, 0, w, h);
      ctx.textBaseline = 'middle';
      if (api.expanded) drawExpanded(w, h); else drawDeck(w, h);
      if (hit.length !== hitN) hit.length = hitN;
      const { fl, busy } = counts();
      if (busy !== metaB || fl !== metaF || w !== metaW || api.expanded !== metaEx) {
        metaB = busy; metaF = fl; metaW = w; metaEx = api.expanded;
        setMeta([`${busy} BUSY · ${fl} IN FLIGHT`, `${busy}/${NA} BUSY`, `${busy}/${NA}`], w);
      }
    },
  });
})();
