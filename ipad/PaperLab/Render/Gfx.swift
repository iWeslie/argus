// =====================================================================
// ARGUS (iPad) — GPU context
//   Gfx.shared: device, queue, shader library, triple-buffered per-frame
//   arenas (all dynamic vertex / uniform data lives there: written by the
//   CPU this frame, read by the GPU, recycled 3 frames later), pipeline
//   caches and memoryless MSAA attachments.
// Every per-frame byte goes through `Gfx.shared.arena`, so nothing the GPU
// may still be reading is ever overwritten (no hazards, no stalls).
// =====================================================================
import Foundation
import Metal
import MetalKit
import QuartzCore

final class FrameArena {
    let device: MTLDevice
    private(set) var chunks: [MTLBuffer] = []
    private var cur = 0
    private var used = 0
    static let chunkSize = 4 << 20

    init(device: MTLDevice) { self.device = device; addChunk(FrameArena.chunkSize) }
    private func addChunk(_ size: Int) {
        let b = device.makeBuffer(length: size, options: [.storageModeShared, .cpuCacheModeWriteCombined])!
        b.label = "arena \(chunks.count)"
        chunks.append(b)
    }
    func reset() { cur = 0; used = 0 }

    /// bytes of scratch GPU memory for this frame. Returns (buffer, offset, pointer).
    @inline(__always) func alloc(_ bytes: Int, align: Int = 256) -> (MTLBuffer, Int, UnsafeMutableRawPointer) {
        var off = (used + align - 1) & ~(align - 1)
        if off + bytes > chunks[cur].length {
            cur += 1; off = 0
            if cur >= chunks.count { addChunk(max(FrameArena.chunkSize, bytes)) }
            else if chunks[cur].length < bytes { chunks[cur] = device.makeBuffer(length: bytes, options: [.storageModeShared, .cpuCacheModeWriteCombined])! }
        }
        used = off + bytes
        let b = chunks[cur]
        return (b, off, b.contents() + off)
    }
    /// copy a value into the arena (uniform blocks)
    @inline(__always) func push<T>(_ v: T) -> (MTLBuffer, Int) {
        var vv = v
        let (b, o, p) = alloc(MemoryLayout<T>.stride, align: 256)
        withUnsafeBytes(of: &vv) { p.copyMemory(from: $0.baseAddress!, byteCount: MemoryLayout<T>.size) }
        return (b, o)
    }
    func push<T>(array: [T]) -> (MTLBuffer, Int) {
        let n = max(1, array.count) * MemoryLayout<T>.stride
        let (b, o, p) = alloc(n, align: 256)
        array.withUnsafeBytes { if let base = $0.baseAddress { p.copyMemory(from: base, byteCount: $0.count) } }
        return (b, o)
    }

    // ---- 2D vertex runs (Canvas2D): contiguous V2D storage, tracked so a draw list can extend its last command
    private(set) var vChunk = -1
    private(set) var vEnd = -1          // vertex index (in vChunk) right after the last V2D run
    private var vChunkBase = 0
    /// reserve n V2D vertices; returns (chunk, first vertex index, pointer). Runs are contiguous when possible.
    @inline(__always) func vertices(_ n: Int) -> (Int, Int, UnsafeMutablePointer<V2D>) {
        let stride = MemoryLayout<V2D>.stride
        if vChunk == cur && used % stride == 0 && vEnd >= 0 && used == vEnd * stride && used + n * stride <= chunks[cur].length {
            let first = vEnd
            used += n * stride
            vEnd += n
            return (cur, first, (chunks[cur].contents() + first * stride).bindMemory(to: V2D.self, capacity: n))
        }
        let (_, off, p) = alloc(n * stride, align: stride * 8)
        vChunk = cur
        let first = off / stride
        vEnd = first + n
        return (cur, first, p.bindMemory(to: V2D.self, capacity: n))
    }
    func resetVertexRun() { vChunk = -1; vEnd = -1 }
}

final class Gfx {
    static var shared: Gfx!

    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    let inflight = 3
    let frameSemaphore: DispatchSemaphore
    private(set) var arenas: [FrameArena] = []
    private(set) var slot = 0
    var arena: FrameArena { arenas[slot] }
    var frameNumber = 0
    let memorylessOK: Bool
    /// 2D canvas MSAA sample count (4 on every Apple GPU)
    let samples2D: Int

