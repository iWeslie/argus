// =====================================================================
// ARGUS (iPad) — ops deck · four instrument panels in one file   (port of js/panels/ops.js)
//   'pipeline'  PIPELINE / PAPER STATES   the 64 papers as a micro-kanban
//   'latency'   LATENCY / HISTOGRAM       request latency distribution
//   'netio'     NETWORK / PACKET FLOW     mirrored rx/tx flow + connections
//   'bus'       EVENT BUS / TRACE         swimlane timeline of PL.bus
//
// PIPELINE  six columns (DATA.STAGES). Every paper is one square that lives in its
//   stage column in arrival order; when a paper changes stage (polled from
//   PL.sim.papers, mirrored by 'status') it slides across with a fading trail.
//   Done squares are green (match) / pink (review), papers with an agent attached
//   carry a role-colour outline (pink + blinking while the job is in transit,
//   brightening while it is worked on). 'dispatch' / 'land' / 'outcome' pulse the
//   square once. Hover a square: id + title in the header, 'hover' on the bus; tap
//   selects. 'select' from anywhere (PL.stage.selected) outlines + tags the square.
//   Tall / expanded: a cumulative-flow diagram; expanded: cards with title / agent /
//   progress, dwell times per stage, a transition log and a paper detail card.
// LATENCY  48-bin histogram of PL.sim.latency (eased bars, peak-hold ticks, CDF
//   trace), p50/p95/p99 markers, dashed SLO line, readouts and a p99 sparkline with
//   the SLO. Hover a bin for its count. Expanded: axes, stats table and a 45 s
//   latency heatmap (one 4 Hz histogram slice per column; slices before boot are
//   reconstructed by resampling the live window).
// NETIO  series.rx (up) / series.tx (down) on a shared log scale with decade grid,
//   sub-tick smooth scrolling, drop markers and a hover crosshair; compact
//   connection table (top 4 by smoothed rate, calm re-ordering). Expanded: every
//   connection with local/remote, share bars, per-connection history and totals.
// BUS  one lane per event type, marks at their sim time scrolling over the last
//   30 s (60 s expanded) from a '*' subscription on PL.bus. dispatch → land pairs
//   are joined (in-flight jobs draw a live transit line), phases cut across all
//   lanes, lane LEDs flash on arrival. The 34 s before boot are reconstructed with
//   the sim's own job model. Expanded: lane counts + rates, land → complete spans,
//   labels for sparse lanes and a tail log.
// =====================================================================
import Foundation

private let STAGES = DATA.STAGES
private let NS = DATA.STAGES.count

/* ================================================================ shared kit */
private final class OpsColors {
    let fg = PL.C.fg, fg2 = PL.C.fg2, dim = PL.C.dim, faint = PL.C.faint, ghost = PL.C.ghost, line = PL.C.line, panel = PL.C.panel
    let pink = PL.C.pink, pink2 = PL.C.pink2, green = PL.C.green, green2 = PL.C.green2
    let lav = PL.C.lav, amber = PL.C.amber, red = PL.C.red, hi = Color(hex: "#f4f4f4")
}
private let COL = OpsColors()
@inline(__always) private func colors() -> OpsColors { COL }
@inline(__always) private func hx(_ s: String) -> Color { Color(hex: s) }
@inline(__always) private func rgbaC(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> Color { Color(r255: r, g255: g, b255: b, a: a) }

/// Math.round as a safe Int (NaN → 0)
@inline(__always) private func qr(_ x: Double) -> Int { let r = (x + 0.5).rounded(.down); return r.isNaN ? 0 : Int(max(-1e9, min(1e9, r))) }
/// Math.floor as a safe Int
@inline(__always) private func qf(_ x: Double) -> Int { let r = x.rounded(.down); return r.isNaN ? 0 : Int(max(-1e9, min(1e9, r))) }

/* allocation-free colours: alpha keyed at the 1/1000 step the web strings carried (toFixed(3)) */
/// hex + alpha → colour
@inline(__always) private func ca(_ c: Color, _ a: Double) -> Color { caq(c, qr(a * 1000)) }
/// the same with alpha already as an integer in 1/1000
@inline(__always) private func caq(_ c: Color, _ q: Int) -> Color { let qq = q > 0 ? (q < 1000 ? q : 1000) : 0; return Color(c.r, c.g, c.b, Float(qq) / 1000) }
/// PL.grey(v, a), quantised on (level in 1/255, alpha in 1/1000)
@inline(__always) private func grey(_ v: Double, _ a: Double = 1) -> Color { greyq(qr(v * 255), qr(a * 1000)) }
@inline(__always) private func greyq(_ vq: Int, _ aq: Int) -> Color {
    let v = vq > 0 ? (vq < 255 ? vq : 255) : 0, a = aq > 0 ? (aq < 1000 ? aq : 1000) : 0
    return PL.grey(Double(v) / 255, Double(a) / 1000)
}
/// String(n) for small non-negative integers, memoised
private var ISTR: [String] = []
private func istr(_ n: Int) -> String {
    if n >= 0 && n < 4096 { while ISTR.count <= n { ISTR.append(String(ISTR.count)) }; return ISTR[n] }
    return String(n)
}
private func fmtAgo(_ s: Double) -> String { s < 10 ? PL.toFixed(s, 1) + "s" : s < 600 ? String(qr(s)) + "s" : String(qr(s / 60)) + "m" }
/// fmtAgo with the formatted strings memoised (0.1 s steps under 10 s, then seconds, then minutes)
private var AGO: [Int: String] = [:]
private func fmtAgoC(_ s: Double) -> String {
    let key = s < 10 ? qr(s * 10) : s < 600 ? 100 + qr(s) : 1000 + qr(s / 60)
    if let v = AGO[key] { return v }
    let v = fmtAgo(s); AGO[key] = v; return v
}
@inline(__always) private func ROLE_COL(_ role: String) -> Color { DATA.ROLE_COLOR[role] ?? Color(hex: "#e4e4e4") }
private let DASH22: [Double] = [2, 2], NODASH: [Double] = []
/// device-pixel snap: moving marks / grid lines step by one device pixel instead of one CSS pixel
@inline(__always) private func snapD(_ x: Double, _ dpr: Double) -> Double { jsRound(x * dpr) / dpr }
@inline(__always) private func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
/// JS s.length (UTF-16 units) as Double
@inline(__always) private func slen(_ s: String) -> Double { Double(s.utf16.count) }

/** tiny canvas pen: font / letter-spacing helpers, crisp rects, monospace fitting.
 *  TEXT FLOOR: nothing renders below 7 CSS px; cw / tw / fit measure with the same floored size. */
private let FLOOR = 7.0
/// truncations are memoised per string (the same remote / title / event text is cut every frame)
private var FITC: [String: [Int: String]] = [:]
private final class Pen {
    let cv: Canvas
    /// type scale for compact panels on large screens (1 = design size); applied after the floor
    var k = 1.0
    init(_ cv: Canvas) { self.cv = cv }
    var ctx: Ctx { cv.ctx }
    @discardableResult func begin() -> Ctx {
        let x = cv.ctx
        x.letterSpacing = 0
        x.setTransform(cv.dpr, 0, 0, cv.dpr, 0, 0)
        x.globalAlpha = 1; x.textBaseline = .middle; x.textAlign = .left; x.lineCap = .butt; x.lineJoin = .miter
        x.setLineDash(NODASH)
        x.clearRect(0, 0, cv.w, cv.h)
        return x
    }
    @inline(__always) func px(_ sz: Double) -> Double { r2((sz < FLOOR ? FLOOR : sz) * k) }
    @inline(__always) func font(_ sz: Double, _ wt: Int) { cv.ctx.font = FontSpec(px(sz), wt) }
    @inline(__always) func ls(_ p: Double) { cv.ctx.letterSpacing = p == 0 ? 0 : r2(p) }
    func text(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ wt: Int, _ col: Color, _ align: TextAlign = .left) {
        font(sz, wt); let c = cv.ctx; c.fillStyle = col; c.textAlign = align; c.fillText(s, x, y)
    }
    /// uppercase label with instrument letter-spacing
    func label(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ col: Color, _ align: TextAlign = .left, _ wt: Int = 500) {
        ls(r2(px(sz) * 0.08)); text(s, x, y, sz, wt, col, align); ls(0)
    }
    /// advance width of one glyph (monospace) at size/weight/letter-spacing factor
    @inline(__always) func cw(_ sz: Double, _ wt: Int = 400, _ lsk: Double = 0) -> Double {
        let z = px(sz)
        return cv.ctx.textWidth("0", FontSpec(z, wt)) + (lsk != 0 ? z * lsk : 0)
    }
    @inline(__always) func tw(_ s: String, _ sz: Double, _ wt: Int = 400, _ lsk: Double = 0) -> Double { slen(s) * cw(sz, wt, lsk) }
    /// truncate to fit maxW (monospace)
    func fit(_ s: String, _ maxW: Double, _ sz: Double, _ wt: Int = 400, _ lsk: Double = 0) -> String {
        let n = qf(maxW / cw(sz, wt, lsk))
        if s.utf16.count <= n { return s }
        if n <= 1 { return "" }
        if let v = FITC[s]?[n] { return v }
        if FITC.count > 4000 { FITC.removeAll(keepingCapacity: true) }
        let v = s.slice(0, n - 1) + "…"
        FITC[s, default: [:]][n] = v
        return v
    }
    @inline(__always) func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ col: Color) { let c = cv.ctx; c.fillStyle = col; c.fillRect(x, y, w, h) }
    /// 1px outline hugging the integer rect [x,y,w,h] from outside by `o` px
    func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ col: Color, _ o: Double = 0) {
        let c = cv.ctx; c.strokeStyle = col; c.lineWidth = 1
        c.strokeRect(jsRound(x - o) - 0.5, jsRound(y - o) - 0.5, jsRound(w + 2 * o) + 1, jsRound(h + 2 * o) + 1)
    }
    @inline(__always) func hl(_ x0: Double, _ x1: Double, _ y: Double, _ col: Color) { if x1 > x0 { rect(jsRound(x0), jsRound(y), jsRound(x1) - jsRound(x0), 1, col) } }
    @inline(__always) func vl(_ x: Double, _ y0: Double, _ y1: Double, _ col: Color) { if y1 > y0 { rect(jsRound(x), jsRound(y0), 1, jsRound(y1) - jsRound(y0), col) } }
    /// vl at a device-pixel-snapped x: lines that scroll with time step one device pixel, not one CSS pixel
    @inline(__always) func vlD(_ x: Double, _ y0: Double, _ y1: Double, _ col: Color) { if y1 > y0 { rect(snapD(x, cv.dpr), jsRound(y0), 1, jsRound(y1) - jsRound(y0), col) } }
    func dashV(_ x: Double, _ y0: Double, _ y1: Double, _ col: Color, _ on: Double, _ off: Double) {
        let c = cv.ctx; c.fillStyle = col; let xx = jsRound(x); var y = jsRound(y0)
        while y < y1 { c.fillRect(xx, y, 1, min(on, y1 - y)); y += on + off }
    }
    func dashVD(_ x: Double, _ y0: Double, _ y1: Double, _ col: Color, _ on: Double, _ off: Double) {
        let c = cv.ctx; c.fillStyle = col; let xx = snapD(x, cv.dpr); var y = jsRound(y0)
        while y < y1 { c.fillRect(xx, y, 1, min(on, y1 - y)); y += on + off }
    }
    func dashH(_ x0: Double, _ x1: Double, _ y: Double, _ col: Color, _ on: Double, _ off: Double) {
        let c = cv.ctx; c.fillStyle = col; let yy = jsRound(y); var x = jsRound(x0)
        while x < x1 { c.fillRect(x, yy, min(on, x1 - x), 1); x += on + off }
    }
    func line(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, _ col: Color, _ lw: Double = 1) {
        let c = cv.ctx; c.strokeStyle = col; c.lineWidth = lw; c.beginPath(); c.moveTo(x0, y0); c.lineTo(x1, y1); c.stroke()
    }
}

/** header meta (.pm): `forms` = [long, …, short] variants (the host shows the longest that fits beside the title).
 *  Panels build the variants only when a key covering every input changed (metaKey). */
private func setMeta(_ api: PanelAPI, _ forms: [String], _ color: Color? = nil) { api.metaForms = forms; api.metaColor = color; api.metaEllipsizeLast = true }
/// per-panel meta key holder (the web api._mk)
private final class MetaKey {
    var k = Double.nan
    /// true when `key` differs from the last one (and remembers it)
    func changed(_ key: Double) -> Bool { if k == key { return false }; k = key; return true }
    func reset() { k = .nan }
}
/* shared time crosshair (bus 'xhair' {age: s before now | nil, source}) */
private enum XH {
    static var age: Double? = nil, src = "", mine = ""
    static var installed = false
    static func install() {
        if installed { return }
        installed = true
        PL.bus.on(.xhair) { e in
            if let a = e.age, a.isFinite { age = a } else { age = nil }
            src = e.source
            if src != mine { mine = "" }
        }
    }
}
@inline(__always) private func xhAge(_ src: String) -> Double? { XH.age != nil && XH.src != src ? XH.age : nil }
private func xhEmit(_ src: String, _ age: Double?) {
    guard let age = age else {
        if XH.mine == src { XH.mine = ""; PL.emitXhair(nil, src) }
        return
    }
    XH.mine = src
    PL.emitXhair(age, src)
}
/// in-flight vocabulary shared by every panel: IN FLIGHT = agents dispatching (fibers in transit)
@inline(__always) private func inFlight() -> Int { PL.sim.stats.dispatching }
/// shared pulse envelope (core PL.pulseEnv: 80 ms attack, ~600 ms decay)
@inline(__always) private func env(_ age: Double) -> Double { PL.pulseEnv(age) }
/// footer made of coloured runs: parts = [(text, colour | nil)]
private func setFoot(_ api: PanelAPI, _ parts: [(String, Color?)]) {
    let d = PL.C.dim
    api.footRuns = parts.map { TextRun($0.0, $0.1 ?? d) }
}
/// pointer tracking relative to the panel body (the web trackPointer)
private final class Ptr { var x = -1.0, y = -1.0, inside = false, click = false }
private func trackPointer(_ ptr: Ptr, _ e: PanelPointer, _ api: PanelAPI) {
    switch e.kind {
    case .move: ptr.x = e.x; ptr.y = e.y; ptr.inside = true; api.invalidate()
    case .leave: ptr.inside = false; api.invalidate()
    case .click: ptr.click = true; api.invalidate()
    default: break
    }
}
/// currently selected / hovered paper (PL.stage.selected / .hover, else the last bus 'select' / 'hover')
@inline(__always) private func selectedPaper() -> Int { PL.selected() }
@inline(__always) private func stageHover() -> Int { PL.hovered() }
private func fmtRate(_ v: Double) -> String {
    v >= 1e9 ? PL.toFixed(v / 1e9, 1) + "G" : v >= 1e7 ? PL.toFixed(v / 1e6, 0) + "M" : v >= 1e6 ? PL.toFixed(v / 1e6, 1) + "M"
        : v >= 1e4 ? PL.toFixed(v / 1e3, 0) + "k" : v >= 1e3 ? PL.toFixed(v / 1e3, 1) + "k" : PL.toFixed(v, 0)
}
private func fmtBps(_ v: Double) -> String {
    v >= 1e9 ? PL.toFixed(v / 1e9, 2) + " GB/s" : v >= 1e6 ? PL.toFixed(v / 1e6, v >= 1e8 ? 0 : 1) + " MB/s" : PL.toFixed(v / 1e3, 0) + " kB/s"
}
private func fmtBytes(_ v: Double) -> String {
    v >= 1e12 ? PL.toFixed(v / 1e12, 2) + " TB" : v >= 1e9 ? PL.toFixed(v / 1e9, 2) + " GB" : v >= 1e6 ? PL.toFixed(v / 1e6, 1) + " MB" : PL.toFixed(v / 1e3, 0) + " kB"
}
/** Local FIFO copy of a Series. Its not-yet-recorded head (zeros from before the sim's warm-up) is filled
 *  by `synth(k)` (the sim's own process re-run locally) or, without one, by time-reflecting the recorded part. */
private func mirrorSeries(_ ser: Series, _ synth: ((Int) -> Double)?, _ skip: Int = 0) -> Series {
    let n = ser.n, m = Series(n, 0)
    var first = 0
    while first < n && !(ser.get(first) > 0) { first += 1 }
    // recording started inside the window: its first `skip` samples are a ramp-up and are reconstructed too
    if skip > 0 && synth != nil && first > 0 && first < n { first = min(n, first + skip) }
    for k in 0..<n {
        if k < first && first < n {
            if let s = synth { m.push(s(k)); continue }
            let span = n - first
            m.push(ser.get(first + ((first - k - 1) % span)))
        } else { m.push(ser.get(k)) }
    }
    return m
}
/// append the `steps` newest samples of ser to its mirror
private func mirrorPush(_ m: Series, _ ser: Series, _ steps: Int) {
    var j = min(steps, ser.n) - 1
    while j >= 0 { m.push(ser.last(j)); j -= 1 }
}
/// Number.prototype.toExponential(1)
private func toExp1(_ v: Double) -> String {
    if v == 0 || !v.isFinite { return v == 0 ? "0.0e+0" : "—" }
    var e = Int(floor(log10(abs(v))))
    var m = v / pow(10, Double(e))
    if abs((m * 10).rounded()) >= 100 { e += 1; m = v / pow(10, Double(e)) }
    return PL.toFixed(m, 1) + "e" + (e < 0 ? "-" : "+") + String(abs(e))
}

/* ================================================================ PIPELINE / PAPER STATES */
private let LBL = ["QUEUED", "READ", "EXTRACT", "BUILD", "VALIDATE", "DONE"]
private let LBL_S = ["QUEUE", "READ", "EXTR", "BUILD", "VALID", "DONE"]
private let TONE = [0.3, 0.38, 0.45, 0.53, 0.62, 0.5]
private let CFD_DT = 0.5, CFD_N = 360
private let STAGE_S = ["queue", "read", "extr", "build", "valid", "done"]
private let CFD_ORDER = [5, 4, 3, 2, 1, 0]
private let LEG = ["queued", "in stage", "agent working", "in transit", "match", "review"]
private let CFD_AX: [String] = [0, 30, 60, 90, 120, 150, 180].map { s2 -> String in
    if s2 == 0 { return "now" }
    let m = PL.mmss(Double(s2))
    return "-" + (m.hasPrefix("0") ? String(m.dropFirst()) : m)
}

private final class PItem {
    let i: Int
    var col: Int, ord: Int, enterT: Double
    var x = Double.nan, y = Double.nan, fx = 0.0, fy = 0.0, tx = Double.nan, ty = Double.nan
    var t0 = -99.0, dur = 0.4
    var cross = false, moving = false, snap = true
    var arrive = 0.0, flash = 0.0, flashC = Color.white, pulse = 0.0, pulseC = Color.white, disp = 0.0
    var ver: Int
    var w = 0.0, dT = 0.0, pT = 0.0, fT = 0.0
    init(i: Int, col: Int, ord: Int, enterT: Double, ver: Int) { self.i = i; self.col = col; self.ord = ord; self.enterT = enterT; self.ver = ver }
}
private struct PTrans { var t: Double, paper: Int, from: Int, to: Int, agent: Int }
private final class PLayout {
    var ex = false, w = 0.0, h = 0.0, cap = 0, narrow = false, kk = 1.0
    var gapC = 0.0, colW = 0.0, cw = 0.0, colX = [Double](repeating: 0, count: 6)
    var twoRow = false, hdrH = 0.0, botH = 0.0, gy0 = 0.0, gy1 = 0.0
    var chip = false, per = 1, gx = 0.0, gy = 0.0, sh = 0.0, sw = 0.0, px = 0.0, py = 0.0, rows = 1
}
private final class ColSub { var k = -1, d = "", a = "", b = "" }

final class PipelinePanel: Panel {
    var fps: Double { 30 }
    private var cv: Canvas!
    private var pen: Pen!
    private let ptr = Ptr()
    private let mk = MetaKey()
    private var items: [PItem] = []
    private var trans: [PTrans] = []          // {t, paper, from, to, agent}
    private var doneT: [Double] = []          // sim time of each arrival in 'done' (last 60 s)
    private var cfd: [[Int]] = []             // per-stage counts per CFD_DT, newest last
    private var cfdAcc = 0.0, cfdT = 0.0, ordSeq = 0, bootT = 0.0, lastReal = 0.0, cfdVer = 0
    private var L: PLayout? = nil
    private var layoutValid = false
    private var hover = -1, xhOwn: Double? = nil
    private var lastMove: [String]? = nil, lastMoveSeq = 0
    private var footAcc = 9.0
    private var CNT = [Int](repeating: 0, count: NS)
    // per-frame scratch, hoisted so frame() allocates nothing
    private var BYCOL: [[PItem]] = Array(repeating: [], count: 6)
    private var LIVE = [Int](repeating: 0, count: NS)
    private let colSub = (0..<6).map { _ in ColSub() }   // expanded column sub-captions
    private var itemNow = 0.0
    private var doneLabN = -1, doneLab = ""
    private var aTag: [Int: (String, String)] = [:]
    private let cRail = hx("#242424"), cSep = hx("#1a1a1a"), cGhost = hx("#151515"), cGrid = hx("#1a1a1a"), cStrip = hx("#1c1c1c"), cPanel = hx("#101010")
    private let cTagBg = rgbaC(16, 16, 16, 0.92), cHov = rgbaC(14, 14, 14, 0.92), cXh = rgbaC(255, 255, 255, 0.5), cXo = rgbaC(236, 236, 236, 0.3)
    private let cLabG = rgbaC(20, 30, 25, 0.85), cLabB = rgbaC(16, 16, 16, 0.7), cT0 = rgbaC(255, 255, 255, 0)

