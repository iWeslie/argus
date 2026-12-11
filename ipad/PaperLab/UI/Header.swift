// =====================================================================
// ARGUS (iPad) — header (port of the header half of js/main.js):
// brand, the 8 KPI stats with their 6px micro-marks, clock + FPS readout,
// the control buttons and the 5-segment phase bar with its event timeline.
// Drawn straight into the main pass every frame (text from the glyph atlas,
// nothing retained), values refreshed at 4 Hz like the web build.
// =====================================================================
import Foundation
import CoreGraphics

final class Header {
    private var hist = (review: Series(120, 0), matched: Series(120, 0), tps: Series(120, 0))
    private struct TickEv { var pc: Double; var t: Double; var k: Int }
    private var ticks: [TickEv] = []
    private var statAcc = 1.0, histAcc = 0.0
    private var lastReview: Int? = nil
    private var reviewFlashT = -1e9
    private var shown: [String: String] = [:]
    var buttonLabels = ["AUTO", "CINEMA", "Q:HI", "PAUSE", "?"]
    var buttonOn = [true, false, false, false, false]
    var pressed = -1

    init() {
        PL.bus.on(.dispatch) { [weak self] _ in self?.push(0) }
        PL.bus.on(.outcome) { [weak self] e in self?.push(e.result == "review" ? 2 : 1) }
        PL.bus.on(.alert) { [weak self] _ in self?.push(3) }
        PL.bus.on(.autopilot) { [weak self] e in self?.buttonOn[0] = e.on }
        PL.bus.on(.quality) { [weak self] e in self?.buttonLabels[2] = "Q:" + e.name }
        primeHist()
    }
    private func push(_ k: Int) {
        ticks.append(TickEv(pc: PL.sim.phaseClock, t: PL.sim.t, k: k))
        if ticks.count > 600 { ticks.removeFirst(ticks.count - 600) }
    }
    private func primeHist() {
        let st = PL.sim.stats
        for _ in 0..<120 { hist.review.push(Double(st.review)); hist.matched.push(Double(st.matched)) }
        let S = PL.sim.series.tps
        for k in 0..<120 { hist.tps.push(S.get(Int(Double(k) / 120 * Double(S.n)))) }
    }

    func frame(_ rdt: Double) {
        statAcc += rdt
        if statAcc < 0.25 { return }
        statAcc = 0
        let st = PL.sim.stats
        histAcc += 0.25
        if histAcc >= 0.5 && !PL.time.paused { histAcc = 0; hist.review.push(Double(st.review)); hist.matched.push(Double(st.matched)); hist.tps.push(st.tps) }
        if let lr = lastReview, lr != st.review { PL.pulse("review"); reviewFlashT = PL.time.real }
        lastReview = st.review
        let dm = st.matched - Int(hist.matched.get(0))
        shown["papers"] = String(st.papers)
        shown["agents"] = String(st.agents)
        shown["methods"] = String(st.methods)
        shown["scenes"] = String(st.scenes)
        shown["review"] = String(st.review)
        shown["tps"] = PL.si(st.tps, 1)
        shown["matched"] = "\(st.matched)/\(st.papers)"
        shown["matched-d"] = dm != 0 ? "\(dm > 0 ? "+" : "−")\(abs(dm))/min" : "±0/min"
        shown["uptime"] = PL.hhmmss(PL.uptime())
        let d = Date()
        let cal = Calendar.current
        let c = cal.dateComponents([.hour, .minute, .second], from: d)
        shown["clk"] = "\(PL.pad(c.hour ?? 0)):\(PL.pad(c.minute ?? 0)):\(PL.pad(c.second ?? 0))"
        let q = PL.stage?.ready == true ? PL.stage.qualityName() : "NO-GPU"
        let fps = Int(PL.time.fps.rounded())
        shown["fps"] = UIState.narrow ? "\(fps) FPS · \(q)" : "\(fps) FPS · \(PL.toFixed(PL.time.frameMs, 1)) MS · \(q)"
    }

