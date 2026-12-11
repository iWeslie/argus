// =====================================================================
// ARGUS (iPad) — panel 'feed' · INVESTIGATION FEED   (port of js/panels/feed.js)
// A live log of what the agents are doing. Each 'log' event from the sim
// becomes a row: seq (faint) · verb (role-tinted) · text. The newest row is
// bold white and types itself in behind a short scramble head; older rows
// step down through the grey ramp; new rows push the list up with a damped
// slide while the outgoing top row dissolves into glyphs.
// Verbs are tinted with the agents' role colours (DATA.ROLE_COLOR) at
// weight 400; only the newest row is bold.
// Hover a row -> 'hover' {paper} (transient); click -> 'select' {paper}
// (click the selected paper's row again to clear). The selected paper
// (PL.stage.selected, persists until cleared) puts the feed in focus mode:
// its rows keep full tone + a pink gutter tick, every other row steps back.
// Expanded: timestamps, agent + paper + stage columns, rate histogram,
// verb mix, and a detail line for the hovered / newest paper. Portrait
// (phone / tall overlay): stacked header, mm:ss timestamps, no agent /
// stage / title columns.
// =====================================================================
import Foundation

private let GLY: [Character] = Array("01<>/\\=+*#%_:;[]{}|~^-")
/* verb tint = the role colour the agents panel uses for that role (UI in the grey fg2, never the
   model lavender); integer channels as the web build's rgbOf(hex) */
private struct RGB { var r: Int, g: Int, b: Int }
private func rgbOf(_ c: Color) -> RGB { RGB(r: iround(Double(c.r) * 255), g: iround(Double(c.g) * 255), b: iround(Double(c.b) * 255)) }
private let VERB_NAMES = ["build", "check", "read", "ui"]            // = VERB_ORDER; index = verb id
private let VERB: [RGB] = [
    rgbOf(DATA.ROLE_COLOR["build"] ?? Color(hex: "#e6c3c8")),
    rgbOf(DATA.ROLE_COLOR["review"] ?? Color(hex: "#e9a5b0")),
    rgbOf(DATA.ROLE_COLOR["read"] ?? Color(hex: "#b9d4c5")),
    rgbOf(PL.C.fg2),
]
private let VERB_DEF = rgbOf(PL.C.dim)
private let VERB_A = 0.75      // verb tint alpha (older rows dim further with the age ramp)
private let FOCUS_DIM = 0.38   // alpha of rows that are not the selected paper's (focus mode)
private let CPS = 68.0         // typing speed of the newest row (chars / s)
private let MAXL = 140         // rows kept locally
private let VERB_ROLE: [String: String] = ["read": "read", "build": "build", "check": "review", "ui": "UI"]

/* colours: rgba(r,g,b,a) with a quantised to 1/255 (the web cached one string per step) */
@inline(__always) private func rgbaI(_ r: Int, _ g: Int, _ b: Int, _ a: Double) -> Color {
    let q = a <= 0 ? 0 : a >= 1 ? 255 : iround(a * 255)
    return Color(Float(r) / 255, Float(g) / 255, Float(b) / 255, Float(q) / 255)
}
@inline(__always) private func rgba(_ c: RGB, _ a: Double) -> Color { rgbaI(c.r, c.g, c.b, a) }
/// verb tint scaled by vf (same integer channels as the web build, no per-row array)
@inline(__always) private func rgbaS(_ c: RGB, _ vf: Double, _ a: Double) -> Color { rgbaI(Int(Double(c.r) * vf), Int(Double(c.g) * vf), Int(Double(c.b) * vf), a) }
@inline(__always) private func grey(_ v: Double, _ a: Double = 1) -> Color { let c = iround(clamp(v) * 255); return rgbaI(c, c, c, a) }
@inline(__always) private func imul(_ a: UInt32, _ b: UInt32) -> UInt32 { a &* b }
private func hash(_ i: Int, _ s: Int) -> Double {
    let iu = UInt32(truncatingIfNeeded: i), su = UInt32(truncatingIfNeeded: s)
    var h = imul(iu ^ imul(su, 0x27d4eb2d), 0x85ebca6b)
    h ^= h >> 13; h = imul(h, 0xc2b2ae35); h ^= h >> 16
    return Double(h) / 4294967296
}
/// PL.pulseV('paper:<i>'): the shared envelope, 0 once it has decayed (the web build drops the key there)
@inline(__always) private func pulseV(_ i: Int) -> Double { let v = PL.pulseVPaper(i); return v < 0.004 ? 0 : v }
@inline(__always) private func glyph(_ k: Int) -> Character { GLY[Int((Double.random(in: 0..<1) * Double(GLY.count) + Double(k)).rounded(.down)) % GLY.count] }
/* line timestamps are on the one session clock (PL.uptime, the header UPTIME); wall-clock time
   of day appears only in the header */
