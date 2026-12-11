// =====================================================================
// ARGUS (iPad) — SYSTEM panels (left rail)   (port of js/panels/system.js)
//   procs   SYSTEM / PROCESS TABLE  htop-style table. Click a header to
//           sort (click again to flip); values + ranks refresh together
//           once a second and re-ranked rows pulse back in. Spawned
//           processes flash green, exiting ones fade out pink (state Z).
//           Click a row to pin it (details in the footer); a process that
//           works on a paper (--paper Pnn) also selects that paper on the
//           ring, and rows working on a paper selected elsewhere are marked.
//           (The web build renders it as DOM + injected CSS; here the same
//           grid / colours / transitions are drawn with the canvas.)
//   cores   CPU / CORE LOAD         total readout + sparkline, segmented
//           per-core meters (E/P clusters, GHz, peak hold) and a
//           core x time heatmap that scrolls continuously.
//   memory  MEMORY / PRESSURE       stacked area (wired / app / compressed /
//           cached) over 30 s, pressure gauge, gc reclaim marks, numbers.
//   host    HOST / LIVE TELEMETRY   REAL device telemetry (PL.sim.host +
//           a few direct probes): FPS / frame / app-memory meters (+ run-loop
//           lag when expanded) and a paged key-value grid that types in.
// Time windows grow with the recorded history (min 10-20 s) so charts are
// full from boot instead of half empty.
// Reads PL.sim.{procs,cores,mem,series,host,cpu}; bus: .proc, .gc, .select (listens + emits).
// Derived locally (deterministic, documented): load averages (EWMA of
// cpu x cores + runnable), usr/sys split + context switches, the
// cores[].hist feed (pushed here at 4 Hz on sim ticks) and its backfill,
// gc marks muted during warm-up (recovered from drops in memParts.cached),
// the pressure history (sim formula over memParts).
// =====================================================================
import Foundation
import QuartzCore
import UIKit
import Metal

// ================================================================ shared
@inline(__always) private func now() -> Double { CACurrentMediaTime() }

/// colours used by the four panels (CSS literals of system.js, built once)
private enum SX {
    static let f4 = Color(hex: "#f4f4f4"), e8 = Color(hex: "#e8e8e8"), ed = Color(hex: "#ededed"), e0 = Color(hex: "#e0e0e0"), e4 = Color(hex: "#e4e4e4")
    static let cf = Color(hex: "#cfcfcf"), bd = Color(hex: "#bdbdbd"), bc = Color(hex: "#bcbcbc"), d4 = Color(hex: "#d4d4d4"), f0 = Color(hex: "#f0f0f0")
    static let c8a = Color(hex: "#8a8a8a"), c7c = Color(hex: "#7c7c7c"), c76 = Color(hex: "#767676"), c5c = Color(hex: "#5c5c5c"), c4c = Color(hex: "#4c4c4c")
    static let c3a = Color(hex: "#3a3a3a"), c33 = Color(hex: "#333333"), c2e = Color(hex: "#2e2e2e"), c2a = Color(hex: "#2a2a2a"), c26 = Color(hex: "#262626")
    static let c23 = Color(hex: "#232323"), c22 = Color(hex: "#222222"), c20 = Color(hex: "#202020"), c1d = Color(hex: "#1d1d1d"), c1b = Color(hex: "#1b1b1b")
    static let c1a = Color(hex: "#1a1a1a"), c18 = Color(hex: "#181818")
    static let xh = Color(r255: 236, g255: 236, b255: 236, a: 0.3)
    static let w075 = Color(1, 1, 1, 0.075), w06 = Color(1, 1, 1, 0.06), w04 = Color(1, 1, 1, 0.04), w045 = Color(1, 1, 1, 0.045), w15 = Color(1, 1, 1, 0.15)
}

// ---------------------------------------------------------------- rich text for .pm / .pf (the web K() / V() / SEP spans)
/// a meta / footer variant: coloured runs + its plain-text length (the web estimates widths from it)
private struct Rich {
    var runs: [TextRun] = []
    var n = 0
    var dots = 0
    /// plain text (the .pm / .pf colour)
    mutating func t(_ s: String, _ c: Color = PL.C.dim) { runs.append(TextRun(s, c)); n += s.unicodeScalars.count }
    /// K(): .sx-k
    mutating func k(_ s: String) { t(s, PL.C.dim) }
    /// V(s, cls): .sx-v (+ .b bold white, .g green, .p pink, .a amber, .l lavender)
    mutating func v(_ s: String, _ cls: Character = " ") {
        switch cls {
        case "b": runs.append(TextRun(s, SX.f4, 700))
        case "g": runs.append(TextRun(s, PL.C.green))
        case "p": runs.append(TextRun(s, PL.C.pink))
        case "a": runs.append(TextRun(s, PL.C.amber))
        case "l": runs.append(TextRun(s, PL.C.lav))
        default: runs.append(TextRun(s, PL.C.fg2))
        }
        n += s.unicodeScalars.count
    }
    /// SEP: .sx-sep " · "
    mutating func sep() { t(" · ", PL.C.faint) }
    /// .sx-dot: 4 x 4 green square, margin-right 5, vertical-align 1px, opacity .25 (pulsed by the host panel)
    mutating func dot() { runs.append(.dot(4, margin: 5, raise: 1, PL.C.green.alpha(0.25))); dots += 1 }
    mutating func add(_ r: Rich) { runs.append(contentsOf: r.runs); n += r.n; dots += r.dots }
}

/// pick the longest meta variant that fits beside the (un-truncated) title
@discardableResult private func fitMeta(_ api: PanelAPI, _ variants: [Rich]) -> Int {
    let hw = api.bodyW                                          // .ph inner width (= the body width)
    let h3 = api.expanded ? 11.0 : 9.0
    let tw = Double(api.title.unicodeScalars.count) * h3 * (0.6 + 0.085)   // h3 scrollWidth (mono, .085em tracking)
    let avail = min(hw - tw - 10, hw * 0.55 - 2)
    let adv = 8 * 0.6 + 8 * 0.04                                // .pm: 8px mono + .04em tracking
    var pick = -1                                               // nothing fits: keep the title whole rather than truncating it
    for i in 0..<variants.count where Double(variants[i].n) * adv + Double(variants[i].dots) * 9 <= avail { pick = i; break } // dot = 4px + 5px margin
    api.metaRuns = pick >= 0 ? variants[pick].runs : []
    return pick
}
/// footer: longest variant that fits the panel width (8px mono, .03em tracking)
private func fitFoot(_ api: PanelAPI, _ variants: [Rich]) {
    let w = api.bodyW
    let adv = 8 * 0.6 + 8 * 0.03
    var pick = variants.count - 1
    for i in 0..<variants.count where Double(variants[i].n) * adv <= w { pick = i; break }
    api.footRuns = variants[pick].runs
}

// ---------------------------------------------------------------- shared time crosshair
/* bus .xhair {age: s before now | nil, source}: a panel hovering a time axis emits it, every other
   time-series panel draws a dim 1px line at that age */
private enum XH {
    static var age: Double? = nil
    static var src = ""
    static var t = -9.0
    static var mine = ""
    static var installed = false
    static func install() {
        if installed { return }
        installed = true
        PL.bus.on(.xhair) { e in
            if let a = e.age, a.isFinite { age = a } else { age = nil }
            src = e.source; t = PL.time.real
            if src != mine { mine = "" }
        }
    }
    /// age to draw for panel `src` (nil = none): ignores its own emits
    static func ageFor(_ s: String) -> Double? { age != nil && src != s ? age : nil }
    static func emit(_ s: String, _ a: Double?) {
        // clears only what this panel set (a nil from a panel that isn't hovered must not wipe another's)
        guard let a = a else {
            if mine == s { mine = ""; PL.emitXhair(nil, s) }
            return
        }
        mine = s
        PL.emitXhair(a, s)                                      // core throttles to 30 / s
    }
}
@inline(__always) private func xhLine(_ ctx: Ctx, _ x: Double, _ y0: Double, _ y1: Double) { ctx.fillStyle = SX.xh; ctx.fillRect(jsRound(x), y0, 1, y1 - y0) }
@inline(__always) private func uptime() -> Double { PL.uptime() }

// ---------------------------------------------------------------- formatting
private func grp(_ n: Double) -> String {
    let s = String(Int(jsRound(n)))
    var out = ""
    let cs = Array(s)
    for (i, c) in cs.enumerated() { if i > 0 && (cs.count - i) % 3 == 0 && cs[i - 1] != "-" { out.append(",") }; out.append(c) }
    return out
}
private func fmtCpu(_ v: Double) -> String { v >= 999.95 ? String(Int(jsRound(v))) : PL.toFixed(v, 1) }
private func fmtMem(_ mb: Double) -> String { mb < 999.5 ? "\(Int(jsRound(mb)))M" : mb < 10235 ? PL.toFixed(mb / 1024, 2) + "G" : PL.toFixed(mb / 1024, 1) + "G" }
private func fmtTime(_ s0: Double, _ long: Bool) -> String {
    let s = max(0, s0)
    if s < 3600 {
        let m = Int((s / 60).rounded(.down)), r = s - Double(m) * 60
        return "\(m):" + (r < 10 ? "0" : "") + PL.toFixed(r, long ? 2 : 1)
    }
    let h = Int((s / 3600).rounded(.down)), m = Int((s / 60).rounded(.down)) % 60
    if h >= 100 { return "\(h)h\(PL.pad(m))m" }
    return "\(h)h\(PL.pad(m)):\(PL.pad(Int(s.rounded(.down)) % 60))"
}
/// v.toFixed(d) memoised on the rounded value (labels that change only when the shown digits do)
private var _fx: [[Int: String]] = [[:], [:], [:], [:]]
private func fx(_ v: Double, _ d: Int) -> String {
    let key = Int(jsRound(v * (d == 0 ? 1 : d == 1 ? 10 : d == 2 ? 100 : 1000)))
    if let s = _fx[d][key] { return s }
    let s = PL.toFixed(v, d)
    if _fx[d].count > 20000 { _fx[d].removeAll() }
    _fx[d][key] = s
    return s
}
private var _istr: [String] = []
/// String(n) for small non-negative integers, memoised
private func istr(_ n: Int) -> String {
    if n >= 0 && n < 4096 {
        if _istr.isEmpty { _istr = (0..<4096).map { String($0) } }
        return _istr[n]
    }
    return String(n)
}
@inline(__always) private func zoneCol(_ v: Double) -> Color { v < 0.5 ? PL.C.green : v < 0.75 ? PL.C.amber : PL.C.pink }
@inline(__always) private func zoneCls(_ v: Double) -> Character { v < 0.5 ? "g" : v < 0.75 ? "a" : "p" }
/// rgba(hex, a) with alpha quantised at 1/1000 (the web's cached rgba() strings)
@inline(__always) private func rgbq(_ c: Color, _ q: Int) -> Color { PL.rgba(c, Double(q < 0 ? 0 : q > 1000 ? 1000 : q) / 1000) }
@inline(__always) private func rgbStr(_ c: Color, _ a: Double) -> Color { rgbq(c, Int(jsRound(a * 1000))) }

/// CSS cubic-bezier timing function
private func cubicBezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ t: Double) -> Double {
    if t <= 0 { return 0 }
    if t >= 1 { return 1 }
    let cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx
    let cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by
    var s = t
    var ok = false
    for _ in 0..<8 {
        let x = ((ax * s + bx) * s + cx) * s - t
        if abs(x) < 1e-7 { ok = true; break }
        let d = (3 * ax * s + 2 * bx) * s + cx
        if abs(d) < 1e-6 { break }
        s -= x / d
    }
    if !ok || s < 0 || s > 1 {
        var lo = 0.0, hi = 1.0
        s = t
        for _ in 0..<40 { let x = ((ax * s + bx) * s + cx) * s; if x < t { lo = s } else { hi = s }; s = (lo + hi) / 2 }
    }
    return ((ay * s + by) * s + cy) * s
}
@inline(__always) private func mix(_ a: Color, _ b: Color, _ u: Double) -> Color {
    let k = Float(u)
    return Color(a.r + (b.r - a.r) * k, a.g + (b.g - a.g) * k, a.b + (b.b - a.b) * k, a.a + (b.a - a.a) * k)
}

/// polyline of `n` samples (get(k), k=0 oldest) anchored to the right edge of [x, x+w] into `pts` (x, y pairs).
/// slots = how many samples span the full width; frac = sub-sample scroll (0..1). false = fewer than 2 samples.
@discardableResult private func seriesPath(_ pts: inout [Double], _ n: Int, _ get: (Int) -> Double, _ x: Double, _ y: Double, _ w: Double, _ h: Double,
                                           _ lo: Double, _ hi: Double, _ slots: Double, _ frac: Double) -> Bool {
    if n < 2 { return false }
    let step = w / max(1, slots - 1)
    let sp = hi - lo
    let span = sp != 0 ? sp : 1
    if pts.count < n * 2 { pts = [Double](repeating: 0, count: n * 2 + 64) }
    for k in 0..<n {
        pts[k * 2] = x + w - (Double(n - 1 - k) + frac) * step
        pts[k * 2 + 1] = y + h - clamp((get(k) - lo) / span) * h
    }
    return true
}
/// the area under a polyline down to baseY, as one convex trapezoid per segment (the same pixels as the web's
/// single polygon, but every piece is convex: one batched draw instead of a stencil fill)
private func underPath(_ ctx: Ctx, _ pts: [Double], _ n: Int, _ baseY: Double) {
    for k in 0..<(n - 1) {
        let x0 = pts[k * 2], y0 = pts[k * 2 + 1], x1 = pts[k * 2 + 2], y1 = pts[k * 2 + 3]
        ctx.moveTo(x0, baseY); ctx.lineTo(x0, y0); ctx.lineTo(x1, y1); ctx.lineTo(x1, baseY); ctx.closePath()
    }
}
private func underPath(_ p: Path2D, _ pts: [Double], _ n: Int, _ baseY: Double) {
    for k in 0..<(n - 1) {
        let x0 = pts[k * 2], y0 = pts[k * 2 + 1], x1 = pts[k * 2 + 2], y1 = pts[k * 2 + 3]
        p.moveTo(x0, baseY); p.lineTo(x0, y0); p.lineTo(x1, y1); p.lineTo(x1, baseY); p.closePath()
    }
}
private func strokePts(_ ctx: Ctx, _ pts: [Double], _ n: Int, _ color: Color, _ lw: Double, _ fill: Color?, _ baseY: Double) {
    if n < 2 { return }
    if let f = fill {
        ctx.beginPath()
        underPath(ctx, pts, n, baseY)
        ctx.fillStyle = f
        ctx.fill()
    }
    ctx.beginPath()
    for k in 0..<n { if k == 0 { ctx.moveTo(pts[0], pts[1]) } else { ctx.lineTo(pts[k * 2], pts[k * 2 + 1]) } }
    ctx.strokeStyle = color
    ctx.lineWidth = lw
    ctx.lineJoin = .round
    ctx.stroke()
}
/// dotted horizontal hairline
private func dotted(_ ctx: Ctx, _ x0: Double, _ x1: Double, _ y: Double, _ color: Color, _ on: Double = 1, _ off: Double = 2) {
    ctx.fillStyle = color
    var x = x0
    while x < x1 { ctx.fillRect(x, y, min(on, x1 - x), 1); x += on + off }
}
/// text baseline inside a CSS line box of height `lh` for JetBrains Mono at `fs` (ascent 1.02, descent .30)
@inline(__always) private func lineBase(_ lh: Double, _ fs: Double) -> Double { (lh - 1.32 * fs) / 2 + 1.02 * fs }

// ---------------------------------------------------------------- load averages
/* Unix-style EWMA (1 / 5 / 15 min) of (cpu x cores + 0.1 x runnable procs),
   sampled on every 4 Hz sim tick; seeded from series.cpu so it starts warm. */
private enum LOAD {
    static var v: [Double] = []
    static var tick = -1
}
@discardableResult private func updLoad() -> [Double] {
    let sim = PL.sim!
    if let r = sim.realLoad { LOAD.v = r; LOAD.tick = sim.tick; return r }   // real host load averages
    if !LOAD.v.isEmpty && LOAD.tick == sim.tick { return LOAD.v }
    let n = Double(max(1, sim.cores.count))
    var run = 0.0
    for p in sim.procs where p.state == "R" { run += 1 }
    let x = sim.cpu * n + 0.1 * run
    if LOAD.v.isEmpty {
        let S = sim.series.cpu, cnt = min(S.count, S.n)
        var a = 0.0, b = 0.0, na = 0.0
        for k in 0..<cnt { let v = S.last(k); b += v; if k < 60 { a += v; na += 1 } }
        let m1 = na > 0 ? a / na : (sim.cpu != 0 ? sim.cpu : 0.3), m5 = cnt > 0 ? b / Double(cnt) : m1
        LOAD.v = [m1 * n + 0.1 * run, m5 * n * 0.96 + 0.42, m5 * n * 0.9 + 0.77]
    } else {
        let steps = clamp(Double(sim.tick - LOAD.tick), 1, 40)
        let T = [60.0, 300.0, 900.0]
        for j in 0..<3 { let e = exp((-0.25 * steps) / T[j]); LOAD.v[j] = LOAD.v[j] * e + x * (1 - e) }
    }
    LOAD.tick = sim.tick
    return LOAD.v
}
/// usr / sys split and context switches, derived deterministically from sim.cpu
private struct CpuSplit { var usr: Double, sys: Double, idle: Double, ctx: Double, irq: Double }
private func cpuSplit() -> CpuSplit {
    let sim = PL.sim!
    let c = sim.cpu * 100, t = sim.t
    var usr = c * (0.76 + 0.07 * noise1(t * 0.21, 71))
    if let u = sim.cpuUsr, let s = sim.cpuSys, u + s > 0 { usr = c * u / (u + s) }   // real user / system split
    let nP = Double(sim.procs.count)
    let cx = (5200 + 61000 * sim.cpu + nP * 140) * (1 + 0.14 * noise1(t * 0.8, 72))
    return CpuSplit(usr: usr, sys: c - usr, idle: 100 - c, ctx: cx, irq: (900 + 5200 * sim.cpu) * (1 + 0.2 * noise1(t * 1.3, 73)))
}

/// the pinned process (procs) — memory's TOP RESIDENT cross-links to it
private enum PSEL { static var pid = -1 }

// ================================================================ PROCS
private enum PC: Int { case pid = 0, user, pri, name, cpu, pmem, mem, thr, s, time, spark }
private let PORDER: [PC] = [.pid, .user, .pri, .name, .cpu, .pmem, .mem, .thr, .s, .time, .spark]
private struct PCol { let lab: String; let w: Double; let al: Character; let def: Int; let ex: Bool }
private let PCOL: [PCol] = [
    PCol(lab: "PID", w: 5, al: "r", def: 1, ex: false),
    PCol(lab: "USER", w: 10, al: "l", def: 1, ex: true),
    PCol(lab: "PRI", w: 3, al: "r", def: -1, ex: true),
    PCol(lab: "NAME", w: 0, al: "l", def: 1, ex: false),
    PCol(lab: "CPU%", w: 5, al: "r", def: -1, ex: false),
    PCol(lab: "MEM%", w: 4, al: "r", def: -1, ex: true),
    PCol(lab: "MEM", w: 5, al: "r", def: -1, ex: false),
    PCol(lab: "THR", w: 3, al: "r", def: -1, ex: false),
    PCol(lab: "S", w: 1, al: "c", def: 1, ex: false),
    PCol(lab: "TIME", w: 7, al: "r", def: -1, ex: false),
    PCol(lab: "HIST", w: 0, al: "l", def: -1, ex: false),
]
private let GHOST_T = 1.7, FLASH_T = 2.2

