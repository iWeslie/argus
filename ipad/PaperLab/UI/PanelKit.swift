// =====================================================================
// ARGUS (iPad) — panels: contract, chrome, scheduler, inspector
//
// Contract (Swift twin of PL.panel(id, { fps, init, frame, expand })):
//   final class FeedPanel: Panel {
//       var fps: Double { 30 }                    // max redraw rate; 0 = only after api.invalidate()
//       func setup(_ api: PanelAPI) { cv = api.canvas() }   // PL.panelCanvas(api.body)
//       func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) { … cv.ctx … }
//       func expand(_ on: Bool, _ api: PanelAPI) { }
//       func pointer(_ e: PanelPointer, _ api: PanelAPI) { }   // pointermove / leave / click …
//   }
// api.meta / api.foot are the header's right-hand text (.pm) and the footer (.pf);
// assign plain strings or coloured runs (api.metaRuns / api.footRuns).
// A canvas from api.canvas() always matches its body rect (CSS px) at the
// display scale, re-fitted on layout changes with cv.dirty = true and
// cv.onResize called, exactly like PL.fitCanvas.
// =====================================================================
import Foundation
import CoreGraphics
import Metal

struct TextRun {
    var text: String
    var color: Color
    var weight: Int = 400
    /// > 0: an inline-block square instead of text (e.g. a live dot): side `box`, right margin `boxMargin`,
    /// bottom `boxRaise` px above the baseline (CSS vertical-align); drawn in `color`
    var box: Double = 0
    var boxMargin: Double = 0
    var boxRaise: Double = 0
    init(_ text: String, _ color: Color, _ weight: Int = 400) { self.text = text; self.color = color; self.weight = weight }
    static func dot(_ size: Double, margin: Double, raise: Double, _ color: Color) -> TextRun {
        var r = TextRun("", color); r.box = size; r.boxMargin = margin; r.boxRaise = raise; return r
    }
}

struct PanelPointer {
    enum Kind { case move, down, up, click, leave }
    var kind: Kind
    /// body-local CSS px (relative to the canvas when `canvas` >= 0)
    var x: Double
    var y: Double
    var touch: Bool
    /// index of the api canvas under the pointer (-1 = the body outside every canvas)
    var canvas: Int = 0
}

protocol Panel: AnyObject {
    var fps: Double { get }
    func setup(_ api: PanelAPI)
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI)
    func expand(_ on: Bool, _ api: PanelAPI)
    func pointer(_ e: PanelPointer, _ api: PanelAPI)
}
extension Panel {
    var fps: Double { 30 }
    func expand(_ on: Bool, _ api: PanelAPI) {}
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {}
}

final class PanelAPI {
    let id: String
    let title: String
    let group: Int
    /// .pm text (header right) and .pf text (footer, hidden when empty)
    var meta: String = "" { didSet { if meta != oldValue { metaRuns = nil } } }
    var metaRuns: [TextRun]? = nil
    /// the web panels' metaFitter: candidate meta texts, longest first; the host shows the first one that fits
    /// beside the untruncated title (title + 8px gap + text <= header width, and <= 55% of it), else none
    var metaForms: [String]? = nil
    /// colour of the meta text (setMeta(api, s, color) on the web); nil = the .pm default (dim)
    var metaColor: Color? = nil
    /// ops.js setMeta: when no form fits, show the LAST form ellipsized to the room the title leaves (instead of none)
    var metaEllipsizeLast = false
    var foot: String = "" { didSet { if foot != oldValue { footRuns = nil } } }
    var footRuns: [TextRun]? = nil
    /// right-hand footer runs (flex: none, the web's `.pf {display:flex; justify-content:space-between; gap:8px}`);
    /// the left text (foot / footRuns) is ellipsized to the width that is left
    var footRight: [TextRun]? = nil
    /// footer font size (CSS px), set by the host layout (for panels that fit their own footer text)
    /// footer font size (set by the host) and letter-spacing (em; the web .pf default .03em)
    var footSize: Double = 8
    var footSpacingEm = 0.03
    /// opt-in: pointer events over the footer row reach pointer() with canvas == -2 (body-local coordinates, y > body height)
    var footPointer = false
    var visible = true
    var expanded = false
    /// h3 title scroll width (CSS px, letter-spacing included) as laid out now; set by the host on every layout
    /// (the web panels read it through a ResizeObserver to fit their own meta variants)
    var titleW: Double = 0
    /// per-panel CSS overrides while expanded: `.expanded > .ph .pm{font-size}` and `.expanded > .pf{font-size;margin-top}`
    var expandedMetaSize: Double? = nil
    var expandedFootSize: Double? = nil
    var expandedFootGap: Double? = nil
    var dirty = true
    func invalidate() { dirty = true }
    /// body size in CSS px (after chrome)
    private(set) var bodyW: Double = 1
    private(set) var bodyH: Double = 1
    struct CanvasSlot { let canvas: Canvas; let layout: ((CGRect) -> CGRect)?; var rect: CGRect }
    private(set) var slots: [CanvasSlot] = []

