// =====================================================================
// ARGUS (iPad) — stage overlay (port of js/stage/overlay.js, order 50; never draws GL)
//
// The web module built DOM/SVG in #overlay (world-anchored annotations) and
// #stage-hud (screen-anchored readouts); here update() runs the same logic and
// caches geometry + strings, drawOverlay() paints it with the Canvas-2D API in
// stage-local CSS px, matching the CSS the web module injected.
//
//   1. EQUATION CALLOUTS ('annotate' {title, expr, paper, ttl})
//      #0c0c0c card, dim uppercase title, mono expression typed char by char;
//      a 1px leader (diagonal + shoulder) from a ring-marker anchored in the
//      streak field at the paper's CURRENT world angle (r 1.45..2.0, biased by
//      that sector's spectrum). Cards keep a fixed screen offset from their
//      anchor (they ride the turntable), re-solve placement when they would
//      overlap each other / the HUD / the stage edge / the ring band (5x3 sample
//      grid; the network too outside BUILD), fade over 250 ms, max 3 (2 below
//      900 px, 1 compact card below 560 px). A card carried onto the band with
//      nowhere better to go retires early. Anchor preference: a paper whose
//      dispatch visibly plugged in during the last 1.5 s ('plug'), then the
//      requested paper, then the hottest visible ones; if nothing fits the
//      request waits up to half its ttl. Landing beat: a head runs out from the
//      plug point through the band segment to the anchor (300 ms), then the
//      leader draws and the card types in.
//   2. HOVER + SELECT  pointer over rails/band/streaks -> paper under it; 1px
//      sector outline + fading wedge, tooltip card with the full record. Tap /
//      click (no drag) selects (PL.stage.selected + bus 'select'); again / empty
//      space / Esc clears. Listens to 'select' / 'hover' from panels, emits
//      'hover' on change. Selection = lock-on outline, ruler needle, label; an
//      edge pointer when the selected paper is off-screen.
//   3. HUD  top-left shot + camera readout, top-right ring mini-map (tap: fly
//      there), bottom-left legend with live per-role activity, bottom-right
//      cursor polar coords + mode + hints.
// =====================================================================
import Foundation
import CoreGraphics

private let DEG = 180 / Double.pi
private let SEG = 64
private let MAX_CALLS = 3
private let SHOULDER = 10.0      // px, horizontal elbow of the leader into the card
private let TOL = 2.5e-3         // residual tolerance (DATA.CODE `assert r < 2.5e-3`)
private let LAND_WIN = 1.5       // s: a landing this recent makes its paper the preferred anchor
private let BAND_HIT = 150.0, NET_HIT = 40.0
private let MAP = 78.0, MS = 15.6   // mini-map px, px per world unit

private struct Rc { var x = 0.0, y = 0.0, w = 0.0, h = 0.0 }
@inline(__always) private func overlapArea(_ a: Rc, _ b: Rc, _ pad: Double) -> Double {
    let w = min(a.x + a.w, b.x + b.w + pad) - max(a.x, b.x - pad)
    let h = min(a.y + a.h, b.y + b.h + pad) - max(a.y, b.y - pad)
    return w > 0 && h > 0 ? w * h : 0
}
@inline(__always) private func inRect(_ x: Double, _ y: Double, _ r: Rc, _ pad: Double) -> Bool {
    x > r.x - pad && x < r.x + r.w + pad && y > r.y - pad && y < r.y + r.h + pad
}
@inline(__always) private func moveTo(_ v: Double, _ t: Double, _ step: Double) -> Double { v < t ? min(t, v + step) : max(t, v - step) }
@inline(__always) private func degOf(_ a: Double) -> Double { ((a * DEG).truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) }
private func deg3(_ a: Double) -> String { PL.padR(PL.pad(PL.toFixed(degOf(a), 1), 5, "0"), 5) }
@inline(__always) private func hash(_ i: Int, _ s: Double) -> Double { fract(sin(Double(i) * 127.1 + s * 311.7) * 43758.5453) }
private func fx(_ v: Double, _ d: Int) -> String { PL.toFixed(v, d) }
/// Number.prototype.toExponential(d)
private func toExp(_ v: Double, _ d: Int) -> String {
    if v == 0 || !v.isFinite { return PL.toFixed(0, d) + "e+0" }
    var e = Int(floor(log10(abs(v))))
    var m = v / pow(10, Double(e))
    let k = pow(10, Double(d))
    m = (m * k).rounded(.toNearestOrAwayFromZero) / k
    if abs(m) >= 10 { m /= 10; e += 1 }
    if abs(m) < 1 { m *= 10; e -= 1 }
    return PL.toFixed(m, d) + "e" + (e < 0 ? "-" : "+") + String(abs(e))
}
/// CSS `ease` (cubic-bezier(.25,.1,.25,1))
private func cssEase(_ x: Double) -> Double {
    if x <= 0 { return 0 }
    if x >= 1 { return 1 }
    func bz(_ t: Double, _ p1: Double, _ p2: Double) -> Double { let u = 1 - t; return 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t }
    func bzD(_ t: Double, _ p1: Double, _ p2: Double) -> Double { let u = 1 - t; return 3 * u * u * p1 + 6 * u * t * (p2 - p1) + 3 * t * t * (1 - p2) }
    var t = x
    for _ in 0..<8 { let d = bzD(t, 0.25, 0.25); if abs(d) < 1e-6 { break }; t = clamp(t - (bz(t, 0.25, 0.25) - x) / d) }
    return bz(t, 0.1, 1)
}

// ------------------------------------------------------------ text metrics (CSS layout of JetBrains Mono)
/// width with `ls` CSS px of letter-spacing after every character (Chrome adds it after the last one too)
private func textW(_ s: String, _ size: Double, _ ls: Double) -> Double {
    let at = GlyphAtlas.shared!
    var w = 0.0
    for u in s.unicodeScalars {
        let v = u.value
        if v >= 0x300 && v < 0x370 { continue }
        w += at.advanceRatio(v) * size + ls
    }
    return w
}
/// the web's textW(str, size, weight, spacingEm): measureText + length (UTF-16) * size * em
private func textWEm(_ s: String, _ size: Double, _ em: Double) -> Double { textW(s, size, 0) + Double(s.utf16.count) * size * em }
/// alphabetic baseline of a line box of height lh starting at top (Chrome rounds ascent / descent per size)
private func baseY(_ top: Double, _ lh: Double, _ size: Double) -> Double {
    let at = GlyphAtlas.shared!
    let A = (at.emAscent * size).rounded(), D = (at.emDescent * size).rounded()
    return top + (lh - A - D) / 2 + A
}
/// text-overflow: ellipsis
private func ellipsize(_ s: String, _ maxW: Double, _ size: Double, _ ls: Double) -> String {
    if textW(s, size, ls) <= maxW + 0.01 { return s }
    let at = GlyphAtlas.shared!
    let ell = at.advanceRatio(0x2026) * size + ls
    var w = 0.0
    var out = String.UnicodeScalarView()
    for u in s.unicodeScalars {
        let a = at.advanceRatio(u.value) * size + ls
        if w + a + ell > maxW { break }
        w += a; out.append(u)
    }
    return String(out) + "…"
}
@inline(__always) private func txt(_ ctx: Ctx, _ s: String, _ x: Double, _ y: Double, _ size: Double, _ wt: Int, _ ls: Double, _ c: Color, _ al: TextAlign = .left) {
    if s.isEmpty { return }
    ctx.font = FontSpec(size, wt); ctx.letterSpacing = ls; ctx.fillStyle = c; ctx.textAlign = al
    ctx.fillText(s, x, y)
}
@inline(__always) private func box(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: Color) {
    ctx.fillStyle = c
    ctx.fillRect(x, y, w, 1); ctx.fillRect(x, y + h - 1, w, 1)
    ctx.fillRect(x, y + 1, 1, h - 2); ctx.fillRect(x + w - 1, y + 1, 1, h - 2)
}
@inline(__always) private func roleIdx(_ r: String) -> Int {
    switch r { case "read": return 0; case "build": return 1; case "review": return 2; default: return 3 }
}

// ------------------------------------------------------------ colours (the CSS the web module injected)
private let cLd = Color(r255: 232, g255: 232, b255: 232, a: 0.58)
private let cAnFill = Color(hex: "#060606"), cAnStroke = Color(r255: 242, g255: 242, b255: 242, a: 0.92)
private let cDt = Color(hex: "#f6f6f6"), cPu = Color(hex: "#f2f2f2"), cTk = Color(hex: "#e8e8e8")
private let cSgHFill = Color(1, 1, 1, 0.035), cSgH = Color(r255: 236, g255: 236, b255: 236, a: 0.62)
private let cSgX = Color(r255: 236, g255: 236, b255: 236, a: 0.38)
private let cSgSFill = Color(1, 1, 1, 0.05), cF4 = Color(hex: "#f4f4f4")
private let cNd = Color(r255: 240, g255: 240, b255: 240, a: 0.62), cNdt = Color(r255: 240, g255: 240, b255: 240, a: 0.8)
private let cEp = Color(hex: "#f2f2f2")
private let cTr = Color(r255: 236, g255: 236, b255: 236, a: 0.42), cCm = Color(hex: "#f8f8f8"), cCmu = Color(r255: 3, g255: 3, b255: 3, a: 0.82)
private let cCallBg = Color(r255: 12, g255: 12, b255: 12, a: 0.94), c33 = Color(hex: "#333333"), c8a = Color(hex: "#8a8a8a")
private let c8e = Color(hex: "#8e8e8e"), c4f = Color(hex: "#4f4f4f"), cD8 = Color(hex: "#d8d8d8"), cF3 = Color(hex: "#f3f3f3")
private let cEc = Color(hex: "#ececec"), c4c = Color(hex: "#4c4c4c"), cA0 = Color(hex: "#a0a0a0"), c6a = Color(hex: "#6a6a6a")
private let cSlBg = Color(r255: 10, g255: 10, b255: 10, a: 0.92), c4a = Color(hex: "#4a4a4a"), cF2 = Color(hex: "#f2f2f2")
private let cEdgeBg = Color(r255: 10, g255: 10, b255: 10, a: 0.9), c3c = Color(hex: "#3c3c3c"), cE8 = Color(hex: "#e8e8e8")
private let cTipBg = Color(r255: 8, g255: 8, b255: 8, a: 0.95), c36 = Color(hex: "#363636"), c9a = Color(hex: "#9a9a9a")
private let cF6 = Color(hex: "#f6f6f6"), c5c = Color(hex: "#5c5c5c"), cE6 = Color(hex: "#e6e6e6"), c68 = Color(hex: "#686868")
private let c24 = Color(hex: "#242424"), c57 = Color(hex: "#575757"), cC4 = Color(hex: "#c4c4c4"), c26 = Color(hex: "#262626")
private let cBd = Color(hex: "#bdbdbd"), c23 = Color(hex: "#232323"), cCf = Color(hex: "#cfcfcf"), c62 = Color(hex: "#626262")
private let c70 = Color(hex: "#707070"), cB2 = Color(hex: "#b2b2b2"), c45 = Color(hex: "#454545"), cDe = Color(hex: "#dedede")
private let c55 = Color(hex: "#555555"), c25 = Color(hex: "#252525"), cC8 = Color(hex: "#c8c8c8"), c3a = Color(hex: "#3a3a3a")
private let c5e = Color(hex: "#5e5e5e"), cD2 = Color(hex: "#d2d2d2"), c0a = Color(hex: "#0a0a0a")
private let cMapBg = Color(r255: 4, g255: 4, b255: 4, a: 0.74), cMapIn = Color(1, 1, 1, 0.015), c48 = Color(hex: "#484848")
private let c14 = Color(hex: "#141414"), cA8 = Color(hex: "#a8a8a8"), cFoot = Color(1, 1, 1, 0.045), cF0 = Color(hex: "#f0f0f0")
private let cWhite = Color(hex: "#ffffff")
private let ROLE_UP = DATA.ROLES.map { $0.uppercased() }
private let ROLE_COL = DATA.ROLES.map { DATA.ROLE_COLOR[$0]! }
private let ZONES = ["NETWORK", "INNER RAIL", "BAND", "RULER", "STREAK", "VOID"]
private let TIP_KEYS = ["STAGE", "STATUS", "AGENT", "TASK", "RESIDUAL", "METHOD", "SOURCE", "HEAT"]
private let LEGEND = ["FIBER = DISPATCH", "STREAK = THROUGHPUT", "CALLOUT = EQUATION"]
private let LEGEND_ICON_W = [18.0, 16.0, 9.0]
// [angle off the screen-radial direction (deg), leader length factor]; the long radial ones guarantee a
// candidate out in the open field even when the near ring of candidates all touch the band
private let CAND: [(Double, Double)] = [(-36, 1), (36, 1), (-58, 1), (58, 1), (-20, 1.35), (20, 1.35), (-36, 1.6), (36, 1.6), (-80, 0.95), (80, 0.95), (-120, 1.1), (120, 1.1), (-160, 1), (160, 1), (180, 1.3), (0, 1.9),
    (0, 2.3), (-16, 2.2), (16, 2.2), (-30, 2.5), (30, 2.5), (0, 2.6)]
