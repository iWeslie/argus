/* =====================================================================
   ARGUS — panel: INVESTIGATION FEED
   A live log of what the agents are doing. Each 'log' event from the sim
   becomes a row: seq (faint) · verb (role-tinted) · text. The newest row is
   bold white and types itself in behind a short scramble head; older rows
   step down through the grey ramp; new rows push the list up with a damped
   slide while the outgoing top row dissolves into glyphs.
   Verbs are tinted with the agents' role colours (PL.DATA.ROLE_COLOR) at
   weight 400; only the newest row is bold.
   Hover a row -> 'hover' {paper} (transient); click -> 'select' {paper}
   (click the selected paper's row again to clear). The selected paper
   (PL.stage.selected, persists until cleared) puts the feed in focus mode:
   its rows keep full tone + a pink gutter tick, every other row steps back.
   Expanded: timestamps, agent + paper + stage columns, rate histogram,
   verb mix, and a detail line for the hovered / newest paper. Portrait
   (phone / tall overlay): stacked header, mm:ss timestamps, no agent /
   stage / title columns.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const { clamp, lerp } = PL;

  const GLY = '01<>/\\=+*#%_:;[]{}|~^-';
  /* verb tint = the role colour the agents panel uses for that role (UI in the grey fg2, never the
     model lavender); built in init() once the CSS colours are read */
  const VERB = {};
  let VERB_DEF = { rgb: [150, 150, 150] };
  function buildVerbColors() {
    const RC = PL.DATA.ROLE_COLOR || {};
    const rgbOf = (hex) => PL.hexToRgb(hex).map((c) => Math.round(c * 255));
    VERB.read = { rgb: rgbOf(RC.read || '#b9d4c5') };
    VERB.build = { rgb: rgbOf(RC.build || '#e6c3c8') };
    VERB.check = { rgb: rgbOf(RC.review || '#e9a5b0') };
    VERB.ui = { rgb: rgbOf(PL.C.fg2 || '#bcbcbc') };
    VERB_DEF = { rgb: rgbOf(PL.C.dim || '#7c7c7c') };
  }
  const VERB_A = 0.75;      // verb tint alpha (older rows dim further with the age ramp)
  const FOCUS_DIM = 0.38;   // alpha of rows that are not the selected paper's (focus mode)
  const VERB_ORDER = ['build', 'check', 'read', 'ui'];
  const CPS = 68;           // typing speed of the newest row (chars / s)
  const MAXL = 140;         // rows kept locally

  const S = {
    api: null, cv: null, ctx: null, L: null,
    lines: [], offset: -0, lastReal: -0,
    hoverIdx: -1, hoverPaper: -1, mouseY: -1, mouseIn: false,
    sel: -1, extHover: -1, focus: -0, times: [], meta: '', dispatch: null, held: [], holdT: -0,
    needs: true, metaAcc: 1.5,
    rowY: [], pulsing: false, setMeta: null, flip: false, wasSliding: false,   // rowY: pooled [idx, y] pairs of the rows drawn last frame
  };
  const ROWP = [];

  /* colour strings are cached (alpha quantised to 1/255): the feed sets several per row per frame */
  const RGBA_C = new Map();
  function rgbaI(r, g, b, a) {
    const k = (r << 16) | (g << 8) | b;
    let m = RGBA_C.get(k);
    if (m === undefined) { m = new Array(256); RGBA_C.set(k, m); }
    const q = a <= 0 ? 0 : a >= 1 ? 255 : Math.round(a * 255);
    return m[q] || (m[q] = `rgba(${r},${g},${b},${(q / 255).toFixed(3)})`);
  }
  const rgba = (c, a) => rgbaI(c[0] | 0, c[1] | 0, c[2] | 0, a);
  /** verb tint scaled by vf (same integer channels as before, no per-row array) */
  const rgbaS = (c, vf, a) => rgbaI((c[0] * vf) | 0, (c[1] * vf) | 0, (c[2] * vf) | 0, a);
  const grey = (v, a = 1) => { const c = Math.round(clamp(v) * 255); return rgbaI(c, c, c, a); };
  const PKEY = [];
  const pkey = (i) => PKEY[i] || (PKEY[i] = 'paper:' + i);
  const hash = (i, s) => { let h = Math.imul(i ^ Math.imul(s, 0x27d4eb2d), 0x85ebca6b); h ^= h >>> 13; h = Math.imul(h, 0xc2b2ae35); h ^= h >>> 16; return (h >>> 0) / 4294967296; };
  const glyph = (k) => GLY[Math.floor(Math.random() * GLY.length + k) % GLY.length];
  /* line timestamps are on the one session clock (PL.uptime, the header UPTIME); wall-clock time
     of day appears only in the header */
  const upAt = (simT) => (PL.uptimeAt ? PL.uptimeAt(simT) : PL.time.real - Math.max(0, PL.time.t - simT));
  const clock = (up) => `${PL.hhmmss(up)}.${Math.floor((up % 1) * 10)}`;
  const expo = (v) => { if (!(v > 0)) return '—'; const e = Math.floor(Math.log10(v)); return (v / Math.pow(10, e)).toFixed(1) + 'e' + e; };

  function wrap(src, born) {
    return { seq: src.seq, verb: src.verb, text: src.text, paper: src.paper, t: src.t, born, up: upAt(src.t), agent: -1, demoted: -1e9, tr: '', trMax: -1 };
  }

  /* ------------------------------------------------------------ layout */
  function layout() {
    const { cv, ctx, api } = S;
    const w = cv.w, h = cv.h, ex = api.expanded;
    const portrait = ex && (w < 560 || w / h < 0.8);
    const L = { ex, w, h, portrait };
    if (ex) {
      L.lh = clamp(h / 38, 15, 19);
      L.fs = clamp(L.lh * 0.66, 10, 12);
      L.hdr = portrait ? 160 : 74; L.colHdr = 22; L.detail = portrait ? 50 : 34;
      L.top0 = L.hdr + L.colHdr; L.bottom = h - L.detail;
    } else {
      L.lh = clamp(h / 12.4, 8.6, 12.5);
      // never let the font get so big that the action text loses its tail on narrow panels
      L.fs = Math.min(clamp(L.lh * 0.87, 7.4, 10), Math.max(7, w / 45 / 0.6));
      L.lh = Math.min(L.lh, Math.max(8.6, L.fs * 1.5));
      L.top0 = 0; L.bottom = h;
    }
    L.n = Math.max(1, Math.floor((L.bottom - L.top0) / L.lh));
    L.top = L.bottom - L.n * L.lh;
    ctx.font = PL.font(L.fs, 400);
    L.cw = ctx.measureText('0000000000').width / 10;
    L.chars = Math.floor(w / L.cw);
    const cw = L.cw;
    // the full column set needs ~78 chars (time … action); narrower overlays (phone) use mm:ss and
    // drop agent / stage / title. Tall-but-wide overlays (tablet) keep the full rows under the
    // stacked header.
    L.shortCols = ex && L.chars < 78;
    if (L.shortCols) {
      // phone: mm:ss time, seq, verb, paper, action (agent / stage / title dropped)
      L.cols = { time: 0, seq: 6.5 * cw, verb: 10.5 * cw, paper: 16.5 * cw, text: 22 * cw };
      L.textMax = Math.max(8, L.chars - 23);
      L.titleMax = 0;
    } else if (ex) {
      L.cols = { time: 0, seq: 13 * cw, verb: 18 * cw, agent: 25 * cw, paper: 30 * cw, stage: 35 * cw, text: 45 * cw, title: 77 * cw };
      L.textMax = 31;
      L.titleMax = Math.max(0, L.chars - 77);
    } else {
      const tight = w / cw < 52;
      L.cols = tight ? { seq: 0, verb: 4.3 * cw, text: 10.8 * cw } : { seq: 0, verb: 5.5 * cw, text: 12.5 * cw };
      L.showPid = L.chars >= 47;
      L.textMax = Math.max(6, Math.floor((w - L.cols.text) / cw) - (L.showPid ? 5 : 0));
    }
    S.L = L;
  }

  /* ------------------------------------------------------------ data */
  const VERB_ROLE = { read: 'read', build: 'build', check: 'review', ui: 'UI' };
  function roleAgent(ln) {
    if (ln._ag != null) return ln._ag;
    const role = VERB_ROLE[ln.verb];
    const group = role ? PL.sim.agents.filter((a) => a.role === role) : [];
    // the agent of that role working this paper if there is one, else a stable pick from the group
    const on = group.find((a) => a.paper === ln.paper);
    ln._ag = on ? on.i : group.length ? group[(Number(ln.seq) || 0) % group.length].i : -1;
    return ln._ag;
  }
  /* While the pointer rests on a row the list holds still (log-viewer scroll lock) so the row
     under the cursor stays put; lines that arrive meanwhile are queued and slide in on release. */
  function onLog(src) {
    // trimmed here, not only in frame(): a hidden panel (cinema, below the fold) gets no frames
    const t = PL.time.t;
    S.times.push(t);
    while (S.times.length && S.times[0] < t - 120) S.times.shift();
    const d = S.dispatch;
    const agent = d && d.paper === src.paper && Math.abs(d.t - PL.sim.t) < 1e-6 ? d.agent : -1;
    if (S.mouseIn && S.hoverIdx >= 0 && S.api.visible !== false && S.held.length < 40) {
      S.held.push({ src, agent });
      if (!S.holdT) S.holdT = PL.time.real;
      S.metaAcc = 1; S.needs = true;
      return;
    }
    pushLine(src, agent);
  }
  function pushLine(src, agent) {
    const now = PL.time.real;
    const prev = S.lines[S.lines.length - 1];
    if (prev) prev.demoted = now;
    const ln = wrap(src, now);
    ln.agent = agent;
    S.lines.push(ln);
    if (S.lines.length > MAXL) {
      const cut = S.lines.length - MAXL;
      S.lines.splice(0, cut);
      if (S.hoverIdx >= 0) S.hoverIdx = Math.max(-1, S.hoverIdx - cut); // keep pointing at the same line
    }
    // the list only slides once it is full (an under-full list grows downward, see draw())
    if (!S.L || S.lines.length > S.L.n) S.offset = Math.min(S.offset + 1, 4);
    S.needs = true;
  }
  function release() {
    const h = S.held;
    S.held = []; S.holdT = 0; S.metaAcc = 1;
    for (const it of h) pushLine(it.src, it.agent);
  }

  function rate() {
    const t = PL.time.t, win = 10;
    let n = 0;
    for (let i = S.times.length - 1; i >= 0 && S.times[i] > t - win; i--) n++;
    while (S.times.length && S.times[0] < t - 120) S.times.shift();
    return n / win;
  }

  /* ------------------------------------------------------------ drawing helpers */
  const RT = { body: '', head: '', typed: 0, full: true };   // reused result
  function rowText(ln, k, now, maxChars, exiting) {
    let txt = ln.text;
    if (txt.length > maxChars) {
      // truncated text cached on the line (it was rebuilt for every row every frame)
      if (ln.trMax !== maxChars) { ln.trMax = maxChars; ln.tr = txt.slice(0, Math.max(1, maxChars - 1)) + '…'; }
      txt = ln.tr;
    }
    let typed = txt.length, head = '';
    if (k === 0) {
      const el = now - ln.born - 0.05;
      typed = clamp(Math.floor(el * CPS), 0, txt.length);
      if (typed < txt.length) {
        const nh = Math.min(3, txt.length - typed);
        for (let i = 0; i < nh; i++) head += txt[typed + i] === ' ' ? ' ' : glyph(i);
      }
    }
    let body = typed >= txt.length ? txt : txt.slice(0, typed);
    if (exiting > 0) {
      const seed = (Number(ln.seq) || 0) * 31 + ((now * 20) | 0);
      let s = '';
      for (let i = 0; i < body.length; i++) {
        const c = body[i];
        s += c !== ' ' && hash(i, Number(ln.seq) || 7) < exiting * 0.9 ? GLY[(hash(i, seed) * GLY.length) | 0] : c;
      }
      body = s;
    }
    RT.body = body; RT.head = head; RT.typed = typed; RT.full = typed >= txt.length;
    return RT;
  }

  const clockShort = (up) => PL.mmss(up % 3600);
  function draw() {
    const { ctx, L, api } = S;
    const now = PL.time.real;
    const { w, h, lh, cw, fs } = L;
    const sim = PL.sim;
    const focusOn = S.sel >= 0;
    ctx.clearRect(0, 0, w, h);
    ctx.textBaseline = 'alphabetic';
    const base = lh * 0.72;

    if (L.ex) drawHeader();

    ctx.save();
    ctx.beginPath(); ctx.rect(0, L.top - 1, w, L.bottom - L.top + 1); ctx.clip();

    const n = S.lines.length;
    const fontN = PL.font(fs, 400), fontB = PL.font(fs, 700);
    const rowsDrawn = L.n + 2;
    let nRow = 0;
    // fewer lines than rows (a tall overlay early in the session): terminal-style, the list fills
    // from the top and new rows appear under the last one; the slide only runs once it scrolls
    const under = Math.max(0, L.n - n);
    const off = n <= L.n ? 0 : S.offset;
    for (let k = 0; k < rowsDrawn && k < n; k++) {
      const idx = n - 1 - k;
      const ln = S.lines[idx];
      const y = L.bottom - (k + 1 + under) * lh + off * lh;
      if (y + lh < L.top - 0.5) break;
      if (y > L.bottom) continue;
      const rp = ROWP[nRow] || (ROWP[nRow] = [0, 0]);
      rp[0] = idx; rp[1] = y; S.rowY[nRow++] = rp;
      // fade + dissolve as the row leaves through the top edge
      const exiting = y < L.top ? clamp((L.top - y) / lh) : 0;
      const isSel = S.sel >= 0 && ln.paper === S.sel;
      const isHover = idx === S.hoverIdx || (S.extHover >= 0 && ln.paper === S.extHover);
      // focus mode: with a paper selected, its rows keep their tone and the rest step back
      const alpha = (1 - exiting) * (focusOn && !isSel && !isHover ? (k === 0 ? 0.6 : FOCUS_DIM) : 1);
      // age ramp: newest bold white, then a slow step down the greys
      const age = k === 0 ? 0 : (k - 1) / Math.max(1, L.n - 2);
      const demote = Math.exp(-(now - ln.demoted) / 0.22);
      let tv = k === 0 ? 0.96 : lerp(0.72, 0.38, age);
      if (k === 1) tv = lerp(tv, 0.96, demote);
      const vf = k === 0 ? 1 : lerp(0.92, 0.5, age);
      const va = (k === 0 ? 1 : VERB_A) * alpha;
      // shared event pulse (PL.pulseV 'paper:<i>': dispatch / land / outcome of this paper) — the
      // paper's rows answer in the same instant as the stage fiber, the agent row and the bus lane
      const pv = ln.paper >= 0 && PL.pulseV ? PL.pulseV(pkey(ln.paper)) : 0;

      // row bands: hover, selection, arrival flash
      const flash = k === 0 ? Math.exp(-(now - ln.born) / 0.9) : 0;
      if (isHover || isSel || flash > 0.02) {
        const a = isHover ? 0.06 : isSel ? 0.035 : 0.05 * flash;
        ctx.fillStyle = isSel && !isHover ? rgbaI(233, 165, 176, a) : rgbaI(255, 255, 255, a);
        ctx.fillRect(0, y + 0.5, w, lh - 1);
      }
      if (isSel) { ctx.fillStyle = PL.rgba(PL.C.pink || '#e9a5b0', 0.85 * alpha); ctx.fillRect(0, y + 1.5, 2, lh - 3); }

      const yb = y + base;
      const v = VERB[ln.verb] || VERB_DEF;
      if (L.ex) {
        ctx.font = fontN;
        ctx.fillStyle = grey(k === 0 ? 0.6 : 0.34, alpha);
        ctx.fillText(L.shortCols ? clockShort(ln.up) : clock(ln.up), L.cols.time + (isSel ? 4 : 0), yb);
        ctx.fillStyle = grey(k === 0 ? 0.55 : 0.3, alpha);
        ctx.fillText(ln.seq, L.cols.seq, yb);
        ctx.font = k === 0 ? fontB : fontN;
        ctx.fillStyle = rgbaS(v.rgb, vf, va);
        ctx.fillText(ln.verb, L.cols.verb, yb);
        ctx.font = fontN;
        // dispatch lines carry their agent; ambient sub-steps are attributed to the role's agent group
        if (L.cols.agent != null) {
          const ag = ln.agent >= 0 ? ln.agent : roleAgent(ln);
          ctx.fillStyle = grey(ln.agent >= 0 ? 0.62 : 0.32, alpha);
          ctx.fillText(ag >= 0 ? 'A' + PL.pad(ag + 1) : ' ··', L.cols.agent, yb);
        }
        const p = ln.paper >= 0 ? sim.papers[ln.paper] : null;
        ctx.fillStyle = isSel ? PL.rgba(PL.C.pink, alpha) : grey(lerp(0.55, 0.96, pv), Math.max(alpha, pv * (1 - exiting)));
        ctx.fillText(p ? p.id : '—', L.cols.paper, yb);
        if (p && L.cols.stage != null) {
          const st = p.status;
          ctx.fillStyle = st === 'done' ? (p.result === 'review' ? PL.rgba(PL.C.pink, 0.8 * alpha) : PL.rgba(PL.C.green, 0.7 * alpha)) : grey(0.42, alpha);
          ctx.fillText(st === 'done' ? (p.result === 'review' ? 'review' : 'match') : st, L.cols.stage, yb);
        }
        const r = rowText(ln, k, now, L.textMax, exiting);
        ctx.font = k === 0 ? fontB : fontN;
        ctx.fillStyle = grey(tv, alpha);
        ctx.fillText(r.body, L.cols.text, yb);
        if (r.head) { ctx.font = fontN; ctx.fillStyle = grey(0.4, alpha); ctx.fillText(r.head, L.cols.text + r.typed * cw, yb); }
        if (p && L.titleMax > 8) {
          ctx.font = fontN;
          ctx.fillStyle = grey(isHover ? 0.5 : 0.24, alpha);
          let tt = p.title;
          if (tt.length > L.titleMax) tt = tt.slice(0, L.titleMax - 1) + '…';
          ctx.fillText(tt, L.cols.title, yb);
        }
      } else {
        ctx.font = fontN;
        // the paper id carries the pulse; without a paper column the sequence number does
        const spv = L.showPid ? 0 : pv;
        ctx.fillStyle = isSel ? PL.rgba(PL.C.pink, 0.9 * alpha) : grey(lerp(k === 0 ? 0.5 : 0.3, 0.92, spv), Math.max(alpha, spv * (1 - exiting)));
        ctx.fillText(ln.seq, L.cols.seq + (isSel ? 3 : 0), yb);
        ctx.font = k === 0 ? fontB : fontN;
        ctx.fillStyle = rgbaS(v.rgb, vf, va);
        ctx.fillText(ln.verb, L.cols.verb, yb);
        const r = rowText(ln, k, now, L.textMax, exiting);
        ctx.font = k === 0 ? fontB : fontN;
        ctx.fillStyle = grey(isHover ? Math.max(tv, 0.9) : tv, alpha);
        ctx.fillText(r.body, L.cols.text, yb);
        if (r.head) { ctx.font = fontN; ctx.fillStyle = grey(0.42, alpha); ctx.fillText(r.head, L.cols.text + r.typed * cw, yb); }
        if (L.showPid && ln.paper >= 0 && (r.full || k > 0)) {
          ctx.font = fontN;
          ctx.textAlign = 'right';
          ctx.fillStyle = isSel ? PL.rgba(PL.C.pink, alpha) : grey(lerp(isHover ? 0.6 : k === 0 ? 0.42 : 0.22, 0.92, pv), Math.max(alpha, pv * (1 - exiting)));
          ctx.fillText(sim.papers[ln.paper].id, w, yb);
          ctx.textAlign = 'left';
        }
      }
    }
    ctx.restore();
    if (S.rowY.length !== nRow) S.rowY.length = nRow;

    if (L.ex) drawDetail();
  }

  /* expanded: rate histogram, verb mix, totals, column labels.
     landscape: histogram | verb mix | totals in one band; portrait: the three stacked */
  function counts() {
    const st = PL.sim.stats || {};
    if (typeof st.busy === 'number') return st.busy;
    return PL.sim.agents.filter((a) => a.state === 'dispatch' || a.state === 'working').length;
  }
  function drawHeader() {
    const { ctx, L } = S;
    const { w } = L;
    const P = L.portrait;
    const t = PL.time.t;
    const lab = PL.font(8, 500);
    const setLS = (v) => { if ('letterSpacing' in ctx) ctx.letterSpacing = v; };
    // geometry
    const bw = P ? Math.max(3, Math.min(6, Math.floor(w / 45))) : 6, bh = 40, y0 = 58;
    const mixX = P ? 0 : 340, mixLabY = P ? 80 : 10, mixBarY = P ? 88 : 22, mixLegY = P ? 112 : 48;
    const totLabY = P ? 132 : 10, totValY = P ? 154 : 40;
    ctx.font = lab; setLS('0.1em');
    ctx.fillStyle = grey(0.42);
    // window adapts to how much history exists (30 / 60 / 90 s), 45 bins
    const first = S.times.length ? S.times[0] : t;
    const span = clamp(Math.ceil((t - first) / 30) * 30, 30, 90), bs = span / 45;
    ctx.fillText(`LINES / ${bs.toFixed(bs < 1 ? 2 : 0)} S · LAST ${span} S`, 0, 10);
    ctx.fillText('VERB MIX · WINDOW', mixX, mixLabY);
    setLS('0px');
    const bins = new Float32Array(45);
    for (const tt of S.times) { const b = Math.floor((t - tt) / bs); if (b >= 0 && b < 45) bins[44 - b]++; }
    let mx = 2; for (const b of bins) mx = Math.max(mx, b);
    for (let i = 0; i < 45; i++) {
      const hgt = Math.max(1, (bins[i] / mx) * bh);
      ctx.fillStyle = i === 44 ? grey(0.92) : grey(lerp(0.22, 0.6, i / 44));
      ctx.fillRect(i * bw, y0 - hgt, bw - (bw > 4 ? 2 : 1), hgt);
    }
    ctx.fillStyle = grey(0.18); ctx.fillRect(0, y0 + 2, 45 * bw - 2, 1);
    ctx.font = PL.font(8, 400); ctx.fillStyle = grey(0.3);
    ctx.fillText(`-${span}s`, 0, y0 + 12); ctx.textAlign = 'right'; ctx.fillText('now', 45 * bw - 2, y0 + 12); ctx.textAlign = 'left';

    // verb mix stacked bar (role colours, as in the rows)
    const cnt = {}; let tot = 0;
    for (const ln of S.lines) { cnt[ln.verb] = (cnt[ln.verb] || 0) + 1; tot++; }
    let x = mixX; const bwid = P ? w : Math.min(300, w - 340 - 260);
    if (bwid > 60) {
      for (const vb of VERB_ORDER) {
        const c = cnt[vb] || 0; if (!c) continue;
        const ww = (c / tot) * bwid;
        ctx.fillStyle = rgba((VERB[vb] || VERB_DEF).rgb, 0.75);
        ctx.fillRect(x, mixBarY, Math.max(1, ww - 2), 8);
        x += ww;
      }
      ctx.font = PL.font(9, 400);
      let lx = mixX;
      for (const vb of VERB_ORDER) {
        const c = cnt[vb] || 0;
        ctx.fillStyle = rgba((VERB[vb] || VERB_DEF).rgb, 0.85);
        const s = `${vb} ${Math.round((c / Math.max(1, tot)) * 100)}%`;
        ctx.fillText(s, lx, mixLegY);
        lx += ctx.measureText(s).width + 16;
      }
    }
    // totals: right aligned in one row (landscape) or four equal columns (portrait)
    const sim = PL.sim;
    const last = S.times.length ? t - S.times[S.times.length - 1] : 0;
    const kv = [['TOTAL', String(sim.seq)], ['RATE', rate().toFixed(2) + ' lines/s'], ['BUSY', `${counts()}/12`], ['LAST', last.toFixed(1) + ' s']];
    if (P) {
      const cwid = w / 4;
      for (let i = 0; i < kv.length; i++) {
        const xx = i * cwid;
        ctx.font = lab; setLS('0.1em'); ctx.fillStyle = grey(0.42);
        ctx.fillText(kv[i][0], xx, totLabY); setLS('0px');
        ctx.font = PL.font(13, 500); ctx.fillStyle = grey(0.9);
        let v = kv[i][1];
        if (i === 1) v = rate().toFixed(2);   // unit in the label row would not fit: number only
        ctx.fillText(v, xx, totValY);
      }
      ctx.font = PL.font(8, 400); ctx.fillStyle = grey(0.3);
      ctx.fillText('lines/s', w / 4 + ctx.measureText('RATE  ').width + 6, totLabY);
    } else {
      let rx = w;
      ctx.textAlign = 'right';
      for (let i = kv.length - 1; i >= 0; i--) {
        ctx.font = PL.font(15, 500); ctx.fillStyle = grey(0.9);
        ctx.fillText(kv[i][1], rx, 40);
        ctx.font = lab; setLS('0.1em'); ctx.fillStyle = grey(0.42);
        ctx.fillText(kv[i][0], rx, 10);
        setLS('0px');
        rx -= i === 1 ? 128 : 92;
      }
      ctx.textAlign = 'left';
    }
    // column labels
    const y = L.hdr + 14;
    ctx.font = lab; setLS('0.1em'); ctx.fillStyle = grey(0.38);
    const c = L.cols;
    [['UPTIME', c.time], ['SEQ', c.seq], ['VERB', c.verb], ['AGENT', c.agent], ['PAPER', c.paper], ['STAGE', c.stage], ['ACTION', c.text], ['SOURCE TITLE', c.title]].forEach(([s, xx]) => { if (xx != null && xx < w - 20) ctx.fillText(s, xx, y); });
    setLS('0px');
    // interaction hint / hold / focus state, right aligned on the column-label line
    const fp = S.sel >= 0 ? PL.sim.papers[S.sel] : null;
    const hint = S.held.length ? `HOLDING ${S.held.length} NEW · MOVE OFF TO RELEASE` : fp ? `FOCUS ${fp.id} · CLICK ITS ROW OR ESC TO CLEAR` : 'HOVER TO TRACE · CLICK TO SELECT';
    ctx.font = PL.font(8, 400); setLS('0.08em'); ctx.textAlign = 'right';
    ctx.fillStyle = S.held.length || fp ? PL.rgba(PL.C.pink, 0.75) : grey(0.26);
    const hintX0 = (c.title != null ? c.title : c.text + ctx.measureText('ACTION').width) + 40;
    if (hintX0 + ctx.measureText(hint).width < w) ctx.fillText(hint, w, y);
    ctx.textAlign = 'left'; setLS('0px');
    ctx.fillStyle = grey(0.16); ctx.fillRect(0, L.hdr + 19, w, 1);
  }

  function drawDetail() {
    const { ctx, L } = S;
    const y = L.h - L.detail;
    ctx.fillStyle = grey(0.16); ctx.fillRect(0, y + 6, L.w, 1);
    const ln = S.hoverIdx >= 0 ? S.lines[S.hoverIdx] : S.sel >= 0 ? { paper: S.sel } : S.lines[S.lines.length - 1];
    if (!ln || ln.paper < 0) return;
    const p = PL.sim.papers[ln.paper];
    const m = PL.sim.methods[p.method];
    ctx.font = PL.font(10, 700); ctx.fillStyle = S.sel === p.i ? PL.C.pink : grey(0.95);
    ctx.fillText(p.id, 0, y + 24);
    ctx.font = PL.font(10, 400);
    const x0 = ctx.measureText(p.id + '  ').width;
    let x = x0, yy = y + 24;
    const parts = [[p.title, 0.78], [`${p.venue} ${p.year}`, 0.5], [`arXiv:${p.arxiv}`, 0.5], [`${p.pages} pp · ${p.eqs} eqs · ${p.figs} figs`, 0.42], [`${m.id} ${m.name}`, 0.55], [`scene ${PL.pad(p.scene + 1)}/28`, 0.42], [`residual ${expo(p.residual)}`, p.result === 'review' ? -1 : 0.5], [`v${p.version}`, 0.4]];
    const sep = '  ·  ', sepW = ctx.measureText(sep).width;
    let line = 0;
    for (let k = 0; k < parts.length; k++) {
      let [s, a] = parts[k];
      let sw = ctx.measureText(s).width;
      const lead = x > x0 ? sepW : 0;   // separator before every part except a line's first
      if (x + lead + sw > L.w) {
        // portrait wraps once onto a second line; a part that still does not fit at the start of
        // a line (the title) is fitted with an ellipsis, anything later is dropped
        if (L.portrait && line === 0 && x > x0) { line = 1; x = x0; yy += 16; }
        if (x + (x > x0 ? sepW : 0) + sw > L.w) {
          if (k !== 0 && x > x0) break;
          while (s.length > 4 && ctx.measureText(s + '…').width > L.w - x) s = s.slice(0, -1);
          s += '…'; sw = ctx.measureText(s).width;
        }
      }
      if (x > x0) { ctx.fillStyle = grey(0.25); ctx.fillText(sep, x, yy); x += sepW; }
      ctx.fillStyle = a < 0 ? PL.C.pink : grey(a);
      ctx.fillText(s, x, yy);
      x += sw;
    }
  }

  /* ------------------------------------------------------------ pointer */
  function hitTest() {
    if (!S.mouseIn || !S.rowY) return -1;
    const y = S.mouseY;
    if (y < S.L.top || y > S.L.bottom) return -1;
    for (const [idx, ry] of S.rowY) if (y >= ry && y < ry + S.L.lh) return idx;
    return -1;
  }
  /* hovering a row traces that paper everywhere ('hover', transient); a click selects it
     ('select', persists until cleared: Esc, empty stage click, or clicking its row again) */
  function updateHover() {
    const idx = hitTest();
    if (idx === S.hoverIdx) return;
    S.hoverIdx = idx;
    const paper = idx >= 0 ? S.lines[idx].paper : -1;
    S.cv.canvas.style.cursor = idx >= 0 && paper >= 0 ? 'pointer' : '';
    if (paper !== S.hoverPaper) {
      S.hoverPaper = paper;
      PL.bus.emit('hover', { paper, source: 'feed' });
    }
    S.needs = true;
  }
  function onClick() {
    const idx = hitTest();
    const paper = idx >= 0 ? S.lines[idx].paper : -1;
    if (paper < 0) return;
    PL.bus.emit('select', { paper: paper === selPaper() ? -1 : paper, source: 'feed' });
    S.needs = true;
  }
  /* selection (contract): PL.stage.selected is the single source of truth; bus fallback */
  let busSel = -1, busHov = -1;
  function selPaper() { if (PL.selected) return PL.selected(); const st = PL.stage; return st && typeof st.selected === 'number' ? st.selected : busSel; }
  function hovPaper() { if (PL.hovered) return PL.hovered(); const st = PL.stage; return st && typeof st.hover === 'number' ? st.hover : busHov; }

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

  /* ------------------------------------------------------------ panel */
  PL.panel('feed', {
    // polled every display frame; redrawn every frame while the list slides (a new line arrived),
    // every other frame otherwise (typing, flashes) — and not at all when nothing changed
    fps: 60,
    init(api) {
      S.api = api;
      S.cv = PL.panelCanvas(api.body);
      S.ctx = S.cv.ctx;
      S.setMeta = metaFitter(api);
      buildVerbColors();
      // history from warm-up: stamped on the session clock at their sim times (before boot)
      const hist = PL.sim.feed.slice(-MAXL);
      const tEnd = hist.length ? hist[hist.length - 1].t : 0;
      for (const src of hist) {
        const ln = wrap(src, -1e9);
        ln.demoted = -1e9;
        S.lines.push(ln);
        S.times.push(PL.time.t - (tEnd - src.t) - 0.4);
      }
      PL.bus.on('dispatch', (d) => { S.dispatch = { agent: d.agent, paper: d.paper, t: PL.sim.t }; });
      PL.bus.on('log', onLog);
      PL.bus.on('select', (d) => { busSel = d && typeof d.paper === 'number' ? d.paper : -1; S.needs = true; });
      PL.bus.on('hover', (d) => { busHov = d && typeof d.paper === 'number' ? d.paper : -1; });
      const c = S.cv.canvas;
      // offsetY is canvas-relative: no layout read per mouse move
      c.addEventListener('mousemove', (e) => { S.mouseY = e.offsetY; S.mouseIn = true; updateHover(); });
      c.addEventListener('mouseleave', () => { S.mouseIn = false; updateHover(); });
      c.addEventListener('click', onClick);
      S.lastReal = PL.time.real;
    },
    expand(on, api) { S.cv.resize(); S.cv.dirty = true; S.needs = true; },
    /** debug: buffer sizes (headless checks for hidden-panel growth) */
    _dbg() { return { times: S.times.length, held: S.held.length, lines: S.lines.length }; },
    frame(dt, t, api) {
      const now = PL.time.real;
      const rdt = Math.min(0.1, Math.max(0, now - S.lastReal));
      S.lastReal = now;
      let relaid = false;
      if (S.cv.dirty) { S.cv.dirty = false; layout(); S.needs = true; relaid = true; }
      if (!S.L) { layout(); relaid = true; }
      // meta: live line rate
      S.metaAcc += rdt;
      if (S.metaAcc > 0.5) {
        S.metaAcc = 0;
        const r = rate().toFixed(1);
        const fp = S.sel >= 0 && PL.sim.papers[S.sel] ? PL.sim.papers[S.sel].id : '';
        S.setMeta(S.held.length ? [`hold · +${S.held.length}`, `+${S.held.length}`]
          : fp ? [`focus ${fp} · ${r} lines/s`, `focus ${fp}`, fp] : [`${r} lines/s`, `${r}/s`], S.cv.w);
        if (S.L.ex) S.needs = true;
      }
      const newest = S.lines[S.lines.length - 1];
      const typing = newest && now - newest.born < newest.text.length / CPS + 0.3;
      const flashing = newest && now - newest.born < 3;
      const demoting = S.lines.length > 1 && now - S.lines[S.lines.length - 2].demoted < 1.2;
      if (S.offset > 0.0005) { S.offset = PL.damp(S.offset, 0, 11, rdt); if (S.offset < 0.0005) S.offset = 0; S.needs = true; }
      if (S.offset > 0 || typing || flashing || demoting) S.needs = true;
      if (S.mouseIn) updateHover();
      // never hold for long: the feed is a live instrument
      if (S.held.length && (!S.mouseIn || S.hoverIdx < 0 || now - S.holdT > 6)) release();
      // selection (focus mode) + hover from anywhere (stage segment, other panels) light this paper's rows
      const sp = selPaper();
      if (sp !== S.sel) { S.sel = sp; S.needs = true; S.metaAcc = 1; }
      const hp = S.hoverPaper >= 0 ? -1 : hovPaper();
      if (hp !== S.extHover) { S.extHover = hp; S.needs = true; }
      // a visible row's paper is pulsing: redraw until the envelope has decayed (+ one clean frame)
      let pulsing = false;
      if (PL.pulseV && S.rowY) for (let r = 0; r < S.rowY.length; r++) { const ln = S.lines[S.rowY[r][0]]; if (ln && ln.paper >= 0 && PL.pulseV(pkey(ln.paper)) > 0) { pulsing = true; break; } }
      if (pulsing || S.pulsing) S.needs = true;
      S.pulsing = pulsing;
      if (!S.needs) return;
      S.flip = !S.flip;
      const sliding = S.offset * S.L.lh > 0.2;   // visibly moving (> 0.2 px)
      if (!sliding && !S.wasSliding && !relaid && S.flip) return;   // not sliding: 30 fps (S.needs stays set)
      S.wasSliding = sliding;
      S.needs = false;
      draw();
    },
  });
})();