/// believable command lines for the expanded table (stable per pid)
private let ARGS: [String: [String]] = [
    "kernel_task": [""], "launchd": [""], "WindowServer": ["-daemon"], "claude": ["--agent read --paper P{p}", "--agent build --method M{m}", "--agent review --scene {s}", "code --resume lab"],
    "node": ["scripts/render-figs.mjs", "server.js --port 8080", "node_modules/.bin/vite build", "workers/extract.js --queue papers"],
    "python3": ["-m pytest tests/ -n 8 -q", "train.py --cfg neural_projection/v3", "solve.py --grid 256 --cfl 0.5", "extract.py --paper P{p} --pages all", "validate.py --scene {s} --tol 2.5e-3", "-m ipykernel_launcher -f kernel-{p}.json"],
    "pytest": ["-x tests/test_mass_conservation.py", "-k stability --maxfail 3"], "pytest-worker": ["gw{n} --dist loadscope"], "ipykernel": ["-f ~/.local/share/jupyter/kernel-{p}.json"],
    "cargo": ["build --release -j 10", "test --workspace"], "rustc": ["--crate-name solver --edition 2021 -C opt-level=3", "--crate-name mac_grid src/lib.rs"],
    "clang": ["-O2 -c kernels/advect.c", "-O3 -march=native -c poisson.c"], "cc1plus": ["-O3 -std=c++20 solver.cpp"], "ld64": ["-o build/solver -dead_strip", "-o build/libmac.dylib"],
    "ffmpeg": ["-i frames/%04d.png -c:v libx264 diff_{s}.mp4", "-r 60 -i field_%05d.exr -pix_fmt yuv420p out.mp4"], "git": ["fetch --all --prune", "diff --stat HEAD~1", "gc --auto"], "rg": ["-n \"solve_poisson\" src/", "--files-with-matches \"cfl\""],
    "Chrome Helper (GPU)": ["--type=gpu-process"], "Chrome Helper (Renderer)": ["--type=renderer --lang=en-US"], "mds_stores": [""], "mdworker_shared": ["-s mdworker -c MDSImporterWorker"],
    "postgres": ["-D /usr/local/var/postgres"], "redis-server": ["*:6379"], "uvicorn": ["api:app --port 8000 --workers 4"], "nginx": ["-g \"daemon off;\""], "docker-vmm": ["--vm lab-0 --cpus 6"], "containerd": ["--config /etc/containerd/config.toml"],
    "coreaudiod": [""], "bluetoothd": [""], "syslogd": [""], "cfprefsd": ["agent"], "trustd": [""], "nsurlsessiond": [""], "tensorboard": ["--logdir runs/ --port 6006"], "jupyter-lab": ["--no-browser --port 8888"], "ollama": ["serve"], "sshd": ["-D"], "zsh": ["-l"], "tmux": ["new -s lab"],
    "nvcc": ["-arch=sm_90 -O3 kernels/advect.cu", "-arch=sm_90 --use_fast_math poisson.cu"], "make": ["-j10 all", "-C build test"], "esbuild": ["src/index.ts --bundle --minify"], "tsc": ["-p tsconfig.json --noEmit"],
]
/// command line + paper index per pid (a pid's name never changes): built once, not on every refresh
private var ARGC: [Int: (args: String, paper: Int)] = [:]
private func procArgsInfo(_ p: Proc) -> (args: String, paper: Int) {
    if let c = ARGC[p.pid] { return c }
    var a = ""
    if let s = p.args { a = s }
    else if let list = ARGS[p.name] {
        a = list[p.pid % list.count]
        func rep(_ k: String, _ v: String) { if let r = a.range(of: k) { a.replaceSubrange(r, with: v) } }
        rep("{p}", PL.pad((p.pid % 64) + 1)); rep("{m}", PL.pad((p.pid % 11) + 1)); rep("{s}", PL.pad((p.pid % 28) + 1)); rep("{n}", String(p.pid % 16))
    }
    // paper index a process works on (from its command line, /--paper P(\d+)/), else -1
    var paper = -1
    if let r = a.range(of: "--paper P") {
        let digits = a[r.upperBound...].prefix { $0.isNumber }
        if let n = Int(digits) { paper = n - 1 }
    }
    if ARGC.count > 512 { ARGC.removeAll() }
    ARGC[p.pid] = (a, paper)
    return (a, paper)
}
private func procArgs(_ p: Proc) -> String { procArgsInfo(p).args }
private func procPaper(_ p: Proc) -> Int { procArgsInfo(p).paper }

/// one table row (the web's .sx-row element + its cached state)
private final class PRow {
    var pid = -1
    var p: Proc? = nil
    var y = 0.0, ty = 0.0, a = 0.0, ta = 1.0
    var rank = 0
    var leaving = false, fresh = false
    var seen = 0
    var ver = -1
    // class list (rowClass): lvl 2 hi · 1 md · 0 lo
    var lvl = 0
    var top = false, run = false, ov = false, gh = false, sp = false, sel = false, pp = false
    // cell texts (PC order; .name = the .nm span) and their widths at the current font
    var tx = [String](repeating: "", count: 11)
    var tw = [Double](repeating: 0, count: 11)
    var args = "", argsW = 0.0
    // text-overflow: ellipsis results for USER / COMMAND
    var fitDirty = true
    var userFit = "", nmFit = "", arFit = "", nameEll = false
    // CPU bar: CSS transition of transform scaleX (.85s cubic-bezier(.25,.6,.3,1)); a row shown from display:none snaps
    var barV = -1.0, b0 = 0.0, b1 = 0.0, bT = -10.0, barSnap = true
    // per-frame style (procsRow): opacity + inline background tint
    var op = 0.0
    var bg: Color? = nil
    func bar(_ t: Double) -> Double { let u = (t - bT) / 0.85; return u >= 1 ? b1 : b0 + (b1 - b0) * cubicBezier(0.25, 0.6, 0.3, 1, u) }
}

final class ProcsPanel: Panel {
    var fps: Double { 30 }
    private var api: PanelAPI!
    private var cv: Canvas!
    private var ctx: Ctx { cv.ctx }

    private var rows: [Int: PRow] = [:]
    private var all: [PRow] = []                         // every row element, in DOM (creation) order
    private var pool: [PRow] = []
    private var ghosts: [Int: (p: Proc, t0: Double)] = [:]
    private var flash: [Int: Double] = [:]
    private var t0: [Int: Double] = [:]
    private var list: [Proc] = []
    private var sortKey = PC.cpu, sortDir = -1
    private var sel = -1, paperSel = -1, ownPaper = -1, cap = 1, rowH = 11.0, tick = -1, sortTick = -99, topPid = -1
    private var needLayout = true, dirtySort = true, snap = true, last = 0.0, ver = 0
    private var colSet = [Bool](repeating: false, count: 11)
    private var sparkW = 0.0
    private var ky = 0.0, ka = 0.0, ft = 0.0, refresh = false, compact = false
    private var stamp = 0
    // layout (procsLayout)
    private var colX = [Double](repeating: 0, count: 11), colW = [Double](repeating: 0, count: 11)
    private var fs = 8.5, hfs = 7.5, hdH = 13.0, rowsTop = 15.0, ellW = 5.1
    // header spans: label + sort arrow, colour transition (color .15s)
    private var hdLab = [String](repeating: "", count: 11), hdArr = [String](repeating: "", count: 11)
    private var hdLabW = [Double](repeating: 0, count: 11), hdArrW = [Double](repeating: 0, count: 11)
    private var hdFrom = [Color](repeating: PL.C.dim, count: 11), hdTo = [Color](repeating: PL.C.dim, count: 11), hdT = [Double](repeating: -10, count: 11)
    // pointer (body-local CSS px)
    private var mx = -1.0, my = -1.0
    private var pts: [Double] = []
    private var ghostScratch: [Int] = []
    private let barBase = Color(1, 1, 1, 0.075), barSp = Color(r255: 169, g255: 219, b255: 192, a: 0.16), barGh = Color(r255: 233, g255: 165, b255: 176, a: 0.13)
    private let selBg = Color(1, 1, 1, 0.075), hovBg = Color(1, 1, 1, 0.04), ppBar = Color(r255: 232, g255: 232, b255: 232, a: 0.5)
    private let strike = Color(r255: 233, g255: 165, b255: 176, a: 0.55)

    // ------------------------------------------------------------ init
    func setup(_ api: PanelAPI) {
        self.api = api
        cv = api.canvas()
        XH.install()
        PL.bus.on(.select) { [weak self] e in
            guard let s = self else { return }
            s.paperSel = e.paper >= 0 ? e.paper : -1
            for R in s.all where R.pid >= 0 { s.rowClass(R) }
            s.procsText()
        }
        PL.bus.on(.proc) { [weak self] d in
            guard let s = self, let proc = d.proc else { return }
            let t = now()
            if d.procKind == "spawn" { s.flash[proc.pid] = t; s.t0[proc.pid] = proc.time }
            else if d.procKind == "exit" {
                s.ghosts[proc.pid] = (proc, t)
                s.flash[proc.pid] = nil
                if let R = s.rows[proc.pid] { s.rowClass(R); s.setText(R, .s, "Z") } // exits show immediately, in place
            }
            // a hidden panel gets no frame(): bound the event-fed maps here too (frame() normally sweeps
            // ghosts after GHOST_T with a fade; this only catches the ones nobody drew)
            for (pid, g) in s.ghosts where t - g.t0 > GHOST_T + 2 { s.ghosts[pid] = nil; s.t0[pid] = nil }
            if s.flash.count > 64 { for (pid, f) in s.flash where t - f > FLASH_T { s.flash[pid] = nil } }
            if s.t0.count > 96 {
                var live = Set<Int>(); for p in PL.sim.procs { live.insert(p.pid) }
                for pid in s.t0.keys where !live.contains(pid) && s.ghosts[pid] == nil { s.t0[pid] = nil }
            }
        }
        procsHeader()
        procsText()   // the footer exists from the first layout (the web fills it on the first refresh)
    }

    // ------------------------------------------------------------ header
    private func procsHeader() {
        let ex = api.expanded
        for k in PORDER {
            let on = k == sortKey
            var lab = PCOL[k.rawValue].lab
            if k == .spark { lab = ex ? (sparkW >= 140 ? "CPU HISTORY · 7.5 s" : "CPU · 7.5 s") : "HIST" }
            if k == .name && ex { lab = "COMMAND" }
            let i = k.rawValue
            hdLab[i] = lab; hdArr[i] = on ? (sortDir < 0 ? "↓" : "↑") : ""
            hdLabW[i] = ctx.textWidth(lab, PL.font(hfs, 400), hfs * 0.07); hdArrW[i] = hdArr[i].isEmpty ? 0 : ctx.textWidth(hdArr[i], PL.font(hfs, 400), hfs * 0.07)
        }
    }
    /// .sx-hd>span colour: on = fg, :hover = fg2, else dim (transition: color .15s)
    private func hdColor(_ i: Int, _ hov: Bool, _ t: Double) -> Color {
        let want = PORDER[i] == sortKey ? PL.C.fg : hov ? PL.C.fg2 : PL.C.dim
        if want != hdTo[i] { hdFrom[i] = mix(hdFrom[i], hdTo[i], cubicBezier(0.25, 0.1, 0.25, 1, (t - hdT[i]) / 0.15)); hdTo[i] = want; hdT[i] = t }
        let u = (t - hdT[i]) / 0.15
        return u >= 1 ? hdTo[i] : mix(hdFrom[i], hdTo[i], cubicBezier(0.25, 0.1, 0.25, 1, u))
    }

    // ------------------------------------------------------------ layout
    private func procsLayout() {
        let ex = api.expanded
        rowH = ex ? 17 : 11
        fs = ex ? 11 : 8.5; hfs = ex ? 9.5 : 7.5
        hdH = ex ? 22 : 13
        rowsTop = hdH + (ex ? 4 : 2)                     // .sx-hd height + margin-bottom
        ellW = ctx.textWidth("…", PL.font(fs, 400))
        let W = cv.w
        let cw = fs * 0.6                                // .sx-meas '0000000000' / 10
        let gap = ex ? 14.0 : 4.0
        var cols = PORDER.filter { ex || !PCOL[$0.rawValue].ex }
        let spW = ex ? jsRound(clamp(W * 0.17, 90, 240)) : jsRound(clamp(W * 0.105, 22, 44))
        let nameMin = (ex ? 20 : 9) * cw
        func wOf(_ k: PC) -> Double { k == .spark ? spW : k == .name ? nameMin : (PCOL[k.rawValue].w * cw + 0.5).rounded(.up) }
        func need() -> Double { cols.reduce(0) { $0 + wOf($1) } + gap * Double(cols.count - 1) }
        for k in [PC.time, .thr, .spark, .s, .pid, .mem] { if need() <= W { break }; cols.removeAll { $0 == k } }
        for i in 0..<11 { colSet[i] = false }
        for k in cols { colSet[k.rawValue] = true }
        sparkW = colSet[PC.spark.rawValue] ? spW : 0
        // grid-template-columns: fixed px, the name column minmax(0, 1fr)
        var fixed = 0.0
        for k in cols where k != .name { fixed += wOf(k) }
        let nameW = max(0, W - fixed - gap * Double(cols.count - 1))
        var x = 0.0
        for k in cols { let w = k == .name ? nameW : wOf(k); colX[k.rawValue] = x; colW[k.rawValue] = w; x += w + gap }
        let H = cv.h - rowsTop
        cap = max(1, Int(((H + 1) / rowH).rounded(.down)))
        ver += 1
        for R in all where R.pid >= 0 { rowCols(R) }
        procsHeader()
        needLayout = false
        dirtySort = true
        snap = true
    }

    // ------------------------------------------------------------ rows
    private func rowCols(_ R: PRow) {
        if R.ver == ver { return }
        R.ver = ver
        let f = PL.font(fs, 400)
        for i in 0..<11 { R.tw[i] = ctx.textWidth(R.tx[i], f) }
        R.argsW = ctx.textWidth(R.args, f)
        R.fitDirty = true
    }
    private func rowAlloc(_ pid: Int) -> PRow {
        let R = pool.popLast() ?? { let r = PRow(); all.append(r); return r }()
        R.pid = pid
        R.lvl = -1; R.op = 0; R.bg = nil; R.barV = -1; R.barSnap = true
        for i in 0..<11 { R.tx[i] = "" }
        R.args = ""; R.ver = -1
        rowCols(R)
        return R
    }
    private func rowFree(_ R: PRow) {
        rows[R.pid] = nil
        R.pid = -1; R.p = nil
        pool.append(R)
    }
    @inline(__always) private func setText(_ R: PRow, _ k: PC, _ s: String) {
        let i = k.rawValue
        if R.tx[i] == s { return }
        R.tx[i] = s
        R.tw[i] = ctx.textWidth(s, PL.font(fs, 400))
        if k == .user || k == .name { R.fitDirty = true }
    }

    private func procsSort() {
        let sim = PL.sim!
        let dir = sortDir
        // keys first (a string key is lower-cased once, not per comparison)
        var keyed: [(p: Proc, d: Double, s: String)] = []
        keyed.reserveCapacity(sim.procs.count)
        for p in sim.procs {
            switch sortKey {
            case .pid: keyed.append((p, Double(p.pid), ""))
            case .user: keyed.append((p, 0, p.user))
            case .pri: keyed.append((p, Double(p.prio), ""))
            case .name: keyed.append((p, 0, p.name.lowercased()))
            case .cpu, .spark: keyed.append((p, p.cpu, ""))
            case .pmem, .mem: keyed.append((p, p.mem, ""))
            case .thr: keyed.append((p, Double(p.thr), ""))
            case .s: keyed.append((p, 0, p.state))
            case .time: keyed.append((p, cpuTime(p), ""))
            }
        }
        let str = sortKey == .user || sortKey == .name || sortKey == .s
        keyed.sort { a, b in
            // strict order, like top: values and ranks refresh together once per second
            if str { if a.s < b.s { return dir > 0 }; if a.s > b.s { return dir < 0 } }
            else { if a.d < b.d { return dir > 0 }; if a.d > b.d { return dir < 0 } }
            return a.p.pid < b.p.pid
        }
        var l = keyed.map { $0.p }
        // exiting processes keep their on-screen slot while they fade out
        var gh: [(p: Proc, i: Int)] = []
        for g in ghosts.values { gh.append((g.p, list.firstIndex { $0 === g.p } ?? -1)) }
        gh.sort { $0.i < $1.i }
        for g in gh { l.insert(g.p, at: g.i < 0 ? l.count : min(g.i, l.count)) }
        list = l
        procsAssign()
    }
    /// bind the first `cap` entries of list to rows (rows glide to their rank)
    private func procsAssign() {
        let sim = PL.sim!
        var top: Proc? = nil
        for p in sim.procs where top == nil || p.cpu > top!.cpu { top = p }
        topPid = top?.pid ?? -1
        let n = min(cap, list.count)
        stamp += 1
        for r in 0..<n {
            let p = list[r]
            var R: PRow
            if let e = rows[p.pid] { R = e }
            else { R = rowAlloc(p.pid); R.y = Double(r) * rowH; R.a = 0; R.fresh = true; rows[p.pid] = R }
            R.seen = stamp
            // rows re-rank instantly (no crossing glides) and pulse back in so the change still reads
            if !R.fresh && R.ty != Double(r) * rowH && !snap {
                let d = abs(r - R.rank) // the further a row jumps, the stronger it re-pulses (climbers read most)
                R.y = Double(r) * rowH
                R.a = min(R.a, d <= 1 ? 0.78 : d <= 3 ? (r < R.rank ? 0.5 : 0.62) : r < R.rank ? 0.25 : 0.45)
            }
            R.p = p; R.rank = r; R.ty = Double(r) * rowH; R.ta = 1; R.leaving = false
        }
        for R in all where R.pid >= 0 && R.seen != stamp {
            if snap || R.a < 0.05 || ghosts[R.pid] == nil { rowFree(R) } else { R.leaving = true; R.ta = 0 }
        }
        if sel >= 0 && !sim.procs.contains(where: { $0.pid == sel }) && ghosts[sel] == nil { sel = -1; PSEL.pid = -1 }
    }

    private func rowClass(_ R: PRow) {
        guard let p = R.p else { return }
        let ghost = ghosts[R.pid] != nil
        R.lvl = p.cpu >= 50 ? 2 : p.cpu >= 6 ? 1 : 0
        R.top = R.pid == topPid && !ghost
        R.run = p.state == "R"
        R.ov = p.cpu > 100
        R.gh = ghost
        R.sp = !ghost && flash[R.pid] != nil
        R.sel = R.pid == sel
        R.pp = !R.sel && paperSel >= 0 && !ghost && procPaper(p) == paperSel
    }

    /// short-lived (spawned) processes report CPU time accumulated since they spawned
    private func cpuTime(_ p: Proc) -> Double {
        if p.ttl == 0 { return p.time }
        if t0[p.pid] == nil { t0[p.pid] = p.time - min(p.time, (p.cpu / 100) * 0.6) }
        return max(0, p.time - t0[p.pid]!)
    }
    private func fillRow(_ R: PRow) {
        guard let p = R.p else { return }
        let ghost = ghosts[R.pid] != nil, ex = api.expanded
        setText(R, .pid, String(p.pid))
        if colSet[PC.user.rawValue] { setText(R, .user, p.user) }
        if colSet[PC.pri.rawValue] { setText(R, .pri, String(p.prio)) }
        setText(R, .name, p.name)
        let a = ex ? " " + procArgs(p) : ""
        if a != R.args { R.args = a; R.argsW = ctx.textWidth(a, PL.font(fs, 400)); R.fitDirty = true }
        setText(R, .cpu, fmtCpu(p.cpu))
        if colSet[PC.pmem.rawValue] { setText(R, .pmem, PL.toFixed((p.mem / (PL.sim.mem.total * 1024)) * 100, 1)) }
        setText(R, .mem, fmtMem(p.mem))
        setText(R, .thr, String(p.thr))
        setText(R, .s, ghost ? "Z" : p.state)
        setText(R, .time, fmtTime(cpuTime(p), ex))
        let bv = jsRound(min(1, p.cpu / 100) * 200) / 200
        if bv != R.barV {
            R.barV = bv
            if R.barSnap { R.b0 = bv; R.b1 = bv; R.bT = -10 }
            else { R.b0 = R.bar(ft); R.b1 = bv; R.bT = ft }
        }
        R.barSnap = false
        rowClass(R)
    }

