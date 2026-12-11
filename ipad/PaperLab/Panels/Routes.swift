// =====================================================================
// ARGUS (iPad) — panel 'routes' · SOURCE / EXTRACTION ROUTES   (port of js/panels/routes.js)
// A 6 x 4 routing table: rows are the kinds of detail pulled out of a paper (equation, settings,
// inputs, assumptions, page refs, missing), columns are the route each detail travels
// PAPER → EXTRACT → CODE → CHECK. Every row carries one token. Tokens are bound to real agent jobs:
//   read  dispatch on a queued paper → PAPER (reading the source)
//   read  dispatch on a read paper   → EXTRACT
//   build dispatch                   → CODE
//   review dispatch                  → CHECK
// While the fiber is in flight the cell fades in (pink underline = dispatch); once the job lands the
// cell is lit and the underline tracks the agent's real progress. On 'complete' the cell flashes
// (inverse video; pink when a review fails) and the token hands off to the next column. A token that
// clears CHECK closes the route (row wash + a glint running PAPER → CHECK). A lane left waiting > 0.9 s
// adopts an in-flight job no other lane carries, so the table keeps tracking the agents between bursts.
// Cross-link: reads PL.stage.selected / .hover (outline / dim outline on the lane's live cell);
// hover a row → 'hover', click → 'select' (again → clear). Type stays >= 7 px: narrow tables switch
// to short row labels instead.
// Expanded: in-flight detail per row, closure strip, dwell stats, column occupancy, closures / 10 s
// and a transition log — all seeded on boot by walking each lane backwards with the sim's job model.
// The closure strips and occupancy show / emit the shared time crosshair ('xhair'). Portrait
// overlays stack table, detail, log and stats at full width.
// =====================================================================
import Foundation

private let ROWS = DATA.ROUTES
private let COLS = DATA.ROUTE_COLS
private let VERB: [String] = [""] + DATA.ROUTE_VERBS      // EXTRACT/CODE/CHECK verbs
private let NC = 4, NR = 6
private let HOLD = 0.45          // s a finished cell holds before the token hands off
private let STRIP_S = 120.0      // closure strip window (expanded)
private let ADOPT_S = 0.9
private let OCC_N = 120          // column occupancy history (sampled every 0.5 s, 60 s window)
// row labels when the PAPER column cannot hold the long forms at 7 px
private let ROWS_SHORT = ["equat.", "setting", "inputs", "assum.", "pg refs", "missing"]
private let ROWS_PAD = DATA.ROUTES.map { $0.padEnd(9) }
private let ROLE_OF = ["read", "read", "build", "review"]
private let COLS_LC = DATA.ROUTE_COLS.map { $0.lowercased() }
private let WAITING = DATA.ROUTE_COLS.map { "waiting · \($0.lowercased())" }
private let LIVE = (0...NR).map { "\($0) live" }
private let DIGITS = (0...64).map { String($0) }
@inline(__always) private func F(_ v: Double) -> Double { max(7, v) }   // canvas text floor (CSS px)

private enum Phase { case wait, travel, work, done }
private enum TKind { case bind, adopt, hand, done, fail, route }

private final class Lane {
    let r: Int
    var col: Int
    var u = 0.0
    var phase: Phase = .wait
    var since: Double
    var agent = -1, paper = -1
    var role = "", task = ""
    var t0 = 0.0, doneT = 0.0, enterT = 0.0
    var lit = [Double](repeating: 0, count: NC), flash = [Double](repeating: 0, count: NC)
    var bad = [Double](repeating: 0, count: NC), act = [Double](repeating: 0, count: NC)
    var spark = -1, sparkT = 0.0, sparkTo = -1, sweep = 0.0
    var closed = 0
    var marks: [Double] = []
    var ping = 0.0
    // render cache
    var closedShown = -1, closedStr = ""
    init(_ r: Int, _ R0: Mulberry32) {
        self.r = r
        col = Int((R0() * 3).rounded(.down))
        since = -R0() * 4
    }
}

/// one transition-log entry (newest last); desc / age strings cached for the log
private final class TransEv {
    let t: Double, r: Int, from: Int, to: Int, kind: TKind, paper: Int, agent: Int, task: String
    var desc: String? = nil
    var fitW = -1.0, fitOut = ""
    var ageQ = Int.min, ageStr = ""
    init(_ t: Double, _ r: Int, _ from: Int, _ to: Int, _ kind: TKind, _ paper: Int, _ agent: Int, _ task: String) {
        self.t = t; self.r = r; self.from = from; self.to = to; self.kind = kind; self.paper = paper; self.agent = agent; self.task = task
    }
}

private struct Dwell { var n = 0; var mean = 0.0; var shownMean = -1.0; var str = "" }

/// table geometry depends on (x0, w, h, ex) only: computed on change, not per frame
private struct TableLayout {
    var x0 = Double.nan, w = -1.0, h = -1.0, ex: Bool? = nil
    var fs = 7.0, rows = DATA.ROUTES, colX: [Double] = [], boxWs: [Double] = []
    var headH = 0.0, pitch = 0.0, boxH = 0.0, pad = 0.0, ulH = 0.0, ulW = 0.0, ulGap = 0.0
}

/// geometry handed from the table to the expanded extras / hit testing (reused, no per-frame allocation)
private final class Geo {
    var rowY = [Double](repeating: 0, count: NR), rowCY = [Double](repeating: 0, count: NR)
    var pitch = 0.0, headH = 0.0, fs = 0.0, boxH = 0.0, right = 0.0, portrait = false
}

private struct Rect4 { var x0: Double, x1: Double, y0: Double, y1: Double }

final class RoutesPanel: Panel {
    var fps: Double { 30 }
    private var cv: Canvas!
    private var ctx: Ctx!

