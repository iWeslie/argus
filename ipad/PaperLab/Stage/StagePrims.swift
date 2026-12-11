// =====================================================================
// Stage primitives (PL.gfx.Lines / ThinLines / Points of js/stage/gl.js)
//
//   let L = LineBatch(dynamic: false)
//   L.add(points, color: …, width: …, seed:, param:, t0:, t1:)   // flat [x,y,z, …] or [SIMD3<Double>]
//   L.upload()                                                  // static: one MTLBuffer; dynamic: per-frame arena copy
//   L.draw(enc, stage, pipeline: stage.pipeline(vs: "myline_vs", fs: "myline_fs", blend: .add), uniforms: &myU)
//
// One LineSeg instance per segment, 6 vertices generated in the vertex shader
// (stage_line_vertex in StageCommon.h). Static batches upload once; dynamic
// ones are copied into this frame's arena when drawn, so the GPU never reads
// memory the CPU is rewriting. Module uniforms go to buffer(2) (vertex +
// fragment), extra data buffers to 3+ via `extra`.
// =====================================================================
import Foundation
import Metal
import simd

final class LineBatch {
    private(set) var segs: [LineSeg] = []
    let dynamic: Bool
    private var buffer: MTLBuffer? = nil
    private(set) var count = 0
    var widthScale: Float = 1

    init(dynamic: Bool = false, capacity: Int = 0) { self.dynamic = dynamic; segs.reserveCapacity(capacity) }
    func clear() { segs.removeAll(keepingCapacity: true) }

    /// constant colour / width along the polyline
    func add(_ pts: [SIMD3<Float>], color: SIMD4<Float>, width: Float, seed: Float = 0, param: Float = 0, t0: Float = 0, t1: Float = 1) {
        let n = pts.count
        if n < 2 { return }
        for i in 0..<(n - 1) {
            let ta = t0 + (t1 - t0) * Float(i) / Float(n - 1), tb = t0 + (t1 - t0) * Float(i + 1) / Float(n - 1)
            segs.append(LineSeg(p0: pts[i], t0: ta, p1: pts[i + 1], t1: tb, c0: color, c1: color, w0: width, w1: width, seed: seed, param: param))
        }
    }
    /// colour / width as functions of t (the web build's opt.color(t) / opt.width(t))
    func add(_ pts: [SIMD3<Float>], color: (Float) -> SIMD4<Float>, width: (Float) -> Float, seed: Float = 0, param: Float = 0, t0: Float = 0, t1: Float = 1) {
        let n = pts.count
        if n < 2 { return }
        var ta = t0, ca = color(t0), wa = width(t0)
        for i in 0..<(n - 1) {
            let tb = t0 + (t1 - t0) * Float(i + 1) / Float(n - 1)
            let cb = color(tb), wb = width(tb)
            segs.append(LineSeg(p0: pts[i], t0: ta, p1: pts[i + 1], t1: tb, c0: ca, c1: cb, w0: wa, w1: wb, seed: seed, param: param))
            ta = tb; ca = cb; wa = wb
        }
    }
    /// flat [x, y, z, x, y, z, …] like the web API
    func add(flat p: [Double], color: SIMD4<Float>, width: Float, seed: Float = 0, param: Float = 0, t0: Float = 0, t1: Float = 1) {
        var pts: [SIMD3<Float>] = []
        pts.reserveCapacity(p.count / 3)
        var i = 0
        while i + 2 < p.count { pts.append(SIMD3(Float(p[i]), Float(p[i + 1]), Float(p[i + 2]))); i += 3 }
        add(pts, color: color, width: width, seed: seed, param: param, t0: t0, t1: t1)
    }
    /// append one raw segment
    @inline(__always) func addSeg(_ s: LineSeg) { segs.append(s) }

