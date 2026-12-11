/* =====================================================================
   ARGUS — stage overlay (DOM only, order 50; never draws GL)

   Draws into #overlay (world-anchored annotation layer) and #stage-hud
   (screen-anchored instrument readouts). Everything follows the live
   camera through stage.project / stage.unproject every frame.

   1. EQUATION CALLOUTS  ('annotate' {title, expr, paper, ttl})
      small #0c0c0c card, dim uppercase title, mono expression that types
      in char by char; a 1px SVG leader (diagonal + shoulder) runs from a
      ring-marker anchored in the radial streak field at the paper's
      CURRENT world angle (r 1.45..2.0, biased by that sector's spectrum).
      Cards keep a fixed screen offset from their anchor (so they ride the
      turntable), re-solve placement when they would overlap each other /
      the HUD / the stage edge / the ring band (a 5x3 sample grid; the
      network too outside BUILD), fade in/out over 250 ms, max 3 at once
      (2 below 900 px, 1 compact card below 560 px). A card the camera
      carries onto the band with nowhere better to go retires early.
      Anchor preference: a paper whose dispatch visibly plugged in during
      the last 1.5 s (fibers.js 'plug'), then the requested paper, then
      the hottest visible ones (CURRENT INDEX text is rewritten for a
      substitute); if nothing fits cleanly the request waits up to half
      its ttl. Landing beat: a head runs out from the plug point through
      the paper's band segment to the anchor (300 ms), then the leader
      draws and the card types in.
   2. HOVER + SELECT
      cursor over the ring rails/band or the streak field -> paper under
      the cursor (PL.sim.paperAtAngle). Projected 1px segment outline +
      a fading wedge in the streak field, tooltip card with the paper's
      full record. Click (no drag) selects: PL.stage.selected + bus
      'select' {paper}; click again / empty space / Esc clears. Listens
      to 'select' and 'hover' from panels. Emits 'hover' on change.
      Selection = lock-on outline, ruler needle through the streaks,
      label; when the selected paper is off-screen an edge pointer shows
      where it is.
   3. HUD  top-left shot + camera readout, top-right ring mini-map
      (64 heat ticks, dispatches in flight, callout anchors, camera
      footprint; click it to fly there), bottom-left legend with live
      per-role activity, bottom-right cursor polar coords + mode + hints.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  if (!PL) return;
  const { clamp, TAU } = PL;
  const W = PL.WORLD;
  const SEG = W.SEG;
  const NS = 'http://www.w3.org/2000/svg';
  const DEG = 180 / Math.PI;
  const MAX_CALLS = 3;
  const SHOULDER = 10;      // px, horizontal elbow of the leader into the card
  const TOL = 2.5e-3;       // residual tolerance (matches DATA.CODE `assert r < 2.5e-3`)

  /* ---------------------------------------------------------------- tiny DOM helpers (diffed writes only) */
  const svgEl = (tag, attrs, parent) => {
    const e = document.createElementNS(NS, tag);
    if (attrs) for (const k in attrs) e.setAttribute(k, attrs[k]);
    if (parent) parent.appendChild(e);
    return e;
  };
  const setT = (el, s) => { if (el._t !== s) { el._t = s; el.textContent = s; } };
  const setA = (el, k, v) => { const c = el._a || (el._a = {}); if (c[k] !== v) { c[k] = v; el.setAttribute(k, v); } };
  const setS = (el, k, v) => { const c = el._s || (el._s = {}); if (c[k] !== v) { c[k] = v; el.style[k] = v; } };
  const setC = (el, cls, on) => { const c = el._c || (el._c = {}); if (c[cls] !== on) { c[cls] = on; el.classList.toggle(cls, on); } };
  const f = (v, d) => v.toFixed(d);
  const degOf = (a) => ((a * DEG) % 360 + 360) % 360;
  const deg3 = (a) => PL.padR(PL.pad(f(degOf(a), 1), 5), 5);
  const hash = (i, s) => PL.fract(Math.sin(i * 127.1 + s * 311.7) * 43758.5453);
  const moveTo = (v, t, step) => (v < t ? Math.min(t, v + step) : Math.max(t, v - step));
  const P2 = (x, y) => f(x, 1) + ' ' + f(y, 1);

  /* ---------------------------------------------------------------- CSS */
  const CSS = `
#overlay, #stage-hud { font-family: var(--font); contain: layout paint style; }
#overlay .ov-svg { position: absolute; left: 0; top: 0; overflow: visible; }
#overlay .ov-svg .ld { fill: none; stroke: rgba(232,232,232,.58); stroke-width: 1; }
#overlay .ov-svg .an { fill: #060606; stroke: rgba(242,242,242,.92); stroke-width: 1; }
#overlay .ov-svg .dt { fill: #f6f6f6; }
#overlay .ov-svg .pu { fill: none; stroke: #f2f2f2; stroke-width: 1; }
#overlay .ov-svg .tk { fill: #e8e8e8; }
#overlay .ov-svg .sg-h { fill: rgba(255,255,255,.035); stroke: rgba(236,236,236,.62); stroke-width: 1; stroke-dasharray: 2 2; }
#overlay .ov-svg .sg-x { fill: none; stroke: rgba(236,236,236,.38); stroke-width: 1; stroke-dasharray: 1 3; }
#overlay .ov-svg .sg-s { fill: rgba(255,255,255,.05); stroke: #f4f4f4; stroke-width: 1; }
#overlay .ov-svg .sg-c { fill: none; stroke: #f4f4f4; stroke-width: 1.4; }
#overlay .ov-svg .nd { fill: none; stroke: rgba(240,240,240,.62); stroke-width: 1; }
#overlay .ov-svg .ndt { fill: none; stroke: rgba(240,240,240,.8); stroke-width: 1; }
#overlay .ov-svg .ep { fill: #f2f2f2; }
#overlay .ov-call {
  position: absolute; left: 0; top: 0; display: none;
  background: rgba(12,12,12,.94); border: 1px solid #333;
  padding: 6px 9px 6px; white-space: nowrap; opacity: 0;
  will-change: transform, opacity; color: #f0f0f0;
}
#overlay .ov-call::before {
  content: ""; position: absolute; top: -1px; left: -1px; width: 5px; height: 5px;
  border-top: 1px solid #8a8a8a; border-left: 1px solid #8a8a8a;
}
#overlay .ov-call .h { display: flex; justify-content: space-between; gap: 12px; height: 10px; line-height: 10px;
  font-size: 7.5px; letter-spacing: .1em; text-transform: uppercase; color: #8e8e8e; }
#overlay .ov-call .h .id { color: #4f4f4f; letter-spacing: .06em; }
#overlay .ov-call .e { margin-top: 5px; height: 15px; line-height: 15px; font-size: 11.5px; font-weight: 500; letter-spacing: .01em; color: #f3f3f3; }
#overlay .ov-call .e .k { display: inline-block; width: 6px; height: 11px; margin-left: 1px; vertical-align: -1px; background: #ececec; visibility: hidden; }
#overlay .ov-call .f { display: flex; justify-content: space-between; gap: 12px; margin-top: 3px; height: 9px; line-height: 9px; font-size: 7px; letter-spacing: .07em; color: #4c4c4c; opacity: 0; transition: opacity .3s; }
#overlay .ov-call .f.on { opacity: 1; }
#overlay .ov-call .f .fm { overflow: hidden; text-overflow: ellipsis; }
#overlay .ov-call .f .fv { flex: none; color: #a0a0a0; }
#overlay .ov-call .f .fv.g { color: var(--green); }
#overlay .ov-call .f .fv.p { color: var(--pink); }
#overlay .ov-call .f .fv.a { color: var(--amber); }
#overlay .ov-call .f .fv.l { color: var(--lav); }
#overlay .ov-call .bar { position: absolute; left: -1px; right: -1px; bottom: -1px; height: 1px; background: #8a8a8a; transform-origin: 0 0; }
#overlay .ov-call.sel { border-color: #6a6a6a; }
#overlay .ov-call.sel .h .id, #overlay .ov-call.hov .h .id { color: #d8d8d8; }
#overlay.compact .ov-call { padding: 5px 7px 5px; }
#overlay.compact .ov-call .h { gap: 8px; }
#overlay.compact .ov-call .e { margin-top: 4px; height: 13px; line-height: 13px; font-size: 10px; }
#overlay.compact .ov-call .e .k { width: 5px; height: 9px; }
#overlay.compact .ov-call .f { display: none; }
#overlay .ov-svg .tr { fill: none; stroke: rgba(236,236,236,.42); stroke-width: 1; stroke-dasharray: 1 2; }
#overlay .ov-svg .cm { fill: none; stroke: #f8f8f8; stroke-width: 1.4; stroke-linecap: round; }
#overlay .ov-svg .cmu { fill: none; stroke: rgba(3,3,3,.82); stroke-width: 4.5; stroke-linecap: square; }
#overlay .ov-sl {
  position: absolute; left: 0; top: 0; display: none; white-space: nowrap;
  padding: 2px 5px 2px; background: rgba(10,10,10,.92); border: 1px solid #4a4a4a;
  font-size: 8px; line-height: 11px; letter-spacing: .08em; color: #f2f2f2; will-change: transform, opacity;
}
#overlay .ov-sl b { font-weight: 700; }
#overlay .ov-sl span { color: #8a8a8a; }

#stage-hud { color: #6c6c6c; font-size: 8px; line-height: 12px; letter-spacing: .06em; }
#stage-hud .hb { text-shadow: 0 0 1px #000, 0 0 3px #000, 0 0 6px rgba(0,0,0,.9), 0 0 12px rgba(0,0,0,.7); }
#stage-hud .hb { position: absolute; white-space: nowrap; }
/* scrim: a feathered near-black plate under each HUD corner so readouts never print onto band text */
#stage-hud .hb::before { content: ""; position: absolute; inset: -9px -24px -9px -10px; z-index: -1; pointer-events: none;
  background: rgba(5,5,5,.8);
  -webkit-mask-image: linear-gradient(90deg, transparent 0, #000 12px, #000 calc(100% - 22px), transparent 100%), linear-gradient(180deg, transparent 0, #000 8px, #000 calc(100% - 8px), transparent 100%);
  -webkit-mask-composite: source-in; mask-composite: intersect; }
#stage-hud .tr::before, #stage-hud .br::before { inset: -9px -10px -9px -24px;
  -webkit-mask-image: linear-gradient(270deg, transparent 0, #000 12px, #000 calc(100% - 22px), transparent 100%), linear-gradient(180deg, transparent 0, #000 8px, #000 calc(100% - 8px), transparent 100%); }
#stage-hud .tr::before { background: rgba(5,5,5,.62); }
#stage-hud.auto .tl .ln .k { color: #454545; }
#stage-hud.auto .tl .ln .v { color: var(--faint, #4c4c4c); }
#stage-hud .k { color: #707070; letter-spacing: .1em; font-size: 7.5px; margin-right: 4px; }
#stage-hud .v { color: #b2b2b2; margin-right: 10px; }
#stage-hud .ln { height: 12px; }
#stage-hud .tl { left: 10px; top: 9px; }
#stage-hud .tl .shot { height: 12px; color: #dedede; font-weight: 700; font-size: 8.5px; letter-spacing: .12em; }
#stage-hud .tl .shot .sub { color: #555; font-weight: 400; margin-left: 8px; letter-spacing: .1em; }
#stage-hud .tl .pg { position: relative; width: 150px; height: 1px; margin: 3px 0 4px; background: #252525; }
#stage-hud .tl .pg i { position: absolute; left: 0; top: 0; width: 100%; height: 1px; background: #c8c8c8; transform-origin: 0 0; transform: scaleX(0); }
#stage-hud .tl .pg u { position: absolute; top: -2px; width: 1px; height: 5px; background: #3a3a3a; }
#stage-hud .tr { right: 10px; top: 8px; text-align: right; }
#stage-hud .tr svg { display: block; margin-left: auto; overflow: hidden; }
#stage-hud .tr .cap { margin-top: 3px; font-size: 7px; letter-spacing: .1em; color: #6a6a6a; }
#stage-hud .tr .cap b { color: #8a8a8a; font-weight: 400; }
#stage-hud .bl { left: 10px; bottom: 8px; }
#stage-hud .bl .it { margin-right: 11px; }
#stage-hud .bl .chip { display: inline-block; width: 6px; height: 6px; margin-right: 5px; vertical-align: 0; }
#stage-hud .bl .k { margin-right: 3px; }
#stage-hud .bl .v { margin-right: 0; color: #9a9a9a; }
#stage-hud .bl .v.on { color: #e6e6e6; }
#stage-hud .bl svg { display: inline-block; vertical-align: -1px; margin-right: 5px; }
#stage-hud .bl .lg { color: #6a6a6a; text-transform: uppercase; font-size: 7.5px; letter-spacing: .1em; margin-right: 12px; }
#stage-hud .br { right: 10px; bottom: 8px; text-align: right; }
#stage-hud .br .zn { color: #8a8a8a; }
#stage-hud .br .zn.p { color: #ececec; }
#stage-hud .tag { display: inline-block; height: 11px; padding: 0 4px; margin-right: 8px; border: 1px solid #3a3a3a; color: #9a9a9a; line-height: 10px; font-size: 7.5px; letter-spacing: .12em; vertical-align: 0; }
#stage-hud .tag.on { background: #d2d2d2; border-color: #d2d2d2; color: #0a0a0a; font-weight: 700; }
#stage-hud .hint { color: #5e5e5e; letter-spacing: .08em; }
#stage-hud.narrow .hint, #stage-hud.narrow .tl .l3 { display: none; }
#stage-hud.compact .tl .l2, #stage-hud.compact .tl .shot .sub { display: none; }
#stage-hud.tiny .bl .r2, #stage-hud.tiny .tl .l2, #stage-hud.tiny .br .ln1 { display: none; }
#stage-hud.tiny .tr { transform: scale(.82); transform-origin: 100% 0; }
#stage-hud .ov-edge { position: absolute; left: 0; top: 0; display: none; font-size: 7.5px; letter-spacing: .1em; color: #e8e8e8;
  padding: 1px 4px; background: rgba(10,10,10,.9); border: 1px solid #3c3c3c; white-space: nowrap; will-change: transform; }
#stage-hud .ov-edge i { font-style: normal; color: #777; }

#stage-hud .ov-tip {
  position: absolute; left: 0; top: 0; width: 252px; display: none; opacity: 0;
  padding: 8px 10px 7px; background: rgba(8,8,8,.95); border: 1px solid #363636;
  color: #bdbdbd; font-size: 8.5px; line-height: 12px; letter-spacing: .02em; white-space: nowrap;
  will-change: transform, opacity;
}
#stage-hud .ov-tip::before { content: ""; position: absolute; top: -1px; left: -1px; width: 6px; height: 6px; border-top: 1px solid #9a9a9a; border-left: 1px solid #9a9a9a; }
#stage-hud .ov-tip .hd { display: flex; justify-content: space-between; align-items: baseline; height: 14px; }
#stage-hud .ov-tip .pid { font-size: 11px; font-weight: 700; color: #f6f6f6; letter-spacing: .04em; }
#stage-hud .ov-tip .pid em { font-style: normal; font-weight: 400; color: #6a6a6a; font-size: 7.5px; letter-spacing: .1em; margin-left: 6px; }
#stage-hud .ov-tip .sg { color: #5c5c5c; font-size: 7.5px; letter-spacing: .08em; }
#stage-hud .ov-tip .tt { margin-top: 3px; color: #e6e6e6; font-size: 9px; overflow: hidden; text-overflow: ellipsis; }
#stage-hud .ov-tip .src { color: #686868; font-size: 7.5px; letter-spacing: .06em; overflow: hidden; text-overflow: ellipsis; }
#stage-hud .ov-tip .hr { height: 1px; background: #242424; margin: 6px 0 5px; }
#stage-hud .ov-tip .row { display: flex; height: 12px; }
#stage-hud .ov-tip .row > .rk { flex: none; width: 58px; color: #575757; font-size: 7.5px; letter-spacing: .1em; }
#stage-hud .ov-tip .row > .rv { flex: 1 1 auto; min-width: 0; overflow: hidden; text-overflow: ellipsis; color: #c4c4c4; }
#stage-hud .ov-tip .pips { display: inline-block; margin-right: 6px; }
#stage-hud .ov-tip .pips i { display: inline-block; width: 8px; height: 5px; margin-right: 2px; background: #262626; vertical-align: 0; }
#stage-hud .ov-tip .pips i.on { background: #bdbdbd; }
#stage-hud .ov-tip .pips i.now { background: #f4f4f4; }
#stage-hud .ov-tip .pips i.ok { background: var(--green); }
#stage-hud .ov-tip .pips i.rv { background: var(--pink); }
#stage-hud .ov-tip .chip { display: inline-block; width: 6px; height: 6px; margin-right: 5px; vertical-align: 0; }
#stage-hud .ov-tip .meter { display: inline-block; position: relative; width: 70px; height: 3px; margin-right: 7px; background: #232323; vertical-align: 1px; }
#stage-hud .ov-tip .meter b { position: absolute; left: 0; top: 0; bottom: 0; width: 100%; background: #cfcfcf; transform-origin: 0 0; }
#stage-hud .ov-tip .rv.g { color: var(--green); }
#stage-hud .ov-tip .rv.p { color: var(--pink); }
#stage-hud .ov-tip .rv.a { color: var(--amber); }
#stage-hud .ov-tip .rv.d { color: #626262; }
#stage-hud .ov-tip .rv.w { color: #f2f2f2; }
#stage-hud .ov-tip .ft { margin-top: 5px; height: 10px; line-height: 10px; color: #4c4c4c; font-size: 7.5px; letter-spacing: .07em; overflow: hidden; text-overflow: ellipsis; }
#stage-wrap.ov-hot:not(.dragging) { cursor: crosshair; }
`;

  /* ---------------------------------------------------------------- module state */
  let stage = null, sim = null, wrap = null, ov = null, hud = null;
  let svg = null, gSeg = null, gCalls = null, gradH = null, gradS = null;
  let ovW = 1, ovH = 1, kx = 1, ky = 1, dprSnap = 1;
  let keepout = [];
  let measureDirty = true, measureAcc = 0;
  let measureCtx = null;
  // card height / leader row centre, measured once per card style (full, compact phone cards)
  const CARD = { full: { h: 58, y: 28, ok: false }, compact: { h: 44, y: 26, ok: false } };
  let compact = false;
  const cardM = () => (compact ? CARD.compact : CARD.full);
  let CALL_H = 58, CONN_Y = 28;     // current style's values (kept in sync with cardM())

  const calls = [];       // live callouts
  const pool = [];        // recycled callout DOM nodes
  const pending = [];     // annotate requests waiting for a visible anchor
  let serial = 0;
  let pendAcc = 0;

  const S = {
    hover: -1, extHover: -1, zone: 'VOID', world: null,
    down: null, dragging: false, overMap: false,
    clickPrev: null, selT: -9, lastSel: -1,
    tipPaper: -1, tipAlpha: 0, tipAcc: 0, tipW: 244, tipH: 200, tipDirty: true,
  };
  const dispatches = [];  // for the mini-map
  const landFlash = new Float32Array(SEG);
  const landRT = new Float64Array(SEG).fill(-1e9);   // real time of the latest landing per paper
  const LAND_WIN = 1.5;   // s: a landing this recent makes its paper the preferred callout anchor

  /* ================================================================ geometry helpers */
  /** world (z=0) -> overlay px (+ behind flag) */
  function proj(x, y) {
    const P = stage.project(x, y, 0);
    P.x *= kx; P.y *= ky;
    return P;
  }
  const inView = (P, m) => !P.behind && P.x > m && P.x < ovW - m && P.y > m && P.y < ovH - m;
  const overlapArea = (a, b, pad) => {
    pad = pad || 0;
    const w = Math.min(a.x + a.w, b.x + b.w + pad) - Math.max(a.x, b.x - pad);
    const h = Math.min(a.y + a.h, b.y + b.h + pad) - Math.max(a.y, b.y - pad);
    return w > 0 && h > 0 ? w * h : 0;
  };
  const inRect = (x, y, r, pad) => x > r.x - pad && x < r.x + r.w + pad && y > r.y - pad && y < r.y + r.h + pad;

  /** projected outline of paper i's sector between radii r0..r1, optionally scaled about its centroid */
  function sectorPath(i, r0, r1, n, sc) {
    const a0 = sim.ringRot + (i / SEG) * TAU, a1 = a0 + TAU / SEG;
    const xs = [], ys = [];
    for (let k = 0; k <= n; k++) { const a = a0 + (a1 - a0) * (k / n); const P = proj(Math.cos(a) * r0, Math.sin(a) * r0); if (P.behind) return ''; xs.push(P.x); ys.push(P.y); }
    for (let k = n; k >= 0; k--) { const a = a0 + (a1 - a0) * (k / n); const P = proj(Math.cos(a) * r1, Math.sin(a) * r1); if (P.behind) return ''; xs.push(P.x); ys.push(P.y); }
    if (sc && sc !== 1) {
      let cx = 0, cy = 0; for (let k = 0; k < xs.length; k++) { cx += xs[k]; cy += ys[k]; }
      cx /= xs.length; cy /= ys.length;
      for (let k = 0; k < xs.length; k++) { xs[k] = cx + (xs[k] - cx) * sc; ys[k] = cy + (ys[k] - cy) * sc; }
    }
    let d = 'M' + P2(xs[0], ys[0]);
    for (let k = 1; k < xs.length; k++) d += 'L' + P2(xs[k], ys[k]);
    return d + 'Z';
  }
  /** corner brackets of a sector (4 small L's) for the selection lock-on */
  function sectorCorners(i, r0, r1, sc) {
    const a0 = sim.ringRot + (i / SEG) * TAU, a1 = a0 + TAU / SEG;
    const C = [[a0, r0], [a1, r0], [a1, r1], [a0, r1]].map(([a, r]) => proj(Math.cos(a) * r, Math.sin(a) * r));
    if (C.some((P) => P.behind)) return '';
    let cx = 0, cy = 0; for (const P of C) { cx += P.x; cy += P.y; } cx /= 4; cy /= 4;
    const pts = C.map((P) => [cx + (P.x - cx) * sc, cy + (P.y - cy) * sc]);
    let d = '';
    for (let k = 0; k < 4; k++) {
      const p = pts[k], a = pts[(k + 1) % 4], b = pts[(k + 3) % 4];
      const la = Math.hypot(a[0] - p[0], a[1] - p[1]) || 1, lb = Math.hypot(b[0] - p[0], b[1] - p[1]) || 1;
      const ta = Math.min(7, la * 0.3) / la, tb = Math.min(7, lb * 0.3) / lb;
      d += 'M' + P2(p[0] + (a[0] - p[0]) * ta, p[1] + (a[1] - p[1]) * ta) + 'L' + P2(p[0], p[1]) + 'L' + P2(p[0] + (b[0] - p[0]) * tb, p[1] + (b[1] - p[1]) * tb);
    }
    return d;
  }

  /* ================================================================ measurement */
  /** layout reads happen only here, and only after a ResizeObserver flagged a change
      (stage resize, or a HUD corner block changing size) — never per frame */
  function measure() {
    measureDirty = false;
    ovW = ov.clientWidth || stage.w; ovH = ov.clientHeight || stage.h;
    kx = ovW / (stage.w || 1); ky = ovH / (stage.h || 1);
    dprSnap = Math.max(1, Math.min(3, window.devicePixelRatio || 1));
    setA(svg, 'width', String(ovW)); setA(svg, 'height', String(ovH));
    setC(hud, 'narrow', ovW < 640);
    setC(hud, 'compact', ovW < 560);
    setC(hud, 'tiny', ovW < 430 || ovH < 300);
    compact = ovW < 560;
    setC(ov, 'compact', compact);
    CALL_H = cardM().h; CONN_Y = cardM().y;
    keepout = [];
    for (const el of [H.tl, H.tr, H.bl, H.br]) {
      if (!el || !el.offsetWidth) continue;
      keepout.push({ x: el.offsetLeft - 6, y: el.offsetTop - 6, w: el.offsetWidth + 12, h: el.offsetHeight + 12 });
    }
    S.tipDirty = true;
  }
  const snap = (v) => Math.round(v * dprSnap) / dprSnap;
  const tr = (x, y) => `translate3d(${snap(x)}px,${snap(y)}px,0)`;

  function textW(str, size, weight, spacingEm) {
    if (!measureCtx) measureCtx = document.createElement('canvas').getContext('2d');
    measureCtx.font = `${weight} ${size}px ${PL.FONT || 'monospace'}`;
    return measureCtx.measureText(str).width + (spacingEm ? str.length * size * spacingEm : 0);
  }

  /* ================================================================ callouts */
  function makeCallNode() {
    const box = PL.el('div', 'ov-call', ov);
    const h = PL.el('div', 'h', box);
    const t = PL.el('span', 't', h);
    const id = PL.el('span', 'id', h);
    const e = PL.el('div', 'e', box);
    const x = PL.el('span', 'x', e);
    const k = PL.el('i', 'k', e);
    const fo = PL.el('div', 'f', box);
    const fm = PL.el('span', 'fm', fo);
    const fv = PL.el('span', 'fv', fo);
    const bar = PL.el('i', 'bar', box);
    const g = svgEl('g', { class: 'ov-cl' }, gCalls);
    const trace = svgEl('path', { class: 'tr', d: '' }, g);
    const cometU = svgEl('path', { class: 'cmu', d: '' }, g);
    const comet = svgEl('path', { class: 'cm', d: '' }, g);
    const lead = svgEl('path', { class: 'ld', d: '' }, g);
    const pulse = svgEl('circle', { class: 'pu', r: '0', cx: '0', cy: '0' }, g);
    const ring = svgEl('circle', { class: 'an', r: '2.7', cx: '0', cy: '0' }, g);
    const dot = svgEl('circle', { class: 'dt', r: '0.9', cx: '0', cy: '0' }, g);
    const tick = svgEl('rect', { class: 'tk', width: '2', height: '3', x: '0', y: '0' }, g);
    return { box, t, id, x, k, fo, fm, fv, bar, g, trace, comet, cometU, lead, pulse, ring, dot, tick };
  }
  function releaseCall(c) {
    const n = c.n;
    setS(n.box, 'display', 'none');
    setA(n.g, 'visibility', 'hidden');
    pool.push(n);
  }

  /** a live, data-derived evaluation of the callout's equation for that paper: [text, colorClass] */
  function evalLine(title, p) {
    const h = hash(p.i, 7), t = sim.t, n = PL.noise1(t * 0.7, p.i + 40);
    switch (title) {
      case 'MASS CONSERVATION': { const v = Math.pow(10, -7.2 + 1.6 * h) * (1 + 0.25 * n); return [`Δm/m ${v.toExponential(1)}`, v < 1e-6 ? 'g' : 'a']; }
      case 'REFERENCE RESIDUAL': return [`r ${p.residual.toExponential(2)} ${p.residual < TOL ? 'PASS' : '> TOL'}`, p.residual < TOL ? 'g' : 'p'];
      case 'STABILITY CHECK': { const c = clamp(0.28 + 0.62 * h + 0.06 * n, 0.05, 1.2); return [`CFL ${c.toFixed(2)} ≤ 1.0`, c < 0.9 ? 'g' : 'a']; }
      case 'INCOMPRESSIBILITY': { const v = Math.pow(10, -6.6 + 2 * h) * (1 + 0.2 * n); return [`max|∇·u| ${v.toExponential(1)}`, v < 1e-5 ? 'g' : 'a']; }
      case 'MOMENTUM': return [`Re ${PL.si(200 + 9800 * h, 1)} · ν ${(1e-3 * (0.5 + h)).toExponential(1)}`, ''];
      case 'PRESSURE PROJECTION': return [`PCG ${18 + Math.round(40 * h + 3 * n)} it · tol 1e-6`, ''];
      case 'SEMI-LAGRANGIAN': return [`Δt 1/${[120, 240, 480][Math.floor(h * 2.999)]} · cubic`, ''];
      case 'KINETIC ENERGY': { const e = 0.4 + 0.2 * h + 0.012 * n; return [`E ${e.toFixed(4)} · drift ${(n * 0.3).toFixed(2)}%`, Math.abs(n) < 0.6 ? '' : 'a']; }
      case 'VORTICITY': return [`|ω|max ${(20 + 40 * h + 3 * n).toFixed(1)} s⁻¹`, ''];
      case 'ATTENTION': { const F = sim.attn.focus || { l: 0, h: 0 }; return [`L${PL.pad(F.l + 1)}·H${PL.pad(F.h + 1)} ${(sim.attn.v[F.l * 12 + F.h] || 0).toFixed(2)}`, 'l']; }
      case 'OBJECTIVE': return [`L ${sim.train.loss.toFixed(3)} · val ${sim.train.valLoss.toFixed(3)}`, 'l'];
      case 'UPDATE RULE': return [`η ${sim.train.lr.toExponential(2)} · ‖∇‖ ${sim.train.gradNorm.toFixed(2)}`, 'l'];
      case 'CONVERGENCE ORDER': { const o = 1.86 + 0.22 * h; return [`p ${o.toFixed(2)} · exp. 2`, Math.abs(o - 2) < 0.12 ? 'g' : 'a']; }
      case 'CURRENT INDEX': { const m = sim.methods[p.method]; const ok = m.state === 'match'; return [`${ok ? 'MATCH' : 'REVIEW'} ${Math.round(m.cells[p.scene % 14] * 100)}%`, ok ? 'g' : 'p']; }
      default: return [`heat ${sim.heat[p.i].toFixed(2)}`, ''];
    }
  }

  /** preferred anchor radius for paper i: farther out where that sector's streaks are long */
  function prefRadius(i) {
    const b = (i * 4 + 2) & 255;
    const sp = clamp(sim.spectrum[b] || sim.profile[b] || 0.5, 0, 1);
    return clamp(1.55 + 0.4 * sp * (0.55 + 0.45 * hash(i, 3)), 1.55, 1.95);
  }

  /** score a candidate card rect (lower is better) */
  function scoreRect(R, self) {
    let s = 0;
    const m = 6;
    const ox = Math.max(0, m - R.x) + Math.max(0, R.x + R.w - (ovW - m));
    const oy = Math.max(0, m - R.y) + Math.max(0, R.y + R.h - (ovH - m));
    s += (ox * R.h + oy * R.w) * 4;
    for (const k of keepout) s += overlapArea(R, k, 0) * 3;
    for (const c of calls) {
      if (c === self || c.dying || !c.rect) continue;
      s += overlapArea(R, c.rect, 8) * 6;
      if (inRect(c.ax, c.ay, R, 6)) s += 900;                  // never cover another anchor
    }
    if (S.selPt && inRect(S.selPt.x, S.selPt.y, R, 8)) s += 700; // keep the selection label clear
    if (S.selBand && inRect(S.selBand.x, S.selBand.y, R, 14)) s += 700; // ...and the selected sector
    return s;
  }
  /** keep cards over the streak field: the ring band + rails are the subject (a card there hides
      the data it annotates), and outside BUILD the network is too. A 5 x 3 grid over the card is
      sampled (corners alone miss a band crossing the card diagonally): each sample on the band costs
      BAND_HIT, so a corner grazing the rail is a nudge and a card lying across the band is ruled out. */
  const BAND_HIT = 150, NET_HIT = 40;
  const SAMP = [];
  for (const v of [0.06, 0.5, 0.94]) for (const u of [0.03, 0.27, 0.5, 0.73, 0.97]) SAMP.push([u, v]);
  function bandPenalty(R) {
    let s = 0;
    const rb0 = W.R_IN - 0.03, rb1 = W.R_OUT + 0.045, netOk = sim.phase === 2;
    for (const [u, v] of SAMP) {
      const w = stage.unproject((R.x + R.w * u) / kx, (R.y + R.h * v) / ky);
      if (!w) continue;
      const r = Math.hypot(w[0], w[1]);
      if (r > rb0 && r < rb1) s += BAND_HIT;
      else if (r <= rb0 && !netOk) s += NET_HIT;
    }
    return s;
  }
  // [angle off the screen-radial direction (deg), leader length factor]; the long radial ones guarantee
  // a candidate out in the open field even when the near ring of candidates all touch the band
  const CAND = [[-36, 1], [36, 1], [-58, 1], [58, 1], [-20, 1.35], [20, 1.35], [-36, 1.6], [36, 1.6], [-80, 0.95], [80, 0.95], [-120, 1.1], [120, 1.1], [-160, 1], [160, 1], [180, 1.3], [0, 1.9],
    [0, 2.3], [-16, 2.2], [16, 2.2], [-30, 2.5], [30, 2.5], [0, 2.6]];
  // screen-vertical placements (card straddles the anchor's x, leader enters its top / bottom edge):
  // the only fit when the free field is a strip narrower than leader + card (BUILD, REVIEW, phones)
  const VCAND = [];
  for (const [vy, L] of [[-1, 40], [1, 40], [-1, 66], [1, 66]]) for (const fx of [0.18, 0.5, 0.82]) VCAND.push([vy, L, fx]);
  /** best card placement around anchor (ax, ay) with screen-radial direction (dx, dy):
      {score, ox, oy, clean (overlaps / edges / keepout), band (band + network penalty)} */
  function place(ax, ay, dx, dy, bw, bh, self) {
    let best = null;
    const consider = (R, pref) => {
      const clean = scoreRect(R, self);
      const s = clean + pref;
      if (best && s >= best.score) return;
      const band = bandPenalty(R);                                           // (lazy: only for contenders)
      if (!best || s + band < best.score) best = { score: s + band, ox: R.x - ax, oy: R.y - ay, clean, band };
    };
    const k = compact ? 0.72 : 1;
    for (const [degA, lf] of CAND) {
      const a = degA / DEG, ca = Math.cos(a), sa = Math.sin(a);
      const vx = dx * ca - dy * sa, vy = dx * sa + dy * ca;
      const L = 74 * lf * k;
      const cx = ax + vx * L, cy = ay + vy * L;
      const right = cx >= ax;
      consider({ x: right ? cx + SHOULDER : cx - SHOULDER - bw, y: cy - CONN_Y, w: bw, h: bh },
        Math.abs(degA) * 0.35 + L * 0.25 + (cy > ay ? 14 : 0));                // prefer up-and-out like the reference
    }
    for (const [vy, L0, fx] of VCAND) {
      const L = L0 * k;
      consider({ x: ax - bw * fx, y: vy < 0 ? ay - L - SHOULDER - bh : ay + L + SHOULDER, w: bw, h: bh },
        34 + L * 0.25 + Math.abs(fx - 0.5) * 12 + (vy > 0 ? 14 : 0));
    }
    return best;
  }

  /** true while fibers.js is running (it then owns the landing beat via 'plug') */
  function fibersLive() {
    if (!PL.fibers) return false;
    for (const m of stage.modules) if (m.name === 'fibers') return !!m.ok;
    return false;
  }
  /** papers that received work on screen in the last LAND_WIN s, most recent first */
  function recentLanders(real) {
    const out = [];
    for (let i = 0; i < SEG; i++) if (real - landRT[i] < LAND_WIN) out.push(i);
    return out.sort((a, b) => landRT[b] - landRT[a]);
  }
  /** where to anchor a request: {i, r, ax, ay, dx, dy, pl} or null */
  function chooseAnchor(p0, bw, bh, real) {
    const used = new Set();
    for (const c of calls) if (!c.dying) for (let k = -2; k <= 2; k++) used.add((c.paper + k + SEG) % SEG);
    // cause -> effect: a paper that just received a dispatch (visibly) is the best anchor, then the
    // requested paper, then the hottest ones
    const order = recentLanders(real);
    if (!order.includes(p0)) order.push(p0);
    const byHeat = [];
    for (let i = 0; i < SEG; i++) if (!order.includes(i)) byHeat.push(i);
    byHeat.sort((a, b) => sim.heat[b] - sim.heat[a]);
    order.push(...byHeat);
    // fallback (no perfectly clean spot): small overlaps, at most one sample on the band (a corner
    // grazing the outer rail); phones accept nothing on the band at all. Otherwise the request waits.
    const maxClean = compact ? 200 : 1500, maxBand = compact ? 0 : BAND_HIT;
    // pass 1 keeps anchors well inside the frame (they survive camera drift longer), pass 2 accepts the edges
    const mx = Math.min(110, ovW * 0.14), my = Math.min(80, ovH * 0.13);
    let tries = 0, fallback = null;
    for (let pass = 0; pass < 2; pass++)
    for (const i of order) {
      if (used.has(i)) continue;
      const r0 = prefRadius(i);
      let tried = 0;
      for (const r of [r0, Math.max(1.45, r0 - 0.24), r0 + 0.12, 1.45]) {   // always out in the streak field
        const a = sim.paperAngle(i);
        const P = proj(Math.cos(a) * r, Math.sin(a) * r);
        if (!inView(P, 26)) continue;
        if (pass === 0 && (P.x < mx || P.x > ovW - mx || P.y < my || P.y > ovH - my)) continue;
        if (keepout.some((k) => inRect(P.x, P.y, k, 6))) continue;
        if (calls.some((c) => !c.dying && c.rect && inRect(P.x, P.y, c.rect, 10))) continue;
        const Q = proj(Math.cos(a) * (r + 0.25), Math.sin(a) * (r + 0.25));
        let dx = Q.x - P.x, dy = Q.y - P.y; const dl = Math.hypot(dx, dy) || 1; dx /= dl; dy /= dl;
        const pl = place(P.x, P.y, dx, dy, bw, bh, null);
        const cand = { i, r, ax: P.x, ay: P.y, dx, dy, pl };
        if (pl.clean < 200 && pl.band === 0) return cand;
        const ok = pl.clean < maxClean && pl.band <= maxBand;
        if (ok && (!fallback || pl.clean + pl.band < fallback.pl.clean + fallback.pl.band)) fallback = cand;
        if (++tries >= 32) return fallback;                                     // bounded work per request
        if (++tried >= 2) break;                                                // two radii per paper, then the next one
      }
    }
    return fallback;
  }

  function spawn(req) {
    const title = String(req.title || '').toUpperCase();
    const real = PL.time.real;
    // card width from the final expression (measured once, no layout); phones get a compact card
    const probeExpr = String(req.expr || '');
    const ew = textW(probeExpr, compact ? 10 : 11.5, 500, 0.01) + 8;
    const tw = textW(title, 7.5, 400, 0.1) + (compact ? 8 : 12) + textW(compact ? 'P00' : 'P00 · θ 000.0°', 7.5, 400, 0.06);
    const pp = sim.papers[req.paper] || sim.papers[0];
    const fw = compact ? 0 : textW(`${sim.methods[pp.method].id} ${sim.methods[pp.method].name}`, 7, 400, 0.07) + 12 + textW(evalLine(title, pp)[0], 7, 400, 0.07) + 10;
    const bw = compact ? Math.round(clamp(Math.max(ew, tw) + 16, 140, Math.min(220, ovW - 24))) : Math.round(clamp(Math.max(ew, tw, fw) + 20, 174, 272));
    const pick = chooseAnchor(req.paper, bw, CALL_H, real);
    if (!pick) return false;
    const p = sim.papers[pick.i];
    let expr = probeExpr;
    if (pick.i !== req.paper && req.title === 'CURRENT INDEX') expr = `${sim.methods[p.method].id} · scene ${PL.pad(p.scene + 1)} / 28`;
    // make room: retire the oldest beyond the cap (1 card on phones, 2 on small stages)
    const live = calls.filter((c) => !c.dying);
    const cap = ovW < 560 ? 1 : ovW < 900 ? 2 : MAX_CALLS;
    if (live.length >= cap) { live.sort((a, b) => a.born - b.born); for (let k = 0; k <= live.length - cap; k++) live[k].dying = true; }
    const n = pool.pop() || makeCallNode();
    serial++;
    // anchored on a paper that just received work: a tracer runs out from its rail first (the landing
    // -> callout beat), then the leader draws and the card types in
    const landed = real - landRT[pick.i] < LAND_WIN;
    const c = {
      n, paper: pick.i, r: pick.r, title, titleA: Array.from(title), exprA: Array.from(expr),
      born: sim.t, ttl: Math.max(2.5, req.ttl || 5), rt0: real, delay: landed ? 0.3 : 0, landed, alpha: landed ? 1 : 0, dying: false,
      bw, ox: pick.pl.ox, oy: pick.pl.oy, cx: pick.pl.ox, cy: pick.pl.oy,
      ax: pick.ax, ay: pick.ay, dx: pick.dx, dy: pick.dy, rect: null, check: real + 0.5,
      nT: -1, nE: -1, footAcc: 1, drawn: false, serial, pulseT: real + (landed ? 0.3 : 0), flashT: -9, flashC: '',
    };
    c.charDur = clamp(0.95 / Math.max(1, c.exprA.length), 0.024, 0.048);
    n.box.style.width = bw + 'px';
    setS(n.box, 'display', 'block');
    setS(n.box, 'opacity', '0');
    setT(n.t, ''); setT(n.x, '');
    setT(n.id, `${p.id}`);
    setT(n.fm, `${sim.methods[p.method].id} ${sim.methods[p.method].name}`);
    setT(n.fv, '');
    setC(n.fo, 'on', false);
    setS(n.box, 'borderColor', '');
    setA(n.g, 'visibility', 'visible');
    setA(n.g, 'opacity', '0');
    setA(n.lead, 'd', '');
    setA(n.trace, 'd', '');
    setA(n.comet, 'd', ''); setA(n.cometU, 'd', '');
    n.lead.style.strokeDasharray = '';
    n.lead.style.strokeDashoffset = '';
    const M = cardM();
    if (!M.ok) {
      // one-time measure (per card style) of card height + expression row center
      setT(n.t, 'M'); setT(n.x, 'M'); setT(n.fv, 'M');
      const h = n.box.offsetHeight, ey = n.x.parentNode.offsetTop + n.x.parentNode.offsetHeight / 2;
      if (h > 20) { M.h = h; M.y = Math.round(ey); M.ok = true; CALL_H = M.h; CONN_Y = M.y; }
      setT(n.t, ''); setT(n.x, ''); setT(n.fv, '');
    }
    c.rect = { x: c.ax + c.cx, y: c.ay + c.cy, w: bw, h: CALL_H };
    calls.push(c);
    return true;
  }

  function onAnnotate(ev) {
    if (!ev) return;
    const req = { title: ev.title, expr: ev.expr, paper: ev.paper | 0, ttl: ev.ttl || 5, born: sim.t };
    if (!spawn(req)) { pending.push(req); if (pending.length > 4) pending.shift(); }
  }

  /** keep the field annotated: if nothing has been on screen for a while, annotate the hottest visible paper */
  let quietT = 1.1, ambientK = 0;   // first top-up ~1 s after boot
  function ambient(rdt) {
    const shown = calls.some((c) => !c.dying && c.alpha > 0.05) || pending.length > 0;
    quietT = shown ? 0 : quietT + rdt;
    // a fresh landing ends a quiet spell sooner (it is the most legible moment to annotate)
    const landers = quietT > 0.9 ? recentLanders(PL.time.real) : null;
    if (quietT < 2.2 && !(landers && landers.length)) return;
    quietT = 0;
    let best = landers && landers.length ? landers[0] : -1;
    if (best < 0) for (let i = 0; i < SEG; i++) if (best < 0 || sim.heat[i] > sim.heat[best]) best = i;
    const EQ = PL.DATA.EQUATIONS;
    let eq = EQ[(ambientK++ * 5 + best) % EQ.length];
    if (eq[0] === 'CURRENT INDEX') { const p = sim.papers[best]; eq = ['CURRENT INDEX', `${sim.methods[p.method].id} · scene ${PL.pad(p.scene + 1)} / 28`]; }
    spawn({ title: eq[0], expr: eq[1], paper: best, ttl: 5.2 });
  }

  function updateCalls(real, rdt) {
    ambient(rdt);
    // pending requests retry ~4x/s while they are still fresh
    pendAcc += rdt;
    if (pendAcc > 0.25 && pending.length) {
      pendAcc = 0;
      for (let k = pending.length - 1; k >= 0; k--) {
        const q = pending[k];
        const age = sim.t - q.born;
        if (age > q.ttl * 0.5) { pending.splice(k, 1); continue; }
        if (spawn({ title: q.title, expr: q.expr, paper: q.paper, ttl: q.ttl - age })) pending.splice(k, 1);
      }
    }
    const sel = stage.selected, hov = stage.hover;
    for (let ci = calls.length - 1; ci >= 0; ci--) {
      const c = calls[ci];
      const n = c.n;
      // ---- anchor in screen space this frame
      const ang = sim.paperAngle(c.paper);
      const ca = Math.cos(ang), sa = Math.sin(ang);
      const P = proj(ca * c.r, sa * c.r);
      const Q = proj(ca * (c.r + 0.25), sa * (c.r + 0.25));
      let dx = Q.x - P.x, dy = Q.y - P.y; const dl = Math.hypot(dx, dy) || 1; dx /= dl; dy /= dl;
      c.ax = P.x; c.ay = P.y; c.dx = dx; c.dy = dy;
      const vis = inView(P, 3);
      // ---- life + fade (250 ms)
      if (!c.dying && sim.t - c.born > c.ttl) c.dying = true;
      const target = c.dying ? 0 : vis ? 1 : 0;
      c.alpha = moveTo(c.alpha, target, rdt * 4);
      if (c.dying && c.alpha <= 0.001) { releaseCall(c); calls.splice(ci, 1); continue; }
      if (c.alpha <= 0.001) {
        setS(n.box, 'visibility', 'hidden'); setA(n.g, 'visibility', 'hidden');
        c.rect = null;
        continue;
      }
      setS(n.box, 'visibility', 'visible'); setA(n.g, 'visibility', 'visible');
      // ---- placement maintenance (hysteresis, a few times per second)
      if (real >= c.check) {
        c.check = real + 0.35 + Math.random() * 0.1;
        const cur = { x: c.ax + c.ox, y: c.ay + c.oy, w: c.bw, h: CALL_H };
        const bp = bandPenalty(cur), s0 = scoreRect(cur, c) + bp;
        let stuck = bp >= 3 * BAND_HIT;
        if (s0 > 30) {
          const b = place(c.ax, c.ay, dx, dy, c.bw, CALL_H, c);
          if (b.score < s0 * 0.6) { c.ox = b.ox; c.oy = b.oy; stuck = b.band >= 3 * BAND_HIT; }
        }
        // the camera carried the card onto the band and there is nowhere better: retire it early
        // rather than hide the band text it annotates (a fresh one spawns where there is room)
        c.stuck = stuck ? (c.stuck || 0) + 1 : 0;
        if (c.stuck >= 3 && !c.dying) c.dying = true;
      }
      c.cx = PL.damp(c.cx, c.ox, 7, rdt);
      c.cy = PL.damp(c.cy, c.oy, 7, rdt);
      let bx = c.ax + c.cx, by = c.ay + c.cy;
      bx = clamp(bx, 4, Math.max(4, ovW - 4 - c.bw));
      by = clamp(by, 4, Math.max(4, ovH - 4 - CALL_H));
      c.rect = { x: bx, y: by, w: c.bw, h: CALL_H };
      // ---- leader: anchor -> shoulder -> card edge
      let ex, ey, sx, sy, tkx, tky, tkw, tkh;
      if (c.ax <= bx - SHOULDER * 0.5) { ex = bx; ey = by + CONN_Y; sx = ex - SHOULDER; sy = ey; tkx = ex - 2; tky = ey - 1.5; tkw = 2; tkh = 3; }
      else if (c.ax >= bx + c.bw + SHOULDER * 0.5) { ex = bx + c.bw; ey = by + CONN_Y; sx = ex + SHOULDER; sy = ey; tkx = ex; tky = ey - 1.5; tkw = 2; tkh = 3; }
      else if (c.ay < by) { ex = clamp(c.ax, bx + 8, bx + c.bw - 8); ey = by; sx = ex; sy = ey - SHOULDER; tkx = ex - 1.5; tky = ey - 2; tkw = 3; tkh = 2; }
      else { ex = clamp(c.ax, bx + 8, bx + c.bw - 8); ey = by + CALL_H; sx = ex; sy = ey + SHOULDER; tkx = ex - 1.5; tky = ey; tkw = 3; tkh = 2; }
      let lx = sx - c.ax, ly = sy - c.ay; const ll = Math.hypot(lx, ly) || 1; lx /= ll; ly /= ll;
      const st = 3.6;                                           // leave the marker ring clean
      const x0 = c.ax + lx * st, y0 = c.ay + ly * st;
      const len = Math.max(0, ll - st) + Math.hypot(ex - sx, ey - sy);
      setA(n.lead, 'd', ll > st + 1 ? `M${P2(x0, y0)}L${P2(sx, sy)}L${P2(ex, ey)}` : `M${P2(sx, sy)}L${P2(ex, ey)}`);
      const age0 = real - c.rt0, age = age0 - c.delay;
      // landing beat: a short bright head runs out from the plug point on the inner rail, through the
      // paper's own band segment, to the anchor (c.delay s); it leaves a dotted trace over the streak
      // field only (never over the band text). Then the leader draws and the card types in.
      // The head is a radial tail capped by a bar across the paper's sector, both on a dark keyline:
      // a bare radial line would vanish among streaks running the same way.
      if (c.landed) {
        const u = clamp(age0 / Math.max(0.01, c.delay)), ue = u * (2 - u);   // ease-out, no dead start
        const rp = W.R_IN + 0.004, rh = rp + (c.r - rp) * ue, rr = W.R_OUT + 0.012;
        if (u < 1) {
          const rt = Math.max(rp, rh - 0.17), hw = (TAU / SEG) * 0.38;
          const A = proj(ca * rt, sa * rt), E = proj(ca * rh, sa * rh);
          const B0 = proj(Math.cos(ang - hw) * rh, Math.sin(ang - hw) * rh), B1 = proj(Math.cos(ang + hw) * rh, Math.sin(ang + hw) * rh);
          const d = !A.behind && !E.behind && !B0.behind && !B1.behind ? `M${P2(A.x, A.y)}L${P2(E.x, E.y)}M${P2(B0.x, B0.y)}L${P2(B1.x, B1.y)}` : '';
          setA(n.comet, 'd', d); setA(n.cometU, 'd', d);
        } else { setA(n.comet, 'd', ''); setA(n.cometU, 'd', ''); }
        if (rh > rr + 0.01) {
          const A = proj(ca * rr, sa * rr), E = proj(ca * rh, sa * rh);
          if (!A.behind && !E.behind) {
            // stop short of the marker ring once it has arrived
            const tx = E.x - A.x, ty = E.y - A.y, tl = Math.hypot(tx, ty) || 1;
            const cut = u >= 1 ? Math.min(3.6, tl) : 0;
            setA(n.trace, 'd', `M${P2(A.x, A.y)}L${P2(E.x - tx / tl * cut, E.y - ty / tl * cut)}`);
            setA(n.trace, 'opacity', u < 1 ? '1' : f(0.85 - 0.35 * clamp((age0 - c.delay) / 0.8), 3));
          } else setA(n.trace, 'd', '');
        } else setA(n.trace, 'd', '');
      }
      const draw = PL.easeOut(clamp(age / 0.3));
      if (draw < 1) { n.lead.style.strokeDasharray = `${f(len, 1)} ${f(len + 2, 1)}`; n.lead.style.strokeDashoffset = f(len * (1 - draw), 1); c.drawn = false; }
      else if (!c.drawn) { n.lead.style.strokeDasharray = ''; n.lead.style.strokeDashoffset = ''; c.drawn = true; }
      const ax = f(c.ax, 1), ay = f(c.ay, 1);
      setA(n.ring, 'cx', ax); setA(n.ring, 'cy', ay);
      setA(n.dot, 'cx', ax); setA(n.dot, 'cy', ay);
      const mOn = age >= 0 ? '1' : '0';
      setA(n.ring, 'opacity', mOn); setA(n.dot, 'opacity', mOn);
      setA(n.tick, 'x', f(tkx, 1)); setA(n.tick, 'y', f(tky, 1)); setA(n.tick, 'width', String(tkw)); setA(n.tick, 'height', String(tkh));
      setA(n.tick, 'opacity', draw >= 1 ? '1' : '0');
      // one pulse on arrival (and again whenever an agent lands on this paper)
      const pAge = real - c.pulseT;
      if (pAge >= 0 && pAge < 0.75) { const u = pAge / 0.75; setA(n.pulse, 'cx', ax); setA(n.pulse, 'cy', ay); setA(n.pulse, 'r', f(2.7 + 12 * PL.easeOut(u), 2)); setA(n.pulse, 'opacity', f(0.75 * (1 - u), 3)); }
      else setA(n.pulse, 'opacity', '0');
      setA(n.g, 'opacity', f(c.alpha, 3));
      // ---- card
      const boxA = c.alpha * clamp((age - 0.14) / 0.2);
      setS(n.box, 'opacity', f(boxA, 3));
      setS(n.box, 'transform', tr(bx, by));
      const fl = real - c.flashT;
      setS(n.box, 'borderColor', fl < 1.1 ? (Math.floor(fl * 6) % 2 === 0 || fl > 0.5 ? c.flashC : '#333') : '');
      setC(n.box, 'sel', c.paper === sel);
      setC(n.box, 'hov', c.paper === hov);
      // typing: title fast, then the expression char by char
      const te = age - 0.18;
      const nT = clamp(Math.floor(te / 0.013), 0, c.titleA.length);
      if (nT !== c.nT) { c.nT = nT; setT(n.t, c.titleA.slice(0, nT).join('')); }
      const ee = te - c.titleA.length * 0.013 - 0.07;
      const nE = clamp(Math.floor(ee / c.charDur), 0, c.exprA.length);
      if (nE !== c.nE) { c.nE = nE; setT(n.x, c.exprA.slice(0, nE).join('')); }
      const doneT = ee - c.exprA.length * c.charDur;
      const caretOn = ee >= 0 && (nE < c.exprA.length || (doneT < 1.8 && Math.floor(doneT * 2.2) % 2 === 0));
      setS(n.k, 'visibility', caretOn ? 'visible' : 'hidden');
      // header: live angle of the anchor (ticks as the turntable turns); footer: live evaluation
      c.footAcc += rdt;
      if (c.footAcc > 0.2) {
        c.footAcc = 0;
        const p = sim.papers[c.paper];
        setT(n.id, compact ? p.id : `${p.id} · θ ${deg3(ang)}°`);
        if (doneT > 0.05) {
          const [txt, cls] = evalLine(c.title, p);
          setT(n.fv, txt);
          if (n.fv._cls !== cls) { n.fv._cls = cls; n.fv.className = 'fv ' + cls; }
          setC(n.fo, 'on', true);
        }
      }
      // remaining life as a 1px bar
      const life = c.dying ? 0 : clamp(1 - (sim.t - c.born) / c.ttl);
      setS(n.bar, 'transform', `scaleX(${f(life, 3)})`);
    }
  }

  /* ================================================================ hover / select */
  function zoneOf(r) {
    if (r < 0.985) return 'NETWORK';
    if (r < W.R_BAND0) return 'INNER RAIL';
    if (r <= W.R_BAND1) return 'BAND';
    if (r < W.R_STREAK0) return 'RULER';
    if (r <= W.R_STREAK1) return 'STREAK';
    return 'VOID';
  }
  const PAPER_ZONES = { 'INNER RAIL': 1, BAND: 1, RULER: 1, STREAK: 1 };

  /** paper index under a stage-space point (border-box CSS px, same space as stage.pointer) */
  function pickAt(sx, sy) {
    const w = stage.unproject(sx, sy);
    if (!w) return { paper: -1, zone: 'VOID', w: null };
    const r = Math.hypot(w[0], w[1]);
    const zone = zoneOf(r);
    const paper = PAPER_ZONES[zone] ? sim.paperAtAngle(Math.atan2(w[1], w[0])) : -1;
    return { paper, zone, w, r, a: Math.atan2(w[1], w[0]) };
  }

  function setSelected(p) {
    if (p === stage.selected) return;
    PL.bus.emit('select', { paper: p, source: 'stage' });
  }
  function onSelect(ev) {
    let p = ev && typeof ev.paper === 'number' ? ev.paper | 0 : -1;
    if (p < -1 || p >= SEG) p = -1;
    if (p !== stage.selected) { stage.selected = p; if (p >= 0) S.selT = PL.time.real; if (HL.label) HL.label._m = 0; S.tipDirty = true; }
  }
  function onExtHover(ev) {
    if (!ev || ev.source === 'stage') return;
    const p = typeof ev.paper === 'number' ? ev.paper | 0 : -1;
    S.extHover = p >= 0 && p < SEG ? p : -1;
  }

  let blockAcc = 1, blocked = false;
  function modalOpen() {
    if (PL.ui && typeof PL.ui.modal === 'function') return PL.ui.modal();
    const help = document.getElementById('help');
    return !!document.querySelector('.panel.expanded') || !!(help && !help.hidden);
  }
  function stageBlocked(rdt) {
    if (PL.ui && typeof PL.ui.modal === 'function') return (blocked = PL.ui.modal());   // O(1) state, no DOM
    blockAcc += rdt;
    if (blockAcc > 0.25) { blockAcc = 0; blocked = modalOpen(); }
    return blocked;
  }
  function updateHover(rdt) {
    const ptr = stage.pointer;
    let pk = null;
    if (ptr.inside && !S.overMap && !stageBlocked(rdt)) pk = pickAt(ptr.x, ptr.y);
    S.world = pk && pk.w ? pk : null;
    S.zone = pk ? pk.zone : 'VOID';
    const h = pk && !S.dragging ? pk.paper : -1;
    if (h !== S.hover) {
      S.hover = h;
      S.tipDirty = true;
      PL.bus.emit('hover', { paper: h, source: 'stage' });
    }
    stage.hover = S.hover >= 0 ? S.hover : S.extHover;
    setC(wrap, 'ov-hot', S.hover >= 0);
  }

  function bindInput() {
    wrap.addEventListener('pointerdown', (e) => {
      if (e.button !== 0) return;
      S.down = { x: e.clientX, y: e.clientY, mod: e.shiftKey || e.altKey || e.metaKey || e.ctrlKey, moved: 0, touch: e.pointerType === 'touch' || e.pointerType === 'pen' };
    });
    wrap.addEventListener('pointermove', (e) => {
      if (S.down && (e.buttons & 1)) {
        S.down.moved = Math.max(S.down.moved, Math.hypot(e.clientX - S.down.x, e.clientY - S.down.y));
        if (S.down.moved >= 4) S.dragging = true;
      }
    }, { passive: true });
    const up = () => { S.dragging = false; };
    wrap.addEventListener('pointerup', up);
    wrap.addEventListener('pointercancel', () => { S.dragging = false; S.down = null; });
    wrap.addEventListener('click', (e) => {
      const d = S.down; S.down = null;
      if (!d || d.moved >= 4 || d.mod || e.button !== 0 || modalOpen()) return;
      const now = PL.time.real;
      if (e.detail >= 2) {
        // second click of a double-click (autopilot reset): undo the first click's selection change
        if (S.clickPrev && now - S.clickPrev.t < 0.7) setSelected(S.clickPrev.sel);
        S.clickPrev = null;
        return;
      }
      // same coordinate space as stage.pointer (padding box: the 1px #stage-wrap border excluded),
      // so a click always picks the sector that the hover outline showed
      const r = wrap.getBoundingClientRect();
      const lx = e.clientX - r.left - wrap.clientLeft, ly = e.clientY - r.top - wrap.clientTop;
      const pk = pickAt(lx, ly);
      S.clickPrev = { sel: stage.selected, t: now };
      const clear = pk.paper < 0 || pk.paper === stage.selected;
      setSelected(clear ? -1 : pk.paper);
      // touch has no hover: pin the record card next to the tap for a few seconds
      S.pin = d.touch && !clear ? { paper: pk.paper, x: lx * kx, y: ly * ky, until: now + 4.5 } : null;
    });
    // Esc: the first press closes an expanded panel / the help card (main.js), only a later one clears
    // the selection. Capture phase so this runs before main.js closes the modal on the same press.
    window.addEventListener('keydown', (e) => {
      if (e.key !== 'Escape' || stage.selected < 0) return;
      if (modalOpen()) return;
      setSelected(-1);
    }, true);
  }

  /* ---------------------------------------------------------------- segment highlights (SVG) */
  const HL = {};
  function buildHighlights() {
    const defs = svgEl('defs', null, svg);
    gradH = svgEl('linearGradient', { id: 'ovg-h', gradientUnits: 'userSpaceOnUse', x1: '0', y1: '0', x2: '1', y2: '0' }, defs);
    svgEl('stop', { offset: '0', 'stop-color': '#ffffff', 'stop-opacity': '0.13' }, gradH);
    svgEl('stop', { offset: '0.55', 'stop-color': '#ffffff', 'stop-opacity': '0.04' }, gradH);
    svgEl('stop', { offset: '1', 'stop-color': '#ffffff', 'stop-opacity': '0' }, gradH);
    gradS = svgEl('linearGradient', { id: 'ovg-s', gradientUnits: 'userSpaceOnUse', x1: '0', y1: '0', x2: '1', y2: '0' }, defs);
    svgEl('stop', { offset: '0', 'stop-color': '#ffffff', 'stop-opacity': '0.2' }, gradS);
    svgEl('stop', { offset: '0.6', 'stop-color': '#ffffff', 'stop-opacity': '0.06' }, gradS);
    svgEl('stop', { offset: '1', 'stop-color': '#ffffff', 'stop-opacity': '0' }, gradS);
    gSeg = svgEl('g', { class: 'ov-seg' }, svg);
    HL.wedgeS = svgEl('path', { fill: 'url(#ovg-s)', d: '' }, gSeg);
    HL.wedgeH = svgEl('path', { fill: 'url(#ovg-h)', d: '' }, gSeg);
    HL.ext = svgEl('path', { class: 'sg-x', d: '' }, gSeg);
    HL.hov = svgEl('path', { class: 'sg-h', d: '' }, gSeg);
    HL.sel = svgEl('path', { class: 'sg-s', d: '' }, gSeg);
    HL.corners = svgEl('path', { class: 'sg-c', d: '' }, gSeg);
    HL.needle = svgEl('path', { class: 'nd', d: '' }, gSeg);
    HL.ticks = svgEl('path', { class: 'ndt', d: '' }, gSeg);
    HL.end = svgEl('circle', { class: 'ep', r: '1.6', cx: '-9', cy: '-9' }, gSeg);
    HL.label = PL.el('div', 'ov-sl', ov);
    HL.lb = PL.el('b', null, HL.label);
    HL.ls = PL.el('span', null, HL.label);
    HL.edge = PL.el('div', 'ov-edge', hud);
    HL.edgeT = PL.el('span', null, HL.edge);
  }

  function wedge(i, r0, r1, grad, el) {
    const d = sectorPath(i, r0, r1, 4, 1);
    setA(el, 'd', d);
    if (!d) return;
    const am = sim.paperAngle(i);
    const A = proj(Math.cos(am) * r0, Math.sin(am) * r0), B = proj(Math.cos(am) * r1, Math.sin(am) * r1);
    setA(grad, 'x1', f(A.x, 1)); setA(grad, 'y1', f(A.y, 1)); setA(grad, 'x2', f(B.x, 1)); setA(grad, 'y2', f(B.y, 1));
  }

  function updateHighlights(real) {
    const hov = S.hover, sel = stage.selected, ext = S.extHover;
    // hover (pointer)
    if (hov >= 0 && hov !== sel) {
      setA(HL.hov, 'd', sectorPath(hov, W.R_IN, W.R_OUT, 6, 1));
      wedge(hov, W.R_STREAK0 + 0.004, W.R_STREAK0 + 0.95, gradH, HL.wedgeH);
    } else { setA(HL.hov, 'd', ''); setA(HL.wedgeH, 'd', ''); }
    // hover coming from a panel
    setA(HL.ext, 'd', ext >= 0 && ext !== sel && ext !== hov ? sectorPath(ext, W.R_IN, W.R_OUT, 6, 1) : '');
    // selection: lock-on, wedge, ruler needle, label
    S.selPt = null; S.selBand = null;
    if (sel >= 0) {
      const u = clamp((real - S.selT) / 0.38);
      const sc = 1 + 0.9 * (1 - PL.easeOut(u));
      setA(HL.sel, 'd', sectorPath(sel, W.R_IN, W.R_OUT, 6, 1));
      setA(HL.sel, 'opacity', f(0.35 + 0.65 * u, 3));
      setA(HL.corners, 'd', sectorCorners(sel, W.R_IN - 0.012, W.R_OUT + 0.012, sc));
      setA(HL.corners, 'opacity', f(Math.min(1, u * 2.5), 3));
      wedge(sel, W.R_STREAK0 + 0.004, W.R_STREAK1 - 0.3, gradS, HL.wedgeS);
      const am = sim.paperAngle(sel), ca = Math.cos(am), sa = Math.sin(am);
      const rEnd = W.R_OUT + 0.02 + (2.32 - W.R_OUT) * PL.easeOut(clamp((real - S.selT) / 0.5));
      const A = proj(ca * (W.R_OUT + 0.015), sa * (W.R_OUT + 0.015)), B = proj(ca * rEnd, sa * rEnd);
      if (!A.behind && !B.behind) {
        setA(HL.needle, 'd', `M${P2(A.x, A.y)}L${P2(B.x, B.y)}`);
        let td = '';
        for (let r = 1.5; r < rEnd - 0.01; r += 0.25) {
          const T = proj(ca * r, sa * r), T2 = proj(ca * (r + 0.05), sa * (r + 0.05));
          let nx = -(T2.y - T.y), ny = T2.x - T.x; const nl = Math.hypot(nx, ny) || 1; nx /= nl; ny /= nl;
          const L = Math.abs(r - 2) < 0.01 ? 5 : 3;
          td += `M${P2(T.x - nx * L, T.y - ny * L)}L${P2(T.x + nx * L, T.y + ny * L)}`;
        }
        setA(HL.ticks, 'd', td);
        setA(HL.end, 'cx', f(B.x, 1)); setA(HL.end, 'cy', f(B.y, 1));
        // label beyond the needle tip, on the outward side
        let dx = B.x - A.x, dy = B.y - A.y; const dl = Math.hypot(dx, dy) || 1; dx /= dl; dy /= dl;
        const p = sim.papers[sel];
        setT(HL.lb, p.id + ' ');
        setT(HL.ls, `${p.status.toUpperCase()} · ${sim.methods[p.method].id} · SEG ${PL.pad(sel + 1)}/64`);
        const lw = HL.label._w || (HL.label._w = 150);
        let lx = B.x + dx * 8 + (dx >= 0 ? 0 : -lw), ly = B.y + dy * 8 - 8;
        const shown = inView(B, 2);
        setS(HL.label, 'display', shown ? 'block' : 'none');
        if (shown) {
          if (!HL.label._m) { HL.label._m = 1; HL.label._w = HL.label.offsetWidth || 150; }
          lx = clamp(lx, 4, ovW - HL.label._w - 4); ly = clamp(ly, 4, ovH - 20);
          setS(HL.label, 'transform', tr(lx, ly));
          setS(HL.label, 'opacity', f(clamp((real - S.selT - 0.25) / 0.25), 3));
          S.selPt = { x: lx + HL.label._w / 2, y: ly + 7 };
        }
      }
      // edge pointer when the selected sector is off-screen
      const C = proj(ca * 1.18, sa * 1.18);
      if (!C.behind) S.selBand = { x: C.x, y: C.y };
      if (!inView(C, 0)) {
        const cx = ovW / 2, cy = ovH / 2;
        let vx = C.x - cx, vy = C.y - cy;
        if (C.behind) { vx = -vx; vy = -vy; }
        const m = 16, sx = (ovW / 2 - m) / Math.max(1e-6, Math.abs(vx)), sy = (ovH / 2 - m) / Math.max(1e-6, Math.abs(vy));
        const s = Math.min(sx, sy);
        const px = cx + vx * s, py = cy + vy * s;
        const arrow = Math.abs(vx) * (ovH / ovW) > Math.abs(vy) ? (vx > 0 ? '▸' : '◂') : (vy > 0 ? '▾' : '▴');
        setT(HL.edgeT, `${arrow} ${sim.papers[sel].id} · θ ${f(degOf(am), 1)}°`);
        setS(HL.edge, 'display', 'block');
        if (HL.edge._len !== HL.edgeT._t.length) { HL.edge._len = HL.edgeT._t.length; HL.edge._w = HL.edge.offsetWidth || 92; }
        const ew = HL.edge._w || 92, eh = 13;
        setS(HL.edge, 'transform', tr(clamp(px - ew / 2, 6, ovW - ew - 6), clamp(py - eh / 2, 6, ovH - eh - 6)));
      } else setS(HL.edge, 'display', 'none');
    } else {
      setA(HL.sel, 'd', ''); setA(HL.corners, 'd', ''); setA(HL.wedgeS, 'd', '');
      setA(HL.needle, 'd', ''); setA(HL.ticks, 'd', ''); setA(HL.end, 'cx', '-9');
      setS(HL.label, 'display', 'none'); setS(HL.edge, 'display', 'none');
    }
  }

  /* ---------------------------------------------------------------- tooltip */
  const TIP = {};
  function buildTip() {
    const el = (TIP.el = PL.el('div', 'ov-tip', hud));
    const hd = PL.el('div', 'hd', el);
    const pid = PL.el('span', 'pid', hd);
    TIP.pid = PL.el('span', null, pid);
    TIP.field = PL.el('em', null, pid);
    TIP.seg = PL.el('span', 'sg', hd);
    TIP.title = PL.el('div', 'tt', el);
    TIP.src = PL.el('div', 'src', el);
    PL.el('div', 'hr', el);
    const row = (k) => { const r = PL.el('div', 'row', el); PL.el('span', 'rk', r, k); return PL.el('span', 'rv', r); };
    const st = row('STAGE');
    TIP.pips = PL.el('span', 'pips', st);
    TIP.pip = [];
    for (let k = 0; k < 6; k++) TIP.pip.push(PL.el('i', null, TIP.pips));
    TIP.stage = PL.el('span', null, st);
    TIP.status = row('STATUS');
    const ag = row('AGENT');
    TIP.chip = PL.el('i', 'chip', ag);
    TIP.agent = PL.el('span', null, ag);
    TIP.task = row('TASK');
    TIP.resid = row('RESIDUAL');
    TIP.method = row('METHOD');
    TIP.source = row('SOURCE');
    const ht = row('HEAT');
    const mt = PL.el('span', 'meter', ht);
    TIP.heatBar = PL.el('b', null, mt);
    TIP.heat = PL.el('span', null, ht);
    TIP.ft = PL.el('div', 'ft', el);
  }
  function fillTip(i) {
    const p = sim.papers[i];
    const m = sim.methods[p.method];
    setT(TIP.pid, p.id);
    setT(TIP.field, p.field.toUpperCase());
    setT(TIP.seg, `SEG ${PL.pad(i + 1)}/64 · θ ${f(degOf(sim.paperAngle(i)), 1)}°`);
    setT(TIP.title, p.title);
    setT(TIP.src, `arXiv:${p.arxiv} · ${p.venue} ${p.year}`);
    for (let k = 0; k < 6; k++) {
      const pip = TIP.pip[k];
      const on = k <= p.stage;
      const last = k === p.stage;
      setC(pip, 'on', on && !last);
      setC(pip, 'now', last && !(p.stage === 5 && p.result));
      setC(pip, 'ok', last && p.stage === 5 && p.result === 'match');
      setC(pip, 'rv', last && p.stage === 5 && p.result === 'review');
    }
    setT(TIP.stage, `${p.stage}/5 ${p.status}`);
    let stTxt, stCls;
    if (p.stage === 5 && p.result === 'match') { stTxt = 'MATCHED · reference reproduced'; stCls = 'g'; }
    else if (p.stage === 5 && p.result === 'review') { stTxt = 'FURTHER REVIEW · mismatch flagged'; stCls = 'p'; }
    else if (p.agent >= 0) { stTxt = 'IN PROGRESS'; stCls = 'w'; }
    else if (p.stage === 0) { stTxt = 'QUEUED · awaiting reader'; stCls = 'd'; }
    else { stTxt = 'WAITING · next role'; stCls = 'd'; }
    setT(TIP.status, stTxt);
    if (TIP.status._cls !== stCls) { TIP.status._cls = stCls; TIP.status.className = 'rv ' + stCls; }
    if (p.agent >= 0) {
      const a = sim.agents[p.agent];
      setS(TIP.chip, 'background', a.color);
      setS(TIP.chip, 'display', 'inline-block');
      const pr = a.state === 'working' ? ` ${Math.round(clamp(a.progress) * 100)}%` : '';
      setT(TIP.agent, `${a.id} ${a.role} · ${a.state}${pr} · ${PL.si(a.rate, 1)} tok/s`);
      setT(TIP.task, a.task || '—');
    } else {
      setS(TIP.chip, 'display', 'none');
      setT(TIP.agent, '— unassigned');
      setT(TIP.task, '—');
    }
    const pass = p.residual < TOL;
    const measured = p.stage >= 4 || p.result;
    setT(TIP.resid, `${p.residual.toExponential(2)}  ${measured ? (pass ? 'PASS' : '> TOL') : 'est.'}  tol ${TOL.toExponential(1)}`);
    const rc = !measured ? 'd' : pass ? 'g' : 'p';
    if (TIP.resid._cls !== rc) { TIP.resid._cls = rc; TIP.resid.className = 'rv ' + rc; }
    setT(TIP.method, `${m.id} ${m.name} · S${PL.pad(p.scene + 1)}/28`);
    setT(TIP.source, `${p.pages}pp · ${p.eqs} eq · ${p.figs} fig · ${p.refs} ref`);
    const h = sim.heat[i];
    setS(TIP.heatBar, 'transform', `scaleX(${f(clamp(h / 2), 3)})`);
    setT(TIP.heat, f(h, 2));
    const ago = Math.max(0, sim.t - p.touched);
    const sel = stage.selected === i;
    const verb = S.pin && S.pin.paper === i && S.hover < 0 ? 'TAP' : 'CLICK';
    setT(TIP.ft, `${verb} · ${sel ? 'RELEASE' : 'SELECT'}   v${p.version} · TOUCHED ${ago < 99 ? f(ago, 1) + 'S' : PL.mmss(ago)} AGO`);
  }
  function updateTip(real, rdt) {
    let i = S.hover;
    const ptr = stage.pointer;
    let cx = ptr.x * kx, cy = ptr.y * ky;
    if (i < 0 && S.pin && real < S.pin.until && stage.selected === S.pin.paper) { i = S.pin.paper; cx = S.pin.x; cy = S.pin.y; }
    if (i !== S.tipPaper && i >= 0) S.tipDirty = true;
    const show = i >= 0 && !S.dragging;
    S.tipAlpha = moveTo(S.tipAlpha, show ? 1 : 0, rdt * (show ? 8 : 6));
    if (show) S.tipPaper = i;
    if (S.tipAlpha <= 0.001 || S.tipPaper < 0) { setS(TIP.el, 'display', 'none'); return; }
    setS(TIP.el, 'display', 'block');
    S.tipAcc += rdt;
    if (S.tipDirty || S.tipAcc > 0.1) {
      S.tipAcc = 0;
      fillTip(S.tipPaper);
      if (S.tipDirty) { S.tipDirty = false; S.tipW = TIP.el.offsetWidth || 244; S.tipH = TIP.el.offsetHeight || 200; }
    }
    let x = cx + 18, y = cy + 16;
    if (x + S.tipW > ovW - 6) x = cx - 18 - S.tipW;
    if (y + S.tipH > ovH - 6) y = cy - 16 - S.tipH;
    x = clamp(x, 6, Math.max(6, ovW - S.tipW - 6));
    y = clamp(y, 6, Math.max(6, ovH - S.tipH - 6));
    setS(TIP.el, 'transform', tr(x, y));
    setS(TIP.el, 'opacity', f(S.tipAlpha, 3));
  }

  /* ================================================================ HUD */
  const H = {};
  const MAP = 78, MS = 15.6;        // mini-map px, px per world unit
  function kv(parent, k) {
    PL.el('span', 'k', parent, k);
    return PL.el('span', 'v', parent);
  }
  function buildHud() {
    hud.textContent = '';
    // ---- top-left: shot + camera
    H.tl = PL.el('div', 'hb tl', hud);
    const l1 = PL.el('div', 'shot', H.tl);
    H.shot = PL.el('span', null, l1);
    H.shotSub = PL.el('span', 'sub', l1);
    const pg = PL.el('div', 'pg', H.tl);
    H.pg = PL.el('i', null, pg);
    for (let k = 1; k < 4; k++) { const u = PL.el('u', null, pg); u.style.left = (k * 25) + '%'; }
    const l2 = PL.el('div', 'ln l2', H.tl);
    H.th = kv(l2, 'θ'); H.r = kv(l2, 'r'); H.z = kv(l2, 'ZOOM'); H.tilt = kv(l2, 'TILT');
    const l3 = PL.el('div', 'ln l3', H.tl);
    H.ring = kv(l3, 'RING'); H.om = kv(l3, 'ω'); H.roll = kv(l3, 'ROLL'); H.t = kv(l3, 'T');
    // ---- top-right: ring mini-map
    H.tr = PL.el('div', 'hb tr', hud);
    const m = (H.map = svgEl('svg', { width: String(MAP), height: String(MAP), viewBox: `${-MAP / 2} ${-MAP / 2} ${MAP} ${MAP}` }, H.tr));
    m.style.cursor = 'pointer';
    m.style.pointerEvents = 'auto';
    const R = (r) => f(r * MS, 2);
    svgEl('circle', { r: '38.5', fill: 'rgba(4,4,4,.74)', stroke: 'none' }, m);
    svgEl('circle', { r: R(W.R_STREAK1 * 0.83), fill: 'none', stroke: '#262626', 'stroke-width': '1' }, m);
    svgEl('circle', { r: R(0.97), fill: 'rgba(255,255,255,.015)', stroke: '#262626', 'stroke-width': '1', 'stroke-dasharray': '1 2' }, m);
    svgEl('circle', { r: R(W.R_IN), fill: 'none', stroke: '#484848', 'stroke-width': '1' }, m);
    svgEl('circle', { r: R((W.R_BAND0 + W.R_BAND1) / 2), fill: 'none', stroke: '#141414', 'stroke-width': String(f((W.R_BAND1 - W.R_BAND0) * MS, 2)) }, m);
    svgEl('circle', { r: R(W.R_OUT), fill: 'none', stroke: '#6a6a6a', 'stroke-width': '1' }, m);
    let cross = '';
    for (let k = 0; k < 4; k++) { const a = k * Math.PI / 2, c = Math.cos(a), s = -Math.sin(a); cross += `M${P2(c * 35, s * 35)}L${P2(c * 38.5, s * 38.5)}`; }
    svgEl('path', { d: cross + 'M-2 0L2 0M0 -2L0 2', stroke: '#3c3c3c', 'stroke-width': '1', fill: 'none' }, m);
    H.mapT = [svgEl('path', { stroke: '#3c3c3c', 'stroke-width': '1', fill: 'none' }, m), svgEl('path', { stroke: '#8a8a8a', 'stroke-width': '1', fill: 'none' }, m), svgEl('path', { stroke: '#e6e6e6', 'stroke-width': '1.2', fill: 'none' }, m)];
    H.mapF = {};
    for (const role of PL.DATA.ROLES) H.mapF[role] = svgEl('path', { stroke: PL.DATA.ROLE_COLOR[role], 'stroke-width': '1', fill: 'none', 'stroke-linecap': 'round' }, m);
    H.mapFoot = svgEl('path', { stroke: '#a8a8a8', 'stroke-width': '1', fill: 'rgba(255,255,255,.045)', 'stroke-linejoin': 'round' }, m);
    H.mapTgt = svgEl('path', { stroke: '#f0f0f0', 'stroke-width': '1', fill: 'none' }, m);
    H.mapSel = svgEl('path', { stroke: '#ffffff', 'stroke-width': '1.5', fill: 'none' }, m);
    H.mapHov = svgEl('path', { stroke: '#bdbdbd', 'stroke-width': '1', fill: 'none' }, m);
    H.mapAn = svgEl('path', { stroke: '#f0f0f0', 'stroke-width': '1', fill: 'none' }, m);
    const cap = PL.el('div', 'cap', H.tr);
    PL.el('span', null, cap, 'RING · ');
    H.capV = PL.el('b', null, cap);
    // ---- bottom-left: legend
    H.bl = PL.el('div', 'hb bl', hud);
    const r1 = PL.el('div', 'ln r1', H.bl);
    H.cnt = {};
    for (const role of PL.DATA.ROLES) {
      const it = PL.el('span', 'it', r1);
      const chip = PL.el('i', 'chip', it); chip.style.background = PL.DATA.ROLE_COLOR[role];
      PL.el('span', 'k', it, role.toUpperCase());
      H.cnt[role] = PL.el('span', 'v', it);
    }
    const r2 = PL.el('div', 'ln r2', H.bl);
    const g1 = PL.el('span', 'lg', r2);
    const s1 = svgEl('svg', { width: '18', height: '8', viewBox: '0 0 18 8' }, g1);
    svgEl('path', { d: 'M0 7.5C6 7.5 10 1 18 0.8', stroke: '#e9a5b0', 'stroke-width': '1', fill: 'none' }, s1);
    svgEl('path', { d: 'M0 5.5C6 5.5 10 0 18 -0.2', stroke: '#8a8a8a', 'stroke-width': '0.8', fill: 'none' }, s1);
    g1.appendChild(document.createTextNode('fiber = dispatch'));
    const g2 = PL.el('span', 'lg', r2);
    const s2 = svgEl('svg', { width: '16', height: '8', viewBox: '0 0 16 8' }, g2);
    svgEl('path', { d: 'M0 1L16 1M0 3.2L10 3.2M0 5.4L13 5.4M0 7.5L7 7.5', stroke: '#bdbdbd', 'stroke-width': '0.8', fill: 'none' }, s2);
    g2.appendChild(document.createTextNode('streak = throughput'));
    const g3 = PL.el('span', 'lg', r2);
    const s3 = svgEl('svg', { width: '9', height: '8', viewBox: '0 0 9 8' }, g3);
    svgEl('circle', { cx: '4.5', cy: '4', r: '2.6', stroke: '#e8e8e8', 'stroke-width': '1', fill: 'none' }, s3);
    g3.appendChild(document.createTextNode('callout = equation'));
    // ---- bottom-right: cursor + mode
    H.br = PL.el('div', 'hb br', hud);
    const c1 = PL.el('div', 'ln ln1', H.br);
    H.cr = kv(c1, 'r'); H.ca = kv(c1, 'θ');
    H.cz = PL.el('span', 'zn', c1);
    const c2 = PL.el('div', 'ln', H.br);
    H.tag = PL.el('span', 'tag', c2);
    PL.el('span', 'hint', c2, 'drag · wheel · shift-drag · dbl-click');
    // mini-map: click to fly the camera there
    m.addEventListener('pointerdown', (e) => {
      e.stopPropagation();
      const r = m.getBoundingClientRect();
      const sc = MAP / (r.width || MAP);
      const wx = ((e.clientX - r.left) * sc - MAP / 2) / MS, wy = -((e.clientY - r.top) * sc - MAP / 2) / MS;
      if (stage.autopilot) stage.setAutopilot(false);
      stage.cam.goal.tx = clamp(wx, -3.2, 3.2);
      stage.cam.goal.ty = clamp(wy, -3.2, 3.2);
    });
    for (const ev of ['click', 'dblclick', 'wheel']) m.addEventListener(ev, (e) => e.stopPropagation(), { passive: true });
    m.addEventListener('pointerenter', () => { S.overMap = true; });
    m.addEventListener('pointerleave', () => { S.overMap = false; });
    H.shotType = { name: '', t0: -9 };
    setTag(stage.autopilot);
  }
  function setTag(on) {
    setT(H.tag, on ? 'AUTOPILOT' : 'MANUAL');
    setC(H.tag, 'on', !!on);
    setC(hud, 'auto', !!on);      // camera numerics step down to --faint while the autopilot flies
  }

  function updateHud(real) {
    const cam = stage.cam, p = cam.p;
    const ph = sim.phase;
    const name = PL.DATA.PHASES[ph] || '';
    const full = `SHOT ${PL.pad(ph + 1)} / ${name}`;
    if (H.shotType.name !== full) { H.shotType.name = full; H.shotType.t0 = real; }
    const nT = Math.min(full.length, Math.floor((real - H.shotType.t0) / 0.022));
    setT(H.shot, full.slice(0, nT));
    setT(H.shotSub, stage.autopilot ? `T+${f(sim.phaseT * PL.DATA.PHASE_DUR, 1)}s / ${PL.DATA.PHASE_DUR}s` : 'FREE CAMERA');
    setS(H.pg, 'transform', `scaleX(${f(stage.autopilot ? sim.phaseT : 0, 4)})`);
    setT(H.th, deg3(Math.atan2(p.ty, p.tx)) + '°');
    setT(H.r, f(Math.hypot(p.tx, p.ty), 3));
    setT(H.z, f(6.6 / p.vh, 2) + '×');
    setT(H.tilt, f(p.pitch * DEG, 1) + '°');
    setT(H.ring, deg3(sim.ringRot) + '°');
    setT(H.om, f(sim.ringSpeed * DEG * (PL.time.paused ? 0 : 1), 2) + '°/s');
    setT(H.roll, deg3(p.roll) + '°');
    setT(H.t, PL.mmss(sim.t) + '.' + PL.pad(Math.floor((sim.t % 1) * 10), 1));
    // legend: live role activity (busy / total agents of that role)
    const busy = { read: 0, build: 0, review: 0, UI: 0 }, tot = { read: 0, build: 0, review: 0, UI: 0 };
    for (const a of sim.agents) { tot[a.role]++; if (a.state === 'working' || a.state === 'dispatch') busy[a.role]++; }
    for (const role of PL.DATA.ROLES) { setT(H.cnt[role], `${busy[role]}/${tot[role]}`); setC(H.cnt[role], 'on', busy[role] > 0); }
    // cursor
    if (S.world) {
      setT(H.cr, f(S.world.r, 3));
      setT(H.ca, deg3(S.world.a) + '°');
      const pz = S.hover >= 0 ? `${sim.papers[S.hover].id} · ${S.zone}` : S.zone;
      setT(H.cz, pz);
      setC(H.cz, 'p', S.hover >= 0);
    } else { setT(H.cr, '—.———'); setT(H.ca, '———.—°'); setT(H.cz, stage.pointer.inside ? 'HORIZON' : 'NO CURSOR'); setC(H.cz, 'p', false); }
  }

  /** "IN FLIGHT" means fibers in transit everywhere on the page: sim.stats.dispatching (agents in 'dispatch') */
  function inFlight() {
    const st = sim.stats;
    if (st && Number.isFinite(st.dispatching)) return st.dispatching;
    let n = 0; for (const a of sim.agents) if (a.state === 'dispatch') n++;
    return n;
  }
  function updateMap() {
    const toM = (x, y) => P2(x * MS, -y * MS);
    // heat ticks in three brightness buckets
    const dd = ['', '', ''];
    for (let i = 0; i < SEG; i++) {
      const h = sim.heat[i] + landFlash[i] * 0.8;
      const a = sim.paperAngle(i), c = Math.cos(a), s = Math.sin(a);
      const r0 = W.R_OUT + 0.06, r1 = r0 + 0.12 + clamp(h, 0, 2) * 0.42;
      const b = h > 1.0 ? 2 : h > 0.35 ? 1 : 0;
      dd[b] += `M${toM(c * r0, s * r0)}L${toM(c * r1, s * r1)}`;
    }
    for (let b = 0; b < 3; b++) setA(H.mapT[b], 'd', dd[b]);
    // dispatches in flight: from the agent's slot in the network to the paper's segment
    const fd = { read: '', build: '', review: '', UI: '' };
    for (let k = dispatches.length - 1; k >= 0; k--) {
      const d = dispatches[k];
      const u = (sim.t - d.t0) / d.travel;
      if (u > 1.35 || u < -0.1) { dispatches.splice(k, 1); continue; }
      const aa = (d.agent / 12) * TAU + 0.3, a1 = sim.paperAngle(d.paper);
      const x0 = Math.cos(aa) * 0.32, y0 = Math.sin(aa) * 0.32, x1 = Math.cos(a1) * W.R_IN, y1 = Math.sin(a1) * W.R_IN;
      const u1 = clamp(u), u0 = clamp(u - 0.35);
      fd[d.role] = (fd[d.role] || '') + `M${toM(x0 + (x1 - x0) * u0, y0 + (y1 - y0) * u0)}L${toM(x0 + (x1 - x0) * u1, y0 + (y1 - y0) * u1)}`;
    }
    for (const role in H.mapF) setA(H.mapF[role], 'd', fd[role] || '');
    // camera footprint (unproject the stage corners onto the ring plane)
    const cs = [[0, 0], [stage.w, 0], [stage.w, stage.h], [0, stage.h]];
    let fp = '';
    for (let k = 0; k < 4; k++) {
      let w = stage.unproject(cs[k][0], cs[k][1]);
      if (!w) { for (let t = 0.1; t <= 0.9 && !w; t += 0.1) w = stage.unproject(cs[k][0], k < 2 ? stage.h * t : stage.h * (1 - t)); }
      if (!w) continue;
      let x = w[0], y = w[1];
      const L = Math.hypot(x - stage.cam.p.tx, y - stage.cam.p.ty);
      if (L > 5) { x = stage.cam.p.tx + (x - stage.cam.p.tx) * 5 / L; y = stage.cam.p.ty + (y - stage.cam.p.ty) * 5 / L; }
      fp += (fp ? 'L' : 'M') + toM(x, y);
    }
    setA(H.mapFoot, 'd', fp ? fp + 'Z' : '');
    const tx = stage.cam.p.tx * MS, ty = -stage.cam.p.ty * MS;
    setA(H.mapTgt, 'd', `M${P2(tx - 2.5, ty)}L${P2(tx + 2.5, ty)}M${P2(tx, ty - 2.5)}L${P2(tx, ty + 2.5)}`);
    // selection / hover / callout anchors
    const rad = (i, r0, r1) => { const a = sim.paperAngle(i), c = Math.cos(a), s = Math.sin(a); return `M${toM(c * r0, s * r0)}L${toM(c * r1, s * r1)}`; };
    setA(H.mapSel, 'd', stage.selected >= 0 ? rad(stage.selected, 0.92, W.R_STREAK1 * 0.83) : '');
    setA(H.mapHov, 'd', S.hover >= 0 && S.hover !== stage.selected ? rad(S.hover, W.R_IN, W.R_OUT + 0.6) : '');
    let an = '';
    for (const c of calls) {
      if (c.dying || c.alpha < 0.05) continue;
      const a = sim.paperAngle(c.paper), x = Math.cos(a) * c.r * MS, y = -Math.sin(a) * c.r * MS;
      an += `M${P2(x - 1.6, y)}a1.6 1.6 0 1 0 3.2 0a1.6 1.6 0 1 0 -3.2 0`;
    }
    setA(H.mapAn, 'd', an);
    const hot = sim.heat.reduce((s, v) => s + (v > 0.35 ? 1 : 0), 0);
    setT(H.capV, `64 SEG · ${PL.pad(hot)} HOT · ${PL.pad(inFlight())} IN FLIGHT`);
  }

  /* ================================================================ module */
  let hudAcc = 1, mapAcc = 1;
  PL.stageModule('overlay', {
    order: 50,
    glFree: true,          // DOM only: no GL objects to rebuild after a context loss
    init(st) {
      stage = st; sim = PL.sim;
      wrap = st.wrap || document.getElementById('stage-wrap');
      ov = document.getElementById('overlay');
      hud = document.getElementById('stage-hud');
      if (!ov || !hud) throw new Error('overlay containers missing');
      if (!document.getElementById('css-overlay')) {
        const s = document.createElement('style');
        s.id = 'css-overlay'; s.textContent = CSS;
        document.head.appendChild(s);
      }
      if (typeof st.hover !== 'number') st.hover = -1;
      if (typeof st.selected !== 'number') st.selected = -1;
      ov.textContent = '';
      svg = svgEl('svg', { class: 'ov-svg', width: '1', height: '1' }, ov);
      buildHighlights();
      gCalls = svgEl('g', { class: 'ov-calls' }, svg);
      buildHud();
      buildTip();
      // keep the tooltip / edge pointer above every HUD block
      hud.appendChild(HL.edge); hud.appendChild(TIP.el);
      measure();
      // re-measure only when something actually changed size (the overlay itself, or a HUD corner
      // block whose text grew) — flagged here, applied at the start of the next update
      if (window.ResizeObserver) {
        const ro = new ResizeObserver(() => { measureDirty = true; });
        for (const el of [ov, H.tl, H.tr, H.bl, H.br]) if (el) ro.observe(el);
      }
      bindInput();
      // pre-warm glyph fallback lookups for every equation (𝔼, ‖, ∇, ₂ ...) while the boot veil is still up
      setTimeout(() => { try { for (const [t, e] of PL.DATA.EQUATIONS) { textW(e, 11.5, 500, 0); textW(t, 7.5, 400, 0); } } catch (err) { /* cosmetic */ } }, 30);
      PL.bus.on('annotate', onAnnotate);
      PL.bus.on('select', onSelect);
      PL.bus.on('hover', onExtHover);
      PL.bus.on('autopilot', (e) => setTag(e && e.on));
      PL.bus.on('dispatch', (e) => { if (e && e.paper >= 0) { dispatches.push({ paper: e.paper, agent: e.agent | 0, role: e.role, travel: Math.max(0.3, e.travel || 1.4), t0: sim.t }); if (dispatches.length > 40) dispatches.shift(); } });
      // the landing beat: fibers.js reports the frame a bundle's heads visibly reach the rail ('plug').
      // A work-carrying plug-in (dispatch / probe, not the ambient traffic) that happened on screen makes
      // its paper the preferred callout anchor for LAND_WIN s and re-pulses any callout already on it.
      // Without a running fibers module (?solo=...) the sim's 'land' is the beat instead.
      const beat = (paper, visible) => {
        const now = PL.time.real;
        if (visible) landRT[paper] = now;
        for (const c of calls) if (c.paper === paper && !c.dying) c.pulseT = now;
      };
      PL.bus.on('plug', (e) => {
        if (!e || e.kind === 'ambient' || !(e.paper >= 0 && e.paper < SEG)) return;
        beat(e.paper, e.visible !== false);
      });
      PL.bus.on('land', (e) => {
        if (!e || !(e.paper >= 0 && e.paper < SEG)) return;
        landFlash[e.paper] = 1;                     // mini-map: data, whether or not the fiber is drawn
        if (!fibersLive()) beat(e.paper, true);
      });
      PL.bus.on('outcome', (e) => {
        if (!e) return;
        for (const c of calls) if (c.paper === e.paper && !c.dying) { c.flashT = PL.time.real; c.flashC = e.result === 'match' ? '#a9dbc0' : '#e9a5b0'; }
      });
      PL.overlay = { calls, pending, state: S, select: setSelected, keepout: () => keepout.slice() };
    },
    resize() { if (ov) measureDirty = true; },
    update(dt, t, st) {
      const real = PL.time.real;
      const rdt = clamp(PL.time.rdt || 1 / 60, 0, 0.1);
      if (measureDirty || !window.ResizeObserver && (measureAcc += rdt) > 1) { measureAcc = 0; measure(); }
      for (let i = 0; i < SEG; i++) landFlash[i] *= Math.exp(-rdt * 2.5);
      updateHover(rdt);
      updateHighlights(real);
      updateCalls(real, rdt);
      updateTip(real, rdt);
      hudAcc += rdt;
      if (hudAcc >= 1 / 12) { hudAcc = 0; updateHud(real); }
      mapAcc += rdt;
      if (mapAcc >= 1 / 20) { mapAcc = 0; updateMap(); }
    },
    draw() { /* DOM only */ },
  });
})();