    init(id: String, title: String, group: Int) { self.id = id; self.title = title; self.group = group }

    /// PL.panelCanvas(api.body): a canvas filling the body. `layout` maps the body rect (origin 0,0) to a sub-rect.
    @discardableResult func canvas(_ layout: ((CGRect) -> CGRect)? = nil) -> Canvas {
        let c = Canvas("panel \(id) \(slots.count)")
        slots.append(CanvasSlot(canvas: c, layout: layout, rect: .zero))
        fitCanvases()
        return c
    }
    var canvases: [Canvas] { slots.map { $0.canvas } }

    func setBody(_ w: Double, _ h: Double) {
        let nw = max(1, w), nh = max(1, h)
        if nw == bodyW && nh == bodyH && slots.allSatisfy({ $0.rect != .zero }) { return }
        bodyW = nw; bodyH = nh
        fitCanvases()
    }
    private func fitCanvases() {
        let body = CGRect(x: 0, y: 0, width: bodyW, height: bodyH)
        for i in 0..<slots.count {
            let r = slots[i].layout?(body) ?? body
            slots[i].rect = r
            if r.width >= 1 && r.height >= 1 {   // hidden (0-size) hosts keep their backing store
                slots[i].canvas.resize(Double(r.width), Double(r.height), dpr: PL.dpr)
            }
        }
    }
}

/// placeholder for a panel whose module is missing (the web build's .panel.failed "module offline")
final class OfflinePanel: Panel {
    var fps: Double { 0 }
    func setup(_ api: PanelAPI) {}
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {}
}

final class PanelEntry {
    let info: PanelInfo
    let api: PanelAPI
    let def: Panel
    var ok = true
    var failed = false
    var acc = 1e9
    let idx: Int
    var rect = CGRect.zero       // outer rect, content coords (or the inspector rect when expanded)
    var bodyRect = CGRect.zero   // content coords
    var titleRect = CGRect.zero
    var footLaidOut = false
    init(info: PanelInfo, def: Panel, idx: Int, failed: Bool) {
        self.info = info; self.def = def; self.idx = idx; self.failed = failed
        api = PanelAPI(id: info.id, title: info.title, group: info.group)
    }
    var fps: Double { def.fps }
}

// =====================================================================
// PanelHost
// =====================================================================
final class PanelHost {
    private(set) var live: [PanelEntry] = []
    private(set) var order: [PanelEntry] = []          // inspector paging: deck, left rail, right rail
    private(set) var expanded: PanelEntry? = nil
    private var pFrame = 0
    var panelScale = 1.0
    private var cg = (slow: 0.0, good: 0.0, wait: 6.0, lastRestore: -1e9)

    init() {
        for (i, info) in PANELS.enumerated() {
            let def = Registry.makePanel(info.id)
            let e = PanelEntry(info: info, def: def ?? OfflinePanel(), idx: i, failed: def == nil)
            live.append(e)
        }
        order = live.filter { $0.info.group == 0 } + live.filter { $0.info.group == 1 } + live.filter { $0.info.group == 2 }
    }