    // ------------------------------------------------------------ state
    private var lanes: [Lane] = []
    private var trans: [TransEv] = []          // transition log (newest last)
    private var dwell = [Dwell](repeating: Dwell(), count: NC)
    private var closedHist = [Double](repeating: 0, count: 18)   // routed per 10 s bucket, last 3 min
    private var closedTotal = 0, histBucket = -1
    /// shared time crosshair (bus 'xhair'): drawn on the closure strips / occupancy (expanded)
    private var xhExt: Double? = nil, xhOwn: Double? = nil
    private var xhAge: Double? { xhOwn ?? xhExt }
    private var occ = [UInt8](repeating: 0, count: NC * OCC_N)
    private var occI = 0, occAcc = 0.0
    private var quiet = false
    private var bound = [Bool](repeating: false, count: 64)
    private var TL = TableLayout()
    private let GEO = Geo(), DGEO = Geo()
    private var geo: Geo? = nil                 // cv._geo (hit testing)
    private var stripGeo: Rect4? = nil, occGeo: Rect4? = nil
    private var hovEmit = -1
    private var metaL = -1, metaC = -1, metaW = -1.0, metaEx: Bool? = nil
    // string caches
    private var cellPaperStr = [[String?]](repeating: [String?](repeating: nil, count: 64), count: NC)
    private var verStr = [String](repeating: "", count: 64), verOf = [Int](repeating: -1, count: 64)
    private var totalShown = -1, totalStr = "", hmShown = -1.0, hmStr = ""
    private struct FitKey: Hashable { let s: String; let k: Int }
    private var FITC: [FitKey: (w: Double, out: String)] = [:]

    // colours (built once)
    private let c8e = Color(hex: "#8e8e8e"), c1c = Color(hex: "#1c1c1c"), cWash = Color(1, 1, 1, 0.03), c0c = Color(hex: "#0c0c0c")
    private let cf4 = Color(hex: "#f4f4f4"), cee = Color(hex: "#eeeeee"), c1e = Color(hex: "#1e1e1e"), c55 = Color(hex: "#555555")
    private let cf0 = Color(hex: "#f0f0f0"), c6a = Color(hex: "#6a6a6a"), ce8 = Color(hex: "#e8e8e8"), c1d = Color(hex: "#1d1d1d")
    private let c2a = Color(hex: "#2a2a2a"), cdc = Color(hex: "#dcdcdc"), cX50 = Color(1, 1, 1, 0.5), cX26 = Color(1, 1, 1, 0.26)
    private let cf2 = Color(hex: "#f2f2f2"), c19 = Color(hex: "#191919"), ca0 = Color(hex: "#a0a0a0"), c1a = Color(hex: "#1a1a1a")
    private let c26 = Color(hex: "#262626"), ce6 = Color(hex: "#e6e6e6")

    @inline(__always) private func pink(_ a: Double) -> Color { PL.rgba(PL.C.pink, a) }
    @inline(__always) private func grey(_ v: Double, _ a: Double = 1) -> Color { PL.grey(v, a) }

    // ------------------------------------------------------------ pre-session history
    /* The sim's warm-up emits no events, so the 3 minutes before boot are reconstructed by walking every
       lane BACKWARDS from its state at boot with the sim's own job model (idle wait 0.4–3.6 s, transit
       1.1–1.8 s, work 3.5–9.5 s, x1.3 for CODE, 20 % of CHECKs fail). One walk yields consistent
       transitions, closures, dwell means and column occupancy, so the expanded view is fully populated. */
    private func seedHistory() {
        let sim = PL.sim!
        let T0 = -STRIP_S * 1.5
        var ev: [TransEv] = [], busy: [(c: Int, s: Double, e: Double)] = [], dw: [(t: Double, c: Int, d: Double)] = []
        for L in lanes {
            let r = PL.mulberry32(UInt32(0x7a11 + L.r * 977))
            var c = L.col, t: Double
            if L.agent >= 0 {
                // bound at boot: back out when its job was dispatched, then how long it waited
                let a = sim.agents[L.agent]
                let bindT = sim.t - clamp(a.progress) * (a.dur != 0 ? a.dur : 5) - (a.travel != 0 ? a.travel : 1.4)
                L.enterT = bindT; L.t0 = bindT
                busy.append((c, bindT, .infinity))
                t = bindT - (0.4 + r() * 3.2)
            } else { t = L.since }
            L.since = t
            while t > T0 {
                // how the token arrived in column c at time t: the previous column's job finished
                let pc = c > 0 ? c - 1 : NC - 1
                let doneT = t - HOLD
                let travel = 1.1 + r() * 0.7, work = (3.5 + r() * 6) * (pc == 2 ? 1.3 : 1)
                let bindT = doneT - travel - work
                let role = ROLE_OF[pc]
                let ags = sim.agents.filter { $0.role == role }
                let ag = ags[Int((r() * Double(ags.count)).rounded(.down))].i
                let paper = Int((r() * Double(sim.papers.count)).rounded(.down))
                let task = PL.pick(DATA.TASKS[role]!, r)
                let ok = pc < NC - 1 || r() < 0.8
                if c == 0 { L.marks.insert(t, at: 0); L.closed += 1; closedTotal += 1; ev.append(TransEv(t, L.r, NC - 1, NC, .route, paper, ag, task)) }
                else { ev.append(TransEv(t, L.r, pc, c, .hand, paper, ag, task)) }
                ev.append(TransEv(doneT, L.r, pc, pc, ok ? .done : .fail, paper, ag, task))
                ev.append(TransEv(bindT, L.r, pc, pc, .bind, paper, ag, task))
                busy.append((pc, bindT, t))
                dw.append((doneT, pc, travel + work))
                t = bindT - (0.4 + r() * 3.2); c = pc
            }
        }
        // transitions (newest last)
        ev.sort { $0.t < $1.t }
        trans.removeAll()
        trans.append(contentsOf: ev.suffix(60))
        // dwell means, same running estimator as live
        dw.sort { $0.t < $1.t }
        for s in dw { dwell[s.c].n += 1; dwell[s.c].mean += (s.d - dwell[s.c].mean) / Double(min(dwell[s.c].n, 24)) }
        // closures per 10 s bucket (index count-1 is the bucket sim.t is in)
        for k in 0..<closedHist.count { closedHist[k] = 0 }
        let nb = closedHist.count, tb = Int((sim.t / 10).rounded(.down))
        for L in lanes { for m in L.marks { let idx = nb - 1 + Int((m / 10).rounded(.down)) - tb; if idx >= 0 && idx < nb { closedHist[idx] += 1 } } }
        histBucket = tb
        // column occupancy samples every 0.5 s (k = 0 oldest)
        for c in 0..<NC { for k in 0..<OCC_N {
            let tk = sim.t - Double(OCC_N - k) * 0.5
            var n = 0; for b in busy where b.c == c && b.s <= tk && tk < b.e { n += 1 }
            occ[c * OCC_N + k] = UInt8(min(255, n))
        } }
        occI = 0
    }

