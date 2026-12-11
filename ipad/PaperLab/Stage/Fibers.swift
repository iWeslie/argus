// =====================================================================
// ARGUS (iPad) — stage module 'fibers' (order 40), port of js/stage/fibers.js
// The glowing fiber-optic bundles that leave an agent's output node in the
// network, sweep across the interior and plug into the ring's inner rail at
// the segment of the paper they were dispatched to.
//
// Everything moves on the GPU. Each fiber is ONE instance of a triangle strip;
// the vertex shader evaluates the bundle's cubic Bezier (+ the fiber's lateral
// ribbon offset, wobble, z-spread, ring-follow bend) at the strip's `u`,
// extrudes it to a screen-space width and computes the head / tail / residual /
// plug state from per-instance timing. The CPU only writes a bundle's 1–24
// instance records when it spawns. (Metal: the records live in a Swift array;
// each in-flight frame slot owns its own MTLBuffer copy, refreshed only when a
// record changed, so the GPU never reads memory the CPU is rewriting.)
//
// Driven by PL.sim / PL.bus:
//   .dispatch {agent, paper, role, travel}
//       -> bright comb bundle (10–24 fibers) from the network's output node
//          (StageBridge.networkOutputNode) to the paper's PREDICTED landing angle
//          (paperAngle + ringSpeed*travel); launch flare + ping at the node; target
//          bracket pre-lights ~0.6 s before arrival; at arrival: plug bar flash,
//          soft glow, sparks along the rail, comb-teeth glint at the fiber ends.
//   .land     -> a faint tether thread stays on the same path while the agent
//          works; token packets stream along it at a speed driven by agent.rate;
//          its rail end follows the turntable.
//   .complete -> tether fades, a thinner/dimmer return bundle (3–6 fibers)
//          travels back along the thread to the node.
//   .outcome  -> pink (review) / green (match) plug flash, ripple both ways
//          along the rail, coloured sparks.
//   Ambient: no dispatch for > 2 s -> low-intensity decorative bundle; plus a
//          camera-aware fill keeping ~3 bundles (4 in the panorama) arriving
//          inside the current shot, preferring the hottest visible papers.
//   Focus: stage.selected / stage.hover -> traffic to that paper brightens, the
//          rest dims; a bracketed socket marks its plug; selecting fires a probe.
// Look: per-fiber ragged tails, light pulses through each lit fiber, head
// intensity scaled by on-screen fiber spacing and a per-vertex overlap LOD so
// tight ribbons / the panorama never bloom into a white blob.
// Public (StageBridge): fibersLandings(maxAge), fibersActive(), fibersRunning;
// bus .plug {paper, agent, plugKind, visible, angle, t, gain, x, y, z}.
// Debug: -fibersSel N sets stage.selected = PN (what the overlay does on 'select').
// =====================================================================
import Foundation
import Metal
import simd

// ---------------------------------------------------------------- config
private let MAXB = 40              // bundle slots in the pool
private let MAXF = 24              // fiber instances per slot
private let SEGS = 96              // curve subdivisions per fiber
private let IF = 40                // floats per fiber instance
private let MAXARC = 128, AF = 12  // rail arcs (plug bars, outcome bars, ripples)
private let MAXSPR = 768, SF = 16  // sprites (sparks, glows, node flares, pings)
private let ARCN = 28              // arc strip subdivisions
private enum K { static let DISPATCH = 0, RETURN = 1, AMBIENT = 2, TETHER = 3 }
private let WG = PL.WORLD
private let HALF_SEG = TAU / Double(PL.WORLD.SEG) / 2
private let R_END = PL.WORLD.R_IN - 0.0015   // fibers terminate on the inner rail
private typealias V3 = SIMD3<Double>
private let WHITE = V3(1, 1, 1)

private func roleN(_ role: String) -> (Double, Double) {
    switch role {
    case "read": return (16, 21)
    case "build": return (18, 24)
    case "review": return (15, 20)
    case "UI": return (14, 19)
    default: return (12, 18)
    }
}

/// cubic Bezier control points (P[0..3] of the web build)
private struct Bez { var p0: V3, p1: V3, p2: V3, p3: V3 }
@inline(__always) private func bezAt(_ P: Bez, _ u: Double) -> V3 {
    let v = 1 - u, a = v * v * v, b = 3 * v * v * u, c = 3 * v * u * u, d = u * u * u
    return a * P.p0 + b * P.p1 + c * P.p2 + d * P.p3
}
@inline(__always) private func mixc(_ a: V3, _ b: V3, _ t: Double) -> V3 { a + (b - a) * t }
private func saturate(_ c: V3, _ k: Double) -> V3 {
    let l = 0.3 * c.x + 0.55 * c.y + 0.15 * c.z
    return V3(clamp(l + (c.x - l) * k, 0.05, 1.2), clamp(l + (c.y - l) * k, 0.05, 1.2), clamp(l + (c.z - l) * k, 0.05, 1.2))
}
private func rgbOf(_ c: Color) -> V3 { V3(Double(c.r), Double(c.g), Double(c.b)) }
private func roleRGB(_ role: String) -> V3 { if let c = DATA.ROLE_COLOR[role] { return rgbOf(c) }; return V3(0.9, 0.9, 0.9) }

/// a bundle in the pool
private struct Slot {
    var kind: Int
    var agent: Int
    var paper: Int
    var birth: Double
    var travel: Double
    var until: Double
    var P: Bez
    var attach: Double
    var n: Int
    var A: Double
    var endA: Double
    var gain: Double
    var probe: Bool
    var landed: Bool
}
/// agent -> {P, attach, paper, role}
private struct LastPath { var P: Bez; var attach: Double; var paper: Int; var role: String }

/// spawn options (o of the web build's spawn())
private struct SpawnOpts {
    var kind: Int
    var agent: Int
    var paper: Int
    var role: String
    var birth: Double? = nil
    var travel: Double = 0          // 0 -> 1.4 (o.travel || 1.4)
    var P: Bez? = nil
    var A: Double = 0
    var src: V3? = nil
    var outDir: V3? = nil
    var attach: Double? = nil
    var gain: Double? = nil
    var tint: V3? = nil
    var end: Double? = nil
    var probe = false
}

