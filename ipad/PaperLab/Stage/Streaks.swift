// =====================================================================
// ARGUS — stage module 'streaks' (order 10), port of js/stage/streaks.js
// The radial fiber-optic light field outside the turntable ("光纤效果").
//
// The field is a skyline of 64 WEDGES, one per paper sector: every streak
// belongs to exactly one paper, its length comes from that paper's
// throughput (smoothed PL.sim.spectrum of its 4 bins + progress), wedges
// have near-flat tops (per-sector block structure, +-6% raggedness, rare
// outliers), thin dark gutters at the sector edges and the paper's pale
// tint (match green / build+validate lavender / review pink).
//
// Layers (all additive, all instanced quads built in the vertex shader,
// nothing is rebuilt per frame — only two tiny float buffers change):
//   wash    one annulus strip: per-angle volumetric light, the glowing slit
//           right outside the outer rail, the VALIDATE refresh beam
//   haze    768 very wide, very faint gaussian streaks (12 per sector)
//   fibers  ~150 hairline fibers reaching R_STREAK1 with slow packets
//   main    7168 thin streaks (0.6–1.6 px): bright heads at the tips,
//           barcode dashes, data packets drifting outward past the tips
//
// Energy budget: line coverage is compensated by the on-screen spacing of
// neighbouring streaks (comp), and every interaction boost (burst, select,
// charge) is scaled by comp too, so dense on-screen regions never sum into
// a white slab. A landing is signalled by sparse marks (heads, packets and a
// dash train racing out of that one sector), not by body gain.
// Depth: line width grows and per-pixel intensity softens toward the
// camera (pseudo depth of field), so tilted shots read as 3D.
//
// Data (per frame, Gfx.shared.frameData; the web build's float textures):
//   spec   256 x float4  r smoothed spectrum (ring-local) g profile b heat a live spectrum
//   paper  4 x 64 float4 row0 landT, outcomeT, outcomeKind, highlight
//                        row1 tint.rgb, tint amount
//                        row2 dispatchT, travel, completeT, heat
//                        row3 throughput v, refresh-beam pass time, progress, landing gain
// Events: plug (fibers: the bundle reaches the rail -> burst + dash train out of that one sector, starting at
//         the exact landing time; dispatch 1 / off-screen rail 0.8 / probe 0.6; ambient bundles don't fire),
//         land (fallback when no plug follows), outcome (pink/green flicker), complete (small echo),
//         dispatch (sector charges up until land), select/hover + PL.stage.selected/hover
// VALIDATE: a refresh beam sweeps the full ring once per phase; each wedge collapses as it passes and
//         regrows to its new length; the ring re-types the card behind it (StageBridge.streaksScan).
// Trails: drawTrail feeds the moving marks (packets, the dash train, a faint echo of the heads) into the
//         long-exposure buffer.
// Time:   everything runs on PL.sim.t (the clock land/outcome events use).
// =====================================================================
import Foundation
import Metal
import simd

private let SEG = 64
private let N_MAIN = 7168
private let HAZE_PER = 12
private let N_HAZE = SEG * HAZE_PER
private let N_FIBER = 152
private let WASH_SEG = 1024

/// one instance record (aI0, aI1, aI2) = Metal streaks_Inst
private struct StreaksInst {
    var i0: SIMD4<Float>   // angle (ring-local), start offset, length factor, width (css px; haze: world)
    var i1: SIMD4<Float>   // brightness, kind (1 primary), hue jitter, seed
    var i2: SIMD4<Float>   // main/haze: local angular density relative to the mean, sector, sector-local position, -
}
/// module uniforms = Metal streaks_U (buffer 2)
private struct StreaksU {
    var simT: Float = 0, r0: Float = 0, r1: Float = 0, gain: Float = 1
    var vh: Float = 0, n: Float = 0, camDist: Float = 4, pad: Float = 0
    var mixv = SIMD4<Float>(1, 1, 1, 1)
    var scan = SIMD4<Float>(0, 0, 0, 0)
}