private func upAt(_ simT: Double) -> Double { PL.uptimeAt(simT) }
private func clock(_ up: Double) -> String { "\(PL.hhmmss(up)).\(Int(((up.truncatingRemainder(dividingBy: 1)) * 10).rounded(.down)))" }
private func clockShort(_ up: Double) -> String { PL.mmss(up.truncatingRemainder(dividingBy: 3600)) }
private func expo(_ v: Double) -> String {
    if !(v > 0) { return "—" }
    let e = Int(log10(v).rounded(.down))
    return PL.toFixed(v / pow(10, Double(e)), 1) + "e" + String(e)
}

private final class FLine {
    let seq: String, verb: String, text: String, paper: Int, t: Double
    let born: Double, up: Double
    var agent = -1
    var demoted = -1e9
    let seqN: Int                    // Number(seq) || 0
    let vi: Int                      // verb id (VERB_NAMES), -1 = default tint
    let chars: [Character]
    // truncated text cached on the line (it was rebuilt for every row every frame)
    var tr = "", trChars: [Character] = [], trMax = -1
    var ag: Int? = nil               // roleAgent() cache
    // strings the web rebuilt per row per frame, cached (the inputs never change)
    var clockS: String? = nil, clockShortS: String? = nil
    var agS: String? = nil, agSFor = -2
    var ttS = "", ttMax = -1
    init(_ src: FeedLine, _ born: Double) {
        seq = src.seq; verb = src.verb; text = src.text; paper = src.paper; t = src.t
        self.born = born; up = upAt(src.t)
        seqN = Int(src.seq) ?? 0
        vi = VERB_NAMES.firstIndex(of: src.verb) ?? -1
        chars = Array(src.text)
    }
}

private struct FeedLayout {
    var ex = false, w = 1.0, h = 1.0, portrait = false
    var lh = 10.0, fs = 9.0, hdr = 0.0, colHdr = 0.0, detail = 0.0, top0 = 0.0, bottom = 1.0
    var n = 1, top = 0.0, cw = 6.0, chars = 1
    var shortCols = false
    // columns (nil = column absent)
    var cTime: Double? = nil, cSeq = 0.0, cVerb = 0.0, cAgent: Double? = nil, cPaper: Double? = nil, cStage: Double? = nil, cText = 0.0, cTitle: Double? = nil
    var textMax = 6, titleMax = 0, showPid = false
}

private struct RowText { var body: String; var head: String; var typed: Int; var full: Bool }

final class FeedPanel: Panel {
    // polled every display frame; redrawn every frame while the list slides (a new line arrived),
    // every other frame otherwise (typing, flashes) — and not at all when nothing changed
    var fps: Double { 60 }
    private var api: PanelAPI!
    private var cv: Canvas!
    private var ctx: Ctx!
    private var L: FeedLayout? = nil
    private var lines: [FLine] = []
    private var offset = 0.0, lastReal = 0.0
    private var hoverIdx = -1, hoverPaper = -1, mouseY = -1.0, mouseIn = false
    private var sel = -1, extHover = -1
    private var times: [Double] = []
    private var dispatch: (agent: Int, paper: Int, t: Double)? = nil
    private var held: [(src: FeedLine, agent: Int)] = []
    private var holdT = 0.0
    private var needs = true, metaAcc = 1.5
    // pooled (idx, y) of the rows drawn last frame
    private var rowIdx: [Int] = [], rowYs: [Double] = [], nRows = 0
    private var pulsing = false, flip = false, wasSliding = false
    private var bins = [Double](repeating: 0, count: 45)

