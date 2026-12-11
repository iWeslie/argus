// =====================================================================
// ARGUS (iPad) — Canvas 2D on Metal
//
// A CanvasRenderingContext2D work-alike, so the web build's panel code ports
// line by line:
//     ctx.clearRect(0, 0, w, h); ctx.fillStyle = PL.C.pink; ctx.fillRect(…)
//     ctx.beginPath(); ctx.moveTo(…); ctx.lineTo(…); ctx.stroke()
//     ctx.font = PL.font(9, 700); ctx.textAlign = .right; ctx.fillText("…", x, y)
//     ctx.measureText(s).width · save/restore · translate/scale/rotate/setTransform
//     clip() (axis-aligned bounds) · setLineDash · createLinearGradient · createPattern
//     drawImage(canvas | bitmap, …) · putImageData-style Bitmaps
//
// Each Canvas owns a retained GPU texture (like a <canvas> backing store).
// Drawing calls only RECORD: vertices go straight into this frame's arena
// (Render/Gfx.swift), commands into the canvas's draw list. The renderer
// later encodes one 4x-MSAA pass per canvas that was drawn this frame
// (memoryless MSAA + stencil on device, resolved into the texture), so a
// panel that is not due this frame costs nothing but its composite quad.
//
// Anti-aliasing: strokes, discs and rings are analytic (exact 1/256 steps
// like Skia), text is grey-scale AA from the glyph atlas, everything else
// (rects at fractional px, polygons, the stencil-then-cover fills of
// non-convex paths) gets 4x MSAA.
// =====================================================================
import Foundation
import Metal
import simd

typealias F2 = SIMD2<Float>

// ------------------------------------------------------------ transform (canvas matrix: [a c e; b d f])
struct Affine {
    var a = 1.0, b = 0.0, c = 0.0, d = 1.0, e = 0.0, f = 0.0
    @inline(__always) func apply(_ x: Double, _ y: Double) -> F2 { F2(Float(a * x + c * y + e), Float(b * x + d * y + f)) }
    @inline(__always) func applyD(_ x: Double, _ y: Double) -> (Double, Double) { (a * x + c * y + e, b * x + d * y + f) }
    @inline(__always) func mul(_ m: Affine) -> Affine {   // self * m
        Affine(a: a * m.a + c * m.b, b: b * m.a + d * m.b, c: a * m.c + c * m.d, d: b * m.c + d * m.d, e: a * m.e + c * m.f + e, f: b * m.e + d * m.f + f)
    }
    var scale: Double { sqrt(abs(a * d - b * c)) }
    var axisAligned: Bool { abs(b) < 1e-9 && abs(c) < 1e-9 && a > 0 && d > 0 }
    func inverted() -> Affine {
        let det = a * d - b * c
        if abs(det) < 1e-12 { return Affine() }
        let id = 1 / det
        return Affine(a: d * id, b: -b * id, c: -c * id, d: a * id, e: (c * f - d * e) * id, f: (b * e - a * f) * id)
    }
}

enum TextAlign { case left, right, center, start, end }
enum TextBaseline { case alphabetic, top, middle, bottom, hanging, ideographic }
enum LineCap { case butt, round, square }
enum LineJoin { case miter, round, bevel }
enum Composite { case sourceOver, lighter, copy }

struct TextMetrics { var width: Double; var actualBoundingBoxAscent: Double; var actualBoundingBoxDescent: Double }

/// linear gradient (createLinearGradient), coordinates in user space at fill time
final class Gradient {
    let x0: Double, y0: Double, x1: Double, y1: Double
    var stops: [(Double, Color)] = []
    init(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) { self.x0 = x0; self.y0 = y0; self.x1 = x1; self.y1 = y1 }
    func addColorStop(_ o: Double, _ c: Color) {
        stops.append((clamp(o), c))
        stops.sort { $0.0 < $1.0 }
    }
    @inline(__always) func color(at t: Double) -> Color {
        if stops.isEmpty { return .clear }
        if t <= stops[0].0 { return stops[0].1 }
        let n = stops.count
        if t >= stops[n - 1].0 { return stops[n - 1].1 }
        for i in 1..<n where t <= stops[i].0 {
            let (o0, c0) = stops[i - 1], (o1, c1) = stops[i]
            let k = Float(o1 > o0 ? (t - o0) / (o1 - o0) : 1)
            // canvas interpolates premultiplied colours
            let a = c0.a + (c1.a - c0.a) * k
            if a <= 0 { return Color(0, 0, 0, 0) }
            let r = (c0.r * c0.a + (c1.r * c1.a - c0.r * c0.a) * k) / a
            let g = (c0.g * c0.a + (c1.g * c1.a - c0.g * c0.a) * k) / a
            let b = (c0.b * c0.a + (c1.b * c1.a - c0.b * c0.a) * k) / a
            return Color(r, g, b, a)
        }
        return stops[n - 1].1
    }
}

/// repeating image fill (createPattern(src, 'repeat'))
final class Pattern {
    let source: ImageSource
    /// CanvasPattern.setTransform: pattern space (source pixels) -> user space (identity = 1 source px per user unit)
    var transform = Affine()
    init(_ s: ImageSource) { source = s }
    func setTransform(_ m: Affine) { transform = m }
    /// device px -> texture uv for a CTM `m` (the pattern is anchored to the user-space origin, mapped through m * transform)
    @inline(__always) func uvMap(_ m: Affine) -> (inv: Affine, w: Float, h: Float) {
        (m.mul(transform).inverted(), Float(source.pixelWidth), Float(source.pixelHeight))
    }
}

enum Paint {
    case color(Color)
    case linear(Gradient)
    case pattern(Pattern)
}

protocol ImageSource: AnyObject {
    var gpuTexture: MTLTexture? { get }
    var pixelWidth: Int { get }
    var pixelHeight: Int { get }
    /// called when drawn: uploads a dirty bitmap / records a canvas dependency
    func willDraw(into list: DrawList)
}

// ------------------------------------------------------------ recorded commands
struct DrawCmd {
    var chunk: Int32 = 0
    var first: Int32 = 0
    var count: Int32 = 0
    var blend: UInt8 = 0            // 0 source-over, 1 lighter, 2 copy
    var stencil: UInt8 = 0          // 0 none, 1 write (non-convex fill), 2 cover
    var tex: MTLTexture? = nil      // texture(1): images / patterns
    var atlas: MTLTexture? = nil    // texture(0): glyph atlas
    var sx: Int32 = 0, sy: Int32 = 0, sw: Int32 = 0, sh: Int32 = 0  // scissor (device px)
    var custom: Int32 = -1          // index into DrawList.customs
}

final class DrawList {
    var cmds: [DrawCmd] = []
    var customs: [(MTLRenderCommandEncoder) -> Void] = []
    var deps: [Canvas] = []
    func reset() { cmds.removeAll(keepingCapacity: true); customs.removeAll(keepingCapacity: true); deps.removeAll(keepingCapacity: true) }
    var isEmpty: Bool { cmds.isEmpty }
}

// ------------------------------------------------------------ Bitmap (ImageData)
/// RGBA8 straight-alpha pixels on the CPU (ImageData); drawn with drawImage / putImageData.
final class Bitmap: ImageSource {
    let width: Int, height: Int
    var data: [UInt8]
    private var texs: [MTLTexture?] = [nil, nil, nil]
    private var cur = 0
    private var dirty = true
    private var staging: [UInt8] = []
    /// true: `data` already holds premultiplied RGBA8 (the writer did the putImageData conversion) — uploaded as is
    var premultiplied = false
    init(_ w: Int, _ h: Int) { width = max(1, w); height = max(1, h); data = [UInt8](repeating: 0, count: max(1, w) * max(1, h) * 4) }
    func markDirty() { dirty = true }
    var pixelWidth: Int { width }
    var pixelHeight: Int { height }
    var gpuTexture: MTLTexture? { texs[cur] }
    func willDraw(into list: DrawList) {
        if !dirty, texs[cur] != nil { return }
        dirty = false
        cur = (cur + 1) % 3      // never overwrite a texture an in-flight frame may sample
        if texs[cur] == nil {
            texs[cur] = Gfx.shared.makeTexture(width, height, .rgba8Unorm, usage: [.shaderRead], storage: .shared, label: "bitmap")
        }
        if premultiplied {
            data.withUnsafeBytes { src in
                texs[cur]!.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: src.baseAddress!, bytesPerRow: width * 4)
            }
            return
        }
        if staging.count != data.count { staging = [UInt8](repeating: 0, count: data.count) }
        // premultiply on upload (every texture in the 2D pipeline is premultiplied)
        data.withUnsafeBufferPointer { src in
            staging.withUnsafeMutableBufferPointer { dst in
                let n = width * height
                for i in 0..<n {
                    let o = i * 4
                    let a = UInt16(src[o + 3])
                    if a == 255 { dst[o] = src[o]; dst[o + 1] = src[o + 1]; dst[o + 2] = src[o + 2]; dst[o + 3] = 255 }
                    else {
                        dst[o] = UInt8((UInt16(src[o]) * a + 127) / 255); dst[o + 1] = UInt8((UInt16(src[o + 1]) * a + 127) / 255)
                        dst[o + 2] = UInt8((UInt16(src[o + 2]) * a + 127) / 255); dst[o + 3] = UInt8(a)
                    }
                }
                texs[cur]!.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: dst.baseAddress!, bytesPerRow: width * 4)
            }
        }
    }
}

