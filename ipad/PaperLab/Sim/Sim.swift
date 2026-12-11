// =====================================================================
// ARGUS (iPad) — simulation: the single source of truth for every view.
// Line-for-line port of js/sim.js (same seeds, same order of random draws,
// so the 64 papers, their titles and the initial state match the web build).
// Events: see the catalogue in js/sim.js; payloads ride on `Ev` (Core/Bus.swift).
// =====================================================================
import Foundation
import QuartzCore

// ================================================================ vocabulary (PL.DATA)
enum DATA {
    static let PHASES = ["INGEST", "EXTRACT", "BUILD", "VALIDATE", "REVIEW"]
    static let PHASE_DUR: Double = 12
    static let STAGES = ["queued", "read", "extract", "build", "validate", "done"]
    static let ROLES = ["read", "build", "review", "UI"]
    static let ROLE_COLOR_HEX: [String: String] = ["read": "#b9d4c5", "build": "#e6c3c8", "review": "#e9a5b0", "UI": "#e4e4e4"]
    static let ROLE_COLOR: [String: Color] = ["read": Color(hex: "#b9d4c5"), "build": Color(hex: "#e6c3c8"), "review": Color(hex: "#e9a5b0"), "UI": Color(hex: "#e4e4e4")]
    static let ROLE_VERB: [String: String] = ["read": "read", "build": "build", "review": "check", "UI": "ui"]
    static let TASKS: [String: [String]] = [
        "read": ["load paper collection", "extract governing equation", "record boundary conditions", "attach source page links", "flag missing parameters", "retain unresolved details", "parse supplementary tables", "resolve notation conflicts"],
        "build": ["implement independent method", "prepare clean checkout", "package clean checkout", "wire shared reference scene", "port solver kernel", "vectorize inner loop", "add deterministic seeding", "freeze dependency lockfile"],
        "review": ["compare reference outputs", "review numerical stability", "check mass conservation", "load shared reference scene", "verify convergence order", "audit boundary handling", "diff against page figures", "confirm unit consistency"],
        "UI": ["render difference field", "plot residual history", "export comparison sheet", "annotate equation callouts", "layout scene thumbnails", "publish review packet"],
    ]
    static let CODE = [
        "papers = load_collection()", "eqs = extract_equations(papers)", "inputs = shared_scene()", "state = method.step(inputs)",
        "check_mass(state, reference)", "check_stability(state)", "compare_reference(state)", "attach_page_references()",
        "retain_missing_details()", "package_clean_checkout()", "grid = MACGrid(n=256, dx=1/256)", "u = advect(u, u, dt)",
        "p = solve_poisson(div(u), tol=1e-6)", "u = u - dt * grad(p)", "r = norm(u - u_ref) / norm(u_ref)", "assert r < 2.5e-3, \"residual\"",
        "log.scene(idx, r, cfl=dt*umax/dx)", "cfg = paper.settings(page=7)", "seed_everything(1337)", "emit(\"review\", method.id)",
    ]
    static let EQUATIONS: [(String, String)] = [
        ("MASS CONSERVATION", "∂ρ/∂t + ∇·(ρu) = 0"),
        ("REFERENCE RESIDUAL", "r = ‖u − u_ref‖₂"),
        ("STABILITY CHECK", "Δt ≤ C · Δx / max|u|"),
        ("INCOMPRESSIBILITY", "∇·u = 0"),
        ("MOMENTUM", "∂u/∂t + (u·∇)u = −∇p/ρ + ν∇²u"),
        ("PRESSURE PROJECTION", "∇²p = (ρ/Δt) ∇·u*"),
        ("SEMI-LAGRANGIAN", "φⁿ⁺¹(x) = φⁿ(x − uΔt)"),
        ("KINETIC ENERGY", "E = ½ ∫ ρ|u|² dx"),
        ("VORTICITY", "ω = ∇ × u"),
        ("ATTENTION", "softmax(QKᵀ / √d) V"),
        ("OBJECTIVE", "L = 𝔼‖f_θ(x) − y‖² + λ‖θ‖²"),
        ("UPDATE RULE", "θ ← θ − η ∇_θ L"),
        ("CONVERGENCE ORDER", "p = log(e₁/e₂) / log 2"),
        ("CURRENT INDEX", "M05 · scene 14 / 28"),
    ]
    static let METHODS = ["semi_lagrangian", "mac_projection", "flip_pic", "sph_kernel", "vorticity_conf", "multigrid_poisson", "level_set", "apic_transfer", "xpbd_constraint", "mpm_stress", "neural_projection"]
    static let ROUTES = ["equation", "settings", "inputs", "assumpt.", "page refs", "missing"]
    static let ROUTE_COLS = ["PAPER", "EXTRACT", "CODE", "CHECK"]
    static let ROUTE_VERBS = ["extract", "attach", "inspect"]
    static let T_ADJ = ["Stable", "Implicit", "Adaptive", "Sparse", "Differentiable", "Neural", "Conservative", "Lagrangian", "Spectral", "Hierarchical", "Unconditionally Stable", "Energy-Preserving", "Monotone", "Fast", "Robust", "Particle-Based"]
    static let T_NOUN = ["Advection", "Pressure Projection", "Vortex Sheets", "Fluid Solvers", "Level Sets", "Kernel Estimators", "Constraint Dynamics", "Material Point Methods", "Poisson Solvers", "Surface Tracking", "Flow Maps", "Contact Handling", "Smoke Simulation", "Elastoplasticity", "Neural Fields", "Turbulence Closures"]
    static let T_TAIL = ["on Sparse Grids", "at Scale", "for Interactive Graphics", "with Guaranteed Convergence", "in Curved Domains", "via Learned Operators", "for Thin Features", "with Adaptive Time Stepping", "on GPUs", "without Numerical Dissipation", "for Coupled Solids", "in Real Time"]
    static let FIELDS = ["fluids", "rendering", "geometry", "optim", "learning", "solids", "acoustics", "numerics"]
    static let VENUES = ["SIGGRAPH", "TOG", "JCP", "NeurIPS", "ICML", "CVPR", "SCA", "EG", "ICLR", "SIAM J."]
    static let PROCS: [(String, String)] = [
        ("kernel_task", "root"), ("launchd", "root"), ("WindowServer", "_windowserver"), ("claude", "lab"), ("claude", "lab"), ("claude", "lab"),
        ("node", "lab"), ("node", "lab"), ("python3", "lab"), ("python3", "lab"), ("python3", "lab"), ("pytest", "lab"), ("ipykernel", "lab"),
        ("cargo", "lab"), ("rustc", "lab"), ("clang", "lab"), ("ld64", "lab"), ("ffmpeg", "lab"), ("git", "lab"), ("rg", "lab"),
        ("Chrome Helper (GPU)", "lab"), ("Chrome Helper (Renderer)", "lab"), ("mds_stores", "root"), ("mdworker_shared", "lab"),
        ("postgres", "_postgres"), ("redis-server", "lab"), ("uvicorn", "lab"), ("nginx", "_www"), ("docker-vmm", "lab"), ("containerd", "root"),
        ("coreaudiod", "_coreaudiod"), ("bluetoothd", "root"), ("syslogd", "root"), ("cfprefsd", "lab"), ("trustd", "root"), ("nsurlsessiond", "lab"),
        ("tensorboard", "lab"), ("jupyter-lab", "lab"), ("ollama", "lab"), ("sshd", "root"), ("zsh", "lab"), ("tmux", "lab"),
    ]
    static let SPAWNABLE = ["pytest-worker", "python3", "clang", "rustc", "node", "git", "ffmpeg", "rg", "cc1plus", "nvcc", "make", "ld64", "esbuild", "tsc"]
    static let HOSTS = ["export.arxiv.org:443", "github.com:443", "pypi.org:443", "files.pythonhosted.org:443", "registry.npmjs.org:443", "10.0.4.12:5432", "10.0.4.17:6379", "127.0.0.1:8080", "127.0.0.1:6006", "10.0.7.3:9000", "doi.org:443", "zenodo.org:443", "huggingface.co:443", "10.0.4.21:22"]
    static let WORDS: [String] = ("the residual drops below tolerance after projection so the reference scene matches within the reported error band we keep the " +
        "boundary handling from page seven and note that the paper omits the damping constant which we retain as an unresolved detail the solver " +
        "is second order in space and first order in time consistent with the stated convergence plot mass is conserved to machine precision " +
        "except near the free surface where the level set reinitialization introduces a small drift flagged for further review").components(separatedBy: " ")
    static let GPU_NAME = "H100 SXM5", GPU_MEM: Double = 80, GPU_SM = 132, GPU_POWER_CAP: Double = 700
    static let LAN_IP = "10.0.4.37"
}