/// per-fiber record fields (writeFiber's f)
private struct FiberRec {
    var lag = 0.0, tail = 0.0, oSrc = 0.0, oMid = 0.0, oEnd = 0.0, zs = 0.0
    var wa = 0.0, wf = 0.0, wp = 0.0, width = 0.0, gain = 0.0
    var col = V3(1, 1, 1), end = 1e9, pitch = 0.0, flow = 0.0, resid = 0.0, headGain = 0.0
    var paper = -9.0, gseed = 0.0, glint = 0.0, wr = 0.0
}

/// CPU instance records + one GPU copy per in-flight frame slot, refreshed only when the records changed
private final class InstArray {
    var d: [Float]
    private(set) var gen = 1
    private var bufs: [MTLBuffer] = []
    private var bufGen: [Int]
    private var bufLen: [Int]
    init(_ n: Int) {
        d = [Float](repeating: 0, count: n)
        let g = Gfx.shared!
        let k = max(1, g.inflight)
        for i in 0..<k {
            let b = g.device.makeBuffer(length: n * 4, options: [.storageModeShared, .cpuCacheModeWriteCombined])!
            b.label = "fibers inst \(n) #\(i)"
            bufs.append(b)
        }
        bufGen = [Int](repeating: 0, count: k)
        bufLen = [Int](repeating: 0, count: k)
    }
    @inline(__always) func dirty() { gen &+= 1 }
    /// this frame's buffer holding at least the first `nFloats` floats of the current records
    func buffer(_ nFloats: Int) -> MTLBuffer {
        let s = Gfx.shared.slot % bufs.count
        let n = min(max(nFloats, 0), d.count)
        if bufGen[s] != gen || bufLen[s] < n {
            let dst = bufs[s].contents()
            d.withUnsafeBytes { src in if let base = src.baseAddress { dst.copyMemory(from: base, byteCount: n * 4) } }
            bufGen[s] = gen; bufLen[s] = n
        }
        return bufs[s]
    }
}

final class FibersModule: StageModule {
    let name = "fibers"
    let order = 40
    var wantsTrail: Bool { true }

    // ---------------------------------------------------------------- state
    private var stage: Stage!
    private var fiber: InstArray!
    private var arc: InstArray!
    private var spr: InstArray!
    private var arcCursor = 0, sprCursor = 0
    private var slots = [Slot?](repeating: nil, count: MAXB)
    private var maxSlotUsed = -1
    private var clock = 0.0
    private var lastDispatch = -10.0
    private var ambientWait = 0.0
    private var lastFill = -10.0, fillGap = 0.3
    private var spawnCounter = 0
    private var agentPhase = [Double](repeating: 0, count: 12)
    private var agentAct = [Double](repeating: 0, count: 12)
    private var lastPath = [LastPath?](repeating: nil, count: 12)
    private let rng = PL.mulberry32(0x5eed40)
    @inline(__always) private func rr(_ a: Double, _ b: Double) -> Double { a + (b - a) * rng.next() }
    private var ready = false

    // GPU
    private var uf = [Float](repeating: 0, count: 32)     // fibers_U
    private var pSpr: MTLRenderPipelineState? = nil, pFiber: MTLRenderPipelineState? = nil, pArc: MTLRenderPipelineState? = nil
    private var pSamples = -1
    private var pTrail: MTLRenderPipelineState? = nil

    // scratch (no per-frame allocation)
    private var vis: [(Int, Double)] = []

    // ---------------------------------------------------------------- geometry helpers
    private func curveOK(_ P: Bez, _ margin: Double) -> Bool {
        for i in 1..<48 {
            let u = Double(i) / 48, b = bezAt(P, u), r = hypot(b.x, b.y)
            let lim = u < 0.86 ? 0.962 - margin : R_END + 0.0005
            if r > lim { return false }
        }
        return true
    }
    private func fallbackNode(_ agent: Int) -> V3 {
        let ag = Double(agent)
        let a = Double(agent % 12) / 12 * TAU + 0.37 + 0.21 * sin(ag * 7.13)
        let r = 0.36 + 0.26 * fract(sin(ag * 12.9898) * 43758.5453)
        return V3(cos(a) * r, sin(a) * r, 0.04 * sin(ag * 3.1))
    }
    /// StageBridge.networkOutputNode(agent) (PL.network.outputNode), tolerating a missing network
    private func nodePos(_ agent: Int) -> V3 {
        if let f = StageBridge.networkOutputNode {
            var p = f(agent)
            if p.x.isFinite && p.y.isFinite {
                if !p.z.isFinite { p.z = 0 }
                let r = hypot(p.x, p.y)
                if r > 0.94 { p.x *= 0.94 / r; p.y *= 0.94 / r }
                return p
            }
        }
        return fallbackNode(agent)
    }
    /// cubic from src to the rail at world angle A: a sweeping departure, then a long, nearly radial lead-in
    /// (within ~0.22 rad of the normal) so the comb plugs in square — the curvature lives in the middle
    /// of the path, never in the last stretch where the teeth must stay parallel.
    private func buildCurve(_ src: V3, _ A: Double, _ margin: Double, _ outDir: V3?) -> Bez {
        let P3 = V3(cos(A) * R_END, sin(A) * R_END, 0)
        let nx = cos(A), ny = sin(A), tx = -ny, ty = nx
        let dx = P3.x - src.x, dy = P3.y - src.y
        let dist = max(0.05, hypot(dx, dy))
        let ux = dx / dist, uy = dy / dist
        let sv = (src.x - P3.x) * tx + (src.y - P3.y) * ty
        let side: Double = sv > 0 ? 1 : (sv < 0 ? -1 : 1)
        for k in 0..<14 {
            let relax = 1 - Double(k) / 14
            // lean the final approach slightly toward the side the bundle comes from (no S-bend), capped
            let hook = -side * rr(0.0, 0.22) * relax
            let ax = nx * cos(hook) + tx * sin(hook), ay = ny * cos(hook) + ty * sin(hook)
            // a long end handle keeps the end curvature low: the last ~0.06 world units are practically straight
            let k2 = clamp(dist * rr(0.4, 0.58), 0.17, 0.55)
            let P2 = V3(P3.x - ax * k2, P3.y - ay * k2, dist * rr(0.0, 0.05))
            let sw = (rng.next() < 0.5 ? -1.0 : 1.0) * rr(0.3, 1.05) * relax
            let c = cos(sw), s = sin(sw), k1 = max(dist * rr(0.26, 0.5), rr(0.12, 0.2))
            var ex = ux * c - uy * s, ey = ux * s + uy * c
            if let od = outDir, k < 6 { // leave the node along the network's forward-pass direction, bending toward the target
                let w = 0.65 - Double(k) * 0.1
                ex = od.x * w + ux * (1 - w); ey = od.y * w + uy * (1 - w)
                var l = hypot(ex, ey); if l == 0 { l = 1 }
                ex /= l; ey /= l
            }
            let P1 = V3(src.x + ex * k1, src.y + ey * k1, src.z + dist * rr(0.02, 0.14))
            let P = Bez(p0: src, p1: P1, p2: P2, p3: P3)
            if curveOK(P, margin) { return P }
        }
        let k2 = min(0.3, dist * 0.4)
        return Bez(p0: src, p1: V3(src.x + dx * 0.33, src.y + dy * 0.33, src.z + 0.05), p2: V3(P3.x - nx * k2, P3.y - ny * k2, 0), p3: P3)
    }