    func setupAll() {
        for e in live where !e.failed { e.def.setup(e.api) }
    }

    // ------------------------------------------------------------ geometry
    /// header height of a panel (h3 line box; the meta shares its baseline)
    static func headerH(_ L: LabLayout, expanded: Bool) -> Double { (expanded ? 11 : L.fonts.h3) * 1.45 }

    func applyLayout(_ L: LabLayout) {
        for e in live {
            let ex = e === expanded
            guard let r0 = ex ? L.inspector : L.panels[e.info.id] else { e.rect = .zero; continue }
            e.rect = r0
            let pad = ex ? Pad(t: 14, r: 18, b: 12, l: 18) : L.panelPad
            let hh = PanelHost.headerH(L, expanded: ex)
            let footOn = !e.api.foot.isEmpty || e.api.footRuns != nil
            e.footLaidOut = footOn
            let pfFs = ex ? (e.api.expandedFootSize ?? L.fonts.pf) : L.fonts.pf
            let pfGap = ex ? (e.api.expandedFootGap ?? 5) : 5
            let footH = (footOn && !(L.railFootHidden && e.info.group != 0 && !ex)) ? pfGap + pfFs * 1.45 : 0
            e.api.titleW = Layout.width(e.info.title, ex ? 11 : L.fonts.h3, 0.085) + (e.info.live ? PanelHost.liveIndent(ex ? 11 : L.fonts.h3) : 0)
            let bx = r0.minX + 1 + pad.l, by = r0.minY + 1 + pad.t + hh + (L.phMargin)
            let bw = r0.width - 2 - pad.l - pad.r
            let bh = r0.height - 2 - pad.t - pad.b - hh - L.phMargin - footH
            e.titleRect = CGRect(x: r0.minX, y: r0.minY, width: r0.width, height: 1 + pad.t + hh + L.phMargin)
            e.bodyRect = CGRect(x: bx, y: by, width: max(0, bw), height: max(0, bh))
            e.api.footSize = L.fonts.pf
            if r0.width > 1 { e.api.setBody(Double(e.bodyRect.width), Double(e.bodyRect.height)) }
        }
    }

    // ------------------------------------------------------------ scheduler (phase-locked slots + CPU governor)
    func cpuGovernor(_ rdt: Double, refreshHz: Double, gpuMs: Double) {
        let hz = min(60, refreshHz), budget = 1000 / hz
        let fps = PL.time.fps
        let cpuBound = fps < 0.9 * hz && (gpuMs < 0 || gpuMs < 0.45 * budget)
        cg.slow = cpuBound ? cg.slow + rdt : max(0, cg.slow - rdt)
        cg.good = fps >= 0.97 * hz ? cg.good + rdt : 0
        if panelScale == 1 && cg.slow > 2 {
            panelScale = 0.5; cg.slow = 0; cg.good = 0
            cg.wait = PL.time.real - cg.lastRestore < 15 ? min(60, cg.wait * 2) : 6
        } else if panelScale < 1 && cg.good > cg.wait { panelScale = 1; cg.good = 0; cg.lastRestore = PL.time.real }
    }

    func framePanels(_ rdt: Double, refreshHz: Double) {
        let t = PL.time.t, paused = PL.time.paused
        pFrame += 1
        let hz = max(30, min(240, refreshHz))
        for e in live {
            if !e.ok || e.failed { continue }
            e.acc += rdt
            let base = e.fps
            let fps = (expanded != nil && expanded !== e && base > 0) ? min(3, base) : base
            var due: Bool
            let f = (fps > 0 && e !== expanded) ? fps * panelScale : fps
            if f > 0 { let div = max(1, Int((hz / f).rounded())); due = (pFrame + e.idx) % div == 0 || e.acc >= 2 / f }
            else { due = e.api.dirty }
            if !due || !e.api.visible || (paused && !e.api.dirty && e.acc < 0.5) { continue }
            let dt = min(e.acc, 0.5)
            e.acc = 0; e.api.dirty = false
            e.def.frame(paused ? 0 : dt, t, e.api)
            if (!e.api.foot.isEmpty || e.api.footRuns != nil) != e.footLaidOut { needsLayout = true }
        }
    }

