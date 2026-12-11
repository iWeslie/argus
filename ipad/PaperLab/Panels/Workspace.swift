// =====================================================================
// ARGUS (iPad) — panel 'workspace' · METHOD WORKSPACE   (port of js/panels/workspace.js)
// A code editor that writes the reproduction script for the method a BUILD
// agent is currently working on. Lines type out keystroke by keystroke at a
// block caret (bursty speed that follows the model's token rate, the odd
// typo + backspace, instant auto-indent), then the view scrolls up.
// Content cycles: method-specific kernel (per DATA.METHODS) -> the shared
// harness (DATA.CODE, in the reference's order) -> solver core with
// values from the live paper (page, scene, method id).
// Syntax tones: calls bright, args dim, numbers faint lavender, strings dim.
// meta: "method.py · M05" = method of the block being typed.
// Expanded: change gutter, current-line band, minimap, completion popup,
// status bar (Ln/Col, method, paper, scene matches). Narrow overlays (phone)
// drop the minimap; tabs, breadcrumb and status items are laid out so they
// never overlap (items that do not fit are dropped, right side first).
// =====================================================================
import Foundation

// ------------------------------------------------------------ program text
private let LIB: [String: [String]] = [
    "semi_lagrangian": [
        "def advect(q, u, dt):",
        "    x0 = grid.centers - dt * u.at(grid)",
        "    q1 = interp_cubic(q, x0)",
        "    return clamp_extrema(q1, q, x0)",
    ],
    "mac_projection": [
        "def project(u, dx, tol=1e-6):",
        "    rhs = div(u) / dx",
        "    p = pcg(laplacian(dx), rhs, tol=tol)",
        "    return u - dx * grad(p)",
    ],
    "flip_pic": [
        "def transfer(parts, grid, alpha=0.97):",
        "    g0 = p2g(parts, grid)",
        "    g1 = project(add_forces(g0, dt))",
        "    v_flip = parts.v + g2p(g1 - g0)",
        "    parts.v = lerp(g2p(g1), v_flip, alpha)",
        "    return parts",
    ],
    "sph_kernel": [
        "def W(r, h):",
        "    q = r / h",
        "    s = 8 / (pi * h**3)",
        "    return s * cubic_spline(q)",
        "rho = sum_neighbors(m * W(r_ij, h))",
        "p = k * ((rho / rho0)**7 - 1)",
    ],
    "vorticity_conf": [
        "def confine(u, eps=0.35):",
        "    w = curl(u)",
        "    n = normalize(grad(abs(w)))",
        "    return u + dt * eps * dx * cross(n, w)",
    ],
    "multigrid_poisson": [
        "def v_cycle(p, rhs, level=0):",
        "    p = smooth(p, rhs, iters=2)",
        "    r = restrict(rhs - A(p))",
        "    e = v_cycle(zeros_like(r), r, level + 1)",
        "    p = p + prolong(e)",
        "    return smooth(p, rhs, iters=2)",
    ],
    "level_set": [
        "def reinit(phi, iters=12):",
        "    s = phi / sqrt(phi**2 + dx**2)",
        "    for _ in range(iters):",
        "        phi -= dtau * s * (gnorm(phi) - 1)",
        "    return phi",
    ],
    "apic_transfer": [
        "def p2g_apic(parts, grid):",
        "    for p in parts:",
        "        w, dw = bspline(p.x - grid.nodes)",
        "        grid.mv += w * (p.v + p.C @ dx_ip)",
        "    return grid.normalize()",
    ],
    "xpbd_constraint": [
        "def solve(c, x, lam, alpha, dt):",
        "    a = alpha / dt**2",
        "    dlam = (-c.C(x) - a * lam) / (c.w + a)",
        "    x += c.grad(x) * c.inv_m * dlam",
        "    return x, lam + dlam",
    ],
    "mpm_stress": [
        "def stress(F, mu=0.4, lam=1.2):",
        "    J = det(F)",
        "    R, S = polar(F)",
        "    return 2*mu*(F - R) @ F.T + lam*(J-1)*J",
    ],
    "neural_projection": [
        "def project_nn(u, model):",
        "    d = div(u)",
        "    p = model(d[None], ckpt=\"v3\")[0]",
        "    return u - grad(p)",
        "loss = mse(div(project_nn(u)), 0)",
    ],
]
private let CORE = [
    "cfg = paper.settings(page={page})",
    "seed_everything(1337)",
    "grid = MACGrid(n={n}, dx=1/{n})",
    "u = advect(u, u, dt)",
    "p = solve_poisson(div(u), tol={tol})",
    "u = u - dt * grad(p)",
    "r = norm(u - u_ref) / norm(u_ref)",
    "assert r < 2.5e-3, \"residual\"",
    "log.scene({scene}, r, cfl=dt*umax/dx)",
    "emit(\"review\", method.id)",
]
private let KW: Set<String> = ["def", "return", "for", "in", "if", "else", "elif", "assert", "import", "from", "with", "as", "while", "not", "and", "or", "None", "True", "False", "lambda", "yield", "class", "try", "except", "raise", "pass", "is"]
private let VOCAB = ["load_collection", "load_config", "log_scene", "extract_equations", "extract_settings", "shared_scene", "shared_inputs", "step", "stage", "check_mass", "check_stability", "check_bounds", "compare_reference", "compare_figures", "attach_page_references", "retain_missing_details", "package_clean_checkout", "project", "project_nn", "pcg", "p2g", "g2p", "advect", "add_forces", "interp_cubic", "clamp_extrema", "curl", "cross", "normalize", "norm", "grad", "gnorm", "div", "det", "polar", "smooth", "solve_poisson", "seed_everything", "emit", "restrict", "prolong", "range", "sqrt", "sum_neighbors", "bspline", "mse", "model", "laplacian", "cubic_spline", "zeros_like", "v_cycle", "MACGrid", "settings", "scene", "abs"]

