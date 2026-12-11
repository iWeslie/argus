/* =====================================================================
   ARGUS — simulation (the single source of truth for every view)

   Everything on screen is driven from PL.sim. The stage and every panel
   READ this state each frame and SUBSCRIBE to bus events; only sim.js
   mutates it (exceptions: main.js writes sim.host + sim.phase on user
   input). All data is synthetic but internally consistent: an agent
   dispatch lights a fiber in the stage, lands on that paper's ring
   segment, raises the radial streaks at that angle, writes a feed line,
   moves the agent's progress bar and eventually changes the paper state.

   ---------------------------------------------------------------- EVENTS
   'dispatch'  {agent, paper, role, travel}      agent sends a job; a fiber
                                                 should travel for `travel` s
   'land'      {agent, paper, role}              job arrived at the paper's segment
   'complete'  {agent, paper, role, ok}          job finished
   'status'    {paper, from, to}                 paper stage changed
   'outcome'   {paper, result:'match'|'review'}  paper finished validation
   'log'       {seq, verb, text, paper}          new investigation-feed line
   'match'     {method, scene, value}            reference-index cell updated
   'annotate'  {title, expr, paper, ttl}         show an equation callout
   'phase'     {index, name}                     pipeline phase / camera shot changed
   'proc'      {kind:'spawn'|'exit', proc}       process table churn
   'gc'        {freed}                           a memory reclaim happened
   'alert'     {level:'warn'|'crit', text}       thermal / latency alerts (edge-triggered:
                                                 once per breach, not every tick)
   Added by other modules (documented here so there is one catalogue):
   'select'    {paper, source}   selection changed (-1 = cleared); persists until cleared
   'hover'     {paper, source}   transient hover (-1 = none)
   'xhair'     {age|null, source} shared time crosshair (seconds before now), see core.js
   'autopilot' {on}  'quality' {level, name}   stage state (gl.js)
   'fontsready'      web font arrived after boot: rebuild canvas text atlases (main.js)
   'dpr'       {dpr} devicePixelRatio changed; panel canvases were re-fitted (core.js)

   ---------------------------------------------------------------- STATS
   sim.stats (updated every frame) — the canonical counts every label uses:
     dispatching  agents in 'dispatch' = fibers in flight   -> label "IN FLIGHT"
     working      agents in 'working' (landed, producing tokens)
     busy         dispatching + working                     -> label "BUSY"
                  (= model "in-flight requests", sim.model.inflight)
     idle, blocked
     papers, agents, methods, scenes, review (methods needing further review),
     matched / flagged (papers whose last validation matched / needs review),
     tps, active (= working, legacy)
   Consistency guarantees: Σ procs[].cpu ≈ sim.cpu × cores.length × 100 × 0.92
   (the rest is kernel / interrupts / unlisted); Σ procs[].mem (MB) ≈ (mem.app +
   ½ mem.wired) × 1024; swap is mean-reverting with pressure; latency p99 sits
   below the SLO except during stalls (GPU thermal throttle, cold starts).
   Feed lines and trace entries carry `t` (sim seconds) and `u` (PL.uptime()).
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const { clamp, lerp, rand, range, randi, pick, chance, gauss, noise1, fbm1, TAU } = PL;
  const R = PL.mulberry32(20261014); // dedicated stream for initial layout (stable across reloads)

  /* ================================================================ vocabulary */
  const DATA = (PL.DATA = {});
  DATA.PHASES = ['INGEST', 'EXTRACT', 'BUILD', 'VALIDATE', 'REVIEW'];
  DATA.PHASE_DUR = 12; // seconds per phase / camera shot
  DATA.STAGES = ['queued', 'read', 'extract', 'build', 'validate', 'done'];
  DATA.ROLES = ['read', 'build', 'review', 'UI'];
  DATA.ROLE_COLOR = { read: '#b9d4c5', build: '#e6c3c8', review: '#e9a5b0', UI: '#e4e4e4' };
  DATA.ROLE_VERB = { read: 'read', build: 'build', review: 'check', UI: 'ui' };
  DATA.TASKS = {
    read: ['load paper collection', 'extract governing equation', 'record boundary conditions', 'attach source page links', 'flag missing parameters', 'retain unresolved details', 'parse supplementary tables', 'resolve notation conflicts'],
    build: ['implement independent method', 'prepare clean checkout', 'package clean checkout', 'wire shared reference scene', 'port solver kernel', 'vectorize inner loop', 'add deterministic seeding', 'freeze dependency lockfile'],
    review: ['compare reference outputs', 'review numerical stability', 'check mass conservation', 'load shared reference scene', 'verify convergence order', 'audit boundary handling', 'diff against page figures', 'confirm unit consistency'],
    UI: ['render difference field', 'plot residual history', 'export comparison sheet', 'annotate equation callouts', 'layout scene thumbnails', 'publish review packet'],
  };
  DATA.CODE = [
    'papers = load_collection()',
    'eqs = extract_equations(papers)',
    'inputs = shared_scene()',
    'state = method.step(inputs)',
    'check_mass(state, reference)',
    'check_stability(state)',
    'compare_reference(state)',
    'attach_page_references()',
    'retain_missing_details()',
    'package_clean_checkout()',
    'grid = MACGrid(n=256, dx=1/256)',
    'u = advect(u, u, dt)',
    'p = solve_poisson(div(u), tol=1e-6)',
    'u = u - dt * grad(p)',
    'r = norm(u - u_ref) / norm(u_ref)',
    'assert r < 2.5e-3, "residual"',
    'log.scene(idx, r, cfl=dt*umax/dx)',
    'cfg = paper.settings(page=7)',
    'seed_everything(1337)',
    'emit("review", method.id)',
  ];
  DATA.EQUATIONS = [
    ['MASS CONSERVATION', '∂ρ/∂t + ∇·(ρu) = 0'],
    ['REFERENCE RESIDUAL', 'r = ‖u − u_ref‖₂'],
    ['STABILITY CHECK', 'Δt ≤ C · Δx / max|u|'],
    ['INCOMPRESSIBILITY', '∇·u = 0'],
    ['MOMENTUM', '∂u/∂t + (u·∇)u = −∇p/ρ + ν∇²u'],
    ['PRESSURE PROJECTION', '∇²p = (ρ/Δt) ∇·u*'],
    ['SEMI-LAGRANGIAN', 'φⁿ⁺¹(x) = φⁿ(x − uΔt)'],
    ['KINETIC ENERGY', 'E = ½ ∫ ρ|u|² dx'],
    ['VORTICITY', 'ω = ∇ × u'],
    ['ATTENTION', 'softmax(QKᵀ / √d) V'],
    ['OBJECTIVE', 'L = 𝔼‖f_θ(x) − y‖² + λ‖θ‖²'],
    ['UPDATE RULE', 'θ ← θ − η ∇_θ L'],
    ['CONVERGENCE ORDER', 'p = log(e₁/e₂) / log 2'],
    ['CURRENT INDEX', 'M05 · scene 14 / 28'],
  ];
  DATA.METHODS = ['semi_lagrangian', 'mac_projection', 'flip_pic', 'sph_kernel', 'vorticity_conf', 'multigrid_poisson', 'level_set', 'apic_transfer', 'xpbd_constraint', 'mpm_stress', 'neural_projection'];
  DATA.ROUTES = ['equation', 'settings', 'inputs', 'assumpt.', 'page refs', 'missing'];
  DATA.ROUTE_COLS = ['PAPER', 'EXTRACT', 'CODE', 'CHECK'];
  DATA.ROUTE_VERBS = ['extract', 'attach', 'inspect'];
  const T_ADJ = ['Stable', 'Implicit', 'Adaptive', 'Sparse', 'Differentiable', 'Neural', 'Conservative', 'Lagrangian', 'Spectral', 'Hierarchical', 'Unconditionally Stable', 'Energy-Preserving', 'Monotone', 'Fast', 'Robust', 'Particle-Based'];
  const T_NOUN = ['Advection', 'Pressure Projection', 'Vortex Sheets', 'Fluid Solvers', 'Level Sets', 'Kernel Estimators', 'Constraint Dynamics', 'Material Point Methods', 'Poisson Solvers', 'Surface Tracking', 'Flow Maps', 'Contact Handling', 'Smoke Simulation', 'Elastoplasticity', 'Neural Fields', 'Turbulence Closures'];
  const T_TAIL = ['on Sparse Grids', 'at Scale', 'for Interactive Graphics', 'with Guaranteed Convergence', 'in Curved Domains', 'via Learned Operators', 'for Thin Features', 'with Adaptive Time Stepping', 'on GPUs', 'without Numerical Dissipation', 'for Coupled Solids', 'in Real Time'];
  DATA.FIELDS = ['fluids', 'rendering', 'geometry', 'optim', 'learning', 'solids', 'acoustics', 'numerics'];
  DATA.VENUES = ['SIGGRAPH', 'TOG', 'JCP', 'NeurIPS', 'ICML', 'CVPR', 'SCA', 'EG', 'ICLR', 'SIAM J.'];
  DATA.PROCS = [
    ['kernel_task', 'root'], ['launchd', 'root'], ['WindowServer', '_windowserver'], ['claude', 'lab'], ['claude', 'lab'], ['claude', 'lab'],
    ['node', 'lab'], ['node', 'lab'], ['python3', 'lab'], ['python3', 'lab'], ['python3', 'lab'], ['pytest', 'lab'], ['ipykernel', 'lab'],
    ['cargo', 'lab'], ['rustc', 'lab'], ['clang', 'lab'], ['ld64', 'lab'], ['ffmpeg', 'lab'], ['git', 'lab'], ['rg', 'lab'],
    ['Chrome Helper (GPU)', 'lab'], ['Chrome Helper (Renderer)', 'lab'], ['mds_stores', 'root'], ['mdworker_shared', 'lab'],
    ['postgres', '_postgres'], ['redis-server', 'lab'], ['uvicorn', 'lab'], ['nginx', '_www'], ['docker-vmm', 'lab'], ['containerd', 'root'],
    ['coreaudiod', '_coreaudiod'], ['bluetoothd', 'root'], ['syslogd', 'root'], ['cfprefsd', 'lab'], ['trustd', 'root'], ['nsurlsessiond', 'lab'],
    ['tensorboard', 'lab'], ['jupyter-lab', 'lab'], ['ollama', 'lab'], ['sshd', 'root'], ['zsh', 'lab'], ['tmux', 'lab'],
  ];
  DATA.SPAWNABLE = ['pytest-worker', 'python3', 'clang', 'rustc', 'node', 'git', 'ffmpeg', 'rg', 'cc1plus', 'nvcc', 'make', 'ld64', 'esbuild', 'tsc'];
  DATA.HOSTS = ['export.arxiv.org:443', 'github.com:443', 'pypi.org:443', 'files.pythonhosted.org:443', 'registry.npmjs.org:443', '10.0.4.12:5432', '10.0.4.17:6379', '127.0.0.1:8080', '127.0.0.1:6006', '10.0.7.3:9000', 'doi.org:443', 'zenodo.org:443', 'huggingface.co:443', '10.0.4.21:22'];
  DATA.WORDS = ('the residual drops below tolerance after projection so the reference scene matches within the reported error band we keep the ' +
    'boundary handling from page seven and note that the paper omits the damping constant which we retain as an unresolved detail the solver ' +
    'is second order in space and first order in time consistent with the stated convergence plot mass is conserved to machine precision ' +
    'except near the free surface where the level set reinitialization introduces a small drift flagged for further review').split(' ');
  DATA.GPU = { name: 'H100 SXM5', mem: 80, sm: 132, powerCap: 700 };

  /* ================================================================ state */
  const W = PL.WORLD;
  const sim = (PL.sim = {
    t: 0,
    tick: 0,
    seq: 31,
    ringRot: 0,          // turntable rotation (rad). stage modules MUST use this for anything attached to the ring
    ringSpeed: 0.0125,   // rad / s
    phase: 0,
    phaseT: 0,           // 0..1 progress through current phase
    phaseClock: 0,
    papers: [],
    agents: [],
    methods: [],
    scenes: 28,
    feed: [],            // newest last; {seq, verb, text, paper, t}
    trace: [],           // newest last; {t, type, label, paper, agent}
    heat: new Float32Array(W.SEG),        // per-paper activity 0..~2, decays
    spectrum: new Float32Array(256),      // per-angle-bin streak intensity 0..1 (ring-local angle)
    profile: new Float32Array(256),       // static-ish skyline the spectrum rides on
    series: {},
    stats: {},
    procs: [],
    cores: [],
    mem: {},
    gpu: {},
    net: {},
    model: {},
    train: {},
    attn: {},
    latency: {},
    host: {},           // real browser telemetry, written by main.js
    // LIVE DATA (js/live.js + server.mjs): a domain flagged true here is fed from this Mac instead of being
    // simulated — the sim then only eases / records what live.js writes. All false = fully synthetic.
    live: { cpu: false, mem: false, procs: false, net: false, gpu: false, claude: false, tps: 0, gpuUtil: 0 },
  });
  const LV = sim.live;

  /** ring-local angle (rad, before ringRot) of the CENTER of paper i's segment */
  sim.paperAngleLocal = (i) => ((i + 0.5) / W.SEG) * TAU;
  /** world angle (rad) of paper i's segment center right now */
  sim.paperAngle = (i) => sim.paperAngleLocal(i) + sim.ringRot;
  /** paper index under a world angle */
  sim.paperAtAngle = (a) => Math.floor(PL.wrapAngle(a - sim.ringRot) / TAU * W.SEG) % W.SEG;

  /* ---------------------------------------------------------------- papers */
  const stageInit = [];
  // a believable initial distribution across stages
  [[0, 9], [1, 10], [2, 10], [3, 11], [4, 8], [5, 16]].forEach(([s, n]) => { for (let k = 0; k < n; k++) stageInit.push(s); });
  PL.shuffle(stageInit, R);
  for (let i = 0; i < W.SEG; i++) {
    const stage = stageInit[i];
    let adj = pick(T_ADJ, R);
    const noun = pick(T_NOUN, R), tail = pick(T_TAIL, R);
    if (noun.split(' ')[0] === adj.split(' ').pop()) adj = T_ADJ[(T_ADJ.indexOf(adj) + 1) % T_ADJ.length];
    const title = `${adj} ${noun} ${tail}`;
    sim.papers.push({
      i,
      id: 'P' + PL.pad(i + 1),
      title,
      short: title.split(' ').slice(0, 3).join(' '),
      arxiv: `${PL.pad(randi(19, 26, R))}${PL.pad(randi(1, 12, R))}.${PL.pad(randi(0, 99999, R), 5)}`,
      field: pick(DATA.FIELDS, R),
      venue: pick(DATA.VENUES, R),
      year: randi(2016, 2026, R),
      pages: randi(8, 36, R),
      eqs: randi(6, 64, R),
      figs: randi(3, 18, R),
      refs: randi(18, 120, R),
      stage,                         // index into DATA.STAGES
      status: DATA.STAGES[stage],
      result: stage === 5 ? (chance(0.78, R) ? 'match' : 'review') : null,
      progress: stage / 5,
      agent: -1,                     // agent index currently working on it
      method: randi(0, 10, R),
      scene: randi(0, 27, R),
      hue: R() < 0.82 ? 0 : randi(1, 3, R), // 0 white, 1 pink, 2 green, 3 lavender (stage tint)
      residual: Math.pow(10, range(-5, -1.5, R)),
      version: 1,
      touched: 0,                    // sim time of last activity
    });
  }

  /* ---------------------------------------------------------------- agents (2 columns x 6 as in the reference) */
  const roleOrder = ['read', 'build', 'review', 'UI'];
  for (let i = 0; i < 12; i++) {
    const role = roleOrder[i % 4];
    sim.agents.push({
      i,
      id: PL.pad(i + 1),
      role,
      color: DATA.ROLE_COLOR[role],
      state: 'idle',     // 'idle' | 'dispatch' | 'working' | 'blocked'
      // numeric fields start as doubles (-0) and every field is declared up front, so the object never changes
      // shape / field representation after boot (that deoptimised the panels that read agents)
      progress: -0,      // 0..1 of the current job
      paper: -1,
      task: '',
      dur: 1.5,
      travel: 1.5,
      t0: -0,
      wait: range(0.2, 2.2, R) + i * 0.15, // stagger first dispatches
      jobs: 0,
      tokens: randi(20000, 240000, R),
      rate: -0,          // tokens / s while working
      cpu: -0,
      history: new PL.Series(48, 0), // busy fraction history
    });
  }

  /* ---------------------------------------------------------------- methods / reference index (11 x 14) */
  for (let m = 0; m < 11; m++) {
    const review = m >= 7; // 7 matched / 4 further review (as in the reference)
    const cells = new Float32Array(14);
    const kind = new Uint8Array(14); // 0 empty, 1 partial, 2 match, 3 mismatch
    for (let s = 0; s < 14; s++) {
      const r = R();
      kind[s] = review ? (r < 0.3 ? 3 : r < 0.55 ? 2 : r < 0.8 ? 1 : 0) : (r < 0.62 ? 2 : r < 0.85 ? 1 : 0);
      cells[s] = kind[s] === 2 ? range(0.75, 1, R) : kind[s] === 3 ? range(0.6, 1, R) : kind[s] === 1 ? range(0.25, 0.5, R) : range(0.04, 0.12, R);
    }
    sim.methods.push({ i: m, id: 'M' + PL.pad(m + 1), name: DATA.METHODS[m], cells, kind, state: review ? 'review' : 'match', score: 0, flash: new Float32Array(14) });
  }
  sim.indexCursor = 4; // highlighted row in METHOD / REFERENCE INDEX

  /* ---------------------------------------------------------------- series (ring buffers) */
  const S = sim.series;
  const mk = (name, n, fill = 0) => (S[name] = new PL.Series(n, fill));
  mk('mass', 220, 0.5); mk('stability', 220, 0.5); mk('residual', 220, 0.3);
  mk('cpu', 180); mk('mem', 180); mk('rx', 180); mk('tx', 180); mk('gpu', 180); mk('gpuTemp', 180, 52);
  mk('tps', 180); mk('loss', 360); mk('valLoss', 360); mk('lr', 360); mk('gradNorm', 360);
  mk('p50', 180); mk('p95', 180); mk('p99', 180); mk('fps', 120, 60); mk('frameMs', 120, 16); mk('heap', 120);
  mk('active', 180); mk('throughput', 180);

  /* ---------------------------------------------------------------- spectrum profile (skyline of the radial streaks) */
  for (let b = 0; b < 256; b++) {
    const a = b / 256;
    // clustered bands: some sectors long and bright, gaps between (matches the reference's ragged fan)
    const band = 0.5 + 0.5 * Math.sin(a * TAU * 3 + 1.3) * Math.sin(a * TAU * 7 + 0.4);
    sim.profile[b] = clamp(0.18 + 0.55 * band + 0.35 * fbm1(a * 40, 7) + 0.15 * (R() - 0.5), 0.05, 1);
  }

  /* ---------------------------------------------------------------- processes */
  let nextPid = 412;
  // p.mem (MB, what the table shows) is p.memRaw (each process's own mean-reverting walk around
  // p.memBase) rescaled every tick so the sum stays consistent with sim.mem (see slowTick)
  const setMem = (p, mb) => { p.mem = p.memRaw = p.memBase = mb; return p; };
  const mkProc = (name, user, base) => setMem({
    pid: nextPid += randi(3, 190, R), name, user,
    cpu: 0, base: base != null ? base : Math.pow(R(), 3) * 18,
    mem: 0, memRaw: 0, memBase: 0,
    thr: randi(1, 64, R), state: 'S', time: range(0, 7200, R), prio: pick([31, 31, 31, 46, 20, 4], R),
    born: 0, ttl: 0, spark: new PL.Series(30, 0),
  }, Math.round(Math.pow(R(), 2.2) * 2600 + 6));
  DATA.PROCS.forEach(([n, u]) => sim.procs.push(mkProc(n, u)));
  sim.procs.find((p) => p.name === 'kernel_task').base = 9;
  sim.procs.find((p) => p.name === 'WindowServer').base = 14;
  sim.procs.filter((p) => p.name === 'claude').forEach((p) => { p.base = 22; setMem(p, randi(380, 900, R)); });
  sim.procs.filter((p) => p.name === 'python3').forEach((p) => { p.base = 35; setMem(p, randi(800, 6200, R)); });

  /* ---------------------------------------------------------------- cpu cores (real count when the browser reports it) */
  const nCores = clamp(navigator.hardwareConcurrency || 12, 4, 32);
  const eCores = nCores >= 8 ? Math.round(nCores / 4) : 0;
  for (let c = 0; c < nCores; c++) sim.cores.push({ id: c, kind: c < eCores ? 'E' : 'P', load: range(0.05, 0.4, R), target: 0.2, freq: 0, hist: new PL.Series(64, 0) });

  /* ---------------------------------------------------------------- memory (GB) */
  Object.assign(sim.mem, { total: 64, app: 21.4, wired: 4.1, compressed: 2.6, cached: 14.8, free: 21.1, swap: 0.9, swapTotal: 4, pressure: 0.31, gcCount: 0 });
  S.memParts = { app: new PL.Series(120, 21), wired: new PL.Series(120, 4), compressed: new PL.Series(120, 2.6), cached: new PL.Series(120, 14.8) };

  /* ---------------------------------------------------------------- gpu */
  Object.assign(sim.gpu, { name: DATA.GPU.name, memTotal: DATA.GPU.mem, memUsed: 51.2, util: 0.6, temp: 61, power: 410, powerCap: DATA.GPU.powerCap, clock: 1755, memClock: 2619, sm: new Float32Array(DATA.GPU.sm), smT: new Float32Array(DATA.GPU.sm), fan: 0.42, tensor: 0.55, kernels: [],
    batch: false, batchLeft: range(35, 70, R), throttle: false, hot: false }); // batch: a heavy training batch is running (util ↑, temp ↑)
  for (let k = 0; k < DATA.GPU.sm; k++) { sim.gpu.sm[k] = R(); sim.gpu.smT[k] = R(); }

  /* ---------------------------------------------------------------- network */
  // local side: loopback only for loopback remotes, otherwise this machine's LAN address; ephemeral
  // ports from the macOS range. UDP sockets are connected (ss-style 'ESTAB') and never enter TCP
  // handshake states. Only ESTAB (and a draining CLOSE_WAIT) carry traffic.
  DATA.LAN_IP = '10.0.4.37';
  const ephemeral = (r = rand) => randi(49152, 65535, r);
  const localFor = (remote, r = rand) => `${/^127\./.test(remote) ? '127.0.0.1' : DATA.LAN_IP}:${ephemeral(r)}`;
  Object.assign(sim.net, { rx: 0, tx: 0, rxTotal: 3.1e9, txTotal: 0.82e9, pkts: 0, drops: 0, conns: [] });
  DATA.HOSTS.slice(0, 11).forEach((h, k) => {
    const proto = k % 5 === 4 ? 'udp' : 'tcp';
    const state = proto === 'udp' || chance(0.85, R) ? 'ESTAB' : pick(['SYN_SENT', 'TIME_WAIT', 'CLOSE_WAIT'], R);
    sim.net.conns.push({ proto, local: localFor(h, R), remote: h, state, left: range(0.3, 6, R), rx: 0, tx: 0, w: Math.pow(R(), 2) });
  });

  /* ---------------------------------------------------------------- model / tokens */
  Object.assign(sim.model, { name: 'claude-opus-5-5', tps: 0, total: 18.4e6, ctxUsed: 86000, ctxMax: 200000, cacheHit: 0.72, ttft: 410, cost: 41.22, stream: [], streamText: '', reqs: 0, inflight: 0 }); // inflight = stats.busy

  /* ---------------------------------------------------------------- training */
  Object.assign(sim.train, { step: 12400, epoch: 7, lr: 3e-4, loss: 0.92, valLoss: 1.02, gradNorm: 1.1, bestVal: 1.0, tokensSeen: 2.1e9, run: 'neural_projection/v3' });
  for (let k = 0; k < 360; k++) { const x = (12400 - (360 - k) * 25) / 12400; const l = 0.35 + 1.6 * Math.exp(-x * 3.2) + 0.03 * gauss(R); S.loss.push(l); S.valLoss.push(l + 0.06 + 0.04 * Math.abs(gauss(R))); S.lr.push(3e-4 * (0.5 + 0.5 * Math.cos(x * 1.2))); S.gradNorm.push(0.8 + 0.4 * R()); }

  /* ---------------------------------------------------------------- attention 12 layers x 12 heads */
  Object.assign(sim.attn, { L: 12, H: 12, v: new Float32Array(144), tgt: new Float32Array(144), focus: { l: 5, h: 3 } });
  for (let k = 0; k < 144; k++) sim.attn.v[k] = sim.attn.tgt[k] = Math.pow(R(), 2.5);

  /* ---------------------------------------------------------------- latency */
  // p99 normally sits at ~0.7-0.85x the SLO; it breaches only during stalls (gpu thermal throttle,
  // cold starts, large reclaims), which decay over a few seconds. `breach` is edge-triggered state.
  Object.assign(sim.latency, { samples: new Float32Array(800), n: 0, p50: 0, p95: 0, p99: 0, max: 0, slo: 300, hist: new Float32Array(48), histMax: 1, bins: 48, binMax: 600,
    stall: 0, breach: false, breaches: 0 });

  /* ================================================================ helpers */
  let muted = false;
  const emit = (type, data) => { if (!muted) PL.bus.emit(type, data); };
  const trace = (type, label, paper = -1, agent = -1) => {
    sim.trace.push({ t: sim.t, u: PL.uptime(), type, label, paper, agent });
    if (sim.trace.length > 260) sim.trace.splice(0, sim.trace.length - 260);
  };
  const log = (verb, text, paper = -1, real = false, age = 0) => {
    if (LV.claude && !real) return; // the feed shows real Claude Code activity only while it is connected
    sim.seq++;
    const line = { seq: PL.pad(sim.seq % 1000, 3), verb, text, paper, t: sim.t - age, u: PL.uptime() - age, live: real };
    sim.feed.push(line);
    if (sim.feed.length > 80) sim.feed.shift();
    emit('log', line);
  };
  const setStage = (p, s) => {
    const from = p.status;
    p.stage = s; p.status = DATA.STAGES[s]; p.progress = s / 5; p.touched = sim.t;
    emit('status', { paper: p.i, from, to: p.status });
    trace('status', `${p.id} → ${p.status}`, p.i);
  };

  // which paper stage each role consumes, and what it advances to
  const ROLE_FLOW = {
    read: [[0, 1], [1, 2]],
    build: [[2, 3], [3, 4]],
    review: [[4, 5]],
    UI: [[5, 5]],
  };

  function pickJob(agent) {
    const flows = ROLE_FLOW[agent.role];
    const cands = [];
    for (const p of sim.papers) {
      if (p.agent !== -1) continue;
      for (const [from] of flows) if (p.stage === from) cands.push(p);
    }
    if (!cands.length) return null;
    // prefer papers that have waited the longest, with some randomness
    cands.sort((a, b) => a.touched - b.touched);
    return cands[Math.min(cands.length - 1, Math.floor(Math.pow(rand(), 2) * Math.min(6, cands.length)))];
  }

  function recycle() {
    // keep the pipeline alive forever: re-queue a few finished papers as new versions
    const done = sim.papers.filter((p) => p.stage === 5 && p.agent === -1 && sim.t - p.touched > 25);
    if (done.length > 22 || (done.length && chance(0.04))) {
      const p = pick(done);
      p.version++; p.result = null; setStage(p, 0);
      log('read', `requeue ${p.id} as v${p.version}`, p.i);
    }
  }

  /* ================================================================ agent loop */
  function updateAgents(dt) {
    let active = 0;
    for (const a of sim.agents) {
      if (a.live) { if (a.state === 'working') active++; continue; } // slot driven by a real Claude session (live.js)
      if (a.state === 'idle') {
        a.wait -= dt;
        a.rate = PL.damp(a.rate, 0, 3, dt);
        if (a.wait <= 0) {
          const p = pickJob(a);
          if (!p) { a.wait = range(0.8, 2); a.state = chance(0.02) ? 'blocked' : 'idle'; continue; }
          a.state = 'dispatch'; a.paper = p.i; p.agent = a.i; a.progress = 0;
          a.task = pick(DATA.TASKS[a.role]);
          a.travel = range(1.1, 1.8);
          a.dur = range(3.5, 9.5) * (a.role === 'build' ? 1.3 : 1);
          a.t0 = sim.t;
          emit('dispatch', { agent: a.i, paper: p.i, role: a.role, travel: a.travel });
          trace('dispatch', `${a.id} ${a.role} → ${p.id}`, p.i, a.i);
          log(DATA.ROLE_VERB[a.role] === 'ui' ? 'ui' : DATA.ROLE_VERB[a.role], a.task, p.i);
        }
      } else if (a.state === 'blocked') {
        a.wait -= dt; if (a.wait <= -2.5) { a.state = 'idle'; a.wait = 0.3; }
      } else if (a.state === 'dispatch') {
        if (sim.t - a.t0 >= a.travel) {
          a.state = 'working';
          const p = sim.papers[a.paper];
          sim.heat[p.i] += 1.0; p.touched = sim.t;
          emit('land', { agent: a.i, paper: p.i, role: a.role });
          trace('land', `${p.id} ← ${a.id}`, p.i, a.i);
        }
      } else if (a.state === 'working') {
        active++;
        a.progress += dt / a.dur;
        a.rate = PL.damp(a.rate, 900 + 1400 * Math.abs(noise1(sim.t * 0.7, a.i)), 2, dt);
        a.tokens += a.rate * dt;
        const p = sim.papers[a.paper];
        sim.heat[p.i] += dt * 0.12;
        if (a.progress >= 1) {
          a.progress = 1; a.jobs++;
          const flow = ROLE_FLOW[a.role].find(([f]) => f === p.stage);
          let ok = true;
          if (flow) {
            if (a.role === 'review') {
              ok = chance(0.8);
              p.result = ok ? 'match' : 'review';
              p.residual = ok ? Math.pow(10, range(-5.2, -3)) : Math.pow(10, range(-2.6, -1.2));
              emit('outcome', { paper: p.i, result: p.result });
              trace('outcome', `${p.id} ${p.result}`, p.i, a.i);
              touchMethod(p, ok);
            }
            if (flow[1] !== p.stage) setStage(p, flow[1]);
          }
          sim.heat[p.i] += 0.6;
          emit('complete', { agent: a.i, paper: p.i, role: a.role, ok });
          trace('complete', `${a.id} done ${p.id}`, p.i, a.i);
          p.agent = -1; a.paper = -1; a.state = 'idle'; a.wait = range(0.4, 2.4);
        }
      }
    }
    return active;
  }

  function touchMethod(p, ok) {
    const m = sim.methods[p.method];
    const s = p.scene % 14;
    m.kind[s] = ok ? 2 : (chance(0.5) ? 3 : 1);
    m.cells[s] = ok ? range(0.78, 1) : range(0.5, 1);
    m.flash[s] = 1;
    emit('match', { method: m.i, scene: s, value: m.cells[s], kind: m.kind[s] });
    // keep the "7 matched / 4 further review" story roughly stable but alive
    const mism = m.kind.reduce((n, k) => n + (k === 3 ? 1 : 0), 0);
    const want = mism >= 2 ? 'review' : 'match';
    const reviewCount = sim.methods.filter((x) => x.state === 'review').length;
    if (want !== m.state) {
      if (want === 'review' && reviewCount < 5) m.state = 'review';
      else if (want === 'match' && reviewCount > 3) m.state = 'match';
    }
  }

  /** canonical agent-state counts (see STATS in the header): every label reads these */
  function countAgents() {
    let d = 0, w = 0, i = 0, b = 0;
    for (const a of sim.agents) { if (a.state === 'dispatch') d++; else if (a.state === 'working') w++; else if (a.state === 'blocked') b++; else i++; }
    const st = sim.stats;
    st.dispatching = d; st.working = w; st.busy = d + w; st.idle = i; st.blocked = b;
  }

  /* ================================================================ system metrics */
  let procAcc = 0, slowAcc = 0, fastAcc = 0, trainAcc = 0, annotateAcc = 2.5, logAcc = 0, latAcc = 0;

  function updateSystem(dt, active) {
    const busy = active / 12;
    // ---- cores
    let tot = 0;
    for (const c of sim.cores) {
      if (!LV.cpu && chance(dt * 1.5)) c.target = clamp((c.kind === 'E' ? 0.15 : 0.25) + busy * 0.6 * rand() + (chance(0.08) ? 0.5 : 0) + 0.12 * gauss(), 0.02, 1);
      c.load = PL.damp(c.load, c.target, 4, dt);
      c.freq = c.kind === 'E' ? 1.0 + c.load * 1.4 : 1.4 + c.load * 3.0; // GHz
      tot += c.load;
    }
    sim.cpu = tot / sim.cores.length;
    // ---- gpu
    const g = sim.gpu;
    // heavy training batches every ~1-2 min push utilisation up; the die heats with a ~7 s lag and
    // past 78 °C the clocks throttle (which stalls request latency, see fastTick)
    g.batchLeft -= dt;
    if (LV.gpu) { g.batch = false; g.batchLeft = 60; }
    if (g.batchLeft <= 0) { g.batch = !g.batch; g.batchLeft = g.batch ? range(16, 26) : range(55, 110); trace('gpu', g.batch ? 'batch start' : 'batch end'); }
    const gTarget = LV.gpu ? LV.gpuUtil : clamp(0.35 + busy * 0.6 + 0.12 * fbm1(sim.t * 0.3, 3) + (g.batch ? 0.3 : 0), 0.05, 0.99);
    g.util = PL.damp(g.util, gTarget, 1.5, dt);
    g.tensor = PL.damp(g.tensor, clamp(g.util * 0.92 + 0.06 * noise1(sim.t * 0.9, 5)), 2, dt);
    g.power = PL.damp(g.power, LV.gpu ? 0.6 + g.util * 19 + 0.4 * noise1(sim.t, 9) : 120 + g.util * 540 + 20 * noise1(sim.t, 9), 1, dt); // live: estimated from real util (Apple GPU, no sudo)
    g.temp = PL.damp(g.temp, 36 + g.util * 46, 0.15, dt);
    g.fan = clamp((g.temp - 40) / 45);
    g.throttle = g.temp > 78;
    g.clock = Math.round(1100 + g.util * 880 - Math.max(0, g.temp - 78) * 40);
    if (!g.hot && g.temp > 80) { g.hot = true; emit('alert', { level: 'warn', text: `gpu ${g.temp.toFixed(0)}°C · clocks throttled` }); trace('alert', `gpu ${g.temp.toFixed(0)}°C throttle`); }
    else if (g.hot && g.temp < 77) g.hot = false;
    if (!LV.gpu) g.memUsed = PL.damp(g.memUsed, 38 + busy * 34 + 3 * noise1(sim.t * 0.05, 11), 0.5, dt);
    for (let k = 0; k < g.sm.length; k++) {
      if (chance(dt * 3)) g.smT[k] = clamp(g.util + 0.45 * gauss(), 0, 1);
      g.sm[k] = PL.damp(g.sm[k], g.smT[k], 6, dt);
    }
  }

  function slowTick() {
    // 4 Hz: process table, memory, network, latency stats, attention targets
    const busy = sim.stats.working / 12;
    // process cpu: each process wants a share (its base load, busier when agents work, plus bursts);
    // the shares are scaled so the table adds up to what CPU / CORE LOAD shows (ps-style %, 100 per
    // core, ~8% left for kernel / interrupts / unlisted). One process can't exceed its threads or cores.
    const nC = sim.cores.length;
    if (!LV.procs) {
    const budget = (sim.cpu || 0) * nC * 100 * 0.92;
    let want = 0;
    for (const p of sim.procs) {
      const burst = chance(0.06) ? range(10, 80) : 0;
      p._want = Math.max(0, p.base * (0.6 + 0.8 * busy) * (0.5 + rand()) + burst);
      want += p._want;
    }
    const kc = want > 0 ? budget / want : 0;
    let have = 0;
    for (const p of sim.procs) { p.cpu = lerp(p.cpu, Math.min(p._want * kc, Math.min(nC, p.thr) * 100), 0.35); have += p.cpu; }
    // the per-process easing lags; renormalise so the column total tracks the core load exactly
    const kh = have > 0 ? budget / have : 0;
    for (const p of sim.procs) {
      p.cpu = Math.min(p.cpu * kh, Math.min(nC, p.thr) * 100);
      p.state = p.cpu > 30 ? 'R' : p.cpu > 2 ? (chance(0.5) ? 'R' : 'S') : 'S';
      p.time += p.cpu / 100 * 0.25;
      // resident memory: mean-reverting around the process's own baseline (workers grow a little when busy)
      const mTgt = p.memBase * (0.92 + 0.16 * busy);
      p.memRaw = Math.max(4, p.memRaw + (mTgt - p.memRaw) * 0.04 + p.memBase * 0.006 * gauss());
      p.spark.push(p.cpu);
    }
    // process churn
    if (chance(0.22)) {
      const p = mkProc(pick(DATA.SPAWNABLE), 'lab', range(20, 95));
      p.born = sim.t; p.ttl = range(3, 14); setMem(p, randi(20, 900));
      sim.procs.push(p);
      emit('proc', { kind: 'spawn', proc: p });
      trace('proc', `spawn ${p.name} ${p.pid}`);
    }
    for (let k = sim.procs.length - 1; k >= 0; k--) {
      const p = sim.procs[k];
      if (p.ttl && sim.t - p.born > p.ttl) { sim.procs.splice(k, 1); emit('proc', { kind: 'exit', proc: p }); trace('proc', `exit ${p.name} ${p.pid}`); }
    }
    } // !LV.procs
    // memory
    const m = sim.mem;
    if (!LV.mem) {
    let rawMB = 0; for (const p of sim.procs) rawMB += p.memRaw;
    m.app = PL.lerp(m.app, clamp(rawMB / 1024 * 0.55 + busy * 6, 6, 40), 0.2);
    m.wired = PL.lerp(m.wired, 3.8 + 0.6 * rand(), 0.1);
    m.compressed = PL.lerp(m.compressed, clamp(m.compressed + (rand() - 0.47) * 0.5, 0.4, 9), 0.5);
    m.cached = PL.lerp(m.cached, clamp(m.cached + (rand() - 0.5) * 0.8, 6, 24), 0.4);
    m.free = Math.max(0.6, m.total - m.app - m.wired - m.compressed - m.cached);
    m.pressure = clamp((m.app + m.wired + m.compressed) / m.total * 1.05);
    // the process table's resident sizes add up to app memory plus the kernel's share of wired
    const kMem = rawMB > 0 ? (m.app + 0.5 * m.wired) * 1024 / rawMB : 1;
    if (!LV.procs) for (const p of sim.procs) p.mem = p.memRaw * kMem;
    // swap is mean-reverting: a few hundred MB at normal pressure, growing only while pressure is high
    const swapTgt = clamp(0.35 + 2.4 * Math.max(0, m.pressure - 0.6) / 0.4, 0.2, m.swapTotal * 0.9);
    m.swap = PL.damp(m.swap, swapTgt, m.swap < swapTgt ? 0.08 : 0.03, 0.25);
    if (chance(0.025)) {
      const freed = range(0.6, 3.2);
      m.cached = Math.max(5, m.cached - freed); m.swap = Math.max(0.2, m.swap - freed * 0.12); m.gcCount++;
      if (freed > 2.6) sim.latency.stall = Math.max(sim.latency.stall, 0.35); // a large reclaim pauses briefly
      emit('gc', { freed }); trace('gc', `reclaim ${freed.toFixed(1)} GB`);
    }
    } // !LV.mem
    S.mem.push(1 - m.free / m.total);
    S.memParts.app.push(m.app); S.memParts.wired.push(m.wired); S.memParts.compressed.push(m.compressed); S.memParts.cached.push(m.cached);
    // network
    const n = sim.net;
    if (!LV.net) {
    n.rx = Math.max(0, (2.2e6 + busy * 14e6) * (0.5 + rand()) + (chance(0.08) ? range(10e6, 48e6) : 0));
    n.tx = Math.max(0, (0.4e6 + busy * 3.5e6) * (0.5 + rand()) + (chance(0.05) ? range(4e6, 12e6) : 0));
    n.rxTotal += n.rx * 0.25; n.txTotal += n.tx * 0.25; n.pkts += Math.round((n.rx + n.tx) / 1400 * 0.25);
    if (chance(0.03)) n.drops++;
    // connection lifecycle (TCP): ESTAB -> TIME_WAIT (we closed) | CLOSE_WAIT (peer closed, draining)
    // -> SYN_SENT (reconnect on a new ephemeral port, sub-second) -> ESTAB. UDP stays connected.
    for (const c of n.conns) {
      c.left -= 0.25;
      if (c.proto === 'tcp') {
        if (c.state === 'ESTAB') { if (chance(0.004)) { c.state = chance(0.7) ? 'TIME_WAIT' : 'CLOSE_WAIT'; c.left = c.state === 'TIME_WAIT' ? range(4, 10) : range(1.5, 4); } }
        else if (c.state === 'SYN_SENT') { if (c.left <= 0) { c.state = 'ESTAB'; c.left = 0; } }
        else if (c.left <= 0) { c.state = 'SYN_SENT'; c.left = range(0.25, 1.2); c.local = localFor(c.remote); }
      }
      if (chance(0.02)) c.w = Math.pow(rand(), 2);
    }
    let wsum = 0; for (const c of n.conns) if (c.state === 'ESTAB') wsum += c.w + 0.05;
    let crx = 0, ctx = 0;
    for (const c of n.conns) {
      const live = c.state === 'ESTAB', drain = c.state === 'CLOSE_WAIT';
      const share = live && wsum > 0 ? (c.w + 0.05) / wsum : 0;
      c.rx = share * (0.6 + 0.8 * rand());
      c.tx = live ? share * (0.6 + 0.8 * rand()) : drain ? 0.004 * rand() : 0;
      crx += c.rx; ctx += c.tx;
    }
    // per-connection rates add up exactly to the interface totals
    for (const c of n.conns) { c.rx = crx > 0 ? n.rx * c.rx / crx : 0; c.tx = ctx > 0 ? n.tx * c.tx / ctx : 0; }
    } // !LV.net
    S.rx.push(n.rx); S.tx.push(n.tx);
    // latency percentiles
    const L = sim.latency;
    const cnt = Math.min(L.n, L.samples.length);
    if (cnt > 20) {
      const arr = Array.from(L.samples.subarray(0, cnt)).sort((a, b) => a - b);
      L.p50 = arr[Math.floor(cnt * 0.5)]; L.p95 = arr[Math.floor(cnt * 0.95)]; L.p99 = arr[Math.floor(cnt * 0.99)]; L.max = arr[cnt - 1];
      L.hist.fill(0);
      for (const v of arr) L.hist[Math.min(L.bins - 1, Math.floor(v / L.binMax * L.bins))]++;
      L.histMax = Math.max(...L.hist);
      S.p50.push(L.p50); S.p95.push(L.p95); S.p99.push(L.p99);
      // edge-triggered: one alert per breach; re-arms once p99 is clearly back under the SLO
      if (!L.breach && L.p99 > L.slo) {
        L.breach = true; L.breaches++;
        emit('alert', { level: L.p99 > L.slo * 1.5 ? 'crit' : 'warn', text: `p99 ${L.p99.toFixed(0)}ms > SLO ${L.slo}ms` });
        trace('alert', `p99 ${L.p99.toFixed(0)}ms`);
      } else if (L.breach && L.p99 < L.slo * 0.85) L.breach = false;
    }
    // attention: drift targets, occasionally refocus
    const A = sim.attn;
    for (let k = 0; k < 144; k++) if (chance(0.12)) A.tgt[k] = Math.pow(rand(), 2.6);
    if (chance(0.1)) { A.focus = { l: randi(0, 11), h: randi(0, 11) }; }
    A.tgt[A.focus.l * 12 + A.focus.h] = 1;
    S.cpu.push(sim.cpu); S.gpu.push(sim.gpu.util); S.gpuTemp.push(sim.gpu.temp);
    S.active.push(busy);
  }

  function fastTick(dt) {
    // 30 Hz: waveforms (validation), token stream, latency samples
    const t = sim.t;
    const glitch = sim.papers.some((p) => p.agent !== -1 && p.result === 'review') ? 1 : 0;
    S.mass.push(0.5 + 0.28 * fbm1(t * 1.6, 21) + 0.12 * Math.sin(t * 5.1) * fbm1(t * 0.4, 22));
    S.stability.push(0.5 + 0.25 * fbm1(t * 1.9, 31) + (chance(0.012) ? 0.35 : 0) * (0.5 + glitch));
    S.residual.push(0.45 + 0.22 * fbm1(t * 1.3, 41) + 0.1 * Math.sin(t * 2.3) + (chance(0.01) ? 0.3 : 0));
    // tokens
    const working = sim.agents.reduce((s, a) => s + (a.state === 'working' ? a.rate : 0), 0);
    const M = sim.model;
    M.tps = PL.damp(M.tps, LV.claude ? LV.tps : working, 3, dt);
    if (!LV.claude) {
    M.total += M.tps * dt;
    M.cost += M.tps * dt * 0.000015;
    M.ctxUsed = clamp(M.ctxUsed + M.tps * dt * 0.08 - (chance(dt * 0.05) ? 60000 : 0), 12000, M.ctxMax);
    M.cacheHit = clamp(PL.damp(M.cacheHit, 0.7 + 0.2 * noise1(t * 0.1, 51), 0.5, dt), 0, 0.99);
    }
    M.inflight = sim.stats.busy; // in-flight requests = BUSY agents (dispatching + working)
    if (!LV.claude) M._acc = (M._acc || 0) + M.tps * dt / 18; // ~1 visible word per 18 tokens
    while (!LV.claude && M._acc >= 1) {
      M._acc -= 1;
      M.stream.push(pick(DATA.WORDS));
      if (M.stream.length > 160) M.stream.splice(0, M.stream.length - 160);
    }
    S.tps.push(M.tps);
    // latency samples: lognormal body (median ~60-100 ms with load) plus a thin queueing tail; stalls
    // (gpu throttle, cold starts, big reclaims) stretch the samples for a few seconds and are what
    // pushes p99 over the SLO. Otherwise p99 sits around 0.7-0.85x SLO.
    const L = sim.latency;
    const busy = M.inflight / 12;
    const g = sim.gpu;
    if (LV.claude) { S.throughput.push(sim.stats.working); return; } // latency samples = real request durations (live.js)
    if (g.throttle) L.stall = Math.max(L.stall, clamp((g.temp - 78) / 4, 0, 1.2));
    if (chance(dt / 150)) L.stall = Math.max(L.stall, range(0.9, 1.5)); // cold start / cache-miss storm, ~every 2.5 min
    L.stall *= Math.exp(-dt / 2.2);
    for (let k = 0; k < 3; k++) {
      let v = Math.exp(Math.log(54 + busy * 30) + 0.34 * gauss() + (chance(0.008) ? 0.7 : 0));
      if (L.stall > 0.02) v *= 1 + L.stall * range(0.4, 2);
      L.samples[L.n % L.samples.length] = Math.min(v, L.binMax * 0.999); L.n++;
    }
    S.throughput.push(sim.agents.reduce((s, a) => s + (a.state === 'working' ? 1 : 0), 0));
  }

  function trainTick() {
    const T = sim.train;
    T.step += 25;
    if (T.step % 2000 < 25) T.epoch++;
    const x = T.step / 12400;
    T.lr = 3e-4 * (0.5 + 0.5 * Math.cos(Math.min(x, 3) * 1.2));
    T.loss = Math.max(0.05, 0.35 + 1.6 * Math.exp(-x * 3.2) + 0.03 * gauss() + (chance(0.01) ? 0.25 : 0));
    T.valLoss = T.loss + 0.06 + 0.04 * Math.abs(gauss());
    T.bestVal = Math.min(T.bestVal, T.valLoss);
    T.gradNorm = Math.max(0.1, 0.9 + 0.35 * gauss());
    T.tokensSeen += 524288;
    S.loss.push(T.loss); S.valLoss.push(T.valLoss); S.lr.push(T.lr); S.gradNorm.push(T.gradNorm);
  }

  function updateSpectrum(dt) {
    // per-angle-bin intensity of the radial streak field, in RING-LOCAL angle space
    const t = sim.t;
    for (let b = 0; b < 256; b++) {
      const seg = (b >> 2);
      const h = sim.heat[seg] + 0.5 * (sim.heat[(seg + 1) % 64] + sim.heat[(seg + 63) % 64]) * 0.5;
      const flicker = 0.12 * noise1(t * 2.2 + b * 0.37, 61) + 0.08 * noise1(t * 7 + b, 62);
      const target = clamp(sim.profile[b] * (0.62 + 0.38 * Math.min(1.5, h)) + flicker + Math.min(0.45, h * 0.25), 0.02, 1.25);
      sim.spectrum[b] = PL.damp(sim.spectrum[b], target, 5, dt);
    }
  }

  // live.js writes real feed lines / trace entries through these
  sim._log = (verb, text, paper, age = 0) => log(verb, text, paper, true, age);
  sim._trace = trace;

  /* ================================================================ public: phases */
  sim.setPhase = function (i) {
    i = Number.isFinite(+i) ? Math.trunc(+i) : 0;
    i = ((i % 5) + 5) % 5;
    sim.phaseClock = i * DATA.PHASE_DUR + 0.001;
    sim.phaseT = 0;
    if (i !== sim.phase) { sim.phase = i; emit('phase', { index: i, name: DATA.PHASES[i] }); trace('phase', DATA.PHASES[i]); }
  };

  /* ================================================================ main update (called by main.js every frame) */
  sim.update = function (dt) {
    if (dt <= 0) return;
    sim.t += dt;
    sim.ringRot = (sim.ringRot + sim.ringSpeed * dt) % TAU;

    // phase clock (camera shots follow this)
    sim.phaseClock = (sim.phaseClock + dt) % (DATA.PHASE_DUR * 5);
    const ph = Math.floor(sim.phaseClock / DATA.PHASE_DUR);
    sim.phaseT = (sim.phaseClock % DATA.PHASE_DUR) / DATA.PHASE_DUR;
    if (ph !== sim.phase) { sim.phase = ph; emit('phase', { index: ph, name: DATA.PHASES[ph] }); trace('phase', DATA.PHASES[ph]); }

    // heat decay
    const decay = Math.exp(-dt / 3.2);
    for (let i = 0; i < W.SEG; i++) sim.heat[i] *= decay;
    for (const m of sim.methods) for (let s = 0; s < 14; s++) m.flash[s] *= Math.exp(-dt * 1.4);

    const active = updateAgents(dt);
    countAgents();
    updateSystem(dt, active);
    updateSpectrum(dt);

    fastAcc += dt; while (fastAcc >= 1 / 30) { fastAcc -= 1 / 30; fastTick(1 / 30); }
    slowAcc += dt; while (slowAcc >= 0.25) { slowAcc -= 0.25; slowTick(); sim.tick++; if (sim.tick % 8 === 0) recycle(); }
    trainAcc += dt; while (trainAcc >= 0.2) { trainAcc -= 0.2; trainTick(); }

    // ambient feed lines between dispatches (keeps the feed alive like the reference)
    logAcc += dt;
    if (logAcc > range(1.1, 2.4)) {
      logAcc = 0;
      const role = pick(DATA.ROLES);
      const p = pick(sim.papers);
      log(DATA.ROLE_VERB[role], pick(DATA.TASKS[role]), p.i);
    }

    // attention eases toward its targets here (not only in the panel) so it stays live off-screen
    const AV = sim.attn.v, AT = sim.attn.tgt;
    for (let k = 0; k < 144; k++) AV[k] = PL.damp(AV[k], AT[k], 2.4, dt);

    // index cursor walks the method rows
    latAcc += dt;
    if (latAcc > 1.6) { latAcc = 0; sim.indexCursor = (sim.indexCursor + 1) % 11; }

    // equation callouts for the stage
    annotateAcc -= dt;
    if (annotateAcc <= 0) {
      annotateAcc = range(4.5, 7.5);
      const hot = sim.papers.slice().sort((a, b) => sim.heat[b.i] - sim.heat[a.i]).slice(0, 8);
      const p = pick(hot);
      let eq = pick(DATA.EQUATIONS);
      if (eq[0] === 'CURRENT INDEX') eq = ['CURRENT INDEX', `${sim.methods[p.method].id} · scene ${PL.pad(p.scene + 1)} / 28`];
      emit('annotate', { title: eq[0], expr: eq[1], paper: p.i, ttl: range(4.5, 6.5) });
      trace('annotate', eq[0], p.i);
    }

    // header stats
    const st = sim.stats;
    st.papers = W.SEG;
    st.agents = 12;
    st.active = st.working; // legacy name
    st.methods = 11;
    st.scenes = sim.scenes;
    st.review = sim.methods.filter((m) => m.state === 'review').length;
    st.matched = sim.papers.filter((p) => p.result === 'match').length;
    st.flagged = sim.papers.filter((p) => p.result === 'review').length;
    st.tps = sim.model.tps;
  };

  // warm up so the first frame already looks "in flight" (fills series, staggers agents)
  sim.warmup = function (seconds = 14) {
    const step = 1 / 30;
    muted = true; // don't spam listeners during warm-up
    for (let s = 0; s < seconds; s += step) sim.update(step);
    muted = false;
    const T0 = sim.t;
    sim.t = 0; sim.phaseClock = 0.001; sim.phase = 0;
    for (const p of sim.papers) p.touched = 0;
    // keep lifetimes of processes spawned during warm-up consistent with the reset clock
    for (const p of sim.procs) if (p.ttl) p.born -= T0;
    for (const a of sim.agents) if (a.t0 != null) a.t0 -= T0;
    // feed lines written during warm-up keep their age (negative sim time = before the page opened)
    const U = PL.uptime();
    for (const l of sim.feed) { l.t -= T0; l.u = U + l.t; }
    sim.trace.length = 0;
    // in-flight dispatches whose 'land' would have been missed are simply treated as landed
    for (const a of sim.agents) if (a.state === 'dispatch') a.state = 'working';
    countAgents();
    sim.model.inflight = sim.stats.busy;
    sim.phaseT = 0;
  };

  // shared pulse timing (core.js PL.pulse): one envelope per paper / agent / event kind, started here
  // so every panel that reacts to the same event flashes on the same frame
  if (PL.pulse) {
    PL.bus.on('dispatch', (e) => { PL.pulse('dispatch'); PL.pulse('paper:' + e.paper); PL.pulse('agent:' + e.agent); });
    PL.bus.on('land', (e) => { PL.pulse('land'); PL.pulse('paper:' + e.paper); });
    PL.bus.on('complete', (e) => { PL.pulse('agent:' + e.agent); });
    PL.bus.on('outcome', (e) => { PL.pulse('outcome:' + e.result); PL.pulse('paper:' + e.paper); });
  }
})();
