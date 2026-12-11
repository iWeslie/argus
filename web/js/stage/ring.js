/* =====================================================================
   ARGUS — stage module "ring": the turntable data ring (转盘)

   Geometry (all ring-local, rotated by PL.sim.ringRot in the shaders):
     R_IN (1.0)      inner rail: crisp circle + 1° ruler (5°/10° longer),
                     agent progress arcs just inside it
     R_IN..RB        dark gap
     RB..R_BAND0     lit bevel (the slab's inner face, z 0 -> -HB) carrying
                     the paper numbers; brushed grain + world-fixed key light
     R_BAND0..R_BAND1 opaque black band = 64 "data cards", one per paper
     R_BAND1         outer vertical wall (z 0 -> -WALL_H, seen on the near side)
     R_BAND1..R_OUT  status pips (tiny per-paper progress bars)
     R_OUT (1.325)   outer rail: vernier ruler (0.25°/1°/5°/10°) + degree labels

   Card texture atlas: one canvas-rendered cell per paper,
     x = radial (inner -> outer, text lines read outward)
     y = tangential (top of a cell = the card's higher-angle edge)
   Cells are re-rendered on 'status' / 'outcome' / 'land' / 'complete' /
   'dispatch' (and a slow live refresh of working cards), at most one per
   frame, uploaded straight from the one-cell scratch canvas with
   texSubImage2D (no getImageData readback). Mips are kept per cell on the
   GPU: the cell's own rect is box-downsampled level to level with
   blitFramebuffer (cells stay texel-aligned through MIP_CELL levels), and
   only the tiny far levels are regenerated (base level = MIP_CELL, <= 2x / s).
   Late web font: on 'fontsready' (or document.fonts 'loadingdone') the
   glyph metrics cache, every card and the label atlas are rebuilt.
   VALIDATE refresh beam (PL.streaks.scan): cards re-type as it passes.
   Debug: PL.ring.card(i) -> canvas of card i, PL.ring.kindOf(i), PL.ring.state.

   Per-frame shader effects (no buffer rebuilds): heat glow (PL.sim.heat),
   active-card brightening into bloom, type-in reveal after a re-render,
   landing flash, hover / selected outlines + corner brackets
   (PL.stage.hover / PL.stage.selected, or bus 'hover' / 'select'),
   agent progress arcs on the inner rail, a slow world-space scan sweep,
   row glints, LOD fades so the panorama stays calm and the close-up crisp.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const TAU = PL.TAU;
  const WD = PL.WORLD;
  const SEG = WD.SEG;
  const R_IN = WD.R_IN, R0 = WD.R_BAND0, R1 = WD.R_BAND1, R_OUT = WD.R_OUT;
  const WALL_H = 0.032;          // outer wall height (the slab hangs below z = 0)
  const RB = 1.0255, HB = 0.020;  // inner bevel: from the band edge (R0, z 0) down to (RB, z -HB)
  const NSEG_BAND = 2048;        // tangential tessellation (fragment shader does exact polar math)
  const NSEG_WALL = 1024;

  /* ---------------------------------------------------------------- card cell (logical px) */
  const CW = 640, CH = 256;      // radial x tangential
  const GUT = 16;                // black gutter between atlas columns (mip bleed guard)
  const TOP = 8, PITCH = 16;    // 15 text rows per card
  const XC = 46;                 // content start (after line-number gutter)
  const XE = 538;                // content end
  const XV = 548;                // value column start
  const by = (k) => TOP + k * PITCH + 12;       // baseline of row k

  /* ---------------------------------------------------------------- state */
  const S = {
    ready: false,
    scale: 1, cols: 4, rows: 16, AW: 0, AH: 0,
    atlas: null, labels: null,
    scratch: null, sctx: null,
    kind: new Uint8Array(SEG),
    t0: new Float32Array(SEG).fill(-100),   // sim time of last "major" re-render (type-in)
    flash: new Float32Array(SEG),
    act: new Float32Array(SEG),
    hov: new Float32Array(SEG),
    sel: new Float32Array(SEG),
    tok: new Float32Array(SEG),             // tokens spent on each paper (k)
    jobs: new Uint16Array(SEG),
    logs: [],
    lastRender: new Float32Array(SEG),
    scanSeen: new Float32Array(SEG).fill(-1e4),   // last refresh-beam pass handled per card (PL.streaks.scan.t)
    dirty: new Map(),                       // paper -> major(bool)
    pend: null,                             // {i, major}: rastered into the scratch canvas, uploads next frame
    mipDirty: false, lastMip: 0,
    refreshAcc: 0, refreshCursor: 0,
    cardA: new Float32Array(SEG * 4),
    cardB: new Float32Array(SEG * 4),
    agentsU: new Float32Array(12 * 4),
    roleU: new Float32Array(5 * 3),
    busHover: -1, busSel: -1,
    progs: {}, vaos: {},
    tune: { gain: 1.0, lift: 0.26 },        // debug: PL.ring.state.tune
  };
  const ROLE_IDX = { read: 1, build: 2, review: 3, UI: 4 };
  // animation clock: the simulation time (advances with PL.time.dt, stops while paused)
  const clock = () => (PL.sim && PL.sim.t) || 0;

  /* ================================================================ text + color helpers (canvas) */
  const LV = { B: 0.96, N: 0.80, M: 0.64, D: 0.47, F: 0.31, G: 0.16 };
  const grey = (v) => { const c = Math.round(PL.clamp(v) * 255); return `rgb(${c},${c},${c})`; };
  const tint = (hex, k) => { const c = PL.hexToRgb(hex); return `rgb(${Math.round(c[0] * k * 255)},${Math.round(c[1] * k * 255)},${Math.round(c[2] * k * 255)})`; };
  const HUE_HEX = () => [null, PL.C.pink || '#e9a5b0', PL.C.green || '#a9dbc0', PL.C.lav || '#bab4ec'];
  const pad3 = (n) => PL.pad(Math.max(0, Math.round(n)), 3);
  const hashStr = (s) => { let h = 2166136261; for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 16777619); } return h >>> 0; };

  let ctx = null;
  let _font = '';
  function font(size, weight) { const f = PL.font(size, weight || 400); if (f !== _font) { ctx.font = f; _font = f; } }
  function txt(s, x, y, size, weight, color, align) {
    font(size, weight); ctx.fillStyle = color; ctx.textAlign = align || 'left'; ctx.fillText(s, x, y);
  }
  function spaced(s, x, y, size, weight, color, sp) {
    if ('letterSpacing' in ctx) { ctx.letterSpacing = sp + 'px'; txt(s, x, y, size, weight, color); ctx.letterSpacing = '0px'; }
    else txt(s, x, y, size, weight, color);
  }
  const cwCache = {};
  function charW(size, weight) { const k = size + ':' + (weight || 400); if (!cwCache[k]) { font(size, weight); cwCache[k] = ctx.measureText('0000000000').width / 10; } return cwCache[k]; }
  function rect(x, y, w, h, c) { ctx.fillStyle = c; ctx.fillRect(x, y, w, h); }
  function frame(x, y, w, h, c) { ctx.fillStyle = c; ctx.fillRect(x, y, w, 1); ctx.fillRect(x, y + h - 1, w, 1); ctx.fillRect(x, y, 1, h); ctx.fillRect(x + w - 1, y, 1, h); }
  function hline(x, y, w, c, dash) {
    ctx.fillStyle = c;
    if (!dash) { ctx.fillRect(x, y, w, 1); return; }
    for (let k = 0; k < w; k += dash * 2) ctx.fillRect(x + k, y, Math.min(dash, w - k), 1);
  }
  function vline(x, y, h, c, dash) {
    ctx.fillStyle = c;
    if (!dash) { ctx.fillRect(x, y, 1, h); return; }
    for (let k = 0; k < h; k += dash * 2) ctx.fillRect(x, y + k, 1, Math.min(dash, h - k));
  }

  /* tiny prefix glyphs drawn with primitives (no font fallback surprises) */
  function prefix(kind, x, y, c) {
    ctx.fillStyle = c;
    const t = y - 8;
    switch (kind) {
      case 'box': frame(x, t, 8, 8, c); break;                                  // []
      case 'dots': for (const [dx, dy] of [[0, 0], [5, 0], [0, 5], [5, 5]]) ctx.fillRect(x + dx, t + dy, 2, 2); break; // ∷
      case 'slash': txt('//', x - 1, y, 11, 700, c); break;
      case 'rows': frame(x, t, 9, 8, c); ctx.fillRect(x + 2, t + 2, 5, 1); ctx.fillRect(x + 2, t + 5, 5, 1); break; // ▤
      case 'sigma': txt('Σ', x, y, 11, 700, c); break;
      case 'chev': ctx.fillRect(x, t + 1, 2, 2); ctx.fillRect(x + 2, t + 3, 2, 2); ctx.fillRect(x, t + 5, 2, 2); ctx.fillRect(x + 5, t + 1, 2, 2); ctx.fillRect(x + 7, t + 3, 2, 2); ctx.fillRect(x + 5, t + 5, 2, 2); break; // »
      case 'grid': for (let i = 0; i < 3; i++) for (let j = 0; j < 3; j++) if ((i + j) % 2 === 0) ctx.fillRect(x + i * 3, t + j * 3, 2, 2); break;
      default: ctx.fillRect(x, t + 3, 6, 2);
    }
  }

  /* braille-like dot strip; bits from a hash stream */
  function dotStrip(x, y, w, rows, seed, c, density) {
    const R = PL.mulberry32(seed);
    ctx.fillStyle = c;
    const cell = 7;
    for (let cx = 0; cx + 5 <= w; cx += cell) {
      if (R() < 0.12) continue; // word gaps
      for (let ry = 0; ry < rows; ry++) for (let dx = 0; dx < 2; dx++) {
        if (R() < (density || 0.42)) ctx.fillRect(x + cx + dx * 3, y + ry * 3, 2, 2);
      }
    }
  }

  /* mini syntax highlighter for the code cards */
  const KW = /^(def|for|in|return|assert|if|else|import|from|with|while|yield|lambda|not|and|or)$/;
  function codeLine(s, x, y, size, accent) {
    font(size, 400);
    const cw = charW(size, 400);
    const re = /(#.*$)|("[^"]*")|(\b\d[\d._]*(?:e-?\d+)?\b)|([A-Za-z_][\w]*)|(\s+)|(.)/g;
    let m, cx = x;
    while ((m = re.exec(s))) {
      const tok = m[0];
      let col;
      if (m[1]) col = grey(LV.F);
      else if (m[2]) col = accent ? tint(accent, 0.86) : grey(LV.B);
      else if (m[3]) col = grey(LV.B * 0.92);
      else if (m[4]) col = KW.test(tok) ? grey(LV.B) : (s[re.lastIndex] === '(' ? grey(0.84) : grey(LV.N * 0.9));
      else if (m[5]) { cx += tok.length * cw; continue; }
      else col = grey(LV.D);
      ctx.fillStyle = col; ctx.textAlign = 'left';
      ctx.fillText(tok, cx, y);
      cx += tok.length * cw;
      if (cx > XE) break;
    }
  }

  /* ================================================================ card content */
  const KINDS = ['code', 'table', 'hex', 'matrix', 'bars', 'eq', 'log'];
  const HEAD = {
    code: ['slash', ['sigma', 'context'], ['method', 'source'], ['solver', 'kernel'], ['port', 'listing']],
    table: ['box', ['channel', 'residue'], ['channel', 'receipt'], ['record', 'store'], ['symbol', 'table']],
    hex: ['dots', ['packet', 'buffer'], ['page', 'bytes'], ['blob', 'stream'], ['packet', 'frame']],
    matrix: ['grid', ['route', 'workers'], ['shard', 'map'], ['lane', 'owners'], ['route', 'keys']],
    bars: ['rows', ['method', 'scenes'], ['residual', 'trace'], ['scene', 'match'], ['error', 'band']],
    eq: ['sigma', ['equation', 'extract'], ['model', 'terms'], ['operator', 'form'], ['scheme', 'order']],
    log: ['chev', ['trace', 'feed'], ['agent', 'journal'], ['event', 'tail'], ['bus', 'trace']],
  };
  const STAGE_SHORT = ['QUEUE', 'READ', 'EXTR', 'BUILD', 'VALID', 'DONE'];
  const TABLE_KEYS = ['record', 'store', 'flag', 'line', 'trace', 'repo', 'eq', 'fig', 'page', 'ref', 'seed', 'scene', 'cfl', 'grid', 'tol', 'dt'];
  const HEX_WORDS = ['ready', 'uint8', 'sent', 'ack', 'f32', 'u16', 'sync', 'lread', 'spread', 'queued', 'flush', 'ok'];
  const AGENT_STATE = { idle: 'idle', dispatch: 'send', working: 'busy', blocked: 'wait' };

  function paperRng(p, salt) { return PL.mulberry32((0x51ed27 ^ Math.imul(p.i + 1, 0x9e3779b1) ^ Math.imul((salt || 0) + 7, 0x85ebca6b)) >>> 0); }
  function sciParts(v) { const e = Math.floor(Math.log10(v)); const m = v / Math.pow(10, e); return [m, e]; }
  const sci = (v, d = 1) => { const [m, e] = sciParts(v); return `${m.toFixed(d)}e${e}`; };

  function codeFor(p, R) {
    const D = PL.DATA;
    const mid = PL.sim.methods[p.method] ? PL.sim.methods[p.method].id : 'M' + PL.pad(p.method + 1);
    const steps = [600, 800, 1200, 1600, 2400][Math.floor(R() * 5)];
    const L = [];
    L.push([0, `def reproduce_${p.id.toLowerCase()}(paper):`]);
    L.push([1, `cfg = paper.settings(page=${2 + Math.floor(R() * (p.pages - 2))})`]);
    L.push([1, `# ${p.short.toLowerCase()} / ${p.venue} ${p.year}`]);
    const pool = D.CODE.slice();
    PL.shuffle(pool, R);
    L.push([1, pool[0]]);
    L.push([1, `for step in range(${steps}):`]);
    L.push([2, pool[1]]);
    L.push([2, pool[2]]);
    if (R() < 0.5) L.push([3, pool[3]]);
    L.push([1, `r = norm(u - u_ref) / norm(u_ref)  # ${sci(p.residual, 2)}`]);
    if (p.result) L.push([1, `emit("${p.result}", "${mid}")`]);
    else L.push([1, `assert r < 2.5e-3, "residual"`]);
    L.push([1, `return state  # v${p.version}`]);
    while (L.length < 12) L.push([1, pool[4 + L.length % 8]]);
    return L.slice(0, 12);
  }

  /* ---------------------------------------------------------------- per-kind bodies (rows 2..13) */
  function bodyCode(p, R, acc) {
    const lines = codeFor(p, R);
    const ag = p.agent >= 0 ? PL.sim.agents[p.agent] : null;
    const cur = ag && ag.state === 'working' ? Math.min(11, Math.floor(ag.progress * 12)) : -1;
    const cw = charW(11, 400);
    for (let j = 0; j < lines.length; j++) {
      const y = by(2 + j);
      const [ind, s] = lines[j];
      if (j === cur) { rect(XC - 3, y - 11, 330, 15, grey(0.13)); rect(XC - 3, y - 11, 2, 15, grey(LV.B)); }
      const changed = (hashStr(p.id + j + p.version) % 7) === 0;
      if (changed) txt(j % 2 ? '~' : '+', 33, y, 10, 700, acc ? tint(acc, 0.8) : grey(LV.M));
      codeLine(s, XC + ind * 2 * cw, y, 11, acc && j > 2 && j < 9 ? acc : null);
    }
    // right side: call-graph stub (tiny boxes + connectors), reads as structure
    const gx = 404, gy = by(2) - 9;
    const n = 4 + Math.floor(R() * 3);
    let px = -1, py = -1;
    for (let k = 0; k < n; k++) {
      const x = gx + Math.floor(R() * 7) * 16, y = gy + k * 30;
      const w = 28 + Math.floor(R() * 4) * 8;
      frame(x, y, w, 12, grey(LV.F));
      rect(x + 3, y + 5, Math.max(4, w - 10 - Math.floor(R() * 12)), 2, grey(k === Math.floor(n / 2) ? LV.N : LV.D));
      if (px >= 0) { vline(px + 6, py + 12, y - py - 12, grey(LV.G)); hline(px + 6, y + 6, Math.max(1, x - px - 6), grey(LV.G)); }
      px = x; py = y;
    }
  }

  function bodyTable(p, R, acc) {
    const D = PL.DATA;
    const vals = {
      record: p.refs, store: p.pages * 64, flag: p.stage, line: 100 + p.eqs * 7, trace: p.figs * 13, repo: p.year,
      eq: p.eqs, fig: p.figs, page: p.pages, ref: p.refs, seed: 1337, scene: p.scene + 1, cfl: 0.42, grid: 256, tol: 1e-6, dt: 1 / 240,
    };
    const keys = PL.shuffle(TABLE_KEYS.slice(), R).slice(0, 10);
    const base = 1200 + p.i * 16;
    for (let j = 0; j < keys.length; j++) {
      const y = by(2 + j) - 1;
      const k = keys[j];
      txt(String(base + j * 2), XC, y, 10, 400, grey(LV.F));
      txt(k, XC + 34, y, 10, 400, grey(LV.N));
      txt('sym:' + PL.hex(hashStr(p.arxiv + k), 4), XC + 92, y, 10, 400, grey(LV.D));
      const v = vals[k];
      const vs = v < 0.01 ? v.toExponential(0) : v < 1 ? v.toFixed(3) : String(Math.round(v));
      txt(vs, XC + 236, y, 10, j === 0 || k === 'flag' ? 700 : 400, j === 0 ? grey(LV.B) : grey(LV.M), 'right');
    }
    // right sub-table: this paper's pipeline, boxed indices like the reference "[01] llread"
    const x0 = 318;
    vline(x0 - 12, by(2) - 10, 6 * PITCH, grey(LV.G), 2);
    for (let s = 0; s < 6; s++) {
      const y = by(2 + s) - 1;
      const done = s < p.stage || (s === 5 && p.stage === 5);
      const cur = s === p.stage && p.stage < 5;
      const bx = x0, bw = 22;
      if (done) { rect(bx, y - 9, bw, 12, grey(0.62)); txt(PL.pad(s + 1), bx + 11, y, 9, 700, '#000', 'center'); }
      else if (cur) { frame(bx, y - 9, bw, 12, acc ? tint(acc, 0.9) : grey(LV.B)); txt(PL.pad(s + 1), bx + 11, y, 9, 700, acc ? tint(acc, 0.9) : grey(LV.B), 'center'); }
      else { frame(bx, y - 9, bw, 12, grey(LV.G)); txt(PL.pad(s + 1), bx + 11, y, 9, 400, grey(LV.F), 'center'); }
      txt(D.STAGES[s], bx + 30, y, 10, cur ? 700 : 400, done ? grey(LV.N) : cur ? grey(LV.B) : grey(LV.F));
      txt(done ? 'ok' : cur ? (p.agent >= 0 ? 'run' : 'next') : '--', XE, y, 9, 400, done ? (s === 5 && p.result === 'review' ? tint(PL.C.pink, 0.9) : grey(LV.D)) : grey(LV.F), 'right');
    }
    // receipt block under the pipeline (two key/value columns)
    const rc = [
      ['jobs', PL.pad(S.jobs[p.i], 2)], ['ver', 'v' + p.version],
      ['refs', String(p.refs)], ['figs', PL.pad(p.figs, 2)],
      ['heat', (PL.sim.heat[p.i] || 0).toFixed(2)], ['M', PL.sim.methods[p.method] ? PL.sim.methods[p.method].id : '--'],
      ['tok', `${Math.round(S.tok[p.i])}k`], ['agt', p.agent >= 0 ? PL.sim.agents[p.agent].id : '--'],
    ];
    hline(x0, by(8) - 13, XE - x0, grey(0.1), 2);
    for (let j = 0; j < rc.length; j++) {
      const cx = x0 + (j % 2) * 116, y = by(8 + (j >> 1)) - 1;
      txt(rc[j][0], cx, y, 9, 400, grey(LV.F));
      txt(rc[j][1], cx + 100, y, 10, 400, j === 7 && p.agent >= 0 ? grey(LV.B) : grey(LV.N), 'right');
    }
    // braille strip across the card
    dotStrip(XC, by(12) - 8, XE - XC, 4, hashStr(p.arxiv) ^ p.version, grey(LV.M), 0.38);
  }

  function bodyHex(p, R, acc) {
    const src = `${p.title} | arXiv:${p.arxiv} | ${p.venue} ${p.year} | ${p.field} | eq=${p.eqs} fig=${p.figs} pp=${p.pages} | r=${sci(p.residual, 3)} | v${p.version} `;
    const bytes = [];
    for (let k = 0; bytes.length < 96; k++) bytes.push(src.charCodeAt(k % src.length) & 0xff);
    const hot = hashStr(p.id + p.version) % 96;
    for (let row = 0; row < 11; row++) {
      const y = by(2) + row * 17 - 1;
      txt(PL.hex(row * 8 + p.i * 0x100, 4), XC, y, 10, 400, grey(LV.F));
      let asc = '';
      for (let j = 0; j < 8; j++) {
        const b = bytes[row * 8 + j];
        const x = XC + 42 + j * 21 + (j >= 4 ? 8 : 0);
        const isHot = Math.abs(row * 8 + j - hot) < 3;
        if (isHot) rect(x - 2, y - 9, 18, 12, grey(0.55));
        txt(PL.hex(b, 2), x, y, 10, 400, isHot ? '#000' : (b > 0x60 ? grey(LV.N) : grey(LV.D)));
        asc += b >= 32 && b < 127 ? String.fromCharCode(b) : '.';
      }
      txt(asc.replace(/ /g, '.'), XC + 234, y, 10, 400, acc ? tint(acc, 0.8) : grey(LV.M));
      // per-row byte histogram + a word column
      let sum = 0; for (let j = 0; j < 8; j++) sum += bytes[row * 8 + j];
      const w = Math.round((sum / (8 * 127)) * 70);
      rect(XC + 300, y - 6, w, 4, grey(row === 0 ? LV.N : LV.D));
      txt(HEX_WORDS[(hashStr(p.arxiv) + row * 5) % HEX_WORDS.length], XE, y, 9, 400, grey(LV.F), 'right');
    }
    dotStrip(XC, by(13) - 2, XE - XC, 2, hashStr(p.title) ^ 0x55, grey(LV.D), 0.45);
  }

  function bodyMatrix(p, R, acc) {
    const sim = PL.sim;
    const order = PL.shuffle(sim.agents.map((a) => a.i), R).slice(0, 11);
    if (p.agent >= 0 && !order.includes(p.agent)) order[3] = p.agent;
    for (let j = 0; j < order.length; j++) {
      const a = sim.agents[order[j]];
      const y = by(2 + j) - 1;
      const mine = a.i === p.agent;
      const rc = PL.DATA.ROLE_COLOR[a.role];
      txt('worker', XC, y, 10, 400, mine ? grey(LV.B) : grey(LV.M));
      const bx = XC + 38;
      if (mine) { rect(bx, y - 9, 22, 12, tint(rc, 0.85)); txt(a.id, bx + 11, y, 9, 700, '#000', 'center'); }
      else { frame(bx, y - 9, 22, 12, tint(rc, 0.38)); txt(a.id, bx + 11, y, 9, 400, tint(rc, 0.7), 'center'); }
      txt(a.role, bx + 30, y, 10, 400, grey(LV.D));
      txt(mine ? 'busy' : AGENT_STATE[a.state] || 'idle', bx + 80, y, 10, mine ? 700 : 400, mine ? grey(LV.B) : grey(LV.F));
      txt(pad3(a.jobs), bx + 150, y, 10, 400, grey(LV.F), 'right');
    }
    // dot-matrix fingerprint of the arXiv id: braille-like 2x4 cells (as on the reference band), a 1 px
    // frame and a tiny caption. Kept a step dimmer than the text rows so it never out-shines them.
    const Rq = PL.mulberry32(hashStr('fp' + p.arxiv + p.version));
    const x0 = 352, y0 = by(2) - 2, CWc = 8, CHc = 15, nx = 20, ny = 11;
    txt(`FP ${p.arxiv.slice(-5)} · ${PL.hex(hashStr(p.title), 4)}`, x0, y0 - 4, 7, 400, grey(LV.F));
    frame(x0 - 4, y0, nx * CWc + 6, ny * CHc + 5, grey(LV.G));
    for (let gy = 0; gy < ny; gy++) {
      let gap = Rq() < 0.5 ? 2 + Math.floor(Rq() * (nx - 4)) : -1;          // one word gap in some rows
      for (let gx = 0; gx < nx; gx++) {
        if (gx === gap || (gap >= 0 && gx === gap + 1 && Rq() < 0.5)) continue;
        const hi = Rq() < 0.12;
        const c = grey(hi ? LV.M : LV.D * 0.86);
        const cx = x0 + gx * CWc, cy = y0 + 4 + gy * CHc;
        ctx.fillStyle = c;
        for (let dy = 0; dy < 4; dy++) for (let dx = 0; dx < 2; dx++) if (Rq() < 0.5) ctx.fillRect(cx + dx * 3, cy + dy * 3, 2, 2);
      }
    }
  }

  function bodyBars(p, R, acc) {
    const sim = PL.sim;
    const M = sim.methods[p.method];
    const D = PL.DATA;
    txt(M.id, XC, by(2) - 1, 11, 700, grey(LV.B));
    txt(M.name, XC + 30, by(2) - 1, 10, 400, grey(LV.N));
    txt(`scene ${PL.pad(p.scene + 1)} / ${sim.scenes}`, XE, by(2) - 1, 9, 400, grey(LV.D), 'right');
    // the method's 14 reference-scene cells (live from PL.sim.methods)
    const y0 = by(3) - 8;
    for (let s = 0; s < 14; s++) {
      const x = XC + s * 35, k = M.kind[s];
      const mine = s === p.scene % 14;
      if (k === 2) rect(x, y0, 30, 14, tint(PL.C.green, 0.25 + 0.45 * M.cells[s]));
      else if (k === 3) rect(x, y0, 30, 14, tint(PL.C.pink, 0.3 + 0.5 * M.cells[s]));
      else if (k === 1) { for (let q = 0; q < 30; q += 4) rect(x + q, y0, 2, 14, grey(0.32)); }
      else frame(x, y0, 30, 14, grey(LV.G));
      if (mine) frame(x - 2, y0 - 2, 34, 18, grey(LV.B));
      txt(PL.pad(s + 1), x + 15, y0 + 26, 8, 400, mine ? grey(LV.B) : grey(LV.F), 'center');
    }
    // residual history (log scale), decaying toward this paper's residual
    const cx0 = XC + 34, cy0 = by(6) - 6, ch = 78, cwid = 340;
    hline(cx0, cy0 + ch, cwid, grey(LV.F));
    vline(cx0 - 4, cy0, ch, grey(LV.G));
    for (const [lab, f] of [['1e-1', 0], ['1e-3', 0.5], ['1e-5', 1]]) { txt(lab, cx0 - 8, cy0 + f * ch + 3, 8, 400, grey(LV.F), 'right'); hline(cx0, Math.round(cy0 + f * ch), cwid, grey(0.07), 2); }
    const target = Math.log10(p.residual);
    const nB = 72;
    const ys = [];
    for (let b = 0; b < nB; b++) {
      const u = b / (nB - 1);
      const spike = R() < 0.06 ? 0.6 * R() : 0;
      const v = -0.6 + (target + 0.6) * Math.pow(u, 0.65) + 0.28 * (R() - 0.5) * (1 - u * 0.7) + spike;
      ys.push(cy0 + PL.clamp((-v - 1) / 4 + 0.0, -0.05, 1) * ch);
    }
    const xs = (b) => cx0 + (b / (nB - 1)) * cwid;
    // filled area under the residual curve (no regular bar pitch -> no moire when minified)
    ctx.beginPath(); ctx.moveTo(xs(0), cy0 + ch);
    for (let b = 0; b < nB; b++) ctx.lineTo(xs(b), Math.max(cy0, ys[b]));
    ctx.lineTo(xs(nB - 1), cy0 + ch); ctx.closePath();
    ctx.fillStyle = grey(0.085); ctx.fill();
    // a few sparse sample ticks inside the area
    for (let b = 4; b < nB; b += 9) vline(Math.round(xs(b)), Math.round(Math.max(cy0, ys[b])), Math.round(cy0 + ch - Math.max(cy0, ys[b])), grey(0.3));
    ctx.beginPath();
    for (let b = 0; b < nB; b++) (b ? ctx.lineTo : ctx.moveTo).call(ctx, xs(b), Math.max(cy0, ys[b]));
    ctx.strokeStyle = grey(LV.B * 0.9); ctx.lineWidth = 1.3; ctx.stroke();
    rect(xs(nB - 1) - 2, Math.max(cy0, ys[nB - 1]) - 2, 5, 5, grey(LV.B));
    const tol = cy0 + ((-Math.log10(2.5e-3) - 1) / 4) * ch;
    hline(cx0, Math.round(tol), cwid, p.result === 'review' ? tint(PL.C.pink, 0.8) : tint(PL.C.green, 0.55), 3);
    txt('tol', cx0 + cwid + 4, tol + 3, 8, 400, grey(LV.D));
    // stats block
    const sx = 446;
    const st = [['r', sci(p.residual, 2)], ['cfl', (0.25 + R() * 0.5).toFixed(2)], ['dt', `1/${[120, 240, 480][Math.floor(R() * 3)]}`], ['n', String(256 * (1 + Math.floor(R() * 3)))], ['ord', (1.5 + R() * 1.1).toFixed(2)]];
    st.forEach(([k, v2], j) => { txt(k, sx, by(6 + j), 9, 400, grey(LV.D)); txt(v2, XE, by(6 + j), 10, j === 0 ? 700 : 400, j === 0 ? grey(LV.B) : grey(LV.N), 'right'); });
  }

  function bodyEq(p, R, acc) {
    const E = PL.DATA.EQUATIONS;
    const eq = E[(p.i * 5 + p.version) % (E.length - 1)];
    spaced(eq[0], XC, by(2) - 1, 9, 400, grey(LV.D), 1.2);
    txt(eq[1], XC, by(3) + 6, 17, 700, acc ? tint(acc, 1.0) : grey(LV.B));
    txt(`(${PL.pad(1 + (p.i % 9))})`, XE, by(3) + 4, 10, 400, grey(LV.F), 'right');
    hline(XC, by(4) + 4, XE - XC, grey(LV.G), 2);
    const params = [['ν', sci(Math.pow(10, -2 - R() * 3), 1)], ['Δx', `1/${[64, 128, 256, 512][Math.floor(R() * 4)]}`], ['C', (0.3 + R() * 0.6).toFixed(2)], ['ρ', (0.9 + R() * 0.2).toFixed(3)], ['steps', String(400 * (1 + Math.floor(R() * 6)))], ['eqs', String(p.eqs)], ['pages', String(p.pages)]];
    params.forEach(([k, v], j) => {
      const y = by(6 + j) - 2;
      txt(k, XC, y, 10, 400, grey(LV.D));
      txt(v, XC + 130, y, 10, 400, grey(j === 0 ? LV.B : LV.N), 'right');
      hline(XC + 44, y + 2, 40, grey(0.08), 1);
    });
    // convergence plot (log-log), slope ≈ order
    const x0 = 250, y0 = by(6) - 12, w = 230, h = 100;
    vline(x0, y0, h, grey(LV.F)); hline(x0, y0 + h, w, grey(LV.F));
    for (let k = 1; k < 5; k++) { vline(x0 + (k * w) / 5, y0 + h - 3, 3, grey(LV.F)); hline(x0, y0 + (k * h) / 5, 3, grey(LV.F)); }
    const order = 1.6 + R() * 0.9;
    const pts = [];
    for (let k = 0; k < 5; k++) { const xx = x0 + 18 + k * 48; const yy = y0 + 10 + k * (order * 9.5) + (R() - 0.5) * 6; pts.push([xx, Math.min(y0 + h - 6, yy)]); }
    ctx.strokeStyle = grey(LV.N); ctx.lineWidth = 1.2; ctx.beginPath();
    pts.forEach(([xx, yy], k) => (k ? ctx.lineTo(xx, yy) : ctx.moveTo(xx, yy))); ctx.stroke();
    pts.forEach(([xx, yy]) => rect(xx - 2, yy - 2, 5, 5, grey(LV.B)));
    ctx.strokeStyle = grey(LV.F); ctx.setLineDash([3, 3]); ctx.beginPath(); ctx.moveTo(x0 + 18, y0 + 4); ctx.lineTo(x0 + 210, y0 + 4 + 4 * 2 * 9.5 * 1.0); ctx.stroke(); ctx.setLineDash([]);
    txt(`p = ${order.toFixed(2)}`, x0 + w, y0 + 8, 10, 700, grey(LV.B), 'right');
    txt('h', x0 + w, y0 + h + 12, 8, 400, grey(LV.F), 'right');
    txt('err', x0 - 4, y0 + 6, 8, 400, grey(LV.F), 'right');
  }

  function bodyLog(p, R, acc) {
    const L = S.logs[p.i];
    const n = Math.min(L.length, 12);
    const start = L.length - n;
    const now = PL.sim.t;
    for (let j = 0; j < n; j++) {
      const e = L[start + j];
      const y = by(2 + j) - 1;
      const newest = j === n - 1;
      const age = Math.max(0, now - e.t);
      txt(e.seq, XC, y, 10, 400, grey(LV.F));
      txt(PL.padR(e.verb, 6), XC + 26, y, 10, newest ? 700 : 400, newest ? grey(LV.B) : grey(LV.M));
      const col = e.tint ? tint(e.tint, newest ? 0.95 : 0.7) : newest ? grey(LV.B) : grey(LV.N * (0.65 + 0.35 * (j / n)));
      txt(e.text.slice(0, 40), XC + 72, y, 10, newest ? 700 : 400, col);
      // job duration strip (from the entry's own hash: stable per line)
      const dur = 0.15 + 0.85 * ((hashStr(e.seq + e.text) % 997) / 997);
      const bx = 392, bw = Math.round(8 + 78 * dur);
      rect(bx, y - 5, 86, 1, grey(0.08));
      rect(bx, y - 7, bw, 4, newest ? grey(LV.N) : e.tint ? tint(e.tint, 0.55) : grey(0.22 + 0.16 * (j / n)));
      txt(age < 99 ? `-${age.toFixed(1)}s` : `-${Math.round(age)}s`, XE, y, 9, 400, grey(LV.F), 'right');
    }
  }

  const BODY = { code: bodyCode, table: bodyTable, hex: bodyHex, matrix: bodyMatrix, bars: bodyBars, eq: bodyEq, log: bodyLog };

  /* ---------------------------------------------------------------- full card */
  function renderCard(i) {
    const sim = PL.sim;
    const p = sim.papers[i];
    const kind = KINDS[S.kind[i]];
    const R = paperRng(p, p.version);
    const Rh = paperRng(p, 991);
    const hues = HUE_HEX();
    const acc = p.result === 'review' ? PL.C.pink : p.result === 'match' && p.hue === 2 ? PL.C.green : hues[p.hue] || null;
    ctx.save();
    ctx.setTransform(S.scale, 0, 0, S.scale, 0, 0);
    _font = '';
    ctx.textBaseline = 'alphabetic';
    rect(0, 0, CW, CH, '#000');

    // separator (top edge = boundary with the next card) + edge notches
    hline(10, 0, CW - 20, grey(0.2));
    rect(0, 0, 14, 2, grey(0.5)); rect(CW - 14, 0, 14, 2, grey(0.42));
    // subtle header band
    rect(4, 4, XE - 4 + 2, 19, grey(0.026));

    // ---- header row
    const head = HEAD[kind];
    const words = head[1 + Math.floor(Rh() * (head.length - 1))];
    prefix(head[0], XC - 2, by(0), grey(LV.N));
    txt(p.id, XC + 14, by(0), 12, 700, grey(LV.B));
    txt(`${words[0]} / ${words[1]}`, XC + 48, by(0), 11, 400, grey(LV.N));
    txt(`${p.field} · ${p.venue}`, XC + 48 + charW(11) * (words[0].length + words[1].length + 4), by(0), 9, 400, grey(LV.F));
    txt(p.arxiv, XE, by(0), 10, 400, grey(LV.D), 'right');
    // title line
    const title = p.title.toUpperCase();
    spaced(title.length > 58 ? title.slice(0, 57) + '…' : title, XC, by(1), 8, 400, grey(LV.D), 0.6);

    // ---- gutter: line numbers (dim), marks the code-listing feel of the reference
    const ln0 = 100 + ((p.i * 37) % 800);
    if (kind === 'code') for (let k = 2; k < 14; k++) txt(String(ln0 + k), 30, by(k), 8, 400, grey(LV.F), 'right');
    else for (let k = 2; k < 14; k += 3) rect(6, by(k) - 4, 10, 1, grey(LV.G));
    vline(40, by(2) - 10, 12 * PITCH, grey(0.08));

    // ---- body
    BODY[kind](p, R, acc);

    // ---- footer row: agent at work, or the newest journal line for this paper
    const ag = p.agent >= 0 ? sim.agents[p.agent] : null;
    const fy = by(14) - 1;
    hline(XC, by(13) + 5, XE - XC, grey(0.09));
    if (ag) {
      const rc = PL.DATA.ROLE_COLOR[ag.role];
      rect(XC, fy - 9, 26, 12, tint(rc, 0.9));
      txt(ag.id, XC + 13, fy, 9, 700, '#000', 'center');
      txt(`${ag.role} · ${ag.task}`.slice(0, 52), XC + 34, fy, 10, 700, grey(LV.B));
      txt(ag.state === 'working' ? 'run' : 'inbound', XE, fy, 9, 400, tint(rc, 0.8), 'right');
    } else {
      const L = S.logs[i]; const e = L[L.length - 1];
      if (kind !== 'log' && e) { txt('›', XC, fy, 10, 700, grey(LV.D)); txt(`${e.seq} ${e.verb} ${e.text}`.slice(0, 56), XC + 12, fy, 10, 400, grey(LV.D)); }
      else txt(`v${p.version} · ${S.jobs[i]} jobs · touched ${PL.mmss(Math.max(0, sim.t - p.touched))}`, XC, fy, 9, 400, grey(LV.F));
    }

    // ---- value column (outer side): "128 k" style readouts
    vline(XV - 5, by(1) - 8, CH - by(1), grey(0.1), 3);
    // status chip
    const chip = STAGE_SHORT[p.stage];
    const chipW = 50, chipX = CW - 6 - chipW, chipY = by(0) - 10;
    if (p.result === 'match') { rect(chipX, chipY, chipW, 13, tint(PL.C.green, 0.62)); txt('MATCH', chipX + chipW / 2, by(0) - 0.5, 9, 700, '#000', 'center'); }
    else if (p.result === 'review') { rect(chipX, chipY, chipW, 13, tint(PL.C.pink, 0.72)); txt('REVIEW', chipX + chipW / 2, by(0) - 0.5, 9, 700, '#000', 'center'); }
    else if (ag) { rect(chipX, chipY, chipW, 13, grey(0.62)); txt(chip, chipX + chipW / 2, by(0) - 0.5, 9, 700, '#000', 'center'); }
    else { frame(chipX, chipY, chipW, 13, grey(LV.D)); txt(chip, chipX + chipW / 2, by(0) - 0.5, 9, 700, grey(LV.N), 'center'); }
    const prog = Math.round(PL.clamp(p.progress + (ag && ag.state === 'working' ? ag.progress * 0.2 : 0)) * 100);
    const vals = [
      ['TOKENS', `${pad3(S.tok[i])} k`],
      ['PROGRESS', `${pad3(prog)} %`],
      ['EQUATIONS', `${pad3(p.eqs)} eq`],
      ['RESIDUAL', sci(p.residual, 1)],
    ];
    vals.forEach(([lab, v], k) => {
      const y = by(2 + k * 3);
      spaced(lab, XV, y - 1, 7, 400, grey(LV.F), 0.5);
      const hi = k === 1 && ag;
      const col = k === 3 && p.result === 'review' ? tint(PL.C.pink, 0.95) : k === 3 && p.result === 'match' ? tint(PL.C.green, 0.9) : hi ? grey(LV.B) : grey(0.86);
      txt(v, CW - 8, y + 16, 14, 700, col, 'right');
      // micro bar under each value
      const f = k === 0 ? PL.clamp(S.tok[i] / 400) : k === 1 ? prog / 100 : k === 2 ? p.eqs / 64 : PL.clamp((-Math.log10(p.residual) - 1) / 4);
      rect(XV, y + 21, 76, 1, grey(0.12));
      rect(XV, y + 21, Math.max(1, Math.round(76 * f)), 1, grey(LV.D));
    });
    ctx.restore();
  }

  /* ---------------------------------------------------------------- per-card journal (fed by bus events) */
  function seedLogs() {
    if (S.logs.length) return;   // a GL context restore re-runs init: keep the journals
    const D = PL.DATA;
    for (let i = 0; i < SEG; i++) {
      const R = PL.mulberry32(4242 + i * 31);
      const L = [];
      const n = 13 + Math.floor(R() * 5);
      for (let k = 0; k < n; k++) {
        const role = D.ROLES[Math.floor(R() * 4)];
        L.push({ seq: PL.pad(Math.floor(R() * 999), 3), verb: D.ROLE_VERB[role], text: PL.pick(D.TASKS[role], R), t: -(n - k) * (8 + R() * 30) });
      }
      S.logs.push(L);
    }
  }
  function pushLog(i, verb, text, tintHex) {
    const L = S.logs[i];
    L.push({ seq: PL.pad((PL.sim.seq || 0) % 1000, 3), verb, text, t: PL.sim.t, tint: tintHex || null });
    if (L.length > 24) L.splice(0, L.length - 24);
  }
  function markDirty(i, major) { if (i == null || i < 0 || i >= SEG) return; S.dirty.set(i, (S.dirty.get(i) || false) || !!major); }

  function bindBus() {
    // (gl.js tracks every bus subscription made during init and drops them before a context-restore re-init)
    const B = PL.bus, D = PL.DATA;
    B.on('dispatch', (d) => { const a = PL.sim.agents[d.agent]; pushLog(d.paper, D.ROLE_VERB[d.role] || d.role, a ? a.task : 'dispatch'); markDirty(d.paper, false); });
    B.on('land', (d) => { S.flash[d.paper] = Math.max(S.flash[d.paper], 1); pushLog(d.paper, 'land', `agent ${PL.pad(d.agent + 1)} ${d.role} attached`); markDirty(d.paper, true); });
    B.on('complete', (d) => { S.jobs[d.paper]++; pushLog(d.paper, d.ok ? 'done' : 'fail', `${d.role} job closed`, d.ok ? null : PL.C.pink); markDirty(d.paper, false); });
    B.on('status', (d) => { pushLog(d.paper, 'state', `${d.from} -> ${d.to}`); markDirty(d.paper, true); });
    B.on('outcome', (d) => { S.flash[d.paper] = Math.max(S.flash[d.paper], 1.4); pushLog(d.paper, d.result === 'match' ? 'match' : 'flag', d.result === 'match' ? 'reference outputs match' : 'needs further review', d.result === 'match' ? PL.C.green : PL.C.pink); markDirty(d.paper, true); });
    B.on('hover', (d) => { S.busHover = d && d.paper != null ? d.paper : -1; });
    B.on('select', (d) => { S.busSel = d && d.paper != null ? d.paper : -1; });
  }

  /* ================================================================ GL */
  const DEFS = () => `
#define SEG ${SEG}.0
#define R_IN ${R_IN.toFixed(6)}
#define R0 ${R0.toFixed(6)}
#define R1 ${R1.toFixed(6)}
#define R_OUT ${R_OUT.toFixed(6)}
#define RB ${RB.toFixed(6)}
#define CW_L ${CW}.0
#define CH_L ${CH}.0
#define TOP_L ${TOP}.0
#define PITCH_L ${PITCH}.0
`;
  const LIB = `
uniform float uT;           // module clock (PL.sim.t: advances with the simulation, stops on pause)
float lineAA(float d, float w){ return clamp(w * 0.5 + 0.5 - abs(d), 0.0, 1.0) * min(w, 1.0); }
float rangeAA(float x, float a, float b, float px){ return clamp((x - a) / px + 0.5, 0.0, 1.0) * clamp((b - x) / px + 0.5, 0.0, 1.0); }
// exact polar coordinates + screen-space footprint (analytic, no atan seam)
void polar(vec2 p, out float r, out float a, out vec2 dr, out vec2 da){
  r = max(length(p), 1e-6);
  a = atan(p.y, p.x); if (a < 0.0) a += TAU;
  vec2 px = dFdx(p), py = dFdy(p);
  dr = vec2(dot(p, px), dot(p, py)) / r;
  da = vec2(p.x * px.y - p.y * px.x, p.x * py.y - p.y * py.x) / (r * r);
}
`;

  const BAND_VS = () => PL.GLSL.HEAD + `
in vec2 aPos; out vec2 vLocal;
void main(){ vLocal = aPos; gl_Position = uViewProj * vec4(rot2(aPos, uRingRot), 0.0, 1.0); }`;

  const BAND_FS = () => PL.GLSL.HEAD + DEFS() + LIB + `
uniform sampler2D uAtlas;
uniform vec2 uAtlasSize;
uniform vec4 uCellT;          // cell w, cell h, gutter, rows (atlas texels)
uniform vec4 uCardA[64];      // heat, activity, age (s since major re-render), flash
uniform vec4 uCardB[64];      // hover, selected, progress, code (result + 4*role)
uniform vec3 uRole[5];
uniform float uGain;
uniform float uLift;
uniform float uSweep;
in vec2 vLocal; out vec4 fragColor;
void main(){
  float r, a; vec2 dr, da;
  polar(vLocal, r, a, dr, da);
  float pxR = max(length(dr), 1e-7);
  float pxT = max(length(da) * r, 1e-7);
  float s = a / TAU * SEG;
  float card = clamp(floor(s), 0.0, SEG - 1.0);
  float fs = s - card;                    // 0 at the low-angle edge
  float fy = 1.0 - fs;                    // canvas y (0 = top = high-angle edge)
  float fx = clamp((r - R0) / (R1 - R0), 0.0, 1.0);
  int ci = int(card);
  int rows = int(uCellT.w + 0.5);
  int colI = ci / rows;
  int rowI = rows - 1 - (ci - colI * rows);
  vec2 org = vec2(float(colI) * (uCellT.x + uCellT.z), float(rowI) * uCellT.y);
  vec2 txl = clamp(org + vec2(fx, fy) * uCellT.xy, org + 0.5, org + uCellT.xy - 0.5);
  vec2 k = vec2(uCellT.x / (R1 - R0), -uCellT.y * SEG / TAU);
  // slight negative LOD bias keeps minified text rows crisp (anisotropic filtering handles the rest)
  vec2 gx = vec2(dr.x, da.x) * k / uAtlasSize * 0.8;
  vec2 gy = vec2(dr.y, da.y) * k / uAtlasSize * 0.8;
  vec3 tex = textureGrad(uAtlas, txl / uAtlasSize, gx, gy).rgb;
  // logical texel footprint -> LOD (panorama calm, close-up crisp)
  float tpp = max(pxR * CW_L / (R1 - R0), pxT / r * CH_L * SEG / TAU);
  float lod = log2(max(tpp, 1.0));
  // minified glyph strokes average toward grey: lift them (gamma < 1) in the mid range so rows of
  // text still read as bright type, then relax again for the far panorama
  tex = pow(max(tex, vec3(0.0)), vec3(1.0 - uLift * smoothstep(0.6, 2.4, lod) + 0.6 * uLift * smoothstep(3.6, 5.4, lod)));

  vec4 A = uCardA[ci], B = uCardB[ci];
  float heat = min(A.x, 2.2), act = A.y, age = A.z, flash = A.w;
  float hov = B.x, sel = B.y;
  float code = B.w; float res = mod(code, 4.0); int role = int(floor(code / 4.0 + 0.01));

  float yL = fy * CH_L, xL = fx * CW_L;
  float rowF = (yL - TOP_L) / PITCH_L;
  float rowN = floor(rowF);

  // world-space scan sweep (a read head passing over the turntable)
  float aw = a + uRingRot;
  float behind = mod(uSweep - aw, TAU);
  float trail = exp(-behind * 6.5) * (1.0 - smoothstep(5.9, TAU, behind));
  float headD = (mod(aw - uSweep + PI, TAU) - PI) * r / pxT;

  // row glints: a line of text re-written now and then (more on active cards)
  float gseed = hash11(card * 13.17 + rowN * 7.31);
  float gph = uT * (0.35 + 0.25 * gseed) + gseed * 11.0;
  float gh = hash21(vec2(card * 3.1 + rowN, floor(gph)));
  float glint = step(0.955 - 0.06 * act - 0.03 * heat, gh) * exp(-fract(gph) * 7.0) * step(0.0, rowF) * step(rowF, 15.0);

  // type-in reveal after a major re-render
  float rev = 1.0, cursor = 0.0, fresh = 0.0;
  if (age < 3.0) {
    float front = max(age, 0.0) * 26.0;
    float fr = floor(front);
    if (rowN < fr) { fresh = exp(-(front - rowN - 1.0) * 0.55); }
    else if (rowN > fr) { rev = rowF < 0.0 ? 1.0 : 0.1; }
    else {
      float cx = fract(front);
      rev = fx < cx ? 1.0 : 0.1;
      cursor = (1.0 - smoothstep(0.0, 0.03, abs(fx - cx - 0.012))) * step(0.12, fract(rowF)) * step(fract(rowF), 0.92);
      fresh = 1.0;
    }
  }

  // mip averaging dims thin glyph strokes; compensate so the band reads as bright text at every zoom,
  // but ease off again in the far panorama so the ring never turns into a grey blob
  float lodFade = 1.0 + 0.85 * smoothstep(0.6, 2.6, lod) - 0.45 * smoothstep(3.4, 5.4, lod);
  float gain = uGain * lodFade;
  gain *= 1.0 + 0.55 * act + 0.25 * heat + 0.4 * hov + 0.55 * sel;
  gain *= 1.0 + 0.55 * trail + 0.9 * glint + 0.9 * fresh;
  gain *= rev;

  vec3 base = vec3(0.013 + 0.005 * hash11(card * 1.37 + 0.3));
  base += vec3(1.0, 0.94, 0.95) * 0.012 * heat + vec3(0.012) * trail;
  // soft knee: active text rises toward ~1.2 (into bloom) without blowing out into blur
  // (hue-preserving: compress by the max channel so tinted chips stay tinted instead of washing to white)
  vec3 tc = tex * gain;
  float tm = max(tc.r, max(tc.g, tc.b));
  if (tm > 0.9) tc *= (0.9 + 0.38 * (tm - 0.9)) / tm;
  vec3 c = base + tc;
  c += vec3(1.25) * cursor;

  // card frame distances (world)
  float dT = min(fs, 1.0 - fs) * (TAU / SEG) * r;
  float dR = min(r - R0, R1 - r);
  float ins = 0.0024;
  float ox = (dT - ins) / pxT, oy = (dR - ins) / pxR;
  float dpx = min(ox, oy);
  float outline = lineAA(dpx, 1.2);
  float nearCorner = step(dT - ins, 0.013) * step(dR - ins, 0.013);
  float bracket = lineAA(dpx - 0.5, 2.2) * nearCorner;
  vec3 rc = uRole[role];
  c += rc * outline * act * 0.34;
  c += vec3(0.75) * outline * hov + vec3(1.0) * bracket * hov;
  c += vec3(1.05) * outline * sel + vec3(1.45) * bracket * sel;

  // landing / outcome flash: light enters at the inner edge where the fiber plugs in
  vec3 fcol = res > 1.5 ? vec3(0.92, 0.65, 0.69) : (res > 0.5 && flash > 1.05 ? vec3(0.66, 0.86, 0.75) : vec3(1.0));
  c += fcol * flash * (0.65 * exp(-(r - R0) / 0.010) + 0.05);

  // slab edge highlights + the sweep head line
  c += vec3(0.24) * lineAA((r - R0) / pxR - 0.8, 1.0);
  c += vec3(0.30) * lineAA((R1 - r) / pxR - 0.8, 1.0);
  c += vec3(0.16) * lineAA(headD, 1.1) * (1.0 - smoothstep(3.6, 5.0, lod));

  fragColor = vec4(c, 1.0);
}`;

  const WALL_VS = () => PL.GLSL.HEAD + `
in vec3 aPos; in float aSide; out vec3 vL; out float vSide;
void main(){ vL = aPos; vSide = aSide; gl_Position = uViewProj * vec4(rot2(aPos.xy, uRingRot), aPos.z, 1.0); }`;

  const LABEL_LIB = `
uniform sampler2D uLabels;
uniform vec2 uLabelSize;
// label atlas: 10 x 10 cells of 48 x 32 texels; luv in [0,1]^2 (y down) maps to texels [x0, x0 + w] x [0, 32]
float labelAt(float idx, vec2 luv, vec2 gx, vec2 gy, float x0, float w){
  if (luv.x < 0.0 || luv.y < 0.0 || luv.x > 1.0 || luv.y > 1.0) return 0.0;
  vec2 cell = vec2(mod(idx, 10.0), floor(idx / 10.0)) * vec2(48.0, 32.0);
  vec2 t = cell + vec2(x0, 0.0) + clamp(luv * vec2(w, 32.0), vec2(0.5), vec2(w - 0.5, 31.5));
  return textureGrad(uLabels, t / uLabelSize, gx * vec2(w, 32.0) / uLabelSize, gy * vec2(w, 32.0) / uLabelSize).r;
}
`;

  /* slab: inner bevel (band edge R0 at z=0 down to RB at z=-HB, carries the
     paper numbers) + outer vertical wall (R1, z 0..-H). Opaque, lit by a
     world-fixed key light so a soft highlight sits still while the ring turns. */
  const WALL_FS = () => PL.GLSL.HEAD + DEFS() + LIB + LABEL_LIB + `
uniform float uH;
uniform float uHB;
uniform float uRB;
uniform vec4 uCardA[64];
uniform vec4 uCardB[64];
uniform vec3 uRole[5];
uniform float uSweep;
in vec3 vL; in float vSide; out vec4 fragColor;
void main(){
  float r, a; vec2 dr, da;
  polar(vL.xy, r, a, dr, da);
  float pxR = max(length(dr), 1e-7);
  float pxT = max(length(da) * r, 1e-7);
  vec2 rh = rot2(vL.xy / r, uRingRot);
  vec3 wp = vec3(rot2(vL.xy, uRingRot), vL.z);
  vec3 V = normalize(uEye - wp);
  vec3 Ld = normalize(vec3(-0.38, 0.62, 0.69));
  float s = a / TAU * SEG;
  float card = clamp(floor(s), 0.0, SEG - 1.0);
  float fs = s - card;
  int ci = int(card);
  vec4 A = uCardA[ci], B = uCardB[ci];
  float heat = min(A.x, 2.2), act = A.y, hov = B.x, sel = B.y;
  float dsg = min(fs, 1.0 - fs) * (TAU / SEG) * r / pxT;
  float aw = a + uRingRot;
  float headPx = abs(mod(aw - uSweep + PI, TAU) - PI) * r / pxT;
  vec3 col;
  if (vSide < 0.0) {
    float bw = R0 - uRB;
    float t = clamp((r - uRB) / bw, 0.0, 1.0);
    vec3 n = normalize(vec3(-(uHB / bw) * rh, 1.0));
    float dif = max(dot(n, Ld), 0.0);
    float spec = pow(max(dot(n, normalize(Ld + V)), 0.0), 48.0);
    float g = 0.035 + 0.12 * dif * dif + 0.42 * spec;
    // brushed concentric grain, faded out before it can alias
    float grain = hash11(floor(r * 6000.0)) - 0.5;
    g *= 1.0 + 0.35 * grain * (1.0 - smoothstep(0.25, 0.8, pxR * 6000.0));
    g *= mix(0.45, 1.0, smoothstep(0.0, 0.85, t));
    g *= 1.0 + 0.5 * hov + 0.9 * sel + 0.25 * heat;
    col = vec3(g);
    float pt = max(pxR / bw, 1e-5);
    col += vec3(0.30) * lineAA((1.0 - t) / pt - 0.7, 1.2);          // lip under the band edge
    col *= 1.0 - 0.7 * lineAA(t / pt - 0.6, 1.2);                    // dark crease at the bottom
    col *= 1.0 - 0.6 * lineAA(dsg, 1.0);                             // engraved separators
    col += vec3(0.22 + 0.3 * heat + 0.5 * sel) * lineAA(dsg, 1.0) * smoothstep(0.7, 0.9, t);
    // the paper number, printed on the bevel, reading outward like the cards
    float LW = bw * 0.94;
    float tOff = (fs - 0.5) * (TAU / SEG) * r;
    vec2 luv = vec2((r - uRB - bw * 0.03) / LW, 0.5 - tOff / LW);
    vec2 lgx = vec2(dr.x / LW, -da.x * r / LW), lgy = vec2(dr.y / LW, -da.y * r / LW);
    float capPx = LW * 0.5 / pxT;
    float lab = labelAt(card, luv, lgx, lgy, 8.0, 32.0) * smoothstep(2.2, 4.5, capPx);
    vec3 lc = mix(vec3(1.0), uRole[int(floor(B.w / 4.0 + 0.01))], 0.65 * act);
    col += lc * lab * (0.34 + 0.32 * heat + 0.6 * hov + 1.0 * sel + 0.4 * act);
    col += vec3(0.30) * exp(-headPx * headPx / 30.0);
  } else {
    float zN = clamp(-vL.z / uH, 0.0, 1.0);
    float pz = max(fwidth(zN), 1e-5);
    vec3 n = vec3(rh, 0.0);
    float dif = max(dot(n, Ld), 0.0);
    float spec = pow(max(dot(n, normalize(Ld + V)), 0.0), 36.0);
    float g = (0.03 + 0.10 * dif + 0.28 * spec) * mix(1.0, 0.35, zN);
    col = vec3(g);
    col *= 1.0 - 0.45 * lineAA((zN - 0.38) / pz, 1.0) - 0.3 * lineAA((zN - 0.72) / pz, 1.0);
    col += vec3(0.26) * lineAA(zN / pz - 0.7, 1.2);
    col += vec3(0.05) * lineAA((1.0 - zN) / pz - 0.7, 1.0);
    col += vec3(0.18 + 0.25 * heat) * lineAA(dsg, 1.0) * (1.0 - smoothstep(0.25, 0.5, zN));
    float deg = a * 360.0 / TAU;
    float sp = (TAU / 360.0) * r / pxT;
    col += vec3(0.03) * lineAA(abs(fract(deg + 0.5) - 0.5) * (TAU / 360.0) * r / pxT, 1.0) * smoothstep(3.0, 6.0, sp) * (1.0 - zN);
  }
  fragColor = vec4(col, 1.0);
}`;

  const RAIL_VS = BAND_VS;
  const RAIL_FS = () => PL.GLSL.HEAD + DEFS() + LIB + LABEL_LIB + `
uniform vec4 uCardA[64];
uniform vec4 uCardB[64];
uniform vec4 uAgents[12];     // segment (or -1), progress, role index, state (1 working, 0.5 inbound)
uniform vec3 uRole[5];
uniform float uSweep;
in vec2 vLocal; out vec4 fragColor;

void main(){
  float r, a; vec2 dr, da;
  polar(vLocal, r, a, dr, da);
  float pxR = max(length(dr), 1e-7);
  float pxT = max(length(da) * r, 1e-7);
  float s = a / TAU * SEG;
  float card = clamp(floor(s), 0.0, SEG - 1.0);
  float fs = s - card, fy = 1.0 - fs;
  int ci = int(card);
  vec4 A = uCardA[ci], B = uCardB[ci];
  float heat = min(A.x, 2.2), act = A.y, hov = B.x, sel = B.y;
  float boost = 1.0 + 0.55 * heat + 1.3 * hov + 2.0 * sel + 0.35 * act;
  float deg = a * 360.0 / TAU;
  float aw = a + uRingRot;
  float behind = mod(uSweep - aw, TAU);
  float headPx = abs(mod(aw - uSweep + PI, TAU) - PI) * r / pxT;
  float sweep = exp(-headPx * headPx / 60.0) + 0.35 * exp(-behind * 7.0);
  vec3 c = vec3(0.0);

  if (r < R0) {
    // ---------------- inner rail
    c += vec3(0.56) * lineAA((r - R_IN) / pxR, 1.35 * max(1.0, uDpr / 1.5)) * (0.75 + 0.25 * boost) * (1.0 + 1.1 * sweep);
    c += vec3(0.09) * lineAA((r - (R_IN + 0.0172)) / pxR, 1.0);
    // ruler: 1° (fine) / 5° / 10° ticks growing outward from the rail
    float sp1 = (TAU / 360.0) * r / pxT;
    float di = floor(deg + 0.5);
    float is5 = step(mod(di, 5.0), 0.5), is10 = step(mod(di, 10.0), 0.5);
    float L = mix(mix(0.0060, 0.0098, is5), 0.0146, is10);
    float vis = mix(mix(smoothstep(2.4, 5.0, sp1), smoothstep(2.4, 5.0, sp1 * 5.0), is5), smoothstep(2.0, 4.0, sp1 * 10.0), is10);
    float tk = lineAA(abs(deg - di) * (TAU / 360.0) * r / pxT, 1.0) * rangeAA(r, R_IN, R_IN + L, pxR) * vis;
    c += vec3(mix(mix(0.24, 0.36, is5), 0.50, is10)) * tk * (0.7 + 0.3 * boost);
    // short segment marks on the faint guide circle (cards continue toward the rail)
    float dsg = min(fs, 1.0 - fs) * (TAU / SEG) * r / pxT;
    c += vec3(0.20) * lineAA(dsg, 1.0) * rangeAA(r, R_IN + 0.0150, R_IN + 0.0205, pxR);
    // agent progress arcs just inside the rail
    float RA = R_IN - 0.0050;
    float onArc = lineAA((r - RA) / pxR, 1.7);
    float onHead = lineAA((r - RA) / pxR, 3.4);
    if (onHead > 0.0) {
      for (int k = 0; k < 12; k++) {
        vec4 ag = uAgents[k];
        if (abs(ag.x - card) < 0.5) {
          vec3 rc = uRole[int(ag.z + 0.5)];
          if (ag.w > 0.75) {
            float on = 1.0 - smoothstep(ag.y - 0.004, ag.y + 0.004, fy);
            c += rc * onArc * (0.10 + 1.05 * on);
            float hd = abs(fy - ag.y) * (TAU / SEG) * r / pxT;
            c += rc * 1.7 * exp(-hd * hd / 6.0) * onHead;
          } else {
            float dash = step(0.5, fract(fy * 9.0 - uT * 2.5));
            c += rc * onArc * 0.45 * dash * ag.y;
          }
        }
      }
    }
    // the sweep head crosses the gap as a short bright stroke
    c += vec3(0.32) * exp(-headPx * headPx / 3.0) * rangeAA(r, R_IN, RB, pxR);
  } else {
    // ---------------- status pips: one tiny progress bar per paper, between band and rail
    float RP = 0.5 * (R1 + R_OUT);
    float pw = max(1.3, 0.0022 / pxR);
    float onP = lineAA((r - RP) / pxR, pw);
    float res = mod(B.w, 4.0);
    vec3 pc = res > 1.5 ? vec3(0.95, 0.66, 0.71) : (res > 0.5 ? vec3(0.66, 0.88, 0.76) : vec3(1.0));
    float prog = B.z;
    float inSeg = rangeAA(fy, 0.08, 0.92, max(pxT / ((TAU / SEG) * r), 1e-4));
    float bar = rangeAA(fy, 0.08, 0.08 + 0.84 * prog, max(pxT / ((TAU / SEG) * r), 1e-4));
    float blink = act > 0.05 ? 0.75 + 0.25 * sin(uT * 6.0 + card) : 1.0;
    c += vec3(0.06) * onP * inSeg;
    c += pc * onP * bar * (0.30 + 0.34 * prog + 0.75 * act * blink + 0.7 * sel + 0.45 * hov);
    // outer rail
    c += vec3(0.50) * lineAA((r - R_OUT) / pxR, 1.2 * max(1.0, uDpr / 1.5)) * (1.0 + 0.9 * sweep) * (0.8 + 0.2 * boost);
    // vernier ruler: 0.25° / 1° / 5° / 10°
    float q = deg * 4.0;
    float qi = floor(q + 0.5);
    float sp = (TAU / 1440.0) * r / pxT;
    float i1 = step(mod(qi, 4.0), 0.5), i5 = step(mod(qi, 20.0), 0.5), i10 = step(mod(qi, 40.0), 0.5);
    float lo = mix(mix(mix(0.0021, 0.0038, i1), 0.0048, i5), 0.0056, i10);
    float hi = mix(mix(mix(0.0021, 0.0046, i1), 0.0072, i5), 0.0098, i10);
    float vis = mix(mix(mix(smoothstep(2.4, 4.5, sp), smoothstep(2.4, 4.5, sp * 4.0), i1), smoothstep(2.2, 4.5, sp * 20.0), i5), smoothstep(2.0, 4.0, sp * 40.0), i10);
    float tk = lineAA(abs(q - qi) * (TAU / 1440.0) * r / pxT, 1.0) * rangeAA(r, R_OUT - lo, R_OUT + hi, pxR) * vis;
    c += vec3(mix(mix(mix(0.20, 0.32, i1), 0.42, i5), 0.56, i10)) * tk * (0.8 + 0.2 * boost);
    // degree labels every 10°, set along the circle just outside the ruler
    float d10 = floor(deg / 10.0 + 0.5);
    float tO = (deg - d10 * 10.0) * (TAU / 360.0) * r;
    float DH = 0.0092, DWd = DH * 1.5, DR0 = R_OUT + 0.0102;
    vec2 duv = vec2(0.5 - tO / DWd, (DR0 + DH - r) / DH);
    vec2 dgx = vec2(-da.x * r / DWd, -dr.x / DH), dgy = vec2(-da.y * r / DWd, -dr.y / DH);
    float dcap = DH * 0.5 / max(pxR, 1e-7);
    c += vec3(0.42) * labelAt(64.0 + mod(d10, 36.0), duv, dgx, dgy, 0.0, 48.0) * smoothstep(2.6, 4.5, dcap);
  }
  fragColor = vec4(c, max(c.r, max(c.g, c.b)));
}`;

  /* ---------------------------------------------------------------- meshes */
  function annulus(rA, rB, n) {
    const v = new Float32Array((n + 1) * 4);
    for (let k = 0; k <= n; k++) {
      const a = (k / n) * TAU, c = Math.cos(a), s = Math.sin(a);
      v.set([c * rA, s * rA, c * rB, s * rB], k * 4);
    }
    return v;
  }
  function slabStrip(rTop, zTop, rBot, zBot, side, n) {
    const v = new Float32Array((n + 1) * 8);
    for (let k = 0; k <= n; k++) {
      const a = (k / n) * TAU, c = Math.cos(a), s = Math.sin(a);
      v.set([c * rTop, s * rTop, zTop, side, c * rBot, s * rBot, zBot, side], k * 8);
    }
    return v;
  }
  function makeVAO(prog, data, layout) {
    const gl = PL.stage.gl;
    const vao = gl.createVertexArray(), vbo = gl.createBuffer();
    gl.bindVertexArray(vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
    gl.bufferData(gl.ARRAY_BUFFER, data, gl.STATIC_DRAW);
    const stride = layout.reduce((s, l) => s + l[1], 0) * 4;
    let off = 0;
    for (const [name, size] of layout) {
      const loc = gl.getAttribLocation(prog.gl, name);
      if (loc >= 0) { gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc, size, gl.FLOAT, false, stride, off); }
      off += size * 4;
    }
    gl.bindVertexArray(null);
    return vao;
  }

  /* ---------------------------------------------------------------- textures */
  function buildAtlas(stage) {
    const gl = stage.gl;
    const maxT = Math.min(stage.maxTex || 4096, 8192);
    // 4 columns x 16 rows of cells; halve the texel density on small-texture GPUs
    S.cols = 4; S.rows = 16;
    S.scale = 1;
    while ((S.cols * (CW + GUT) - GUT) * S.scale > maxT || S.rows * CH * S.scale > maxT) S.scale *= 0.5;
    S.cwT = Math.round(CW * S.scale); S.chT = Math.round(CH * S.scale); S.gutT = Math.round(GUT * S.scale);
    S.AW = S.cols * (S.cwT + S.gutT) - S.gutT;
    S.AH = S.rows * S.chT;
    const levels = (S.levels = Math.floor(Math.log2(Math.max(S.AW, S.AH))) + 1);
    const tex = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texStorage2D(gl.TEXTURE_2D, levels, gl.RGBA8, S.AW, S.AH);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    if (stage.aniso) gl.texParameterf(gl.TEXTURE_2D, stage.aniso.TEXTURE_MAX_ANISOTROPY_EXT, Math.min(16, stage.anisoMax || 1));
    S.atlas = tex;
    // scratch canvas (one cell); alpha:true keeps text AA grayscale (no LCD fringes)
    const c = document.createElement('canvas');
    c.width = S.cwT; c.height = S.chT;
    S.scratch = c;
    S.sctx = c.getContext('2d', { alpha: true });
    ctx = S.sctx;
  }
  function cellOrigin(i) { const col = Math.floor(i / S.rows), row = S.rows - 1 - (i % S.rows); return [col * (S.cwT + S.gutT), row * S.chT]; }
  /* per-cell mips: how many levels keep every cell (and its gutter) on whole texels */
  function cellMipLevels() {
    let k = 0;
    const ok = (v, s) => v % (1 << s) === 0;
    while (k < 6 && ok(S.cwT + S.gutT, k + 1) && ok(S.cwT, k + 1) && ok(S.chT, k + 1)) k++;
    return Math.min(k, S.levels - 1);
  }
  function initCellMips(gl) {
    S.mipCell = cellMipLevels();
    S.fboR = gl.createFramebuffer(); S.fboD = gl.createFramebuffer();
    S.cellMips = S.mipCell > 0;
  }
  /* box-downsample one cell from level k-1 into level k, k = 1..mipCell, on the GPU (exact 2:1 LINEAR blit) */
  function blitCellMips(gl, x, y) {
    for (let k = 1; k <= S.mipCell; k++) {
      gl.bindFramebuffer(gl.READ_FRAMEBUFFER, S.fboR);
      gl.framebufferTexture2D(gl.READ_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, S.atlas, k - 1);
      gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, S.fboD);
      gl.framebufferTexture2D(gl.DRAW_FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, S.atlas, k);
      const sx = x >> (k - 1), sy = y >> (k - 1), sw = S.cwT >> (k - 1), sh = S.chT >> (k - 1);
      gl.blitFramebuffer(sx, sy, sx + sw, sy + sh, sx >> 1, sy >> 1, (sx + sw) >> 1, (sy + sh) >> 1, gl.COLOR_BUFFER_BIT, gl.LINEAR);
    }
    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, null);
    gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, null);
  }
  function uploadCard(i) { ctx = S.sctx; renderCard(i); pushCard(i); }
  /* upload the scratch canvas (holding card i) into its atlas cell + that cell's mips */
  function pushCard(i) {
    const gl = PL.stage.gl;
    const [x, y] = cellOrigin(i);
    gl.bindTexture(gl.TEXTURE_2D, S.atlas);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    gl.texSubImage2D(gl.TEXTURE_2D, 0, x, y, gl.RGBA, gl.UNSIGNED_BYTE, S.scratch);
    S.lastRender[i] = PL.time.real;
    if (S.cellMips && S.ready) blitCellMips(gl, x, y);
    S.mipDirty = true;
  }
  /* full chain (boot, fallback) or only the far levels below the per-cell ones */
  function regenMips(full) {
    const gl = PL.stage.gl;
    gl.bindTexture(gl.TEXTURE_2D, S.atlas);
    if (full || !S.cellMips) gl.generateMipmap(gl.TEXTURE_2D);
    else {
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, S.mipCell);
      gl.generateMipmap(gl.TEXTURE_2D);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, 0);
    }
    S.mipDirty = false; S.lastMip = PL.time.real;
  }
  function buildLabels() {
    const c = document.createElement('canvas');
    c.width = 480; c.height = 320;
    const x = c.getContext('2d');
    x.fillStyle = '#000'; x.fillRect(0, 0, 480, 320);
    x.fillStyle = '#fff'; x.textAlign = 'center'; x.textBaseline = 'alphabetic';
    for (let k = 0; k < 100; k++) {
      const cx = (k % 10) * 48 + 24, cy = Math.floor(k / 10) * 32;
      if (k < 64) { x.font = PL.font(23, 700); x.fillText(PL.pad(k + 1), cx, cy + 24); }
      else { x.font = PL.font(21, 700); x.fillText(PL.pad((k - 64) * 10, 3), cx, cy + 23); }
    }
    S.labelCanvas = c;
    return PL.gfx.textureFromCanvas(c, { mips: true });
  }

  /* ---------------------------------------------------------------- late fonts */
  function fontSig() {
    try { return document.fonts && document.fonts.check ? (document.fonts.check(PL.font(11, 400)) && document.fonts.check(PL.font(11, 700)) ? 1 : 0) : 1; }
    catch (e) { return 1; }
  }
  function rebuildText() {
    for (const k in cwCache) delete cwCache[k];
    if (S.sctx) { S.sctx.font = '10px serif'; }   // force the next font() to re-resolve the family
    _font = '';
    // re-render every card, the ones on screen first (nearest the frame centre first): the queue drains
    // at one card per two frames, so the visible band switches to the web font within ~0.5 s
    const st = PL.stage, order = [];
    for (let i = 0; i < SEG; i++) {
      let pri = 1e9;
      try {
        const a = PL.sim.paperAngle(i), rm = (R0 + R1) * 0.5;
        const p = st.project(Math.cos(a) * rm, Math.sin(a) * rm, 0);
        if (p && !p.behind && p.x > -40 && p.y > -40 && p.x < st.w + 40 && p.y < st.h + 40) pri = Math.hypot(p.x - st.w / 2, p.y - st.h / 2);
      } catch (e) { /* keep index order */ }
      order.push([pri, i]);
    }
    order.sort((x, y) => x[0] - y[0] || x[1] - y[1]);
    const prev = new Map(S.dirty);
    S.dirty.clear();
    for (const [, i] of order) S.dirty.set(i, !!prev.get(i));
    const old = S.labels;
    S.labels = buildLabels();
    if (old && old.tex) PL.stage.gl.deleteTexture(old.tex);
  }

  /* ---------------------------------------------------------------- kinds per card (no equal neighbours) */
  function assignKinds() {
    const R = PL.mulberry32(0x7a11);
    let prev = -1;
    for (let i = 0; i < SEG; i++) {
      let k;
      do { k = Math.floor(R() * KINDS.length); } while (k === prev || (i === SEG - 1 && k === S.kind[0]));
      S.kind[i] = k; prev = k;
    }
  }

  /* ================================================================ module */
  PL.stageModule('ring', {
    order: 30,
    init(stage) {
      const gl = stage.gl;
      const sim = PL.sim;
      assignKinds();
      seedLogs();
      for (let i = 0; i < SEG; i++) {
        const p = sim.papers[i];
        const R = paperRng(p, 3);
        S.tok[i] = 14 + p.eqs * 1.6 + p.pages * 2.2 + p.stage * 16 + R() * 40;
        S.jobs[i] = p.stage * 2 + Math.floor(R() * 3);
      }
      const roles = [[0.9, 0.9, 0.9], ...['read', 'build', 'review', 'UI'].map((k) => PL.hexToRgb(PL.DATA.ROLE_COLOR[k]))];
      roles.forEach((c, k) => S.roleU.set(c, k * 3));

      S.progs.band = stage.program('ring:band', BAND_VS(), BAND_FS());
      S.progs.wall = stage.program('ring:wall', WALL_VS(), WALL_FS());
      S.progs.rail = stage.program('ring:rails', RAIL_VS(), RAIL_FS());
      S.vaos.band = makeVAO(S.progs.band, annulus(R0, R1, NSEG_BAND), [['aPos', 2]]);
      const wi = slabStrip(R0, 0, RB, -HB, -1, NSEG_WALL), wo = slabStrip(R1, 0, R1, -WALL_H, 1, NSEG_WALL);
      const wd = new Float32Array(wi.length + wo.length); wd.set(wi, 0); wd.set(wo, wi.length);
      S.vaos.wall = makeVAO(S.progs.wall, wd, [['aPos', 3], ['aSide', 1]]);
      S.wallCount = NSEG_WALL * 2 + 2;
      const ri = annulus(R_IN - 0.0115, RB, NSEG_BAND), ro = annulus(R1, R_OUT + 0.0205, NSEG_BAND);
      const rd = new Float32Array(ri.length + ro.length); rd.set(ri, 0); rd.set(ro, ri.length);
      S.vaos.rail = makeVAO(S.progs.rail, rd, [['aPos', 2]]);
      S.railCount = NSEG_BAND * 2 + 2;

      S.ready = false; S.pend = null;
      buildAtlas(stage);
      initCellMips(gl);
      S.fontSig = fontSig();
      S.labels = buildLabels();
      for (let i = 0; i < SEG; i++) uploadCard(i);
      regenMips(true);
      bindBus();
      S.ready = true;
      // probe the per-cell blit path once (one sync at boot); fall back to whole-chain mips if refused
      if (S.cellMips) {
        for (let k = 0; k < 8 && gl.getError() !== gl.NO_ERROR; k++) { /* drain earlier errors */ }
        blitCellMips(gl, ...cellOrigin(0));
        if (gl.getError() !== gl.NO_ERROR) { S.cellMips = false; regenMips(true); }
      }
      // a web font that arrives after boot: rebuild glyph metrics, cards and labels once it is usable
      // main.js emits 'fontsready' once for a late font; document.fonts 'loadingdone' is the fallback trigger.
      // Whichever comes first rebuilds; the other then sees the same font state and does nothing.
      const onFonts = (force) => {
        if (!S.ready) return;
        const sig = fontSig();
        if (sig === S.fontSig && !(force === true && !S.fontRebuilt)) return;
        S.fontSig = sig; S.fontRebuilt = true;
        rebuildText();
      };
      S.onFonts = onFonts;
      PL.bus.on('fontsready', () => onFonts(true));   // bus subscriptions are re-made by every (re-)init
      // the DOM listener is not tracked by gl.js: bind it once, always calling the latest init's handler
      if (!S.fontListen && document.fonts && document.fonts.addEventListener) { S.fontListen = true; document.fonts.addEventListener('loadingdone', () => S.onFonts(false)); }
      // debug hook: PL.ring.card(i) returns a canvas with that card's current cell
      PL.ring = {
        get atlasRadial() { return S.cwT || CW; },   // texels across the band (gl.js limits zoom-in so cards are never magnified > 1.3x)
        state: S,
        card(i) { if (S.pend) { pushCard(S.pend.i); S.pend = null; } ctx = S.sctx; renderCard(i); const c = document.createElement('canvas'); c.width = S.cwT; c.height = S.chT; c.getContext('2d').drawImage(S.scratch, 0, 0); return c; },
        kindOf: (i) => KINDS[S.kind[i]],
      };
    },

    update(dt, t, stage) {
      if (!S.ready) return;
      const sim = PL.sim;
      const rdt = PL.time.rdt || 1 / 60;
      // live tokens per paper (from the agents actually working on it)
      for (const a of sim.agents) if (a.state === 'working' && a.paper >= 0) S.tok[a.paper] += (a.rate * dt) / 1000;
      // hover / selection: overlay writes PL.stage.hover/selected; bus events are the fallback
      const hv = Number.isInteger(stage.hover) ? stage.hover : S.busHover;
      const sl = Number.isInteger(stage.selected) ? stage.selected : S.busSel;
      const A = S.cardA, B = S.cardB;
      for (let i = 0; i < SEG; i++) {
        const p = sim.papers[i];
        const ag = p.agent >= 0 ? sim.agents[p.agent] : null;
        const working = ag && ag.state === 'working' ? 1 : 0;
        S.act[i] = PL.damp(S.act[i], working, working ? 4 : 1.6, rdt);
        S.hov[i] = PL.damp(S.hov[i], i === hv ? 1 : 0, 10, rdt);
        S.sel[i] = PL.damp(S.sel[i], i === sl ? 1 : 0, 8, rdt);
        S.flash[i] *= Math.exp(-rdt * 2.2);
        A[i * 4] = sim.heat[i];
        A[i * 4 + 1] = S.act[i];
        A[i * 4 + 2] = clock() - S.t0[i];
        A[i * 4 + 3] = S.flash[i];
        const res = p.result === 'match' ? 1 : p.result === 'review' ? 2 : 0;
        const role = ag ? ROLE_IDX[ag.role] || 0 : 0;
        B[i * 4] = S.hov[i];
        B[i * 4 + 1] = S.sel[i];
        B[i * 4 + 2] = PL.clamp(p.progress + (working ? ag.progress * 0.2 : 0));
        B[i * 4 + 3] = res + 4 * role;
      }
      const U = S.agentsU;
      for (let k = 0; k < 12; k++) {
        const a = sim.agents[k];
        if (a && a.paper >= 0 && (a.state === 'working' || a.state === 'dispatch')) {
          const travel = a.state === 'dispatch' ? PL.clamp((sim.t - (a.t0 || sim.t)) / (a.travel || 1)) : a.progress;
          U[k * 4] = a.paper; U[k * 4 + 1] = PL.clamp(travel); U[k * 4 + 2] = ROLE_IDX[a.role] || 0; U[k * 4 + 3] = a.state === 'working' ? 1 : 0.5;
        } else { U[k * 4] = -1; U[k * 4 + 1] = 0; U[k * 4 + 2] = 0; U[k * 4 + 3] = 0; }
      }
      // slow live refresh of working cards (token counters, current line), no type-in
      S.refreshAcc += rdt;
      if (S.refreshAcc > 0.7) {
        S.refreshAcc = 0;
        for (let n = 0; n < SEG; n++) {
          const i = (S.refreshCursor + n) % SEG;
          if (sim.papers[i].agent >= 0 && PL.time.real - S.lastRender[i] > 2.5) { markDirty(i, false); S.refreshCursor = (i + 1) % SEG; break; }
        }
      }
      // VALIDATE refresh beam (streaks.js): each card re-types as the beam passes it
      const scan = PL.streaks && PL.streaks.scan;
      if (scan && scan.t) {
        for (let i = 0; i < SEG; i++) if (scan.t[i] > S.scanSeen[i] && scan.t[i] > -1e3) { S.scanSeen[i] = scan.t[i]; S.flash[i] = Math.max(S.flash[i], 0.45); markDirty(i, true); }
      }
      // card refresh, split over two frames so no frame pays for both halves: raster one dirty card into
      // the scratch canvas, then upload it (texSubImage2D + per-cell mip blits) on the next frame
      if (S.pend) {
        const { i, major } = S.pend;
        S.pend = null;
        pushCard(i);
        if (major) S.t0[i] = clock();
      } else {
        for (const [i, major] of S.dirty) {
          S.dirty.delete(i);
          ctx = S.sctx;
          renderCard(i);
          S.pend = { i, major };
          break;
        }
      }
      // per-cell mips are already current; only the tiny far levels are batched
      if (S.mipDirty && PL.time.real - S.lastMip >= (S.cellMips ? 0.5 : 0.25)) regenMips(false);
    },

    draw(stage) {
      if (!S.ready) return;
      const gl = stage.gl;
      const sweep = (clock() * 0.165 + 1.1) % TAU;
      // 1) slab walls (opaque, below z = 0, visible where the camera tilts)
      const pw = S.progs.wall.use();
      gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, S.labels.tex);
      pw.set('uLabels', 1);
      pw.set('uLabelSize', [480, 320]);
      pw.set('uT', clock());
      pw.set('uH', WALL_H);
      pw.set('uHB', HB);
      pw.set('uRB', RB);
      pw.set('uCardA', S.cardA);
      pw.set('uCardB', S.cardB);
      pw.set('uRole', S.roleU);
      pw.set('uSweep', sweep);
      stage.blend('none');
      gl.bindVertexArray(S.vaos.wall);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, S.wallCount);
      gl.drawArrays(gl.TRIANGLE_STRIP, S.wallCount, S.wallCount);
      // 2) the band (opaque, occludes the network behind it)
      const pb = S.progs.band.use();
      gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, S.atlas);
      pb.set('uT', clock());
      pb.set('uAtlas', 0);
      pb.set('uAtlasSize', [S.AW, S.AH]);
      pb.set('uCellT', [S.cwT, S.chT, S.gutT, S.rows]);
      pb.set('uCardA', S.cardA);
      pb.set('uCardB', S.cardB);
      pb.set('uRole', S.roleU);
      pb.set('uGain', S.tune.gain);
      pb.set('uLift', S.tune.lift);
      pb.set('uSweep', sweep);
      gl.bindVertexArray(S.vaos.band);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, NSEG_BAND * 2 + 2);
      // 3) rails, rulers, labels, arcs, pips (additive light)
      const pr = S.progs.rail.use();
      gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, S.labels.tex);
      pr.set('uT', clock());
      pr.set('uLabels', 1);
      pr.set('uLabelSize', [480, 320]);
      pr.set('uCardA', S.cardA);
      pr.set('uCardB', S.cardB);
      pr.set('uAgents', S.agentsU);
      pr.set('uRole', S.roleU);
      pr.set('uSweep', sweep);
      stage.blend('add');
      gl.bindVertexArray(S.vaos.rail);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, S.railCount);
      gl.drawArrays(gl.TRIANGLE_STRIP, S.railCount, S.railCount);
      gl.bindVertexArray(null);
      gl.activeTexture(gl.TEXTURE0);
    },
  });
})();
