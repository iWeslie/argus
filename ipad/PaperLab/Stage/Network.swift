// =====================================================================
// ARGUS (iPad) — stage module 'network' (order 20), port of js/stage/network.js
// The neural-network web that fills the turntable's interior.
//
// Draw layers (all additive light, HDR):
//   1. haze     faint luminous lens + glow at the web's hubs
//   2. web      ~1950 long hairline curves evaluated on the GPU (instanced strips):
//               rim-to-rim chords, rays, hub chords (denser brighter knots), large-radius
//               arcs, tilted 3D orbits, rim-concentric arcs. Differential slow drift
//               (parallax), depth cue, rare travelling glints. LOD by on-screen density.
//   3. edges    a TRUE layered network 16-24-32-40-40-32-24-12 placed in 3D, sparse
//               weighted Bézier synapses (negative weights dashed). Comets run along them:
//                 dispatch {agent}  forward pass converging on output node `agent`
//                 complete {agent}  faint backward (gradient) pass, green = matched, pink = review
//                 phase             a full layer-by-layer sweep
//                 ambient           continuous low chatter
//   4. markers  tiny squares / dots / ringlets scattered in the volume
//   5. heads    bright travelling dots at every comet head
//   6. nodes    input = squares, hidden = rings sized by activation, output = double
//               rings with the agent's live progress arc in its role colour
//   7. labels   layer tags along their rows + agent tags (close zoom only; canvas text atlas)
//   8. hover    nearest node under the pointer (close zoom): reticle, neighbour rings,
//               flowing synapses, live readout card
//   9. trace    the selected / hovered paper's route: input token -> strongest synapse chain
//               -> its agent's output node; draws in layer by layer, carries a current,
//               readout card at the first on-screen hop, re-pulses every 2.6 s.
// Time base: PL.sim.t (sim seconds; freezes on pause).
// Exports StageBridge.networkOutputNode / networkPassDuration / networkRunning.
// =====================================================================
import Foundation
import Metal
import simd

// ================================================================ constants
private let RD = 0.992                                     // everything lives inside this xy radius (inner rail = 1.0)
private let LAYERS = [16, 24, 32, 40, 40, 32, 24, 12]      // output layer = one node per agent
private let NL = LAYERS.count
private let LAYER_TAG = ["INPUT", "EMBED", "DENSE", "ATTN", "ATTN", "DENSE", "PROJ", "ROUTE"]
private let LAYER_FN = ["TOK", "GELU", "GELU", "QK·V", "QK·V", "GELU", "TANH", "SOFTMAX"]
private let FLOW = 1.95          // world angle toward which the forward pass flows (output side)
private let FOCUS = 1.34         // layer rows bend about a focus just behind the input side
private let X0 = -0.62, X1 = 0.8 // row apex positions along the flow axis (input .. output)
private let STEP = 0.1           // forward pass: seconds per layer

// palette slots
private let P_WHITE = 0, P_PINK = 1, P_GREEN = 2, P_LAV = 3, P_READ = 5, P_BUILD = 6, P_UI = 7
private func roleP(_ role: String) -> Int? {
    switch role { case "read": return P_READ; case "build": return P_BUILD; case "review": return P_PINK; case "UI": return P_UI; default: return nil }
}

// ================================================================ shared shape + drift (CPU mirror of the shader)
/// lens envelope: z collapses to 0 at the rim so the web is anchored to the inner rail
@inline(__always) private func shapeP(_ p: SIMD3<Double>) -> SIMD3<Double> {
    let q = (p.x * p.x + p.y * p.y) / (RD * RD)
    return SIMD3(p.x, p.y, p.z * sqrt(max(0, 1 - q)))
}
/// very slow z-rotation (bounded, so camera shots keep their framing) + tiny wobble
@inline(__always) private func driftParams(_ t: Double) -> (th: Double, rx: Double, ry: Double) {
    (0.30 * (sin(t * 0.0105 + 0.4) - sin(0.4)) + 0.07 * (sin(t * 0.029 + 2.1) - sin(2.1)),
     0.045 * sin(t * 0.071 + 0.3),
     0.036 * sin(t * 0.053 + 1.7))
}
/// Rz(th) * Rx(rx) * Ry(ry)
private func driftMatrix(_ t: Double) -> simd_double3x3 {
    let d = driftParams(t)
    let cz = cos(d.th), sz = sin(d.th), cx = cos(d.rx), sx = sin(d.rx), cy = cos(d.ry), sy = sin(d.ry)
    // A = Rx * Ry (row-major rows)
    let a00 = cy, a01 = 0.0, a02 = sy
    let a10 = sx * sy, a11 = cx, a12 = -sx * cy
    let a20 = -cx * sy, a21 = sx, a22 = cx * cy
    // M = Rz * A
    let m00 = cz * a00 - sz * a10, m01 = cz * a01 - sz * a11, m02 = cz * a02 - sz * a12
    let m10 = sz * a00 + cz * a10, m11 = sz * a01 + cz * a11, m12 = sz * a02 + cz * a12
    return simd_double3x3(columns: (SIMD3(m00, m10, a20), SIMD3(m01, m11, a21), SIMD3(m02, m12, a22)))
}

// ================================================================ layout types
private struct NNode {
    var id: Int, layer: Int, i: Int, s: Double
    var p: SIMD3<Double>            // raw, before lens + drift
    var kind: Int                   // 0 in / 1 hidden / 2 out
    var agent: Int, seed: Double
    var fw: SIMD2<Double>           // row focus (world)
    var tan: SIMD2<Double>          // row tangent (world)
}
private struct NLayer { var index: Int, size: Int, start: Int, nodes: [Int], fw: SIMD2<Double>, R: Double }
private struct NEdge {
    var id: Int, a: Int, b: Int, w: Double, neg: Bool, layer: Int
    var c0 = SIMD3<Double>(), c1 = SIMD3<Double>(), c2 = SIMD3<Double>(), c3 = SIMD3<Double>()
    var len = 0.0
}
// GPU layouts (mirrors of network_Curve / network_Node / network_Label in Network.metal)
private struct GCurve { var A: SIMD4<Float>, B: SIMD4<Float>, C: SIMD4<Float>, D: SIMD4<Float>, E: SIMD4<Float>, F: SIMD4<Float> }
private struct GNode { var pos: SIMD4<Float>, info: SIMD4<Float>, misc: SIMD4<Float> }
private struct GLabel { var anchor: SIMD4<Float>, dir: SIMD4<Float>, rect: SIMD4<Float>, geo: SIMD4<Float>, info: SIMD4<Float> }
private struct GDraw { var a: SIMD4<Float>, b: SIMD4<Float> }   // (seg, width, keep, raw), (labelA, 0, 0, 0)

@inline(__always) private func f4(_ p: SIMD3<Double>, _ w: Double) -> SIMD4<Float> { SIMD4(Float(p.x), Float(p.y), Float(p.z), Float(w)) }
@inline(__always) private func f4(_ x: Double, _ y: Double, _ z: Double, _ w: Double) -> SIMD4<Float> { SIMD4(Float(x), Float(y), Float(z), Float(w)) }

/// contiguous range [lo, hi] around φ = 0 of the circle C + R(cos φ, sin φ) that stays inside rLim
private func rowRange(_ cx: Double, _ cy: Double, _ R: Double, _ rLim: Double) -> (Double, Double) {
    func inside(_ ph: Double) -> Bool { hypot(cx + R * cos(ph), cy + R * sin(ph)) < rLim }
    let st = 0.004
    var hi = 0.0, lo = 0.0
    while hi < Double.pi && inside(hi + st) { hi += st }
    while lo > -Double.pi && inside(lo - st) { lo -= st }
    return (lo, hi)
}

private struct NetLayout { var nodes: [NNode] = []; var layers: [NLayer] = []; var edges: [NEdge] = []; var edgesIn: [[Int]] = []; var edgesOut: [[Int]] = [] }

