// =====================================================================
// ARGUS (iPad) — panel 'diff' · SHARED SCENE / DIFFERENCE FIELD   (port of js/panels/diff.js)
// The same input scene rendered by the paper's REFERENCE and by our
// IMPLEMENTATION, as two dot-grid heatmaps of a smooth evolving field.
// The implementation carries a local difference blob (pink) that drifts and
// breathes; its strength comes from the paper under review: while a REVIEW
// agent works it converges, then the 'outcome' either collapses it (match)
// or leaves it hot (review). Under the maps: per-column profile bars
// (reference | implementation) with the difference share capped in pink.
// The selected paper (PL.stage.selected; persists until cleared) is shown
// while a selection exists; otherwise the live review (the last review job
// to land) is compared.
// Expanded: a third signed DIFF map + colour scale, metrics (L2, L∞, PSNR,
// SSIM), residual history against the 2.5e-3 assert, the method's 14
// scene-pair thumbnails and a cell inspector. Portrait (phone / tall
// overlay): REF | IMPL, then DIFF | metrics, then history and scenes.
// =====================================================================
import Foundation

private let PINK: [Double] = [233, 165, 176]
private let LAV: [Double] = [186, 180, 236]

// ------------------------------------------------------------ scene fields
private struct Blob { let x, y, ax, ay, wx, wy, p, s2, a: Double }
private struct Wave { let kx, ky, w, p, a: Double }
private final class Scene {
    let s: Int
    let blobs: [Blob]
    let waves: [Wave]
    let base: Double
    init(_ s: Int) {
        let r = PL.mulberry32(UInt32(7001 + s * 131))
        var blobs: [Blob] = []
        for k in 0..<6 {
            let x = 0.1 + 0.8 * r(), y = 0.1 + 0.8 * r(), ax = 0.06 + 0.14 * r(), ay = 0.05 + 0.12 * r(), wx = 0.05 + 0.13 * r(), wy = 0.04 + 0.11 * r()
            let p = r() * TAU, s2 = pow(0.1 + 0.16 * r(), 2)
            let sign: Double = k == 0 ? 1 : (r() < 0.3 ? -1 : 1)
            let a = sign * (0.22 + 0.34 * r())
            blobs.append(Blob(x: x, y: y, ax: ax, ay: ay, wx: wx, wy: wy, p: p, s2: s2, a: a))
        }
        var waves: [Wave] = []
        for _ in 0..<2 {
            let kx = (1 + floor(r() * 4)) * TAU * 0.5, ky = (1 + floor(r() * 3)) * TAU * 0.5
            let w = 0.1 + 0.3 * r(), p = r() * TAU, a = 0.06 + 0.07 * r()
            waves.append(Wave(kx: kx, ky: ky, w: w, p: p, a: a))
        }
        self.s = s; self.blobs = blobs; self.waves = waves; base = 0.4 + 0.12 * r()
    }
    func val(_ x: Double, _ y: Double, _ t: Double) -> Double {
        var v = base
        for b in blobs {
            let cx = b.x + b.ax * sin(t * b.wx + b.p), cy = b.y + b.ay * sin(t * b.wy + b.p * 1.7)
            let dx = x - cx, dy = y - cy
            v += b.a * exp(-(dx * dx + dy * dy) / b.s2)
        }
        for w in waves { v += w.a * sin(w.kx * x + w.p + t * w.w) * cos(w.ky * y - t * w.w * 0.7) }
        return clamp(v, 0, 1)
    }
}

/* ------------------------------------------------------------ field evaluation
   The scene field is separable: blob centres and wave phases depend on t only, the Gaussian of
   each blob factors into a column and a row term and each wave into a sin(x) column term times a
   cos(y) row term. So a whole grid costs (cols + rows) transcendentals per term instead of
   cols × rows. */
private let MAXC = 64

/* integer device-pixel cell pitch: every dot the same size, every gap the same width
   (fractional pitches beat against the pixel grid and show up as moire banding) */
private func fitGrid(_ avail: Double, _ target: Double, _ minN: Int, _ maxN: Int, _ dpr: Double) -> (n: Int, p: Double, size: Double) {
    var p = max(2, jsRound(target * dpr))
    var n = ifloor((avail * dpr) / p)
    if n > maxN { p = ((avail * dpr) / Double(maxN)).rounded(.up); n = ifloor((avail * dpr) / p) }
    if n < minN { p = max(2, ((avail * dpr) / Double(minN)).rounded(.down)); n = max(1, ifloor((avail * dpr) / p)) }
    return (n, p / dpr, (Double(n) * p) / dpr)
}

private final class DLayout {
    var ex = false, w = 1.0, h = 1.0, portrait = false
    var labs: [String]? = nil
    var capW: Double? = nil
    var lab = 0.0, gap = 0.0, maps = 2, labFs = 9.0, capFs = 8.0
    var cols = 10, rows = 7, mapW = 1.0, mapH = 1.0
    var mapX: [Double] = [], mapYs: [Double] = [], mapY = 0.0
    var histY = 0.0, histH = 0.0, histW = 0.0
    var scale: (x: Double, y: Double, w: Double)? = nil
    var metrics: (x: Double, y: Double, w: Double, rowH: Double, yMax: Double)? = nil
    var resid: (x: Double, y: Double, w: Double, h: Double)? = nil
    var textY = 0.0, scenesY = 0.0
}

/* expo(v, d): mantissa.toFixed(d) + 'e' + exponent */
private func expo(_ v: Double, _ d: Int = 1) -> String {
    if !(v > 0) { return "0" }
    let e = Int(floor(log10(v)))
    return PL.toFixed(v / pow(10, Double(e)), d) + "e" + String(e)
}
private func expoKey(_ v: Double) -> Int {
    if !(v > 0) { return -1_000_000_000 }
    let e = Int(floor(log10(v)))
    return e * 1000 + iround((v / pow(10, Double(e))) * 10)
}

final class DiffPanel: Panel {
    var fps: Double { 30 }