    private var P: [Paper] { PL.sim.papers }

    /// per-stage counts into CNT
    @discardableResult private func counts() -> [Int] {
        for s in 0..<NS { CNT[s] = 0 }
        let P = self.P
        for i in 0..<P.count { CNT[P[i].stage] += 1 }
        return CNT
    }
    /** selection / hover outline (+ id tag in the deck) */
    private func markItem(_ i: Int, _ strong: Bool, _ Lo: PLayout, _ c: OpsColors, _ w: Double, _ h: Double) {
        if i < 0 || i >= items.count { return }
        let o = items[i]
        let x = jsRound(o.x), y = jsRound(o.y)
        pen.box(x, y, o.w, Lo.sh, strong ? c.hi : grey(0.55), Lo.chip ? 1 : strong ? 2 : 1)
        if !Lo.chip && strong {
            let id = P[i].id
            let tw = pen.tw(id, 7, 700) + 4, th = pen.px(7) + 3
            var tx = x + o.w + 4
            if tx + tw > w { tx = x - 4 - tw }
            let ty = clamp(y + Lo.sh / 2, th / 2, h - th / 2)
            pen.rect(tx - 1, ty - th / 2, tw + 1, th, cTagBg)
            pen.text(id, tx + 1, ty + 0.5, 7, 700, c.hi)
        }
    }
    /** insertion sort on arrival order (ord is unique; columns hold ≤ 64 squares) */
    private func sortByOrd(_ s: Int) {
        var a = BYCOL[s]
        BYCOL[s] = []
        if a.count > 1 {
            for i in 1..<a.count {
                let v = a[i], k = v.ord
                var j = i - 1
                while j >= 0 && a[j].ord > k { a[j + 1] = a[j]; j -= 1 }
                a[j + 1] = v
            }
        }
        BYCOL[s] = a
    }

    private func seed() {
        let sim = PL.sim!
        let r = PL.mulberry32(0x91be)
        items.removeAll()
        for p in P { items.append(PItem(i: p.i, col: p.stage, ord: p.i, enterT: sim.t - (1.5 + r() * 38), ver: p.version)) }
        ordSeq = P.count
        // cumulative flow before boot: today's distribution with a slow drift that fades in toward the present
        let cur = counts()
        var k = CFD_N - 1
        while k >= 1 {
            var c = [Int](repeating: 0, count: NS)
            let fade = clamp(Double(k) / 60)
            var sum = 0
            for s in 0..<NS { c[s] = max(0, qr(Double(cur[s]) + fade * 3.6 * PL.fbm1(Double(k) * 0.03 + Double(s) * 11.7, 700 + s, 2))); sum += c[s] }
            var d = P.count - sum
            for s in [5, 0, 4, 1, 3, 2] { if d == 0 { break }; let nv = max(0, c[s] + d); d -= nv - c[s]; c[s] = nv }
            cfd.append(c)
            k -= 1
        }
        cfd.append(cur)
        cfdVer += 1
    }

    private func poll() {
        let sim = PL.sim!, P = self.P
        for q in 0..<P.count {
            let p = P[q], o = items[p.i]
            if p.version != o.ver { o.ver = p.version }
            if p.stage == o.col { continue }
            ordSeq += 1
            o.col = p.stage; o.ord = ordSeq; o.enterT = sim.t; o.cross = true
        }
        while let f = doneT.first, f < sim.t - 60 { doneT.removeFirst() }
    }

    private func layout(_ w: Double, _ h: Double, _ ex: Bool, _ cnt: [Int]) -> PLayout {
        var maxC = 0; for s in 0..<NS { maxC = max(maxC, cnt[s]) }
        let cap = max(ex ? 18 : 20, Int(ceil(Double(maxC) / 4)) * 4)
        let kk = pen.k
        if layoutValid, let l = L, l.w == w, l.h == h, l.ex == ex, l.cap == cap, l.kk == kk { return l }
        layoutValid = true
        let o = PLayout()
        o.ex = ex; o.w = w; o.h = h; o.cap = cap; o.kk = kk; o.narrow = ex && w < 560
        o.gapC = ex ? (o.narrow ? 6 : 14) : w < 215 ? 3 : 5
        o.colW = (w - o.gapC * Double(NS - 1)) / Double(NS)
        o.cw = floor(o.colW)
        for s in 0..<NS { o.colX[s] = jsRound(Double(s) * (o.colW + o.gapC)) }
        // deck header: label + count on one row, or stacked when the columns are too narrow
        var need = 0.0
        for s in 0..<NS { need = max(need, pen.tw(LBL_S[s], 6.6, 500, 0.08) + pen.tw("00", 8, 700) + 4) }
        o.twoRow = !ex && need > o.cw
        o.hdrH = ex ? 44 : jsRound((o.twoRow ? 23 : 14) * kk)
        // phone (narrow expanded): the bottom stacks CFD over the transition log, so it takes half the height
        o.botH = o.narrow ? jsRound(clamp(h * 0.46, 250, 420)) : ex ? jsRound(clamp(h * 0.34, 150, 300)) : h >= 132 ? jsRound(clamp(h * 0.2, 22, 40)) : 0
        o.gy0 = o.hdrH + (ex ? 10 : 4)
        o.gy1 = h - (o.botH != 0 ? o.botH + (ex ? 48 : 8) : 0)
        let avail = o.gy1 - o.gy0
        if ex {
            // cards: one per row with the full title while a column fits, else 2–4 per row (decided per column)
            o.chip = true; o.per = 1; o.gx = 4; o.gy = 3
            o.sh = clamp(floor((avail + o.gy) / 22) - o.gy, 13, 18)
            o.sw = o.cw
        } else {
            // biggest square that fits the capacity, preferring grids that fill the column width
            let smax = Int(clamp(floor((h - o.gy0) / 9), 7, 10))
            var best: (score: Double, sz: Int, gap: Int, per: Int)? = nil
            for sz in 3...smax {
                let gap = sz >= 5 ? 2 : 1
                let per = max(1, Int(floor((o.cw + Double(gap)) / Double(sz + gap))))
                if Double(Int(ceil(Double(cap) / Double(per))) * (sz + gap) - gap) > avail { continue }
                let cover = Double(per * (sz + gap) - gap) / o.cw
                let score = Double(sz) - (cover < 0.86 ? 1.5 : 0)
                if best == nil || score >= best!.score { best = (score, sz, gap, per) }
            }
            let b = best ?? (0, 3, 1, max(1, Int(floor((o.cw + 1) / 4))))
            o.chip = false; o.per = b.per; o.gx = Double(b.gap); o.gy = Double(b.gap); o.sw = Double(b.sz); o.sh = Double(b.sz)
        }
        o.px = o.sw + o.gx; o.py = o.sh + o.gy
        o.rows = max(1, Int(floor((avail + o.gy) / o.py)))
        L = o
        for it in items { it.snap = true }
        return o
    }

    private func throughput() -> Double {
        let sim = PL.sim!
        let el = sim.t - bootT
        if el >= 20 { return Double(doneT.count) * 60 / min(60, el) }
        // first seconds: blend toward the review agents' cycle (transit + work + idle ≈ 9.4 s, ~70 % duty)
        var busy = 0.0; for a in sim.agents where a.role == "review" && a.state != "idle" { busy += 1 }
        let prior = busy * (60 / 9.4) * 0.7
        return lerp(prior, Double(doneT.count) * 60 / max(el, 1), el / 20)
    }

    /* -------------------------------------------------- square / chip */
    private func drawItem(_ o: PItem, _ p: Paper, _ Lo: PLayout, _ hl: Bool) {
        let c = colors(), now = itemNow, sim = PL.sim!
        let x = jsRound(o.x), y = jsRound(o.y), sw = jsRound(o.w != 0 ? o.w : Lo.sw), sh = Lo.sh
        let a: Agent? = p.agent >= 0 ? sim.agents[p.agent] : nil
        let working = a != nil && a!.state == "working"
        let transit = a != nil && a!.state == "dispatch"
        let s = o.col
        // only done squares / expanded cards use `fresh`, only agent-attached ones `blink`
        let fresh = s == NS - 1 || Lo.chip ? exp(-(sim.t - o.enterT) / 10) : 0
        let blink = a != nil ? 0.5 + 0.5 * sin(now * 6.2 + Double(p.i) * 1.71) : 0
        var fill: Color? = nil, edge: Color? = nil
        if s == NS - 1 {
            let hue = p.result == "review" ? c.pink : c.green
            fill = ca(hue, 0.42 + 0.5 * fresh)
        } else if s == 0 {
            edge = grey(o.ver > 1 ? 0.42 : 0.3)
        } else { fill = grey(TONE[s]) }
        if working { fill = ca(hx("#f2f2f2"), 0.62 + 0.38 * blink) }

        if Lo.chip {
            // expanded card: tone plate · state bar · id · title · agent / result · progress
            let bg = s == NS - 1 ? ca(p.result == "review" ? c.pink : c.green, 0.1 + 0.12 * fresh) : grey(0.075 + 0.02 * Double(s))
            pen.rect(x, y, sw, sh, working ? grey(0.16) : bg)
            pen.rect(x, y, 2, sh, fill ?? edge ?? grey(0.3))
            let fs = clamp(sh * 0.56, 7.5, 10)
            let cy = y + sh / 2 + 0.5
            let idCol = working || hl ? c.hi : s == 0 ? c.dim : c.fg2
            pen.text(p.id, x + 6, cy, fs, working ? 700 : 500, idCol)
            var right = x + sw - 4
            var tag = "", tagCol = c.dim
            if let a = a { tag = (transit ? "→" : "") + "a" + a.id; tagCol = transit ? c.pink : ROLE_COL(a.role) }
            else if s == NS - 1 { tag = p.result ?? ""; tagCol = p.result == "review" ? c.pink : c.green }
            else if o.ver > 1 { tag = "v" + istr(o.ver); tagCol = c.faint }
            if !tag.isEmpty && sw > 70 { pen.text(tag, right, cy, fs * 0.9, 600, tagCol, .right); right -= pen.tw(tag, fs * 0.9, 600) + 6 }
            let tx0 = x + 6 + pen.tw(p.id, fs, 700) + 6
            if right - tx0 > 24 { pen.text(pen.fit(p.short.lowercased(), right - tx0, fs * 0.9, 400), tx0, cy, fs * 0.9, 400, working ? c.fg2 : c.faint) }
            if working, let a = a { pen.rect(x + 2, y + sh - 1, jsRound((sw - 2) * clamp(a.progress)), 1, ROLE_COL(a.role)) }
            if transit { pen.box(x, y, sw, sh, ca(c.pink, 0.45 + 0.55 * blink), 0) }
            else if working, let a = a { pen.box(x, y, sw, sh, ca(ROLE_COL(a.role), 0.55), 0) }
        } else {
            if let f = fill { pen.rect(x, y, sw, sh, f) }
            if o.arrive > 0.02 { pen.rect(x, y, sw, sh, ca(.white, o.arrive * 0.9)) }
            if let e = edge { pen.box(x + 1, y + 1, sw - 2, sh - 2, e, 0); if o.ver > 1 && sw >= 6 { pen.rect(x + Double(Int(sw) >> 1) - 1, y + Double(Int(sh) >> 1) - 1, 2, 2, grey(0.42)) } }
            if working, let a = a { pen.box(x, y, sw, sh, ca(ROLE_COL(a.role), 0.6 + 0.4 * blink), 1) }
            else if transit { pen.box(x, y, sw, sh, ca(c.pink, 0.35 + 0.65 * (blink > 0.5 ? 1 : 0.25)), 1) }
        }
        // one-shot pulses
        if o.disp > 0.02 { pen.box(x, y, sw, sh, ca(c.pink, o.disp), 1 + jsRound((1 - o.disp) * 2)) }
        if o.pulse > 0.02 { pen.box(x, y, sw, sh, ca(o.pulseC, o.pulse * 0.9), 1 + jsRound((1 - o.pulse) * 3)) }
        if o.flash > 0.02 { pen.box(x, y, sw, sh, ca(o.flashC, o.flash), 1 + jsRound((1 - o.flash) * 2)) }
        pen.ctx.globalAlpha = 1
    }

    /* -------------------------------------------------- cumulative flow diagram */
    /* The bands only change when a CFD sample lands (2 Hz) and otherwise just scroll: they are built once per
       sample into Path2D objects at scroll offset 0 (the newest edge extended one sample past the right edge)
       and drawn translated by the sub-sample offset under the same clip. */
    private var CF = (ver: -1, x: Double.nan, y: Double.nan, w: Double.nan, h: Double.nan, nS: 0, n: 0)
    private let CF_fill = (0..<6).map { _ in Path2D() }, CF_stroke = (0..<6).map { _ in Path2D() }
    private var CF_fc = [Color](repeating: .clear, count: 6), CF_sc = [Color](repeating: .clear, count: 6)
    private var CF_lab = [String](repeating: "", count: 6)
    private var CF_mid = [Double](repeating: 0, count: 6), CF_bh = [Double](repeating: 0, count: 6)
    private var CF_CUM = [Double](repeating: 0, count: CFD_N), CF_PREV = [Double](repeating: 0, count: CFD_N)
    private func cfdPaths(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ nS: Int) -> Int {
        let n = min(cfd.count, nS)
        if CF.ver == cfdVer && CF.x == x && CF.y == y && CF.w == w && CF.h == h && CF.nS == nS { return n }
        CF = (cfdVer, x, y, w, h, nS, n)
        if n < 2 { return n }
        let c = colors()
        let dx = w / Double(nS - 1), tot = Double(P.count), xr = x + w + 1 + dx
        for k in 0..<CFD_N { CF_CUM[k] = 0 }
        let base = cfd.count - n
        for oi in 0..<CFD_ORDER.count {
            let s = CFD_ORDER[oi]
            for k in 0..<n { CF_PREV[k] = CF_CUM[k]; CF_CUM[k] += Double(cfd[base + k][s]) }
            let f = CF_fill[oi], st = CF_stroke[oi]
            f.reset(); st.reset()
            for k in 0..<n { let xx = x + w - Double(n - 1 - k) * dx, yy = y + h - (CF_CUM[k] / tot) * h; if k > 0 { f.lineTo(xx, yy) } else { f.moveTo(xx, yy) } }
            f.lineTo(xr, y + h - (CF_CUM[n - 1] / tot) * h)
            f.lineTo(xr, y + h - (CF_PREV[n - 1] / tot) * h)
            var k = n - 1
            while k >= 0 { f.lineTo(x + w - Double(n - 1 - k) * dx, y + h - (CF_PREV[k] / tot) * h); k -= 1 }
            f.closePath()
            for k in 0..<n { let xx = x + w - Double(n - 1 - k) * dx, yy = jsRound(y + h - (CF_CUM[k] / tot) * h) + 0.5; if k > 0 { st.lineTo(xx, yy) } else { st.moveTo(xx, yy) } }
            st.lineTo(xr, jsRound(y + h - (CF_CUM[n - 1] / tot) * h) + 0.5)
            CF_fc[oi] = s == 5 ? ca(c.green, 0.24) : grey(0.085 + Double(s) * 0.045)
            CF_sc[oi] = s == 5 ? ca(c.green, 0.7) : grey(0.24 + Double(s) * 0.07)
            CF_mid[oi] = y + h - ((CF_CUM[n - 1] + CF_PREV[n - 1]) / 2 / tot) * h
            CF_bh[oi] = (CF_CUM[n - 1] - CF_PREV[n - 1]) / tot * h
            CF_lab[oi] = LBL[s] + " " + istr(cfd[cfd.count - 1][s])
        }
        return n
    }
    private func drawCFD(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ nS: Int, _ ex: Bool) {
        let c = colors(), sim = PL.sim!
        let n = cfdPaths(x, y, w, h, nS)
        if n < 2 { return }
        let dx = w / Double(nS - 1)
        let frac = cfdAcc / CFD_DT
        let ctx = pen.ctx
        ctx.save()
        ctx.beginPath(); ctx.rect(x, y - 1, w + 1, h + 2); ctx.clip()
        ctx.translate(-frac * dx, 0)
        ctx.lineWidth = 1
        for oi in 0..<CFD_ORDER.count {
            ctx.fillStyle = CF_fc[oi]; ctx.fill(CF_fill[oi])
            ctx.strokeStyle = CF_sc[oi]; ctx.stroke(CF_stroke[oi])
        }
        ctx.restore()
        // band labels at the right edge (expanded), on top of every band edge
        if ex {
            for oi in 0..<CFD_ORDER.count {
                if CF_bh[oi] <= 11 { continue }
                let s = CFD_ORDER[oi], t = CF_lab[oi], mid = CF_mid[oi]
                let tw = pen.tw(t, 8.5, 500, 0.08)
                pen.rect(x + w - 10 - tw, mid - 6, tw + 6, 12, s == 5 ? cLabG : cLabB)
                pen.label(t, x + w - 6, mid, 8.5, s == 5 ? c.green : c.fg2, .right)
            }
        }
        // boot marker
        let bootK = (sim.t - bootT) / CFD_DT
        let bx = x + w - (bootK + frac) * dx
        if bx > x + 2 {
            pen.dashVD(bx, y, y + h, grey(0.35, 0.8), 2, 2)
            if ex { pen.label("BOOT", bx + 4, y + 6, 7.5, c.faint) }
        }
    }

    private func drawDetail(_ x: Double, _ y: Double, _ w: Double, _ p: Paper, _ fs: Double) -> Double {
        let c = colors(), sim = PL.sim!
        let a: Agent? = p.agent >= 0 ? sim.agents[p.agent] : nil
        let o = items[p.i]
        pen.text(p.id, x, y, fs * 1.25, 800, c.hi)
        pen.text(pen.fit(p.title, w - pen.tw(p.id, fs * 1.25, 800) - 10, fs, 500), x + pen.tw(p.id, fs * 1.25, 800) + 10, y, fs, 500, c.fg2)
        let m = sim.methods[p.method]
        let rows: [(String, String, Color)] = [
            ("STAGE", STAGES[p.stage] + (p.stage == NS - 1 && p.result != nil ? " · " + p.result! : ""), p.stage == NS - 1 ? (p.result == "review" ? c.pink : c.green) : c.fg2),
            ("DWELL", fmtAgo(max(0, sim.t - o.enterT)), c.fg2),
            ("AGENT", a != nil ? "\(a!.id) \(a!.role) · \(a!.state) \(qr(clamp(a!.progress) * 100))%" : "—", a != nil ? ROLE_COL(a!.role) : c.faint),
            ("SOURCE", "\(p.venue) \(p.year) · arXiv \(p.arxiv)", c.dim),
            ("METHOD", "\(m.id) \(m.name) · scene \(PL.pad(p.scene + 1))", c.dim),
            ("RESIDUAL", toExp1(p.residual) + "  · v\(p.version) · \(p.pages)pp \(p.eqs) eqs", c.dim),
        ]
        let lh = fs * 1.55
        for k in 0..<rows.count {
            let yy = y + lh * 1.25 + Double(k) * lh
            pen.label(rows[k].0, x, yy, fs * 0.82, c.faint)
            pen.text(pen.fit(rows[k].1, w - 80, fs * 0.92, 400), x + 74, yy, fs * 0.92, 400, rows[k].2)
        }
        return lh * (Double(rows.count) + 1.6)
    }

    private func legendMark(_ i: Int, _ lx: Double, _ y: Double, _ c: OpsColors) {
        if i == 0 { pen.box(lx + 1, y - 3, 5, 5, grey(0.4), 0) }
        else if i == 1 { pen.rect(lx, y - 4, 7, 7, grey(0.5)) }
        else if i == 2 { pen.rect(lx, y - 4, 7, 7, hx("#f0f0f0")); pen.box(lx, y - 4, 7, 7, ROLE_COL("read"), 1) }
        else if i == 3 { pen.rect(lx, y - 4, 7, 7, grey(0.45)); pen.box(lx, y - 4, 7, 7, c.pink, 1) }
        else { pen.rect(lx, y - 4, 7, 7, ca(i == 4 ? c.green : c.pink, 0.8)) }
    }
    private func drawLegend(_ x: Double, _ y: Double, _ w: Double) {
        let c = colors()
        var lx = x
        for i in 0..<LEG.count {
            let t = LEG[i]
            if lx + 20 + pen.tw(t, 8.5) > x + w { break }
            legendMark(i, lx, y, c); pen.text(t, lx + 13, y, 8.5, 400, c.dim)
            lx += 13 + pen.tw(t, 8.5) + 18
        }
        lx += 6
        for r in DATA.ROLES {
            if lx + 40 > x + w { break }
            pen.rect(lx, y - 0.5, 9, 1, ROLE_COL(r)); pen.text(r, lx + 13, y, 8.5, 400, ROLE_COL(r))
            lx += 13 + pen.tw(r, 8.5) + 14
        }
    }