/// network layout (pure CPU, seeded exactly like the web build)
private func buildLayout() -> NetLayout {
    var L = NetLayout()
    let rng = PL.mulberry32(0x4e3757)
    let cf = cos(FLOW), sf = sin(FLOW)
    func toWorld(_ lx: Double, _ ly: Double) -> SIMD2<Double> { SIMD2(lx * cf - ly * sf, lx * sf + ly * cf) }
    for k in 0..<NL {
        let n = LAYERS[k]
        let inner = k > 0 && k < NL - 1
        let xk = X0 + Double(k) * ((X1 - X0) / Double(NL - 1)) + (inner ? (rng() - 0.5) * 0.05 : 0)
        // every row bends about its own focus, so the rows fan and breathe instead of stacking as ruled stripes
        let fx = -FOCUS + (inner ? (rng() - 0.5) * 0.26 : 0)
        let fy = (rng() - 0.5) * 0.22
        let Rk = xk - fx
        let (lo, hi) = rowRange(fx, fy, Rk, 0.875)
        let span = k == 0 ? 0.82 : k == NL - 1 ? 0.6 : 0.9
        let zk = 0.32 * sin(Double.pi * (Double(k) + 0.5) / Double(NL)) - 0.1
        let tilt = (rng() - 0.5) * 0.22
        let fw = toWorld(fx, fy)
        var layer = NLayer(index: k, size: n, start: L.nodes.count, nodes: [], fw: fw, R: Rk)
        for i in 0..<n {
            let s = n == 1 ? 0 : (Double(i) / Double(n - 1)) * 2 - 1
            // hand-placed, not ruled: jitter along / across the arc (the labelled output row stays nearly even)
            let jk = k == NL - 1 ? 0.3 : 1
            let phi = (s < 0 ? -s * lo : s * hi) * span + (rng() - 0.5) * 0.04 * jk / Rk
            let R = Rk + (rng() - 0.5) * 0.03 * jk
            let w = toWorld(fx + R * cos(phi), fy + R * sin(phi))
            let z = zk + tilt * s + (rng() - 0.5) * 0.03
            let seed = rng()
            let node = NNode(id: L.nodes.count, layer: k, i: i, s: s, p: SIMD3(w.x, w.y, z), kind: k == 0 ? 0 : k == NL - 1 ? 2 : 1,
                             agent: k == NL - 1 ? i : -1, seed: seed, fw: fw, tan: toWorld(-sin(phi), cos(phi)))
            L.nodes.append(node); layer.nodes.append(node.id)
        }
        L.layers.append(layer)
    }
    L.edgesIn = Array(repeating: [], count: L.nodes.count)
    L.edgesOut = Array(repeating: [], count: L.nodes.count)
    func addEdge(_ a: Int, _ b: Int, _ w: Double) {
        for e in L.edgesOut[a] where L.edges[e].b == b { return }
        let e = NEdge(id: L.edges.count, a: a, b: b, w: w, neg: rng() < 0.17, layer: L.nodes[a].layer)
        L.edges.append(e); L.edgesOut[a].append(e.id); L.edgesIn[b].append(e.id)
    }
    /// stable sort of ids by |s - s0| (JS Array.sort is stable)
    func sortedBy(_ ids: [Int], _ s0: Double) -> [Int] {
        ids.enumerated().sorted { x, y in
            let dx = abs(L.nodes[x.element].s - s0), dy = abs(L.nodes[y.element].s - s0)
            return dx != dy ? dx < dy : x.offset < y.offset
        }.map { $0.element }
    }
    for k in 0..<(NL - 1) {
        let A = L.layers[k], B = L.layers[k + 1]
        for ai in A.nodes {
            let a = L.nodes[ai]
            let cands = sortedBy(B.nodes, a.s)
            let m = 2 + Int((rng() * 2.4).rounded(.down))
            for _ in 0..<m {
                let pi = min(cands.count - 1, Int((pow(rng(), 1.5) * Double(min(7, cands.count))).rounded(.down)))
                let w = 0.22 + 0.78 * pow(rng(), 0.8)
                addEdge(ai, cands[pi], w)
            }
            if rng() < 0.14 {
                let b = B.nodes[Int((rng() * Double(B.size)).rounded(.down))]
                let w = 0.12 + 0.35 * rng()
                addEdge(ai, b, w)
            }
        }
        // guarantee fan-in (output nodes need several predecessors for a convincing convergence)
        for bi in B.nodes {
            let b = L.nodes[bi]
            let want = k + 1 == NL - 1 ? 5 : 2
            if L.edgesIn[bi].count >= want { continue }
            let cands = sortedBy(A.nodes, b.s)
            var j = 0
            while j < cands.count && L.edgesIn[bi].count < want { addEdge(cands[j], bi, 0.3 + 0.6 * rng()); j += 1 }
        }
    }
    // gently curved cubic Béziers that leave/enter each node along the flow (radial from its row's focus)
    for i in 0..<L.edges.count {
        let e = L.edges[i]
        let a = L.nodes[e.a].p, b = L.nodes[e.b].p, fa = L.nodes[e.a].fw, fb = L.nodes[e.b].fw
        let dax = a.x - fa.x, day = a.y - fa.y, la = hypot(dax, day)
        let dbx = b.x - fb.x, dby = b.y - fb.y, lb = hypot(dbx, dby)
        let g = hypot(b.x - a.x, b.y - a.y) * 0.42
        let lift = (rng() - 0.5) * 0.06
        L.edges[i].c0 = a
        L.edges[i].c1 = SIMD3(a.x + dax / la * g, a.y + day / la * g, a.z + lift)
        L.edges[i].c2 = SIMD3(b.x - dbx / lb * g, b.y - dby / lb * g, b.z + lift)
        L.edges[i].c3 = b
        L.edges[i].len = hypot(b.x - a.x, b.y - a.y)
    }
    return L
}

// ================================================================ web generation
private struct NetHub { var x: Double, y: Double, rad: Double, w: Double }