// screen-vertical placements (card straddles the anchor's x, leader enters its top / bottom edge):
// the only fit when the free field is a strip narrower than leader + card (BUILD, REVIEW, phones)
private let VCAND: [(Double, Double, Double)] = {
    var v: [(Double, Double, Double)] = []
    for (vy, L) in [(-1.0, 40.0), (1, 40), (-1, 66), (1, 66)] { for fx in [0.18, 0.5, 0.82] { v.append((vy, L, fx)) } }
    return v
}()
// 5 x 3 sample grid over a card for the band test
private let SAMP: [(Double, Double)] = {
    var s: [(Double, Double)] = []
    for v in [0.06, 0.5, 0.94] { for u in [0.03, 0.27, 0.5, 0.73, 0.97] { s.append((u, v)) } }
    return s
}()

// ------------------------------------------------------------ records
/// a live callout (pooled: records are recycled, never freed)
private final class Call {
    var paper = 0, r = 0.0
    var title = ""
    var titleS: [Unicode.Scalar] = [], exprS: [Unicode.Scalar] = []
    var born = 0.0, ttl = 5.0, rt0 = 0.0, delay = 0.0, landed = false, alpha = 0.0, dying = false
    var bw = 174.0, ox = 0.0, oy = 0.0, cx = 0.0, cy = 0.0
    var ax = 0.0, ay = 0.0, dx = 0.0, dy = 0.0
    var hasRect = false, rect = Rc()
    var check = 0.0, nT = -1, nE = -1, footAcc = 1.0, drawn = false, serial = 0
    var pulseT = 0.0, flashT = -9.0, flashC = Color.white, stuck = 0, charDur = 0.03
    // display state (written in update, drawn in drawOverlay)
    var shown = false, gAlpha = 0.0, boxA = 0.0, bx = 0.0, by = 0.0
    var leadN = 0, lead = [Double](repeating: 0, count: 6), leadLen = 0.0, drawK = 0.0
    var mOn = false, tick = Rc(), tickOn = false
    var pulseOn = false, pulseR = 0.0, pulseA = 0.0
    var cometOn = false, comet = [Double](repeating: 0, count: 8)
    var traceOn = false, trace = [Double](repeating: 0, count: 4), traceA = 1.0
    var border = Color.white, idCol = Color.white
    var caretOn = false, life = 1.0
    var tStr = "", xStr = "", xW = 0.0, idStr = "", fmStr = "", fmDraw = "", fvStr = "", fvCol = Color.white
    var footOn = false, footT = -9.0
}
private struct Req { var title: String; var expr: String; var paper: Int; var ttl: Double; var born: Double }
private struct Place { var score: Double; var ox: Double; var oy: Double; var clean: Double; var band: Double }
private struct Cand { var i: Int; var r: Double; var ax: Double; var ay: Double; var dx: Double; var dy: Double; var pl: Place }
private struct Pick { var paper = -1, zone = 5, has = false, r = 0.0, a = 0.0 }
private struct Disp { var paper: Int; var agent: Int; var role: Int; var travel: Double; var t0: Double }

/// feathered near-black plate under a HUD corner block (the .hb::before scrim + its two masks)
private final class Scrim {
    let right: Bool, alpha: Double
    private var bm: Bitmap? = nil
    private var w = -1.0, h = -1.0, d = 0.0
    init(right: Bool, alpha: Double) { self.right = right; self.alpha = alpha }
    func draw(_ ctx: Ctx, _ r: Rc) {
        let W = r.w + 34, H = r.h + 18
        if bm == nil || abs(W - w) > 0.01 || abs(H - h) > 0.01 || d != PL.dpr { rebuild(W, H) }
        ctx.drawImage(bm!, right ? r.x - 24 : r.x - 10, r.y - 9, W, H)
    }
    private func rebuild(_ W: Double, _ H: Double) {
        w = W; h = H; d = PL.dpr
        let pw = max(1, Int(ceil(W * d))), ph = max(1, Int(ceil(H * d)))
        let b = Bitmap(pw, ph)
        let a8 = 255 * alpha
        for j in 0..<ph {
            let y = (Double(j) + 0.5) / Double(ph) * H
            let vy = clamp(min(y / 8, (H - y) / 8))
            for i in 0..<pw {
                let x = (Double(i) + 0.5) / Double(pw) * W
                let hx = right ? clamp(min((W - x) / 12, x / 22)) : clamp(min(x / 12, (W - x) / 22))
                let o = (j * pw + i) * 4
                b.data[o] = 5; b.data[o + 1] = 5; b.data[o + 2] = 5
                b.data[o + 3] = UInt8(clamp(a8 * hx * vy, 0, 255).rounded())
            }
        }
        b.markDirty()
        bm = b
    }
}

final class OverlayModule: StageModule {
    let name = "overlay"
    let order = 50

    private var st: Stage!
    private var sim: Sim { PL.sim }
    private let W = PL.WORLD

    // ---------------------------------------------------------------- module state
    private var ovW = 1.0, ovH = 1.0, dprSnap = 2.0
    private var narrow = false, hudCompact = false, tiny = false, compact = false
    private var CALL_H = 56.0, CONN_Y = 29.0      // card height / leader row centre (CSS layout of .ov-call)
    private var keepout: [Rc] = []
    private var keepoutCG: [CGRect] = []

    private var calls: [Call] = []       // live callouts
    private var pool: [Call] = []        // recycled records
    private var pending: [Req] = []      // annotate requests waiting for a visible anchor
    private var serial = 0
    private var pendAcc = 0.0

    // S
    private var hover = -1, extHover = -1, zone = 5
    private var hasWorld = false, worldR = 0.0, worldA = 0.0
    private struct Down { var x: Double; var y: Double; var moved: Double; var touch: Bool }
    private var down: Down? = nil
    private var dragging = false, overMap = false
    private var clickPrev: (sel: Int, t: Double)? = nil
    private var lastClick = (x: -1e9, y: -1e9, t: -1e9)
    private var selT = -9.0
    private var tipPaper = -1, tipAlpha = 0.0, tipAcc = 0.0, tipW = 252.0, tipH = 181.0, tipDirty = true
    private var pin: (paper: Int, x: Double, y: Double, until: Double)? = nil
    private var selPt: (x: Double, y: Double)? = nil, selBand: (x: Double, y: Double)? = nil
    private var lastTouch: Bool = {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        return true
        #endif
    }()

    private var dispatches: [Disp] = []  // for the mini-map
    private var landFlash = [Double](repeating: 0, count: 64)
    private var landRT = [Double](repeating: -1e9, count: 64)   // real time of the latest landing per paper

    // scratch (no per-frame allocation)
    private var usedS = [Bool](repeating: false, count: 64)
    private var inOrder = [Bool](repeating: false, count: 64)
    private var orderS: [Int] = []
    private var heatS: [Int] = []

    // ---------------------------------------------------------------- highlight geometry (per frame)
    private var hovP = [Double](repeating: 0, count: 32), hovN = 0
    private var extP = [Double](repeating: 0, count: 32), extN = 0
    private var selP = [Double](repeating: 0, count: 32), selN = 0, selA = 1.0
    private var wedHP = [Double](repeating: 0, count: 24), wedHN = 0, wedHG = (0.0, 0.0, 0.0, 0.0)
    private var wedSP = [Double](repeating: 0, count: 24), wedSN = 0, wedSG = (0.0, 0.0, 0.0, 0.0)
    private var cornP = [Double](repeating: 0, count: 24), cornOn = false, cornA = 1.0
    private var needleOn = false, needle = (0.0, 0.0, 0.0, 0.0)
    private var ticksP = [Double](repeating: 0, count: 64), ticksN = 0
    private var labelOn = false, labelX = 0.0, labelY = 0.0, labelW = 150.0, labelA = 0.0
    private var lbStr = "", lsStr = "", lbW = 0.0, labelKey = ""
    private var edgeOn = false, edgeX = 0.0, edgeY = 0.0, edgeW = 92.0, edgeStr = "", edgeKey = -1
    private let gradH: Gradient = { let g = Gradient(0, 0, 1, 0); g.addColorStop(0, Color(1, 1, 1, 0.13)); g.addColorStop(0.55, Color(1, 1, 1, 0.04)); g.addColorStop(1, Color(1, 1, 1, 0)); return g }()
    private let gradS: Gradient = { let g = Gradient(0, 0, 1, 0); g.addColorStop(0, Color(1, 1, 1, 0.2)); g.addColorStop(0.6, Color(1, 1, 1, 0.06)); g.addColorStop(1, Color(1, 1, 1, 0)); return g }()

    // ---------------------------------------------------------------- tooltip strings (refreshed <= 10 Hz)
    private var tipX = 0.0, tipY = 0.0
    private var tPid = "", tField = "", tSeg = "", tTitle = "", tSrc = ""
    private var tPips = [Int](repeating: 0, count: 6)    // 0 off, 1 on, 2 now, 3 ok, 4 rv
    private var tRv = [String](repeating: "", count: 8)
    private var tRvCol = [Color](repeating: cC4, count: 8)
    private var tChipOn = false, tChip = Color.white, tHeat = 0.0, tFt = ""

    // ---------------------------------------------------------------- HUD strings (12 Hz) + layout
    private var shotFull = "", shotT0 = -9.0, shotTyped = "", shotSub = ""
    private var pgScale = 0.0
    private var hv = [String](repeating: "", count: 8)   // θ r ZOOM TILT | RING ω ROLL T
    private let hk = ["θ", "r", "ZOOM", "TILT", "RING", "ω", "ROLL", "T"]
    private var cnt = [String](repeating: "0/0", count: 4), cntOn = [Bool](repeating: false, count: 4)
    private var cr = "—.———", ca = "———.—°", cz = "NO CURSOR", czP = false
    private var tag = "AUTOPILOT", tagOn = true, autoHud = true
    private var capV = ""
    private var tlR = Rc(), trR = Rc(), blR = Rc(), brR = Rc(), mapR = Rc()
    private let scrims = [Scrim(right: false, alpha: 0.8), Scrim(right: true, alpha: 0.62), Scrim(right: false, alpha: 0.8), Scrim(right: true, alpha: 0.8)]
    private var hudAcc = 1.0, mapAcc = 1.0
    private var quietT = 1.1, ambientK = 0   // first top-up ~1 s after boot

    // ---------------------------------------------------------------- mini-map geometry (20 Hz)
    private var mapT = [Double](repeating: 0, count: 64 * 4), mapTB = [Int](repeating: 0, count: 64)
    private var mapF = [Double](repeating: 0, count: 40 * 4), mapFR = [Int](repeating: 0, count: 40), mapFN = 0
    private var mapFoot = [Double](repeating: 0, count: 8), mapFootN = 0
    private var mapTgt = (0.0, 0.0)
    private var mapSelOn = false, mapSel = (0.0, 0.0, 0.0, 0.0), mapHovOn = false, mapHov = (0.0, 0.0, 0.0, 0.0)
    private var mapAn = [Double](repeating: 0, count: 16), mapAnN = 0

    private let debugPointer: (Double, Double)? = {
        guard let v = LaunchArgs.str("ovPointer") else { return nil }
        let p = v.split(separator: ",").compactMap { Double($0) }
        return p.count == 2 ? (p[0], p[1]) : nil
    }()
    private var hint: String { lastTouch ? "drag · pinch · twist · tap a paper" : "drag · wheel · shift-drag · dbl-click" }

    // ================================================================ geometry helpers
    /// world (z=0) -> overlay px (+ behind flag)
    @inline(__always) private func proj(_ x: Double, _ y: Double) -> Projected { st.project(x, y, 0) }
    @inline(__always) private func inView(_ P: Projected, _ m: Double) -> Bool { !P.behind && P.x > m && P.x < ovW - m && P.y > m && P.y < ovH - m }

    /// projected outline of paper i's sector between radii r0..r1 (x,y pairs into buf), 0 when behind
    private func sectorPath(_ i: Int, _ r0: Double, _ r1: Double, _ n: Int, _ buf: inout [Double]) -> Int {
        let a0 = sim.ringRot + Double(i) / Double(SEG) * TAU, a1 = a0 + TAU / Double(SEG)
        var k = 0
        for j in 0...n { let a = a0 + (a1 - a0) * Double(j) / Double(n); let P = proj(cos(a) * r0, sin(a) * r0); if P.behind { return 0 }; buf[k] = P.x; buf[k + 1] = P.y; k += 2 }
        for j in stride(from: n, through: 0, by: -1) { let a = a0 + (a1 - a0) * Double(j) / Double(n); let P = proj(cos(a) * r1, sin(a) * r1); if P.behind { return 0 }; buf[k] = P.x; buf[k + 1] = P.y; k += 2 }
        return k / 2
    }
    /// corner brackets of a sector (4 small L's: 3 points each) for the selection lock-on
    private func sectorCorners(_ i: Int, _ r0: Double, _ r1: Double, _ sc: Double) -> Bool {
        let a0 = sim.ringRot + Double(i) / Double(SEG) * TAU, a1 = a0 + TAU / Double(SEG)
        let C0 = proj(cos(a0) * r0, sin(a0) * r0), C1 = proj(cos(a1) * r0, sin(a1) * r0), C2 = proj(cos(a1) * r1, sin(a1) * r1), C3 = proj(cos(a0) * r1, sin(a0) * r1)
        if C0.behind || C1.behind || C2.behind || C3.behind { return false }
        let cx = (C0.x + C1.x + C2.x + C3.x) / 4, cy = (C0.y + C1.y + C2.y + C3.y) / 4
        @inline(__always) func pt(_ k: Int) -> (Double, Double) {
            let P = k == 0 ? C0 : k == 1 ? C1 : k == 2 ? C2 : C3
            return (cx + (P.x - cx) * sc, cy + (P.y - cy) * sc)
        }
        for k in 0..<4 {
            let p = pt(k), a = pt((k + 1) % 4), b = pt((k + 3) % 4)
            let la = max(1e-9, hypot(a.0 - p.0, a.1 - p.1)), lb = max(1e-9, hypot(b.0 - p.0, b.1 - p.1))
            let ta = min(7, la * 0.3) / la, tb = min(7, lb * 0.3) / lb
            let o = k * 6
            cornP[o] = p.0 + (a.0 - p.0) * ta; cornP[o + 1] = p.1 + (a.1 - p.1) * ta
            cornP[o + 2] = p.0; cornP[o + 3] = p.1
            cornP[o + 4] = p.0 + (b.0 - p.0) * tb; cornP[o + 5] = p.1 + (b.1 - p.1) * tb
        }
        return true
    }