    private func targetCol(_ role: String, _ paper: Int) -> Int {
        if role == "read" { let ps = PL.sim.papers; return paper >= 0 && paper < ps.count && ps[paper].stage >= 1 ? 1 : 0 }
        if role == "build" { return 2 }
        if role == "review" { return 3 }
        return -1
    }
    private func pickLane(_ col: Int) -> Lane? {
        let st = PL.sim.t
        var best: Lane? = nil, bs = -1e9
        for L in lanes {
            if L.agent >= 0 || L.phase == .done { continue }
            var s: Double = L.col == col ? 100 : L.col < col ? 60 + Double(L.col) * 6 : 20
            s += min(25, st - L.since)
            if s > bs { bs = s; best = L }
        }
        return best
    }
    private func pushTrans(_ L: Lane, _ from: Int, _ to: Int, _ kind: TKind) {
        if quiet { return }
        trans.append(TransEv(PL.sim.t, L.r, from, to, kind, L.paper, L.agent, L.task))
        if trans.count > 60 { trans.removeFirst() }
    }
    private func bind(_ L: Lane, _ a: Agent, _ col: Int, _ state: String) {
        let sim = PL.sim!
        let from = L.col
        if col > from && L.phase == .wait { L.spark = from; L.sparkTo = col; L.sparkT = 0 }
        if col != from { L.lit[from] = max(L.lit[from], 0.6) }
        L.col = col; L.agent = a.i; L.paper = a.paper; L.role = a.role; L.task = a.task
        L.t0 = a.t0; L.phase = state == "working" ? .work : .travel
        // dwell is measured from the job's real dispatch, also for jobs adopted mid-way
        L.enterT = state == "working" ? sim.t - clamp(a.progress) * (a.dur != 0 ? a.dur : 5) - (a.travel != 0 ? a.travel : 1.4) : sim.t
        L.u = state == "working" ? a.progress : 0; L.ping = 1
        pushTrans(L, from, col, state == "working" ? .adopt : .bind)
    }
    /* A lane that has waited ADOPT_S picks up an in-flight job no other lane carries (same column first,
       otherwise the nearest column ahead), so the table keeps tracking the agents between bursts. */
    private func adopt() {
        let sim = PL.sim!
        var built = false
        for L in lanes {
            if L.agent >= 0 || L.phase != .wait || sim.t - L.since < ADOPT_S { continue }
            if !built {
                built = true
                for k in 0..<bound.count { bound[k] = false }
                for K in lanes where K.agent >= 0 && K.agent < bound.count { bound[K.agent] = true }
            }
            var best: Agent? = nil, bestCol = -1, bs = -1.0
            for a in sim.agents {
                if bound[a.i] || a.paper < 0 || (a.state != "dispatch" && a.state != "working") { continue }
                let col = targetCol(a.role, a.paper)
                if col < L.col { continue }
                let sc = (col == L.col ? 10 : 6 - Double(col - L.col)) + (a.state == "dispatch" ? 1 : 0) - (a.state == "working" ? a.progress : 0)
                if sc > bs { bs = sc; best = a; bestCol = col }
            }
            if let a = best { bind(L, a, bestCol, a.state); bound[a.i] = true }
        }
    }
    private func finish(_ L: Lane, _ ok: Bool) {
        let sim = PL.sim!
        L.phase = .done; L.doneT = sim.t; L.u = 1
        L.flash[L.col] = 1; if !ok { L.bad[L.col] = 1 }
        let c = L.col, d = sim.t - L.enterT
        if d > 0 && d < 60 { dwell[c].n += 1; dwell[c].mean += (d - dwell[c].mean) / Double(min(dwell[c].n, 24)) }
        pushTrans(L, c, c, ok ? .done : .fail)
        L.agent = -1
    }
    private func advance(_ L: Lane) {
        let sim = PL.sim!
        let c = L.col
        // when the panel was hidden (frames paused) the hand-off is back-dated to when it was due,
        // so the lane can adopt a job straight away once visible again
        let tA = min(sim.t, L.doneT + HOLD)
        L.lit[c] = 1
        if c < NC - 1 {
            L.spark = c; L.sparkTo = c + 1; L.sparkT = 0
            L.col = c + 1; L.phase = .wait; L.since = tA; L.u = 0
            pushTrans(L, c, c + 1, .hand)
        } else {
            L.closed += 1; closedTotal += 1; L.marks.append(tA); if L.marks.count > 80 { L.marks.removeFirst() }
            let b = Int((sim.t / 10).rounded(.down)); if b != histBucket { rollHist(b) }; closedHist[closedHist.count - 1] += 1
            L.sweep = 1; for k in 0..<NC { L.lit[k] = max(L.lit[k], 0.35 + 0.65 * (Double(k) / Double(NC - 1))) }
            L.col = 0; L.phase = .wait; L.since = tA; L.u = 0
            pushTrans(L, NC - 1, NC, .route)
        }
    }
    private func rollHist(_ b: Int) {
        if histBucket < 0 { histBucket = b; return }
        let n = closedHist.count
        let steps = min(n, b - histBucket)
        if steps > 0 { for _ in 0..<steps { for k in 0..<(n - 1) { closedHist[k] = closedHist[k + 1] }; closedHist[n - 1] = 0 } }
        histBucket = b
    }

    // ------------------------------------------------------------ bus
    private func onDispatch(_ e: Ev) {
        let col = targetCol(e.role, e.paper)
        if col < 0 { return }
        guard let L = pickLane(col), e.agent >= 0, e.agent < PL.sim.agents.count else { return }
        bind(L, PL.sim.agents[e.agent], col, "dispatch")
    }
    private func onComplete(_ e: Ev) { for L in lanes where L.agent == e.agent { finish(L, e.ok) } }
    private func onLand(_ e: Ev) { for L in lanes where L.agent == e.agent { L.phase = .work; L.ping = 1 } }