    private func procsText() {
        let sim = PL.sim!
        let L = updLoad()
        var cpu = 0.0, mem = 0.0, thr = 0.0, run = 0
        for p in sim.procs { cpu += p.cpu; mem += p.mem; thr += Double(p.thr); if p.state == "R" { run += 1 } }
        let laS = PL.toFixed(L[0], 2) + " " + PL.toFixed(L[1], 2) + " " + PL.toFixed(L[2], 2)
        let np = String(sim.procs.count)
        var m0 = Rich(); m0.v(np); m0.t(" procs"); m0.sep(); m0.t("load "); m0.v(laS)
        var m1 = Rich(); m1.v(np); m1.sep(); m1.t("load "); m1.v(laS)
        var m2 = Rich(); m2.t("load "); m2.v(laS)
        var m3 = Rich(); m3.v(laS)
        var m4 = Rich(); m4.t("load "); m4.v(PL.toFixed(L[0], 2))
        fitMeta(api, [m0, m1, m2, m3, m4])
        var sp: Proc? = nil
        if sel >= 0 { sp = sim.procs.first { $0.pid == sel } ?? ghosts[sel]?.p }
        if let sp = sp {
            let ghost = ghosts[sp.pid] != nil
            let spp = procPaper(sp)
            var id = Rich(); id.v("▸ \(sp.pid)", "b"); id.t(" "); id.v(sp.name, ghost ? "p" : " ")
            if spp >= 0 { id.t(" "); id.k("→"); id.t(" "); id.v("P" + PL.pad(spp + 1), "b") }
            var f0 = id; f0.sep(); f0.k("user"); f0.t(" "); f0.v(sp.user); f0.sep(); f0.k("pri"); f0.t(" "); f0.v(String(sp.prio)); f0.sep(); f0.k("cpu"); f0.t(" "); f0.v(fmtCpu(sp.cpu) + "%")
            f0.sep(); f0.k("res"); f0.t(" "); f0.v(fmtMem(sp.mem)); f0.sep(); f0.k("thr"); f0.t(" "); f0.v(String(sp.thr)); f0.sep(); f0.k("time"); f0.t(" "); f0.v(fmtTime(cpuTime(sp), true))
            var f1 = id; f1.sep(); f1.v(sp.user); f1.sep(); f1.k("cpu"); f1.t(" "); f1.v(fmtCpu(sp.cpu) + "%"); f1.sep(); f1.k("res"); f1.t(" "); f1.v(fmtMem(sp.mem)); f1.sep(); f1.k("thr"); f1.t(" "); f1.v(String(sp.thr))
            var f2 = id; f2.sep(); f2.v(fmtCpu(sp.cpu) + "%"); f2.sep(); f2.v(fmtMem(sp.mem))
            fitFoot(api, [f0, f1, f2, id])
        } else {
            // Σ cpu is shown against the machine's capacity (cores x 100 %, like top), so it reads next to CPU / CORE LOAD
            let capP = max(1, sim.cores.count) * 100
            var sc = Rich(); sc.v(PL.toFixed(cpu, 0) + "%"); sc.k(" / \(capP)%")
            let gb = PL.toFixed(mem / 1024, 1) + " GB"
            var f0 = Rich(); f0.k("Σ cpu"); f0.t(" "); f0.add(sc); f0.sep(); f0.k("res"); f0.t(" "); f0.v(gb); f0.sep(); f0.k("thr"); f0.t(" "); f0.v(grp(thr)); f0.sep(); f0.k("run"); f0.t(" "); f0.v(String(run)); f0.sep(); f0.k("procs"); f0.t(" "); f0.v(String(sim.procs.count))
            var f1 = Rich(); f1.k("Σ cpu"); f1.t(" "); f1.add(sc); f1.sep(); f1.k("res"); f1.t(" "); f1.v(gb); f1.sep(); f1.k("thr"); f1.t(" "); f1.v(grp(thr)); f1.sep(); f1.k("run"); f1.t(" "); f1.v(String(run))
            var f2 = Rich(); f2.k("Σ cpu"); f2.t(" "); f2.add(sc); f2.sep(); f2.k("res"); f2.t(" "); f2.v(gb); f2.sep(); f2.k("run"); f2.t(" "); f2.v(String(run))
            var f3 = Rich(); f3.k("Σ"); f3.t(" "); f3.add(sc); f3.sep(); f3.v(gb); f3.sep(); f3.k("run"); f3.t(" "); f3.v(String(run))
            var f4 = Rich(); f4.k("Σ"); f4.t(" "); f4.v(PL.toFixed(cpu, 0) + "%"); f4.sep(); f4.v(gb)
            fitFoot(api, [f0, f1, f2, f3, f4])
        }
    }

    // ------------------------------------------------------------ frame
    func frame(_ dt: Double, _ tt: Double, _ api: PanelAPI) {
        let sim = PL.sim!
        let t = now()
        let rdt = min(0.1, max(0, t - (last != 0 ? last : t)))
        last = t
        if cv.dirty { cv.dirty = false; needLayout = true }  // ResizeObserver(body)
        if needLayout { procsLayout() }
        var tickNew = false
        if sim.tick != tick { tick = sim.tick; tickNew = true; updLoad() }
        ft = t; compact = false
        if !ghosts.isEmpty {
            // a ghost (exited process) whose fade is over leaves the table
            ghostScratch.removeAll(keepingCapacity: true)
            for (pid, g) in ghosts where ft - g.t0 > GHOST_T { ghostScratch.append(pid) }
            for pid in ghostScratch {
                ghosts[pid] = nil; t0[pid] = nil; compact = true
                if let R = rows[pid] { R.a = 0; R.ta = 0; R.leaving = true }
            }
        }
        if compact && !dirtySort { list = list.filter { p in ghosts[p.pid] != nil || sim.procs.contains { $0 === p } }; procsAssign() }
        var refresh = false
        // top-style refresh: order + values update together once per second (4 sim ticks)
        if dirtySort || (tickNew && sim.tick - sortTick >= 4) { procsSort(); sortTick = sim.tick; dirtySort = false; refresh = true }
        ky = 1 - exp(-rdt * 22); ka = 1 - exp(-rdt * 9); self.refresh = refresh
        for R in all where R.pid >= 0 { procsRow(R) }
        snap = false
        if refresh { procsText() }
        draw()
    }
    /// one row's glide / fade / tint
    private func procsRow(_ R: PRow) {
        let t = ft
        if snap { R.y = R.ty; R.a = R.ta }
        else {
            R.y += (R.ty - R.y) * ky; if abs(R.ty - R.y) < 0.06 { R.y = R.ty }
            R.a += (R.ta - R.a) * ka; if abs(R.ta - R.a) < 0.01 { R.a = R.ta }
        }
        if R.leaving && R.a <= 0.01 { rowFree(R); return }
        if (refresh || R.fresh) && !R.leaving { R.fresh = false; fillRow(R) }
        var op = R.a
        var bg: Color? = nil
        if let g = ghosts[R.pid] {
            let u = clamp((t - g.t0) / GHOST_T)
            op *= 1 - smooth(0.35, 1, u)
            bg = rgbStr(PL.C.pink, 0.14 * (1 - u))
        } else if let f = flash[R.pid] {
            let u = (t - f) / FLASH_T
            if u >= 1 { flash[R.pid] = nil; rowClass(R) }
            else { bg = rgbStr(PL.C.green, 0.22 * pow(1 - u, 1.6)) }
        }
        R.op = jsRound(op * 1000) / 1000                // opacity written at 1/1000, transform at 1/100 px (web)
        R.bg = bg
    }

    // ------------------------------------------------------------ drawing
    /// one cell: aligned when it fits, else start-aligned and clipped (overflow: hidden)
    @inline(__always) private func cellText(_ s: String, _ w: Double, _ x: Double, _ cw: Double, _ al: Character, _ y: Double, _ top: Double) {
        if s.isEmpty { return }
        if w <= cw + 0.01 {
            ctx.fillText(s, al == "r" ? x + cw - w : al == "c" ? x + (cw - w) / 2 : x, y)
        } else {
            ctx.save(); ctx.beginPath(); ctx.rect(x, top, cw, rowH); ctx.clip()
            ctx.fillText(s, x, y)
            ctx.restore()
        }
    }
    /// text-overflow: ellipsis (as many characters as fit before the "…")
    private func ellipsis(_ s: String, _ maxW: Double) -> (String, Double) {
        let f = PL.font(fs, 400)
        var out = "", w = 0.0
        for ch in s {
            let cw = ctx.textWidth(String(ch), f)
            if w + cw > maxW { break }
            out.append(ch); w += cw
        }
        return (out, w)
    }
    private func fitRow(_ R: PRow) {
        R.fitDirty = false
        let uw = colW[PC.user.rawValue]
        R.userFit = R.tw[PC.user.rawValue] <= uw + 0.01 ? R.tx[PC.user.rawValue] : ellipsis(R.tx[PC.user.rawValue], uw - ellW).0 + "…"
        let nw = colW[PC.name.rawValue]
        let nmW = R.tw[PC.name.rawValue]
        if nmW + R.argsW <= nw + 0.01 { R.nmFit = R.tx[PC.name.rawValue]; R.arFit = R.args; R.nameEll = false; return }
        R.nameEll = true
        let avail = nw - ellW
        if nmW > avail { R.nmFit = ellipsis(R.tx[PC.name.rawValue], avail).0; R.arFit = "" }
        else { R.nmFit = R.tx[PC.name.rawValue]; R.arFit = ellipsis(R.args, avail - nmW).0 }
    }

    private func hoverRow() -> PRow? {
        if mx < 0 || my < rowsTop || my >= cv.h { return nil }
        var hit: PRow? = nil
        for R in all where R.pid >= 0 && my >= rowsTop + R.y && my < rowsTop + R.y + rowH { hit = R }   // topmost (last in DOM order)
        return hit
    }

    private func draw() {
        let W = cv.w, H = cv.h, ex = api.expanded, C = PL.C
        let t = ft
        ctx.clearRect(0, 0, W, H)
        ctx.textAlign = .left
        ctx.textBaseline = .alphabetic
        // ---- header (.sx-hd): 7.5px / .07em, dim; on = fg (+ arrow in fg2); border-bottom 1px var(--line)
        ctx.font = PL.font(hfs, 400)
        ctx.letterSpacing = hfs * 0.07
        let hb = lineBase(hdH - 1, hfs) - ((hdH - 1) - (ex ? 21 : 12)) / 2   // line-height 12 / 21 centred in the content box
        let hovHd = my >= 0 && my < hdH ? mx : -1
        for k in PORDER where colSet[k.rawValue] {
            let i = k.rawValue
            let x = colX[i], w = colW[i]
            let col = hdColor(i, hovHd >= x && hovHd < x + w, t)
            let tw = hdLabW[i] + hdArrW[i]
            let al = PCOL[i].al
            let x0 = tw <= w + 0.01 ? (al == "r" ? x + w - tw : al == "c" ? x + (w - tw) / 2 : x) : x
            let clip = tw > w + 0.01
            if clip { ctx.save(); ctx.beginPath(); ctx.rect(x, 0, w, hdH); ctx.clip() }
            ctx.fillStyle = col; ctx.fillText(hdLab[i], x0, hb)
            if !hdArr[i].isEmpty { ctx.fillStyle = C.fg2; ctx.fillText(hdArr[i], x0 + hdLabW[i], hb) }
            if clip { ctx.restore() }
        }
        ctx.letterSpacing = 0
        ctx.fillStyle = C.line
        ctx.fillRect(0, hdH - 1, W, 1)
        // ---- rows (.sx-rows: overflow hidden)
        ctx.save()
        ctx.beginPath(); ctx.rect(0, rowsTop, W, max(0, H - rowsTop)); ctx.clip()
        let hov = hoverRow()
        let rb = lineBase(rowH, fs)
        let f400 = PL.font(fs, 400), f700 = PL.font(fs, 700)
        let barIn = ex ? 3.0 : 2.0
        for R in all where R.pid >= 0 {
            guard let p = R.p else { continue }
            let y0 = rowsTop + jsRound(R.y * 100) / 100
            if y0 >= H || y0 + rowH <= rowsTop || R.op <= 0.0005 { continue }
            if R.ver != ver { rowCols(R) }
            if R.fitDirty { fitRow(R) }
            ctx.globalAlpha = R.op
            // background: inline tint > .sel > :hover; inset box-shadow bars on top
            if let bg = R.bg { ctx.fillStyle = bg; ctx.fillRect(0, y0, W, rowH) }
            else if R.sel { ctx.fillStyle = selBg; ctx.fillRect(0, y0, W, rowH) }
            else if R === hov { ctx.fillStyle = hovBg; ctx.fillRect(0, y0, W, rowH) }
            if R.sel { ctx.fillStyle = SX.e8; ctx.fillRect(0, y0, 1, rowH) }
            else if R.pp { ctx.fillStyle = ppBar; ctx.fillRect(0, y0, 2, rowH) }
            let by = y0 + rb
            ctx.font = f400
            // PID
            if colSet[0] { ctx.fillStyle = R.gh ? C.pink : R.sp ? C.green : C.faint; cellText(R.tx[0], R.tw[0], colX[0], colW[0], "r", by, y0) }
            // USER (ellipsis)
            if colSet[1] { ctx.fillStyle = R.gh ? C.pink : C.dim; cellText(R.userFit, 0, colX[1], colW[1], "l", by, y0) }
            // PRI
            if colSet[2] { ctx.fillStyle = R.gh ? C.pink : C.faint; cellText(R.tx[2], R.tw[2], colX[2], colW[2], "r", by, y0) }
            // NAME / COMMAND: .nm + .ar, ellipsis in the cell colour; ghosts are struck through
            if colSet[3] {
                let x = colX[3]
                let cellC = R.gh ? C.pink : R.sp ? C.green : R.top ? SX.f4 : R.lvl == 2 ? C.fg : R.lvl == 0 ? C.dim : C.fg2
                let nmC = R.pp ? SX.f4 : cellC
                ctx.font = R.top ? f700 : f400
                ctx.fillStyle = nmC; ctx.fillText(R.nmFit, x, by)
                var xe = x + ctx.textWidth(R.nmFit, f400)
                if !R.arFit.isEmpty { ctx.font = f400; ctx.fillStyle = R.lvl == 2 || R.top ? C.dim : C.faint; ctx.fillText(R.arFit, xe, by); xe += ctx.textWidth(R.arFit, f400) }
                if R.nameEll { ctx.font = R.top ? f700 : f400; ctx.fillStyle = cellC; ctx.fillText("…", xe, by); xe += ellW }
                if R.gh { ctx.fillStyle = strike; ctx.fillRect(x, by - 0.32 * fs, min(xe, x + colW[3]) - x, 1) }
                ctx.font = f400
            }
            // CPU%: bar (i) under the value (b)
            if colSet[4] {
                let x = colX[4], w = colW[4]
                let bv = R.bar(t)
                if bv > 0 { ctx.fillStyle = R.gh ? barGh : R.sp ? barSp : R.ov ? SX.w15 : barBase; ctx.fillRect(x, y0 + barIn, w * bv, rowH - 2 * barIn) }
                ctx.fillStyle = R.gh ? C.pink : R.sp ? C.green : R.top ? SX.f4 : R.lvl == 2 ? C.fg : C.fg2
                if R.top { ctx.font = f700 }
                cellText(R.tx[4], R.tw[4], x, w, "r", by, y0)
                ctx.font = f400
            }
            let rowC = R.gh ? C.pink : C.dim
            ctx.fillStyle = rowC
            if colSet[5] { cellText(R.tx[5], R.tw[5], colX[5], colW[5], "r", by, y0) }
            if colSet[6] { cellText(R.tx[6], R.tw[6], colX[6], colW[6], "r", by, y0) }
            if colSet[7] { cellText(R.tx[7], R.tw[7], colX[7], colW[7], "r", by, y0) }
            if colSet[8] { ctx.fillStyle = R.gh ? C.pink : R.sp ? C.green : R.run ? C.fg2 : C.faint; cellText(R.tx[8], R.tw[8], colX[8], colW[8], "c", by, y0) }
            if colSet[9] { ctx.fillStyle = rowC; cellText(R.tx[9], R.tw[9], colX[9], colW[9], "r", by, y0) }
            if colSet[10] && sparkW > 0 { rowSpark(R, p, y0) }
            ctx.globalAlpha = 1
        }
        ctx.restore()
    }
    /// HIST cell: the process' CPU history (its own 30-sample ring)
    private func rowSpark(_ R: PRow, _ p: Proc, _ y0: Double) {
        let w = sparkW, h = rowH - (api.expanded ? 5 : 3)
        let x = colX[PC.spark.rawValue], top = y0 + (rowH - h) / 2
        ctx.fillStyle = SX.c1d
        ctx.fillRect(x, top + h - 1, w, 1)
        let s = p.spark, n = min(s.n, s.count)
        if n < 2 { return }
        var mxv = 25.0
        for k in 0..<n { mxv = max(mxv, s.last(k)) }
        let col = R.gh ? PL.C.pink : R.sp ? PL.C.green : R.top ? SX.ed : R.lvl == 2 ? SX.bc : SX.c8a
        seriesPath(&pts, n, { s.last(n - 1 - $0) }, x, top + 1, w - 1, h - 2, 0, mxv * 1.04, Double(s.n), 0)
        strokePts(ctx, pts, n, col, 1, rgbStr(R.gh ? PL.C.pink : R.sp ? PL.C.green : .white, R.gh || R.sp ? 0.16 : R.top ? 0.14 : 0.07), top + h - 1)
        ctx.fillStyle = col
        ctx.fillRect(pts[(n - 1) * 2] - 1, pts[(n - 1) * 2 + 1] - 1, 2, 2)
    }

    // ------------------------------------------------------------ input
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move: mx = e.x; my = e.y
        case .leave: mx = -1; my = -1
        case .click:
            if e.y >= 0 && e.y < hdH {
                // header: sort by the clicked column (again: flip)
                for k in PORDER where colSet[k.rawValue] && e.x >= colX[k.rawValue] && e.x < colX[k.rawValue] + colW[k.rawValue] {
                    let kk = k == .spark ? PC.cpu : k
                    if kk == sortKey { sortDir = -sortDir } else { sortKey = kk; sortDir = PCOL[kk.rawValue].def }
                    procsHeader()
                    dirtySort = true
                    api.invalidate()
                    break
                }
                return
            }
            mx = e.x; my = e.y
            guard let R = hoverRow() else { return }
            let pid = R.pid
            sel = sel == pid ? -1 : pid
            PSEL.pid = sel
            // processes that work on a paper (claude --paper Pnn, extract.py --paper Pnn) select it on the ring
            let pp = R.p != nil && sel == pid ? procPaper(R.p!) : -1
            if pp >= 0 { ownPaper = pp; PL.bus.emit(Ev(.select, paper: pp, source: "procs")) }
            else if ownPaper >= 0 { if paperSel == ownPaper { PL.bus.emit(Ev(.select, paper: -1, source: "procs")) }; ownPaper = -1 }
            for R in all where R.pid >= 0 { rowClass(R) }
            procsText()
            if e.touch { mx = -1; my = -1 }
            api.invalidate()
        default: break
        }
    }

    func expand(_ on: Bool, _ api: PanelAPI) { needLayout = true }
}

// ================================================================ CORES
private let GRID_G: [Double] = [0, 0.25, 0.5, 0.75, 1], GRID_L = ["0%", "25%", "50%", "75%", "100%"]
private var _ago: [Int: String] = [:]
/// '−Ns' / 'now' axis labels, memoised
private func agoLab(_ s: Int) -> String { if let l = _ago[s] { return l }; let l = s != 0 ? "−\(s)s" : "now"; _ago[s] = l; return l }
private var _coreLab: [String] = []
private func coreLab(_ k: String, _ i: Int) -> String {
    if _coreLab.isEmpty { _coreLab = (0..<128).map { ($0 < 64 ? "E" : "P") + String($0 % 64) } }
    return i >= 0 && i < 64 ? _coreLab[(k == "E" ? 0 : 64) + i] : k + String(i)
}

final class CoresPanel: Panel {
    // scrolls with time: redrawn every display frame (cached paths + strings keep frame() cheap), so it
    // moves sub-pixel smoothly next to the stage instead of in 2-frame steps
    var fps: Double { 60 }
    private var api: PanelAPI!
    private var cv: Canvas!
    private var peak: [Double] = []
    private var tick = -1, pushT = 0.0, myI = -1, ext = false, last = 0.0
    private var pal: [Color] = [], segPal: [Color] = [], segN = 0
    // per-frame caches: readout string / width, deck sparkline + expanded aggregate paths, heat signature, cluster labels
    private var pq = Int.min, pf = FontSpec(0, 0), ps = "", pw = 0.0
    private var xs: [Double] = []
    private var aggN = -1, aggL = ""
    private var fqC: [Int] = [], fsC: [String] = []
    private var SK = (tick: -1, m: 0, sw: 0.0, y0: 0.0, y1: 0.0, i: -1, ok: false, lx: 0.0, ly: 0.0)
    private let skFill = Path2D(), skLine = Path2D()
    private var AG = (tick: -1, i: -1, cnt: 0, span: 0.0, x0: 0.0, x1: 0.0, y0: 0.0, y1: 0.0, ok: false)
    private let agFill = Path2D(), agLine = Path2D()
    private var heat: Canvas? = nil
    private var heatOK = false
    private var HS = (tick: -1, ow: 0, oh: 0, n: 0, ex: false, hi: -1)
    private var grp: [(band: Int, fq: Int, ex: Bool, lab: String)] = [(-1, Int.min, false, ""), (-1, Int.min, false, "")]
    private var mx = -1.0, my = -1.0
    private var xh: Double? = nil
    private var hov = -1
    private var pts: [Double] = []
    private let segOff = Color(hex: "#1b1b1b"), hovOut = Color(r255: 236, g255: 236, b255: 236, a: 0.6), hovHeat = Color(r255: 236, g255: 236, b255: 236, a: 0.7)
    private let xhOwn = Color(r255: 244, g255: 244, b255: 244, a: 0.5)

    private func heatPalette() -> [Color] {
        let a = PL.C.amber.rgb * 255
        var out: [Color] = []
        for i in 0..<64 {
            let v = Double(i) / 63
            if v < 0.86 { let g = jsRound(22 + 206 * pow(v / 0.86, 1.2)); out.append(Color(r255: g, g255: g, b255: g)) }
            else { let u = (v - 0.86) / 0.14; out.append(Color(r255: jsRound(lerp(228, Double(a.x), u)), g255: jsRound(lerp(228, Double(a.y), u)), b255: jsRound(lerp(228, Double(a.z), u)))) }
        }
        return out
    }
    private func backfillHist() {
        let sim = PL.sim!
        let S = sim.series.cpu
        for c in sim.cores {
            if c.hist.count > 0 { continue }
            let N = c.hist.n
            if sim.real { continue }   // real data: the heatmap fills from launch
            for k in 0..<N {
                let back = N - 1 - k
                let base = back < S.count ? S.last(back) : (sim.cpu != 0 ? sim.cpu : 0.3)
                var v = base * (c.kind == "E" ? 0.72 : 1.08) + 0.2 * noise1(Double(k) * 0.33, 300 + c.id) + 0.1 * noise1(Double(k) * 1.3, 400 + c.id)
                if noise1(Double(k) * 0.12, 500 + c.id) > 0.5 { v += 0.42 }
                let w = smooth(Double(N - 8), Double(N - 1), Double(k))
                c.hist.push(clamp(lerp(v, c.load, w), 0.02, 1))
            }
        }
    }
    private func pushHist() {
        let sim = PL.sim!
        guard let c0 = sim.cores.first, !ext else { return }
        if myI >= 0 && c0.hist.i != myI { ext = true; return } // sim feeds hist itself now
        for c in sim.cores { c.hist.push(c.load) }
        myI = c0.hist.i
    }