    // ================================================================ measurement
    private func measure() {
        ovW = st.w; ovH = st.h
        dprSnap = max(1, min(3, PL.dpr))
        narrow = ovW < 640
        hudCompact = ovW < 560
        tiny = ovW < 430 || ovH < 300
        compact = ovW < 560
        CALL_H = compact ? 39 : 56; CONN_Y = compact ? 26 : 29
        layoutHud()
        tipDirty = true
    }
    @inline(__always) private func snap(_ v: Double) -> Double { (v * dprSnap).rounded() / dprSnap }

    // ================================================================ callouts
    /// a live, data-derived evaluation of the callout's equation for that paper: (text, colour)
    private func evalLine(_ title: String, _ p: Paper) -> (String, Color) {
        let h = hash(p.i, 7), t = sim.t, n = noise1(t * 0.7, p.i + 40)
        let g = PL.C.green, a = PL.C.amber, pk = PL.C.pink, l = PL.C.lav
        switch title {
        case "MASS CONSERVATION": let v = pow(10, -7.2 + 1.6 * h) * (1 + 0.25 * n); return ("Δm/m \(toExp(v, 1))", v < 1e-6 ? g : a)
        case "REFERENCE RESIDUAL": return ("r \(toExp(p.residual, 2)) \(p.residual < TOL ? "PASS" : "> TOL")", p.residual < TOL ? g : pk)
        case "STABILITY CHECK": let c = clamp(0.28 + 0.62 * h + 0.06 * n, 0.05, 1.2); return ("CFL \(fx(c, 2)) ≤ 1.0", c < 0.9 ? g : a)
        case "INCOMPRESSIBILITY": let v = pow(10, -6.6 + 2 * h) * (1 + 0.2 * n); return ("max|∇·u| \(toExp(v, 1))", v < 1e-5 ? g : a)
        case "MOMENTUM": return ("Re \(PL.si(200 + 9800 * h, 1)) · ν \(toExp(1e-3 * (0.5 + h), 1))", cA0)
        case "PRESSURE PROJECTION": return ("PCG \(18 + iround(40 * h + 3 * n)) it · tol 1e-6", cA0)
        case "SEMI-LAGRANGIAN": let d = ifloor(h * 2.999); return ("Δt 1/\(d == 0 ? 120 : d == 1 ? 240 : 480) · cubic", cA0)
        case "KINETIC ENERGY": let e = 0.4 + 0.2 * h + 0.012 * n; return ("E \(fx(e, 4)) · drift \(fx(n * 0.3, 2))%", abs(n) < 0.6 ? cA0 : a)
        case "VORTICITY": return ("|ω|max \(fx(20 + 40 * h + 3 * n, 1)) s⁻¹", cA0)
        case "ATTENTION": let F = sim.attn.focus; return ("L\(PL.pad(F.l + 1))·H\(PL.pad(F.h + 1)) \(fx(sim.attn.v[F.l * 12 + F.h], 2))", l)
        case "OBJECTIVE": return ("L \(fx(sim.train.loss, 3)) · val \(fx(sim.train.valLoss, 3))", l)
        case "UPDATE RULE": return ("η \(toExp(sim.train.lr, 2)) · ‖∇‖ \(fx(sim.train.gradNorm, 2))", l)
        case "CONVERGENCE ORDER": let o = 1.86 + 0.22 * h; return ("p \(fx(o, 2)) · exp. 2", abs(o - 2) < 0.12 ? g : a)
        case "CURRENT INDEX": let m = sim.methods[p.method]; let ok = m.state == "match"; return ("\(ok ? "MATCH" : "REVIEW") \(iround(m.cells[p.scene % 14] * 100))%", ok ? g : pk)
        default: return ("heat \(fx(sim.heat[p.i], 2))", cA0)
        }
    }

    /// preferred anchor radius for paper i: farther out where that sector's streaks are long
    private func prefRadius(_ i: Int) -> Double {
        let b = (i * 4 + 2) & 255
        let s0 = sim.spectrum[b] != 0 ? sim.spectrum[b] : (sim.profile[b] != 0 ? sim.profile[b] : 0.5)
        let sp = clamp(s0, 0, 1)
        return clamp(1.55 + 0.4 * sp * (0.55 + 0.45 * hash(i, 3)), 1.55, 1.95)
    }

    /// score a candidate card rect (lower is better)
    private func scoreRect(_ R: Rc, _ me: Call?) -> Double {
        var s = 0.0
        let m = 6.0
        let ox = max(0, m - R.x) + max(0, R.x + R.w - (ovW - m))
        let oy = max(0, m - R.y) + max(0, R.y + R.h - (ovH - m))
        s += (ox * R.h + oy * R.w) * 4
        for k in keepout { s += overlapArea(R, k, 0) * 3 }
        for c in calls {
            if c === me || c.dying || !c.hasRect { continue }
            s += overlapArea(R, c.rect, 8) * 6
            if inRect(c.ax, c.ay, R, 6) { s += 900 }                       // never cover another anchor
        }
        if let p = selPt, inRect(p.x, p.y, R, 8) { s += 700 }               // keep the selection label clear
        if let p = selBand, inRect(p.x, p.y, R, 14) { s += 700 }            // ...and the selected sector
        return s
    }
    /// keep cards over the streak field: band + rails are the subject (a card there hides the data it
    /// annotates), and outside BUILD the network too. Each of the 5 x 3 samples on the band costs BAND_HIT.
    private func bandPenalty(_ R: Rc) -> Double {
        var s = 0.0
        let rb0 = W.R_IN - 0.03, rb1 = W.R_OUT + 0.045, netOk = sim.phase == 2
        for (u, v) in SAMP {
            guard let w = st.unproject(R.x + R.w * u, R.y + R.h * v) else { continue }
            let r = hypot(w.x, w.y)
            if r > rb0 && r < rb1 { s += BAND_HIT } else if r <= rb0 && !netOk { s += NET_HIT }
        }
        return s
    }
    /// best card placement around anchor (ax, ay) with screen-radial direction (dx, dy)
    private func place(_ ax: Double, _ ay: Double, _ dx: Double, _ dy: Double, _ bw: Double, _ bh: Double, _ me: Call?) -> Place {
        var best: Place? = nil
        @inline(__always) func consider(_ R: Rc, _ pref: Double) {
            let clean = scoreRect(R, me)
            let s = clean + pref
            if let b = best, s >= b.score { return }
            let band = bandPenalty(R)                                         // (lazy: only for contenders)
            if best == nil || s + band < best!.score { best = Place(score: s + band, ox: R.x - ax, oy: R.y - ay, clean: clean, band: band) }
        }
        let k = compact ? 0.72 : 1
        for (degA, lf) in CAND {
            let a = degA / DEG, ca = cos(a), sa = sin(a)
            let vx = dx * ca - dy * sa, vy = dx * sa + dy * ca
            let L = 74 * lf * k
            let cx = ax + vx * L, cy = ay + vy * L
            let right = cx >= ax
            consider(Rc(x: right ? cx + SHOULDER : cx - SHOULDER - bw, y: cy - CONN_Y, w: bw, h: bh),
                     abs(degA) * 0.35 + L * 0.25 + (cy > ay ? 14 : 0))       // prefer up-and-out like the reference
        }
        for (vy, L0, fxp) in VCAND {
            let L = L0 * k
            consider(Rc(x: ax - bw * fxp, y: vy < 0 ? ay - L - SHOULDER - bh : ay + L + SHOULDER, w: bw, h: bh),
                     34 + L * 0.25 + abs(fxp - 0.5) * 12 + (vy > 0 ? 14 : 0))
        }
        return best!
    }

    /// true while fibers is running (it then owns the landing beat via 'plug')
    private func fibersLive() -> Bool { StageBridge.fibersRunning }
    /// papers that received work on screen in the last LAND_WIN s, most recent first (into orderS)
    private func recentLanders(_ real: Double) {
        orderS.removeAll(keepingCapacity: true)
        for i in 0..<SEG where real - landRT[i] < LAND_WIN { orderS.append(i) }
        let rt = landRT
        orderS.sort { rt[$0] != rt[$1] ? rt[$0] > rt[$1] : $0 < $1 }
    }
    /// where to anchor a request, or nil
    private func chooseAnchor(_ p0: Int, _ bw: Double, _ bh: Double, _ real: Double) -> Cand? {
        for i in 0..<SEG { usedS[i] = false; inOrder[i] = false }
        for c in calls where !c.dying { for k in -2...2 { usedS[(c.paper + k + SEG) % SEG] = true } }
        // cause -> effect: a paper that just received a dispatch (visibly) is the best anchor, then the
        // requested paper, then the hottest ones
        recentLanders(real)
        for i in orderS { inOrder[i] = true }
        if !inOrder[p0] { orderS.append(p0); inOrder[p0] = true }
        heatS.removeAll(keepingCapacity: true)
        for i in 0..<SEG where !inOrder[i] { heatS.append(i) }
        let heat = sim.heat
        heatS.sort { heat[$0] != heat[$1] ? heat[$0] > heat[$1] : $0 < $1 }
        orderS.append(contentsOf: heatS)
        // fallback (no perfectly clean spot): small overlaps, at most one sample on the band; phones accept
        // nothing on the band at all. Otherwise the request waits.
        let maxClean = compact ? 200.0 : 1500, maxBand = compact ? 0.0 : BAND_HIT
        // pass 1 keeps anchors well inside the frame (they survive camera drift longer), pass 2 accepts the edges
        let mx = min(110, ovW * 0.14), my = min(80, ovH * 0.13)
        var tries = 0
        var fallback: Cand? = nil
        for pass in 0..<2 {
            for i in orderS {
                if usedS[i] { continue }
                let r0 = prefRadius(i)
                var tried = 0
                for ri in 0..<4 {                                               // always out in the streak field
                    let r = ri == 0 ? r0 : ri == 1 ? max(1.45, r0 - 0.24) : ri == 2 ? r0 + 0.12 : 1.45
                    let a = sim.paperAngle(i)
                    let P = proj(cos(a) * r, sin(a) * r)
                    if !inView(P, 26) { continue }
                    if pass == 0 && (P.x < mx || P.x > ovW - mx || P.y < my || P.y > ovH - my) { continue }
                    if keepout.contains(where: { inRect(P.x, P.y, $0, 6) }) { continue }
                    if calls.contains(where: { !$0.dying && $0.hasRect && inRect(P.x, P.y, $0.rect, 10) }) { continue }
                    let Q = proj(cos(a) * (r + 0.25), sin(a) * (r + 0.25))
                    var dx = Q.x - P.x, dy = Q.y - P.y
                    let dl = hypot(dx, dy) > 0 ? hypot(dx, dy) : 1
                    dx /= dl; dy /= dl
                    let pl = place(P.x, P.y, dx, dy, bw, bh, nil)
                    let cand = Cand(i: i, r: r, ax: P.x, ay: P.y, dx: dx, dy: dy, pl: pl)
                    if pl.clean < 200 && pl.band == 0 { return cand }
                    let ok = pl.clean < maxClean && pl.band <= maxBand
                    if ok && (fallback == nil || pl.clean + pl.band < fallback!.pl.clean + fallback!.pl.band) { fallback = cand }
                    tries += 1; if tries >= 32 { return fallback }                // bounded work per request
                    tried += 1; if tried >= 2 { break }                            // two radii per paper, then the next one
                }
            }
        }
        return fallback
    }

