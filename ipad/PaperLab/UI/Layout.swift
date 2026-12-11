// =====================================================================
// ARGUS (iPad) — layout: css/style.css as code
//   .dashboard  the 3 x 3 grid (header / rails + stage / deck) — iPad landscape
//   .stacked    the flowed page (header, stage, deck 4 x 3, rails 4-up) — iPad portrait
//   .narrow     the phone layout (2-up) — Split View / Slide Over / iPad mini portrait
// All rects are CSS px (points) in CONTENT coordinates (the page scrolls in
// the stacked layouts; subtract the scroll offset to get screen points).
// =====================================================================
import Foundation
import CoreGraphics

enum LayoutMode { case dashboard, stacked, narrow }

struct PanelInfo {
    let id: String
    let title: String
    let group: Int        // 0 deck, 1 left rail, 2 right rail
    let weight: Double    // rail flex weight (--w)
    /// fed by this device's real telemetry (DeviceProbe): drawn with the cyan LIVE marker
    var live: Bool { DeviceProbe.isLive(id) }
}

/// the 20 panels in DOM order (index.html): left rail, right rail, deck
let PANELS: [PanelInfo] = [
    PanelInfo(id: "procs", title: "SYSTEM / PROCESS TABLE", group: 1, weight: 1.5),
    PanelInfo(id: "cores", title: "CPU / CORE LOAD", group: 1, weight: 1),
    PanelInfo(id: "memory", title: "MEMORY / PRESSURE", group: 1, weight: 0.9),
    PanelInfo(id: "host", title: "HOST / LIVE TELEMETRY", group: 1, weight: 0.9),
    PanelInfo(id: "gpu", title: "GPU / TENSOR CORES", group: 2, weight: 1.1),
    PanelInfo(id: "tokens", title: "MODEL / TOKEN STREAM", group: 2, weight: 1),
    PanelInfo(id: "attention", title: "ATTENTION / HEAD ACTIVITY", group: 2, weight: 1),
    PanelInfo(id: "training", title: "TRAINING / LOSS CURVE", group: 2, weight: 1),
    PanelInfo(id: "feed", title: "INVESTIGATION FEED", group: 0, weight: 1),
    PanelInfo(id: "solver", title: "ADVECTION / PARTICLE SOLVER", group: 0, weight: 1),
    PanelInfo(id: "workspace", title: "METHOD WORKSPACE", group: 0, weight: 1),
    PanelInfo(id: "diff", title: "SHARED SCENE / DIFFERENCE FIELD", group: 0, weight: 1),
    PanelInfo(id: "pipeline", title: "PIPELINE / PAPER STATES", group: 0, weight: 1),
    PanelInfo(id: "latency", title: "LATENCY / HISTOGRAM", group: 0, weight: 1),
    PanelInfo(id: "routes", title: "SOURCE / EXTRACTION ROUTES", group: 0, weight: 1),
    PanelInfo(id: "validation", title: "VALIDATION / SAMPLE BUFFER", group: 0, weight: 1),
    PanelInfo(id: "agents", title: "12 AGENTS / DISPATCH", group: 0, weight: 1),
    PanelInfo(id: "index", title: "METHOD / REFERENCE INDEX", group: 0, weight: 1),
    PanelInfo(id: "netio", title: "NETWORK / PACKET FLOW", group: 0, weight: 1),
    PanelInfo(id: "bus", title: "EVENT BUS / TRACE", group: 0, weight: 1),
]
let PANEL_SHORT: [String: String] = ["feed": "FEED", "solver": "SOLVER", "workspace": "WORK", "diff": "DIFF", "pipeline": "PIPE", "latency": "LAT", "routes": "ROUTES", "validation": "VALID", "agents": "AGENTS", "index": "INDEX", "netio": "NET", "bus": "BUS", "procs": "PROCS", "cores": "CPU", "memory": "MEM", "host": "HOST", "gpu": "GPU", "tokens": "TOKENS", "attention": "ATTN", "training": "TRAIN"]