    // ------------------------------------------------------------ inspector
    func setExpanded(_ entry: PanelEntry?) {
        let prev = expanded
        if prev === entry { return }
        if let p = prev {
            p.api.expanded = false; expanded = nil
            p.def.expand(false, p.api)
            p.api.invalidate(); p.acc = 1e9
        }
        if let e = entry {
            e.api.expanded = true; expanded = e
            e.def.expand(true, e.api)
            e.api.invalidate(); e.acc = 1e9
            expandT0 = PL.time.real
        }
        UIState.expanded = expanded?.info.id
        needsLayout = true
    }
    var expandT0 = -1e9
    var needsLayout = true
    func toggleExpand(_ e: PanelEntry) { setExpanded(expanded === e ? nil : e) }
    func stepExpand(_ d: Int) {
        guard let x = expanded, let i = order.firstIndex(where: { $0 === x }) else { return }
        let n = order.count
        setExpanded(order[((i + d) % n + n) % n])
    }
    func entry(_ id: String) -> PanelEntry? { live.first { $0.info.id == id } }

    // ------------------------------------------------------------ chrome (drawn into the main pass every frame)
    private static let cBorder = Color(hex: "#222222"), cBorderX = Color(hex: "#3a3a3a"), cTitle = Color(hex: "#f0f0f0")
    /// LIVE marker (panels showing this device's real data): cyan frame, bracket and title square
    static let cLive = Color(hex: "#5fd0e4"), cLiveBorder = Color(hex: "#1c4f5a"), cLiveBorderX = Color(hex: "#2c7484")
    static func liveIndent(_ h3: Double) -> Double { (h3 * 0.55).rounded() + 5 }