    private func spawn(_ title0: String, _ exprIn: String, _ paperIn: Int, _ ttlIn: Double) -> Bool {
        let title = title0.uppercased()
        let real = PL.time.real
        // card width from the final expression (measured once); phones get a compact card
        let ew = textWEm(exprIn, compact ? 10 : 11.5, 0.01) + 8
        let tw = textWEm(title, 7.5, 0.1) + (compact ? 8 : 12) + textWEm(compact ? "P00" : "P00 · θ 000.0°", 7.5, 0.06)
        let pp = paperIn >= 0 && paperIn < sim.papers.count ? sim.papers[paperIn] : sim.papers[0]
        let mm = sim.methods[pp.method]
        let fw = compact ? 0 : textWEm("\(mm.id) \(mm.name)", 7, 0.07) + 12 + textWEm(evalLine(title, pp).0, 7, 0.07) + 10
        let bw = compact ? jsRound(clamp(max(ew, tw) + 16, 140, min(220, ovW - 24))) : jsRound(clamp(max(ew, tw, fw) + 20, 174, 272))
        guard let pick = chooseAnchor(max(0, min(SEG - 1, paperIn)), bw, CALL_H, real) else { return false }
        let p = sim.papers[pick.i]
        var expr = exprIn
        if pick.i != paperIn && title0 == "CURRENT INDEX" { expr = "\(sim.methods[p.method].id) · scene \(PL.pad(p.scene + 1)) / 28" }
        // make room: retire the oldest beyond the cap (1 card on phones, 2 on small stages)
        let cap = ovW < 560 ? 1 : ovW < 900 ? 2 : MAX_CALLS
        var liveN = 0
        for c in calls where !c.dying { liveN += 1 }
        if liveN >= cap {
            var kill = liveN - cap + 1
            while kill > 0 {
                var oldest: Call? = nil
                for c in calls where !c.dying { if oldest == nil || c.born < oldest!.born { oldest = c } }
                oldest?.dying = true; kill -= 1
            }
        }
        let c = pool.popLast() ?? Call()
        serial += 1
        // anchored on a paper that just received work: a tracer runs out from its rail first (the landing ->
        // callout beat), then the leader draws and the card types in
        let landed = real - landRT[pick.i] < LAND_WIN
        c.paper = pick.i; c.r = pick.r; c.title = title
        c.titleS = Array(title.unicodeScalars); c.exprS = Array(expr.unicodeScalars)
        c.born = sim.t; c.ttl = max(2.5, ttlIn > 0 ? ttlIn : 5); c.rt0 = real; c.delay = landed ? 0.3 : 0; c.landed = landed
        c.alpha = landed ? 1 : 0; c.dying = false
        c.bw = bw; c.ox = pick.pl.ox; c.oy = pick.pl.oy; c.cx = pick.pl.ox; c.cy = pick.pl.oy
        c.ax = pick.ax; c.ay = pick.ay; c.dx = pick.dx; c.dy = pick.dy
        c.check = real + 0.5; c.nT = -1; c.nE = -1; c.footAcc = 1; c.drawn = false; c.serial = serial
        c.pulseT = real + (landed ? 0.3 : 0); c.flashT = -9; c.stuck = 0
        c.charDur = clamp(0.95 / Double(max(1, c.exprS.count)), 0.024, 0.048)
        c.tStr = ""; c.xStr = ""; c.xW = 0
        c.idStr = p.id
        c.fmStr = "\(sim.methods[p.method].id) \(sim.methods[p.method].name)"
        c.fvStr = ""; c.fvCol = cA0; c.footOn = false; c.footT = -9
        c.fmDraw = ellipsize(c.fmStr, bw - 20 - 12, 7, 0.49)
        c.shown = false; c.traceOn = false; c.cometOn = false; c.leadN = 0
        c.rect = Rc(x: c.ax + c.cx, y: c.ay + c.cy, w: bw, h: CALL_H); c.hasRect = true
        calls.append(c)
        return true
    }

    private func onAnnotate(_ ev: Ev) {
        let req = Req(title: ev.title, expr: ev.expr, paper: max(0, ev.paper), ttl: ev.ttl > 0 ? ev.ttl : 5, born: sim.t)
        if !spawn(req.title, req.expr, req.paper, req.ttl) { pending.append(req); if pending.count > 4 { pending.removeFirst() } }
    }

    /// keep the field annotated: if nothing has been on screen for a while, annotate the hottest visible paper
    private func ambient(_ rdt: Double) {
        let shown = calls.contains { !$0.dying && $0.alpha > 0.05 } || !pending.isEmpty
        quietT = shown ? 0 : quietT + rdt
        // a fresh landing ends a quiet spell sooner (it is the most legible moment to annotate)
        var landers = false
        if quietT > 0.9 { recentLanders(PL.time.real); landers = !orderS.isEmpty }
        if quietT < 2.2 && !landers { return }
        quietT = 0
        var best = landers ? orderS[0] : -1
        if best < 0 { for i in 0..<SEG where best < 0 || sim.heat[i] > sim.heat[best] { best = i } }
        let EQ = DATA.EQUATIONS
        var eq = EQ[(ambientK * 5 + best) % EQ.count]
        ambientK += 1
        if eq.0 == "CURRENT INDEX" { let p = sim.papers[best]; eq = ("CURRENT INDEX", "\(sim.methods[p.method].id) · scene \(PL.pad(p.scene + 1)) / 28") }
        _ = spawn(eq.0, eq.1, best, 5.2)
    }

    private func releaseCall(_ c: Call) { c.shown = false; pool.append(c) }

    private func updateCalls(_ real: Double, _ rdt: Double) {
        ambient(rdt)
        // pending requests retry ~4x/s while they are still fresh
        pendAcc += rdt
        if pendAcc > 0.25 && !pending.isEmpty {
            pendAcc = 0
            var k = pending.count - 1
            while k >= 0 {
                let q = pending[k]
                let age = sim.t - q.born
                if age > q.ttl * 0.5 { pending.remove(at: k) }
                else if spawn(q.title, q.expr, q.paper, q.ttl - age) { pending.remove(at: k) }
                k -= 1
            }
        }
        let sel = st.selected, hov = st.hover
        var ci = calls.count - 1
        while ci >= 0 {
            let c = calls[ci]
            defer { ci -= 1 }
            // ---- anchor in screen space this frame
            let ang = sim.paperAngle(c.paper)
            let ca = cos(ang), sa = sin(ang)
            let P = proj(ca * c.r, sa * c.r)
            let Q = proj(ca * (c.r + 0.25), sa * (c.r + 0.25))
            var dx = Q.x - P.x, dy = Q.y - P.y
            let dl0 = hypot(dx, dy), dl = dl0 > 0 ? dl0 : 1
            dx /= dl; dy /= dl
            c.ax = P.x; c.ay = P.y; c.dx = dx; c.dy = dy
            let vis = inView(P, 3)
            // ---- life + fade (250 ms)
            if !c.dying && sim.t - c.born > c.ttl { c.dying = true }
            let target = c.dying ? 0.0 : vis ? 1 : 0
            c.alpha = moveTo(c.alpha, target, rdt * 4)
            if c.dying && c.alpha <= 0.001 { releaseCall(c); calls.remove(at: ci); continue }
            if c.alpha <= 0.001 { c.shown = false; c.hasRect = false; continue }
            c.shown = true
            // ---- placement maintenance (hysteresis, a few times per second)
            if real >= c.check {
                c.check = real + 0.35 + Double.random(in: 0..<1) * 0.1
                let cur = Rc(x: c.ax + c.ox, y: c.ay + c.oy, w: c.bw, h: CALL_H)
                let bp = bandPenalty(cur), s0 = scoreRect(cur, c) + bp
                var stuck = bp >= 3 * BAND_HIT
                if s0 > 30 {
                    let b = place(c.ax, c.ay, dx, dy, c.bw, CALL_H, c)
                    if b.score < s0 * 0.6 { c.ox = b.ox; c.oy = b.oy; stuck = b.band >= 3 * BAND_HIT }
                }
                // the camera carried the card onto the band and there is nowhere better: retire it early
                c.stuck = stuck ? c.stuck + 1 : 0
                if c.stuck >= 3 && !c.dying { c.dying = true }
            }
            c.cx = damp(c.cx, c.ox, 7, rdt)
            c.cy = damp(c.cy, c.oy, 7, rdt)
            var bx = c.ax + c.cx, by = c.ay + c.cy
            bx = clamp(bx, 4, max(4, ovW - 4 - c.bw))
            by = clamp(by, 4, max(4, ovH - 4 - CALL_H))
            c.rect = Rc(x: bx, y: by, w: c.bw, h: CALL_H); c.hasRect = true
            // ---- leader: anchor -> shoulder -> card edge
            let ex: Double, ey: Double, sx: Double, sy: Double
            if c.ax <= bx - SHOULDER * 0.5 { ex = bx; ey = by + CONN_Y; sx = ex - SHOULDER; sy = ey; c.tick = Rc(x: ex - 2, y: ey - 1.5, w: 2, h: 3) }
            else if c.ax >= bx + c.bw + SHOULDER * 0.5 { ex = bx + c.bw; ey = by + CONN_Y; sx = ex + SHOULDER; sy = ey; c.tick = Rc(x: ex, y: ey - 1.5, w: 2, h: 3) }
            else if c.ay < by { ex = clamp(c.ax, bx + 8, bx + c.bw - 8); ey = by; sx = ex; sy = ey - SHOULDER; c.tick = Rc(x: ex - 1.5, y: ey - 2, w: 3, h: 2) }
            else { ex = clamp(c.ax, bx + 8, bx + c.bw - 8); ey = by + CALL_H; sx = ex; sy = ey + SHOULDER; c.tick = Rc(x: ex - 1.5, y: ey, w: 3, h: 2) }
            var lx = sx - c.ax, ly = sy - c.ay
            let ll0 = hypot(lx, ly), ll = ll0 > 0 ? ll0 : 1
            lx /= ll; ly /= ll
            let stp = 3.6                                                       // leave the marker ring clean
            let x0 = c.ax + lx * stp, y0 = c.ay + ly * stp
            c.leadLen = max(0, ll - stp) + hypot(ex - sx, ey - sy)
            if ll > stp + 1 { c.leadN = 3; c.lead[0] = x0; c.lead[1] = y0; c.lead[2] = sx; c.lead[3] = sy; c.lead[4] = ex; c.lead[5] = ey }
            else { c.leadN = 2; c.lead[0] = sx; c.lead[1] = sy; c.lead[2] = ex; c.lead[3] = ey }
            let age0 = real - c.rt0, age = age0 - c.delay
            // landing beat: a short bright head runs out from the plug point on the inner rail, through the
            // paper's own band segment, to the anchor (c.delay s); it leaves a dotted trace over the streak
            // field only. The head is a radial tail capped by a bar across the sector, on a dark keyline.
            if c.landed {
                let u = clamp(age0 / max(0.01, c.delay)), ue = u * (2 - u)      // ease-out, no dead start
                let rp = W.R_IN + 0.004, rh = rp + (c.r - rp) * ue, rr = W.R_OUT + 0.012
                c.cometOn = false
                if u < 1 {
                    let rt = max(rp, rh - 0.17), hw = (TAU / Double(SEG)) * 0.38
                    let A = proj(ca * rt, sa * rt), E = proj(ca * rh, sa * rh)
                    let B0 = proj(cos(ang - hw) * rh, sin(ang - hw) * rh), B1 = proj(cos(ang + hw) * rh, sin(ang + hw) * rh)
                    if !A.behind && !E.behind && !B0.behind && !B1.behind {
                        c.cometOn = true
                        c.comet[0] = A.x; c.comet[1] = A.y; c.comet[2] = E.x; c.comet[3] = E.y
                        c.comet[4] = B0.x; c.comet[5] = B0.y; c.comet[6] = B1.x; c.comet[7] = B1.y
                    }
                }
                c.traceOn = false
                if rh > rr + 0.01 {
                    let A = proj(ca * rr, sa * rr), E = proj(ca * rh, sa * rh)
                    if !A.behind && !E.behind {
                        // stop short of the marker ring once it has arrived
                        let tx = E.x - A.x, ty = E.y - A.y, tl0 = hypot(tx, ty), tl = tl0 > 0 ? tl0 : 1
                        let cut = u >= 1 ? min(3.6, tl) : 0
                        c.traceOn = true
                        c.trace[0] = A.x; c.trace[1] = A.y; c.trace[2] = E.x - tx / tl * cut; c.trace[3] = E.y - ty / tl * cut
                        c.traceA = u < 1 ? 1 : 0.85 - 0.35 * clamp((age0 - c.delay) / 0.8)
                    }
                }
            }
            let draw = easeOut(clamp(age / 0.3))
            c.drawK = draw; c.drawn = draw >= 1
            c.mOn = age >= 0
            c.tickOn = draw >= 1
            // one pulse on arrival (and again whenever an agent lands on this paper)
            let pAge = real - c.pulseT
            if pAge >= 0 && pAge < 0.75 { let u = pAge / 0.75; c.pulseOn = true; c.pulseR = 2.7 + 12 * easeOut(u); c.pulseA = 0.75 * (1 - u) } else { c.pulseOn = false }
            c.gAlpha = c.alpha
            // ---- card
            c.boxA = c.alpha * clamp((age - 0.14) / 0.2)
            c.bx = snap(bx); c.by = snap(by)
            let fl = real - c.flashT
            let base = c.paper == sel ? c6a : c33
            c.border = fl < 1.1 ? ((ifloor(fl * 6) % 2 == 0 || fl > 0.5) ? c.flashC : c33) : base
            c.idCol = c.paper == sel || c.paper == hov ? cD8 : c4f
            // typing: title fast, then the expression char by char
            let te = age - 0.18
            let nT = Int(clamp((te / 0.013).rounded(.down), 0, Double(c.titleS.count)))
            if nT != c.nT { c.nT = nT; var v = String.UnicodeScalarView(); v.append(contentsOf: c.titleS[0..<nT]); c.tStr = String(v) }
            let ee = te - Double(c.titleS.count) * 0.013 - 0.07
            let nE = Int(clamp((ee / c.charDur).rounded(.down), 0, Double(c.exprS.count)))
            if nE != c.nE {
                c.nE = nE
                var v = String.UnicodeScalarView(); v.append(contentsOf: c.exprS[0..<nE]); c.xStr = String(v)
                c.xW = textW(c.xStr, compact ? 10 : 11.5, compact ? 0.1 : 0.115)
            }
            let doneT = ee - Double(c.exprS.count) * c.charDur
            c.caretOn = ee >= 0 && (nE < c.exprS.count || (doneT < 1.8 && ifloor(doneT * 2.2) % 2 == 0))
            // header: live angle of the anchor (ticks as the turntable turns); footer: live evaluation
            c.footAcc += rdt
            if c.footAcc > 0.2 {
                c.footAcc = 0
                let p = sim.papers[c.paper]
                c.idStr = compact ? p.id : "\(p.id) · θ \(deg3(ang))°"
                if doneT > 0.05 {
                    let (t, col) = evalLine(c.title, p)
                    if t != c.fvStr { c.fvStr = t; c.fmDraw = ellipsize(c.fmStr, c.bw - 20 - textW(t, 7, 0.49) - 12, 7, 0.49) }
                    c.fvCol = col
                    if !c.footOn { c.footOn = true; c.footT = real }
                }
            }
            // remaining life as a 1px bar
            c.life = c.dying ? 0 : clamp(1 - (sim.t - c.born) / c.ttl)
        }
    }