// ================================================================ state types
final class Paper {
    let i: Int
    let id: String
    let title: String
    let short: String
    let arxiv: String
    let field: String
    let venue: String
    let year: Int, pages: Int, eqs: Int, figs: Int, refs: Int
    var stage: Int
    var status: String
    var result: String?          // nil | "match" | "review"
    var progress: Double
    var agent: Int = -1
    var method: Int
    var scene: Int
    var hue: Int                 // 0 white, 1 pink, 2 green, 3 lavender
    var residual: Double
    var version: Int = 1
    var touched: Double = 0
    init(i: Int, id: String, title: String, arxiv: String, field: String, venue: String, year: Int, pages: Int, eqs: Int, figs: Int, refs: Int,
         stage: Int, result: String?, method: Int, scene: Int, hue: Int, residual: Double) {
        self.i = i; self.id = id; self.title = title
        self.short = title.split(separator: " ").prefix(3).joined(separator: " ")
        self.arxiv = arxiv; self.field = field; self.venue = venue; self.year = year; self.pages = pages; self.eqs = eqs; self.figs = figs; self.refs = refs
        self.stage = stage; self.status = DATA.STAGES[stage]; self.result = result; self.progress = Double(stage) / 5
        self.method = method; self.scene = scene; self.hue = hue; self.residual = residual
    }
}

final class Agent {
    let i: Int
    let id: String
    let role: String
    let color: Color
    var state = "idle"           // "idle" | "dispatch" | "working" | "blocked"
    var progress = 0.0
    var paper = -1
    var task = ""
    var dur = 1.5
    var travel = 1.5
    var t0 = 0.0
    var wait: Double
    var jobs = 0
    var tokens: Double
    var rate = 0.0
    var cpu = 0.0
    let history = Series(48, 0)
    init(i: Int, role: String, wait: Double, tokens: Double) {
        self.i = i; self.id = PL.pad(i + 1); self.role = role; self.color = DATA.ROLE_COLOR[role]!; self.wait = wait; self.tokens = tokens
    }
}

final class Method {
    let i: Int
    let id: String
    let name: String
    var cells: [Double]
    var kind: [Int]              // 0 empty, 1 partial, 2 match, 3 mismatch
    var state: String            // "match" | "review"
    var score = 0.0
    var flash = [Double](repeating: 0, count: 14)
    init(i: Int, cells: [Double], kind: [Int], state: String) { self.i = i; id = "M" + PL.pad(i + 1); name = DATA.METHODS[i]; self.cells = cells; self.kind = kind; self.state = state }
}

final class Proc {
    var pid: Int
    let name: String
    let user: String
    var cpu = 0.0
    var base: Double
    var mem = 0.0, memRaw = 0.0, memBase = 0.0
    var thr: Int
    var state = "S"
    var time: Double
    var prio: Int
    var born = 0.0
    var ttl = 0.0
    let spark = Series(30, 0)
    var want = 0.0
    var args: String? = nil      // real mode: shown as the command line (else derived from the name)
    init(pid: Int, name: String, user: String, base: Double, thr: Int, time: Double, prio: Int) {
        self.pid = pid; self.name = name; self.user = user; self.base = base; self.thr = thr; self.time = time; self.prio = prio
    }
}

final class CPUCore {
    let id: Int
    let kind: String             // "E" | "P"
    var load: Double
    var target = 0.2
    var freq = 0.0
    let hist = Series(64, 0)
    init(id: Int, kind: String, load: Double) { self.id = id; self.kind = kind; self.load = load }
}

final class MemState {
    var total = 64.0, app = 21.4, wired = 4.1, compressed = 2.6, cached = 14.8, free = 21.1, swap = 0.9, swapTotal = 4.0, pressure = 0.31
    var gcCount = 0
}

final class GPUState {
    var name = DATA.GPU_NAME
    var memTotal = DATA.GPU_MEM, memUsed = 51.2, util = 0.6, temp = 61.0, power = 410.0, powerCap = DATA.GPU_POWER_CAP
    var clock = 1755.0, memClock = 2619.0
    var sm = [Double](repeating: 0, count: DATA.GPU_SM)
    var smT = [Double](repeating: 0, count: DATA.GPU_SM)
    var fan = 0.42, tensor = 0.55
    var batch = false, batchLeft = 0.0, throttle = false, hot = false
}

final class Conn {
    let proto: String
    var local: String
    var remote: String
    var state: String
    var left: Double
    var rx = 0.0, tx = 0.0
    var total = 0.0              // real mode: bytes rx + tx since boot (interface counters)
    var w: Double
    init(proto: String, local: String, remote: String, state: String, left: Double, w: Double) { self.proto = proto; self.local = local; self.remote = remote; self.state = state; self.left = left; self.w = w }
}

final class NetState {
    var rx = 0.0, tx = 0.0, rxTotal = 3.1e9, txTotal = 0.82e9
    var pkts = 0.0, drops = 0
    var conns: [Conn] = []
}

final class ModelState {
    var name = "claude-opus-5-5"
    var tps = 0.0, total = 18.4e6, ctxUsed = 86000.0, ctxMax = 200000.0, cacheHit = 0.72, ttft = 410.0, cost = 41.22
    var stream: [String] = []
    var streamText = ""
    var reqs = 0
    var inflight = 0
    var acc = 0.0
}

final class TrainState {
    var step = 12400, epoch = 7
    var lr = 3e-4, loss = 0.92, valLoss = 1.02, gradNorm = 1.1, bestVal = 1.0, tokensSeen = 2.1e9
    var run = "neural_projection/v3"
}

final class AttnState {
    let L = 12, H = 12
    var v = [Double](repeating: 0, count: 144)
    var tgt = [Double](repeating: 0, count: 144)
    var focus = (l: 5, h: 3)
}

final class LatencyState {
    var samples = [Double](repeating: 0, count: 800)
    var labels = [String](repeating: "", count: 800)   // real mode: probe target per sample
    var fails = 0                                       // real mode: probes that timed out / failed
    var n = 0
    var p50 = 0.0, p95 = 0.0, p99 = 0.0, max = 0.0
    let slo = 300.0
    var hist = [Double](repeating: 0, count: 48)
    var histMax = 1.0
    let bins = 48
    let binMax = 600.0
    var stall = 0.0
    var breach = false
    var breaches = 0
}

/// real device telemetry, written by the app shell (the web build's browser telemetry)
final class HostState {
    var fps = 60.0, frameMs = 16.7
    var cpuMs = 0.0, gpuMs = -1.0                  // this app's CPU / GPU ms per frame
    var memFootprint: Double? = nil                // bytes (task_vm_info phys_footprint)
    var memLimit: Double? = nil                    // bytes (os_proc_available_memory + footprint)
    var physicalMemory: Double = Double(ProcessInfo.processInfo.physicalMemory)
    var cores = ProcessInfo.processInfo.activeProcessorCount
    var dpr = 2.0
    var screenW = 0.0, screenH = 0.0, nativeW = 0.0, nativeH = 0.0
    var viewportW = 0.0, viewportH = 0.0
    var maxFPS = 60
    var tz = TimeZone.current.identifier
    var lang = Locale.preferredLanguages.first ?? "en"
    var platform = ""                              // e.g. "iPadOS 18.2"
    var model = ""                                 // e.g. "iPad16,5"
    var deviceName = ""
    var online = true
    var connType: String? = nil
    var netExpensive = false, netConstrained = false, netIPv4 = false, netIPv6 = false   // NWPath details (HOST · NETWORK)
    var thermal = "nominal"                        // nominal | fair | serious | critical
    var lowPower = false
    var battery: (level: Double, charging: Bool)? = nil
    var uptime = 0.0, pageUptime = 0.0
    var gpu = ""
    var stageW = 0, stageH = 0
    var stageDpr = 2.0
    var quality = "HI"
    var hdr = true
    var samples = 0
    var errors = 0
    var orientation = "landscape"
    var layout = "dashboard"
}