    // ------------------------------------------------------------ layout
    private func layout() {
        let w = cv.w, h = cv.h, ex = api.expanded
        let portrait = ex && (w < 560 || w / h < 0.8)
        var L = FeedLayout()
        L.ex = ex; L.w = w; L.h = h; L.portrait = portrait
        if ex {
            L.lh = clamp(h / 38, 15, 19)
            L.fs = clamp(L.lh * 0.66, 10, 12)
            L.hdr = portrait ? 160 : 74; L.colHdr = 22; L.detail = portrait ? 50 : 34
            L.top0 = L.hdr + L.colHdr; L.bottom = h - L.detail
        } else {
            L.lh = clamp(h / 12.4, 8.6, 12.5)
            // never let the font get so big that the action text loses its tail on narrow panels
            L.fs = min(clamp(L.lh * 0.87, 7.4, 10), max(7, w / 45 / 0.6))
            L.lh = min(L.lh, max(8.6, L.fs * 1.5))
            L.top0 = 0; L.bottom = h
        }
        L.n = max(1, Int(((L.bottom - L.top0) / L.lh).rounded(.down)))
        L.top = L.bottom - Double(L.n) * L.lh
        ctx.font = PL.font(L.fs, 400)
        L.cw = ctx.textWidth("0000000000", PL.font(L.fs, 400)) / 10
        L.chars = Int((w / L.cw).rounded(.down))
        let cw = L.cw
        // the full column set needs ~78 chars (time … action); narrower overlays (phone) use mm:ss and
        // drop agent / stage / title. Tall-but-wide overlays (tablet) keep the full rows under the stacked header.
        L.shortCols = ex && L.chars < 78
        if L.shortCols {
            // phone: mm:ss time, seq, verb, paper, action (agent / stage / title dropped)
            L.cTime = 0; L.cSeq = 6.5 * cw; L.cVerb = 10.5 * cw; L.cPaper = 16.5 * cw; L.cText = 22 * cw
            L.textMax = max(8, L.chars - 23)
            L.titleMax = 0
        } else if ex {
            L.cTime = 0; L.cSeq = 13 * cw; L.cVerb = 18 * cw; L.cAgent = 25 * cw; L.cPaper = 30 * cw; L.cStage = 35 * cw; L.cText = 45 * cw; L.cTitle = 77 * cw
            L.textMax = 31
            L.titleMax = max(0, L.chars - 77)
        } else {
            let tight = w / cw < 52
            if tight { L.cSeq = 0; L.cVerb = 4.3 * cw; L.cText = 10.8 * cw } else { L.cSeq = 0; L.cVerb = 5.5 * cw; L.cText = 12.5 * cw }
            L.showPid = L.chars >= 47
            L.textMax = max(6, Int(((w - L.cText) / cw).rounded(.down)) - (L.showPid ? 5 : 0))
        }
        self.L = L
    }

    // ------------------------------------------------------------ data
    private func roleAgent(_ ln: FLine) -> Int {
        if let a = ln.ag { return a }
        let ags = PL.sim.agents
        var ag = -1
        if let role = VERB_ROLE[ln.verb] {
            // the agent of that role working this paper if there is one, else a stable pick from the group
            var group: [Int] = []
            for a in ags where a.role == role { group.append(a.i) }
            if let on = ags.first(where: { $0.role == role && $0.paper == ln.paper }) { ag = on.i }
            else if !group.isEmpty { ag = group[ln.seqN % group.count] }
        }
        ln.ag = ag
        return ag
    }
    /* While the pointer rests on a row the list holds still (log-viewer scroll lock) so the row
       under the cursor stays put; lines that arrive meanwhile are queued and slide in on release. */
    private func onLog(_ src: FeedLine) {
        // trimmed here, not only in frame(): a hidden panel (cinema, below the fold) gets no frames
        let t = PL.time.t
        times.append(t)
        while let f = times.first, f < t - 120 { times.removeFirst() }
        var agent = -1
        if let d = dispatch, d.paper == src.paper, abs(d.t - PL.sim.t) < 1e-6 { agent = d.agent }
        if mouseIn && hoverIdx >= 0 && api.visible && held.count < 40 {
            held.append((src, agent))
            if holdT == 0 { holdT = PL.time.real }
            metaAcc = 1; needs = true
            return
        }
        pushLine(src, agent)
    }
    private func pushLine(_ src: FeedLine, _ agent: Int) {
        let now = PL.time.real
        if let prev = lines.last { prev.demoted = now }
        let ln = FLine(src, now)
        ln.agent = agent
        lines.append(ln)
        if lines.count > MAXL {
            let cut = lines.count - MAXL
            lines.removeFirst(cut)
            if hoverIdx >= 0 { hoverIdx = max(-1, hoverIdx - cut) }   // keep pointing at the same line
        }
        // the list only slides once it is full (an under-full list grows downward, see draw())
        if L == nil || lines.count > L!.n { offset = min(offset + 1, 4) }
        needs = true
    }
    private func release() {
        let h = held
        held.removeAll(keepingCapacity: true); holdT = 0; metaAcc = 1
        for it in h { pushLine(it.src, it.agent) }
    }

    private func rate() -> Double {
        let t = PL.time.t, win = 10.0
        var n = 0
        var i = times.count - 1
        while i >= 0 && times[i] > t - win { n += 1; i -= 1 }
        while let f = times.first, f < t - 120 { times.removeFirst() }
        return Double(n) / win
    }