    /** the CFD over [x, x+gw] scrolls nS samples of CFD_DT; crosshair: own hover emits, others' age draws */
    private func cfdXhair(_ gx: Double, _ y0: Double, _ gw: Double, _ gh: Double, _ nS: Int) {
        let span = Double(nS) * CFD_DT, frac = cfdAcc / CFD_DT, dx = gw / Double(nS - 1)
        if ptr.inside && ptr.x >= gx && ptr.x <= gx + gw && ptr.y >= y0 && ptr.y <= y0 + gh {
            let age = ((gx + gw - ptr.x) / dx) * CFD_DT
            xhOwn = age
            pen.vl(ptr.x, y0, y0 + gh, cXh)
            // counts at that instant
            let k = Int(clamp(jsRound(Double(cfd.count - 1) - (age / CFD_DT - frac)), 0, Double(cfd.count - 1)))
            let cc = cfd[k]
            var t2 = "−" + fmtAgo(age) + " · "
            for i in 0..<NS { if i > 0 { t2 += " " }; t2 += LBL_S[i].slice(0, 1) + istr(cc[i]) }
            let tw2 = pen.tw(t2, 8.5, 500) + 8, tx = clamp(ptr.x + 6, gx, gx + gw - tw2)
            pen.rect(tx, y0 + 2, tw2, 13, cHov)
            pen.text(t2, tx + 4, y0 + 8.5, 8.5, 500, colors().hi)
        } else if let a = xhAge("pipeline"), a < span {
            pen.vl(gx + gw - (a / CFD_DT) * dx, y0, y0 + gh, cXo)
        }
    }
    private func drawExpandedBottom(_ Lo: PLayout, _ w: Double, _ h: Double) {
        let c = colors(), sim = PL.sim!, P = self.P
        let y0 = h - Lo.botH
        drawLegend(0, Lo.gy1 + 15, w)
        let fs = 9.5
        // phone: CFD across the full width, paper detail + transition log stacked under it
        let cfdW = Lo.narrow ? w : jsRound(w * 0.6)
        let gh = Lo.narrow ? jsRound(clamp(Lo.botH * 0.4, 96, 160)) : Lo.botH - 18
        pen.label("CUMULATIVE FLOW · 3 MIN", 0, y0 - 14, 8.5, c.dim)
        let gx = 26.0, gw = cfdW - gx
        var v = 0
        while v <= 64 {
            let yy = y0 + gh - (Double(v) / 64) * gh
            pen.hl(gx, gx + gw, yy, cGrid)
            pen.text(istr(v), gx - 6, yy, 8, 400, c.faint, .right)
            v += 16
        }
        drawCFD(gx, y0, gw, gh, CFD_N, true)
        cfdXhair(gx, y0, gw, gh, CFD_N)
        var s2 = 0
        while s2 <= 180 {
            let xx = gx + gw - (Double(s2) / (Double(CFD_N) * CFD_DT)) * gw
            pen.vl(xx, y0 + gh, y0 + gh + 3, grey(0.3))
            pen.text(CFD_AX[s2 / 30], xx, y0 + gh + 10, 8, 400, c.faint, s2 == 180 ? .left : s2 != 0 ? .center : .right)
            s2 += Lo.narrow ? 60 : 30
        }
        // detail (hover / selected) + transition log: right of the CFD, or under it on a phone
        let rx = Lo.narrow ? 0 : cfdW + 28, rw = w - rx
        var yy = Lo.narrow ? y0 + gh + 34 : y0 - 14
        let focus = hover >= 0 ? hover : selectedPaper()
        if focus >= 0 && focus < P.count && (!Lo.narrow || h - yy > 190) {
            pen.label(hover >= 0 ? "PAPER · HOVER" : "PAPER · SELECTED", rx, yy, 8.5, c.dim)
            yy += drawDetail(rx, yy + 16, rw, P[focus], fs) + 6
        }
        pen.label("TRANSITIONS", rx, yy, 8.5, c.dim)
        if doneLabN != doneT.count { doneLabN = doneT.count; doneLab = "\(doneT.count) DONE / 60 S" }
        pen.label(doneLab, w, yy, 8.5, c.faint, .right)
        let lh = 14.0
        let maxRows = max(0, qf((h - yy - 10) / lh))
        let showAgent = rw >= 300
        let wV = pen.tw("validate ", fs), wA = pen.tw("validate → ", fs)
        var k = 0
        while k < maxRows && k < trans.count {
            let tr = trans[trans.count - 1 - k]
            let ly = yy + 16 + Double(k) * lh
            let p = P[tr.paper]
            let al = k == 0 ? 1 : max(0.35, 1 - Double(k) * 0.07)
            pen.text(fmtAgoC(max(0, sim.t - tr.t)), rx + 34, ly, fs, 400, ca(c.faint, al), .right)
            pen.text(p.id, rx + 44, ly, fs, k == 0 ? 800 : 500, ca(tr.paper == focus ? c.hi : c.fg2, al))
            let toCol = tr.to == NS - 1 ? (p.result == "review" && tr.t >= items[tr.paper].enterT ? c.pink : c.green) : tr.to == 0 ? c.dim : c.fg2
            pen.text(STAGES[tr.from], rx + 80, ly, fs, 400, ca(c.dim, al))
            pen.text("→", rx + 80 + wV, ly, fs, 400, ca(c.faint, al))
            pen.text(STAGES[tr.to], rx + 80 + wA, ly, fs, k == 0 ? 700 : 400, ca(toCol, al))
            if tr.agent >= 0 && showAgent { let a = sim.agents[tr.agent]; pen.text(agentTag(a), w, ly, fs * 0.92, 400, ca(ROLE_COL(a.role), al), .right) }
            k += 1
        }
    }
    /// 'a<id> <role>' per agent, rebuilt only if the agent's role changes
    private func agentTag(_ a: Agent) -> String {
        if let e = aTag[a.i], e.0 == a.role { return e.1 }
        let s = "a" + a.id + " " + a.role
        aTag[a.i] = (a.role, s)
        return s
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        XH.install()
        cv = api.canvas()
        pen = Pen(cv)
        api.footRuns = []   // the footer is filled on the first frame: reserve its line now so the body is laid out once
        let sim = PL.sim!
        bootT = sim.t; cfdT = sim.t
        lastReal = PL.time.real
        seed()
        PL.bus.on(.status) { [weak self] e in
            guard let s = self, e.paper >= 0 && e.paper < s.P.count else { return }
            let sim = PL.sim!
            let p = s.P[e.paper]
            let from = max(0, STAGES.firstIndex(of: e.from) ?? -1), to = max(0, STAGES.firstIndex(of: e.to) ?? -1)
            s.trans.append(PTrans(t: sim.t, paper: e.paper, from: from, to: to, agent: p.agent))
            if s.trans.count > 60 { s.trans.removeFirst() }
            if to == NS - 1 { s.doneT.append(sim.t) }
            while let f = s.doneT.first, f < sim.t - 60 { s.doneT.removeFirst() }   // trimmed here: a hidden panel gets no frame()
            s.lastMove = ["\(p.id) \(e.from) → \(e.to)", "\(p.id) → \(e.to)", "\(p.id) → \(to < STAGE_S.count ? STAGE_S[to] : e.to)"]
            s.lastMoveSeq += 1
        }
        // one-shot pulses share core's envelope (PL.pulseEnv) and start on the bus event itself
        PL.bus.on(.dispatch) { [weak self] e in if let s = self, e.paper >= 0 && e.paper < s.items.count { s.items[e.paper].dT = PL.time.real } }
        PL.bus.on(.land) { [weak self] e in if let s = self, e.paper >= 0 && e.paper < s.items.count { let o = s.items[e.paper]; o.pT = PL.time.real; o.pulseC = ROLE_COL(e.role) } }
        PL.bus.on(.outcome) { [weak self] e in if let s = self, e.paper >= 0 && e.paper < s.items.count { let o = s.items[e.paper]; o.fT = PL.time.real; o.flashC = e.result == "review" ? colors().pink : colors().green } }
    }

    func expand(_ on: Bool, _ api: PanelAPI) { layoutValid = false; api.invalidate() }

    /// hit-test on drawn positions
    private func hitTest(_ x: Double, _ y: Double) -> Int {
        guard let Lo = L, y < Lo.gy1 + 2 else { return -1 }
        for o in items where !o.x.isNaN {
            if x >= o.x - 1 && x <= o.x + o.w + 1 && y >= o.y - 1 && y <= o.y + Lo.sh + 1 { return o.i }
        }
        return -1
    }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        trackPointer(ptr, e, api)
        switch e.kind {
        case .leave: if hover >= 0 { leaveHover() }
        case .click:
            // hover is transient ('hover'); a click selects (clicking the selected paper again clears it)
            let hv = hover >= 0 ? hover : hitTest(e.x, e.y)
            if hv >= 0 { PL.bus.emit(Ev(.select, paper: hv == selectedPaper() ? -1 : hv, source: "pipeline")) }
        default: break
        }
    }
    private func leaveHover() {
        if hover < 0 { return }
        hover = -1
        PL.bus.emit(Ev(.hover, paper: -1, source: "pipeline"))
    }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let c = colors(), sim = PL.sim!, P = self.P
        let now = PL.time.real
        let rdt = min(0.25, max(0, now - lastReal)); lastReal = now
        poll()
        // CFD on the sim clock: an off-screen gap is filled with the current distribution
        if sim.t - cfdT > Double(CFD_N) * CFD_DT { cfdT = sim.t - Double(CFD_N) * CFD_DT }
        if sim.t - cfdT >= CFD_DT {
            let cur = counts()
            while sim.t - cfdT >= CFD_DT { cfdT += CFD_DT; cfd.append(cur) }
            if cfd.count > CFD_N { cfd.removeFirst(cfd.count - CFD_N) }
            cfdVer += 1
        }
        cfdAcc = sim.t - cfdT
        pen.begin()
        cv.dirty = false
        let w = cv.w, h = cv.h, ex = api.expanded
        pen.k = ex ? 1 : clamp(min(w / 250, h / 100), 1, 1.3)   // compact type grows on big decks
        let k = pen.k
        let cnt = counts()
        let Lo = layout(w, h, ex, cnt)

        // ---- slots + slide animation
        for s in 0..<NS { BYCOL[s].removeAll(keepingCapacity: true) }
        for q in 0..<items.count { let o = items[q]; BYCOL[o.col].append(o) }
        for s in 0..<NS { LIVE[s] = 0 }
        for s in 0..<NS {
            sortByOrd(s)
            let arr = BYCOL[s]
            var per = Lo.per, cwid = Lo.sw
            if Lo.chip {
                per = 1
                while per < 4 && Int(ceil(Double(arr.count) / Double(per))) > Lo.rows { per += 1 }
                cwid = floor((Lo.cw - Double(per - 1) * Lo.gx) / Double(per))
            }
            let px = cwid + Lo.gx
            // too many for the grid (rare): compress the rows of this column
            let rowsNeed = Int(ceil(Double(arr.count) / Double(per)))
            let py = rowsNeed > Lo.rows ? (Lo.gy1 - Lo.gy0 - Lo.sh) / Double(max(1, rowsNeed - 1)) : Lo.py
            for kq in 0..<arr.count {
                let o = arr[kq]
                if P[o.i].agent >= 0 { LIVE[s] += 1 }
                o.w = cwid
                let tx = Lo.colX[s] + Double(kq % per) * px
                let ty = Lo.gy0 + Double(kq / per) * py
                if o.snap || o.x.isNaN { o.x = tx; o.fx = tx; o.tx = tx; o.y = ty; o.fy = ty; o.ty = ty; o.snap = false; o.cross = false; o.t0 = -99; continue }
                if tx != o.tx || ty != o.ty {
                    o.fx = o.x; o.fy = o.y; o.tx = tx; o.ty = ty; o.t0 = now
                    o.dur = o.cross ? 0.8 : 0.34; o.moving = o.cross; o.cross = false
                }
                if !o.moving && now - o.t0 >= o.dur { o.x = o.tx; o.y = o.ty; continue }   // settled (most squares)
                let k2 = clamp((now - o.t0) / o.dur)
                let e = k2 >= 1 ? 1 : easeInOut(k2)
                o.x = o.fx + (o.tx - o.fx) * e; o.y = o.fy + (o.ty - o.fy) * e
                if k2 >= 1 && o.moving { o.moving = false; o.arrive = 1 }
            }
        }
        for q in 0..<items.count {
            let o = items[q]
            if o.arrive != 0 { o.arrive *= exp(-rdt * 4); if o.arrive < 1e-4 { o.arrive = 0 } }   // drawn only above 0.02
            // envelopes are evaluated only while they can still show (pulses fade below 0.02 by 1.5 s, outcome by 6 s)
            let ad = now - o.dT, ap = now - o.pT, af = now - o.fT
            o.disp = o.dT != 0 && ad < 1.5 ? env(ad) : 0; o.pulse = o.pT != 0 && ap < 1.5 ? env(ap) : 0
            o.flash = o.fT != 0 && af < 6 ? max(env(af), 0.5 * exp(-af / 1.2)) : 0   // outcomes linger a little longer
        }

        // ---- column chrome: separators, headers, WIP rails, ghost slots
        let lsz = ex ? 9.0 : 7.0
        for s in 0..<NS {
            let x = Lo.colX[s], cw = Lo.cw
            if s > 0 { pen.vl(x - ceil(Lo.gapC / 2), 0, Lo.gy1, cSep) }
            let n = cnt[s]
            let numCol = s == NS - 1 ? c.fg : n != 0 ? c.fg : c.faint
            let ns = istr(n)
            if ex {
                pen.label(pen.tw(LBL[s], lsz, 500, 0.08) <= cw ? LBL[s] : LBL_S[s], x, 7, lsz, c.dim)
                pen.text(ns, x, 24, 17, 800, numCol)
                let nW = pen.tw(ns, 17, 800)
                var dwell = 0.0, dn = 0, nm = 0, nr = 0
                let col = BYCOL[s]
                for q in 0..<col.count { let o = col[q]; dwell += sim.t - o.enterT; dn += 1; let r = P[o.i].result; if r == "match" { nm += 1 } else if r == "review" { nr += 1 } }
                let dws = dn > 0 ? fmtAgoC(dwell / Double(dn)) : "—"
                let sk = s == NS - 1 ? nm * 4096 + nr : LIVE[s]
                let SB = colSub[s]
                if SB.k != sk || SB.d != dws {
                    SB.k = sk; SB.d = dws
                    SB.a = s == NS - 1 ? "\(nm) match · \(nr) review" : "\(LIVE[s]) live · dwell \(dws)"
                    SB.b = s == NS - 1 ? SB.a : "\(LIVE[s]) live"
                }
                let room = cw - nW - 10
                if pen.tw(SB.a, 9) <= room { pen.text(SB.a, x + nW + 8, 26, 9, 400, c.dim) }
                else if pen.tw(SB.b, 9) <= room { pen.text(SB.b, x + nW + 8, 26, 9, 400, c.dim) }
            } else if Lo.twoRow {
                let lab = pen.tw(LBL[s], lsz, 500, 0.08) <= cw ? LBL[s] : LBL_S[s]
                pen.label(pen.fit(lab, cw + 2, lsz, 500, 0.08), x, 4.5 * k, lsz, n != 0 ? c.dim : c.faint)
                pen.text(ns, x, 14.5 * k, 9, 700, numCol)
            } else {
                let lab = pen.tw(LBL[s], lsz, 500, 0.08) + pen.tw(ns, 8, 700) + 4 <= cw ? LBL[s] : LBL_S[s]
                pen.label(pen.fit(lab, cw - pen.tw(ns, 8, 700) - 3, lsz, 500, 0.08), x, 4.5 * k, lsz, n != 0 ? c.dim : c.faint)
                pen.text(ns, x + cw, 5 * k, 8, 700, numCol, .right)
            }
            // rail: column share of the 64 + live (agent-attached) fraction
            let ry = Lo.hdrH - (ex ? 6 : 2)
            pen.hl(x, x + cw, ry, cRail)
            if n != 0 { pen.hl(x, x + max(1, jsRound(cw * Double(n) / Double(P.count) * (ex ? 2.2 : 2.4))), ry, s == NS - 1 ? ca(c.green, 0.55) : grey(0.42)) }
            if s < NS - 1 && Lo.gapC >= 4 { pen.text("›", x + cw + Lo.gapC / 2, ry, ex ? 10 : 7, 400, c.faint, .center) }
            // ghost slots (deck): the empty grid gives the column its capacity texture
            if !Lo.chip {
                let slots = Lo.rows * Lo.per
                if n < slots { for kq in n..<slots { pen.rect(x + Double(kq % Lo.per) * Lo.px, Lo.gy0 + Double(kq / Lo.per) * Lo.py, Lo.sw, Lo.sh, cGhost) } }
            }
        }

        // ---- hover hit-test (on drawn positions)
        var hv = -1
        if ptr.inside && ptr.y < Lo.gy1 + 2 {
            for q in 0..<items.count {
                let o = items[q]
                if ptr.x >= o.x - 1 && ptr.x <= o.x + o.w + 1 && ptr.y >= o.y - 1 && ptr.y <= o.y + Lo.sh + 1 { hv = o.i; break }
            }
        }
        if hv != hover {
            if hv >= 0 { hover = hv; PL.bus.emit(Ev(.hover, paper: hv, source: "pipeline")) }
            else { leaveHover() }
        }
        ptr.click = false

        // ---- slide trails, then squares
        let ctx = pen.ctx
        for q in 0..<items.count {
            let o = items[q]
            if !o.moving { continue }
            let k2 = clamp((now - o.t0) / o.dur)
            let cx0 = o.fx + o.w / 2, cy0 = o.fy + Lo.sh / 2, cx1 = o.x + o.w / 2, cy1 = o.y + Lo.sh / 2
            let g = ctx.createLinearGradient(cx0, cy0, cx1, cy1)
            g.addColorStop(0, cT0)
            g.addColorStop(1, ca(.white, 0.5 * (1 - k2 * 0.6)))
            ctx.strokeGradient = g; ctx.lineWidth = 1
            ctx.beginPath(); ctx.moveTo(cx0, cy0 + 0.5); ctx.lineTo(cx1, cy1 + 0.5); ctx.stroke()
        }
        let sel = selectedPaper(), sh = stageHover()
        itemNow = now
        for q in 0..<items.count { let o = items[q]; if !o.moving { drawItem(o, P[o.i], Lo, o.i == sel || o.i == hover) } }
        for q in 0..<items.count { let o = items[q]; if o.moving { drawItem(o, P[o.i], Lo, o.i == sel || o.i == hover) } }

        // ---- selection / hover marks (+ id tag in the deck)
        if sh >= 0 && sh != sel && sh != hover { markItem(sh, false, Lo, c, w, h) }
        if sel >= 0 { markItem(sel, true, Lo, c, w, h) }
        if hover >= 0 && hover != sel { markItem(hover, true, Lo, c, w, h) }

        // ---- bottom: CFD strip (tall deck) / CFD + detail + transitions (expanded)
        xhOwn = nil
        if ex { drawExpandedBottom(Lo, w, h) }
        else if Lo.botH != 0 {
            let y0 = h - Lo.botH
            pen.hl(0, w, y0 - 4, cStrip)
            drawCFD(0, y0, w, Lo.botH, 120, false)
            cfdXhair(0, y0, w, Lo.botH, 120)
            let lt = "FLOW · 60 S"
            pen.rect(0, y0 - 9 * k, pen.tw(lt, 7, 500, 0.08) + 6, 9 * k, cPanel)
            pen.label(lt, 0, y0 - 4.5 * k, 7, c.faint)
        }

        xhEmit("pipeline", xhOwn)
        // ---- header meta + footer
        let focus = hover >= 0 ? hover : sel
        if focus >= 0 && focus < P.count {
            let p = P[focus]
            if mk.changed(1e6 + Double(focus * 8 + p.stage)) { setMeta(api, ["\(p.id) · \(p.title)", "\(p.id) · \(p.short)", "\(p.id) · \(STAGES[p.stage])", p.id], c.fg2) }
        } else if let lm = lastMove { if mk.changed(3e6 + Double(lastMoveSeq)) { setMeta(api, lm) } }
        else if mk.changed(-1 - Double(cnt[NS - 1])) { setMeta(api, ["\(cnt[NS - 1]) done · \(P.count) papers", "\(cnt[NS - 1]) done"]) }
        footAcc += rdt
        if footAcc > 0.5 {
            footAcc = 0
            let wip = cnt[1] + cnt[2] + cnt[3] + cnt[4]
            var liveN = 0, rev = 0, mat = 0
            for p in P { if p.agent >= 0 { liveN += 1 }; if p.stage == NS - 1 { if p.result == "review" { rev += 1 } else { mat += 1 } } }
            var parts: [(String, Color?)] = [("thru ", nil), (PL.toFixed(throughput(), 1), c.fg2), ("/min · wip ", nil), (String(wip), c.fg2), (" · live ", nil), (String(liveN), c.fg2)]
            if ex || w >= 228 { parts += [(" · done ", nil), (String(mat), c.green), (" / ", nil), (String(rev), c.pink)] }
            setFoot(api, parts)
        }
    }
}

/* ================================================================ LATENCY / HISTOGRAM */
private let OPS = ["model.complete", "tool.bash", "tool.read_file", "tool.edit", "pdf.extract", "search.ripgrep", "pytest.run", "git.diff", "fs.write", "kernel.compile", "cache.lookup", "net.fetch"]
private let ROW_LAB = ["P50", "P95", "P99", "MAX"], ROW_WT = [500, 500, 800, 400]
private let PCT_LAB = ["0%", "25%", "50%", "75%", "100%"]
private let HEAT_AX: [String] = (0...45).map { $0 == 0 ? "now" : "-\($0)s" }
private let LEG_N = ["p50", "p95", "p99"]
private let MK_NAME = ["SLO", "p50", "p95", "p99"]