private func buildWeb() -> (bz: [GCurve], arc: [GCurve], el: [GCurve], hubs: [NetHub]) {
    let r = PL.mulberry32(0x77eb11)
    var bz: [GCurve] = [], arc: [GCurve] = [], el: [GCurve] = []   // Béziers, large-radius arcs (fewer segments), orbits
    var hubs: [NetHub] = []
    func alphaW(_ k: Double = 1) -> Double { (0.05 + 0.22 * pow(r(), 1.5)) * k }
    func widthW() -> Double { 0.55 + 0.45 * r() }
    func driftF() -> Double { 0.6 + 0.8 * r() }
    func glint() -> Double { r() < 0.075 ? 0.45 + 0.55 * r() : 0 }
    func zr(_ a: Double) -> Double { (r() - 0.5) * 2 * a }
    func bez(_ p0: SIMD3<Double>, _ p3: SIMD3<Double>, _ bow: Double, _ z1: Double, _ z2: Double, _ alpha: Double, _ width: Double) {
        let dx = p3.x - p0.x, dy = p3.y - p0.y
        var L = hypot(dx, dy); if L == 0 { L = 1 }
        let nx = -dy / L, ny = dx / L
        let b1 = bow * L * (0.8 + 0.4 * r()), b2 = bow * L * (0.8 + 0.4 * r())
        let seed = r()
        let dF = driftF(), gl = glint()
        bz.append(GCurve(A: f4(p0, 0),
                         B: f4(p0.x + dx / 3 + nx * b1, p0.y + dy / 3 + ny * b1, z1, seed),
                         C: f4(p0.x + 2 * dx / 3 + nx * b2, p0.y + 2 * dy / 3 + ny * b2, z2, alpha),
                         D: f4(p3, width),
                         E: f4(dF, gl, 0, 0), F: .zero))
    }
    func ell(_ c: SIMD3<Double>, _ u: SIMD3<Double>, _ v: SIMD3<Double>, _ a0: Double, _ a1: Double, _ spin: Double, _ alpha: Double, _ width: Double, toArc: Bool) {
        let seed = r()
        let dF = driftF(), gl = glint()
        let g = GCurve(A: f4(c, 1), B: f4(u, seed), C: f4(v, alpha), D: f4(a0, a1, spin, width), E: f4(dF, gl, 0, 0), F: .zero)
        if toArc { arc.append(g) } else { el.append(g) }
    }
    let RIM = RD * 1.004
    func onRim(_ a: Double) -> SIMD3<Double> { SIMD3(cos(a) * RIM, sin(a) * RIM, 0) }
    /// intersections of the line (h + s d) with the rim circle
    func lineRim(_ hx: Double, _ hy: Double, _ dx: Double, _ dy: Double) -> (SIMD3<Double>, SIMD3<Double>)? {
        let b = hx * dx + hy * dy, c = hx * hx + hy * hy - RIM * RIM, disc = b * b - c
        if disc <= 0 { return nil }
        let sq = sqrt(disc)
        return (SIMD3(hx + dx * (-b - sq), hy + dy * (-b - sq), 0), SIMD3(hx + dx * (-b + sq), hy + dy * (-b + sq), 0))
    }
    // hubs: where many strands converge (brighter knots)
    for _ in 0..<6 {
        let a = r() * TAU, rr = 0.18 + 0.55 * sqrt(r())
        let rad = 0.12 + 0.14 * r(), w = 0.4 + 0.6 * r()
        hubs.append(NetHub(x: cos(a) * rr, y: sin(a) * rr, rad: rad, w: w))
    }
    /// the in-disc span of the circle (centre at angle ca, distance D; radius rho): [a0, a1] about its centre, or nil
    func circSpan(_ ca: Double, _ D: Double, _ rho: Double) -> (Double, Double)? {
        let k = (D * D + rho * rho - RIM * RIM) / (2 * D * rho)
        if k >= 1 || k <= -1 { return nil }
        let w = acos(k), ac = ca + Double.pi
        return (ac - w, ac + w)
    }
    /// a large-radius arc (rho 1.2..3) crossing the disc, its closest approach `delta` from the centre
    func bigArc(_ rho: Double, _ delta: Double, _ ca: Double, _ z: Double, _ alpha: Double, _ width: Double, _ partial: Bool) {
        let D = r() < 0.5 ? rho + delta : max(0.05, rho - delta)
        guard let sp = circSpan(ca, D, rho) else { return }
        var a0 = sp.0, a1 = sp.1
        if partial { let w = a1 - a0, f0 = r() * 0.5, f1 = min(1, f0 + 0.3 + r() * (0.75 - f0)); a1 = a0 + w * f1; a0 = a0 + w * f0 }
        ell(SIMD3(cos(ca) * D, sin(ca) * D, z), SIMD3(rho, 0, 0), SIMD3(0, rho, 0), a0, a1, 0, alpha, width, toArc: true)
    }
    func arcRho() -> Double { 1.2 + 1.8 * pow(r(), 1.25) }
    // 1. rim-to-rim chords (long, nearly straight) — a minority: the web is mostly long arcs
    for _ in 0..<360 {
        let a1 = r() * TAU
        let pw = pow(r(), 0.7)
        let da = 0.7 + (Double.pi - 0.7) * pw * (r() < 0.5 ? 1 : -1)
        bez(onRim(a1), onRim(a1 + da), zr(0.09), zr(0.3), zr(0.3), alphaW(), widthW())
    }
    // 2. rays: start inside, run out to the rim
    for _ in 0..<80 {
        let a = r() * TAU, rr = 0.08 + 0.7 * sqrt(r())
        let p0 = SIMD3(cos(a) * rr, sin(a) * rr, zr(0.22))
        let d = r() * TAU
        guard let hit = lineRim(p0.x, p0.y, cos(d), sin(d)) else { continue }
        bez(p0, hit.1, zr(0.06), p0.z * 0.7 + zr(0.1), zr(0.2), alphaW(0.9), widthW())
    }
    // 3. hub knots — straight chords and long arcs through the hubs (denser, brighter, and deeper:
    //    they bulge to z ±0.45 so the knots parallax against the ring when the camera moves)
    for _ in 0..<90 {
        let h = hubs[Int((pow(r(), 1.3) * Double(hubs.count)).rounded(.down))]
        let hx = h.x + (r() - 0.5) * h.rad * 0.7, hy = h.y + (r() - 0.5) * h.rad * 0.7
        let d = r() * TAU
        guard let hit = lineRim(hx, hy, cos(d), sin(d)) else { continue }
        bez(hit.0, hit.1, zr(0.03), zr(0.45), zr(0.45), alphaW(0.85), widthW())
    }
    for _ in 0..<230 {
        let h = hubs[Int((pow(r(), 1.3) * Double(hubs.count)).rounded(.down))]
        let hx = h.x + (r() - 0.5) * h.rad * 0.7, hy = h.y + (r() - 0.5) * h.rad * 0.7
        // a circle of radius rho passing through (hx, hy): centre rho away in a random direction
        let rho = arcRho(), dir = r() * TAU
        let cx = hx + cos(dir) * rho, cy = hy + sin(dir) * rho
        let D = hypot(cx, cy), ca = atan2(cy, cx)
        guard let sp = circSpan(ca, D, rho) else { continue }
        ell(SIMD3(cx, cy, zr(0.45)), SIMD3(rho, 0, 0), SIMD3(0, rho, 0), sp.0, sp.1, 0, alphaW(0.8), widthW(), toArc: true)
    }
    // 4. large-radius arcs (rho 1.2..3, gentle curvature, exact in-disc span) — the dominant strand
    for _ in 0..<880 {
        bigArc(arcRho(), 0.9 * pow(r(), 0.85), r() * TAU, zr(0.28), alphaW(), widthW(), r() < 0.36)
    }
    // 5. parallel arc bundles: 4–8 concentric strands a hair apart sweeping across the disc
    for _ in 0..<34 {
        let rho = arcRho(), delta = 0.85 * pow(r(), 0.8), ca = r() * TAU, z = zr(0.22)
        let n = 4 + Int((r() * 5).rounded(.down)), gap = 0.005 + 0.011 * r()
        let D = r() < 0.5 ? rho + delta : max(0.05, rho - delta)
        let a = 0.6 + 0.4 * r(), wd = widthW()
        let sp0 = r() * 0.25, sp1 = 1 - r() * 0.25
        for j in 0..<n {
            let rj = rho + (Double(j) - Double(n - 1) / 2) * gap
            guard let sp = circSpan(ca, D, rj) else { continue }
            let w = sp.1 - sp.0, j0 = sp0 + (r() - 0.5) * 0.06, j1 = sp1 + (r() - 0.5) * 0.06
            ell(SIMD3(cos(ca) * D, sin(ca) * D, z + zr(0.01)), SIMD3(rj, 0, 0), SIMD3(0, rj, 0), sp.0 + w * j0, sp.0 + w * j1, 0, alphaW(a), wd, toArc: true)
        }
    }
    // 6. tilted 3D orbits (read as ellipses), some slowly sliding along themselves
    for _ in 0..<90 {
        let cr = 0.3 * sqrt(r()), ca = r() * TAU
        let c = SIMD3(cos(ca) * cr, sin(ca) * cr, zr(0.08))
        let rho = 0.38 + (0.93 - cr - 0.38) * pow(r(), 0.7)
        let th0 = 0.35 + 0.95 * r()
        let th = th0 * (r() < 0.5 ? 1 : -1), ph = r() * TAU   // normal tilt + azimuth
        let n = SIMD3(sin(th) * cos(ph), sin(th) * sin(ph), cos(th))
        var u = SIMD3(-sin(ph), cos(ph), 0.0)
        var v = SIMD3(n.y * u.z - n.z * u.y, n.z * u.x - n.x * u.z, n.x * u.y - n.y * u.x)
        u = u * rho; v = v * rho
        u.z *= 0.35; v.z *= 0.35
        let a0 = r() * TAU, span = (0.35 + 1.65 * pow(r(), 0.8)) * Double.pi
        let spin = r() < 0.4 ? (r() - 0.5) * 0.03 : 0
        ell(c, u, v, a0, a0 + span, spin, alphaW(0.95), widthW(), toArc: false)
    }
    // 7. rim-concentric arcs (echo the turntable)
    for _ in 0..<80 {
        let off = 0.06 * sqrt(r()), oa = r() * TAU
        let rho = 0.6 + 0.33 * pow(r(), 0.6)
        let a0 = r() * TAU, span = 0.3 + 1.6 * r()
        ell(SIMD3(cos(oa) * off, sin(oa) * off, zr(0.05)), SIMD3(rho, 0, 0), SIMD3(0, rho, 0), a0, a0 + span, (r() - 0.5) * 0.01, alphaW(0.85), widthW(), toArc: false)
    }
    return (bz, arc, el, hubs)
}

// ================================================================ the module
final class NetworkModule: StageModule {
    let name = "network"
    let order = 20

    // ---- layout (built at construction, like the web build's script load)
    private let nodes: [NNode]
    private let layers: [NLayer]
    private let edges: [NEdge]
    private let edgesIn: [[Int]]
    private let edgesOut: [[Int]]
    private let OUT0: Int
    private let E: Int, N: Int

    // ---- GPU
    private var webBuf: MTLBuffer? = nil
    private var webCount = (bz: 0, arc: 0, el: 0)
    private var edgeBuf: MTLBuffer? = nil
    private var nodeBuf: MTLBuffer? = nil
    private var labelBuf: MTLBuffer? = nil
    private var labelCount = 0
    private var markerBuf: MTLBuffer? = nil
    private var markerCount = 0
    private var atlasTex: MTLTexture? = nil
    private var atlasCv: Canvas? = nil
    private var atlasState = 0          // 0 not built · 1 drawn this frame (blit pending) · 2 ready
    private var pipes: [MTLRenderPipelineState] = []
    private var pipeSamples = -1

    // ---- state (web names)
    private var ES: [Float]             // edge state: 2 slots x (start, amp, dur (neg = backward), colour)
    private var NS: [Float]             // node state: (flash start, flash amp, activation, colour)
    private var MK: [Float]             // selection (r) / hover (g) marks: edges at [0,E), nodes at [E, E+N)
    private var act: [Double]
    private var actTarget: [Double]
    private let vrand = PL.mulberry32(0x6e7477)   // runtime randomness (own stream: never perturbs the sim's)
    private struct QItem { var t: Double; var k: Int; var i: Int; var amp: Double; var dur: Double; var col: Int }
    private var queue: [QItem] = []
    private struct Tree { var out: Int; var list: [(e: Int, l: Int)]; var set: [Int] }
    private var chains: [[Int]?] = Array(repeating: nil, count: 12)   // per agent: node ids lit while it works
    private var trees: [Tree?] = Array(repeating: nil, count: 12)
    private var ambientAcc = 0.0
    private var M = simd_double3x3(1)
    private var driftAng = 0.0
    private var hubs: [NetHub] = []
    private var pal: [SIMD3<Float>] = []
    private var agentProg = [Float](repeating: 0, count: 12), agentBusy = [Float](repeating: 0, count: 12)
    private var agentCol = [SIMD3<Float>](repeating: SIMD3(1, 1, 1), count: 12)
    private struct LOD { var keep = 1.0, a = 1.0, ns = 1.0, na = 1.0, label = 1.0, layer = 1.0, haze = 1.0, head = 1.0, edge = 1.0, comet = 1.0, flash = 1.0 }
    private var lod = LOD()
    /// the per-frame uniform block (network_U): 52 float4
    private var nu = [SIMD4<Float>](repeating: .zero, count: 52)
    private var stage: Stage! = nil