    private var api: PanelAPI!
    private var cv: Canvas!
    private var ctx: Ctx!
    private var L: DLayout? = nil
    private var live = -1, liveAgent = -1
    private var paper = -1
    private var scene: Scene? = nil, prevScene: Scene? = nil
    private var wipe = 1.0
    private var A = 0.4, l2 = 3e-3
    private var ref: [Float] = [], imp: [Float] = [], dif: [Float] = [], mag: [Float] = []
    private let hist = Series(240, 3e-3)
    private var histAcc = 0.0
    private var foot = "", lastReal = 0.0
    private var hover: (i: Int, j: Int)? = nil
    private var t = 0.0
    private var mc: [Bitmap?] = [nil, nil, nil]
    private var bg = Color(hex: "#101010")
    private var blobSeed = 0.0, dmax = 0.02
    private var footFit = 0, footPi = -1, footM = -1
    private var footL = "schematic fields · ", footShowR = true
    private var linkHot = false, linkA = 0.0, linkShown = -1.0
    private var kick = 0.0
    private var hlo: Double? = nil, hhi: Double? = nil
    private var metaSc = -1, metaEx = "", metaW = -1.0, metaX: Bool? = nil
    private var DPR = 2.0
    // scratch (reused)
    private var EXB = [Double](repeating: 0, count: 6 * MAXC), EYB = [Double](repeating: 0, count: 6 * MAXC)
    private var WSX = [Double](repeating: 0, count: 4 * MAXC), WCY = [Double](repeating: 0, count: 4 * MAXC)
    private var CUR: [Float] = [], PRV: [Float] = []
    private var csR = [Double](repeating: 0, count: MAXC), csI = [Double](repeating: 0, count: MAXC), csD = [Double](repeating: 0, count: MAXC)
    /* expo(v, 1) / 'L2 ' + expo(v) memoised on the digits they print (l2 changes every frame, the text rarely) */
    private var EXPC: [Int: String] = [:], L2C: [Int: String] = [:], L2W: [String: Double] = [:]
    private var thumbs: [Int: Bitmap] = [:]
    private var scenesHead = (key: -1, w: -1.0, s: "")

    private let c124 = Color(r255: 124, g255: 124, b255: 124), c176 = Color(r255: 176, g255: 176, b255: 176), c110 = Color(r255: 110, g255: 110, b255: 110)
    private let cCross = Color(1, 1, 1, 0.9), cBand = Color(1, 1, 1, 0.06), cRule = Color(1, 1, 1, 0.08), cCd = Color(hex: "#cdcdcd")
    private let cf0 = Color(hex: "#f0f0f0"), c8a = Color(hex: "#8a8a8a"), c33 = Color(hex: "#333333")

    // ------------------------------------------------------------ context: which paper is being compared
    /* selection (contract): PL.stage.selected is the single source of truth and persists until
       cleared; PL.selected() falls back to the bus when the stage is not running */
    private func selPaper() -> Int { PL.selected() }
    private func shownPaper() -> Int {
        let sp = selPaper()
        return sp >= 0 && sp < PL.sim.papers.count ? sp : live
    }
    private func pickLive() {
        let sim = PL.sim!
        if let a = sim.agents.first(where: { $0.role == "review" && $0.state != "idle" && $0.paper >= 0 }) { live = a.paper; liveAgent = a.i; return }
        var best: Paper? = nil
        for x in sim.papers where x.result != nil { if best == nil || x.touched > best!.touched { best = x } }
        let p = best ?? sim.papers[0]
        live = p.i; liveAgent = -1
    }
    private func setPaper(_ i: Int) {
        if i == paper || i < 0 { return }
        let p = PL.sim.papers[i]
        let sc = p.scene
        paper = i
        if scene == nil || scene!.s != sc {
            prevScene = scene
            scene = Scene(sc)
            wipe = prevScene != nil ? 0 : 1
        }
        blobSeed = (Double(i) * 0.37).truncatingRemainder(dividingBy: 1)
    }
    private func targetA() -> Double {
        let sim = PL.sim!
        guard paper >= 0 && paper < sim.papers.count else { return 0.3 }
        let p = sim.papers[paper]
        let a: Agent? = p.agent >= 0 ? sim.agents[p.agent] : nil
        if let a = a, a.role == "review" { return lerp(0.85, 0.3, clamp(a.progress)) } // converging while checked
        if p.result == "review" { return 0.92 }
        if p.result == "match" { return 0.2 }
        return 0.45
    }
    private func targetL2() -> Double {
        let sim = PL.sim!
        guard paper >= 0 && paper < sim.papers.count else { return 3e-3 }
        let p = sim.papers[paper]
        let a: Agent? = p.agent >= 0 ? sim.agents[p.agent] : nil
        if let a = a, a.role == "review" { return pow(10, lerp(-1.5, log10(p.residual), clamp(a.progress))) }
        return p.residual
    }

