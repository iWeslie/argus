/* =====================================================================
   ARGUS — panel 'index'  ·  METHOD / REFERENCE INDEX
   11 methods (M01–M11) x 14 reference-scene cells, straight from
   PL.sim.methods[m].{cells, kind, flash, state}:
     kind 0 empty (faint) · 1 partial (mid grey) · 2 match (bright, level =
     cells[s]) · 3 mismatch (pink).  STATE column: match / review (pink).
   A cursor bar glides to PL.sim.indexCursor and a scan head sweeps the
   cursor row's 14 cells during its dwell. 'match' events (methods[m].flash)
   bloom the cell with a rim. Footer is live: scenes / matched / review.
   Small decks keep every label at >= 7 px: method ids every other (or third)
   row plus the cursor / selected / hovered row, and the STATE column turns
   into a per-row marker with the word on those rows.
   Expanded: method names, scene numbers, score bars, per-kind counts,
   column coverage, legend and a recent-match log (portrait: stacked). Hover
   / click a cell to cross-link the paper that uses that method + scene
   ('hover' / 'select', again clears); PL.stage.selected / .hover rim the
   cell of the paper chosen elsewhere.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim;
  const M = sim.methods;
  const NM = M.length, NS = 14;
  const clamp = PL.clamp;

  let curY = sim.indexCursor, lastCursor = sim.indexCursor, cursorT = 0;
  const lastT = new Float32Array(NM).fill(-999);
  const recent = [];
  /* selection (contract): PL.stage.selected is the single source of truth and persists until
     cleared; hover is transient. Bus events are the fallback when the overlay is not running. */
  let busSel = -1, busHov = -1;
  function selPaper() { if (PL.selected) return PL.selected(); const st = PL.stage; return st && typeof st.selected === 'number' ? st.selected : busSel; }
  function hovPaper() { if (PL.hovered) return PL.hovered(); const st = PL.stage; return st && typeof st.hover === 'number' ? st.hover : busHov; }
  /* a paper's cell is (paper.method, paper.scene % NS): cell s holds scene pair s, s+14 */
  /** the paper to cross-link for a cell: prefer one an agent is on right now, then the most recently touched */
  function paperFor(m, s) {
    let best = -1, bs = -1e9;
    for (const p of sim.papers) {
      if (p.method !== m || p.scene % NS !== s) continue;
      const sc = (p.agent >= 0 ? 1e6 : 0) + p.touched;
      if (sc > bs) { bs = sc; best = p.i; }
    }
    return best;
  }
  let hovCell = null;   // cell under the mouse in this panel

  /* ------------------------------------------------------------ drawing helpers */
  let ctx = null, curFont = '';
  function font(sz, wt) { const f = PL.font(sz, wt); if (f !== curFont) { ctx.font = f; curFont = f; } }
  function text(s, x, y, sz, wt, col, align) { font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align || 'left'; ctx.fillText(s, x, y); }
  const LS = new Map();   // letter-spacing strings per size (built once)
  const lsOf = (sz) => { const k = Math.round(sz * 100); let v = LS.get(k); if (v === undefined) { v = (sz * 0.09).toFixed(2) + 'px'; LS.set(k, v); } return v; };
  function label(s, x, y, sz, col, align) { ctx.letterSpacing = lsOf(sz); text(s, x, y, sz, 500, col, align); ctx.letterSpacing = '0px'; }
  function rect(x, y, w, h, col) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h); }
  function tw(s, sz, wt) { font(sz, wt); return ctx.measureText(s).width; }
  const grey = PL.grey;
  const pink = (a) => PL.rgba(PL.C.pink || '#e9a5b0', a);

  // cell colour from kind/value, brightened by flash + cursor
  function cellFill(kind, v, f, boost) {
    if (kind === 3) {
      const a = clamp(0.5 + 0.45 * v + 0.25 * boost + 0.4 * f);
      return f > 0.05 ? mixPink(f) : pink(a);
    }
    let g = kind === 2 ? 0.52 + 0.34 * v : kind === 1 ? 0.27 + 0.12 * v : 0.12 + 0.05 * v;
    g += boost * (kind === 0 ? 0.03 : 0.07);
    g = g + (1 - g) * 0.85 * f;
    return grey(g);
  }
  function mixPink(f) {
    const [r, g, b] = PL.RGB.pink || [0.91, 0.65, 0.69];
    const k = 0.75 * f;
    return `rgb(${Math.round((r + (1 - r) * k) * 255)},${Math.round((g + (1 - g) * k) * 255)},${Math.round((b + (1 - b) * k) * 255)})`;
  }

  /* ------------------------------------------------------------ grid (shared by deck + expanded) */
  const F = (v) => Math.max(7, v);   // canvas text floor (CSS px)
  const hit = { gx: 0, gy: 0, px: 0, rp: 0, ok: false };
  const PKEY = [];                   // 'paper:<i>' pulse keys, built once
  const pkey = (i) => PKEY[i] || (PKEY[i] = 'paper:' + i);
  /* rows labelled on small decks: every `lstep`-th method plus the cursor / selected / hovered row
     (sp0..sp2, -1 = none); their neighbours give way */
  let lstep = 1, sp0 = -1, sp1 = -1, sp2 = -1;
  const special = (m) => m >= 0 && (m === sp0 || m === sp1 || m === sp2);
  function nearSpecial(m) { for (let d = 1; d < lstep; d++) if (special(m - d) || special(m + d)) return true; return false; }
  const showLab = (m) => lstep === 1 || special(m) || (m % lstep === 0 && !nearSpecial(m));
  function drawGrid(o) {
    // o: {x0, w, top, rp, gx, px, sq, fs, lx, sx, ex, sparse, mk}
    const papers = sim.papers;
    const sp = selPaper(), hp = hovPaper();
    const scP = sp >= 0 ? papers[sp] : null;
    const scM = scP ? scP.method : -1, scS = scP ? scP.scene % NS : -1;
    const hvP = hovCell ? null : hp >= 0 ? papers[hp] : null;
    const hcM = hovCell ? hovCell.m : hvP ? hvP.method : -1, hcS = hovCell ? hovCell.s : hvP ? hvP.scene % NS : -1;
    const dwell = 1.6;
    const scanU = clamp((sim.t - cursorT) / dwell);
    const scanCol = Math.min(NS - 1, Math.floor(scanU * NS));
    // cursor bar
    const cy = o.top + (curY + 0.5) * o.rp;
    rect(o.x0 - (o.ex ? 8 : 3), Math.round(cy - o.rp * 0.5), o.w + (o.ex ? 16 : 6), Math.round(o.rp), '#1f1f1f');
    rect(o.x0 - (o.ex ? 8 : 3), Math.round(cy - o.rp * 0.5), o.ex ? 2 : 1, Math.round(o.rp), '#8a8a8a');
    // rows too short for a 7px label each (small decks): label every other method, and always the
    // cursor / selected / hovered row (its neighbours give way); the STATE column becomes a marker
    // per row plus the word on those rows. Type never shrinks below 7 px.
    sp0 = sim.indexCursor; sp1 = scM; sp2 = hcM;
    lstep = o.sparse ? Math.max(2, Math.ceil(6.6 / o.rp)) : 1;
    const cw = o.sqw || o.sq;   // cells may be a little wider than tall on very short decks
    for (let m = 0; m < NM; m++) {
      const me = M[m];
      const y = o.top + (m + 0.5) * o.rp;
      const isCur = m === sim.indexCursor;
      const near = clamp(1 - Math.abs(curY - m));
      const rev = me.state === 'review';
      const selRow = scM === m;
      const hovRow = hcM === m;
      if (showLab(m)) text(me.id, o.lx, y + 0.5, o.fs, isCur ? 800 : 400, isCur || selRow ? '#f4f4f4' : hovRow ? '#bdbdbd' : grey(0.48 + 0.2 * near));
      const cyy = Math.round(y - o.sq / 2);
      for (let s = 0; s < NS; s++) {
        const k = me.kind[s], v = me.cells[s], f = me.flash[s];
        const cx = Math.round(o.gx + s * o.px + (o.px - cw) / 2);
        rect(cx, cyy, cw, o.sq, cellFill(k, v, f, near));
        if (f > 0.04) {
          ctx.strokeStyle = k === 3 ? pink(f) : grey(1, f * 0.85);
          ctx.lineWidth = 1;
          const g = o.ex ? 2.5 : 1.5;
          ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g);
        }
        if (isCur && s === scanCol && scanU < 1) {
          ctx.strokeStyle = '#d8d8d8'; ctx.lineWidth = 1;
          ctx.strokeRect(cx - 1.5, cyy - 1.5, cw + 3, o.sq + 3);
        }
        if (selRow && scS === s) {
          ctx.strokeStyle = '#f4f4f4'; ctx.lineWidth = 1;
          const g = o.ex ? 3.5 : 2.5;
          ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g);
        } else if (hovRow && hcS === s) {
          ctx.strokeStyle = '#8c8c8c'; ctx.lineWidth = 1;
          const g = o.ex ? 3.5 : 2.5;
          ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g);
        }
      }
      const stCol = rev ? (isCur ? PL.C.pink : PL.rgba(PL.C.pink, 0.85)) : isCur ? '#f4f4f4' : grey(0.6 + 0.15 * near);
      if (o.sparse) {
        // per-row state marker (pink = further review) + the word on the labelled special rows
        const mh = Math.max(2, Math.round(Math.min(o.sq, o.rp - 1.5)));
        rect(Math.round(o.mk), Math.round(y - mh / 2), rev ? 4 : 3, mh, rev ? PL.rgba(PL.C.pink, isCur ? 1 : 0.85) : grey(0.36 + 0.2 * near));
        if (special(m)) text(me.state, o.sx, y + 0.5, o.fs, isCur ? 800 : 400, stCol);
      } else text(me.state, o.sx, y + 0.5, o.fs, isCur ? 800 : 400, stCol);
    }
    // shared event pulse (PL.pulseV 'paper:<i>': dispatch / land / outcome): the paper's cell rims
    // in the same instant as its fiber on the stage, its agent row and its feed lines
    if (PL.pulseV) {
      const g = o.ex ? 2.5 : 1.5;
      for (let i = 0; i < papers.length; i++) {
        const pv = PL.pulseV(pkey(i));
        if (pv < 0.03) continue;
        const pp = papers[i];
        const cx = Math.round(o.gx + (pp.scene % NS) * o.px + (o.px - cw) / 2), cyy = Math.round(o.top + (pp.method + 0.5) * o.rp - o.sq / 2);
        ctx.strokeStyle = grey(1, 0.75 * pv); ctx.lineWidth = 1;
        ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g);
      }
    }
    hit.gx = o.gx; hit.gy = o.top; hit.px = o.px; hit.rp = o.rp; hit.ok = true;
  }

  /* ------------------------------------------------------------ deck */
  const lwid = (s, sz) => tw(s, sz, 500) + s.length * sz * 0.09;   // label() width incl. letter-spacing
  /* deck geometry depends on the panel size only: measured once per size, not per frame */
  let deckW = -1, deckH = -1, deckF = null, deckO = null, deckGh = '', deckHh = 0, deckHfs = 0;
  function drawDeck(w, h) {
    if (!deckO || deckW !== w || deckH !== h || deckF !== PL.FONT) {
      deckW = w; deckH = h; deckF = PL.FONT;
      const hh = Math.round(clamp(h * 0.13, 10.5, 18));
      const rp = (h - hh - 3) / NM;   // keep 3 px below M11 so selection rims aren't clipped
      // the reference labels every row in tiny caps; keep that down to a 6.6 px row pitch (6.2 px type),
      // and only fall back to every-other-row labels on decks shorter than that
      const fs = clamp(rp * 0.95, 6.2, 9.5);
      const sparse = rp < 6.6;
      const hfs = clamp(hh * 0.66, 7, 8.6);
      const lw = Math.max(tw('M00', fs, 800), lwid('METHOD', hfs));
      const sw = Math.max(tw('review', fs, 800), lwid('STATE', hfs));
      const sx = w - sw - Math.max(2, w * 0.03);
      const mk = sparse ? sx - fs * 1.1 : sx;
      const gx0 = Math.max(lw + fs * 1.1, w * 0.17);
      const avail = (sparse ? mk - fs * 0.6 : sx - fs * 1.6) - gx0;
      const px = Math.min(avail / NS, Math.max(rp * 1.5, 7), 16);
      const sq = Math.max(2, Math.round(Math.min(rp, px) * 0.7));
      const sqw = Math.max(sq, Math.min(Math.round(px * 0.62), Math.round(sq * 1.8)));
      deckGh = ['REFERENCE SCENE INDEX', 'SCENE INDEX', 'SCENES'].find((s) => lwid(s, hfs) <= sx - gx0 - fs * 0.8) || '';
      deckHh = hh; deckHfs = hfs;
      deckO = { x0: 0, w, top: hh, rp, gx: gx0, px, sq, sqw, fs, lx: 0, sx, ex: false, sparse, mk };
    }
    const o = deckO, hh = deckHh, hfs = deckHfs;
    label('METHOD', 0, hh * 0.42, hfs, PL.C.dim);
    label(deckGh, o.gx + (o.px - o.sqw) / 2, hh * 0.42, hfs, PL.C.dim);
    label('STATE', o.sx, hh * 0.42, hfs, PL.C.dim);
    drawGrid(o);
  }
  PL.bus.on('fontsready', () => { deckO = null; });

  /* ------------------------------------------------------------ expanded */
  function methodStats(me) {
    let nm = 0, np = 0, nx = 0, sc = 0;
    for (let s = 0; s < NS; s++) { const k = me.kind[s]; if (k === 2) { nm++; sc += me.cells[s]; } else if (k === 1) { np++; sc += 0.35 * me.cells[s]; } else if (k === 3) nx++; }
    return { nm, np, nx, score: sc / NS };
  }
  /* per-method extras on one row: [name] score bar · M/P/X counts · last match */
  function methodExtras(m, y, c, fs) {
    const me = M[m];
    const isCur = m === sim.indexCursor;
    if (c.nameX != null) text(me.name, c.nameX, y + 0.5, fs * 0.92, 400, isCur ? '#d8d8d8' : PL.C.dim);
    const { nm, np, nx, score } = methodStats(me);
    if (c.bw > 0) {
      rect(c.scoreX, Math.round(y - 2), c.bw, 4, '#1c1c1c');
      rect(c.scoreX, Math.round(y - 2), c.bw * score, 4, me.state === 'review' ? PL.rgba(PL.C.pink, 0.8) : '#bdbdbd');
      text(score.toFixed(2), c.scoreX + c.bw + fs * 0.6, y + 0.5, F(fs * 0.85), 400, PL.C.fg2);
    }
    const pre = `${PL.pad(nm)} / ${PL.pad(np)} / `;
    text(pre, c.mpxX, y + 0.5, F(fs * 0.85), 400, PL.C.fg2);
    text(PL.pad(nx), c.mpxX + tw(pre, F(fs * 0.85), 400), y + 0.5, F(fs * 0.85), nx ? 700 : 400, nx ? PL.C.pink : PL.C.faint);
    const ago = sim.t - lastT[m];
    text(ago < 600 ? `${ago.toFixed(ago < 10 ? 1 : 0)}s` : '—', c.agoR, y + 0.5, F(fs * 0.8), ago < 3 ? 700 : 400, ago < 3 ? '#e8e8e8' : PL.C.faint, 'right');
  }
  function sceneNumbers(gx0, px, y, fs) {
    const scanU = clamp((sim.t - cursorT) / 1.6);
    const cur = Math.min(NS - 1, Math.floor(scanU * NS));
    for (let s = 0; s < NS; s++) {
      const on = cur === s && scanU < 1;
      text(PL.pad(s + 1), gx0 + s * px + px / 2, y, F(fs * 0.72), on ? 700 : 400, on ? '#e8e8e8' : PL.C.faint, 'center');
    }
  }
  /* column coverage: matched (grey) / mismatched (pink) methods per scene, aligned to the cells */
  function drawCoverage(gx0, px, sq, cy0, ch, fs) {
    // the label sits left of the bars when there is room, otherwise above them
    if (lwid('COVERAGE', F(fs * 0.8)) < gx0 - fs * 0.6) label('COVERAGE', 0, cy0 + ch * 0.5, F(fs * 0.8), PL.C.dim);
    else label('COVERAGE', 0, cy0 - fs * 0.9, F(fs * 0.8), PL.C.dim);
    for (let s = 0; s < NS; s++) {
      let n = 0, x = 0; for (let m = 0; m < NM; m++) { if (M[m].kind[s] === 2) n++; else if (M[m].kind[s] === 3) x++; }
      const cx = gx0 + s * px + (px - sq) / 2;
      const hm = (n / NM) * ch, hx = (x / NM) * ch;
      const bw2 = Math.max(2, Math.round(sq * 0.45)), bx2 = Math.round(cx + (sq - bw2) / 2);
      rect(bx2, Math.round(cy0 + ch - hm), bw2, Math.round(hm), '#8a8a8a');
      rect(bx2, Math.round(cy0 + ch - hm - hx - (x ? 2 : 0)), bw2, Math.round(hx), PL.rgba(PL.C.pink, 0.8));
      rect(Math.round(cx), Math.round(cy0 + ch), sq, 1, '#2a2a2a');
      text(String(n), cx + sq / 2, cy0 + ch + fs * 0.8, F(fs * 0.72), 400, PL.C.faint, 'center');
    }
  }
  function drawLegend(x0, ly, sq, fs, right, rightX) {
    const items = [['empty', cellFill(0, 0.5, 0, 0)], ['partial', cellFill(1, 0.5, 0, 0)], ['match', cellFill(2, 0.9, 0, 0)], ['mismatch', cellFill(3, 0.9, 0, 0)]];
    let lx = x0;
    for (const [nm, col] of items) {
      rect(lx, Math.round(ly - sq / 2), sq, sq, col);
      text(nm, lx + sq + fs * 0.5, ly + 0.5, F(fs * 0.8), 400, PL.C.dim);
      lx += sq + fs * 0.5 + tw(nm, F(fs * 0.8), 400) + fs * 1.8;
    }
    if (right && rightX - tw(right, F(fs * 0.8), 400) > lx) text(right, rightX, ly + 0.5, F(fs * 0.8), 400, PL.C.faint, 'right');
  }
  /* recent match events (newest first) in [x0, x0 + w] from y0 down to y1 */
  function drawRecent(x0, y0, w, y1, fs, sq) {
    label('RECENT MATCH EVENTS', x0, y0, F(fs * 0.85), PL.C.dim);
    const lh = fs * 1.7;
    const n = Math.max(0, Math.floor((y1 - y0 - lh * 0.5) / lh));
    const list = recent.slice(-n).reverse();
    const valW = tw('0.000', F(fs * 0.82), 400);
    for (let k = 0; k < list.length; k++) {
      const e = list[k];
      const y = y0 + lh * 0.9 + k * lh;
      const top = k === 0 && sim.t - e.t < 2;
      text(`-${(sim.t - e.t).toFixed(1)}s`.padStart(7), x0, y, F(fs * 0.82), 400, PL.C.faint);
      text(M[e.method].id, x0 + fs * 4.6, y, fs * 0.9, top ? 800 : 500, top ? '#f4f4f4' : PL.C.fg2);
      text(`S${PL.pad(e.scene + 1)}`, x0 + fs * 7.4, y, fs * 0.9, 400, PL.C.dim);
      rect(Math.round(x0 + fs * 10.4), Math.round(y - sq * 0.35), Math.round(sq * 0.7), Math.round(sq * 0.7), cellFill(e.kind, e.value, 0, 0));
      const word = e.kind === 2 ? 'match' : e.kind === 3 ? 'mismatch' : 'partial';
      text(word, x0 + fs * 11.6, y, F(fs * 0.85), e.kind === 3 ? 700 : 400, e.kind === 3 ? PL.C.pink : e.kind === 2 ? PL.C.fg2 : PL.C.dim);
      if (x0 + fs * 11.6 + tw('mismatch', F(fs * 0.85), 700) + fs < x0 + w - valW) text(e.value.toFixed(3), x0 + w, y, F(fs * 0.82), 400, PL.C.dim, 'right');
    }
  }

  /* landscape: grid + per-method columns, coverage, legend | recent-match log at the right.
     portrait (phone / tall overlay): grid, coverage, legend, a method table, then the log. */
  function drawExpanded(w, h) {
    const portrait = w < 560 || w / h < 0.8;
    if (portrait) return drawExpandedPortrait(w, h);
    const fs = clamp(h / 60, 9.5, 12.5);
    const hh = Math.round(fs * 2.8);
    const gridH = Math.round(h * 0.7);
    const rp = (gridH - hh) / NM;
    const logW = Math.round(clamp(w * 0.24, 220, 340));
    const tw0 = w - logW - 28;
    const nameX = fs * 3.6;
    const gx0 = nameX + tw('neural_projection', fs * 0.92, 400) + fs * 1.8;
    const sx = tw0 - tw('review', fs, 800);
    const agoR = sx - fs * 1.4;
    const mpxX = agoR - fs * 4.2 - tw('00 / 00 / 00', F(fs * 0.85), 400);
    const bw = fs * 7;
    const scoreX = mpxX - fs * 1.8 - bw - fs * 3.2;
    const px = Math.min((scoreX - fs * 2 - gx0) / NS, rp * 1.35);
    const sq = Math.max(4, Math.round(Math.min(rp, px) * 0.66));
    const lfs = F(fs * 0.85);
    label('METHOD', 0, hh * 0.35, lfs, PL.C.dim);
    label('REFERENCE SCENE INDEX', gx0 + (px - sq) / 2, hh * 0.35, lfs, PL.C.dim);
    label('SCORE', scoreX, hh * 0.35, lfs, PL.C.dim);
    label('M / P / X', mpxX, hh * 0.35, lfs, PL.C.dim);
    label('LAST', agoR, hh * 0.35, lfs, PL.C.dim, 'right');
    label('STATE', sx, hh * 0.35, lfs, PL.C.dim);
    sceneNumbers(gx0, px, hh * 0.78, fs);
    drawGrid({ x0: 0, w: tw0, top: hh, rp, gx: gx0, px, sq, fs, lx: 0, sx, ex: true });
    const cols = { nameX, scoreX, bw, mpxX, agoR };
    for (let m = 0; m < NM; m++) methodExtras(m, hh + (m + 0.5) * rp, cols, fs);
    const cy0 = hh + NM * rp + fs * 1.0;
    drawCoverage(gx0, px, sq, cy0, Math.max(14, h - cy0 - fs * 4.2), fs);
    drawLegend(0, h - fs * 0.9, sq, fs, 'cell = scene pair (s, s+14) · 28 reference scenes', tw0);
    const rx = w - logW;
    rect(rx - 14, 0, 1, h, '#1c1c1c');
    drawRecent(rx, hh * 0.35, logW, h, fs, sq);
  }
  function drawExpandedPortrait(w, h) {
    const fs = clamp(Math.min(w / 34, h / 62), 9, 11.5);
    const lfs = F(fs * 0.85);
    const hh = Math.round(fs * 2.8);
    const rp = clamp((h * 0.4 - hh) / NM, fs * 1.25, fs * 2);
    const idW = tw('M00', fs, 800);
    const sw = tw('review', fs, 800);
    const gx0 = Math.max(idW, lwid('ID', lfs)) + fs * 1.2;
    const px = Math.min((w - sw - fs * 1.2 - gx0) / NS, rp * 1.4);
    const sx = Math.min(w - sw, gx0 + NS * px + fs * 1.6);   // STATE follows the grid on wide overlays
    const sq = Math.max(4, Math.round(Math.min(rp, px) * 0.66));
    label('ID', 0, hh * 0.35, lfs, PL.C.dim);
    const gh = ['REFERENCE SCENE INDEX', 'SCENE INDEX', 'SCENES'].find((s) => lwid(s, lfs) <= sx - gx0 - fs) || '';
    label(gh, gx0 + (px - sq) / 2, hh * 0.35, lfs, PL.C.dim);
    label('STATE', sx, hh * 0.35, lfs, PL.C.dim);
    sceneNumbers(gx0, px, hh * 0.78, fs);
    drawGrid({ x0: 0, w, top: hh, rp, gx: gx0, px, sq, fs, lx: 0, sx, ex: true });
    let y = hh + NM * rp + fs * 2.2;
    const ch = fs * 3;
    drawCoverage(gx0, px, sq, y, ch, fs);
    y += ch + fs * 2.2;
    drawLegend(0, y, sq, fs);
    y += fs * 1.3;
    text('cell = scene pair (s, s+14) of 28 scenes', 0, y, F(fs * 0.8), 400, PL.C.faint);
    y += fs * 1.6;
    // method table: id · name · score · M/P/X · last
    rect(0, Math.round(y), w, 1, '#1c1c1c');
    y += fs * 1.2;
    const agoR = w;
    const mpxX = agoR - fs * 3.8 - tw('00 / 00 / 00', lfs, 400);
    const bw = Math.min(fs * 5, Math.max(0, mpxX - fs * 3.6 - fs * 12));
    const scoreX = mpxX - fs * 3.6 - bw;
    const nameX = idW + fs * 0.8;
    const showName = scoreX - nameX > tw('vorticity_conf', fs * 0.92, 400);
    label('METHOD', 0, y, lfs, PL.C.dim);
    if (bw > 10) label('SCORE', scoreX, y, lfs, PL.C.dim);
    label('M / P / X', mpxX, y, lfs, PL.C.dim);
    label('LAST', agoR, y, lfs, PL.C.dim, 'right');
    const lh = fs * 1.45;
    y += lh;
    for (let m = 0; m < NM; m++) {
      const yy = y + m * lh;
      const isCur = m === sim.indexCursor;
      if (isCur) rect(0, Math.round(yy - lh / 2), w, Math.round(lh), '#1a1a1a');
      text(M[m].id, 0, yy + 0.5, fs, isCur ? 800 : 400, isCur ? '#f4f4f4' : PL.C.fg2);
      methodExtras(m, yy, { nameX: showName ? nameX : null, scoreX, bw: bw > 10 ? bw : 0, mpxX, agoR }, fs);
    }
    y += NM * lh + fs * 0.6;
    if (h - y > fs * 5) {
      rect(0, Math.round(y), w, 1, '#1c1c1c');
      drawRecent(0, y + fs * 1.2, w, h, fs, sq);
    }
  }

  /* ------------------------------------------------------------ footer (live DOM, updated on change only) */
  let fScenes, fMatched, fReview, fTail, fEl;
  function buildFoot(foot) {
    foot.textContent = '';
    fScenes = PL.el('b', null, foot); foot.appendChild(document.createTextNode(' scenes / '));
    fMatched = PL.el('b', null, foot); foot.appendChild(document.createTextNode(' matched / '));
    fReview = PL.el('b', 'rv', foot); fTail = foot.appendChild(document.createTextNode(' further review'));
    fEl = foot;
    if (!document.getElementById('css-index')) {
      const st = document.createElement('style');
      st.id = 'css-index';
      st.textContent = '[data-panel="index"] > .pf{color:#cfcfcf;font-weight:700;letter-spacing:.04em}' +
        '[data-panel="index"] > .pf b{color:#f2f2f2;font-weight:800}' +
        '[data-panel="index"] > .pf b.rv{color:var(--pink)}' +
        '[data-panel="index"] canvas.fill{cursor:crosshair}';
      document.head.appendChild(st);
    }
  }
  let shownS = -1, shownM = -1, shownR = -1, shownW = -1, shownEx = null;
  function updateFoot(api) {
    let matched = 0, review = 0;
    for (let m = 0; m < NM; m++) { if (M[m].state === 'review') review++; else matched++; }
    if (sim.scenes === shownS && matched === shownM && review === shownR && cv.w === shownW && api.expanded === shownEx) return;
    shownS = sim.scenes; shownM = matched; shownR = review; shownW = cv.w; shownEx = api.expanded;
    fScenes.textContent = String(sim.scenes);
    fMatched.textContent = String(matched);
    fReview.textContent = String(review);
    // narrow panels: fall back to the short tail instead of an ellipsis
    fTail.textContent = ' further review';
    if (fEl.scrollWidth > fEl.clientWidth + 1) fTail.textContent = ' review';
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
  let setMeta = null, metaMe = null, metaW = -1, metaEx = null;

  PL.panel('index', {
    fps: 30,
    init(api) {
      cv = PL.panelCanvas(api.body);
      setMeta = metaFitter(api);
      buildFoot(api.foot);
      // pre-session log: the sim's warm-up emits nothing, so reconstruct recent match events
      // from cells that are already decided (deterministic, newest last)
      {
        const r = PL.mulberry32(0x1d3c);
        const ev = [];
        // validation outcomes arrive every ~4–8 s (review jobs x 80 % match), so ~50 over 5 min
        let tt = sim.t - 2 - r() * 4;
        for (let k = 0; k < 64 && ev.length < 52; k++) {
          const m = Math.floor(r() * NM), s = Math.floor(r() * NS);
          tt -= 2.5 + r() * 7;
          if (M[m].kind[s] === 0) continue;
          ev.push({ t: tt, method: m, scene: s, value: M[m].cells[s], kind: M[m].kind[s] });
        }
        ev.sort((a, b) => a.t - b.t);
        for (const e of ev) { recent.push(e); lastT[e.method] = Math.max(lastT[e.method], e.t); }
      }
      PL.bus.on('match', (e) => {
        lastT[e.method] = sim.t;
        recent.push({ t: sim.t, method: e.method, scene: e.scene, value: e.value, kind: e.kind != null ? e.kind : M[e.method].kind[e.scene] });
        if (recent.length > 60) recent.shift();
      });
      PL.bus.on('select', (e) => { busSel = e && typeof e.paper === 'number' ? e.paper : -1; });
      PL.bus.on('hover', (e) => { busHov = e && typeof e.paper === 'number' ? e.paper : -1; });
      // offsetX/Y are canvas-relative: no layout read per mouse move
      const cellAt = (ev) => {
        if (!hit.ok) return null;
        const m = Math.floor((ev.offsetY - hit.gy) / hit.rp), s = Math.floor((ev.offsetX - hit.gx) / hit.px);
        return m < 0 || m >= NM || s < 0 || s >= NS ? null : { m, s };
      };
      let hovEmit = -1;
      cv.canvas.addEventListener('mousemove', (ev) => {
        hovCell = cellAt(ev);
        const p = hovCell ? paperFor(hovCell.m, hovCell.s) : -1;
        // only cells some paper uses are clickable (they cross-link that paper)
        cv.canvas.style.cursor = p >= 0 ? 'pointer' : hovCell ? 'default' : '';
        if (p !== hovEmit) { hovEmit = p; PL.bus.emit('hover', { paper: p, source: 'index' }); }
      });
      cv.canvas.addEventListener('mouseleave', () => { hovCell = null; if (hovEmit !== -1) { hovEmit = -1; PL.bus.emit('hover', { paper: -1, source: 'index' }); } });
      cv.canvas.addEventListener('click', (ev) => {
        const c = cellAt(ev); if (!c) return;
        const p = paperFor(c.m, c.s);
        if (p < 0) return;                              // no paper on this cell: nothing to select
        PL.bus.emit('select', { paper: p === selPaper() ? -1 : p, source: 'index' });   // again -> clear
        api.invalidate();
      });
    },
    expand(on, api) { api.invalidate(); },
    frame(dt, t, api) {
      if (sim.indexCursor !== lastCursor) { lastCursor = sim.indexCursor; cursorT = sim.t; }
      // glide the cursor bar (wraps from M11 back to M01 with a quick jump)
      if (Math.abs(curY - sim.indexCursor) > 3) curY = sim.indexCursor;
      curY = dt > 0 ? PL.damp(curY, sim.indexCursor, 14, dt) : curY;
      ctx = cv.ctx; curFont = '';
      const w = cv.w, h = cv.h;
      ctx.clearRect(0, 0, w, h);
      ctx.textBaseline = 'middle';
      if (api.expanded) drawExpanded(w, h); else drawDeck(w, h);
      updateFoot(api);
      const me = M[sim.indexCursor];
      if (me !== metaMe || w !== metaW || api.expanded !== metaEx) {
        metaMe = me; metaW = w; metaEx = api.expanded;
        setMeta([`${me.id} · ${me.name}`, `cursor ${me.id}`, me.id], w);
      }
    },
  });
})();