    // ---- hover: nearest node under the pointer at close zoom -> reticle, flowing synapses, live readout
    private final class Card { let cv = Canvas(720, 84, dpr: 1, label: "network-card"); var key = ""; var w = 1.0; var h = 1.0 }
    private struct Hover { var id = -1, shown = -1, a = 0.0, nbr = [Float](repeating: -1, count: 16), acc = 0.0 }
    private var HV = Hover()
    private var hvCard: Card? = nil

    // ---- selection / hover trace
    private struct Trace { var paper: Int, agent: Int, src: Int, tok: Int, out: Int, path: [Int], branch: [Int], nodes: [Int], wMean: Double, reach: Int }
    private struct Chan { var key: (Int, Int)? = nil; var paper = -1; var a = 0.0; var t0 = -9.0; var path: Trace? = nil; var lastPass = 0.0 }
    private var SLsel = Chan(), SLhov = Chan()
    private var slCard: Card? = nil
    private var slCardA = 0.0, slCardSide = 1, slCardNode = -1, busSel = -1, busHov = -1
    private var slSig: (Int, Int, Int, Int, Int) = (-1, -1, -1, -1, -1)
    private var lastAgentOf = [Int](repeating: -1, count: PL.WORLD.SEG)

    init() {
        let L = buildLayout()
        nodes = L.nodes; layers = L.layers; edges = L.edges; edgesIn = L.edgesIn; edgesOut = L.edgesOut
        OUT0 = layers[NL - 1].start
        E = edges.count; N = nodes.count
        ES = [Float](repeating: 0, count: E * 8)
        NS = [Float](repeating: 0, count: N * 4)
        for i in 0..<N { NS[i * 4] = -100 }
        MK = [Float](repeating: 0, count: (E + N) * 4)
        act = [Double](repeating: 0, count: N)
        actTarget = [Double](repeating: 0, count: N)
        queue.reserveCapacity(8192)
    }

    private var now: Double { PL.sim.t }
    /// CURRENT world position of a raw node position (lens + drift applied, same as the shaders)
    private func placeJS(_ p: SIMD3<Double>, _ t: Double) -> SIMD3<Double> { driftMatrix(t) * shapeP(p) }
    @inline(__always) private func placeNow(_ p: SIMD3<Double>) -> SIMD3<Double> { M * shapeP(p) }

    // ================================================================ init
    func setup(_ s: Stage) {
        stage = s
        let dev = Gfx.shared.device
        // palette
        let C = PL.C, RC = DATA.ROLE_COLOR
        pal = [SIMD3(1, 1, 1), C.pink.rgb, C.green.rgb, C.lav.rgb, C.amber.rgb, (RC["read"] ?? Color(hex: "#b9d4c5")).rgb, (RC["build"] ?? Color(hex: "#e6c3c8")).rgb, (RC["UI"] ?? Color(hex: "#e4e4e4")).rgb]

        // web
        let web = buildWeb()
        hubs = web.hubs
        let all = web.bz + web.arc + web.el
        webCount = (web.bz.count, web.arc.count, web.el.count)
        webBuf = dev.makeBuffer(bytes: all, length: all.count * MemoryLayout<GCurve>.stride, options: .storageModeShared)

        // edges
        var ed: [GCurve] = []
        ed.reserveCapacity(E)
        for (i, e) in edges.enumerated() {
            let alpha = 0.018 + 0.05 * e.w
            ed.append(GCurve(A: f4(e.c0, 0), B: f4(e.c1, 0), C: f4(e.c2, alpha), D: f4(e.c3, 0.65 + 0.5 * e.w),
                             E: f4(1, 0, e.len, Double(e.layer)), F: f4(Double(i), Double(e.a), Double(e.b), e.neg ? 1 : 0)))
        }
        edgeBuf = dev.makeBuffer(bytes: ed, length: ed.count * MemoryLayout<GCurve>.stride, options: .storageModeShared)

        // nodes
        let nd = nodes.map { n in GNode(pos: f4(n.p, 0), info: f4(Double(n.kind), Double(n.layer), n.s, Double(max(0, n.agent))), misc: f4(Double(n.id), n.seed, 0, 0)) }
        nodeBuf = dev.makeBuffer(bytes: nd, length: nd.count * MemoryLayout<GNode>.stride, options: .storageModeShared)

        // labels / cards (the atlas is rasterised on the first update: canvas drawing lives in the frame arena)
        atlasTex = Gfx.shared.makeTexture(1024, 512, .rgba8Unorm, usage: [.shaderRead, .renderTarget], mips: true, label: "network-atlas")
        hvCard = Card(); slCard = Card()

        // markers: tiny squares, dots, ringlets (some clustered like loose instrument grids)
        let mr = PL.mulberry32(0x5a11)
        var clusters: [SIMD3<Double>] = []
        for _ in 0..<6 { let a = mr() * TAU, rr = 0.2 + 0.6 * sqrt(mr()); let cz = 0.08 + 0.1 * mr(); clusters.append(SIMD3(cos(a) * rr, sin(a) * rr, cz)) }
        var mk: [StageVtx] = []
        for _ in 0..<520 {
            var x = 0.0, y = 0.0
            if mr() < 0.55 { let c = clusters[Int((mr() * Double(clusters.count)).rounded(.down))]; x = c.x + (mr() - 0.5) * 2 * c.z; y = c.y + (mr() - 0.5) * 2 * c.z }
            else { let a = mr() * TAU, rr = 0.9 * sqrt(mr()); x = cos(a) * rr; y = sin(a) * rr }
            if !(x * x + y * y < 0.9 * 0.9) { continue }
            let z = (mr() - 0.5) * 0.5
            let k = mr()
            func add(_ shape: Double, _ size: Double, _ alpha: Double, _ seed: Double, _ param: Double) {
                mk.append(StageVtx(pos: SIMD3(Float(x), Float(y), Float(z)), pad0: 0, color: SIMD4(1, 1, 1, Float(alpha)), data: SIMD4(Float(size), Float(shape), Float(seed), Float(param))))
            }
            if k < 0.34 { let sz = 3.6 + 1.6 * mr(), al = 0.3 + 0.4 * mr(), sd = mr(), pm = mr() * 0.8; add(3, sz, al, sd, pm) }
            else if k < 0.86 { let sz = 1.3 + 0.9 * mr(), al = 0.25 + 0.45 * mr(), sd = mr(), pm = mr() * 1.4; add(0, sz, al, sd, pm) }
            else { let sz = 3.0 + 2.2 * mr(), al = 0.16 + 0.22 * mr(), sd = mr(), pm = mr() * 0.5; add(1, sz, al, sd, pm) }
        }
        markerCount = mk.count
        markerBuf = dev.makeBuffer(bytes: mk, length: max(1, mk.count) * MemoryLayout<StageVtx>.stride, options: .storageModeShared)

        // static parts of the uniform block
        for i in 0..<8 { nu[4 + i] = SIMD4(pal[i], 0) }
        for i in 0..<6 { let h = hubs[i]; nu[36 + i] = f4(h.x, h.y, h.rad * 1.3, 0.012 * h.w) }

        // events
        PL.bus.on(.dispatch) { [unowned self] d in
            if d.agent < 0 { return }
            if d.paper >= 0 && d.paper < self.lastAgentOf.count { self.lastAgentOf[d.paper] = d.agent }
            self.forwardPass(d.agent, 1, d.role)
        }
        PL.bus.on(.complete) { [unowned self] d in
            if d.agent < 0 { return }
            self.backwardPass(d.agent, d.ok, d.role)
            self.chains[d.agent] = nil
        }
        PL.bus.on(.phase) { [unowned self] d in self.phaseSweep(d.index) }
        // fallbacks when the overlay is not running (it keeps PL.stage.selected / hover otherwise)
        PL.bus.on(.select) { [unowned self] d in self.busSel = d.paper >= 0 ? d.paper : -1 }
        PL.bus.on(.hover) { [unowned self] d in self.busHov = d.paper >= 0 ? d.paper : -1 }

        // public API
        StageBridge.networkOutputNode = { [unowned self] i in
            let n = self.nodes[self.OUT0 + ((i % 12) + 12) % 12]
            return self.placeJS(n.p, self.now)
        }
        StageBridge.networkPassDuration = STEP * Double(NL - 1)
        StageBridge.networkOutputDir = { [unowned self] i in
            let n = self.nodes[self.OUT0 + ((i % 12) + 12) % 12]
            let dx = n.p.x - n.fw.x, dy = n.p.y - n.fw.y, l = max(1e-12, hypot(dx, dy))
            return driftMatrix(self.now) * SIMD3(dx / l, dy / l, 0)
        }
        StageBridge.networkNodeCount = nodes.count
        StageBridge.networkNodeWorld = { [unowned self] id in self.placeJS(self.nodes[max(0, min(self.nodes.count - 1, id))].p, self.now) }
        StageBridge.networkRunning = true
    }