    // ------------------------------------------------------------ field evaluation
    private func sceneGrid(_ sc: Scene, _ t: Double, _ cols: Int, _ rows: Int, _ out: inout [Float]) {
        let nb = min(6, sc.blobs.count), nw = min(4, sc.waves.count)
        for b in 0..<nb {
            let B = sc.blobs[b]
            let cx = B.x + B.ax * sin(t * B.wx + B.p), cy = B.y + B.ay * sin(t * B.wy + B.p * 1.7)
            for i in 0..<cols { let dx = (Double(i) + 0.5) / Double(cols) - cx; EXB[b * MAXC + i] = B.a * exp(-(dx * dx) / B.s2) }
            for j in 0..<rows { let dy = (Double(j) + 0.5) / Double(rows) - cy; EYB[b * MAXC + j] = exp(-(dy * dy) / B.s2) }
        }
        for k in 0..<nw {
            let W = sc.waves[k]
            for i in 0..<cols { WSX[k * MAXC + i] = W.a * sin(W.kx * ((Double(i) + 0.5) / Double(cols)) + W.p + t * W.w) }
            for j in 0..<rows { WCY[k * MAXC + j] = cos(W.ky * ((Double(j) + 0.5) / Double(rows)) - t * W.w * 0.7) }
        }
        let base = sc.base
        for j in 0..<rows {
            for i in 0..<cols {
                var v = base
                for b in 0..<nb { v += EXB[b * MAXC + i] * EYB[b * MAXC + j] }
                for k in 0..<nw { v += WSX[k * MAXC + i] * WCY[k * MAXC + j] }
                out[j * cols + i] = Float(v < 0 ? 0 : v > 1 ? 1 : v)
            }
        }
    }
    private func evaluate(_ t: Double) {
        let L = self.L!
        let cols = L.cols, rows = L.rows
        let N = cols * rows
        if ref.count != N { ref = [Float](repeating: 0, count: N); imp = ref; dif = ref; mag = ref }
        if CUR.count < N { CUR = [Float](repeating: 0, count: N); PRV = CUR }
        guard let sc = scene else { return }
        let ps = prevScene
        let A = self.A
        sceneGrid(sc, t, cols, rows, &CUR)
        if let ps = ps { sceneGrid(ps, t, cols, rows, &PRV) }
        // the local difference blob drifts on a slow Lissajous path
        let bs = blobSeed
        let cx = 0.55 + 0.27 * sin(t * 0.13 + bs * TAU), cy = 0.5 + 0.26 * sin(t * 0.17 + 1.3 + bs * 4)
        let rx = 0.13 + 0.035 * sin(t * 0.41), ry = 0.17 + 0.04 * cos(t * 0.33)
        let wipeRow = wipe * Double(rows + 3) - 1.5
        let tq = Int(floor(t * 3)), seed = UInt32(truncatingIfNeeded: tq + paper * 97)
        let seedMul = seed &* 0x27d4eb2d
        var mx = 0.0
        for j in 0..<rows {
            let y = (Double(j) + 0.5) / Double(rows)
            var wmix = 1.0
            if ps != nil { wmix = wipeRow - Double(j); wmix = wmix < 0 ? 0 : wmix > 1 ? 1 : wmix }
            for i in 0..<cols {
                let x = (Double(i) + 0.5) / Double(cols)
                let k = j * cols + i
                var v = Double(CUR[k])
                if wmix < 1 { let pv = Double(PRV[k]); v = pv + (v - pv) * wmix }
                let dx = (x - cx) / rx, dy = (y - cy) / ry
                let g = exp(-(dx * dx + dy * dy)) * (0.78 + 0.22 * sin(9 * x + 7 * y + 1.3 * t))
                // tiny numerical speckle: implementations never match bit-for-bit
                var h = (UInt32(truncatingIfNeeded: k) ^ seedMul) &* 0x85ebca6b; h ^= h >> 13; h = h &* 0xc2b2ae35; h ^= h >> 16
                let nz = (Double(h) / 4294967296 - 0.5) * 0.016 * (0.3 + A)
                let d = A * g
                var iv = v * (1 - 0.32 * d) - 0.05 * d + nz
                iv = iv < 0 ? 0 : iv > 1 ? 1 : iv
                ref[k] = Float(v); imp[k] = Float(iv); dif[k] = Float(iv - v); mag[k] = Float(d)
                let ad = iv - v < 0 ? v - iv : iv - v
                if ad > mx { mx = ad }
            }
        }
        dmax = max(0.02, mx)
    }

    // ------------------------------------------------------------ layout
    private func layout() {
        let w = cv.w, h = cv.h, ex = api.expanded, dpr = cv.dpr
        let snap = { (v: Double) -> Double in jsRound(v * dpr) / dpr }
        let portrait = ex && (w < 560 || w / h < 0.8)
        let L = DLayout()
        L.ex = ex; L.w = w; L.h = h; L.portrait = portrait
        var slotW: Double
        bg = ex ? Color(hex: "#0e0e0e") : PL.C.panel
        if portrait {
            // REF | IMPL on top, column means, then DIFF | colour scale + metrics, history, scenes
            L.lab = 14; L.gap = 14; L.maps = 3; L.labFs = 9
            slotW = (w - L.gap) / 2
            let gx = fitGrid(slotW, 8, 14, 40, dpr), gy = fitGrid(clamp(slotW * 0.64, 70, h * 0.2), 7, 10, 30, dpr)
            L.cols = gx.n; L.rows = gy.n; L.mapW = gx.size; L.mapH = gy.size
            L.mapX = [0, snap(w - L.mapW), 0]
            let y0 = snap(L.lab + 4)
            L.histY = y0 + L.mapH + 22; L.histH = 34; L.histW = w
            let dY = snap(L.histY + L.histH + 26)
            L.mapYs = [y0, y0, dY]
            L.scale = (L.mapX[1], dY, L.mapW)
            L.metrics = (L.mapX[1], dY + 52, L.mapW, 15, h)
            let mEnd = L.metrics!.y + 9 * L.metrics!.rowH
            // the residual history takes whatever the scene thumbnails (2 rows, ~0.62 aspect) leave over
            let tw7 = (w - 48) / 7, scenesH = 10 + 2 * (tw7 * 0.62 + 26) + 8
            let rY = max(mEnd, dY + L.mapH + 14) + 14
            L.resid = (0, rY, w, clamp(h - rY - 30 - 46 - scenesH, 48, 170))
            L.textY = L.resid!.y + L.resid!.h + 30
            L.scenesY = L.textY + 46
        } else if ex {
            L.lab = 16; L.gap = 18
            L.maps = 3
            slotW = (w - L.gap * 2) / 3
            let mh = clamp(min(h * 0.52, slotW * 0.62), 120, h - 220)
            let gx = fitGrid(slotW, 10, 20, 56, dpr), gy = fitGrid(mh, 9, 12, 34, dpr)
            L.cols = gx.n; L.rows = gy.n; L.mapW = gx.size; L.mapH = gy.size
            let y0 = snap(L.lab + 4)
            L.mapYs = [y0, y0, y0]
            L.histY = y0 + L.mapH + 34; L.histH = clamp(h * 0.14, 50, 110)
            L.textY = L.histY + L.histH + 30
            L.scenesY = L.textY + 56
            L.labFs = 9
        } else {
            // deck: labels and caption never below 7 px; the maps take what is left
            L.lab = clamp(h * 0.09, 9, 11); L.gap = clamp(w * 0.04, 6, 14)
            L.maps = 2
            slotW = (w - L.gap) / 2
            L.capFs = clamp(h * 0.075, 7, 8.5)
            let textH = L.capFs + 3, histH = clamp(h * 0.14, 9, 18)
            let y0 = snap(L.lab + 3)
            L.mapYs = [y0, y0]
            let mh = max(20, h - y0 - 4 - histH - 5 - textH)
            let gx = fitGrid(slotW, 5.2, 10, 30, dpr), gy = fitGrid(mh, 4.3, 7, 22, dpr)
            L.cols = gx.n; L.rows = gy.n; L.mapW = gx.size; L.mapH = gy.size
            // whatever the integer pitch leaves over goes to the histogram, which ends where the text starts
            L.histY = y0 + L.mapH + 4; L.histH = max(histH, h - textH - 5 - L.histY)
            L.textY = h - 1.5
            L.labFs = clamp(L.lab * 0.78, 7, 8.5)
        }
        if !portrait {
            // maps flush left / right; the integer-pitch remainder widens the gutters
            let gapR = L.maps > 1 ? (w - Double(L.maps) * L.mapW) / Double(L.maps - 1) : 0
            L.mapX = []
            for k in 0..<L.maps { L.mapX.append(snap(Double(k) * (L.mapW + gapR))) }
            L.histW = ex ? L.mapX[1] + L.mapW : w
        }
        L.mapY = L.mapYs[0]
        self.L = L
        footFit = 0
    }