struct SimStats {
    var dispatching = 0, working = 0, busy = 0, idle = 0, blocked = 0
    var papers = 64, agents = 12, methods = 11, scenes = 28, review = 4, matched = 0, flagged = 0
    var tps = 0.0
    var active = 0
}

final class FeedLine {
    let seq: String
    let verb: String
    let text: String
    let paper: Int
    var t: Double
    var u: Double
    init(seq: String, verb: String, text: String, paper: Int, t: Double, u: Double) { self.seq = seq; self.verb = verb; self.text = text; self.paper = paper; self.t = t; self.u = u }
}

struct TraceEntry {
    var t: Double
    var u: Double
    var type: String
    var label: String
    var paper: Int
    var agent: Int
}

final class SimSeries {
    let mass = Series(220, 0.5), stability = Series(220, 0.5), residual = Series(220, 0.3)
    let cpu = Series(180), mem = Series(180), rx = Series(180), tx = Series(180), gpu = Series(180), gpuTemp = Series(180, 52)
    let tps = Series(180), loss = Series(360), valLoss = Series(360), lr = Series(360), gradNorm = Series(360)
    let p50 = Series(180), p95 = Series(180), p99 = Series(180), fps = Series(120, 60), frameMs = Series(120, 16), heap = Series(120)
    let active = Series(180), throughput = Series(180)
    let memApp = Series(120, 21), memWired = Series(120, 4), memCompressed = Series(120, 2.6), memCached = Series(120, 14.8)
    subscript(_ name: String) -> Series? {
        switch name {
        case "mass": return mass; case "stability": return stability; case "residual": return residual
        case "cpu": return cpu; case "mem": return mem; case "rx": return rx; case "tx": return tx; case "gpu": return gpu; case "gpuTemp": return gpuTemp
        case "tps": return tps; case "loss": return loss; case "valLoss": return valLoss; case "lr": return lr; case "gradNorm": return gradNorm
        case "p50": return p50; case "p95": return p95; case "p99": return p99; case "fps": return fps; case "frameMs": return frameMs; case "heap": return heap
        case "active": return active; case "throughput": return throughput
        default: return nil
        }
    }
}

// ================================================================ simulation
final class Sim {
    let W = PL.WORLD
    var t = 0.0
    var tick = 0
    var seq = 31
    var ringRot = 0.0            // turntable rotation (rad). stage modules MUST use this for anything attached to the ring
    var ringSpeed = 0.0125       // rad / s
    var phase = 0
    var phaseT = 0.0             // 0..1 progress through current phase
    var phaseClock = 0.0
    var papers: [Paper] = []
    var agents: [Agent] = []
    var methods: [Method] = []
    var scenes = 28
    var feed: [FeedLine] = []    // newest last
    var trace: [TraceEntry] = [] // newest last
    var heat = [Double](repeating: 0, count: 64)          // per-paper activity 0..~2, decays
    var spectrum = [Double](repeating: 0, count: 256)     // per-angle-bin streak intensity (ring-local angle)
    var profile = [Double](repeating: 0, count: 256)      // static-ish skyline the spectrum rides on
    let series = SimSeries()
    var stats = SimStats()
    var procs: [Proc] = []
    var cores: [CPUCore] = []
    let mem = MemState()
    let gpu = GPUState()
    let net = NetState()
    let model = ModelState()
    let train = TrainState()
    let attn = AttnState()
    let latency = LatencyState()
    let host = HostState()
    var cpu = 0.0
    var indexCursor = 4
    /// real device data for the system panels (DeviceProbe); the rest of the lab stays simulated
    let real = DeviceProbe.enabled
    var cpuUsr: Double? = nil, cpuSys: Double? = nil   // real aggregate user / system split (0..1)
    var realLoad: [Double]? = nil                       // real 1 / 5 / 15 min load averages
    fileprivate var realLastT = 0.0, realThermal = "", realFree = -1.0
    fileprivate var ifPrev: [String: IfaceSample] = [:]
    fileprivate var ifTotal: [String: (rx: Double, tx: Double)] = [:]
    fileprivate var probeDown: Set<String> = []

    private let R = Mulberry32(20261014)   // dedicated stream for initial layout (stable across launches)
    private var nextPid = 412
    private var muted = false
    private var procAcc = 0.0, slowAcc = 0.0, fastAcc = 0.0, trainAcc = 0.0, annotateAcc = 2.5, logAcc = 0.0, latAcc = 0.0
    private var sortScratch = [Double](repeating: 0, count: 800)

    // ring geometry helpers
    @inline(__always) func paperAngleLocal(_ i: Int) -> Double { (Double(i) + 0.5) / Double(W.SEG) * TAU }
    @inline(__always) func paperAngle(_ i: Int) -> Double { paperAngleLocal(i) + ringRot }
    @inline(__always) func paperAtAngle(_ a: Double) -> Int { Int((wrapAngle(a - ringRot) / TAU * Double(W.SEG)).rounded(.down)) % W.SEG }

    init() {
        let R = self.R
        // ------------------------------------------------ papers
        var stageInit: [Int] = []
        for (s, n) in [(0, 9), (1, 10), (2, 10), (3, 11), (4, 8), (5, 16)] { for _ in 0..<n { stageInit.append(s) } }
        PL.shuffle(&stageInit, R)
        for i in 0..<W.SEG {
            let stage = stageInit[i]
            var adj = PL.pick(DATA.T_ADJ, R)
            let noun = PL.pick(DATA.T_NOUN, R), tail = PL.pick(DATA.T_TAIL, R)
            if noun.split(separator: " ").first.map(String.init) == adj.split(separator: " ").last.map(String.init) {
                adj = DATA.T_ADJ[(DATA.T_ADJ.firstIndex(of: adj)! + 1) % DATA.T_ADJ.count]
            }
            let title = "\(adj) \(noun) \(tail)"
            let a1 = PL.randi(19, 26, R), a2 = PL.randi(1, 12, R), a3 = PL.randi(0, 99999, R)
            let arxiv = "\(PL.pad(a1))\(PL.pad(a2)).\(PL.pad(a3, 5))"
            let field = PL.pick(DATA.FIELDS, R), venue = PL.pick(DATA.VENUES, R)
            let year = PL.randi(2016, 2026, R), pages = PL.randi(8, 36, R), eqs = PL.randi(6, 64, R), figs = PL.randi(3, 18, R), refs = PL.randi(18, 120, R)
            let result: String? = stage == 5 ? (PL.chance(0.78, R) ? "match" : "review") : nil
            let method = PL.randi(0, 10, R), scene = PL.randi(0, 27, R)
            let hue = R() < 0.82 ? 0 : PL.randi(1, 3, R)
            let residual = pow(10, PL.range(-5, -1.5, R))
            papers.append(Paper(i: i, id: "P" + PL.pad(i + 1), title: title, arxiv: arxiv, field: field, venue: venue, year: year, pages: pages, eqs: eqs, figs: figs, refs: refs,
                                stage: stage, result: result, method: method, scene: scene, hue: hue, residual: residual))
        }
        // ------------------------------------------------ agents (2 columns x 6 as in the reference)
        let roleOrder = ["read", "build", "review", "UI"]
        for i in 0..<12 {
            let wait = PL.range(0.2, 2.2, R) + Double(i) * 0.15
            let tokens = Double(PL.randi(20000, 240000, R))
            agents.append(Agent(i: i, role: roleOrder[i % 4], wait: wait, tokens: tokens))
        }
        // ------------------------------------------------ methods / reference index (11 x 14)
        for m in 0..<11 {
            let review = m >= 7
            var cells = [Double](repeating: 0, count: 14), kind = [Int](repeating: 0, count: 14)
            for s in 0..<14 {
                let r = R()
                kind[s] = review ? (r < 0.3 ? 3 : r < 0.55 ? 2 : r < 0.8 ? 1 : 0) : (r < 0.62 ? 2 : r < 0.85 ? 1 : 0)
                cells[s] = kind[s] == 2 ? PL.range(0.75, 1, R) : kind[s] == 3 ? PL.range(0.6, 1, R) : kind[s] == 1 ? PL.range(0.25, 0.5, R) : PL.range(0.04, 0.12, R)
            }
            methods.append(Method(i: m, cells: cells, kind: kind, state: review ? "review" : "match"))
        }
        // ------------------------------------------------ spectrum profile (skyline of the radial streaks)
        for b in 0..<256 {
            let a = Double(b) / 256
            let band = 0.5 + 0.5 * sin(a * TAU * 3 + 1.3) * sin(a * TAU * 7 + 0.4)
            profile[b] = clamp(0.18 + 0.55 * band + 0.35 * fbm1(a * 40, 7) + 0.15 * (R() - 0.5), 0.05, 1)
        }
        // ------------------------------------------------ processes
        for (n, u) in DATA.PROCS { procs.append(mkProc(n, u, nil)) }
        procs.first { $0.name == "kernel_task" }!.base = 9
        procs.first { $0.name == "WindowServer" }!.base = 14
        for p in procs where p.name == "claude" { p.base = 22; setMem(p, Double(PL.randi(380, 900, R))) }
        for p in procs where p.name == "python3" { p.base = 35; setMem(p, Double(PL.randi(800, 6200, R))) }
        // ------------------------------------------------ cpu cores (the real count of this device)
        let nCores = Int(clamp(Double(ProcessInfo.processInfo.activeProcessorCount), 4, 32))
        let eCores = nCores >= 8 ? iround(Double(nCores) / 4) : 0
        for c in 0..<nCores { cores.append(CPUCore(id: c, kind: c < eCores ? "E" : "P", load: PL.range(0.05, 0.4, R))) }
        // ------------------------------------------------ gpu
        gpu.batchLeft = PL.range(35, 70, R)
        for k in 0..<DATA.GPU_SM { gpu.sm[k] = R(); gpu.smT[k] = R() }
        // ------------------------------------------------ network
        for (k, h) in DATA.HOSTS.prefix(11).enumerated() {
            let proto = k % 5 == 4 ? "udp" : "tcp"
            let state = (proto == "udp" || PL.chance(0.85, R)) ? "ESTAB" : PL.pick(["SYN_SENT", "TIME_WAIT", "CLOSE_WAIT"], R)
            let local = localFor(h, R)
            let left = PL.range(0.3, 6, R)
            let w = pow(R(), 2)
            net.conns.append(Conn(proto: proto, local: local, remote: h, state: state, left: left, w: w))
        }
        // ------------------------------------------------ training history
        for k in 0..<360 {
            let x = (12400 - Double(360 - k) * 25) / 12400
            let l = 0.35 + 1.6 * exp(-x * 3.2) + 0.03 * PL.gauss(R)
            series.loss.push(l)
            series.valLoss.push(l + 0.06 + 0.04 * abs(PL.gauss(R)))
            series.lr.push(3e-4 * (0.5 + 0.5 * cos(x * 1.2)))
            series.gradNorm.push(0.8 + 0.4 * R())
        }
        // ------------------------------------------------ attention 12 layers x 12 heads
        for k in 0..<144 { let v = pow(R(), 2.5); attn.v[k] = v; attn.tgt[k] = v }

        // shared pulse timing: one envelope per paper / agent / event kind
        PL.bus.on(.dispatch) { e in PL.pulse("dispatch"); PL.pulsePaper(e.paper); PL.pulseAgent(e.agent) }
        PL.bus.on(.land) { e in PL.pulse("land"); PL.pulsePaper(e.paper) }
        PL.bus.on(.complete) { e in PL.pulseAgent(e.agent) }
        PL.bus.on(.outcome) { e in PL.pulse("outcome:" + e.result); PL.pulsePaper(e.paper) }
        if real { realInit() }
    }