    // ------------------------------------------------------------ drawing
    /// button / clock / stat rects for this frame (the web header's auto column follows its current text)
    private(set) var btnRects: [CGRect] = []
    private var clockRect = CGRect.zero
    private var statRects: [CGRect] = []
    private func flowGeometry(_ L: LabLayout) {
        let f = L.fonts
        let clockTxt = shown["clk"] ?? "00:00:00", fpsTxt = shown["fps"] ?? "-- FPS"
        let clockW = max(Layout.width(clockTxt, f.clock, 0.04), Layout.width(fpsTxt, f.clockSub, 0.08))
        let clockH = L.clock.height
        if L.buttonsFullWidth {
            btnRects = L.buttons
            clockRect = CGRect(x: L.clock.maxX - clockW, y: L.clock.minY, width: clockW, height: clockH)
            statRects = L.stats
            return
        }
        let bw = buttonLabels.map { Layout.width($0, f.button, 0.08) + 16 }
        let btnsW = bw.reduce(0, +) + 3 * Double(bw.count - 1)
        let right = Double(L.header.maxX) - 6
        let by = Double(L.buttons.first?.minY ?? 0), bh = Double(L.buttons.first?.height ?? 22)
        var x = right - btnsW
        btnRects = bw.map { w in defer { x += w + 3 }; return CGRect(x: x, y: by, width: w, height: bh) }
        let cx = right - btnsW - 14 - clockW
        clockRect = CGRect(x: cx, y: Double(L.clock.minY), width: clockW, height: Double(clockH))
        if L.mode == .dashboard {
            // stats: 1fr between the brand and the control column (column-gap 28)
            let sx = Double(L.brand.maxX) + 28, sw = max(0, cx - 28 - sx)
            let vis = L.stats.enumerated().filter { $0.element.width > 0 }.map { $0.offset }
            let n = Double(vis.count), gap = 10.0
            let cw = max(0, (sw - gap * (n - 1)) / n)
            statRects = [CGRect](repeating: .zero, count: L.stats.count)
            for (k, i) in vis.enumerated() { statRects[i] = CGRect(x: sx + Double(k) * (cw + gap), y: Double(L.stats[i].minY), width: cw, height: Double(L.stats[i].height)) }
        } else { statRects = L.stats }
    }

