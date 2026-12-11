// =====================================================================
// ARGUS (iPad) — panel 'agents' · 12 AGENTS / DISPATCH   (port of js/panels/agents.js)
// Two columns x six rows (01–06 | 07–12) exactly like the reference:
//   id · role · 8-block segmented progress bar in the role colour
//   sub-line  "p12  working" / "p08  dispatch" (dispatch in pink bold)
// Rows flash pink on 'dispatch', white on 'complete' (pink if a review came back
// as mismatch). While a job is in flight the whole bar is charged in the role
// colour and a white packet walks it for the fiber's travel time; once it lands
// the blocks fill with the agent's real progress. Idle agents keep their last bar,
// dimmed. Text never renders below 7 CSS px.
// Cross-link: PL.stage.selected outlines the bar of the agent on that paper,
// PL.stage.hover washes its row; hovering a row emits 'hover'; tap selects.
// Expanded: task, paper title, tokens, rate, jobs, busy sparkline (60 s) and a
// 60 s dispatch / work Gantt for all 12 agents with the shared time crosshair.
// =====================================================================
import Foundation

private let SEGS = 8
private let GANTT_S = 60.0

private final class Span {
    let k: Character        // "t" transit · "w" work · "b" blocked
    let s: Double
    var e: Double?
    init(_ k: Character, _ s: Double, _ e: Double?) { self.k = k; self.s = s; self.e = e }
}

private final class AgentFx {
    var fD = 0.0, fC = 0.0, bad = 0.0
    var kind: Character = " "
    var last: Int
    var lastProg: Double
    var prev: String
    var spans: [Span] = []
    var open: Span? = nil
    let busy = Series(60, 0)
    var acc = 0.0, accT = 0.0
    var tokPrev: Double
    var rate = 0.0
    init(_ a: Agent) { last = a.paper >= 0 ? a.paper : -1; lastProg = a.progress; prev = a.state; tokPrev = a.tokens }
}

private struct Hit { var x: Double, y: Double, w: Double, h: Double, i: Int }

final class AgentsPanel: Panel {
    var fps: Double { 30 }
    private var cv: Canvas!
    private var ctx: Ctx!
    private var fx: [AgentFx] = []
    private var pids: [String] = []
    private var hit: [Hit] = []
    private var hovRow = -1
    private var hovEmit = -1
    private var xh: Double? = nil
    private var xhOwn: Double? = nil
    private var gGeo: (gx0: Double, gx1: Double, gTop: Double, gBot: Double)? = nil
    private var metaB = -1, metaF = -1, metaW = -1.0, metaEx: Bool? = nil

    // colours used per frame (built once)
    private let cTrack = Color(hex: "#191919"), cBlackA = Color(0, 0, 0, 0.16), cHead = Color(1, 1, 1, 0.62), cHeadB = Color(1, 1, 1, 0.2)
    private let c6d = Color(hex: "#6d6d6d"), c8a = Color(hex: "#8a8a8a"), cf4 = Color(hex: "#f4f4f4"), cc8 = Color(hex: "#c8c8c8")
    private let c5a = Color(hex: "#5a5a5a"), c88 = Color(hex: "#888888"), c77 = Color(hex: "#777777"), cbd = Color(hex: "#bdbdbd")
    private let ce8 = Color(hex: "#e8e8e8"), c18 = Color(hex: "#181818"), c9a = Color(hex: "#9a9a9a"), ccf = Color(hex: "#cfcfcf")
    private let cf0 = Color(hex: "#f0f0f0"), c55 = Color(hex: "#555555"), c22 = Color(hex: "#222222"), c17 = Color(hex: "#171717")
    private let c1a = Color(hex: "#1a1a1a"), cWash = Color(1, 1, 1, 0.035)

    private var A: [Agent] { PL.sim.agents }