    /// draw one panel: frame, header, footer, body canvases. ctx is in CSS px of the viewport (scroll applied by the caller)
    func drawPanel(_ e: PanelEntry, _ ctx: Ctx, _ L: LabLayout, scrollY: Double) {
        let ex = e === expanded
        let r = e.rect.offsetBy(dx: 0, dy: -scrollY)
        if r.width < 2 || r.maxY < 0 || r.minY > L.viewport.height { return }
        let x = Double(r.minX), y = Double(r.minY), w = Double(r.width), h = Double(r.height)
        // fade in when the inspector opens (.xin 150 ms)
        let a = ex ? clamp((PL.time.real - expandT0) / 0.15) : 1
        ctx.save()
        ctx.globalAlpha = a
        ctx.fillStyle = ex ? Color(hex: "#0e0e0e") : PL.C.panel
        ctx.fillRect(x, y, w, h)
        // 1px border (box-sizing border-box: inside the rect)
        let live = e.info.live
        let bc = live ? (ex ? PanelHost.cLiveBorderX : PanelHost.cLiveBorder) : ex ? PanelHost.cBorderX : PanelHost.cBorder
        hairRect(ctx, x, y, w, h, bc)
        // instrument corner bracket (top-left, 6px, over the border)
        ctx.fillStyle = live ? PanelHost.cLive : PL.C.line3
        ctx.fillRect(x - 1, y - 1, 6, 1)
        ctx.fillRect(x - 1, y - 1, 1, 6)
        // header
        let pad = ex ? Pad(t: 14, r: 18, b: 12, l: 18) : L.panelPad
        let h3 = ex ? 11.0 : L.fonts.h3
        let hh = h3 * 1.45
        let base = y + 1 + pad.t + Layout.baseline(h3, 1.45)   // h3 baseline (CSS line box)
        let innerW = w - 2 - pad.l - pad.r
        // meta: right aligned, max 55% of the header
        var metaW = 0.0
        let pm = ex ? (e.api.expandedMetaSize ?? L.fonts.pm) : L.fonts.pm
        ctx.font = PL.font(pm, 400)
        ctx.letterSpacing = pm * 0.04
        ctx.textBaseline = .alphabetic
        if let forms = e.api.metaForms {
            let tf = FontSpec(h3, 800)
            let tW = ctx.textWidth(e.info.title, tf, h3 * 0.085) + (live ? PanelHost.liveIndent(h3) : 0)
            for s in forms where !s.isEmpty {
                let mw = ctx.textWidth(s, ctx.font, ctx.letterSpacing)
                if tW + 8 + mw + 1 <= innerW && mw <= innerW * 0.55 {
                    metaW = mw
                    ctx.fillStyle = e.api.metaColor ?? PL.C.dim; ctx.textAlign = .left
                    ctx.fillText(s, x + w - 1 - pad.r - mw, base)
                    break
                }
            }
            if metaW == 0 && e.api.metaEllipsizeLast, let s = forms.last, !s.isEmpty {
                let room = min(innerW * 0.55, max(40, innerW - tW - 12))
                let t = ellipsize(ctx, s, room)
                metaW = min(room, ctx.textWidth(t, ctx.font, ctx.letterSpacing))
                ctx.fillStyle = e.api.metaColor ?? PL.C.dim; ctx.textAlign = .left
                ctx.fillText(t, x + w - 1 - pad.r - metaW, base)
            }
        } else if let runs = e.api.metaRuns {
            metaW = min(innerW * 0.55, runs.reduce(0) { $0 + ($1.box > 0 ? $1.box + $1.boxMargin : ctx.textWidth($1.text, FontSpec(pm, $1.weight), pm * 0.04)) })
            drawRuns(ctx, runs, x + w - 1 - pad.r - metaW, base, maxW: metaW, size: pm, spacing: pm * 0.04)
        } else if !e.api.meta.isEmpty {
            let full = ctx.textWidth(e.api.meta, ctx.font, ctx.letterSpacing)
            metaW = min(innerW * 0.55, full)
            ctx.fillStyle = e.api.metaColor ?? PL.C.dim
            ctx.textAlign = .left
            ctx.fillText(ellipsize(ctx, e.api.meta, metaW), x + w - 1 - pad.r - metaW, base)
        }
        ctx.font = PL.font(h3, 800)
        ctx.letterSpacing = h3 * 0.085
        ctx.fillStyle = PanelHost.cTitle
        ctx.textAlign = .left
        let ind = live ? PanelHost.liveIndent(h3) : 0
        if live {
            let sq = (h3 * 0.55).rounded()
            ctx.fillStyle = PanelHost.cLive
            ctx.fillRect(x + 1 + pad.l, (base - h3 * 0.36 - sq / 2).rounded(), sq, sq)
            ctx.fillStyle = PanelHost.cTitle
        }
        let titleMax = max(0, innerW - ind - (metaW > 0 ? metaW + 8 : 0))
        ctx.fillText(ellipsize(ctx, e.info.title, titleMax), x + 1 + pad.l + ind, base)
        // footer
        let footOn = !e.api.foot.isEmpty || e.api.footRuns != nil
        if footOn && !(L.railFootHidden && e.info.group != 0 && !ex) {
            let fs = ex ? (e.api.expandedFootSize ?? L.fonts.pf) : L.fonts.pf
            let fy = y + h - 1 - pad.b - fs * 1.45 + Layout.baseline(fs, 1.45)
            ctx.font = PL.font(fs, 400)
            ctx.letterSpacing = fs * e.api.footSpacingEm
            var leftW = innerW
            if let rr = e.api.footRight, !rr.isEmpty {
                var rw = 0.0
                for r in rr { rw += ctx.textWidth(r.text, FontSpec(fs, r.weight), fs * e.api.footSpacingEm) }
                rw = min(rw, innerW)
                drawRuns(ctx, rr, x + 1 + pad.l + innerW - rw, fy, maxW: rw, size: fs, spacing: fs * e.api.footSpacingEm)
                leftW = max(0, innerW - rw - 8)
                ctx.font = PL.font(fs, 400)
            }
            if let runs = e.api.footRuns { drawRuns(ctx, runs, x + 1 + pad.l, fy, maxW: leftW, size: fs, spacing: fs * e.api.footSpacingEm) }
            else { ctx.fillStyle = PL.C.dim; ctx.fillText(ellipsize(ctx, e.api.foot, leftW), x + 1 + pad.l, fy) }
        }
        ctx.letterSpacing = 0
        // body
        let b = e.bodyRect.offsetBy(dx: 0, dy: -scrollY)
        if e.failed {
            ctx.font = PL.font(8, 400); ctx.letterSpacing = 0.8; ctx.fillStyle = PL.C.faint; ctx.textAlign = .center; ctx.textBaseline = .middle
            ctx.fillText("module offline", Double(b.midX), Double(b.midY))
            ctx.textAlign = .left; ctx.textBaseline = .alphabetic; ctx.letterSpacing = 0
        } else {
            ctx.imageSmoothingEnabled = false
            for s in e.api.slots where s.rect.width >= 1 && s.rect.height >= 1 {
                let cx = Double(b.minX + s.rect.minX), cy = Double(b.minY + s.rect.minY)
                // snap to device pixels so the texture maps 1:1
                let dpr = PL.dpr
                let sx = (cx * dpr).rounded() / dpr, sy = (cy * dpr).rounded() / dpr
                ctx.save()
                ctx.setScissorCSS(Double(b.minX), Double(b.minY), Double(b.width), Double(b.height), dpr: dpr)
                ctx.drawImage(s.canvas, 0, 0, Double(s.canvas.pixelWidth), Double(s.canvas.pixelHeight), sx, sy, Double(s.canvas.pixelWidth) / dpr, Double(s.canvas.pixelHeight) / dpr)
                ctx.restore()
            }
            ctx.imageSmoothingEnabled = true
        }
        ctx.restore()
    }