    // ------------------------------------------------------------ drawing
    private func expoC(_ v: Double) -> String { let k = expoKey(v); if let s = EXPC[k] { return s }; let s = expo(v); EXPC[k] = s; return s }
    private func l2Str(_ v: Double) -> String { let k = expoKey(v); if let s = L2C[k] { return s }; let s = "L2 " + expo(v); L2C[k] = s; return s }

    /* cell colours (r, g, b) for the map bitmaps ('| 0' truncation like the packed ImageData) */
    @inline(__always) private func b8(_ v: Double) -> UInt8 { UInt8(clamping: Int(v)) }
    @inline(__always) private func cellRGB(_ kind: Int, _ k: Int) -> (UInt8, UInt8, UInt8) {
        if kind == 2 {
            let s = clamp(Double(dif[k]) / dmax, -1, 1)
            let a = pow(abs(s), 0.8)
            let c = s >= 0 ? LAV : PINK // impl brighter -> lavender, darker -> pink
            return (b8(24 + (c[0] - 24) * a), b8(24 + (c[1] - 24) * a), b8(24 + (c[2] - 24) * a))
        }
        let v = Double(kind == 0 ? ref[k] : imp[k])
        let g = jsRound(30 + 222 * pow(v, 0.95))
        if kind == 0 { return (b8(g), b8(g), b8(g)) }
        let d = pow(clamp(Double(mag[k]) * 1.45), 0.85)
        if d < 0.03 { return (b8(g), b8(g), b8(g)) }
        let br = 0.45 + 0.55 * (g / 248)
        return (b8(lerp(g, min(255, PINK[0] * br + 22), d)), b8(lerp(g, PINK[1] * br * 0.82, d)), b8(lerp(g, PINK[2] * br * 0.86, d)))
    }
    /* one texel per cell, scaled up without smoothing, then the gaps are cut back in with the
       panel colour: a dot grid in ~2·(cols+rows) draw calls instead of cols·rows */
    private func mapCanvas(_ kind: Int) -> Bitmap {
        let cols = L!.cols, rows = L!.rows
        var m = mc[kind]
        if m == nil || m!.width != cols || m!.height != rows { m = Bitmap(cols, rows); mc[kind] = m }
        let bm = m!
        let n = cols * rows
        bm.data.withUnsafeMutableBufferPointer { px in
            for k in 0..<n {
                let (r, g, b) = cellRGB(kind, k)
                let o = k * 4
                px[o] = r; px[o + 1] = g; px[o + 2] = b; px[o + 3] = 255
            }
        }
        bm.markDirty()
        return bm
    }
    @inline(__always) private func snap(_ v: Double) -> Double { jsRound(v * DPR) / DPR }   // device-pixel snap (DPR set per frame)
    private func cutGaps(_ x0: Double, _ y0: Double, _ w: Double, _ h: Double, _ cols: Int, _ rows: Int, _ fill: Double) {
        // gaps trail each cell: cell i keeps [i·p, i·p + p·fill), so every cell has the same size
        let dpr = DPR
        let px = w / Double(cols), py = h / Double(rows)
        let cw = max(1 / dpr, snap(px * fill)), ch = max(1 / dpr, snap(py * fill))
        ctx.fillStyle = bg
        for i in 0..<cols {
            let a = snap(x0 + Double(i) * px) + cw, b = i == cols - 1 ? x0 + w + 1 : snap(x0 + Double(i + 1) * px)
            if b > a { ctx.fillRect(a, y0 - 1, b - a, h + 2) }
        }
        for j in 0..<rows {
            let a = snap(y0 + Double(j) * py) + ch, b = j == rows - 1 ? y0 + h + 1 : snap(y0 + Double(j + 1) * py)
            if b > a { ctx.fillRect(x0 - 1, a, w + 2, b - a) }
        }
        // texel edges that do not fall on a device pixel can leave a sliver at the left/top
        ctx.fillRect(x0 - 2, y0 - 2, w + 4, 2)
        ctx.fillRect(x0 - 2, y0 - 2, 2, h + 4)
    }
    private func drawMap(_ kind: Int, _ x0: Double, _ y0: Double) {
        let L = self.L!
        let cols = L.cols, rows = L.rows, mapW = L.mapW, mapH = L.mapH
        let px = mapW / Double(cols), py = mapH / Double(rows)
        let fill = L.ex ? 0.8 : 0.76
        let dx = jsRound(x0 * cv.dpr) / cv.dpr, dy = jsRound(y0 * cv.dpr) / cv.dpr
        ctx.imageSmoothingEnabled = false
        ctx.drawImage(mapCanvas(kind), dx, dy, mapW, mapH)
        cutGaps(dx, dy, mapW, mapH, cols, rows, fill)
        // inspector crosshair
        if let hv = hover {
            let i = Double(hv.i), j = Double(hv.j)
            ctx.strokeStyle = cCross
            ctx.lineWidth = 1
            ctx.strokeRect(snap(x0 + i * px) + 0.5, snap(y0 + j * py) + 0.5, snap(px) - 1, snap(py) - 1)
            ctx.fillStyle = cBand
            ctx.fillRect(x0, y0 + j * py, mapW, py)
            ctx.fillRect(x0 + i * px, y0, px, mapH)
        }
    }
    private func columnStats() {
        let L = self.L!
        let cols = L.cols, rows = L.rows
        for i in 0..<cols {
            var a = 0.0, b = 0.0, d = 0.0
            for j in 0..<rows { let k = j * cols + i; a += Double(ref[k]); b += Double(imp[k]); d += Double(mag[k]) }
            // Float32Array storage, like the web build
            csR[i] = Double(Float(a / Double(rows))); csI[i] = Double(Float(b / Double(rows))); csD[i] = Double(Float(d / Double(rows)))
        }
    }
    private func drawHist() {
        let L = self.L!
        let cols = L.cols, mapW = L.mapW
        let y1 = L.histY + L.histH
        let px = mapW / Double(cols)
        let bw = max(1, px * 0.8)
        let dpr = DPR
        // shared, slowly adapting range for both profiles: the skyline keeps its relief whatever the scene's mean
        var lo = 1.0, hi = 0.0
        for i in 0..<cols { lo = min(lo, csR[i], csI[i]); hi = max(hi, csR[i], csI[i]) }
        if hlo == nil { hlo = lo; hhi = hi }
        hlo = lerp(hlo!, lo, 0.08); hhi = lerp(hhi!, hi, 0.08)
        let span = max(0.08, hhi! - hlo!), base = hlo! - span * 0.22
        for m in 0..<2 {
            let x0 = L.mapX[m]
            for i in 0..<cols {
                let v = clamp(((m == 0 ? csR[i] : csI[i]) - base) / (span * 1.22))
                let hh = max(1, v * L.histH * 0.72)
                let x = snap(x0 + Double(i) * px + (px - bw) / 2)
                ctx.fillStyle = PL.rgba(cCd, 0.5 + 0.4 * v)
                ctx.fillRect(x, snap(y1 - hh), snap(bw), snap(hh))
                if m == 1 && csD[i] > 0.01 {
                    let cap = min(L.histH * 0.27, csD[i] * L.histH * 1.8)
                    ctx.fillStyle = PL.rgba(PL.C.pink, clamp(0.35 + csD[i] * 2.5, 0, 0.95))
                    ctx.fillRect(x, snap(y1 - hh - cap - 1), snap(bw), snap(cap))
                }
            }
        }
        ctx.fillStyle = cRule
        ctx.fillRect(0, snap(y1) + 0.5, L.ex ? L.histW : L.w, 1 / dpr)
    }

