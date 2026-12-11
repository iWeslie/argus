// =====================================================================
// ARGUS (iPad) — panel 'validation' · VALIDATION / SAMPLE BUFFER   (port of js/panels/validation.js)
// Three scrolling 30 Hz sample buffers straight from PL.sim.series:
//   MASS       relative mass drift   (band ±1e-3)
//   STABILITY  CFL number            (limit 0.90)
//   RESIDUAL   ‖u − u_ref‖ / ‖u_ref‖ (assert r < 2.5e-3, see DATA.CODE)
// 1px light traces, labels + unit at left, a live value tag at the right that rides the write head,
// faint baseline, 1 s / 5 s sample ticks that scroll with the data, spike markers (hairline drop from
// the peak, pink while a paper under review is in flight), and a capped vertical marker for every
// validation 'outcome' event (pink = further review). Deck view auto-gains (eased robust range) like
// a scope; hover / click a marker cross-links its paper ('hover' / 'select'), the selected paper's
// markers are emphasised. Hovering the buffer emits the shared time crosshair (bus 'xhair'); other
// time-series panels' crosshair is drawn as a dim hairline.
// Expanded: calibrated y axes, tolerance lines, per-lane distribution + stats in the lane's own units,
// time axis, outcome labels. Portrait (phone / tall overlay): lane headers above full-width traces.
// =====================================================================
import Foundation

@inline(__always) private func F(_ v: Double) -> Double { max(7, v) }   // canvas text floor (CSS px)

/// Number.prototype.toExponential(1): "1.2e-3", "4.0e+0"
private func toExp1(_ v: Double) -> String {
    if v == 0 { return "0.0e+0" }
    let s = String(format: "%.1e", v)                 // "1.2e-03"
    guard let ei = s.firstIndex(of: "e") else { return s }
    let mant = s[s.startIndex..<ei]
    let ex = Int(s[s.index(after: ei)...]) ?? 0
    return "\(mant)e\(ex < 0 ? "-" : "+")\(abs(ex))"
}
private func expo1(_ d: Double) -> String { abs(d) < 1e-12 ? "0" : toExp1(abs(d)) }

/* value domain for each lane (series values are ~0.1..1.1). `val` maps a raw sample to the lane's
   physical unit, `fmtV` formats a value in that unit; stats are computed on val(). */
private struct LaneDef {
    let key: String, label: String, unit: String, lo: Double, hi: Double, log: Bool
    let val: (Double) -> Double
    let fmtV: (Double) -> String
    let fmtS: (Double) -> String
    let tol: [Double], tolTxt: String
    let bad: (Double) -> Bool
    func fmt(_ v: Double) -> String { fmtV(val(v)) }
}
private let LANES: [LaneDef] = [
    LaneDef(key: "mass", label: "MASS", unit: "Δm/m", lo: 0.04, hi: 1.0, log: false,
            val: { ($0 - 0.5) * 4e-3 },
            fmtV: { d in abs(d) < 1e-9 ? "0" : (d >= 0 ? "+" : "−") + toExp1(abs(d)) },
            fmtS: { expo1($0) },
            tol: [0.25, 0.75], tolTxt: "±1.0e-3", bad: { $0 < 0.25 || $0 > 0.75 }),
    LaneDef(key: "stability", label: "STABILITY", unit: "CFL", lo: 0.08, hi: 1.12, log: false,
            val: { $0 * 0.9 },
            fmtV: { PL.toFixed($0, 3) },
            fmtS: { PL.toFixed($0, 3) },
            tol: [1.0], tolTxt: "cfl 0.90", bad: { $0 > 1.0 }),
    LaneDef(key: "residual", label: "RESIDUAL", unit: "rel. L2", lo: 0.05, hi: 1.08, log: true,
            val: { pow(10, -5 + $0 * 3) },
            fmtV: { toExp1($0) },
            fmtS: { toExp1($0) },
            tol: [0.8], tolTxt: "tol 2.5e-3", bad: { $0 > 0.8 }),
]
private let TICKS = [0.25, 0.5, 0.75]

private final class Marker { let abs: Int; let result: String; let paper: Int; let t: Double
    init(_ abs: Int, _ result: String, _ paper: Int, _ t: Double) { self.abs = abs; self.result = result; self.paper = paper; self.t = t } }

/// deck view auto-gain state per lane
private struct Gain { var lo: Double, hi: Double, tlo = 0.5, thi = 0.5, at = -1, initd = false }