private final class SlowRow { var v = 0.0, op = "", id = "", age = 0.0, agoS = "", vS = "" }
private final class LatSynth { var p50: [Double] = [], p95: [Double] = [], p99: [Double] = [], hist: [[Double]] = [] }

final class LatencyPanel: Panel {
    // scrolls with time: redrawn every display frame (cached paths + strings keep frame() cheap), so it moves
    // sub-pixel smoothly next to the stage instead of in 2-frame steps
    var fps: Double { 60 }
    private var L: LatencyState { PL.sim.latency }
    private var S: SimSeries { PL.sim.series }
    private let NB = 48
    private var HN = 180                       // 180 slices = 45 s at 4 Hz
    private var disp = [Double](repeating: 0, count: 48), peak = [Double](repeating: 0, count: 48)
    private var slices: [[Double]] = []        // fraction per bin, aligned with S.p99
    private var cv: Canvas!
    private var pen: Pen!
    private let ptr = Ptr()
    private let mk = MetaKey()
    private var scale = 0.0, m50 = 0.0, m95 = 0.0, m99 = 0.0
    private var lastI = -1, tickSimT = 0.0, lastN = 0, rate = 90.0
    private var alertT = -99.0, alertTxt = "", lastReal = 0.0, footAcc = 9.0, alerts = 0, xhOwn: Double? = nil
    private var st = (n: 0, mean: 0.0, sd: 0.0, min: 0.0, max: 0.0, p90: 0.0, p999: 0.0, ok: 1.0, apdex: 1.0, burn: 0.0)
    private var heatBm: Bitmap? = nil, heatDirty = true, bootT = 0.0
    private var M50: Series! = nil, M95: Series! = nil, M99: Series! = nil   // series mirrors (pre-boot head reconstructed)
    private var SY: LatSynth! = nil
    private var SORT: [Double] = []            // sorted copy of the sample window (reused)
    private var statVer = 0                    // bumped whenever the 4 Hz statistics change (string caches key on it)
    private var latVer = 0, m99max = 0.0       // data version (4 Hz ticks) and the p99 mirror's max
    private var binMaxV = Double.nan, binMaxS = "", binMaxS2 = "", binMaxGe = ""
    private var slowCache: [SlowRow] = [], slowN = -2
    private var MK_TAG = ["", "", "", ""], MK_TV = [Int.min, Int.min, Int.min, Int.min]
    private var PLACED = [Double](repeating: 0, count: 12)   // [a0, a1, lane] × 4
    private let cKnock = rgbaC(16, 16, 16, 0.88), cHovBg = rgbaC(14, 14, 14, 0.95), cHovBox = hx("#3a3a3a"), cSep = hx("#1b1b1b"), cAx = hx("#2a2a2a")
    private let cGrid = hx("#191919"), cHeatBox = hx("#262626"), cBar0 = hx("#1d1d1d"), cTbl = hx("#222222"), cSlowBg = hx("#1a1a1a")
    private let cXh = rgbaC(255, 255, 255, 0.5), cXo = rgbaC(236, 236, 236, 0.3), cBoot = rgbaC(255, 255, 255, 0.35)
    private let cCdfX = rgbaC(232, 232, 232, 0.42), cCdf = rgbaC(232, 232, 232, 0.2)
    private let cT50 = rgbaC(255, 255, 255, 0.55), cT95 = rgbaC(255, 255, 255, 0.35), cL0 = rgbaC(255, 255, 255, 0.7), cL1 = rgbaC(255, 255, 255, 0.45)
    private let G060 = grey(0.6), G046 = grey(0.46), G034 = grey(0.34), G032 = grey(0.32)

    private func snapshot() -> [Double] {
        let L = self.L
        let cnt = min(L.n, L.samples.count)
        var f = [Double](repeating: 0, count: NB)
        if cnt > 0 { for b in 0..<NB { f[b] = L.hist[b] / Double(cnt) } }
        return f
    }
    private func computeStats() {
        let L = self.L
        let cnt = min(L.n, L.samples.count)
        if cnt < 2 { return }
        if SORT.count != cnt { SORT = [Double](repeating: 0, count: cnt) }
        for i in 0..<cnt { SORT[i] = L.samples[i] }
        SORT.sort()
        statVer += 1
        var s = 0.0, s2 = 0.0, ok = 0.0, sat = 0.0, tol = 0.0
        let T = L.slo / 2
        for i in 0..<cnt { let v = SORT[i]; s += v; s2 += v * v; if v <= L.slo { ok += 1 }; if v <= T { sat += 1 } else if v <= 4 * T { tol += 1 } }
        let n = Double(cnt)
        st.n = cnt; st.mean = s / n; st.sd = sqrt(max(0, s2 / n - st.mean * st.mean))
        st.min = SORT[0]; st.max = SORT[cnt - 1]; st.p90 = SORT[Int(floor(n * 0.9))]; st.p999 = SORT[min(cnt - 1, Int(floor(n * 0.999)))]
        st.ok = ok / n; st.apdex = (sat + tol / 2) / n; st.burn = (1 - st.ok) / 0.01
    }
    /** The 45 s before boot: resampled (bootstrap) from the live sample window with a slow drift, pushed
     *  through the same window at the sim's sample rate and read at 4 Hz. Drawing from the real window keeps
     *  the reconstruction on the sim's current latency model (no step at the boot marker). */
    private func synthLatency() -> LatSynth {
        let L = self.L
        let r = PL.mulberry32(0x1a7e)
        let cnt0 = min(L.n, L.samples.count)
        let src: [Double] = cnt0 > 0 ? Array(L.samples[0..<cnt0]) : (0..<64).map { _ in 60 + 30 * r() }
        let len = L.samples.count
        var ring = [Double](repeating: 0, count: len)
        let out = LatSynth()
        out.p50 = [Double](repeating: 0, count: HN); out.p95 = out.p50; out.p99 = out.p50
        if PL.sim.real { out.hist = [[Double]](repeating: [Double](repeating: 0, count: NB), count: HN); return out }   // real data: nothing before launch
        var n = 0
        let binMax = L.binMax
        func draw(_ k: Int) -> Double { min(src[Int(r() * Double(src.count))] * (1 + 0.08 * PL.noise1(Double(k) * 0.03, 313)), binMax * 0.999) }
        for _ in 0..<len { ring[n % len] = draw(0); n += 1 }
        var tmp = ring
        for k in 0..<HN {
            let m = 22 + (k % 2)                       // 90 / s * 0.25 s
            for _ in 0..<m { ring[n % len] = draw(k); n += 1 }
            tmp = ring; tmp.sort()
            let fl = Double(len)
            out.p50[k] = tmp[Int(floor(fl * 0.5))]; out.p95[k] = tmp[Int(floor(fl * 0.95))]; out.p99[k] = tmp[Int(floor(fl * 0.99))]
            var f = [Double](repeating: 0, count: NB)
            for i in 0..<len { f[min(NB - 1, Int(floor(ring[i] / binMax * Double(NB))))] += 1 / fl }
            out.hist.append(f)
        }
        return out
    }
    private func backfill() {
        if SY == nil { SY = synthLatency() }
        for k in 0..<HN { slices.append(SY.hist[k]) }
    }
    /** the 12 slowest samples in the window (rebuilt once per 4 Hz tick, with their row strings),
     *  labelled with a stable synthetic operation per ring slot */
    private func slowest() -> [SlowRow] {
        if slowN == lastI { return slowCache }
        slowN = lastI
        let L = self.L
        let cnt = min(L.n, L.samples.count)
        let len = L.samples.count
        var idx = Array(0..<cnt)
        idx.sort { L.samples[$0] > L.samples[$1] }
        let head = (L.n - 1) % len
        slowCache.removeAll()
        for i in idx.prefix(12) {
            let back = (head - i + len) % len
            let age = Double(back) / max(1, rate)
            var hsh = UInt32(truncatingIfNeeded: L.n - back) &* 0x9e3779b1
            hsh = hsh ^ (hsh >> 15)
            let q = SlowRow()
            q.v = L.samples[i]; q.op = PL.sim.real ? L.labels[i] : OPS[Int(hsh % UInt32(OPS.count))]; q.id = PL.hex(Int(hsh), 6); q.age = age
            q.agoS = fmtAgo(q.age); q.vS = PL.toFixed(q.v, 0) + "ms"
            slowCache.append(q)
        }
        return slowCache
    }
    private func tick() {
        let S = self.S, L = self.L, sim = PL.sim!
        if S.p99.i == lastI { return }
        let steps = lastI < 0 ? 0 : (S.p99.i - lastI + HN) % HN
        let gap = sim.t - tickSimT
        lastI = S.p99.i; tickSimT = sim.t
        latVer += 1
        if gap > Double(HN) * 0.25 * 0.8 {
            // the panel was off-screen for most of the window: rebuild everything from the sim's series
            let sy = SY!
            M50 = mirrorSeries(S.p50, { sy.p50[$0] }); M95 = mirrorSeries(S.p95, { sy.p95[$0] }); M99 = mirrorSeries(S.p99, { sy.p99[$0] })
            slices.removeAll(); backfill(); slices.removeLast(); slices.append(snapshot())
            lastN = L.n; computeStats(); heatDirty = true
            m99max = M99.max()
            return
        }
        mirrorPush(M50, S.p50, steps); mirrorPush(M95, S.p95, steps); mirrorPush(M99, S.p99, steps)
        for _ in 0..<max(1, steps) { slices.append(snapshot()); if slices.count > HN { slices.removeFirst() } }
        let dn = L.n - lastN; lastN = L.n
        if steps > 0 && dn > 0 { rate = lerp(rate, Double(dn) / (0.25 * Double(steps)), 0.35) }
        computeStats()
        heatDirty = true
        m99max = M99.max()
    }
    /// expanded readouts, rebuilt only when the 4 Hz statistics, the rate or the alert count change
    private var XT = (ver: -1, alerts: -1, rate: Int.min, rows: [(String, String, Color)](), dist: "", distN: "", slow: "")
    private func expandedText(_ c: OpsColors) {
        let L = self.L
        let r = qr(rate)
        if XT.ver == statVer && XT.alerts == alerts && XT.rate == r { return }
        XT.ver = statVer; XT.alerts = alerts; XT.rate = r
        let slo = Int(L.slo)
        XT.rows = [
            ("samples", "\(st.n)", c.fg2), ("rate", "\(r) req/s", c.fg2), ("mean", "\(PL.toFixed(st.mean, 1)) ms", c.fg2), ("σ", "\(PL.toFixed(st.sd, 1)) ms", c.fg2),
            ("min", "\(PL.toFixed(st.min, 1)) ms", c.fg2), ("p90", "\(PL.toFixed(st.p90, 0)) ms", c.fg2), ("p99.9", "\(PL.toFixed(st.p999, 0)) ms", st.p999 > L.slo ? c.amber : c.fg2),
            ("max", "\(PL.toFixed(st.max, 0)) ms", st.max > L.slo ? c.amber : c.fg2),
            ("SLO", "≤ \(slo) ms · 99%", c.dim), ("within", PL.toFixed(st.ok * 100, 2) + "%", st.ok < 0.99 ? c.amber : c.green),
            ("burn rate", PL.toFixed(st.burn, 2) + "×", st.burn > 1 ? c.amber : c.green), ("apdex T=\(slo / 2)ms", PL.toFixed(st.apdex, 3), st.apdex < 0.85 ? c.amber : c.fg2),
            ("alerts", String(alerts), alerts > 0 ? c.amber : c.dim),
        ]
        let lastS = PL.toFixed(Double(st.n) / max(1, rate), 1)
        XT.distN = "DISTRIBUTION · LAST " + lastS + " S"
        XT.dist = XT.distN + " · \(NB) BINS × " + PL.toFixed(L.binMax / Double(NB), 1) + " MS"
        XT.slow = "SLOWEST · LAST " + PL.toFixed(Double(st.n) / max(1, rate), 0) + " S"
    }

    @inline(__always) private func xOf(_ ms: Double, _ x0: Double, _ x1: Double) -> Double { x0 + (ms / L.binMax) * (x1 - x0) }

    private let CDFP = Path2D()
    private var CDFK = (ver: -1, cnt: 0, x0: Double.nan, pitch: Double.nan, yBase: Double.nan, H: Double.nan)
    private func drawHist(_ x0: Double, _ x1: Double, _ yTop: Double, _ yBase: Double, _ ex: Bool, _ hvBin: Int) {
        let c = colors(), L = self.L
        let ctx = pen.ctx
        let H = yBase - yTop
        let pitch = (x1 - x0) / Double(NB)
        let bw = max(1, floor(pitch) - 1)
        let sloB = L.slo / L.binMax * Double(NB)
        for b in 0..<NB {
            let v = scale > 0 ? disp[b] / scale : 0
            let bh = jsRound(clamp(v) * H)
            let ms = (Double(b) + 0.5) / Double(NB) * L.binMax
            let x = jsRound(x0 + Double(b) * pitch)
            var col: Color
            let v3 = v * 3
            if Double(b) >= sloB { col = caq(c.amber, qr((0.42 + 0.4 * (v3 < 0 ? 0 : v3 > 1 ? 1 : v3)) * 1000)) }
            else if ms <= m50 { col = G060 }
            else if ms <= m95 { col = G046 }
            else { col = G034 }
            if b == hvBin { col = c.hi }
            if bh > 0 {
                pen.rect(x, yBase - bh, bw, bh, col)
                pen.rect(x, yBase - bh, bw, 1, Double(b) >= sloB ? caq(c.amber, 950) : greyq(qr(min(0.92, 0.68 + v * 0.3) * 255), 1000))
            } else { pen.rect(x, yBase - 1, bw, 1, cBar0) }
            // peak hold
            let pk = scale > 0 ? clamp(peak[b] / scale) : 0
            let py = jsRound(yBase - pk * H)
            if pk > 0.02 && yBase - py > bh + 1 { pen.rect(x, py, bw, 1, Double(b) >= sloB ? caq(c.amber, 500) : G032) }
        }
        // CDF (changes with the 4 Hz histogram: one cached path)
        let cnt = min(L.n, L.samples.count)
        if cnt > 0 {
            if CDFK.ver != latVer || CDFK.cnt != cnt || CDFK.x0 != x0 || CDFK.pitch != pitch || CDFK.yBase != yBase || CDFK.H != H {
                CDFK = (latVer, cnt, x0, pitch, yBase, H)
                let p = CDFP
                p.reset()
                var cum = 0.0
                p.moveTo(x0, yBase)
                for b in 0..<NB { cum += L.hist[b] / Double(cnt); p.lineTo(x0 + Double(b + 1) * pitch, yBase - cum * H) }
            }
            ctx.strokeStyle = ex ? cCdfX : cCdf
            ctx.lineWidth = 1; ctx.stroke(CDFP)
        }
    }

    private func markers(_ x0: Double, _ x1: Double, _ yTop: Double, _ yBase: Double, _ tagY: Double, _ ex: Bool, _ avoidX: Double) {
        let c = colors(), L = self.L
        // SLO first so it keeps the top lane next to its line; a breach is a warning (amber), not review pink
        let sx = jsRound(xOf(L.slo, x0, x1))
        pen.dashV(sx, yTop - (ex ? 6 : 0), yBase, ca(c.amber, 0.85), 2, 2)
        let fs = ex ? 9.5 : 7.0
        var np = 0
        for i in 0..<4 {
            let v = i == 0 ? L.slo : i == 1 ? m50 : i == 2 ? m95 : m99
            let col = i == 0 ? c.amber : i == 1 ? grey(0.85) : i == 2 ? grey(0.62) : m99 > L.slo ? c.amber : grey(0.75)
            let wt = i == 0 ? 700 : 600
            let x = jsRound(xOf(v, x0, x1))
            if i > 0 { pen.vl(x, yTop, yBase, col) }
            var tag = MK_NAME[i]
            if ex {
                let r = i == 0 ? Int(L.slo) : qr(v)
                if MK_TV[i] != r { MK_TV[i] = r; MK_TAG[i] = (i == 0 ? "SLO " : MK_NAME[i] + " ") + istr(r) }
                tag = MK_TAG[i]
            }
            let tw = pen.tw(tag, fs, wt)
            let flip = x + tw + 3 > avoidX
            let a0 = flip ? x - tw - 2 : x + 3, a1 = a0 + tw
            var lane = 0.0
            var q = 0
            while q < np { if PLACED[q * 3 + 2] == lane && a0 < PLACED[q * 3 + 1] + 3 && a1 > PLACED[q * 3] - 3 { lane += 1; q = 0; continue }; q += 1 }
            PLACED[np * 3] = a0; PLACED[np * 3 + 1] = a1; PLACED[np * 3 + 2] = lane; np += 1
            let fz = pen.px(fs), ty = tagY + lane * (fz + 2)
            pen.rect(a0 - 1, ty - fz / 2 - 1, tw + 2, fz + 2, cKnock)   // knockout over bars / CDF
            pen.text(tag, a0, ty, fs, wt, col)
        }
    }

    /* p99 / p50 history: rebuilt per 4 Hz sample into Path2D at scroll offset 0 (one extra sample past
       each end) and drawn translated by the sub-sample offset under a clip, so it scrolls continuously */
    private var SPK = (ver: -1, x: Double.nan, y: Double.nan, w: Double.nan, h: Double.nan, n: 0)
    private let SP99 = Path2D(), SP50 = Path2D()
    private func seriesPath(_ p: Path2D, _ ser: Series, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ n: Int, _ dx: Double, _ hi: Double, _ tail: Bool) {
        p.reset()
        var started = false
        for k in max(0, HN - n - 1)..<HN {
            let v = ser.get(k)
            if !(v > 0) { started = false; continue }
            let xx = x + w - Double(HN - 1 - k) * dx, yy = y + h - clamp(v / hi) * h
            if !started { p.moveTo(xx, yy); started = true } else { p.lineTo(xx, yy) }
        }
        if tail { p.lineTo(x + w + dx, y + h - clamp(ser.last() / hi) * h) }
    }
    private func sparkline(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ ex: Bool) -> Double? {
        let c = colors(), L = self.L, sim = PL.sim!
        let ctx = pen.ctx
        let n = ex ? HN : 120
        let hi = max(L.slo * 1.6, m99max * 1.05)
        let frac = clamp((sim.t - tickSimT) / 0.25)
        let dx = w / Double(n - 1)
        if SPK.ver != latVer || SPK.x != x || SPK.y != y || SPK.w != w || SPK.h != h || SPK.n != n {
            SPK = (latVer, x, y, w, h, n)
            seriesPath(SP99, M99, x, y, w, h, n, dx, hi, true)
            seriesPath(SP50, M50, x, y, w, h, n, dx, hi, false)
        }
        pen.dashH(x, x + w, y + h - clamp(L.slo / hi) * h, ca(c.amber, 0.75), 2, 2)
        ctx.save()
        ctx.beginPath(); ctx.rect(x, y - 2, w, h + 4); ctx.clip()
        ctx.translate(-frac * dx, 0)
        ctx.lineWidth = 1
        ctx.strokeStyle = grey(0.82); ctx.stroke(SP99)
        // p50 underneath, fainter
        ctx.strokeStyle = grey(0.38); ctx.stroke(SP50)
        ctx.restore()
        let ly = y + h - clamp(M99.last() / hi) * h
        pen.rect(jsRound(x + w) - 1, jsRound(ly) - 1, 3, 3, M99.last() > L.slo ? c.amber : c.hi)
        // crosshair (0.25 s per sample): own hover returns its age, else another panel's age is drawn
        if ptr.inside && ptr.x >= x && ptr.x <= x + w && ptr.y >= y && ptr.y <= y + h { pen.vl(ptr.x, y, y + h, cXh); return (x + w - ptr.x) / dx * 0.25 }
        if let a = xhAge("latency"), a < Double(n - 1) * 0.25 { pen.vl(x + w - a / 0.25 * dx, y, y + h, cXo) }
        return nil
    }