struct HeaderStat { let key: String; let label: String; let shortLabel: String; let warn: Bool; let x: Bool; let hasKV: Bool }
let HEADER_STATS: [HeaderStat] = [
    HeaderStat(key: "papers", label: "PAPERS", shortLabel: "PAPERS", warn: false, x: false, hasKV: true),
    HeaderStat(key: "agents", label: "AGENTS", shortLabel: "AGENTS", warn: false, x: false, hasKV: true),
    HeaderStat(key: "methods", label: "METHODS", shortLabel: "METHODS", warn: false, x: false, hasKV: true),
    HeaderStat(key: "scenes", label: "REF. SCENES", shortLabel: "REF. SCENES", warn: false, x: false, hasKV: true),
    HeaderStat(key: "review", label: "FURTHER REVIEW", shortLabel: "REVIEW", warn: true, x: false, hasKV: true),
    HeaderStat(key: "tps", label: "TOKENS / S", shortLabel: "TOKENS / S", warn: false, x: true, hasKV: true),
    HeaderStat(key: "matched", label: "PAPERS MATCHED", shortLabel: "PAPERS MATCHED", warn: false, x: true, hasKV: true),
    HeaderStat(key: "uptime", label: "UPTIME", shortLabel: "UPTIME", warn: false, x: true, hasKV: false),
]

struct ChromeFonts {
    var h1 = 17.0, sub = 8.0, statLabel = 7.5, statValue = 13.0, clock = 13.0, clockSub = 8.0, button = 8.5, phaseLabel = 7.0
    var h3 = 9.0, pm = 8.0, pf = 8.0
}

struct Pad { var t: Double, r: Double, b: Double, l: Double }

struct LabLayout {
    var mode: LayoutMode = .dashboard
    var viewport = CGSize(width: 1, height: 1)
    var contentHeight: Double = 1
    var gap: Double = 6
    var short = false
    var big = false
    var cinema = false
    var fonts = ChromeFonts()
    // header
    var header = CGRect.zero
    var brand = CGRect.zero
    var stats: [CGRect] = []          // 8, .zero = hidden
    var statLabelShort = false
    var clock = CGRect.zero
    var buttons: [CGRect] = []        // AUTO CINEMA Q PAUSE ?
    var buttonsFullWidth = false
    var phasebar = CGRect.zero
    // stage (outer rect incl. the 1px border)
    var stage = CGRect.zero
    // panels
    var panels: [String: CGRect] = [:]
    var panelPad = Pad(t: 8, r: 10, b: 7, l: 10)
    var phMargin: Double = 6
    var railFootHidden = false
    // inspector
    var inspector = CGRect.zero
    var xbar = CGRect.zero
    var xbarCompact = false
    var crumbsHidden = false

    var stageInner: CGRect { stage.insetBy(dx: 1, dy: 1) }
}

enum Layout {
    /// CSS text baseline inside a line box (Chrome): the font's ascent / descent are rounded to whole px,
    /// the half-leading is floored, the baseline sits ascent below the content top
    static func baseline(_ size: Double, _ lineHeight: Double) -> Double {
        let a = (GlyphAtlas.shared.emAscent * size).rounded(), d = (GlyphAtlas.shared.emDescent * size).rounded()
        return ((size * lineHeight - (a + d)) / 2).rounded(.down) + a
    }
    static func width(_ s: String, _ size: Double, _ spacingEm: Double) -> Double {
        Double(s.unicodeScalars.count) * (0.6 * size + spacingEm * size)
    }