    // ------------------------------------------------------------ simulation of the table (per frame)
    private func step(_ dt: Double) {
        let sim = PL.sim!
        let k1 = exp(-dt / 2.4), k2 = exp(-dt / 0.55), k3 = exp(-dt / 0.9), k4 = exp(-dt * 6), k5 = exp(-dt / 0.5)
        if dt > 0 { adopt() }
        for L in lanes {
            if L.agent >= 0 {
                let a: Agent? = L.agent < sim.agents.count ? sim.agents[L.agent] : nil
                if let a = a, a.paper == L.paper, a.state == "dispatch" || a.state == "working" {
                    if a.state == "dispatch" { L.phase = .travel; L.u = clamp((sim.t - L.t0) / (a.travel != 0 ? a.travel : 1.4)) }
                    else { L.phase = .work; L.u = clamp(a.progress) }
                } else { finish(L, true) }
            }
            if L.phase == .done && sim.t - L.doneT > HOLD { advance(L) }
            for c in 0..<NC {
                L.lit[c] *= k1; L.flash[c] *= k2; L.bad[c] *= k3
                let on = c == L.col && L.phase != .wait
                L.act[c] = on ? min(1, L.act[c] + dt * 7) : L.act[c] * k4
            }
            L.sweep = max(0, L.sweep - dt / 0.85)
            L.ping *= k5
            if L.spark >= 0 { L.sparkT += dt / 0.38; if L.sparkT >= 1 { L.spark = -1 } }
        }
        let b = Int((sim.t / 10).rounded(.down)); if b != histBucket { rollHist(b) }
        occAcc += dt
        if occAcc >= 0.5 {
            occAcc -= 0.5
            for c in 0..<NC { var n = 0; for L in lanes where L.col == c && L.phase != .wait { n += 1 }; occ[c * OCC_N + occI] = UInt8(n) }
            occI = (occI + 1) % OCC_N
        }
    }
    // seed the table from whatever the agents are doing right now (after sim warm-up)
    private func seed() {
        quiet = true
        for a in PL.sim.agents {
            if a.state != "dispatch" && a.state != "working" { continue }
            let col = targetCol(a.role, a.paper)
            if col < 0 { continue }
            if let L = pickLane(col) { L.spark = -1; for k in 0..<NC { L.lit[k] = 0 }; bind(L, a, col, a.state); L.ping = 0; L.spark = -1 }
        }
        quiet = false
        seedHistory()
    }