    // ================================================================ hover / select
    private func zoneOf(_ r: Double) -> Int {
        if r < 0.985 { return 0 }
        if r < W.R_BAND0 { return 1 }
        if r <= W.R_BAND1 { return 2 }
        if r < W.R_STREAK0 { return 3 }
        if r <= W.R_STREAK1 { return 4 }
        return 5
    }
    /// paper index under a stage-local point
    private func pickAt(_ sx: Double, _ sy: Double) -> Pick {
        guard let w = st.unproject(sx, sy) else { return Pick() }
        let r = hypot(w.x, w.y)
        let z = zoneOf(r)
        let a = atan2(w.y, w.x)
        let paper = z >= 1 && z <= 4 ? sim.paperAtAngle(a) : -1
        return Pick(paper: paper, zone: z, has: true, r: r, a: a)
    }

    private func setSelected(_ p: Int) {
        if p == st.selected { return }
        PL.bus.emit(Ev(.select, paper: p, source: "stage"))
    }
    private func onSelect(_ ev: Ev) {
        var p = ev.paper
        if p < -1 || p >= SEG { p = -1 }
        if p != st.selected { st.selected = p; if p >= 0 { selT = PL.time.real }; labelKey = ""; tipDirty = true }
    }
    private func onExtHover(_ ev: Ev) {
        if ev.source == "stage" { return }
        let p = ev.paper
        extHover = p >= 0 && p < SEG ? p : -1
    }

    private func updateHover() {
        let ptr = st.pointer
        overMap = ptr.inside && inRect(ptr.x, ptr.y, mapR, 0)
        var pk = Pick(), got = false
        if ptr.inside && !overMap && !UIState.modal { pk = pickAt(ptr.x, ptr.y); got = true }
        hasWorld = got && pk.has; worldR = pk.r; worldA = pk.a
        zone = got ? pk.zone : 5
        let h = got && !dragging ? pk.paper : -1
        if h != hover {
            hover = h
            tipDirty = true
            PL.bus.emit(Ev(.hover, paper: h, source: "stage"))
        }
        st.hover = hover >= 0 ? hover : extHover
    }

    func pointer(_ e: StagePointer, _ s: Stage) {
        lastTouch = e.touch
        switch e.kind {
        case .down:
            // mini-map: tap to fly the camera there (the web's stopPropagation: no drag / select / dbl)
            if inRect(e.x, e.y, mapR, 0) && !UIState.modal {
                let sc = tiny ? 1 / 0.82 : 1
                let wx = ((e.x - mapR.x) * sc - MAP / 2) / MS, wy = -((e.y - mapR.y) * sc - MAP / 2) / MS
                if s.autopilot { s.setAutopilot(false) }
                s.cam.goal.tx = clamp(wx, -3.2, 3.2)
                s.cam.goal.ty = clamp(wy, -3.2, 3.2)
                s.claimPointer = true
                down = nil
                return
            }
            down = Down(x: e.x, y: e.y, moved: 0, touch: e.touch)
        case .move:
            if var d = down {
                d.moved = max(d.moved, hypot(e.x - d.x, e.y - d.y))
                down = d
                if d.moved >= (d.touch ? 10 : 4) { dragging = true }
            }
        case .up: dragging = false
        case .cancel: dragging = false; down = nil
        case .click:
            let d = down
            down = nil
            guard let dd = d, dd.moved < (dd.touch ? 10 : 4), !UIState.modal else { return }
            let now = PL.time.real
            if now - lastClick.t < 0.32 && hypot(e.x - lastClick.x, e.y - lastClick.y) < 24 {
                // second click of a double-click (autopilot reset): undo the first click's selection change
                lastClick = (-1e9, -1e9, -1e9)
                if let cp = clickPrev, now - cp.t < 0.7 { setSelected(cp.sel) }
                clickPrev = nil
                return
            }
            lastClick = (e.x, e.y, now)
            let pk = pickAt(e.x, e.y)
            clickPrev = (st.selected, now)
            let clear = pk.paper < 0 || pk.paper == st.selected
            setSelected(clear ? -1 : pk.paper)
            // touch has no hover: pin the record card next to the tap for a few seconds
            pin = dd.touch && !clear ? (pk.paper, e.x, e.y, now + 4.5) : nil
        case .leave, .hover: break
        }
    }

    // ---------------------------------------------------------------- segment highlights
    private func wedge(_ i: Int, _ r0: Double, _ r1: Double, _ buf: inout [Double]) -> (Int, (Double, Double, Double, Double)) {
        let n = sectorPath(i, r0, r1, 4, &buf)
        if n == 0 { return (0, (0, 0, 0, 0)) }
        let am = sim.paperAngle(i)
        let A = proj(cos(am) * r0, sin(am) * r0), B = proj(cos(am) * r1, sin(am) * r1)
        return (n, (A.x, A.y, B.x, B.y))
    }

    private func updateHighlights(_ real: Double) {
        let hov = hover, sel = st.selected, ext = extHover
        // hover (pointer)
        if hov >= 0 && hov != sel {
            hovN = sectorPath(hov, W.R_IN, W.R_OUT, 6, &hovP)
            (wedHN, wedHG) = wedge(hov, W.R_STREAK0 + 0.004, W.R_STREAK0 + 0.95, &wedHP)
        } else { hovN = 0; wedHN = 0 }
        // hover coming from a panel
        extN = ext >= 0 && ext != sel && ext != hov ? sectorPath(ext, W.R_IN, W.R_OUT, 6, &extP) : 0
        // selection: lock-on, wedge, ruler needle, label
        selPt = nil; selBand = nil
        needleOn = false; labelOn = false; edgeOn = false
        guard sel >= 0 else { selN = 0; cornOn = false; wedSN = 0; ticksN = 0; return }
        let u = clamp((real - selT) / 0.38)
        let sc = 1 + 0.9 * (1 - easeOut(u))
        selN = sectorPath(sel, W.R_IN, W.R_OUT, 6, &selP)
        selA = 0.35 + 0.65 * u
        cornOn = sectorCorners(sel, W.R_IN - 0.012, W.R_OUT + 0.012, sc)
        cornA = min(1, u * 2.5)
        (wedSN, wedSG) = wedge(sel, W.R_STREAK0 + 0.004, W.R_STREAK1 - 0.3, &wedSP)
        let am = sim.paperAngle(sel), ca = cos(am), sa = sin(am)
        let rEnd = W.R_OUT + 0.02 + (2.32 - W.R_OUT) * easeOut(clamp((real - selT) / 0.5))
        let A = proj(ca * (W.R_OUT + 0.015), sa * (W.R_OUT + 0.015)), B = proj(ca * rEnd, sa * rEnd)
        ticksN = 0
        if !A.behind && !B.behind {
            needleOn = true
            needle = (A.x, A.y, B.x, B.y)
            var r = 1.5
            while r < rEnd - 0.01 && ticksN < 16 {
                let T = proj(ca * r, sa * r), T2 = proj(ca * (r + 0.05), sa * (r + 0.05))
                var nx = -(T2.y - T.y), ny = T2.x - T.x
                let nl0 = hypot(nx, ny), nl = nl0 > 0 ? nl0 : 1
                nx /= nl; ny /= nl
                let L = abs(r - 2) < 0.01 ? 5.0 : 3.0
                let o = ticksN * 4
                ticksP[o] = T.x - nx * L; ticksP[o + 1] = T.y - ny * L; ticksP[o + 2] = T.x + nx * L; ticksP[o + 3] = T.y + ny * L
                ticksN += 1
                r += 0.25
            }
            // label beyond the needle tip, on the outward side
            var dx = B.x - A.x, dy = B.y - A.y
            let dl0 = hypot(dx, dy), dl = dl0 > 0 ? dl0 : 1
            dx /= dl; dy /= dl
            let p = sim.papers[sel]
            let key = "\(sel)|\(p.status)|\(p.method)"
            if key != labelKey {
                labelKey = key
                lbStr = p.id + " "
                lsStr = "\(p.status.uppercased()) · \(sim.methods[p.method].id) · SEG \(PL.pad(sel + 1))/64"
                lbW = textW(lbStr, 8, 0.64)
                labelW = 12 + lbW + textW(lsStr, 8, 0.64)
            }
            var lx = B.x + dx * 8 + (dx >= 0 ? 0 : -labelW), ly = B.y + dy * 8 - 8
            if inView(B, 2) {
                labelOn = true
                lx = clamp(lx, 4, ovW - labelW - 4); ly = clamp(ly, 4, ovH - 20)
                labelX = snap(lx); labelY = snap(ly)
                labelA = clamp((real - selT - 0.25) / 0.25)
                selPt = (lx + labelW / 2, ly + 7)
            }
        }
        // edge pointer when the selected sector is off-screen
        let C = proj(ca * 1.18, sa * 1.18)
        if !C.behind { selBand = (C.x, C.y) }
        if !inView(C, 0) {
            let cx = ovW / 2, cy = ovH / 2
            var vx = C.x - cx, vy = C.y - cy
            if C.behind { vx = -vx; vy = -vy }
            let m = 16.0, sx = (ovW / 2 - m) / max(1e-6, abs(vx)), sy = (ovH / 2 - m) / max(1e-6, abs(vy))
            let s = min(sx, sy)
            let px = cx + vx * s, py = cy + vy * s
            let arrowK = abs(vx) * (ovH / ovW) > abs(vy) ? (vx > 0 ? 0 : 1) : (vy > 0 ? 2 : 3)
            let d10 = iround(degOf(am) * 10)
            let key = (sel * 4 + arrowK) * 4000 + d10
            if key != edgeKey {
                edgeKey = key
                let arrow = arrowK == 0 ? "▸" : arrowK == 1 ? "◂" : arrowK == 2 ? "▾" : "▴"
                edgeStr = "\(arrow) \(sim.papers[sel].id) · θ \(fx(degOf(am), 1))°"
                edgeW = textW(edgeStr, 7.5, 0.75) + 10
            }
            edgeOn = true
            let eh = 13.0
            edgeX = snap(clamp(px - edgeW / 2, 6, ovW - edgeW - 6)); edgeY = snap(clamp(py - eh / 2, 6, ovH - eh - 6))
        }
    }