    // ================================================================ text atlas
    private func buildLabels() -> [GLabel] {
        let SC = 3.0, FS = 7.5
        let cv = Canvas(1024, 512, dpr: 1, label: "network-labels")
        atlasCv = cv
        let ctx = cv.ctx
        ctx.clearRect(0, 0, 1024, 512)
        ctx.fillStyle = .white
        ctx.textBaseline = .middle
        ctx.font = PL.font(FS * SC, 500)
        ctx.letterSpacing = Double(PL.toFixed(0.07 * FS * SC, 1)) ?? 1.6
        var x = 4.0, y = 4.0
        let rowH = (FS * SC * 1.5).rounded(.up)
        func add(_ text: String) -> (u0: Double, v0: Double, u1: Double, v1: Double, w: Double, h: Double) {
            let w = ctx.measureText(text).width.rounded(.up) + 6
            if x + w > 1024 - 4 { x = 4; y += rowH + 4 }
            ctx.fillText(text, x + 3, y + rowH / 2 + 1)
            let rect = (x / 1024, y / 512, (x + w) / 1024, (y + rowH) / 512, w / SC, rowH / SC)
            x += w + 4
            return rect
        }
        var data: [GLabel] = []
        // layer tags: past the row's first node, continuing the row's tangent outward — off the row line
        for L in layers {
            let n0 = nodes[L.nodes[0]]
            let r = add("L\(L.index) \(LAYER_TAG[L.index])·\(L.size) \(LAYER_FN[L.index])")
            data.append(GLabel(anchor: f4(n0.p, 0), dir: f4(-n0.tan.x, -n0.tan.y, 0, 0), rect: f4(r.u0, r.v0, r.u1, r.v1),
                               geo: f4(r.w, r.h, L.index == NL - 1 ? 13 : 9, 0), info: f4(0, Double(L.index), 0.85, 0)))
        }
        // agent tags beyond each output node, along the flow
        let roles = ["read", "build", "review", "UI"]
        for i in 0..<12 {
            let n = nodes[OUT0 + i]
            let role = i < PL.sim.agents.count ? PL.sim.agents[i].role : roles[i % 4]
            let dx = n.p.x - n.fw.x, dy = n.p.y - n.fw.y
            var l = hypot(dx, dy); if l == 0 { l = 1 }
            let r = add("A\(PL.pad(i + 1)) \(role.uppercased())")
            data.append(GLabel(anchor: f4(n.p, 0), dir: f4(dx / l, dy / l, 0, 0), rect: f4(r.u0, r.v0, r.u1, r.v1),
                               geo: f4(r.w, r.h, 15, 0), info: f4(1, Double(i), 0.9, 0)))
        }
        return data
    }

    // ================================================================ pulses
    private func applyEdge(_ e: Int, _ start: Double, _ amp: Double, _ dur: Double, _ col: Int) {
        let o = e * 8
        let t = now
        func live(_ q: Int) -> Bool { ES[q + 1] > 0 && Double(ES[q]) + abs(Double(ES[q + 2])) * 4 + 0.8 > t }
        var q: Int
        if !live(o) { q = o }
        else if !live(o + 4) { q = o + 4 }
        else {
            // both busy: replace the weaker/older one, but never let faint chatter erase a bright pass
            let w0 = Double(ES[o + 1]) - (t - Double(ES[o])) * 0.5, w1 = Double(ES[o + 5]) - (t - Double(ES[o + 4])) * 0.5
            q = w0 <= w1 ? o : o + 4
            if amp < Double(ES[q + 1]) * 0.6 && t - Double(ES[q]) < abs(Double(ES[q + 2])) * 2 { return }
        }
        ES[q] = Float(start); ES[q + 1] = Float(amp); ES[q + 2] = Float(dur); ES[q + 3] = Float(col)
    }
    private func applyNode(_ n: Int, _ start: Double, _ amp: Double, _ col: Int) {
        let o = n * 4, t = now
        let cur = Double(NS[o + 1]) * exp(-max(0, t - Double(NS[o])) * 4.2)
        if cur > amp * 1.15 { return }
        NS[o] = Float(start); NS[o + 1] = Float(amp); NS[o + 3] = Float(col)
        act[n] = min(1.25, act[n] + amp * 0.45)
    }
    @inline(__always) private func schedEdge(_ t: Double, _ i: Int, _ amp: Double, _ dur: Double, _ col: Int) { queue.append(QItem(t: t, k: 0, i: i, amp: amp, dur: dur, col: col)) }
    @inline(__always) private func schedNode(_ t: Double, _ i: Int, _ amp: Double, _ col: Int) { queue.append(QItem(t: t, k: 1, i: i, amp: amp, dur: 0, col: col)) }
    private func flushQueue() {
        let t = now
        var w = 0
        let n = queue.count
        var r = 0
        while r < n {
            let q = queue[r]
            if q.t <= t { if q.k == 0 { applyEdge(q.i, q.t, q.amp, q.dur, q.col) } else { applyNode(q.i, q.t, q.amp, q.col) } }
            else { queue[w] = q; w += 1 }
            r += 1
        }
        queue.removeLast(n - w)
        if queue.count > 6000 { queue.removeFirst(queue.count - 6000) }
    }

    private func pickWeighted(_ pool: [Int], _ rnd: Mulberry32) -> Int {
        var tot = 0.0; for e in pool { tot += edges[e].w }
        var x = rnd() * tot, i = 0
        while i < pool.count - 1 { x -= edges[pool[i]].w; if x <= 0 { break }; i += 1 }
        return i
    }
    /// receptive tree feeding output node `agent`: [(e, l)] where edge e runs from layer l-1 into layer l
    private func buildTree(_ agent: Int) -> Tree {
        let rnd = vrand
        let out = OUT0 + agent
        var list: [(e: Int, l: Int)] = []
        var set = [out]
        var inSet = [Bool](repeating: false, count: N); inSet[out] = true
        var frontier = [out]
        var l = NL - 1
        while l >= 1 {
            var next: [Int] = []
            for n in frontier {
                var pool = edgesIn[n]
                var k = l >= NL - 2 ? 2 + (rnd() < 0.5 ? 1 : 0) : (rnd() < 0.6 ? 2 : 1)
                if frontier.count >= 6 { k = 1 }
                var j = 0
                while j < k && !pool.isEmpty {
                    let e = pool.remove(at: pickWeighted(pool, rnd))
                    list.append((e, l))
                    let a = edges[e].a
                    if !inSet[a] { inSet[a] = true; set.append(a); next.append(a) }
                    j += 1
                }
            }
            frontier = next
            l -= 1
        }
        return Tree(out: out, list: list, set: set)
    }

    private func forwardPass(_ agentIn: Int, _ amp: Double, _ role: String?) {
        let agent = ((agentIn % 12) + 12) % 12
        let tr = buildTree(agent)
        trees[agent] = tr; chains[agent] = tr.set
        let t0 = now
        let colOut = role.flatMap { roleP($0) } ?? P_WHITE
        var lit = Set<Int>()
        for (e, l) in tr.list {
            schedEdge(t0 + Double(l - 1) * STEP, e, amp, STEP * 1.12, P_WHITE)
            lit.insert(e)
            schedNode(t0 + Double(l) * STEP, edges[e].b, amp * (l == NL - 1 ? 1.7 : 0.8), l == NL - 1 ? colOut : P_WHITE)
            if l == 1 { schedNode(t0, edges[e].a, amp * 0.75, P_WHITE) }
        }
        // distractor spread: the wave also leaks into neighbours that don't converge
        for n in tr.set {
            let nd = nodes[n]
            if nd.layer >= NL - 2 { continue }
            let outs = edgesOut[n]
            for _ in 0..<2 {
                let idx = Int((vrand() * Double(outs.count)).rounded(.down))
                if idx >= outs.count { continue }
                let e = outs[idx]
                if lit.contains(e) { continue }
                lit.insert(e)
                schedEdge(t0 + Double(nd.layer) * STEP + 0.02, e, amp * 0.32, STEP * 1.35, P_WHITE)
            }
        }
        // the output node rings once more when the fiber leaves (handoff)
        schedNode(t0 + Double(NL - 1) * STEP + 0.32, tr.out, amp * 0.9, colOut)
    }

    private func backwardPass(_ agent: Int, _ ok: Bool, _ role: String) {
        let a = ((agent % 12) + 12) % 12
        let tr = trees[a] ?? buildTree(a)
        let t0 = now
        let col = role == "review" ? (ok ? P_GREEN : P_PINK) : ok ? P_LAV : P_PINK
        let amp = role == "review" ? 0.55 : 0.36
        let back = 0.085
        schedNode(t0, tr.out, amp * 1.3, col)
        for (e, l) in tr.list {
            let k = Double(NL - 1 - l)               // 0 at the output
            schedEdge(t0 + k * back, e, amp, -back * 1.2, col)
            schedNode(t0 + (k + 1) * back, edges[e].a, amp * 0.55, col)
        }
    }