    private var HTK = (ver: -1, x: Double.nan, y: Double.nan, w: Double.nan, h: Double.nan)
    private let HTP = [Path2D(), Path2D(), Path2D()]
    private func drawHeat(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        let c = colors(), L = self.L, sim = PL.sim!
        if heatBm == nil { heatBm = Bitmap(HN, NB) }
        let bm = heatBm!
        if heatDirty {
            heatDirty = false
            let pk = c.amber
            let sloB = L.slo / L.binMax * Double(NB)
            var mx = 1e-6
            for f in slices { for b in 0..<NB { mx = max(mx, f[b]) } }
            let off = HN - slices.count
            bm.data.withUnsafeMutableBufferPointer { d in
                for k in 0..<HN {
                    let has = k >= off
                    for b in 0..<NB {
                        let row = NB - 1 - b
                        let o = (row * HN + k) * 4
                        let v = has ? pow(clamp(slices[k - off][b] / mx), 0.45) : 0
                        if Double(b) >= sloB { d[o] = UInt8((255 * Double(pk.r) * v).rounded()); d[o + 1] = UInt8((255 * Double(pk.g) * v).rounded()); d[o + 2] = UInt8((255 * Double(pk.b) * v).rounded()) }
                        else { let g = UInt8((255 * v * 0.92).rounded()); d[o] = g; d[o + 1] = g; d[o + 2] = g }
                        d[o + 3] = has ? 255 : 0
                    }
                }
            }
            bm.markDirty()
        }
        let ctx = pen.ctx
        let frac = clamp((sim.t - tickSimT) / 0.25)
        let dx = w / Double(HN)
        // percentile traces: cached per 4 Hz sample at scroll offset 0, drawn translated (see sparkline)
        if HTK.ver != latVer || HTK.x != x || HTK.y != y || HTK.w != w || HTK.h != h {
            HTK = (latVer, x, y, w, h)
            for s in 0..<3 {
                let ser: Series = s == 0 ? M50 : s == 1 ? M95 : M99
                let p = HTP[s]
                p.reset()
                var on = false
                for k in 0..<HN {
                    let v = ser.get(k); if !(v > 0) { on = false; continue }
                    let xx = x + (Double(k) + 0.5) * dx, yy = y + h - clamp(v / L.binMax) * h
                    if !on { p.moveTo(xx, yy); on = true } else { p.lineTo(xx, yy) }
                }
            }
        }
        ctx.save()
        ctx.beginPath(); ctx.rect(x, y, w, h); ctx.clip()
        ctx.imageSmoothingEnabled = false
        ctx.drawImage(bm, x - frac * dx, y, w, h)
        ctx.translate(-frac * dx, 0)
        ctx.lineWidth = 1
        for s in 0..<3 { ctx.strokeStyle = s == 0 ? cT50 : s == 1 ? cT95 : ca(c.amber, 0.7); ctx.stroke(HTP[s]) }
        ctx.restore()
        pen.dashH(x, x + w, y + h - clamp(L.slo / L.binMax) * h, ca(c.amber, 0.8), 3, 3)
        let bootX = x + w - ((sim.t - bootT) / 0.25 + frac) * dx
        if bootX > x + 2 { pen.dashVD(bootX, y, y + h, cBoot, 2, 3); pen.label("BOOT", bootX + 4, y + 8, 7.5, c.faint) }
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        XH.install()
        cv = api.canvas()
        pen = Pen(cv)
        api.footRuns = []   // the footer is filled on the first frame: reserve its line now so the body is laid out once
        let L = self.L, S = self.S, sim = PL.sim!
        HN = S.p99.n
        SY = synthLatency()
        let sy = SY!
        M50 = mirrorSeries(S.p50, { sy.p50[$0] }, 40); M95 = mirrorSeries(S.p95, { sy.p95[$0] }, 40); M99 = mirrorSeries(S.p99, { sy.p99[$0] }, 40)
        backfill()
        bootT = sim.t
        lastI = S.p99.i; lastN = L.n; tickSimT = sim.t; lastReal = PL.time.real
        for b in 0..<NB { disp[b] = L.hist[b]; peak[b] = L.hist[b] }
        scale = max(1, L.histMax)
        m50 = L.p50; m95 = L.p95; m99 = L.p99
        computeStats()
        m99max = M99.max()
        PL.bus.on(.alert) { [weak self] e in
            guard let s = self else { return }
            let t = e.text.lowercased()
            if t.contains("p99") || t.contains("latency") { s.alertT = PL.time.real; s.alertTxt = e.text; s.alerts += 1 }
        }
    }
    func expand(_ on: Bool, _ api: PanelAPI) { heatDirty = true; api.invalidate() }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) { trackPointer(ptr, e, api) }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let c = colors(), L = self.L
        let now = PL.time.real
        let rdt = min(0.25, max(0, now - lastReal)); lastReal = now
        tick()
        // ease toward the 4 Hz histogram; peak-hold decays slowly
        let ke = 1 - exp(-rdt * 9)
        var hmax = 1.0
        for b in 0..<NB {
            disp[b] += (L.hist[b] - disp[b]) * ke
            peak[b] = max(disp[b], peak[b] - rdt * scale * 0.06)
            hmax = max(hmax, L.hist[b])
        }
        scale = scale != 0 ? damp(scale, hmax * 1.08, 2.5, rdt) : hmax
        m50 = damp(m50, L.p50, 6, rdt); m95 = damp(m95, L.p95, 6, rdt); m99 = damp(m99, L.p99, 6, rdt)

        pen.begin()
        cv.dirty = false
        let w = cv.w, h = cv.h, ex = api.expanded
        // compact type grows a little on big decks instead of leaving empty gutters
        pen.k = ex ? 1 : clamp(min(w / 250, h / 100), 1, 1.3)
        let k = pen.k
        let alertOn = now - alertT < 3
        if binMaxV != L.binMax { binMaxV = L.binMax; let b = Int(L.binMax); binMaxS = "\(b)ms"; binMaxS2 = "\(b) ms"; binMaxGe = "≥\(b)" }

        xhOwn = nil
        if !ex {
            // histogram (left) | readouts + p99 history (right column). Units live in the column ('ms' header)
            let fs = 7.5
            let bw = jsRound(clamp(w * 0.29, 60, 96 * k))
            let bx = w - bw
            let x0 = 0.0, x1 = bx - 9
            let yTop = jsRound(12 * k), yBase = jsRound(h - 11 * k)
            let lh = 9.6 * k
            var hvBin = -1
            if ptr.inside && ptr.y > yTop - 4 && ptr.y < yBase + 6 && ptr.x < x1 + 2 { hvBin = Int(clamp(floor((ptr.x - x0) / ((x1 - x0) / Double(NB))), 0, Double(NB - 1))) }
            drawHist(x0, x1, yTop, yBase, false, hvBin)
            markers(x0, x1, yTop, yBase, 4 * k, false, x1 + 4)
            pen.vl(bx - 5, 0, h, cSep)
            // short decks drop MAX before the p99 history loses its height
            let nRows = yBase - (4 * k + lh * 3.5 + 6) < 14 ? 3 : 4
            for i in 0..<nRows {
                let v = i == 0 ? L.p50 : i == 1 ? L.p95 : i == 2 ? L.p99 : (st.max != 0 ? st.max : L.max)
                let col = i < 2 ? c.fg2 : i == 2 ? (L.p99 > L.slo ? c.amber : c.hi) : c.dim
                let yy = 4 * k + Double(i) * lh
                pen.label(ROW_LAB[i], bx, yy, 7, i == 2 && L.p99 > L.slo ? ca(c.amber, 0.8) : c.faint)
                pen.text(istr(qr(v)), w, yy, fs, ROW_WT[i], col, .right)
            }
            let spY = 4 * k + lh * (Double(nRows) - 0.5) + 6
            if yBase - spY >= 8 { xhOwn = sparkline(bx, spY, bw - 3, yBase - spY, false) }
            pen.hl(bx, w, yBase, cAx)
            pen.text(bw >= 80 * k ? "p99 ms · 30s" : "p99 · ms", w, h - 4.5 * k, 7, 400, c.faint, .right)
            // axis
            pen.hl(x0, x1, yBase, cAx)
            var ms = 0.0
            while ms <= L.binMax {
                let x = jsRound(xOf(ms, x0, x1))
                pen.vl(x, yBase + 1, yBase + (ms.truncatingRemainder(dividingBy: 100) != 0 ? 2 : 3), G032)
                ms += 50
            }
            let step = x1 < 170 ? 300.0 : 200.0
            ms = 0
            while ms <= L.binMax {
                let x = xOf(ms, x0, x1)
                pen.text(ms == L.binMax ? binMaxS : istr(Int(ms)), min(x, x1), h - 4.5 * k, 7, 400, c.faint, ms == 0 ? .left : ms == L.binMax ? .right : .center)
                ms += step
            }
            if hvBin >= 0 && hvBin < NB {
                let cnt = Double(max(1, min(L.n, L.samples.count)))
                let lo = Double(hvBin) * L.binMax / Double(NB), hi = lo + L.binMax / Double(NB)
                mk.reset()
                let hb = Int(L.hist[hvBin])
                setMeta(api, ["\(PL.toFixed(lo, 0))–\(PL.toFixed(hi, 0)) ms · \(hb) · \(PL.toFixed(L.hist[hvBin] / cnt * 100, 1))%", "\(PL.toFixed(lo, 0))–\(PL.toFixed(hi, 0)) ms · \(hb)"], c.fg2)
            } else if alertOn {
                if mk.changed(-2e9 - Double(alerts)) {
                    let cut = alertTxt.range(of: " > SLO").map { String(alertTxt[..<$0.lowerBound]) + " > SLO" } ?? alertTxt
                    setMeta(api, [alertTxt, cut, "SLO breach"], c.amber)
                }
            } else { let r = qr(rate); if mk.changed(Double(r * 4096 + st.n)) { setMeta(api, ["\(r) req/s · n \(st.n)", "\(r) req/s"]) } }
        } else {
            // ---------------- expanded: landscape = histogram + heatmap | readouts column;
            // phone = everything stacked (histogram, heatmap, percentiles, stats in two columns, p99 history)
            let fs = 10.0
            let narrow = w < 560
            let leftW = narrow ? w - 34 : jsRound(w * 0.64)
            let gx = 40.0, x0 = gx, x1 = leftW
            let yTop = 34.0, yBase = narrow ? jsRound(clamp(h * 0.27, 150, 260)) : jsRound(h * 0.5)
            var hvBin = -1
            if ptr.inside && ptr.y > yTop && ptr.y < yBase + 8 && ptr.x >= x0 && ptr.x < x1 { hvBin = qf((ptr.x - x0) / ((x1 - x0) / Double(NB))) }
            expandedText(c)
            pen.label(narrow ? XT.distN : XT.dist, x0, 8, 8.5, c.dim)
            // y grid (counts) + right CDF ticks
            let H = yBase - yTop
            for g in 0...4 {
                let yy = yBase - Double(g) / 4 * H
                pen.hl(x0, x1, yy, g != 0 ? cGrid : cAx)
                pen.text(istr(qr(scale * Double(g) / 4)), x0 - 6, yy, 8.5, 400, c.faint, .right)
                pen.text(PCT_LAB[g], x1 + 6, yy, 8.5, 400, c.faint, .left)
            }
            drawHist(x0, x1, yTop, yBase, true, hvBin)
            if L.hist[NB - 1] > 0 {
                let ox = jsRound(x0 + (Double(NB) - 0.5) * (x1 - x0) / Double(NB))
                let oy = yBase - clamp(disp[NB - 1] / scale) * (yBase - yTop)
                pen.text(binMaxGe, ox, oy - 8, 8, 600, c.amber, .center)
            }
            markers(x0, x1, yTop, yBase, 20, true, x1)
            var ms = 0.0
            while ms <= L.binMax {
                let x = jsRound(xOf(ms, x0, x1))
                let m100 = ms.truncatingRemainder(dividingBy: 100) != 0
                pen.vl(x, yBase + 1, yBase + (m100 ? 3 : 6), grey(m100 ? 0.25 : 0.4))
                if ms.truncatingRemainder(dividingBy: narrow ? 200 : 100) == 0 { pen.text(ms == L.binMax ? binMaxS2 : istr(Int(ms)), x, yBase + 14, 9, 400, c.dim, ms == 0 ? .left : ms == L.binMax ? .right : .center) }
                ms += 25
            }
            if hvBin >= 0 && hvBin < NB {
                let cnt = Double(max(1, min(L.n, L.samples.count)))
                let lo = Double(hvBin) * L.binMax / Double(NB)
                let bx = jsRound(x0 + (Double(hvBin) + 0.5) * (x1 - x0) / Double(NB))
                let s2 = "\(PL.toFixed(lo, 1))–\(PL.toFixed(lo + L.binMax / Double(NB), 1)) ms · \(Int(L.hist[hvBin])) req · \(PL.toFixed(L.hist[hvBin] / cnt * 100, 1))%"
                let tw = pen.tw(s2, 9, 500) + 10
                let tx = clamp(bx - tw / 2, x0, x1 - tw)
                pen.rect(tx, yTop - 2, tw, 15, cHovBg); pen.box(tx, yTop - 2, tw, 15, cHovBox, 0)
                pen.text(s2, tx + 5, yTop + 5.5, 9, 500, c.hi)
            }
            // heatmap
            let hy0 = yBase + 46, hy1 = narrow ? hy0 + jsRound(clamp(h * 0.16, 90, 170)) : h - 22
            pen.label(x1 - x0 > 600 ? "LATENCY OVER TIME · 45 S · ONE 4 HZ HISTOGRAM PER COLUMN" : "LATENCY OVER TIME · 45 S", x0, hy0 - 14, 8.5, c.dim)
            ms = 0
            while ms <= L.binMax { let yy = hy1 - ms / L.binMax * (hy1 - hy0); pen.text(istr(Int(ms)), x0 - 6, yy, 8.5, 400, c.faint, .right); ms += 200 }
            drawHeat(x0, hy0, x1 - x0, hy1 - hy0)
            pen.box(x0, hy0, x1 - x0, hy1 - hy0, cHeatBox, 0)
            do {
                // crosshair: one column per 0.25 s
                let dx = (x1 - x0) / Double(HN)
                if ptr.inside && ptr.x >= x0 && ptr.x <= x1 && ptr.y >= hy0 && ptr.y <= hy1 { xhOwn = (x1 - ptr.x) / dx * 0.25; pen.vl(ptr.x, hy0, hy1, cXh) }
                else if let a = xhAge("latency"), a < 45 { pen.vl(x1 - a / 0.25 * dx, hy0, hy1, cXo) }
            }
            var s2 = 0
            while s2 <= 45 {
                let xx = x1 - Double(s2) / 45 * (x1 - x0)
                pen.vl(xx, hy1, hy1 + 3, grey(0.3))
                if s2 % 15 == 0 { pen.text(HEAT_AX[s2], xx, hy1 + 12, 8.5, 400, c.faint, s2 == 45 ? .left : s2 != 0 ? .center : .right) }
                s2 += 5
            }
            if x1 - x0 > 600 {
                let lgx = x1 - 200
                for i in 0..<3 { pen.rect(lgx + Double(i) * 64, hy0 - 15, 12, 1, i == 0 ? cL0 : i == 1 ? cL1 : c.amber); pen.text(LEG_N[i], lgx + Double(i) * 64 + 16, hy0 - 14.5, 8.5, 500, c.dim) }
            }
            // ---------------- readouts: right column (landscape) or under the heatmap (phone)
            let rx = narrow ? 0 : leftW + 54, rw = w - rx, ry = narrow ? hy1 + 34 : 0
            pen.label("PERCENTILES", rx, ry + 8, 8.5, c.dim)
            let bsz = clamp(rw / 3 / 3.6, 14, 22)
            for i in 0..<3 {
                let v = i == 0 ? L.p50 : i == 1 ? L.p95 : L.p99, col = i < 2 ? c.fg : L.p99 > L.slo ? c.amber : c.hi
                let bx = rx + Double(i) * (rw / 3), vs = istr(qr(v))
                pen.label(ROW_LAB[i], bx, ry + 26, 8.5, c.faint)
                pen.text(vs, bx, ry + 46, bsz, 800, col)
                pen.text("ms", bx + pen.tw(vs, bsz, 800) + 3, ry + 50, 9, 400, c.faint)
            }
            let tbl = XT.rows
            let tlh = 17.0, cols2 = narrow ? 2 : 1, cw2 = (rw - Double(cols2 - 1) * 20) / Double(cols2), perCol = Int(ceil(Double(tbl.count) / Double(cols2)))
            for i in 0..<tbl.count {
                let row = tbl[i]
                let ci = i / perCol, yy = ry + 78 + Double(i % perCol) * tlh, cx = rx + Double(ci) * (cw2 + 20)
                if i == 8 && !narrow { pen.hl(rx, w, yy - tlh / 2, cTbl) }
                pen.text(row.0, cx, yy, narrow ? 9.5 : fs, 400, c.dim)
                pen.text(row.1, cx + cw2, yy, narrow ? 9.5 : fs, 600, row.2, .right)
            }
            let spY = ry + 78 + Double(perCol) * tlh + 18
            pen.label("P99 / P50 · 45 S", rx, spY, 8.5, c.dim)
            let spH = max(40, min(90, (h - spY) * (narrow ? 0.5 : 0.3)))
            if spY + 14 + spH < h + 2 {
                if let own = sparkline(rx, spY + 14, rw - 30, spH, true) { xhOwn = own }
                let hi = max(L.slo * 1.6, m99max * 1.05), y1s = spY + 14 + spH
                pen.text("slo", w, y1s - clamp(L.slo / hi) * spH, 8, 600, c.amber, .right)
                pen.text(istr(qr(M99.last())), w, y1s - clamp(M99.last() / hi) * spH - 1, 8, 700, M99.last() > L.slo ? c.amber : c.hi, .right)
                pen.text(istr(qr(M50.last())), w, y1s - clamp(M50.last() / hi) * spH, 8, 400, c.dim, .right)
            }
            let sy = spY + 14 + spH + 30
            let nSlow = max(0, qf((h - sy - 16) / 16))
            if nSlow > 1 {
                pen.label(XT.slow, rx, sy, 8.5, c.dim)
                let list = slowest()
                let nl = min(list.count, nSlow, 12)
                let vmax = max(1, list.isEmpty ? 1 : list[0].v)
                let full = rw >= 330
                for i in 0..<nl {
                    let q = list[i]
                    let yy = sy + 18 + Double(i) * 16
                    let over = q.v > L.slo
                    var ox = rx
                    if full { pen.text(q.id, rx, yy, 9, 400, c.faint); ox = rx + 52 }
                    pen.text(pen.fit(q.op, full ? 116 : rw - 96, 9, 500), ox, yy, 9, 500, over ? c.fg2 : c.dim)
                    if full {
                        let bx0 = rx + 170, bw = max(20, rw - 170 - 92)
                        pen.rect(bx0, yy - 1, bw, 2, cSlowBg)
                        pen.rect(bx0, yy - 1, max(1, jsRound(bw * q.v / vmax)), 2, over ? ca(c.amber, 0.8) : grey(0.5))
                    }
                    pen.text(q.agoS, w - 50, yy, 8.5, 400, c.faint, .right)
                    pen.text(q.vS, w, yy, 9, over ? 700 : 400, over ? c.amber : c.fg2, .right)
                }
            }
            if alertOn { if mk.changed(-1e9 - Double(alerts)) { setMeta(api, [alertTxt, "SLO breach"], c.amber) } }
            else { let r = qr(rate); if mk.changed(-1 - Double(r * 4096 + st.n)) { setMeta(api, ["\(r) req/s · n \(st.n) · binMax \(Int(L.binMax)) ms", "\(r) req/s · n \(st.n)"]) } }
        }
        xhEmit("latency", xhOwn)
        footAcc += rdt
        if footAcc > 0.5 {
            footAcc = 0
            var parts: [(String, Color?)] = [
                ("apdex ", nil), (PL.toFixed(st.apdex, 2), st.apdex < 0.85 ? c.amber : c.fg2),
                (" · slo ", nil), (PL.toFixed(st.ok * 100, 1) + "%", st.ok < 0.99 ? c.amber : c.green),
                (" · burn ", nil), (PL.toFixed(st.burn, 1) + "×", st.burn > 1 ? c.amber : c.fg2),
            ]
            if ex || w >= 228 { parts += [(" · σ ", nil), (PL.toFixed(st.sd, 0) + "ms", c.fg2)] }
            setFoot(api, parts)
        }
    }
}

/* ================================================================ NETWORK / PACKET FLOW */
private let NET_LO = 2.5e5, NET_HI = 1e8
private let NET_DEC = log10(NET_HI / NET_LO)
@inline(__always) private func lv(_ v: Double) -> Double { clamp(log10(max(v, NET_LO) / NET_LO) / NET_DEC) }
private let DEC_D = [1e6, 1e7, 1e8], DEC_LAB = ["1M", "10M", "100M"]
private let DEC_LV = DEC_D.map { lv($0) }
private let STATE_S = ["ESTAB": "ESTAB", "SYN_SENT": "SYN", "TIME_WAIT": "T_WAIT", "CLOSE_WAIT": "C_WAIT"]
private let NET_AX: [String] = (0...45).map { $0 == 0 ? "now" : "-\($0)s" }
private let HEAD_N = ["PROTO", "LOCAL", "REMOTE", "STATE", "RX/S", "TX/S", "SHARE", "HISTORY 30S", "TOTAL"]
/// real-device mode: one row per network interface instead of per socket
private let HEAD_R_N = ["KIND", "IF", "INTERFACE  ADDRESS", "STATE", "RX/S", "TX/S", "SHARE", "HISTORY 30S", "TOTAL"]
@inline(__always) private func isUp(_ c: Conn) -> Bool { c.state == "ESTAB" || c.state == "UP" }
private let HEAD_R = [false, false, false, false, true, true, false, false, true]

private final class NConn {
    let k: Int
    let c: Conn
    var rx: Double, tx: Double, y = Double.nan
    let hist = Series(120, 0)
    var tot: Double
    var st: String, stT = -99.0
    var rxS = "", txS = "", totS = ""
    let hp = Path2D()
    var hpVer = -1, hpW = Double.nan, hpH = Double.nan, hpX = Double.nan
    init(k: Int, c: Conn, tot: Double) { self.k = k; self.c = c; rx = c.rx; tx = c.tx; self.tot = tot; st = c.state }
}