    private func draw() {
        let L = self.L!
        let sim = PL.sim!
        let p: Paper? = paper >= 0 && paper < sim.papers.count ? sim.papers[paper] : nil
        ctx.clearRect(0, 0, L.w, L.h)
        ctx.textBaseline = .alphabetic
        ctx.textAlign = .left
        // map labels
        ctx.font = PL.font(L.labFs, 500); ctx.letterSpacing = L.labFs * 0.09
        // labels + caption width measured once per layout
        if L.labs == nil {
            var labs = ["REFERENCE", "IMPLEMENTATION", "DIFFERENCE  Δ = impl − ref"]
            if ctx.measureText(labs[1]).width > L.mapW + 2 { labs[0] = "REF"; labs[1] = "IMPL" }
            if ctx.measureText(labs[2]).width > L.mapW + 2 { labs[2] = "DIFF  Δ = impl − ref" }
            L.labs = labs
        }
        let labs = L.labs!
        for k in 0..<L.maps {
            let hot = k == 1 ? clamp(A - 0.3) : 0
            ctx.fillStyle = k == 1 && hot > 0
                ? Color(r255: floor(lerp(124, 233, hot)), g255: floor(lerp(124, 165, hot)), b255: floor(lerp(124, 176, hot)))
                : c124
            ctx.fillText(labs[k], L.mapX[k], L.mapYs[k] - (L.ex ? 5 : 4))
        }
        ctx.letterSpacing = 0
        for k in 0..<L.maps { drawMap(k, L.mapX[k], L.mapYs[k]) }
        columnStats()
        drawHist()
        // caption
        let capF = L.ex ? 10 : L.capFs
        ctx.font = PL.font(capF, 700); ctx.letterSpacing = capF * 0.07
        ctx.fillStyle = c176
        ctx.fillText("SAME INPUT / LOCAL DIFFERENCE", 0, L.textY)
        if L.capW == nil { L.capW = ctx.measureText("SAME INPUT / LOCAL DIFFERENCE").width }
        let capW = L.capW!
        ctx.letterSpacing = 0
        if !L.ex {
            ctx.font = PL.font(L.capFs, 400)
            ctx.textAlign = .right
            let bad = p != nil && (p!.result == "review" || l2 > 2.5e-3)
            ctx.fillStyle = bad ? PL.C.pink : c110
            let l2s = l2Str(l2)
            var l2w = L2W[l2s]
            if l2w == nil { l2w = ctx.measureText(l2s).width; L2W[l2s] = l2w }
            if L.w - capW - 8 > l2w! { ctx.fillText(l2s, L.w, L.textY) }
            ctx.textAlign = .left
        } else {
            drawExpanded(p)
        }
    }