    // ---------------------------------------------------------------- tooltip
    private func fillTip(_ i: Int) {
        let p = sim.papers[i]
        let m = sim.methods[p.method]
        tPid = p.id
        tField = p.field.uppercased()
        tSeg = "SEG \(PL.pad(i + 1))/64 · θ \(fx(degOf(sim.paperAngle(i)), 1))°"
        tTitle = ellipsize(p.title, 230, 9, 0.17)
        tSrc = ellipsize("arXiv:\(p.arxiv) · \(p.venue) \(p.year)", 230, 7.5, 0.45)
        for k in 0..<6 {
            let on = k <= p.stage, last = k == p.stage
            tPips[k] = on && !last ? 1 : (last && !(p.stage == 5 && p.result != nil)) ? 2 : (last && p.stage == 5 && p.result == "match") ? 3 : (last && p.stage == 5 && p.result == "review") ? 4 : 0
        }
        let RW = 172.0, fs = 8.5, ls = 0.17
        tRv[0] = ellipsize("\(p.stage)/5 \(p.status)", RW - 66, fs, ls); tRvCol[0] = cC4
        let stTxt: String, stCol: Color
        if p.stage == 5 && p.result == "match" { stTxt = "MATCHED · reference reproduced"; stCol = PL.C.green }
        else if p.stage == 5 && p.result == "review" { stTxt = "FURTHER REVIEW · mismatch flagged"; stCol = PL.C.pink }
        else if p.agent >= 0 { stTxt = "IN PROGRESS"; stCol = cF2 }
        else if p.stage == 0 { stTxt = "QUEUED · awaiting reader"; stCol = c62 }
        else { stTxt = "WAITING · next role"; stCol = c62 }
        tRv[1] = ellipsize(stTxt, RW, fs, ls); tRvCol[1] = stCol
        if p.agent >= 0 {
            let a = sim.agents[p.agent]
            tChipOn = true; tChip = a.color
            let pr = a.state == "working" ? " \(iround(clamp(a.progress) * 100))%" : ""
            tRv[2] = ellipsize("\(a.id) \(a.role) · \(a.state)\(pr) · \(PL.si(a.rate, 1)) tok/s", RW - 11, fs, ls)
            tRv[3] = ellipsize(a.task.isEmpty ? "—" : a.task, RW, fs, ls)
        } else {
            tChipOn = false
            tRv[2] = "— unassigned"; tRv[3] = "—"
        }
        tRvCol[2] = cC4; tRvCol[3] = cC4
        let pass = p.residual < TOL
        let measured = p.stage >= 4 || p.result != nil
        // (white-space: nowrap collapses the double spaces of the web string)
        tRv[4] = ellipsize("\(toExp(p.residual, 2)) \(measured ? (pass ? "PASS" : "> TOL") : "est.") tol \(toExp(TOL, 1))", RW, fs, ls)
        tRvCol[4] = !measured ? c62 : pass ? PL.C.green : PL.C.pink
        tRv[5] = ellipsize("\(m.id) \(m.name) · S\(PL.pad(p.scene + 1))/28", RW, fs, ls); tRvCol[5] = cC4
        tRv[6] = ellipsize("\(p.pages)pp · \(p.eqs) eq · \(p.figs) fig · \(p.refs) ref", RW, fs, ls); tRvCol[6] = cC4
        let h = sim.heat[i]
        tHeat = clamp(h / 2)
        tRv[7] = fx(h, 2); tRvCol[7] = cC4
        let ago = max(0, sim.t - p.touched)
        let sel = st.selected == i
        let verb = (pin != nil && pin!.paper == i && hover < 0) || lastTouch ? "TAP" : "CLICK"
        tFt = ellipsize("\(verb) · \(sel ? "RELEASE" : "SELECT") v\(p.version) · TOUCHED \(ago < 99 ? fx(ago, 1) + "S" : PL.mmss(ago)) AGO", 230, 7.5, 0.525)
    }
    private func updateTip(_ real: Double, _ rdt: Double) {
        var i = hover
        let ptr = st.pointer
        var cx = ptr.x, cy = ptr.y
        if i < 0, let p = pin, real < p.until, st.selected == p.paper { i = p.paper; cx = p.x; cy = p.y }
        if i != tipPaper && i >= 0 { tipDirty = true }
        let show = i >= 0 && !dragging
        tipAlpha = moveTo(tipAlpha, show ? 1 : 0, rdt * (show ? 8 : 6))
        if show { tipPaper = i }
        if tipAlpha <= 0.001 || tipPaper < 0 { return }
        tipAcc += rdt
        if tipDirty || tipAcc > 0.1 { tipAcc = 0; tipDirty = false; fillTip(tipPaper) }
        var x = cx + 18, y = cy + 16
        if x + tipW > ovW - 6 { x = cx - 18 - tipW }
        if y + tipH > ovH - 6 { y = cy - 16 - tipH }
        x = clamp(x, 6, max(6, ovW - tipW - 6))
        y = clamp(y, 6, max(6, ovH - tipH - 6))
        tipX = snap(x); tipY = snap(y)
    }

    // ================================================================ HUD
    private func setTag(_ on: Bool) { tag = on ? "AUTOPILOT" : "MANUAL"; tagOn = on; autoHud = on; layoutHud() }

    @inline(__always) private func kvW(_ k: String, _ v: String, _ mr: Double = 4, _ vr: Double = 10) -> Double { textW(k, 7.5, 0.75) + mr + textW(v, 8, 0.48) + vr }
    /// block sizes (CSS layout of the four corners) + keepout rects
    private func layoutHud() {
        let showL2 = !hudCompact && !tiny, showL3 = !narrow, showSub = !hudCompact
        // top-left
        let shotW = textW(shotTyped, 8.5, 1.02) + (showSub ? 8 + textW(shotSub, 8.5, 0.85) : 0)
        let l2 = showL2 ? kvW(hk[0], hv[0]) + kvW(hk[1], hv[1]) + kvW(hk[2], hv[2]) + kvW(hk[3], hv[3]) : 0
        let l3 = showL3 ? kvW(hk[4], hv[4]) + kvW(hk[5], hv[5]) + kvW(hk[6], hv[6]) + kvW(hk[7], hv[7]) : 0
        tlR = Rc(x: 10, y: 9, w: max(shotW, 150, l2, l3), h: 20 + (showL2 ? 12 : 0) + (showL3 ? 12 : 0))
        // top-right
        let capW = textW("RING · ", 7, 0.7) + textW(capV, 7, 0.7)
        let tw = max(MAP, capW)
        trR = Rc(x: ovW - 10 - tw, y: 8, w: tw, h: 93)
        mapR = tiny ? Rc(x: ovW - 10 - MAP * 0.82, y: 8, w: MAP * 0.82, h: MAP * 0.82) : Rc(x: ovW - 10 - MAP, y: 8, w: MAP, h: MAP)
        // bottom-left
        var r1 = 0.0, r2 = 0.0
        for k in 0..<4 { r1 += 11 + textW(ROLE_UP[k], 7.5, 0.75) + 3 + textW(cnt[k], 8, 0.48) + 11 }
        for k in 0..<3 { r2 += LEGEND_ICON_W[k] + 5 + textW(LEGEND[k], 7.5, 0.75) + 12 }
        let blH = tiny ? 12.0 : 24
        blR = Rc(x: 10, y: ovH - 8 - blH, w: max(r1, tiny ? 0 : r2), h: blH)
        // bottom-right
        let ln1 = tiny ? 0 : kvW("r", cr) + kvW("θ", ca) + textW(cz, 8, 0.48)
        let ln2 = 10 + textW(tag, 7.5, 0.9) + 8 + (narrow ? 0 : textW(hint, 8, 0.64))
        let brW = max(ln1, ln2), brH = tiny ? 12.0 : 24
        brR = Rc(x: ovW - 10 - brW, y: ovH - 8 - brH, w: brW, h: brH)
        keepout.removeAll(keepingCapacity: true); keepoutCG.removeAll(keepingCapacity: true)
        for r in [tlR, trR, blR, brR] {
            let k = Rc(x: r.x - 6, y: r.y - 6, w: r.w + 12, h: r.h + 12)
            keepout.append(k); keepoutCG.append(CGRect(x: k.x, y: k.y, width: k.w, height: k.h))
        }
    }

    private func updateHud(_ real: Double) {
        let p = st.cam.p
        let ph = sim.phase
        let name = ph >= 0 && ph < DATA.PHASES.count ? DATA.PHASES[ph] : ""
        let full = "SHOT \(PL.pad(ph + 1)) / \(name)"
        if shotFull != full { shotFull = full; shotT0 = real }
        let nT = min(full.count, max(0, ifloor((real - shotT0) / 0.022)))
        shotTyped = nT >= full.count ? full : String(full.prefix(nT))
        shotSub = st.autopilot ? "T+\(fx(sim.phaseT * DATA.PHASE_DUR, 1))s / \(Int(DATA.PHASE_DUR))s" : "FREE CAMERA"
        pgScale = st.autopilot ? sim.phaseT : 0
        hv[0] = deg3(atan2(p.ty, p.tx)) + "°"
        hv[1] = fx(hypot(p.tx, p.ty), 3)
        hv[2] = fx(6.6 / p.vh, 2) + "×"
        hv[3] = fx(p.pitch * DEG, 1) + "°"
        hv[4] = deg3(sim.ringRot) + "°"
        hv[5] = fx(sim.ringSpeed * DEG * (PL.time.paused ? 0 : 1), 2) + "°/s"
        hv[6] = deg3(p.roll) + "°"
        hv[7] = PL.mmss(sim.t) + "." + PL.pad(ifloor(sim.t.truncatingRemainder(dividingBy: 1) * 10), 1)
        // legend: live role activity (busy / total agents of that role)
        var busy = (0, 0, 0, 0), tot = (0, 0, 0, 0)
        for a in sim.agents {
            let k = roleIdx(a.role), b = a.state == "working" || a.state == "dispatch" ? 1 : 0
            switch k { case 0: tot.0 += 1; busy.0 += b; case 1: tot.1 += 1; busy.1 += b; case 2: tot.2 += 1; busy.2 += b; default: tot.3 += 1; busy.3 += b }
        }
        let bs = [busy.0, busy.1, busy.2, busy.3], ts = [tot.0, tot.1, tot.2, tot.3]
        for k in 0..<4 { cnt[k] = "\(bs[k])/\(ts[k])"; cntOn[k] = bs[k] > 0 }
        // cursor
        if hasWorld {
            cr = fx(worldR, 3)
            ca = deg3(worldA) + "°"
            cz = hover >= 0 ? "\(sim.papers[hover].id) · \(ZONES[zone])" : ZONES[zone]
            czP = hover >= 0
        } else { cr = "—.———"; ca = "———.—°"; cz = st.pointer.inside ? "HORIZON" : "NO CURSOR"; czP = false }
        layoutHud()
    }

    /// "IN FLIGHT": agents in 'dispatch' everywhere on the page
    private func inFlight() -> Int { sim.stats.dispatching }
    private func updateMap() {
        // heat ticks in three brightness buckets
        for i in 0..<SEG {
            let h = sim.heat[i] + landFlash[i] * 0.8
            let a = sim.paperAngle(i), c = cos(a), s = sin(a)
            let r0 = W.R_OUT + 0.06, r1 = r0 + 0.12 + clamp(h, 0, 2) * 0.42
            mapTB[i] = h > 1.0 ? 2 : h > 0.35 ? 1 : 0
            let o = i * 4
            mapT[o] = c * r0 * MS; mapT[o + 1] = -s * r0 * MS; mapT[o + 2] = c * r1 * MS; mapT[o + 3] = -s * r1 * MS
        }
        // dispatches in flight: from the agent's slot in the network to the paper's segment
        mapFN = 0
        var k = dispatches.count - 1
        while k >= 0 {
            let d = dispatches[k]
            let u = (sim.t - d.t0) / d.travel
            if u > 1.35 || u < -0.1 { dispatches.remove(at: k); k -= 1; continue }
            let aa = Double(d.agent) / 12 * TAU + 0.3, a1 = sim.paperAngle(d.paper)
            let x0 = cos(aa) * 0.32, y0 = sin(aa) * 0.32, x1 = cos(a1) * W.R_IN, y1 = sin(a1) * W.R_IN
            let u1 = clamp(u), u0 = clamp(u - 0.35)
            let o = mapFN * 4
            mapF[o] = (x0 + (x1 - x0) * u0) * MS; mapF[o + 1] = -(y0 + (y1 - y0) * u0) * MS
            mapF[o + 2] = (x0 + (x1 - x0) * u1) * MS; mapF[o + 3] = -(y0 + (y1 - y0) * u1) * MS
            mapFR[mapFN] = d.role; mapFN += 1
            k -= 1
        }
        // camera footprint (unproject the stage corners onto the ring plane)
        mapFootN = 0
        let tx0 = st.cam.p.tx, ty0 = st.cam.p.ty
        for k in 0..<4 {
            let cx = k == 1 || k == 2 ? st.w : 0, cy = k >= 2 ? st.h : 0
            var w = st.unproject(cx, cy)
            if w == nil { var t = 0.1; while t <= 0.9 && w == nil { w = st.unproject(cx, k < 2 ? st.h * t : st.h * (1 - t)); t += 0.1 } }
            guard let ww = w else { continue }
            var x = ww.x, y = ww.y
            let L = hypot(x - tx0, y - ty0)
            if L > 5 { x = tx0 + (x - tx0) * 5 / L; y = ty0 + (y - ty0) * 5 / L }
            mapFoot[mapFootN * 2] = x * MS; mapFoot[mapFootN * 2 + 1] = -y * MS; mapFootN += 1
        }
        mapTgt = (tx0 * MS, -ty0 * MS)
        // selection / hover / callout anchors
        @inline(__always) func rad(_ i: Int, _ r0: Double, _ r1: Double) -> (Double, Double, Double, Double) {
            let a = sim.paperAngle(i), c = cos(a), s = sin(a); return (c * r0 * MS, -s * r0 * MS, c * r1 * MS, -s * r1 * MS)
        }
        mapSelOn = st.selected >= 0
        if mapSelOn { mapSel = rad(st.selected, 0.92, W.R_STREAK1 * 0.83) }
        mapHovOn = hover >= 0 && hover != st.selected
        if mapHovOn { mapHov = rad(hover, W.R_IN, W.R_OUT + 0.6) }
        mapAnN = 0
        for c in calls where !c.dying && c.alpha >= 0.05 && mapAnN < 8 {
            let a = sim.paperAngle(c.paper)
            mapAn[mapAnN * 2] = cos(a) * c.r * MS; mapAn[mapAnN * 2 + 1] = -sin(a) * c.r * MS; mapAnN += 1
        }
        var hot = 0
        for v in sim.heat where v > 0.35 { hot += 1 }
        let cap = "64 SEG · \(PL.pad(hot)) HOT · \(PL.pad(inFlight())) IN FLIGHT"
        if cap != capV { capV = cap; layoutHud() }
    }