final class NetioPanel: Panel {
    // scrolls with time: redrawn every display frame (cached paths + strings keep frame() cheap)
    var fps: Double { 60 }
    private var N: NetState { PL.sim.net }
    private var S: SimSeries { PL.sim.series }
    private var SN = 180
    private var cv: Canvas!
    private var pen: Pen!
    private let ptr = Ptr()
    private let mk = MetaKey()
    private var conns: [NConn] = []
    private var order: [Int] = [], orderAcc = 9.0
    private var lastI = -1, tickSimT = 0.0, absTick = 0, lastDrops = 0, lastPkts = 0.0, pps = 0.0, lastReal = 0.0, footAcc = 9.0
    private var drops: [Int] = []              // absTick of each drop
    private var peakRx = 0.0
    private var MRX: Series! = nil, MTX: Series! = nil     // rx / tx mirrors (pre-boot head reconstructed)
    private var SYNrx: [Double] = [], SYNtx: [Double] = []
    private var netVer = 0                     // bumped per 4 Hz tick: cached paths / strings key on it
    private let cGridU = hx("#1f1f1f"), cGridD = hx("#1a1a1a"), cDecLab = hx("#5a5a5a"), cTime = hx("#161616"), cMid = hx("#3a3a3a")
    private let cStroke = rgbaC(232, 232, 232, 0.8), cStrokeT = rgbaC(232, 232, 232, 0.48), cXo = rgbaC(236, 236, 236, 0.3), cXh = rgbaC(255, 255, 255, 0.35)
    private let cRdX = rgbaC(14, 14, 14, 0.94), cRd = rgbaC(16, 16, 16, 0.94), cTblLine = hx("#1e1e1e"), cHead = hx("#262626")
    private let cRowE = rgbaC(255, 255, 255, 0.045), cRowO = rgbaC(255, 255, 255, 0.022), cHot = rgbaC(255, 255, 255, 0.035), cShare = hx("#191919")
    private let cHistE = rgbaC(232, 232, 232, 0.6), cHistO = rgbaC(232, 232, 232, 0.25)

    private func initConns() {
        let N = self.N
        var wsum = 0.0; for c in N.conns { wsum += c.w + 0.05 }
        conns = N.conns.enumerated().map { (k, c) in NConn(k: k, c: c, tot: PL.sim.real ? c.total : ((c.w + 0.05) / wsum) * (N.rxTotal + N.txTotal)) }
        order = conns.sorted { ($0.rx + $0.tx) > ($1.rx + $1.tx) }.map { $0.k }
        connText()
    }
    /// row strings change only on the 4 Hz tick (rates are eased there), so they are formatted there
    private func connText() { for o in conns { o.rxS = fmtRate(o.rx); o.txS = fmtRate(o.tx); o.totS = fmtBytes(o.tot) } }
    private func tick() {
        let S = self.S, N = self.N, sim = PL.sim!
        if S.rx.i == lastI { return }
        if PL.sim.real && (conns.count != N.conns.count || zip(conns, N.conns).contains { $0.c !== $1 }) { initConns() }
        var steps = lastI < 0 ? 1 : (S.rx.i - lastI + SN) % SN
        let gap = sim.t - tickSimT
        if gap > Double(SN) * 0.25 * 0.8 { steps = qr(gap / 0.25) }
        lastI = S.rx.i; tickSimT = sim.t; absTick += steps
        if Double(steps) >= Double(SN) * 0.8 {
            let srx = SYNrx, stx = SYNtx
            MRX = mirrorSeries(S.rx, { srx[$0] }); MTX = mirrorSeries(S.tx, { stx[$0] })
        } else { mirrorPush(MRX, S.rx, steps); mirrorPush(MTX, S.tx, steps) }
        for o in conns {
            o.rx = lerp(o.rx, o.c.rx, 0.18); o.tx = lerp(o.tx, o.c.tx, 0.18)
            var q = min(steps, o.hist.n)
            while q > 0 { o.hist.push(o.c.rx + o.c.tx); q -= 1 }
            o.tot = PL.sim.real ? o.c.total : o.tot + (o.c.rx + o.c.tx) * 0.25 * Double(steps)
            if o.c.state != o.st { o.st = o.c.state; o.stT = PL.time.real }
        }
        if N.drops > lastDrops { for _ in lastDrops..<N.drops { drops.append(absTick) }; lastDrops = N.drops; if drops.count > 40 { drops.removeFirst(drops.count - 40) } }
        let dp = N.pkts - lastPkts; lastPkts = N.pkts
        if steps > 0 && dp >= 0 { let v = dp / (0.25 * Double(steps)); pps = lerp(pps != 0 ? pps : v, v, 0.3) }
        peakRx = MRX.max()
        netVer += 1
        connText()
    }
    @inline(__always) private func score(_ o: NConn) -> Double { o.rx + o.tx }

    /* The flow chart only changes on the 4 Hz tick and otherwise scrolls: the areas are built once per tick
       into Path2D at scroll offset 0 (the newest edge extended one sample past the right edge) and drawn
       translated by the sub-tick offset under the same clip. */
    private var LRX: [Double] = [], LTX: [Double] = []   // log-scale level per sample
    private var BURST: [Int] = []                        // sample indices of > 10 MB/s bursts
    private var CH = (ver: -1, x0: Double.nan, x1: Double.nan, mid: Double.nan, hh: Double.nan, nb: 0, gMid: Double.nan, gHh: Double.nan)
    private let rxF = Path2D(), rxS = Path2D(), txF = Path2D(), txS = Path2D()
    private var gRx: Gradient? = nil, gTx: Gradient? = nil
    private func areaPaths(_ lvs: [Double], _ sign: Double, _ x1: Double, _ mid: Double, _ hh: Double, _ dx: Double, _ f: Path2D, _ s: Path2D) {
        let n = SN, xr = x1 + 1 + dx
        f.reset(); s.reset()
        f.moveTo(x1 - Double(n - 1) * dx, mid)
        for k in 0..<n { let xx = x1 - Double(n - 1 - k) * dx, yy = mid - sign * lvs[k] * hh; f.lineTo(xx, yy); if k > 0 { s.lineTo(xx, yy) } else { s.moveTo(xx, yy) } }
        let yl = mid - sign * lvs[n - 1] * hh
        f.lineTo(xr, yl); f.lineTo(xr, mid); f.closePath()
        s.lineTo(xr, yl)
    }
    private func chartPaths(_ ctx: Ctx, _ x0: Double, _ x1: Double, _ mid: Double, _ hh: Double, _ dx: Double) {
        if CH.ver == netVer && CH.x0 == x0 && CH.x1 == x1 && CH.mid == mid && CH.hh == hh { return }
        CH.ver = netVer; CH.x0 = x0; CH.x1 = x1; CH.mid = mid; CH.hh = hh
        if LRX.count != SN { LRX = [Double](repeating: 0, count: SN); LTX = LRX; BURST = [Int](repeating: 0, count: SN) }
        var nb = 0
        for k in 0..<SN { let r = MRX.get(k); LRX[k] = lv(r); LTX[k] = lv(MTX.get(k)); if r > 1e7 { BURST[nb] = k; nb += 1 } }
        CH.nb = nb
        areaPaths(LRX, 1, x1, mid, hh, dx, rxF, rxS)
        areaPaths(LTX, -1, x1, mid, hh, dx, txF, txS)
        if CH.gMid != mid || CH.gHh != hh {
            CH.gMid = mid; CH.gHh = hh
            // fill fades toward the baseline so the log floor never reads as a solid slab
            func grad(_ sign: Double, _ fillA: Double) -> Gradient {
                let g = ctx.createLinearGradient(0, mid, 0, mid - sign * hh)
                g.addColorStop(0, rgbaC(232, 232, 232, 0))
                g.addColorStop(0.35, rgbaC(232, 232, 232, (fillA * 0.45 * 1000).rounded() / 1000))
                g.addColorStop(1, rgbaC(232, 232, 232, fillA))
                return g
            }
            gRx = grad(1, 0.2); gTx = grad(-1, 0.12)
        }
    }
    private var HVR = (k: 0, ago: 0.0, rx: 0.0, tx: 0.0)   // hovered sample (reused)

    private func drawChart(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, _ ex: Bool, _ hoverX: Double?) -> Bool {
        let c = colors(), sim = PL.sim!
        let ctx = pen.ctx
        let mid = jsRound((y0 + y1) / 2)
        let hh = (y1 - y0) / 2 - 1
        let n = SN
        let dx = (x1 - x0) / Double(n - 1)
        let frac = clamp((sim.t - tickSimT) / 0.25)
        let dpr = cv.dpr
        chartPaths(ctx, x0, x1, mid, hh, dx)
        // decade grid
        for i in 0..<3 {
            let yy = DEC_LV[i] * hh, lab = DEC_LAB[i]
            pen.dashH(x0, x1, mid - yy, cGridU, 1, 2)
            pen.dashH(x0, x1, mid + yy, cGridD, 1, 2)
            if ex { pen.text(lab, x1 + 6, mid - yy, 8.5, 400, c.faint); pen.text(lab, x1 + 6, mid + yy, 8.5, 400, c.faint) }
            else if mid - yy > y0 + 4 && DEC_D[i] < NET_HI { pen.text(lab, x1 + 3, mid - yy, 7, 400, cDecLab) }
        }
        // time grid (every 5 s, scrolling by device pixels)
        var k = n - 1
        while k >= 0 {
            let ab = absTick - (n - 1 - k)
            if ab % 20 != 0 { k -= 1; continue }
            let xx = x1 - (Double(n - 1 - k) + frac) * dx
            if xx < x0 { break }
            pen.vlD(xx, y0, y1, cTime)
            k -= 1
        }
        ctx.save()
        ctx.beginPath(); ctx.rect(x0, y0 - 1, x1 - x0 + 1, y1 - y0 + 2); ctx.clip()
        ctx.save()
        ctx.translate(-frac * dx, 0)
        ctx.lineWidth = 1
        ctx.fillGradient = gRx; ctx.fill(rxF)
        ctx.strokeStyle = cStroke; ctx.stroke(rxS)
        ctx.fillGradient = gTx; ctx.fill(txF)
        ctx.strokeStyle = cStrokeT; ctx.stroke(txS)
        ctx.restore()
        // bursts (> 10 MB/s): bright cap ticks
        for q in 0..<CH.nb { let kb = BURST[q]; pen.rect(snapD(x1 - (Double(n - 1 - kb) + frac) * dx, dpr), jsRound(mid - LRX[kb] * hh) - 1, 1, 2, c.hi) }
        ctx.restore()
        pen.hl(x0, x1 + 1, mid, cMid)
        // drops
        var lastLab = 1e9
        var q = drops.count - 1
        while q >= 0 {
            let kd = n - 1 - (absTick - drops[q])
            if kd < 0 { break }
            let xx = snapD(x1 - (Double(n - 1 - kd) + frac) * dx, dpr)
            if xx < x0 { break }
            pen.rect(xx, mid - 3, 1, 7, c.pink)
            if ex && lastLab - xx > 34 { pen.text("drop", xx + 3, mid + 8, 8, 500, c.pink); lastLab = xx }
            q -= 1
        }
        // live heads
        pen.rect(jsRound(x1) - 1, jsRound(mid - LRX[n - 1] * hh) - 1, 3, 3, c.hi)
        pen.rect(jsRound(x1) - 1, jsRound(mid + LTX[n - 1] * hh) - 1, 3, 3, c.fg2)
        // shared crosshair from another panel (0.25 s per sample)
        if let a = xhAge("netio"), hoverX == nil || hoverX! < x0 || hoverX! > x1, a < Double(n - 1) * 0.25 { pen.vl(x1 - (a / 0.25 - frac) * dx - frac * dx, y0, y1, cXo) }
        // hover crosshair
        if let hX = hoverX, hX >= x0 && hX <= x1 {
            let kh = Int(clamp(jsRound(Double(n - 1) - frac - (x1 - hX) / dx), 0, Double(n - 1)))
            let xx = jsRound(x1 - (Double(n - 1 - kh) + frac) * dx)
            pen.vl(xx, y0, y1, cXh)
            pen.rect(xx - 1, jsRound(mid - LRX[kh] * hh) - 1, 3, 3, c.hi)
            pen.rect(xx - 1, jsRound(mid + LTX[kh] * hh) - 1, 3, 3, c.fg2)
            HVR = (kh, (Double(n - 1 - kh) + frac) * 0.25, MRX.get(kh), MTX.get(kh))
            return true
        }
        return false
    }

    private var RD = [(v: Double.nan, s: ""), (v: Double.nan, s: "")]   // readout strings, re-formatted on change
    private func readout(_ x: Double, _ y: Double, _ rx: Bool, _ v: Double, _ ex: Bool) {
        let c = colors()
        let fsL = ex ? 9.0 : 7.0, fsV = ex ? 13.0 : 8.2
        let lab = rx ? "↓ RX" : "↑ TX"
        let i = rx ? 0 : 1
        if RD[i].v != v { RD[i] = (v, fmtBps(v)) }
        let val = RD[i].s
        let wL = pen.tw(lab, fsL, 500, 0.08) + 4, wV = pen.tw(val, fsV, 700)
        pen.rect(x - 2, y - pen.px(fsV) / 2 - 2, wL + wV + 7, pen.px(fsV) + 4, ex ? cRdX : cRd)
        pen.label(lab, x, y, fsL, rx ? c.dim : c.faint)
        pen.text(val, x + wL + 2, y + 0.5, fsV, 700, rx ? c.hi : c.fg2)
    }