    private func drawExpanded(_ p: Paper?) {
        let L = self.L!
        let sim = PL.sim!
        // colour scale under the DIFF map (portrait: beside it)
        let x0 = L.scale?.x ?? L.mapX[2], y0 = L.scale?.y ?? L.mapY + L.mapH + 12, w = L.mapW
        let steps = 64
        for k in 0..<steps {
            let s = (Double(k) / Double(steps - 1)) * 2 - 1
            let a = pow(abs(s), 0.8), c = s >= 0 ? LAV : PINK
            ctx.fillStyle = Color(r255: floor(24 + (c[0] - 24) * a), g255: floor(24 + (c[1] - 24) * a), b255: floor(24 + (c[2] - 24) * a))
            ctx.fillRect(x0 + (Double(k) / Double(steps)) * w, y0, w / Double(steps) + 0.5, 6)
        }
        ctx.font = PL.font(8.5, 400); ctx.fillStyle = Color(1, 1, 1, 0.45)
        let dm = PL.toFixed(dmax, 3)
        ctx.fillText("−" + dm, x0, y0 + 18)
        ctx.textAlign = .center; ctx.fillText("0", x0 + w / 2, y0 + 18)
        ctx.textAlign = .right; ctx.fillText("+" + dm, x0 + w, y0 + 18)
        ctx.textAlign = .left
        ctx.fillStyle = Color(1, 1, 1, 0.3)
        ctx.fillText("impl darker", x0, y0 + 30); ctx.textAlign = .right; ctx.fillText("impl brighter", x0 + w, y0 + 30); ctx.textAlign = .left
        // histogram labels
        ctx.font = PL.font(8.5, 500); ctx.letterSpacing = 8.5 * 0.08; ctx.fillStyle = Color(1, 1, 1, 0.4)
        ctx.fillText(L.portrait ? "COL MEAN · REF" : "COLUMN MEAN · REFERENCE", L.mapX[0], L.histY - 8)
        ctx.fillText(L.portrait ? "COL MEAN · IMPL" : "COLUMN MEAN · IMPLEMENTATION", L.mapX[1], L.histY - 8)
        ctx.letterSpacing = 0
        // legend for the pink caps: at the right of the IMPL histogram's title (portrait: under the histogram)
        let lgX = L.portrait ? L.mapX[1] : L.mapX[1] + L.mapW - 92, lgY = L.portrait ? L.histY + L.histH + 14 : L.histY - 8
        ctx.fillStyle = PL.C.pink; ctx.fillRect(lgX, lgY - 6, 6, 6)
        ctx.font = PL.font(8.5, 400); ctx.fillStyle = Color(r255: 233, g255: 165, b255: 176, a: 0.8)
        ctx.fillText("local Δ share", lgX + 10, lgY)
        ctx.font = PL.font(9, 400); ctx.fillStyle = Color(1, 1, 1, 0.35)
        ctx.fillText(L.portrait ? "schematic fields · same seed / input / resolution" : "schematic fields · same seed, same input, same resolution", 0, L.textY + 16)

        drawScenes(p)
        // metrics block (right column under the colour scale)
        let mx0 = L.metrics?.x ?? L.mapX[2], my = L.metrics?.y ?? y0 + 48, rowH = L.metrics?.rowH ?? 17
        let l2 = self.l2, linf = l2 * (2.6 + 0.6 * A)
        let psnr = 20 * log10(1 / max(1e-9, linf))
        let ssim = clamp(1 - 0.18 * A * A - l2 * 4, 0, 1)
        let a: Agent? = p != nil && p!.agent >= 0 ? sim.agents[p!.agent] : nil
        let m: Method? = p != nil ? sim.methods[p!.method] : nil
        let rows: [(String, String, Double)] = [
            ("PAPER", p != nil ? "\(p!.id) v\(p!.version)" : "—", 0.85),
            ("METHOD", m != nil ? "\(m!.id) \(DATA.METHODS[m!.i])" : "—", 0.7),
            ("SCENE", p != nil ? "\(PL.pad(p!.scene + 1)) / 28" : "—", 0.7),
            ("CHECKED BY", a != nil ? "A\(PL.pad(a!.i + 1)) \(a!.role) \(iround(a!.progress * 100))%" : selPaper() == paper ? "selected" : "idle", 0.6),
            ("L2", expo(l2, 2), l2 > 2.5e-3 ? -1 : 0.95),
            ("L∞", expo(linf, 2), 0.7),
            ("PSNR", PL.toFixed(psnr, 1) + " dB", 0.7),
            ("SSIM", PL.toFixed(ssim, 4), 0.7),
            ("STATUS", p != nil ? (p!.result ?? p!.status) : "—", p != nil && p!.result == "review" ? -1 : p != nil && p!.result == "match" ? -2 : 0.6),
        ]
        var y = my
        let fK = PL.font(8.5, 500), fV = PL.font(L.portrait ? 9.5 : 10.5, 500)
        for (k, v, al) in rows {
            if !L.portrait && y > L.h - 70 { break }
            ctx.font = fK; ctx.letterSpacing = 8.5 * 0.08; ctx.fillStyle = Color(1, 1, 1, 0.38)
            ctx.fillText(k, mx0, y); ctx.letterSpacing = 0
            ctx.font = fV; ctx.textAlign = .right
            ctx.fillStyle = al == -1 ? PL.C.pink : al == -2 ? PL.C.green : Color(1, 1, 1, Float(al))
            var vs = v
            while vs.count > 4 && ctx.measureText(vs).width > w - ctx.measureText(k).width - 14 { vs = vs.slice(0, -2) + "…" }
            ctx.fillText(vs, mx0 + w, y); ctx.textAlign = .left
            y += rowH
        }
        // residual history (log) vs. the assert threshold from the workspace
        let R = L.resid
        let hx = R?.x ?? mx0, hy = R?.y ?? y + 6, hw = R?.w ?? w
        let hh = R?.h ?? max(30, L.h - hy - 22)
        if hh > 24 {
            let lo = -5.5, hi = -1.0
            func Y(_ v: Double) -> Double { hy + hh - ((log10(max(1e-6, v)) - lo) / (hi - lo)) * hh }
            // decade labels live in a gutter at the right, so the newest samples never run under them
            ctx.font = PL.font(8, 400)
            let gut = ceil(ctx.measureText("1e-5").width) + 8, pw = hw - gut
            ctx.fillStyle = Color(1, 1, 1, 0.03); ctx.fillRect(hx, hy, pw, hh)
            ctx.textAlign = .right
            for e in -5...(-1) {
                let gy = jsRound(Y(pow(10, Double(e)))) + 0.5
                ctx.fillStyle = Color(1, 1, 1, 0.06); ctx.fillRect(hx, gy, pw, 1)
                ctx.fillStyle = Color(1, 1, 1, 0.3); ctx.fillText(DiffPanel.decade[e + 5], hx + hw, gy + 3)
            }
            ctx.textAlign = .left
            let ty = Y(2.5e-3)
            ctx.fillStyle = Color(r255: 233, g255: 165, b255: 176, a: 0.45)
            var x = hx
            while x < hx + pw { ctx.fillRect(x, ty, min(3, hx + pw - x), 1); x += 6 }
            ctx.font = PL.font(8, 400); ctx.fillStyle = Color(r255: 233, g255: 165, b255: 176, a: 0.7)
            ctx.fillText("assert r < 2.5e-3", hx + 4, ty - 4)
            ctx.beginPath()
            let H = hist
            for k in 0..<H.n {
                let xx = hx + (Double(k) / Double(H.n - 1)) * (pw - 3), yy = Y(H.get(k))
                if k > 0 { ctx.lineTo(xx, yy) } else { ctx.moveTo(xx, yy) }
            }
            ctx.strokeStyle = Color(1, 1, 1, 0.75); ctx.lineWidth = 1; ctx.stroke()
            // live head
            let ly = Y(H.last())
            ctx.fillStyle = H.last() > 2.5e-3 ? PL.C.pink : cf0
            ctx.fillRect(hx + pw - 5, ly - 2, 4, 4)
            ctx.font = PL.font(8, 400); ctx.fillStyle = Color(1, 1, 1, 0.35)
            ctx.fillText("L2 · last 24 s · log", hx, hy + hh + 12)
        }
        // cell inspector line
        if let hv = hover {
            let k = hv.j * L.cols + hv.i
            if hv.i < L.cols && hv.j < L.rows && k < ref.count {
                ctx.font = PL.font(10, 400); ctx.fillStyle = Color(1, 1, 1, 0.85)
                let sp = L.portrait ? " " : "   "
                let dv = Double(dif[k])
                let s = "cell (\(PL.pad(hv.i, 2)), \(PL.pad(hv.j, 2)))\(sp)ref \(PL.toFixed(Double(ref[k]), 3))\(sp)impl \(PL.toFixed(Double(imp[k]), 3))\(sp)Δ \((dv >= 0 ? "+" : "−") + PL.toFixed(abs(dv), 4))"
                ctx.fillText(s, 0, L.textY + 34)
            }
        }
    }
    private static let decade = ["1e-5", "1e-4", "1e-3", "1e-2", "1e-1"]
    private static let pads: [String] = (0...28).map { PL.pad($0) }
    private static let stateWord = ["—", "partial", "match", "mismatch"]