    // ================================================================ helpers
    private func setMem(_ p: Proc, _ mb: Double) { p.mem = mb; p.memRaw = mb; p.memBase = mb }
    /// (the web build draws every process attribute from the layout stream R, also for runtime spawns)
    private func mkProc(_ name: String, _ user: String, _ base: Double?) -> Proc {
        let r = R
        nextPid += PL.randi(3, 190, r)
        let b = base ?? pow(r.next(), 3) * 18
        let thr = PL.randi(1, 64, r)
        let time = PL.range(0, 7200, r)
        let prio = PL.pick([31, 31, 31, 46, 20, 4], r)
        let p = Proc(pid: nextPid, name: name, user: user, base: b, thr: thr, time: time, prio: prio)
        setMem(p, jsRound(pow(r.next(), 2.2) * 2600 + 6))
        return p
    }
    private func ephemeral(_ r: Mulberry32?) -> Int { PL.randi(49152, 65535, r) }
    private func localFor(_ remote: String, _ r: Mulberry32?) -> String {
        "\(remote.hasPrefix("127.") ? "127.0.0.1" : DATA.LAN_IP):\(ephemeral(r))"
    }
    private func emit(_ e: Ev) { if !muted { PL.bus.emit(e) } }
    private func trace(_ type: String, _ label: String, _ paper: Int = -1, _ agent: Int = -1) {
        trace.append(TraceEntry(t: t, u: PL.uptime(), type: type, label: label, paper: paper, agent: agent))
        if trace.count > 260 { trace.removeFirst(trace.count - 260) }
    }
    private func feedLog(_ verb: String, _ text: String, _ paper: Int = -1) {
        seq += 1
        let line = FeedLine(seq: PL.pad(seq % 1000, 3), verb: verb, text: text, paper: paper, t: t, u: PL.uptime())
        feed.append(line)
        if feed.count > 80 { feed.removeFirst() }
        var e = Ev(.log); e.line = line; e.paper = paper; e.verb = verb; e.text = text; e.seq = line.seq
        emit(e)
    }
    private func setStage(_ p: Paper, _ s: Int) {
        let from = p.status
        p.stage = s; p.status = DATA.STAGES[s]; p.progress = Double(s) / 5; p.touched = t
        var e = Ev(.status); e.paper = p.i; e.from = from; e.to = p.status
        emit(e)
        trace("status", "\(p.id) → \(p.status)", p.i)
    }

    // which paper stage each role consumes, and what it advances to
    private static let ROLE_FLOW: [String: [(Int, Int)]] = ["read": [(0, 1), (1, 2)], "build": [(2, 3), (3, 4)], "review": [(4, 5)], "UI": [(5, 5)]]
    private var candScratch: [Paper] = []

    private func pickJob(_ agent: Agent) -> Paper? {
        let flows = Sim.ROLE_FLOW[agent.role]!
        candScratch.removeAll(keepingCapacity: true)
        for p in papers where p.agent == -1 {
            for (from, _) in flows where p.stage == from { candScratch.append(p) }
        }
        if candScratch.isEmpty { return nil }
        candScratch.sort { $0.touched < $1.touched }
        let n = candScratch.count
        let k = min(n - 1, Int((pow(PL.rand(), 2) * Double(min(6, n))).rounded(.down)))
        return candScratch[k]
    }

    private func recycle() {
        let done = papers.filter { $0.stage == 5 && $0.agent == -1 && t - $0.touched > 25 }
        if done.count > 22 || (!done.isEmpty && PL.chance(0.04)) {
            let p = PL.pick(done)
            p.version += 1; p.result = nil; setStage(p, 0)
            feedLog("read", "requeue \(p.id) as v\(p.version)", p.i)
        }
    }