/// per-lane results of the last drawLane (reused objects: no per-frame allocation)
private final class LaneGeo {
    var lo = 0.0, hi = 1.0, cl = 1.12, y0 = 0.0, y1 = 1.0, spikes = 0, dx = 1.0, first = 0
    @inline(__always) func yOf(_ v: Double) -> Double { y1 - clamp((v - lo) / (hi - lo), -0.06, cl) * (y1 - y0) }
}

/// distribution stats of one lane (cached until the next sample)
private struct LaneStats { var at = -1; var keys = ["", "", "", ""]; var vals = ["", "", "", ""]; var muRaw = 0.0 }

final class ValidationPanel: Panel {
    // continuous scroll: drawn every display frame (≈0.2 ms at deck size) with a sub-sample offset
    var fps: Double { 60 }
    private var cv: Canvas!
    private var ctx: Ctx!
    private var N = 220
    private var buf: [[Double]] = []

    /* ------------------------------------------------------------ absolute sample clock
       abs counts every sample the sim has pushed. Between two calls the ring index gives the advance
       exactly, but only modulo N: while the panel is hidden (no frames) whole laps are lost. The sim
       pushes at 30 Hz of sim time, so the laps missed are recovered from sim.t. tickClock() also runs
       in the 'outcome' handler, so markers are stamped with the current sample even while hidden. */
    private var abs = 220, lastI = 0, lastT = 0.0
    private func tickClock() {
        let S = PL.sim.series.mass
        let i = S.i, t = PL.sim.t
        var d = (i - lastI + N) % N
        let expect = (t - lastT) * 30
        if expect > Double(N) * 0.5 { d += max(0, Int((expect - Double(d)) / Double(N) + 0.5)) * N }   // Math.round (x >= 0 here or clamped)
        lastI = i; lastT = t
        abs += d
    }
    /* sub-sample scroll: the buffer is drawn at a fractional display head HD0 that advances with sim
       time (30 samples / s) and trails the newest sample by ~0.75 sample, so the 30 Hz data scrolls
       continuously at the display rate instead of jumping one sample every other frame.
       lag = abs - head is kept within [0, 1.5]. */
    private var HD0 = 219.25, HD1 = 0.0
    private func tickHead() {
        let st = PL.sim.t, d = st - HD1
        HD1 = st
        var h = HD0
        let A = Double(abs)
        if d > 0 && d < 1 {
            h += 30 * d
            h += (A - 0.75 - h) * min(1, d)   // slow pull toward the centre of the band
        }
        if h > A { h = A } else if h < A - 1.5 { h = A - (Swift.abs(A - 1.5 - h) > 3 ? 0.75 : 1.5) }
        HD0 = h
    }
    private var lagOf: Double { Double(abs) - HD0 }
    private var markers: [Marker] = []
    private struct MHit { var x: Double; var paper: Int }
    private var mHit: [MHit] = []          // on-screen marker x positions (for hover / click)
    private var spikeSeen = [0, 0, 0], spikeCount = [0, 0, 0]
    private var glitch = 0                 // 1 while a paper heading for review is being worked on
    /* shared time crosshair: own hover (age in s) + the last one another panel emitted */
    private var xhOwn: Double? = nil, xhExt: Double? = nil
    private var geo: (x0: Double, x1: Double, yTop: Double, yBot: Double)? = nil   // buffer geometry of the last frame
    private func setGeo(_ x0: Double, _ x1: Double, _ yTop: Double, _ yBot: Double) { geo = (x0, x1, yTop, yBot) }

    /* deck view auto-gain: like a scope's AUTO mode the visible window follows the robust (2nd..98th
       percentile) range of the buffer, eased so it never jumps; single-sample spikes are left out of
       the fit so they read as spikes. The expanded view uses the calibrated fixed scale instead. */
    private var gain: [Gain] = LANES.map { Gain(lo: $0.lo, hi: $0.hi) }
    private var sortBuf: [Double] = []
    private func autoRange(_ li: Int, _ dt: Double) -> (Double, Double) {
        if gain[li].at != abs {   // the robust range only changes when a sample arrives
            gain[li].at = abs
            let a = buf[li]
            for k in 0..<N { sortBuf[k] = a[k] }
            sortBuf.withUnsafeMutableBufferPointer { p in
                qsort(p.baseAddress, p.count, MemoryLayout<Double>.size) { x, y in
                    let a = x!.load(as: Double.self), b = y!.load(as: Double.self)
                    return a < b ? -1 : a > b ? 1 : 0
                }
            }
            let p0 = sortBuf[Int(Double(N) * 0.02)], p1 = sortBuf[Int(Double(N) * 0.98)]
            let mid = (p0 + p1) / 2, span = max(0.22, (p1 - p0) * 1.32)
            gain[li].tlo = mid - span / 2; gain[li].thi = mid + span / 2
        }
        if !gain[li].initd || dt <= 0 {
            if !gain[li].initd { gain[li].lo = gain[li].tlo; gain[li].hi = gain[li].thi; gain[li].initd = true }
            return (gain[li].lo, gain[li].hi)
        }
        let e = exp(-1.4 * dt)   // PL.damp(cur, target, 1.4, dt)
        gain[li].lo = gain[li].tlo + (gain[li].lo - gain[li].tlo) * e
        gain[li].hi = gain[li].thi + (gain[li].hi - gain[li].thi) * e
        return (gain[li].lo, gain[li].hi)
    }