    // ------------------------------------------------------------ history
    /// pre-session history: the 60 s before boot reconstructed with the sim's own job model
    private func seedHistory() {
        let sim = PL.sim!
        for i in 0..<A.count {
            let a = A[i], f = fx[i], r = PL.mulberry32(UInt32(0xa9e7 + i * 131))
            f.spans.removeAll(); f.open = nil
            f.last = a.paper >= 0 ? a.paper : Int((r() * Double(sim.papers.count)).rounded(.down))
            f.lastProg = a.state == "idle" ? 1 : a.progress
            f.tokPrev = a.tokens
            let t0 = sim.t
            var curStart = t0
            if a.state == "working" { curStart = t0 - clamp(a.progress) * (a.dur > 0 ? a.dur : 5) }
            else if a.state == "dispatch" { curStart = t0 - 0.2 }
            else { curStart = t0 - 0.3 - r() * 1.6 }
            let lead = a.state == "working" ? 1.1 + r() * 0.7 : 0
            let end = curStart - lead
            var t = t0 - GANTT_S - 12 - r() * 6
            while t < end {
                t += 0.4 + r() * 2.0
                let tr = 1.1 + r() * 0.7
                if t + tr + 1.5 > end { break }
                f.spans.append(Span("t", t, t + tr)); t += tr
                let wk = (3.5 + r() * 6) * (a.role == "build" ? 1.3 : 1)
                let we = min(t + wk, end - 0.35)
                f.spans.append(Span("w", t, we)); t = we
            }
            if a.state == "working" {
                f.spans.append(Span("t", end, curStart))
                let o = Span("w", curStart, nil); f.open = o; f.spans.append(o)
            } else if a.state == "dispatch" { let o = Span("t", curStart, nil); f.open = o; f.spans.append(o) }
            for k in 0..<60 {
                let s0 = t0 - 60 + Double(k), s1 = s0 + 1
                var b = 0.0
                for sp in f.spans where sp.k == "w" { b += max(0, min(s1, sp.e ?? t0) - max(s0, sp.s)) }
                f.busy.push(clamp(b))
            }
        }
    }

    private func selPaper() -> Int { PL.selected() }
    private func hovPaper() -> Int { PL.hovered() }
    private func agentPaper(_ i: Int) -> Int { A[i].paper >= 0 ? A[i].paper : fx[i].last }
    private func pidOf(_ last: Int) -> String { last >= 0 ? pids[last] : "p--" }

    private func emitXhair(_ age: Double?) { PL.emitXhair(age, "agents") }

    private func poll(_ dt: Double) {
        let sim = PL.sim!
        for i in 0..<A.count {
            let a = A[i], f = fx[i]
            if a.paper >= 0 { f.last = a.paper }
            if a.state != "idle" || a.progress > 0 { f.lastProg = a.progress }
            let k: Character? = a.state == "dispatch" ? "t" : a.state == "working" ? "w" : a.state == "blocked" ? "b" : nil
            if f.open == nil || f.open!.k != k {
                if let o = f.open { o.e = sim.t; f.open = nil }
                if let k = k { let o = Span(k, sim.t, nil); f.open = o; f.spans.append(o) }
            }
            while let s0 = f.spans.first, let e = s0.e, sim.t - e > GANTT_S + 5 { f.spans.removeFirst() }
            f.acc += a.state == "working" ? dt : 0; f.accT += dt
            if f.accT >= 1 { f.busy.push(clamp(f.acc / f.accT)); f.acc = 0; f.accT = 0 }
            if dt > 0 { f.rate = damp(f.rate, (a.tokens - f.tokPrev) / dt, 3, dt) }
            f.tokPrev = a.tokens
            let env = PL.pulseVAgent(i)
            f.fD = f.kind == "d" ? env : 0; f.fC = f.kind == "c" ? env : 0
            f.bad *= exp(-dt / 1.2)
            f.prev = a.state
        }
    }