    private func coresText() {
        let sim = PL.sim!
        let cores = sim.cores
        var nE = 0, fE = 0.0, fP = 0.0
        for c in cores { if c.kind == "E" { nE += 1; fE += c.freq } else { fP += c.freq } }
        let nP = cores.count - nE
        let avg = (fE + fP) / Double(max(1, cores.count))
        var pe = Rich(); pe.v(String(nP)); pe.t("P"); if nE > 0 { pe.t(" + "); pe.v(String(nE)); pe.t("E") }
        let ghz = PL.toFixed(avg, 2)
        var m0 = Rich(); m0.v(String(cores.count)); m0.t(" cores"); m0.sep(); m0.add(pe); m0.sep(); m0.v(ghz); m0.t(" GHz")
        var m1 = Rich(); m1.add(pe); m1.sep(); m1.v(ghz); m1.t(" GHz")
        var m2 = Rich(); m2.v(ghz); m2.t(" GHz")
        fitMeta(api, [m0, m1, m2])
        let s = cpuSplit()
        var u = Rich(); u.k("usr"); u.t(" "); u.v(PL.toFixed(s.usr, 1)); u.sep(); u.k("sys"); u.t(" "); u.v(PL.toFixed(s.sys, 1)); u.sep(); u.k("idle"); u.t(" "); u.v(PL.toFixed(s.idle, 1))
        var f0 = u; f0.sep(); f0.k("ctx"); f0.t(" "); f0.v(PL.si(s.ctx, 1) + "/s"); f0.sep(); f0.k("irq"); f0.t(" "); f0.v(PL.si(s.irq, 1) + "/s")
        var f1 = u; f1.sep(); f1.k("ctx"); f1.t(" "); f1.v(PL.si(s.ctx, 1) + "/s")
        fitFoot(api, [f0, f1, u])
    }

    /// E / P cluster bracket under the meters + its label (label strings cached per shown value / width)
    private func clusterBracket(_ ctx: Ctx, _ gi: Int, _ k: String, _ x0: Double, _ x1: Double, _ f: Double, _ brY: Double, _ ex: Bool) {
        let C = PL.C
        ctx.fillStyle = SX.c3a
        ctx.fillRect(x0, brY, x1 - x0, 1)
        ctx.fillRect(x0, brY - 2, 1, 2)
        ctx.fillRect(x1 - 1, brY - 2, 1, 2)
        ctx.font = PL.font(ex ? 9.5 : 7, 500)
        let sp = x1 - x0
        let band = ex ? (sp >= 116 ? 3 : sp >= 64 ? 2 : sp >= 30 ? 1 : 0) : sp > 46 ? 2 : sp > 22 ? 1 : 0
        let fq = band == 1 ? Int(jsRound(f * 10)) : Int(jsRound(f * 100))
        if grp[gi].band != band || grp[gi].fq != fq || grp[gi].ex != ex {
            grp[gi].band = band; grp[gi].fq = fq; grp[gi].ex = ex
            grp[gi].lab = band == 3 ? "\(k)-CLUSTER  \(PL.toFixed(f, 2)) GHz" : band == 2 ? "\(k) \(PL.toFixed(f, 2))GHz" : band == 1 ? "\(k) \(PL.toFixed(f, 1))" : k
        }
        ctx.fillStyle = k == "P" ? C.fg2 : C.dim
        ctx.fillText(grp[gi].lab, x0, brY + (ex ? 13 : 8))
    }

    private func coresDraw() {
        let sim = PL.sim!
        let ctx = cv.ctx, W = cv.w, H = cv.h, dpr = cv.dpr, ex = api.expanded
        @inline(__always) func snap(_ v: Double) -> Double { jsRound(v * dpr) / dpr }
        let C = PL.C
        xh = nil
        ctx.clearRect(0, 0, W, H)
        let cores = sim.cores, n = cores.count
        if n == 0 || W < 40 || H < 30 { return }
        let frac = clamp((sim.t - pushT) / 0.25, 0, 1)
        var nE = 0, fE = 0.0, fP = 0.0
        for c in cores { if c.kind == "E" { nE += 1; fE += c.freq } else { fP += c.freq } }
        let nP = n - nE
        let L = updLoad()

        /* ---------- geometry
           landscape: readout | meters on top, then aggregate history + heatmap.
           portrait (expanded): readout across the top (numbers in a right-hand column), then
           full-width meters, aggregate history and heatmap stacked. mTop = top of the meter band. */
        var topH: Double, LW: Double, heatY: Double, heatH: Double, midY = 0.0, midH = 0.0, mTop = 0.0
        let port = ex && (W < 560 || W < H * 0.8)
        if port {
            LW = W
            mTop = 128
            topH = jsRound(clamp(H * 0.24, 130, 220))
            midY = mTop + topH + 30; midH = jsRound(clamp(H * 0.14, 60, 150))
            heatY = midY + midH + 46; heatH = H - heatY - 18 // room for the time labels + heat title
        } else if ex {
            topH = jsRound(clamp(H * 0.36, 150, 320))
            LW = jsRound(clamp(W * 0.22, 190, 300))
            midY = topH + 34; midH = jsRound(clamp(H * 0.2, 70, 200))
            heatY = midY + midH + 46; heatH = H - heatY - 18
        } else {
            topH = jsRound(clamp(H * 0.53, 30, 150))
            LW = jsRound(clamp(W * 0.27, 60, 104))
            heatY = topH + (H > 120 ? 9 : 6); heatH = H - heatY
        }
        let labH = ex ? 34.0 : 10
        let barBot = mTop + topH - labH
        let LG = ex ? 34.0 : 10
        let grpGap = nE > 0 && nP > 0 ? (ex ? 6.0 : 2) : 0
        let rh = (heatH - grpGap) / Double(n)
        @inline(__always) func rowY(_ i: Int) -> Double { heatY + Double(i) * rh + (cores[i].kind == "P" && nE > 0 ? grpGap : 0) }

        /* ---------- readout */
        ctx.textBaseline = .alphabetic
        ctx.textAlign = .left
        ctx.font = PL.font(ex ? 10 : 7, 500)
        ctx.fillStyle = C.dim
        ctx.fillText(ex ? "TOTAL CPU" : "TOTAL", 0, ex ? 11 : 7)
        let big = ex ? 58 : jsRound(clamp(min(topH * 0.36, LW * 0.27), 12, 30))
        let yBig = (ex ? 16 : 9) + jsRound(big * 0.84)
        let pct = sim.cpu * 100
        let bf = PL.font(big, 700)
        ctx.font = bf
        ctx.fillStyle = SX.f4
        // the readout string and its width change only when the shown digit does
        let pqv = Int(jsRound(pct * 10))
        if pq != pqv || pf != bf { pq = pqv; pf = bf; ps = PL.toFixed(pct, 1); pw = ctx.measureText(ps).width }
        ctx.fillText(ps, 0, yBig)
        ctx.font = PL.font(max(7, jsRound(big * 0.42)), 500)
        ctx.fillStyle = C.dim
        ctx.fillText("%", pw + 2, yBig)
        let S = sim.series.cpu, cnt = min(S.count, S.n)
        if !ex {
            // aggregate sparkline between the readout and the bar baseline (changes per 4 Hz sample: cached path)
            let sy0 = yBig + 5, sy1 = barBot
            if sy1 - sy0 >= 6 {
                let sw = LW - 4, m = min(cnt, max(8, Int(sw.rounded(.down))))
                ctx.fillStyle = SX.c26
                ctx.fillRect(0, sy1, sw, 1)
                if SK.tick != tick || SK.m != m || SK.sw != sw || SK.y0 != sy0 || SK.y1 != sy1 || SK.i != S.i {
                    SK.tick = tick; SK.m = m; SK.sw = sw; SK.y0 = sy0; SK.y1 = sy1; SK.i = S.i
                    skFill.reset(); skLine.reset()
                    SK.ok = seriesPath(&pts, m, { S.last(m - 1 - $0) }, 0, sy0, sw, sy1 - sy0 - 1, 0, 1, sw.rounded(.down), 0)
                    if SK.ok {
                        underPath(skFill, pts, m, sy1)
                        for k in 0..<m { if k == 0 { skLine.moveTo(pts[0], pts[1]) } else { skLine.lineTo(pts[k * 2], pts[k * 2 + 1]) } }
                        SK.lx = pts[(m - 1) * 2]; SK.ly = pts[(m - 1) * 2 + 1]
                    }
                }
                if SK.ok {
                    ctx.fillStyle = SX.w075; ctx.fill(skFill)
                    ctx.strokeStyle = SX.cf; ctx.lineWidth = 1; ctx.lineJoin = .round; ctx.stroke(skLine)
                    ctx.fillStyle = SX.f4; ctx.fillRect(SK.lx - 1, SK.ly - 1, 2, 2)
                }
            }
            ctx.font = PL.font(7, 400)
            ctx.fillStyle = C.dim
            ctx.fillText("load", 0, topH - 1)
            ctx.fillStyle = C.fg2
            ctx.fillText(fx(L[0], 2), 22, topH - 1)
        } else {
            // expanded readout: usr / sys / idle stacked bar + key numbers (portrait: numbers in a right-hand column)
            let s = cpuSplit()
            var y = yBig + 22
            let bw = port ? jsRound(W * 0.42) : LW - 30
            ctx.fillStyle = SX.c1a; ctx.fillRect(0, y, bw, 8)
            let uw = (bw * s.usr) / 100, sw2 = (bw * s.sys) / 100
            ctx.fillStyle = SX.e4; ctx.fillRect(0, y, uw, 8)
            ctx.fillStyle = SX.c7c; ctx.fillRect(uw, y, sw2, 8)
            let cx0 = port ? jsRound(W * 0.5) : 0, cx1 = port ? W : bw
            y = port ? 11 : y + 22
            let la = L.map { PL.toFixed($0, 2) }.joined(separator: cx1 - cx0 >= 190 ? "  " : " ")
            let rows: [(String, String)] = [("usr", PL.toFixed(s.usr, 1) + " %"), ("sys", PL.toFixed(s.sys, 1) + " %"), ("idle", PL.toFixed(s.idle, 1) + " %"), ("load avg", la), ("ctx switch", PL.si(s.ctx, 1) + " /s"), ("interrupts", PL.si(s.irq, 1) + " /s")]
            for (k, v) in rows {
                if y > (port ? mTop - 12 : topH - 4) { break }
                ctx.font = PL.font(10, 400); ctx.fillStyle = C.dim; ctx.fillText(k, cx0, y)
                ctx.fillStyle = C.fg; ctx.textAlign = .right; ctx.fillText(v, cx1, y); ctx.textAlign = .left
                y += 15
            }
        }

        /* ---------- per-core segmented meters */
        let bx0 = port ? 34 : LW + (ex ? 36 : 10), bxW = W - bx0
        let gg: Double = nE > 0 && nP > 0 ? (ex ? (port ? 12 : 22) : 6) : 0
        let slot = (bxW - gg) / Double(n)
        let bw = max(2, jsRound(slot * (ex ? 0.56 : 0.64)))
        let showFreq = slot >= (ex ? 26 : 18)
        let showIdx = slot >= 18 // expanded per-core ids / load numbers (9 px, 3 chars)
        let fH: Double = showFreq ? (ex ? 16 : 9) : 0
        let segH: Double = ex ? 3 : 2, sg = 1.0
        let barTop = mTop + (ex ? 14 : 1) + fH
        let nseg = max(4, Int(((barBot - barTop + sg) / (segH + sg)).rounded(.down)))
        let barH = Double(nseg) * (segH + sg) - sg
        if segN != nseg {
            // segment colours: a lit segment's alpha is baked into the colour (the same paint as colour + globalAlpha)
            segN = nseg; segPal.removeAll()
            for s in 0..<nseg {
                let l = (Double(s) + 0.5) / Double(nseg)
                if l > 0.86 { segPal.append(C.amber) }
                else { let g = jsRound(96 + 140 * pow(l / 0.86, 0.9)); segPal.append(Color(r255: g, g255: g, b255: g)) }
            }
        }
        // meter x per core (device-pixel snapped), computed once per frame
        if xs.count != n { xs = [Double](repeating: 0, count: n) }
        for i in 0..<n { xs[i] = jsRound((bx0 + Double(i) * slot + (cores[i].kind == "P" && nE > 0 ? gg : 0) + (slot - bw) / 2) * dpr) / dpr }
        // hover: nearest bar (meters) or row (heatmap)
        var hov = -1
        if mx >= 0 {
            if my >= mTop && my <= mTop + topH && mx >= bx0 - 6 {
                var best = 1e9
                for i in 0..<n { let d = abs(xs[i] + bw / 2 - mx); if d < best && d <= slot { best = d; hov = i } }
            } else if my >= heatY && my <= heatY + heatH && heatH >= 6 {
                for i in 0..<n where my >= rowY(i) && my < rowY(i) + rh + grpGap * 0.5 { hov = i }
            }
        }
        self.hov = hov
        ctx.font = PL.font(ex ? 9 : 7, 400)
        ctx.textAlign = .center
        for i in 0..<n {
            let c = cores[i], x = xs[i], isE = c.kind == "E"
            let lv = c.load * Double(nseg)
            for s in 0..<nseg {
                let y = barBot - Double(s + 1) * (segH + sg) + sg
                var lit = lv - Double(s)
                lit = lit < 0 ? 0 : lit > 1 ? 1 : lit
                ctx.fillStyle = lit <= 0.02 ? segOff : rgbq(segPal[s], Int(jsRound((isE ? 0.78 : 1) * (0.3 + 0.7 * lit) * 1000)))
                ctx.fillRect(x, y, bw, segH)
            }
            let pk = peak[i]
            let py = jsRound((barBot - pk * barH) * dpr) / dpr - 1
            ctx.fillStyle = pk > 0.86 ? C.amber : SX.bd
            ctx.fillRect(x - (ex ? 2 : 1), py, bw + (ex ? 4 : 2), 1)
            if showFreq {
                ctx.fillStyle = c.freq > (isE ? 2.2 : 4.0) ? C.fg2 : C.faint
                let fq = Int(jsRound(c.freq * 10))
                if fqC[i] != fq { fqC[i] = fq; fsC[i] = PL.toFixed(c.freq, 1) }
                ctx.fillText(fsC[i], x + bw / 2, barTop - (ex ? 6 : 3))
            }
            if ex && showIdx {
                ctx.fillStyle = isE ? C.faint : C.dim
                ctx.fillText(coreLab(isE ? "E" : "P", isE ? i + 1 : i - nE + 1), x + bw / 2, barBot + 13)
                ctx.fillStyle = C.fg2
                ctx.fillText(istr(Int(jsRound(c.load * 100))), x + bw / 2, barTop - (showFreq ? 20 : 6))
            }
        }
        if ex { ctx.font = PL.font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = .right; if showFreq { ctx.fillText("GHz", bx0 - 8, barTop - 6) } }
        // cluster brackets + labels
        ctx.textAlign = .left
        let brY = barBot + (ex ? 19 : 3)
        if nE > 0 { clusterBracket(ctx, 0, "E", xs[0], xs[nE - 1] + bw, fE / Double(nE), brY, ex) }
        if nP > 0 { clusterBracket(ctx, 1, "P", xs[nE], xs[n - 1] + bw, fP / Double(nP), brY, ex) }

        /* ---------- expanded: aggregate history chart */
        if ex && midH > 20 {
            let x0 = 34.0, x1 = W, y0 = midY, y1 = midY + midH
            ctx.font = PL.font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = .left
            // the window grows with the recorded history (min 20 s, max the 45 s ring) so the chart is full from boot
            let span = clamp(Double(cnt - 1) + frac, 79, Double(S.n - 1))
            let spanS = Int(jsRound(span / 4))
            if aggN != spanS { aggN = spanS; aggL = "AGGREGATE · \(spanS) s" }
            ctx.fillText(aggL, 0, y0 - 10)
            ctx.font = PL.font(9, 400)
            for gi in 0..<5 {
                let g = GRID_G[gi]
                let y = snap(y1 - g * (y1 - y0))
                if g == 0 { ctx.fillStyle = SX.c33; ctx.fillRect(x0, y, x1 - x0, 1) } else { dotted(ctx, x0, x1, y, SX.c23, 1, 3) }
                ctx.fillStyle = C.faint; ctx.textAlign = .right; ctx.fillText(GRID_L[gi], x0 - 6, y + 3)
            }
            ctx.textAlign = .center
            let tstep = span / 4 > 32 ? 10 : 5
            var s = 0
            while Double(s * 4) <= span {
                let x = x1 - (Double(s * 4) / span) * (x1 - x0)
                if s > 0 && x < x0 + 22 { break }
                ctx.fillStyle = SX.c2e; ctx.fillRect(snap(x) - (s > 0 ? 0 : 1), y1 + 1, 1, 3)
                ctx.fillStyle = C.faint; ctx.fillText(agoLab(s), clamp(x, x0 + 12, x1 - 12), y1 + 13)
                s += tstep
            }
            ctx.save(); ctx.beginPath(); ctx.rect(x0, y0 - 2, x1 - x0, y1 - y0 + 3); ctx.clip()
            if span == 79 || span == Double(S.n - 1) {
                // the window is at a clamp bound: the trace only translates between samples, so it is built once
                // per sample (scroll offset 0) and drawn shifted by the sub-sample offset
                let w1 = x1 - x0 - 1, step = w1 / span
                if AG.tick != tick || AG.i != S.i || AG.cnt != cnt || AG.span != span || AG.x0 != x0 || AG.x1 != x1 || AG.y0 != y0 || AG.y1 != y1 {
                    AG.tick = tick; AG.i = S.i; AG.cnt = cnt; AG.span = span; AG.x0 = x0; AG.x1 = x1; AG.y0 = y0; AG.y1 = y1
                    agFill.reset(); agLine.reset()
                    AG.ok = seriesPath(&pts, cnt, { S.last(cnt - 1 - $0) }, x0, y0, w1, y1 - y0, 0, 1, span + 1, 0)
                    if AG.ok {
                        underPath(agFill, pts, cnt, y1)
                        for k in 0..<cnt { if k == 0 { agLine.moveTo(pts[0], pts[1]) } else { agLine.lineTo(pts[k * 2], pts[k * 2 + 1]) } }
                    }
                }
                if AG.ok {
                    ctx.translate(-frac * step, 0)
                    ctx.fillStyle = SX.w06; ctx.fill(agFill)
                    ctx.strokeStyle = SX.e0; ctx.lineWidth = 1.25; ctx.lineJoin = .round; ctx.stroke(agLine)
                }
            } else {
                // the window is still growing (first ~30 s after boot): the trace rescales every frame
                if seriesPath(&pts, cnt, { S.last(cnt - 1 - $0) }, x0, y0, x1 - x0 - 1, y1 - y0, 0, 1, span + 1, frac) {
                    strokePts(ctx, pts, cnt, SX.e0, 1.25, SX.w06, y1)
                }
            }
            ctx.restore()
            // shared time crosshair: hovering this axis emits it; another panel's age is drawn here
            let step = (x1 - x0 - 1) / span // px per 0.25 s sample
            if mx >= x0 && mx <= x1 && my >= y0 && my <= y1 {
                let a = ((x1 - 1 - mx) / step) * 0.25
                xh = a
                ctx.fillStyle = xhOwn; ctx.fillRect(snap(mx), y0, 1, y1 - y0)
                let k = Int(clamp(jsRound(Double(cnt - 1) - (x1 - 1 - mx) / step + frac), 0, Double(cnt - 1)))
                ctx.font = PL.font(9.5, 700); ctx.fillStyle = SX.f4; ctx.textAlign = mx > x1 - 80 ? .right : .left
                ctx.fillText("\(Int(jsRound(S.last(cnt - 1 - k) * 100)))%  −\(PL.toFixed(a, 1))s", mx + (mx > x1 - 80 ? -6 : 6), y0 + 10)
            }
            if let xa = XH.ageFor("cores"), xa <= span * 0.25 { xhLine(ctx, x1 - 1 - (xa / 0.25) * step, y0, y1) }
        }

        // hovered core: outline its meter and replace the cluster labels with a readout
        if hov >= 0 {
            let c = cores[hov], x = xs[hov]
            ctx.strokeStyle = hovOut; ctx.lineWidth = 1
            ctx.strokeRect(x - 2.5, barBot - barH - 2.5, bw + 5, barH + 5)
            let lab = "\(c.kind)\(c.kind == "E" ? hov + 1 : hov - nE + 1)  \(Int(jsRound(c.load * 100)))%  \(PL.toFixed(c.freq, 2)) GHz  pk \(Int(jsRound(peak[hov] * 100)))%"
            ctx.clearRect(bx0 - 2, brY - 3, W - bx0 + 2, labH - (brY - barBot) + (ex ? 3 : 5))
            ctx.fillStyle = SX.e8; ctx.fillRect(x, brY, bw, 1)
            ctx.font = PL.font(ex ? 10 : 7, 700); ctx.fillStyle = SX.f4; ctx.textAlign = .left
            ctx.fillText(lab, bx0, brY + (ex ? 13 : 8))
        }

        /* ---------- core x time heatmap */
        if heatH >= 6 {
            let N = 64, cw = (W - LG) / Double(N)
            let gx: Double = cw >= 3.2 ? 1 : dpr >= 2 && cw >= 1.8 ? 0.5 : 0, gy: Double = rh >= 3 ? 1 : dpr >= 2 && rh >= 1.8 ? 0.5 : 0
            // history tiles change only on sim ticks: render them once per tick into an
            // offscreen canvas, then blit with a device-pixel-snapped scroll offset
            let Wh = W - LG
            if heat == nil { heat = Canvas(max(1, Wh), max(1, heatH), dpr: dpr, label: "cores heat") }
            let off = heat!
            if off.resize(max(1, Wh), max(1, heatH), dpr: dpr) { heatOK = false }
            let ow = off.pixelWidth, oh = off.pixelHeight
            if !heatOK || HS.tick != tick || HS.ow != ow || HS.oh != oh || HS.n != n || HS.ex != ex || HS.hi != cores[0].hist.i {
                heatOK = true; HS.tick = tick; HS.ow = ow; HS.oh = oh; HS.n = n; HS.ex = ex; HS.hi = cores[0].hist.i
                let o = off.ctx
                o.setTransform(dpr, 0, 0, dpr, 0, 0)
                o.clearRect(0, 0, Wh, heatH)
                // (per tick: 64 tiles × cores; the snapping / ring reads are inlined)
                for i in 0..<n {
                    let y0 = Double(i) * rh + (cores[i].kind == "P" && nE > 0 ? grpGap : 0)
                    let ys = jsRound(y0 * dpr) / dpr, hh = max(1 / dpr, jsRound((y0 + rh) * dpr) / dpr - ys - gy)
                    let h = cores[i].hist, hi0 = h.i, hn = h.n
                    for k in 0..<N {
                        let xL = Wh - Double(N - k) * cw
                        let xs0 = jsRound(xL * dpr) / dpr, xe = jsRound((xL + cw) * dpr) / dpr - gx
                        if xe < -cw { continue }
                        let v = h.a[(hi0 + k) % hn] // PL.Series ring read (get(k)), inlined
                        o.fillStyle = pal[Int((v < 0 ? 0 : v > 1 ? 1 : v) * 63 + 0.5)]
                        o.fillRect(xs0, ys, max(1 / dpr, xe - xs0), hh)
                    }
                }
            }
            ctx.save()
            ctx.beginPath(); ctx.rect(LG, heatY, W - LG, heatH); ctx.clip()
            let shift = jsRound(frac * cw * dpr) / dpr
            ctx.drawImage(off, 0, 0, Double(ow), Double(oh), LG - shift, heatY, Double(ow) / dpr, Double(oh) / dpr)
            let xr = W - shift
            if W - xr > 0.4 {
                let xs1 = jsRound(xr * dpr) / dpr
                for i in 0..<n {
                    let y0 = heatY + Double(i) * rh + (cores[i].kind == "P" && nE > 0 ? grpGap : 0)
                    let ys = jsRound(y0 * dpr) / dpr, hh = max(1 / dpr, jsRound((y0 + rh) * dpr) / dpr - ys - gy)
                    let v = cores[i].load
                    ctx.fillStyle = pal[Int((v < 0 ? 0 : v > 1 ? 1 : v) * 63 + 0.5)]
                    ctx.fillRect(xs1, ys, W - xs1, hh)
                }
            }
            ctx.restore()
            if hov >= 0 {
                let y0 = snap(rowY(hov)) - 1.5, hh = max(2, snap(rh)) + 2
                ctx.strokeStyle = hovHeat; ctx.lineWidth = 1
                ctx.strokeRect(snap(LG) - 1.5, y0, W - LG + 1, hh)
            }
            // shared time crosshair (one column = one 0.25 s tick)
            if mx >= LG && my >= heatY && my <= heatY + heatH { xh = ((W - mx) / cw) * 0.25 }
            if let xa = XH.ageFor("cores"), xa <= Double(N) * 0.25 { xhLine(ctx, W - (xa / 0.25) * cw, heatY, heatY + heatH) }
            // gutter: cluster brackets (and per-core labels when there is room)
            ctx.font = PL.font(ex ? 9 : 7, 500)
            ctx.textAlign = .left
            for gi in 0..<2 {
                if gi == 0 ? nE == 0 : nP == 0 { continue }
                let k = gi == 0 ? "E" : "P", a = gi == 0 ? 0 : nE, b = gi == 0 ? nE - 1 : n - 1
                let g: Double = k == "P" && nE > 0 ? grpGap : 0
                let y0 = heatY + Double(a) * rh + g, y1 = heatY + Double(b + 1) * rh + g - 1
                ctx.fillStyle = SX.c3a
                ctx.fillRect(LG - 4, snap(y0), 1, max(1, y1 - y0))
                if ex && rh >= 9 {
                    ctx.fillStyle = k == "P" ? C.dim : C.faint
                    for i in a...b { ctx.fillText(coreLab(k, i - a + 1), 0, heatY + Double(i) * rh + g + rh / 2 + 3) }
                } else if y1 - y0 >= 7 {
                    ctx.fillStyle = k == "P" ? C.dim : C.faint
                    ctx.fillText(k, 0, (y0 + y1) / 2 + 2.5)
                }
            }
            if ex {
                ctx.font = PL.font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = .left
                ctx.fillText("PER-CORE HISTORY · 16 s", 0, heatY - 12)
                ctx.font = PL.font(9, 400); ctx.textAlign = .center
                var s = 0
                while s <= 16 {
                    let x = xr - Double(s * 4) * cw
                    if x >= LG + 8 { ctx.fillStyle = SX.c2e; ctx.fillRect(snap(x), heatY + heatH + 2, 1, 4); ctx.fillStyle = C.faint; ctx.fillText(agoLab(s), clamp(x, LG + 12, W - 12), heatY + heatH + 15) }
                    s += 4
                }
                // legend ramp
                let lx = W - 150, ly = heatY - 19
                for i in 0..<64 { ctx.fillStyle = pal[i]; ctx.fillRect(lx + 30 + Double(i) * 1.5, ly, 1.6, 6) }
                ctx.fillStyle = C.faint; ctx.textAlign = .right; ctx.fillText("0%", lx + 26, ly + 6); ctx.textAlign = .left; ctx.fillText("100%", lx + 30 + 98, ly + 6)
            }
        }
    }