    // ---------------------------------------------------------------- pool
    private func allocSlot() -> Int {
        var best = -1, bestUntil = Double.infinity
        for i in 0..<MAXB {
            guard let s = slots[i], !(s.until < clock) else { best = i; break }
            if s.kind != K.TETHER && s.until < bestUntil { bestUntil = s.until; best = i }
        }
        if best < 0 { best = 0 }
        if best > maxSlotUsed { maxSlotUsed = best }
        return best
    }
    private func writeFiber(_ slot: Int, _ j: Int, _ P: Bez, birth: Double, travel: Double, kind: Int, agent: Int, attach: Double, _ f: FiberRec) {
        let o = (slot * MAXF + j) * IF
        fiber.d.withUnsafeMutableBufferPointer { d in
            d[o] = Float(P.p0.x); d[o + 1] = Float(P.p0.y); d[o + 2] = Float(P.p0.z)
            d[o + 3] = Float(P.p1.x); d[o + 4] = Float(P.p1.y); d[o + 5] = Float(P.p1.z)
            d[o + 6] = Float(P.p2.x); d[o + 7] = Float(P.p2.y); d[o + 8] = Float(P.p2.z)
            d[o + 9] = Float(P.p3.x); d[o + 10] = Float(P.p3.y); d[o + 11] = Float(P.p3.z)
            d[o + 12] = Float(birth); d[o + 13] = Float(travel); d[o + 14] = Float(f.lag); d[o + 15] = Float(f.tail)
            d[o + 16] = Float(f.oSrc); d[o + 17] = Float(f.oMid); d[o + 18] = Float(f.oEnd); d[o + 19] = Float(f.zs)
            d[o + 20] = Float(f.wa); d[o + 21] = Float(f.wf); d[o + 22] = Float(f.wp); d[o + 23] = Float(attach)
            d[o + 24] = Float(f.width); d[o + 25] = Float(f.gain); d[o + 26] = Float(kind); d[o + 27] = Float(agent)
            d[o + 28] = Float(f.col.x); d[o + 29] = Float(f.col.y); d[o + 30] = Float(f.col.z); d[o + 31] = Float(f.end)
            d[o + 32] = Float(f.pitch); d[o + 33] = Float(f.flow); d[o + 34] = Float(f.resid); d[o + 35] = Float(f.headGain)
            d[o + 36] = Float(f.paper); d[o + 37] = Float(f.gseed); d[o + 38] = Float(f.glint); d[o + 39] = Float(f.wr)
        }
    }
    private func killFibers(_ slot: Int, _ from: Int) {
        if from >= MAXF { return }
        for j in from..<MAXF { let o = (slot * MAXF + j) * IF; fiber.d[o + 12] = -1e6; fiber.d[o + 13] = 1; fiber.d[o + 26] = 0 }
    }