    // ================================================================ agent loop
    private func updateAgents(_ dt: Double) -> Int {
        var active = 0
        for a in agents {
            if a.state == "idle" {
                a.wait -= dt
                a.rate = damp(a.rate, 0, 3, dt)
                if a.wait <= 0 {
                    guard let p = pickJob(a) else { a.wait = PL.range(0.8, 2); a.state = PL.chance(0.02) ? "blocked" : "idle"; continue }
                    a.state = "dispatch"; a.paper = p.i; p.agent = a.i; a.progress = 0
                    a.task = PL.pick(DATA.TASKS[a.role]!)
                    a.travel = PL.range(1.1, 1.8)
                    a.dur = PL.range(3.5, 9.5) * (a.role == "build" ? 1.3 : 1)
                    a.t0 = t
                    var e = Ev(.dispatch); e.agent = a.i; e.paper = p.i; e.role = a.role; e.travel = a.travel
                    emit(e)
                    trace("dispatch", "\(a.id) \(a.role) → \(p.id)", p.i, a.i)
                    let verb = DATA.ROLE_VERB[a.role]!
                    feedLog(verb == "ui" ? "ui" : verb, a.task, p.i)
                }
            } else if a.state == "blocked" {
                a.wait -= dt; if a.wait <= -2.5 { a.state = "idle"; a.wait = 0.3 }
            } else if a.state == "dispatch" {
                if t - a.t0 >= a.travel {
                    a.state = "working"
                    let p = papers[a.paper]
                    heat[p.i] += 1.0; p.touched = t
                    var e = Ev(.land); e.agent = a.i; e.paper = p.i; e.role = a.role
                    emit(e)
                    trace("land", "\(p.id) ← \(a.id)", p.i, a.i)
                }
            } else if a.state == "working" {
                active += 1
                a.progress += dt / a.dur
                a.rate = damp(a.rate, 900 + 1400 * abs(noise1(t * 0.7, a.i)), 2, dt)
                a.tokens += a.rate * dt
                let p = papers[a.paper]
                heat[p.i] += dt * 0.12
                if a.progress >= 1 {
                    a.progress = 1; a.jobs += 1
                    let flow = Sim.ROLE_FLOW[a.role]!.first { $0.0 == p.stage }
                    var ok = true
                    if let flow = flow {
                        if a.role == "review" {
                            ok = PL.chance(0.8)
                            p.result = ok ? "match" : "review"
                            p.residual = ok ? pow(10, PL.range(-5.2, -3)) : pow(10, PL.range(-2.6, -1.2))
                            var e = Ev(.outcome); e.paper = p.i; e.result = p.result!
                            emit(e)
                            trace("outcome", "\(p.id) \(p.result!)", p.i, a.i)
                            touchMethod(p, ok)
                        }
                        if flow.1 != p.stage { setStage(p, flow.1) }
                    }
                    heat[p.i] += 0.6
                    var e = Ev(.complete); e.agent = a.i; e.paper = p.i; e.role = a.role; e.ok = ok
                    emit(e)
                    trace("complete", "\(a.id) done \(p.id)", p.i, a.i)
                    p.agent = -1; a.paper = -1; a.state = "idle"; a.wait = PL.range(0.4, 2.4)
                }
            }
        }
        return active
    }

    private func touchMethod(_ p: Paper, _ ok: Bool) {
        let m = methods[p.method]
        let s = p.scene % 14
        m.kind[s] = ok ? 2 : (PL.chance(0.5) ? 3 : 1)
        m.cells[s] = ok ? PL.range(0.78, 1) : PL.range(0.5, 1)
        m.flash[s] = 1
        var e = Ev(.match); e.method = m.i; e.scene = s; e.value = m.cells[s]; e.kind = m.kind[s]
        emit(e)
        // keep the "7 matched / 4 further review" story roughly stable but alive
        var mism = 0; for k in m.kind where k == 3 { mism += 1 }
        let want = mism >= 2 ? "review" : "match"
        var reviewCount = 0; for x in methods where x.state == "review" { reviewCount += 1 }
        if want != m.state {
            if want == "review" && reviewCount < 5 { m.state = "review" }
            else if want == "match" && reviewCount > 3 { m.state = "match" }
        }
    }

    /// canonical agent-state counts (see STATS in js/sim.js): every label reads these
    private func countAgents() {
        var d = 0, w = 0, i = 0, b = 0
        for a in agents {
            switch a.state { case "dispatch": d += 1; case "working": w += 1; case "blocked": b += 1; default: i += 1 }
        }
        stats.dispatching = d; stats.working = w; stats.busy = d + w; stats.idle = i; stats.blocked = b
    }

    // ================================================================ system metrics
    private func updateSystem(_ dt: Double, _ active: Int) {
        let busy = Double(active) / 12
        var tot = 0.0
        for c in cores where real {
            c.load = damp(c.load, c.target, 10, dt)
            c.freq = c.kind == "E" ? 1.0 + c.load * 1.4 : 1.4 + c.load * 3.0   // clocks are not exposed on iPadOS: estimated from load
            tot += c.load
        }
        for c in cores where !real {
            if PL.chance(dt * 1.5) {
                let r1 = PL.rand(), burst = PL.chance(0.08) ? 0.5 : 0.0, g = PL.gauss()
                c.target = clamp((c.kind == "E" ? 0.15 : 0.25) + busy * 0.6 * r1 + burst + 0.12 * g, 0.02, 1)
            }
            c.load = damp(c.load, c.target, 4, dt)
            c.freq = c.kind == "E" ? 1.0 + c.load * 1.4 : 1.4 + c.load * 3.0
            tot += c.load
        }
        cpu = tot / Double(cores.count)
        let g = gpu
        g.batchLeft -= dt
        if g.batchLeft <= 0 { g.batch.toggle(); g.batchLeft = g.batch ? PL.range(16, 26) : PL.range(55, 110); trace("gpu", g.batch ? "batch start" : "batch end") }
        let gTarget = clamp(0.35 + busy * 0.6 + 0.12 * fbm1(t * 0.3, 3) + (g.batch ? 0.3 : 0), 0.05, 0.99)
        g.util = damp(g.util, gTarget, 1.5, dt)
        g.tensor = damp(g.tensor, clamp(g.util * 0.92 + 0.06 * noise1(t * 0.9, 5)), 2, dt)
        g.power = damp(g.power, 120 + g.util * 540 + 20 * noise1(t, 9), 1, dt)
        g.temp = damp(g.temp, 36 + g.util * 46, 0.15, dt)
        g.fan = clamp((g.temp - 40) / 45)
        g.throttle = g.temp > 78
        g.clock = jsRound(1100 + g.util * 880 - max(0, g.temp - 78) * 40)
        if !g.hot && g.temp > 80 {
            g.hot = true
            var e = Ev(.alert); e.level = "warn"; e.text = "gpu \(PL.toFixed(g.temp, 0))°C · clocks throttled"
            emit(e); trace("alert", "gpu \(PL.toFixed(g.temp, 0))°C throttle")
        } else if g.hot && g.temp < 77 { g.hot = false }
        g.memUsed = damp(g.memUsed, 38 + busy * 34 + 3 * noise1(t * 0.05, 11), 0.5, dt)
        for k in 0..<g.sm.count {
            if PL.chance(dt * 3) { g.smT[k] = clamp(g.util + 0.45 * PL.gauss(), 0, 1) }
            g.sm[k] = damp(g.sm[k], g.smT[k], 6, dt)
        }
    }