    // ------------------------------------------------------------ drawing helpers
    @inline(__always) private func text(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ wt: Int, _ col: Color, _ align: TextAlign = .left) {
        ctx.font = PL.font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align; ctx.fillText(s, x, y)
    }
    private func label(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ col: Color, _ align: TextAlign = .left) {
        ctx.letterSpacing = sz * 0.09; text(s, x, y, sz, 500, col, align); ctx.letterSpacing = 0
    }
    @inline(__always) private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ col: Color) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h) }
    @inline(__always) private func tw(_ s: String, _ sz: Double, _ wt: Int) -> Double { ctx.textWidth(s, FontSpec(sz, wt)) }
    private func fit(_ s: String, _ maxW: Double) -> String {
        let f = ctx.font
        if ctx.textWidth(s, f) <= maxW { return s }
        var t = s
        while t.count > 1 && ctx.textWidth(t + "…", f) > maxW { t.removeLast() }
        return t + "…"
    }
    @inline(__always) private func rc(_ c: Color, _ a: Double) -> Color { PL.rgba(c, a) }

    // ------------------------------------------------------------ the 8-block bar
    @discardableResult private func drawBar(_ a: Agent, _ f: AgentFx, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Double {
        let sim = PL.sim!
        let gap = w / Double(SEGS) > 12 ? 2.0 : 1.0
        let cp = (w + gap) / Double(SEGS), cw = max(1, cp - gap)
        let col = a.color
        let tNow = PL.time.real
        var p: Double, dim = 1.0, head = -1
        if a.state == "working" { p = clamp(a.progress) }
        else if a.state == "dispatch" {
            p = 1
            let u = clamp((sim.t - a.t0) / (a.travel > 0 ? a.travel : 1.4))
            head = min(SEGS - 1, Int((u * Double(SEGS)).rounded(.down)))
        } else if a.state == "blocked" { p = 0 }
        else { p = clamp(f.lastProg); dim = 0.4 }
        let fill = p * Double(SEGS)
        for k in 0..<SEGS {
            let cx = jsRound(x + Double(k) * cp), cwr = jsRound(x + Double(k) * cp + cw) - cx
            rect(cx, y, cwr, h, cTrack)
            rect(cx, y, cwr, h, rc(col, 0.07))
            let amt = clamp(fill - Double(k), 0, 1)
            if amt >= 1 {
                rect(cx, y, cwr, h, rc(col, 0.92 * dim))
                if cwr > 4 && h > 4 { rect(cx + 1, y + 1, cwr - 2, h - 2, cBlackA) }
                if k == head { rect(cx, y, cwr, h, cHead) }
                else if head >= 0 && k == head - 1 { rect(cx, y, cwr, h, cHeadB) }
            } else if amt > 0 {
                let ww = max(1, jsRound(cwr * amt))
                rect(cx, y, ww, h, rc(col, 0.55 * dim))
                if a.state == "working" { rect(cx + ww - 1, y, 1, h, PL.grey(1, 0.7 + 0.3 * sin(tNow * 9 + Double(a.i)))) }
            }
            if f.fC > 0.02 { rect(cx, y, cwr, h, f.bad > 0.3 ? rc(PL.C.pink, 0.6 * f.fC) : PL.grey(1, 0.55 * f.fC)) }
            if f.fD > 0.02 { rect(cx, y, cwr, h, rc(PL.C.pink, 0.5 * f.fD * f.fD)) }
        }
        if a.state == "blocked" {
            ctx.strokeStyle = rc(PL.C.amber, 0.6); ctx.lineWidth = 1
            ctx.strokeRect(jsRound(x) + 0.5, y + 0.5, jsRound(w) - 1, h - 1)
        }
        return a.state == "dispatch" ? 0 : p
    }

    private static let stLong: [String: String] = ["dispatch": "dispatch", "working": "working", "blocked": "blocked", "idle": "idle"]
    private static let stShort: [String: String] = ["dispatch": "disp", "working": "work", "blocked": "blkd", "idle": "idle"]
    @discardableResult private func subLine(_ a: Agent, _ f: AgentFx, _ x: Double, _ y: Double, _ fs: Double, _ short: Bool) -> Double {
        let pid = pidOf(f.last)
        text(pid, x, y, fs, 400, a.state == "idle" ? PL.C.faint : c6d)
        let sx = x + tw(pid + (short ? " " : "  "), fs, 400)
        let st = a.state, word = (short ? AgentsPanel.stShort : AgentsPanel.stLong)[st] ?? st
        if st == "dispatch" { text(word, sx, y, fs, 800, PL.C.pink) }
        else if st == "working" { text(word, sx, y, fs, 400, c8a) }
        else if st == "blocked" { text(word, sx, y, fs, 700, PL.C.amber) }
        else { text(word, sx, y, fs, 400, PL.C.faint) }
        return sx + tw(word + "  ", fs, 700)
    }

    // ------------------------------------------------------------ deck view
    private func drawDeck(_ w: Double, _ h: Double) {
        hit.removeAll(keepingCapacity: true)
        let sp = selPaper(), hp = hovPaper()
        let colGap = max(8, jsRound(w * 0.045))
        let colW = (w - colGap) / 2
        let rp = h / 6
        let fs = clamp(min(rp * 0.56, colW / 10.6), 7, 10)
        let sfs = clamp(rp * 0.42, 7, 8.6)
        let bh = jsRound(clamp(rp * 0.36, 4, 11))
        let g2: Double = rp < 15 ? 1 : 2
        let twoLine = bh + g2 + sfs * 1.05 <= rp
        let idW = tw("00", fs, 700), roleW = tw("review", fs, 400)
        let gapA = max(3, fs * 0.6)
        let subW = tw("p00  dispatch", sfs, 800), subWs = tw("p00 disp", sfs, 800)
        let tagW = twoLine ? 0 : tw("p00", 7, 700) + 4
        for i in 0..<A.count {
            let a = A[i], f = fx[i]
            let c = i < 6 ? 0.0 : 1.0, r = Double(i % 6)
            let x = c * (colW + colGap)
            let top = r * rp
            let blockH = twoLine ? bh + g2 + sfs : bh
            let by = jsRound(top + (rp - blockH) * (twoLine ? 0.42 : 0.5))
            let cy = by + bh / 2 + 0.5
            hit.append(Hit(x: x, y: top, w: colW, h: rp, i: i))
            if f.fD > 0.02 { rect(x - 2, top, colW + 4, rp, rc(PL.C.pink, 0.07 * f.fD)) }
            if f.fC > 0.02 { rect(x - 2, top, colW + 4, rp, PL.grey(1, 0.05 * f.fC)) }
            let disp = a.state == "dispatch"
            let ap = agentPaper(i)
            let selected = ap >= 0 && ap == sp
            let hovered = i == hovRow || (ap >= 0 && ap == hp && a.state != "idle")
            if hovered { rect(x - 2, top, colW + 4, rp, cWash) }
            text(a.id, x, cy, fs, disp ? 800 : 400, disp || selected ? cf4 : hovered ? cc8 : a.state == "idle" ? c5a : c88)
            text(a.role, x + idW + gapA, cy, fs, 400, a.state == "idle" ? c77 : cbd)
            let bx = x + idW + gapA + roleW + gapA
            let bw = colW - (bx - x) - 1 - tagW
            drawBar(a, f, bx, by, bw, bh)
            if selected { ctx.strokeStyle = ce8; ctx.lineWidth = 1; ctx.strokeRect(jsRound(bx) - 1.5, by - 1.5, jsRound(bw) + 3, bh + 3) }
            if twoLine {
                let yS = by + bh + g2 + sfs * 0.55
                if bw >= subW { subLine(a, f, bx, yS, sfs, false) }
                else if bw >= subWs { subLine(a, f, bx, yS, sfs, true) }
                else { subLine(a, f, x + idW + gapA, yS, sfs, true) }
            } else {
                let pid = pidOf(f.last)
                let col = disp ? PL.C.pink : a.state == "working" ? c8a : a.state == "blocked" ? PL.C.amber : PL.C.faint
                text(pid, x + colW, cy, 7, disp ? 800 : 400, selected ? cf4 : col, .right)
            }
        }
    }

    // ------------------------------------------------------------ expanded view
    private func spark(_ series: Series, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ col: Color) {
        let n = series.n
        rect(x, y + h, w, 1, c22)
        ctx.beginPath()
        for k in 0..<n {
            let px = x + (Double(k) / Double(n - 1)) * w, py = y + h - series.get(k) * h
            if k == 0 { ctx.moveTo(px, py) } else { ctx.lineTo(px, py) }
        }
        ctx.lineTo(x + w, y + h); ctx.lineTo(x, y + h); ctx.closePath()
        ctx.fillStyle = rc(col, 0.12); ctx.fill()
        ctx.beginPath()
        for k in 0..<n {
            let px = x + (Double(k) / Double(n - 1)) * w, py = y + h - series.get(k) * h
            if k == 0 { ctx.moveTo(px, py) } else { ctx.lineTo(px, py) }
        }
        ctx.strokeStyle = rc(col, 0.85); ctx.lineWidth = 1; ctx.stroke()
    }
    @inline(__always) private func F(_ v: Double) -> Double { max(7, v) }

    private func drawCard(_ i: Int, _ x: Double, _ top: Double, _ colW: Double, _ rp: Double, _ fs: Double, _ sp: Int, _ hp: Int, _ compact: Bool) {
        let a = A[i], f = fx[i]
        hit.append(Hit(x: x, y: top, w: colW, h: rp, i: i))
        if top > 0 { rect(x, jsRound(top), colW, 1, c18) }
        if f.fD > 0.02 { rect(x, top + 1, colW, rp - 1, rc(PL.C.pink, 0.08 * f.fD)) }
        if f.fC > 0.02 { rect(x, top + 1, colW, rp - 1, PL.grey(1, 0.04 * f.fC)) }
        let disp = a.state == "dispatch"
        let lh = fs * 1.4
        let bh = jsRound(clamp(compact ? fs * 0.95 : rp * 0.26, 8, 18))
        let lines = compact ? (rp >= bh + lh * 2.1 + 4 ? 3 : 2) : 3
        let by = compact ? jsRound(top + max(3, (rp - bh - lh * Double(lines - 1) - fs * 0.4) * 0.5)) : jsRound(top + rp * 0.2)
        let cy = by + bh / 2 + 0.5
        text(a.id, x, cy, fs * 1.2, disp ? 800 : 500, disp ? cf4 : a.state == "idle" ? c5a : c9a)
        let idW = tw("00", fs * 1.2, 800)
        rect(x + idW + fs * 0.5, by + 1, 3, bh - 2, a.color)
        text(a.role, x + idW + fs * 1.1, cy, fs, 500, ccf)
        let sw = compact ? min(90, colW * 0.24) : min(150, colW * 0.24), sx = x + colW - sw
        let bx = x + idW + fs * 1.1 + tw("review", fs, 500) + fs * 0.9
        let pctW = tw("in flight", fs, 500) + fs * 0.8, busyW = tw("100%", F(fs * 0.85), 400) + 6 + fs * 0.9
        let bw = max(36, min(colW * 0.42, 260, sx - bx - pctW - busyW))
        let p = drawBar(a, f, bx, by, bw, bh)
        text(a.state == "working" ? "\(Int(jsRound(p * 100)))%" : disp ? "in flight" : "—", bx + bw + fs * 0.8, cy, fs, 500, a.state == "working" ? ce8 : disp ? PL.C.pink : PL.C.faint)
        spark(f.busy, sx, by - 2, sw, bh + 2, a.color)
        if !compact { label("BUSY 60s", sx, by - F(fs * 0.72) * 0.95, F(fs * 0.72), PL.C.faint) }
        text("\(Int(jsRound(f.busy.mean() * 100)))%", sx - 6, cy, F(fs * 0.85), 400, PL.C.fg2, .right)
        let y2 = by + bh + lh * 0.85
        let subX = compact ? x + idW + fs * 1.1 : bx
        let ex2 = subLine(a, f, subX, y2, F(fs * 0.9), false)
        ctx.font = PL.font(F(fs * 0.9), 400)
        text(fit(a.task.isEmpty ? "—" : a.task, x + colW - ex2 - fs * 0.4), ex2 + fs * 0.4, y2, F(fs * 0.9), 400, a.state == "idle" ? PL.C.dim : ccf)
        if !compact { text("\(PL.si(a.tokens, 1)) tok", x, y2, F(fs * 0.85), 400, PL.C.fg2) }
        if lines >= 3 {
            let y3 = y2 + lh
            let p2: Paper? = f.last >= 0 ? PL.sim.papers[f.last] : nil
            let rateS = "\(PL.si(max(0, f.rate), 1))/s"
            let right = compact ? "\(PL.si(a.tokens, 1)) tok · \(a.jobs) job\(a.jobs == 1 ? "" : "s") · \(rateS)" : rateS
            ctx.font = PL.font(F(fs * 0.85), 400)
            let rW = ctx.measureText(right).width
            let tx = compact ? subX : bx
            if let p2 = p2 { text(fit("\(p2.id) · \(p2.title)", x + colW - rW - fs * 1.2 - tx), tx, y3, F(fs * 0.85), 400, PL.C.dim) }
            if !compact { text("\(a.jobs) job\(a.jobs == 1 ? "" : "s")", x, y3, F(fs * 0.85), 400, PL.C.dim) }
            text(right, x + colW, y3, F(fs * 0.85), 400, f.rate > 50 ? PL.C.lav : PL.C.faint, .right)
        }
        let ap = agentPaper(i)
        let selected = ap >= 0 && ap == sp
        let gx = compact ? x - 6 : x - 8
        if selected { rect(gx, top + 4, 2, rp - 8, cf0) }
        else if i == hovRow || (ap >= 0 && ap == hp && a.state != "idle") { rect(gx, top + 4, 2, rp - 8, c55) }
    }

    private func drawExpanded(_ w: Double, _ h: Double) {
        hit.removeAll(keepingCapacity: true)
        let sp = selPaper(), hp = hovPaper()
        let portrait = w < 560 || w / h < 0.8
        if !portrait {
            let fs = clamp(h / 62, 9.5, 12)
            let ganttH = jsRound(h * 0.34)
            let gridH = h - ganttH - fs * 2.2
            let colGap = jsRound(w * 0.04)
            let colW = (w - colGap) / 2
            let rp = gridH / 6
            for i in 0..<A.count { drawCard(i, (i < 6 ? 0 : 1) * (colW + colGap), Double(i % 6) * rp, colW, rp, fs, sp, hp, false) }
            drawGantt(0, h - ganttH, w, ganttH, fs)
        } else {
            let fs = clamp(min(w / 34, h / 70), 8.5, 11)
            let ganttH = jsRound(clamp(h * 0.27, 120, 300))
            let hdr = jsRound(F(fs * 0.8) * 1.6)
            let gridH = h - ganttH - fs * 2.4 - hdr
            let rp = gridH / Double(A.count)
            let lfs = F(fs * 0.8), sw = min(90, (w - 6) * 0.24)
            label("AGENT · ROLE · JOB", 6, hdr * 0.45, lfs, PL.C.dim)
            label("BUSY 60s", w - sw, hdr * 0.45, lfs, PL.C.dim)
            ctx.save(); ctx.translate(0, hdr)
            for i in 0..<A.count { drawCard(i, 6, Double(i) * rp, w - 6, rp, fs, sp, hp, true) }
            ctx.restore()
            for k in 0..<hit.count { hit[k].y += hdr }
            drawGantt(0, h - ganttH, w, ganttH, fs)
        }
    }

    private func drawGantt(_ x0: Double, _ gy0: Double, _ w: Double, _ gh: Double, _ fs: Double) {
        let sim = PL.sim!
        let lfs = F(fs * 0.85)
        let gy = gy0 + lfs * 0.6
        rect(x0, jsRound(gy - lfs * 1.3), w, 1, c22)
        label("DISPATCH TIMELINE / 60 s", x0, gy - lfs * 0.2, lfs, PL.C.dim)
        let items: [(String, Color)] = [("in flight", PL.C.pink), ("work", ccf), ("blocked", PL.C.amber)]
        let sfs = F(fs * 0.8)
        func labW(_ t: String, _ sz: Double) -> Double { tw(t, sz, 500) + Double(t.count) * sz * 0.09 }
        var lx = x0 + w
        let titleEnd = x0 + labW("DISPATCH TIMELINE / 60 s", lfs) + lfs * 2.5
        let legW = items.reduce(0.0) { $0 + labW($1.0, sfs) + sfs * 2.6 }
        if lx - legW > titleEnd {
            for k in stride(from: items.count - 1, through: 0, by: -1) {
                let (t, c) = items[k]
                let tw0 = labW(t, sfs)
                label(t, lx - tw0, gy - lfs * 0.2, sfs, PL.C.faint)
                let sx0 = lx - tw0 - sfs * 1.4, sy0 = gy - lfs * 0.2 - 2
                if t == "work" {
                    let sw = sfs / 4
                    for (j, r) in ["read", "build", "review", "UI"].enumerated() { rect(sx0 + Double(j) * sw, sy0, max(1, sw - 0.5), 4, DATA.ROLE_COLOR[r] ?? ccf) }
                } else { rect(sx0, sy0, sfs * 1, 4, c) }
                lx -= tw0 + sfs * 2.6
            }
        }
        let gx0 = x0 + fs * 2.6, gx1 = x0 + w - 2
        let gTop = gy + fs * 1.0, gBot = gy0 + gh - fs * 1.4
        let lh = (gBot - gTop) / Double(A.count)
        let xOf = { (tt: Double) -> Double in gx1 - ((sim.t - tt) / GANTT_S) * (gx1 - gx0) }
        gGeo = (gx0, gx1, gTop, gBot)
        var s = 0.0
        while s <= GANTT_S {
            let x = jsRound(xOf(sim.t - s))
            rect(x, gTop, 1, gBot - gTop, c17)
            text(s == 0 ? "now" : "-\(Int(s))s", x, gy0 + gh - fs * 0.5, sfs, 400, PL.C.faint, s == 0 ? .right : .center)
            s += 10
        }
        let idFs = F(min(fs * 0.82, lh * 0.95))
        let every = lh * 1.05 < idFs ? 2 : 1
        for i in 0..<A.count {
            let a = A[i], f = fx[i]
            let y = gTop + Double(i) * lh
            if i % every == 0 || a.state == "dispatch" { text(a.id, x0, y + lh / 2, idFs, a.state == "dispatch" ? 800 : 400, a.state == "dispatch" ? cf4 : PL.C.dim) }
            rect(gx0, jsRound(y + lh / 2), gx1 - gx0, 1, c1a)
            let sh = max(2, jsRound(lh * 0.5))
            for sp in f.spans {
                let e = sp.e ?? sim.t
                if sim.t - e > GANTT_S { continue }
                let xa = max(gx0, xOf(sp.s)), xb = xOf(e)
                if xb - xa < 0.5 { continue }
                let col = sp.k == "t" ? PL.C.pink : sp.k == "b" ? PL.C.amber : a.color
                let hh = sp.k == "t" ? max(1, jsRound(sh * 0.4)) : sh
                rect(xa, jsRound(y + (lh - hh) / 2), xb - xa, hh, sp.k == "w" ? rc(col, sp.e == nil ? 0.95 : 0.6) : col)
                if sp.k == "w" && sp.e != nil { rect(jsRound(xb) - 1, jsRound(y + (lh - sh) / 2), 1, sh, .white) }
            }
        }
        let age = xhOwn ?? xh
        if let age = age, age >= 0 && age <= GANTT_S {
            let x = jsRound(xOf(sim.t - age))
            rect(x, gTop - 2, 1, gBot - gTop + 4, xhOwn != nil ? Color(1, 1, 1, 0.55) : Color(1, 1, 1, 0.28))
            if xhOwn != nil { text("-\(PL.toFixed(age, 1))s", x + 4, gTop + 2, sfs, 500, ce8) }
        }
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        cv = api.canvas()
        fx = PL.sim.agents.map { AgentFx($0) }
        pids = (0..<PL.sim.papers.count).map { "p" + PL.pad($0 + 1) }
        api.foot = "independent jobs / shared event bus"
        seedHistory()
        PL.bus.on(.dispatch) { [weak self] e in guard let s = self, e.agent >= 0, e.agent < s.fx.count else { return }; let f = s.fx[e.agent]; f.fD = 1; f.kind = "d"; f.last = e.paper }
        PL.bus.on(.complete) { [weak self] e in guard let s = self, e.agent >= 0, e.agent < s.fx.count else { return }; let f = s.fx[e.agent]; f.fC = 1; f.kind = "c"; f.lastProg = 1; if !e.ok { f.bad = 1 } }
        PL.bus.on(.xhair) { [weak self] e in self?.xh = (e.source != "agents") ? e.age : nil }
    }

    private func rowAt(_ x: Double, _ y: Double) -> Int {
        for hb in hit where x >= hb.x - 2 && x < hb.x + hb.w + 2 && y >= hb.y && y < hb.y + hb.h { return hb.i }
        return -1
    }
    private func setHover(_ i: Int) {
        hovRow = i
        let p = i >= 0 ? agentPaper(i) : -1
        if p != hovEmit { hovEmit = p; PL.bus.emit(Ev(.hover, paper: p, source: "agents")) }
    }

    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move:
            setHover(rowAt(e.x, e.y))
            if api.expanded, let g = gGeo, e.x >= g.gx0 && e.x <= g.gx1 && e.y >= g.gTop - 4 && e.y <= g.gBot + 4 {
                xhOwn = ((g.gx1 - e.x) / (g.gx1 - g.gx0)) * GANTT_S; emitXhair(xhOwn)
            } else if xhOwn != nil { xhOwn = nil; emitXhair(nil) }
        case .leave:
            setHover(-1)
            if xhOwn != nil { xhOwn = nil; emitXhair(nil) }
        case .click:
            let i = rowAt(e.x, e.y)
            if i < 0 { return }
            var p = agentPaper(i)
            if p < 0 { return }
            if p == selPaper() { p = -1 }
            PL.bus.emit(Ev(.select, paper: p, source: "agents"))
            api.invalidate()
        default: break
        }
    }

    func expand(_ on: Bool, _ api: PanelAPI) { if !on { gGeo = nil }; api.invalidate() }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        poll(dt)
        ctx = cv.ctx
        let w = cv.w, h = cv.h
        ctx.clearRect(0, 0, w, h)
        ctx.textBaseline = .middle
        if api.expanded { drawExpanded(w, h) } else { drawDeck(w, h) }
        let st = PL.sim.stats
        let busy = st.busy, fl = st.dispatching
        if busy != metaB || fl != metaF || w != metaW || api.expanded != metaEx {
            metaB = busy; metaF = fl; metaW = w; metaEx = api.expanded
            api.metaForms = ["\(busy) BUSY · \(fl) IN FLIGHT", "\(busy)/\(A.count) BUSY", "\(busy)/\(A.count)"]
        }
    }
}