    /// dashboard when the viewport is a landscape iPad (or larger); the web breakpoint is 1180 x 680, the iPad
    /// build keeps the dashboard down to 1100 so every landscape iPad (mini 1133, Air 1180) gets the instrument wall
    static func compute(_ vp: CGSize, cinema: Bool) -> LabLayout {
        var L = LabLayout()
        L.viewport = vp
        L.cinema = cinema
        let vw = Double(vp.width), vh = Double(vp.height)
        let narrow = vw <= 760
        let stacked = !narrow && (vw < 1100 || vh <= 680)
        L.mode = narrow ? .narrow : stacked ? .stacked : .dashboard
        L.big = vw >= 2000 && vh >= 1100
        L.short = L.mode == .dashboard && vh <= 860 && vh >= 681
        var f = ChromeFonts()
        if L.big { f.h1 = 20; f.sub = 9; f.statLabel = 8.5; f.statValue = 15; f.clock = 15; f.clockSub = 9.5; f.button = 9.5; f.phaseLabel = 8; f.h3 = 10; f.pm = 9; f.pf = 9 }
        if narrow { f.h1 = 14; f.sub = 7; f.statValue = 12; f.phaseLabel = 6.5 }
        L.fonts = f
        L.gap = narrow ? 5 : L.short ? 5 : L.big ? 8 : 6
        let gap = L.gap
        if L.big { L.panelPad = Pad(t: 10, r: 12, b: 8, l: 12) }
        if L.short { L.panelPad = Pad(t: 6, r: 9, b: 5, l: 9); L.phMargin = 4; L.railFootHidden = true }

        // ---------------------------------------------------------------- header metrics
        let brandW = max(width("CLAUDE CODE / ARGUS", f.h1, 0.035), width("RESEARCH PAPERS → REPRODUCIBLE EXPERIMENTS", f.sub, 0.09))
        let brandH = f.h1 * 1.45 + 3 + f.sub * 1.45
        let btnLabels = ["AUTO", "CINEMA", "Q:MED", "RESUME", "?"]
        var btnW = btnLabels.map { width($0, f.button, 0.08) + 14 + 2 }
        btnW[2] = width("Q:MED", f.button, 0.08) + 16
        let btnH = f.button * 1.45 + 8 + 2
        let clockW = max(width("00:00:00", f.clock, 0.04), width("120 FPS · 16.7 MS · MED", f.clockSub, 0.08))
        let clockH = f.clock * 1.25 + f.clockSub * 1.25
        let btnsW = btnW.reduce(0, +) + 3 * 4
        let statH = f.statLabel * 1.45 + 4 + f.statValue * 1.45 + 4 + 6

        func placeButtons(_ x: Double, _ y: Double) -> [CGRect] {
            var r: [CGRect] = []
            var bx = x
            for w in btnW { r.append(CGRect(x: bx, y: y, width: w, height: btnH)); bx += w + 3 }
            return r
        }
        func phase(_ x: Double, _ y: Double, _ w: Double) -> CGRect { CGRect(x: x, y: y, width: w, height: 16) }

        let x0 = gap, innerW = vw - 2 * gap
        if L.mode == .dashboard {
            let toph = L.big ? 84.0 : 76.0
            let railw = L.big ? clamp(0.17 * vw, 340, 440) : clamp(0.175 * vw, 250, 340)
            let deckh = L.big ? clamp(0.30 * vh, 330, 440) : L.short ? clamp(0.28 * vh, 220, 300) : clamp(0.29 * vh, 250, 330)
            L.header = CGRect(x: x0, y: 0, width: innerW, height: toph)
            // header grid: padding 8 6 0; columns auto | 1fr | auto (gap 28); rows (toph - 24) | 16
            let hx = x0 + 6, hw = innerW - 12, row1 = toph - 8 - 16
            L.brand = CGRect(x: hx, y: 8 + (row1 - brandH) / 2, width: brandW, height: brandH)
            let ctrlW = clockW + 14 + btnsW
            let cx = hx + hw - ctrlW
            L.clock = CGRect(x: cx, y: 8 + (row1 - clockH) / 2, width: clockW, height: clockH)
            L.buttons = placeButtons(cx + clockW + 14, 8 + (row1 - btnH) / 2)
            let sx = hx + brandW + 28, sw = max(0, cx - 28 - sx)
            let nStats = vw > 1600 ? 8 : vw > 1360 ? 6 : 5
            L.stats = statRects(sx, 8, sw, statH, nStats, gap: 10, hideX: vw <= 1360)
            L.phasebar = phase(hx, toph - 16, hw)
            // body grid
            let midY = toph + gap
            let midH = max(80, vh - gap - toph - deckh - 2 * gap)
            let deckY = midY + midH + gap
            if cinema {
                L.stage = CGRect(x: x0, y: midY, width: innerW, height: max(80, vh - gap - midY))
            } else {
                L.stage = CGRect(x: x0 + railw + gap, y: midY, width: innerW - 2 * railw - 2 * gap, height: midH)
                railRects(&L, group: 1, x: x0, y: midY, w: railw, h: midH, gap: gap)
                railRects(&L, group: 2, x: x0 + innerW - railw, y: midY, w: railw, h: midH, gap: gap)
                let areas = [["feed", "solver", "workspace", "diff", "pipeline", "latency"], ["routes", "validation", "agents", "index", "netio", "bus"]]
                gridRects(&L, areas, x: x0, y: deckY, w: innerW, rowH: (deckh - gap) / 2, gap: gap)
            }
            L.contentHeight = vh
        } else {
            // ------------------------------------------------ flowed page
            var y = 0.0
            let hx = x0 + 6, hw = innerW - 12
            if L.mode == .stacked {
                // rows: brand | ctrl ; stats ; phasebar (row-gap 10)
                let row1 = max(brandH, max(clockH, btnH))
                L.brand = CGRect(x: hx, y: 8 + (row1 - brandH) / 2, width: brandW, height: brandH)
                let ctrlW = clockW + 14 + btnsW
                L.clock = CGRect(x: hx + hw - ctrlW, y: 8 + (row1 - clockH) / 2, width: clockW, height: clockH)
                L.buttons = placeButtons(hx + hw - btnsW, 8 + (row1 - btnH) / 2)
                let sy = 8 + row1 + 10
                L.stats = statRects(hx, sy, hw, statH, 5, gap: 10, hideX: true)
                L.phasebar = phase(hx, sy + statH + 10, hw)
                y = L.phasebar.maxY
            } else {
                // narrow: brand + clock ; stats ; buttons (full width) ; phasebar (row-gap 8)
                let row1 = max(brandH, clockH)
                L.brand = CGRect(x: hx, y: 8 + (row1 - brandH) / 2, width: brandW, height: brandH)
                L.clock = CGRect(x: hx + hw - clockW, y: 8 + (row1 - clockH) / 2, width: clockW, height: clockH)
                let sy = 8 + row1 + 8
                L.stats = statRects(hx, sy, hw, statH, 5, gap: 6, hideX: true)
                L.statLabelShort = true
                let by = sy + statH + 8
                let nbh = f.button * 1.45 + 14 + 2
                let bw = (hw - 3 * 4) / 5
                L.buttons = (0..<5).map { CGRect(x: hx + Double($0) * (bw + 3), y: by, width: bw, height: nbh) }
                L.buttonsFullWidth = true
                L.phasebar = phase(hx, by + nbh + 8, hw)
                y = L.phasebar.maxY
            }
            L.header = CGRect(x: x0, y: 0, width: innerW, height: y)
            y += gap
            let stageH = cinema ? max(200, vh - 120) : (L.mode == .narrow ? max(320, 0.7 * vh) : max(380, 0.64 * vh))
            L.stage = CGRect(x: x0, y: y, width: innerW, height: stageH)
            y += stageH
            if !cinema {
                y += gap
                if L.mode == .stacked {
                    let areas = [["feed", "solver", "workspace", "diff"], ["routes", "validation", "agents", "index"], ["pipeline", "latency", "netio", "bus"]]
                    gridRects(&L, areas, x: x0, y: y, w: innerW, rowH: 190, gap: gap)
                    y += 3 * 190 + 2 * gap + gap
                    let rl = ["procs", "cores", "memory", "host"], rr = ["gpu", "tokens", "attention", "training"]
                    gridRects(&L, [rl], x: x0, y: y, w: innerW, rowH: 210, gap: gap); y += 210 + gap
                    gridRects(&L, [rr], x: x0, y: y, w: innerW, rowH: 210, gap: gap); y += 210
                } else {
                    let areas = [["feed", "solver"], ["workspace", "diff"], ["routes", "validation"], ["agents", "index"], ["pipeline", "latency"], ["netio", "bus"]]
                    gridRects(&L, areas, x: x0, y: y, w: innerW, rowH: 180, gap: gap)
                    y += 6 * 180 + 5 * gap + gap
                    gridRects(&L, [["procs", "cores"], ["memory", "host"]], x: x0, y: y, w: innerW, rowH: 210, gap: gap); y += 2 * 210 + gap + gap
                    gridRects(&L, [["gpu", "tokens"], ["attention", "training"]], x: x0, y: y, w: innerW, rowH: 210, gap: gap); y += 2 * 210 + gap
                }
            }
            y += gap
            L.contentHeight = max(vh, y)
        }
        // inspector (expanded panel): inset 8vh 10vw; the bar sits above it
        if narrow {
            L.inspector = CGRect(x: 0, y: 40, width: vw, height: vh - 40)
            L.xbar = CGRect(x: 0, y: 0, width: vw, height: 40)
            L.xbarCompact = true
        } else {
            L.inspector = CGRect(x: 0.1 * vw, y: 0.08 * vh, width: 0.8 * vw, height: 0.84 * vh)
            L.xbar = CGRect(x: 0.1 * vw, y: 0.08 * vh - 24, width: 0.8 * vw, height: 18)
        }
        L.crumbsHidden = vw <= 1100
        return L
    }