    /// expanded interface stats: every input changes on the 4 Hz tick, so the strings are built there
    private var IFS = (ver: -1, rows: [(String, String, Color)]())
    private func ifaceStats(_ c: OpsColors) -> [(String, String, Color)] {
        if IFS.ver == netVer && !IFS.rows.isEmpty { return IFS.rows }
        IFS.ver = netVer
        let N = self.N
        var tcp = 0; for o in conns where o.c.proto == "tcp" { tcp += 1 }
        var keys: [String] = [], cnts: [String: Int] = [:]
        for o in conns { if cnts[o.c.state] == nil { keys.append(o.c.state) }; cnts[o.c.state, default: 0] += 1 }
        IFS.rows = [
            ("rx now", fmtBps(N.rx), c.hi), ("tx now", fmtBps(N.tx), c.fg2), ("rx peak 45s", fmtBps(peakRx), c.fg2),
            ("rx avg 45s", fmtBps(MRX.mean()), c.fg2), ("tx avg 45s", fmtBps(MTX.mean()), c.fg2),
            ("packets/s", PL.si(pps, 1), c.fg2), ("avg packet", PL.sim.real ? (N.pkts > 0 ? fmtBytes((N.rxTotal + N.txTotal) / N.pkts) : "—") : "1.40 kB", c.dim), ("packets", PL.si(N.pkts, 2), c.fg2),
            ("drops", String(N.drops), N.drops > 0 ? c.pink : c.dim), ("rx total", fmtBytes(N.rxTotal), c.fg2), ("tx total", fmtBytes(N.txTotal), c.fg2),
            PL.sim.real ? ("interfaces up", "\(conns.filter { isUp($0.c) }.count) / \(conns.count)", c.fg2) : ("tcp / udp", "\(tcp) / \(conns.count - tcp)", c.fg2),
            ("states", keys.map { "\(STATE_S[$0] ?? $0) \(cnts[$0]!)" }.joined(separator: " · "), c.dim),
        ]
        return IFS.rows
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        XH.install()
        cv = api.canvas()
        pen = Pen(cv)
        api.footRuns = []   // the footer is filled on the first frame: reserve its line now so the body is laid out once
        let S = self.S, N = self.N, sim = PL.sim!
        SN = S.rx.n
        initConns()
        do {
            // head before the warm-up: the sim's own rate model (busy share of working agents, bursts)
            let r = PL.mulberry32(0x5e7)
            var bs = 0.0, bn = 0.0
            for k in 0..<S.active.n { let v = S.active.get(k); if v > 0 { bs += v; bn += 1 } }
            let busy = bn > 0 ? bs / bn : 0.7
            SYNrx = [Double](repeating: 0, count: SN); SYNtx = SYNrx
            for k in 0..<SN {
                let b = clamp(busy + 0.15 * PL.noise1(Double(k) * 0.05, 919))
                var v = (2.2e6 + b * 14e6) * (0.5 + r())
                if r() < 0.08 { v += 10e6 + r() * 38e6 }
                SYNrx[k] = v
                var u = (0.4e6 + b * 3.5e6) * (0.5 + r())
                if r() < 0.05 { u += 4e6 + r() * 8e6 }
                SYNtx[k] = u
            }
        }
        if sim.real { SYNrx = [Double](repeating: 0, count: SN); SYNtx = SYNrx }   // real data: no history before launch
        let srx = SYNrx, stx = SYNtx
        MRX = mirrorSeries(S.rx, { srx[$0] }); MTX = mirrorSeries(S.tx, { stx[$0] })
        // per-connection history before boot: the sim's own split (share × (0.6 + 0.8 r)) of the mirrored totals
        do {
            var wsum = 0.0; for c in N.conns { wsum += c.w + 0.05 }
            let r = PL.mulberry32(0x7e7)
            for o in conns { let sh = (o.c.w + 0.05) / max(wsum, 1e-9); for k in (MRX.n - o.hist.n)..<MRX.n { o.hist.push((MRX.get(k) + MTX.get(k)) * sh * (0.6 + 0.8 * r())) } }
        }
        lastI = S.rx.i; tickSimT = sim.t; lastDrops = N.drops; lastPkts = N.pkts; lastReal = PL.time.real
        pps = (N.rx + N.tx) / 1400
        peakRx = MRX.max()
    }
    func expand(_ on: Bool, _ api: PanelAPI) { for o in conns { o.y = .nan }; api.invalidate() }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) { trackPointer(ptr, e, api) }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let c = colors(), N = self.N
        let now = PL.time.real
        let rdt = min(0.25, max(0, now - lastReal)); lastReal = now
        tick()
        // calm re-ordering: every 1.5 s one bottom-up bubble pass; a row only overtakes on a clear (> 25 %) lead
        orderAcc += rdt
        if orderAcc > 1.5 {
            orderAcc = 0
            var i = order.count - 1
            while i > 0 {
                if score(conns[order[i]]) > score(conns[order[i - 1]]) * 1.25 { order.swapAt(i, i - 1) }
                i -= 1
            }
        }
        pen.begin()
        cv.dirty = false
        let w = cv.w, h = cv.h, ex = api.expanded
        pen.k = ex ? 1 : clamp(min(w / 250, h / 100), 1, 1.3)   // compact type grows on big decks
        let k = pen.k
        var estab = 0; for q in 0..<conns.count { let cc = conns[q].c; if (cc.state == "ESTAB" && cc.proto == "tcp") || cc.state == "UP" { estab += 1 } }   // UDP is stateless
        var hv = false

        if !ex {
            let tall = h > 130
            let rowH = (tall ? 11 : 10) * k
            // short decks keep the flow chart ≥ 30 px tall (the rx / tx readouts need it) and list fewer rows
            let nRows = tall ? min(conns.count, max(4, qf((h * 0.5) / rowH) - 1)) : Int(clamp(floor((h - 35 * k) / rowH), 1, 4))
            let tblH = Double(nRows) * rowH + (tall ? rowH : 0)
            let chartY1 = h - tblH - 5
            let gutR = jsRound(pen.tw("10M", 7) + 5)   // decade labels sit right of the plot, not on the trace
            hv = drawChart(0, 0, w - 1 - gutR, chartY1, false, ptr.inside && ptr.y < chartY1 ? ptr.x : nil)
            readout(1, 5 * k, true, hv ? HVR.rx : N.rx, false)
            readout(1, chartY1 - 5 * k, false, hv ? HVR.tx : N.tx, false)
            pen.hl(0, w, chartY1 + 2, cTblLine)
            // table
            let fs = 7.0
            let chw = pen.cw(fs, 400)
            var ty = chartY1 + 5
            let xTx = w, xRx = w - jsRound(chw * 5 + 5), xSt = xRx - jsRound(chw * 10.5 + 4)
            if tall {
                pen.label(PL.sim.real ? "KIND INTERFACE" : "PROTO REMOTE", 4, ty + rowH / 2, 7, c.faint)
                pen.label("STATE", xSt, ty + rowH / 2, 7, c.faint)
                pen.label("RX/S", xRx, ty + rowH / 2, 7, c.faint, .right)
                pen.label("TX/S", xTx, ty + rowH / 2, 7, c.faint, .right)
                ty += rowH
            }
            var maxR = 1.0; for q in 0..<conns.count { maxR = max(maxR, score(conns[q])) }
            for i in 0..<order.count {
                let o = conns[order[i]]
                let target = ty + Double(i) * rowH
                o.y = o.y.isNaN ? target : damp(o.y, target, 14, rdt)
                if i >= nRows && o.y > ty + Double(nRows) * rowH - 2 { continue }
                let yy = o.y + rowH / 2
                if yy > h - 2 { continue }
                let est = isUp(o.c), udp = o.c.proto == "udp"
                let fresh = clamp(1 - (now - o.stT) / 1.5)
                let share = score(o) / maxR
                pen.rect(0, jsRound(o.y) + 1, max(1, jsRound(share * w)), rowH - 2, est ? cRowE : cRowO)
                pen.rect(0, jsRound(o.y) + 1, 1, rowH - 2, est ? grey(0.5) : grey(0.22))
                pen.text(o.c.proto, 4, yy, fs, 400, est ? c.dim : c.faint)
                pen.text(pen.fit(o.c.remote, xSt - 26, fs, est ? 500 : 400), 4 + chw * 4, yy, fs, est ? 500 : 400, est ? (i == 0 ? c.hi : c.fg2) : c.faint)
                pen.text(udp ? "—" : STATE_S[o.c.state] ?? o.c.state, xSt, yy, fs, est ? 500 : 400, fresh > 0 && !udp ? ca(c.hi, 0.55 + 0.45 * fresh) : est ? c.dim : c.faint)
                pen.text(o.rxS, xRx, yy, fs, est ? 600 : 400, est ? c.fg2 : c.faint, .right)
                pen.text(o.txS, xTx, yy, fs, 400, est ? c.dim : c.faint, .right)
            }
            if hv { mk.reset(); setMeta(api, ["−\(PL.toFixed(HVR.ago, 1))s · ↓\(fmtRate(HVR.rx)) ↑\(fmtRate(HVR.tx))", "↓\(fmtRate(HVR.rx)) ↑\(fmtRate(HVR.tx))"], c.fg2) }
            else if mk.changed(Double(conns.count * 256 + estab)) {
                if PL.sim.real { setMeta(api, ["\(conns.count) if · \(estab) up", "\(estab)/\(conns.count) up", "\(conns.count) if"]) }
                else { setMeta(api, ["\(conns.count) conn · \(estab) estab", "\(estab)/\(conns.count) estab", "\(conns.count) conn"]) }
            }
        } else {
            // ---------------- expanded (side stats on wide screens, stacked under the chart on narrow ones)
            let fs = 10.0
            let wide = w >= 980
            let sideW = wide ? 250.0 : 0
            let cx1 = wide ? w - sideW - 60 : w - 40
            let chartY0 = 22.0, chartY1 = jsRound(h * (wide ? 0.46 : 0.3))
            pen.label(wide ? "PACKET FLOW · 45 S · LOG SCALE · ↓ RX ABOVE / ↑ TX BELOW" : "PACKET FLOW · 45 S · LOG", 0, 6, 8.5, c.dim)
            hv = drawChart(0, chartY0, cx1, chartY1, true, ptr.inside && ptr.y < chartY1 ? ptr.x : nil)
            readout(4, chartY0 + 10, true, hv ? HVR.rx : N.rx, true)
            readout(4, chartY1 - 10, false, hv ? HVR.tx : N.tx, true)
            var s = 0
            while s <= 45 {
                let xx = cx1 - Double(s) / 45 * cx1
                pen.vl(xx, chartY1 + 1, chartY1 + 4, grey(0.3))
                if s % 15 == 0 { pen.text(NET_AX[s], xx, chartY1 + 13, 8.5, 400, c.faint, s == 45 ? .left : s != 0 ? .center : .right) }
                s += 5
            }
            // interface stats (strings rebuilt per 4 Hz tick)
            let stats = ifaceStats(c)
            var ty0: Double
            if wide {
                let sx = w - sideW
                pen.label("INTERFACE · en0", sx, 6, 8.5, c.dim)
                for i in 0..<stats.count {
                    let row = stats[i], yy = 26 + Double(i) * 16
                    pen.text(row.0, sx, yy, fs * 0.95, 400, c.dim)
                    pen.text(pen.fit(row.1, sideW - 90, fs * 0.95, 600), w, yy, fs * 0.95, 600, row.2, .right)
                }
                ty0 = chartY1 + 34
            } else {
                let sy = chartY1 + 34
                pen.label("INTERFACE · en0", 0, sy, 8.5, c.dim)
                let colW2 = (w - 24) / 2
                for i in 0..<stats.count {
                    let row = stats[i], cx = i % 2 != 0 ? colW2 + 24 : 0, yy = sy + 18 + Double(i / 2) * 16
                    pen.text(row.0, cx, yy, fs * 0.95, 400, c.dim)
                    pen.text(pen.fit(row.1, colW2 - 90, fs * 0.95, 600), cx + colW2, yy, fs * 0.95, 600, row.2, .right)
                }
                ty0 = sy + 18 + ceil(Double(stats.count) / 2) * 16 + 18
            }
            // connection table: columns drop out (local, history, share) as the width shrinks
            let cw1 = pen.cw(fs, 400)
            var C0: [Double?] = [0, nil, nil, nil, nil, nil, nil, nil, nil]   // proto local remote state rx tx share hist (total)
            var x = jsRound(cw1 * 6)
            let showLocal = w >= 900
            if showLocal { C0[1] = x; x += jsRound(cw1 * 17) }
            C0[2] = x; let remW = jsRound(cw1 * (w >= 760 ? 26 : 20)); x += remW + 8
            C0[3] = x; x += jsRound(cw1 * 11)
            let cRx = x + jsRound(cw1 * 6), cTx = cRx + jsRound(cw1 * 7)
            C0[4] = cRx; C0[5] = cTx
            x = cTx + 16
            let totW = jsRound(cw1 * 9)
            let showShare = w - totW - x >= 90
            if showShare { C0[6] = x; x += 90 }
            let histW = w - totW - 16 - x
            if histW >= 60 { C0[7] = x }
            pen.hl(0, w, ty0 + 8, cHead)
            for i in 0..<HEAD_N.count { if let hx0 = i == 8 ? w : C0[i] { pen.label((PL.sim.real ? HEAD_R_N : HEAD_N)[i], hx0, ty0, 8.5, c.faint, HEAD_R[i] ? .right : .left) } }
            let rowH = clamp((h - ty0 - 22) / Double(conns.count), 15, 34)
            var maxR = 1.0; for q in 0..<conns.count { maxR = max(maxR, score(conns[q])) }
            for i in 0..<order.count {
                let o = conns[order[i]]
                let target = ty0 + 16 + Double(i) * rowH
                o.y = o.y.isNaN ? target : damp(o.y, target, 14, rdt)
                let yy = o.y + rowH / 2
                let est = isUp(o.c), udp = o.c.proto == "udp"
                let fresh = clamp(1 - (now - o.stT) / 1.5)
                let hot = ptr.inside && ptr.y >= o.y && ptr.y < o.y + rowH
                if hot { pen.rect(0, jsRound(o.y), w, jsRound(rowH) - 1, cHot) }
                let main = est ? c.fg2 : c.faint
                pen.text(o.c.proto, 0, yy, fs, 400, est ? c.dim : c.faint)
                if let lx = C0[1] { pen.text(o.c.local, lx, yy, fs, 400, est ? c.dim : c.faint) }
                pen.text(pen.fit(o.c.remote, remW, fs, 500), C0[2]!, yy, fs, est ? 600 : 400, i == 0 && est ? c.hi : main)
                pen.text(udp ? "—" : o.c.state, C0[3]!, yy, fs, 500, fresh > 0 && !udp ? ca(c.hi, 0.55 + 0.45 * fresh) : est ? c.dim : c.faint)
                pen.text(o.rxS, cRx, yy, fs, 600, main, .right)
                pen.text(o.txS, cTx, yy, fs, 400, est ? c.dim : c.faint, .right)
                let share = score(o) / maxR
                if let sx = C0[6] {
                    pen.rect(sx, jsRound(yy) - 2, 74, 4, cShare)
                    pen.rect(sx, jsRound(yy) - 2, max(1, jsRound(74 * share)), 4, est ? grey(0.55) : grey(0.3))
                }
                // history sparkline (log): one path per connection per 4 Hz tick, in row-local y, drawn at the row
                if let hx0 = C0[7] {
                    let ctx = pen.ctx
                    if o.hpVer != netVer || o.hpW != histW || o.hpH != rowH || o.hpX != hx0 {
                        o.hpVer = netVer; o.hpW = histW; o.hpH = rowH; o.hpX = hx0
                        let p = o.hp
                        p.reset()
                        let hn = o.hist.n
                        for kk in 0..<hn {
                            let xx = hx0 + Double(kk) / Double(hn - 1) * histW
                            let y2 = rowH - 3 - lv(o.hist.get(kk)) * (rowH - 6)
                            if kk > 0 { p.lineTo(xx, y2) } else { p.moveTo(xx, y2) }
                        }
                    }
                    ctx.save(); ctx.translate(0, o.y)
                    ctx.strokeStyle = est ? cHistE : cHistO; ctx.lineWidth = 1; ctx.stroke(o.hp)
                    ctx.restore()
                }
                pen.text(o.totS, w, yy, fs, 400, est ? c.dim : c.faint, .right)
            }
            if hv { mk.reset(); setMeta(api, ["−\(PL.toFixed(HVR.ago, 1))s · ↓ \(fmtBps(HVR.rx)) · ↑ \(fmtBps(HVR.tx))", "↓ \(fmtBps(HVR.rx)) · ↑ \(fmtBps(HVR.tx))"], c.fg2) }
            else if mk.changed(-1 - Double(netVer * 4096 + conns.count * 64 + estab)) {
                let pk = PL.si(pps, 1)
                if PL.sim.real { setMeta(api, ["\(conns.count) interfaces · \(estab) up · \(pk) pkt/s", "\(conns.count) if · \(estab) up · \(pk) pkt/s", "\(conns.count) if · \(estab) up"]) }
                else { setMeta(api, ["\(conns.count) connections · \(estab) established · \(pk) pkt/s", "\(conns.count) conn · \(estab) estab · \(pk) pkt/s", "\(conns.count) conn · \(estab) estab"]) }
            }
        }
        xhEmit("netio", hv ? HVR.ago : nil)
        footAcc += rdt
        if footAcc > 0.5 {
            footAcc = 0
            var parts: [(String, Color?)] = [("Σ ↓", nil), (fmtBytes(N.rxTotal), c.fg2), (" ↑", nil), (fmtBytes(N.txTotal), c.fg2)]
            if ex || w >= 228 { parts += [(" · ", nil), (PL.si(pps, 1), c.fg2), (" pkt/s", nil)] }
            parts += [(" · drops ", nil), (String(N.drops), N.drops > 0 ? c.pink : c.fg2)]
            setFoot(api, parts)
        }
    }
}

/* ================================================================ EVENT BUS / TRACE */
private let LANES = ["dispatch", "land", "complete", "status", "outcome", "match", "log", "proc", "gc", "alert", "annotate", "phase"]
private let LANE_TYPES: [EvType] = [.dispatch, .land, .complete, .status, .outcome, .match, .log, .proc, .gc, .alert, .annotate, .phase]
private let NL = 12
/// lane index per EvType.rawValue (-1: not traced)
private let LI: [Int] = {
    var a = [Int](repeating: -1, count: EvType.allCases.count)
    for (i, t) in LANE_TYPES.enumerated() { a[t.rawValue] = i }
    return a
}()
private let LI_dispatch = 0, LI_land = 1, LI_complete = 2, LI_alert = 9, LI_annotate = 10, LI_phase = 11
private let KEEP = 66.0
private let LANES_UP = LANES.map { $0.uppercased() }
private let LABELLED: [Bool] = LANES.map { ["phase", "alert", "gc", "annotate", "outcome"].contains($0) }
private let AX_LAB: [String] = (0...60).map { $0 == 0 ? "now" : "−\($0)s" }

private final class BusEv {
    let t: Double, lane: Int, text: String, paper: Int, agent: Int, col: Color, a: Double, travel: Double
    var link: BusEv? = nil
    var done = false
    var lt: String? = nil, ts: String? = nil
    var type: String { LANES[lane] }
    init(t: Double, lane: Int, text: String, paper: Int, agent: Int, col: Color, a: Double, travel: Double) {
        self.t = t; self.lane = lane; self.text = text; self.paper = paper; self.agent = agent; self.col = col; self.a = a; self.travel = travel
    }
}

final class BusPanel: Panel {
    // scrolls with time: redrawn every display frame (cached strings keep frame() cheap)
    var fps: Double { 60 }
    private var evs: [BusEv] = []              // {t, lane, text, paper, agent, col, a, link, done, travel}
    private var pendD: [BusEv?] = [], pendL: [BusEv?] = []    // per agent
    private var ledT = [Double](repeating: -99, count: 12)
    private var cv: Canvas!
    private var pen: Pen!
    private let ptr = Ptr()
    private let mk = MetaKey()
    private var latest: BusEv? = nil, metaAcc = 9.0, footAcc = 9.0, lastReal = 0.0, hoverEv: BusEv? = nil, hoverPaper = -1
    private var bootT = 0.0
    // per-frame scratch + memoised labels, hoisted so frame() allocates nothing at deck size
    private var LANE_Y = [Double](repeating: 0, count: 12), LANE_N = [Int](repeating: 0, count: 12), LANE_T = [Double](repeating: 0, count: 12), LANE_LIM = [Double](repeating: 0, count: 12)
    private var LANE_COL: [Color]? = nil, LANE_RK = [Int](repeating: -1, count: 12), LANE_RS = [String](repeating: "", count: 12)
    private var FOOT_BINS = [Int](repeating: 0, count: 60)
    private var bufN = -1, bufLab = ""
    private var relC: [Int: String] = [:]
    private var geo = (x0: 0.0, x1: 0.0, span: 1.0, y0: 0.0, y1: 0.0, laneH: 1.0, T: 0.0, WIN: 30.0, dpr: 2.0, valid: false)
    private let cGrid = hx("#171717"), cL0 = hx("#141414"), cL1 = hx("#171717"), cLedOff = hx("#2c2c2c"), cLedOff2 = hx("#242424"), cPanel = hx("#101010")
    private let cBar = hx("#171717"), cTail = hx("#232323"), cPhase = rgbaC(255, 255, 255, 0.1), cSpan = rgbaC(232, 232, 232, 0.55)
    private let cHead = rgbaC(255, 255, 255, 0.22), cXo = rgbaC(236, 236, 236, 0.3), cHv = rgbaC(255, 255, 255, 0.12), cE8 = hx("#e8e8e8")

    private var P: [Paper] { PL.sim.papers }
    private var A: [Agent] { PL.sim.agents }
    private func pid(_ i: Int) -> String { i >= 0 && i < P.count ? P[i].id : "—" }
    private func aid(_ i: Int) -> String { i >= 0 && i < A.count ? A[i].id : "—" }
    /// '+m:ss' / '−m:ss' relative to boot (time-grid labels), memoised per second
    private func relLabel(_ rel: Int) -> String {
        if let s = relC[rel] { return s }
        let s = (rel < 0 ? "−" : "+") + PL.mmss(Double(abs(rel)))
        if relC.count > 4000 { relC.removeAll() }
        relC[rel] = s
        return s
    }
    private func shortOf(_ e: BusEv) -> String {
        e.type + " " + (e.paper >= 0 ? pid(e.paper) : e.agent >= 0 ? "a" + aid(e.agent) : e.text.split(separator: " ").prefix(2).joined(separator: " "))
    }

    private func style(_ lane: Int, _ d: Ev) -> (Color, Double) {
        let c = colors()
        switch LANES[lane] {
        case "dispatch": return (c.pink, 0.95)
        case "land": return (c.fg, 0.95)
        case "complete": return !d.ok ? (c.pink, 0.8) : (c.fg2, 0.7)
        case "status": return d.to == "done" ? (c.green, 0.8) : (c.fg2, 0.55)
        case "outcome": return d.result == "review" ? (c.pink, 1) : (c.green, 1)
        case "match": return d.kind == 3 ? (c.pink, 0.85) : d.kind == 2 ? (c.green, 0.8) : (c.fg2, 0.5)
        case "log": return (c.fg2, 0.42)
        case "proc": return d.procKind == "exit" ? (c.fg2, 0.3) : (c.fg2, 0.55)
        case "gc": return (c.amber, 0.9)
        case "alert": return (d.level == "crit" ? c.red : c.amber, 1)
        case "annotate": return (c.lav, 0.85)
        case "phase": return (c.hi, 1)
        default: return (c.fg2, 0.5)
        }
    }
    private func describe(_ lane: Int, _ d: Ev) -> String {
        switch LANES[lane] {
        case "dispatch": return "\(aid(d.agent)) \(d.role) → \(pid(d.paper))"
        case "land": return "\(pid(d.paper)) ← \(aid(d.agent))"
        case "complete": return "\(aid(d.agent)) done \(pid(d.paper))\(!d.ok ? " · mismatch" : "")"
        case "status": return "\(pid(d.paper)) \(d.from) → \(d.to)"
        case "outcome": return "\(pid(d.paper)) \(d.result)"
        case "match":
            let ms = PL.sim.methods
            return "\(d.method >= 0 && d.method < ms.count ? ms[d.method].id : "M?") scene \(PL.pad(d.scene + 1)) = \(PL.toFixed(d.value, 2))"
        case "log": return "\(d.seq) \(d.verb) \(d.text)".trimmingCharacters(in: .whitespaces)
        case "proc": return "\(d.procKind) \(d.proc != nil ? d.proc!.name + " " + String(d.proc!.pid) : "")".trimmingCharacters(in: .whitespaces)
        case "gc": return "reclaim \(PL.toFixed(d.freed, 1)) GB"
        case "alert": return d.text.isEmpty ? "alert" : d.text
        case "annotate": return "\(d.title)\(d.paper >= 0 ? " @ " + pid(d.paper) : "")"
        case "phase": return "\(PL.pad(d.index + 1)) \(d.name)"
        default: return LANES[lane]
        }
    }
    @discardableResult private func add(_ d: Ev, _ t: Double) -> BusEv? {
        let lane = LI[d.type.rawValue]
        if lane < 0 { return nil }
        let (col, a) = style(lane, d)
        let ev = BusEv(t: t, lane: lane, text: describe(lane, d), paper: d.paper, agent: d.agent, col: col, a: a, travel: d.travel)
        let ag = d.agent
        if lane == LI_dispatch && ag >= 0 && ag < pendD.count { pendD[ag] = ev }
        else if lane == LI_land && ag >= 0 && ag < pendL.count {
            if let dd = pendD[ag], dd.t <= t { ev.link = dd; dd.done = true; pendD[ag] = nil }
            pendL[ag] = ev
        } else if lane == LI_complete && ag >= 0 && ag < pendL.count {
            if let ll = pendL[ag], ll.t <= t { ev.link = ll; ll.done = true; pendL[ag] = nil }
        }
        evs.append(ev)
        return ev
    }

    /** the 34 s before boot, rebuilt with the sim's own job model (idle 0.4–2.4 s, transit 1.1–1.8 s,
     *  work 3.5–9.5 s, x1.3 for build); agents working at boot get their real job joined to the present */
    private func backfill() {
        let sim = PL.sim!, P = self.P, A = self.A
        let r = PL.mulberry32(0xb05e)
        let now = sim.t, T0 = now - 34
        var raw: [(Double, Ev)] = []
        func push(_ t: Double, _ d: Ev) { if t > T0 - 14 && t < now { raw.append((t, d)) } }
        func ev(_ ty: EvType, agent: Int = -1, paper: Int = -1, role: String = "") -> Ev { var e = Ev(ty); e.agent = agent; e.paper = paper; e.role = role; return e }
        let FLOW: [String: [(Int, Int)]] = ["read": [(0, 1), (1, 2)], "build": [(2, 3), (3, 4)], "review": [(4, 5)], "UI": []]
        for a in A {
            var end = now - (0.3 + r() * 1.8)
            if a.state == "working" && a.paper >= 0 {
                let land = now - clamp(a.progress) * (a.dur != 0 ? a.dur : 6)
                let tr = a.travel != 0 ? a.travel : 1.1 + r() * 0.7
                var d = ev(.dispatch, agent: a.i, paper: a.paper, role: a.role); d.travel = tr; push(land - tr, d)
                var l = ev(.log, paper: a.paper); l.verb = DATA.ROLE_VERB[a.role] ?? ""; l.text = a.task; push(land - tr + 0.02, l)
                push(land, ev(.land, agent: a.i, paper: a.paper, role: a.role))
                end = land - tr
            }
            var t = end
            while t > T0 - 14 {
                let tc = t - (0.4 + r() * 2.0)
                let work = (3.5 + r() * 6) * (a.role == "build" ? 1.3 : 1)
                let tl = tc - work, tr = 1.1 + r() * 0.7, td = tl - tr
                let paper = Int(floor(r() * Double(P.count)))
                let ok = a.role != "review" || r() < 0.8
                var d = ev(.dispatch, agent: a.i, paper: paper, role: a.role); d.travel = tr; push(td, d)
                var l = ev(.log, paper: paper); l.verb = DATA.ROLE_VERB[a.role] ?? ""; l.text = PL.pick(DATA.TASKS[a.role] ?? [""], r); push(td + 0.02, l)
                push(tl, ev(.land, agent: a.i, paper: paper, role: a.role))
                let fl = FLOW[a.role] ?? []
                if !fl.isEmpty {
                    let (f, to) = fl[Int(floor(r() * Double(fl.count)))]
                    if a.role == "review" {
                        var o = ev(.outcome, paper: paper); o.result = ok ? "match" : "review"; push(tc, o)
                        var m = Ev(.match); m.method = Int(floor(r() * 11)); m.scene = Int(floor(r() * 14))
                        m.value = ok ? 0.78 + r() * 0.22 : 0.5 + r() * 0.5
                        m.kind = ok ? 2 : (r() < 0.5 ? 3 : 1)
                        push(tc, m)
                    }
                    var s = ev(.status, paper: paper); s.from = STAGES[f]; s.to = STAGES[to]; push(tc + 0.001, s)
                }
                var cpl = ev(.complete, agent: a.i, paper: paper, role: a.role); cpl.ok = ok; push(tc + 0.002, cpl)
                t = td
            }
        }
        // ambient traffic at the sim's own rates
        let PROCS = DATA.SPAWNABLE
        var t = T0 - 14
        while t < now {
            if r() < 0.22 {
                let pidN = 40000 + Int(floor(r() * 9000)); let name = PL.pick(PROCS, r)
                let pr = Proc(pid: pidN, name: name, user: "lab", base: 0, thr: 1, time: 0, prio: 31)
                var s = Ev(.proc); s.procKind = "spawn"; s.proc = pr; push(t, s)
                var x = Ev(.proc); x.procKind = "exit"; x.proc = pr; push(t + 3 + r() * 11, x)
            }
            if r() < 0.025 { var g = Ev(.gc); g.freed = 0.6 + r() * 2.6; push(t, g) }
            t += 0.25
        }
        t = T0 - 14 + r() * 2
        while t < now {
            let role = PL.pick(DATA.ROLES, r)
            var l = Ev(.log); l.verb = DATA.ROLE_VERB[role] ?? ""; l.text = PL.pick(DATA.TASKS[role] ?? [""], r); l.paper = Int(floor(r() * Double(P.count))); push(t, l)
            t += 1.1 + r() * 1.3
        }
        t = T0 - 14 + r() * 4
        while t < now {
            let eq = PL.pick(DATA.EQUATIONS, r)
            var an = Ev(.annotate); an.title = eq.0; an.paper = Int(floor(r() * Double(P.count))); push(t, an)
            t += 4.5 + r() * 3
        }
        let ph = DATA.PHASES.count
        for k in 1...3 {
            let tt = now - Double(k) * DATA.PHASE_DUR, idx = ((sim.phase - k) % ph + ph) % ph
            var p = Ev(.phase); p.index = idx; p.name = DATA.PHASES[idx]; push(tt, p)
        }
        // stable sort on time (JS Array.prototype.sort is stable)
        let order = raw.indices.sorted { raw[$0].0 != raw[$1].0 ? raw[$0].0 < raw[$1].0 : $0 < $1 }
        for i in order { add(raw[i].1, raw[i].0) }
        // the current phase started at boot
        var cp = Ev(.phase); cp.index = sim.phase; cp.name = DATA.PHASES[sim.phase]
        add(cp, now - 0.001)
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        XH.install()
        cv = api.canvas()
        pen = Pen(cv)
        api.footRuns = []   // the footer is filled on the first frame: reserve its line now so the body is laid out once
        let sim = PL.sim!
        pendD = [BusEv?](repeating: nil, count: A.count); pendL = pendD
        bootT = sim.t; lastReal = PL.time.real
        backfill()
        latest = evs.last
        PL.bus.onAny { [weak self] d in
            guard let s = self, let ev = s.add(d, PL.sim.t) else { return }
            s.ledT[ev.lane] = PL.time.real
            s.latest = ev
            // retention also runs here: a hidden panel gets no frame(), so trimming only while drawing would let
            // the buffer grow without bound
            let T = PL.sim.t
            if let f = s.evs.first, f.t < T - KEEP - 2 { var cut = 0; while cut < s.evs.count && s.evs[cut].t < T - KEEP { cut += 1 }; s.evs.removeFirst(cut) }
            if s.evs.count > 4000 { s.evs.removeFirst(s.evs.count - 4000) }
        }
    }
    func expand(_ on: Bool, _ api: PanelAPI) { api.invalidate() }