    /// spawn a bundle
    @discardableResult private func spawn(_ o: SpawnOpts) -> Slot {
        let kind = o.kind
        let slot = allocSlot()
        let birth = o.birth ?? clock
        let travel = o.travel > 0 ? o.travel : 1.4
        let role = o.role.isEmpty ? "UI" : o.role
        let rc = o.tint ?? roleRGB(role)
        let P = o.P ?? buildCurve(o.src ?? nodePos(o.agent), o.A, kind == K.RETURN ? 0.02 : 0.05, o.outDir)
        let attach = o.attach ?? (kind == K.RETURN ? birth : birth + travel)
        // ribbon half-widths (world): source fan -> frayed middle -> the comb at the rail. The comb is
        // ~1.3 half-segments wide (it sits inside its plug bar) and the middle only slightly wider, so the
        // teeth converge gently and run parallel into the plug instead of splaying like a broom.
        var n: Int, wSrc: Double, wMid: Double, wEnd: Double, gain: Double, resid: Double, headGain: Double, widthK: Double, glint: Double
        if kind == K.DISPATCH {
            let rn = roleN(role)
            n = iround(rr(rn.0, rn.1)); wSrc = rr(0.006, 0.018); wEnd = HALF_SEG * rr(0.6, 0.7); wMid = wEnd * rr(1.1, 1.55)
            gain = o.gain ?? 1.0; resid = 0.07; headGain = rr(0.8, 1.2); widthK = 1.1; glint = 0.4
        } else if kind == K.AMBIENT {
            n = iround(rr(11, 17)); wSrc = rr(0.005, 0.018); wEnd = HALF_SEG * rr(0.52, 0.66); wMid = wEnd * rr(1.05, 1.5)
            gain = o.gain ?? 0.42; resid = 0.05; headGain = 1.2; widthK = 0.9; glint = 0.3
        } else if kind == K.RETURN {
            n = iround(rr(3, 6.4)); wSrc = rr(0.003, 0.008); wMid = rr(0.008, 0.014); wEnd = HALF_SEG * rr(0.22, 0.34)
            gain = o.gain ?? 0.62; resid = 0.035; headGain = 1.3; widthK = 0.75; glint = 0.3
        } else { // TETHER
            n = 2; wSrc = 0.0015; wMid = 0.004; wEnd = 0.004
            gain = o.gain ?? 1; resid = 0; headGain = 0; widthK = 0.8; glint = 0
        }
        n = min(MAXF, n)
        // visible comb length is set in world units, so short hops still read as bundles
        var len = 0.0
        do { var q = P.p0; for i in 1...16 { let b = bezAt(P, Double(i) / 16); len += simd_length(b - q); q = b } }
        let tailW = (kind == K.RETURN ? rr(0.1, 0.2) : rr(0.14, 0.28)) * (1 + 0.5 * len)
        let pitch = (2 * wMid) / Double(max(1, n - 1))
        let zSpread = kind == K.RETURN || kind == K.TETHER ? 0.004 : rr(0.006, 0.024)
        let dn = Double(n)
        for j in 0..<n {
            let b = n == 1 ? 0 : ((Double(j) + 0.5 + (rng.next() - 0.5) * 0.7) / dn) * 2 - 1
            let bEnd = n == 1 ? 0 : ((Double(j) + 0.5 + (rng.next() - 0.5) * 0.25) / dn) * 2 - 1 // comb teeth: near-even pitch
            let edge = abs(b)
            let hero = rng.next() < 0.12
            let tintK = hero ? rr(0.7, 0.95) : rr(0.08, 0.4)
            var f = FiberRec()
            f.lag = kind == K.TETHER ? 0 : pow(rng.next(), 1.6) * (kind == K.RETURN ? 0.1 : 0.14)
            // ragged ends: every fiber has its own tail length (the reference's frayed-brush look)
            f.tail = clamp(tailW * rr(0.6, 1.4) * (1 - 0.25 * edge) / max(len, 0.05), 0.1, 0.85)
            f.oSrc = b * wSrc * rr(0.6, 1.4); f.oMid = b * wMid + (rng.next() - 0.5) * 0.004; f.oEnd = bEnd * wEnd
            f.zs = (rng.next() - 0.5) * zSpread
            f.wa = kind == K.TETHER ? 0 : rr(0, 0.006) * (rng.next() < 0.4 ? 1.8 : 1); f.wf = rr(3, 10); f.wp = rng.next() * TAU
            f.width = (kind == K.TETHER ? 0.9 : rr(0.7, 1.55) * (1 - 0.3 * edge)) * widthK
            f.gain = gain * (hero ? 1.15 : rr(0.55, 0.95)) * (1 - 0.3 * edge * edge)
            f.col = mixc(WHITE, rc, tintK); f.end = o.end ?? 1e9
            f.pitch = pitch; f.flow = kind == K.TETHER ? (j == 0 ? 1 : -1) : 0; f.resid = resid; f.headGain = headGain
            f.paper = o.paper >= 0 ? Double(o.paper) : -9; f.gseed = rng.next(); f.glint = glint * (hero ? 1.6 : rr(0.5, 1.1)); f.wr = wSrc / max(wMid, 1e-4)
            writeFiber(slot, j, P, birth: birth, travel: travel, kind: kind, agent: o.agent, attach: attach, f)
        }
        killFibers(slot, n)
        fiber.dirty()
        let life = kind == K.TETHER ? Double.infinity : birth + travel + 2.9
        let s = Slot(kind: kind, agent: o.agent, paper: o.paper, birth: birth, travel: travel, until: life, P: P, attach: attach, n: n, A: o.A,
                     endA: atan2(P.p3.y, P.p3.x), gain: gain, probe: o.probe, landed: kind == K.TETHER || kind == K.RETURN)
        slots[slot] = s
        spawnCounter += 1
        return s
    }

    // ---------------------------------------------------------------- arcs + sprites (ring buffers)
    private func addArc(_ localA: Double, _ halfSpan: Double, _ radius: Double, _ thick: Double, _ birth: Double, _ kind: Double,
                        _ gain: Double, _ life: Double, _ rgb: V3, slot: Int? = nil) {
        var i: Int
        if let s = slot { i = s } else { i = arcCursor; arcCursor = (arcCursor + 1) % (MAXARC - 2) } // last two = sockets
        let o = i * AF
        arc.d.withUnsafeMutableBufferPointer { d in
            d[o] = Float(localA); d[o + 1] = Float(halfSpan); d[o + 2] = Float(radius); d[o + 3] = Float(thick)
            d[o + 4] = Float(birth); d[o + 5] = Float(kind); d[o + 6] = Float(gain); d[o + 7] = Float(life)
            d[o + 8] = Float(rgb.x); d[o + 9] = Float(rgb.y); d[o + 10] = Float(rgb.z); d[o + 11] = 0
        }
        arc.dirty()
    }
    private func addSprite(_ s0: SIMD4<Double>, _ s1: SIMD4<Double>, _ s2: SIMD4<Double>, _ rgb: V3) {
        let i = sprCursor; sprCursor = (sprCursor + 1) % MAXSPR
        let o = i * SF
        spr.d.withUnsafeMutableBufferPointer { d in
            for k in 0..<4 { d[o + k] = Float(s0[k]); d[o + 4 + k] = Float(s1[k]); d[o + 8 + k] = Float(s2[k]) }
            d[o + 12] = Float(rgb.x); d[o + 13] = Float(rgb.y); d[o + 14] = Float(rgb.z); d[o + 15] = 0
        }
        spr.dirty()
    }
    /// plug flash + glow + sparks at a paper's segment (ring-local angle)
    private func plugFx(_ localA: Double, _ t0: Double, _ gain: Double, _ rgb: V3, _ nSparks: Int) {
        // plug bar: a little wider than the comb (2 x 0.6-0.7 half-segments) that lands in it
        addArc(localA, HALF_SEG * 0.8, WG.R_IN, 1.9, t0, 0, gain, 1.7, rgb)
        addSprite(SIMD4(localA, 0, 1, WG.R_IN - 0.02), SIMD4(0, t0, 1.3, 0), SIMD4(0.12 * gain, 0.075, 1, 0), rgb)
        if nSparks <= 0 { return }
        for _ in 0..<nSparks {
            let dir: Double = rng.next() < 0.5 ? -1 : 1
            let s0 = SIMD4(localA + (rng.next() - 0.5) * 1.3 * HALF_SEG, dir * rr(0.12, 0.75), rr(2.5, 6), WG.R_IN - rr(0, 0.007))
            let s1 = SIMD4(rng.next() < 0.3 ? -rr(0.02, 0.09) : 0, t0 + rr(0, 0.08), rr(0.3, 0.85), rr(1.4, 2.6))
            let s2 = SIMD4(rr(1.1, 2.3) * gain, 0, 0, 0)
            addSprite(s0, s1, s2, mixc(WHITE, rgb, 0.5))
        }
    }
    private func nodeFx(_ p: V3, _ t0: Double, _ gain: Double, _ rgb: V3) {
        addSprite(SIMD4(p.x, p.y, p.z, 0), SIMD4(0, t0, 0.5, 2), SIMD4(0.2 * gain, 0.024, 2, 0), mixc(WHITE, rgb, 0.3))
        addSprite(SIMD4(p.x, p.y, p.z, 0), SIMD4(0, t0, 0.75, 8), SIMD4(0.6 * gain, 0.032, 3, 0), mixc(WHITE, rgb, 0.3))
    }