    // ------------------------------------------------------------ drawing helpers
    @inline(__always) private func text(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ wt: Int, _ col: Color, _ align: TextAlign = .left) {
        ctx.font = PL.font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align; ctx.fillText(s, x, y)
    }
    private func label(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ col: Color, _ align: TextAlign = .left) {
        ctx.letterSpacing = (sz * 0.09 * 100).rounded() / 100; text(s, x, y, sz, 500, col, align); ctx.letterSpacing = 0
    }
    private var dpr = 2.0
    /// device-pixel snap: crisp 1 px marks that still move in sub-CSS-px steps
    @inline(__always) private func snap(_ v: Double) -> Double { jsRound(v * dpr) / dpr }
    @inline(__always) private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ col: Color) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h) }
    @inline(__always) private func tw(_ s: String, _ sz: Double, _ wt: Int) -> Double { ctx.textWidth(s, FontSpec(sz, wt)) }
    @inline(__always) private func pink(_ a: Double) -> Color { PL.rgba(PL.C.pink, a) }
    @inline(__always) private func grey(_ v: Double, _ a: Double = 1) -> Color { PL.grey(v, a) }
    private func dashH(_ x0: Double, _ x1: Double, _ yIn: Double, _ col: Color, _ on: Double, _ off: Double) {
        ctx.fillStyle = col
        let y = jsRound(yIn)
        var x = x0
        while x < x1 { ctx.fillRect(x, y, min(on, x1 - x), 1); x += on + off }
    }

    // colours (built once)
    private let c1f = Color(hex: "#1f1f1f"), c33 = Color(hex: "#333333"), c16 = Color(hex: "#161616"), c2e = Color(hex: "#2e2e2e")
    private let cf2 = Color(hex: "#f2f2f2"), cTraceBad = Color(hex: "#e2d0d3"), cTrace = Color(hex: "#d6d6d6"), c5a = Color(hex: "#5a5a5a")
    private let c3a = Color(hex: "#3a3a3a"), ce6 = Color(hex: "#e6e6e6"), ce0 = Color(hex: "#e0e0e0"), cf4 = Color(hex: "#f4f4f4")
    private let c9a = Color(hex: "#9a9a9a"), cX50 = Color(1, 1, 1, 0.5), cX26 = Color(1, 1, 1, 0.26), c0e = Color(hex: "#0e0e0e")
    private let ce8 = Color(hex: "#e8e8e8"), c12 = Color(hex: "#121212"), c26 = Color(hex: "#262626"), c1a = Color(hex: "#1a1a1a")

    // ------------------------------------------------------------ lane
    /* draws one buffer into [x0, x1] x [top, top + hgt]; labels: left (label + unit column at lx), or
       none (the caller draws a header row, portrait) */
    private let LG = [LaneGeo(), LaneGeo(), LaneGeo()]
    /* live readout strings, re-formatted only when the newest sample changes */
    private var fmtAt = [-1, -1, -1], fmtStr = ["", "", ""]
    private var spikeShown = [-1, -1, -1], spikeStr = ["", "", ""]
    private var tickStr: [[String]] = []
    @discardableResult private func drawLane(_ li: Int, _ x0: Double, _ x1: Double, _ top: Double, _ hgt: Double, _ lx: Double, _ ex: Bool, _ fs: Double, _ dt: Double, _ labelsLeft: Bool) -> LaneGeo {
        let L = LANES[li]
        let g = LG[li]
        switch li { case 0: PL.sim.series.mass.toArray(&buf[0]); case 1: PL.sim.series.stability.toArray(&buf[1]); default: PL.sim.series.residual.toArray(&buf[2]) }
        let n = N
        let pad = ex ? max(6, hgt * 0.1) : max(2, hgt * 0.1)
        let y0 = top + pad, y1 = top + hgt - pad
        let (lo, hi) = ex ? (L.lo, L.hi) : autoRange(li, dt)
        let cl = ex ? 1.04 : 1.12
        g.lo = lo; g.hi = hi; g.cl = cl; g.y0 = y0; g.y1 = y1
        let dx = (x1 - x0) / Double(n - 1)
        let now = buf[li][n - 1]
        // sub-sample scroll: sample k sits at x0 + (k + lag) * dx; the newest (lag ≤ 1.5 samples) is
        // clipped at x1 by an interpolated end point
        let lag = lagOf, kEnd = Double(n - 1) - lag

        // baseline (the nominal value) + tolerance lines
        rect(x0, jsRound(g.yOf(0.5)), x1 - x0, 1, c1f)
        if !ex { for tv in L.tol where tv > lo && tv < hi { dashH(x0, x1, g.yOf(tv), PL.rgba(PL.C.pink, 0.2), 2, 5) } }
        if ex {
            for tv in L.tol { dashH(x0, x1, g.yOf(tv), PL.rgba(PL.C.pink, 0.32), 3, 4) }
            text(L.tolTxt, x1 - 2, g.yOf(L.tol[L.tol.count - 1]) - fs * 0.7, F(fs * 0.8), 400, PL.rgba(PL.C.pink, 0.6), .right)
            // y ticks
            for (k, tv) in TICKS.enumerated() {
                let y = jsRound(g.yOf(tv))
                rect(x0 - 4, y, 3, 1, c33)
                text(tickStr[li][k], x0 - 7, y + 0.5, F(fs * 0.75), 400, PL.C.faint, .right)
            }
        }
        // sample ticks: every 1 s (30 samples) a short tick, every 5 s a faint full-height line
        let first = abs - (n - 1)
        var s = Int(((Double(first) + lag) / 30).rounded(.up)) * 30
        while s <= abs {
            let xf = x0 + (Double(s - first) + lag) * dx
            if xf > x1 + 0.5 { break }
            let x = snap(xf)
            if s % 150 == 0 { rect(x, top + 1, 1, hgt - 2, c16) }
            rect(x, top + hgt - (ex ? 5 : 3), 1, ex ? 4 : 2, c2e)
            s += 30
        }

        // spikes: a single-sample excursion above both neighbours
        var spikes = 0
        let hot = li == 1 && glitch > 0
        let a = buf[li]
        for k in 1..<(n - 1) {
            let ak = a[k]
            let d = ak - max(a[k - 1], a[k + 1])
            if d > 0.1 {
                let sAbs = first + k
                if sAbs > spikeSeen[li] { spikeSeen[li] = sAbs; spikeCount[li] += 1 }
                spikes += 1
                if Double(k) > kEnd { continue }   // not scrolled in yet
                var u = (ak - lo) / (hi - lo); u = u < -0.06 ? -0.06 : u > cl ? cl : u
                let x = snap(x0 + (Double(k) + lag) * dx), y = y1 - u * (y1 - y0)
                rect(x, y, 1, y1 + pad * 0.6 - y, hot ? pink(0.5) : grey(0.62, 0.34))
                if ex { rect(x - 1, jsRound(y) - 1, 3, 2, hot ? PL.C.pink : cf2) }
                else { rect(x, jsRound(y) - 1, 1, 2, hot ? PL.C.pink : .white) }
            }
        }

        // the trace (newest end interpolated at x1)
        ctx.beginPath()
        let kLast = Int(kEnd.rounded(.down))
        if kLast >= 0 {
            for k in 0...kLast {
                var u = (a[k] - lo) / (hi - lo); u = u < -0.06 ? -0.06 : u > cl ? cl : u
                let x = x0 + (Double(k) + lag) * dx, y = y1 - u * (y1 - y0)
                if k == 0 { ctx.moveTo(x, y) } else { ctx.lineTo(x, y) }
            }
        }
        let kl = max(0, kLast)
        let fk = kEnd - Double(kl), vEnd = kl + 1 < n ? a[kl] + (a[kl + 1] - a[kl]) * fk : a[kl]
        let hy = g.yOf(vEnd)
        ctx.lineTo(x1, hy)
        ctx.lineJoin = .round; ctx.lineCap = .round
        ctx.lineWidth = ex ? 1.35 : 1.2
        ctx.strokeStyle = L.bad(now) ? cTraceBad : cTrace
        ctx.stroke()
        // newest-sample head (rides the interpolated end of the trace)
        rect(jsRound(x1) - 1, snap(hy) - 1, 3, 3, .white)

        // live readout at the right: a value tag that rides the write head's height
        let bad = L.bad(now)
        let tfs = F(fs * (ex ? 0.95 : 0.9))
        let ty = clamp(hy, top + tfs * 0.7, top + hgt - tfs * 0.7)
        let tx = jsRound(x1) + 6
        rect(jsRound(x1) + 2, snap(hy), 3, 1, c5a)
        if Swift.abs(ty - hy) > 1 { rect(jsRound(x1) + 4, jsRound(min(ty, hy)), 1, Swift.abs(jsRound(ty - hy)) + 1, c3a) }
        if fmtAt[li] != abs { fmtAt[li] = abs; fmtStr[li] = L.fmt(now) }
        text(fmtStr[li], tx, ty + 0.5, tfs, 500, bad ? PL.C.pink : ce6)

        // label (+ unit / spike count) at the left; the unit line is dropped when the lane is too short
        if labelsLeft {
            let lfs = F(fs * 0.92), ufs = F(fs * 0.8)
            label(L.label, lx, top + lfs * 0.95, lfs, PL.C.dim)
            if hgt >= lfs * 1.4 + ufs * 1.35 { text(L.unit, lx, top + lfs * 1.4 + ufs * 0.75, ufs, 400, PL.C.faint) }
            if ex {
                text(spikesText(li), lx, top + fs * 3.65, F(fs * 0.82), 400, spikes > 0 ? PL.C.fg2 : PL.C.faint)
                text(L.tolTxt, lx, top + fs * 5.0, F(fs * 0.82), 400, PL.rgba(PL.C.pink, 0.7))
            }
        }
        g.spikes = spikes; g.dx = dx; g.first = first
        return g
    }
    private func spikesText(_ li: Int) -> String {
        if spikeShown[li] != spikeCount[li] { spikeShown[li] = spikeCount[li]; spikeStr[li] = "\(spikeCount[li]) spikes" }
        return spikeStr[li]
    }

    /* distribution + stats (expanded). Stats are computed on the lane's physical values, so μ, σ, min
       and max share one unit; the log-scaled residual reports the geometric mean and σ in dex. */
    private var stats = [LaneStats](repeating: LaneStats(), count: 3)
    private func laneStats(_ li: Int) -> LaneStats {
        if stats[li].at == abs { return stats[li] }
        let L = LANES[li], a = buf[li], n = a.count
        var mu = 0.0, mn = Double.infinity, mx = -Double.infinity, sd = 0.0
        var st = LaneStats()
        st.at = abs
        if L.log {
            // log10 of val() is linear in the raw sample: -5 + 3v
            for k in 0..<n { mu += -5 + 3 * a[k] }
            mu /= Double(n)
            for k in 0..<n { let e = -5 + 3 * a[k]; sd += (e - mu) * (e - mu); mn = min(mn, L.val(a[k])); mx = max(mx, L.val(a[k])) }
            sd = sqrt(sd / Double(n))
            st.keys = ["μg", "σ", "min", "max"]
            st.vals = [L.fmtV(pow(10, mu)), "\(PL.toFixed(sd, 2)) dex", L.fmtV(mn), L.fmtV(mx)]
            st.muRaw = (mu + 5) / 3
        } else {
            for k in 0..<n { let v = L.val(a[k]); mu += v; mn = min(mn, v); mx = max(mx, v) }
            mu /= Double(n)
            for k in 0..<n { let v = L.val(a[k]); sd += (v - mu) * (v - mu) }
            sd = sqrt(sd / Double(n))
            var muRaw = 0.0; for k in 0..<n { muRaw += a[k] }; muRaw /= Double(n)
            st.keys = ["μ", "σ", "min", "max"]
            st.vals = [L.fmtV(mu), L.fmtS(sd), L.fmtV(mn), L.fmtV(mx)]
            st.muRaw = muRaw
        }
        stats[li] = st
        return st
    }
    private var hist = [Double](repeating: 0, count: 18)
    private func drawHist(_ li: Int, _ x: Double, _ hw: Double, _ g: LaneGeo, _ muRaw: Double) {
        let L = LANES[li], a = buf[li], bins = 18
        for b in 0..<bins { hist[b] = 0 }
        for k in 0..<a.count { let b = Int((clamp((a[k] - L.lo) / (L.hi - L.lo), 0, 0.999) * Double(bins)).rounded(.down)); hist[b] += 1 }
        var hm = 1.0; for v in hist { hm = max(hm, v) }
        let bh = (g.y1 - g.y0) / Double(bins)
        for b in 0..<bins {
            let y = g.y1 - Double(b + 1) * bh
            let ww = (hist[b] / hm) * hw
            rect(x, jsRound(y) + 1, max(ww, hist[b] > 0 ? 1 : 0), max(1, jsRound(bh) - 1), grey(0.25 + 0.4 * hist[b] / hm))
        }
        rect(x, jsRound(g.yOf(muRaw)), hw, 1, ce0)
    }
    private func drawDist(_ li: Int, _ x: Double, _ w: Double, _ top: Double, _ hgt: Double, _ g: LaneGeo, _ fs: Double) {
        let st = laneStats(li)
        let hw = min(70, w * 0.4)
        drawHist(li, x, hw, g, st.muRaw)
        let sx = x + hw + 14
        for k in 0..<4 {
            let y = top + fs * 1.1 + Double(k) * fs * 1.45
            text(st.keys[k], sx, y, F(fs * 0.85), 400, PL.C.dim)
            text(st.vals[k], sx + fs * 3.2, y, F(fs * 0.85), 400, PL.C.fg2)
        }
    }

    // ------------------------------------------------------------ outcome markers + crosshair
    private func drawMarkers(_ x0: Double, _ x1: Double, _ yTop: Double, _ yBot: Double, _ fs: Double, _ ex: Bool, _ labelY: Double) -> Int {
        let first = abs - (N - 1), dx = (x1 - x0) / Double(N - 1), lag = lagOf
        let sp = PL.selected(), hp = PL.hovered()
        var inBuf = 0
        mHit.removeAll(keepingCapacity: true)
        for m in markers {
            if m.abs < first || m.abs > abs { continue }
            inBuf += 1
            let xf = x0 + (Double(m.abs - first) + lag) * dx
            if xf > x1 + 0.25 { continue }   // stamped this instant: scrolls in on the next frame
            let x = snap(xf)
            let fresh = exp(-Double(abs - m.abs) / 30)
            let rev = m.result == "review"
            let hl = m.paper == sp, hv = m.paper == hp
            mHit.append(MHit(x: x, paper: m.paper))
            // a hairline per validation outcome; fresh ones brighter, review ones pink
            rect(x, yTop, 1, yBot - yTop, hl ? cf4 : hv ? c9a : rev ? pink(0.14 + 0.36 * fresh) : grey(0.2 + 0.22 * fresh, 0.45 + 0.4 * fresh))
            // tiny cap so the event reads as a marker, not a gridline
            rect(x - 1, yTop, 3, 2, hl ? cf4 : rev ? pink(0.5 + 0.5 * fresh) : grey(0.35 + 0.5 * fresh))
            if ex || hl || hv { text(PL.sim.papers[m.paper].id, x + 3, labelY, F(fs * 0.75), rev || hl ? 700 : 400, hl ? cf4 : rev ? PL.C.pink : PL.C.dim) }
        }
        return inBuf
    }
    private func drawXhair(_ x0: Double, _ x1: Double, _ yTop: Double, _ yBot: Double, _ fs: Double, _ ex: Bool, _ axisY: Double) {
        guard let age = xhOwn ?? xhExt else { return }
        let dx = (x1 - x0) / Double(N - 1)
        let x = jsRound(x1 - age * 30 * dx)
        if x < x0 || x > x1 { return }
        rect(x, yTop, 1, yBot - yTop, xhOwn != nil ? cX50 : cX26)
        if xhOwn != nil && ex {
            let s = "-\(PL.toFixed(age, 2))s", fz = F(fs * 0.8)
            let w0 = tw(s, fz, 500) + 6
            let bx = clamp(x - w0 / 2, x0, x1 - w0)
            rect(bx, axisY - fz * 0.75, w0, fz * 1.5, c0e)
            text(s, bx + 3, axisY, fz, 500, ce8)
        }
    }

    // ------------------------------------------------------------ layouts
    private var secStr: [String] = []
    private var inBufShown = -1, inBufStr = "", inBufShortStr = ""
    private func inBufText(_ n: Int, short: Bool) -> String {
        if n != inBufShown { inBufShown = n; inBufStr = "\(n) outcome\(n == 1 ? "" : "s") in buffer"; inBufShortStr = "\(n) out." }
        return short ? inBufShortStr : inBufStr
    }
    private func drawLandscape(_ w: Double, _ h: Double, _ ex: Bool, _ dt: Double) {
        let fs = ex ? clamp(h / 52, 9.5, 12) : clamp(h / 12, 7, 9)
        // left: lane labels · middle: the buffer · right: value tags (+ distribution when expanded)
        let lfs = F(fs * 0.92)
        let labW = tw("STABILITY", lfs, 500) + 9 * lfs * 0.09
        let lw = ex ? jsRound(clamp(w * 0.11, 110, 170)) : jsRound(max(labW + fs * 1.1, w * 0.2))
        let tagW = tw("+0.0e-0", F(fs * (ex ? 0.95 : 0.9)), 500).rounded(.up) + 8
        let distW = ex ? jsRound(clamp(w * 0.17, 150, 260)) : 0
        let axisH = ex ? fs * 2.2 : 0
        let x0 = lw, x1 = w - distW - tagW - (ex ? 22 : 2)
        let laneH = (h - axisH) / Double(LANES.count)
        setGeo(x0, x1, 0, h - axisH)

        // buffer region: a barely lighter plate behind the traces + write head
        rect(x0 - 3, 0, x1 - x0 + 6, h - axisH, c12)
        rect(jsRound(x1) + 3, 0, 1, h - axisH, c26)
        let inBuf = drawMarkers(x0, x1, 0, h - axisH, fs, ex, fs * 0.6)
        let dx = (x1 - x0) / Double(N - 1)
        for li in 0..<LANES.count {
            let top = Double(li) * laneH
            if li > 0 && ex { rect(0, jsRound(top), w, 1, c1a) }
            let g = drawLane(li, x0, x1, top, laneH, 0, ex, fs, dt, true)
            if ex { drawDist(li, x1 + tagW + 22, distW, top, laneH, g, fs) }
        }
        let ay = h - axisH * 0.45
        if ex {
            // time axis
            rect(x0, jsRound(h - axisH + 2), x1 - x0, 1, c26)
            let span = Double(N - 1) / 30
            for s in 0...Int(span.rounded(.down)) {
                let x = jsRound(x1 - Double(s) * 30 * dx)
                rect(x, jsRound(h - axisH + 2), 1, 3, c3a)
                if s % 2 == 0 { text(secStr[s], x, ay, F(fs * 0.8), 400, PL.C.faint, .center) }
            }
            text("\(N) smp · 30 Hz", w, ay, F(fs * 0.8), 400, PL.C.dim, .right)
            text(inBufText(inBuf, short: false), 0, ay, F(fs * 0.8), 400, PL.C.faint)
        }
        drawXhair(x0, x1, 0, h - axisH, fs, ex, ay)
    }

    /* portrait (phone / tall overlay): marker id row, then per lane a header line, a full-width trace
       with y ticks, value tag and a narrow histogram, and a stats line; time axis below */
    private func drawPortrait(_ w: Double, _ h: Double, _ dt: Double) {
        let fs = clamp(min(w / 34, h / 60), 9, 11)
        let sfs = F(fs * 0.82)
        let markH = jsRound(fs * 1.5), axisH = jsRound(fs * 2.4)
        let laneH = (h - markH - axisH) / Double(LANES.count)
        let tickW = tw("−1.0e-3", F(fs * 0.75), 400).rounded(.up) + 10
        let tagW = tw("+0.0e-0", F(fs * 0.95), 500).rounded(.up) + 8
        let hw = jsRound(clamp(w * 0.1, 26, 60))
        let x0 = tickW, x1 = w - tagW - hw - 12
        let headH = fs * 1.7, statH = fs * 1.7
        setGeo(x0, x1, markH, h - axisH)
        rect(x0 - 3, markH, x1 - x0 + 6, h - axisH - markH, c12)
        rect(jsRound(x1) + 3, markH, 1, h - axisH - markH, c26)
        let inBuf = drawMarkers(x0, x1, markH, h - axisH, fs, true, markH * 0.45)
        for li in 0..<LANES.count {
            let L = LANES[li]
            let top = markH + Double(li) * laneH
            if li > 0 { rect(0, jsRound(top), w, 1, c1a) }
            let tTop = top + headH, tH = laneH - headH - statH
            let g = drawLane(li, x0, x1, tTop, tH, 0, true, fs, dt, false)
            // header: LABEL  unit · n spikes (the tolerance is labelled on its own line)
            let hy = top + headH * 0.55
            label(L.label, 0, hy, F(fs * 0.92), PL.C.dim)
            var x = tw(L.label, F(fs * 0.92), 500) + Double(L.label.count) * F(fs * 0.92) * 0.09 + fs
            text(L.unit, x, hy, sfs, 400, PL.C.faint); x += tw(L.unit, sfs, 400) + fs
            text(spikesText(li), x, hy, sfs, 400, g.spikes > 0 ? PL.C.fg2 : PL.C.faint)
            // histogram right of the value tag, stats under the trace
            let st = laneStats(li)
            drawHist(li, w - hw, hw, g, st.muRaw)
            let sy = top + laneH - statH * 0.45
            let cw = (w - x0) / 4
            for j in 0..<4 {
                let xx = x0 + Double(j) * cw
                text(st.keys[j], xx, sy, sfs, 400, PL.C.dim)
                text(st.vals[j], xx + tw(st.keys[j] + " ", sfs, 400), sy, sfs, 400, PL.C.fg2)
            }
        }
        // time axis
        let dx = (x1 - x0) / Double(N - 1)
        let ay = h - axisH * 0.4
        rect(x0, jsRound(h - axisH + 2), x1 - x0, 1, c26)
        let span = Double(N - 1) / 30
        for s in 0...Int(span.rounded(.down)) {
            let x = jsRound(x1 - Double(s) * 30 * dx)
            rect(x, jsRound(h - axisH + 2), 1, 3, c3a)
            if s % 2 == 0 { text(secStr[s], x, ay, F(fs * 0.8), 400, PL.C.faint, .center) }
        }
        text(inBufText(inBuf, short: true), 0, ay, F(fs * 0.8), 400, PL.C.faint)
        drawXhair(x0, x1, markH, h - axisH, fs, true, ay)
    }

    // ------------------------------------------------------------ panel
    private var hovEmit = -1
    func setup(_ api: PanelAPI) {
        cv = api.canvas()
        let S = PL.sim.series
        N = S.mass.n
        buf = LANES.map { _ in [Double](repeating: 0, count: N) }
        sortBuf = [Double](repeating: 0, count: N)
        abs = N; lastI = S.mass.i; lastT = PL.sim.t
        HD0 = Double(N) - 0.75; HD1 = PL.sim.t
        tickStr = LANES.map { L in TICKS.map { L.fmt($0) } }
        secStr = (0...Int((Double(N - 1) / 30).rounded(.down))).map { $0 == 0 ? "now" : "-\($0)s" }
        api.metaForms = ["\(N) smp · 30 Hz", "30 Hz"]
        api.foot = "ILLUSTRATIVE / SOURCE CHECK REQUIRED"
        PL.bus.on(.xhair) { [weak self] e in self?.xhExt = e.source != "validation" ? e.age : nil }
        PL.bus.on(.outcome) { [weak self] e in
            guard let s = self else { return }
            s.tickClock()   // stamp with the current sample even when the panel is hidden (no frames)
            s.markers.append(Marker(s.abs, e.result, e.paper, PL.sim.t))
            if s.markers.count > 40 { s.markers.removeFirst() }
        }
    }

    // hover / click an outcome marker -> cross-link the paper
    private func markerAt(_ x: Double) -> Int {
        var best = -1, bd = 4.0
        for m in mHit { let d = Swift.abs(m.x - x); if d <= bd { bd = d; best = m.paper } }
        return best
    }
    private func setHover(_ p: Int) { if p != hovEmit { hovEmit = p; PL.bus.emit(Ev(.hover, paper: p, source: "validation")) } }
    private func emitXhair(_ age: Double?) { PL.emitXhair(age, "validation") }

    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move:
            setHover(markerAt(e.x))
            // shared time crosshair while the pointer is over the buffer
            if let g = geo, e.x >= g.x0 && e.x <= g.x1 && e.y >= g.yTop && e.y <= g.yBot {
                xhOwn = ((g.x1 - e.x) / ((g.x1 - g.x0) / Double(N - 1))) / 30
                emitXhair(xhOwn)
            } else if xhOwn != nil { xhOwn = nil; emitXhair(nil) }
        case .leave:
            setHover(-1)
            if xhOwn != nil { xhOwn = nil; emitXhair(nil) }
        case .click:
            let p = markerAt(e.x); if p < 0 { return }
            PL.bus.emit(Ev(.select, paper: p == PL.selected() ? -1 : p, source: "validation"))   // again -> clear
        default: break
        }
    }

    func expand(_ on: Bool, _ api: PanelAPI) { api.invalidate() }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        tickClock()
        tickHead()
        glitch = 0
        for p in PL.sim.papers where p.agent != -1 && p.result == "review" { glitch = 1; break }
        ctx = cv.ctx; dpr = cv.dpr
        let w = cv.w, h = cv.h, ex = api.expanded
        ctx.clearRect(0, 0, w, h)
        ctx.textBaseline = .middle
        if ex && (w < 560 || w / h < 0.8) { drawPortrait(w, h, dt) }
        else { drawLandscape(w, h, ex, dt) }
    }
}