/* Sector structure shared by the main and haze layers: every paper's wedge has 1-2 flat-topped
   blocks, its own brightness character and a thin gutter at both edges. */
private struct SectorGen {
    var j0 = 0.0, j1 = 0.0, b0 = 0.0, b1 = 0.0, split = -1.0, g0 = 0.0, g1 = 0.0, dens = 0.0
    var bundles: [(u: Double, w: Double, amp: Double)] = []
}
private func genSectors() -> [SectorGen] {
    let R = PL.mulberry32(0x5ec7a1)
    var S: [SectorGen] = []
    for _ in 0..<SEG {
        var s = SectorGen()
        s.split = R() < 0.5 ? 0.3 + 0.4 * R() : -1
        s.j0 = 0.88 + 0.22 * R()               // main block length factor
        s.j1 = 0.7 + 0.38 * R()                // second block (if split)
        s.b0 = 0.8 + 0.35 * R(); s.b1 = 0.65 + 0.45 * R()
        s.g0 = 0.05 + 0.05 * R(); s.g1 = 0.05 + 0.05 * R()   // gutters (sector fraction) at the low / high edge
        s.dens = 0.75 + 0.5 * R()              // relative streak count
        let nb = 1 + Int((R() * 3).rounded(.down))
        for _ in 0..<nb { let u = R(); let w = 0.02 + 0.07 * R(); let amp = 0.5 + 2.2 * R() * R(); s.bundles.append((u, w, amp)) }
        S.append(s)
    }
    return S
}

final class StreaksModule: StageModule {
    let name = "streaks"
    let order = 10
    var wantsTrail: Bool { true }

    // ------------------------------------------------------------ state (st)
    private var landT = [Double](repeating: -1e4, count: SEG)
    private var landG = [Double](repeating: 1, count: SEG)      // gain of the last landing (dispatch 1, off-screen rail 0.8, probe 0.6)
    private var plugT = [Double](repeating: -1e4, count: SEG)   // last 'plug' from fibers (sim t)
    private var landPend = [Double](repeating: -1e4, count: SEG) // sim 'land' still waiting for its fiber to plug in
    private var outT = [Double](repeating: -1e4, count: SEG)
    private var outKind = [Double](repeating: 0, count: SEG)
    private var compT = [Double](repeating: -1e4, count: SEG)
    private var dispT = [Double](repeating: -1e4, count: SEG)
    private var travel = [Double](repeating: 1.4, count: SEG)
    private var hl = [Double](repeating: 0, count: SEG)          // smoothed highlight weight
    private var tint = [Double](repeating: 0, count: SEG * 4)    // smoothed tint rgb + amount
    private var v = [Double](repeating: 0, count: SEG)           // per-paper throughput (drives wedge length + brightness)
    private var secJ = [Double](repeating: 1, count: SEG)        // per-sector mean length jitter (from the generator)
    private var busSel = -1, busHover = -1
    private var spec = [Double](repeating: 0, count: 256)        // temporally smoothed spectrum (lengths glide, never jitter)
    /// VALIDATE refresh beam: world angle a, progress k (0..1 of one revolution), t[i] = sim time it passed paper i
    private let scan = StageBridge.streaksScan

    private var specData = [SIMD4<Float>](repeating: .zero, count: 256)
    private var paperData = [SIMD4<Float>](repeating: .zero, count: SEG * 4)
    /// layer switches + main layer component gains (PL.streaks.layers / PL.streaks.mix): body, heads, packets, dash train
    var layersOn = (wash: true, haze: true, fiber: true, main: true)
    var mix = SIMD4<Float>(1, 1, 1, 1)

