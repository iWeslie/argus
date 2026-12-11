/* =====================================================================
   ARGUS — panel: METHOD WORKSPACE
   A code editor that writes the reproduction script for the method a BUILD
   agent is currently working on. Lines type out keystroke by keystroke at a
   block caret (bursty speed that follows the model's token rate, the odd
   typo + backspace, instant auto-indent), then the view scrolls up.
   Content cycles: method-specific kernel (per PL.DATA.METHODS) -> the shared
   harness (PL.DATA.CODE, in the reference's order) -> solver core with
   values from the live paper (page, scene, method id).
   Syntax tones: calls bright, args dim, numbers faint lavender, strings dim.
   meta: "method.py · M05" = method of the block being typed.
   Expanded: change gutter, current-line band, minimap, completion popup,
   status bar (Ln/Col, method, paper, scene matches). Narrow overlays (phone)
   drop the minimap; tabs, breadcrumb and status items are laid out so they
   never overlap (items that do not fit are dropped, right side first).
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const { clamp, lerp } = PL;

  /* ------------------------------------------------------------ program text */
  const LIB = {
    semi_lagrangian: [
      'def advect(q, u, dt):',
      '    x0 = grid.centers - dt * u.at(grid)',
      '    q1 = interp_cubic(q, x0)',
      '    return clamp_extrema(q1, q, x0)',
    ],
    mac_projection: [
      'def project(u, dx, tol=1e-6):',
      '    rhs = div(u) / dx',
      '    p = pcg(laplacian(dx), rhs, tol=tol)',
      '    return u - dx * grad(p)',
    ],
    flip_pic: [
      'def transfer(parts, grid, alpha=0.97):',
      '    g0 = p2g(parts, grid)',
      '    g1 = project(add_forces(g0, dt))',
      '    v_flip = parts.v + g2p(g1 - g0)',
      '    parts.v = lerp(g2p(g1), v_flip, alpha)',
      '    return parts',
    ],
    sph_kernel: [
      'def W(r, h):',
      '    q = r / h',
      '    s = 8 / (pi * h**3)',
      '    return s * cubic_spline(q)',
      'rho = sum_neighbors(m * W(r_ij, h))',
      'p = k * ((rho / rho0)**7 - 1)',
    ],
    vorticity_conf: [
      'def confine(u, eps=0.35):',
      '    w = curl(u)',
      '    n = normalize(grad(abs(w)))',
      '    return u + dt * eps * dx * cross(n, w)',
    ],
    multigrid_poisson: [
      'def v_cycle(p, rhs, level=0):',
      '    p = smooth(p, rhs, iters=2)',
      '    r = restrict(rhs - A(p))',
      '    e = v_cycle(zeros_like(r), r, level + 1)',
      '    p = p + prolong(e)',
      '    return smooth(p, rhs, iters=2)',
    ],
    level_set: [
      'def reinit(phi, iters=12):',
      '    s = phi / sqrt(phi**2 + dx**2)',
      '    for _ in range(iters):',
      '        phi -= dtau * s * (gnorm(phi) - 1)',
      '    return phi',
    ],
    apic_transfer: [
      'def p2g_apic(parts, grid):',
      '    for p in parts:',
      '        w, dw = bspline(p.x - grid.nodes)',
      '        grid.mv += w * (p.v + p.C @ dx_ip)',
      '    return grid.normalize()',
    ],
    xpbd_constraint: [
      'def solve(c, x, lam, alpha, dt):',
      '    a = alpha / dt**2',
      '    dlam = (-c.C(x) - a * lam) / (c.w + a)',
      '    x += c.grad(x) * c.inv_m * dlam',
      '    return x, lam + dlam',
    ],
    mpm_stress: [
      'def stress(F, mu=0.4, lam=1.2):',
      '    J = det(F)',
      '    R, S = polar(F)',
      '    return 2*mu*(F - R) @ F.T + lam*(J-1)*J',
    ],
    neural_projection: [
      'def project_nn(u, model):',
      '    d = div(u)',
      '    p = model(d[None], ckpt="v3")[0]',
      '    return u - grad(p)',
      'loss = mse(div(project_nn(u)), 0)',
    ],
  };
  const CORE = [
    'cfg = paper.settings(page={page})',
    'seed_everything(1337)',
    'grid = MACGrid(n={n}, dx=1/{n})',
    'u = advect(u, u, dt)',
    'p = solve_poisson(div(u), tol={tol})',
    'u = u - dt * grad(p)',
    'r = norm(u - u_ref) / norm(u_ref)',
    'assert r < 2.5e-3, "residual"',
    'log.scene({scene}, r, cfl=dt*umax/dx)',
    'emit("review", method.id)',
  ];
  const KW = new Set(['def', 'return', 'for', 'in', 'if', 'else', 'elif', 'assert', 'import', 'from', 'with', 'as', 'while', 'not', 'and', 'or', 'None', 'True', 'False', 'lambda', 'yield', 'class', 'try', 'except', 'raise', 'pass', 'is']);
  const VOCAB = ['load_collection', 'load_config', 'log_scene', 'extract_equations', 'extract_settings', 'shared_scene', 'shared_inputs', 'step', 'stage', 'check_mass', 'check_stability', 'check_bounds', 'compare_reference', 'compare_figures', 'attach_page_references', 'retain_missing_details', 'package_clean_checkout', 'project', 'project_nn', 'pcg', 'p2g', 'g2p', 'advect', 'add_forces', 'interp_cubic', 'clamp_extrema', 'curl', 'cross', 'normalize', 'norm', 'grad', 'gnorm', 'div', 'det', 'polar', 'smooth', 'solve_poisson', 'seed_everything', 'emit', 'restrict', 'prolong', 'range', 'sqrt', 'sum_neighbors', 'bspline', 'mse', 'model', 'laplacian', 'cubic_spline', 'zeros_like', 'v_cycle', 'MACGrid', 'settings', 'scene', 'abs'];

  /* tones (rgb) */
  const TONE = {
    fn: [236, 236, 236], kw: [206, 206, 214], id: [192, 192, 192], at: [184, 184, 184],
    ar: [128, 128, 128], nu: [158, 152, 208], st: [128, 136, 131], cm: [84, 84, 84], op: [118, 118, 118], pu: [132, 132, 132],
  };
  const RE = /(#.*$)|("[^"]*"?|'[^']*'?)|(\d+\.?\d*(?:e[-+]?\d+)?)|([A-Za-z_][A-Za-z_0-9]*)|(\s+)|([()[\]{}])|([^\sA-Za-z_0-9"'#()[\]{}]+)/g;
  function tokenize(line) {
    const out = [];
    let depth = 0, prev = '', m;
    RE.lastIndex = 0;
    while ((m = RE.exec(line))) {
      const s = m[0], at = m.index;
      let c;
      if (m[1]) c = 'cm';
      else if (m[2]) c = 'st';
      else if (m[3]) c = 'nu';
      else if (m[4]) {
        if (KW.has(s)) c = 'kw';
        else if (line.charAt(RE.lastIndex) === '(') c = 'fn';
        else if (depth > 0) c = 'ar';
        else if (prev === '.') c = 'at';
        else c = 'id';
      } else if (m[5]) continue;
      else if (m[6]) { c = 'pu'; if ('([{'.includes(s)) depth++; else depth = Math.max(0, depth - 1); }
      else c = 'op';
      out.push([at, s, c]);
      prev = s;
      if (m[0].length === 0) RE.lastIndex++;
    }
    return out;
  }

  /* ------------------------------------------------------------ state */
  const S = {
    api: null, cv: null, ctx: null, L: null,
    lines: [],            // committed: {num, text, tok, t}
    cur: null,            // {num, target, buf, ops, oi, tok, m}
    queue: [], acc: -0, lastKey: -1e9, scroll: -0, nextNum: 1,
    block: null,          // {m, p} method/paper of the block being typed
    landPaper: -1, meta: '', lastReal: -0, typedTotal: 0, rng: PL.mulberry32(5150),
    setMeta: null, bgCss: null, fadeGr: null, fadeX: -1, fadeBg: '', metaId: '', metaW: -1, metaEx: null, flip: false, wasSliding: false,
  };

  function pickContext() {
    const sim = PL.sim;
    let p = S.landPaper >= 0 ? sim.papers[S.landPaper] : null;
    S.landPaper = -1;
    if (!p) {
      const a = sim.agents.find((x) => x.role === 'build' && x.state === 'working' && x.paper >= 0);
      if (a) p = sim.papers[a.paper];
    }
    if (!p) {
      const c = sim.papers.filter((x) => x.stage === 2 || x.stage === 3);
      p = c.length ? c[Math.floor(S.rng() * c.length)] : sim.papers[Math.floor(S.rng() * 64)];
    }
    return { p, m: sim.methods[p.method] };
  }
  function fill(s, ctx) {
    const { p } = ctx;
    return s.replace('{page}', String(1 + (p.pages * 7 + p.i) % p.pages)).replace(/\{n\}/g, String([64, 128, 256, 512][p.i % 4]))
      .replace('{tol}', ['1e-6', '1e-8', '5e-7'][p.i % 3]).replace('{scene}', String(p.scene + 1));
  }
  function refill() {
    const ctx = pickContext();
    const m = ctx.m, p = ctx.p;
    const q = [];
    const name = PL.DATA.METHODS[m.i] || m.name;
    q.push({ s: '', ctx });
    q.push({ s: `# ${m.id} · ${name} · ${p.id} v${p.version}`, ctx });
    for (const s of LIB[name] || LIB.semi_lagrangian) q.push({ s, ctx });
    q.push({ s: '', ctx });
    for (const s of PL.DATA.CODE.slice(0, 10)) q.push({ s, ctx });
    // solver core: a contiguous run that changes per pass
    const k0 = Math.floor(S.rng() * 3), k1 = Math.min(CORE.length, k0 + 6 + Math.floor(S.rng() * 4));
    for (const s of CORE.slice(k0, k1)) q.push({ s: fill(s, ctx), ctx });
    S.queue.push(...q);
  }

  function makeOps(target) {
    const sim = PL.sim;
    const ops = [];
    const indent = target.match(/^ */)[0].length;
    if (indent) ops.push({ k: 'ins', s: target.slice(0, indent), d: 0.02 });
    const cps = clamp(40 + (sim.model.tps || 0) / 520, 34, 72);
    const body = target.length - indent;
    const typo = body > 12 && S.rng() < 0.08 ? indent + 3 + Math.floor(S.rng() * (body - 6)) : -1;
    const keys = 'asdfeqrtnmiou';
    let burst = 1;
    for (let i = indent; i < target.length; i++) {
      if (i === typo) {
        const n = 1 + Math.floor(S.rng() * 2);
        for (let j = 0; j < n; j++) ops.push({ k: 'ins', s: keys[Math.floor(S.rng() * keys.length)], d: 0.6 / cps });
        ops.push({ k: 'wait', d: 0.16 + S.rng() * 0.22 });
        for (let j = 0; j < n; j++) ops.push({ k: 'bs', d: 0.055 });
      }
      const c = target[i];
      if (S.rng() < 0.12) burst = 0.55 + S.rng() * 0.9;
      let d = (1 / cps) * burst * (0.6 + 0.8 * S.rng());
      if (c === ' ' || c === '(' || c === '=') d *= 1.35;
      if (i > indent && (target[i - 1] === ',' || target[i - 1] === '(')) d += 0.03 * S.rng();
      ops.push({ k: 'ins', s: c, d });
    }
    const end = target.startsWith('def ') || target.startsWith('#') ? 0.38 : target === '' ? 0.12 : 0.1 + S.rng() * 0.2;
    ops.push({ k: 'wait', d: end });
    ops.push({ k: 'nl', d: 0 });
    return ops;
  }
  function nextLine() {
    if (!S.queue.length) refill();
    const it = S.queue.shift();
    S.block = it.ctx;
    const num = S.nextNum++;
    S.cur = { num, numS: PL.pad(num % 1000, 3), target: it.s, buf: '', ops: makeOps(it.s), oi: 0, tok: [] };
  }
  function commit() {
    const c = S.cur;
    S.lines.push({ num: c.num, numS: c.numS, text: c.target, tok: tokenize(c.target), t: PL.time.real });
    // cap the buffer; the scroll position shifts with it so the listing keeps easing smoothly
    const cut = S.lines.length - 400;
    if (cut > 0) { S.lines.splice(0, cut); S.scroll = Math.max(0, S.scroll - cut); }
    nextLine();
  }
  function advance(dt) {
    S.acc += dt;
    let guard = 0, typed = false;
    while (guard++ < 400) {
      const c = S.cur;
      const op = c.ops[c.oi];
      if (!op) { commit(); continue; }
      if (S.acc < op.d) break;
      S.acc -= op.d;
      c.oi++;
      if (op.k === 'ins') { c.buf += op.s; S.lastKey = PL.time.real; S.typedTotal++; typed = true; }
      else if (op.k === 'bs') { c.buf = c.buf.slice(0, -1); S.lastKey = PL.time.real; typed = true; }
      else if (op.k === 'nl') { commit(); }
    }
    // the line being typed is re-tokenised once per frame, only when it changed
    if (typed) S.cur.tok = tokenize(S.cur.buf);
    return typed;
  }
  function prefill(n) {
    // the editor opens mid-session: some lines already written
    for (let i = 0; i < n; i++) {
      if (!S.cur) nextLine();
      S.cur.buf = S.cur.target;
      commit();
    }
  }

  /* ------------------------------------------------------------ layout */
  function layout() {
    const { cv, ctx, api } = S;
    const w = cv.w, h = cv.h, ex = api.expanded;
    const L = { ex, w, h };
    if (ex) {
      L.lh = clamp(h / 40, 15, 19); L.fs = clamp(L.lh * 0.66, 10.5, 12.5);
      L.narrow = w < 560;
      L.status = L.narrow ? 40 : 26; L.mini = L.narrow ? 0 : clamp(Math.round(w * 0.08), 70, 120);
      L.tabs = 24; L.top = L.tabs + 4; L.bottom = h - L.status;
    } else {
      L.lh = clamp(h / 11, 8.8, 13);
      L.fs = Math.min(clamp(L.lh * 0.79, 7.4, 10), Math.max(7, w / 47 / 0.6));
      L.lh = Math.min(L.lh, Math.max(8.8, L.fs * 1.5));
      L.status = 0; L.mini = 0; L.tabs = 0; L.top = 0; L.bottom = h;
    }
    L.n = Math.max(2, Math.floor((L.bottom - L.top) / L.lh));
    L.margin = ex ? 3 : 1; // empty rows kept under the caret line
    ctx.font = PL.font(L.fs, 400);
    L.cw = ctx.measureText('0000000000').width / 10;
    L.gut = ex ? 7.5 * L.cw : 6.2 * L.cw;
    L.codeW = w - L.gut - (ex && L.mini ? L.mini + 16 : 0);
    S.L = L;
  }

  /* ------------------------------------------------------------ draw */
  /* token colours: one cached string per tone and alpha step (alpha quantised to 1/255), so the
     per-token fillStyle never builds a string */
  const TONE_HEX = {};
  for (const k in TONE) TONE_HEX[k] = '#' + TONE[k].map((v) => (v | 0).toString(16).padStart(2, '0')).join('');
  const toneCol = (c, a) => PL.rgba(TONE_HEX[c] || TONE_HEX.id, a);
  function drawTokens(tok, x, y, a, cw, maxX) {
    const ctx = S.ctx;
    for (let k = 0; k < tok.length; k++) {
      const tk = tok[k];
      const px = x + tk[0] * cw;
      if (px > maxX) break;
      ctx.fillStyle = toneCol(tk[2], a);
      ctx.fillText(tk[1], px, y);
    }
  }
  /** cached 3-digit line number of a committed line / the line being typed */
  const numStr = (o) => o.numS;
  function draw() {
    const { ctx, L } = S;
    const { w, h, lh, cw, fs } = L;
    const now = PL.time.real;
    ctx.clearRect(0, 0, w, h);
    const fontN = PL.font(fs, 400);
    ctx.font = fontN;
    ctx.textBaseline = 'alphabetic';
    const base = lh * 0.72;
    const curIdx = S.lines.length; // virtual index of the line being typed
    const y0 = L.top;
    const maxX = L.gut + L.codeW;

    ctx.save();
    ctx.beginPath(); ctx.rect(0, L.top, w, L.bottom - L.top); ctx.clip();
    const first = Math.max(0, Math.floor(S.scroll) - 1);
    const last = Math.min(curIdx, Math.ceil(S.scroll + L.n) + 1);
    for (let i = first; i <= last; i++) {
      const y = y0 + (i - S.scroll) * lh;
      if (y + lh < L.top || y > L.bottom) continue;
      const isCur = i === curIdx;
      const ln = isCur ? null : S.lines[i];
      // fade the row that is leaving through the top
      const a = clamp((y - L.top) / lh + 1);
      if (isCur && L.ex) { ctx.fillStyle = 'rgba(255,255,255,0.035)'; ctx.fillRect(0, y, maxX, lh); }
      if (L.ex && !isCur) {
        // change gutter: lines written this session
        const age = now - ln.t;
        ctx.fillStyle = age < 1.2 ? PL.rgba('#a9dbc0', 0.75 * (1 - age / 1.2) + 0.2) : 'rgba(169,219,192,0.16)';
        ctx.fillRect(L.gut - 1.6 * cw, y + 2, 2, lh - 4);
      }
      ctx.fillStyle = isCur ? PL.rgba('#969696', a) : PL.rgba('#4c4c4c', a);
      ctx.fillText(numStr(isCur ? S.cur : ln), 0, y + base);
      if (isCur) {
        drawTokens(S.cur.tok, L.gut, y + base, 1, cw, maxX);
        // block caret: solid while keys are landing, blinking when idle
        const idle = now - S.lastKey;
        const on = idle < 0.45 || Math.floor((idle - 0.45) * 1.9) % 2 === 0;
        const cx = L.gut + S.cur.buf.length * cw;
        if (on && cx < maxX) {
          ctx.fillStyle = '#ececec';
          ctx.fillRect(Math.round(cx), Math.round(y + lh * 0.12), Math.max(2, Math.round(cw * 0.62)), Math.round(lh * 0.78));
        }
      } else {
        // committed lines: slightly dimmer as they age upward
        const k = clamp((curIdx - i) / Math.max(1, L.n));
        drawTokens(ln.tok, L.gut, y + base, a * lerp(1, 0.72, k), cw, maxX);
      }
    }
    ctx.restore();
    // lines running past the right edge fade out instead of being cut (gradient cached per layout)
    if (!S.bgCss) { const m = getComputedStyle(S.api.root).backgroundColor.match(/\d+/g); S.bgCss = m ? m.slice(0, 3).join(',') : '16,16,16'; S.fadeGr = null; }
    const fx = maxX - 14;
    if (!S.fadeGr || S.fadeX !== maxX || S.fadeBg !== S.bgCss) {
      const gr = ctx.createLinearGradient(fx, 0, maxX, 0);
      gr.addColorStop(0, `rgba(${S.bgCss},0)`); gr.addColorStop(1, `rgba(${S.bgCss},1)`);
      S.fadeGr = gr; S.fadeX = maxX; S.fadeBg = S.bgCss;
    }
    ctx.fillStyle = S.fadeGr; ctx.fillRect(fx, L.top, maxX - fx + 0.5, L.bottom - L.top);

    if (L.ex) { drawTabs(); if (L.mini) drawMinimap(); drawStatus(); drawCompletion(); }
  }

  function drawTabs() {
    const { ctx, L } = S;
    const b = S.block;
    const name = b ? PL.DATA.METHODS[b.m.i] : 'method';
    const tabs = [['method.py', true], [`${name}.py`, false], ['harness.py', false], ['checks.py', false], ['scene_cfg.toml', false]];
    ctx.font = PL.font(10, 400);
    // the breadcrumb keeps its room only when at least two tabs still fit beside it
    const crumbs = b ? [`lab / methods / ${b.m.id.toLowerCase()} / method.py`, `${b.m.id.toLowerCase()} / method.py`] : [];
    const tabW = (t) => ctx.measureText(t).width + 30;
    const minTabs = tabW(tabs[0][0]) + 2 + tabW(tabs[1][0]);
    let crumb = '';
    for (const c of crumbs) if (ctx.measureText(c).width + 16 + minTabs <= L.w) { crumb = c; break; }
    const right = L.w - (crumb ? ctx.measureText(crumb).width + 16 : 0);
    let x = 0;
    for (const [t, on] of tabs) {
      const w = tabW(t);
      if (x + w > right) break;
      if (on) { ctx.fillStyle = 'rgba(255,255,255,0.05)'; ctx.fillRect(x, 0, w, L.tabs); ctx.fillStyle = '#e8e8e8'; ctx.fillRect(x, L.tabs - 1, w, 1); }
      ctx.fillStyle = on ? '#ececec' : 'rgba(255,255,255,0.36)';
      ctx.fillText(t, x + 12, 16);
      if (on) { ctx.fillStyle = 'rgba(169,219,192,0.85)'; ctx.beginPath(); ctx.arc(x + w - 9, 12.5, 2.2, 0, Math.PI * 2); ctx.fill(); }
      x += w + 2;
    }
    ctx.fillStyle = 'rgba(255,255,255,0.08)'; ctx.fillRect(0, L.tabs, L.w, 1);
    // breadcrumb on the right
    if (crumb) {
      ctx.textAlign = 'right'; ctx.fillStyle = 'rgba(255,255,255,0.34)';
      ctx.fillText(crumb, L.w, 16);
      ctx.textAlign = 'left';
    }
  }
  function drawMinimap() {
    const { ctx, L } = S;
    const x0 = L.w - L.mini, w = L.mini, top = L.top, hh = L.bottom - L.top;
    ctx.fillStyle = 'rgba(255,255,255,0.02)'; ctx.fillRect(x0, top, w, hh);
    ctx.fillStyle = 'rgba(255,255,255,0.06)'; ctx.fillRect(x0 - 1, top, 1, hh);
    const pitch = 3;
    const cap = Math.floor(hh / pitch);
    const all = S.lines.length + 1;
    const start = Math.max(0, all - cap);
    const sx = (w - 10) / 48;
    for (let i = start; i < all; i++) {
      const y = top + (i - start) * pitch;
      const tok = i === S.lines.length ? S.cur.tok : S.lines[i].tok;
      for (let k = 0; k < tok.length; k++) {
        const tk = tok[k], c = tk[2];
        ctx.fillStyle = toneCol(c, c === 'fn' ? 0.55 : 0.32);
        ctx.fillRect(x0 + 5 + tk[0] * sx, y, Math.max(1, tk[1].length * sx), 2);
      }
    }
    // viewport
    const vy = top + (S.scroll - start) * pitch;
    ctx.fillStyle = 'rgba(255,255,255,0.05)';
    ctx.fillRect(x0, vy, w, L.n * pitch);
    ctx.fillStyle = 'rgba(255,255,255,0.18)';
    ctx.fillRect(x0, vy, 1, L.n * pitch);
  }
  function drawStatus() {
    const { ctx, L } = S;
    const y = L.h - L.status;
    ctx.fillStyle = 'rgba(255,255,255,0.08)'; ctx.fillRect(0, y + 4, L.w, 1);
    const sim = PL.sim;
    const b = S.block;
    const col = S.cur.buf.length + 1;
    ctx.font = PL.font(9.5, 400);
    const left = [[`Ln ${S.cur.num}, Col ${col}`, 0.7], ['spaces: 4', 0.4], ['UTF-8', 0.4], ['LF', 0.4], ['Python 3.12', 0.5], [`${S.typedTotal} keys`, 0.35]];
    let right = [];
    if (b) {
      const m = b.m, p = b.p;
      let ok = 0; for (let s = 0; s < 14; s++) if (m.kind[s] === 2) ok++;
      right = [[`${m.id} ${PL.DATA.METHODS[m.i]}`, 0.75], [`${p.id} v${p.version}`, 0.55], [`scenes ${ok}/14 match`, m.state === 'review' ? -1 : 0.55], ['ruff ok', 0.4]];
    }
    const GAP = 18;
    const wOf = (s) => ctx.measureText(s).width;
    // narrow: left items on the first line, right items right-aligned on a second line;
    // wide: one line, the right group keeps what fits after the left group (low-priority items drop)
    const y1 = y + 19, y2 = L.narrow ? y + 34 : y1;
    let x = 0;
    const leftEnd = [];
    for (const [s, a] of left) {
      if (x + wOf(s) > L.w) break;
      ctx.fillStyle = `rgba(255,255,255,${a})`; ctx.fillText(s, x, y1);
      x += wOf(s) + GAP; leftEnd.push(x);
    }
    const limit = L.narrow ? 0 : x;
    ctx.textAlign = 'right';
    let rx = L.w;
    // drop from the right group's tail ('ruff ok' first) until the rest fits
    let keep = right.length;
    const need = (n) => right.slice(0, n).reduce((s0, [s]) => s0 + wOf(s) + GAP, -GAP);
    while (keep > 0 && L.w - need(keep) < limit) keep--;
    for (let k = keep - 1; k >= 0; k--) {
      const [s, a] = right[k];
      ctx.fillStyle = a < 0 ? PL.C.pink : `rgba(255,255,255,${a})`;
      ctx.fillText(s, rx, y2);
      rx -= wOf(s) + GAP;
    }
    ctx.textAlign = 'left';
  }
  function drawCompletion() {
    // completion popup while typing a call name (we know where the line is going)
    const { ctx, L } = S;
    const c = S.cur;
    const buf = c.buf;
    const m = /[A-Za-z_][A-Za-z_0-9]*$/.exec(buf);
    if (!m || m[0].length < 2) return;
    const start = m.index;
    const rest = c.target.slice(start);
    const full = /^[A-Za-z_][A-Za-z_0-9]*/.exec(rest);
    if (!full || full[0] === m[0] || c.target.charAt(start + full[0].length) !== '(') return;
    if (c.target.slice(0, start) !== buf.slice(0, start)) return;
    const pre = m[0];
    const sugg = [full[0]];
    for (const v of VOCAB) if (v !== full[0] && v.startsWith(pre) && sugg.length < 4) sugg.push(v);
    if (sugg.length < 3) for (const v of VOCAB) if (v !== full[0] && v[0] === pre[0] && !sugg.includes(v) && sugg.length < 3) sugg.push(v);
    const curRow = S.lines.length - S.scroll;
    const rowH = L.lh;
    // width from the real metrics: bold name + its kind / source on the right (the source is
    // dropped when the popup would not fit the code area)
    ctx.font = PL.font(L.fs, 700);
    const nameW = Math.max(...sugg.map((s) => ctx.measureText(s).width));
    ctx.font = PL.font(L.fs - 1.5, 400);
    let det0 = 'fn · method.py';
    let wd = Math.ceil(nameW + ctx.measureText(det0).width + 30);
    if (wd > L.codeW) { det0 = 'fn'; wd = Math.ceil(nameW + ctx.measureText(det0).width + 30); }
    const x = Math.max(0, Math.min(L.gut + start * L.cw - 4, L.gut + L.codeW - wd));   // stays inside the code area
    const y = L.top + (curRow + 1) * L.lh + 2;
    if (y + rowH * sugg.length > L.bottom) return;
    ctx.fillStyle = '#151515'; ctx.fillRect(x, y, wd, rowH * sugg.length + 4);
    ctx.strokeStyle = '#333'; ctx.lineWidth = 1; ctx.strokeRect(x + 0.5, y + 0.5, wd - 1, rowH * sugg.length + 3);
    sugg.forEach((s, k) => {
      const yy = y + 2 + k * rowH;
      if (k === 0) { ctx.fillStyle = '#262626'; ctx.fillRect(x + 1, yy, wd - 2, rowH); }
      ctx.font = PL.font(L.fs, k === 0 ? 700 : 400);
      ctx.fillStyle = k === 0 ? '#f0f0f0' : '#8a8a8a';
      ctx.fillText(s, x + 8, yy + rowH * 0.72);
      ctx.font = PL.font(L.fs - 1.5, 400);
      ctx.fillStyle = '#5a5a5a';
      ctx.textAlign = 'right';
      ctx.fillText(k === 0 ? det0 : 'fn', x + wd - 8, yy + rowH * 0.72);
      ctx.textAlign = 'left';
    });
  }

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
  PL.panel('workspace', {
    // polled every display frame; drawn every frame while the listing slides up a line (eased scroll),
    // every other frame otherwise (typing / caret) — the same 30 fps cost when nothing moves
    fps: 60,
    init(api) {
      S.api = api;
      S.cv = PL.panelCanvas(api.body);
      S.ctx = S.cv.ctx;
      S.setMeta = metaFitter(api);
      PL.bus.on('land', (d) => { if (d.role === 'build') S.landPaper = d.paper; });
      // a deliberate selection (a click anywhere: stage, feed, diff, index...) decides which method the next block is written for
      PL.bus.on('select', (d) => { if (d && d.paper >= 0) S.landPaper = d.paper; });
      // start a few lines into the harness, like the editor was already open
      // the file already has a preamble and one full pass; we open mid-harness of the next pass
      const c0 = pickContext();
      const pre = [
        `"""reproduce ${c0.p.id}: ${c0.p.title.toLowerCase()} (${c0.p.venue} ${c0.p.year})"""`,
        'import numpy as np',
        'from lab import load_collection, shared_scene, MACGrid',
        'from lab.checks import check_mass, check_stability',
        'from lab.refs import compare_reference, attach_page_references',
        '',
        'method = registry.get("' + PL.DATA.METHODS[c0.m.i] + '")',
      ];
      for (const s0 of pre) S.queue.push({ s: s0, ctx: c0 });
      refill();
      refill();
      let h2 = -1, seen = 0;
      for (let k = 0; k < S.queue.length; k++) if (S.queue[k].s === PL.DATA.CODE[0] && ++seen === 2) { h2 = k; break; }
      prefill(h2 > 0 ? h2 + 9 : 30);
      S.lastReal = PL.time.real;
    },
    expand() { S.bgCss = null; S.cv.resize(); S.cv.dirty = true; },
    /** debug: buffer length + scroll vs. its target (headless checks) */
    _dbg() { return { n: S.lines.length, scroll: S.scroll, num: S.cur && S.cur.num }; },
    frame(dt, t, api) {
      const now = PL.time.real;
      const rdt = Math.min(0.1, Math.max(0, now - S.lastReal));
      S.lastReal = now;
      let relaid = false;
      if (S.cv.dirty || !S.L) { S.cv.dirty = false; layout(); relaid = true; }
      if (dt > 0) advance(Math.min(dt, 0.25));
      // scroll so the caret line sits `margin` rows above the bottom
      const target = Math.max(0, S.lines.length - (S.L.n - 1 - S.L.margin));
      if (S.scroll > target + 4 || S.scroll < target - 30) S.scroll = target;
      S.scroll = PL.damp(S.scroll, target, 12, rdt);
      if (Math.abs(S.scroll - target) < 0.002) S.scroll = target;
      if (S.block) {
        // longest variant that leaves the panel title untruncated (canvas metrics, no layout reads);
        // the variants are rebuilt only when the method or the width changes
        const id = S.block.m.id;
        if (id !== S.metaId || S.cv.w !== S.metaW || api.expanded !== S.metaEx) {
          S.metaId = id; S.metaW = S.cv.w; S.metaEx = api.expanded;
          S.setMeta([`method.py · ${id}`, `${id}.py`, id], S.cv.w);
        }
      }
      const sliding = Math.abs(S.scroll - target) * S.L.lh > 0.2;   // visibly moving (> 0.2 px)
      S.flip = !S.flip;
      if (!sliding && !S.wasSliding && !relaid && S.flip) return;   // still: 30 fps
      S.wasSliding = sliding;
      draw();
    },
  });
})();