    /// the event mark nearest to (x, y) in its lane (≤ 6 px), from the last frame's geometry
    private func pick(_ px: Double, _ py: Double) -> BusEv? {
        let g = geo
        if !g.valid || py < g.y0 || py >= g.y1 { return nil }
        let lane = qf((py - g.y0) / g.laneH)
        var best: BusEv? = nil, bestD = 6.0
        for e in evs where e.lane == lane && e.t >= g.T - g.WIN {
            let x = snapD(g.x1 - ((g.T - e.t) / g.WIN) * g.span, g.dpr)
            if x < g.x0 { continue }
            let d = abs(px - x)
            if d < bestD { bestD = d; best = e }
        }
        return best
    }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        trackPointer(ptr, e, api)
        switch e.kind {
        case .leave: if hoverPaper >= 0 { hoverPaper = -1; PL.bus.emit(Ev(.hover, paper: -1, source: "bus")) }
        case .click:
            let ev = hoverEv ?? pick(e.x, e.y)
            if let h = ev, h.paper >= 0 { PL.bus.emit(Ev(.select, paper: h.paper, source: "bus")) }
        default: break
        }
    }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let c = colors(), sim = PL.sim!
        let now = PL.time.real
        let rdt = min(0.25, max(0, now - lastReal)); lastReal = now
        let T = sim.t
        // retention
        var cut = 0; while cut < evs.count && evs[cut].t < T - KEEP { cut += 1 }
        if cut > 0 { evs.removeFirst(cut) }
        let pruneT = T - KEEP
        for i in 0..<pendD.count { if let v = pendD[i], v.t < pruneT { pendD[i] = nil }; if let v = pendL[i], v.t < pruneT { pendL[i] = nil } }

        pen.begin()
        cv.dirty = false
        let w = cv.w, h = cv.h, ex = api.expanded, dpr = cv.dpr
        let WIN = ex ? 60.0 : 30.0
        let narrow = ex && w < 560   // phone: lanes keep the width, the stats table shrinks to counts
        let right = ex ? (narrow ? 48.0 : 230) : 6
        let axisH = ex ? 22.0 : h > 130 ? 10 : 0
        // expanded: lanes up to 36 px tall, the rest goes to the tail log
        let logH = ex ? jsRound(max(clamp(h * 0.26, 120, 220), h - 16 - axisH - Double(NL) * 36)) : 0
        let y0 = ex ? 16.0 : 0, y1 = h - logH - axisH
        let laneH = (y1 - y0) / Double(NL)
        // dense instrument look: name every lane down to a 6.5 px pitch (6 px type), float a single name below that
        let lfs = ex ? 9 : clamp(laneH * 0.9, 6, 9)
        let allLabels = ex || laneH >= 6.5
        let gut = ex ? (narrow ? 70.0 : 84) : jsRound(min(w * 0.22, 8 * pen.cw(lfs, 400) + 5))
        let x0 = gut, x1 = w - right, span = x1 - x0
        // xOf(tt) = x1 - ((T - tt) / WIN) * span, inlined below; lane centres LY[ln]
        for ln in 0..<NL { LANE_Y[ln] = jsRound(y0 + (Double(ln) + 0.5) * laneH) }
        let LY = LANE_Y
        let mh = max(3, min(ex ? 15 : 99, floor(laneH) - (ex ? 6 : 3)))
        let sel = selectedPaper()
        geo = (x0, x1, span, y0, y1, laneH, T, WIN, dpr, true)

        // time grid: every 5 s (aligned to sim time) + boot marker; lines step by device pixels
        let lblEvery = max(1, Int(ceil(56 / (span * 5 / WIN))))
        var s = ceil((T - WIN) / 5) * 5
        while s <= T {
            let xx = x1 - ((T - s) / WIN) * span
            pen.vlD(xx, y0, y1, cGrid)
            if ex {
                let rel = qr(s - bootT)
                pen.vl(xx, y1, y1 + 3, grey(0.3))
                if xx > x0 + 20 && xx < x1 - 30 && qr(s / 5) % lblEvery == 0 { pen.text(relLabel(rel), xx, y1 + 12, 8.5, 400, c.faint, .center) }
            }
            s += 5
        }
        if ex { pen.text("now", x1, y1 + 12, 8.5, 400, c.dim, .right) }
        if T - bootT < WIN {
            let bx = x1 - ((T - bootT) / WIN) * span
            pen.dashVD(bx, y0, y1, grey(0.32), 2, 2)
            if ex { pen.label("BOOT", bx + 4, y1 - 6, 7.5, c.faint) }
        }
        // lanes: baselines + labels + LEDs + counts
        for q in 0..<NL { LANE_N[q] = 0; LANE_T[q] = -1e9 }
        for q in 0..<evs.count { let e = evs[q]; if e.t >= T - WIN { LANE_N[e.lane] += 1; LANE_T[e.lane] = e.t } }
        let counts = LANE_N, lastT = LANE_T
        var mx = 1; for q in 0..<NL { mx = max(mx, counts[q]) }
        if ex && LANE_COL == nil {
            var a = Ev(.match); a.ok = true; a.result = "match"; a.kind = 2
            LANE_COL = (0..<NL).map { style($0, a).0 }
        }
        for ln in 0..<NL {
            let y = LY[ln]
            pen.hl(x0, x1, y, ln % 2 != 0 ? cL0 : cL1)
            // shared pulse envelope for the onset (same instant / shape as the other panels), short glow after
            let led = max(env(now - ledT[ln]), 0.35 * exp(-(now - ledT[ln]) / 0.8))
            let lab = ex ? LANES_UP[ln] : LANES[ln]
            let labCol = led > 0.05 ? ca(cE8, 0.35 + 0.65 * led) : counts[ln] != 0 ? c.dim : c.faint
            if ex { pen.label(narrow ? pen.fit(lab, gut - 4, lfs, 500, 0.08) : lab, 0, y, lfs, labCol) }
            else if allLabels { pen.text(pen.fit(lab, gut - 3, lfs, 400), 0, y + 0.5, lfs, 400, labCol) }
            else { pen.rect(gut - 5, y, 2, 1, led > 0.05 ? ca(.white, 0.3 + 0.7 * led) : cLedOff) }
            pen.rect(x1 + 2, y - 1, 2, 3, led > 0.05 ? ca(.white, 0.25 + 0.75 * led) : cLedOff2)
            if ex && narrow { pen.text(istr(counts[ln]), w, y, 9.5, 600, counts[ln] != 0 ? c.fg2 : c.faint, .right) }
            else if ex {
                let bx = x1 + 22
                let lc = LANE_COL![ln]
                pen.text(istr(counts[ln]), bx + 28, y, 9.5, 600, counts[ln] != 0 ? c.fg2 : c.faint, .right)
                let rk = counts[ln] * 64 + Int(WIN)
                if LANE_RK[ln] != rk { LANE_RK[ln] = rk; LANE_RS[ln] = PL.toFixed(Double(counts[ln]) / WIN, 2) }
                pen.text(LANE_RS[ln], bx + 74, y, 9.5, 400, counts[ln] != 0 ? c.dim : c.faint, .right)
                pen.text(counts[ln] != 0 ? fmtAgoC(T - lastT[ln]) : "—", bx + 122, y, 9.5, 400, led > 0.05 ? c.hi : c.dim, .right)
                pen.rect(bx + 134, y - 2, w - bx - 134, 4, cBar)
                pen.rect(bx + 134, y - 2, max(counts[ln] != 0 ? 1 : 0, jsRound((w - bx - 134) * Double(counts[ln]) / Double(mx))), 4, lc == c.fg2 || lc == c.fg ? grey(0.5) : ca(lc, 0.75))
            }
        }
        if !allLabels {
            // tight lanes: one floating name for the hovered lane, else the lane that fired last
            var fl = -1
            if ptr.inside && ptr.y >= y0 && ptr.y < y1 { fl = qf((ptr.y - y0) / laneH) }
            else if let l = latest, now - ledT[l.lane] < 4 { fl = l.lane }
            if fl >= 0 && fl < NL {
                let yy = clamp(LY[fl], y0 + lfs / 2 + 1, y1 - lfs / 2 - 1), lab = pen.fit(LANES[fl], gut - 9, lfs, 500)
                pen.rect(0, yy - lfs / 2 - 1, pen.tw(lab, lfs, 500) + 2, lfs + 2, cPanel)
                pen.text(lab, 0, yy + 0.5, lfs, 500, c.fg2)
                pen.rect(gut - 5, LY[fl], 3, 1, c.hi)
            }
        }
        if ex && narrow { pen.label(WIN == 60 ? "IN 60S" : "IN 30S", w, 6, 8, c.faint, .right) }
        else if ex {
            let bx = x1 + 22
            pen.label(WIN == 60 ? "IN 60S" : "IN 30S", bx + 28, 6, 8, c.faint, .right)
            pen.label("EV/S", bx + 74, 6, 8, c.faint, .right)
            pen.label("LAST", bx + 122, 6, 8, c.faint, .right)
            pen.label("SHARE", bx + 134, 6, 8, c.faint)
            pen.label("LANE", 0, 6, 8, c.faint)
        }
        // phase cuts across every lane
        for q in 0..<evs.count { let e = evs[q]; if e.lane == LI_phase && e.t >= T - WIN { pen.vlD(x1 - ((T - e.t) / WIN) * span, y0, y1, cPhase) } }

        let ctx = pen.ctx
        // links: dispatch → land (and in-flight transits), land → complete spans (expanded)
        ctx.lineWidth = 1
        for q in 0..<evs.count {
            let e = evs[q]
            if e.t < T - WIN - 3 { continue }
            if e.lane == LI_land, let d = e.link {
                ctx.strokeStyle = caq(c.pink, qr((d.paper == sel ? 0.9 : 0.34) * (0.55 + 0.45 * exp(-(T - e.t) / 10)) * 1000))
                ctx.beginPath(); ctx.moveTo(x1 - ((T - d.t) / WIN) * span + 0.5, LY[LI_dispatch] + 0.5); ctx.lineTo(x1 - ((T - e.t) / WIN) * span + 0.5, LY[LI_land] + 0.5); ctx.stroke()
            } else if e.lane == LI_dispatch && !e.done && T - e.t < 6 {
                let k = clamp((T - e.t) / max(0.3, e.travel != 0 ? e.travel : 1.4))
                let xa = x1 - ((T - e.t) / WIN) * span, ya = LY[LI_dispatch]
                let xb = x1, yb = lerp(ya, LY[LI_land], k)
                ctx.setLineDash(DASH22)
                ctx.strokeStyle = ca(c.pink, 0.75)
                ctx.beginPath(); ctx.moveTo(xa + 0.5, ya + 0.5); ctx.lineTo(xb, yb + 0.5); ctx.stroke()
                ctx.setLineDash(NODASH)
            } else if e.lane == LI_complete, let l = e.link, e.paper >= 0 && (e.paper == sel || (hoverEv != nil && e.paper == hoverEv!.paper)) {
                ctx.strokeStyle = cSpan
                ctx.beginPath(); ctx.moveTo(x1 - ((T - l.t) / WIN) * span + 0.5, LY[LI_land] + 0.5); ctx.lineTo(x1 - ((T - e.t) / WIN) * span + 0.5, LY[LI_complete] + 0.5); ctx.stroke()
            }
        }
        // marks: x snapped to device pixels (they scroll in one-device-pixel steps)
        var best: BusEv? = nil, bestD = 6.0
        let hvLane = ptr.inside && ptr.y >= y0 && ptr.y < y1 ? qf((ptr.y - y0) / laneH) : -1
        for q in 0..<evs.count {
            let e = evs[q]
            if e.t < T - WIN { continue }
            let x = jsRound((x1 - ((T - e.t) / WIN) * span) * dpr) / dpr
            if x < x0 { continue }
            let age = T - e.t
            let fresh = exp(-age / 0.7)
            let y = LY[e.lane]
            let hl = e.paper >= 0 && e.paper == sel
            let al = e.a * (0.5 + 0.5 * exp(-age / (WIN * 0.45)))
            let hgt = mh + (fresh > 0.2 ? 2 : 0) + (hl ? 2 : 0)
            let wdt: Double = fresh > 0.3 || hl || e.lane == LI_phase || e.lane == LI_alert ? 2 : 1
            let ry = y - Double(Int(hgt) >> 1)
            if fresh > 0.05 {
                ctx.fillStyle = caq(.white, qr((al > fresh ? al : fresh) * 1000)); ctx.fillRect(x, ry, wdt, hgt)
                ctx.fillStyle = caq(e.col, qr((1 - fresh) * al * 1000)); ctx.fillRect(x, ry, wdt, hgt)
            } else { ctx.fillStyle = hl ? c.hi : caq(e.col, qr(al * 1000)); ctx.fillRect(x, ry, wdt, hgt) }
            if hvLane == e.lane { let d = abs(ptr.x - x); if d < bestD { bestD = d; best = e } }
        }
        // expanded: text for the sparse lanes, newest first, never overlapping the label to its right
        if ex {
            for q in 0..<NL { LANE_LIM[q] = x1 - 4 }
            var k = evs.count - 1
            while k >= 0 {
                let e = evs[k]
                if e.t < T - WIN { break }
                k -= 1
                if !LABELLED[e.lane] { continue }
                let x = snapD(x1 - ((T - e.t) / WIN) * span, dpr)
                if e.lt == nil { e.lt = e.lane == LI_annotate ? (e.text.components(separatedBy: " @ ").first ?? e.text).lowercased() : e.text }
                let room = LANE_LIM[e.lane] - (x + 5)
                if room < 40 { continue }
                let txt = pen.fit(e.lt!, min(170, room - 6), 8, 400)
                pen.text(txt, x + 5, LY[e.lane] - 0.5, 8, 400, ca(e.col, 0.75))
                LANE_LIM[e.lane] = x - 3
            }
        }
        // write head
        pen.vl(x1, y0, y1, cHead)
        // shared time crosshair: hovering the lanes emits it; another panel's age is drawn here
        var xhOwn: Double? = nil
        if ptr.inside && ptr.x >= x0 && ptr.x <= x1 && ptr.y >= y0 && ptr.y < y1 { xhOwn = ((x1 - ptr.x) / span) * WIN }
        else if let a = xhAge("bus"), a < WIN { pen.vl(x1 - (a / WIN) * span, y0, y1, cXo) }
        xhEmit("bus", xhOwn)
        // hover
        if best !== hoverEv {
            hoverEv = best
            let p = best != nil && best!.paper >= 0 ? best!.paper : -1
            if p != hoverPaper { hoverPaper = p; PL.bus.emit(Ev(.hover, paper: p, source: "bus")) }
        }
        if let b = best {
            let x = snapD(x1 - ((T - b.t) / WIN) * span, dpr), y = LY[b.lane]
            pen.box(x - 1, y - Double(Int(mh) >> 1) - 1, 3, mh + 2, c.hi, 1)
            pen.vlD(x, y0, y1, cHv)
        }
        if axisH != 0 && !ex {
            var s2 = 0
            while Double(s2) <= WIN { let xx = x1 - Double(s2) / WIN * span; pen.text(AX_LAB[s2], xx, h - 4, 7, 400, c.faint, Double(s2) == WIN ? .left : s2 != 0 ? .center : .right); s2 += 10 }
        }
        // expanded: tail log
        if ex {
            let ly0 = h - logH + 14
            pen.hl(0, w, ly0 - 10, cTail)
            pen.label("TAIL", 0, ly0, 8.5, c.dim)
            if bufN != evs.count { bufN = evs.count; bufLab = "\(evs.count) BUFFERED · \(Int(KEEP)) S RETENTION" }
            pen.label(bufLab, w, ly0, 8.5, c.faint, .right)
            let lh = 15.0
            let n = qf((logH - 24) / lh)
            var k = 0
            while k < n && k < evs.count {
                let e = evs[evs.count - 1 - k]
                let yy = ly0 + 16 + Double(k) * lh
                let al = k == 0 ? 1 : max(0.3, 1 - Double(k) * 0.08)
                if e.ts == nil { let tt = e.t - bootT; e.ts = (tt < 0 ? "-" : "+") + PL.pad(Int(floor(abs(tt))), 4) + "." + String(Int(floor((abs(tt) * 10).truncatingRemainder(dividingBy: 10)))) }
                pen.text(e.ts!, 0, yy, 9.5, 400, ca(c.faint, al * 1.5))
                pen.rect(76, yy - 3, 6, 6, ca(e.col, al * e.a))
                pen.text(LANES[e.lane], 90, yy, 9.5, 500, ca(c.dim, al * 1.3))
                pen.text(pen.fit(e.text, w - 190, 9.5, k != 0 ? 400 : 700), 170, yy, 9.5, k != 0 ? 400 : 700, ca(k != 0 ? c.fg2 : c.hi, al))
                k += 1
            }
        }
        // meta + footer
        metaAcc += rdt
        if let b = best { mk.reset(); setMeta(api, ["\(b.type) \(b.text) · \(fmtAgo(max(0, T - b.t))) ago", "\(b.type) \(b.text)", shortOf(b)], c.fg2) }
        else if metaAcc > 0.2, let l = latest {
            metaAcc = 0
            if mk.changed(Double(UInt(bitPattern: ObjectIdentifier(l).hashValue) & 0xffffffffffff)) {
                setMeta(api, ["\(l.type) \(l.text)", shortOf(l), l.type], l.lane == LI_dispatch ? c.pink : l.lane == LI_alert ? c.amber : nil)
            }
        }
        footAcc += rdt
        if footAcc > 0.5 {
            footAcc = 0
            var n = 0, n5 = 0, peak = 0
            let win = Int(WIN)
            for i in 0..<win { FOOT_BINS[i] = 0 }
            for e in evs {
                if e.t < T - WIN { continue }
                n += 1; if e.t >= T - 5 { n5 += 1 }
                let b = min(win - 1, qf(T - e.t))
                FOOT_BINS[b] += 1
                if FOOT_BINS[b] > peak { peak = FOOT_BINS[b] }
            }
            var parts: [(String, Color?)] = [("", nil), (PL.toFixed(Double(n5) / 5, 1), c.fg2), (" ev/s · ", nil), (String(n), c.fg2), (" in \(win)s", nil)]
            if ex || w >= 300 { parts += [(" · peak ", nil), (String(peak), c.fg2), ("/s", nil)] }
            // IN FLIGHT = agents dispatching (fibers in transit): the same count the stage HUD shows
            let fl = inFlight()
            if ex || w >= 200 { parts += [(" · in flight ", nil), (String(fl), fl > 0 ? c.pink : c.fg2)] }
            setFoot(api, parts)
        }
    }
}