    func draw(_ ctx: Ctx, _ L: LabLayout, scrollY: Double) {
        let f = L.fonts
        let oy = -scrollY
        flowGeometry(L)
        if L.header.maxY + oy < 0 { return }
        ctx.save()
        ctx.translate(0, oy)
        ctx.textAlign = .left
        ctx.textBaseline = .alphabetic
        // brand
        let b = L.brand
        ctx.font = PL.font(f.h1, 800); ctx.letterSpacing = f.h1 * 0.035; ctx.fillStyle = Color(hex: "#f2f2f2")
        let h1Base = Double(b.minY) + Layout.baseline(f.h1, 1.45)
        ctx.fillText("CLAUDE CODE / ARGUS", Double(b.minX), h1Base)
        ctx.font = PL.font(f.sub, 400); ctx.letterSpacing = f.sub * 0.09; ctx.fillStyle = PL.C.dim
        let subTop = Double(b.minY) + f.h1 * 1.45 + 3
        ctx.fillText("RESEARCH PAPERS → REPRODUCIBLE EXPERIMENTS", Double(b.minX), subTop + Layout.baseline(f.sub, 1.45))
        // stats
        for (i, s) in HEADER_STATS.enumerated() where i < statRects.count {
            let r = statRects[i]
            if r.width < 1 { continue }
            let x = Double(r.minX), y = Double(r.minY), w = Double(r.width)
            ctx.font = PL.font(f.statLabel, 400); ctx.letterSpacing = f.statLabel * 0.1; ctx.fillStyle = PL.C.dim
            let lab = L.statLabelShort ? s.shortLabel : s.label
            ctx.fillText(ellipsize(ctx, lab, w), x, y + Layout.baseline(f.statLabel, 1.45))
            let vy = y + f.statLabel * 1.45 + 4
            let vBase = vy + Layout.baseline(f.statValue, 1.45)
            ctx.font = PL.font(f.statValue, 500); ctx.letterSpacing = 0
            var col = s.warn ? PL.C.pink : s.x ? PL.C.fg2 : PL.C.fg
            if s.key == "review" {
                let k = clamp((PL.time.real - reviewFlashT) / 0.9)
                if k < 1 { col = Color(1 + (col.r - 1) * Float(k), 1 + (col.g - 1) * Float(k), 1 + (col.b - 1) * Float(k)) }
            }
            ctx.fillStyle = col
            let v = shown[s.key] ?? "0"
            ctx.fillText(v, x, vBase)
            if s.key == "matched", let dd = shown["matched-d"] {
                let vw = ctx.textWidth(v, ctx.font)
                ctx.font = PL.font(8, 400); ctx.letterSpacing = 8 * 0.02; ctx.fillStyle = PL.C.dim
                ctx.fillText(dd, x + vw + 7, vBase)
            }
            if s.hasKV {
                let ky = vy + f.statValue * 1.45 + 4
                drawKV(ctx, s.key, x, ky, min(w, 128), 6)
            }
        }
        ctx.letterSpacing = 0
        // clock
        let c = clockRect
        ctx.textAlign = .right
        ctx.font = PL.font(f.clock, 500); ctx.letterSpacing = f.clock * 0.04; ctx.fillStyle = PL.C.fg
        ctx.fillText(shown["clk"] ?? "--:--:--", Double(c.maxX), Double(c.minY) + Layout.baseline(f.clock, 1.25))
        ctx.font = PL.font(f.clockSub, 400); ctx.letterSpacing = f.clockSub * 0.08; ctx.fillStyle = PL.C.dim
        ctx.fillText(shown["fps"] ?? "-- FPS", Double(c.maxX), Double(c.minY) + f.clock * 1.25 + Layout.baseline(f.clockSub, 1.25))
        ctx.textAlign = .left
        // buttons
        for (i, r) in btnRects.enumerated() {
            let x = Double(r.minX), y = Double(r.minY), w = Double(r.width), h = Double(r.height)
            let on = buttonOn[i]
            if on {
                ctx.fillStyle = Color(hex: "#dcdcdc"); ctx.fillRect(x, y, w, h)
            } else if pressed == i {
                ctx.fillStyle = Color(hex: "#1a1a1a"); ctx.fillRect(x, y, w, h)
            }
            let bc = on ? Color(hex: "#dcdcdc") : pressed == i ? PL.C.line3 : PL.C.line2
            ctx.fillStyle = bc
            ctx.fillRect(x, y, w, 1); ctx.fillRect(x, y + h - 1, w, 1); ctx.fillRect(x, y + 1, 1, h - 2); ctx.fillRect(x + w - 1, y + 1, 1, h - 2)
            ctx.font = PL.font(f.button, 400); ctx.letterSpacing = f.button * 0.08
            ctx.fillStyle = on ? Color(hex: "#0a0a0a") : pressed == i ? PL.C.fg : PL.C.dim
            ctx.textAlign = .center
            let lw = ctx.textWidth(buttonLabels[i], ctx.font, ctx.letterSpacing)
            ctx.textAlign = .left
            ctx.fillText(buttonLabels[i], x + (w - lw) / 2 + 0.5, y + (h - f.button * 1.45) / 2 + Layout.baseline(f.button, 1.45))
        }
        ctx.letterSpacing = 0
        drawPhasebar(ctx, L)
        ctx.restore()
    }