    func setup(_ api: PanelAPI) {
        self.api = api
        cv = api.canvas()
        XH.install()
        mx = -1; my = -1
        let sim = PL.sim!
        peak = sim.cores.map { $0.load }
        fqC = [Int](repeating: Int.min, count: sim.cores.count); fsC = [String](repeating: "", count: sim.cores.count)
        pal = heatPalette()
        backfillHist()
        tick = sim.tick; pushT = sim.t
        coresText()
    }
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let sim = PL.sim!
        let tr = now(), rdt = min(0.1, max(0, tr - (last != 0 ? last : tr)))
        last = tr
        var txt = false
        if sim.tick != tick { tick = sim.tick; pushT = sim.t; pushHist(); updLoad(); txt = true }
        let cores = sim.cores
        for i in 0..<min(cores.count, peak.count) { peak[i] = max(cores[i].load, peak[i] - rdt * (PL.time.paused ? 0 : 0.11)) }
        if cv.dirty { cv.dirty = false; heatOK = false }
        coresDraw()
        if txt { coresText() }
        XH.emit("cores", xh)
    }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move: mx = e.x; my = e.y
        case .leave: mx = -1; my = -1
        default: break
        }
    }
    func expand(_ on: Bool, _ api: PanelAPI) { segN = 0 }
}

// ================================================================ MEMORY
private struct MemLayer { let k: String; let lab: String; let fill: Color?; let pat: Int; let edge: Color }  // pat: 0 hatch · 1 dots · -1 none
private let LAYERS: [MemLayer] = [
    MemLayer(k: "wired", lab: "wired", fill: Color(1, 1, 1, 0.15), pat: -1, edge: Color(hex: "#767676")),
    MemLayer(k: "app", lab: "app", fill: Color(r255: 236, g255: 236, b255: 236, a: 0.3), pat: -1, edge: Color(hex: "#ededed")),
    MemLayer(k: "compressed", lab: "compr", fill: nil, pat: 0, edge: Color(hex: "#bcbcbc")),
    MemLayer(k: "cached", lab: "cached", fill: nil, pat: 1, edge: Color(hex: "#5c5c5c")),
]
private let LEG_ORDER = [1, 0, 2, 3]
private let MEM_N = 122
private let QG: [Double] = [0.25, 0.5, 0.75], QG5: [Double] = [0, 0.25, 0.5, 0.75, 1], TH2: [Double] = [0.5, 0.75]
private let ZA: [Double] = [0, 0.5, 0.75], ZB: [Double] = [0.5, 0.75, 1]
private var _pct: [String] = []
private func pctLab(_ v: Double) -> String {
    let q = Int(jsRound(v * 100))
    if _pct.isEmpty { _pct = (0...1000).map { "\($0)%" } }
    return q >= 0 && q <= 1000 ? _pct[q] : "\(q)%"
}
private final class GcMark { let tick: Int; let freed: Double; let est: Bool; var lf = FontSpec(0, 0); var gl = ""; var gw = 0.0
    init(_ tick: Int, _ freed: Double, _ est: Bool) { self.tick = tick; self.freed = freed; self.est = est } }
private struct MRow { var L = -1; var k = ""; var vs = ""; var sum = false; var c: Color? = nil }

final class MemoryPanel: Panel {
    // scrolls with time: redrawn every display frame (cached paths + strings keep frame() cheap)
    var fps: Double { 60 }
    private var api: PanelAPI!
    private var cv: Canvas!
    private var marks: [GcMark] = []
    private var tick = -1, pushT = 0.0
    private var pat: [Pattern] = [], patDpr = 0.0
    private var span = 0.0
    private var xh: Double? = nil
    private var mx = -1.0, my = -1.0
    /* The stacked area changes only on the 4 Hz sim tick and otherwise scrolls. Once the 30 s window is full,
       each layer is built once per tick into Path2D at scroll offset 0 — the live point (always equal to the
       newest sample: the sim records memParts when it updates sim.mem) moved one sample past the right edge —
       and drawn translated by the sub-tick offset under the same clip. The pattern layers get the opposite
       offset on their pattern matrix so the hatch / dots stay put on screen, exactly as when the polygons were
       re-traced every frame. While the window is still growing (first ~13 s after boot) it rescales every
       frame (built once per tick in sample-index space, mapped per frame). Text and its widths are cached per value. */
    private var MXS = [Double](repeating: 0, count: MEM_N)
    private var MB: [[Double]] = (0..<5).map { _ in [Double](repeating: 0, count: MEM_N) }
    private var MBG: [[Double]] = (0..<5).map { _ in [Double](repeating: 0, count: MEM_N) }   // growing window: index space
    private var MC = (tick: -1, i: -1, cnt: 0, cx1: Double.nan, cy1: Double.nan, ch: Double.nan, sx: Double.nan, total: Double.nan)
    private let mcFill = (0..<4).map { _ in Path2D() }, mcLine = (0..<4).map { _ in Path2D() }
    private var MG = (tick: -1, i: -1, cnt: 0, cy1: Double.nan, ch: Double.nan, total: Double.nan)
    private var MHV = (wired: 0.0, app: 0.0, compressed: 0.0, cached: 0.0, age: 0.0) // hovered sample
    private var axT = Double.nan, axL: [String] = []
    private var uq = Int.min, uf = FontSpec(0, 0), us = "", uw = 0.0
    private var MR = (tick: -1, hv: false, hvKey: Int.min, top: Double.nan, H: Double.nan, swc: false, rh: 0.0, ok: false)
    private var mrList: [MRow] = []
    private var TOPR = (tick: -1, k: -1)
    private var topList: [Proc] = [], topName: [String] = [], topMem: [String] = [], topName26: [String] = [], topPid: [String] = []
    private var MX = (tick: -1, total: Double.nan, sq: Int.min, s: "", sw: 0.0, sf: FontSpec(0, 0), tot: "", prs: "", swp: "", spanN: -1, spanL: "", rq: Int.min, rs: "")
    private var mxTab: [(L: Int, k: String, v: String)] = []
    private var PH = (tick: -1, i: -1, x: Double.nan, w: Double.nan, y1: Double.nan, ph: Double.nan, sx: Double.nan, total: Double.nan)
    private let phFill = Path2D(), phLine = Path2D()
    private var pts: [Double] = []
    private let tagBg = Color(r255: 16, g255: 16, b255: 16, a: 0.92), usedBg = Color(r255: 16, g255: 16, b255: 16, a: 0.85), hovLine = Color(r255: 244, g255: 244, b255: 244, a: 0.55)
    private let topBar = Color(r255: 236, g255: 236, b255: 236, a: 0.45), topBarX = Color(r255: 244, g255: 244, b255: 244, a: 0.4), topBarXd = Color(r255: 222, g255: 222, b255: 222, a: 0.2)

    private var parts: (app: Series, wired: Series, compressed: Series, cached: Series) {
        let s = PL.sim.series
        return (s.memApp, s.memWired, s.memCompressed, s.memCached)
    }

    /// hatch (compressed) and dots (cached) tiles at device resolution, pattern matrix 1/dpr (crisp on any dpr)
    private func memPatterns(_ dpr: Double) -> [Pattern] {
        if !pat.isEmpty && patDpr == dpr { return pat }
        func mk(_ s: Int, _ draw: (Int, Int) -> (UInt8, UInt8)) -> Pattern {   // (CSS x, y) -> (grey, alpha) straight
            let n = max(1, Int(jsRound(Double(s) * dpr)))
            let bm = Bitmap(n, n)
            for py in 0..<n { for px in 0..<n {
                let (g, a) = draw(min(s - 1, Int(Double(px) / dpr)), min(s - 1, Int(Double(py) / dpr)))
                let o = (py * n + px) * 4
                bm.data[o] = g; bm.data[o + 1] = g; bm.data[o + 2] = g; bm.data[o + 3] = a
            } }
            bm.markDirty()
            let p = cv.ctx.createPattern(bm)
            p.setTransform(Affine(a: 1 / dpr, b: 0, c: 0, d: 1 / dpr, e: 0, f: 0))
            return p
        }
        pat = [
            // rgba(30,30,30,.9) ground + rgba(196,196,196,.8) anti-diagonal (source-over: 166 grey, alpha .98)
            mk(4) { x, y in x == 4 - 1 - y ? (166, 250) : (30, 230) },
            // rgba(150,150,150,.55) dot at (1,1)
            mk(3) { x, y in x == 1 && y == 1 ? (150, 140) : (0, 0) },
        ]
        patDpr = dpr
        return pat
    }
    private func swatch(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ L: MemLayer, _ pat: [Pattern]) {
        if L.pat >= 0 { ctx.fillPattern = pat[L.pat] } else { ctx.fillStyle = L.fill! }
        ctx.fillRect(x, y, w, h)
        ctx.fillStyle = L.edge; ctx.fillRect(x, y, w, 1)
    }
    private func gauge(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ v: Double, _ segW: Double, _ gap: Double) {
        let dpr = cv.dpr
        let n = max(4, Int(((w + gap) / (segW + gap)).rounded(.down)))
        let lit = v * Double(n)
        for s in 0..<n {
            let pos = (Double(s) + 0.5) / Double(n), col = pos < 0.5 ? PL.C.green : pos < 0.75 ? PL.C.amber : PL.C.pink // zoneCol
            let xs = jsRound((x + Double(s) * (segW + gap)) * dpr) / dpr                                                  // snap
            var l = lit - Double(s)
            l = l < 0 ? 0 : l > 1 ? 1 : l
            // colour x alpha as one value (same paint as colour + globalAlpha)
            ctx.fillStyle = rgbq(col, l <= 0.02 ? 130 : Int(jsRound((0.35 + 0.65 * l) * 1000)))
            ctx.fillRect(xs, y, segW, h)
        }
        // zone thresholds
        ctx.fillStyle = SX.c4c
        for ti in 0..<2 {
            let th = ti > 0 ? 0.75 : 0.5
            let tx = jsRound((x + th * Double(n) * (segW + gap) - gap / 2 - 0.5) * dpr) / dpr
            ctx.fillRect(tx, y - 2, 1, 1); ctx.fillRect(tx, y + h + 1, 1, 1)
        }
    }

    /// gc events fired during the sim warm-up are muted, so recover their marks from the recorded
    /// history: a reclaim is the only thing that drops `cached` by more than ~0.16 GB in one tick.
    private func backfillGc() {
        let c = parts.cached, N = c.n, cnt = min(c.count, N)
        let tk = PL.sim.tick
        var k = N - cnt + 1
        while k < N {
            let drop = c.get(k - 1) - c.get(k)
            if drop > 0.3 { marks.append(GcMark(tk - 1 - (N - 1 - k), drop, true)) }
            k += 1
        }
    }
    /// swap ≥ 75 % full is a warning (amber)
    private func swapHot() -> Bool { PL.sim.mem.swap / (PL.sim.mem.swapTotal != 0 ? PL.sim.mem.swapTotal : 1) >= 0.75 }

    private func memText() {
        let m = PL.sim.mem
        let used = m.app + m.wired + m.compressed
        var pz = Rich(); pz.v(pctLab(m.pressure), zoneCls(m.pressure))
        let tot = " / \(Int(m.total)) GB"
        // "used" is a size, pressure a separate (sim) ratio: keep the two visibly apart
        var m0 = Rich(); m0.v(PL.toFixed(used, 1)); m0.t(tot); m0.sep(); m0.k("pressure"); m0.t(" "); m0.add(pz)
        var m1 = Rich(); m1.v(PL.toFixed(used, 1)); m1.t(tot); m1.sep(); m1.add(pz)
        var m2 = Rich(); m2.v(PL.toFixed(used, 1)); m2.t(" GB"); m2.sep(); m2.add(pz)
        fitMeta(api, [m0, m1, m2, pz])
        var gcs = Rich(); gcs.k("gc"); gcs.t(" "); gcs.v("×\(m.gcCount)")
        if let last = marks.last { gcs.t(" "); gcs.v("−" + PL.toFixed(last.freed, 1) + " GB", "g") }
        let swc: Character = swapHot() ? "a" : " "
        let free = PL.toFixed(m.free, 1) + " GB", stT = " / \(Int(m.swapTotal)) GB"
        var gx = Rich(); gx.k("gc"); gx.t(" "); gx.v("×\(m.gcCount)")
        var f0 = Rich(); f0.k("free"); f0.t(" "); f0.v(free); f0.sep(); f0.k("swap"); f0.t(" "); f0.v(PL.toFixed(m.swap, 2), swc); f0.t(stT); f0.sep(); f0.add(gcs)
        var f1 = Rich(); f1.k("free"); f1.t(" "); f1.v(free); f1.sep(); f1.k("swap"); f1.t(" "); f1.v(PL.toFixed(m.swap, 1), swc); f1.t(stT); f1.sep(); f1.add(gx)
        var f2 = Rich(); f2.k("free"); f2.t(" "); f2.v(free); f2.sep(); f2.k("swap"); f2.t(" "); f2.v(PL.toFixed(m.swap, 1), swc); f2.sep(); f2.add(gx)
        var f3 = Rich(); f3.k("free"); f3.t(" "); f3.v(free); f3.sep(); f3.add(gx)
        fitFoot(api, [f0, f1, f2, f3])
    }

    /// layer boundaries of sample j (recorded k = k0 + j, or the live point j == cnt) into B[*][j]; x into MXS[j]
    @inline(__always) private func memPoint(_ B: inout [[Double]], _ j: Int, _ cnt: Int, _ k0: Int, _ x: Double, _ cy1: Double, _ ch: Double, _ total: Double) {
        let m = PL.sim.mem, P = parts
        let k = k0 + j, live = j == cnt
        let wd = live ? m.wired : P.wired.get(k), ap = live ? m.app : P.app.get(k), cp = live ? m.compressed : P.compressed.get(k), cc = live ? m.cached : P.cached.get(k)
        MXS[j] = x
        B[0][j] = cy1; B[1][j] = cy1 - (wd / total) * ch; B[2][j] = cy1 - ((wd + ap) / total) * ch
        B[3][j] = cy1 - ((wd + ap + cp) / total) * ch; B[4][j] = cy1 - ((wd + ap + cp + cc) / total) * ch
    }
    /// one layer's band (one convex trapezoid per sample step) + top edge, from xs / B (M points)
    private func memLayer(_ fp: Path2D, _ sp: Path2D, _ B: [[Double]], _ li: Int, _ M: Int) {
        let lo = B[li], hi = B[li + 1]
        for k in 0..<(M - 1) { fp.moveTo(MXS[k], hi[k]); fp.lineTo(MXS[k + 1], hi[k + 1]); fp.lineTo(MXS[k + 1], lo[k + 1]); fp.lineTo(MXS[k], lo[k]); fp.closePath() }
        for k in 0..<M { if k == 0 { sp.moveTo(MXS[k], hi[k]) } else { sp.lineTo(MXS[k], hi[k]) } }
    }