    /* expanded: the method's 14 reference scenes as thumbnails, state from PL.sim.methods[m].kind */
    private func thumb(_ sceneIdx: Int) -> Bitmap {
        if let t = thumbs[sceneIdx] { return t }
        let sc = Scene(sceneIdx), cols = 12, rows = 8
        let bm = Bitmap(cols, rows)
        for j in 0..<rows {
            for i in 0..<cols {
                let a = Float(sc.val((Double(i) + 0.5) / Double(cols), (Double(j) + 0.5) / Double(rows), 40))   // Float32Array
                let g = UInt8(clamping: Int(jsRound(30 + 200 * Double(a))))
                let o = (j * cols + i) * 4
                bm.data[o] = g; bm.data[o + 1] = g; bm.data[o + 2] = g; bm.data[o + 3] = 255
            }
        }
        bm.markDirty()
        thumbs[sceneIdx] = bm
        return bm
    }
    private func drawScenes(_ p: Paper?) {
        let L = self.L!
        guard let p = p else { return }
        let m = PL.sim.methods[p.method]
        let x0 = 0.0, y0 = L.scenesY, w = L.histW
        let avail = L.h - y0 - (L.portrait ? 6 : 30)
        if avail < 50 { return }
        // the paper's scene decides which half of the 28 reference scenes is shown; each tile's state
        // comes from the method's index cell, which covers the scene pair (s, s + 14)
        let off = p.scene >= 14 ? 14 : 0
        ctx.font = PL.font(8.5, 500); ctx.letterSpacing = 8.5 * 0.08; ctx.fillStyle = Color(1, 1, 1, 0.4)
        let key = m.i * 100 + off
        if scenesHead.key != key || scenesHead.w != w {
            let head = "\(m.id) · REFERENCE SCENES \(PL.pad(off + 1))–\(PL.pad(off + 14))"
            let tail = " · STATE PER PAIR (s, s+14)"
            scenesHead = (key, w, head + (ctx.measureText(head + tail).width <= w ? tail : ""))
        }
        ctx.fillText(scenesHead.s, x0, y0)
        ctx.letterSpacing = 0
        let n = 14, dpr = cv.dpr
        let snap = { (v: Double) -> Double in jsRound(v * dpr) / dpr }
        // integer device-pixel pitch for the 12 x 8 thumbnail grids (no moire), remainder to the gutters
        let half = Double(n / 2)
        let tw0 = (w - 8 * (half - 1)) / half
        let tw = (floor((tw0 * dpr) / 12) * 12) / dpr
        let th = (floor((min((avail - 40) / 2, tw * 0.62) * dpr) / 8) * 8) / dpr
        let gap = (w - tw * half) / (half - 1)
        let cur = p.scene % 14
        for k in 0..<n {
            let col = k % 7, row = k / 7
            let x = snap(x0 + Double(col) * (tw + gap)), y = snap(y0 + 10 + Double(row) * (th + 26))
            let T = thumb(k + off)
            let kind = m.kind[k]
            ctx.imageSmoothingEnabled = false
            ctx.globalAlpha = kind == 0 ? 0.35 : 1
            ctx.drawImage(T, x, y, tw, th)
            ctx.globalAlpha = 1
            cutGaps(x, y, tw, th, 12, 8, 0.72)
            let c = kind == 2 ? PL.C.green : kind == 3 ? PL.C.pink : kind == 1 ? c8a : c33
            let fl = m.flash[k]
            ctx.fillStyle = c; ctx.globalAlpha = 0.55 + 0.45 * fl
            ctx.fillRect(x, y + th + 3, tw, 2)
            ctx.globalAlpha = 1
            ctx.font = PL.font(8.5, k == cur ? 700 : 400)
            ctx.fillStyle = k == cur ? cf0 : Color(1, 1, 1, 0.45)
            ctx.fillText(DiffPanel.pads[k + 1 + off], x, y + th + 15)
            // the state word only when the tile is wide enough (the coloured bar above carries it anyway)
            if tw >= 64 {
                ctx.textAlign = .right
                ctx.fillStyle = kind == 3 ? PL.C.pink : kind == 2 ? Color(r255: 169, g255: 219, b255: 192, a: 0.8) : Color(1, 1, 1, 0.3)
                ctx.fillText(DiffPanel.stateWord[kind], x + tw, y + th + 15)
                ctx.textAlign = .left
            }
            if k == cur { ctx.strokeStyle = Color(1, 1, 1, 0.85); ctx.lineWidth = 1; ctx.strokeRect(x - 2.5, y - 2.5, tw + 5, th + 5) }
        }
    }