    private func drawPhasebar(_ ctx: Ctx, _ L: LabLayout) {
        let pb = L.phasebar
        let x0 = Double(pb.minX), W = Double(pb.width)
        let segY = Double(pb.maxY) - 3 - 9
        let GAP = 6.0, segW = (W - GAP * 4) / 5
        let sim = PL.sim!
        for i in 0..<5 {
            let sx = x0 + Double(i) * (segW + GAP)
            let barY = segY + 9 - 2
            ctx.fillStyle = Color(hex: "#1f1f1f"); ctx.fillRect(sx, barY, segW, 2)
            let cur = i == sim.phase, done = i < sim.phase
            if done { ctx.fillStyle = Color(hex: "#6d6d6d"); ctx.fillRect(sx, barY, segW, 2) }
            else if cur { ctx.fillStyle = Color(hex: "#e2e2e2"); ctx.fillRect(sx, barY, segW * (sim.phaseT * 240).rounded() / 240, 2) }
            if cur || showAllLabels {
                ctx.font = PL.font(L.fonts.phaseLabel, 400); ctx.letterSpacing = L.fonts.phaseLabel * (L.mode == .narrow ? 0.06 : 0.12)
                ctx.fillStyle = cur ? PL.C.fg2 : PL.C.faint
                ctx.fillText("\(PL.pad(i + 1)) \(DATA.PHASES[i])", sx, segY + 9 - 7 - L.fonts.phaseLabel * 0.3)
            }
        }
        ctx.letterSpacing = 0
        // event timeline: one tick per dispatch / outcome / alert at its phase-clock position, fading over a cycle
        let H = 16.0 - 3
        let dur = DATA.PHASE_DUR, cyc = dur * 5, now = sim.t
        let col = [PL.C.fg, PL.C.green, PL.C.pink, PL.C.amber], hh = [2.0, 3, 4, 5]
        var k = ticks.count - 1
        while k >= 0 {
            let e = ticks[k]
            let age = now - e.t
            if age > cyc { if k > 0 { ticks.removeFirst(k) }; break }
            let a = pow(1 - age / cyc, 1.6) * (e.k == 0 ? 0.55 : 0.95)
            if a >= 0.03 {
                let pc = (e.pc.truncatingRemainder(dividingBy: cyc) + cyc).truncatingRemainder(dividingBy: cyc)
                let i = min(4, Int(pc / dur))
                let x = (Double(i) * (segW + GAP) + ((pc - Double(i) * dur) / dur) * segW).rounded()
                ctx.globalAlpha = a
                ctx.fillStyle = col[e.k]
                ctx.fillRect(x0 + x, Double(pb.minY) + H - 2 - hh[e.k], 1, hh[e.k])
            }
            k -= 1
        }
        ctx.globalAlpha = 1
    }
    var showAllLabels = false