    // ------------------------------------------------------------ drawing helpers
    private func rowText(_ ln: FLine, _ k: Int, _ now: Double, _ maxChars: Int, _ exiting: Double) -> RowText {
        var txt = ln.text
        var chars = ln.chars
        if chars.count > maxChars {
            if ln.trMax != maxChars {
                ln.trMax = maxChars
                ln.trChars = Array(ln.chars[0..<min(ln.chars.count, max(1, maxChars - 1))]); ln.trChars.append("…")
                ln.tr = String(ln.trChars)
            }
            txt = ln.tr; chars = ln.trChars
        }
        let len = chars.count
        var typed = len
        var head = ""
        if k == 0 {
            let el = now - ln.born - 0.05
            typed = Int(clamp((el * CPS).rounded(.down), 0, Double(len)))
            if typed < len {
                let nh = min(3, len - typed)
                for i in 0..<nh { head.append(chars[typed + i] == " " ? " " : glyph(i)) }
            }
        }
        var body = typed >= len ? txt : String(chars[0..<typed])
        if exiting > 0 {
            let seed = ln.seqN * 31 + Int((now * 20).rounded(.towardZero))
            let hs = ln.seqN != 0 ? ln.seqN : 7
            var s = ""
            var i = 0
            for c in body {
                s.append(c != " " && hash(i, hs) < exiting * 0.9 ? GLY[Int(hash(i, seed) * Double(GLY.count))] : c)
                i += 1
            }
            body = s
        }
        return RowText(body: body, head: head, typed: typed, full: typed >= len)
    }