    // ------------------------------------------------------------ drawing helpers
    @inline(__always) private func text(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ wt: Int, _ col: Color, _ align: TextAlign = .left) {
        ctx.font = PL.font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align; ctx.fillText(s, x, y)
    }
    /// letter-spaced caps label (letter-spacing sz * 0.09, rounded to 0.01 px like the web's cached strings)
    private func label(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ col: Color, _ align: TextAlign = .left) {
        ctx.letterSpacing = (sz * 0.09 * 100).rounded() / 100; text(s, x, y, sz, 500, col, align); ctx.letterSpacing = 0
    }
    @inline(__always) private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ col: Color) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h) }
    @inline(__always) private func hline(_ x0: Double, _ x1: Double, _ y: Double, _ col: Color) { ctx.fillStyle = col; ctx.fillRect(x0, jsRound(y), x1 - x0, 1) }
    @inline(__always) private func vline(_ x: Double, _ y0: Double, _ y1: Double, _ col: Color) { ctx.fillStyle = col; ctx.fillRect(jsRound(x), y0, 1, y1 - y0) }
    private func fit(_ s: String, _ maxW: Double) -> String {
        let f = ctx.font
        if ctx.textWidth(s, f) <= maxW { return s }
        var t = s
        while t.count > 1 && ctx.textWidth(t + "…", f) > maxW { t.removeLast() }
        return t + "…"
    }
    /* fit() memoised per (string, font, width): strings that fit return at once (no allocation) */
    private func fitC(_ s: String, _ maxW: Double, _ sz: Double, _ wt: Int) -> String {
        let f = PL.font(sz, wt)
        if ctx.textWidth(s, f) <= maxW { return s }
        let key = FitKey(s: s, k: Int((sz * 100).rounded()) * 1000 + wt)
        if let e = FITC[key], e.w == maxW { return e.out }
        if FITC.count > 400 { FITC.removeAll(keepingCapacity: true) }
        ctx.font = f
        let out = fit(s, maxW)
        FITC[key] = (maxW, out)
        return out
    }
    private func paperId(_ p: Int) -> String { PL.sim.papers[p].id }

    // ------------------------------------------------------------ table
    private func tableLayout(_ x0: Double, _ w: Double, _ h: Double, _ ex: Bool) {
        var fs = ex ? clamp(h / 24, 9.5, 12.5) : clamp(h / 11.4, 7, 9.5)
        // columns: equal pitch like the reference when the longest label fits, otherwise proportional
        // to content (narrow layouts). Type never goes below 7 px: the row labels switch to short forms
        // first, then the type shrinks only down to that floor.
        var CH: [Double] = [9, 7, 6, 7].enumerated().map { (c, n) in n + (ex && c > 0 ? 4 : 0) }
        let gapMin: Double = ex ? 16 : 5
        let ncD = Double(NC)
        func padOf(_ f: Double) -> Double { max(3, jsRound(f * 0.45)) }
        func need(_ f: Double) -> [Double] { CH.map { $0 * 0.6 * f + 2 * padOf(f) } }
        func total(_ r: [Double]) -> Double { r.reduce(0, +) + ncD * gapMin }
        var req = need(fs), rows = ROWS
        if total(req) > w { rows = ROWS_SHORT; CH[0] = 7; req = need(fs) }
        var colX: [Double] = [], boxWs: [Double] = []
        if req.allSatisfy({ $0 + gapMin <= w / ncD }) {
            for c in 0..<NC { colX.append(x0 + Double(c) * w / ncD); boxWs.append(jsRound(max(req[c], (w / ncD) * (ex ? 0.84 : 0.8)))) }
        } else {
            var tot = total(req)
            if tot > w { fs = max(7, fs * (w - ncD * gapMin) / (tot - ncD * gapMin)); req = need(fs); tot = total(req) }
            let extra = max(0, w - tot), sr = tot - ncD * gapMin
            var x = x0
            for c in 0..<NC { let bw = req[c] + extra * 0.6 * req[c] / sr; colX.append(x); boxWs.append(jsRound(bw)); x += bw + gapMin + extra * 0.4 / ncD }
        }
        let headH = jsRound(ex ? fs * 2.6 : fs * 1.75)
        let pitch = (h - headH) / Double(NR)
        let boxH = jsRound(clamp(pitch * (ex ? 0.5 : 0.6), fs + 1, fs * 2.4))
        TL.x0 = x0; TL.w = w; TL.h = h; TL.ex = ex
        TL.fs = fs; TL.rows = rows; TL.colX = colX; TL.boxWs = boxWs; TL.headH = headH; TL.pitch = pitch; TL.boxH = boxH
        TL.pad = padOf(fs)
        TL.ulH = ex ? 2 : (pitch > 15 ? 2 : 1.5)
        TL.ulW = max(6, jsRound((boxWs.min() ?? 0) * 0.22))
        TL.ulGap = ex ? 3 : max(1.5, min(3, pitch - boxH - TL.ulH - 2) * 0.6)
    }

    /// draws the 6 x 4 table into [x0, y0, w, h]; returns geometry for the expanded extras
    private func drawTable(_ x0: Double, _ y0: Double, _ w: Double, _ h: Double, _ ex: Bool) -> Geo {
        if TL.x0 != x0 || TL.w != w || TL.h != h || TL.ex != ex { tableLayout(x0, w, h, ex) }
        let fs = TL.fs, headH = TL.headH, pitch = TL.pitch, boxH = TL.boxH
        let pad = TL.pad, ulH = TL.ulH, ulW = TL.ulW, ulGap = TL.ulGap
        let tNow = PL.time.real
        let sp = PL.selected(), hp = PL.hovered()
        ctx.textBaseline = .middle

        // header
        for c in 0..<NC {
            var n = 0; for L in lanes where L.col == c && L.phase != .wait { n += 1 }
            let hx = TL.colX[c] + pad
            label(COLS[c], hx, y0 + headH * 0.42, F(fs * 0.93), n > 0 ? c8e : PL.C.dim)
            if ex && TL.boxWs[c] > Double(COLS[c].count + 8) * 0.62 * fs {
                text(n > 0 ? LIVE[min(n, NR)] : "idle", TL.colX[c] + TL.boxWs[c], y0 + headH * 0.42, F(fs * 0.78), 400, n > 0 ? PL.C.fg2 : PL.C.faint, .right)
            }
        }
        if ex { hline(x0, x0 + w, y0 + headH - jsRound(fs * 0.5), c1c) }

        let geo = GEO
        geo.pitch = pitch; geo.headH = headH; geo.fs = fs; geo.boxH = boxH; geo.right = x0 + w; geo.portrait = false
        for r in 0..<NR {
            let L = lanes[r]
            let ry = y0 + headH + Double(r) * pitch
            let by = jsRound(ry + (pitch - boxH - ulGap - ulH) * 0.5)
            geo.rowY[r] = ry; geo.rowCY[r] = by + boxH / 2
            let selected = L.paper >= 0 && L.paper == sp && (L.agent >= 0 || L.phase == .done)

            // route closure: a faint wash on the row (the travelling glint is drawn over the cells)
            if L.sweep > 0 { rect(x0, by - 1, w, boxH + 2, grey(1, 0.04 * L.sweep)) }
            let hovered = L.paper >= 0 && L.paper == hp && L.agent >= 0
            if hovered { rect(x0, by - 2, w, boxH + 4, cWash) }
            for c in 0..<NC {
                let bx = jsRound(TL.colX[c]), boxW = TL.boxWs[c]
                let act = L.act[c], lit = L.lit[c], fl = L.flash[c], bad = L.bad[c]
                let isCur = c == L.col
                // box: faint base, trail, active fill, completion flash
                var g = 0.072 + 0.06 * lit + (0.205 - 0.06 * lit) * act
                if isCur && L.phase == .travel { g = 0.072 + 0.13 * L.u * act + 0.03 * (0.5 + 0.5 * sin(tNow * 18)) }
                g += 0.52 * fl * fl
                rect(bx, by, boxW, boxH, grey(g))
                if bad > 0.01 { rect(bx, by, boxW, boxH, pink(0.55 * bad)) }
                if ex && isCur && act > 0.5 { ctx.strokeStyle = grey(0.42, act); ctx.lineWidth = 1; ctx.strokeRect(bx + 0.5, by + 0.5, boxW - 1, boxH - 1) }
                // text
                let s = c == 0 ? TL.rows[r] : VERB[c]
                var col: Color, wt = 400
                if fl > 0.45 { col = c0c; wt = 700 }
                else if bad > 0.3 { col = PL.C.pink; wt = 700 }
                else if act > 0.5 { col = cf4; wt = 700 }
                else { col = grey((c == 0 ? 0.5 : 0.36) + 0.3 * lit + 0.15 * act) }
                if c == 0 && selected { col = cf4 }
                var s2 = s
                if ex && act > 0.5 && c > 0 && L.paper >= 0 && boxW > Double(s.count + 5) * 0.6 * fs + 2 * pad {
                    if let cached = cellPaperStr[c][L.paper] { s2 = cached }
                    else { s2 = "\(s) \(paperId(L.paper))"; cellPaperStr[c][L.paper] = s2 }
                }
                text(fitC(s2, boxW - pad - 1, fs, wt), bx + pad, by + boxH / 2 + 0.5, fs, wt, col)
                // underline (progress marker)
                if isCur {
                    let uy = by + boxH + ulGap
                    if L.phase == .wait {
                        let a = 0.32 + 0.22 * sin(tNow * 3.2 + Double(r) * 1.7)
                        rect(bx, uy, ulW, ulH, grey(0.75, a))
                    } else if L.phase == .travel {
                        let a = 0.55 + 0.45 * sin(tNow * 16 + Double(r))
                        rect(bx + (boxW - ulW) * 0.12 * L.u, uy, ulW, ulH, pink(a))
                    } else {
                        let ux = bx + (boxW - ulW) * L.u
                        rect(ux, uy, ulW, ulH, L.phase == .done ? .white : cee)
                        if ex { rect(bx, uy + ulH + 1, boxW, 1, c1e); rect(bx, uy + ulH + 1, ux - bx + ulW, 1, c55) }
                    }
                }
            }
            // handoff spark between cells
            if L.spark >= 0 && L.sparkTo > L.spark {
                let ax = TL.colX[L.spark] + TL.boxWs[L.spark], bxx = TL.colX[L.sparkTo]
                let e = easeInOut(clamp(L.sparkT))
                let sx = ax + (bxx - ax) * e
                let cy = by + boxH / 2
                rect(ax, jsRound(cy), max(0, sx - ax), 1, grey(0.5, 0.45 * (1 - e)))
                rect(sx - 7, jsRound(cy), 7, 1, grey(1, 0.5))
                rect(sx - 2, jsRound(cy) - 0.5, 2, 2, .white)
            }
            if selected { ctx.strokeStyle = cf0; ctx.lineWidth = 1; ctx.strokeRect(jsRound(TL.colX[L.col]) - 1.5, by - 1.5, TL.boxWs[L.col] + 3, boxH + 3) }
            else if hovered { ctx.strokeStyle = c6a; ctx.lineWidth = 1; ctx.strokeRect(jsRound(TL.colX[L.col]) - 1.5, by - 1.5, TL.boxWs[L.col] + 3, boxH + 3) }
            // route closure glint: a short bright hairline that runs PAPER -> CHECK along the
            // underline track and dies out at the right edge ("runnable source")
            if L.sweep > 0 {
                let e = easeInOut(1 - L.sweep)
                let gy = jsRound(by + boxH + ulGap + ulH * 0.5)
                let hx = x0 + e * (TL.colX[NC - 1] + TL.boxWs[NC - 1] - x0)
                let len = min(48, w * 0.16), a = min(1, L.sweep * 2.2)
                rect(max(x0, hx - len), gy, min(len, hx - x0), 1, grey(1, 0.16 * a))
                rect(max(x0, hx - len * 0.35), gy, min(len * 0.35, hx - x0), 1, grey(1, 0.42 * a))
                rect(jsRound(hx) - 2, gy - 0.5, 2, 2, grey(1, a))
            }
        }
        return geo
    }

    // ------------------------------------------------------------ expanded extras
    /* per-lane detail: agent · paper · task · routed count · closure strip (last STRIP_S s).
       geo.rowCY gives each lane's line (aligned to the table in landscape, own rows in portrait) */
    private func drawDetail(_ x0: Double, _ y0: Double, _ w: Double, _ geo: Geo) {
        let sim = PL.sim!
        let fs = geo.fs * 0.92
        let lfs = F(fs * 0.93)
        let stripW = max(geo.portrait ? 90 : 160, w * (geo.portrait ? 0.3 : 0.32))
        let cAgent = x0, cPaper = x0 + fs * 5.2, cTask = x0 + fs * 11.5, cStrip = x0 + w - stripW, cN = cStrip - fs * 3.4
        let hy = y0 + geo.headH * 0.42
        let showTask = cN - cTask > fs * 8
        label("AGENT", cAgent, hy, lfs, PL.C.dim)
        label("PAPER", cPaper, hy, lfs, PL.C.dim)
        if showTask { label("TASK", cTask, hy, lfs, PL.C.dim) }
        label("ROUTED", cN, hy, lfs, PL.C.dim, .right)
        label(geo.portrait ? "CLOSED / 120s" : "CLOSURES / 120s", cStrip, hy, lfs, PL.C.dim)
        let sw = x0 + w - cStrip
        let sg = Rect4(x0: cStrip, x1: cStrip + sw, y0: geo.rowCY[0] - geo.boxH, y1: geo.rowCY[NR - 1] + geo.boxH)
        stripGeo = sg
        for r in 0..<NR {
            let L = lanes[r], cy = geo.rowCY[r]
            let live = L.agent >= 0 || L.phase == .done
            if live && L.paper >= 0 {
                let a: Agent? = L.agent >= 0 && L.agent < sim.agents.count ? sim.agents[L.agent] : nil
                text(a?.id ?? "--", cAgent, cy, fs, 700, a != nil && a!.state == "dispatch" ? PL.C.pink : ce8)
                if let a = a { text(a.role, cAgent + fs * 1.8, cy, F(fs * 0.85), 400, a.color) }
                let p = sim.papers[L.paper]
                text(p.id, cPaper, cy, fs, 500, PL.C.fg2)
                if verOf[p.i] != p.version { verOf[p.i] = p.version; verStr[p.i] = "v\(p.version)" }
                text(verStr[p.i], cPaper + fs * 2.4, cy, F(fs * 0.8), 400, PL.C.faint)
                if showTask { text(fitC(L.task, cN - cTask - fs * 4, fs, 400), cTask, cy, fs, 400, PL.C.fg2) }
            } else {
                text("--", cAgent, cy, fs, 400, PL.C.faint)
                if showTask && L.phase == .wait { text(WAITING[L.col], cTask, cy, fs, 400, PL.C.faint) }
            }
            if L.closedShown != L.closed { L.closedShown = L.closed; L.closedStr = String(L.closed) }
            text(L.closedStr, cN, cy, fs, 500, L.sweep > 0.2 ? .white : PL.C.fg2, .right)
            // closure strip: ticks over the last STRIP_S seconds
            hline(cStrip, cStrip + sw, cy + geo.boxH * 0.5, c1d)
            var s2 = 0.0
            while s2 <= STRIP_S { vline(cStrip + sw * (1 - s2 / STRIP_S), cy + geo.boxH * 0.5 - 2, cy + geo.boxH * 0.5 + 1, c2a); s2 += 30 }
            for m in L.marks {
                let age = sim.t - m; if age > STRIP_S { continue }
                let x = cStrip + sw * (1 - age / STRIP_S)
                let fresh = exp(-age / 3)
                rect(jsRound(x), cy - geo.boxH * 0.55, 1, geo.boxH * 1.05, grey(0.45 + 0.55 * fresh, 0.75 + 0.25 * fresh))
            }
            // current progress dot on the strip's right edge
            if L.agent >= 0 { rect(cStrip + sw - 2, cy - 1, 3, 3, L.phase == .travel ? PL.C.pink : cdc) }
        }
        // shared time crosshair across the strips
        if let age = xhAge, age <= STRIP_S {
            let x = jsRound(cStrip + sw * (1 - age / STRIP_S))
            vline(x, sg.y0, sg.y1, xhOwn != nil ? cX50 : cX26)
            if xhOwn != nil { text("-\(PL.toFixed(age, 1))s", x - 3, sg.y0 - fs * 0.2, F(fs * 0.8), 500, ce8, .right) }
        }
    }

    /// the log line of one transition (built once per entry)
    private func describe(_ e: TransEv) -> (String, Bool) {
        // returns the text and whether it is a 'pink' kind handled by the caller's colour rules
        switch e.kind {
        case .bind: return ("\(e.to < e.from ? "new token → " : e.to > e.from ? COLS_LC[e.from] + " → " : "")\(COLS_LC[min(e.to, NC - 1)])  · agent \(PL.pad(e.agent + 1)) dispatch", true)
        case .adopt: return ("\(e.to > e.from ? COLS_LC[e.from] + " → " : "")\(COLS_LC[min(e.to, NC - 1)])  · picks up agent \(PL.pad(e.agent + 1)) job", false)
        case .hand: return ("\(COLS_LC[e.from]) → \(COLS_LC[min(e.to, NC - 1)])  handoff", false)
        case .done: return ("\(COLS_LC[e.from]) complete", false)
        case .fail: return ("\(COLS_LC[e.from]) mismatch → further review", true)
        case .route: return ("route closed  · runnable source", false)
        }
    }

    /// transition log (newest first)
    private func drawLog(_ x0: Double, _ y0: Double, _ lw: Double, _ h: Double, _ fs: Double) {
        let sim = PL.sim!
        let lh = fs * 1.72
        label("TRANSITIONS", x0, y0 + fs * 0.6, F(fs * 0.93), PL.C.dim)
        hline(x0, x0 + lw, y0 + fs * 1.5, c1c)
        let n = max(0, Int(((h - fs * 2.6) / lh).rounded(.down)))
        let cnt = n == 0 ? trans.count : min(n, trans.count)      // trans.slice(-n): -0 is the whole log
        let narrow = lw < fs * 34
        let cRow = x0 + fs * 5.4, cP = x0 + fs * (narrow ? 10.6 : 11.6), cTxt = x0 + fs * (narrow ? 13.8 : 15)
        for k in 0..<cnt {
            let e = trans[trans.count - 1 - k]
            let y = y0 + fs * 2.6 + Double(k) * lh + lh * 0.5
            let age = sim.t - e.t
            let top = k == 0
            let base = top ? cf2 : grey(clamp(0.72 - Double(k) * 0.04, 0.32, 0.72))
            let q = Int((age * 10).rounded())
            if q != e.ageQ { e.ageQ = q; e.ageStr = "-\(PL.toFixed(age, 1))s".padStart(7) }
            text(e.ageStr, x0, y, fs, 400, PL.C.faint)
            text(narrow ? ROWS_SHORT[e.r] : ROWS_PAD[e.r], cRow, y, fs, top ? 700 : 400, base)
            text(e.paper >= 0 ? paperId(e.paper) : "---", cP, y, fs, 400, PL.C.fg2)
            var col = base
            switch e.kind {
            case .bind: col = top ? PL.C.pink : PL.rgba(PL.C.pink, 0.7)
            case .adopt: col = top ? ce8 : base
            case .fail: col = PL.C.pink
            default: break
            }
            if e.desc == nil { e.desc = describe(e).0 }
            let mw = x0 + lw - cTxt
            if e.fitW != mw { e.fitW = mw; ctx.font = PL.font(fs, 400); e.fitOut = fit(e.desc!, mw) }
            text(e.fitOut, cTxt, y, fs, 400, col)
        }
    }

    /// column dwell · occupancy heat strip (60 s) · closures per 10 s (3 min)
    private func drawStats(_ rx: Double, _ y0: Double, _ rw: Double, _ h: Double, _ fs: Double) {
        func sec(_ title: String, _ y: Double, _ right: String? = nil) {
            label(title, rx, y, F(fs * 0.93), PL.C.dim)
            if let right = right { text(right, rx + rw, y, F(fs * 0.9), 700, cf2, .right) }
            hline(rx, rx + rw, y + fs * 0.9, c1c)
        }
        var y = y0 + fs * 0.6
        sec("MEAN DWELL / COLUMN", y)
        var maxD = 1.0; for D in dwell { maxD = max(maxD, D.mean) }
        let bx = rx + fs * 6.5, bw = rw - fs * 11.5
        for c in 0..<NC {
            let yy = y + fs * 2.3 + Double(c) * fs * 1.55
            text(COLS[c], rx, yy, F(fs * 0.88), 500, PL.C.fg2)
            rect(bx, jsRound(yy) - 1, bw, 3, c19)
            rect(bx, jsRound(yy) - 1, bw * dwell[c].mean / maxD, 3, ca0)
            if dwell[c].shownMean != dwell[c].mean || dwell[c].str.isEmpty { dwell[c].shownMean = dwell[c].mean; dwell[c].str = dwell[c].n > 0 ? PL.toFixed(dwell[c].mean, 1) + "s" : "—" }
            text(dwell[c].str, rx + rw, yy, F(fs * 0.88), 400, PL.C.fg2, .right)
        }
        y += fs * 2.3 + Double(NC) * fs * 1.55 + fs * 0.6
        sec("COLUMN OCCUPANCY / 60s", y)
        let cellW = bw / Double(OCC_N), oh = max(5, jsRound(fs * 0.95)), cwc = cellW.rounded(.up)
        for c in 0..<NC {
            let yy = y + fs * 2.2 + Double(c) * (oh + 4)
            text(COLS[c], rx, yy + oh / 2, F(fs * 0.8), 400, PL.C.dim)
            for k in 0..<OCC_N {
                let v = occ[c * OCC_N + (occI + k) % OCC_N]
                if v == 0 { rect(bx + Double(k) * cellW, yy + oh / 2 - 0.5, cwc, 1, c1a); continue }
                rect(bx + Double(k) * cellW, yy, cwc, oh, grey(0.16 + min(1, Double(v) / 3) * 0.62))
            }
            let cur = Int(occ[c * OCC_N + (occI + OCC_N - 1) % OCC_N])
            text(DIGITS[min(cur, 64)], rx + rw, yy + oh / 2, F(fs * 0.85), cur > 0 ? 700 : 400, cur > 0 ? ce8 : PL.C.faint, .right)
        }
        let og = Rect4(x0: bx, x1: bx + bw, y0: y + fs * 2.2, y1: y + fs * 2.2 + Double(NC) * (oh + 4) - 4)
        occGeo = og
        if let age = xhAge, age <= Double(OCC_N) * 0.5 { vline(jsRound(bx + bw * (1 - age / (Double(OCC_N) * 0.5))), og.y0 - 2, og.y1 + 2, xhOwn != nil ? cX50 : cX26) }
        y += fs * 2.2 + Double(NC) * (oh + 4) + fs * 0.8
        if totalShown != closedTotal { totalShown = closedTotal; totalStr = String(closedTotal) }
        sec("ROUTES CLOSED / 10s", y, totalStr)
        let cy0 = y + fs * 1.8
        let chH = clamp(y0 + h - cy0 - fs * 1.4, 10, fs * 7)
        var hm = 3.0; for v in closedHist { hm = max(hm, v) }
        let cw = bw / Double(closedHist.count)
        rect(bx, jsRound(cy0 + chH), bw, 1, c26)
        for k in 0..<closedHist.count {
            let v = closedHist[k], bh = jsRound((v / hm) * chH)
            rect(jsRound(bx + Double(k) * cw + 1), cy0 + chH - bh, max(1, jsRound(cw - 2)), bh, k == closedHist.count - 1 ? ce6 : c6a)
        }
        if hmShown != hm { hmShown = hm; hmStr = PL.toFixed(hm, 0) }
        text(hmStr, bx - fs * 0.6, cy0 + fs * 0.3, F(fs * 0.75), 400, PL.C.faint, .right)
        text("-3m", bx, cy0 + chH + fs * 0.8, F(fs * 0.75), 400, PL.C.faint)
        text("now", bx + bw, cy0 + chH + fs * 0.8, F(fs * 0.75), 400, PL.C.faint, .right)
    }
    private func statsHeight(_ fs: Double) -> Double {
        fs * (0.6 + 2.3 + Double(NC) * 1.55 + 0.6 + 2.2 + 0.8 + 1.8 + 7 + 1.6) + Double(NC) * (max(5, jsRound(fs * 0.95)) + 4)
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        cv = api.canvas()
        let R0 = PL.mulberry32(0x5e11)
        lanes = (0..<NR).map { Lane($0, R0) }
        api.foot = "papers → equations → runnable source"
        PL.bus.on(.dispatch) { [weak self] e in self?.onDispatch(e) }
        PL.bus.on(.land) { [weak self] e in self?.onLand(e) }
        PL.bus.on(.complete) { [weak self] e in self?.onComplete(e) }
        PL.bus.on(.xhair) { [weak self] e in self?.xhExt = e.source != "routes" ? e.age : nil }
        seed()
    }

    // hover a live row -> highlight its paper everywhere; click -> select (again -> clear)
    private func laneAt(_ x: Double, _ y: Double) -> Int {
        guard let g = geo, x <= g.right else { return -1 }
        for k in 0..<NR where abs(y - g.rowCY[k]) < g.pitch / 2 { return k }
        return -1
    }
    private func setHover(_ k: Int) {
        let p = k >= 0 && lanes[k].paper >= 0 && (lanes[k].agent >= 0 || lanes[k].phase == .done) ? lanes[k].paper : -1
        if p != hovEmit { hovEmit = p; PL.bus.emit(Ev(.hover, paper: p, source: "routes")) }
    }
    private func emitXhair(_ age: Double?) { PL.emitXhair(age, "routes") }

    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move:
            setHover(laneAt(e.x, e.y))
            // closure strips / occupancy share the time crosshair (expanded)
            let x = e.x, y = e.y
            let sg = api.expanded ? stripGeo : nil, og = api.expanded ? occGeo : nil
            if let sg = sg, x >= sg.x0 && x <= sg.x1 && y >= sg.y0 && y <= sg.y1 { xhOwn = (1 - (x - sg.x0) / (sg.x1 - sg.x0)) * STRIP_S; emitXhair(xhOwn) }
            else if let og = og, x >= og.x0 && x <= og.x1 && y >= og.y0 - 3 && y <= og.y1 + 3 { xhOwn = (1 - (x - og.x0) / (og.x1 - og.x0)) * Double(OCC_N) * 0.5; emitXhair(xhOwn) }
            else if xhOwn != nil { xhOwn = nil; emitXhair(nil) }
        case .leave:
            setHover(-1)
            if xhOwn != nil { xhOwn = nil; emitXhair(nil) }
        case .click:
            let k = laneAt(e.x, e.y)
            if k < 0 || lanes[k].paper < 0 { return }
            var p = lanes[k].paper
            if p == PL.selected() { p = -1 }           // click the selected row again to clear
            PL.bus.emit(Ev(.select, paper: p, source: "routes"))
            api.invalidate()
        default: break
        }
    }

    func expand(_ on: Bool, _ api: PanelAPI) { if !on { stripGeo = nil; occGeo = nil }; api.invalidate() }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        step(dt)
        ctx = cv.ctx
        let w = cv.w, h = cv.h, ex = api.expanded
        ctx.clearRect(0, 0, w, h)
        if !ex {
            geo = drawTable(0, 0, w, h, false)
        } else if w >= 560 && w / h >= 0.8 {
            // landscape: table | per-lane detail, then transition log | column stats
            let tw = jsRound(w * 0.52)
            let th = jsRound(h * 0.5)
            let g = drawTable(0, 0, tw, th, true)
            g.right = w; geo = g
            drawDetail(tw + 28, 0, w - tw - 28, g)
            hline(0, w, th + 10, c1c)
            let fs = clamp(h / 64, 9, 11.5), lw = jsRound(w * 0.58)
            drawLog(0, th + 24, lw - 16, h - th - 24, fs)
            drawStats(lw + 8, th + 24, w - lw - 8, h - th - 24, fs)
        } else {
            // portrait (phone / tall overlay): everything stacked at full width
            let fs = clamp(min(w / 36, h / 64), 9, 11)
            let th = jsRound(clamp(h * 0.26, 150, 300))
            let g = drawTable(0, 0, w, th, true)
            geo = g
            let dTop = th + 12
            let lh = fs * 1.75, headH = fs * 2
            let d = DGEO
            d.fs = g.fs; d.boxH = g.boxH; d.headH = headH; d.portrait = true
            for r in 0..<NR { d.rowCY[r] = dTop + headH + (Double(r) + 0.5) * lh }
            hline(0, w, dTop - 6, c1c)
            drawDetail(0, dTop, w, d)
            let bTop = dTop + headH + Double(NR) * lh + 14
            hline(0, w, bTop - 6, c1c)
            let sh = max(fs * 12, min(statsHeight(fs), h - bTop - fs * 9))   // the log keeps >= 3 rows
            drawLog(0, bTop, w, h - bTop - sh - 8, fs)
            drawStats(0, h - sh, w, sh, fs)
        }
        // header meta: live tokens + closed routes
        var live = 0; for L in lanes where L.agent >= 0 { live += 1 }
        if live != metaL || closedTotal != metaC || w != metaW || ex != metaEx {
            metaL = live; metaC = closedTotal; metaW = w; metaEx = ex
            api.metaForms = ["\(live)/\(NR) LIVE · \(closedTotal) routed", "\(live)/\(NR) LIVE", "\(live)/\(NR)"]
        }
    }
}