    private func ambient(_ dt: Double) {
        let sim = PL.sim!
        let build = sim.phase == 2
        var nb = 0; for a in sim.agents where a.state == "working" { nb += 1 }
        let busy = Double(nb) / 12
        let rate = (build ? 9 : 4.5) + busy * 5
        ambientAcc += dt * rate
        let NI = N - LAYERS[NL - 1]
        while ambientAcc >= 1 {
            ambientAcc -= 1
            let rnd = vrand
            // start at a random node; bias toward currently active ones
            var n = Int((rnd() * Double(NI)).rounded(.down))
            if rnd() < 0.45 { for _ in 0..<6 { let c = Int((rnd() * Double(NI)).rounded(.down)); if act[c] > act[n] { n = c } } }
            let len = 2 + Int((rnd() * 3).rounded(.down))
            let amp = 0.16 + 0.26 * rnd()
            let step = 0.13 + 0.08 * rnd()
            var t = now + rnd() * 0.05
            schedNode(t, n, amp * 0.6, P_WHITE)
            for _ in 0..<len {
                let outs = edgesOut[n]
                if outs.isEmpty { break }
                let e = outs[pickWeighted(outs, rnd)]
                schedEdge(t, e, amp, step, P_WHITE)
                n = edges[e].b; t += step
                schedNode(t, n, amp * 0.6, P_WHITE)
            }
        }
    }

    private func phaseSweep(_ index: Int) {
        let t0 = now + 0.05
        let amp = index == 2 ? 0.3 : 0.13
        let sp = 0.16
        for e in edges {
            if vrand() < (index == 2 ? 0.15 : 0.45) { continue }
            schedEdge(t0 + Double(e.layer) * sp + vrand() * 0.04, e.id, amp * (0.55 + 0.45 * e.w), sp * 1.25, P_WHITE)
        }
        for n in nodes where vrand() < 0.5 { schedNode(t0 + Double(n.layer) * sp + sp, n.id, amp * 0.7, P_WHITE) }
    }

    // ================================================================ hover
    private func pickHover() -> Int {
        let P = stage.pointer
        if !P.inside || P.down || lod.label < 0.35 { return -1 }
        var best = -1, bd = 13.0 * 13.0
        for i in 0..<N {
            let w = placeNow(nodes[i].p)
            let q = stage.project(w.x, w.y, w.z)
            if q.behind { continue }
            let dx = q.x - P.x, dy = q.y - P.y, d2 = dx * dx + dy * dy
            if d2 < bd { bd = d2; best = i }
        }
        return best
    }
    private func hoverLines(_ id: Int) -> [String] {
        let n = nodes[id], ins = edgesIn[id], outs = edgesOut[id]
        let ws = (ins.isEmpty ? outs : ins).map { edges[$0].w * (edges[$0].neg ? -1 : 1) }
        let wm = ws.isEmpty ? 0 : ws.reduce(0) { $0 + abs($1) } / Double(ws.count)
        let neg = ws.filter { $0 < 0 }.count
        if n.kind == 2 && n.agent < PL.sim.agents.count {
            let ag = PL.sim.agents[n.agent]
            let p: Paper? = ag.paper >= 0 ? PL.sim.papers[ag.paper] : nil
            let st = ag.state.uppercased()
            return ["A\(PL.pad(n.agent + 1)) \(ag.role.uppercased()) · \(st)",
                    ag.state == "working" && p != nil ? "\(p!.id) \(PL.pct(ag.progress))  \(PL.si(ag.tokens, 1)) tok" : "jobs \(ag.jobs)  fan-in \(ins.count)  |w| \(PL.toFixed(wm, 2))"]
        }
        let L = layers[n.layer]
        return ["L\(n.layer) \(LAYER_TAG[L.index]) · N\(PL.pad(n.i, 2))", "act \(PL.toFixed(act[id], 2))  in \(ins.count)  out \(outs.count)  |w| \(PL.toFixed(wm, 2))\(neg > 0 ? "  −\(neg)" : "")"]
    }
    /// draw a 2-line readout card into card.cv (only when its text changed)
    private func renderCard(_ c: Card, _ lines: [String], _ accent: Color?) {
        let key = lines.joined(separator: "|") + "|" + (accent.map { "\($0.r),\($0.g),\($0.b)" } ?? "")
        if key == c.key { return }
        c.key = key
        let SC = 3.0, ctx = c.cv.ctx
        let F0 = PL.font(7.5 * SC, 600), F1 = PL.font(7 * SC, 400)
        ctx.setTransform(1, 0, 0, 1, 0, 0)
        ctx.clearRect(0, 0, 720, 84)
        ctx.letterSpacing = 0.4 * SC
        ctx.font = F0; let w0 = ctx.measureText(lines[0]).width
        ctx.font = F1; let w1 = ctx.measureText(lines[1]).width
        let w = (max(w0, w1) / SC).rounded(.up) + 15
        let h = 28.0
        c.w = min(w, 720 / SC); c.h = h
        // drawn in device space of the canvas (no transform) so measurement == drawing
        let W = c.w * SC, H = h * SC
        ctx.fillStyle = Color(r255: 9, g255: 9, b255: 9, a: 0.9); ctx.fillRect(0, 0, W, H)
        ctx.strokeStyle = Color(r255: 64, g255: 64, b255: 64, a: 1); ctx.lineWidth = 2; ctx.strokeRect(1, 1, W - 2, H - 2)
        ctx.fillStyle = accent ?? Color(hex: "#f0f0f0"); ctx.fillRect(0, 0, 2 * SC, H)   // active edge marker
        ctx.textBaseline = .middle
        ctx.font = F0; ctx.fillStyle = Color(hex: "#ececec"); ctx.fillText(lines[0], 8 * SC, 9.5 * SC)
        ctx.font = F1; ctx.fillStyle = Color(hex: "#8a8a8a"); ctx.fillText(lines[1], 8 * SC, 19.5 * SC)
    }
    private func updateHover(_ dt: Double) {
        let id = pickHover()
        if id != HV.id {
            HV.id = id
            if id >= 0 {
                HV.shown = id; HV.acc = 0
                var nb: [Int] = []
                for e in edgesIn[id] where !nb.contains(edges[e].a) { nb.append(edges[e].a) }
                for e in edgesOut[id] where !nb.contains(edges[e].b) { nb.append(edges[e].b) }
                for k in 0..<16 { HV.nbr[k] = k < nb.count ? Float(nb[k]) : -1 }
            }
        }
        HV.a = damp(HV.a, id >= 0 ? 1 : 0, id >= 0 ? 14 : 6, max(dt, 1.0 / 120))
        if HV.a < 0.01 && id < 0 { HV.shown = -1 }
        if HV.shown >= 0, let c = hvCard {
            HV.acc -= max(dt, 1.0 / 120)
            if HV.acc <= 0 { HV.acc = 0.2; renderCard(c, hoverLines(HV.shown), nil) }
        }
    }