    // ---------------------------------------------------------------- event handlers
    private func outDirOf(_ agent: Int) -> V3? {
        guard let f = StageBridge.networkOutputDir else { return nil }
        let d = f(agent)
        return d.x.isFinite && d.y.isFinite ? d : nil
    }
    /// is the rail point at world angle A on screen (with a margin)?
    private func railVisible(_ A: Double, _ m: Double = 0.06) -> Bool {
        let p = stage.project(cos(A) * WG.R_IN, sin(A) * WG.R_IN, 0)
        return !p.behind && p.x > stage.w * m && p.x < stage.w * (1 - m) && p.y > stage.h * m && p.y < stage.h * (1 - m)
    }
    @inline(__always) private func validAgent(_ a: Int) -> Bool { a >= 0 && a < 12 }
    private func onDispatch(_ e: Ev) {
        let sim = PL.sim!
        clock = sim.t
        if e.paper < 0 { return }
        let agent = e.agent
        let total = e.travel > 0.1 ? e.travel : 1.4
        // the network runs a forward pass that converges on this agent's output node first;
        // the bundle fires when it arrives, and still lands exactly when the sim says it does
        let pass = StageBridge.networkPassDuration
        let delay = clamp(pass * 0.85, 0, total * 0.45)
        let A = sim.paperAngle(e.paper) + sim.ringSpeed * total
        let src = nodePos(agent)
        let s = spawn(SpawnOpts(kind: K.DISPATCH, agent: agent, paper: e.paper, role: e.role, birth: clock + delay, travel: total - delay, A: A, src: src, outDir: outDirOf(agent)))
        if validAgent(agent) { lastPath[agent] = LastPath(P: s.P, attach: clock + total, paper: e.paper, role: e.role) }
        let rgb = mixc(WHITE, roleRGB(e.role), 0.35)
        nodeFx(src, clock + delay, 1, rgb)
        plugFx(sim.paperAngleLocal(e.paper), clock + total, 1, rgb, iround(rr(6, 11)))
        lastDispatch = clock
    }
    private func onLand(_ e: Ev) {
        clock = PL.sim.t
        let agent = e.agent
        guard validAgent(agent), let lp = lastPath[agent], lp.paper == e.paper else { return }
        // retire any previous tether of this agent
        for i in 0..<MAXB { if let s = slots[i], s.kind == K.TETHER, s.agent == agent, s.until == .infinity { endTether(i) } }
        spawn(SpawnOpts(kind: K.TETHER, agent: agent, paper: e.paper, role: e.role, birth: clock, travel: 1, P: lp.P, attach: lp.attach, end: 1e9))
    }
    private func endTether(_ idx: Int) {
        guard let s = slots[idx] else { return }
        for j in 0..<s.n { fiber.d[(idx * MAXF + j) * IF + 31] = Float(clock) }
        fiber.dirty()
        slots[idx]!.until = clock + 1.3
    }
    private func onComplete(_ e: Ev) {
        let sim = PL.sim!
        clock = sim.t
        if e.paper < 0 { return }
        let agent = e.agent
        for i in 0..<MAXB { if let s = slots[i], s.kind == K.TETHER, s.agent == agent, s.until == .infinity { endTether(i); break } }
        let lp = validAgent(agent) ? lastPath[agent] : nil
        let travel = rr(0.95, 1.35)
        let tint = !e.ok ? saturate(rgbOf(PL.C.pink), 1.8) : roleRGB(e.role)
        var o = SpawnOpts(kind: K.RETURN, agent: agent, paper: e.paper, role: e.role, birth: clock, travel: travel, tint: tint)
        if let lp = lp, lp.paper == e.paper { o.P = lp.P; o.attach = lp.attach }
        else { o.A = sim.paperAngle(e.paper) }
        let s = spawn(o)
        if validAgent(agent) { lastPath[agent] = nil }
        let local = sim.paperAngleLocal(e.paper)
        addArc(local, HALF_SEG * 0.6, WG.R_IN, 1.6, clock, 0, 0.32, 1.2, mixc(WHITE, tint, 0.4))
        nodeFx(s.P.p0, clock + travel, 0.4, mixc(WHITE, tint, 0.4))
    }
    private func onOutcome(_ e: Ev) {
        clock = PL.sim.t
        if e.paper < 0 { return }
        // pale UI colours wash out to white once they are additive HDR light: push their chroma
        let rgb = saturate(rgbOf(e.result == "review" ? PL.C.pink : PL.C.green), 2.3)
        let local = PL.sim.paperAngleLocal(e.paper)
        addArc(local, HALF_SEG * 0.96, WG.R_IN, 3.0, clock, 1, 1, 2.6, rgb)
        addArc(local, HALF_SEG, WG.R_IN - 0.002, 1.3, clock + 0.05, 2, 0.9, 2.2, rgb)
        addSprite(SIMD4(local, 0, 1, WG.R_IN - 0.012), SIMD4(0, clock, 1.6, 0), SIMD4(0.22, 0.05, 1, 0), rgb)
        for k in 0..<12 {
            let dir: Double = k % 2 != 0 ? -1 : 1
            let s0 = SIMD4(local + (rng.next() - 0.5) * HALF_SEG, dir * rr(0.2, 0.9), rr(2, 4.5), WG.R_IN - rr(0, 0.01))
            let s1 = SIMD4(rng.next() < 0.35 ? -rr(0.03, 0.12) : 0, clock + rr(0, 0.12), rr(0.4, 1.0), rr(1.3, 2.6))
            let s2 = SIMD4(rr(0.9, 1.5), 0, 0, 0)
            addSprite(s0, s1, s2, rgb)
        }
    }
    /// a network node 0.3–0.8 away from the landing point (the reference's short sweeping combs)
    private func nearbySource(_ A: Double) -> V3 {
        let lx = cos(A) * R_END, ly = sin(A) * R_END
        let N = StageBridge.networkNodeCount
        if N > 0, let nodeWorld = StageBridge.networkNodeWorld {
            var best: V3? = nil, bestErr = Double.infinity
            let want = rr(0.32, 0.75)
            for _ in 0..<28 {
                let id = ifloor(rng.next() * Double(N))
                let p = nodeWorld(id)
                if !p.x.isFinite || !p.y.isFinite { continue }
                let r = hypot(p.x, p.y)
                if r > 0.9 { continue }
                var dd = hypot(p.x - lx, p.y - ly); if dd == 0 { dd = 1 }
                // prefer sources that lie inward of the landing point (the bundle can sweep in and still plug
                // in near-radially) over ones off to the side along the rail (they would force a hook)
                let inward = ((lx - p.x) * cos(A) + (ly - p.y) * sin(A)) / dd
                let err = abs(dd - want) + 0.22 * (1 - inward)
                if err < bestErr { bestErr = err; best = V3(p.x, p.y, p.z.isFinite ? p.z : 0) }
            }
            if let b = best, bestErr < 0.36 { return b }
        }
        let a = A + rr(-0.5, 0.5), r = rr(0.3, 0.62)
        return V3(cos(a) * r, sin(a) * r, rr(-0.03, 0.06))
    }
    /// vis.sort((x, y) => heat[y] - heat[x] + (rng() - 0.5) * 1.2) — the noisy comparator run through the
    /// same binary-insertion sort V8's TimSort uses for short arrays (Swift's sort needs a consistent order)
    private func sortVisByHeat() {
        let heat = PL.sim.heat
        let n = vis.count
        if n < 2 { return }
        @inline(__always) func cmp(_ x: (Int, Double), _ y: (Int, Double)) -> Double { heat[y.0] - heat[x.0] + (rng.next() - 0.5) * 1.2 }
        // initial run (ascending, or strictly descending then reversed)
        var run = 2
        let desc = cmp(vis[1], vis[0]) < 0
        var prev = vis[1]
        var i = 2
        while i < n {
            let cur = vis[i]
            let o = cmp(cur, prev)
            if desc ? o >= 0 : o < 0 { break }
            prev = cur; run += 1; i += 1
        }
        if desc { vis[0..<run].reverse() }
        var start = run
        while start < n {
            let pivot = vis[start]
            var left = 0, right = start
            while left < right {
                let mid = left + ((right - left) >> 1)
                if cmp(pivot, vis[mid]) < 0 { right = mid } else { left = mid + 1 }
            }
            var p = start
            while p > left { vis[p] = vis[p - 1]; p -= 1 }
            vis[left] = pivot
            start += 1
        }
    }
    /// decorative traffic. visibleOnly: land somewhere on screen (camera-aware fill),
    /// otherwise anywhere; birth may be in the past (seeding mid-flight).
    @discardableResult private func spawnAmbient(_ birth: Double, _ gainK: Double, _ visibleOnly: Bool) -> Bool {
        let sim = PL.sim!
        let travel = rr(1.1, 1.8)
        let age = clock - birth
        var paper = -1, A = 0.0
        if visibleOnly {
            vis.removeAll(keepingCapacity: true)
            for i in 0..<WG.SEG { let a = sim.paperAngle(i) + sim.ringSpeed * (travel - age); if railVisible(a, 0.1) { vis.append((i, a)) } }
            if vis.isEmpty { return false }
            // prefer the hottest visible papers (where the work is)
            sortVisByHeat()
            let pk = vis[min(vis.count - 1, ifloor(pow(rng.next(), 1.6) * Double(vis.count)))]
            paper = pk.0; A = pk.1
        } else {
            paper = ifloor(rng.next() * Double(WG.SEG))
            A = sim.paperAngle(paper) + sim.ringSpeed * (travel - age)
        }
        let role = PL.pick(DATA.ROLES, rng)
        let agent = ifloor(rng.next() * 12)
        let src = visibleOnly || rng.next() < 0.6 ? nearbySource(A) : nodePos(agent)
        let g = gainK != 0 ? gainK : 1
        spawn(SpawnOpts(kind: K.AMBIENT, agent: agent, paper: paper, role: role, birth: birth, travel: travel, A: A, src: src, gain: 0.42 * g))
        plugFx(sim.paperAngleLocal(paper), birth + travel, 0.4 * g, mixc(WHITE, roleRGB(role), 0.3), 3)
        return true
    }