    func upload() {
        count = segs.count
        if dynamic || count == 0 { return }
        buffer = Gfx.shared.device.makeBuffer(bytes: segs, length: count * MemoryLayout<LineSeg>.stride, options: .storageModeShared)
    }
    /// bind + draw. `uniforms` (module struct) goes to buffer(2) for both stages.
    func draw<U>(_ enc: MTLRenderCommandEncoder, _ stage: Stage, pipeline: MTLRenderPipelineState, uniforms: UnsafePointer<U>? = nil, extra: [(MTLBuffer, Int)] = []) {
        let n = dynamic ? segs.count : count
        if n == 0 { return }
        enc.setRenderPipelineState(pipeline)
        if dynamic {
            let (b, o) = Gfx.shared.arena.push(array: segs)
            enc.setVertexBuffer(b, offset: o, index: 0)
        } else if let b = buffer { enc.setVertexBuffer(b, offset: 0, index: 0) } else { return }
        stage.bindCommon(enc, widthScale: widthScale)
        if let u = uniforms {
            enc.setVertexBytes(u, length: MemoryLayout<U>.stride, index: 2)
            enc.setFragmentBytes(u, length: MemoryLayout<U>.stride, index: 2)
        }
        for (i, e) in extra.enumerated() { enc.setVertexBuffer(e.0, offset: e.1, index: 3 + i); enc.setFragmentBuffer(e.0, offset: e.1, index: 3 + i) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: n)
    }
    func draw(_ enc: MTLRenderCommandEncoder, _ stage: Stage, pipeline: MTLRenderPipelineState) {
        draw(enc, stage, pipeline: pipeline, uniforms: Optional<UnsafePointer<Float>>.none)
    }
}

/// 1 device-px lines (GL_LINES): vertex pairs
final class ThinLineBatch {
    private(set) var verts: [StageVtx] = []
    let dynamic: Bool
    private var buffer: MTLBuffer? = nil
    private(set) var count = 0
    init(dynamic: Bool = false) { self.dynamic = dynamic }
    func clear() { verts.removeAll(keepingCapacity: true) }
    func add(_ pts: [SIMD3<Float>], color: (Float) -> SIMD4<Float>, seed: Float = 0, param: Float = 0, t0: Float = 0, t1: Float = 1) {
        let n = pts.count
        if n < 2 { return }
        for i in 0..<(n - 1) {
            for k in 0..<2 {
                let j = i + k
                let t = t0 + (t1 - t0) * Float(j) / Float(n - 1)
                verts.append(StageVtx(pos: pts[j], pad0: 0, color: color(t), data: SIMD4(t, 1, seed, param)))
            }
        }
    }
    func add(_ pts: [SIMD3<Float>], color: SIMD4<Float>, seed: Float = 0, param: Float = 0, t0: Float = 0, t1: Float = 1) {
        add(pts, color: { _ in color }, seed: seed, param: param, t0: t0, t1: t1)
    }
    @inline(__always) func addVertex(_ v: StageVtx) { verts.append(v) }
    func upload() {
        count = verts.count
        if dynamic || count == 0 { return }
        buffer = Gfx.shared.device.makeBuffer(bytes: verts, length: count * MemoryLayout<StageVtx>.stride, options: .storageModeShared)
    }
    func draw<U>(_ enc: MTLRenderCommandEncoder, _ stage: Stage, pipeline: MTLRenderPipelineState, uniforms: UnsafePointer<U>? = nil, extra: [(MTLBuffer, Int)] = []) {
        let n = dynamic ? verts.count : count
        if n < 2 { return }
        enc.setRenderPipelineState(pipeline)
        if dynamic { let (b, o) = Gfx.shared.arena.push(array: verts); enc.setVertexBuffer(b, offset: o, index: 0) }
        else if let b = buffer { enc.setVertexBuffer(b, offset: 0, index: 0) } else { return }
        stage.bindCommon(enc)
        if let u = uniforms { enc.setVertexBytes(u, length: MemoryLayout<U>.stride, index: 2); enc.setFragmentBytes(u, length: MemoryLayout<U>.stride, index: 2) }
        for (i, e) in extra.enumerated() { enc.setVertexBuffer(e.0, offset: e.1, index: 3 + i); enc.setFragmentBuffer(e.0, offset: e.1, index: 3 + i) }
        enc.drawPrimitives(type: .line, vertexStart: 0, vertexCount: n - n % 2)
    }
}

