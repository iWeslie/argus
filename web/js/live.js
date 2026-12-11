/* =====================================================================
   ARGUS — live data bridge

   Connects to server.mjs (/api/stream, Server-Sent Events) and writes REAL
   data from this Mac into PL.sim, flagging each domain in sim.live so the
   simulation stops synthesising it:

     sys     cpu cores · memory · processes · network + sockets · Apple GPU · battery
     claude  Claude Code transcripts: tokens/s, today's totals + cost, context,
             cache hit, model, request durations, every tool call / prompt,
             reply text, and the sessions themselves (→ agent slots)

   Every panel header gets a source badge (LIVE / MIXED / SIM) and the
   DATA button (key L) opens the full list of what is real vs synthetic.
   Opened as a file:// page (no server) everything stays simulated.
   ===================================================================== */
(function () {
  'use strict';
  const PL = window.PL;
  const sim = PL.sim, DATA = PL.DATA, LV = sim.live;
  const clamp = PL.clamp;

  const LIVE = (PL.live = { state: 'off', hello: null, sys: null, claude: null, lastSys: 0, lastClaude: 0, events: 0, slots: new Map() });

  /* ---------------------------------------------------------------- what each panel shows
     need: which stream makes it real ('sys' | 'claude' | 'browser' = always real) */
  const SRC = {
    procs: { kind: 'live', need: 'sys', real: '实时进程表（ps）：PID、名称、用户、CPU%、内存 RSS、线程数、状态、CPU 时间、优先级；进程启动 / 退出事件。Claude、Codex 等 AI 进程始终列出' },
    cores: { kind: 'live', need: 'sys', real: '每个 CPU 核心的实时负载（P / E 核布局来自 sysctl）', sim: '核心频率按负载估算' },
    memory: { kind: 'live', need: 'sys', real: 'vm_stat：App / Wired / 压缩 / 缓存 / 空闲内存，Swap 用量，系统内存压力' },
    host: { kind: 'live', need: 'browser', real: '浏览器实测：帧率、帧耗时、JS 堆、GPU 型号、屏幕、网络；电池（pmset）' },
    gpu: { kind: 'mixed', need: 'sys', real: 'GPU 利用率、已用统一内存、GPU 型号 / 核心数（ioreg）', sim: '温度、功耗、频率、风扇、SM 网格 —— 无 sudo 读不到，按真实利用率估算' },
    tokens: { kind: 'live', need: 'claude', real: 'Claude Code 今日 token 总量、费用估算、tokens/s、当前上下文占用、缓存命中率、模型名、回复文本流', sim: '逐请求列表的部分细节由面板推算' },
    attention: { kind: 'sim', sim: '注意力头活动 —— 模型内部状态，本机无法读取' },
    training: { kind: 'sim', sim: '训练 loss 曲线 —— 本机没有训练任务' },
    feed: { kind: 'live', need: 'claude', real: '所有 Claude Code 会话（含子 agent）的每一次工具调用和你的提示词，实时滚动' },
    solver: { kind: 'sim', sim: '粒子求解器动画（论文复现题材演示）' },
    workspace: { kind: 'sim', sim: '方法工作区代码（演示）' },
    diff: { kind: 'sim', sim: '差异场（演示）' },
    pipeline: { kind: 'sim', sim: '64 篇论文的流水线状态（演示）' },
    latency: { kind: 'live', need: 'claude', real: 'Claude API 每次请求的耗时分布（今日，毫秒；SLO 线 = 60 s）', sim: '“最慢请求”的操作标签由面板合成' },
    routes: { kind: 'sim', sim: '论文信息提取路线（演示）' },
    validation: { kind: 'sim', sim: '验证采样波形（演示）' },
    agents: { kind: 'mixed', need: 'claude', real: '绿色竖条标记的槽位 = 你真实的 Claude Code 会话 / 子 agent：当前工具、目标、输出 token、状态', sim: '其余槽位是模拟 agent' },
    index: { kind: 'sim', sim: '方法 / 参考索引矩阵（演示）' },
    netio: { kind: 'live', need: 'sys', real: '网卡实时收发速率与累计流量；nettop 每条连接的所属进程、TCP 状态、速率（AI 进程的连接置顶）' },
    bus: { kind: 'mixed', need: 'claude', real: 'Claude 工具调用（dispatch / land / complete）、进程启动 / 退出', sim: '论文状态变化等流水线事件' },
  };
  const STAGE_SRC = { kind: 'mixed', need: 'claude', real: '光纤、扇区高亮、径向光流的激活由真实 Claude 工具调用触发（同一文件总落在同一扇区）', sim: '论文转盘、神经网络结构与公式标注为演示' };
  const NAMES = { procs: 'SYSTEM / PROCESS TABLE', cores: 'CPU / CORE LOAD', memory: 'MEMORY / PRESSURE', host: 'HOST / LIVE TELEMETRY', gpu: 'GPU / TENSOR CORES', tokens: 'MODEL / TOKEN STREAM', attention: 'ATTENTION / HEAD ACTIVITY', training: 'TRAINING / LOSS CURVE', feed: 'INVESTIGATION FEED', solver: 'ADVECTION / PARTICLE SOLVER', workspace: 'METHOD WORKSPACE', diff: 'SHARED SCENE / DIFFERENCE FIELD', pipeline: 'PIPELINE / PAPER STATES', latency: 'LATENCY / HISTOGRAM', routes: 'SOURCE / EXTRACTION ROUTES', validation: 'VALIDATION / SAMPLE BUFFER', agents: 'AGENTS / DISPATCH', index: 'METHOD / REFERENCE INDEX', netio: 'NETWORK / PACKET FLOW', bus: 'EVENT BUS / TRACE' };

  const haveSys = () => LV.cpu;
  const haveClaude = () => LV.claude;
  const effKind = (src) => (src.kind === 'sim' ? 'sim' : src.need === 'browser' ? 'live' : (src.need === 'sys' ? haveSys() : haveClaude()) ? src.kind : 'sim');

  /* ---------------------------------------------------------------- helpers */
  const hashPaper = (s) => { let h = 2166136261; s = String(s || ''); for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 16777619); } return (h >>> 0) % PL.WORLD.SEG; };
  const verbOf = (role) => DATA.ROLE_VERB[role] || 'ui';
  const roleOf = (r) => (DATA.ROLES.includes(r) ? r : 'UI');

  /* ---------------------------------------------------------------- hello: machine shape */
  function onHello(h) {
    LIVE.hello = h;
    // cores: macOS numbers the efficiency cores first on Apple silicon
    if (h.cores && sim.cores.length !== h.cores) {
      sim.cores.length = 0;
      for (let c = 0; c < h.cores; c++) sim.cores.push({ id: c, kind: 'P', load: 0.1, target: 0.1, freq: 0, hist: new PL.Series(64, 0) });
    }
    sim.cores.forEach((c, i) => { c.kind = i < (h.eCores || 0) ? 'E' : 'P'; });
    sim.mem.total = h.memTotal / 1073741824;
    const g = sim.gpu;
    g.name = `${h.gpuName}${h.gpuCores ? ' · ' + h.gpuCores + '-core GPU' : ''}`;
    g.memTotal = h.memTotal / 1073741824; // unified memory
    g.powerCap = 22;
    DATA.GPU.name = g.name;
    sim.host.machine = { model: h.model, chip: h.chip, os: h.os, host: h.hostname, pCores: h.pCores, eCores: h.eCores };
  }

  /* ---------------------------------------------------------------- sys */
  const procMap = new Map();
  const mkProc = (p) => ({ pid: p.pid, name: p.name, user: p.user, cpu: 0, base: 0, mem: 0, memRaw: 0, memBase: 0, thr: 1, state: 'S', time: 0, prio: 31, born: sim.t, ttl: 0, spark: new PL.Series(30, 0), ai: false });
  const connMap = new Map();
  function onSys(s) {
    LIVE.sys = s; LIVE.lastSys = performance.now();
    if (s.cpu) {
      LV.cpu = true;
      s.cpu.cores.forEach((v, i) => { const c = sim.cores[i]; if (c) c.target = clamp(v, 0.01, 1); });
    }
    if (s.mem) {
      LV.mem = true;
      const m = sim.mem;
      for (const k of ['total', 'app', 'wired', 'compressed', 'cached', 'free', 'swap', 'swapTotal', 'pressure']) if (Number.isFinite(s.mem[k])) m[k] = s.mem[k];
      m.swapTotal = Math.max(m.swapTotal, m.swap, 1);
    }
    if (s.procs && s.procs.length) {
      LV.procs = true;
      const next = [];
      for (const p of s.procs) {
        const o = procMap.get(p.pid) || mkProc(p);
        o.name = p.name; o.user = p.user; o.cpu = p.cpu; o.mem = o.memRaw = o.memBase = Math.max(1, p.mem);
        o.thr = p.thr || 1; o.state = /[RZT]/.test(p.state) ? p.state : 'S'; o.time = p.time; o.prio = p.prio; o.ai = p.ai; o.base = p.cpu;
        o.spark.push(o.cpu);
        next.push(o);
      }
      const prev = new Map(procMap);
      procMap.clear(); for (const o of next) procMap.set(o.pid, o);
      sim.procs.length = 0; sim.procs.push(...next);
      // real churn (anywhere on the system, not only the listed rows)
      let n = 0;
      for (const sp of s.spawned || []) {
        if (n++ >= 3) break;
        const o = procMap.get(sp.pid) || Object.assign(mkProc(sp), { ttl: 1 });
        PL.bus.emit('proc', { kind: 'spawn', proc: o });
        sim._trace('proc', `spawn ${sp.name} ${sp.pid}`);
      }
      n = 0;
      for (const pid of s.exited || []) {
        if (n++ >= 3) break;
        const o = prev.get(pid) || Object.assign(mkProc({ pid, name: '?', user: '' }), { ttl: 1 });
        PL.bus.emit('proc', { kind: 'exit', proc: o });
        sim._trace('proc', `exit ${o.name} ${pid}`);
      }
    }
    if (s.net) {
      LV.net = true;
      const N = sim.net;
      N.rx = s.net.rx; N.tx = s.net.tx; N.rxTotal = s.net.rxTotal; N.txTotal = s.net.txTotal; N.pkts = s.net.pkts; N.drops = s.net.drops;
      if (s.conns && s.conns.length) {
        let tot = 0; for (const c of s.conns) tot += c.rx + c.tx;
        const next = s.conns.map((c) => {
          const key = c.proc + c.local + c.remote;
          const o = connMap.get(key) || { proto: c.proto, local: c.local, remote: '', state: 'ESTAB', left: 0, rx: 0, tx: 0, w: 0 };
          o.proto = c.proto; o.local = c.local; o.remote = `${c.proc} ${c.remote}`; o.state = c.state; o.rx = c.rx; o.tx = c.tx;
          o.w = tot > 0 ? (c.rx + c.tx) / tot : 0; o.proc = c.proc; o.ai = c.ai;
          return [key, o];
        });
        connMap.clear(); for (const [k, o] of next) connMap.set(k, o);
        N.conns.length = 0; for (const [, o] of next) N.conns.push(o);
      }
    }
    if (s.gpu) { LV.gpu = true; LV.gpuUtil = clamp(s.gpu.util, 0.01, 1); sim.gpu.memUsed = s.gpu.memUsed; }
    if (s.power && s.power.level != null && !(sim.host.battery && sim.host.battery.browser)) sim.host.battery = { level: s.power.level, charging: s.power.source === 'AC' };
    setState('live');
  }

  /* ---------------------------------------------------------------- claude */
  const L = sim.latency;
  function latencyScale() { L.slo = 60000; L.binMax = 120000; }
  function pushLatency(ms) { L.samples[L.n % L.samples.length] = Math.min(ms, L.binMax * 0.999); L.n++; }

  function onClaude(c) {
    LIVE.claude = c; LIVE.lastClaude = performance.now();
    if (!LV.claude) { LV.claude = true; latencyScale(); }
    LV.tps = c.tps;
    const M = sim.model;
    M.total = c.totals.all; M.cost = c.totals.cost; M.ctxUsed = Math.min(c.ctx, c.ctxMax); M.ctxMax = c.ctxMax;
    M.cacheHit = c.cacheHit; if (c.model) M.name = c.model; M.ttft = c.latency.p50 || M.ttft; M.reqs = c.totals.reqs;
    syncSlots(c.sessions);
    setState('live');
  }

  /* agent slots: the 12 most recent Claude Code sessions (last 30 min) take over slots 1..n */
  function freeSlot(k) {
    const a = sim.agents[k];
    a.live = false; a.session = null; a.state = 'idle'; a.paper = -1; a.wait = 1 + k * 0.1; a.progress = 0; a.rate = 0;
    a.role = DATA.ROLES[k % 4]; a.color = DATA.ROLE_COLOR[a.role];
  }
  function slotFor(key, create) {
    if (LIVE.slots.has(key)) return LIVE.slots.get(key);
    if (!create) return -1;
    const used = new Set(LIVE.slots.values());
    for (let k = 0; k < sim.agents.length; k++) {
      if (used.has(k)) continue;
      const a = sim.agents[k];
      if (a.state !== 'idle' && !a.live && a.paper >= 0) { const p = sim.papers[a.paper]; if (p && p.agent === k) p.agent = -1; }
      LIVE.slots.set(key, k);
      a.live = true; a.state = 'idle'; a.paper = -1; a.progress = 0;
      return k;
    }
    return -1;
  }
  function syncSlots(sessions) {
    const recent = sessions.filter((s) => s.ago < 30 * 60e3).slice(0, sim.agents.length);
    const keep = new Set(recent.map((s) => s.key));
    for (const [key, k] of LIVE.slots) if (!keep.has(key)) { LIVE.slots.delete(key); freeSlot(k); }
    for (const s of recent) {
      const k = slotFor(s.key, true); if (k < 0) continue;
      const a = sim.agents[k];
      a.session = s;
      a.tokens = s.out; a.rate = s.rate; a.jobs = s.tools;
      if (s.lastRole) { a.role = roleOf(s.lastRole); a.color = DATA.ROLE_COLOR[a.role]; }
      a.task = s.lastTool ? `${s.lastTool.toLowerCase()} ${s.lastTarget}`.trim() : (s.title || s.project);
      if (a.state === 'dispatch') continue; // fiber still in flight
      const busy = s.state !== 'idle';
      if (!busy && a.state !== 'idle') { if (a.paper >= 0) PL.bus.emit('complete', { agent: k, paper: a.paper, role: a.role, ok: true }); a.state = 'idle'; a.paper = -1; a.progress = 0; }
      else if (busy && a.state === 'idle') { a.state = 'working'; a.t0 = sim.t; a.dur = 8; a.paper = a.paper >= 0 ? a.paper : hashPaper(s.lastTarget || s.key); }
    }
  }

  function onToolEvent(e, age) {
    const paper = hashPaper(e.path || e.target || e.tool);
    const role = roleOf(e.role);
    const label = `${(e.tool || '').toLowerCase()} ${e.target || ''}`.trim();
    sim._log(verbOf(role), e.kind === 'prompt' ? `prompt “${e.target}”` : label, paper, age);
    if (age > 0) return;
    const k = slotFor(e.sess, true);
    if (k < 0) return;
    const a = sim.agents[k];
    if (a.state === 'working' && a.paper >= 0) PL.bus.emit('complete', { agent: k, paper: a.paper, role: a.role, ok: true });
    a.state = 'dispatch'; a.paper = paper; a.role = role; a.color = DATA.ROLE_COLOR[role];
    a.task = label; a.t0 = sim.t; a.travel = 0.9; a.dur = 6; a.progress = 0;
    PL.bus.emit('dispatch', { agent: k, paper, role, travel: a.travel });
    sim._trace('dispatch', `${a.id} ${e.tool} → ${(e.target || '').slice(0, 28)}`, paper, k);
  }
  function onResult(e) {
    const k = slotFor(e.sess, false); if (k < 0) return;
    const a = sim.agents[k];
    if (a.paper < 0) return;
    PL.bus.emit('complete', { agent: k, paper: a.paper, role: a.role, ok: !e.error });
    sim._trace('complete', `${a.id} ${e.error ? 'error' : 'done'} ${sim.papers[a.paper].id}`, a.paper, k);
    sim.heat[a.paper] += e.error ? 0.2 : 0.6;
    a.progress = 1; a.state = 'working'; a.t0 = sim.t; // model thinks about the result
  }
  function onText(e) {
    const M = sim.model;
    const words = String(e.text).replace(/```[\s\S]*?```/g, ' code ').replace(/[#*`>|_\[\]()]/g, ' ').split(/\s+/).filter((w) => w && w.length < 24);
    for (const w of words.slice(0, 120)) M.stream.push(w);
    if (M.stream.length > 160) M.stream.splice(0, M.stream.length - 160);
  }

  /* per frame: real dispatches land after their fiber travel; working slots creep forward */
  const update0 = sim.update;
  sim.update = function (dt) {
    update0(dt);
    if (!LV.claude) return;
    for (const a of sim.agents) {
      if (!a.live) continue;
      if (a.state === 'dispatch' && sim.t - a.t0 >= a.travel) {
        a.state = 'working';
        if (a.paper >= 0) { sim.heat[a.paper] += 1; PL.bus.emit('land', { agent: a.i, paper: a.paper, role: a.role }); sim._trace('land', `${sim.papers[a.paper].id} ← ${a.id}`, a.paper, a.i); }
      } else if (a.state === 'working') {
        a.progress = Math.min(0.97, a.progress + dt / (a.dur || 6));
        if (a.paper >= 0) sim.heat[a.paper] += dt * 0.12;
      }
    }
  };

  /* ---------------------------------------------------------------- connection */
  let flagSig = '';
  function setState(st) {
    const sig = st + (LV.cpu ? 1 : 0) + (LV.claude ? 1 : 0);
    if (sig === flagSig) return;
    flagSig = sig;
    LIVE.state = st;
    renderBadges();
  }
  function goSim(which) {
    if (which === 'sys') { LV.cpu = LV.mem = LV.procs = LV.net = LV.gpu = false; }
    if (which === 'claude' && LV.claude) {
      LV.claude = false; L.slo = 300; L.binMax = 600; L.n = 0;
      for (const [, k] of LIVE.slots) freeSlot(k);
      LIVE.slots.clear();
    }
    setState(LIVE.state);
  }
  function connect() {
    // the data server only ever runs on this machine: a hosted copy (e.g. GitHub Pages) stays simulated unless ?live=1
    const local = /^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname);
    if (!/^https?:$/.test(location.protocol) || PL.params.get('live') === '0' || (!local && PL.params.get('live') !== '1')) { setState(location.protocol === 'file:' ? 'file' : 'off'); return; }
    setState('connecting');
    const es = new EventSource('/api/stream');
    const on = (name, fn) => es.addEventListener(name, (ev) => { try { fn(JSON.parse(ev.data)); } catch (err) { PL.reportError('live:' + name, err); } });
    on('hello', onHello);
    on('sys', onSys);
    on('claude', onClaude);
    on('backlog', (b) => {
      if (!LV.claude) latencyScale();
      L.n = 0; for (const ms of b.lat || []) pushLatency(ms);
      const t = Date.now();
      for (const e of b.events || []) if (e.kind === 'tool' || e.kind === 'prompt') onToolEvent(e, Math.max(0.01, (t - e.ts) / 1000));
    });
    on('ev', (e) => {
      LIVE.events++;
      if (!LV.claude) return;
      if (e.kind === 'tool' || e.kind === 'prompt') onToolEvent(e, 0);
      else if (e.kind === 'result') onResult(e);
    });
    on('req', (r) => { if (LV.claude) pushLatency(r.ms); });
    on('text', (e) => { if (LV.claude) onText(e); });
    es.onerror = () => { if (LIVE.state === 'live') setState('connecting'); };
    // a stream that goes quiet falls back to simulation (the server sends every second)
    setInterval(() => {
      const t = performance.now();
      if (LV.cpu && t - LIVE.lastSys > 6000) goSim('sys');
      if (LV.claude && t - LIVE.lastClaude > 6000) goSim('claude');
      setState(LV.cpu || LV.claude ? 'live' : LIVE.state === 'live' ? 'connecting' : LIVE.state);
      updatePill();
    }, 1000);
  }

  /* ---------------------------------------------------------------- badges + legend */
  const BADGE = { live: 'LIVE', mixed: 'MIXED', sim: 'SIM' };
  const tip = (src, kind) => [
    kind === 'live' ? '● 真实数据（来自本机）' : kind === 'mixed' ? '◐ 部分真实' : '○ 模拟数据',
    src.real && kind !== 'sim' ? '真实：' + src.real : '',
    src.sim ? '模拟：' + src.sim : '',
    src.real && kind === 'sim' && src.kind !== 'sim' ? '（启动 node server.mjs 并打开 http://127.0.0.1:7777 后变为真实：' + src.real + '）' : '',
  ].filter(Boolean).join('\n');

  const badges = new Map();
  let pill = null, legend = null, stageBadge = null;
  function setBadge(el, kind, src) {
    el.textContent = BADGE[kind];
    el.className = 'src s-' + kind;
    el.title = tip(src, kind);
  }
  function renderBadges() {
    let nLive = 0, nMixed = 0, nSim = 0;
    for (const [id, { el, root }] of badges) {
      const src = SRC[id], k = effKind(src);
      setBadge(el, k, src);
      root.classList.toggle('src-live', k === 'live');
      root.classList.toggle('src-mixed', k === 'mixed');
      if (k === 'live') nLive++; else if (k === 'mixed') nMixed++; else nSim++;
    }
    if (stageBadge) setBadge(stageBadge, effKind(STAGE_SRC), STAGE_SRC);
    // header KPIs that are real while connected
    const tps = document.querySelector('.stat[data-k="tps"]');
    if (tps) tps.classList.toggle('src-live-stat', haveClaude());
    const ag = document.querySelector('.stat[data-k="agents"]');
    if (ag) ag.classList.toggle('src-mixed-stat', haveClaude());
    LIVE.counts = { live: nLive, mixed: nMixed, sim: nSim };
    updatePill();
    if (legend && !legend.hidden) fillLegend();
  }
  function updatePill() {
    if (!pill) return;
    const c = LIVE.counts || { live: 0, mixed: 0, sim: 20 };
    const st = LIVE.state;
    const bf = LIVE.claude && LIVE.claude.backfill;
    const bfS = bf && !bf.finished ? ` · 读取历史 ${(bf.pct * 100).toFixed(0)}%` : '';
    pill.className = 'src-pill ' + (st === 'live' ? 'on' : st === 'connecting' ? 'wait' : 'off');
    pill.innerHTML = st === 'live'
      ? `<i></i>LIVE ${c.live}<b>·</b>MIXED ${c.mixed}<b>·</b>SIM ${c.sim}${bfS}`
      : st === 'connecting' ? '<i></i>CONNECTING…' : '<i></i>SIM ONLY · node server.mjs';
    pill.title = st === 'live' ? '已连接本机数据服务。点击查看哪些数据是真实的（L）' : '没有连接到本机数据服务：运行 node server.mjs，然后打开 http://127.0.0.1:7777';
  }
  const esc = (s) => String(s).replace(/[&<>"]/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[ch]));
  function fillLegend() {
    const h = LIVE.hello, c = LIVE.claude;
    const order = ['procs', 'cores', 'memory', 'host', 'netio', 'gpu', 'tokens', 'feed', 'latency', 'agents', 'bus', 'attention', 'training', 'solver', 'workspace', 'diff', 'pipeline', 'routes', 'validation', 'index'];
    const row = (name, src) => {
      const k = effKind(src);
      return `<tr class="k-${k}"><td><span class="src s-${k}">${BADGE[k]}</span></td><td class="n">${esc(name)}</td><td>${src.real && k !== 'sim' ? '<span class="r">' + esc(src.real) + '</span>' : ''}${src.sim ? '<span class="s">' + (src.real && k !== 'sim' ? '模拟：' : '') + esc(src.sim) + '</span>' : ''}${src.real && k === 'sim' && src.kind !== 'sim' ? '<span class="s">连接后为真实：' + esc(src.real) + '</span>' : ''}</td></tr>`;
    };
    const status = LIVE.state === 'live'
      ? `<p class="ok">● 已连接本机数据服务 · ${esc(h ? `${h.chip} · ${h.cores} 核 (${h.pCores}P+${h.eCores}E) · ${h.gpuName} ${h.gpuCores} 核 GPU · ${(h.memTotal / 1073741824).toFixed(0)} GB · ${h.os}` : '')}</p>` +
        (c ? `<p class="ok">● Claude Code 今日：${c.totals.reqs} 次请求 · ${c.totals.tools} 次工具调用 · ${c.totals.prompts} 条提示 · ${c.totals.sessions} 个会话 · 输出 ${PL.si(c.totals.out, 2)} tok · 费用估算 $${c.totals.cost.toFixed(2)} · 缓存命中 ${(c.cacheHit * 100).toFixed(1)}%${c.backfill && !c.backfill.finished ? ` · 正在读取今日历史 ${(c.backfill.pct * 100).toFixed(0)}%` : ''}</p>` : '')
      : `<p class="bad">○ 未连接：现在所有数据都是模拟的。在项目目录运行 <code>node server.mjs</code>，然后打开 <code>http://127.0.0.1:7777</code>。</p>`;
    legend.querySelector('.lg-body').innerHTML = status +
      `<table>${order.map((id) => row(NAMES[id], SRC[id])).join('')}${row('STAGE（中央舞台）', STAGE_SRC)}</table>` +
      '<p class="note">费用为按公开 API 单价的估算（订阅用户实际不按此计费）。数据只在本机：服务只监听 127.0.0.1，不发往任何地方。</p>';
  }
  function toggleLegend(show) {
    if (!legend) return;
    legend.hidden = show == null ? !legend.hidden : !show;
    if (!legend.hidden) fillLegend();
    const b = document.getElementById('b-data'); if (b) b.classList.toggle('on', !legend.hidden);
  }

  function buildUI() {
    for (const root of PL.$$('[data-panel]')) {
      const id = root.dataset.panel, src = SRC[id]; if (!src) continue;
      const ph = root.querySelector('.ph'); if (!ph) continue;
      const el = document.createElement('span');
      ph.insertBefore(el, ph.firstChild);
      badges.set(id, { el, root });
    }
    const wrap = document.getElementById('stage-wrap');
    if (wrap) { stageBadge = document.createElement('span'); stageBadge.id = 'stage-src'; wrap.appendChild(stageBadge); }
    const sub = document.querySelector('#top .brand .sub');
    if (sub) { pill = document.createElement('button'); pill.type = 'button'; sub.appendChild(pill); pill.addEventListener('click', () => toggleLegend()); }
    const btns = document.querySelector('#top .btns');
    if (btns) {
      const b = document.createElement('button'); b.id = 'b-data'; b.type = 'button'; b.textContent = 'DATA'; b.title = 'Which data is real (L)';
      btns.insertBefore(b, document.getElementById('b-help'));
      b.addEventListener('click', () => toggleLegend());
      b.addEventListener('mousedown', (ev) => ev.preventDefault());
    }
    legend = document.createElement('div'); legend.id = 'sources'; legend.hidden = true;
    legend.innerHTML = '<div class="lg-card"><h3>DATA SOURCES · 哪些是真实数据<button type="button" class="lg-x" title="Close (Esc)">ESC ✕</button></h3><div class="lg-body"></div></div>';
    legend.addEventListener('click', (ev) => { if (ev.target === legend || ev.target.closest('.lg-x')) toggleLegend(false); });
    document.body.appendChild(legend);
    window.addEventListener('keydown', (ev) => {
      if (ev.metaKey || ev.ctrlKey || ev.altKey || /INPUT|TEXTAREA/.test((ev.target && ev.target.tagName) || '')) return;
      if (ev.key === 'l' || ev.key === 'L') toggleLegend();
      else if (ev.key === 'Escape' && legend && !legend.hidden) { toggleLegend(false); ev.stopImmediatePropagation(); }
    }, true);
    renderBadges();
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', () => { buildUI(); connect(); });
  else { buildUI(); connect(); }
})();