// ------------------------------------------------------------ Canvas (a <canvas> element)
final class Canvas: ImageSource {
    let ctx: Ctx
    private(set) var w: Double = 1, h: Double = 1, dpr: Double = 2
    /// flips true after a resize so a panel can re-layout cached geometry (cv.dirty)
    var dirty = true
    var onResize: ((Canvas) -> Void)? = nil
    private(set) var pixelWidth: Int = 1
    private(set) var pixelHeight: Int = 1
    private(set) var tex: MTLTexture? = nil
    let list = DrawList()
    var clearedThisFrame = false
    private(set) var hasContent = false
    var registered = false
    private var sized = false
    let label: String
    /// the main (drawable) target: recorded into the frame's final pass instead of a texture
    let isMain: Bool

    init(_ label: String, main: Bool = false) {
        self.label = label
        self.isMain = main
        ctx = Ctx()
        ctx.canvas = self
    }
    convenience init(_ w: Double, _ h: Double, dpr: Double = PL.dpr, label: String = "offscreen") {
        self.init(label)
        resize(w, h, dpr: dpr)
    }

    var gpuTexture: MTLTexture? { tex }
    func willDraw(into list: DrawList) { if registered && list !== self.list { list.deps.append(self) } }

    /// match the backing store to w x h CSS px at `dpr` (PL.fitCanvas). Clears the canvas and its context state on change.
    @discardableResult func resize(_ nw: Double, _ nh: Double, dpr nd: Double) -> Bool {
        let cw = max(1, nw.rounded()), ch = max(1, nh.rounded())
        if sized && cw == w && ch == h && nd == dpr { return false }
        sized = true
        w = cw; h = ch; dpr = nd
        pixelWidth = max(1, Int((cw * nd).rounded())); pixelHeight = max(1, Int((ch * nd).rounded()))
        tex = isMain ? nil : Gfx.shared.makeTexture(pixelWidth, pixelHeight, .rgba8Unorm, label: label)
        hasContent = false
        list.reset(); clearedThisFrame = false
        ctx.resetState()
        ctx.setTransform(nd, 0, 0, nd, 0, 0)
        dirty = true
        onResize?(self)
        return true
    }
    /// set the size in device pixels directly (main target)
    func setTarget(pixelWidth pw: Int, pixelHeight ph: Int, dpr nd: Double) {
        pixelWidth = pw; pixelHeight = ph; dpr = nd
        w = Double(pw) / nd; h = Double(ph) / nd
    }

    /// called by Ctx when the first command of a frame is recorded
    func noteRecording() {
        if !registered && !isMain { registered = true; Renderer2D.shared.pending.append(self) }
    }

    // ------------------------------------------------------------ encode (renderer)
    func encodePass(_ cb: MTLCommandBuffer) {
        defer { list.reset(); clearedThisFrame = false; registered = false }
        if list.isEmpty && clearedThisFrame == false { return }
        let g = Gfx.shared!
        let fmt = MTLPixelFormat.rgba8Unorm
        if tex == nil { tex = g.makeTexture(pixelWidth, pixelHeight, fmt, label: label) }
        // a canvas that was not cleared this frame keeps its pixels (retained backing store): draw on top of them
        // without MSAA (an MSAA attachment can't load the resolved texture); cleared canvases get 4x MSAA
        let restore = !clearedThisFrame && hasContent
        let rpd = MTLRenderPassDescriptor()
        let s = restore ? 1 : g.samples2D
        if s > 1 {
            rpd.colorAttachments[0].texture = g.transientTexture(pixelWidth, pixelHeight, fmt, samples: s)
            rpd.colorAttachments[0].resolveTexture = tex
            rpd.colorAttachments[0].storeAction = .multisampleResolve
            rpd.colorAttachments[0].loadAction = .clear
        } else {
            rpd.colorAttachments[0].texture = tex
            rpd.colorAttachments[0].storeAction = .store
            rpd.colorAttachments[0].loadAction = restore ? .load : .clear
        }
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.stencilAttachment.texture = g.transientTexture(pixelWidth, pixelHeight, .stencil8, samples: s)
        rpd.stencilAttachment.loadAction = .clear
        rpd.stencilAttachment.storeAction = .dontCare
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.label = label
        Renderer2D.shared.drawList(list, enc, format: fmt, samples: s, w: pixelWidth, h: pixelHeight)
        enc.endEncoding()
        hasContent = true
    }
}

// ------------------------------------------------------------ the shared 2D renderer (pipelines, pending canvases)
final class Renderer2D {
    static var shared: Renderer2D!
    var pending: [Canvas] = []
    private let dummy: MTLTexture
    private let quadIdx: Int = 0