    private func draw() {
        guard let L = L else { return }
        let now = PL.time.real
        let w = L.w, h = L.h, lh = L.lh, cw = L.cw, fs = L.fs
        let sim = PL.sim!
        let focusOn = sel >= 0
        ctx.clearRect(0, 0, w, h)
        ctx.textBaseline = .alphabetic
        ctx.textAlign = .left
        let base = lh * 0.72

        if L.ex { drawHeader(L) }

        ctx.save()
        ctx.beginPath(); ctx.rect(0, L.top - 1, w, L.bottom - L.top + 1); ctx.clip()

        let n = lines.count
        let fontN = PL.font(fs, 400), fontB = PL.font(fs, 700)
        let rowsDrawn = L.n + 2
        var nRow = 0
        // fewer lines than rows (a tall overlay early in the session): terminal-style, the list fills
        // from the top and new rows appear under the last one; the slide only runs once it scrolls
        let under = max(0, L.n - n)
        let off = n <= L.n ? 0 : offset
        var k = 0
        while k < rowsDrawn && k < n {
            defer { k += 1 }
            let idx = n - 1 - k
            let ln = lines[idx]
            let y = L.bottom - Double(k + 1 + under) * lh + off * lh
            if y + lh < L.top - 0.5 { break }
            if y > L.bottom { continue }
            if nRow < rowIdx.count { rowIdx[nRow] = idx; rowYs[nRow] = y } else { rowIdx.append(idx); rowYs.append(y) }
            nRow += 1
            // fade + dissolve as the row leaves through the top edge
            let exiting = y < L.top ? clamp((L.top - y) / lh) : 0
            let isSel = sel >= 0 && ln.paper == sel
            let isHover = idx == hoverIdx || (extHover >= 0 && ln.paper == extHover)
            // focus mode: with a paper selected, its rows keep their tone and the rest step back
            let alpha = (1 - exiting) * (focusOn && !isSel && !isHover ? (k == 0 ? 0.6 : FOCUS_DIM) : 1)
            // age ramp: newest bold white, then a slow step down the greys
            let age = k == 0 ? 0 : Double(k - 1) / Double(max(1, L.n - 2))
            let demote = exp(-(now - ln.demoted) / 0.22)
            var tv = k == 0 ? 0.96 : lerp(0.72, 0.38, age)
            if k == 1 { tv = lerp(tv, 0.96, demote) }
            let vf = k == 0 ? 1 : lerp(0.92, 0.5, age)
            let va = (k == 0 ? 1 : VERB_A) * alpha
            // shared event pulse (paper:<i>: dispatch / land / outcome of this paper) — the paper's rows
            // answer in the same instant as the stage fiber, the agent row and the bus lane
            let pv = ln.paper >= 0 ? pulseV(ln.paper) : 0

            // row bands: hover, selection, arrival flash
            let flash = k == 0 ? exp(-(now - ln.born) / 0.9) : 0
            if isHover || isSel || flash > 0.02 {
                let a = isHover ? 0.06 : isSel ? 0.035 : 0.05 * flash
                ctx.fillStyle = isSel && !isHover ? rgbaI(233, 165, 176, a) : rgbaI(255, 255, 255, a)
                ctx.fillRect(0, y + 0.5, w, lh - 1)
            }
            if isSel { ctx.fillStyle = PL.rgba(PL.C.pink, 0.85 * alpha); ctx.fillRect(0, y + 1.5, 2, lh - 3) }

            let yb = y + base
            let v = ln.vi >= 0 ? VERB[ln.vi] : VERB_DEF
            if L.ex {
                ctx.font = fontN
                ctx.fillStyle = grey(k == 0 ? 0.6 : 0.34, alpha)
                let ck: String
                if L.shortCols { if ln.clockShortS == nil { ln.clockShortS = clockShort(ln.up) }; ck = ln.clockShortS! }
                else { if ln.clockS == nil { ln.clockS = clock(ln.up) }; ck = ln.clockS! }
                ctx.fillText(ck, (L.cTime ?? 0) + (isSel ? 4 : 0), yb)
                ctx.fillStyle = grey(k == 0 ? 0.55 : 0.3, alpha)
                ctx.fillText(ln.seq, L.cSeq, yb)
                ctx.font = k == 0 ? fontB : fontN
                ctx.fillStyle = rgbaS(v, vf, va)
                ctx.fillText(ln.verb, L.cVerb, yb)
                ctx.font = fontN
                // dispatch lines carry their agent; ambient sub-steps are attributed to the role's agent group
                if let cA = L.cAgent {
                    let ag = ln.agent >= 0 ? ln.agent : roleAgent(ln)
                    if ln.agSFor != ag { ln.agSFor = ag; ln.agS = ag >= 0 ? "A" + PL.pad(ag + 1) : " ··" }
                    ctx.fillStyle = grey(ln.agent >= 0 ? 0.62 : 0.32, alpha)
                    ctx.fillText(ln.agS!, cA, yb)
                }
                let p: Paper? = ln.paper >= 0 ? sim.papers[ln.paper] : nil
                ctx.fillStyle = isSel ? PL.rgba(PL.C.pink, alpha) : grey(lerp(0.55, 0.96, pv), max(alpha, pv * (1 - exiting)))
                ctx.fillText(p?.id ?? "—", L.cPaper ?? 0, yb)
                if let p = p, let cS = L.cStage {
                    let st = p.status
                    let rev = p.result == "review"
                    ctx.fillStyle = st == "done" ? (rev ? PL.rgba(PL.C.pink, 0.8 * alpha) : PL.rgba(PL.C.green, 0.7 * alpha)) : grey(0.42, alpha)
                    ctx.fillText(st == "done" ? (rev ? "review" : "match") : st, cS, yb)
                }
                let r = rowText(ln, k, now, L.textMax, exiting)
                ctx.font = k == 0 ? fontB : fontN
                ctx.fillStyle = grey(tv, alpha)
                ctx.fillText(r.body, L.cText, yb)
                if !r.head.isEmpty { ctx.font = fontN; ctx.fillStyle = grey(0.4, alpha); ctx.fillText(r.head, L.cText + Double(r.typed) * cw, yb) }
                if let p = p, L.titleMax > 8, let cT = L.cTitle {
                    ctx.font = fontN
                    ctx.fillStyle = grey(isHover ? 0.5 : 0.24, alpha)
                    if ln.ttMax != L.titleMax {
                        ln.ttMax = L.titleMax
                        ln.ttS = p.title.count > L.titleMax ? p.title.slice(0, L.titleMax - 1) + "…" : p.title
                    }
                    ctx.fillText(ln.ttS, cT, yb)
                }
            } else {
                ctx.font = fontN
                // the paper id carries the pulse; without a paper column the sequence number does
                let spv = L.showPid ? 0 : pv
                ctx.fillStyle = isSel ? PL.rgba(PL.C.pink, 0.9 * alpha) : grey(lerp(k == 0 ? 0.5 : 0.3, 0.92, spv), max(alpha, spv * (1 - exiting)))
                ctx.fillText(ln.seq, L.cSeq + (isSel ? 3 : 0), yb)
                ctx.font = k == 0 ? fontB : fontN
                ctx.fillStyle = rgbaS(v, vf, va)
                ctx.fillText(ln.verb, L.cVerb, yb)
                let r = rowText(ln, k, now, L.textMax, exiting)
                ctx.font = k == 0 ? fontB : fontN
                ctx.fillStyle = grey(isHover ? max(tv, 0.9) : tv, alpha)
                ctx.fillText(r.body, L.cText, yb)
                if !r.head.isEmpty { ctx.font = fontN; ctx.fillStyle = grey(0.42, alpha); ctx.fillText(r.head, L.cText + Double(r.typed) * cw, yb) }
                if L.showPid && ln.paper >= 0 && (r.full || k > 0) {
                    ctx.font = fontN
                    ctx.textAlign = .right
                    ctx.fillStyle = isSel ? PL.rgba(PL.C.pink, alpha) : grey(lerp(isHover ? 0.6 : k == 0 ? 0.42 : 0.22, 0.92, pv), max(alpha, pv * (1 - exiting)))
                    ctx.fillText(sim.papers[ln.paper].id, w, yb)
                    ctx.textAlign = .left
                }
            }
        }
        ctx.restore()
        nRows = nRow

        if L.ex { drawDetail(L) }
    }