    // ================================================================ selection / hover trace
    private func agentFor(_ paper: Int) -> Int {
        if paper < PL.sim.papers.count { let p = PL.sim.papers[paper]; if p.agent >= 0 { return p.agent } }
        if lastAgentOf[paper] >= 0 { return lastAgentOf[paper] }
        return (paper * 5 + 3) % 12
    }
    private func inputFor(_ paper: Int) -> Int { layers[0].nodes[((paper % LAYERS[0]) + LAYERS[0]) % LAYERS[0]] }
    private func tracePath(_ paper: Int) -> Trace {
        let agent = agentFor(paper)
        let out = OUT0 + agent
        // every node that can still reach the output node (closed under "has an edge into the set")
        var anc = [Bool](repeating: false, count: N); anc[out] = true
        var ancN = 1
        var frontier = [out]
        var l = NL - 1
        while l >= 1 {
            var next: [Int] = []
            for n in frontier { for e in edgesIn[n] { let a = edges[e].a; if !anc[a] { anc[a] = true; ancN += 1; next.append(a) } } }
            frontier = next
            l -= 1
        }
        let tok = inputFor(paper)
        var src = tok
        if !anc[src] {   // nearest token that can reach it
            var bd = 1e9
            for id in layers[0].nodes where anc[id] { let d = abs(nodes[id].s - nodes[tok].s); if d < bd { bd = d; src = id } }
        }
        let h = PL.mulberry32(UInt32(truncatingIfNeeded: 0x9a7e + paper * 131 + agent * 7))
        var path: [Int] = [], branch: [Int] = [], pnodes = [src]
        var n = src, wsum = 0.0
        var guardN = 0
        while guardN < NL && nodes[n].layer < NL - 1 {
            var cand: [(e: Int, sc: Double)] = []
            for e in edgesOut[n] where anc[edges[e].b] { cand.append((e, edges[e].w + 0.3 * h())) }
            if cand.isEmpty { break }
            cand = cand.enumerated().sorted { $0.element.sc != $1.element.sc ? $0.element.sc > $1.element.sc : $0.offset < $1.offset }.map { $0.element }
            path.append(cand[0].e); wsum += edges[cand[0].e].w
            if cand.count > 1 { for k in 1..<min(3, cand.count) { branch.append(cand[k].e) } }
            n = edges[cand[0].e].b; pnodes.append(n)
            guardN += 1
        }
        // the other evidence converging on the agent
        for e in edgesIn[out] where !path.contains(e) { branch.append(e) }
        return Trace(paper: paper, agent: agent, src: src, tok: tok, out: out, path: path, branch: branch, nodes: pnodes,
                     wMean: path.isEmpty ? 0 : wsum / Double(path.count), reach: ancN)
    }
    private func writeMarks(_ ch: Int, _ tr: Trace?) {
        var i = ch
        while i < MK.count { MK[i] = 0; i += 4 }
        guard let tr = tr else { return }
        for e in tr.branch { MK[e * 4 + ch] = 0.35 }
        for e in tr.path { MK[e * 4 + ch] = 1 }
        for id in tr.nodes { MK[(E + id) * 4 + ch] = 0.6 }
        MK[(E + tr.src) * 4 + ch] = 1; MK[(E + tr.out) * 4 + ch] = 1
    }
    /// one bright pulse along the trace (comet per hop, node flashes, agent ring in its role colour)
    private func tracePass(_ tr: Trace?, _ amp: Double) {
        guard let tr = tr, !tr.path.isEmpty else { return }
        let t0 = now
        let ag: Agent? = tr.agent < PL.sim.agents.count ? PL.sim.agents[tr.agent] : nil
        let colOut = ag.flatMap { roleP($0.role) } ?? P_WHITE
        schedNode(t0, tr.src, amp * 0.9, P_WHITE)
        for (k, e) in tr.path.enumerated() {
            schedEdge(t0 + Double(k) * STEP, e, amp * 1.15, STEP * 1.15, P_WHITE)
            let last = k == tr.path.count - 1
            schedNode(t0 + Double(k + 1) * STEP, edges[e].b, amp * (last ? 1.5 : 0.85), last ? colOut : P_WHITE)
        }
    }
    private func selLines(_ tr: Trace) -> [String] {
        let sim = PL.sim!
        let p: Paper? = tr.paper < sim.papers.count ? sim.papers[tr.paper] : nil
        let ag: Agent? = tr.agent < sim.agents.count ? sim.agents[tr.agent] : nil
        let pid = p?.id ?? "P" + PL.pad(tr.paper + 1)
        let role = ag?.role.uppercased() ?? ""
        let live = p != nil && p!.agent == tr.agent && ag != nil && ag!.state != "idle"
        let tokN = nodes[tr.tok].i, srcN = nodes[tr.src].i
        return ["\(pid) → A\(PL.pad(tr.agent + 1)) \(role)\(live ? " · " + ag!.state.uppercased() : "")",
                "tok N\(PL.pad(srcN))\(srcN != tokN ? "*" : "")  \(tr.path.count) hops  w̄ \(PL.toFixed(tr.wMean, 2))  fan \(tr.reach)"]
    }
    private func stateCode(_ s: String) -> Int { s == "idle" ? 0 : s == "dispatch" ? 1 : s == "working" ? 2 : 3 }
    private func updateChan(_ S: inout Chan, _ p: Int, _ ch: Int, _ real: Double, _ rdt: Double) {
        let on = p >= 0 && p < PL.WORLD.SEG
        if on {
            let ag = agentFor(p)
            if S.key == nil || S.key! != (p, ag) {
                let samePaper = S.paper == p && S.a > 0.3
                S.key = (p, ag); S.paper = p; S.path = tracePath(p)
                writeMarks(ch, S.path)
                if !samePaper { S.t0 = real }           // draw-in only for a new paper (agent re-route just swaps)
                if ch == 0 { tracePass(S.path, 1); S.lastPass = real }
            }
        }
        S.a = damp(S.a, on ? 1 : 0, on ? 9 : 4, rdt)
        if !on && S.a < 0.004 && S.key != nil { S.key = nil; S.paper = -1; S.path = nil; writeMarks(ch, nil) }
    }
    private func updateTrace() {
        let real = PL.time.real, rdt = max(stage.lastRdt, 1.0 / 240)
        // the overlay keeps PL.stage.selected / hover; without it the bus events are the source
        let sel = StageBridge.overlayRunning ? stage.selected : busSel
        var hov = StageBridge.overlayRunning ? stage.hover : busHov
        if hov == sel { hov = -1 }
        updateChan(&SLsel, sel, 0, real, rdt)
        updateChan(&SLhov, hov, 1, real, rdt)
        // a selected paper keeps breathing: a softer pulse along its route every few seconds
        if sel >= 0, SLsel.path != nil, !PL.time.paused, real - SLsel.lastPass > 2.6 { SLsel.lastPass = real; tracePass(SLsel.path, 0.62) }
        // readout card at the source token (needs a readable zoom; flips to the side with room)
        let pxc = stage.cam.pxWorld
        slCardA = smooth(0.0078, 0.0052, pxc)
        if let card = slCard, let tr = SLsel.path, SLsel.a > 0.01 {
            // the card's text only changes with the route or the agent's state: rebuild the strings only then
            let sim = PL.sim!
            let ag: Agent? = tr.agent < sim.agents.count ? sim.agents[tr.agent] : nil
            let p: Paper? = tr.paper < sim.papers.count ? sim.papers[tr.paper] : nil
            let sig = (tr.paper, tr.agent, tr.src, ag.map { stateCode($0.state) } ?? -1, p?.agent ?? -2)
            if sig != slSig || card.key.isEmpty { slSig = sig; renderCard(card, selLines(tr), PL.C.pink) }
            // anchor: the source token if it is on screen, else the first hop of the route that is
            let mg = 24.0
            var anchor = -1, ax = 0.0
            for id in tr.nodes {
                let w = placeNow(nodes[id].p)
                let q = stage.project(w.x, w.y, w.z)
                if !q.behind && q.x > mg && q.x < stage.w - mg && q.y > mg && q.y < stage.h - mg { anchor = id; ax = q.x; break }
            }
            if anchor != slCardNode { slCardNode = anchor; if anchor >= 0 { slCardSide = ax > stage.w * 0.5 ? 2 : 1 } }
            else if anchor >= 0 { slCardSide = ax > stage.w - card.w - 48 ? 2 : ax < card.w + 48 ? 1 : slCardSide }
        }
    }

    // ================================================================ update
    func update(_ dt: Double, _ tIn: Double, _ s: Stage) {
        let t = now
        M = driftMatrix(t)
        driftAng = driftParams(t).th
        let sim = PL.sim!
        if dt > 0 { ambient(dt) }
        flushQueue()

        // activation targets: faint ambient field + receptive trees of agents that are working
        for i in 0..<N {
            let n = nodes[i]
            // faint flicker + slowly drifting hot spots that span ~3 neighbours of a row (the lit "trios")
            let amb = 0.03 + 0.12 * max(0, noise1(t * 0.22 + n.seed * 40, 91 + n.layer)) + 0.72 * smooth(0.4, 0.82, noise1(n.s * 4.2 + t * 0.05, 7 + n.layer))
            actTarget[i] = amb
        }
        for a in 0..<min(12, sim.agents.count) {
            let ag = sim.agents[a]
            let working = ag.state == "working", dispatch = ag.state == "dispatch", blocked = ag.state == "blocked"
            let live = working || dispatch
            if live && chains[a] == nil { let tr = buildTree(a); trees[a] = tr; chains[a] = tr.set }
            if !live && !blocked { chains[a] = nil }
            if let ch = chains[a] {
                // the receptive tree stays warm while the agent dispatches / works, fading as the job progresses;
                // the ringlets themselves come from the forward pass's wave (applyNode)
                let lvl = dispatch ? 0.5 : 0.24 + 0.3 * (1 - ag.progress)
                for n in ch {
                    let v = lvl * (0.55 + 0.45 * Double(nodes[n].layer) / Double(NL - 1))
                    if actTarget[n] < v { actTarget[n] = v }
                }
            }
            agentProg[a] = working ? Float(clamp(ag.progress)) : 0
            agentBusy[a] = working ? 1 : dispatch ? 0.5 : blocked ? -1 : 0
            agentCol[a] = ag.color.rgb
        }
        let k = 1 - exp(-(dt > 0 ? dt : 0) * 2.2)
        for i in 0..<N {
            act[i] += (actTarget[i] - act[i]) * k
            NS[i * 4 + 2] = Float(act[i])
        }

        // LOD from on-screen density (world units per CSS px at the target)
        let pxc = s.cam.pxWorld
        let dens = max(0.3, pxc / 0.0022)
        let q = s.quality == 0 ? 0.75 : 1.0
        lod.keep = clamp(1.15 * pow(dens, -0.82), 0.3, 1) * q
        lod.a = clamp(1.05 * pow(dens, -0.6), 0.25, 1.12)
        lod.ns = clamp(1.12 - 0.17 * dens, 0.45, 1.05)
        lod.na = clamp(1.12 - 0.19 * dens, 0.3, 1)
        lod.label = smooth(0.0046, 0.0029, pxc)
        lod.layer = smooth(0.0024, 0.0015, pxc)          // layer tags: only when the rows are far apart on screen
        lod.haze = clamp(0.75 + 0.12 * dens, 0.8, 1.4)
        lod.head = clamp(1.1 - 0.15 * dens, 0.5, 1)
        lod.edge = clamp(pow(dens, -0.6), 0.3, 1.1)
        lod.comet = clamp(1.2 - 0.2 * dens, 0.5, 1)
        lod.flash = clamp(1.2 - 0.22 * dens, 0.42, 1)     // node flash halos: sparkles up close, no bloom blobs far out
        updateHover(dt > 0 ? dt : s.lastRdt)
        updateTrace()

        // text atlas: rasterised once (on the first frame, so its canvas commands land in this frame's arena)
        if atlasState == 0 {
            let data = buildLabels()
            labelCount = data.count
            labelBuf = Gfx.shared.device.makeBuffer(bytes: data, length: data.count * MemoryLayout<GLabel>.stride, options: .storageModeShared)
            atlasState = 1
        }
        fillUniforms(s)
    }