    private func memDraw() {
        let sim = PL.sim!
        let ctx = cv.ctx, W = cv.w, H = cv.h, dpr = cv.dpr, ex = api.expanded
        @inline(__always) func snap(_ v: Double) -> Double { jsRound(v * dpr) / dpr }
        let C = PL.C
        xh = nil
        ctx.clearRect(0, 0, W, H)
        if W < 40 || H < 24 { return }
        let pat = memPatterns(dpr)
        let m = sim.mem, P = parts
        let used = m.app + m.wired + m.compressed, pr = m.pressure
        let frac = clamp((sim.t - pushT) / 0.25, 0, 1)
        var hv = false // hovered sample (else live values)
        ctx.textBaseline = .alphabetic

        /* ---------- pressure row */
        let gTop = 0.0
        if !ex {
            ctx.font = PL.font(7, 500); ctx.fillStyle = C.dim; ctx.textAlign = .left
            ctx.fillText("PRESSURE", 0, gTop + 7)
            ctx.font = PL.font(8, 700); ctx.fillStyle = zoneCol(pr); ctx.textAlign = .right
            ctx.fillText(pctLab(pr), W, gTop + 7.5)
            gauge(ctx, 44, gTop + 2, W - 44 - 26, 5, pr, 2, 1)
        }

        /* ---------- layout */
        let top: Double = ex ? 26 : 15
        let NW = ex ? jsRound(clamp(W * 0.3, 250, 400)) : jsRound(clamp(W * 0.4, 84, 140))
        let cx0: Double = ex ? 40 : 0, cx1 = W - NW - (ex ? 36 : 9), cy0 = top + (ex ? 10 : 1), cy1 = H - (ex ? 22 : 1)
        let cw = cx1 - cx0, ch = cy1 - cy0

        /* ---------- stacked area chart */
        if cw > 20 && ch > 8 {
            let N = P.app.n, total = m.total
            // recorded samples only (not the ring's constructor fill); the time window grows with them
            // (min 10 s, max the 30 s ring) so the chart is full from boot and scrolls continuously
            let cnt = max(2, min(P.app.count, N)), k0 = N - cnt
            let span = clamp(Double(cnt - 1) + frac, min(39, Double(cnt - 1) + frac), Double(N - 1)), sx = cw / span
            self.span = span
            // grid
            for gi in 0..<3 { dotted(ctx, cx0, cx1, snap(cy1 - ((QG[gi] * total) / total) * ch), SX.c20, 1, 3) }
            ctx.fillStyle = SX.c2a; ctx.fillRect(cx0, snap(cy0), cw, 1)
            ctx.fillStyle = SX.c33; ctx.fillRect(cx0, snap(cy1), cw, 1)
            if ex {
                ctx.font = PL.font(9, 400); ctx.textAlign = .right; ctx.fillStyle = C.faint
                if axT != total { axT = total; axL = QG5.map { "\(Int(jsRound($0 * total)))" + ($0 == 1 ? " GB" : "") } }
                for gi in 0..<5 { ctx.fillText(axL[gi], cx0 - 6, snap(cy1 - ((QG5[gi] * total) / total) * ch) + 3) }
                ctx.textAlign = .center
                var s = 0
                while Double(s * 4) <= span {
                    let x = cx1 - Double(s * 4) * sx
                    if s > 0 && x < cx0 + 20 { break }
                    ctx.fillStyle = SX.c2e; ctx.fillRect(snap(x) - (s > 0 ? 0 : 1), cy1 + 2, 1, 4); ctx.fillStyle = C.faint; ctx.fillText(agoLab(s), clamp(x, cx0 + 12, cx1 - 12), cy1 + 16)
                    s += 5
                }
            }
            let M = cnt + 1
            let steady = cnt == N // window full: between ticks the chart only translates
            ctx.save()
            ctx.beginPath(); ctx.rect(cx0, cy0 - 1, cw, ch + 2); ctx.clip()
            if steady {
                if MC.tick != tick || MC.i != P.app.i || MC.cnt != cnt || MC.cx1 != cx1 || MC.cy1 != cy1 || MC.ch != ch || MC.sx != sx || MC.total != total {
                    MC.tick = tick; MC.i = P.app.i; MC.cnt = cnt; MC.cx1 = cx1; MC.cy1 = cy1; MC.ch = ch; MC.sx = sx; MC.total = total
                    for j in 0..<M { memPoint(&MB, j, cnt, k0, j == cnt ? cx1 + sx : cx1 - Double(N - 1 - (k0 + j)) * sx, cy1, ch, total) }
                    for li in 0..<4 { mcFill[li].reset(); mcLine[li].reset(); memLayer(mcFill[li], mcLine[li], MB, li, M) }
                }
                let d = frac * sx
                ctx.save()
                ctx.translate(-d, 0)
                let pm = Affine(a: 1 / dpr, b: 0, c: 0, d: 1 / dpr, e: d, f: 0)
                pat[0].setTransform(pm); pat[1].setTransform(pm)
                for li in 0..<4 {
                    let L = LAYERS[li]
                    if L.pat >= 0 { ctx.fillPattern = pat[L.pat] } else { ctx.fillStyle = L.fill! }
                    ctx.fill(mcFill[li])
                    ctx.strokeStyle = li == 2 ? SX.f0 : L.edge // top of "compressed" = memory used
                    ctx.lineWidth = li == 2 ? 1.25 : 1
                    ctx.stroke(mcLine[li])
                }
                let p0 = Affine(a: 1 / dpr, b: 0, c: 0, d: 1 / dpr, e: 0, f: 0)
                pat[0].setTransform(p0); pat[1].setTransform(p0)
                ctx.restore()
            } else {
                // window still growing (first ~13 s after boot): the oldest sample stays on the left edge and the trace
                // rescales every frame (x = cx0 + j·sx). Built once per tick in sample-index space (the live point one
                // index past the newest sample) and mapped per frame: only the geometry is scaled, never the stroke pen,
                // and the patterns stay anchored to the canvas.
                MC.tick = -1
                if MG.tick != tick || MG.i != P.app.i || MG.cnt != cnt || MG.cy1 != cy1 || MG.ch != ch || MG.total != total {
                    MG.tick = tick; MG.i = P.app.i; MG.cnt = cnt; MG.cy1 = cy1; MG.ch = ch; MG.total = total
                    for j in 0..<M { memPoint(&MBG, j, cnt, k0, Double(j), cy1, ch, total) }
                }
                for j in 0..<M { MXS[j] = cx0 + Double(j) * sx }
                for li in 0..<4 {
                    let L = LAYERS[li], lo = MBG[li], hi = MBG[li + 1]
                    ctx.beginPath()
                    for k in 0..<(M - 1) { ctx.moveTo(MXS[k], hi[k]); ctx.lineTo(MXS[k + 1], hi[k + 1]); ctx.lineTo(MXS[k + 1], lo[k + 1]); ctx.lineTo(MXS[k], lo[k]); ctx.closePath() }
                    if L.pat >= 0 { ctx.fillPattern = pat[L.pat] } else { ctx.fillStyle = L.fill! }
                    ctx.fill()
                    ctx.beginPath()
                    for k in 0..<M { if k == 0 { ctx.moveTo(MXS[k], hi[k]) } else { ctx.lineTo(MXS[k], hi[k]) } }
                    ctx.strokeStyle = li == 2 ? SX.f0 : L.edge
                    ctx.lineWidth = li == 2 ? 1.25 : 1
                    ctx.stroke()
                }
                let x0s = cx1 - (Double(N - 1 - k0) + frac) * sx
                if x0s > cx0 + 2 {
                    ctx.fillStyle = SX.c2e
                    var y = cy0
                    while y < cy1 { ctx.fillRect(snap(x0s), y, 1, 2); y += 4 }
                }
            }
            // gc reclaim marks
            var lastLab = -1e9
            let newest = sim.tick - 1
            let gf = PL.font(ex ? 9.5 : 7, 500)
            for g in marks {
                let age = Double(newest - g.tick)
                if age < -1 || age + frac > span { continue }
                let x = snap(cx1 - (age + frac) * sx)
                let a = 1 - (age / Double(N)) * 0.55
                ctx.globalAlpha = a
                ctx.fillStyle = C.green
                var y = cy0
                while y < cy1 { ctx.fillRect(x, y, 1, 2); y += 3 }
                ctx.fillRect(x - 2, cy0, 5, 1)
                ctx.font = gf
                if g.lf != gf { g.lf = gf; g.gl = ex ? "gc −\(PL.toFixed(g.freed, 1)) GB" : "−\(PL.toFixed(g.freed, 1)) GB"; g.gw = ctx.measureText(g.gl).width }
                let flip = x + 3 + g.gw > cx1
                let l0 = flip ? x - 3 - g.gw : x + 3
                if cw > 70 && l0 > lastLab + 6 { // never overlap the previous mark's label
                    ctx.textAlign = .left
                    ctx.fillText(g.gl, l0, cy0 + (ex ? 11 : 7))
                    lastLab = l0 + g.gw
                }
                ctx.globalAlpha = 1
            }
            ctx.restore()
            // hover crosshair: inspect any recorded sample
            if mx >= cx0 && mx <= cx1 && my >= cy0 - 4 && my <= cy1 + 4 {
                var j = 0, best = 1e9
                for q in 0..<M { let xq = q == cnt ? cx1 : cx1 - (Double(N - 1 - (k0 + q)) + frac) * sx; let d = abs(xq - mx); if d < best { best = d; j = q } }
                let xj = j == cnt ? cx1 : cx1 - (Double(N - 1 - (k0 + j)) + frac) * sx
                memPoint(&MB, j, cnt, k0, xj, cy1, ch, total)
                let live = j == cnt, k = k0 + j
                hv = true
                MHV.wired = live ? m.wired : P.wired.get(k); MHV.app = live ? m.app : P.app.get(k)
                MHV.compressed = live ? m.compressed : P.compressed.get(k); MHV.cached = live ? m.cached : P.cached.get(k)
                MHV.age = live ? 0 : (Double(N - 1 - k) + frac) * 0.25
                xh = MHV.age
                let x = snap(xj)
                ctx.fillStyle = hovLine; ctx.fillRect(x, cy0, 1, ch)
                ctx.fillStyle = SX.f4
                for li in 1...4 { ctx.fillRect(x - 1, snap(MB[li][j]) - 1, 3, 3) }
                ctx.font = PL.font(ex ? 9.5 : 7, 700)
                let tag = MHV.age < 0.05 ? "now" : "−\(PL.toFixed(MHV.age, 1))s"
                let tw = ctx.measureText(tag).width
                let tx = clamp(x - tw / 2 - 2, cx0, cx1 - tw - 4)
                ctx.fillStyle = tagBg; ctx.fillRect(tx, cy1 - (ex ? 14 : 10), tw + 4, ex ? 13 : 9)
                ctx.fillStyle = SX.f4; ctx.textAlign = .left; ctx.fillText(tag, tx + 2, cy1 - (ex ? 4 : 3))
            } else if let xa = XH.ageFor("memory"), xa <= span * 0.25 {
                xhLine(ctx, cx1 - (xa / 0.25) * sx, cy0, cy1)
            }
            // "used" value tag at the right edge
            if cw > 90 && ch > 22 && !hv {
                let y = clamp(cy1 - (used / total) * ch, cy0 + 8, cy1 - 2)
                let ufnt = PL.font(ex ? 10 : 7, 700)
                ctx.font = ufnt
                ctx.textAlign = .right
                let uqv = Int(jsRound(used * 10))
                if uq != uqv || uf != ufnt { uq = uqv; uf = ufnt; us = PL.toFixed(used, 1) + " GB"; uw = ctx.measureText(us).width }
                ctx.fillStyle = usedBg
                ctx.fillRect(cx1 - uw - 5, y - (ex ? 10 : 7), uw + 4, ex ? 12 : 8)
                ctx.fillStyle = SX.f4
                ctx.fillText(us, cx1 - 2, y - 1)
            }
        }

        /* ---------- numbers / legend */
        let nx = W - NW
        if !ex {
            // the rows' strings change with the 4 Hz values (or the hovered sample): rebuilt only then
            memRows(hv, top, H)
            let rh = MR.rh
            var y = top + 1
            for r in mrList {
                let by = jsRound(y + rh * 0.5 + 3)
                if r.sum { ctx.fillStyle = SX.c2a; ctx.fillRect(nx, jsRound(y), NW, 1) }
                if r.L >= 0 {
                    let L = LAYERS[r.L]
                    swatch(ctx, nx, by - 6, 7, 6, L, pat)
                    ctx.font = PL.font(7.5, 400); ctx.fillStyle = C.dim; ctx.textAlign = .left
                    ctx.fillText(L.lab, nx + 11, by)
                    ctx.font = PL.font(8, 500); ctx.fillStyle = C.fg2; ctx.textAlign = .right
                    ctx.fillText(r.vs, W, by)
                } else {
                    ctx.font = PL.font(7.5, r.sum ? 500 : 400); ctx.fillStyle = r.sum ? C.fg2 : C.dim; ctx.textAlign = .left
                    ctx.fillText(r.k, nx, by)
                    ctx.font = PL.font(8, r.sum ? 700 : 500); ctx.fillStyle = r.c ?? (r.sum ? SX.f4 : C.fg2); ctx.textAlign = .right
                    ctx.fillText(r.vs, W, by)
                }
                y += rh
            }
            // leftover height (tall rails): biggest resident processes, cross-linked to the process table
            let room = H - y - 12
            if room >= 40 {
                ctx.fillStyle = SX.c2a; ctx.fillRect(nx, jsRound(y + 4), NW, 1)
                ctx.font = PL.font(7, 500); ctx.fillStyle = C.dim; ctx.textAlign = .left
                ctx.fillText("TOP RESIDENT", nx, jsRound(y + 14))
                y += 19
                let k = min(10, Int(((H - y) / 11).rounded(.down)))
                let top = topResident(k)
                let mxm = top.first?.mem ?? 1
                for i in 0..<top.count {
                    let p = top[i]
                    let hot = p.pid == PSEL.pid // cross-link: the row pinned in the process table
                    ctx.fillStyle = SX.c1a; ctx.fillRect(nx, jsRound(y + 7), NW, 1)
                    ctx.fillStyle = hot ? SX.f4 : topBar; ctx.fillRect(nx, jsRound(y + 7), max(1, NW * (p.mem / mxm)), 1)
                    ctx.font = PL.font(7.5, hot ? 700 : 400); ctx.fillStyle = hot ? SX.f4 : C.fg2; ctx.textAlign = .left
                    ctx.fillText(topName[i], nx, jsRound(y + 5))
                    ctx.fillStyle = C.dim; ctx.textAlign = .right; ctx.fillText(topMem[i], W, jsRound(y + 5))
                    y += 11
                }
            }
        } else {
            memExpandedSide(ctx, nx, NW, W, H, used, pr, pat, dpr)
            // legend row over the chart
            ctx.font = PL.font(9.5, 500); ctx.textAlign = .left
            ctx.fillStyle = C.dim; ctx.fillText("RESIDENT · 30 s", 0, 10)
            var lx = cx0 + 110
            let short = cx1 - lx < 470 // portrait: legend labels shorten, items that do not fit are dropped
            for i in 0..<4 {
                let L = LAYERS[LEG_ORDER[i]]
                let lab = short ? L.lab : L.k, iw = 17 + ctx.measureText(lab).width
                if lx + iw > cx1 { break }
                swatch(ctx, lx, 3, 12, 8, L, pat)
                ctx.fillStyle = C.fg2; ctx.fillText(lab, lx + 17, 10)
                lx += iw + (short ? 12 : 18)
            }
            let gl = short ? "gc" : "gc reclaim"
            if lx + 6 + ctx.measureText(gl).width <= cx1 { ctx.fillStyle = C.green; ctx.fillRect(lx, 3, 1, 8); ctx.fillStyle = C.fg2; ctx.fillText(gl, lx + 6, 10) }
        }
    }

    /// deck number rows: rebuilt when the sim ticks, the hovered sample changes or the layout does
    private func memRows(_ hv: Bool, _ top: Double, _ H: Double) {
        let m = PL.sim.mem
        let hvKey = hv ? Int(jsRound(MHV.age * 4)) * 1_000_000 + Int(jsRound((MHV.app + MHV.wired + MHV.compressed) * 100)) : Int.min
        let swc = swapHot()
        if MR.ok && MR.tick == tick && MR.hv == hv && (!hv || MR.hvKey == hvKey) && MR.top == top && MR.H == H && MR.swc == swc { return }
        MR.tick = tick; MR.hv = hv; MR.hvKey = hvKey; MR.top = top; MR.H = H; MR.swc = swc; MR.ok = true
        let app = hv ? MHV.app : m.app, wired = hv ? MHV.wired : m.wired, comp = hv ? MHV.compressed : m.compressed, cached = hv ? MHV.cached : m.cached
        let u2 = app + wired + comp
        var rows: [MRow] = [
            MRow(L: 1, vs: PL.toFixed(app, 1)), MRow(L: 0, vs: PL.toFixed(wired, 1)), MRow(L: 2, vs: PL.toFixed(comp, 1)), MRow(L: 3, vs: PL.toFixed(cached, 1)),
            MRow(L: -1, k: hv ? (MHV.age < 0.05 ? "used·now" : "@−\(PL.toFixed(MHV.age, 0))s") : "used", vs: PL.toFixed(u2, 1) + "/\(Int(m.total)) GB", sum: true),
            MRow(L: -1, k: "swap", vs: PL.toFixed(m.swap, 2) + "/" + PL.toFixed(m.swapTotal, 0) + " GB", c: swc ? PL.C.amber : nil),
        ]
        let avail = H - top
        let rh = clamp(avail / Double(rows.count), 9, 12.5)
        let fit = Int(((avail + 1) / rh).rounded(.down))
        if fit < rows.count { rows.removeAll { $0.k == "swap" } }
        if fit < rows.count { rows.removeAll { $0.L == 3 } }
        if fit < rows.count { rows.removeAll { $0.sum } }
        MR.rh = rh; mrList = rows
    }
    /// biggest resident processes (+ their row strings), recomputed once per sim tick
    private func topResident(_ k: Int) -> [Proc] {
        let sim = PL.sim!
        if TOPR.tick == sim.tick && TOPR.k == k { return topList }
        TOPR.tick = sim.tick; TOPR.k = k
        topList = Array(sim.procs.sorted { $0.mem > $1.mem }.prefix(max(0, k)))
        topName = topList.map { $0.name.count > 14 ? $0.name.slice(0, 13) + "…" : $0.name }
        topName26 = topList.map { $0.name.slice(0, 26) }
        topMem = topList.map { fmtMem($0.mem) }
        topPid = topList.map { String($0.pid) }
        return topList
    }