/// point sprites as instanced quads: data = (size CSS px, shape, seed, param);
/// shape 0 disc · 1 ring · 2 square · 3 square outline · 4 soft glow
final class PointBatch {
    private(set) var pts: [StageVtx] = []
    let dynamic: Bool
    private var buffer: MTLBuffer? = nil
    private(set) var count = 0
    init(dynamic: Bool = false) { self.dynamic = dynamic }
    func clear() { pts.removeAll(keepingCapacity: true) }
    @inline(__always) func add(_ x: Float, _ y: Float, _ z: Float, color: SIMD4<Float>, size: Float = 4, shape: Float = 0, seed: Float = 0, param: Float = 0) {
        pts.append(StageVtx(pos: SIMD3(x, y, z), pad0: 0, color: color, data: SIMD4(size, shape, seed, param)))
    }
    func upload() {
        count = pts.count
        if dynamic || count == 0 { return }
        buffer = Gfx.shared.device.makeBuffer(bytes: pts, length: count * MemoryLayout<StageVtx>.stride, options: .storageModeShared)
    }
    func draw<U>(_ enc: MTLRenderCommandEncoder, _ stage: Stage, pipeline: MTLRenderPipelineState, uniforms: UnsafePointer<U>? = nil, extra: [(MTLBuffer, Int)] = []) {
        let n = dynamic ? pts.count : count
        if n == 0 { return }
        enc.setRenderPipelineState(pipeline)
        if dynamic { let (b, o) = Gfx.shared.arena.push(array: pts); enc.setVertexBuffer(b, offset: o, index: 0) }
        else if let b = buffer { enc.setVertexBuffer(b, offset: 0, index: 0) } else { return }
        stage.bindCommon(enc)
        if let u = uniforms { enc.setVertexBytes(u, length: MemoryLayout<U>.stride, index: 2); enc.setFragmentBytes(u, length: MemoryLayout<U>.stride, index: 2) }
        for (i, e) in extra.enumerated() { enc.setVertexBuffer(e.0, offset: e.1, index: 3 + i); enc.setFragmentBuffer(e.0, offset: e.1, index: 3 + i) }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: n)
    }
}

extension Gfx {
    /// copy a Swift array into this frame's arena -> (buffer, offset) for setVertexBuffer / setFragmentBuffer
    func frameData<T>(_ a: [T]) -> (MTLBuffer, Int) { arena.push(array: a) }
    /// RGBA8 texture with full mip chain from a Canvas (for text atlases rendered with the 2D canvas):
    /// blit the canvas texture into `dst` (slice / level 0 at origin) and regenerate mips of that slice.
    func blitCanvas(_ cb: MTLCommandBuffer, from src: MTLTexture, to dst: MTLTexture, slice: Int = 0, origin: MTLOrigin = MTLOrigin(x: 0, y: 0, z: 0), mips: Bool = true) {
        guard let b = cb.makeBlitCommandEncoder() else { return }
        b.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: min(src.width, dst.width - origin.x), height: min(src.height, dst.height - origin.y), depth: 1),
               to: dst, destinationSlice: slice, destinationLevel: 0, destinationOrigin: origin)
        if mips && dst.mipmapLevelCount > 1 {
            if dst.textureType == .type2DArray, let v = dst.makeTextureView(pixelFormat: dst.pixelFormat, textureType: .type2D, levels: 0..<dst.mipmapLevelCount, slices: slice..<(slice + 1)) {
                b.generateMipmaps(for: v)
            } else { b.generateMipmaps(for: dst) }
        }
        b.endEncoding()
    }
}