    private static func statRects(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ n: Int, gap: Double, hideX: Bool) -> [CGRect] {
        var r = [CGRect](repeating: .zero, count: 8)
        let cw = max(0, (w - gap * Double(n - 1)) / Double(n))
        var col = 0
        for (i, s) in HEADER_STATS.enumerated() {
            if col >= n { break }
            if hideX && s.x { continue }
            r[i] = CGRect(x: x + Double(col) * (cw + gap), y: y, width: cw, height: h)
            col += 1
        }
        return r
    }
    private static func railRects(_ L: inout LabLayout, group: Int, x: Double, y: Double, w: Double, h: Double, gap: Double) {
        let ps = PANELS.filter { $0.group == group }
        let total = ps.reduce(0) { $0 + $1.weight }
        // .rail > .panel { flex: var(--w) 1 0 } with box-sizing: border-box: a flex item's base size can't be
        // smaller than its padding + border, so each panel gets those first and the rest is split by weight
        let fixed = 2 + L.panelPad.t + L.panelPad.b
        let avail = h - gap * Double(ps.count - 1) - fixed * Double(ps.count)
        var yy = y
        for p in ps {
            let ph = fixed + avail * p.weight / total
            L.panels[p.id] = CGRect(x: x, y: yy, width: w, height: ph)
            yy += ph + gap
        }
    }
    private static func gridRects(_ L: inout LabLayout, _ areas: [[String]], x: Double, y: Double, w: Double, rowH: Double, gap: Double) {
        for (ri, row) in areas.enumerated() {
            let n = Double(row.count)
            let cw = (w - gap * (n - 1)) / n
            for (ci, id) in row.enumerated() {
                L.panels[id] = CGRect(x: x + Double(ci) * (cw + gap), y: y + Double(ri) * (rowH + gap), width: cw, height: rowH)
            }
        }
    }
}