    // KPI micro-marks: each header number gets the data behind it as a 6px strip or sparkline
    private func cells(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ H: Double, _ n: Int, _ fn: (Int) -> (Double, Color, Double)?) {
        let W = min(w, 128, Double(n) * 6)
        let cw = W / Double(n), gap: Double = cw >= 2.5 ? 1 : 0
        for i in 0..<n {
            guard let r = fn(i) else { continue }
            let hh = max(1, (r.0 * H).rounded())
            ctx.globalAlpha = r.2
            ctx.fillStyle = r.1
            let cx = (Double(i) * cw).rounded(.down)
            ctx.fillRect(x + cx, y + H - hh, max(1, (Double(i + 1) * cw).rounded(.down) - cx - gap), hh)
        }
        ctx.globalAlpha = 1
    }
    private func spark(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ H: Double, _ S: Series, _ color: Color, _ loIn: Double?, _ hiIn: Double?, step: Bool) {
        let W = min(w, 128), n = S.n
        var lo = loIn ?? Double.infinity, hi = hiIn ?? -Double.infinity
        if hiIn == nil { for k in 0..<n { let v = S.get(k); if v > hi { hi = v }; if v < lo { lo = v } } }
        if !(hi > lo) { hi = lo + 1 }
        func yv(_ v: Double) -> Double { y + H - 0.5 - ((v - lo) / (hi - lo)) * (H - 1.5) }
        ctx.strokeStyle = color; ctx.lineWidth = 1; ctx.globalAlpha = 0.75
        ctx.beginPath()
        for k in 0..<n {
            let px = x + (Double(k) / Double(n - 1)) * (W - 1) + 0.5, v = yv(S.get(k))
            if k == 0 { ctx.moveTo(px, v) } else if step { ctx.lineTo(px, yv(S.get(k - 1))); ctx.lineTo(px, v) } else { ctx.lineTo(px, v) }
        }
        ctx.stroke()
        ctx.globalAlpha = 1; ctx.fillStyle = color
        ctx.fillRect(x + W - 2, yv(S.get(n - 1)).rounded() - 1, 2, 2)
    }
    private func drawKV(_ ctx: Ctx, _ key: String, _ x: Double, _ y: Double, _ w: Double, _ H: Double) {
        let C = PL.C, sim = PL.sim!, P = sim.papers
        switch key {
        case "papers":
            cells(ctx, x, y, w, H, P.count) { i in
                let p = P[i], pv = PL.pulseVPaper(i)
                if p.agent >= 0 { return (0.45 + 0.55 * p.progress, C.fg, 0.75 + 0.25 * pv) }
                if p.stage == 5 { return (1, p.result == "review" ? C.pink : C.green2, 0.8 + 0.2 * pv) }
                return (0.25 + 0.6 * (Double(p.stage) / 5), C.dim, 0.55 + 0.45 * pv)
            }
        case "agents":
            cells(ctx, x, y, w, H, sim.agents.count) { i in
                let a = sim.agents[i]
                switch a.state {
                case "dispatch": return (1, C.pink, 1)
                case "working": return (0.35 + 0.65 * clamp(a.progress), C.fg, 0.85)
                case "blocked": return (0.6, C.amber, 0.9)
                default: return (0.2, C.faint, 1)
                }
            }
        case "methods":
            cells(ctx, x, y, w, H, sim.methods.count) { i in
                let m = sim.methods[i]; var fl = 0.0; for s in 0..<14 { fl = max(fl, m.flash[s]) }
                return m.state == "review" ? (1, C.pink, 0.75 + 0.25 * fl) : (0.55, C.green2, 0.75 + 0.25 * fl)
            }
        case "scenes":
            var cnt = [Int](repeating: 0, count: sim.scenes)
            for p in P where p.result == "match" && p.scene < cnt.count { cnt[p.scene] += 1 }
            cells(ctx, x, y, w, H, sim.scenes) { s in cnt[s] > 0 ? (min(1, 0.35 + Double(cnt[s]) * 0.25), C.fg2, 0.7) : (0.2, C.faint, 1) }
        case "review": spark(ctx, x, y, w, H, hist.review, C.pink, 0, max(6, Double(sim.stats.review + 1)), step: true)
        case "tps": spark(ctx, x, y, w, H, hist.tps, C.lav, 0, nil, step: false)
        case "matched": spark(ctx, x, y, w, H, hist.matched, C.green, nil, nil, step: true)
        default: break
        }
    }

    /// which button / phase segment is at a content point (nil = none)
    func hit(_ p: CGPoint, _ L: LabLayout) -> (button: Int?, segment: Int?) {
        for (i, r) in (btnRects.isEmpty ? L.buttons : btnRects).enumerated() where r.insetBy(dx: -4, dy: -8).contains(p) { return (i, nil) }
        let pb = L.phasebar
        if pb.insetBy(dx: 0, dy: -6).contains(p) {
            let segW = (Double(pb.width) - 24) / 5
            let i = Int((Double(p.x - pb.minX)) / (segW + 6))
            if i >= 0 && i < 5 { return (nil, i) }
        }
        return (nil, nil)
    }
}
