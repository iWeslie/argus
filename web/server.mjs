#!/usr/bin/env node
// =====================================================================
// ARGUS — local live-data collector
//
//   node server.mjs            →  http://127.0.0.1:7777
//
// Serves the page and streams REAL data from this Mac over Server-Sent
// Events (/api/stream). Nothing leaves the machine: the server binds to
// 127.0.0.1 only, rejects foreign Host headers (DNS rebinding) and sends
// no CORS headers, so other web pages cannot read the stream.
//
// What is collected (no sudo, no dependencies):
//   cpu      os.cpus() per-core tick deltas · load average · P/E core layout (sysctl)
//   mem      vm_stat (app / wired / compressed / cached / free) · vm.swapusage · memorystatus level
//   procs    ps (top by %cpu + every AI-related process) · thread counts via ps -M · spawn / exit churn
//   net      netstat -ib interface counters · nettop per-socket bytes + TCP state + owning process
//   gpu      ioreg IOAccelerator PerformanceStatistics (device / renderer / tiler util, memory)
//   power    pmset battery / AC source
//   claude   ~/.claude/projects/**.jsonl Claude Code transcripts (main sessions + subagents):
//            every request's token usage, model, duration, every tool call, prompts, reply text
// =====================================================================
import http from 'node:http';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import dns from 'node:dns';
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const ROOT = path.dirname(fileURLToPath(import.meta.url));
const argv = process.argv.slice(2);
const argVal = (k, d) => { const i = argv.indexOf(k); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; };
const PORT = +argVal('--port', process.env.PORT || 7777);
const PROJ = path.join(os.homedir(), '.claude', 'projects');
const BACKFILL_H = +argVal('--backfill-hours', 24); // transcripts touched in this window are read from the start

const run = (cmd, args, timeout = 5000) => new Promise((res) => {
  execFile(cmd, args, { timeout, maxBuffer: 32 << 20 }, (e, out) => res(e && !out ? '' : String(out || '')));
});
const now = () => Date.now();
const AI_RE = /claude|anthropic|ollama|codex|cursor|copilot|lm ?studio|chatgpt|openai|gemini|windsurf/i;

/* ================================================================ static host info */
const hello = { t: now(), cores: os.cpus().length, memTotal: os.totalmem() };
async function probeHost() {
  const sc = async (k) => (await run('sysctl', ['-n', k])).trim();
  hello.model = await sc('hw.model');
  hello.chip = (await sc('machdep.cpu.brand_string')) || os.cpus()[0]?.model || '';
  hello.os = 'macOS ' + (await run('sw_vers', ['-productVersion'])).trim();
  hello.pCores = +(await sc('hw.perflevel0.logicalcpu')) || hello.cores;
  hello.eCores = +(await sc('hw.perflevel1.logicalcpu')) || 0;
  hello.hostname = os.hostname().replace(/\.local$/, '');
  const io = await run('ioreg', ['-r', '-c', 'IOAccelerator', '-d', '1']);
  hello.gpuName = (io.match(/"model" = "([^"]+)"/) || [])[1] || hello.chip;
  hello.gpuCores = +((io.match(/"gpu-core-count" = (\d+)/) || [])[1] || 0);
  hello.boot = now() - os.uptime() * 1000;
}

/* ================================================================ system collectors */
const sys = { t: 0, cpu: null, mem: null, procs: [], procCount: 0, spawned: [], exited: [], net: null, conns: [], gpu: null, power: null };

// ---- cpu (per-core tick deltas)
let prevCpu = null;
function sampleCpu() {
  const cs = os.cpus();
  const cur = cs.map((c) => { const t = c.times; return { idle: t.idle, total: t.user + t.nice + t.sys + t.idle + t.irq }; });
  if (prevCpu && prevCpu.length === cur.length) {
    const cores = cur.map((c, i) => { const dt = c.total - prevCpu[i].total; return dt > 0 ? Math.max(0, Math.min(1, 1 - (c.idle - prevCpu[i].idle) / dt)) : 0; });
    const la = os.loadavg();
    sys.cpu = { cores, avg: cores.reduce((a, b) => a + b, 0) / cores.length, load: la };
  }
  prevCpu = cur;
}