/* tones (rgb): fn kw id at ar nu st cm op pu */
private let T_FN = 0, T_KW = 1, T_ID = 2, T_AT = 3, T_AR = 4, T_NU = 5, T_ST = 6, T_CM = 7, T_OP = 8, T_PU = 9
private let TONE: [Color] = [
    Color(r255: 236, g255: 236, b255: 236), Color(r255: 206, g255: 206, b255: 214), Color(r255: 192, g255: 192, b255: 192), Color(r255: 184, g255: 184, b255: 184),
    Color(r255: 128, g255: 128, b255: 128), Color(r255: 158, g255: 152, b255: 208), Color(r255: 128, g255: 136, b255: 131), Color(r255: 84, g255: 84, b255: 84),
    Color(r255: 118, g255: 118, b255: 118), Color(r255: 132, g255: 132, b255: 132),
]
/* token colours: the tone with alpha (PL.rgba quantises alpha to 1/255), no string per token */
@inline(__always) private func toneCol(_ c: Int, _ a: Double) -> Color { PL.rgba(TONE[c], a) }

private struct Tok { var at: Int; var s: String; var c: Int }

/* the web build's tokenizer regex, as a scanner:
   (#.*$) | ("[^"]*"?|'[^']*'?) | (\d+\.?\d*(?:e[-+]?\d+)?) | ([A-Za-z_][A-Za-z_0-9]*) | (\s+) | ([()[\]{}]) | ([^\sA-Za-z_0-9"'#()[\]{}]+) */
@inline(__always) private func isDigit(_ c: UInt32) -> Bool { c >= 48 && c <= 57 }
@inline(__always) private func isIdStart(_ c: UInt32) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
@inline(__always) private func isIdChar(_ c: UInt32) -> Bool { isIdStart(c) || isDigit(c) }
@inline(__always) private func isSpace(_ c: UInt32) -> Bool {
    (c >= 9 && c <= 13) || c == 32 || c == 0xa0 || c == 0x1680 || (c >= 0x2000 && c <= 0x200a) || c == 0x2028 || c == 0x2029 || c == 0x202f || c == 0x205f || c == 0x3000 || c == 0xfeff
}
@inline(__always) private func isBracket(_ c: UInt32) -> Bool { c == 40 || c == 41 || c == 91 || c == 93 || c == 123 || c == 125 }
@inline(__always) private func isOpChar(_ c: UInt32) -> Bool { !isSpace(c) && !isIdChar(c) && c != 34 && c != 39 && c != 35 && !isBracket(c) }

private func tokenize(_ line: String) -> [Tok] {
    var out: [Tok] = []
    let u = Array(line.unicodeScalars)
    let n = u.count
    var depth = 0
    var prevDot = false
    var i = 0
    while i < n {
        let c = u[i].value
        let start = i
        var cls: Int
        if c == 35 { i = n; cls = T_CM }                                   // comment
        else if c == 34 || c == 39 {                                       // string (closing quote optional)
            i += 1
            while i < n && u[i].value != c { i += 1 }
            if i < n { i += 1 }
            cls = T_ST
        } else if isDigit(c) {                                             // number
            i += 1
            while i < n && isDigit(u[i].value) { i += 1 }
            if i < n && u[i].value == 46 { i += 1 }
            while i < n && isDigit(u[i].value) { i += 1 }
            if i < n && u[i].value == 101 {
                var k = i + 1
                if k < n && (u[k].value == 45 || u[k].value == 43) { k += 1 }
                if k < n && isDigit(u[k].value) { while k < n && isDigit(u[k].value) { k += 1 }; i = k }
            }
            cls = T_NU
        } else if isIdStart(c) {                                           // identifier
            i += 1
            while i < n && isIdChar(u[i].value) { i += 1 }
            cls = -1
        } else if isSpace(c) {                                             // whitespace: skipped (prev unchanged)
            while i < n && isSpace(u[i].value) { i += 1 }
            continue
        } else if isBracket(c) {
            i += 1
            cls = T_PU
            if c == 40 || c == 91 || c == 123 { depth += 1 } else { depth = max(0, depth - 1) }
        } else {
            i += 1
            while i < n && isOpChar(u[i].value) { i += 1 }
            cls = T_OP
        }
        var s = String()
        s.unicodeScalars.append(contentsOf: u[start..<i])
        if cls < 0 {
            if KW.contains(s) { cls = T_KW }
            else if i < n && u[i].value == 40 { cls = T_FN }
            else if depth > 0 { cls = T_AR }
            else if prevDot { cls = T_AT }
            else { cls = T_ID }
        }
        out.append(Tok(at: start, s: s, c: cls))
        prevDot = s == "."
    }
    return out
}