    init() {
        dummy = Gfx.shared.makeTexture(1, 1, .rgba8Unorm, usage: [.shaderRead], storage: .shared, label: "dummy")
        var z: UInt32 = 0
        dummy.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &z, bytesPerRow: 4)
    }

    /// encode every canvas drawn this frame (dependencies first)
    func encodePending(_ cb: MTLCommandBuffer) {
        if pending.isEmpty { return }
        var done = Set<ObjectIdentifier>()
        func visit(_ c: Canvas, _ depth: Int) {
            let id = ObjectIdentifier(c)
            if done.contains(id) { return }
            done.insert(id)
            if depth < 8 { for d in c.list.deps { visit(d, depth + 1) } }
            c.encodePass(cb)
        }
        let list = pending
        pending.removeAll(keepingCapacity: true)
        for c in list { visit(c, 0) }
    }

    func pipe(_ format: MTLPixelFormat, _ samples: Int, _ blend: UInt8, _ stencil: UInt8) -> MTLRenderPipelineState {
        let g = Gfx.shared!
        if stencil == 1 { return g.pipeline(vs: "c2d_vs", fs: "c2d_stencil_fs", format: format, samples: samples, blend: .stencilOnly, stencil: .stencil8) }
        let b: Gfx.Blend = blend == 1 ? .add : blend == 2 ? .copy : .alpha
        return g.pipeline(vs: "c2d_vs", fs: "c2d_fs", format: format, samples: samples, blend: b, stencil: .stencil8)
    }

    func drawCopy(_ enc: MTLRenderCommandEncoder, from: MTLTexture, w: Int, h: Int, format: MTLPixelFormat, samples: Int) {
        let (b, o, p) = Gfx.shared.arena.alloc(6 * MemoryLayout<V2D>.stride, align: 256)
        let v = p.bindMemory(to: V2D.self, capacity: 6)
        let W = Float(w), H = Float(h)
        let white = Color.white.packedPremul()
        let P: [(Float, Float, Float, Float)] = [(0, 0, 0, 0), (W, 0, 1, 0), (0, H, 0, 1), (W, 0, 1, 0), (W, H, 1, 1), (0, H, 0, 1)]
        for i in 0..<6 { v[i] = V2D(pos: F2(P[i].0, P[i].1), uv: F2(P[i].2, P[i].3), p: F2(1, 0), color: white, kind: 2) }
        enc.setRenderPipelineState(pipe(format, samples, 2, 0))
        enc.setDepthStencilState(Gfx.shared.dssOff)
        enc.setVertexBuffer(b, offset: o, index: 0)
        var u = U2D(viewport: F2(W, H), pad: F2(0, 0))
        enc.setVertexBytes(&u, length: MemoryLayout<U2D>.stride, index: 1)
        enc.setFragmentTexture(dummy, index: 0)
        enc.setFragmentTexture(from, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    /// replay a draw list into an open encoder whose target is w x h device px
    func drawList(_ list: DrawList, _ enc: MTLRenderCommandEncoder, format: MTLPixelFormat, samples: Int, w: Int, h: Int) {
        let g = Gfx.shared!
        let chunks = g.arena.chunks
        var u = U2D(viewport: F2(Float(w), Float(h)), pad: F2(0, 0))
        var curPipe: MTLRenderPipelineState? = nil
        var curStencil: UInt8 = 255
        var curChunk: Int32 = -1
        var curTex: MTLTexture? = nil, curAtlas: MTLTexture? = nil
        var sc = (Int32(-1), Int32(-1), Int32(-1), Int32(-1))
        var bound = false
        for c in list.cmds {
            if c.custom >= 0 {
                list.customs[Int(c.custom)](enc)
                curPipe = nil; curStencil = 255; curChunk = -1; curTex = nil; curAtlas = nil; sc = (-1, -1, -1, -1); bound = false
                continue
            }
            if c.count <= 0 { continue }
            if !bound { enc.setVertexBytes(&u, length: MemoryLayout<U2D>.stride, index: 1); enc.setStencilReferenceValue(0); bound = true }
            let p = pipe(format, samples, c.blend, c.stencil)
            if p !== curPipe { enc.setRenderPipelineState(p); curPipe = p }
            if c.stencil != curStencil {
                enc.setDepthStencilState(c.stencil == 1 ? g.dssStencilWrite : c.stencil == 2 ? g.dssCover : g.dssOff)
                curStencil = c.stencil
            }
            if c.chunk != curChunk { enc.setVertexBuffer(chunks[Int(c.chunk)], offset: 0, index: 0); curChunk = c.chunk }
            let at = c.atlas ?? GlyphAtlas.shared.texture
            if at !== curAtlas { enc.setFragmentTexture(at, index: 0); curAtlas = at }
            let tx = c.tex ?? dummy
            if tx !== curTex { enc.setFragmentTexture(tx, index: 1); curTex = tx }
            let x0 = max(0, min(Int32(w), c.sx)), y0 = max(0, min(Int32(h), c.sy))
            let x1 = max(x0, min(Int32(w), c.sx + c.sw)), y1 = max(y0, min(Int32(h), c.sy + c.sh))
            if x1 <= x0 || y1 <= y0 { continue }
            if (x0, y0, x1, y1) != sc {
                enc.setScissorRect(MTLScissorRect(x: Int(x0), y: Int(y0), width: Int(x1 - x0), height: Int(y1 - y0)))
                sc = (x0, y0, x1, y1)
            }
            enc.drawPrimitives(type: .triangle, vertexStart: Int(c.first), vertexCount: Int(c.count))
        }
    }
}

// =====================================================================
// Ctx — the recording context
// =====================================================================
final class Ctx {
    weak var canvas: Canvas?

    struct State {
        var m = Affine()
        var fill: Paint = .color(.black)
        var stroke: Paint = .color(.black)
        var alpha: Double = 1
        var lineWidth: Double = 1
        var cap: LineCap = .butt
        var join: LineJoin = .miter
        var miterLimit: Double = 10
        var font = FontSpec(10, 400)
        var align: TextAlign = .start
        var baseline: TextBaseline = .alphabetic
        var letterSpacing: Double = 0
        var smoothing = true
        var comp: Composite = .sourceOver
        var dash: [Double] = []
        var dashOffset: Double = 0
        var sx: Int32 = 0, sy: Int32 = 0, sw: Int32 = Int32.max / 4, sh: Int32 = Int32.max / 4
    }
    private(set) var st = State()
    private var stack: [State] = []

    // ---------------------------------------------------- style properties (web names)
    var fillStyle: Color {
        get { if case .color(let c) = st.fill { return c }; return .black }
        set { st.fill = .color(newValue) }
    }
    var strokeStyle: Color {
        get { if case .color(let c) = st.stroke { return c }; return .black }
        set { st.stroke = .color(newValue) }
    }
    /// assign a gradient / pattern as fill or stroke paint (ctx.fillStyle = grad)
    var fillGradient: Gradient? { get { if case .linear(let g) = st.fill { return g }; return nil } set { if let g = newValue { st.fill = .linear(g) } } }
    var strokeGradient: Gradient? { get { if case .linear(let g) = st.stroke { return g }; return nil } set { if let g = newValue { st.stroke = .linear(g) } } }
    var fillPattern: Pattern? { get { if case .pattern(let p) = st.fill { return p }; return nil } set { if let p = newValue { st.fill = .pattern(p) } } }
    var fillPaint: Paint { get { st.fill } set { st.fill = newValue } }
    var strokePaint: Paint { get { st.stroke } set { st.stroke = newValue } }
    var globalAlpha: Double { get { st.alpha } set { st.alpha = newValue.isFinite ? clamp(newValue) : st.alpha } }
    var lineWidth: Double { get { st.lineWidth } set { if newValue > 0 && newValue.isFinite { st.lineWidth = newValue } } }
    var lineCap: LineCap { get { st.cap } set { st.cap = newValue } }
    var lineJoin: LineJoin { get { st.join } set { st.join = newValue } }
    var miterLimit: Double { get { st.miterLimit } set { st.miterLimit = newValue } }
    var font: FontSpec { get { st.font } set { st.font = newValue } }
    var textAlign: TextAlign { get { st.align } set { st.align = newValue } }
    var textBaseline: TextBaseline { get { st.baseline } set { st.baseline = newValue } }
    /// CSS px (ctx.letterSpacing = '1px' -> 1)
    var letterSpacing: Double { get { st.letterSpacing } set { st.letterSpacing = newValue } }
    var imageSmoothingEnabled: Bool { get { st.smoothing } set { st.smoothing = newValue } }
    var globalCompositeOperation: Composite { get { st.comp } set { st.comp = newValue } }
    var lineDashOffset: Double { get { st.dashOffset } set { st.dashOffset = newValue } }
    func setLineDash(_ d: [Double]) { st.dash = d.count % 2 == 1 ? d + d : d; if st.dash.allSatisfy({ $0 <= 0 }) { st.dash = [] } }
    func getLineDash() -> [Double] { st.dash }

    func resetState() { st = State(); stack.removeAll() }

    // ---------------------------------------------------- state stack / transforms
    func save() { stack.append(st) }
    func restore() { if let s = stack.popLast() { st = s } }
    func translate(_ x: Double, _ y: Double) { st.m = st.m.mul(Affine(a: 1, b: 0, c: 0, d: 1, e: x, f: y)) }
    func scale(_ x: Double, _ y: Double) { st.m = st.m.mul(Affine(a: x, b: 0, c: 0, d: y, e: 0, f: 0)) }
    func rotate(_ r: Double) { let c = cos(r), s = sin(r); st.m = st.m.mul(Affine(a: c, b: s, c: -s, d: c, e: 0, f: 0)) }
    func transform(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ e: Double, _ f: Double) { st.m = st.m.mul(Affine(a: a, b: b, c: c, d: d, e: e, f: f)) }
    func setTransform(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ e: Double, _ f: Double) { st.m = Affine(a: a, b: b, c: c, d: d, e: e, f: f) }
    func setTransform(_ m: Affine) { st.m = m }
    func resetTransform() { st.m = Affine() }
    func getTransform() -> Affine { st.m }

    /// set the clip to the device-px rect (main-pass helpers; panels use clip())
    func setScissor(x: Int, y: Int, w: Int, h: Int) { st.sx = Int32(x); st.sy = Int32(y); st.sw = Int32(max(0, w)); st.sh = Int32(max(0, h)) }
    private func intersectScissor(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) {
        let nx0 = max(Int32(st.sx), Int32((x0).rounded(.down))), ny0 = max(Int32(st.sy), Int32((y0).rounded(.down)))
        let cx1 = Int64(st.sx) + Int64(st.sw), cy1 = Int64(st.sy) + Int64(st.sh)
        let nx1 = Int32(min(cx1, Int64((x1).rounded(.up)))), ny1 = Int32(min(cy1, Int64((y1).rounded(.up))))
        st.sx = nx0; st.sy = ny0; st.sw = max(0, nx1 - nx0); st.sh = max(0, ny1 - ny0)
    }

    // ---------------------------------------------------- recording core
    private var list: DrawList { canvas!.list }
    @inline(__always) private var blendCode: UInt8 { st.comp == .lighter ? 1 : st.comp == .copy ? 2 : 0 }

    /// reserve n vertices in a command matching the current state (+ texture / stencil mode)
    @inline(__always) private func reserve(_ n: Int, tex: MTLTexture? = nil, stencil: UInt8 = 0, blend: UInt8? = nil) -> UnsafeMutablePointer<V2D> {
        guard let cv = canvas else { fatalError("Ctx without canvas") }
        cv.noteRecording()
        let L = cv.list
        let b = blend ?? blendCode
        let atlas = GlyphAtlas.shared.texture
        let (chunk, first, ptr) = Gfx.shared.arena.vertices(n)
        if var last = L.cmds.last, last.custom < 0, last.blend == b, last.stencil == stencil, last.tex === tex, last.atlas === atlas,
           last.sx == st.sx, last.sy == st.sy, last.sw == st.sw, last.sh == st.sh, stencil == 0,
           last.chunk == Int32(chunk), Int(last.first + last.count) == first {
            last.count += Int32(n)
            L.cmds[L.cmds.count - 1] = last
        } else {
            L.cmds.append(DrawCmd(chunk: Int32(chunk), first: Int32(first), count: Int32(n), blend: b, stencil: stencil, tex: tex, atlas: atlas,
                                  sx: st.sx, sy: st.sy, sw: st.sw, sh: st.sh, custom: -1))
        }
        return ptr
    }

    /// run arbitrary encoder work at this point of the draw order (main pass: stage composite, etc.)
    func custom(_ fn: @escaping (MTLRenderCommandEncoder) -> Void) {
        guard let cv = canvas else { return }
        cv.noteRecording()
        cv.list.customs.append(fn)
        cv.list.cmds.append(DrawCmd(custom: Int32(cv.list.customs.count - 1)))
        Gfx.shared.arena.resetVertexRun()
    }

    @inline(__always) private func paintColor(_ p: Paint) -> Color {
        switch p {
        case .color(let c): return c
        case .linear(let g): return g.stops.first?.1 ?? .clear
        case .pattern: return .white
        }
    }

    // gradient evaluation in device space (gradient line mapped through the CTM at use time)
    private struct GradDev { var g: Gradient; var p0: F2; var d: F2; var inv: Float }
    @inline(__always) private func gradDev(_ g: Gradient) -> GradDev {
        let p0 = st.m.apply(g.x0, g.y0), p1 = st.m.apply(g.x1, g.y1)
        let d = p1 - p0
        let l2 = simd_length_squared(d)
        return GradDev(g: g, p0: p0, d: d, inv: l2 > 1e-12 ? 1 / l2 : 0)
    }
    @inline(__always) private func gradT(_ gd: GradDev, _ p: F2) -> Double { Double(simd_dot(p - gd.p0, gd.d) * gd.inv) }

    @inline(__always) private func vtx(_ p: F2, _ col: UInt32, kind: UInt32 = 0, uv: F2 = F2(0, 0), q: F2 = F2(0, 0)) -> V2D {
        V2D(pos: p, uv: uv, p: q, color: col, kind: kind)
    }

    /// emit a convex quad a-b-c-d (in order around) with one colour
    @inline(__always) private func quad(_ a: F2, _ b: F2, _ c: F2, _ d: F2, _ col: UInt32, kind: UInt32 = 0, ua: F2 = .zero, ub: F2 = .zero, uc: F2 = .zero, ud: F2 = .zero, q: F2 = .zero, tex: MTLTexture? = nil, blend: UInt8? = nil) {
        let v = reserve(6, tex: tex, blend: blend)
        v[0] = vtx(a, col, kind: kind, uv: ua, q: q); v[1] = vtx(b, col, kind: kind, uv: ub, q: q); v[2] = vtx(d, col, kind: kind, uv: ud, q: q)
        v[3] = vtx(b, col, kind: kind, uv: ub, q: q); v[4] = vtx(c, col, kind: kind, uv: uc, q: q); v[5] = vtx(d, col, kind: kind, uv: ud, q: q)
    }

    // ---------------------------------------------------- rects
    func fillRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        if !(w != 0 && h != 0) || !x.isFinite || !y.isFinite || !w.isFinite || !h.isFinite { return }
        fillRectPaint(x, y, w, h, st.fill)
    }
    private func fillRectPaint(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ paint: Paint) {
        let m = st.m
        let a = m.apply(x, y), b = m.apply(x + w, y), c = m.apply(x + w, y + h), d = m.apply(x, y + h)
        let ga = Float(st.alpha)
        switch paint {
        case .color(let col):
            if col.a * ga <= 0 { return }
            quad(a, b, c, d, col.packedPremul(ga))
        case .linear(let g):
            let gd = gradDev(g)
            // split the rect at every stop along the gradient when the gradient runs along one of its axes
            let ux = b - a, uy = d - a
            let lx = simd_length(ux), ly = simd_length(uy)
            let dn = simd_length(gd.d) > 0 ? simd_normalize(gd.d) : F2(1, 0)
            let alongX = lx > 0 && abs(simd_dot(dn, ux / lx)) > 0.999
            let alongY = ly > 0 && abs(simd_dot(dn, uy / ly)) > 0.999
            if (alongX || alongY) && g.stops.count >= 1 {
                // parameter of each rect edge along the split axis
                let e0 = alongX ? a : a, e1 = alongX ? b : d
                let t0 = gradT(gd, e0), t1 = gradT(gd, e1)
                var cuts: [Double] = [0, 1]
                if t1 != t0 { for (o, _) in g.stops { let k = (o - t0) / (t1 - t0); if k > 0 && k < 1 { cuts.append(k) } } }
                cuts.sort()
                for i in 0..<(cuts.count - 1) {
                    let k0 = Float(cuts[i]), k1 = Float(cuts[i + 1])
                    if k1 <= k0 { continue }
                    let s0: F2, s1: F2, s2: F2, s3: F2
                    if alongX { s0 = a + ux * k0; s1 = a + ux * k1; s2 = d + ux * k1; s3 = d + ux * k0 }
                    else { s0 = a + uy * k0; s1 = b + uy * k0; s2 = b + uy * k1; s3 = a + uy * k1 }
                    let c0 = g.color(at: t0 + (t1 - t0) * Double(k0)).packedPremul(ga)
                    let c1 = g.color(at: t0 + (t1 - t0) * Double(k1)).packedPremul(ga)
                    let v = reserve(6)
                    if alongX {
                        v[0] = vtx(s0, c0); v[1] = vtx(s1, c1); v[2] = vtx(s3, c0); v[3] = vtx(s1, c1); v[4] = vtx(s2, c1); v[5] = vtx(s3, c0)
                    } else {
                        v[0] = vtx(s0, c0); v[1] = vtx(s1, c0); v[2] = vtx(s3, c1); v[3] = vtx(s1, c0); v[4] = vtx(s2, c1); v[5] = vtx(s3, c1)
                    }
                }
            } else {
                let ca = g.color(at: gradT(gd, a)).packedPremul(ga), cb = g.color(at: gradT(gd, b)).packedPremul(ga)
                let cc = g.color(at: gradT(gd, c)).packedPremul(ga), cd = g.color(at: gradT(gd, d)).packedPremul(ga)
                let v = reserve(6)
                v[0] = vtx(a, ca); v[1] = vtx(b, cb); v[2] = vtx(d, cd); v[3] = vtx(b, cb); v[4] = vtx(c, cc); v[5] = vtx(d, cd)
            }
        case .pattern(let p):
            p.source.willDraw(into: list)
            guard let tex = p.source.gpuTexture else { return }
            let um = p.uvMap(m)
            let uvf: (F2) -> F2 = { q in let u = um.inv.apply(Double(q.x), Double(q.y)); return F2(u.x / um.w, u.y / um.h) }
            quad(a, b, c, d, Color(1, 1, 1, 1).packedPremul(ga), kind: 6, ua: uvf(a), ub: uvf(b), uc: uvf(c), ud: uvf(d), tex: tex)
        }
    }

    private let rectPath = Path2D()
    func strokeRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        rectPath.reset(); rectPath.rect(x, y, w, h)
        stroke(rectPath)
    }

    func clearRect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        guard let cv = canvas else { return }
        let m = st.m
        let a = m.apply(x, y), c = m.apply(x + w, y + h)
        let x0 = min(a.x, c.x), y0 = min(a.y, c.y), x1 = max(a.x, c.x), y1 = max(a.y, c.y)
        if m.axisAligned && x0 <= 0.5 && y0 <= 0.5 && x1 >= Float(cv.pixelWidth) - 0.5 && y1 >= Float(cv.pixelHeight) - 0.5 && !cv.isMain {
            // full clear: everything recorded so far this frame is erased anyway
            cv.list.reset()
            cv.clearedThisFrame = true
            cv.noteRecording()
            return
        }
        quad(m.apply(x, y), m.apply(x + w, y), m.apply(x + w, y + h), m.apply(x, y + h), 0, blend: 2)
    }

    // ---------------------------------------------------- current path (device px, transformed when added)
    private var pts: [F2] = []
    private struct Sub { var start: Int; var count: Int; var closed: Bool; var isRect: Bool; var circle: SIMD3<Float>? }
    private var subs: [Sub] = []
    private var subOpen = false

    func beginPath() { pts.removeAll(keepingCapacity: true); subs.removeAll(keepingCapacity: true); subOpen = false }
    private func ensureSub(_ p: F2) {
        if !subOpen { subs.append(Sub(start: pts.count, count: 0, closed: false, isRect: false, circle: nil)); subOpen = true; pts.append(p); subs[subs.count - 1].count = 1 }
    }
    func moveTo(_ x: Double, _ y: Double) {
        guard x.isFinite && y.isFinite else { return }
        subOpen = false
        ensureSub(st.m.apply(x, y))
    }
    func lineTo(_ x: Double, _ y: Double) {
        guard x.isFinite && y.isFinite else { return }
        let p = st.m.apply(x, y)
        if !subOpen { ensureSub(p); return }
        pts.append(p); subs[subs.count - 1].count += 1
        subs[subs.count - 1].isRect = false; subs[subs.count - 1].circle = nil
    }
    func closePath() {
        guard subOpen, var s = subs.last else { return }
        s.closed = true
        subs[subs.count - 1] = s
        let first = pts[s.start]
        subOpen = false
        // a new subpath starts at the closed one's first point
        subs.append(Sub(start: pts.count, count: 1, closed: false, isRect: false, circle: nil)); pts.append(first); subOpen = true
    }
    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        guard x.isFinite && y.isFinite && w.isFinite && h.isFinite else { return }
        let m = st.m
        subs.append(Sub(start: pts.count, count: 4, closed: true, isRect: m.axisAligned, circle: nil))
        pts.append(m.apply(x, y)); pts.append(m.apply(x + w, y)); pts.append(m.apply(x + w, y + h)); pts.append(m.apply(x, y + h))
        // canvas: rect() leaves a new subpath at (x, y)
        subs.append(Sub(start: pts.count, count: 1, closed: false, isRect: false, circle: nil)); pts.append(m.apply(x, y)); subOpen = true
    }
    func arc(_ x: Double, _ y: Double, _ r: Double, _ a0: Double, _ a1: Double, _ ccw: Bool = false) {
        guard x.isFinite && y.isFinite && r.isFinite && a0.isFinite && a1.isFinite, r >= 0 else { return }
        var sweep: Double
        if !ccw { sweep = a1 - a0 >= TAU ? TAU : (a1 - a0).truncatingRemainder(dividingBy: TAU); if sweep < 0 { sweep += TAU } }
        else { sweep = a0 - a1 >= TAU ? -TAU : -((a0 - a1).truncatingRemainder(dividingBy: TAU)); if sweep > 0 { sweep -= TAU } }
        let m = st.m
        let k = m.scale
        let rd = r * k
        let full = abs(sweep) >= TAU - 1e-9
        let fresh = !subOpen || (subs.last!.count == 1)
        let tol = 0.12
        let segA = rd > tol ? 2 * acos(max(-1, 1 - tol / rd)) : TAU / 4
        let n = max(full ? 8 : 1, min(512, Int((abs(sweep) / max(segA, 1e-3)).rounded(.up))))
        let startP = m.apply(x + r * cos(a0), y + r * sin(a0))
        if !subOpen { ensureSub(startP) }
        else if fresh {
            pts[pts.count - 1] = startP   // a lone moveTo point: the arc starts the subpath
        } else {
            pts.append(startP); subs[subs.count - 1].count += 1
        }
        for i in 1...n {
            let t = a0 + sweep * Double(i) / Double(n)
            pts.append(m.apply(x + r * cos(t), y + r * sin(t)))
        }
        subs[subs.count - 1].count += n
        if full && fresh && abs(m.a - m.d) < 1e-6 && abs(m.b + m.c) < 1e-6 {
            let c = m.apply(x, y)
            subs[subs.count - 1].circle = SIMD3(c.x, c.y, Float(rd))
            subs[subs.count - 1].isRect = false
        } else {
            subs[subs.count - 1].circle = nil; subs[subs.count - 1].isRect = false
        }
    }
    /// flattening of the (rarely used) curve commands
    func quadraticCurveTo(_ cx: Double, _ cy: Double, _ x: Double, _ y: Double) {
        guard let s = subs.last, subOpen, s.count > 0 else { moveTo(cx, cy); lineTo(x, y); return }
        let inv = st.m.inverted()
        let lp = pts[pts.count - 1]
        let (x0, y0) = inv.applyD(Double(lp.x), Double(lp.y))
        for i in 1...12 { let t = Double(i) / 12, u = 1 - t; lineTo(u * u * x0 + 2 * u * t * cx + t * t * x, u * u * y0 + 2 * u * t * cy + t * t * y) }
    }
    func bezierCurveTo(_ c1x: Double, _ c1y: Double, _ c2x: Double, _ c2y: Double, _ x: Double, _ y: Double) {
        guard let s = subs.last, subOpen, s.count > 0 else { moveTo(c1x, c1y); lineTo(x, y); return }
        let inv = st.m.inverted()
        let lp = pts[pts.count - 1]
        let (x0, y0) = inv.applyD(Double(lp.x), Double(lp.y))
        for i in 1...16 {
            let t = Double(i) / 16, u = 1 - t
            lineTo(u * u * u * x0 + 3 * u * u * t * c1x + 3 * u * t * t * c2x + t * t * t * x, u * u * u * y0 + 3 * u * u * t * c1y + 3 * u * t * t * c2y + t * t * t * y)
        }
    }

    // ---------------------------------------------------- fill
    func fill() { fillCurrent(st.fill) }
    func fill(_ p: Path2D) { withPath(p) { fillCurrent(st.fill) } }
    func stroke() { strokeCurrent(st.stroke) }
    func stroke(_ p: Path2D) { withPath(p) { strokeCurrent(st.stroke) } }
    /// clip to the bounds of the current path (exact for rectangles, the bounding box otherwise)
    func clip() {
        var x0 = Float.infinity, y0 = Float.infinity, x1 = -Float.infinity, y1 = -Float.infinity
        for s in subs where s.count > 1 || s.circle != nil {
            if let c = s.circle { x0 = min(x0, c.x - c.z); y0 = min(y0, c.y - c.z); x1 = max(x1, c.x + c.z); y1 = max(y1, c.y + c.z); continue }
            for i in s.start..<(s.start + s.count) { let p = pts[i]; x0 = min(x0, p.x); y0 = min(y0, p.y); x1 = max(x1, p.x); y1 = max(y1, p.y) }
        }
        if x0 > x1 { st.sw = 0; st.sh = 0; return }
        intersectScissor(x0, y0, x1, y1)
    }
    func clip(_ p: Path2D) { withPath(p) { clip() } }

    /// temporarily replace the current path with a Path2D (transformed by the current CTM)
    private func withPath(_ p: Path2D, _ body: () -> Void) {
        let savedPts = pts, savedSubs = subs, savedOpen = subOpen
        beginPath()
        p.replay(into: self)
        body()
        pts = savedPts; subs = savedSubs; subOpen = savedOpen
    }

    private var tri: [F2] = []
    private func fillCurrent(_ paint: Paint) {
        let ga = Float(st.alpha)
        if case .color(let c) = paint, c.a * ga <= 0 { return }
        var nonConvex: [Int] = []
        for (si, s) in subs.enumerated() {
            if let c = s.circle { fillDisc(c, paint); continue }
            if s.count < 3 { continue }
            if s.isRect {
                let p0 = pts[s.start], p2 = pts[s.start + 2]
                let m = st.m
                let inv = m.inverted()
                let (ux0, uy0) = inv.applyD(Double(p0.x), Double(p0.y)), (ux1, uy1) = inv.applyD(Double(p2.x), Double(p2.y))
                fillRectPaint(ux0, uy0, ux1 - ux0, uy1 - uy0, paint)
                continue
            }
            if isConvex(s.start, s.count) { fan(s.start, s.count, paint) } else { nonConvex.append(si) }
        }
        if !nonConvex.isEmpty { stencilFill(nonConvex, paint) }
    }

    private func isConvex(_ start: Int, _ n: Int) -> Bool {
        if n <= 3 { return true }
        var sign: Float = 0
        var turn: Float = 0
        var prevD = pts[start] - pts[start + n - 1]
        for i in 0..<n {
            let p = pts[start + i], q = pts[start + (i + 1) % n]
            let d = q - p
            if simd_length_squared(d) < 1e-10 { continue }
            let cr = prevD.x * d.y - prevD.y * d.x
            if abs(cr) > 1e-6 * (simd_length(prevD) * simd_length(d) + 1e-12) {
                if sign == 0 { sign = cr > 0 ? 1 : -1 } else if (cr > 0 ? 1 : -1) != sign { return false }
            }
            turn += atan2(cr, simd_dot(prevD, d))
            prevD = d
        }
        return abs(turn) < Float.pi * 2 + 0.01
    }

    @inline(__always) private func colorAt(_ paint: Paint, _ gd: GradDev?, _ p: F2, _ ga: Float) -> UInt32 {
        if let gd = gd { return gd.g.color(at: gradT(gd, p)).packedPremul(ga) }
        return paintColor(paint).packedPremul(ga)
    }

    private func fan(_ start: Int, _ n: Int, _ paint: Paint) {
        let ga = Float(st.alpha)
        if case .pattern(let pt) = paint { patternFan(start, n, pt); return }
        var gd: GradDev? = nil
        if case .linear(let g) = paint { gd = gradDev(g) }
        let flat = gd == nil ? paintColor(paint).packedPremul(ga) : 0
        let v = reserve((n - 2) * 3)
        let p0 = pts[start]
        let c0 = gd == nil ? flat : colorAt(paint, gd, p0, ga)
        var k = 0
        for i in 1..<(n - 1) {
            let a = pts[start + i], b = pts[start + i + 1]
            v[k] = vtx(p0, c0); v[k + 1] = vtx(a, gd == nil ? flat : colorAt(paint, gd, a, ga)); v[k + 2] = vtx(b, gd == nil ? flat : colorAt(paint, gd, b, ga))
            k += 3
        }
    }
    private func patternFan(_ start: Int, _ n: Int, _ pt: Pattern) {
        pt.source.willDraw(into: list)
        guard let tex = pt.source.gpuTexture else { return }
        let um = pt.uvMap(st.m)
        @inline(__always) func uv(_ q: F2) -> F2 { let u = um.inv.apply(Double(q.x), Double(q.y)); return F2(u.x / um.w, u.y / um.h) }
        let col = Color.white.packedPremul(Float(st.alpha))
        let v = reserve((n - 2) * 3, tex: tex)
        let p0 = pts[start]
        let uv0 = uv(p0)
        var j = 0
        for i in 1..<(n - 1) {
            let qa = pts[start + i], qb = pts[start + i + 1]
            v[j] = vtx(p0, col, kind: 6, uv: uv0); v[j + 1] = vtx(qa, col, kind: 6, uv: uv(qa)); v[j + 2] = vtx(qb, col, kind: 6, uv: uv(qb)); j += 3
        }
    }

    private func stencilFill(_ list: [Int], _ paint: Paint) {
        // 1) winding into the stencil (fans; front faces +1, back faces -1)
        var total = 0
        var x0 = Float.infinity, y0 = Float.infinity, x1 = -Float.infinity, y1 = -Float.infinity
        for si in list { total += (subs[si].count - 2) * 3 }
        if total <= 0 { return }
        let v = reserve(total, stencil: 1)
        var k = 0
        for si in list {
            let s = subs[si]
            let p0 = pts[s.start]
            for i in 1..<(s.count - 1) {
                let a = pts[s.start + i], b = pts[s.start + i + 1]
                v[k] = vtx(p0, 0); v[k + 1] = vtx(a, 0); v[k + 2] = vtx(b, 0); k += 3
            }
            for i in 0..<s.count { let p = pts[s.start + i]; x0 = min(x0, p.x); y0 = min(y0, p.y); x1 = max(x1, p.x); y1 = max(y1, p.y) }
        }
        // 2) cover the bounds where stencil != 0 (and reset it)
        x0 -= 1; y0 -= 1; x1 += 1; y1 += 1
        let ga = Float(st.alpha)
        switch paint {
        case .color(let c):
            let col = c.packedPremul(ga)
            let w = reserve(6, stencil: 2)
            let a = F2(x0, y0), b = F2(x1, y0), cc = F2(x1, y1), d = F2(x0, y1)
            w[0] = vtx(a, col); w[1] = vtx(b, col); w[2] = vtx(d, col); w[3] = vtx(b, col); w[4] = vtx(cc, col); w[5] = vtx(d, col)
        case .linear(let g):
            // cover in bands at every stop so multi-stop gradients stay exact along the gradient axis
            let gd = gradDev(g)
            let bands = 24
            let horizontal = abs(gd.d.x) >= abs(gd.d.y)
            let w = reserve(6 * bands, stencil: 2)
            for i in 0..<bands {
                let k0 = Float(i) / Float(bands), k1 = Float(i + 1) / Float(bands)
                let a: F2, b: F2, cc: F2, d: F2
                if horizontal { a = F2(x0 + (x1 - x0) * k0, y0); b = F2(x0 + (x1 - x0) * k1, y0); cc = F2(x0 + (x1 - x0) * k1, y1); d = F2(x0 + (x1 - x0) * k0, y1) }
                else { a = F2(x0, y0 + (y1 - y0) * k0); b = F2(x1, y0 + (y1 - y0) * k0); cc = F2(x1, y0 + (y1 - y0) * k1); d = F2(x0, y0 + (y1 - y0) * k1) }
                let ca = colorAt(paint, gd, a, ga), cb = colorAt(paint, gd, b, ga), ccc = colorAt(paint, gd, cc, ga), cd = colorAt(paint, gd, d, ga)
                let o = i * 6
                w[o] = vtx(a, ca); w[o + 1] = vtx(b, cb); w[o + 2] = vtx(d, cd); w[o + 3] = vtx(b, cb); w[o + 4] = vtx(cc, ccc); w[o + 5] = vtx(d, cd)
            }
        case .pattern(let pt):
            pt.source.willDraw(into: self.list)
            guard let tex = pt.source.gpuTexture else { return }
            let um = pt.uvMap(st.m)
            let col = Color.white.packedPremul(ga)
            let w = reserve(6, tex: tex, stencil: 2)
            let a = F2(x0, y0), b = F2(x1, y0), cc = F2(x1, y1), d = F2(x0, y1)
            let uv: (F2) -> F2 = { q in let u = um.inv.apply(Double(q.x), Double(q.y)); return F2(u.x / um.w, u.y / um.h) }
            w[0] = vtx(a, col, kind: 6, uv: uv(a)); w[1] = vtx(b, col, kind: 6, uv: uv(b)); w[2] = vtx(d, col, kind: 6, uv: uv(d))
            w[3] = vtx(b, col, kind: 6, uv: uv(b)); w[4] = vtx(cc, col, kind: 6, uv: uv(cc)); w[5] = vtx(d, col, kind: 6, uv: uv(d))
        }
    }

    private func fillDisc(_ c: SIMD3<Float>, _ paint: Paint) {
        let ga = Float(st.alpha)
        let col: UInt32
        if case .linear(let g) = paint { col = g.color(at: gradT(gradDev(g), F2(c.x, c.y))).packedPremul(ga) } else { col = paintColor(paint).packedPremul(ga) }
        let R = c.z + 1
        let a = F2(c.x - R, c.y - R), b = F2(c.x + R, c.y - R), cc = F2(c.x + R, c.y + R), d = F2(c.x - R, c.y + R)
        quad(a, b, cc, d, col, kind: 4, ua: F2(-R, -R), ub: F2(R, -R), uc: F2(R, R), ud: F2(-R, R), q: F2(c.z, 0))
    }

    // ---------------------------------------------------- stroke
    private var dashPts: [F2] = []
    private func strokeCurrent(_ paint: Paint) {
        let ga = Float(st.alpha)
        if case .color(let c) = paint, c.a * ga <= 0 { return }
        let k = st.m.scale
        let lw = st.lineWidth * k
        if lw <= 0 { return }
        let hw: Float = lw < 1 ? 0.5 : Float(lw / 2)
        let cov: Float = lw < 1 ? Float(lw) : 1
        for s in subs {
            if let c = s.circle, st.dash.isEmpty {
                strokeRing(c, hw, cov, paint)
                continue
            }
            if s.count < 2 { continue }
            if st.dash.isEmpty {
                strokePoly(s.start, s.count, s.closed, hw, cov, paint)
            } else {
                dashSub(s, hw, cov, paint, Float(k))
            }
        }
    }

    private func strokeRing(_ c: SIMD3<Float>, _ hw: Float, _ cov: Float, _ paint: Paint) {
        let col = paintColor(paint).packedPremul(Float(st.alpha) * cov)
        let R = c.z + hw + 1
        let a = F2(c.x - R, c.y - R), b = F2(c.x + R, c.y - R), cc = F2(c.x + R, c.y + R), d = F2(c.x - R, c.y + R)
        quad(a, b, cc, d, col, kind: 5, ua: F2(-R, -R), ub: F2(R, -R), uc: F2(R, R), ud: F2(-R, R), q: F2(c.z, hw))
    }

    private func dashSub(_ s: Sub, _ hw: Float, _ cov: Float, _ paint: Paint, _ k: Float) {
        let pattern = st.dash.map { Float($0) * k }
        let total = pattern.reduce(0, +)
        if total <= 0 { strokePoly(s.start, s.count, s.closed, hw, cov, paint); return }
        var idx = 0
        var left = pattern[0]
        var on = true
        // dash offset
        var off = Float(st.dashOffset) * k
        off = off.truncatingRemainder(dividingBy: total); if off < 0 { off += total }
        while off > 0 { if off >= left { off -= left; idx = (idx + 1) % pattern.count; left = pattern[idx]; on.toggle() } else { left -= off; off = 0 } }
        let n = s.count + (s.closed ? 1 : 0)
        dashPts.removeAll(keepingCapacity: true)
        let savedCount = pts.count
        func flush() {
            if dashPts.count >= 2 {
                let st0 = pts.count
                pts.append(contentsOf: dashPts)
                strokePoly(st0, dashPts.count, false, hw, cov, paint)
                pts.removeLast(pts.count - st0)
            }
            dashPts.removeAll(keepingCapacity: true)
        }
        for i in 0..<(n - 1) {
            var a = pts[s.start + i]
            let b = pts[s.start + (i + 1) % s.count]
            var segLen = simd_length(b - a)
            if segLen < 1e-6 { continue }
            let dir = (b - a) / segLen
            if on && dashPts.isEmpty { dashPts.append(a) }
            while segLen > 0 {
                if left >= segLen {
                    left -= segLen
                    if on { dashPts.append(b) }
                    segLen = 0
                } else {
                    a = a + dir * left
                    segLen -= left
                    if on { dashPts.append(a); flush() } else { dashPts.append(a) }
                    on.toggle()
                    idx = (idx + 1) % pattern.count
                    left = pattern[idx]
                    if !on { dashPts.removeAll(keepingCapacity: true) }
                }
            }
        }
        if on { flush() }
        if pts.count > savedCount { pts.removeLast(pts.count - savedCount) }
    }

    private var offs: [F2] = []
    private var broken: [Bool] = []
    private var cleanIdx: [Int] = []
    /// polyline stroke: miter joins (bevel past the limit), analytic AA across the line
    private func strokePoly(_ start: Int, _ count: Int, _ closedIn: Bool, _ hw: Float, _ cov: Float, _ paint: Paint) {
        // drop repeated points
        cleanIdx.removeAll(keepingCapacity: true)
        for i in 0..<count {
            let p = pts[start + i]
            if let l = cleanIdx.last, simd_length_squared(p - pts[l]) < 1e-8 { continue }
            cleanIdx.append(start + i)
        }
        var closed = closedIn
        if closed && cleanIdx.count > 2 && simd_length_squared(pts[cleanIdx[0]] - pts[cleanIdx[cleanIdx.count - 1]]) < 1e-8 { cleanIdx.removeLast() }
        let n = cleanIdx.count
        if n < 2 {
            // a zero-length subpath: square / round caps still draw a dot
            if n == 1 && st.cap != .butt { let p = pts[cleanIdx[0]]; fillDisc(SIMD3(p.x, p.y, hw), paint) }
            return
        }
        if n == 2 { closed = false }
        let ga = Float(st.alpha)
        var gd: GradDev? = nil
        if case .linear(let g) = paint { gd = gradDev(g) }
        let flat = gd == nil ? paintColor(paint).packedPremul(ga) : 0
        let outer = hw + 1
        let segs = closed ? n : n - 1
        // per-vertex offsets
        if offs.count < n { offs = [F2](repeating: .zero, count: n); broken = [Bool](repeating: false, count: n) }
        @inline(__always) func P(_ i: Int) -> F2 { pts[cleanIdx[(i + n) % n]] }
        @inline(__always) func normal(_ i: Int) -> F2 { let d = simd_normalize(P(i + 1) - P(i)); return F2(-d.y, d.x) }
        let limit = Float(min(st.miterLimit, 4))
        for i in 0..<n {
            if !closed && (i == 0 || i == n - 1) {
                offs[i] = (i == 0 ? normal(0) : normal(n - 2)) * outer
                broken[i] = false
                continue
            }
            let n0 = normal(i - 1), n1 = normal(i)
            let mm = n0 + n1
            let ml = simd_length(mm)
            if ml < 1e-4 { broken[i] = true; offs[i] = n1 * outer; continue }
            let mh = mm / ml
            let cosH = simd_dot(mh, n1)
            if cosH < 1 / limit { broken[i] = true; offs[i] = n1 * outer; continue }
            broken[i] = false
            offs[i] = mh * (outer / cosH)
        }
        var capExt0: F2 = .zero, capExt1: F2 = .zero
        if !closed && st.cap == .square {
            capExt0 = -simd_normalize(P(1) - P(0)) * hw
            capExt1 = simd_normalize(P(n - 1) - P(n - 2)) * hw
        }
        let bevels = broken.prefix(n).reduce(0) { $0 + ($1 ? 1 : 0) }
        let v = reserve(segs * 6 + bevels * 3)
        var k = 0
        let q = F2(cov, 0)
        for i in 0..<segs {
            let j = (i + 1) % n
            var a = P(i), b = P(j)
            if !closed && i == 0 { a += capExt0 }
            if !closed && j == n - 1 { b += capExt1 }
            let nn = normal(i) * outer
            let oa = broken[i] ? nn : offs[i]
            let ob = broken[j] ? nn : offs[j]
            let ca = gd == nil ? flat : colorAt(paint, gd, a, ga), cb = gd == nil ? flat : colorAt(paint, gd, b, ga)
            let la = a + oa, ra = a - oa, lb = b + ob, rb = b - ob
            v[k] = V2D(pos: la, uv: F2(outer, hw), p: q, color: ca, kind: 3)
            v[k + 1] = V2D(pos: ra, uv: F2(-outer, hw), p: q, color: ca, kind: 3)
            v[k + 2] = V2D(pos: lb, uv: F2(outer, hw), p: q, color: cb, kind: 3)
            v[k + 3] = V2D(pos: ra, uv: F2(-outer, hw), p: q, color: ca, kind: 3)
            v[k + 4] = V2D(pos: rb, uv: F2(-outer, hw), p: q, color: cb, kind: 3)
            v[k + 5] = V2D(pos: lb, uv: F2(outer, hw), p: q, color: cb, kind: 3)
            k += 6
        }
        // bevels: fill the notch on the outside of every broken join
        for i in 0..<n where broken[i] {
            let p = P(i)
            let n0 = normal(i - 1) * outer, n1 = normal(i) * outer
            let d0 = P(i) - P(i - 1), d1 = P(i + 1) - P(i)
            let turn = d0.x * d1.y - d0.y * d1.x
            let s: Float = turn > 0 ? -1 : 1
            let c = gd == nil ? flat : colorAt(paint, gd, p, ga)
            v[k] = V2D(pos: p, uv: F2(0, hw), p: q, color: c, kind: 3)
            v[k + 1] = V2D(pos: p + n0 * s, uv: F2(outer, hw), p: q, color: c, kind: 3)
            v[k + 2] = V2D(pos: p + n1 * s, uv: F2(outer, hw), p: q, color: c, kind: 3)
            k += 3
        }
        if !closed && st.cap == .round {
            fillDisc(SIMD3(P(0).x, P(0).y, hw), paint)
            fillDisc(SIMD3(P(n - 1).x, P(n - 1).y, hw), paint)
        }
    }

    // ---------------------------------------------------- text
    /// normalised (OS/2 typo, Chrome's canvas baselines) ascent / descent of JetBrains Mono, as em fractions
    private var emA: Double { let a = GlyphAtlas.shared.emAscent, d = GlyphAtlas.shared.emDescent; return a / (a + d) }
    private var emD: Double { let a = GlyphAtlas.shared.emAscent, d = GlyphAtlas.shared.emDescent; return d / (a + d) }

    func measureText(_ s: String) -> TextMetrics {
        TextMetrics(width: textWidth(s, st.font, st.letterSpacing), actualBoundingBoxAscent: st.font.size * 0.73, actualBoundingBoxDescent: st.font.size * 0.02)
    }
    /// width in CSS px of `s` set in `font` with `spacing` CSS px after every character
    func textWidth(_ s: String, _ font: FontSpec, _ spacing: Double = 0) -> Double {
        var w = 0.0
        let at = GlyphAtlas.shared!
        for u in s.unicodeScalars {
            let v = u.value
            if v >= 0x300 && v < 0x370 { continue }        // combining marks
            w += at.advanceRatio(v) * font.size + spacing
        }
        return w
    }

    func fillText(_ s: String, _ x: Double, _ y: Double, maxWidth: Double? = nil) { drawText(s, x, y, st.fill, maxWidth) }
    func strokeText(_ s: String, _ x: Double, _ y: Double) { drawText(s, x, y, st.stroke, nil) }

    private func drawText(_ s: String, _ x: Double, _ y: Double, _ paint: Paint, _ maxWidth: Double?) {
        if s.isEmpty || !x.isFinite || !y.isFinite { return }
        let ga = Float(st.alpha)
        let color: Color
        switch paint {
        case .color(let c): color = c
        case .linear(let g): color = g.color(at: gradT(gradDev(g), st.m.apply(x, y)))
        case .pattern: color = .white
        }
        if color.a * ga <= 0 { return }
        let col = color.packedPremul(ga)
        let size = st.font.size
        let at = GlyphAtlas.shared!
        let m = st.m
        let k = m.scale
        if k <= 0 { return }
        let px = size * k
        if px < 0.5 { return }
        let inst = at.instance(weight: st.font.weight, px: px)
        let qk = inst.px / size                        // device px per CSS px after size quantisation
        var width = textWidth(s, st.font, st.letterSpacing)
        var sx = 1.0
        if let mw = maxWidth, mw > 0, width > mw { sx = mw / width; width = mw }
        var ox: Double
        switch st.align {
        case .left, .start: ox = 0
        case .center: ox = -width / 2
        case .right, .end: ox = -width
        }
        let oy: Double
        switch st.baseline {
        case .alphabetic: oy = 0
        case .top: oy = emA * size
        case .middle: oy = (emA - emD) / 2 * size
        case .bottom, .ideographic: oy = -emD * size
        case .hanging: oy = GlyphAtlas.shared.emAscent * 0.8 * size
        }
        let spacing = st.letterSpacing
        let aligned = m.axisAligned && abs(m.a - m.d) < 1e-9 && sx == 1
        // count drawable glyphs
        var n = 0
        for u in s.unicodeScalars where u.value != 32 { n += 1 }
        if n == 0 { return }
        let v = reserve(n * 6)
        var j = 0
        var pen = 0.0          // CSS px along the baseline
        if aligned {
            let (bx, by) = m.applyD(x + ox, y + oy)
            let baseY = Float(by.rounded())
            for u in s.unicodeScalars {
                let c = u.value
                let combining = c >= 0x300 && c < 0x370
                let adv = combining ? 0 : at.advanceRatio(c) * size + spacing
                if c != 32 {
                    let gx = bx + (combining ? pen - spacing : pen) * k
                    let fl = gx.rounded(.down)
                    var ph = Int(((gx - fl) * 4).rounded())
                    var ix = Float(fl)
                    if ph == 4 { ph = 0; ix += 1 }
                    let g = at.entry(at.glyph(inst, c, ph))
                    if !g.empty {
                        // centre fallback glyphs in their advance like the browser's per-glyph advances
                        let x0 = ix + g.left, y0 = baseY + g.top, x1 = x0 + g.w, y1 = y0 + g.h
                        v[j] = V2D(pos: F2(x0, y0), uv: F2(g.u0, g.v0), p: .zero, color: col, kind: 1)
                        v[j + 1] = V2D(pos: F2(x1, y0), uv: F2(g.u1, g.v0), p: .zero, color: col, kind: 1)
                        v[j + 2] = V2D(pos: F2(x0, y1), uv: F2(g.u0, g.v1), p: .zero, color: col, kind: 1)
                        v[j + 3] = V2D(pos: F2(x1, y0), uv: F2(g.u1, g.v0), p: .zero, color: col, kind: 1)
                        v[j + 4] = V2D(pos: F2(x1, y1), uv: F2(g.u1, g.v1), p: .zero, color: col, kind: 1)
                        v[j + 5] = V2D(pos: F2(x0, y1), uv: F2(g.u0, g.v1), p: .zero, color: col, kind: 1)
                    } else {
                        for t in 0..<6 { v[j + t] = V2D(pos: .zero, uv: .zero, p: .zero, color: 0, kind: 0) }
                    }
                    j += 6
                }
                pen += adv
            }
            _ = qk
        } else {
            // general transform: glyphs rasterised at the scaled size, quads mapped through the rotation/skew
            let ra = m.a / k, rb = m.b / k, rc = m.c / k, rd = m.d / k
            let (bx, by) = m.applyD(x + ox * sx, y + oy)
            for u in s.unicodeScalars {
                let c = u.value
                let adv = (c >= 0x300 && c < 0x370) ? 0 : (at.advanceRatio(c) * size + spacing) * sx
                if c != 32 {
                    let g = at.entry(at.glyph(inst, c, 0))
                    if !g.empty {
                        let lx0 = pen * k + Double(g.left), ly0 = Double(g.top)
                        let lx1 = lx0 + Double(g.w) * sx, ly1 = ly0 + Double(g.h)
                        @inline(__always) func T(_ lx: Double, _ ly: Double) -> F2 { F2(Float(bx + ra * lx + rc * ly), Float(by + rb * lx + rd * ly)) }
                        let p00 = T(lx0, ly0), p10 = T(lx1, ly0), p11 = T(lx1, ly1), p01 = T(lx0, ly1)
                        let lin = F2(1, 0)
                        v[j] = V2D(pos: p00, uv: F2(g.u0, g.v0), p: lin, color: col, kind: 1)
                        v[j + 1] = V2D(pos: p10, uv: F2(g.u1, g.v0), p: lin, color: col, kind: 1)
                        v[j + 2] = V2D(pos: p01, uv: F2(g.u0, g.v1), p: lin, color: col, kind: 1)
                        v[j + 3] = V2D(pos: p10, uv: F2(g.u1, g.v0), p: lin, color: col, kind: 1)
                        v[j + 4] = V2D(pos: p11, uv: F2(g.u1, g.v1), p: lin, color: col, kind: 1)
                        v[j + 5] = V2D(pos: p01, uv: F2(g.u0, g.v1), p: lin, color: col, kind: 1)
                    } else {
                        for t in 0..<6 { v[j + t] = V2D(pos: .zero, uv: .zero, p: .zero, color: 0, kind: 0) }
                    }
                    j += 6
                }
                pen += adv
            }
        }
    }

    // ---------------------------------------------------- images
    /// drawImage(img, dx, dy): the image at its pixel size in user units
    func drawImage(_ img: ImageSource, _ dx: Double, _ dy: Double) {
        drawImage(img, 0, 0, Double(img.pixelWidth), Double(img.pixelHeight), dx, dy, Double(img.pixelWidth), Double(img.pixelHeight))
    }
    func drawImage(_ img: ImageSource, _ dx: Double, _ dy: Double, _ dw: Double, _ dh: Double) {
        drawImage(img, 0, 0, Double(img.pixelWidth), Double(img.pixelHeight), dx, dy, dw, dh)
    }
    /// sx…sh in source pixels
    func drawImage(_ img: ImageSource, _ sx: Double, _ sy: Double, _ sw: Double, _ sh: Double, _ dx: Double, _ dy: Double, _ dw: Double, _ dh: Double) {
        if dw == 0 || dh == 0 || sw == 0 || sh == 0 { return }
        guard let cv = canvas else { return }
        img.willDraw(into: cv.list)
        guard let tex = img.gpuTexture else { return }
        let m = st.m
        let iw = Float(img.pixelWidth), ih = Float(img.pixelHeight)
        let u0 = Float(sx) / iw, v0 = Float(sy) / ih, u1 = Float(sx + sw) / iw, v1 = Float(sy + sh) / ih
        let a = m.apply(dx, dy), b = m.apply(dx + dw, dy), c = m.apply(dx + dw, dy + dh), d = m.apply(dx, dy + dh)
        let col = Color.white.packedPremul(Float(st.alpha))
        let near: Float = st.smoothing ? 0 : 1
        quad(a, b, c, d, col, kind: 2, ua: F2(u0, v0), ub: F2(u1, v0), uc: F2(u1, v1), ud: F2(u0, v1), q: F2(near, 0), tex: tex)
    }
    /// putImageData: pixels replace the destination 1:1 in device px, ignoring transform and alpha
    func putImageData(_ bm: Bitmap, _ dx: Double, _ dy: Double) {
        guard let cv = canvas else { return }
        bm.willDraw(into: cv.list)
        guard let tex = bm.gpuTexture else { return }
        let x0 = Float(dx), y0 = Float(dy), x1 = x0 + Float(bm.width), y1 = y0 + Float(bm.height)
        quad(F2(x0, y0), F2(x1, y0), F2(x1, y1), F2(x0, y1), Color.white.packedPremul(), kind: 2, ua: F2(0, 0), ub: F2(1, 0), uc: F2(1, 1), ud: F2(0, 1), q: F2(1, 0), tex: tex, blend: 2)
    }

    func createLinearGradient(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> Gradient { Gradient(x0, y0, x1, y1) }
    func createPattern(_ src: ImageSource) -> Pattern { Pattern(src) }

    // ---------------------------------------------------- convenience (not in the web API, used by the shell)
    /// fill a device-px aligned rect (crisp 1px lines in chrome)
    func fillRectDevice(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float, _ c: Color) {
        quad(F2(x0, y0), F2(x1, y0), F2(x1, y1), F2(x0, y1), c.packedPremul(Float(st.alpha)))
    }
}