    private func slowTick() {
        // 4 Hz: process table, memory, network, latency stats, attention targets
        if real {
            realTick()
            attnTick()
            series.cpu.push(cpu); series.gpu.push(gpu.util); series.gpuTemp.push(gpu.temp)
            series.active.push(Double(stats.working) / 12)
            return
        }
        let busy = Double(stats.working) / 12
        let nC = Double(cores.count)
        let budget = cpu * nC * 100 * 0.92
        var want = 0.0
        for p in procs {
            let burst = PL.chance(0.06) ? PL.range(10, 80) : 0
            p.want = max(0, p.base * (0.6 + 0.8 * busy) * (0.5 + PL.rand()) + burst)
            want += p.want
        }
        let kc = want > 0 ? budget / want : 0
        var have = 0.0
        for p in procs { p.cpu = lerp(p.cpu, min(p.want * kc, min(nC, Double(p.thr)) * 100), 0.35); have += p.cpu }
        let kh = have > 0 ? budget / have : 0
        for p in procs {
            p.cpu = min(p.cpu * kh, min(nC, Double(p.thr)) * 100)
            p.state = p.cpu > 30 ? "R" : p.cpu > 2 ? (PL.chance(0.5) ? "R" : "S") : "S"
            p.time += p.cpu / 100 * 0.25
            let mTgt = p.memBase * (0.92 + 0.16 * busy)
            p.memRaw = max(4, p.memRaw + (mTgt - p.memRaw) * 0.04 + p.memBase * 0.006 * PL.gauss())
            p.spark.push(p.cpu)
        }
        // process churn
        if PL.chance(0.22) {
            let nm = PL.pick(DATA.SPAWNABLE); let p = mkProc(nm, "lab", PL.range(20, 95))
            p.born = t; p.ttl = PL.range(3, 14); setMem(p, Double(PL.randi(20, 900)))
            procs.append(p)
            var e = Ev(.proc); e.procKind = "spawn"; e.proc = p
            emit(e)
            trace("proc", "spawn \(p.name) \(p.pid)")
        }
        var k = procs.count - 1
        while k >= 0 {
            let p = procs[k]
            if p.ttl > 0 && t - p.born > p.ttl {
                procs.remove(at: k)
                var e = Ev(.proc); e.procKind = "exit"; e.proc = p
                emit(e); trace("proc", "exit \(p.name) \(p.pid)")
            }
            k -= 1
        }
        // memory
        let m = mem
        var rawMB = 0.0; for p in procs { rawMB += p.memRaw }
        m.app = lerp(m.app, clamp(rawMB / 1024 * 0.55 + busy * 6, 6, 40), 0.2)
        m.wired = lerp(m.wired, 3.8 + 0.6 * PL.rand(), 0.1)
        m.compressed = lerp(m.compressed, clamp(m.compressed + (PL.rand() - 0.47) * 0.5, 0.4, 9), 0.5)
        m.cached = lerp(m.cached, clamp(m.cached + (PL.rand() - 0.5) * 0.8, 6, 24), 0.4)
        m.free = max(0.6, m.total - m.app - m.wired - m.compressed - m.cached)
        m.pressure = clamp((m.app + m.wired + m.compressed) / m.total * 1.05)
        let kMem = rawMB > 0 ? (m.app + 0.5 * m.wired) * 1024 / rawMB : 1
        for p in procs { p.mem = p.memRaw * kMem }
        let swapTgt = clamp(0.35 + 2.4 * max(0, m.pressure - 0.6) / 0.4, 0.2, m.swapTotal * 0.9)
        m.swap = damp(m.swap, swapTgt, m.swap < swapTgt ? 0.08 : 0.03, 0.25)
        if PL.chance(0.025) {
            let freed = PL.range(0.6, 3.2)
            m.cached = max(5, m.cached - freed); m.swap = max(0.2, m.swap - freed * 0.12); m.gcCount += 1
            if freed > 2.6 { latency.stall = max(latency.stall, 0.35) }
            var e = Ev(.gc); e.freed = freed
            emit(e); trace("gc", "reclaim \(PL.toFixed(freed, 1)) GB")
        }
        series.mem.push(1 - m.free / m.total)
        series.memApp.push(m.app); series.memWired.push(m.wired); series.memCompressed.push(m.compressed); series.memCached.push(m.cached)
        // network
        let n = net
        n.rx = max(0, (2.2e6 + busy * 14e6) * (0.5 + PL.rand()) + (PL.chance(0.08) ? PL.range(10e6, 48e6) : 0))
        n.tx = max(0, (0.4e6 + busy * 3.5e6) * (0.5 + PL.rand()) + (PL.chance(0.05) ? PL.range(4e6, 12e6) : 0))
        n.rxTotal += n.rx * 0.25; n.txTotal += n.tx * 0.25; n.pkts += jsRound((n.rx + n.tx) / 1400 * 0.25)
        if PL.chance(0.03) { n.drops += 1 }
        for c in n.conns {
            c.left -= 0.25
            if c.proto == "tcp" {
                if c.state == "ESTAB" {
                    if PL.chance(0.004) { c.state = PL.chance(0.7) ? "TIME_WAIT" : "CLOSE_WAIT"; c.left = c.state == "TIME_WAIT" ? PL.range(4, 10) : PL.range(1.5, 4) }
                } else if c.state == "SYN_SENT" {
                    if c.left <= 0 { c.state = "ESTAB"; c.left = 0 }
                } else if c.left <= 0 { c.state = "SYN_SENT"; c.left = PL.range(0.25, 1.2); c.local = localFor(c.remote, nil) }
            }
            if PL.chance(0.02) { c.w = pow(PL.rand(), 2) }
        }
        var wsum = 0.0; for c in n.conns where c.state == "ESTAB" { wsum += c.w + 0.05 }
        var crx = 0.0, ctx = 0.0
        for c in n.conns {
            let live = c.state == "ESTAB", drain = c.state == "CLOSE_WAIT"
            let share = live && wsum > 0 ? (c.w + 0.05) / wsum : 0
            c.rx = share * (0.6 + 0.8 * PL.rand())
            c.tx = live ? share * (0.6 + 0.8 * PL.rand()) : drain ? 0.004 * PL.rand() : 0
            crx += c.rx; ctx += c.tx
        }
        for c in n.conns { c.rx = crx > 0 ? n.rx * c.rx / crx : 0; c.tx = ctx > 0 ? n.tx * c.tx / ctx : 0 }
        series.rx.push(n.rx); series.tx.push(n.tx)
        latencyStats()
        attnTick()
        series.cpu.push(cpu); series.gpu.push(gpu.util); series.gpuTemp.push(gpu.temp)
        series.active.push(busy)
    }

    private func latencyStats() {
        let L = latency
        let cnt = min(L.n, L.samples.count)
        if cnt > (real ? 4 : 20) {
            for k in 0..<cnt { sortScratch[k] = L.samples[k] }
            sortScratch[0..<cnt].sort()
            L.p50 = sortScratch[cnt / 2]; L.p95 = sortScratch[Int(Double(cnt) * 0.95)]; L.p99 = sortScratch[Int(Double(cnt) * 0.99)]; L.max = sortScratch[cnt - 1]
            for b in 0..<L.bins { L.hist[b] = 0 }
            for k in 0..<cnt { L.hist[min(L.bins - 1, Int((sortScratch[k] / L.binMax * Double(L.bins)).rounded(.down)))] += 1 }
            var hm = -Double.infinity; for v in L.hist where v > hm { hm = v }; L.histMax = hm
            series.p50.push(L.p50); series.p95.push(L.p95); series.p99.push(L.p99)
            if !L.breach && L.p99 > L.slo {
                L.breach = true; L.breaches += 1
                var e = Ev(.alert); e.level = L.p99 > L.slo * 1.5 ? "crit" : "warn"; e.text = "p99 \(PL.toFixed(L.p99, 0))ms > SLO \(Int(L.slo))ms"
                emit(e); trace("alert", "p99 \(PL.toFixed(L.p99, 0))ms")
            } else if L.breach && L.p99 < L.slo * 0.85 { L.breach = false }
        }
    }

    private func attnTick() {
        // attention: drift targets, occasionally refocus
        let A = attn
        for k in 0..<144 where PL.chance(0.12) { A.tgt[k] = pow(PL.rand(), 2.6) }
        if PL.chance(0.1) { let l = PL.randi(0, 11), h = PL.randi(0, 11); A.focus = (l, h) }
        A.tgt[A.focus.l * 12 + A.focus.h] = 1
    }

    private func fastTick(_ dt: Double) {
        // 30 Hz: waveforms (validation), token stream, latency samples
        let t = self.t
        var glitch = 0.0
        for p in papers where p.agent != -1 && p.result == "review" { glitch = 1; break }
        series.mass.push(0.5 + 0.28 * fbm1(t * 1.6, 21) + 0.12 * sin(t * 5.1) * fbm1(t * 0.4, 22))
        series.stability.push(0.5 + 0.25 * fbm1(t * 1.9, 31) + (PL.chance(0.012) ? 0.35 : 0) * (0.5 + glitch))
        series.residual.push(0.45 + 0.22 * fbm1(t * 1.3, 41) + 0.1 * sin(t * 2.3) + (PL.chance(0.01) ? 0.3 : 0))
        var working = 0.0; for a in agents where a.state == "working" { working += a.rate }
        let M = model
        M.tps = damp(M.tps, working, 3, dt)
        M.total += M.tps * dt
        M.cost += M.tps * dt * 0.000015
        M.ctxUsed = clamp(M.ctxUsed + M.tps * dt * 0.08 - (PL.chance(dt * 0.05) ? 60000 : 0), 12000, M.ctxMax)
        M.cacheHit = clamp(damp(M.cacheHit, 0.7 + 0.2 * noise1(t * 0.1, 51), 0.5, dt), 0, 0.99)
        M.inflight = stats.busy
        M.acc += M.tps * dt / 18
        while M.acc >= 1 {
            M.acc -= 1
            M.stream.append(PL.pick(DATA.WORDS))
            if M.stream.count > 160 { M.stream.removeFirst(M.stream.count - 160) }
        }
        series.tps.push(M.tps)
        let L = latency
        let busy = Double(M.inflight) / 12
        let g = gpu
        if real { var thr = 0.0; for a in agents where a.state == "working" { thr += 1 }; series.throughput.push(thr); return }
        if g.throttle { L.stall = max(L.stall, clamp((g.temp - 78) / 4, 0, 1.2)) }
        if PL.chance(dt / 150) { L.stall = max(L.stall, PL.range(0.9, 1.5)) }
        L.stall *= exp(-dt / 2.2)
        for _ in 0..<3 {
            let gs = PL.gauss()
            let tail = PL.chance(0.008) ? 0.7 : 0.0
            var v = exp(log(54 + busy * 30) + 0.34 * gs + tail)
            if L.stall > 0.02 { v *= 1 + L.stall * PL.range(0.4, 2) }
            L.samples[L.n % L.samples.count] = min(v, L.binMax * 0.999); L.n += 1
        }
        var thr = 0.0; for a in agents where a.state == "working" { thr += 1 }
        series.throughput.push(thr)
    }