    private let SECT = genSectors()
    private var bufMain: MTLBuffer? = nil, bufHaze: MTLBuffer? = nil, bufFiber: MTLBuffer? = nil
    private var countMain = 0, countHaze = 0, countFiber = 0
    // this frame's data buffers (pushed once in encode, shared by the trail + scene passes)
    private var specBuf: (MTLBuffer, Int)? = nil, paperBuf: (MTLBuffer, Int)? = nil
    private var dataFrame = -1
    // cached pipelines (scene pass for a given sample count; trail pass)
    private var pWash: MTLRenderPipelineState? = nil, pHaze: MTLRenderPipelineState? = nil, pFiber: MTLRenderPipelineState? = nil, pMain: MTLRenderPipelineState? = nil
    private var pTrail: MTLRenderPipelineState? = nil
    private var pipesSamples = -1

    /* ================================================================ instance generation */
    private func genMain(_ N: Int) -> [StreaksInst] {
        let R = PL.mulberry32(0x51ea4c)
        // streaks per sector (proportional to its density), placed by inverse CDF of an in-sector bundle profile
        var dsum = 0.0; for s in SECT { dsum += s.dens }
        var counts = SECT.map { Int((Double(N) * $0.dens / dsum).rounded(.down)) }
        var rest = N - counts.reduce(0, +)
        var kk = 0
        while rest > 0 { counts[kk] += 1; kk = (kk + 7) % SEG; rest -= 1 }
        var out = [Float](repeating: 0, count: N * 12)
        let M = 96
        var prof = [Double](repeating: 0, count: M), cdf = [Double](repeating: 0, count: M + 1)
        let secW = TAU / Double(SEG)
        let meanDensity = Double(N) / TAU             // streaks per radian, field average
        var jsum = [Double](repeating: 0, count: SEG), jn = [Double](repeating: 0, count: SEG)
        var n = 0
        for k in 0..<SEG {
            let s = SECT[k]
            let span = 1 - s.g0 - s.g1
            for i in 0..<M {
                let u = (Double(i) + 0.5) / Double(M)
                var vv = 1.0
                for b in s.bundles { let z = (u - b.u) / b.w; vv += b.amp * exp(-z * z) }
                prof[i] = vv
                cdf[i + 1] = cdf[i] + vv
            }
            let tot = cdf[M]
            func inv(_ q: Double) -> Double {
                let t = q * tot; var lo = 0, hi = M
                while hi - lo > 1 { let mid = (lo + hi) >> 1; if cdf[mid] <= t { lo = mid } else { hi = mid } }
                return (Double(lo) + clamp((t - cdf[lo]) / max(1e-9, cdf[lo + 1] - cdf[lo]))) / Double(M)
            }
            let cnt = counts[k]
            for i in 0..<cnt {
                let q = clamp((Double(i) + 0.5 + (R() - 0.5) * 0.9) / Double(cnt), 0, 0.999999)
                let uc = inv(q)                                  // 0..1 inside the lit part of the sector
                let us = s.g0 + span * uc                        // 0..1 across the whole sector
                let ang = (Double(k) + us) * secW
                let blk = s.split > 0 && uc > s.split
                // length: flat block top, +-6% raggedness, ~5% outliers
                var lenF = (blk ? s.j1 : s.j0) * (0.94 + 0.12 * R())
                let o = R()
                if o < 0.025 { lenF *= 1.12 + 0.22 * R() }
                else if o < 0.05 { lenF *= 0.35 + 0.4 * R() }
                lenF = min(1.3, lenF)
                jsum[k] += lenF; jn[k] += 1
                let primary = R() < 0.3
                var bright = primary ? 0.6 + 0.4 * R() : 0.18 + 0.26 * pow(R(), 1.3)
                bright *= blk ? s.b1 : s.b0
                if R() < 0.03 { bright = 1.3 }
                let rOff = R() < 0.06 ? 0.01 + 0.11 * R() * R() : 0.0006 + 0.0035 * R()
                var width = primary ? 0.85 + 0.45 * R() : 0.6 + 0.4 * R()
                if R() < 0.03 { width = 1.6 }
                // local density (streaks per radian here) relative to the field mean: drives coverage compensation
                let local = (Double(cnt) / (span * secW)) * (prof[min(M - 1, Int((uc * Double(M)).rounded(.down)))] / (tot / Double(M)))
                let r = n * 12
                let h0 = R(), h1 = R()
                let rec: [Double] = [ang, rOff, lenF, width, bright, primary ? 1 : 0, h0, h1, local / meanDensity, Double(k), us, 0]
                for j in 0..<12 { out[r + j] = Float(rec[j]) }
                n += 1
            }
        }
        for k in 0..<SEG { secJ[k] = jn[k] > 0 ? jsum[k] / jn[k] : 1 }
        // shuffle records so any prefix is a uniform subsample (panorama LOD draws a prefix)
        var i = N - 1
        while i > 0 {
            let j = Int((R() * Double(i + 1)).rounded(.down))
            for c in 0..<12 { out.swapAt(i * 12 + c, j * 12 + c) }
            i -= 1
        }
        return StreaksModule.pack(out, N)
    }
    private func genHaze() -> [StreaksInst] {
        let R = PL.mulberry32(0xa11ce5)
        var out = [Float](repeating: 0, count: N_HAZE * 12)
        var n = 0
        for k in 0..<SEG {
            let s = SECT[k]
            for i in 0..<HAZE_PER {
                let us = s.g0 + (1 - s.g0 - s.g1) * ((Double(i) + 0.5 + (R() - 0.5) * 0.8) / Double(HAZE_PER))
                let r = n * 12
                out[r] = Float((Double(k) + us) * (TAU / Double(SEG)))
                out[r + 1] = Float(0.002 + 0.01 * R())
                out[r + 2] = Float((s.split > 0 && us > s.split ? s.j1 : s.j0) * (0.6 + 0.45 * R()))
                out[r + 3] = Float(0.012 + 0.04 * R() * R())   // world width (converted to 6–24 px)
                out[r + 4] = Float((0.45 + 0.55 * R()) * s.b0)
                out[r + 5] = 0; out[r + 6] = Float(R()); out[r + 7] = Float(R())
                out[r + 8] = 1; out[r + 9] = Float(k); out[r + 10] = Float(us); out[r + 11] = 0
                n += 1
            }
        }
        return StreaksModule.pack(out, N_HAZE)
    }
    private func genFibers(_ N: Int) -> [StreaksInst] {
        let R = PL.mulberry32(0xf1be55)
        var out = [Float](repeating: 0, count: N * 12)
        for i in 0..<N {
            let k = i * 12
            out[k] = Float(R() * TAU)
            out[k + 1] = Float(0.01 + 0.5 * R() * R())
            out[k + 2] = Float(0.92 + 0.22 * R())            // fraction of the remaining field (reaches R_STREAK1)
            out[k + 3] = Float(0.5 + 0.35 * R())
            out[k + 4] = Float(0.35 + 0.65 * R())
            out[k + 5] = 0; out[k + 6] = Float(R()); out[k + 7] = Float(R())
            out[k + 8] = 0; out[k + 9] = 0; out[k + 10] = 0; out[k + 11] = 1   // (no aI2 in the web layout: GL default 0,0,0,1)
        }
        return StreaksModule.pack(out, N)
    }
    private static func pack(_ f: [Float], _ n: Int) -> [StreaksInst] {
        (0..<n).map { i in
            let r = i * 12
            return StreaksInst(i0: SIMD4(f[r], f[r + 1], f[r + 2], f[r + 3]), i1: SIMD4(f[r + 4], f[r + 5], f[r + 6], f[r + 7]), i2: SIMD4(f[r + 8], f[r + 9], f[r + 10], f[r + 11]))
        }
    }
    private static func makeBuffer(_ a: [StreaksInst], _ label: String) -> MTLBuffer? {
        let b = Gfx.shared.device.makeBuffer(bytes: a, length: max(1, a.count) * MemoryLayout<StreaksInst>.stride, options: .storageModeShared)
        b?.label = label
        return b
    }