    // ================================================================ module
    func setup(_ s: Stage) {
        st = s
        measure()
        setTag(s.autopilot)
        // pre-warm glyph fallback lookups for every equation (𝔼, ‖, ∇, ₂ ...)
        for (t, e) in DATA.EQUATIONS { _ = textW(e, 11.5, 0); _ = textW(t, 7.5, 0) }
        PL.bus.on(.annotate) { [unowned self] e in self.onAnnotate(e) }
        PL.bus.on(.select) { [unowned self] e in self.onSelect(e) }
        PL.bus.on(.hover) { [unowned self] e in self.onExtHover(e) }
        PL.bus.on(.autopilot) { [unowned self] e in self.setTag(e.on) }
        PL.bus.on(.dispatch) { [unowned self] e in
            if e.paper >= 0 {
                self.dispatches.append(Disp(paper: e.paper, agent: max(0, e.agent), role: roleIdx(e.role), travel: max(0.3, e.travel > 0 ? e.travel : 1.4), t0: self.sim.t))
                if self.dispatches.count > 40 { self.dispatches.removeFirst() }
            }
        }
        // the landing beat: fibers reports the frame a bundle's heads visibly reach the rail ('plug'). A
        // work-carrying plug-in that happened on screen makes its paper the preferred callout anchor for
        // LAND_WIN s and re-pulses any callout already on it. Without fibers the sim's 'land' is the beat.
        PL.bus.on(.plug) { [unowned self] e in
            if e.plugKind == "ambient" || !(e.paper >= 0 && e.paper < SEG) { return }
            self.beat(e.paper, e.visible)
        }
        PL.bus.on(.land) { [unowned self] e in
            if !(e.paper >= 0 && e.paper < SEG) { return }
            self.landFlash[e.paper] = 1                  // mini-map: data, whether or not the fiber is drawn
            if !self.fibersLive() { self.beat(e.paper, true) }
        }
        PL.bus.on(.outcome) { [unowned self] e in
            for c in self.calls where c.paper == e.paper && !c.dying { c.flashT = PL.time.real; c.flashC = e.result == "match" ? Color(hex: "#a9dbc0") : Color(hex: "#e9a5b0") }
        }
        StageBridge.overlayRunning = true
        StageBridge.overlayKeepout = { [unowned self] in self.keepoutCG }
        StageBridge.overlaySelect = { [unowned self] p in self.setSelected(p) }
    }
    private func beat(_ paper: Int, _ visible: Bool) {
        let now = PL.time.real
        if visible { landRT[paper] = now }
        for c in calls where c.paper == paper && !c.dying { c.pulseT = now }
    }

    func resize(_ s: Stage) { measure() }

    func update(_ dt: Double, _ t: Double, _ s: Stage) {
        let real = PL.time.real
        let rdt = clamp(s.lastRdt > 0 ? s.lastRdt : 1.0 / 60, 0, 0.1)
        if s.w != ovW || s.h != ovH || PL.dpr != dprSnap { measure() }
        for i in 0..<SEG { landFlash[i] *= exp(-rdt * 2.5) }
        if let dp = debugPointer, real > 8.3 { s.pointer.x = dp.0; s.pointer.y = dp.1; s.pointer.inside = true }   // -ovPointer x,y (snapshots)
        updateHover()
        updateHighlights(real)
        updateCalls(real, rdt)
        updateTip(real, rdt)
        hudAcc += rdt
        if hudAcc >= 1.0 / 12 { hudAcc = 0; updateHud(real) }
        mapAcc += rdt
        if mapAcc >= 1.0 / 20 { mapAcc = 0; updateMap() }
    }

    // ================================================================ drawing
    private func path(_ ctx: Ctx, _ b: [Double], _ n: Int, close: Bool) {
        ctx.beginPath()
        ctx.moveTo(b[0], b[1])
        for k in 1..<n { ctx.lineTo(b[k * 2], b[k * 2 + 1]) }
        if close { ctx.closePath() }
    }
    /// fill the current path with a gradient running from (x0,y0) to (x1,y1) (unit gradient mapped by the CTM)
    private func fillGrad(_ ctx: Ctx, _ g: Gradient, _ e: (Double, Double, Double, Double)) {
        let dx = e.2 - e.0, dy = e.3 - e.1
        if dx * dx + dy * dy < 1e-9 { return }
        ctx.save()
        ctx.transform(dx, dy, -dy, dx, e.0, e.1)
        ctx.fillGradient = g
        ctx.fill()
        ctx.restore()
    }
    private func drawHighlights(_ ctx: Ctx) {
        ctx.lineWidth = 1; ctx.lineCap = .butt; ctx.lineJoin = .miter
        if wedSN > 0 { path(ctx, wedSP, wedSN, close: true); fillGrad(ctx, gradS, wedSG) }
        if wedHN > 0 { path(ctx, wedHP, wedHN, close: true); fillGrad(ctx, gradH, wedHG) }
        if extN > 0 {
            path(ctx, extP, extN, close: true)
            ctx.setLineDash([1, 3]); ctx.strokeStyle = cSgX; ctx.stroke(); ctx.setLineDash([])
        }
        if hovN > 0 {
            path(ctx, hovP, hovN, close: true)
            ctx.fillStyle = cSgHFill; ctx.fill()
            ctx.setLineDash([2, 2]); ctx.strokeStyle = cSgH; ctx.stroke(); ctx.setLineDash([])
        }
        if selN > 0 {
            ctx.globalAlpha = selA
            path(ctx, selP, selN, close: true)
            ctx.fillStyle = cSgSFill; ctx.fill()
            ctx.strokeStyle = cF4; ctx.stroke()
            ctx.globalAlpha = 1
        }
        if cornOn && cornA > 0 {
            ctx.globalAlpha = cornA
            ctx.beginPath()
            for k in 0..<4 { let o = k * 6; ctx.moveTo(cornP[o], cornP[o + 1]); ctx.lineTo(cornP[o + 2], cornP[o + 3]); ctx.lineTo(cornP[o + 4], cornP[o + 5]) }
            ctx.lineWidth = 1.4; ctx.strokeStyle = cF4; ctx.stroke(); ctx.lineWidth = 1
            ctx.globalAlpha = 1
        }
        if needleOn {
            ctx.beginPath(); ctx.moveTo(needle.0, needle.1); ctx.lineTo(needle.2, needle.3)
            ctx.strokeStyle = cNd; ctx.stroke()
            if ticksN > 0 {
                ctx.beginPath()
                for k in 0..<ticksN { let o = k * 4; ctx.moveTo(ticksP[o], ticksP[o + 1]); ctx.lineTo(ticksP[o + 2], ticksP[o + 3]) }
                ctx.strokeStyle = cNdt; ctx.stroke()
            }
            ctx.beginPath(); ctx.arc(needle.2, needle.3, 1.6, 0, TAU); ctx.fillStyle = cEp; ctx.fill()
        }
    }

    /// polyline drawn up to `len` px along it (the web's growing dasharray)
    private func partial(_ ctx: Ctx, _ b: [Double], _ n: Int, _ len: Double) {
        ctx.beginPath()
        ctx.moveTo(b[0], b[1])
        var left = len
        for k in 1..<n {
            let x0 = b[k * 2 - 2], y0 = b[k * 2 - 1], x1 = b[k * 2], y1 = b[k * 2 + 1]
            let l = hypot(x1 - x0, y1 - y0)
            if l >= left { let t = l > 0 ? left / l : 0; ctx.lineTo(x0 + (x1 - x0) * t, y0 + (y1 - y0) * t); break }
            ctx.lineTo(x1, y1); left -= l
        }
    }
    private func drawCallGeo(_ ctx: Ctx, _ c: Call) {
        let ga = c.gAlpha
        if c.traceOn && c.traceA > 0 {
            ctx.globalAlpha = ga * c.traceA
            ctx.beginPath(); ctx.moveTo(c.trace[0], c.trace[1]); ctx.lineTo(c.trace[2], c.trace[3])
            ctx.setLineDash([1, 2]); ctx.lineWidth = 1; ctx.strokeStyle = cTr; ctx.stroke(); ctx.setLineDash([])
        }
        ctx.globalAlpha = ga
        if c.cometOn {
            for pass in 0..<2 {
                ctx.beginPath()
                ctx.moveTo(c.comet[0], c.comet[1]); ctx.lineTo(c.comet[2], c.comet[3])
                ctx.moveTo(c.comet[4], c.comet[5]); ctx.lineTo(c.comet[6], c.comet[7])
                if pass == 0 { ctx.lineWidth = 4.5; ctx.lineCap = .square; ctx.strokeStyle = cCmu }
                else { ctx.lineWidth = 1.4; ctx.lineCap = .round; ctx.strokeStyle = cCm }
                ctx.stroke()
            }
            ctx.lineCap = .butt; ctx.lineWidth = 1
        }
        if c.leadN >= 2 && c.drawK > 0 {
            if c.drawK >= 1 { path(ctx, c.lead, c.leadN, close: false) } else { partial(ctx, c.lead, c.leadN, c.leadLen * c.drawK) }
            ctx.lineWidth = 1; ctx.strokeStyle = cLd; ctx.stroke()
        }
        if c.pulseOn && c.pulseA > 0 {
            ctx.globalAlpha = ga * c.pulseA
            ctx.beginPath(); ctx.arc(c.ax, c.ay, c.pulseR, 0, TAU); ctx.strokeStyle = cPu; ctx.stroke()
            ctx.globalAlpha = ga
        }
        if c.mOn {
            ctx.beginPath(); ctx.arc(c.ax, c.ay, 2.7, 0, TAU)
            ctx.fillStyle = cAnFill; ctx.fill(); ctx.strokeStyle = cAnStroke; ctx.stroke()
            ctx.beginPath(); ctx.arc(c.ax, c.ay, 0.9, 0, TAU); ctx.fillStyle = cDt; ctx.fill()
        }
        if c.tickOn { ctx.fillStyle = cTk; ctx.fillRect(c.tick.x, c.tick.y, c.tick.w, c.tick.h) }
        ctx.globalAlpha = 1
    }
    private func drawCard(_ ctx: Ctx, _ c: Call, _ real: Double) {
        if c.boxA <= 0.001 { return }
        ctx.globalAlpha = c.boxA
        let x = c.bx, y = c.by, w = c.bw, H = CALL_H
        ctx.fillStyle = cCallBg; ctx.fillRect(x, y, w, H)
        box(ctx, x, y, w, H, c.border)
        ctx.fillStyle = c8a; ctx.fillRect(x, y, 5, 1); ctx.fillRect(x, y, 1, 5)
        let pl = compact ? 8.0 : 10.0
        // .h: title · id
        let hb = y + (compact ? 6 : 7) + baseY(0, 10, 7.5)
        txt(ctx, c.tStr, x + pl, hb, 7.5, 400, 0.75, c8e)
        txt(ctx, c.idStr, x + w - pl, hb, 7.5, 400, 0.45, c.idCol, .right)
        // .e: expression + caret
        let fs = compact ? 10.0 : 11.5
        let eTop = y + (compact ? 20 : 22)
        let eb = baseY(eTop, compact ? 13 : 15, fs)
        txt(ctx, c.xStr, x + pl, eb, fs, 500, compact ? 0.1 : 0.115, cF3)
        if c.caretOn {
            let kh = compact ? 9.0 : 11
            ctx.fillStyle = cEc; ctx.fillRect(x + pl + c.xW + 1, eb + 1 - kh, compact ? 5 : 6, kh)
        }
        // .f: method · live value (fades in over .3 s)
        if !compact && c.footOn {
            let fa = cssEase((real - c.footT) / 0.3)
            if fa > 0 {
                ctx.globalAlpha = c.boxA * fa
                let fb = baseY(y + 40, 9, 7)
                txt(ctx, c.fmDraw, x + pl, fb, 7, 400, 0.49, c4c)
                txt(ctx, c.fvStr, x + w - pl, fb, 7, 400, 0.49, c.fvCol, .right)
                ctx.globalAlpha = c.boxA
            }
        }
        // remaining life
        if c.life > 0 { ctx.fillStyle = c8a; ctx.fillRect(x, y + H - 1, w * c.life, 1) }
        ctx.globalAlpha = 1
    }

    private func drawLabel(_ ctx: Ctx) {
        guard labelOn, labelA > 0 else { return }
        ctx.globalAlpha = labelA
        let x = labelX, y = labelY, w = labelW, h = 17.0
        ctx.fillStyle = cSlBg; ctx.fillRect(x, y, w, h)
        box(ctx, x, y, w, h, c4a)
        let b = y + 3 + baseY(0, 11, 8)
        txt(ctx, lbStr, x + 6, b, 8, 700, 0.64, cF2)
        txt(ctx, lsStr, x + 6 + lbW, b, 8, 400, 0.64, c8a)
        ctx.globalAlpha = 1
    }

    private func drawEdge(_ ctx: Ctx) {
        guard edgeOn else { return }
        let x = edgeX, y = edgeY, w = edgeW, h = 16.0
        ctx.fillStyle = cEdgeBg; ctx.fillRect(x, y, w, h)
        box(ctx, x, y, w, h, c3c)
        txt(ctx, edgeStr, x + 5, y + 2 + baseY(0, 12, 7.5), 7.5, 400, 0.75, cE8)
    }

