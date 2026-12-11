// =====================================================================
// ARGUS (iPad) — panel 'index' · METHOD / REFERENCE INDEX   (port of js/panels/index.js)
// 11 methods (M01–M11) x 14 reference-scene cells, straight from PL.sim.methods[m].{cells, kind, flash, state}:
//   kind 0 empty (faint) · 1 partial (mid grey) · 2 match (bright, level = cells[s]) · 3 mismatch (pink).
//   STATE column: match / review (pink).
// A cursor bar glides to PL.sim.indexCursor and a scan head sweeps the cursor row's 14 cells during its
// dwell. 'match' events (methods[m].flash) bloom the cell with a rim. Footer is live: scenes / matched / review.
// Small decks keep every label at >= 7 px: method ids every other (or third) row plus the cursor /
// selected / hovered row, and the STATE column turns into a per-row marker with the word on those rows.
// Expanded: method names, scene numbers, score bars, per-kind counts, column coverage, legend and a
// recent-match log (portrait: stacked). Hover / click a cell to cross-link the paper that uses that
// method + scene ('hover' / 'select', again clears); PL.stage.selected / .hover rim the cell of the
// paper chosen elsewhere.
// =====================================================================
import Foundation

private let NS = 14
@inline(__always) private func F(_ v: Double) -> Double { max(7, v) }   // canvas text floor (CSS px)
private let PAD2 = (0...99).map { PL.pad($0) }
private let SCN = (0..<NS).map { PL.pad($0 + 1) }
private let DIGITS = (0...99).map { String($0) }
private let GH = ["REFERENCE SCENE INDEX", "SCENE INDEX", "SCENES"]

private final class RecentEv {
    let t: Double, method: Int, scene: Int, value: Double, kind: Int
    let sceneStr: String, valueStr: String
    var ageQ = Int.min, ageStr = ""
    init(_ t: Double, _ method: Int, _ scene: Int, _ value: Double, _ kind: Int) {
        self.t = t; self.method = method; self.scene = scene; self.value = value; self.kind = kind
        sceneStr = "S\(PL.pad(scene + 1))"; valueStr = PL.toFixed(value, 3)
    }
}

/// grid options (o: {x0, w, top, rp, gx, px, sq, sqw, fs, lx, sx, ex, sparse, mk})
private struct GridO {
    var x0 = 0.0, w = 0.0, top = 0.0, rp = 0.0, gx = 0.0, px = 0.0, sq = 0.0, sqw = 0.0
    var fs = 0.0, lx = 0.0, sx = 0.0, ex = false, sparse = false, mk = 0.0
}
private struct Cols { var nameX: Double?; var scoreX: Double; var bw: Double; var mpxX: Double; var agoR: Double }

/// per-method strings for the expanded columns, rebuilt on change
private struct MStr { var score = -1.0, scoreStr = "", nm = -1, np = -1, pre = "", preW = -1.0, preFs = -1.0, agoQ = Int.min, agoStr = "" }

final class IndexPanel: Panel {
    var fps: Double { 30 }
    private var cv: Canvas!
    private var ctx: Ctx!
    private var M: [Method] { PL.sim.methods }
    private var NM = 11

    private var curY = 0.0, lastCursor = 0, cursorT = 0.0
    private var lastT: [Double] = []
    private var recent: [RecentEv] = []
    private var mstr: [MStr] = []
    /* a paper's cell is (paper.method, paper.scene % NS): cell s holds scene pair s, s+14 */
    /// the paper to cross-link for a cell: prefer one an agent is on right now, then the most recently touched
    private func paperFor(_ m: Int, _ s: Int) -> Int {
        var best = -1, bs = -1e9
        for p in PL.sim.papers {
            if p.method != m || p.scene % NS != s { continue }
            let sc = (p.agent >= 0 ? 1e6 : 0) + p.touched
            if sc > bs { bs = sc; best = p.i }
        }
        return best
    }
    private var hovCell: (m: Int, s: Int)? = nil   // cell under the pointer in this panel

    // colours (built once)
    private let c1f = Color(hex: "#1f1f1f"), c8a = Color(hex: "#8a8a8a"), cf4 = Color(hex: "#f4f4f4"), cbd = Color(hex: "#bdbdbd")
    private let cd8 = Color(hex: "#d8d8d8"), c8c = Color(hex: "#8c8c8c"), c1c = Color(hex: "#1c1c1c"), ce8 = Color(hex: "#e8e8e8")
    private let c2a = Color(hex: "#2a2a2a"), c1a = Color(hex: "#1a1a1a"), cf2 = Color(hex: "#f2f2f2"), ccf = Color(hex: "#cfcfcf")