    /* expanded: rate histogram, verb mix, totals, column labels.
       landscape: histogram | verb mix | totals in one band; portrait: the three stacked */
    private func counts() -> Int { PL.sim.stats.busy }
    private func drawHeader(_ L: FeedLayout) {
        let w = L.w
        let P = L.portrait
        let t = PL.time.t
        let lab = PL.font(8, 500)
        let lsLab = 0.8   // '0.1em' of the 8 px label font
        // geometry
        let bw: Double = P ? max(3, min(6, (w / 45).rounded(.down))) : 6, bh = 40.0, y0 = 58.0
        let mixX: Double = P ? 0 : 340, mixLabY: Double = P ? 80 : 10, mixBarY: Double = P ? 88 : 22, mixLegY: Double = P ? 112 : 48
        let totLabY: Double = P ? 132 : 10, totValY: Double = P ? 154 : 40
        ctx.font = lab; ctx.letterSpacing = lsLab
        ctx.fillStyle = grey(0.42)
        // window adapts to how much history exists (30 / 60 / 90 s), 45 bins
        let first = times.first ?? t
        let span = clamp(((t - first) / 30).rounded(.up) * 30, 30, 90), bs = span / 45
        ctx.fillText("LINES / \(PL.toFixed(bs, bs < 1 ? 2 : 0)) S · LAST \(Int(span)) S", 0, 10)
        ctx.fillText("VERB MIX · WINDOW", mixX, mixLabY)
        ctx.letterSpacing = 0
        for i in 0..<45 { bins[i] = 0 }
        for tt in times { let b = Int(((t - tt) / bs).rounded(.down)); if b >= 0 && b < 45 { bins[44 - b] += 1 } }
        var mx = 2.0; for b in bins { mx = max(mx, b) }
        for i in 0..<45 {
            let hgt = max(1, (bins[i] / mx) * bh)
            ctx.fillStyle = i == 44 ? grey(0.92) : grey(lerp(0.22, 0.6, Double(i) / 44))
            ctx.fillRect(Double(i) * bw, y0 - hgt, bw - (bw > 4 ? 2 : 1), hgt)
        }
        ctx.fillStyle = grey(0.18); ctx.fillRect(0, y0 + 2, 45 * bw - 2, 1)
        ctx.font = PL.font(8, 400); ctx.fillStyle = grey(0.3)
        ctx.fillText("-\(Int(span))s", 0, y0 + 12); ctx.textAlign = .right; ctx.fillText("now", 45 * bw - 2, y0 + 12); ctx.textAlign = .left

        // verb mix stacked bar (role colours, as in the rows)
        var cnt = [0, 0, 0, 0]; var tot = 0
        for ln in lines { if ln.vi >= 0 { cnt[ln.vi] += 1 }; tot += 1 }
        var x = mixX
        let bwid = P ? w : min(300, w - 340 - 260)
        if bwid > 60 {
            for vb in 0..<4 {
                let c = cnt[vb]; if c == 0 { continue }
                let ww = (Double(c) / Double(tot)) * bwid
                ctx.fillStyle = rgba(VERB[vb], 0.75)
                ctx.fillRect(x, mixBarY, max(1, ww - 2), 8)
                x += ww
            }
            ctx.font = PL.font(9, 400)
            var lx = mixX
            for vb in 0..<4 {
                let c = cnt[vb]
                ctx.fillStyle = rgba(VERB[vb], 0.85)
                let s = "\(VERB_NAMES[vb]) \(iround((Double(c) / Double(max(1, tot))) * 100))%"
                ctx.fillText(s, lx, mixLegY)
                lx += ctx.measureText(s).width + 16
            }
        }
        // totals: right aligned in one row (landscape) or four equal columns (portrait)
        let sim = PL.sim!
        let last = times.isEmpty ? 0 : t - times[times.count - 1]
        let rt = rate()
        let kv: [(String, String)] = [("TOTAL", String(sim.seq)), ("RATE", PL.toFixed(rt, 2) + " lines/s"), ("BUSY", "\(counts())/12"), ("LAST", PL.toFixed(last, 1) + " s")]
        if P {
            let cwid = w / 4
            for i in 0..<kv.count {
                let xx = Double(i) * cwid
                ctx.font = lab; ctx.letterSpacing = lsLab; ctx.fillStyle = grey(0.42)
                ctx.fillText(kv[i].0, xx, totLabY); ctx.letterSpacing = 0
                ctx.font = PL.font(13, 500); ctx.fillStyle = grey(0.9)
                var v = kv[i].1
                if i == 1 { v = PL.toFixed(rate(), 2) }   // unit in the label row would not fit: number only
                ctx.fillText(v, xx, totValY)
            }
            ctx.font = PL.font(8, 400); ctx.fillStyle = grey(0.3)
            ctx.fillText("lines/s", w / 4 + ctx.measureText("RATE  ").width + 6, totLabY)
        } else {
            var rx = w
            ctx.textAlign = .right
            for i in stride(from: kv.count - 1, through: 0, by: -1) {
                ctx.font = PL.font(15, 500); ctx.fillStyle = grey(0.9)
                ctx.fillText(kv[i].1, rx, 40)
                ctx.font = lab; ctx.letterSpacing = lsLab; ctx.fillStyle = grey(0.42)
                ctx.fillText(kv[i].0, rx, 10)
                ctx.letterSpacing = 0
                rx -= i == 1 ? 128 : 92
            }
            ctx.textAlign = .left
        }
        // column labels
        let y = L.hdr + 14
        ctx.font = lab; ctx.letterSpacing = lsLab; ctx.fillStyle = grey(0.38)
        let cols: [(String, Double?)] = [("UPTIME", L.cTime), ("SEQ", L.cSeq), ("VERB", L.cVerb), ("AGENT", L.cAgent), ("PAPER", L.cPaper), ("STAGE", L.cStage), ("ACTION", L.cText), ("SOURCE TITLE", L.cTitle)]
        for (s, xx) in cols { if let xx = xx, xx < w - 20 { ctx.fillText(s, xx, y) } }
        ctx.letterSpacing = 0
        // interaction hint / hold / focus state, right aligned on the column-label line
        let fp: Paper? = sel >= 0 ? PL.sim.papers[sel] : nil
        let hint = !held.isEmpty ? "HOLDING \(held.count) NEW · MOVE OFF TO RELEASE" : fp != nil ? "FOCUS \(fp!.id) · CLICK ITS ROW OR ESC TO CLEAR" : "HOVER TO TRACE · CLICK TO SELECT"
        ctx.font = PL.font(8, 400); ctx.letterSpacing = 0.64; ctx.textAlign = .right
        ctx.fillStyle = !held.isEmpty || fp != nil ? PL.rgba(PL.C.pink, 0.75) : grey(0.26)
        let hintX0 = (L.cTitle ?? (L.cText + ctx.measureText("ACTION").width)) + 40
        if hintX0 + ctx.measureText(hint).width < w { ctx.fillText(hint, w, y) }
        ctx.textAlign = .left; ctx.letterSpacing = 0
        ctx.fillStyle = grey(0.16); ctx.fillRect(0, L.hdr + 19, w, 1)
    }