    private func drawTip(_ ctx: Ctx) {
        guard tipAlpha > 0.001, tipPaper >= 0 else { return }
        ctx.globalAlpha = tipAlpha
        let x = tipX, y = tipY
        ctx.fillStyle = cTipBg; ctx.fillRect(x, y, tipW, tipH)
        box(ctx, x, y, tipW, tipH, c36)
        ctx.fillStyle = c9a; ctx.fillRect(x, y, 6, 1); ctx.fillRect(x, y, 1, 6)
        let cx = x + 11, cy = y + 9, cw = 230.0
        // header: pid + field · segment
        let hb = cy + 10
        txt(ctx, tPid, cx, hb, 11, 700, 0.44, cF6)
        txt(ctx, tField, cx + textW(tPid, 11, 0.44) + 6, hb, 7.5, 400, 0.75, c6a)
        txt(ctx, tSeg, cx + cw, hb, 7.5, 400, 0.6, c5c, .right)
        txt(ctx, tTitle, cx, baseY(cy + 17, 12, 9), 9, 400, 0.17, cE6)
        txt(ctx, tSrc, cx, baseY(cy + 29, 12, 7.5), 7.5, 400, 0.45, c68)
        ctx.fillStyle = c24; ctx.fillRect(cx, cy + 47, cw, 1)
        for k in 0..<8 {
            let top = cy + 53 + Double(k) * 12
            let b = baseY(top, 12, 8.5)
            txt(ctx, TIP_KEYS[k], cx, baseY(top, 12, 7.5), 7.5, 400, 0.75, c57)
            var vx = cx + 58
            if k == 0 {
                for j in 0..<6 {
                    let s = tPips[j]
                    ctx.fillStyle = s == 1 ? cBd : s == 2 ? cF4 : s == 3 ? PL.C.green : s == 4 ? PL.C.pink : c26
                    ctx.fillRect(vx + Double(j) * 10, b - 5, 8, 5)
                }
                vx += 66
            } else if k == 2 && tChipOn {
                ctx.fillStyle = tChip; ctx.fillRect(vx, b - 6, 6, 6); vx += 11
            } else if k == 7 {
                ctx.fillStyle = c23; ctx.fillRect(vx, b - 4, 70, 3)
                ctx.fillStyle = cCf; ctx.fillRect(vx, b - 4, 70 * tHeat, 3)
                vx += 77
            }
            txt(ctx, tRv[k], vx, b, 8.5, 400, 0.17, tRvCol[k])
        }
        txt(ctx, tFt, cx, baseY(cy + 154, 10, 7.5), 7.5, 400, 0.525, c4c)
        ctx.globalAlpha = 1
    }

    // ---------------------------------------------------------------- HUD blocks
    private func drawKV(_ ctx: Ctx, _ x: inout Double, _ b: Double, _ k: String, _ v: String, _ kc: Color, _ vc: Color, _ mr: Double = 4, _ vr: Double = 10) {
        txt(ctx, k, x, b, 7.5, 400, 0.75, kc); x += textW(k, 7.5, 0.75) + mr
        txt(ctx, v, x, b, 8, 400, 0.48, vc); x += textW(v, 8, 0.48) + vr
    }
    private func drawHud(_ ctx: Ctx) {
        // scrims first (painted at the bottom of the HUD's stacking context)
        scrims[0].draw(ctx, tlR); scrims[1].draw(ctx, trR); scrims[2].draw(ctx, blR); scrims[3].draw(ctx, brR)
        let showL2 = !hudCompact && !tiny, showL3 = !narrow, showSub = !hudCompact
        // ---- top-left: shot + camera
        var x = tlR.x, y = tlR.y
        let sb = baseY(y, 12, 8.5)
        txt(ctx, shotTyped, x, sb, 8.5, 700, 1.02, cDe)
        if showSub { txt(ctx, shotSub, x + textW(shotTyped, 8.5, 1.02) + 8, sb, 8.5, 400, 0.85, c55) }
        ctx.fillStyle = c25; ctx.fillRect(x, y + 15, 150, 1)
        if pgScale > 0 { ctx.fillStyle = cC8; ctx.fillRect(x, y + 15, 150 * pgScale, 1) }
        ctx.fillStyle = c3a
        for k in 1..<4 { ctx.fillRect(x + 37.5 * Double(k), y + 13, 1, 5) }
        let kc = autoHud ? c45 : c70, vc = autoHud ? c4c : cB2
        var ly = y + 20
        if showL2 { var xx = x; let b = baseY(ly, 12, 8); for k in 0..<4 { drawKV(ctx, &xx, b, hk[k], hv[k], kc, vc) }; ly += 12 }
        if showL3 { var xx = x; let b = baseY(ly, 12, 8); for k in 4..<8 { drawKV(ctx, &xx, b, hk[k], hv[k], kc, vc) } }
        // ---- top-right: mini-map + caption
        if tiny { ctx.save(); ctx.translate(ovW - 10, 8); ctx.scale(0.82, 0.82); ctx.translate(-(ovW - 10), -8) }
        drawMap(ctx, ovW - 10 - MAP / 2, 8 + MAP / 2)
        let capB = baseY(8 + MAP + 3, 12, 7)
        let capVW = textW(capV, 7, 0.7)
        txt(ctx, capV, ovW - 10, capB, 7, 400, 0.7, c8a, .right)
        txt(ctx, "RING · ", ovW - 10 - capVW, capB, 7, 400, 0.7, c6a, .right)
        if tiny { ctx.restore() }
        // ---- bottom-left: legend
        x = blR.x; y = blR.y
        var b = baseY(y, 12, 8)
        for k in 0..<4 {
            ctx.fillStyle = ROLE_COL[k]; ctx.fillRect(x, b - 6, 6, 6); x += 11
            txt(ctx, ROLE_UP[k], x, b, 7.5, 400, 0.75, c70); x += textW(ROLE_UP[k], 7.5, 0.75) + 3
            txt(ctx, cnt[k], x, b, 8, 400, 0.48, cntOn[k] ? cE6 : c9a); x += textW(cnt[k], 8, 0.48) + 11
        }
        if !tiny {
            x = blR.x; b = baseY(y + 12, 12, 8)
            for k in 0..<3 {
                let iy = b + 1 - 8
                drawIcon(ctx, k, x, iy)
                x += LEGEND_ICON_W[k] + 5
                txt(ctx, LEGEND[k], x, b, 7.5, 400, 0.75, c6a); x += textW(LEGEND[k], 7.5, 0.75) + 12
            }
        }
        // ---- bottom-right: cursor + mode
        let xr = ovW - 10
        y = brR.y
        if !tiny {
            b = baseY(y, 12, 8)
            var xx = xr - (kvW("r", cr) + kvW("θ", ca) + textW(cz, 8, 0.48))
            drawKV(ctx, &xx, b, "r", cr, c70, cB2)
            drawKV(ctx, &xx, b, "θ", ca, c70, cB2)
            txt(ctx, cz, xx, b, 8, 400, 0.48, czP ? cEc : c8a)
            y += 12
        }
        b = baseY(y, 12, 8)
        let hintS = hint
        let tagTW = textW(tag, 7.5, 0.9), tagW = 10 + tagTW
        var xx = xr - (tagW + 8 + (narrow ? 0 : textW(hintS, 8, 0.64)))
        if tagOn { ctx.fillStyle = cD2; ctx.fillRect(xx, y, tagW, 11) } else { box(ctx, xx, y, tagW, 11, c3a) }
        txt(ctx, tag, xx + 5, b, 7.5, tagOn ? 700 : 400, 0.9, tagOn ? c0a : c9a)
        xx += tagW + 8
        if !narrow { txt(ctx, hintS, xx, b, 8, 400, 0.64, c5e) }
    }
    private func drawIcon(_ ctx: Ctx, _ k: Int, _ x: Double, _ y: Double) {
        ctx.save()
        ctx.beginPath(); ctx.rect(x, y, LEGEND_ICON_W[k], 8); ctx.clip()
        ctx.translate(x, y)
        switch k {
        case 0:
            ctx.beginPath(); ctx.moveTo(0, 7.5); ctx.bezierCurveTo(6, 7.5, 10, 1, 18, 0.8)
            ctx.lineWidth = 1; ctx.strokeStyle = PL.C.pink; ctx.stroke()
            ctx.beginPath(); ctx.moveTo(0, 5.5); ctx.bezierCurveTo(6, 5.5, 10, 0, 18, -0.2)
            ctx.lineWidth = 0.8; ctx.strokeStyle = c8a; ctx.stroke()
        case 1:
            ctx.beginPath()
            ctx.moveTo(0, 1); ctx.lineTo(16, 1); ctx.moveTo(0, 3.2); ctx.lineTo(10, 3.2); ctx.moveTo(0, 5.4); ctx.lineTo(13, 5.4); ctx.moveTo(0, 7.5); ctx.lineTo(7, 7.5)
            ctx.lineWidth = 0.8; ctx.strokeStyle = cBd; ctx.stroke()
        default:
            ctx.beginPath(); ctx.arc(4.5, 4, 2.6, 0, TAU); ctx.lineWidth = 1; ctx.strokeStyle = cE8; ctx.stroke()
        }
        ctx.restore()
        ctx.lineWidth = 1
    }
    private func drawMap(_ ctx: Ctx, _ cx: Double, _ cy: Double) {
        ctx.save()
        ctx.beginPath(); ctx.rect(cx - MAP / 2, cy - MAP / 2, MAP, MAP); ctx.clip()
        ctx.translate(cx, cy)
        ctx.lineWidth = 1; ctx.lineCap = .butt; ctx.lineJoin = .miter
        @inline(__always) func circ(_ r: Double) { ctx.beginPath(); ctx.arc(0, 0, r, 0, TAU) }
        circ(38.5); ctx.fillStyle = cMapBg; ctx.fill()
        circ(W.R_STREAK1 * 0.83 * MS); ctx.strokeStyle = c26; ctx.stroke()
        circ(0.97 * MS); ctx.fillStyle = cMapIn; ctx.fill(); ctx.setLineDash([1, 2]); ctx.stroke(); ctx.setLineDash([])
        circ(W.R_IN * MS); ctx.strokeStyle = c48; ctx.stroke()
        circ((W.R_BAND0 + W.R_BAND1) / 2 * MS); ctx.lineWidth = (W.R_BAND1 - W.R_BAND0) * MS; ctx.strokeStyle = c14; ctx.stroke(); ctx.lineWidth = 1
        circ(W.R_OUT * MS); ctx.strokeStyle = c6a; ctx.stroke()
        ctx.beginPath()
        for k in 0..<4 { let a = Double(k) * Double.pi / 2, c = cos(a), s = -sin(a); ctx.moveTo(c * 35, s * 35); ctx.lineTo(c * 38.5, s * 38.5) }
        ctx.moveTo(-2, 0); ctx.lineTo(2, 0); ctx.moveTo(0, -2); ctx.lineTo(0, 2)
        ctx.strokeStyle = c3c; ctx.stroke()
        // heat ticks
        for bkt in 0..<3 {
            ctx.beginPath()
            var any = false
            for i in 0..<SEG where mapTB[i] == bkt { let o = i * 4; ctx.moveTo(mapT[o], mapT[o + 1]); ctx.lineTo(mapT[o + 2], mapT[o + 3]); any = true }
            if any { ctx.lineWidth = bkt == 2 ? 1.2 : 1; ctx.strokeStyle = bkt == 0 ? c3c : bkt == 1 ? c8a : cE6; ctx.stroke() }
        }
        ctx.lineWidth = 1
        // dispatches in flight
        if mapFN > 0 {
            ctx.lineCap = .round
            for role in 0..<4 {
                ctx.beginPath()
                var any = false
                for k in 0..<mapFN where mapFR[k] == role { let o = k * 4; ctx.moveTo(mapF[o], mapF[o + 1]); ctx.lineTo(mapF[o + 2], mapF[o + 3]); any = true }
                if any { ctx.strokeStyle = ROLE_COL[role]; ctx.stroke() }
            }
            ctx.lineCap = .butt
        }
        // camera footprint
        if mapFootN >= 2 {
            path(ctx, mapFoot, mapFootN, close: true)
            ctx.fillStyle = cFoot; ctx.fill()
            ctx.lineJoin = .round; ctx.strokeStyle = cA8; ctx.stroke(); ctx.lineJoin = .miter
        }
        ctx.beginPath()
        ctx.moveTo(mapTgt.0 - 2.5, mapTgt.1); ctx.lineTo(mapTgt.0 + 2.5, mapTgt.1); ctx.moveTo(mapTgt.0, mapTgt.1 - 2.5); ctx.lineTo(mapTgt.0, mapTgt.1 + 2.5)
        ctx.strokeStyle = cF0; ctx.stroke()
        if mapSelOn { ctx.beginPath(); ctx.moveTo(mapSel.0, mapSel.1); ctx.lineTo(mapSel.2, mapSel.3); ctx.lineWidth = 1.5; ctx.strokeStyle = cWhite; ctx.stroke(); ctx.lineWidth = 1 }
        if mapHovOn { ctx.beginPath(); ctx.moveTo(mapHov.0, mapHov.1); ctx.lineTo(mapHov.2, mapHov.3); ctx.strokeStyle = cBd; ctx.stroke() }
        for k in 0..<mapAnN { ctx.beginPath(); ctx.arc(mapAn[k * 2], mapAn[k * 2 + 1], 1.6, 0, TAU); ctx.strokeStyle = cF0; ctx.stroke() }
        ctx.restore()
    }

    func drawOverlay(_ s: Stage, _ ctx: Ctx) {
        let real = PL.time.real
        ctx.textBaseline = .alphabetic
        // #overlay: segment highlights, callout leaders, selection label, cards
        drawHighlights(ctx)
        for c in calls where c.shown { drawCallGeo(ctx, c) }
        drawLabel(ctx)
        for c in calls where c.shown { drawCard(ctx, c, real) }
        // #stage-hud: corner blocks, edge pointer, tooltip
        drawHud(ctx)
        drawEdge(ctx)
        drawTip(ctx)
        ctx.letterSpacing = 0; ctx.textAlign = .left; ctx.globalAlpha = 1
    }
}