// ------------------------------------------------------------ state types
private struct Block { let p: Paper; let m: Method }   // method/paper of the block being typed
private struct QItem { let s: String; let ctx: Block }
private struct Op { var k: UInt8; var s: String; var d: Double }   // k: 0 ins · 1 wait · 2 bs · 3 nl
private let OP_INS: UInt8 = 0, OP_WAIT: UInt8 = 1, OP_BS: UInt8 = 2, OP_NL: UInt8 = 3

private final class Line {
    let num: Int, numS: String, text: String, tok: [Tok], t: Double
    init(num: Int, numS: String, text: String, tok: [Tok], t: Double) { self.num = num; self.numS = numS; self.text = text; self.tok = tok; self.t = t }
}
private final class Cur {
    let num: Int, numS: String
    let target: String
    let tgt: [Character]
    var buf = ""
    var bufLen = 0
    var ops: [Op]
    var oi = 0
    var tok: [Tok] = []
    init(num: Int, target: String, ops: [Op]) { self.num = num; numS = PL.pad(num % 1000, 3); self.target = target; tgt = Array(target); self.ops = ops }
}

private struct WSLayout {
    var ex = false, w = 1.0, h = 1.0
    var lh = 10.0, fs = 8.0, narrow = false
    var status = 0.0, mini = 0.0, tabs = 0.0, top = 0.0, bottom = 1.0
    var n = 2, margin = 1
    var cw = 5.0, gut = 30.0, codeW = 100.0
}

final class WorkspacePanel: Panel {
    // polled every display frame; drawn every frame while the listing slides up a line (eased scroll),
    // every other frame otherwise (typing / caret) — the same 30 fps cost when nothing moves
    var fps: Double { 60 }

    private var api: PanelAPI!
    private var cv: Canvas!
    private var ctx: Ctx!
    private var L: WSLayout? = nil
    private var lines: [Line] = []            // committed
    private var cur: Cur! = nil               // the line being typed
    private var queue: [QItem] = []
    private var acc = 0.0, lastKey = -1e9, scroll = 0.0, nextNum = 1
    private var block: Block? = nil
    private var landPaper = -1
    private var lastReal = 0.0, typedTotal = 0
    private let rng = PL.mulberry32(5150)
    private var bg: Color? = nil
    private var fadeGr: Gradient? = nil, fadeX = -1.0, fadeBg: Color? = nil
    private var metaId = "", metaW = -1.0, metaEx: Bool? = nil
    private var flip = false, wasSliding = false
    // per-method strings (tabs / breadcrumb), rebuilt only when the method changes
    private var tabsFor = -1
    private var tabs: [(String, Bool)] = []
    private var crumbs: [String] = []
    // status-bar right group, rebuilt only when what it shows changes
    private var stKey = (-1, -1, -1, -1, false)
    private var stRight: [(String, Double)] = []
    // completion popup: suggestions for the last buffer state
    private var cmBuf = "", cmNum = -1
    private var cmOk = false, cmStart = 0
    private var cmSugg: [String] = []

    private let cBand = Color(1, 1, 1, 0.035), cGutOld = Color(r255: 169, g255: 219, b255: 192, a: 0.16), cGreen = Color(hex: "#a9dbc0")
    private let c96 = Color(hex: "#969696"), c4c = Color(hex: "#4c4c4c"), cCaret = Color(hex: "#ececec")
    private let cTabOn = Color(1, 1, 1, 0.05), cTabLine = Color(hex: "#e8e8e8"), cTabOff = Color(1, 1, 1, 0.36), cTabDot = Color(r255: 169, g255: 219, b255: 192, a: 0.85)
    private let cRule = Color(1, 1, 1, 0.08), cCrumb = Color(1, 1, 1, 0.34)
    private let cMiniBg = Color(1, 1, 1, 0.02), cMiniEdge = Color(1, 1, 1, 0.06), cMiniView = Color(1, 1, 1, 0.05), cMiniViewL = Color(1, 1, 1, 0.18)
    private let cPop = Color(hex: "#151515"), cPopEdge = Color(hex: "#333333"), cPopSel = Color(hex: "#262626"), cPopOn = Color(hex: "#f0f0f0"), cPopOff = Color(hex: "#8a8a8a"), cPopDet = Color(hex: "#5a5a5a")