    private func trainTick() {
        let T = train
        T.step += 25
        if T.step % 2000 < 25 { T.epoch += 1 }
        let x = Double(T.step) / 12400
        T.lr = 3e-4 * (0.5 + 0.5 * cos(min(x, 3) * 1.2))
        let g1 = PL.gauss()
        T.loss = max(0.05, 0.35 + 1.6 * exp(-x * 3.2) + 0.03 * g1 + (PL.chance(0.01) ? 0.25 : 0))
        T.valLoss = T.loss + 0.06 + 0.04 * abs(PL.gauss())
        T.bestVal = min(T.bestVal, T.valLoss)
        T.gradNorm = max(0.1, 0.9 + 0.35 * PL.gauss())
        T.tokensSeen += 524288
        series.loss.push(T.loss); series.valLoss.push(T.valLoss); series.lr.push(T.lr); series.gradNorm.push(T.gradNorm)
    }

    private func updateSpectrum(_ dt: Double) {
        let t = self.t
        for b in 0..<256 {
            let seg = b >> 2
            let h = heat[seg] + 0.5 * (heat[(seg + 1) % 64] + heat[(seg + 63) % 64]) * 0.5
            let flicker = 0.12 * noise1(t * 2.2 + Double(b) * 0.37, 61) + 0.08 * noise1(t * 7 + Double(b), 62)
            let target = clamp(profile[b] * (0.62 + 0.38 * min(1.5, h)) + flicker + min(0.45, h * 0.25), 0.02, 1.25)
            spectrum[b] = damp(spectrum[b], target, 5, dt)
        }
    }

    // ================================================================ public: phases
    func setPhase(_ iIn: Int) {
        let i = ((iIn % 5) + 5) % 5
        phaseClock = Double(i) * DATA.PHASE_DUR + 0.001
        phaseT = 0
        if i != phase {
            phase = i
            var e = Ev(.phase); e.index = i; e.name = DATA.PHASES[i]
            emit(e); trace("phase", DATA.PHASES[i])
        }
    }

    // ================================================================ main update (called by the frame loop)
    func update(_ dt: Double) {
        if dt <= 0 { return }
        t += dt
        ringRot = (ringRot + ringSpeed * dt).truncatingRemainder(dividingBy: TAU)

        phaseClock = (phaseClock + dt).truncatingRemainder(dividingBy: DATA.PHASE_DUR * 5)
        let ph = Int((phaseClock / DATA.PHASE_DUR).rounded(.down))
        phaseT = phaseClock.truncatingRemainder(dividingBy: DATA.PHASE_DUR) / DATA.PHASE_DUR
        if ph != phase {
            phase = ph
            var e = Ev(.phase); e.index = ph; e.name = DATA.PHASES[ph]
            emit(e); trace("phase", DATA.PHASES[ph])
        }

        let decay = exp(-dt / 3.2)
        for i in 0..<W.SEG { heat[i] *= decay }
        let fd = exp(-dt * 1.4)
        for m in methods { for s in 0..<14 { m.flash[s] *= fd } }

        let active = updateAgents(dt)
        countAgents()
        updateSystem(dt, active)
        updateSpectrum(dt)

        fastAcc += dt; while fastAcc >= 1.0 / 30 { fastAcc -= 1.0 / 30; fastTick(1.0 / 30) }
        slowAcc += dt; while slowAcc >= 0.25 { slowAcc -= 0.25; slowTick(); tick += 1; if tick % 8 == 0 { recycle() } }
        trainAcc += dt; while trainAcc >= 0.2 { trainAcc -= 0.2; trainTick() }

        // ambient feed lines between dispatches
        logAcc += dt
        if logAcc > PL.range(1.1, 2.4) {
            logAcc = 0
            let role = PL.pick(DATA.ROLES)
            let p = PL.pick(papers)
            feedLog(DATA.ROLE_VERB[role]!, PL.pick(DATA.TASKS[role]!), p.i)
        }

        // attention eases toward its targets here so it stays live off-screen
        for k in 0..<144 { attn.v[k] = damp(attn.v[k], attn.tgt[k], 2.4, dt) }

        latAcc += dt
        if latAcc > 1.6 { latAcc = 0; indexCursor = (indexCursor + 1) % 11 }

        // equation callouts for the stage
        annotateAcc -= dt
        if annotateAcc <= 0 {
            annotateAcc = PL.range(4.5, 7.5)
            let hot = Array(papers.sorted { heat[$0.i] > heat[$1.i] }.prefix(8))
            let p = PL.pick(hot)
            var eq = PL.pick(DATA.EQUATIONS)
            if eq.0 == "CURRENT INDEX" { eq = ("CURRENT INDEX", "\(methods[p.method].id) · scene \(PL.pad(p.scene + 1)) / 28") }
            var e = Ev(.annotate); e.title = eq.0; e.expr = eq.1; e.paper = p.i; e.ttl = PL.range(4.5, 6.5)
            emit(e)
            trace("annotate", eq.0, p.i)
        }

        // header stats
        stats.papers = W.SEG
        stats.agents = 12
        stats.active = stats.working
        stats.methods = 11
        stats.scenes = scenes
        var rv = 0; for m in methods where m.state == "review" { rv += 1 }
        stats.review = rv
        var mt = 0, fl = 0
        for p in papers { if p.result == "match" { mt += 1 } else if p.result == "review" { fl += 1 } }
        stats.matched = mt; stats.flagged = fl
        stats.tps = model.tps
    }

    /// warm up so the first frame already looks "in flight" (fills series, staggers agents)
    func warmup(_ seconds: Double = 14) {
        let step = 1.0 / 30
        muted = true
        var s = 0.0
        while s < seconds { update(step); s += step }
        muted = false
        let T0 = t
        t = 0; phaseClock = 0.001; phase = 0
        for p in papers { p.touched = 0 }
        for p in procs where p.ttl > 0 { p.born -= T0 }
        for a in agents { a.t0 -= T0 }
        let U = PL.uptime()
        for l in feed { l.t -= T0; l.u = U + l.t }
        trace.removeAll()
        for a in agents where a.state == "dispatch" { a.state = "working" }
        countAgents()
        model.inflight = stats.busy
        phaseT = 0
    }
}

// ================================================================ real device data (DeviceProbe -> sim state)
extension Sim {
    /// replace the simulated system state with this device's: cores, threads, memory, interfaces, latency
    fileprivate func realInit() {
        let P = DeviceProbe.shared
        // cores: the real count and E / P split (Apple silicon numbers the efficiency cores first)
        if let s = P.coreLoads(), !s.loads.isEmpty {
            let n = s.loads.count
            let nE = P.eCores > 0 && P.eCores < n ? P.eCores : (n >= 8 ? iround(Double(n) / 4) : 0)
            cores = (0..<n).map { CPUCore(id: $0, kind: $0 < nE ? "E" : "P", load: s.loads[$0]) }
            for (i, c) in cores.enumerated() { c.target = s.loads[i] }
            cpu = s.loads.reduce(0, +) / Double(n)
        }
        procs.removeAll()
        // history starts at launch: no simulated past
        for ser in [series.cpu, series.mem, series.rx, series.tx, series.p50, series.p95, series.p99] { ser.reset(0) }
        for ser in [series.memApp, series.memWired, series.memCompressed, series.memCached] { ser.reset(0) }
        let L = latency
        L.n = 0; L.p50 = 0; L.p95 = 0; L.p99 = 0; L.max = 0; L.stall = 0
        for b in 0..<L.bins { L.hist[b] = 0 }
        L.histMax = 1
        net.conns.removeAll()
        net.rxTotal = 0; net.txTotal = 0; net.pkts = 0; net.drops = 0
        realLastT = 0
        realSample(initial: true)
        P.latency.start()
    }