    // ---------------------------------------------------------------- selection / hover focus
    private var focusSel = -1, focusHov = -1, busSel = -1, busHov = -1, lastProbe = -10.0
    /// PL.stage.selected / hover are always integers here (the web build fell back to the bus value only
    /// when they were not), so this is the range check of the web paperIdx()
    private func paperIdx(_ v: Int) -> Int { v >= 0 && v < WG.SEG ? v : -1 }
    /// steady socket marker on the inner rail (reserved arc slots, rewritten only on change)
    private func setSocket(_ slot: Int, _ paper: Int, _ gain: Double) {
        if paper < 0 { let o = slot * AF; arc.d[o + 4] = -1e6; arc.d[o + 7] = 0; arc.dirty(); return }
        addArc(PL.sim.paperAngleLocal(paper), HALF_SEG * 0.97, WG.R_IN - 0.0075, 1.3, clock, 3, gain, 1e9, WHITE, slot: slot)
    }
    /// a quick probe bundle into a freshly selected paper (along its live tether if an agent works on it)
    private func probe(_ paper: Int) {
        let sim = PL.sim!
        let pp = paper >= 0 && paper < sim.papers.count ? sim.papers[paper] : nil
        let agent = pp != nil && pp!.agent >= 0 ? pp!.agent : -1
        let travel = rr(0.8, 1.0)
        let A = sim.paperAngle(paper) + sim.ringSpeed * travel
        let role = agent >= 0 && agent < sim.agents.count ? sim.agents[agent].role : "UI"
        let lp = validAgent(agent) ? lastPath[agent] : nil
        var o = SpawnOpts(kind: K.AMBIENT, agent: max(agent, 0), paper: paper, role: role, birth: clock, travel: travel, A: A, gain: 0.95, probe: true)
        if let lp = lp, lp.paper == paper { o.P = lp.P; o.attach = lp.attach } else { o.src = agent >= 0 ? nodePos(agent) : nearbySource(A) }
        spawn(o)
        plugFx(sim.paperAngleLocal(paper), clock + travel, 0.75, mixc(WHITE, roleRGB(role), 0.3), 5)
    }