    // ------------------------------------------------------------ content
    private func pickContext() -> Block {
        let sim = PL.sim!
        var p: Paper? = landPaper >= 0 && landPaper < sim.papers.count ? sim.papers[landPaper] : nil
        landPaper = -1
        if p == nil, let a = sim.agents.first(where: { $0.role == "build" && $0.state == "working" && $0.paper >= 0 }) { p = sim.papers[a.paper] }
        if p == nil {
            let c = sim.papers.filter { $0.stage == 2 || $0.stage == 3 }
            p = c.count > 0 ? c[ifloor(rng() * Double(c.count))] : sim.papers[ifloor(rng() * 64)]
        }
        return Block(p: p!, m: sim.methods[p!.method])
    }
    private func replaceFirst(_ s: inout String, _ what: String, _ with: String) {
        if let r = s.range(of: what) { s.replaceSubrange(r, with: with) }
    }
    private func fill(_ s0: String, _ ctx: Block) -> String {
        let p = ctx.p
        var s = s0
        replaceFirst(&s, "{page}", String(1 + (p.pages * 7 + p.i) % p.pages))
        s = s.replacingOccurrences(of: "{n}", with: String([64, 128, 256, 512][p.i % 4]))
        replaceFirst(&s, "{tol}", ["1e-6", "1e-8", "5e-7"][p.i % 3])
        replaceFirst(&s, "{scene}", String(p.scene + 1))
        return s
    }
    private func refill() {
        let ctx = pickContext()
        let m = ctx.m, p = ctx.p
        var q: [QItem] = []
        let name = DATA.METHODS[m.i]
        q.append(QItem(s: "", ctx: ctx))
        q.append(QItem(s: "# \(m.id) · \(name) · \(p.id) v\(p.version)", ctx: ctx))
        for s in LIB[name] ?? LIB["semi_lagrangian"]! { q.append(QItem(s: s, ctx: ctx)) }
        q.append(QItem(s: "", ctx: ctx))
        for s in DATA.CODE.prefix(10) { q.append(QItem(s: s, ctx: ctx)) }
        // solver core: a contiguous run that changes per pass
        let k0 = ifloor(rng() * 3), k1 = min(CORE.count, k0 + 6 + ifloor(rng() * 4))
        for s in CORE[k0..<k1] { q.append(QItem(s: fill(s, ctx), ctx: ctx)) }
        queue.append(contentsOf: q)
    }

    private func makeOps(_ target: String, _ t: [Character]) -> [Op] {
        let sim = PL.sim!
        var ops: [Op] = []
        var indent = 0
        while indent < t.count && t[indent] == " " { indent += 1 }
        if indent > 0 { ops.append(Op(k: OP_INS, s: String(t[0..<indent]), d: 0.02)) }
        let cps = clamp(40 + sim.model.tps / 520, 34, 72)
        let body = t.count - indent
        let typo = body > 12 && rng() < 0.08 ? indent + 3 + ifloor(rng() * Double(body - 6)) : -1
        let keys: [Character] = Array("asdfeqrtnmiou")
        var burst = 1.0
        for i in indent..<t.count {
            if i == typo {
                let n = 1 + ifloor(rng() * 2)
                for _ in 0..<n { ops.append(Op(k: OP_INS, s: String(keys[ifloor(rng() * Double(keys.count))]), d: 0.6 / cps)) }
                ops.append(Op(k: OP_WAIT, s: "", d: 0.16 + rng() * 0.22))
                for _ in 0..<n { ops.append(Op(k: OP_BS, s: "", d: 0.055)) }
            }
            let c = t[i]
            if rng() < 0.12 { burst = 0.55 + rng() * 0.9 }
            var d = (1 / cps) * burst * (0.6 + 0.8 * rng())
            if c == " " || c == "(" || c == "=" { d *= 1.35 }
            if i > indent && (t[i - 1] == "," || t[i - 1] == "(") { d += 0.03 * rng() }
            ops.append(Op(k: OP_INS, s: String(c), d: d))
        }
        let end = target.hasPrefix("def ") || target.hasPrefix("#") ? 0.38 : target.isEmpty ? 0.12 : 0.1 + rng() * 0.2
        ops.append(Op(k: OP_WAIT, s: "", d: end))
        ops.append(Op(k: OP_NL, s: "", d: 0))
        return ops
    }
    private func nextLine() {
        if queue.isEmpty { refill() }
        let it = queue.removeFirst()
        block = it.ctx
        let num = nextNum; nextNum += 1
        let t = Array(it.s)
        cur = Cur(num: num, target: it.s, ops: makeOps(it.s, t))
    }
    private func commit() {
        let c = cur!
        lines.append(Line(num: c.num, numS: c.numS, text: c.target, tok: tokenize(c.target), t: PL.time.real))
        // cap the buffer; the scroll position shifts with it so the listing keeps easing smoothly
        let cut = lines.count - 400
        if cut > 0 { lines.removeFirst(cut); scroll = max(0, scroll - Double(cut)) }
        nextLine()
    }
    @discardableResult private func advance(_ dt: Double) -> Bool {
        acc += dt
        var guardN = 0, typed = false
        while guardN < 400 {
            guardN += 1
            let c = cur!
            if c.oi >= c.ops.count { commit(); continue }
            let op = c.ops[c.oi]
            if acc < op.d { break }
            acc -= op.d
            c.oi += 1
            if op.k == OP_INS { c.buf += op.s; c.bufLen += op.s.count; lastKey = PL.time.real; typedTotal += 1; typed = true }
            else if op.k == OP_BS { if c.bufLen > 0 { c.buf.removeLast(); c.bufLen -= 1 }; lastKey = PL.time.real; typed = true }
            else if op.k == OP_NL { commit() }
        }
        // the line being typed is re-tokenised once per frame, only when it changed
        if typed { cur.tok = tokenize(cur.buf) }
        return typed
    }
    private func prefill(_ n: Int) {
        // the editor opens mid-session: some lines already written
        for _ in 0..<n {
            if cur == nil { nextLine() }
            cur.buf = cur.target; cur.bufLen = cur.tgt.count
            commit()
        }
    }