    private func drawDetail(_ L: FeedLayout) {
        let y = L.h - L.detail
        ctx.fillStyle = grey(0.16); ctx.fillRect(0, y + 6, L.w, 1)
        let lp: Int
        if hoverIdx >= 0 && hoverIdx < lines.count { lp = lines[hoverIdx].paper }
        else if sel >= 0 { lp = sel }
        else if let l = lines.last { lp = l.paper }
        else { return }
        if lp < 0 { return }
        let p = PL.sim.papers[lp]
        let m = PL.sim.methods[p.method]
        ctx.font = PL.font(10, 700); ctx.fillStyle = sel == p.i ? PL.C.pink : grey(0.95)
        ctx.fillText(p.id, 0, y + 24)
        ctx.font = PL.font(10, 400)
        let x0 = ctx.measureText(p.id + "  ").width
        var x = x0, yy = y + 24
        let parts: [(String, Double)] = [(p.title, 0.78), ("\(p.venue) \(p.year)", 0.5), ("arXiv:\(p.arxiv)", 0.5), ("\(p.pages) pp · \(p.eqs) eqs · \(p.figs) figs", 0.42),
                                         ("\(m.id) \(m.name)", 0.55), ("scene \(PL.pad(p.scene + 1))/28", 0.42), ("residual \(expo(p.residual))", p.result == "review" ? -1 : 0.5), ("v\(p.version)", 0.4)]
        let sep = "  ·  ", sepW = ctx.measureText(sep).width
        var line = 0
        for k in 0..<parts.count {
            var s = parts[k].0
            let a = parts[k].1
            var sw = ctx.measureText(s).width
            let lead = x > x0 ? sepW : 0   // separator before every part except a line's first
            if x + lead + sw > L.w {
                // portrait wraps once onto a second line; a part that still does not fit at the start of
                // a line (the title) is fitted with an ellipsis, anything later is dropped
                if L.portrait && line == 0 && x > x0 { line = 1; x = x0; yy += 16 }
                if x + (x > x0 ? sepW : 0) + sw > L.w {
                    if k != 0 && x > x0 { break }
                    while s.count > 4 && ctx.measureText(s + "…").width > L.w - x { s.removeLast() }
                    s += "…"; sw = ctx.measureText(s).width
                }
            }
            if x > x0 { ctx.fillStyle = grey(0.25); ctx.fillText(sep, x, yy); x += sepW }
            ctx.fillStyle = a < 0 ? PL.C.pink : grey(a)
            ctx.fillText(s, x, yy)
            x += sw
        }
    }