    /* ================================================================ data -> buffers */
    private static func normTint(_ c: SIMD3<Float>) -> SIMD3<Double> {
        let d = SIMD3<Double>(Double(c.x), Double(c.y), Double(c.z))
        let l = 0.2126 * d.x + 0.7152 * d.y + 0.0722 * d.z
        return d / l
    }
    private let TN: [SIMD3<Double>] = [SIMD3(1, 1, 1), StreaksModule.normTint(PL.hexToRgb("#e9a5b0")), StreaksModule.normTint(PL.hexToRgb("#a9dbc0")),
                                       StreaksModule.normTint(PL.hexToRgb("#bab4ec")), StreaksModule.normTint(PL.hexToRgb("#e8cb98"))]

    /// data-driven pale tint per paper wedge: explicit hue > result > stage
    private func paperTint(_ p: Paper) -> (Int, Double) {
        if p.hue > 0 { return (p.hue, 0.42) }
        if p.result == "review" { return (1, 0.34) }
        if p.result == "match" { return (2, 0.28) }
        if p.status == "build" { return (3, 0.28) }
        if p.status == "validate" { return (3, 0.24) }
        return (0, 0)
    }
    /// wedge length fraction for throughput v (the shader's lenK)
    @inline(__always) private func LEN_K(_ v: Double) -> Double { 0.34 + 0.66 * pow(clamp(v, 0, 1.4), 0.8) }
    /* a paper's throughput: its 4 smoothed spectrum bins (activity x skyline) plus a little progress */
    @inline(__always) private func throughput(_ i: Int, _ p: Paper) -> Double {
        let k = i * 4
        let m = (spec[k] + spec[k + 1] + spec[k + 2] + spec[k + 3]) * 0.25 * 1.45
        return min(1.45, 0.9 * m + 0.12 * clamp(p.progress))
    }
    /// paper under the pointer over the field (the web fallback hover when stage.hover isn't set; never used while
    /// the stage runs, kept for fidelity)
    private func pointerPaper(_ s: Stage) -> Int {
        let pt = s.pointer
        if !pt.inside || pt.down { return -1 }
        guard let w = s.unproject(pt.x, pt.y) else { return -1 }
        let r = hypot(w.x, w.y)
        if r < PL.WORLD.R_STREAK0 || r > PL.WORLD.R_STREAK1 * 0.92 { return -1 }
        return PL.sim.paperAtAngle(atan2(w.y, w.x))
    }
    private static func idx(_ e: Ev) -> Int { e.paper >= 0 && e.paper < SEG ? e.paper : -1 }