    // ------------------------------------------------------------ layout
    private func layout() {
        let w = cv.w, h = cv.h, ex = api.expanded
        var L = WSLayout()
        L.ex = ex; L.w = w; L.h = h
        if ex {
            L.lh = clamp(h / 40, 15, 19); L.fs = clamp(L.lh * 0.66, 10.5, 12.5)
            L.narrow = w < 560
            L.status = L.narrow ? 40 : 26; L.mini = L.narrow ? 0 : clamp(jsRound(w * 0.08), 70, 120)
            L.tabs = 24; L.top = L.tabs + 4; L.bottom = h - L.status
        } else {
            L.lh = clamp(h / 11, 8.8, 13)
            L.fs = min(clamp(L.lh * 0.79, 7.4, 10), max(7, w / 47 / 0.6))
            L.lh = min(L.lh, max(8.8, L.fs * 1.5))
            L.status = 0; L.mini = 0; L.tabs = 0; L.top = 0; L.bottom = h
        }
        L.n = max(2, ifloor((L.bottom - L.top) / L.lh))
        L.margin = ex ? 3 : 1 // empty rows kept under the caret line
        ctx.font = PL.font(L.fs, 400)
        L.cw = ctx.textWidth("0000000000", PL.font(L.fs, 400)) / 10
        L.gut = ex ? 7.5 * L.cw : 6.2 * L.cw
        L.codeW = w - L.gut - (ex && L.mini > 0 ? L.mini + 16 : 0)
        self.L = L
    }

    // ------------------------------------------------------------ draw
    private func drawTokens(_ tok: [Tok], _ x: Double, _ y: Double, _ a: Double, _ cw: Double, _ maxX: Double) {
        for k in 0..<tok.count {
            let tk = tok[k]
            let px = x + Double(tk.at) * cw
            if px > maxX { break }
            ctx.fillStyle = toneCol(tk.c, a)
            ctx.fillText(tk.s, px, y)
        }
    }
    private func draw() {
        let L = self.L!
        let w = L.w, h = L.h, lh = L.lh, cw = L.cw, fs = L.fs
        let now = PL.time.real
        ctx.clearRect(0, 0, w, h)
        ctx.font = PL.font(fs, 400)
        ctx.textBaseline = .alphabetic
        ctx.textAlign = .left
        let base = lh * 0.72
        let curIdx = lines.count // virtual index of the line being typed
        let y0 = L.top
        let maxX = L.gut + L.codeW

        ctx.save()
        ctx.beginPath(); ctx.rect(0, L.top, w, L.bottom - L.top); ctx.clip()
        let first = max(0, ifloor(scroll) - 1)
        let last = min(curIdx, Int(ceil(scroll + Double(L.n))) + 1)
        if first <= last {
            for i in first...last {
                let y = y0 + (Double(i) - scroll) * lh
                if y + lh < L.top || y > L.bottom { continue }
                let isCur = i == curIdx
                let ln: Line? = isCur ? nil : lines[i]
                // fade the row that is leaving through the top
                let a = clamp((y - L.top) / lh + 1)
                if isCur && L.ex { ctx.fillStyle = cBand; ctx.fillRect(0, y, maxX, lh) }
                if L.ex && !isCur {
                    // change gutter: lines written this session
                    let age = now - ln!.t
                    ctx.fillStyle = age < 1.2 ? PL.rgba(cGreen, 0.75 * (1 - age / 1.2) + 0.2) : cGutOld
                    ctx.fillRect(L.gut - 1.6 * cw, y + 2, 2, lh - 4)
                }
                ctx.fillStyle = isCur ? PL.rgba(c96, a) : PL.rgba(c4c, a)
                ctx.fillText(isCur ? cur.numS : ln!.numS, 0, y + base)
                if isCur {
                    drawTokens(cur.tok, L.gut, y + base, 1, cw, maxX)
                    // block caret: solid while keys are landing, blinking when idle
                    let idle = now - lastKey
                    let on = idle < 0.45 || ifloor((idle - 0.45) * 1.9) % 2 == 0
                    let cx = L.gut + Double(cur.bufLen) * cw
                    if on && cx < maxX {
                        ctx.fillStyle = cCaret
                        ctx.fillRect(jsRound(cx), jsRound(y + lh * 0.12), max(2, jsRound(cw * 0.62)), jsRound(lh * 0.78))
                    }
                } else {
                    // committed lines: slightly dimmer as they age upward
                    let k = clamp(Double(curIdx - i) / Double(max(1, L.n)))
                    drawTokens(ln!.tok, L.gut, y + base, a * lerp(1, 0.72, k), cw, maxX)
                }
            }
        }
        ctx.restore()
        // lines running past the right edge fade out instead of being cut (gradient cached per layout)
        if bg == nil { bg = api.expanded ? Color(hex: "#0e0e0e") : PL.C.panel; fadeGr = nil }
        let fx = maxX - 14
        if fadeGr == nil || fadeX != maxX || fadeBg != bg {
            let gr = ctx.createLinearGradient(fx, 0, maxX, 0)
            gr.addColorStop(0, bg!.withAlpha(0)); gr.addColorStop(1, bg!.withAlpha(1))
            fadeGr = gr; fadeX = maxX; fadeBg = bg
        }
        ctx.fillGradient = fadeGr; ctx.fillRect(fx, L.top, maxX - fx + 0.5, L.bottom - L.top)

        if L.ex { drawTabs(); if L.mini > 0 { drawMinimap() }; drawStatus(); drawCompletion() }
    }