    // ---------------------------------------------------------------- landings (choreography hook)
    // The moment a bundle's heads reach the rail is the beat other modules sync to: the bus gets .plug
    // {paper, agent, plugKind "dispatch"|"ambient"|"probe" (kind 0/1/2), visible (rail point on screen),
    // angle (world), t (sim s), gain, x/y/z (plug point)}; StageBridge.fibersLandings(maxAge) lists the
    // recent ones (newest last). Return bundles end at the node and tethers never "land": not reported.
    private var landings: [Landing] = []
    private static let KIND_DISPATCH = "dispatch", KIND_PROBE = "probe", KIND_AMBIENT = "ambient"
    private func scanLandings() {
        if maxSlotUsed < 0 { return }
        for i in 0...maxSlotUsed {
            guard let s = slots[i], !s.landed else { continue }
            let tl = s.birth + s.travel
            if tl > clock { continue }
            slots[i]!.landed = true
            if clock - tl > 0.5 || s.paper < 0 { continue }   // stale (caught up after a pause)
            let kindI = s.kind == K.DISPATCH ? 0 : (s.probe ? 2 : 1)
            let kindS = kindI == 0 ? FibersModule.KIND_DISPATCH : (kindI == 2 ? FibersModule.KIND_PROBE : FibersModule.KIND_AMBIENT)
            let vis = railVisible(s.endA, 0.02)
            let p3 = s.P.p3
            landings.append(Landing(paper: s.paper, agent: s.agent, kind: kindS, visible: vis, angle: s.endA, t: tl, x: p3.x, y: p3.y, z: p3.z))
            if landings.count > 48 { landings.removeFirst(landings.count - 48) }
            var e = Ev(.plug)
            e.paper = s.paper; e.agent = s.agent; e.plugKind = kindS; e.kind = kindI
            e.visible = vis; e.angle = s.endA; e.t = tl; e.gain = s.gain
            e.x = p3.x; e.y = p3.y; e.z = p3.z
            PL.bus.emit(e)
        }
    }
    /// live bundles with their current head position (world, before the tiny ring-follow bend)
    private func active() -> [FiberHead] {
        var out: [FiberHead] = []
        for case let s? in slots {
            if s.until < clock || s.kind == K.TETHER { continue }
            let sl = clamp((clock - s.birth) / s.travel)
            let h = 0.45 * sl + 0.55 * (1 - pow(1 - sl, 3)) // progress along the path
            out.append(FiberHead(kind: s.kind, agent: s.agent, paper: s.paper, h: h, head: bezAt(s.P, s.kind == K.RETURN ? 1 - h : h), landed: clock >= s.birth + s.travel))
        }
        return out
    }

    // ---------------------------------------------------------------- module
    func setup(_ s: Stage) {
        stage = s
        clock = PL.sim.t
        fiber = InstArray(MAXB * MAXF * IF)
        arc = InstArray(MAXARC * AF)
        spr = InstArray(MAXSPR * SF)
        for i in 0..<(MAXB * MAXF) { fiber.d[i * IF + 12] = -1e6; fiber.d[i * IF + 13] = 1 }
        for i in 0..<MAXARC { arc.d[i * AF + 4] = -1e6; arc.d[i * AF + 7] = 0 }
        for i in 0..<MAXSPR { spr.d[i * SF + 5] = -1e6; spr.d[i * SF + 6] = 0 }
        fiber.dirty(); arc.dirty(); spr.dirty()
        vis.reserveCapacity(WG.SEG)
        landings.reserveCapacity(64)

        PL.bus.on(.dispatch) { [weak self] e in self?.onDispatch(e) }
        PL.bus.on(.land) { [weak self] e in self?.onLand(e) }
        PL.bus.on(.complete) { [weak self] e in self?.onComplete(e) }
        PL.bus.on(.outcome) { [weak self] e in self?.onOutcome(e) }
        PL.bus.on(.select) { [weak self] e in self?.busSel = e.paper >= 0 ? e.paper : -1 }
        PL.bus.on(.hover) { [weak self] e in self?.busHov = e.paper >= 0 ? e.paper : -1 }

        // the first frame is already "in flight": a few bundles mid-travel
        spawnAmbient(clock - 0.55, 2.0, true)
        spawnAmbient(clock - 1.05, 1.6, true)
        spawnAmbient(clock - 0.2, 1.4, false)
        lastDispatch = clock

        StageBridge.fibersLandings = { [weak self] maxAge in
            guard let self = self else { return [] }
            return self.landings.filter { self.clock - $0.t <= maxAge }
        }
        StageBridge.fibersActive = { [weak self] in self?.active() ?? [] }
        StageBridge.fibersRunning = true
        if let n = LaunchArgs.int("fibersSel"), n >= 1, n <= WG.SEG { s.selected = n - 1 }
        ready = true
    }