    // ------------------------------------------------------------ pointer
    private func hitTest() -> Int {
        guard mouseIn, let L = L else { return -1 }
        let y = mouseY
        if y < L.top || y > L.bottom { return -1 }
        for r in 0..<nRows where y >= rowYs[r] && y < rowYs[r] + L.lh { return rowIdx[r] }
        return -1
    }
    /* hovering a row traces that paper everywhere ('hover', transient); a click selects it
       ('select', persists until cleared: Esc, empty stage click, or clicking its row again) */
    private func updateHover() {
        let idx = hitTest()
        if idx == hoverIdx { return }
        hoverIdx = idx
        let paper = idx >= 0 && idx < lines.count ? lines[idx].paper : -1
        if paper != hoverPaper {
            hoverPaper = paper
            PL.bus.emit(Ev(.hover, paper: paper, source: "feed"))
        }
        needs = true
    }
    private func onClick() {
        let idx = hitTest()
        let paper = idx >= 0 && idx < lines.count ? lines[idx].paper : -1
        if paper < 0 { return }
        PL.bus.emit(Ev(.select, paper: paper == selPaper() ? -1 : paper, source: "feed"))
        needs = true
    }
    /* selection (contract): PL.stage.selected is the single source of truth (bus fallback in PL.selected) */
    private func selPaper() -> Int { PL.selected() }
    private func hovPaper() -> Int { PL.hovered() }

    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move: mouseY = e.y; mouseIn = true; updateHover()
        case .leave: mouseIn = false; updateHover()
        case .click: mouseY = e.y; mouseIn = true; onClick()
        default: return
        }
        api.invalidate()   // a paused session only polls the panel twice a second
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        self.api = api
        cv = api.canvas()
        ctx = cv.ctx
        // history from warm-up: stamped on the session clock at their sim times (before boot)
        let hist = PL.sim.feed.suffix(MAXL)
        let tEnd = hist.last?.t ?? 0
        for src in hist {
            let ln = FLine(src, -1e9)
            ln.demoted = -1e9
            lines.append(ln)
            times.append(PL.time.t - (tEnd - src.t) - 0.4)
        }
        PL.bus.on(.dispatch) { [weak self] d in self?.dispatch = (d.agent, d.paper, PL.sim.t) }
        PL.bus.on(.log) { [weak self] e in if let l = e.line { self?.onLog(l) } }
        PL.bus.on(.select) { [weak self] _ in self?.needs = true }
        lastReal = PL.time.real
    }
    func expand(_ on: Bool, _ api: PanelAPI) { cv.dirty = true; needs = true; api.invalidate() }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        ctx = cv.ctx
        let now = PL.time.real
        let rdt = min(0.1, max(0, now - lastReal))
        lastReal = now
        var relaid = false
        if cv.dirty { cv.dirty = false; layout(); needs = true; relaid = true }
        if L == nil { layout(); relaid = true }
        // meta: live line rate
        metaAcc += rdt
        if metaAcc > 0.5 {
            metaAcc = 0
            let r = PL.toFixed(rate(), 1)
            let fp = sel >= 0 && sel < PL.sim.papers.count ? PL.sim.papers[sel].id : ""
            api.metaForms = !held.isEmpty ? ["hold · +\(held.count)", "+\(held.count)"]
                : !fp.isEmpty ? ["focus \(fp) · \(r) lines/s", "focus \(fp)", fp] : ["\(r) lines/s", "\(r)/s"]
            if L!.ex { needs = true }
        }
        let newest = lines.last
        let typing = newest != nil && now - newest!.born < Double(newest!.chars.count) / CPS + 0.3
        let flashing = newest != nil && now - newest!.born < 3
        let demoting = lines.count > 1 && now - lines[lines.count - 2].demoted < 1.2
        if offset > 0.0005 { offset = damp(offset, 0, 11, rdt); if offset < 0.0005 { offset = 0 }; needs = true }
        if offset > 0 || typing || flashing || demoting { needs = true }
        if mouseIn { updateHover() }
        // never hold for long: the feed is a live instrument
        if !held.isEmpty && (!mouseIn || hoverIdx < 0 || now - holdT > 6) { release() }
        // selection (focus mode) + hover from anywhere (stage segment, other panels) light this paper's rows
        let sp = selPaper()
        if sp != sel { sel = sp; needs = true; metaAcc = 1 }
        let hp = hoverPaper >= 0 ? -1 : hovPaper()
        if hp != extHover { extHover = hp; needs = true }
        // a visible row's paper is pulsing: redraw until the envelope has decayed (+ one clean frame)
        var pulsingNow = false
        for r in 0..<nRows {
            let i = rowIdx[r]
            if i < lines.count, lines[i].paper >= 0, pulseV(lines[i].paper) > 0 { pulsingNow = true; break }
        }
        if pulsingNow || pulsing { needs = true }
        pulsing = pulsingNow
        if !needs { return }
        flip.toggle()
        let sliding = offset * L!.lh > 0.2   // visibly moving (> 0.2 px)
        if !sliding && !wasSliding && !relaid && flip { return }   // not sliding: 30 fps (needs stays set)
        wasSliding = sliding
        needs = false
        draw()
    }
}