    private func drawTabs() {
        let L = self.L!
        let b = block
        if let b = b, tabsFor != b.m.i {
            tabsFor = b.m.i
            let name = DATA.METHODS[b.m.i]
            tabs = [("method.py", true), ("\(name).py", false), ("harness.py", false), ("checks.py", false), ("scene_cfg.toml", false)]
            // the breadcrumb keeps its room only when at least two tabs still fit beside it
            let id = b.m.id.lowercased()
            crumbs = ["lab / methods / \(id) / method.py", "\(id) / method.py"]
        } else if b == nil && tabsFor != -2 {
            tabsFor = -2
            tabs = [("method.py", true), ("method.py", false), ("harness.py", false), ("checks.py", false), ("scene_cfg.toml", false)]
            crumbs = []
        }
        let f = PL.font(10, 400)
        ctx.font = f
        func tabW(_ t: String) -> Double { ctx.textWidth(t, f) + 30 }
        let minTabs = tabW(tabs[0].0) + 2 + tabW(tabs[1].0)
        var crumb = ""
        for c in crumbs where ctx.textWidth(c, f) + 16 + minTabs <= L.w { crumb = c; break }
        let right = L.w - (crumb.isEmpty ? 0 : ctx.textWidth(crumb, f) + 16)
        var x = 0.0
        for (t, on) in tabs {
            let w = tabW(t)
            if x + w > right { break }
            if on { ctx.fillStyle = cTabOn; ctx.fillRect(x, 0, w, L.tabs); ctx.fillStyle = cTabLine; ctx.fillRect(x, L.tabs - 1, w, 1) }
            ctx.fillStyle = on ? cCaret : cTabOff
            ctx.fillText(t, x + 12, 16)
            if on { ctx.fillStyle = cTabDot; ctx.beginPath(); ctx.arc(x + w - 9, 12.5, 2.2, 0, Double.pi * 2); ctx.fill() }
            x += w + 2
        }
        ctx.fillStyle = cRule; ctx.fillRect(0, L.tabs, L.w, 1)
        // breadcrumb on the right
        if !crumb.isEmpty {
            ctx.textAlign = .right; ctx.fillStyle = cCrumb
            ctx.fillText(crumb, L.w, 16)
            ctx.textAlign = .left
        }
    }
    private func drawMinimap() {
        let L = self.L!
        let x0 = L.w - L.mini, w = L.mini, top = L.top, hh = L.bottom - L.top
        ctx.fillStyle = cMiniBg; ctx.fillRect(x0, top, w, hh)
        ctx.fillStyle = cMiniEdge; ctx.fillRect(x0 - 1, top, 1, hh)
        let pitch = 3.0
        let cap = ifloor(hh / pitch)
        let all = lines.count + 1
        let start = max(0, all - cap)
        let sx = (w - 10) / 48
        if start < all {
            for i in start..<all {
                let y = top + Double(i - start) * pitch
                let tok = i == lines.count ? cur.tok : lines[i].tok
                for k in 0..<tok.count {
                    let tk = tok[k], c = tk.c
                    ctx.fillStyle = toneCol(c, c == T_FN ? 0.55 : 0.32)
                    ctx.fillRect(x0 + 5 + Double(tk.at) * sx, y, max(1, Double(tk.s.unicodeScalars.count) * sx), 2)
                }
            }
        }
        // viewport
        let vy = top + (scroll - Double(start)) * pitch
        ctx.fillStyle = cMiniView
        ctx.fillRect(x0, vy, w, Double(L.n) * pitch)
        ctx.fillStyle = cMiniViewL
        ctx.fillRect(x0, vy, 1, Double(L.n) * pitch)
    }
    private func drawStatus() {
        let L = self.L!
        let y = L.h - L.status
        ctx.fillStyle = cRule; ctx.fillRect(0, y + 4, L.w, 1)
        let col = cur.bufLen + 1
        let f = PL.font(9.5, 400)
        ctx.font = f
        let left: [(String, Double)] = [("Ln \(cur.num), Col \(col)", 0.7), ("spaces: 4", 0.4), ("UTF-8", 0.4), ("LF", 0.4), ("Python 3.12", 0.5), ("\(typedTotal) keys", 0.35)]
        if let b = block {
            let m = b.m, p = b.p
            var ok = 0; for s in 0..<14 where m.kind[s] == 2 { ok += 1 }
            let key = (m.i, p.i, p.version, ok, m.state == "review")
            if key != stKey {
                stKey = key
                stRight = [("\(m.id) \(DATA.METHODS[m.i])", 0.75), ("\(p.id) v\(p.version)", 0.55), ("scenes \(ok)/14 match", m.state == "review" ? -1 : 0.55), ("ruff ok", 0.4)]
            }
        } else { stRight = [] }
        let right = stRight
        let GAP = 18.0
        func wOf(_ s: String) -> Double { ctx.textWidth(s, f) }
        // narrow: left items on the first line, right items right-aligned on a second line;
        // wide: one line, the right group keeps what fits after the left group (low-priority items drop)
        let y1 = y + 19, y2 = L.narrow ? y + 34 : y1
        var x = 0.0
        for (s, a) in left {
            if x + wOf(s) > L.w { break }
            ctx.fillStyle = Color(1, 1, 1, Float(a)); ctx.fillText(s, x, y1)
            x += wOf(s) + GAP
        }
        let limit = L.narrow ? 0 : x
        ctx.textAlign = .right
        var rx = L.w
        // drop from the right group's tail ('ruff ok' first) until the rest fits
        var keep = right.count
        func need(_ n: Int) -> Double { var s0 = -GAP; for k in 0..<n { s0 += wOf(right[k].0) + GAP }; return s0 }
        while keep > 0 && L.w - need(keep) < limit { keep -= 1 }
        var k = keep - 1
        while k >= 0 {
            let (s, a) = right[k]
            ctx.fillStyle = a < 0 ? PL.C.pink : Color(1, 1, 1, Float(a))
            ctx.fillText(s, rx, y2)
            rx -= wOf(s) + GAP
            k -= 1
        }
        ctx.textAlign = .left
    }
    private func drawCompletion() {
        // completion popup while typing a call name (we know where the line is going)
        let L = self.L!
        let c = cur!
        if c.num != cmNum || c.buf != cmBuf {
            cmNum = c.num; cmBuf = c.buf; cmOk = false
            let buf = Array(c.buf)
            // /[A-Za-z_][A-Za-z_0-9]*$/ : the trailing identifier run, starting at its first letter/underscore
            var r0 = buf.count
            while r0 > 0, let a = buf[r0 - 1].asciiValue, isIdChar(UInt32(a)) { r0 -= 1 }
            var start = r0
            while start < buf.count && !isIdStart(UInt32(buf[start].asciiValue ?? 0)) { start += 1 }
            let mLen = buf.count - start
            if start < buf.count && mLen >= 2 {
                let tg = c.tgt
                // full identifier of the target at the same position
                var e = start
                if e < tg.count, isIdStart(UInt32(tg[e].asciiValue ?? 0)) {
                    e += 1
                    while e < tg.count, let a = tg[e].asciiValue, isIdChar(UInt32(a)) { e += 1 }
                }
                let fullLen = e - start
                if fullLen > 0 && e < tg.count && tg[e] == "(" && Array(tg[0..<start]) == Array(buf[0..<start]) {
                    let full = String(tg[start..<e])
                    let pre = String(buf[start...])
                    var sugg = [full]
                    for v in VOCAB where v != full && v.hasPrefix(pre) && sugg.count < 4 { sugg.append(v) }
                    if sugg.count < 3 {
                        let p0 = pre.first!
                        for v in VOCAB where v != full && v.first == p0 && !sugg.contains(v) && sugg.count < 3 { sugg.append(v) }
                    }
                    // a full-identifier match equal to the typed run is excluded above (full[0] === m[0])
                    if full != pre { cmOk = true; cmStart = start; cmSugg = sugg }
                }
            }
        }
        if !cmOk { return }
        let start = cmStart, sugg = cmSugg
        let curRow = Double(lines.count) - scroll
        let rowH = L.lh
        // width from the real metrics: bold name + its kind / source on the right (the source is
        // dropped when the popup would not fit the code area)
        let fB = PL.font(L.fs, 700), fD = PL.font(L.fs - 1.5, 400)
        var nameW = 0.0
        for s in sugg { nameW = max(nameW, ctx.textWidth(s, fB)) }
        var det0 = "fn · method.py"
        var wd = ceil(nameW + ctx.textWidth(det0, fD) + 30)
        if wd > L.codeW { det0 = "fn"; wd = ceil(nameW + ctx.textWidth(det0, fD) + 30) }
        let x = max(0, min(L.gut + Double(start) * L.cw - 4, L.gut + L.codeW - wd))   // stays inside the code area
        let y = L.top + (curRow + 1) * L.lh + 2
        let n = Double(sugg.count)
        if y + rowH * n > L.bottom { return }
        ctx.fillStyle = cPop; ctx.fillRect(x, y, wd, rowH * n + 4)
        ctx.strokeStyle = cPopEdge; ctx.lineWidth = 1; ctx.strokeRect(x + 0.5, y + 0.5, wd - 1, rowH * n + 3)
        for (k, s) in sugg.enumerated() {
            let yy = y + 2 + Double(k) * rowH
            if k == 0 { ctx.fillStyle = cPopSel; ctx.fillRect(x + 1, yy, wd - 2, rowH) }
            ctx.font = k == 0 ? fB : PL.font(L.fs, 400)
            ctx.fillStyle = k == 0 ? cPopOn : cPopOff
            ctx.fillText(s, x + 8, yy + rowH * 0.72)
            ctx.font = fD
            ctx.fillStyle = cPopDet
            ctx.textAlign = .right
            ctx.fillText(k == 0 ? det0 : "fn", x + wd - 8, yy + rowH * 0.72)
            ctx.textAlign = .left
        }
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        self.api = api
        cv = api.canvas()
        ctx = cv.ctx
        PL.bus.on(.land) { [weak self] d in if d.role == "build" { self?.landPaper = d.paper } }
        // a deliberate selection (a click anywhere: stage, feed, diff, index...) decides which method the next block is written for
        PL.bus.on(.select) { [weak self] d in if d.paper >= 0 { self?.landPaper = d.paper } }
        // start a few lines into the harness, like the editor was already open
        // the file already has a preamble and one full pass; we open mid-harness of the next pass
        let c0 = pickContext()
        let pre = [
            "\"\"\"reproduce \(c0.p.id): \(c0.p.title.lowercased()) (\(c0.p.venue) \(c0.p.year))\"\"\"",
            "import numpy as np",
            "from lab import load_collection, shared_scene, MACGrid",
            "from lab.checks import check_mass, check_stability",
            "from lab.refs import compare_reference, attach_page_references",
            "",
            "method = registry.get(\"" + DATA.METHODS[c0.m.i] + "\")",
        ]
        for s0 in pre { queue.append(QItem(s: s0, ctx: c0)) }
        refill()
        refill()
        var h2 = -1, seen = 0
        for k in 0..<queue.count where queue[k].s == DATA.CODE[0] { seen += 1; if seen == 2 { h2 = k; break } }
        prefill(h2 > 0 ? h2 + 9 : 30)
        lastReal = PL.time.real
    }