    init?() {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(maxCommandBufferCount: 16) else { return nil }
        device = dev; queue = q
        queue.label = "ARGUS"
        if let lib = dev.makeDefaultLibrary(), lib.functionNames.contains("c2d_vs") { library = lib }
        else if let lib = Gfx.compileBundledShaders(dev) { library = lib }
        else { return nil }
        frameSemaphore = DispatchSemaphore(value: inflight)
        #if targetEnvironment(simulator)
        memorylessOK = false
        #else
        memorylessOK = dev.supportsFamily(.apple2)
        #endif
        samples2D = dev.supportsTextureSampleCount(4) ? 4 : 1
        for _ in 0..<inflight { arenas.append(FrameArena(device: dev)) }
        buildStates()
    }

    /// Compile PaperLab/Shaders (shipped as source) into one library: the shared headers are inlined, every
    /// .metal file is appended in name order. Errors are fatal and printed in full (with line numbers).
    static func compileBundledShaders(_ dev: MTLDevice) -> MTLLibrary? {
        guard let dir = Bundle.main.url(forResource: "Shaders", withExtension: nil) else { NSLog("[PL] no Shaders folder in the bundle"); return nil }
        func read(_ name: String) -> String { (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        func strip(_ s: String) -> String {
            s.split(separator: "\n", omittingEmptySubsequences: false).map { l -> String in
                let t = l.trimmingCharacters(in: .whitespaces)
                return t.hasPrefix("#include \"") ? "// " + t : String(l)
            }.joined(separator: "\n")
        }
        var src = "#include <metal_stdlib>\n" + strip(read("ShaderTypes.h")) + "\n" + strip(read("StageCommon.h")) + "\n"
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".metal") }.sorted()
        for f in files { src += "\n// ===== \(f)\n" + strip(read(f)) + "\n" }
        let opts = MTLCompileOptions()
        if #available(iOS 18.0, macCatalyst 18.0, *) { opts.mathMode = .fast } else { opts.fastMathEnabled = true }
        opts.languageVersion = .version3_1
        do {
            let t0 = CACurrentMediaTime()
            let lib = try dev.makeLibrary(source: src, options: opts)
            NSLog("[PL] compiled %d shader files in %.0f ms", files.count, (CACurrentMediaTime() - t0) * 1000)
            return lib
        } catch {
            let numbered = src.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { String(format: "%5d  ", $0.offset + 1) + $0.element }.joined(separator: "\n")
            let dump = NSTemporaryDirectory() + "argus-shaders.metal"
            try? numbered.write(toFile: dump, atomically: true, encoding: .utf8)
            NSLog("[PL] SHADER COMPILE FAILED (source with line numbers: %@):\n%@", dump, "\(error)")
            fatalError("shader compile failed: \(error)")
        }
    }

    /// call at the start of a frame (after waiting on frameSemaphore)
    func beginFrame() {
        frameNumber += 1
        slot = frameNumber % inflight
        arenas[slot].reset()
        arenas[slot].resetVertexRun()
    }

    // ------------------------------------------------------------ functions / pipelines
    private var fnCache: [String: MTLFunction] = [:]
    func function(_ name: String) -> MTLFunction {
        if let f = fnCache[name] { return f }
        guard let f = library.makeFunction(name: name) else { fatalError("missing shader function \(name)") }
        fnCache[name] = f
        return f
    }

    enum Blend: Int { case alpha = 0, add = 1, copy = 2, screen = 3, none = 4, stencilOnly = 5, decay = 6 }

    /// standard colour attachment blend set-up (premultiplied alpha everywhere, as the web build's blend modes)
    static func applyBlend(_ a: MTLRenderPipelineColorAttachmentDescriptor, _ b: Blend) {
        switch b {
        case .alpha:
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one; a.destinationRGBBlendFactor = .oneMinusSourceAlpha
            a.sourceAlphaBlendFactor = .one; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .add:
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one; a.destinationRGBBlendFactor = .one
            a.sourceAlphaBlendFactor = .one; a.destinationAlphaBlendFactor = .one
        case .screen:
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one; a.destinationRGBBlendFactor = .oneMinusSourceColor
            a.sourceAlphaBlendFactor = .one; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        case .decay:   // dst *= blendColor.a (trail fade): src factor zero, dst factor = constant alpha
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add; a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .zero; a.destinationRGBBlendFactor = .blendAlpha
            a.sourceAlphaBlendFactor = .zero; a.destinationAlphaBlendFactor = .blendAlpha
        case .copy, .none:
            a.isBlendingEnabled = false
        case .stencilOnly:
            a.isBlendingEnabled = false
            a.writeMask = []
        }
    }