    /** start a landing beat (burst + dash train) on paper p at sim time t; a stronger landing still in its
        rise is never weakened by a later, weaker one (e.g. a probe right after a dispatch) */
    private func fireLanding(_ p: Int, _ t: Double, _ g: Double) {
        let age = PL.sim.t - landT[p]
        if age >= 0 && age < 0.6 && landG[p] > g { return }
        landT[p] = t; landG[p] = clamp(g, 0, 1.5)
    }

    /* VALIDATE: one clockwise revolution of the refresh beam per phase, starting at screen-up */
    private func updateScan(_ stage: Stage, _ rdt: Double) {
        let sim = PL.sim!
        let active = sim.phase == 3
        if active && !scan.on {
            scan.on = true
            for i in 0..<SEG { scan.passed[i] = false }
            let roll = stage.autopilot ? stage.cam.goal.roll : stage.cam.p.roll
            scan.a0 = atan2(cos(roll), -sin(roll))
        } else if !active { scan.on = false }
        let u = sim.phaseT.isFinite ? sim.phaseT : 0
        scan.k = active ? clamp((u - 0.12) / 0.82) : (scan.k > 0 ? 1 : 0)
        scan.a = scan.a0 - TAU * scan.k
        let want: Double = active && u > 0.1 && scan.k < 1 ? 1 : 0
        scan.fade = damp(scan.fade, want, want > 0 ? 6 : 2.5, rdt)
        if active && scan.k > 0 {
            for i in 0..<SEG {
                if scan.passed[i] { continue }
                if wrapAngle(scan.a0 - sim.paperAngle(i)) <= TAU * scan.k { scan.passed[i] = true; scan.t[i] = sim.t }
            }
        }
    }