    func update(_ dt: Double, _ t: Double, _ s: Stage) {
        guard ready else { return }
        let sim = PL.sim!
        clock = sim.t
        // listeners fire inside sim.update with sim.t already advanced, so `clock` stays in sync via the handlers
        let ag = sim.agents
        for i in 0..<12 {
            let a: Agent? = i < ag.count ? ag[i] : nil
            let rate = a?.rate ?? 0
            let working: Double = a?.state == "working" ? 1 : 0
            agentAct[i] = damp(agentAct[i], working * clamp(rate / 2200), 3, dt)
            agentPhase[i] = (agentPhase[i] + dt * (0.22 + 0.32 * clamp(rate / 2300))).truncatingRemainder(dividingBy: 3000)
        }
        // selection / hover (the overlay keeps stage.selected / hover current)
        let sel = paperIdx(s.selected), hov = paperIdx(s.hover)
        if sel != focusSel {
            focusSel = sel
            setSocket(MAXARC - 1, sel, 0.95)
            if sel >= 0 && clock - lastProbe > 0.45 { lastProbe = clock; probe(sel) }
        }
        if hov != focusHov { focusHov = hov; setSocket(MAXARC - 2, hov != sel ? hov : -1, 0.5) }
        if dt <= 0 { return }
        scanLandings()
        // ambient: the stage must never look dead
        if clock - lastDispatch > 2.0 {
            ambientWait -= dt
            if ambientWait <= 0 { spawnAmbient(clock, 1, false); ambientWait = rr(0.9, 1.6) }
        } else { ambientWait = 0 }
        // camera-aware fill: keep 3 (panorama: 4) bundles in flight inside the current shot
        if clock - lastFill > fillGap {
            let want = s.cam.p.vh > 4 ? 4 : 3
            var inView = 0
            for i in 0..<MAXB {
                guard let sl = slots[i] else { continue }
                if sl.kind == K.TETHER || sl.kind == K.RETURN || sl.until < clock || clock > sl.birth + sl.travel + 0.45 { continue }
                if railVisible(sl.endA, 0.02) { inView += 1 }
            }
            if inView < want { spawnAmbient(clock, rr(1.9, 2.4), true); lastFill = clock; fillGap = rr(0.3, 0.75) }
        }
    }

    /// fibers_U for this pass (32 floats)
    private func bindUniforms(_ s: Stage, _ enc: MTLRenderCommandEncoder, trail: Bool) {
        let sim = PL.sim!
        uf[0] = Float(sim.t); uf[1] = Float(sim.ringSpeed); uf[2] = Float(focusSel); uf[3] = Float(focusHov)
        uf[4] = trail ? 1 : 0; uf[5] = trail ? 0.9 : 0
        for i in 0..<12 { uf[8 + i] = Float(agentPhase[i]); uf[20 + i] = Float(agentAct[i]) }
        s.bindCommon(enc)
        uf.withUnsafeBytes { b in
            enc.setVertexBytes(b.baseAddress!, length: b.count, index: 2)
            enc.setFragmentBytes(b.baseAddress!, length: b.count, index: 2)
        }
    }

    func draw(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        guard ready else { return }
        if pSamples != s.sceneSamples || pSpr == nil {
            pSamples = s.sceneSamples
            pSpr = s.pipeline(vs: "fibers_spr_vs", fs: "fibers_spr_fs", blend: .add)
            pFiber = s.pipeline(vs: "fibers_fiber_vs", fs: "fibers_fiber_fs", blend: .add)
            pArc = s.pipeline(vs: "fibers_arc_vs", fs: "fibers_arc_fs", blend: .add)
        }
        bindUniforms(s, enc, trail: false)
        // sprites (glows under everything)
        enc.setRenderPipelineState(pSpr!)
        enc.setVertexBuffer(spr.buffer(MAXSPR * SF), offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: MAXSPR)
        // fibers
        if maxSlotUsed >= 0 {
            let n = (maxSlotUsed + 1) * MAXF
            enc.setRenderPipelineState(pFiber!)
            enc.setVertexBuffer(fiber.buffer(n * IF), offset: 0, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 2 * (SEGS + 1), instanceCount: n)
        }
        // rail arcs
        enc.setRenderPipelineState(pArc!)
        enc.setVertexBuffer(arc.buffer(MAXARC * AF), offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 2 * (ARCN + 1), instanceCount: MAXARC)
    }

    /// long-exposure pass (gl.js contract: decaying half-res trail buffer, additive, same camera). Only the
    /// travelling heads + tether packets: each strip is remapped onto a short window behind its head in the
    /// vertex shader, so this costs a fraction of the main fiber pass.
    func drawTrail(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        guard ready, maxSlotUsed >= 0 else { return }
        if pTrail == nil { pTrail = s.pipeline(vs: "fibers_fiber_vs", fs: "fibers_fiber_fs", blend: .add) }
        bindUniforms(s, enc, trail: true)
        let n = (maxSlotUsed + 1) * MAXF
        enc.setRenderPipelineState(pTrail!)
        enc.setVertexBuffer(fiber.buffer(n * IF), offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 2 * (SEGS + 1), instanceCount: n)
    }
}