// ---- memory
async function sampleMem() {
  const [vm, sw, lvl] = await Promise.all([run('vm_stat', []), run('sysctl', ['-n', 'vm.swapusage']), run('sysctl', ['-n', 'kern.memorystatus_level'])]);
  const ps = +((vm.match(/page size of (\d+)/) || [])[1] || 16384);
  const pg = (k) => +((vm.match(new RegExp(k + ':\\s+(\\d+)')) || [])[1] || 0) * ps;
  const GB = 1073741824, total = os.totalmem();
  const app = Math.max(0, pg('Anonymous pages') - pg('Pages purgeable'));
  const wired = pg('Pages wired down'), compressed = pg('Pages occupied by compressor');
  const cached = pg('File-backed pages') + pg('Pages purgeable');
  const free = Math.max(0, total - app - wired - compressed - cached);
  const mb = (k) => { const m = sw.match(new RegExp(k + ' = ([\\d.]+)([MG])')); return m ? +m[1] / (m[2] === 'G' ? 1 : 1024) : 0; };
  const level = parseInt(lvl, 10);
  sys.mem = {
    total: total / GB, app: app / GB, wired: wired / GB, compressed: compressed / GB, cached: cached / GB, free: free / GB,
    swap: mb('used'), swapTotal: mb('total'), pressure: Number.isFinite(level) ? 1 - level / 100 : (app + wired + compressed) / total,
    pageins: pg('Pageins') / ps, compressions: pg('Compressions') / ps,
  };
}

// ---- processes
let prevPids = null;
const parseTime = (s) => { // [[dd-]hh:]mm:ss[.cc]
  const [d, rest] = s.includes('-') ? s.split('-') : ['0', s];
  const p = rest.split(':').map(Number);
  let sec = 0; for (const v of p) sec = sec * 60 + v;
  return +d * 86400 + sec;
};
async function sampleProcs() {
  const out = await run('ps', ['-axo', 'pid=,ppid=,user=,%cpu=,rss=,state=,time=,pri=,comm=']);
  const all = [];
  for (const line of out.split('\n')) {
    const m = line.match(/^\s*(\d+)\s+(\d+)\s+(\S+)\s+([\d.]+)\s+(\d+)\s+(\S+)\s+(\S+)\s+(\d+)\s+(.+)$/);
    if (!m) continue;
    const comm = m[9].trim();
    all.push({ pid: +m[1], ppid: +m[2], user: m[3], cpu: +m[4], mem: +m[5] / 1024, state: m[6][0], time: parseTime(m[7]), prio: +m[8], name: path.basename(comm), ai: AI_RE.test(comm) });
  }
  if (!all.length) return;
  const pids = new Set(all.map((p) => p.pid));
  if (prevPids) {
    sys.spawned = all.filter((p) => !prevPids.has(p.pid)).slice(0, 6).map((p) => ({ pid: p.pid, name: p.name, ai: p.ai }));
    sys.exited = [...prevPids].filter((p) => !pids.has(p)).slice(0, 6);
  }
  prevPids = pids;
  all.sort((a, b) => b.cpu - a.cpu || b.mem - a.mem);
  const top = all.slice(0, 30);
  for (const p of all) if (p.ai && !top.includes(p) && top.length < 44) top.push(p);
  // thread counts for the listed processes
  const th = await run('ps', ['-M', '-p', top.map((p) => p.pid).join(',')]);
  const cnt = new Map();
  for (const l of th.split('\n').slice(1)) {
    const tok = l.trim().split(/\s+/); if (!tok[0]) continue;
    const pid = /^\d+$/.test(tok[0]) ? +tok[0] : +tok[1];
    cnt.set(pid, (cnt.get(pid) || 0) + 1);
  }
  for (const p of top) p.thr = cnt.get(p.pid) || 1;
  sys.procs = top;
  sys.procCount = all.length;
}