    // ------------------------------------------------------------ drawing helpers
    @inline(__always) private func text(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ wt: Int, _ col: Color, _ align: TextAlign = .left) {
        ctx.font = PL.font(sz, wt); ctx.fillStyle = col; ctx.textAlign = align; ctx.fillText(s, x, y)
    }
    private func label(_ s: String, _ x: Double, _ y: Double, _ sz: Double, _ col: Color, _ align: TextAlign = .left) {
        ctx.letterSpacing = (sz * 0.09 * 100).rounded() / 100; text(s, x, y, sz, 500, col, align); ctx.letterSpacing = 0
    }
    @inline(__always) private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ col: Color) { ctx.fillStyle = col; ctx.fillRect(x, y, w, h) }
    @inline(__always) private func tw(_ s: String, _ sz: Double, _ wt: Int) -> Double { ctx.textWidth(s, FontSpec(sz, wt)) }
    @inline(__always) private func pink(_ a: Double) -> Color { PL.rgba(PL.C.pink, a) }
    @inline(__always) private func grey(_ v: Double, _ a: Double = 1) -> Color { PL.grey(v, a) }

    // cell colour from kind/value, brightened by flash + cursor
    private func cellFill(_ kind: Int, _ v: Double, _ f: Double, _ boost: Double) -> Color {
        if kind == 3 {
            let a = clamp(0.5 + 0.45 * v + 0.25 * boost + 0.4 * f)
            return f > 0.05 ? mixPink(f) : pink(a)
        }
        var g = kind == 2 ? 0.52 + 0.34 * v : kind == 1 ? 0.27 + 0.12 * v : 0.12 + 0.05 * v
        g += boost * (kind == 0 ? 0.03 : 0.07)
        g = g + (1 - g) * 0.85 * f
        return grey(g)
    }
    private func mixPink(_ f: Double) -> Color {
        let p = PL.C.pink
        let r = Double(p.r), g = Double(p.g), b = Double(p.b)
        let k = 0.75 * f
        return Color(r255: jsRound((r + (1 - r) * k) * 255), g255: jsRound((g + (1 - g) * k) * 255), b255: jsRound((b + (1 - b) * k) * 255))
    }

    // ------------------------------------------------------------ grid (shared by deck + expanded)
    private var hit = (gx: 0.0, gy: 0.0, px: 0.0, rp: 0.0, ok: false)
    /* rows labelled on small decks: every `lstep`-th method plus the cursor / selected / hovered row
       (sp0..sp2, -1 = none); their neighbours give way */
    private var lstep = 1, sp0 = -1, sp1 = -1, sp2 = -1
    @inline(__always) private func special(_ m: Int) -> Bool { m >= 0 && (m == sp0 || m == sp1 || m == sp2) }
    private func nearSpecial(_ m: Int) -> Bool { if lstep > 1 { for d in 1..<lstep where special(m - d) || special(m + d) { return true } }; return false }
    private func showLab(_ m: Int) -> Bool { lstep == 1 || special(m) || (m % lstep == 0 && !nearSpecial(m)) }

    private func drawGrid(_ o: GridO) {
        let sim = PL.sim!
        let papers = sim.papers
        let sp = PL.selected(), hp = PL.hovered()
        let scP: Paper? = sp >= 0 && sp < papers.count ? papers[sp] : nil
        let scM = scP?.method ?? -1, scS = scP != nil ? scP!.scene % NS : -1
        let hvP: Paper? = hovCell != nil ? nil : hp >= 0 && hp < papers.count ? papers[hp] : nil
        let hcM = hovCell?.m ?? (hvP?.method ?? -1), hcS = hovCell?.s ?? (hvP != nil ? hvP!.scene % NS : -1)
        let dwell = 1.6
        let scanU = clamp((sim.t - cursorT) / dwell)
        let scanCol = min(NS - 1, Int((scanU * Double(NS)).rounded(.down)))
        // cursor bar
        let cy = o.top + (curY + 0.5) * o.rp
        rect(o.x0 - (o.ex ? 8 : 3), jsRound(cy - o.rp * 0.5), o.w + (o.ex ? 16 : 6), jsRound(o.rp), c1f)
        rect(o.x0 - (o.ex ? 8 : 3), jsRound(cy - o.rp * 0.5), o.ex ? 2 : 1, jsRound(o.rp), c8a)
        // rows too short for a 7px label each (small decks): label every other method, and always the
        // cursor / selected / hovered row (its neighbours give way); the STATE column becomes a marker
        // per row plus the word on those rows. Type never shrinks below 7 px.
        sp0 = sim.indexCursor; sp1 = scM; sp2 = hcM
        lstep = o.sparse ? max(2, Int((6.6 / o.rp).rounded(.up))) : 1
        let cw = o.sqw > 0 ? o.sqw : o.sq   // cells may be a little wider than tall on very short decks
        let ms = M
        for m in 0..<NM {
            let me = ms[m]
            let y = o.top + (Double(m) + 0.5) * o.rp
            let isCur = m == sim.indexCursor
            let near = clamp(1 - abs(curY - Double(m)))
            let rev = me.state == "review"
            let selRow = scM == m
            let hovRow = hcM == m
            if showLab(m) { text(me.id, o.lx, y + 0.5, o.fs, isCur ? 800 : 400, isCur || selRow ? cf4 : hovRow ? cbd : grey(0.48 + 0.2 * near)) }
            let cyy = jsRound(y - o.sq / 2)
            for s in 0..<NS {
                let k = me.kind[s], v = me.cells[s], f = me.flash[s]
                let cx = jsRound(o.gx + Double(s) * o.px + (o.px - cw) / 2)
                rect(cx, cyy, cw, o.sq, cellFill(k, v, f, near))
                if f > 0.04 {
                    ctx.strokeStyle = k == 3 ? pink(f) : grey(1, f * 0.85)
                    ctx.lineWidth = 1
                    let g = o.ex ? 2.5 : 1.5
                    ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g)
                }
                if isCur && s == scanCol && scanU < 1 {
                    ctx.strokeStyle = cd8; ctx.lineWidth = 1
                    ctx.strokeRect(cx - 1.5, cyy - 1.5, cw + 3, o.sq + 3)
                }
                if selRow && scS == s {
                    ctx.strokeStyle = cf4; ctx.lineWidth = 1
                    let g = o.ex ? 3.5 : 2.5
                    ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g)
                } else if hovRow && hcS == s {
                    ctx.strokeStyle = c8c; ctx.lineWidth = 1
                    let g = o.ex ? 3.5 : 2.5
                    ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g)
                }
            }
            let stCol = rev ? (isCur ? PL.C.pink : PL.rgba(PL.C.pink, 0.85)) : isCur ? cf4 : grey(0.6 + 0.15 * near)
            if o.sparse {
                // per-row state marker (pink = further review) + the word on the labelled special rows
                let mh = max(2, jsRound(min(o.sq, o.rp - 1.5)))
                rect(jsRound(o.mk), jsRound(y - mh / 2), rev ? 4 : 3, mh, rev ? PL.rgba(PL.C.pink, isCur ? 1 : 0.85) : grey(0.36 + 0.2 * near))
                if special(m) { text(me.state, o.sx, y + 0.5, o.fs, isCur ? 800 : 400, stCol) }
            } else { text(me.state, o.sx, y + 0.5, o.fs, isCur ? 800 : 400, stCol) }
        }
        // shared event pulse (PL.pulseV 'paper:<i>': dispatch / land / outcome): the paper's cell rims
        // in the same instant as its fiber on the stage, its agent row and its feed lines
        let g = o.ex ? 2.5 : 1.5
        for i in 0..<papers.count {
            let pv = PL.pulseVPaper(i)
            if pv < 0.03 { continue }
            let pp = papers[i]
            let cx = jsRound(o.gx + Double(pp.scene % NS) * o.px + (o.px - cw) / 2), cyy = jsRound(o.top + (Double(pp.method) + 0.5) * o.rp - o.sq / 2)
            ctx.strokeStyle = grey(1, 0.75 * pv); ctx.lineWidth = 1
            ctx.strokeRect(cx - g, cyy - g, cw + 2 * g, o.sq + 2 * g)
        }
        hit = (o.gx, o.top, o.px, o.rp, true)
    }

    // ------------------------------------------------------------ deck
    private func lwid(_ s: String, _ sz: Double) -> Double { tw(s, sz, 500) + Double(s.count) * sz * 0.09 }   // label() width incl. letter-spacing
    /* deck geometry depends on the panel size only: measured once per size, not per frame */
    private var deckW = -1.0, deckH = -1.0, deckO: GridO? = nil, deckGh = "", deckHh = 0.0, deckHfs = 0.0
    private func drawDeck(_ w: Double, _ h: Double) {
        if deckO == nil || deckW != w || deckH != h {
            deckW = w; deckH = h
            let hh = jsRound(clamp(h * 0.13, 10.5, 18))
            let rp = (h - hh - 3) / Double(NM)   // keep 3 px below M11 so selection rims aren't clipped
            // the reference labels every row in tiny caps; keep that down to a 6.6 px row pitch (6.2 px type),
            // and only fall back to every-other-row labels on decks shorter than that
            let fs = clamp(rp * 0.95, 6.2, 9.5)
            let sparse = rp < 6.6
            let hfs = clamp(hh * 0.66, 7, 8.6)
            let lw = max(tw("M00", fs, 800), lwid("METHOD", hfs))
            let sw = max(tw("review", fs, 800), lwid("STATE", hfs))
            let sx = w - sw - max(2, w * 0.03)
            let mk = sparse ? sx - fs * 1.1 : sx
            let gx0 = max(lw + fs * 1.1, w * 0.17)
            let avail = (sparse ? mk - fs * 0.6 : sx - fs * 1.6) - gx0
            let px = min(avail / Double(NS), max(rp * 1.5, 7), 16)
            let sq = max(2, jsRound(min(rp, px) * 0.7))
            let sqw = max(sq, min(jsRound(px * 0.62), jsRound(sq * 1.8)))
            deckGh = GH.first { lwid($0, hfs) <= sx - gx0 - fs * 0.8 } ?? ""
            deckHh = hh; deckHfs = hfs
            deckO = GridO(x0: 0, w: w, top: hh, rp: rp, gx: gx0, px: px, sq: sq, sqw: sqw, fs: fs, lx: 0, sx: sx, ex: false, sparse: sparse, mk: mk)
        }
        let o = deckO!, hh = deckHh, hfs = deckHfs
        label("METHOD", 0, hh * 0.42, hfs, PL.C.dim)
        label(deckGh, o.gx + (o.px - o.sqw) / 2, hh * 0.42, hfs, PL.C.dim)
        label("STATE", o.sx, hh * 0.42, hfs, PL.C.dim)
        drawGrid(o)
    }

    // ------------------------------------------------------------ expanded
    private func methodStats(_ me: Method) -> (nm: Int, np: Int, nx: Int, score: Double) {
        var nm = 0, np = 0, nx = 0, sc = 0.0
        for s in 0..<NS { let k = me.kind[s]; if k == 2 { nm += 1; sc += me.cells[s] } else if k == 1 { np += 1; sc += 0.35 * me.cells[s] } else if k == 3 { nx += 1 } }
        return (nm, np, nx, sc / Double(NS))
    }
    /// per-method extras on one row: [name] score bar · M/P/X counts · last match
    private func methodExtras(_ m: Int, _ y: Double, _ c: Cols, _ fs: Double) {
        let me = M[m]
        let isCur = m == PL.sim.indexCursor
        if let nx0 = c.nameX { text(me.name, nx0, y + 0.5, fs * 0.92, 400, isCur ? cd8 : PL.C.dim) }
        let (nm, np, nx, score) = methodStats(me)
        var S = mstr[m]
        if c.bw > 0 {
            rect(c.scoreX, jsRound(y - 2), c.bw, 4, c1c)
            rect(c.scoreX, jsRound(y - 2), c.bw * score, 4, me.state == "review" ? PL.rgba(PL.C.pink, 0.8) : cbd)
            if S.score != score { S.score = score; S.scoreStr = PL.toFixed(score, 2) }
            text(S.scoreStr, c.scoreX + c.bw + fs * 0.6, y + 0.5, F(fs * 0.85), 400, PL.C.fg2)
        }
        let pfs = F(fs * 0.85)
        if S.nm != nm || S.np != np { S.nm = nm; S.np = np; S.pre = "\(PAD2[nm]) / \(PAD2[np]) / "; S.preW = -1 }
        if S.preW < 0 || S.preFs != pfs { S.preFs = pfs; S.preW = tw(S.pre, pfs, 400) }
        text(S.pre, c.mpxX, y + 0.5, pfs, 400, PL.C.fg2)
        text(PAD2[nx], c.mpxX + S.preW, y + 0.5, pfs, nx > 0 ? 700 : 400, nx > 0 ? PL.C.pink : PL.C.faint)
        let ago = PL.sim.t - lastT[m]
        let q = ago >= 600 ? -2 : ago < 10 ? Int((ago * 10).rounded()) : 1_000_000 + Int(ago.rounded())
        if S.agoQ != q { S.agoQ = q; S.agoStr = ago < 600 ? "\(PL.toFixed(ago, ago < 10 ? 1 : 0))s" : "—" }
        mstr[m] = S
        text(S.agoStr, c.agoR, y + 0.5, F(fs * 0.8), ago < 3 ? 700 : 400, ago < 3 ? ce8 : PL.C.faint, .right)
    }
    private func sceneNumbers(_ gx0: Double, _ px: Double, _ y: Double, _ fs: Double) {
        let scanU = clamp((PL.sim.t - cursorT) / 1.6)
        let cur = min(NS - 1, Int((scanU * Double(NS)).rounded(.down)))
        for s in 0..<NS {
            let on = cur == s && scanU < 1
            text(SCN[s], gx0 + Double(s) * px + px / 2, y, F(fs * 0.72), on ? 700 : 400, on ? ce8 : PL.C.faint, .center)
        }
    }
    /* column coverage: matched (grey) / mismatched (pink) methods per scene, aligned to the cells */
    private func drawCoverage(_ gx0: Double, _ px: Double, _ sq: Double, _ cy0: Double, _ ch: Double, _ fs: Double) {
        // the label sits left of the bars when there is room, otherwise above them
        if lwid("COVERAGE", F(fs * 0.8)) < gx0 - fs * 0.6 { label("COVERAGE", 0, cy0 + ch * 0.5, F(fs * 0.8), PL.C.dim) }
        else { label("COVERAGE", 0, cy0 - fs * 0.9, F(fs * 0.8), PL.C.dim) }
        let ms = M
        for s in 0..<NS {
            var n = 0, x = 0; for m in 0..<NM { if ms[m].kind[s] == 2 { n += 1 } else if ms[m].kind[s] == 3 { x += 1 } }
            let cx = gx0 + Double(s) * px + (px - sq) / 2
            let hm = (Double(n) / Double(NM)) * ch, hx = (Double(x) / Double(NM)) * ch
            let bw2 = max(2, jsRound(sq * 0.45)), bx2 = jsRound(cx + (sq - bw2) / 2)
            rect(bx2, jsRound(cy0 + ch - hm), bw2, jsRound(hm), c8a)
            rect(bx2, jsRound(cy0 + ch - hm - hx - (x > 0 ? 2 : 0)), bw2, jsRound(hx), PL.rgba(PL.C.pink, 0.8))
            rect(jsRound(cx), jsRound(cy0 + ch), sq, 1, c2a)
            text(DIGITS[n], cx + sq / 2, cy0 + ch + fs * 0.8, F(fs * 0.72), 400, PL.C.faint, .center)
        }
    }
    private static let LEGEND: [(String, Int, Double)] = [("empty", 0, 0.5), ("partial", 1, 0.5), ("match", 2, 0.9), ("mismatch", 3, 0.9)]
    private func drawLegend(_ x0: Double, _ ly: Double, _ sq: Double, _ fs: Double, _ right: String? = nil, _ rightX: Double = 0) {
        var lx = x0
        for (nm, k, v) in IndexPanel.LEGEND {
            rect(lx, jsRound(ly - sq / 2), sq, sq, cellFill(k, v, 0, 0))
            text(nm, lx + sq + fs * 0.5, ly + 0.5, F(fs * 0.8), 400, PL.C.dim)
            lx += sq + fs * 0.5 + tw(nm, F(fs * 0.8), 400) + fs * 1.8
        }
        if let right = right, rightX - tw(right, F(fs * 0.8), 400) > lx { text(right, rightX, ly + 0.5, F(fs * 0.8), 400, PL.C.faint, .right) }
    }
    /// recent match events (newest first) in [x0, x0 + w] from y0 down to y1
    private func drawRecent(_ x0: Double, _ y0: Double, _ w: Double, _ y1: Double, _ fs: Double, _ sq: Double) {
        let sim = PL.sim!
        label("RECENT MATCH EVENTS", x0, y0, F(fs * 0.85), PL.C.dim)
        let lh = fs * 1.7
        let n = max(0, Int(((y1 - y0 - lh * 0.5) / lh).rounded(.down)))
        let cnt = n == 0 ? recent.count : min(n, recent.count)   // recent.slice(-n): -0 is the whole log
        let valW = tw("0.000", F(fs * 0.82), 400)
        let ms = M
        for k in 0..<cnt {
            let e = recent[recent.count - 1 - k]
            let y = y0 + lh * 0.9 + Double(k) * lh
            let age = sim.t - e.t
            let top = k == 0 && age < 2
            let q = Int((age * 10).rounded())
            if q != e.ageQ { e.ageQ = q; e.ageStr = "-\(PL.toFixed(age, 1))s".padStart(7) }
            text(e.ageStr, x0, y, F(fs * 0.82), 400, PL.C.faint)
            text(ms[e.method].id, x0 + fs * 4.6, y, fs * 0.9, top ? 800 : 500, top ? cf4 : PL.C.fg2)
            text(e.sceneStr, x0 + fs * 7.4, y, fs * 0.9, 400, PL.C.dim)
            rect(jsRound(x0 + fs * 10.4), jsRound(y - sq * 0.35), jsRound(sq * 0.7), jsRound(sq * 0.7), cellFill(e.kind, e.value, 0, 0))
            let word = e.kind == 2 ? "match" : e.kind == 3 ? "mismatch" : "partial"
            text(word, x0 + fs * 11.6, y, F(fs * 0.85), e.kind == 3 ? 700 : 400, e.kind == 3 ? PL.C.pink : e.kind == 2 ? PL.C.fg2 : PL.C.dim)
            if x0 + fs * 11.6 + tw("mismatch", F(fs * 0.85), 700) + fs < x0 + w - valW { text(e.valueStr, x0 + w, y, F(fs * 0.82), 400, PL.C.dim, .right) }
        }
    }

    /* landscape: grid + per-method columns, coverage, legend | recent-match log at the right.
       portrait (phone / tall overlay): grid, coverage, legend, a method table, then the log. */
    private func drawExpanded(_ w: Double, _ h: Double) {
        let portrait = w < 560 || w / h < 0.8
        if portrait { drawExpandedPortrait(w, h); return }
        let fs = clamp(h / 60, 9.5, 12.5)
        let hh = jsRound(fs * 2.8)
        let gridH = jsRound(h * 0.7)
        let rp = (gridH - hh) / Double(NM)
        let logW = jsRound(clamp(w * 0.24, 220, 340))
        let tw0 = w - logW - 28
        let nameX = fs * 3.6
        let gx0 = nameX + tw("neural_projection", fs * 0.92, 400) + fs * 1.8
        let sx = tw0 - tw("review", fs, 800)
        let agoR = sx - fs * 1.4
        let mpxX = agoR - fs * 4.2 - tw("00 / 00 / 00", F(fs * 0.85), 400)
        let bw = fs * 7
        let scoreX = mpxX - fs * 1.8 - bw - fs * 3.2
        let px = min((scoreX - fs * 2 - gx0) / Double(NS), rp * 1.35)
        let sq = max(4, jsRound(min(rp, px) * 0.66))
        let lfs = F(fs * 0.85)
        label("METHOD", 0, hh * 0.35, lfs, PL.C.dim)
        label("REFERENCE SCENE INDEX", gx0 + (px - sq) / 2, hh * 0.35, lfs, PL.C.dim)
        label("SCORE", scoreX, hh * 0.35, lfs, PL.C.dim)
        label("M / P / X", mpxX, hh * 0.35, lfs, PL.C.dim)
        label("LAST", agoR, hh * 0.35, lfs, PL.C.dim, .right)
        label("STATE", sx, hh * 0.35, lfs, PL.C.dim)
        sceneNumbers(gx0, px, hh * 0.78, fs)
        drawGrid(GridO(x0: 0, w: tw0, top: hh, rp: rp, gx: gx0, px: px, sq: sq, sqw: 0, fs: fs, lx: 0, sx: sx, ex: true, sparse: false, mk: 0))
        let cols = Cols(nameX: nameX, scoreX: scoreX, bw: bw, mpxX: mpxX, agoR: agoR)
        for m in 0..<NM { methodExtras(m, hh + (Double(m) + 0.5) * rp, cols, fs) }
        let cy0 = hh + Double(NM) * rp + fs * 1.0
        drawCoverage(gx0, px, sq, cy0, max(14, h - cy0 - fs * 4.2), fs)
        drawLegend(0, h - fs * 0.9, sq, fs, "cell = scene pair (s, s+14) · 28 reference scenes", tw0)
        let rx = w - logW
        rect(rx - 14, 0, 1, h, c1c)
        drawRecent(rx, hh * 0.35, logW, h, fs, sq)
    }
    private func drawExpandedPortrait(_ w: Double, _ h: Double) {
        let fs = clamp(min(w / 34, h / 62), 9, 11.5)
        let lfs = F(fs * 0.85)
        let hh = jsRound(fs * 2.8)
        let rp = clamp((h * 0.4 - hh) / Double(NM), fs * 1.25, fs * 2)
        let idW = tw("M00", fs, 800)
        let sw = tw("review", fs, 800)
        let gx0 = max(idW, lwid("ID", lfs)) + fs * 1.2
        let px = min((w - sw - fs * 1.2 - gx0) / Double(NS), rp * 1.4)
        let sx = min(w - sw, gx0 + Double(NS) * px + fs * 1.6)   // STATE follows the grid on wide overlays
        let sq = max(4, jsRound(min(rp, px) * 0.66))
        label("ID", 0, hh * 0.35, lfs, PL.C.dim)
        let gh = GH.first { lwid($0, lfs) <= sx - gx0 - fs } ?? ""
        label(gh, gx0 + (px - sq) / 2, hh * 0.35, lfs, PL.C.dim)
        label("STATE", sx, hh * 0.35, lfs, PL.C.dim)
        sceneNumbers(gx0, px, hh * 0.78, fs)
        drawGrid(GridO(x0: 0, w: w, top: hh, rp: rp, gx: gx0, px: px, sq: sq, sqw: 0, fs: fs, lx: 0, sx: sx, ex: true, sparse: false, mk: 0))
        var y = hh + Double(NM) * rp + fs * 2.2
        let ch = fs * 3
        drawCoverage(gx0, px, sq, y, ch, fs)
        y += ch + fs * 2.2
        drawLegend(0, y, sq, fs)
        y += fs * 1.3
        text("cell = scene pair (s, s+14) of 28 scenes", 0, y, F(fs * 0.8), 400, PL.C.faint)
        y += fs * 1.6
        // method table: id · name · score · M/P/X · last
        rect(0, jsRound(y), w, 1, c1c)
        y += fs * 1.2
        let agoR = w
        let mpxX = agoR - fs * 3.8 - tw("00 / 00 / 00", lfs, 400)
        let bw = min(fs * 5, max(0, mpxX - fs * 3.6 - fs * 12))
        let scoreX = mpxX - fs * 3.6 - bw
        let nameX = idW + fs * 0.8
        let showName = scoreX - nameX > tw("vorticity_conf", fs * 0.92, 400)
        label("METHOD", 0, y, lfs, PL.C.dim)
        if bw > 10 { label("SCORE", scoreX, y, lfs, PL.C.dim) }
        label("M / P / X", mpxX, y, lfs, PL.C.dim)
        label("LAST", agoR, y, lfs, PL.C.dim, .right)
        let lh = fs * 1.45
        y += lh
        let cols = Cols(nameX: showName ? nameX : nil, scoreX: scoreX, bw: bw > 10 ? bw : 0, mpxX: mpxX, agoR: agoR)
        for m in 0..<NM {
            let yy = y + Double(m) * lh
            let isCur = m == PL.sim.indexCursor
            if isCur { rect(0, jsRound(yy - lh / 2), w, jsRound(lh), c1a) }
            text(M[m].id, 0, yy + 0.5, fs, isCur ? 800 : 400, isCur ? cf4 : PL.C.fg2)
            methodExtras(m, yy, cols, fs)
        }
        y += Double(NM) * lh + fs * 0.6
        if h - y > fs * 5 {
            rect(0, jsRound(y), w, 1, c1c)
            drawRecent(0, y + fs * 1.2, w, h, fs, sq)
        }
    }

    // ------------------------------------------------------------ footer (live runs, updated on change only)
    /* web: <b>28</b> scenes / <b>8</b> matched / <b class=rv>3</b> further review, with
       [data-panel=index] > .pf {color:#cfcfcf; font-weight:700; letter-spacing:.04em}, b {#f2f2f2, 800}, b.rv {pink} */
    private var shownS = -1, shownM = -1, shownR = -1, shownW = -1.0, shownEx: Bool? = nil, shownFs = -1.0
    private func updateFoot(_ api: PanelAPI) {
        var matched = 0, review = 0
        for m in 0..<NM { if M[m].state == "review" { review += 1 } else { matched += 1 } }
        let sc = PL.sim.scenes
        if sc == shownS && matched == shownM && review == shownR && cv.w == shownW && api.expanded == shownEx && api.footSize == shownFs { return }
        shownS = sc; shownM = matched; shownR = review; shownW = cv.w; shownEx = api.expanded; shownFs = api.footSize
        var runs = [TextRun(String(sc), cf2, 800), TextRun(" scenes / ", ccf, 700), TextRun(String(matched), cf2, 800),
                    TextRun(" matched / ", ccf, 700), TextRun(String(review), PL.C.pink, 800), TextRun(" further review", ccf, 700)]
        // narrow panels: fall back to the short tail instead of an ellipsis
        let fs = api.footSize, spc = fs * api.footSpacingEm
        var wsum = 0.0
        for r in runs { wsum += ctx.textWidth(r.text, FontSpec(fs, r.weight), spc) }
        if wsum > cv.w + 1 { runs[5] = TextRun(" review", ccf, 700) }
        api.footRuns = runs
    }

    // ------------------------------------------------------------ panel
    private var hovEmit = -1
    private var metaMe = -1, metaW = -1.0, metaEx: Bool? = nil
    func setup(_ api: PanelAPI) {
        cv = api.canvas()
        let sim = PL.sim!
        NM = sim.methods.count
        curY = Double(sim.indexCursor); lastCursor = sim.indexCursor
        lastT = [Double](repeating: -999, count: NM)
        mstr = [MStr](repeating: MStr(), count: NM)
        api.footSpacingEm = 0.04
        api.foot = " "
        // pre-session log: the sim's warm-up emits nothing, so reconstruct recent match events
        // from cells that are already decided (deterministic, newest last)
        do {
            let r = PL.mulberry32(0x1d3c)
            var ev: [RecentEv] = []
            // validation outcomes arrive every ~4–8 s (review jobs x 80 % match), so ~50 over 5 min
            var tt = sim.t - 2 - r() * 4
            var k = 0
            while k < 64 && ev.count < 52 {
                let m = Int((r() * Double(NM)).rounded(.down)), s = Int((r() * Double(NS)).rounded(.down))
                tt -= 2.5 + r() * 7
                k += 1
                if M[m].kind[s] == 0 { continue }
                ev.append(RecentEv(tt, m, s, M[m].cells[s], M[m].kind[s]))
            }
            ev.sort { $0.t < $1.t }
            for e in ev { recent.append(e); lastT[e.method] = max(lastT[e.method], e.t) }
        }
        PL.bus.on(.match) { [weak self] e in
            guard let s = self, e.method >= 0, e.method < s.NM else { return }
            s.lastT[e.method] = PL.sim.t
            s.recent.append(RecentEv(PL.sim.t, e.method, e.scene, e.value, e.kind))
            if s.recent.count > 60 { s.recent.removeFirst() }
        }
    }

    private func cellAt(_ x: Double, _ y: Double) -> (m: Int, s: Int)? {
        if !hit.ok { return nil }
        let m = Int(((y - hit.gy) / hit.rp).rounded(.down)), s = Int(((x - hit.gx) / hit.px).rounded(.down))
        return m < 0 || m >= NM || s < 0 || s >= NS ? nil : (m, s)
    }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move:
            hovCell = cellAt(e.x, e.y)
            let p = hovCell != nil ? paperFor(hovCell!.m, hovCell!.s) : -1
            // only cells some paper uses are clickable (they cross-link that paper)
            if p != hovEmit { hovEmit = p; PL.bus.emit(Ev(.hover, paper: p, source: "index")) }
        case .leave:
            hovCell = nil
            if hovEmit != -1 { hovEmit = -1; PL.bus.emit(Ev(.hover, paper: -1, source: "index")) }
        case .click:
            guard let c = cellAt(e.x, e.y) else { return }
            let p = paperFor(c.m, c.s)
            if p < 0 { return }                              // no paper on this cell: nothing to select
            PL.bus.emit(Ev(.select, paper: p == PL.selected() ? -1 : p, source: "index"))   // again -> clear
            api.invalidate()
        default: break
        }
    }

    func expand(_ on: Bool, _ api: PanelAPI) { api.invalidate() }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let sim = PL.sim!
        if sim.indexCursor != lastCursor { lastCursor = sim.indexCursor; cursorT = sim.t }
        // glide the cursor bar (wraps from M11 back to M01 with a quick jump)
        let tgt = Double(sim.indexCursor)
        if abs(curY - tgt) > 3 { curY = tgt }
        curY = dt > 0 ? damp(curY, tgt, 14, dt) : curY
        ctx = cv.ctx
        let w = cv.w, h = cv.h
        ctx.clearRect(0, 0, w, h)
        ctx.textBaseline = .middle
        if api.expanded { drawExpanded(w, h) } else { drawDeck(w, h) }
        updateFoot(api)
        let mi = sim.indexCursor
        if mi != metaMe || w != metaW || api.expanded != metaEx {
            metaMe = mi; metaW = w; metaEx = api.expanded
            let me = M[mi]
            api.metaForms = ["\(me.id) · \(me.name)", "cursor \(me.id)", me.id]
        }
    }
}