    fileprivate func realTick() {
        if muted { return }   // the warm-up fast-forwards sim time: real history only starts in real time
        realSample(initial: false)
    }

    private func realSample(initial: Bool) {
        let P = DeviceProbe.shared
        let now = CACurrentMediaTime()
        let dt = realLastT > 0 ? clamp(now - realLastT, 0.05, 5) : 0.25
        realLastT = now
        // ------------------------------------------------ CPU
        if !initial, let s = P.coreLoads() {
            for (i, c) in cores.enumerated() where i < s.loads.count { c.target = s.loads[i] }
            cpuUsr = s.usr; cpuSys = s.sys
        }
        realLoad = P.loadAverages()
        // ------------------------------------------------ this app: process row + one row per thread
        let ths = P.threads()
        var byPid: [Int: Proc] = [:]
        for p in procs { byPid[p.pid] = p }
        let ppid = P.pid
        let app: Proc
        if let a = byPid[ppid] { app = a } else {
            app = Proc(pid: ppid, name: P.processName, user: P.userName, base: 0, thr: ths.count, time: 0, prio: 31)
            app.args = (Bundle.main.bundleIdentifier ?? "app") + " · process"
            procs.insert(app, at: 0)
        }
        var seen = Set<Int>([ppid])
        var sum = 0.0, running = false
        for t in ths {
            var pid = Int(t.tid % 100000)
            if pid == ppid { pid = (pid + 1) % 100000 }
            while seen.contains(pid) { pid = (pid + 1) % 100000 }
            seen.insert(pid)
            let p: Proc
            if let q = byPid[pid] { p = q } else {
                p = Proc(pid: pid, name: t.name, user: P.userName, base: 0, thr: 1, time: t.time, prio: t.prio)
                p.args = "tid \(t.tid)" + (t.isMain ? " · main thread" : "")
                p.born = self.t
                procs.append(p)
                if !initial {
                    var e = Ev(.proc); e.procKind = "spawn"; e.proc = p
                    emit(e); trace("proc", "spawn \(p.name) \(pid)")
                }
            }
            p.cpu = t.cpu; p.time = t.time; p.prio = t.prio; p.state = t.state; p.thr = 1
            p.mem = 0; p.memRaw = 0; p.memBase = 0
            p.spark.push(p.cpu)
            sum += t.cpu
            if t.state == "R" { running = true }
            if t.isMain { app.prio = t.prio }
        }
        var k = procs.count - 1
        while k >= 0 {
            let p = procs[k]
            if !seen.contains(p.pid) {
                procs.remove(at: k)
                if !initial { var e = Ev(.proc); e.procKind = "exit"; e.proc = p; emit(e); trace("proc", "exit \(p.name) \(p.pid)") }
            }
            k -= 1
        }
        app.cpu = sum; app.thr = ths.count; app.time = P.processCPUTime(); app.state = running ? "R" : "S"
        let fp = (Telemetry.footprint() ?? 0) / 1048576
        app.mem = fp; app.memRaw = fp; app.memBase = fp
        app.spark.push(sum)
        // ------------------------------------------------ memory
        if let v = P.vm() {
            let m = mem
            m.total = v.total; m.wired = v.wired; m.compressed = v.compressed; m.app = v.app; m.cached = v.cached; m.free = v.free
            m.swap = v.swapUsed; m.swapTotal = v.swapTotal
            m.pressure = clamp(v.level.map { 1 - $0 } ?? (m.app + m.wired + m.compressed) / max(1, m.total) * 1.05)
            // the system handed memory back (purge / compression / jetsam): the dashboard's "gc reclaim"
            if !initial && realFree >= 0 && m.free - realFree > 0.25 {
                let freed = m.free - realFree
                m.gcCount += 1
                var e = Ev(.gc); e.freed = freed
                emit(e); trace("gc", "reclaim \(PL.toFixed(freed, 1)) GB")
            }
            realFree = m.free
            if !initial {
                series.mem.push(clamp(1 - m.free / max(1, m.total)))
                series.memApp.push(m.app); series.memWired.push(m.wired); series.memCompressed.push(m.compressed); series.memCached.push(m.cached)
            }
        }
        // ------------------------------------------------ thermal state changes -> alerts
        let th = host.thermal
        if !initial && th != realThermal && !realThermal.isEmpty {
            var e = Ev(.alert); e.level = th == "critical" ? "crit" : th == "nominal" ? "info" : "warn"; e.text = "thermal state \(th)"
            emit(e); trace("alert", "thermal \(th)")
        }
        realThermal = th
        // ------------------------------------------------ network interfaces
        realNet(P, dt, initial)
        // ------------------------------------------------ latency probes
        if !initial {
            let L = latency
            for r in P.latency.drain() {
                if r.ok {
                    let i = L.n % L.samples.count
                    L.samples[i] = min(r.ms, L.binMax * 0.999); L.labels[i] = r.label; L.n += 1
                    probeDown.remove(r.label)
                } else {
                    L.fails += 1
                    if !probeDown.contains(r.label) {
                        probeDown.insert(r.label)
                        var e = Ev(.alert); e.level = "warn"; e.text = "probe \(r.label) unreachable"
                        emit(e); trace("alert", "probe \(r.label) failed")
                    }
                }
            }
            latencyStats()
        }
    }

    private func realNet(_ P: DeviceProbe, _ dt: Double, _ initial: Bool) {
        let ifs = P.interfaces()
        let n = net
        var rx = 0.0, tx = 0.0, pk = 0.0, ddrop = 0
        var rows: [(IfaceSample, Double, Double)] = []
        for f in ifs where f.hasLink {
            var drx = 0.0, dtx = 0.0, dpk = 0.0
            if let p = ifPrev[f.name] {
                drx = Double(f.ib &- p.ib); dtx = Double(f.ob &- p.ob); dpk = Double(f.ip &- p.ip) + Double(f.op &- p.op)
                let dd = f.drops &- p.drops
                if dd < 100_000 { ddrop += Int(dd) }   // some drivers leave the drop counter unset: ignore wild jumps
            }
            ifPrev[f.name] = f
            var tot = ifTotal[f.name] ?? (Double(f.ib), Double(f.ob))
            tot.rx += drx; tot.tx += dtx
            ifTotal[f.name] = tot
            if DeviceProbe.countsTraffic(f.name) {
                rx += drx; tx += dtx; pk += dpk
                if initial { n.rxTotal += tot.rx; n.txTotal += tot.tx; n.pkts += Double(f.ip) + Double(f.op) }
            }
            let active = f.up && (f.v4 != nil || f.v6 != nil) && !f.name.hasPrefix("anpi")   // addressed interfaces only
            if active && !f.name.hasPrefix("lo") { rows.append((f, drx / dt, dtx / dt)) }
        }
        n.rx = initial ? 0 : rx / dt; n.tx = initial ? 0 : tx / dt
        if !initial { n.rxTotal += rx; n.txTotal += tx; n.pkts += pk }
        if !initial { n.drops += ddrop }   // drops since launch
        // rows: one per active interface (Wi-Fi, cellular, VPN, AWDL ...), stable order
        func rank(_ s: String) -> Int { ["wifi": 0, "eth": 1, "cell": 2, "vpn": 3, "awdl": 4, "llw": 5, "ap": 6].first { $0.key == DeviceProbe.ifaceKind(s) }?.value ?? 7 }
        rows.sort { (rank($0.0.name), $0.0.name.count, $0.0.name) < (rank($1.0.name), $1.0.name.count, $1.0.name) }
        if rows.count > 10 { rows.removeLast(rows.count - 10) }
        if rows.map({ $0.0.name }) != n.conns.map({ $0.local }) {
            n.conns = rows.map { r in Conn(proto: DeviceProbe.ifaceKind(r.0.name), local: r.0.name, remote: "", state: "UP", left: 0, w: 0) }
        }
        for (k, r) in rows.enumerated() {
            let c = n.conns[k], f = r.0
            c.remote = "\(f.name)  \(f.v4 ?? f.v6 ?? "no address")"
            c.state = f.up ? "UP" : "DOWN"
            c.rx = initial ? 0 : r.1; c.tx = initial ? 0 : r.2
            let tot = ifTotal[f.name]!
            c.total = tot.rx + tot.tx
            c.w = c.rx + c.tx
        }
        if !initial { series.rx.push(n.rx); series.tx.push(n.tx) }
    }
}