    func expand(_ on: Bool, _ api: PanelAPI) { bg = nil; cv.dirty = true; api.invalidate() }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        ctx = cv.ctx
        let now = PL.time.real
        let rdt = min(0.1, max(0, now - lastReal))
        lastReal = now
        var relaid = false
        if cv.dirty || L == nil { cv.dirty = false; layout(); relaid = true }
        if dt > 0 { advance(min(dt, 0.25)) }
        let L = self.L!
        // scroll so the caret line sits `margin` rows above the bottom
        let target = Double(max(0, lines.count - (L.n - 1 - L.margin)))
        if scroll > target + 4 || scroll < target - 30 { scroll = target }
        scroll = damp(scroll, target, 12, rdt)
        if abs(scroll - target) < 0.002 { scroll = target }
        if let b = block {
            // longest variant that leaves the panel title untruncated (the host picks it);
            // the variants are rebuilt only when the method or the width changes
            let id = b.m.id
            if id != metaId || cv.w != metaW || api.expanded != metaEx {
                metaId = id; metaW = cv.w; metaEx = api.expanded
                api.metaForms = ["method.py · \(id)", "\(id).py", id]
            }
        }
        let sliding = abs(scroll - target) * L.lh > 0.2   // visibly moving (> 0.2 px)
        flip = !flip
        if !sliding && !wasSliding && !relaid && flip { return }   // still: 30 fps
        wasSliding = sliding
        draw()
    }
}