    private func fillUniforms(_ s: Stage) {
        let real = PL.time.real
        let m = M
        nu[0] = SIMD4(Float(m.columns.0.x), Float(m.columns.0.y), Float(m.columns.0.z), 0)
        nu[1] = SIMD4(Float(m.columns.1.x), Float(m.columns.1.y), Float(m.columns.1.z), 0)
        nu[2] = SIMD4(Float(m.columns.2.x), Float(m.columns.2.y), Float(m.columns.2.z), 0)
        nu[3] = SIMD4(0, 0, 0, 1)
        for a in 0..<12 {
            nu[12 + a] = SIMD4(agentCol[a], 0)
            nu[24 + a] = SIMD4(agentProg[a], agentBusy[a], 0, 0)
        }
        let showN = HV.shown >= 0
        for k in 0..<4 {
            nu[42 + k] = showN ? SIMD4(HV.nbr[k * 4], HV.nbr[k * 4 + 1], HV.nbr[k * 4 + 2], HV.nbr[k * 4 + 3]) : SIMD4(repeating: -1)
        }
        nu[46] = f4(driftAng, now.truncatingRemainder(dividingBy: 100000), s.cam.dist, lod.a)
        nu[47] = f4(lod.edge, lod.comet, Double(HV.shown), HV.a)
        nu[48] = f4(SLsel.a, SLhov.a, real - SLsel.t0, real - SLhov.t0)
        nu[49] = f4(lod.ns, lod.na, lod.flash, lod.head)
        nu[50] = f4(lod.label, lod.layer, lod.haze, Double(E))
        nu[51] = f4(SLsel.a * clamp((real - SLsel.t0) * 2.2, 0, 1), lod.ns, clamp(lod.a * 1.2, 0.35, 1), 0)
    }

    // ================================================================ draw
    func encode(_ s: Stage, _ cb: MTLCommandBuffer) {
        if atlasState == 1, let src = atlasCv?.gpuTexture, let dst = atlasTex {
            Gfx.shared.blitCanvas(cb, from: src, to: dst)
            atlasState = 2
            atlasCv = nil
        }
    }

    private enum Pipe: Int { case haze = 0, web, edge, marker, head, node, label, card }
    private func pipe(_ s: Stage, _ p: Pipe) -> MTLRenderPipelineState {
        if pipeSamples != s.sceneSamples || pipes.isEmpty {
            pipeSamples = s.sceneSamples
            pipes = [
                s.pipeline(vs: "network_haze_vs", fs: "network_haze_fs", blend: .add),
                s.pipeline(vs: "network_web_vs", fs: "network_web_fs", blend: .add),
                s.pipeline(vs: "network_edge_vs", fs: "network_edge_fs", blend: .add),
                s.pipeline(vs: "network_marker_vs", fs: "network_marker_fs", blend: .add),
                s.pipeline(vs: "network_head_vs", fs: "network_head_fs", blend: .add),
                s.pipeline(vs: "network_node_vs", fs: "network_node_fs", blend: .add),
                s.pipeline(vs: "network_label_vs", fs: "network_label_fs", blend: .add),
                s.pipeline(vs: "network_label_vs", fs: "network_label_fs", blend: .alpha),
            ]
        }
        return pipes[p.rawValue]
    }
    @inline(__always) private func setD(_ enc: MTLRenderCommandEncoder, _ d: GDraw) {
        var d = d
        enc.setVertexBytes(&d, length: MemoryLayout<GDraw>.stride, index: 3)
        enc.setFragmentBytes(&d, length: MemoryLayout<GDraw>.stride, index: 3)
    }

    func draw(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        guard let webBuf = webBuf, let edgeBuf = edgeBuf, let nodeBuf = nodeBuf else { return }
        let g = Gfx.shared!
        let (ub, uo) = g.frameData(nu)
        let (eb, eo) = g.frameData(ES)
        let (nb, no) = g.frameData(NS)
        let (mb, mo) = g.frameData(MK)
        s.bindCommon(enc)
        enc.setVertexBuffer(ub, offset: uo, index: 2); enc.setFragmentBuffer(ub, offset: uo, index: 2)
        enc.setVertexBuffer(eb, offset: eo, index: 4)
        enc.setVertexBuffer(nb, offset: no, index: 5)
        enc.setVertexBuffer(mb, offset: mo, index: 6)
        let stride = MemoryLayout<GCurve>.stride

        // 1. haze
        enc.setRenderPipelineState(pipe(s, .haze))
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        // 2. web (Béziers 22 segments, large arcs 48, orbits 96)
        enc.setRenderPipelineState(pipe(s, .web))
        let keep = Float(lod.keep)
        func webBatch(_ off: Int, _ cnt: Int, _ seg: Int) {
            if cnt == 0 { return }
            setD(enc, GDraw(a: SIMD4(Float(seg), 0.78, keep, 0), b: .zero))
            enc.setVertexBuffer(webBuf, offset: off * stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 2 * (seg + 1), instanceCount: cnt)
        }
        webBatch(0, webCount.bz, 22)
        webBatch(webCount.bz, webCount.arc, 48)
        webBatch(webCount.bz + webCount.arc, webCount.el, 96)

        // 3. network edges
        enc.setRenderPipelineState(pipe(s, .edge))
        setD(enc, GDraw(a: SIMD4(28, 0.85, 2, 0), b: .zero))
        enc.setVertexBuffer(edgeBuf, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 2 * (28 + 1), instanceCount: E)

        // 4. markers
        if markerCount > 0, let mbuf = markerBuf {
            enc.setRenderPipelineState(pipe(s, .marker))
            enc.setVertexBuffer(mbuf, offset: 0, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: markerCount)
        }

        // 5. comet heads (one sprite per edge and slot)
        enc.setRenderPipelineState(pipe(s, .head))
        enc.setVertexBuffer(edgeBuf, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: E * 2)

        // 6. nodes
        enc.setRenderPipelineState(pipe(s, .node))
        enc.setVertexBuffer(nodeBuf, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: N)

        // 7. labels
        if atlasState == 2, let lb = labelBuf, let at = atlasTex, lod.label > 0.01 || lod.layer > 0.01 {
            enc.setRenderPipelineState(pipe(s, .label))
            setD(enc, GDraw(a: SIMD4(0, 0, 0, 0), b: SIMD4(Float(lod.label), 0, 0, 0)))
            enc.setVertexBuffer(lb, offset: 0, index: 0)
            enc.setFragmentTexture(at, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: labelCount)
        }
        // 8. readout cards (opaque, premultiplied alpha): selected paper's trace, then the hovered node
        let real = PL.time.real
        if let c = slCard, SLsel.path != nil, SLsel.a > 0.01, slCardA > 0.01, slCardNode >= 0 {
            drawCard(s, enc, c, slCardNode, SLsel.a * slCardA * clamp((real - SLsel.t0 - 0.25) * 4, 0, 1), nodes[slCardNode].kind == 2 ? 18 : 13, slCardSide)
        }
        if HV.shown >= 0 && HV.a > 0.01, let c = hvCard {
            let n = nodes[HV.shown]
            drawCard(s, enc, c, HV.shown, HV.a * clamp(lod.label * 1.5, 0, 1), n.kind == 2 ? 17 : 14, n.kind == 2 ? 2 : 1)
        }
    }

    /// card anchored beside node `id`: side 1 = right of it, 2 = left of it (screen space)
    private func drawCard(_ s: Stage, _ enc: MTLRenderCommandEncoder, _ c: Card, _ id: Int, _ alpha: Double, _ gap: Double, _ side: Int) {
        guard let tex = c.cv.gpuTexture, !c.key.isEmpty else { return }
        let n = nodes[id]
        var L = GLabel(anchor: f4(n.p, 0), dir: .zero, rect: f4(0, 0, c.w * 3 / 720, c.h * 3 / 84), geo: f4(c.w, c.h, gap, 0), info: f4(2, 0, 1, Double(side)))
        enc.setRenderPipelineState(pipe(s, .card))
        setD(enc, GDraw(a: SIMD4(0, 0, 0, 1), b: SIMD4(Float(alpha), 0, 0, 0)))
        enc.setVertexBytes(&L, length: MemoryLayout<GLabel>.stride, index: 0)
        enc.setFragmentTexture(tex, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
}