    // ------------------------------------------------------------ footer: "schematic fields · inspect source" | "P12 · M05"
    /* flex row, space-between, 8px gap; the left part is faint with a clickable link, the tag is dim */
    private let LINK = "inspect source"
    private func footMetrics() -> (fs: Double, sp: Double) { let fs = api.footSize; return (fs, fs * 0.03) }
    private func footWidth(_ s: String) -> Double { let (fs, sp) = footMetrics(); return ctx.textWidth(s, PL.font(fs, 400), sp) }
    private func fitFoot() {
        // the caption wins: drop the paper/method tag when both don't fit on one line
        footFit = 1
        footShowR = true
        let W = api.bodyW
        footL = "schematic fields · "
        let rW = foot.isEmpty ? 0 : footWidth(foot)
        var box = W - rW - 8
        if footWidth(footL + LINK) > box + 0.25 { footShowR = false; box = W }
        if footWidth(footL + LINK) > box + 0.25 { footL = "schematic · " }
        linkShown = -1
    }
    private func updateFootRuns() {
        // .df-a:hover {color: var(--fg)} with a 0.2 s colour transition
        let e = linkA * linkA * (3 - 2 * linkA)
        if e == linkShown { return }
        linkShown = e
        let fa = PL.C.faint, fg = PL.C.fg
        let lc = Color(fa.r + (fg.r - fa.r) * Float(e), fa.g + (fg.g - fa.g) * Float(e), fa.b + (fg.b - fa.b) * Float(e), 1)
        api.footRuns = [TextRun(footL, fa), TextRun(LINK, lc)]
        api.footRight = footShowR && !foot.isEmpty ? [TextRun(foot, PL.C.dim)] : nil
    }
    private func overLink(_ x: Double) -> Bool {
        let x0 = footWidth(footL)
        return x >= x0 && x < x0 + footWidth(LINK)
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        self.api = api
        api.footPointer = true
        cv = api.canvas()
        ctx = cv.ctx
        pickLive()
        setPaper(live)
        A = targetA(); l2 = targetL2()
        for k in 0..<hist.n { hist.push(l2 * (1 + 0.06 * sin(Double(k) * 0.21))) }
        PL.bus.on(.land) { [weak self] d in if d.role == "review" { self?.live = d.paper; self?.liveAgent = d.agent } }
        PL.bus.on(.outcome) { [weak self] d in guard let s = self else { return }; if d.paper == s.paper { s.kick = d.result == "review" ? 1 : 0.4 } }
        lastReal = PL.time.real
        t = 40 + Double(paper % 7) * 3
        api.footRuns = [TextRun(footL, PL.C.faint), TextRun(LINK, PL.C.faint)]
    }

    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        if e.canvas == -2 {
            // footer row: 'inspect source' selects this paper everywhere
            switch e.kind {
            case .move: linkHot = overLink(e.x)
            case .leave: linkHot = false
            case .click: if overLink(e.x) && paper >= 0 { PL.bus.emit(Ev(.select, paper: paper, source: "diff")) }
            default: break
            }
            return
        }
        guard let L = L else { return }
        switch e.kind {
        case .move:
            hover = nil
            for k in 0..<L.maps {
                let lx = e.x - L.mapX[k], ly = e.y - L.mapYs[k]
                if lx >= 0 && ly >= 0 && lx < L.mapW && ly < L.mapH { hover = (ifloor((lx / L.mapW) * Double(L.cols)), ifloor((ly / L.mapH) * Double(L.rows))); break }
            }
        case .leave: hover = nil
        case .click:
            // click: select the compared paper everywhere (click again to clear)
            if paper >= 0 { PL.bus.emit(Ev(.select, paper: paper == selPaper() ? -1 : paper, source: "diff")) }
        default: break
        }
    }

    func expand(_ on: Bool, _ api: PanelAPI) { cv.dirty = true; api.invalidate() }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        ctx = cv.ctx
        let now = PL.time.real
        let rdt = min(0.1, max(0, now - lastReal))
        lastReal = now
        if cv.dirty || L == nil { cv.dirty = false; layout() }
        DPR = cv.dpr
        // between reviews the last compared paper stays up (live only moves on a review 'land')
        setPaper(shownPaper())
        self.t += dt * 0.9
        if wipe < 1 { wipe = min(1, wipe + rdt / 0.7) }
        if wipe >= 1 { prevScene = nil }
        // amplitude + residual follow the paper's review state; an outcome kicks it once
        var tA = targetA()
        if kick != 0 { tA = max(tA, kick); kick = max(0, kick - rdt * 0.6) }
        A = damp(A, tA + 0.05 * sin(self.t * 0.7), 2.2, rdt)
        l2 = exp(damp(log(l2), log(max(1e-6, targetL2() * (1 + 0.08 * sin(self.t * 1.7)))), 2.5, rdt))
        histAcc += dt
        if histAcc > 0.1 { histAcc = 0; hist.push(l2) }
        evaluate(self.t)
        // meta + footer
        if paper >= 0 && paper < PL.sim.papers.count {
            let p = PL.sim.papers[paper]
            // meta / footer strings are rebuilt only when what they show changes
            let ex = expoC(l2)
            if p.scene != metaSc || ex != metaEx || cv.w != metaW || api.expanded != metaX {
                metaSc = p.scene; metaEx = ex; metaW = cv.w; metaX = api.expanded
                let sc = PL.pad(p.scene + 1)
                api.metaForms = ["scene \(sc)/28 · L2 \(ex)", "scene \(sc)/28", "S\(sc)/28", "S\(sc)"]
            }
            if p.i != footPi || p.method != footM {
                footPi = p.i; footM = p.method
                let f = "\(p.id) · \(PL.sim.methods[p.method].id)"
                if f != foot { foot = f; footFit = 0 }
            }
            if footFit == 0 { fitFoot() }
        }
        linkA = linkHot ? min(1, linkA + rdt / 0.2) : max(0, linkA - rdt / 0.2)
        updateFootRuns()
        draw()
    }
}