    private func memExpandedSide(_ ctx: Ctx, _ x: Double, _ w: Double, _ W: Double, _ H: Double, _ used: Double, _ pr: Double, _ pat: [Pattern], _ dpr: Double) {
        let sim = PL.sim!
        let m = sim.mem, C = PL.C, P = parts
        @inline(__always) func snap(_ v: Double) -> Double { jsRound(v * dpr) / dpr }
        if MX.tick != tick || MX.total != m.total {
            // every number on this side changes on the 4 Hz tick: format them there
            MX.tick = tick; MX.total = m.total
            MX.tot = "/ \(Int(m.total)) GB"
            MX.prs = "\(Int(jsRound(pr * 100)))%"
            MX.swp = "\(PL.toFixed(m.swap, 2)) / \(Int(m.swapTotal)) GB"
            mxTab = [
                (1, "app memory", PL.toFixed(m.app, 2) + " GB"), (0, "wired", PL.toFixed(m.wired, 2) + " GB"), (2, "compressed", PL.toFixed(m.compressed, 2) + " GB"), (3, "cached files", PL.toFixed(m.cached, 2) + " GB"),
                (-1, "free", PL.toFixed(m.free, 2) + " GB"), (-1, "compression", ""), (-1, "gc reclaims", String(m.gcCount)),
            ]
        }
        var y = 10.0
        ctx.textAlign = .left
        ctx.font = PL.font(9.5, 500); ctx.fillStyle = C.dim; ctx.fillText("MEMORY USED", x, y)
        y += 40
        let bf = PL.font(40, 700)
        ctx.font = bf; ctx.fillStyle = SX.f4
        let uqv = Int(jsRound(used * 10))
        if MX.sq != uqv || MX.sf != bf { MX.sq = uqv; MX.sf = bf; MX.s = PL.toFixed(used, 1); MX.sw = ctx.measureText(MX.s).width }
        ctx.fillText(MX.s, x, y)
        ctx.font = PL.font(13, 500); ctx.fillStyle = C.dim; ctx.fillText(MX.tot, x + MX.sw + 8, y)
        y += 26
        y = gaugeRow(ctx, x, y, w, W, "PRESSURE", pr, MX.prs, true, false)
        y = gaugeRow(ctx, x, y, w, W, "SWAP", m.swap / m.swapTotal, MX.swp, false, swapHot())

        /* pressure history: the sim's own formula, recomputed from the recorded parts; the line takes the
           colour of the zone it is in (clipped per band), thresholds dotted. Cached + translated like the chart. */
        let ph = jsRound(clamp(H * 0.12, 46, 104))
        if H - y > ph + 200 {
            let span = self.span != 0 ? self.span : 39, frac = clamp((sim.t - pushT) / 0.25, 0, 1)
            let N = P.app.n, cnt = max(2, min(P.app.count, N))
            let spanN = Int(jsRound(span / 4))
            if MX.spanN != spanN { MX.spanN = spanN; MX.spanL = "PRESSURE · \(spanN) s" }
            ctx.font = PL.font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = .left
            ctx.fillText(MX.spanL, x, y)
            ctx.font = PL.font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = .right
            if w >= 330 { ctx.fillText("(app + wired + compressed) / total", W, y) }
            else if w >= 200 { ctx.fillText("(app+wired+compr) / total", W, y) }
            y += 9
            let y0 = y, y1 = y + ph
            let zc = [C.green, C.amber, C.pink]
            for zi in 0..<3 { let a = ZA[zi], b = ZB[zi]; ctx.fillStyle = rgbStr(zc[zi], 0.035); ctx.fillRect(x, y1 - b * ph, w, (y1 - a * ph) - (y1 - b * ph)) }
            for ti in 0..<2 { dotted(ctx, x, x + w, snap(y1 - TH2[ti] * ph), SX.c3a, 1, 2) }
            ctx.fillStyle = SX.c33; ctx.fillRect(x, snap(y1), w, 1)
            let sx = w / span, steady = cnt == N
            @inline(__always) func prAt(_ k: Int) -> Double { clamp(((P.app.get(k) + P.wired.get(k) + P.compressed.get(k)) / m.total) * 1.05) }
            if !steady || PH.tick != tick || PH.i != P.app.i || PH.x != x || PH.w != w || PH.y1 != y1 || PH.ph != ph || PH.sx != sx || PH.total != m.total {
                // steady: points at scroll offset 0 with the live point one sample right; growing: as drawn this frame
                PH.tick = steady ? tick : -1; PH.i = P.app.i; PH.x = x; PH.w = w; PH.y1 = y1; PH.ph = ph; PH.sx = sx; PH.total = m.total
                let f0 = steady ? 0 : frac, xl = steady ? x + w + sx : x + w
                if pts.count < (cnt + 1) * 2 { pts = [Double](repeating: 0, count: (cnt + 1) * 2 + 64) }
                for j in 0..<cnt {
                    let k = N - cnt + j
                    pts[j * 2] = x + w - (Double(N - 1 - k) + f0) * sx; pts[j * 2 + 1] = y1 - prAt(k) * ph
                }
                pts[cnt * 2] = xl; pts[cnt * 2 + 1] = y1 - clamp(pr) * ph
                phFill.reset(); phLine.reset()
                underPath(phFill, pts, cnt + 1, y1)
                for j in 0...cnt { if j == 0 { phLine.moveTo(pts[0], pts[1]) } else { phLine.lineTo(pts[j * 2], pts[j * 2 + 1]) } }
            }
            let d = steady ? frac * sx : 0
            ctx.save()
            ctx.beginPath(); ctx.rect(x, y0 - 2, w, ph + 3); ctx.clip()
            ctx.save(); ctx.translate(-d, 0)
            ctx.fillStyle = SX.w045; ctx.fill(phFill)
            ctx.restore()
            for zi in 0..<3 {
                let a = ZA[zi], b = ZB[zi]
                ctx.save()
                ctx.beginPath(); ctx.rect(x, y1 - b * ph - (b == 1 ? 2 : 0), w, (y1 - a * ph) - (y1 - b * ph) + (b == 1 ? 2 : 0)); ctx.clip()
                ctx.translate(-d, 0)
                ctx.strokeStyle = zc[zi]; ctx.lineWidth = 1.25; ctx.lineJoin = .round; ctx.stroke(phLine)
                ctx.restore()
            }
            ctx.restore()
            ctx.fillStyle = zoneCol(pr); ctx.fillRect(x + w - 2, y1 - clamp(pr) * ph - 1.5, 3, 3)
            ctx.font = PL.font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = .left
            ctx.fillText("75", x + 3, snap(y1 - 0.75 * ph) - 3); ctx.fillText("50", x + 3, snap(y1 - 0.5 * ph) - 3)
            y = y1 + 24
        }

        let ratio = 2.1 + 0.6 * (0.5 + 0.5 * noise1(sim.t * 0.05, 81))
        let rq = Int(jsRound(ratio * 100))
        if MX.rq != rq { MX.rq = rq; MX.rs = "×" + PL.toFixed(ratio, 2) }
        mxTab[5].v = MX.rs
        for i in 0..<mxTab.count {
            let L = mxTab[i].L, k = mxTab[i].k, v = mxTab[i].v
            if L >= 0 { swatch(ctx, x, y - 8, 10, 8, LAYERS[L], pat) }
            ctx.font = PL.font(10, 400); ctx.fillStyle = C.dim; ctx.textAlign = .left; ctx.fillText(k, x + (L >= 0 ? 16 : 0), y)
            ctx.fillStyle = C.fg; ctx.textAlign = .right; ctx.fillText(v, W, y)
            y += 16
        }
        y += 14
        if y < H - 40 {
            ctx.font = PL.font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = .left; ctx.fillText("TOP RESIDENT", x, y)
            ctx.font = PL.font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = .right; ctx.fillText("RES", W, y)
            y += 14
            let k = Int(clamp(((H - y + 6) / 13).rounded(.down), 0, 24))
            let top = topResident(k)
            let mxm = top.first?.mem ?? 1
            for i in 0..<top.count {
                let p = top[i]
                let hot = p.pid == PSEL.pid
                ctx.fillStyle = hot ? SX.c26 : SX.c1a; ctx.fillRect(x, y - 7, w, 9)
                ctx.fillStyle = hot ? topBarX : topBarXd; ctx.fillRect(x, y - 7, w * (p.mem / mxm), 9)
                ctx.font = PL.font(9.5, hot ? 700 : 400); ctx.fillStyle = hot ? SX.f4 : C.fg2; ctx.textAlign = .left; ctx.fillText(topName26[i], x + 4, y)
                ctx.fillStyle = C.dim; ctx.textAlign = .right; ctx.fillText(topPid[i], W - 54, y)
                ctx.fillStyle = C.fg; ctx.textAlign = .right; ctx.fillText(topMem[i], W - 4, y)
                y += 13
            }
        }
    }
    /// label + value + gauge (zoned) or bar; returns the next y
    private func gaugeRow(_ ctx: Ctx, _ x: Double, _ y0: Double, _ w: Double, _ W: Double, _ lab: String, _ v: Double, _ txt: String, _ zoned: Bool, _ warn: Bool) -> Double {
        let C = PL.C
        var y = y0
        ctx.font = PL.font(9.5, 500); ctx.fillStyle = C.dim; ctx.textAlign = .left; ctx.fillText(lab, x, y)
        ctx.font = PL.font(10, 700); ctx.fillStyle = zoned ? zoneCol(v) : warn ? C.amber : C.fg; ctx.textAlign = .right; ctx.fillText(txt, W, y)
        y += 7
        if zoned { gauge(ctx, x, y, w, 8, v, 3, 1) }
        else { ctx.fillStyle = SX.c1b; ctx.fillRect(x, y, w, 8); ctx.fillStyle = warn ? C.amber : SX.bc; ctx.fillRect(x, y, w * clamp(v), 8) }
        return y + 26
    }

    func setup(_ api: PanelAPI) {
        self.api = api
        cv = api.canvas()
        XH.install()
        mx = -1; my = -1
        tick = PL.sim.tick; pushT = PL.sim.t
        backfillGc()
        PL.bus.on(.gc) { [weak self] d in guard let s = self else { return }; s.marks.append(GcMark(PL.sim.tick, d.freed, false)); if s.marks.count > 24 { s.marks.removeFirst() } }
        memText()
    }
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let sim = PL.sim!
        var txt = false
        if sim.tick != tick {
            tick = sim.tick; pushT = sim.t
            let N = parts.app.n
            marks.removeAll { sim.tick - 1 - $0.tick > N + 2 }
            txt = true
        }
        if cv.dirty { cv.dirty = false; MC.tick = -1; MG.tick = -1; PH.tick = -1; MR.ok = false }
        memDraw()
        if txt { memText() }
        XH.emit("memory", xh)
    }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move: mx = e.x; my = e.y
        case .leave: mx = -1; my = -1
        default: break
        }
    }
}

// ================================================================ HOST (real telemetry)
/** real, cheap runtime probes: main run-loop lag (lateness of a 500 ms one-shot timer, re-armed like the web's
    setInterval check), frame CPU peak, launch timing (process start -> setup / first frame), bundle + Metal caps */
private enum PROBE {
    static let lagSer = Series(120, 0)
    static var lag = 0.0, lagMax = 0.0, cpuMax = 0.0
    static var started = false
    static var exp = 0.0
    static var procStart: Double? = nil                  // process start (Unix s), sysctl kinfo_proc
    static var setupMs: Double? = nil, frameMs: Double? = nil
    static var bundle: (n: Int, bytes: Double)? = nil
    static var metal: (ver: String, fam: String, tex: Int, samples: Int, workset: Double)? = nil
    static func start() {
        if started { return }
        started = true
        exp = now() + 0.5
        arm()
        // process start time: launch -> setup / first frame are measured against it
        var kp = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        if sysctl(&mib, 4, &kp, &size, nil, 0) == 0 {
            let tv = kp.kp_proc.p_starttime
            procStart = Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
        }
        if let s = procStart { setupMs = (Date().timeIntervalSince1970 - s) * 1000 }
        // bundle files (the web's resource entries): counted once
        if let url = Bundle.main.resourceURL, let en = FileManager.default.enumerator(at: Bundle.main.bundleURL, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            _ = url
            var n = 0, b = 0.0
            for case let f as URL in en {
                if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true { n += 1; b += Double(v.fileSize ?? 0) }
            }
            bundle = (n, b)
        }
        // Metal caps (taken once at boot, like the web's glCaps())
        let d = Gfx.shared.device
        let ver = d.supportsFamily(.metal3) ? "Metal 3" : "Metal 2"
        var fam = "apple"
        for (f, nm) in [(MTLGPUFamily.apple9, "apple9"), (.apple8, "apple8"), (.apple7, "apple7"), (.apple6, "apple6"), (.apple5, "apple5"), (.apple4, "apple4")] where d.supportsFamily(f) { fam = nm; break }
        let tex = d.supportsFamily(.apple3) ? 16384 : 8192
        let smp = [8, 4, 2].first { d.supportsTextureSampleCount($0) } ?? 1
        metal = (ver, fam, tex, smp, Double(d.recommendedMaxWorkingSetSize))
    }
    private static func arm() {
        let t = Timer(timeInterval: 0.5, repeats: false) { _ in
            let t = now(), lag = max(0, (t - exp) * 1000)
            PROBE.lag = PROBE.lag * 0.6 + lag * 0.4
            lagMax = max(lagMax * 0.98, lag)
            lagSer.push(lag) // raw per-sample lateness (the readout shows the smoothed value)
            exp = t + 0.5
            arm()
        }
        RunLoop.main.add(t, forMode: .common)
    }
}
private let dash = "—"
/* each v(h) returns (text, colour class, short text) — the short text is used when the column is narrow.
   Browser-only probes are swapped for their device equivalents: LONGTASK -> FRM CPU (frame CPU ms), HEAP LIM ->
   MEM LIM (app memory limit), ASSETS -> BUNDLE, WEBGL -> METAL, GL EXT -> GPU MEM, BROWSER -> MODEL; plus the
   iPad-only REFRESH (ProMotion), GPU TIME (stage GPU ms), THERMAL and LOW PWR. */
private struct HItem { let k: String; let wide: Bool; let v: (HostState) -> (String, Character, String?)
    init(_ k: String, wide: Bool = false, _ v: @escaping (HostState) -> (String, Character, String?)) { self.k = k; self.wide = wide; self.v = v } }