    private func updateData(_ dt: Double, _ simDt: Double, _ stage: Stage) {
        let sim = PL.sim!
        let ks = 1 - exp(-simDt * 1.8)
        for b in 0..<256 {
            spec[b] += (sim.spectrum[b] - spec[b]) * ks
            specData[b] = SIMD4(Float(spec[b]), Float(sim.profile[b]), Float(min(2, sim.heat[b >> 2])), Float(sim.spectrum[b]))
        }
        // a sim 'land' whose fiber never plugged in (pool full / no fibers module): fire it late rather than never
        for i in 0..<SEG {
            if landPend[i] > -1e3 && sim.t - landPend[i] > 0.15 { landPend[i] = -1e4; fireLanding(i, sim.t, 0.8) }
        }
        // selection: PL.stage.selected is the single source of truth (PL.selected() falls back to the bus only
        // when the stage isn't running); hover is transient. (The web's pointer-over-the-field hover only runs
        // when stage.hover is not an integer, i.e. never once the stage exists.)
        let sel = PL.selected()
        let hov = PL.hovered()
        let kd = 1 - exp(-dt * 7)
        let kt = 1 - exp(-dt * 1.5)
        for i in 0..<SEG {
            let p = sim.papers[i]
            let tgt: Double = i == sel ? 1 : i == hov ? 0.6 : 0
            hl[i] += (tgt - hl[i]) * kd
            let (h, amt) = paperTint(p)
            let c = TN[h]
            let tk = i * 4
            tint[tk] += (c.x - tint[tk]) * kt
            tint[tk + 1] += (c.y - tint[tk + 1]) * kt
            tint[tk + 2] += (c.z - tint[tk + 2]) * kt
            tint[tk + 3] += (amt - tint[tk + 3]) * kt
            v[i] = throughput(i, p)
            paperData[i] = SIMD4(Float(landT[i]), Float(outT[i]), Float(outKind[i]), Float(hl[i]))
            paperData[SEG + i] = SIMD4(Float(tint[tk]), Float(tint[tk + 1]), Float(tint[tk + 2]), Float(tint[tk + 3]))
            paperData[2 * SEG + i] = SIMD4(Float(dispT[i]), Float(travel[i]), Float(compT[i]), Float(sim.heat[i]))
            paperData[3 * SEG + i] = SIMD4(Float(v[i]), Float(scan.t[i]), Float(p.progress), Float(landG[i]))
        }
    }

    private func uniforms(_ s: Stage, n: Int) -> StreaksU {
        var u = StreaksU()
        let vh = s.cam.p.vh
        u.simT = Float(PL.sim.t)
        u.r0 = Float(PL.WORLD.R_STREAK0); u.r1 = Float(PL.WORLD.R_STREAK1)
        u.vh = Float(vh)
        u.camDist = Float(s.cam.dist > 0 ? s.cam.dist : 4)
        u.gain = Float(1.0 - 0.15 * smooth(2.6, 6.2, vh))
        u.n = Float(n)
        u.mixv = mix
        u.scan = SIMD4(Float(scan.fade), Float(scan.a), Float(scan.k), 0)
        return u
    }
    /* far zoom: lines are sub-pixel apart, so a uniform prefix carries the same image for less fill */
    private func mainCount(_ s: Stage) -> Int { iround(Double(countMain) * (1 - 0.45 * smooth(3.2, 5.8, s.cam.p.vh))) }