    func hairRect(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: Color) {
        ctx.fillStyle = c
        ctx.fillRect(x, y, w, 1); ctx.fillRect(x, y + h - 1, w, 1)
        ctx.fillRect(x, y + 1, 1, h - 2); ctx.fillRect(x + w - 1, y + 1, 1, h - 2)
    }

    func drawRuns(_ ctx: Ctx, _ runs: [TextRun], _ x: Double, _ y: Double, maxW: Double, size: Double, spacing: Double) {
        var cx = x
        let end = x + maxW
        ctx.textAlign = .left
        for r in runs {
            if r.box > 0 {
                if cx + r.box > end + 0.5 { break }
                ctx.fillStyle = r.color; ctx.fillRect(cx, y - r.boxRaise - r.box, r.box, r.box)
                cx += r.box + r.boxMargin
                continue
            }
            let f = FontSpec(size, r.weight)
            ctx.font = f
            let wv = ctx.textWidth(r.text, f, spacing)
            ctx.fillStyle = r.color
            if cx + wv <= end + 0.5 { ctx.fillText(r.text, cx, y); cx += wv }
            else { ctx.fillText(ellipsize(ctx, r.text, end - cx), cx, y); break }
        }
    }
}

/// text-overflow: ellipsis
func ellipsize(_ ctx: Ctx, _ s: String, _ maxW: Double) -> String {
    let f = ctx.font, sp = ctx.letterSpacing
    if ctx.textWidth(s, f, sp) <= maxW + 0.01 { return s }
    let ell = ctx.textWidth("…", f, sp)
    var out = ""
    var w = 0.0
    for ch in s {
        let cw = ctx.textWidth(String(ch), f, sp)
        if w + cw + ell > maxW { break }
        out.append(ch); w += cw
    }
    return out + "…"
}

extension Ctx {
    /// clip to a CSS-px rect of the main target (device px scissor)
    func setScissorCSS(_ x: Double, _ y: Double, _ w: Double, _ h: Double, dpr: Double) {
        let x0 = Int((x * dpr).rounded(.down)), y0 = Int((y * dpr).rounded(.down))
        let x1 = Int(((x + w) * dpr).rounded(.up)), y1 = Int(((y + h) * dpr).rounded(.up))
        setScissor(x: x0, y: y0, w: x1 - x0, h: y1 - y0)
    }
}