private func budgetMs(_ h: HostState) -> Double { 1000 / Double(max(60, h.maxFPS)) }
private let HITEMS: [HItem] = [
    HItem("GPU", wide: true) { h in h.gpu.isEmpty ? (dash, "d", nil) : (h.gpu + " · Metal", " ", nil) },
    HItem("CORES") { h in h.cores > 0 ? ("\(h.cores) logical", " ", String(h.cores)) : (dash, " ", dash) },
    HItem("DEV MEM") { h in h.physicalMemory > 0 ? (PL.bytes(h.physicalMemory, 0), " ", nil) : (dash, "d", nil) },
    HItem("VIEWPORT") { h in h.viewportW > 0 ? ("\(Int(h.viewportW))×\(Int(h.viewportH))", " ", nil) : (dash, " ", nil) },
    HItem("DPR") { h in h.dpr > 0 ? (PL.toFixed(h.dpr, 2) + "×", " ", nil) : (dash, " ", nil) },
    HItem("REFRESH") { h in ("\(h.maxFPS) Hz" + (h.maxFPS > 60 ? " · ProMotion" : ""), " ", "\(h.maxFPS) Hz") },
    HItem("LOOP LAG") { _ in ("\(PL.toFixed(PROBE.lag, 1)) ms · max \(PL.toFixed(PROBE.lagMax, 0))", PROBE.lag > 50 ? "p" : PROBE.lag > 12 ? "a" : " ", PL.toFixed(PROBE.lag, 1) + " ms") },
    HItem("FRM CPU") { h in let b = budgetMs(h); return ("\(PL.toFixed(h.cpuMs, 1)) ms · max \(PL.toFixed(PROBE.cpuMax, 0))", h.cpuMs > b ? "p" : h.cpuMs > b * 0.5 ? "a" : "g", PL.toFixed(h.cpuMs, 1) + " ms") },
    HItem("GPU TIME") { h in h.gpuMs < 0 ? (dash, "d", nil) : ("\(PL.toFixed(h.gpuMs, 1)) ms · stage", h.gpuMs > budgetMs(h) ? "a" : " ", PL.toFixed(h.gpuMs, 1) + " ms") },
    HItem("STAGE") { h in h.stageW > 0 ? ("\(h.stageW)×\(h.stageH) px", " ", "\(h.stageW)×\(h.stageH)") : ("no Metal stage", "p", nil) },
    HItem("QUALITY") { h in h.stageW > 0 ? ("\(h.quality) · \(PL.toFixed(h.stageDpr, 1))× dpr", " ", h.quality) : (dash, "d", nil) },
    HItem("HDR BUF") { h in h.stageW > 0 ? (h.hdr ? ("RGBA16F", "g", "fp16") : ("RGBA8", "a", nil)) : (dash, "d", nil) },
    HItem("MSAA") { h in h.stageW > 0 ? (h.samples > 1 ? ("\(h.samples)× samples", " ", "\(h.samples)×") : ("off", " ", "off")) : (dash, "d", nil) },
    HItem("MEM LIM") { h in h.memLimit != nil ? (PL.bytes(h.memLimit!, 1), " ", nil) : (dash, "d", nil) },
    HItem("ERRORS") { h in let e = h.errors; return (e > 0 ? "\(e) module" + (e > 1 ? "s" : "") : "0 · clean", e > 0 ? "p" : "g", String(e)) },
    HItem("NETWORK", wide: true) { h in
        guard let c = h.connType else { return ("connection info unavailable", "d", nil) }
        let ip = h.netIPv4 && h.netIPv6 ? "ipv4 + ipv6" : h.netIPv6 ? "ipv6" : h.netIPv4 ? "ipv4" : ""
        return (c + (h.netExpensive ? " · metered" : "") + (h.netConstrained ? " · low data mode" : "") + (ip.isEmpty ? "" : " · " + ip), " ", nil)
    },
    HItem("ONLINE") { h in h.online ? ("online", "g", nil) : ("offline", "p", nil) },
    HItem("BATTERY") { h in
        guard let b = h.battery else { return (dash, "d", nil) }
        let p = "\(Int(jsRound(b.level * 100)))%"
        return (p + (b.charging ? " · charging" : ""), b.level < 0.2 && !b.charging ? "a" : b.charging ? "g" : " ", p + (b.charging ? " chg" : ""))
    },
    HItem("THERMAL") { h in (h.thermal, h.thermal == "nominal" ? "g" : h.thermal == "serious" ? "a" : h.thermal == "critical" ? "p" : " ", nil) },
    HItem("LOW PWR") { h in h.lowPower ? ("on", "a", nil) : ("off", " ", nil) },
    HItem("SCREEN") { h in h.screenW > 0 ? ("\(Int(h.screenW))×\(Int(h.screenH)) · \(Int(h.nativeW))×\(Int(h.nativeH)) px", " ", "\(Int(h.screenW))×\(Int(h.screenH))") : (dash, " ", nil) },
    HItem("COLOR") { _ in let g = UIScreen.main.traitCollection.displayGamut == .P3 ? "P3" : "sRGB"; return ("24-bit \(g)", " ", "24b \(g)") },
    HItem("BOOT") { _ in
        guard let f = PROBE.frameMs, let s = PROBE.setupMs else { return (dash, "d", nil) }
        return ("setup \(PL.toFixed(s, 0)) · frame \(PL.toFixed(f, 0)) ms", " ", "\(PL.toFixed(f, 0)) ms")
    },
    HItem("BUNDLE") { _ in guard let b = PROBE.bundle else { return (dash, "d", nil) }; return ("\(b.n) file\(b.n == 1 ? "" : "s")" + (b.bytes > 0 ? " · " + PL.bytes(b.bytes, 1) : ""), " ", "\(b.n) file\(b.n == 1 ? "" : "s")") },
    HItem("METAL") { _ in guard let g = PROBE.metal else { return (dash, "d", nil) }; return ("\(g.ver) · \(g.fam)", " ", g.ver) },
    HItem("MAX TEX") { _ in guard let g = PROBE.metal else { return (dash, "d", nil) }; return ("\(g.tex) px · \(g.samples)× msaa", " ", String(g.tex)) },
    HItem("GPU MEM") { _ in guard let g = PROBE.metal, g.workset > 0 else { return (dash, "d", nil) }; return (PL.bytes(g.workset, 1) + " working set", " ", PL.bytes(g.workset, 1)) },
    HItem("FONT") { _ in ("JetBrains Mono", " ", "JetBrains") },
    HItem("TIMEZONE") { h in h.tz.isEmpty ? (dash, " ", nil) : (h.tz, " ", h.tz.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") }) },
    HItem("LANGUAGE") { h in (h.lang.isEmpty ? dash : h.lang, " ", nil) },
    HItem("PLATFORM") { h in (h.platform.isEmpty ? dash : h.platform, " ", nil) },
    HItem("MODEL") { h in h.model.isEmpty ? (dash, "d", nil) : ((h.deviceName.isEmpty ? "" : h.deviceName + " · ") + h.model, " ", h.model) },
    HItem("UPTIME") { _ in (PL.hhmmss(uptime()), " ", nil) }, // same clock as the header UPTIME
    HItem("INPUT") { _ in UIDevice.current.userInterfaceIdiom == .pad ? ("coarse · multi-touch", " ", "coarse") : ("fine · 0 touch", " ", "fine") },
    HItem("MOTION") { _ in (UIAccessibility.isReduceMotionEnabled ? "reduced" : "full", " ", nil) },
    HItem("HDR DISP") { _ in UIScreen.main.potentialEDRHeadroom > 1.01 ? ("high dynamic range", "g", "HDR") : ("standard range", " ", "SDR") },
]
private struct HPos { var i: Int; var row: Int; var col: Int; var wide: Bool }
private final class HEl {
    var item = -1, row = 0, col = 0, wide = false
    var rItem = -2, rT = -10.0
    var full = "", short = "", cls: Character = " "
    var txt = "", fit = "", fitW = -1.0
}
private struct HMeter { var lab: String; var val: String; var unit: String; var ser: Series?; var kind: Int; var ref: Double?; var refLab: String; var col: Color; var sub: String }

final class HostPanel: Panel {
    var fps: Double { 20 }
    private var api: PanelAPI!
    private var cv: Canvas!
    private var mcv: Canvas! = nil                     // the meters (.hx-m canvas): redrawn on fresh samples only
    private var mdirty = true
    private var page = 0, pages: [[HPos]] = [[]], pageT0 = 0.0, hover = false
    private var els: [HEl] = []
    private var rows = 1, cols = 2, needLayout = true, pulse = 0.0, lastUp = -1.0
    private var rowH = 10.0, mH = 26.0, gridOff = false, vch = 4, colW = 0.0, gridTop = 0.0, kvTop = 0.0, gridH = 0.0
    private var errRows: [(String, String)] = [], errSig = "", errH = 0.0
    private var xhDrawn = false
    private var fk = -1, fw = -1.0, dotQ = -1
    private var pts: [Double] = []
    private var firstFrame = true

    private func hostLayout() {
        let ex = api.expanded
        let H = cv.h, W = cv.w
        rowH = ex ? 26 : 10
        cols = ex ? (W >= 1000 ? 4 : W >= 560 ? 3 : 2) : W >= 180 ? 2 : 1 // narrower: fewer columns beat truncated values
        mH = ex ? jsRound(clamp(H * 0.4, 140, 420)) : H >= 220 ? 46 : H >= 130 ? 34 : 26
        if ex {
            hostErrors() // fill the error block first so its height is real
            // tall expanded panels: give the meters whatever the key/value grid (at 36 px rows) leaves over
            var rws = 0, c = 0
            for it in HITEMS { if it.wide && cols > 1 { if c > 0 { rws += 1; c = 0 }; rws += 1 } else { c += 1; if c >= cols { c = 0; rws += 1 } } }
            if c > 0 { rws += 1 }
            let spare = H - mH - 6 - (errH + 10) - 9 - Double(rws) * 36
            if spare > 0 { mH = jsRound(min(mH + spare, H * 0.55)) }
        }
        // short rail: fewer than two key/value rows would fit, so the grid would page 1/N through one clipped
        // row. Give the whole body to the three live meters instead (all probes on expand).
        gridOff = !ex && H - mH - 6 < 20
        if gridOff { mH = H }
        mdirty = true
        var mt = Rich(); mt.dot(); mt.v("real"); mt.t(" · 2 Hz")
        var m1 = Rich(); m1.dot(); m1.v("real")
        var m2 = Rich(); m2.dot()
        if gridOff {
            pages = [[]]; page = 0; needLayout = false
            hostPage(false)
            fitMeta(api, [mt, m1, m2]); dotQ = -1
            return
        }
        let gap = ex ? 28.0 : 12
        colW = (W - Double(cols - 1) * gap) / Double(cols)
        let cw = ex ? 11 * 0.6 : 8.5 * 0.6
        vch = max(4, Int(((colW - 8.6 * cw - 2) / cw).rounded(.down)))
        gridTop = mH + 6
        gridH = H - gridTop - (ex ? errH + 10 : 0)
        kvTop = gridTop + (ex ? 9 : 0)                       // border-top 1 + padding-top 8
        let kvH = gridH - (ex ? 10 : 0)
        // rows needed for a single page; if it fits, spread rows to use the height (no paging)
        var need = 0, c0 = 0
        for it in HITEMS {
            if it.wide && cols > 1 { if c0 > 0 { need += 1; c0 = 0 }; need += 1 }
            else { c0 += 1; if c0 >= cols { c0 = 0; need += 1 } }
        }
        if c0 > 0 { need += 1 }
        if !ex && Double(need) * 10 <= kvH { rowH = min(14, (kvH / Double(need)).rounded(.down)) }
        if ex && Double(need) * 22 <= kvH { rowH = min(36, (kvH / Double(need)).rounded(.down)) }
        rows = max(1, Int(((kvH + 1) / rowH).rounded(.down)))
        // paginate (wide items take a full row)
        var pg: [[HPos]] = []
        var cur: [HPos] = [], row = 0, col = 0
        let R = rows, Cn = cols
        for i in 0..<HITEMS.count {
            let it = HITEMS[i]
            if it.wide && Cn > 1 {
                if col > 0 { row += 1; col = 0 }
                if row >= R { pg.append(cur); cur = []; row = 0 }
                cur.append(HPos(i: i, row: row, col: 0, wide: true))
                row += 1
            } else {
                if row >= R { pg.append(cur); cur = []; row = 0; col = 0 }
                cur.append(HPos(i: i, row: row, col: col, wide: false))
                col += 1; if col >= Cn { col = 0; row += 1 }
            }
        }
        if !cur.isEmpty { pg.append(cur) }
        pages = pg
        page = min(page, pages.count - 1)
        needLayout = false
        hostPage(false)
        fitMeta(api, [mt, m1, m2]); dotQ = -1
    }
    private func hostPage(_ type: Bool) {
        let pg = page < pages.count ? pages[page] : []
        while els.count < pg.count { els.append(HEl()) }
        for j in 0..<els.count {
            let E = els[j]
            if j >= pg.count { E.item = -1; continue }
            let it = pg[j]
            E.item = it.i; E.row = it.row; E.col = it.col; E.wide = it.wide
        }
        pageT0 = type ? now() : -10
    }
    private func hostValues() {
        let h = PL.sim.host, t = now()
        for j in 0..<els.count {
            let E = els[j]
            if E.item < 0 { continue }
            let it = HITEMS[E.item]
            if E.rItem != E.item || t - E.rT > 0.25 {
                let r = it.v(h)
                E.rItem = E.item; E.rT = t
                // strings derived from the probe result are built when it is re-read (4 Hz), not every frame
                E.full = r.0; E.short = r.2 ?? ""; E.cls = r.1
            }
            var full = E.full
            if !E.short.isEmpty && !it.wide && full.unicodeScalars.count > vch { full = E.short }
            let u = clamp((t - pageT0 - Double(j) * 0.035) / 0.3)
            let txt = u >= 1 ? full : full.slice(0, Int((Double(full.count) * u).rounded(.up))) + (u > 0 ? "▌" : "")
            if txt != E.txt { E.txt = txt; E.fitW = -1 }
        }
    }

    private func hostMeters() {
        let ex = api.expanded, C = PL.C, h = PL.sim.host, S = PL.sim.series
        let W = cv.w, H = mH
        if mcv == nil { mcv = Canvas(max(1, W), max(1, H), dpr: cv.dpr, label: "host meters") }
        mcv.resize(max(1, W), max(1, H), dpr: cv.dpr)
        let ctx = mcv.ctx, dpr = mcv.dpr
        @inline(__always) func snap(_ v: Double) -> Double { jsRound(v * dpr) / dpr }
        ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
        ctx.clearRect(0, 0, W, H)
        if W < 60 { return }
        let heapOK = h.memFootprint != nil
        let fps = h.fps, ms = h.frameMs
        // reference lines follow the display: 60 Hz -> 60 fps / 16.7 ms, ProMotion -> 120 fps / 8.3 ms
        let rf = Double(max(60, h.maxFPS)), budget = 1000 / rf
        var meters: [HMeter] = [
            HMeter(lab: "FPS", val: PL.toFixed(fps, 0), unit: "fps", ser: S.fps, kind: 0, ref: rf, refLab: "\(Int(rf)) fps", col: fps < rf * 0.5 ? C.pink : fps < rf * 0.833 ? C.amber : SX.f4, sub: "display loop"),
            HMeter(lab: "FRAME", val: PL.toFixed(ms, 1), unit: "ms", ser: S.frameMs, kind: 1, ref: budget, refLab: PL.toFixed(budget, 1) + " ms budget", col: ms > budget ? C.amber : SX.f4, sub: "main-thread work / frame"),
            HMeter(lab: "MEM", val: heapOK ? PL.toFixed(h.memFootprint! / 1048576, 0) : dash, unit: heapOK ? "MB" : "", ser: heapOK ? S.heap : nil, kind: 2, ref: nil, refLab: "", col: SX.f4,
                   sub: heapOK ? (h.memLimit != nil ? "app footprint · limit \(PL.bytes(h.memLimit!, 1))" : "app footprint") : "app footprint · not exposed"),
        ]
        // expanded: a 4th real probe, run-loop lag (lateness of a 500 ms timer)
        if ex { meters.append(HMeter(lab: "LOOP", val: PL.toFixed(PROBE.lag, 1), unit: "ms", ser: PROBE.lagSer, kind: 3, ref: 16.7, refLab: "1 frame", col: PROBE.lag > 50 ? C.pink : PROBE.lag > 12 ? C.amber : SX.f4, sub: W >= 1100 ? "run-loop lag · 500 ms timer" : "run-loop lag")) }
        // phone-width expanded: the four meters go 2 x 2 instead of four ~70 px slivers
        let nm = meters.count, grid2 = ex && W < 560 && nm == 4
        let gap: Double = ex ? (grid2 ? 18 : 28) : 9, ncols = grid2 ? 2 : nm, rowsN = grid2 ? 2 : 1
        let mw = (W - gap * Double(ncols - 1)) / Double(ncols), ch = (H - gap * Double(rowsN - 1)) / Double(rowsN)
        ctx.textBaseline = .alphabetic
        let xa = XH.ageFor("host")
        for (i, M) in meters.enumerated() {
            let col = i % ncols, row = i / ncols
            let x = snap(Double(col) * (mw + gap)), oy = Double(row) * (ch + gap)
            if col > 0 { ctx.fillStyle = SX.c22; ctx.fillRect(snap(x - gap / 2), oy + 1, 1, ch - 2) }
            if row > 0 && col == 0 { ctx.fillStyle = SX.c22; ctx.fillRect(0, snap(oy - gap / 2), W, 1) }
            let ser = M.ser, cnt = ser != nil ? min(ser!.count, ser!.n) : 0
            var mn = Double.infinity, mxv = -Double.infinity
            for k in 0..<cnt { let v = ser!.last(k); if v < mn { mn = v }; if v > mxv { mxv = v } }
            if cnt == 0 { mn = 0; mxv = 1 }
            let lo: Double, hi: Double
            switch M.kind {
            case 0: lo = 0; hi = max(rf * 1.1, mxv * 1.08)
            case 1: lo = 0; hi = max(budget * 1.08, mxv * 1.2)
            case 2: lo = mn * 0.92; hi = mxv * 1.06 + 0.5
            default: lo = 0; hi = max(8, mxv * 1.2)
            }
            var sx: Double, sy: Double, sw: Double, sh: Double, slots = 0.0
            if ex {
                ctx.textAlign = .left
                ctx.font = PL.font(10, 500); ctx.fillStyle = C.dim; ctx.fillText(M.lab, x, oy + 11)
                let lw = ctx.measureText(M.lab).width + 22
                ctx.font = PL.font(9, 400); ctx.fillStyle = C.faint
                if lw + ctx.measureText(M.sub).width <= mw { ctx.fillText(M.sub, x + lw, oy + 11) }
                ctx.font = PL.font(30, 700); ctx.fillStyle = M.col; ctx.fillText(M.val, x, oy + 46)
                let vw = ctx.measureText(M.val).width
                ctx.font = PL.font(11, 500); ctx.fillStyle = C.dim; ctx.fillText(M.unit, x + vw + 6, oy + 46)
                sx = x + 34; sy = oy + 60; sw = mw - 34; sh = ch - 60 - 16
                ctx.font = PL.font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = .right
                ctx.fillText(PL.toFixed(hi, hi < 20 ? 1 : 0), sx - 6, sy + 4)
                ctx.fillText(PL.toFixed(lo, lo < 20 && lo > 0 ? 1 : 0), sx - 6, sy + sh)
                ctx.textAlign = .center
                // window grows with the real samples recorded so far (min 10 s, max the 60 s ring)
                slots = cnt > 0 ? clamp(Double(cnt), 21, Double(ser!.n)) : ser != nil ? Double(ser!.n) : 120
                ctx.fillText("−\(Int(jsRound((slots - 1) / 2)))s", sx + 12, oy + ch - 2); ctx.fillText("now", sx + sw - 10, oy + ch - 2)
            } else {
                ctx.textAlign = .left
                ctx.font = PL.font(7, 500); ctx.fillStyle = C.dim; ctx.fillText(M.lab, x, 7)
                let vf: Double = H >= 30 ? 13 : 11
                ctx.font = PL.font(vf, 700); ctx.fillStyle = M.col; ctx.fillText(M.val, x, H - 3)
                let vw = ctx.measureText(M.val).width
                ctx.font = PL.font(7, 400); ctx.fillStyle = C.dim
                let uw = M.unit.isEmpty ? 0 : ctx.measureText(M.unit).width
                let tw = max(26, vw + 2 + uw)
                if vw + 2 + uw <= mw * 0.48 { ctx.fillText(M.unit, x + vw + 2, H - 3) }
                sx = x + min(mw * 0.5, tw + 5); sy = 2; sw = x + mw - sx; sh = H - 4
            }
            // frame + reference line
            ctx.fillStyle = SX.c26; ctx.fillRect(sx, snap(sy + sh), sw, 1)
            if let ref = M.ref, ref > lo && ref < hi {
                let ry = snap(sy + sh - ((ref - lo) / (hi - lo)) * sh)
                dotted(ctx, sx, sx + sw, ry, SX.c3a, 1, 2)
                if ex { ctx.font = PL.font(9, 400); ctx.fillStyle = C.faint; ctx.textAlign = .left; ctx.fillText(M.refLab, sx + 4, ry - 4) }
            }
            if cnt == 0 {
                ctx.font = PL.font(ex ? 10 : 7, 400); ctx.fillStyle = C.faint; ctx.textAlign = .center
                ctx.fillText("n/a", sx + sw / 2, sy + sh / 2 + 3)
                continue
            }
            if !ex { slots = clamp(Double(cnt), 12, clamp((sw / 1.25).rounded(.down), 16, Double(ser!.n))) }
            let m = min(cnt, Int(slots))
            let s = ser!
            if seriesPath(&pts, m, { s.last(m - 1 - $0) }, sx, sy, sw - 1, sh - 1, lo, hi, slots, 0) {
                let white = M.col == SX.f4
                strokePts(ctx, pts, m, white ? SX.d4 : M.col, ex ? 1.25 : 1, rgbStr(white ? .white : M.col, 0.07), sy + sh)
                ctx.fillStyle = M.col; ctx.fillRect(pts[(m - 1) * 2] - 1, pts[(m - 1) * 2 + 1] - 1, 2, 2)
            }
            // shared time crosshair (these are real 2 Hz samples: one slot = 0.5 s)
            if let a = xa { let xx = sx + sw - 1 - (a / 0.5) * ((sw - 1) / max(1, slots - 1)); if xx >= sx { xhLine(ctx, xx, sy, sy + sh) } }
        }
        xhDrawn = xa != nil
    }
    private func hostErrors() {
        if !api.expanded { return }
        let sig = "\(PL.errors.count):\(PL.errors.last?.label ?? "")"
        if sig == errSig { return }
        errSig = sig
        errRows = PL.errors.suffix(8).map { ($0.label, $0.message.slice(0, 160)) }
        // .hx-err: margin-top 10 · border-top 1 · padding-top 8 · .hd (15 + 4) · rows of 15 px; max-height 30 %
        errH = min(1 + 8 + 15 + 4 + 15 * Double(max(1, errRows.count)), cv.h * 0.3)
    }

    func setup(_ api: PanelAPI) {
        self.api = api
        cv = api.canvas()
        XH.install()
        PROBE.start()
        var f = Rich(); f.k("measured on this device"); f.sep(); f.v("not simulated")
        api.footRuns = f.runs   // the footer exists from the first layout
    }
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        if firstFrame { firstFrame = false; if let s = PROBE.procStart { PROBE.frameMs = (Date().timeIntervalSince1970 - s) * 1000 } }
        if cv.dirty { cv.dirty = false; needLayout = true }   // ResizeObserver(body)
        if needLayout { hostLayout() }
        let tr = now()
        let h = PL.sim.host
        let upd = h.uptime
        let fresh = upd != lastUp
        if fresh { lastUp = upd; pulse = tr; PROBE.cpuMax = max(PROBE.cpuMax * 0.98, h.cpuMs) }
        if pages.count > 1 && !hover && !api.expanded && tr - pageT0 > 5.5 {
            if pageT0 < 0 { pageT0 = tr }
            else { page = (page + 1) % pages.count; hostPage(true) }
        }
        if fresh || mdirty || xhDrawn || XH.ageFor("host") != nil { mdirty = false; hostMeters() }
        hostValues()
        hostErrors()
        draw()
        // meta: live pulse + sample rate; footer: provenance + page
        let pu = clamp(1 - (tr - pulse) / 0.45)
        let oq = Int(jsRound((0.22 + 0.78 * pu) * 100))
        if oq != dotQ, let runs = api.metaRuns, !runs.isEmpty, runs[0].box > 0 { dotQ = oq; api.metaRuns![0].color = PL.C.green.alpha(Double(oq) / 100) }
        let np = pages.count
        // the footer only changes with the page (or the footer width): re-fit it only then
        let fkv = np * 1000 + page, fwv = api.bodyW
        if fk != fkv || fw != fwv {
            fk = fkv; fw = fwv
            var pg = Rich(); pg.sep()
            if np > 1 { pg.k("page"); pg.t(" "); pg.v("\(page + 1)/\(np)") } else { pg.v(String(HITEMS.count)); pg.t(" "); pg.k("probes") }
            var f0 = Rich(); f0.k("measured on this device"); f0.sep(); f0.v("not simulated"); f0.add(pg)
            var f1 = Rich(); f1.k("on-device"); f1.sep(); f1.v("not simulated"); f1.add(pg)
            var f2 = Rich(); f2.v("real"); f2.add(pg)
            fitFoot(api, [f0, f1, f2])
        }
    }

    private func draw() {
        let ctx = cv.ctx, W = cv.w, H = cv.h, ex = api.expanded, C = PL.C, dpr = cv.dpr
        ctx.clearRect(0, 0, W, H)
        if let m = mcv { ctx.drawImage(m, 0, 0, Double(m.pixelWidth), Double(m.pixelHeight), 0, 0, Double(m.pixelWidth) / dpr, Double(m.pixelHeight) / dpr) }
        ctx.textBaseline = .alphabetic
        ctx.textAlign = .left
        if !gridOff {
            // .hx-kv: (expanded: border-top var(--line), padding-top 8) grid of .hx-i (8.6ch key | value)
            if ex { ctx.fillStyle = C.line; ctx.fillRect(0, gridTop, W, 1) }
            let vfs = ex ? 11.0 : 8.5, kfs = ex ? 9.5 : 7.5
            let keyW = 8.6 * vfs * 0.6
            let gap = ex ? 28.0 : 12
            let vf = PL.font(vfs, 400), kf = PL.font(kfs, 400)
            let kb = lineBase(rowH, kfs), vb = lineBase(rowH, vfs)
            ctx.save()
            ctx.beginPath(); ctx.rect(0, gridTop, W, max(0, gridH)); ctx.clip()
            for E in els where E.item >= 0 {
                let it = HITEMS[E.item]
                let x = E.wide ? 0 : Double(E.col) * (colW + gap), y = kvTop + Double(E.row) * rowH
                let iw = E.wide ? W : colW
                if y >= gridTop + gridH { continue }
                if ex { ctx.fillStyle = SX.c18; ctx.fillRect(x, y + rowH - 1, iw, 1) }
                // key: overflow hidden
                ctx.font = kf; ctx.letterSpacing = kfs * 0.06; ctx.fillStyle = C.dim
                if ctx.textWidth(it.k, kf, kfs * 0.06) > keyW { ctx.save(); ctx.beginPath(); ctx.rect(x, y, keyW, rowH); ctx.clip(); ctx.fillText(it.k, x, y + kb); ctx.restore() }
                else { ctx.fillText(it.k, x, y + kb) }
                ctx.letterSpacing = 0
                // value: ellipsis
                let vw = iw - keyW
                if E.fitW != vw {
                    E.fitW = vw
                    if ctx.textWidth(E.txt, vf) <= vw + 0.01 { E.fit = E.txt }
                    else {
                        let ell = ctx.textWidth("…", vf)
                        var out = "", w = 0.0
                        for ch in E.txt { let cw = ctx.textWidth(String(ch), vf); if w + cw + ell > vw { break }; out.append(ch); w += cw }
                        E.fit = out + "…"
                    }
                }
                ctx.font = vf
                ctx.fillStyle = E.cls == "g" ? C.green : E.cls == "p" ? C.pink : E.cls == "a" ? C.amber : E.cls == "d" ? C.dim : C.fg
                ctx.fillText(E.fit, x + keyW, y + vb)
            }
            ctx.restore()
        }
        if ex {
            // .hx-err: MODULE ERRORS · PL.errors (or the all-clear line)
            let top = gridTop + gridH + 10
            ctx.save()
            ctx.beginPath(); ctx.rect(0, top, W, errH); ctx.clip()
            ctx.fillStyle = C.line; ctx.fillRect(0, top, W, 1)
            var y = top + 9
            ctx.font = PL.font(9.5, 400); ctx.letterSpacing = 9.5 * 0.08; ctx.fillStyle = C.dim
            ctx.fillText("MODULE ERRORS · PL.errors", 0, y + lineBase(15, 9.5))
            ctx.letterSpacing = 0
            y += 15 + 4
            ctx.font = PL.font(10, 400)
            if errRows.isEmpty {
                ctx.fillStyle = C.green; ctx.fillText("no module errors · every stage module and panel is running", 0, y + lineBase(15, 10))
            } else {
                for (lab, msg) in errRows {
                    ctx.fillStyle = C.pink; ctx.fillText(lab, 0, y + lineBase(15, 10))
                    ctx.fillStyle = C.dim; ctx.fillText(msg, ctx.textWidth(lab + " ", PL.font(10, 400)), y + lineBase(15, 10))
                    y += 15
                }
            }
            ctx.restore()
        }
    }

    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move: hover = true
        case .leave: hover = false
        case .click: if pages.count > 1 { page = (page + 1) % pages.count; hostPage(true); api.invalidate() }
        default: break
        }
    }
    func expand(_ on: Bool, _ api: PanelAPI) { needLayout = true; mdirty = true; errSig = "" }
}