// =====================================================================
// Path2D — recorded in user space, transformed by the CTM when used
// =====================================================================
final class Path2D {
    private enum Op {
        case move(Double, Double)
        case line(Double, Double)
        case arc(Double, Double, Double, Double, Double, Bool)
        case rect(Double, Double, Double, Double)
        case close
    }
    private var ops: [Op] = []
    init() {}
    func moveTo(_ x: Double, _ y: Double) { ops.append(.move(x, y)) }
    func lineTo(_ x: Double, _ y: Double) { ops.append(.line(x, y)) }
    func arc(_ x: Double, _ y: Double, _ r: Double, _ a0: Double, _ a1: Double, _ ccw: Bool = false) { ops.append(.arc(x, y, r, a0, a1, ccw)) }
    func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { ops.append(.rect(x, y, w, h)) }
    func closePath() { ops.append(.close) }
    func addPath(_ p: Path2D) { ops.append(contentsOf: p.ops) }
    var isEmpty: Bool { ops.isEmpty }
    func reset() { ops.removeAll(keepingCapacity: true) }
    func replay(into c: Ctx) {
        for op in ops {
            switch op {
            case .move(let x, let y): c.moveTo(x, y)
            case .line(let x, let y): c.lineTo(x, y)
            case .arc(let x, let y, let r, let a0, let a1, let ccw): c.arc(x, y, r, a0, a1, ccw)
            case .rect(let x, let y, let w, let h): c.rect(x, y, w, h)
            case .close: c.closePath()
            }
        }
    }
}
