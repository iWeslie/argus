/* =====================================================================
   ARGUS — boot + main loop
   Order: colors -> fonts -> sim warm-up -> stage init -> panels init ->
   requestAnimationFrame loop (sim.update -> stage.frame -> panels).
   Also owns: header (stats + live KPI marks, clock, 5-segment phase bar
   with an event timeline), controls, keyboard shortcuts, the expanded-
   panel inspector (scrim, ← / → paging, breadcrumbs), real host
   telemetry (PL.sim.host), and PL.ui (shared UI state for modules).

   Boot is fault tolerant: every step runs isolated (PL.safe), deep-link
   params are sanitised, and the loop + veil lift always happen.

   Work scheduling: panels under an expanded panel run at ~3 fps; the
   stage skips frames while scrolled out of view (stacked layout), runs
   at 30 fps behind a modal and at ~12 fps while paused unless the
   camera is moving or the pointer is interacting.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const stage = PL.stage || (PL.stage = { ready: false });
  const $ = (id) => document.getElementById(id);

  /* ---------------------------------------------------------------- shared UI state
     PL.ui.expanded  id of the expanded panel (or null)    PL.ui.help  help card open
     PL.ui.modal()   true while either covers the page     PL.ui.narrow  phone layout
     PL.ui.expand(id|null)  open / close the inspector on a panel */
  const mqNarrow = window.matchMedia ? window.matchMedia('(max-width: 760px)') : null;
  PL.ui = {
    expanded: null, help: false, narrow: !!(mqNarrow && mqNarrow.matches),
    modal() { return !!(PL.ui.expanded || PL.ui.help); },
    expand(id) { const e = id ? live.find((x) => x.api.id === id) : null; setExpanded(e || null); },
  };
  if (mqNarrow) {
    const onNarrow = () => { PL.ui.narrow = mqNarrow.matches; for (const k in shown) delete shown[k]; };
    if (mqNarrow.addEventListener) mqNarrow.addEventListener('change', onNarrow); else if (mqNarrow.addListener) mqNarrow.addListener(onNarrow);
  }

  /* ---------------------------------------------------------------- deep-link params
     ?solo=ring,network   only run these stage modules
     ?shot=3              start on shot index 3 (0-based, wraps)
     ?manual=1            disable autopilot (camera stays on the shot start)
     ?pause=1             start paused     ?cinema=1   stage only
     ?expand=feed         open the inspector on a panel     ?paper=P20  select a paper
     ?warm=30             extra warm-up seconds     ?q=0|1|2  quality
     Malformed values are ignored, never fatal. */
  const Q = new URLSearchParams(location.search);
  PL.params = Q;
  const qInt = (k, lo, hi) => {
    if (!Q.has(k)) return null;
    const v = parseInt(Q.get(k), 10);
    return Number.isFinite(v) ? PL.clamp(v, lo, hi) : null;
  };
  const paperParam = () => {
    const m = /^p?0*(\d{1,3})$/i.exec((Q.get('paper') || '').trim());
    const i = m ? +m[1] - 1 : -1;
    return i >= 0 && i < PL.WORLD.SEG ? i : -1;
  };

  /* ---------------------------------------------------------------- panels */
  const live = [];
  let order = []; // inspector paging order: deck (reading order), then the left rail, then the right rail
  const SHORT = { feed: 'FEED', solver: 'SOLVER', workspace: 'WORK', diff: 'DIFF', pipeline: 'PIPE', latency: 'LAT', routes: 'ROUTES', validation: 'VALID', agents: 'AGENTS', index: 'INDEX', netio: 'NET', bus: 'BUS', procs: 'PROCS', cores: 'CPU', memory: 'MEM', host: 'HOST', gpu: 'GPU', tokens: 'TOKENS', attention: 'ATTN', training: 'TRAIN' };

  function initPanels() {
    const io = window.IntersectionObserver ? new IntersectionObserver((es) => { for (const en of es) { const e = byRoot.get(en.target); if (e) e.api.visible = en.isIntersecting; } }) : null;
    const byRoot = new Map();
    for (const root of PL.$$('[data-panel]')) {
      const id = root.dataset.panel;
      const def = PL.panels.get(id);
      const api = {
        id, root,
        header: root.querySelector('.ph'),
        title: root.querySelector('.ph h3'),
        meta: root.querySelector('.ph .pm'),
        body: root.querySelector('.pb'),
        foot: root.querySelector('.pf') || PL.el('div', 'pf', root),
        visible: true,
        expanded: false,
        _dirty: true,
        invalidate() { api._dirty = true; },
      };
      if (!def) { root.classList.add('failed'); continue; }
      const entry = { def, api, acc: 1e9, ok: true, fps: def.fps != null ? def.fps : 30, idx: live.length, first: false };
      try { if (def.init) def.init(api); } catch (e) { entry.ok = false; root.classList.add('failed'); PL.reportError('panel:' + id + ':init', e); }
      live.push(entry);
      byRoot.set(root, entry);
      if (io) io.observe(root);
      if (api.title) {
        api.title.addEventListener('click', () => toggleExpand(entry));
        api.title.title = 'Expand (click) · Esc closes';
      }
    }
    order = ['#deck', '#rail-l', '#rail-r'].flatMap((sel) => PL.$$(sel + ' [data-panel]')).map((r) => byRoot.get(r)).filter(Boolean);
    for (const e of live) if (!order.includes(e)) order.push(e);
    buildInspector();
  }

  /* CPU governor: when the MAIN THREAD (not the GPU) keeps the page below the display rate — e.g. a fanless
     laptop throttling under heat, or Low Power Mode — panel redraw rates are halved (30 -> 15 fps; the
     expanded panel keeps its rate). Restored after 6 s at full rate; a relapse within 15 s doubles the wait. */
  let panelScale = 1;
  const CG = { slow: 0, good: 0, since: 0, wait: 6, lastRestore: -1e9 };
  function cpuGovernor(rdt) {
    const hz = (stage.ready && stage.refreshHz) || 60, budget = 1000 / Math.min(60, hz);
    const fps = PL.time.fps, gpu = stage.ready ? stage.gpuMs : -1;
    const cpuBound = fps < 0.9 * Math.min(60, hz) && (gpu < 0 || gpu < 0.45 * budget);
    CG.slow = cpuBound ? CG.slow + rdt : Math.max(0, CG.slow - rdt);
    CG.good = fps >= 0.97 * Math.min(60, hz) ? CG.good + rdt : 0;
    if (panelScale === 1 && CG.slow > 2) {
      panelScale = 0.5; CG.slow = 0; CG.good = 0;
      CG.wait = PL.time.real - CG.lastRestore < 15 ? Math.min(60, CG.wait * 2) : 6;
    } else if (panelScale < 1 && CG.good > CG.wait) { panelScale = 1; CG.good = 0; CG.lastRestore = PL.time.real; }
  }
  PL.panelScale = () => panelScale;

  let pFrame = 0;
  function framePanels(rdt) {
    const t = PL.time.t, paused = PL.time.paused;
    pFrame++;
    const hz = Math.max(30, Math.min(240, (stage.ready && stage.refreshHz) || 60));
    for (const e of live) {
      if (!e.ok || !e.def.frame) continue;
      e.acc += rdt;
      // panels under the inspector's scrim stay alive but cheap
      const fps = expanded && expanded !== e && e.fps > 0 ? Math.min(3, e.fps) : e.fps;
      // phase-locked slots: a 30 fps panel at 60 Hz draws on every 2nd frame on its OWN parity, so the panels stay
      // split evenly over consecutive frames even after a long frame (an accumulator re-aligned them all at once,
      // and under CPU pressure every panel then drew on every frame). The CPU governor halves panel rates when
      // the main thread, not the GPU, is what keeps the page below the display rate.
      let due;
      const f = fps > 0 && e !== expanded ? fps * panelScale : fps;
      if (f > 0) { const div = Math.max(1, Math.round(hz / f)); due = (pFrame + e.idx) % div === 0 || e.acc >= 2 / f; }
      else due = e.api._dirty;
      if (!due || !e.api.visible || (paused && !e.api._dirty && e.acc < 0.5)) continue;
      const dt = Math.min(e.acc, 0.5);
      e.acc = 0; e.api._dirty = false;
      try { e.def.frame(paused ? 0 : dt, t, e.api); } catch (err) { e.ok = false; e.api.root.classList.add('failed'); PL.reportError('panel:' + e.api.id + ':frame', err); }
    }
  }

  /* ---------------------------------------------------------------- inspector (expanded panel)
     A real scrim takes the clicks (click it to close); a bar above the panel holds
     breadcrumbs of all 20 panels and ← n/20 → ESC controls. ← / → (or a horizontal
     swipe) pages through the panels; ?expand=<id>&paper=P20 deep-links it. */
  let expanded = null;
  const X = {};
  function buildInspector() {
    X.scrim = PL.el('div', null, document.body); X.scrim.id = 'scrim'; X.scrim.hidden = true;
    X.scrim.addEventListener('click', () => setExpanded(null));
    X.bar = PL.el('div', null, document.body); X.bar.id = 'xbar'; X.bar.hidden = true;
    X.crumbs = PL.el('nav', 'crumbs', X.bar);
    X.crumbBtns = new Map();
    let group = null;
    for (const e of order) {
      const g = e.api.root.closest('#deck, .rail');
      if (group && g !== group) PL.el('i', 'sep', X.crumbs);
      group = g;
      const b = PL.el('button', null, X.crumbs, SHORT[e.api.id] || e.api.id.toUpperCase());
      b.type = 'button';
      b.title = e.api.title ? e.api.title.textContent : e.api.id;
      b.addEventListener('click', () => setExpanded(e));
      X.crumbBtns.set(e, b);
    }
    const nav = PL.el('div', 'xnav', X.bar);
    const prev = PL.el('button', null, nav, '←'); prev.type = 'button'; prev.title = 'Previous panel (←)';
    X.pos = PL.el('span', 'xpos', nav, '');
    const next = PL.el('button', null, nav, '→'); next.type = 'button'; next.title = 'Next panel (→)';
    const close = PL.el('button', 'xclose', nav, 'ESC ✕'); close.type = 'button'; close.title = 'Close (Esc)';
    prev.addEventListener('click', () => stepExpand(-1));
    next.addEventListener('click', () => stepExpand(1));
    close.addEventListener('click', () => setExpanded(null));
    for (const b of X.bar.querySelectorAll('button')) b.addEventListener('mousedown', (ev) => ev.preventDefault());
    // touch: a horizontal swipe on the scrim, the bar or the panel header pages through panels
    let sw = null;
    const down = (ev) => { if (expanded && ev.pointerType !== 'mouse') sw = { x: ev.clientX, y: ev.clientY, t: performance.now() }; };
    const up = (ev) => {
      if (!sw || !expanded) { sw = null; return; }
      const dx = ev.clientX - sw.x, dy = ev.clientY - sw.y, dt = performance.now() - sw.t; sw = null;
      if (Math.abs(dx) > 60 && Math.abs(dy) < 0.6 * Math.abs(dx) && dt < 700) stepExpand(dx < 0 ? 1 : -1);
    };
    window.addEventListener('pointerdown', down, true);
    window.addEventListener('pointerup', up, true);
    window.addEventListener('pointercancel', () => { sw = null; }, true);
  }
  function setExpanded(entry) {
    const prev = expanded;
    if (prev === entry) return;
    if (prev) {
      prev.api.root.classList.remove('expanded', 'xin');
      prev.api.expanded = false; expanded = null;
      if (prev.def.expand) PL.safe('panel:' + prev.api.id + ':expand', prev.def.expand, false, prev.api);
      prev.api.invalidate(); prev.acc = 1e9;
    }
    if (entry) {
      const r = entry.api.root;
      r.classList.add('expanded', 'xin');
      entry.api.expanded = true; expanded = entry;
      if (entry.def.expand) PL.safe('panel:' + entry.api.id + ':expand', entry.def.expand, true, entry.api);
      entry.api.invalidate(); entry.acc = 1e9;
    }
    PL.ui.expanded = expanded ? expanded.api.id : null;
    if (X.scrim) { X.scrim.hidden = !expanded; X.bar.hidden = !expanded; }
    document.documentElement.classList.toggle('has-x', !!expanded);
    if (expanded && X.pos) {
      X.pos.textContent = `${PL.pad(order.indexOf(expanded) + 1)}/${PL.pad(order.length)}`;
      for (const [e, b] of X.crumbBtns) b.classList.toggle('cur', e === expanded);
    }
    syncUrl();
  }
  function toggleExpand(entry) { setExpanded(expanded === entry ? null : entry); }
  function stepExpand(d) {
    if (!expanded || !order.length) return;
    const i = order.indexOf(expanded), n = order.length;
    setExpanded(order[(i + d + n) % n]);
  }
  /** keep ?expand= / ?paper= in the address bar so the current view can be shared */
  let urlReady = false;
  function syncUrl() {
    if (!urlReady || !history.replaceState) return;
    try {
      const u = new URL(location.href);
      if (expanded) u.searchParams.set('expand', expanded.api.id); else u.searchParams.delete('expand');
      const p = PL.selected();
      if (expanded && p >= 0) u.searchParams.set('paper', 'P' + PL.pad(p + 1)); else u.searchParams.delete('paper');
      if (u.href !== location.href) history.replaceState(history.state, '', u.href);
    } catch (e) { urlReady = false; /* file:// in some browsers: keep working without deep-link sync */ }
  }

  /* ---------------------------------------------------------------- header */
  const segs = [];
  const TL = { ev: [], acc: 1, cv: null };   // phase-bar event timeline
  const KV = {};                             // KPI micro-marks under the header stats
  const hist = { review: new PL.Series(120, 0), matched: new PL.Series(120, 0), tps: new PL.Series(120, 0) }; // 2 Hz, 60 s
  function buildHeader() {
    const bar = $('phasebar');
    PL.DATA.PHASES.forEach((name, i) => {
      const s = PL.el('div', 'seg', bar);
      s.title = `Shot ${i + 1} · ${name} (key ${i + 1})`;
      PL.el('em', null, s, `${PL.pad(i + 1)} ${name}`);
      const f = PL.el('div', 'fill', s);
      s.addEventListener('click', () => (stage.ready && stage.setShot ? stage.setShot(i) : sim.setPhase(i)));
      segs.push({ s, f, cur: null, done: null, w: '' });
    });
    // event timeline: one tick per dispatch / outcome / alert at the phase-clock position where it
    // happened; ticks fade over one 60 s cycle, so the bar doubles as the last minute of activity
    const tc = PL.el('canvas', 'ticks', bar);
    TL.cv = PL.fitCanvas(tc, { host: tc });
    const push = (k) => { TL.ev.push({ pc: sim.phaseClock, t: sim.t, k }); if (TL.ev.length > 600) TL.ev.splice(0, TL.ev.length - 600); };
    PL.bus.on('dispatch', () => push(0));
    PL.bus.on('outcome', (e) => push(e && e.result === 'review' ? 2 : 1));
    PL.bus.on('alert', () => push(3));
    for (const st of PL.$$('#top .stat[data-k]')) {
      const c = PL.el('canvas', 'kv', st);
      KV[st.dataset.k] = PL.fitCanvas(c, { host: c });
    }
    primeHist();
  }
  function primeHist() {
    const st = sim.stats;
    for (let k = 0; k < 120; k++) { hist.review.push(st.review || 0); hist.matched.push(st.matched || 0); }
    const S = sim.series.tps;
    for (let k = 0; k < 120; k++) hist.tps.push(S.get(Math.floor(k / 120 * S.n)) || st.tps || 0);
  }

  let statAcc = 1, kpiAcc = 1, histAcc = 0, lastReview = null;
  const shown = {};
  function setText(id, v) { if (shown[id] === v) return; shown[id] = v; const e = $(id); if (e) e.textContent = v; }
  function frameHeader(rdt) {
    for (let i = 0; i < segs.length; i++) {
      const g = segs[i], cur = i === sim.phase, done = i < sim.phase;
      if (g.cur !== cur) { g.cur = cur; g.s.classList.toggle('cur', cur); }
      if (g.done !== done) { g.done = done; g.s.classList.toggle('done', done); }
      const w = cur ? 'scaleX(' + (Math.round(sim.phaseT * 240) / 240) + ')' : '';
      if (g.w !== w) { g.w = w; g.f.style.transform = w; }
    }
    TL.acc += rdt;
    if (TL.acc >= 0.1) { TL.acc = 0; drawTimeline(); }
    kpiAcc += rdt;
    if (kpiAcc >= 1 / 12) { kpiAcc = 0; drawKpis(); }
    statAcc += rdt;
    if (statAcc < 0.25) return;
    statAcc = 0;
    const st = sim.stats;
    histAcc += 0.25;
    if (histAcc >= 0.5 && !PL.time.paused) { histAcc = 0; hist.review.push(st.review); hist.matched.push(st.matched); hist.tps.push(st.tps || 0); }
    setText('st-papers', String(st.papers));
    setText('st-agents', String(st.agents));
    setText('st-methods', String(st.methods));
    setText('st-scenes', String(st.scenes));
    setText('st-review', String(st.review));
    if (lastReview != null && st.review !== lastReview) {
      // the number changed: one shared pulse (PL.pulseV('review')) + a brief flash of the value
      PL.pulse('review');
      const b = $('st-review'); if (b) { b.classList.remove('flash'); void b.offsetWidth; b.classList.add('flash'); }
    }
    lastReview = st.review;
    setText('st-tps', PL.si(st.tps || 0, 1));
    setText('st-matched', `${st.matched}/${st.papers}`);
    const dm = st.matched - hist.matched.get(0);
    setText('st-matched-d', dm ? `${dm > 0 ? '+' : '−'}${Math.abs(dm)}/min` : '±0/min');
    setText('st-uptime', PL.hhmmss(PL.uptime()));
    const d = new Date();
    setText('clk', `${PL.pad(d.getHours())}:${PL.pad(d.getMinutes())}:${PL.pad(d.getSeconds())}`);
    const q = stage.ready ? stage.qualityName() : 'NO-GL';
    setText('fps', PL.ui.narrow ? `${Math.round(PL.time.fps)} FPS · ${q}` : `${Math.round(PL.time.fps)} FPS · ${PL.time.frameMs.toFixed(1)} MS · ${q}`);
  }

  function drawTimeline() {
    const cv = TL.cv; if (!cv || cv.w < 20) return;
    const ctx = cv.ctx, W = cv.w, H = cv.h;
    ctx.clearRect(0, 0, W, H);
    const GAP = 6, segW = (W - GAP * 4) / 5, dur = PL.DATA.PHASE_DUR, cyc = dur * 5, now = sim.t;
    const C = PL.C;
    const col = [C.fg, C.green, C.pink, C.amber], hh = [2, 3, 4, 5];
    for (let k = TL.ev.length - 1; k >= 0; k--) {
      const e = TL.ev[k];
      const age = now - e.t;
      if (age > cyc) { if (k > 0) TL.ev.splice(0, k); break; }
      const a = Math.pow(1 - age / cyc, 1.6) * (e.k === 0 ? 0.55 : 0.95);
      if (a < 0.03) continue;
      const pc = ((e.pc % cyc) + cyc) % cyc, i = Math.min(4, Math.floor(pc / dur));
      const x = Math.round(i * (segW + GAP) + ((pc - i * dur) / dur) * segW);
      ctx.globalAlpha = a;
      ctx.fillStyle = col[e.k];
      ctx.fillRect(x, H - 2 - hh[e.k], 1, hh[e.k]);
    }
    ctx.globalAlpha = 1;
  }

  /* KPI micro-marks: each header number gets the data behind it as a 6px strip or sparkline */
  function cells(cv, n, fn) {
    if (!cv || cv.w < 8) return;
    const ctx = cv.ctx, W = Math.min(cv.w, 128, n * 6), H = cv.h;
    ctx.clearRect(0, 0, cv.w, H);
    const cw = W / n, gap = cw >= 2.5 ? 1 : 0;
    for (let i = 0; i < n; i++) {
      const r = fn(i); if (!r) continue;
      const h = Math.max(1, Math.round(r[0] * H));
      ctx.globalAlpha = r[2] != null ? r[2] : 1;
      ctx.fillStyle = r[1];
      ctx.fillRect(Math.floor(i * cw), H - h, Math.max(1, Math.floor((i + 1) * cw) - Math.floor(i * cw) - gap), h);
    }
    ctx.globalAlpha = 1;
  }
  function spark(cv, S, color, lo, hi, step) {
    if (!cv || cv.w < 8) return;
    const ctx = cv.ctx, W = Math.min(cv.w, 128), H = cv.h, n = S.n;
    ctx.clearRect(0, 0, cv.w, H);
    if (hi == null) { hi = -Infinity; lo = lo == null ? Infinity : lo; for (let k = 0; k < n; k++) { const v = S.get(k); if (v > hi) hi = v; if (v < lo) lo = v; } }
    if (!(hi > lo)) hi = lo + 1;
    const y = (v) => H - 0.5 - ((v - lo) / (hi - lo)) * (H - 1.5);
    ctx.strokeStyle = color; ctx.lineWidth = 1; ctx.globalAlpha = 0.75;
    ctx.beginPath();
    for (let k = 0; k < n; k++) {
      const x = (k / (n - 1)) * (W - 1) + 0.5, v = y(S.get(k));
      if (!k) ctx.moveTo(x, v); else if (step) { ctx.lineTo(x, y(S.get(k - 1))); ctx.lineTo(x, v); } else ctx.lineTo(x, v);
    }
    ctx.stroke();
    ctx.globalAlpha = 1; ctx.fillStyle = color;
    ctx.fillRect(W - 2, Math.round(y(S.get(n - 1))) - 1, 2, 2);
  }
  function drawKpis() {
    const C = PL.C, P = sim.papers;
    cells(KV.papers, P.length, (i) => {
      const p = P[i], pv = PL.pulseV('paper:' + i);
      if (p.agent >= 0) return [0.45 + 0.55 * p.progress, C.fg, 0.75 + 0.25 * pv];
      if (p.stage === 5) return [1, p.result === 'review' ? C.pink : C.green2, 0.8 + 0.2 * pv];
      return [0.25 + 0.6 * (p.stage / 5), C.dim, 0.55 + 0.45 * pv];
    });
    cells(KV.agents, sim.agents.length, (i) => {
      const a = sim.agents[i];
      if (a.state === 'dispatch') return [1, C.pink, 1];
      if (a.state === 'working') return [0.35 + 0.65 * PL.clamp(a.progress), C.fg, 0.85];
      if (a.state === 'blocked') return [0.6, C.amber, 0.9];
      return [0.2, C.faint, 1];
    });
    cells(KV.methods, sim.methods.length, (i) => {
      const m = sim.methods[i]; let f = 0; for (let s = 0; s < 14; s++) f = Math.max(f, m.flash[s]);
      return m.state === 'review' ? [1, C.pink, 0.75 + 0.25 * f] : [0.55, C.green2, 0.75 + 0.25 * f];
    });
    if (KV.scenes && KV.scenes.w >= 8) {
      const cnt = new Uint8Array(sim.scenes);
      for (const p of P) if (p.result === 'match' && p.scene < cnt.length) cnt[p.scene]++;
      cells(KV.scenes, sim.scenes, (s) => (cnt[s] ? [Math.min(1, 0.35 + cnt[s] * 0.25), C.fg2, 0.7] : [0.2, C.faint, 1]));
    }
    spark(KV.review, hist.review, C.pink, 0, Math.max(6, sim.stats.review + 1), true);
    spark(KV.tps, hist.tps, C.lav, 0);
    spark(KV.matched, hist.matched, C.green, null, null, true);
  }

  /* ---------------------------------------------------------------- controls */
  function setBtn(id, on, label) { const b = $(id); if (!b) return; b.classList.toggle('on', !!on); if (label) b.textContent = label; }
  let userQuality = false;
  const actions = {
    auto() { if (!stage.ready) return; stage.setAutopilot(!stage.autopilot); },
    cinema(force) {
      const app = $('app');
      const on = force != null ? !!force : !app.classList.contains('cinema');
      if (on && expanded) setExpanded(null); // cinema hides the panels; don't leave one floating
      app.classList.toggle('cinema', on);
      setBtn('b-cine', on);
      // stage-only view can afford full resolution; the dashboard view runs at MED (unless the user picked a level)
      // both views target HI (native resolution); the adaptive controller steps down only if the GPU can't keep up
      if (stage.ready && !userQuality) { stage.qualityTarget = 2; if (stage.quality < 2) stage.setQuality(2); stage.autoQuality = true; }
    },
    quality() { if (!stage.ready) return; stage.setQuality(stage.quality + 1); stage.autoQuality = false; userQuality = true; },
    pause(force) {
      PL.time.paused = force != null ? !!force : !PL.time.paused;
      setBtn('b-pause', PL.time.paused, PL.time.paused ? 'RESUME' : 'PAUSE');
      document.documentElement.classList.toggle('paused', PL.time.paused);
    },
    bloom() { if (stage.ready) stage.bloomOn = !stage.bloomOn; },
    help(force) {
      const h = $('help'); if (!h) return;
      h.hidden = force != null ? !force : !h.hidden;
      PL.ui.help = !h.hidden;
    },
    shot(i) { if (stage.ready && stage.setShot) stage.setShot(i); else sim.setPhase(i); },
  };
  function bindControls() {
    const click = (id, fn) => { const b = $(id); if (!b) return; b.addEventListener('click', () => fn()); b.addEventListener('mousedown', (e) => e.preventDefault()); };
    click('b-auto', actions.auto);
    click('b-cine', () => actions.cinema());
    click('b-q', actions.quality);
    click('b-pause', () => actions.pause());
    click('b-help', () => actions.help());
    const help = $('help'); if (help) help.addEventListener('click', () => actions.help(false));
    PL.bus.on('autopilot', ({ on }) => setBtn('b-auto', on));
    PL.bus.on('quality', ({ name }) => setBtn('b-q', false, 'Q:' + name));
    PL.bus.on('select', () => { if (expanded) syncUrl(); });
    if (stage.ready) setBtn('b-q', false, 'Q:' + stage.qualityName()); else setBtn('b-q', false, 'Q:—');
    // capture phase: Esc that closes a modal is consumed here, so modules listening on window
    // (the stage overlay clears the selection on Esc) only see it when nothing modal is open
    window.addEventListener('keydown', onKey, true);
  }
  function onKey(e) {
    if (e.target && /input|textarea|select/i.test(e.target.tagName)) return;
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const k = e.key;
    if (k === 'Escape') {
      if (PL.ui.help) { actions.help(false); e.stopImmediatePropagation(); return; }
      if (expanded) { setExpanded(null); e.stopImmediatePropagation(); return; }
      // nothing modal: Esc clears the selection (overlay.js does this itself when the stage overlay runs)
      if (!PL.overlay && PL.selected() >= 0) PL.bus.emit('select', { paper: -1, source: 'key' });
      return;
    }
    if ((k === '=' || k === '+' || k === '-' || k === '_') && stage.ready && stage.zoomBy) {
      // held + / − keeps zooming at a steady ~3.3x per second whatever the OS key-repeat rate
      const now = performance.now();
      const st = e.repeat ? Math.min(0.12, 1.2 * (now - (onKey.zt || now)) / 1000) : Math.log(1.35);
      onKey.zt = now;
      const f = Math.exp(k === '-' || k === '_' ? st : -st), P = stage.pointer;
      if (P && P.inside) stage.zoomBy(f, P.x, P.y); else stage.zoomBy(f);
      return;
    }
    // held keys must not machine-gun toggles (Q would rebuild every render target 30x a second)
    if (e.repeat) { if (k === ' ') e.preventDefault(); return; }
    if (e.target && e.target.tagName === 'BUTTON' && (k === ' ' || k === 'Enter')) return; // the focused button handles it
    if (expanded && (k === 'ArrowLeft' || k === 'ArrowRight')) { e.preventDefault(); stepExpand(k === 'ArrowLeft' ? -1 : 1); return; }
    if (k >= '1' && k <= '5') actions.shot(+k - 1);
    else if (k === 'a' || k === 'A') actions.auto();
    else if (k === 'c' || k === 'C') actions.cinema();
    else if (k === 'q' || k === 'Q') actions.quality();
    else if (k === 'b' || k === 'B') actions.bloom();
    else if (k === ' ') { e.preventDefault(); actions.pause(); }
    else if (k === '?' || k === 'h' || k === 'H') actions.help();
  }

  /* ---------------------------------------------------------------- real host telemetry -> PL.sim.host */
  let hostAcc = 1;
  let gpuName = '';
  function hostTelemetry(rdt) {
    hostAcc += rdt;
    if (hostAcc < 0.5) return;
    hostAcc = 0;
    if (PL.checkDpr) PL.checkDpr();
    const h = sim.host;
    const pm = performance.memory;
    const conn = navigator.connection || {};
    Object.assign(h, {
      fps: PL.time.fps,
      frameMs: PL.time.frameMs,
      heapUsed: pm ? pm.usedJSHeapSize : null,
      heapTotal: pm ? pm.totalJSHeapSize : null,
      heapLimit: pm ? pm.jsHeapSizeLimit : null,
      cores: navigator.hardwareConcurrency || null,
      deviceMemory: navigator.deviceMemory || null,
      dpr: window.devicePixelRatio || 1,
      screenW: screen.width, screenH: screen.height, colorDepth: screen.colorDepth,
      viewportW: innerWidth, viewportH: innerHeight,
      tz: Intl.DateTimeFormat().resolvedOptions().timeZone,
      lang: navigator.language,
      platform: (navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || '',
      online: navigator.onLine,
      connType: conn.effectiveType || null, downlink: conn.downlink || null, rtt: conn.rtt != null ? conn.rtt : null,
      uptime: PL.uptime(),        // the one uptime clock (same as the header)
      pageUptime: PL.time.real,   // seconds this page has been animating
      gpu: gpuName,
      stage: stage.ready ? { w: stage.pw, h: stage.ph, dpr: stage.dpr, quality: stage.qualityName(), hdr: stage.hdr, samples: stage.samples } : null,
      errors: PL.errors.length,
    });
    sim.series.fps.push(PL.time.fps);
    sim.series.frameMs.push(PL.time.frameMs);
    if (pm) sim.series.heap.push(pm.usedJSHeapSize / 1048576);
  }
  function probeGpu() {
    try {
      const gl = stage.gl; if (!gl) return;
      const ext = gl.getExtension('WEBGL_debug_renderer_info');
      gpuName = ext ? gl.getParameter(ext.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER);
      gpuName = String(gpuName).replace(/^ANGLE \(|\)$/g, '').replace(/, (Unspecified Version|OpenGL.*)$/i, '');
    } catch (e) { gpuName = ''; }
    if (navigator.getBattery) navigator.getBattery().then((b) => { const upd = () => { sim.host.battery = { level: b.level, charging: b.charging }; }; upd(); b.addEventListener('levelchange', upd); b.addEventListener('chargingchange', upd); }).catch(() => {});
  }

  /* ---------------------------------------------------------------- stage scheduling */
  let stageVisible = true, lastInteract = -1e9, stAccD = 0, stAccR = 0;
  function bindStageWatch() {
    const wrap = $('stage-wrap'); if (!wrap) return;
    if (window.IntersectionObserver) new IntersectionObserver((es) => { for (const en of es) stageVisible = en.isIntersecting; }).observe(wrap);
    const poke = () => { lastInteract = performance.now(); };
    for (const ev of ['pointermove', 'pointerdown', 'wheel']) wrap.addEventListener(ev, poke, { passive: true });
    window.addEventListener('keydown', poke, true);
  }
  function camMoving() {
    const v = stage.cam && stage.cam.v; if (!v) return false;
    for (const k in v) if (Math.abs(v[k]) > 0.05) return true;
    return false;
  }
  function frameStage(dt, rdt) {
    stAccD += dt; stAccR += rdt;
    if (!stage.ready || typeof stage.frame !== 'function') return;
    if (!stageVisible) { stAccD = Math.min(stAccD, 0.25); stAccR = Math.min(stAccR, 0.25); return; }
    let minDt = 0;
    if (PL.time.paused && performance.now() - lastInteract > 1500 && !camMoving()) minDt = 1 / 12;
    else if (expanded || PL.ui.help) minDt = 1 / 30;
    if (stAccR < minDt - 0.002) return;
    const d = Math.min(stAccD, 0.25), r = Math.min(stAccR, 0.25);
    stAccD = 0; stAccR = 0;
    PL.safe('stage:frame', stage.frame, d, r);
  }

  /* ---------------------------------------------------------------- loop */
  let last = performance.now();
  let fpsAcc = 0, fpsN = 0, fpsT = 0;
  function loop(now) {
    requestAnimationFrame(loop);
    let rdt = (now - last) / 1000; last = now;
    if (!(rdt > 0)) rdt = 1 / 60;
    rdt = Math.min(rdt, 0.1);
    const T = PL.time;
    const dt = T.paused ? 0 : rdt * T.speed;
    T.rdt = rdt; T.dt = dt; T.t += dt; T.real += rdt; T.frame++;
    fpsAcc += rdt; fpsN++;
    if (fpsAcc >= 0.5) { T.fps = fpsN / fpsAcc; T.frameMs = fpsT / fpsN; fpsAcc = 0; fpsN = 0; fpsT = 0; }
    const t0 = performance.now();
    if (dt > 0) PL.safe('sim:update', sim.update, dt);
    frameStage(dt, rdt);
    cpuGovernor(rdt);
    framePanels(rdt);
    PL.safe('header:frame', frameHeader, rdt);
    PL.safe('host:telemetry', hostTelemetry, rdt);
    fpsT += performance.now() - t0;
  }

  /* ---------------------------------------------------------------- boot */
  function applyParamsEarly() {
    const solo = Q.get('solo');
    if (solo) { const keep = new Set(solo.split(',').map((s) => s.trim())); for (let i = PL.stageModules.length - 1; i >= 0; i--) if (!keep.has(PL.stageModules[i].name)) PL.stageModules.splice(i, 1); }
  }
  function applyParamsLate() {
    const step = (label, fn) => PL.safe('boot:param:' + label, fn);
    step('q', () => { const q = qInt('q', 0, 2); if (q != null && stage.ready) { stage.setQuality(q); stage.autoQuality = false; userQuality = true; } });
    step('shot', () => { const s = qInt('shot', -999, 999); if (s != null) { sim.setPhase(s); if (stage.ready && stage.snapToShot) stage.snapToShot(); } });
    step('manual', () => { if (Q.get('manual') === '1' && stage.ready) stage.setAutopilot(false); });
    step('pause', () => { if (Q.get('pause') === '1') actions.pause(true); });
    step('cinema', () => { if (Q.get('cinema') === '1') actions.cinema(true); });
    step('paper', () => { const p = paperParam(); if (p >= 0) PL.bus.emit('select', { paper: p, source: 'url' }); });
    step('expand', () => { const ex = Q.get('expand'); if (ex) PL.ui.expand(ex); });
  }

  /* fonts: boot waits (briefly) for the mono font so canvas text atlases use it. If it arrives
     after boot, emit 'fontsready' once so ring / network / any canvas atlas can rebuild. */
  const FONT_WEIGHTS = ['400', '500', '700', '800'];
  let fontPromise = null, fontsAtBoot = false;
  function loadFonts() {
    if (!document.fonts || !document.fonts.load) return Promise.resolve(false);
    if (!fontPromise) {
      fontPromise = Promise.all(FONT_WEIGHTS.map((w) => document.fonts.load(`${w} 10px "JetBrains Mono"`).catch(() => [])))
        .then((r) => r.some((faces) => faces && faces.length && faces.some((f) => f.status === 'loaded')));
    }
    return fontPromise;
  }
  function watchLateFonts() {
    if (fontsAtBoot || !fontPromise) return;
    fontPromise.then((ok) => {
      if (!ok) return; // no web font at all (offline): the fallback mono stays, nothing to rebuild
      PL.safe('boot:fontsready', () => { PL.readColors(); PL.bus.emit('fontsready', { late: true }); });
    });
  }

  function boot() {
    const T0 = performance.now();
    PL.bootTimes = {};
    PL.safe('boot:colors', PL.readColors);
    PL.safe('boot:solo', applyParamsEarly);
    const veil = PL.el('div', null, document.body, 'INITIALISING ARGUS');
    veil.id = 'veil';
    let started = false;
    const start = () => {
      if (started) return; started = true;
      PL.bootTimes.fonts = +(performance.now() - T0).toFixed(1);
      const warm = qInt('warm', 0, 600) || 0;
      const steps = [
        ['warmup', () => sim.warmup(16 + warm)],
        ['header', buildHeader],
        ['stage', () => { if (typeof stage.init === 'function') stage.init(); }],
        ['gpu', probeGpu],
        ['panels', initPanels],
        ['controls', bindControls],
        ['stagewatch', bindStageWatch],
        ['params', applyParamsLate],
        ['fontwatch', watchLateFonts],
      ];
      for (const [k, fn] of steps) {
        const t = performance.now();
        PL.safe('boot:' + k, fn);
        PL.bootTimes[k] = +(performance.now() - t).toFixed(1);
      }
      urlReady = true;
      last = performance.now();
      requestAnimationFrame(loop);
      setTimeout(() => veil.classList.add('gone'), 60);
      setTimeout(() => veil.remove(), 1000);
      PL.bootTimes.total = +(performance.now() - T0).toFixed(1);
      window.__PL_BOOTED = true;
    };
    // wait for the mono font at most ~1.5 s (a late font is handled by 'fontsready'); the hard
    // timeout guarantees the loop starts even if a font promise never settles
    loadFonts().then((ok) => { fontsAtBoot = !started && ok; start(); }, start);
    setTimeout(start, 1500);
  }
  PL.safe('boot:fontload', loadFonts); // start the font downloads now, while the DOM finishes parsing
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot); else boot();
})();