    private var pipeCache: [String: MTLRenderPipelineState] = [:]
    /// generic cached pipeline: vertex + fragment function names, colour format, sample count, blend, optional stencil format
    func pipeline(vs: String, fs: String, format: MTLPixelFormat, samples: Int = 1, blend: Blend = .alpha,
                  stencil: MTLPixelFormat = .invalid, label: String? = nil) -> MTLRenderPipelineState {
        let key = "\(vs)|\(fs)|\(format.rawValue)|\(samples)|\(blend.rawValue)|\(stencil.rawValue)"
        if let p = pipeCache[key] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.label = label ?? "\(vs)/\(fs)"
        d.vertexFunction = function(vs)
        d.fragmentFunction = function(fs)
        d.colorAttachments[0].pixelFormat = format
        Gfx.applyBlend(d.colorAttachments[0], blend)
        d.rasterSampleCount = samples
        if stencil != .invalid { d.stencilAttachmentPixelFormat = stencil }
        do {
            let p = try device.makeRenderPipelineState(descriptor: d)
            pipeCache[key] = p
            return p
        } catch { fatalError("pipeline \(key): \(error)") }
    }

    // ------------------------------------------------------------ depth-stencil states (2D fills)
    private(set) var dssOff: MTLDepthStencilState!
    private(set) var dssStencilWrite: MTLDepthStencilState!
    private(set) var dssCover: MTLDepthStencilState!
    private func buildStates() {
        let off = MTLDepthStencilDescriptor()
        dssOff = device.makeDepthStencilState(descriptor: off)
        // nonzero winding: front faces increment, back faces decrement (wrapping)
        let w = MTLDepthStencilDescriptor()
        let f = MTLStencilDescriptor(); f.stencilCompareFunction = .always; f.depthStencilPassOperation = .incrementWrap
        let b = MTLStencilDescriptor(); b.stencilCompareFunction = .always; b.depthStencilPassOperation = .decrementWrap
        w.frontFaceStencil = f; w.backFaceStencil = b
        dssStencilWrite = device.makeDepthStencilState(descriptor: w)
        // cover: draw where stencil != 0 and reset it to 0
        let c = MTLDepthStencilDescriptor()
        let s = MTLStencilDescriptor(); s.stencilCompareFunction = .notEqual; s.depthStencilPassOperation = .zero; s.stencilFailureOperation = .zero
        s.readMask = 0xff; s.writeMask = 0xff
        c.frontFaceStencil = s; c.backFaceStencil = s
        dssCover = device.makeDepthStencilState(descriptor: c)
    }

    // ------------------------------------------------------------ transient attachments (memoryless on device)
    private var transient: [String: MTLTexture] = [:]
    func transientTexture(_ w: Int, _ h: Int, _ format: MTLPixelFormat, samples: Int) -> MTLTexture {
        let key = "\(w)x\(h)|\(format.rawValue)|\(samples)"
        if let t = transient[key] { return t }
        let d = MTLTextureDescriptor()
        d.textureType = samples > 1 ? .type2DMultisample : .type2D
        d.width = max(1, w); d.height = max(1, h)
        d.pixelFormat = format
        d.sampleCount = samples
        d.usage = .renderTarget
        d.storageMode = memorylessOK ? .memoryless : .private
        let t = device.makeTexture(descriptor: d)!
        t.label = "transient \(key)"
        if transient.count > 96 { transient.removeAll() }   // sizes churned (rotation, inspector): drop the stale ones
        transient[key] = t
        return t
    }

    func makeTexture(_ w: Int, _ h: Int, _ format: MTLPixelFormat, usage: MTLTextureUsage = [.shaderRead, .renderTarget],
                     mips: Bool = false, storage: MTLStorageMode = .private, label: String = "") -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, w), height: max(1, h), mipmapped: mips)
        d.usage = usage
        d.storageMode = storage
        let t = device.makeTexture(descriptor: d)!
        t.label = label
        return t
    }
}