    /* ================================================================ module */
    func setup(_ s: Stage) {
        let main = genMain(N_MAIN)
        bufMain = StreaksModule.makeBuffer(main, "streaks main"); countMain = main.count
        let haze = genHaze()
        bufHaze = StreaksModule.makeBuffer(haze, "streaks haze"); countHaze = haze.count
        let fib = genFibers(N_FIBER)
        bufFiber = StreaksModule.makeBuffer(fib, "streaks fibers"); countFiber = fib.count
        // initial state without a fade-in
        for b in 0..<256 { spec[b] = PL.sim.spectrum[b] }
        for i in 0..<SEG {
            let (h, amt) = paperTint(PL.sim.papers[i])
            let c = TN[h]
            tint[i * 4] = c.x; tint[i * 4 + 1] = c.y; tint[i * 4 + 2] = c.z; tint[i * 4 + 3] = amt
        }
        // landing beat: the dash train starts the instant the fiber bundle plugs into the rail ('plug' from
        // fibers, exact landing time e.t). The sim's 'land' is only a fallback for a dispatch whose bundle
        // never reports (no fibers module, or its pool was full): it fires if no plug follows within 0.15 s.
        PL.bus.on(.plug) { [weak self] e in
            guard let self = self, e.paper >= 0 && e.paper < SEG else { return }
            let p = e.paper
            let t = e.t != 0 ? e.t : PL.sim.t
            let g = e.gain != 0 ? e.gain : 1
            if e.plugKind == "dispatch" { self.fireLanding(p, t, g * (e.visible ? 1 : 0.8)) }
            else if e.plugKind == "probe" { self.fireLanding(p, t, 0.6 * g) }
            else { return }   // ambient bundles: plug flash only, so the trains stay a sparse, readable signal
            self.plugT[p] = PL.sim.t; self.landPend[p] = -1e4
        }
        PL.bus.on(.land) { [weak self] e in
            guard let self = self, e.paper >= 0 && e.paper < SEG else { return }
            if !StageBridge.fibersRunning { self.fireLanding(e.paper, PL.sim.t, 1); return }
            if PL.sim.t - self.plugT[e.paper] > 0.3 { self.landPend[e.paper] = PL.sim.t }
        }
        PL.bus.on(.outcome) { [weak self] e in
            guard let self = self, e.paper >= 0 && e.paper < SEG else { return }
            self.outT[e.paper] = PL.sim.t; self.outKind[e.paper] = e.result == "review" ? 1 : 0
        }
        PL.bus.on(.complete) { [weak self] e in
            guard let self = self, e.paper >= 0 && e.paper < SEG else { return }
            self.compT[e.paper] = PL.sim.t
        }
        PL.bus.on(.dispatch) { [weak self] e in
            guard let self = self, e.paper >= 0 && e.paper < SEG else { return }
            self.dispT[e.paper] = PL.sim.t; self.travel[e.paper] = e.travel != 0 ? e.travel : 1.4
        }
        PL.bus.on(.select) { [weak self] e in self?.busSel = StreaksModule.idx(e) }
        PL.bus.on(.hover) { [weak self] e in self?.busHover = StreaksModule.idx(e) }
        // PL.streaks
        StageBridge.streaksRunning = true
        // debug: fire a synthetic landing beat (paper, age, gain)
        StageBridge.streaksBurst = { [weak self] p, age, gain in
            guard let self = self, p >= 0 && p < SEG else { return }
            self.landT[p] = PL.sim.t - age; self.landG[p] = gain
        }
        /// world radius of paper i's wedge tip right now (for callout anchors)
        StageBridge.streaksTip = { [weak self] iIn in
            guard let self = self else { return PL.WORLD.R_STREAK1 }
            let i = ((iIn % SEG) + SEG) % SEG
            let Lm = PL.WORLD.R_STREAK1 - PL.WORLD.R_STREAK0
            return PL.WORLD.R_STREAK0 + min(Lm + 0.3, Lm * self.LEN_K(self.v[i]) * self.secJ[i])
        }
    }