// ---- network: interface counters
let prevIf = null;
async function sampleNet() {
  const out = await run('netstat', ['-ibn']);
  let ib = 0, ob = 0, ip = 0, op = 0, err = 0;
  const seen = new Set();
  for (const l of out.split('\n')) {
    const f = l.trim().split(/\s+/);
    if (f.length < 8 || !/^<Link#/.test(f[2]) || !/^(en|pdp_ip|bridge)\d/.test(f[0]) || seen.has(f[0])) continue;
    seen.add(f[0]);
    const n = f.length;
    ip += +f[n - 7] || 0; err += (+f[n - 6] || 0) + (+f[n - 3] || 0); ib += +f[n - 5] || 0; op += +f[n - 4] || 0; ob += +f[n - 2] || 0;
  }
  const t = now();
  if (prevIf) {
    const dt = (t - prevIf.t) / 1000;
    sys.net = { rx: Math.max(0, (ib - prevIf.ib) / dt), tx: Math.max(0, (ob - prevIf.ob) / dt), rxTotal: ib, txTotal: ob, pkts: ip + op, drops: err, ifaces: [...seen] };
  }
  prevIf = { t, ib, ob };
}

// ---- network: sockets (nettop: owning process, state, cumulative bytes)
let prevSock = new Map(), prevSockT = 0;
const rdns = new Map();
function hostOf(ip) {
  if (rdns.has(ip)) return rdns.get(ip);
  rdns.set(ip, null);
  if (!/^(10\.|127\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|fe80|fd|::1)/.test(ip)) {
    dns.promises.reverse(ip).then((h) => { if (h && h[0]) rdns.set(ip, h[0]); }).catch(() => {});
  }
  return null;
}
const splitEp = (s, v6) => {
  if (s === '*.*' || s === '*:*') return null;
  const k = v6 ? s.lastIndexOf('.') : s.lastIndexOf(':');
  return k < 0 ? { ip: s, port: '' } : { ip: s.slice(0, k).replace(/%.*$/, ''), port: s.slice(k + 1) };
};
const STATE = { Established: 'ESTAB', SynSent: 'SYN_SENT', CloseWait: 'CLOSE_WAIT', TimeWait: 'TIME_WAIT', FinWait1: 'FIN_WAIT', FinWait2: 'FIN_WAIT', LastAck: 'LAST_ACK', Closing: 'CLOSING', Listen: 'LISTEN', SynReceived: 'SYN_RCVD' };
async function sampleSockets() {
  const out = await run('nettop', ['-L', '1', '-n', '-x', '-J', 'state,bytes_in,bytes_out']);
  const t = now(), dt = prevSockT ? (t - prevSockT) / 1000 : 0;
  const cur = new Map(), rows = [];
  let proc = '', pid = 0;
  for (const l of out.split('\n')) {
    const f = l.split(',');
    if (f.length < 4) continue;
    if (!f[0].includes('<->')) { const m = f[0].match(/^(.*)\.(\d+)$/); if (m) { proc = m[1]; pid = +m[2]; } continue; }
    const [protoRaw, eps] = f[0].split(' ');
    if (!eps) continue;
    const v6 = /6$/.test(protoRaw);
    const [ls, rs] = eps.split('<->');
    const r = splitEp(rs, v6), lo = splitEp(ls, v6);
    if (!r || !lo || r.ip === '*') continue;
    const key = proc + pid + f[0];
    const bi = +f[2] || 0, bo = +f[3] || 0;
    cur.set(key, { bi, bo });
    const p = prevSock.get(key);
    const rx = p && dt ? Math.max(0, (bi - p.bi) / dt) : 0, tx = p && dt ? Math.max(0, (bo - p.bo) / dt) : 0;
    const proto = /^tcp/.test(protoRaw) ? 'tcp' : 'udp';
    const st = proto === 'tcp' ? (STATE[f[1]] || (f[1] ? f[1].toUpperCase() : 'ESTAB')) : 'ESTAB';
    if (st === 'LISTEN') continue;
    const host = hostOf(r.ip);
    const fmt = (ip) => (ip.includes(':') ? ip.replace(/^(.{0,18}).*$/, '$1') : ip);
    rows.push({ proto, quic: /^quic/.test(protoRaw), local: `${fmt(lo.ip)}:${lo.port}`, remote: `${host || fmt(r.ip)}:${r.port}`, ip: r.ip, state: st, rx, tx, bytes: bi + bo, proc, pid, ai: AI_RE.test(proc) });
  }
  prevSock = cur; prevSockT = t;
  const loop = (c) => /^(127\.|::1)/.test(c.ip);
  rows.sort((a, b) => (b.ai - a.ai) || (b.rx + b.tx - a.rx - a.tx) || (b.bytes - a.bytes));
  const pick = rows.filter((c) => !loop(c) || c.rx + c.tx > 0);
  sys.conns = pick.slice(0, 16);
  sys.connCount = rows.length;
}

// ---- gpu
async function sampleGpu() {
  const io = await run('ioreg', ['-r', '-c', 'IOAccelerator', '-d', '1']);
  const g = (k) => { const m = io.match(new RegExp('"' + k.replace(/[%()]/g, '\\$&') + '"=(\\d+)')); return m ? +m[1] : null; };
  const util = g('Device Utilization %');
  if (util == null) return;
  sys.gpu = { util: util / 100, renderer: (g('Renderer Utilization %') || 0) / 100, tiler: (g('Tiler Utilization %') || 0) / 100, memUsed: (g('In use system memory') || 0) / 1073741824, alloc: (g('Alloc system memory') || 0) / 1073741824 };
}

// ---- power
async function samplePower() {
  const b = await run('pmset', ['-g', 'batt']);
  const m = b.match(/(\d+)%;\s*([^;]+);/);
  sys.power = { source: /AC Power/.test(b) ? 'AC' : 'battery', level: m ? +m[1] / 100 : null, charging: m ? /^charging|charged|finishing/i.test(m[2].trim()) : null, state: m ? m[2].trim() : '' };
}

/* ================================================================ claude code transcripts */
// $ / MTok — input, output (cache write = 1.25 × input, cache read as listed or 0.1 × input)
const PRICES = [
  [/fable|mythos/, 10, 50, 0.25], [/opus-5-5/, 4, 20, 0.2], [/opus-(5|4-[5-9])/, 5, 25, 0.5], [/opus/, 15, 75, 1.5],
  [/sonnet-5/, 2, 10, 0.2], [/sonnet/, 3, 15, 0.3], [/haiku-5/, 0.1, 0.5, 0.01], [/haiku-4/, 1, 5, 0.1], [/haiku/, 0.8, 4, 0.08],
];
const priceOf = (model) => { for (const [re, i, o, r] of PRICES) if (re.test(model)) return { i, o, r, w: i * 1.25 }; return { i: 3, o: 15, r: 0.3, w: 3.75 }; };

const ROLE = (tool) => {
  if (/^(Read|Grep|Glob|LS|WebFetch|WebSearch|NotebookRead|ToolSearch|ListMcpResources|ReadMcpResource)$/.test(tool) || /(read|get|list|search|find|query|fetch)/i.test(tool)) return 'read';
  if (/^(Edit|Write|MultiEdit|NotebookEdit|Bash|BashOutput|KillShell|Monitor)$/.test(tool)) return 'build';
  if (/^(Agent|Task|Skill|Workflow|SendMessage|ReportFindings|TodoWrite|update_plan)$/.test(tool)) return 'review';
  return 'UI';
};
const short = (s, n = 64) => { s = String(s == null ? '' : s).replace(/\s+/g, ' ').trim(); return s.length > n ? s.slice(0, n - 1) + '…' : s; };
function summarize(name, inp = {}) {
  const base = (p) => path.basename(String(p));
  if (inp.file_path || inp.notebook_path) return { target: base(inp.file_path || inp.notebook_path), path: String(inp.file_path || inp.notebook_path) };
  if (name === 'Bash') return { target: short(inp.description || inp.command, 70), path: short(inp.command, 120) };
  if (name === 'Grep') return { target: short('/' + (inp.pattern || '') + '/' + (inp.path ? ' ' + base(inp.path) : ''), 60), path: inp.path || '' };
  if (name === 'Glob') return { target: short(inp.pattern, 60), path: inp.path || '' };
  if (name === 'WebFetch' || inp.url) { try { const u = new URL(inp.url); return { target: short(u.host + u.pathname, 60), path: u.host }; } catch { return { target: short(inp.url, 60), path: '' }; } }
  if (name === 'WebSearch' || name === 'ToolSearch') return { target: short(inp.query, 60), path: '' };
  if (name === 'Agent' || name === 'Task') return { target: short(inp.description || inp.subagent_type || inp.prompt, 60), path: '' };
  if (name === 'Skill') return { target: short(inp.skill, 60), path: '' };
  for (const v of Object.values(inp)) if (typeof v === 'string' && v.length) return { target: short(v, 60), path: '' };
  return { target: '', path: '' };
}
const toolName = (n) => (n.startsWith('mcp__') ? n.split('__').slice(2).join('__') || n : n);

const CL = {
  files: new Map(),        // path -> {off, rem: Buffer|null, live, sess}
  sessions: new Map(),     // path -> session
  events: [],              // recent events (newest last)
  lat: [],                 // request durations today {ts, ms}
  buckets: new Map(),      // epoch second -> output tokens (for tokens/s)
  totals: null,
  day: '',
  seq: 0,
  backfill: { queued: 0, done: 0, bytes: 0, read: 0, finished: false },
  latest: { model: '', ts: 0, sess: null },
  seenMsg: new Set(),      // message ids already counted (forked sessions and resumed subagents copy their parent's history)
  seenTool: new Set(),
};
const dayKey = (t) => { const d = new Date(t); return d.getFullYear() + '-' + d.getMonth() + '-' + d.getDate(); };
const dayStart = () => { const d = new Date(); d.setHours(0, 0, 0, 0); return d.getTime(); };
function resetTotals() { CL.totals = { in: 0, out: 0, cacheRead: 0, cacheWrite: 0, cost: 0, reqs: 0, tools: 0, prompts: 0, sessions: new Set(), byModel: {}, byTool: {} }; CL.lat = []; CL.seenMsg = new Set(); CL.seenTool = new Set(); CL.day = dayKey(now()); }
resetTotals();

const clients = new Set();
function broadcast(event, data) {
  const msg = `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
  for (const c of clients) c.write(msg);
}
function pushEvent(e, live) {
  e.seq = ++CL.seq;
  CL.events.push(e);
  if (CL.events.length > 400) CL.events.splice(0, CL.events.length - 400);
  if (live) broadcast('ev', e);
}

function sessionFor(file) {
  let s = CL.sessions.get(file);
  if (s) return s;
  const rel = path.relative(PROJ, file).split(path.sep);
  const sub = rel.includes('subagents');
  s = {
    key: file, id: path.basename(file, '.jsonl').replace(/^agent-/, '').slice(0, 8), sub,
    parent: sub ? rel[1].slice(0, 8) : null,
    project: rel[0].replace(/^-Users-[^-]+-?/, '').replace(/^Documents-/, '').replace(/-/g, ' ').trim() || '~',
    title: '', cwd: '', model: '', lastTs: 0, ctx: 0, out: 0, reqs: 0, tools: 0, lastTool: '', lastTarget: '', lastRole: '',
    state: 'idle', curId: null, curStart: 0, pendingStart: 0, ended: false, outLog: [],
  };
  CL.sessions.set(file, s);
  return s;
}

function addTokens(start, end, n) {
  const s0 = Math.floor(start / 1000), s1 = Math.max(s0, Math.floor(end / 1000));
  if (now() - end > 600e3) return; // only the recent past matters for the rate
  const per = n / (s1 - s0 + 1);
  for (let s = s0; s <= s1; s++) CL.buckets.set(s, (CL.buckets.get(s) || 0) + per);
}

function processRecord(s, d, live) {
  const ts = Date.parse(d.timestamp || '') || 0;
  const today = ts >= dayStart();
  if (d.type === 'custom-title' && d.customTitle) { s.title = d.customTitle; return; }
  if (d.type === 'agent-name' && d.agentName) { if (!s.title) s.title = d.agentName; return; }
  if (!ts) return;
  if (d.cwd) s.cwd = d.cwd;
  const m = d.message || {};
  if (d.type === 'user') {
    s.lastTs = Math.max(s.lastTs, ts);
    const c = m.content;
    const blocks = Array.isArray(c) ? c : [{ type: 'text', text: String(c || '') }];
    let isResult = false;
    for (const b of blocks) {
      if (b.type === 'tool_result') {
        isResult = true;
        if (live || CL.events.length < 400) pushEvent({ ts, kind: 'result', sess: s.key, toolId: b.tool_use_id, error: !!b.is_error }, live);
      }
    }
    if (!isResult && !d.isMeta && !d.isSidechain) {
      const text = blocks.filter((b) => b.type === 'text').map((b) => b.text).join(' ').trim();
      if (text && !/^<(command-|local-command|system-reminder|task-notification|side-sessions)/.test(text) && !s.sub) {
        if (today) CL.totals.prompts++;
        pushEvent({ ts, kind: 'prompt', sess: s.key, project: s.project, role: 'UI', tool: 'prompt', target: short(text.replace(/<[^>]+>/g, ' '), 56) }, live);
      }
    }
    s.pendingStart = ts; s.curId = null; s.ended = false;
    s.state = 'thinking';
    return;
  }
  if (d.type !== 'assistant' || !m.model || m.model === '<synthetic>') return;
  s.lastTs = Math.max(s.lastTs, ts);
  const id = m.id || d.requestId || d.uuid;
  if (s.curId !== id) {
    s.curId = id;
    s.curStart = s.pendingStart || ts;
    const u = m.usage || {};
    const inp = u.input_tokens || 0, out = u.output_tokens || 0, cr = u.cache_read_input_tokens || 0, cw = u.cache_creation_input_tokens || 0;
    s.model = m.model; s.ctx = inp + cr + cw; s.out += out; s.reqs++;
    s.outLog.push([ts, out]); if (s.outLog.length > 60) s.outLog.shift();
    if (ts >= CL.latest.ts) CL.latest = { model: m.model, ts, sess: s.key };
    const first = !CL.seenMsg.has(id);
    CL.seenMsg.add(id);
    if (today && first) {
      const T = CL.totals, P = priceOf(m.model);
      T.in += inp; T.out += out; T.cacheRead += cr; T.cacheWrite += cw; T.reqs++;
      const cost = (inp * P.i + out * P.o + cr * P.r + cw * P.w) / 1e6;
      T.cost += cost; T.sessions.add(s.key);
      const bm = (T.byModel[m.model] ||= { reqs: 0, out: 0, cost: 0 }); bm.reqs++; bm.out += out; bm.cost += cost;
      const dur = ts - s.curStart;
      if (dur > 50 && dur < 30 * 60e3) {
        CL.lat.push({ ts, ms: dur });
        if (CL.lat.length > 4000) CL.lat.splice(0, CL.lat.length - 4000);
        if (live) broadcast('req', { ts, ms: dur, sess: s.key, out, model: m.model });
      }
    }
    if (first) addTokens(s.curStart, ts, out);
  }
  s.state = 'thinking';
  for (const b of Array.isArray(m.content) ? m.content : []) {
    if (b.type === 'tool_use') {
      const tool = toolName(b.name || '?');
      const { target, path: p } = summarize(tool, b.input || {});
      s.tools++; s.lastTool = tool; s.lastTarget = target; s.lastRole = ROLE(tool); s.state = 'tool';
      if (CL.seenTool.has(b.id)) continue;
      CL.seenTool.add(b.id);
      if (today) { CL.totals.tools++; CL.totals.byTool[tool] = (CL.totals.byTool[tool] || 0) + 1; }
      pushEvent({ ts, kind: 'tool', sess: s.key, project: s.project, sub: s.sub, tool, role: s.lastRole, target, path: p, toolId: b.id }, live);
    } else if (b.type === 'text' && b.text && live) {
      broadcast('text', { ts, sess: s.key, text: b.text.slice(0, 1200) });
    }
  }
  if (m.stop_reason === 'end_turn' || m.stop_reason === 'stop_sequence') { s.state = 'idle'; s.ended = true; }
}

const NL = 10;
function processBuffer(f, buf, live) {
  let start = 0;
  if (f.rem) { buf = Buffer.concat([f.rem, buf]); f.rem = null; }
  for (;;) {
    const nl = buf.indexOf(NL, start);
    if (nl < 0) break;
    if (nl > start) {
      // cheap pre-filter before JSON.parse: only these record types matter
      const line = buf.subarray(start, nl);
      if (line.indexOf('"type":"assistant"') > -1 || line.indexOf('"type":"user"') > -1 || line.indexOf('"type":"custom-title"') > -1 || line.indexOf('"type":"agent-name"') > -1) {
        try { processRecord(f.sess, JSON.parse(line.toString('utf8')), live); } catch { /* partial / foreign line */ }
      }
    }
    start = nl + 1;
  }
  if (start < buf.length) f.rem = buf.subarray(start);
}

async function readFile(file, f) {
  let st; try { st = await fsp.stat(file); } catch { CL.files.delete(file); return; }
  if (st.size < f.off) { f.off = 0; f.rem = null; } // truncated / rewritten
  if (st.size === f.off) { if (!f.live) { f.live = true; CL.backfill.done++; } return; }
  const fh = await fsp.open(file, 'r');
  try {
    const CH = 4 << 20;
    const buf = Buffer.allocUnsafe(CH);
    while (f.off < st.size) {
      const { bytesRead } = await fh.read(buf, 0, Math.min(CH, st.size - f.off), f.off);
      if (!bytesRead) break;
      f.off += bytesRead;
      if (!f.live) CL.backfill.read += bytesRead;
      processBuffer(f, Buffer.from(buf.subarray(0, bytesRead)), f.live);
      if (!f.live) await new Promise((r) => setImmediate(r));
    }
  } finally { await fh.close(); }
  if (!f.live) { f.live = true; CL.backfill.done++; }
}

let discovered = false;
async function discover() {
  let dirs; try { dirs = await fsp.readdir(PROJ, { withFileTypes: true }); } catch { return; }
  const cutoff = now() - BACKFILL_H * 3600e3;
  const add = async (file) => {
    if (CL.files.has(file)) return;
    let st; try { st = await fsp.stat(file); } catch { return; }
    // first pass: recently touched transcripts are backfilled from the start (as history), older ones are only
    // tailed; files that appear later are new sessions and are read live from byte 0
    const fresh = st.mtimeMs >= cutoff;
    const f = discovered ? { off: 0, rem: null, live: true, mtime: st.mtimeMs, sess: sessionFor(file) } : { off: fresh ? 0 : st.size, rem: null, live: !fresh, mtime: st.mtimeMs, sess: sessionFor(file) };
    if (!discovered && fresh) { CL.backfill.queued++; CL.backfill.bytes += st.size; }
    CL.files.set(file, f);
  };
  for (const d of dirs) {
    if (!d.isDirectory()) continue;
    const dir = path.join(PROJ, d.name);
    let ents; try { ents = await fsp.readdir(dir, { withFileTypes: true }); } catch { continue; }
    for (const e of ents) {
      if (e.isFile() && e.name.endsWith('.jsonl')) await add(path.join(dir, e.name));
      else if (e.isDirectory()) {
        const sd = path.join(dir, e.name, 'subagents');
        let ss; try { ss = await fsp.readdir(sd); } catch { continue; }
        for (const n of ss) if (n.endsWith('.jsonl')) await add(path.join(sd, n));
      }
    }
  }
  discovered = true;
}

let tailing = false;
async function tail() {
  if (tailing) return; tailing = true;
  try {
    if (dayKey(now()) !== CL.day) resetTotals();
    // live files first (cheap appends), then one backfill file per pass
    const files = [...CL.files.entries()];
    for (const [file, f] of files) if (f.live) await readFile(file, f);
    const pending = files.filter(([, f]) => !f.live);
    if (pending.length) {
      pending.sort((a, b) => b[1].mtime - a[1].mtime); // newest first: active sessions show up within seconds
      await readFile(pending[0][0], pending[0][1]);
    } else if (discovered && !CL.backfill.finished) {
      CL.backfill.finished = true;
      console.log(`[claude] backfill done: ${CL.files.size} transcripts, ${(CL.backfill.read / 1048576).toFixed(0)} MB read, ${CL.totals.reqs} requests today`);
    }
  } catch (e) { console.error('[claude] tail', e.message); }
  tailing = false;
}

function claudeSnapshot() {
  const t = now(), sec = Math.floor(t / 1000);
  for (const k of CL.buckets.keys()) if (k < sec - 600) CL.buckets.delete(k);
  const series = []; for (let s = sec - 119; s <= sec; s++) series.push(Math.round(CL.buckets.get(s) || 0));
  let w30 = 0; for (let s = sec - 30; s <= sec; s++) w30 += CL.buckets.get(s) || 0;
  const T = CL.totals;
  const inTot = T.in + T.cacheRead + T.cacheWrite;
  const sessions = [...CL.sessions.values()].filter((s) => s.lastTs && t - s.lastTs < 6 * 3600e3)
    .sort((a, b) => b.lastTs - a.lastTs).filter((s, i, arr) => arr.findIndex((o) => o.id === s.id) === i).slice(0, 16).map((s) => {
      let o = 0; for (const [ts, n] of s.outLog) if (t - ts < 60e3) o += n;
      const quiet = t - s.lastTs;
      return {
        key: s.key, id: s.id, sub: s.sub, parent: s.parent, project: s.project, title: s.title, model: s.model,
        lastTs: s.lastTs, ago: quiet, ctx: s.ctx, out: s.out, reqs: s.reqs, tools: s.tools,
        lastTool: s.lastTool, lastTarget: s.lastTarget, lastRole: s.lastRole,
        state: s.ended || quiet > 90e3 ? 'idle' : quiet > 20e3 && s.state === 'thinking' ? 'waiting' : s.state, rate: o / 60,
      };
    });
  const lat = CL.lat.slice(-800).map((x) => x.ms).sort((a, b) => a - b);
  const q = (p) => (lat.length ? lat[Math.min(lat.length - 1, Math.floor(p * lat.length))] : 0);
  const lm = CL.latest.model;
  const ls = CL.sessions.get(CL.latest.sess);
  return {
    t, tps: w30 / 30, series,
    totals: { in: T.in, out: T.out, cacheRead: T.cacheRead, cacheWrite: T.cacheWrite, all: inTot + T.out, cost: T.cost, reqs: T.reqs, tools: T.tools, prompts: T.prompts, sessions: T.sessions.size, byModel: T.byModel, byTool: T.byTool },
    cacheHit: inTot ? T.cacheRead / inTot : 0,
    model: lm, ctx: ls ? ls.ctx : 0, ctxMax: /\[1m\]|fable|mythos|opus-5|opus-4-[6-9]|sonnet-5|sonnet-4-6|haiku-5/.test(lm) ? 1000000 : 200000,
    latency: { n: lat.length, p50: q(0.5), p95: q(0.95), p99: q(0.99), max: lat[lat.length - 1] || 0 },
    sessions, active: sessions.filter((s) => s.state !== 'idle').length,
    backfill: { ...CL.backfill, pct: CL.backfill.bytes ? CL.backfill.read / CL.backfill.bytes : 1 },
  };
}

/* ================================================================ http + sse */
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.mjs': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.json': 'application/json', '.png': 'image/png', '.svg': 'image/svg+xml', '.woff2': 'font/woff2', '.ico': 'image/x-icon' };
const HOST_OK = new RegExp(`^(127\\.0\\.0\\.1|localhost|\\[::1\\]):${PORT}$`);

const server = http.createServer(async (req, res) => {
  if (!HOST_OK.test(req.headers.host || '')) { res.writeHead(403).end('forbidden host'); return; }
  const url = new URL(req.url, 'http://x');
  if (url.pathname === '/api/stream') {
    res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', Connection: 'keep-alive', 'X-Accel-Buffering': 'no' });
    res.write('retry: 2000\n\n');
    res.write(`event: hello\ndata: ${JSON.stringify({ ...hello, t: now() })}\n\n`);
    res.write(`event: backlog\ndata: ${JSON.stringify({ events: CL.events.filter((e) => e.kind !== 'result').slice(-80), lat: CL.lat.slice(-800).map((x) => x.ms) })}\n\n`);
    if (sys.cpu) res.write(`event: sys\ndata: ${JSON.stringify(sys)}\n\n`);
    res.write(`event: claude\ndata: ${JSON.stringify(claudeSnapshot())}\n\n`);
    clients.add(res);
    req.on('close', () => clients.delete(res));
    return;
  }
  if (url.pathname === '/api/snapshot') {
    res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-cache' });
    res.end(JSON.stringify({ hello, sys, claude: claudeSnapshot() }, null, 1));
    return;
  }
  // static files (project folder only, no dotfiles)
  let p = decodeURIComponent(url.pathname);
  if (p === '/') p = '/index.html';
  const file = path.resolve(ROOT, '.' + p);
  if (!file.startsWith(ROOT + path.sep) || p.split('/').some((s) => s.startsWith('.'))) { res.writeHead(404).end(); return; }
  try {
    const data = await fsp.readFile(file);
    res.writeHead(200, { 'Content-Type': MIME[path.extname(file)] || 'application/octet-stream', 'Cache-Control': 'no-cache' });
    res.end(data);
  } catch { res.writeHead(404).end('not found'); }
});

/* ================================================================ schedule */
const every = (ms, fn) => { const tick = async () => { try { await fn(); } catch (e) { console.error(e.message); } setTimeout(tick, ms); }; tick(); };

await probeHost();
sampleCpu();
every(1000, async () => {
  sampleCpu();
  await Promise.all([sampleMem(), sampleProcs(), sampleNet(), sampleGpu()]);
  sys.t = now();
  if (sys.cpu) broadcast('sys', sys);
  broadcast('claude', claudeSnapshot());
});
every(2000, sampleSockets);
every(15000, samplePower);
every(3000, discover);
every(400, tail);
setInterval(() => { for (const c of clients) c.write(': ping\n\n'); }, 15000);

server.listen(PORT, '127.0.0.1', () => {
  console.log(`ARGUS live  →  http://127.0.0.1:${PORT}/`);
  console.log(`  ${hello.chip} · ${hello.cores} cores (${hello.pCores}P + ${hello.eCores}E) · GPU ${hello.gpuName} ${hello.gpuCores}-core · ${hello.os}`);
  console.log(`  reading Claude Code transcripts from ${PROJ} (backfilling the last ${BACKFILL_H} h)`);
});