    func update(_ dt: Double, _ t: Double, _ s: Stage) {
        // (the web swaps PL.time.dt / rdt to the stage frame's values while modules run: s.lastRdt / dt here)
        let rdt = s.lastRdt > 0 ? s.lastRdt : (dt > 0 ? dt : 1.0 / 60)
        updateScan(s, rdt)
        updateData(rdt, dt, s)
    }

    func encode(_ s: Stage, _ cb: MTLCommandBuffer) { pushData() }
    private func pushData() {
        let f = Gfx.shared.frameNumber
        if dataFrame == f && specBuf != nil { return }
        specBuf = Gfx.shared.frameData(specData)
        paperBuf = Gfx.shared.frameData(paperData)
        dataFrame = f
    }

    private func ensurePipelines(_ s: Stage) {
        if pipesSamples == s.sceneSamples && pMain != nil { return }
        pWash = s.pipeline(vs: "streaks_wash_vs", fs: "streaks_wash_fs", blend: .add)
        pHaze = s.pipeline(vs: "streaks_haze_vs", fs: "streaks_haze_fs", blend: .add)
        pFiber = s.pipeline(vs: "streaks_fiber_vs", fs: "streaks_fiber_fs", blend: .add)
        pMain = s.pipeline(vs: "streaks_main_vs", fs: "streaks_main_fs", blend: .add)
        pipesSamples = s.sceneSamples
    }
    @inline(__always) private func bind(_ enc: MTLRenderCommandEncoder, _ s: Stage, _ pipe: MTLRenderPipelineState, _ inst: MTLBuffer?, _ u: inout StreaksU) {
        enc.setRenderPipelineState(pipe)
        s.bindCommon(enc)
        if let b = inst { enc.setVertexBuffer(b, offset: 0, index: 0) }
        enc.setVertexBytes(&u, length: MemoryLayout<StreaksU>.stride, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<StreaksU>.stride, index: 2)
        if let d = specBuf { enc.setVertexBuffer(d.0, offset: d.1, index: 3); enc.setFragmentBuffer(d.0, offset: d.1, index: 3) }
        if let d = paperBuf { enc.setVertexBuffer(d.0, offset: d.1, index: 4); enc.setFragmentBuffer(d.0, offset: d.1, index: 4) }
    }

    private func debugAblate(_ s: Stage) {
        guard Stage.ablateLayers else { return }
        let ph = Int(PL.time.real / Stage.ablatePeriod) % 5
        layersOn = (wash: ph != 1, haze: ph != 2, fiber: ph != 3, main: ph != 4)
        s.ablated = ["", "wash", "haze", "fiber", "main"][ph]
    }
    func draw(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        debugAblate(s)
        pushData()
        ensurePipelines(s)
        // 1. wash
        if layersOn.wash, let p = pWash {
            var u = uniforms(s, n: 0)
            bind(enc, s, p, nil, &u)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: (WASH_SEG + 1) * 2)
        }
        // 2. haze
        if layersOn.haze, let p = pHaze, countHaze > 0 {
            var u = uniforms(s, n: N_HAZE)
            bind(enc, s, p, bufHaze, &u)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: countHaze)
        }
        // 3. long fibers
        if layersOn.fiber, let p = pFiber, countFiber > 0 {
            var u = uniforms(s, n: N_FIBER)
            bind(enc, s, p, bufFiber, &u)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: countFiber)
        }
        // 4. main streaks
        if layersOn.main, let p = pMain {
            let n = mainCount(s)
            if n > 0 {
                var u = uniforms(s, n: n)
                bind(enc, s, p, bufMain, &u)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: n)
            }
        }
    }

    /* long-exposure buffer (trail contract): moving marks only, additive, same camera */
    func drawTrail(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        if !layersOn.main { return }
        pushData()
        if pTrail == nil { pTrail = s.pipeline(vs: "streaks_main_vs", fs: "streaks_trail_fs", blend: .add) }
        guard let p = pTrail else { return }
        let n = mainCount(s)
        if n <= 0 { return }
        var u = uniforms(s, n: n)
        bind(enc, s, p, bufMain, &u)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: n)
    }
}
