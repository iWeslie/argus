// =====================================================================
// ARGUS (iPad) — panel 'solver' · ADVECTION / PARTICLE SOLVER   (port of js/panels/solver.js)
// A real little particle solver drawn into a float luminance buffer
// (exponential decay = short fading trails, additive = dense areas glow).
// Velocity = mean drift + curl-noise stream function + point vortices
// (one per BUILD agent, strength follows its work) + transient vortices
// injected by 'land' events at the paper's position + a compressible
// source/sink part. Three solver stages cycle every ~4 s (or tap a tab):
//   ADVECT   particles advect through u (the compressible part clumps them)
//   PROJECT  density -> pressure on a coarse grid (shaded), particles are
//            pushed down -grad p until the field is divergence-free again
//   RESOLVE  particles relax onto a staggered lattice (resolution step)
// meta: n · adaptive dt · CFL, all measured from the live state.
// Expanded: more tracers, quiver overlay, axes, metric sparklines, vortex list
// (side column; portrait overlays put it under the field and the stage tabs).
// The web build's DOM stage tabs (.sv-tabs buttons) are drawn with the canvas
// exactly like their CSS (colours, .25 s ease transitions, progress hairline)
// and hit-tested in pointer().
// =====================================================================
import Foundation

private let MODES = ["ADVECT", "PROJECT", "RESOLVE"]
private let MODE_INFO = [
    "semi-Lagrangian transport of passive tracers through u(x, t)",
    "pressure projection: solve ∇²p = ∇·u*, subtract ∇p",
    "resolution step: relax tracers onto the reference lattice",
]
private let MODE_DUR = 4.2
private let PINK = (r: 233.0, g: 165.0, b: 176.0)

/// a typed array (Float32Array / Float64Array / Uint8Array): fixed size, raw storage, no CoW or bounds checks in the hot loops
private final class Buf<T> {
    let n: Int
    let p: UnsafeMutablePointer<T>
    init(_ n: Int, _ v: T) { self.n = max(1, n); p = .allocate(capacity: self.n); p.initialize(repeating: v, count: self.n) }
    deinit { p.deinitialize(count: n); p.deallocate() }
    func fill(_ v: T) { p.update(repeating: v, count: n) }
}

// ------------------------------------------------------------ field
// stream-function modes (curl noise): u = dψ/dy, v = -dψ/dx  -> exactly divergence-free
private struct PsiMode { let m: Double, n: Double, w: Double, p: Double, a: Double, sx: Double }
private struct SrcMode { let x0: Double, y0: Double, wx: Double, wy: Double, p: Double, s: Double, sig2: Double }
private let FIELD: (psi: [PsiMode], src: [SrcMode]) = {
    let R0 = PL.mulberry32(4242)
    var psi: [PsiMode] = []
    for k in 0..<5 {
        let m = 1 + (R0() * 4).rounded(.down), n = 1 + (R0() * 3).rounded(.down), w = (R0() - 0.5) * 0.9, p = R0() * TAU
        let a = (0.010 + 0.012 * R0()) / (1 + Double(k) * 0.35), sx: Double = R0() < 0.5 ? 1 : -1
        psi.append(PsiMode(m: m, n: n, w: w, p: p, a: a, sx: sx))
    }
    var src: [SrcMode] = []
    for k in 0..<3 {
        let x0 = R0(), y0 = 0.2 + 0.6 * R0(), wx = 0.05 + 0.08 * R0(), wy = 0.07 + 0.1 * R0(), p = R0() * TAU
        src.append(SrcMode(x0: x0, y0: y0, wx: wx, wy: wy, p: p, s: k == 1 ? 0.32 : -0.42, sig2: 0.018 + 0.012 * R0()))
    }
    return (psi, src)
}()
private let NPSI = 5, NSRC = 3, VMAX = 64

/// JS Math.round (half up)
@inline(__always) private func jround(_ x: Double) -> Double { (x + 0.5).rounded(.down) }
/// Number.prototype.toExponential(d)
private func toExp(_ v: Double, _ d: Int) -> String {
    if !v.isFinite { return v.isNaN ? "NaN" : v > 0 ? "Infinity" : "-Infinity" }
    let s = String(format: "%.\(d)e", v)
    guard let ei = s.firstIndex(of: "e"), let ex = Int(s[s.index(after: ei)...]) else { return s }
    return String(s[..<ei]) + "e" + (ex < 0 ? "-" : "+") + String(abs(ex))
}
/// CSS transition-timing-function: ease = cubic-bezier(.25, .1, .25, 1)
private func cssEase(_ x: Double) -> Double {
    if x <= 0 { return 0 }
    if x >= 1 { return 1 }
    let cx = 3 * 0.25, bx = 3 * (0.25 - 0.25) - cx, ax = 1 - cx - bx
    let cy = 3 * 0.1, by = 3 * (1 - 0.1) - cy, ay = 1 - cy - by
    var t = x
    for _ in 0..<8 {
        let xt = ((ax * t + bx) * t + cx) * t - x
        let d = (3 * ax * t + 2 * bx) * t + cx
        if abs(xt) < 1e-6 || abs(d) < 1e-6 { break }
        t -= xt / d
    }
    t = clamp(t)
    return ((ay * t + by) * t + cy) * t
}
@inline(__always) private func mixC(_ a: Color, _ b: Color, _ k: Double) -> Color {
    let f = Float(k)
    return Color(a.r + (b.r - a.r) * f, a.g + (b.g - a.g) * f, a.b + (b.b - a.b) * f, a.a + (b.a - a.a) * f)
}

private final class Vort {
    var x = 0.0, y = 0.0, g = 0.0, g0 = 0.0, c2 = 0.012, ph = 0.0, sgn = 1.0, src = -1
    var age: Double? = nil          // transient ('land') vortices only
    var role: String? = nil
    var paper: Int? = nil
}

/// one .sv-tabs button: CSS state + its .25 s background / colour transitions
private struct Tab {
    var on = false, hover = false
    var bg = Color(hex: "#171717"), fg = Color(hex: "#5d5d5d")          // values the transition started from
    var bgT = Color(hex: "#171717"), fgT = Color(hex: "#5d5d5d")        // targets
    var t0 = -1e9
    var prog = 0.0                                                      // <i> progress hairline (scaleX)
}

final class SolverPanel: Panel {
    var fps: Double { 30 }
    private var api: PanelAPI!
    private var cv: Canvas!
    private var ctx: Ctx!
    private var booted = false
    private var mode = 0, modeT = 0.0, hold = 0.0, auto = true
    private var n = 0
    private var x = Buf<Float>(1, 0), y = Buf<Float>(1, 0), ox = Buf<Float>(1, 0), oy = Buf<Float>(1, 0), vx = Buf<Float>(1, 0), vy = Buf<Float>(1, 0)
    private var wgt = Buf<Float>(1, 0), tx = Buf<Float>(1, 0), ty = Buf<Float>(1, 0), life = Buf<Float>(1, 0), kk = Buf<Float>(1, 0)
    private var A = 3.0, fw = 1.0, fh = 1.0, side = 0.0, tabH = 13.0
    private var bw = 1, bh = 1, sc = 1.0
    private var Lb = Buf<Float>(1, 0), Pb = Buf<Float>(1, 0)
    private var img = Bitmap(1, 1)                    // S.img / S.off: the particle layer
    private var gx = 24, gy = 8
    private var dens = Buf<Float>(1, 0), pres = Buf<Float>(1, 0), shade = Buf<Float>(1, 0), gpx = Buf<Float>(1, 0), gpy = Buf<Float>(1, 0)
    private var shImg = Bitmap(1, 1)                  // S.shc / S.shImg: one texel per pressure cell
    private var shadeAmt = 0.0
    private var vort: [Vort] = [], tvort: [Vort] = [], buildV: [Vort] = []
    private var t = 0.0, dt = 0.016, cfl = 0.4, umax = 0.0, iter = 0, resid = 0.0, ke = 0.0, ens = 0.0
    private var lastReal = 0.0, metaAcc = 1.5
    private let lut = Buf<Float>(1024, 0)
    private let lutPx = Buf<UInt32>(1024, 0)      // tone curve -> premultiplied white pixel
    private let hist = (ke: Series(120), umax: Series(120), cfl: Series(120), res: Series(120), ens: Series(120))
    private var jump = Buf<UInt8>(1, 1)
    private var vgX = 8, vgY = 8
    private var vgU = Buf<Float>(1, 0), vgV = Buf<Float>(1, 0)
    private var useGrid = false, presOk = false, latRows = 0, latCols = 0
    private var portrait = false, below = 0.0, gapT = 0.0, fyOff = 0.0, frameDt = 0.0, pinkAge = 0.0, presRef = 0.0, gradRef = 0.0, histAcc = 0.0
    private var drawnPaused = false, barQ = -1, tabsDirty = false
    private var tabs = [Tab(), Tab(), Tab()]
    private var sweepGrad: Gradient? = nil
    private var quiver: [Double] = []
    private var vlist: [Vort] = []

    // field tables (prepField): everything that depends on t only, once per step
    private let FP = Buf<Double>(3, 0)                                  // A, u0(t), v0(t)
    private let PSI_KX = Buf<Double>(NPSI, 0), PSI_KY = Buf<Double>(NPSI, 0), PSI_PH = Buf<Double>(NPSI, 0), PSI_A = Buf<Double>(NPSI, 0)
    private let VX = Buf<Double>(VMAX, 0), VY = Buf<Double>(VMAX, 0), VG = Buf<Double>(VMAX, 0), VC2 = Buf<Double>(VMAX, 0)
    private let SXs = Buf<Double>(NSRC, 0), SYs = Buf<Double>(NSRC, 0), SEs = Buf<Double>(NSRC, 0), SGs = Buf<Double>(NSRC, 0)
    private var nV = 0, nSrc = 0

    // colours (built once)
    private let cTabBg = Color(hex: "#171717"), cTabFg = Color(hex: "#5d5d5d"), cTabBgH = Color(hex: "#1c1c1c"), cTabFgH = Color(hex: "#9c9c9c")
    private let cTabBgOn = Color(hex: "#4a4a4a"), cTabFgOn = Color(hex: "#f0f0f0"), cTabBar = Color(1, 1, 1, 0.55)

    /* Allocation-free field evaluation: the tables above are filled once per step (prepField); the
       per-tracer queries return (u, v) tuples (no heap traffic in Swift). Same formulae as the web build. */
    private func prepField(_ t: Double, _ compress: Double) {
        let A = self.A
        FP.p[0] = A; FP.p[1] = 0.11 + 0.05 * sin(t * 0.13); FP.p[2] = 0.012 * sin(t * 0.21)
        for k in 0..<NPSI {
            let md = FIELD.psi[k]
            PSI_KX.p[k] = (TAU * md.m) / A * md.sx; PSI_KY.p[k] = TAU * md.n; PSI_PH.p[k] = md.w * t + md.p; PSI_A.p[k] = md.a
        }
        nV = 0
        for q in vort where nV < VMAX {
            if abs(q.g) < 1e-5 { continue }
            VX.p[nV] = q.x; VY.p[nV] = q.y; VG.p[nV] = q.g; VC2.p[nV] = q.c2; nV += 1
        }
        nSrc = 0
        if compress > 0 {
            for k in 0..<NSRC {
                let s = FIELD.src[k]
                SXs.p[k] = (s.x0 * A + s.wx * A * sin(t * 0.17 + s.p)).truncatingRemainder(dividingBy: A); SYs.p[k] = s.y0 + s.wy * sin(t * 0.23 + s.p * 2)
                SEs.p[k] = s.s * compress; SGs.p[k] = s.sig2
            }
            nSrc = NSRC
        }
    }
    /// u(x, y) with the tables of the last prepField
    @inline(__always) private func vel(_ x: Double, _ y: Double) -> (Double, Double) {
        let A = FP.p[0]
        var u = FP.p[1], v = FP.p[2]
        let KX = PSI_KX.p, KY = PSI_KY.p, PH = PSI_PH.p, PA = PSI_A.p
        for k in 0..<NPSI {
            let kx = KX[k], ky = KY[k]
            let c = PA[k] * cos(kx * x + ky * y + PH[k])
            u += ky * c; v -= kx * c
        }
        let vX = VX.p, vY = VY.p, vG = VG.p, vC = VC2.p
        for k in 0..<nV {
            var dx = x - vX[k], dy = y - vY[k]
            dx -= A * jround(dx / A); dy -= jround(dy)
            let r2 = dx * dx + dy * dy, c2 = vC[k]
            let f = (vG[k] * 4 * r2) / ((r2 + c2) * (4 * r2 + c2))   // smoothed point vortex (no exp)
            u -= dy * f; v += dx * f
        }
        for k in 0..<nSrc {
            var dx = x - SXs.p[k], dy = y - SYs.p[k]
            dx -= A * jround(dx / A); dy -= jround(dy)
            let z = 1 + (dx * dx + dy * dy) / SGs.p[k]
            let e = SEs.p[k] / (z * z * z)
            u += dx * e * 4; v += dy * e * 4
        }
        return (u, v)
    }

    /* sampled velocity grid: for the big expanded field it is far cheaper to evaluate u on a
       lattice once per frame and interpolate than to evaluate every tracer analytically */
    private func buildVelGrid(_ t: Double, _ compress: Double) {
        let nx = vgX, ny = vgY, A = self.A, U = vgU.p, V = vgV.p
        prepField(t, compress)
        for j in 0..<ny {
            let yy = Double(j) / Double(ny)
            for i in 0..<nx {
                let (u, v) = vel((Double(i) / Double(nx)) * A, yy)
                U[j * nx + i] = Float(u); V[j * nx + i] = Float(v)
            }
        }
    }
    /// bilinear sample of the velocity grid
    @inline(__always) private func sampleVel(_ x: Double, _ y: Double) -> (Double, Double) {
        let nx = vgX, ny = vgY, U = vgU.p, V = vgV.p
        let fx = (x / A) * Double(nx), fy = y * Double(ny)
        let fi = fx.rounded(.down), fj = fy.rounded(.down)
        let tx = fx - fi, ty = fy - fj
        var i0 = Int(fi), j0 = Int(fj)
        i0 = ((i0 % nx) + nx) % nx; j0 = ((j0 % ny) + ny) % ny
        let i1 = i0 + 1 == nx ? 0 : i0 + 1, j1 = j0 + 1 == ny ? 0 : j0 + 1
        let a = j0 * nx + i0, b = j0 * nx + i1, c = j1 * nx + i0, d = j1 * nx + i1
        let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty), w01 = (1 - tx) * ty, w11 = tx * ty
        return (Double(U[a]) * w00 + Double(U[b]) * w10 + Double(U[c]) * w01 + Double(U[d]) * w11,
                Double(V[a]) * w00 + Double(V[b]) * w10 + Double(V[c]) * w01 + Double(V[d]) * w11)
    }

    // ------------------------------------------------------------ vortices (tied to the sim)
    private func updateVortices(_ dt: Double, _ t: Double) {
        let ags = PL.sim.agents
        let A = self.A
        // persistent vortices: one per build agent; strength follows that agent's work
        var k = 0
        for a in ags {
            if a.role != "build" { continue }
            if buildV.count <= k {
                let q = Vort(); q.x = (0.2 + 0.3 * Double(k)) * A; q.y = 0.3 + 0.2 * Double(k % 2); q.g = 0; q.c2 = 0.012; q.ph = Double(k) * 2.1; q.sgn = k % 2 != 0 ? -1 : 1; q.src = -1
                buildV.append(q)
            }
            let q = buildV[k]
            let work = a.state == "working" ? 0.55 + 0.45 * min(1, a.rate / 2000) : a.state == "dispatch" ? 0.35 : 0.12
            q.g = damp(q.g, q.sgn * 0.014 * work, 1.2, dt)
            q.x = ((0.18 + 0.32 * Double(k)) * A + 0.18 * A * sin(t * 0.07 + q.ph)).truncatingRemainder(dividingBy: A)
            q.y = 0.5 + 0.28 * sin(t * 0.11 + q.ph * 1.7)
            q.src = a.paper
            k += 1
        }
        // transient vortices from 'land' events decay away
        var j = tvort.count - 1
        while j >= 0 {
            let q = tvort[j]
            let age = (q.age ?? 0) + dt
            q.age = age
            q.g = q.g0 * exp(-age / 2.4) * clamp(age / 0.25)
            q.x = (q.x + 0.1 * dt + A).truncatingRemainder(dividingBy: A)
            if age > 9 { tvort.remove(at: j) }
            j -= 1
        }
        // vort = buildV ++ tvort, refilled in place (no fresh array per frame)
        vort.removeAll(keepingCapacity: true)
        vort.append(contentsOf: buildV)
        vort.append(contentsOf: tvort)
    }
    private func onLand(_ d: Ev) {
        if !booted { return }
        let A = self.A
        let role = d.role
        let sgn: Double = (d.paper + d.agent) % 2 != 0 ? 1 : -1
        let q = Vort()
        q.g0 = sgn * (role == "build" ? 0.016 : role == "review" ? 0.011 : 0.008)
        q.x = ((Double(d.paper) + 0.5) / 64) * A; q.y = 0.18 + 0.64 * fract(Double(d.paper) * 0.618 + Double(d.agent) * 0.27)
        q.g = 0; q.c2 = 0.006; q.age = 0; q.role = role; q.paper = d.paper
        tvort.append(q)
        if tvort.count > 8 { tvort.removeFirst() }
    }

    // ------------------------------------------------------------ particles
    private func seedParticles(_ nn: Int) {
        let r = PL.mulberry32(UInt32(1536 + nn))
        let A = self.A
        let old: (x: Buf<Float>, y: Buf<Float>, n: Int)? = n > 0 ? (x, y, n) : nil
        n = nn
        x = Buf(nn, 0); y = Buf(nn, 0); ox = Buf(nn, 0); oy = Buf(nn, 0)
        vx = Buf(nn, 0); vy = Buf(nn, 0); tx = Buf(nn, 0); ty = Buf(nn, 0)
        wgt = Buf(nn, 0); life = Buf(nn, 0); kk = Buf(nn, 0)
        let X = x.p, Y = y.p
        for i in 0..<nn {
            if let o = old, i < o.n { X[i] = Float(Double(o.x.p[i]).truncatingRemainder(dividingBy: A)); Y[i] = o.y.p[i] }
            else { X[i] = Float(r() * A); Y[i] = Float(r()) }
            ox.p[i] = X[i]; oy.p[i] = Y[i]
            let q = r()
            // mostly faint grey tracers, a handful of bright marker particles
            wgt.p[i] = Float(q < 0.035 ? 2.4 : q < 0.17 ? 0.85 : 0.26 + 0.16 * r())
            life.p[i] = Float(4 + r() * 18)
            kk.p[i] = Float(0.7 + 0.6 * r())
        }
        if mode == 2 { assignLattice() }
    }
    private func assignLattice() {
        let n = self.n, A = self.A
        // staggered lattice with ~n sites that fills the field's aspect
        let rows = max(2, Int(jround((Double(n) / A).squareRoot())))
        let cols = Int((Double(n) / Double(rows)).rounded(.up))
        let Y = y.p, X = x.p
        var idx = Array(0..<n)
        idx.sort { Y[$0] < Y[$1] }
        for r in 0..<rows {
            let lo = r * cols, hi = min(n, (r + 1) * cols)
            if lo >= hi { break }
            var chunk = Array(idx[lo..<hi])
            chunk.sort { X[$0] < X[$1] }
            let m = chunk.count
            let stag = Double(r % 2) * 0.5
            for c in 0..<m {
                let i = chunk[c]
                tx.p[i] = Float(((Double(c) + 0.25 + stag * 0.5 + Double(cols - m) * 0.5) / Double(cols)) * A)
                ty.p[i] = Float((Double(r) + 0.5) / Double(rows))
            }
        }
        latRows = rows; latCols = cols
    }

    // ------------------------------------------------------------ density / pressure (PROJECT)
    private func computePressure() {
        let gx = self.gx, gy = self.gy, n = self.n
        let d = dens.p; dens.fill(0)
        let A = self.A, X = x.p, Y = y.p
        // cloud-in-cell deposit (bilinear to the 4 nearest cell centres, periodic): a smooth density
        for i in 0..<n {
            let fx = (Double(X[i]) / A) * Double(gx) - 0.5, fy = Double(Y[i]) * Double(gy) - 0.5
            let fi = fx.rounded(.down), fj = fy.rounded(.down)
            var i0 = Int(fi), j0 = Int(fj)
            let tx = Float(fx - fi), ty = Float(fy - fj)
            let i1 = i0 + 1 >= gx ? 0 : i0 + 1, j1 = j0 + 1 >= gy ? 0 : j0 + 1
            if i0 < 0 { i0 = gx - 1 }; if j0 < 0 { j0 = gy - 1 }
            d[j0 * gx + i0] += (1 - tx) * (1 - ty); d[j0 * gx + i1] += tx * (1 - ty)
            d[j1 * gx + i0] += (1 - tx) * ty; d[j1 * gx + i1] += tx * ty
        }
        let rho0 = Double(n) / Double(gx * gy)
        let p = pres.p
        var rs = 0.0
        for j in 0..<gy { for i in 0..<gx {
            // 3x3 smoothing (periodic) -> pressure ~ density excess
            var s = 0.0, wsum = 0.0
            for b in -1...1 { for a in -1...1 {
                let w: Double = a == 0 && b == 0 ? 4 : a == 0 || b == 0 ? 2 : 1
                s += w * Double(d[((j + b + gy) % gy) * gx + ((i + a + gx) % gx)]); wsum += w
            } }
            let v = s / wsum / rho0 - 1
            p[j * gx + i] = Float(v); rs += v * v
        } }
        resid = (rs / Double(gx * gy)).squareRoot()
        // ∇p at the cell centres by central differences; sampled bilinearly below, so the
        // correction is continuous (no particle pile-up along cell edges)
        let GX = gpx.p, GY = gpy.p
        let sx = Double(gx) / (2 * A), sy = Double(gy) / 2
        for j in 0..<gy {
            let jm = (j - 1 + gy) % gy, jp = (j + 1) % gy
            for i in 0..<gx {
                let im = (i - 1 + gx) % gx, ip = (i + 1) % gx
                GX[j * gx + i] = Float(Double(p[j * gx + ip] - p[j * gx + im]) * sx)
                GY[j * gx + i] = Float(Double(p[jp * gx + i] - p[jm * gx + i]) * sy)
            }
        }
    }
    /// ∇p (bilinear over the cell-centred central differences)
    @inline(__always) private func gradP(_ x: Double, _ y: Double) -> (Double, Double) {
        let gx = self.gx, gy = self.gy
        let fx = (x / A) * Double(gx) - 0.5, fy = y * Double(gy) - 0.5
        let fi = fx.rounded(.down), fj = fy.rounded(.down)
        let tx = fx - fi, ty = fy - fj
        var i0 = Int(fi), j0 = Int(fj)
        i0 = ((i0 % gx) + gx) % gx; j0 = ((j0 % gy) + gy) % gy
        let i1 = i0 + 1 >= gx ? 0 : i0 + 1, j1 = j0 + 1 >= gy ? 0 : j0 + 1
        let a = j0 * gx + i0, b = j0 * gx + i1, c = j1 * gx + i0, e = j1 * gx + i1
        let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty), w01 = (1 - tx) * ty, w11 = tx * ty
        let GX = gpx.p, GY = gpy.p
        return (Double(GX[a]) * w00 + Double(GX[b]) * w10 + Double(GX[c]) * w01 + Double(GX[e]) * w11,
                Double(GY[a]) * w00 + Double(GY[b]) * w10 + Double(GY[c]) * w01 + Double(GY[e]) * w11)
    }

    // ------------------------------------------------------------ step
    private func step(_ h: Double, _ fresh: Bool) {
        let n = self.n, A = self.A
        let mode = self.mode
        let ramp = clamp(modeT / 1.5)
        let compress = mode == 0 ? ramp * 1.15 : 0
        let flowAmt: Double = mode == 0 ? 1 : mode == 1 ? 0.4 : 0
        let kpF = 0.6 + 0.4 * ramp
        let X = x.p, Y = y.p, VXa = vx.p, VYa = vy.p, TX = tx.p, TY = ty.p, KK = kk.p
        let useGrid = self.useGrid
        var umax = 0.0, ke = 0.0
        // the pressure field is rebuilt once per panel frame (first substep): particles move a
        // fraction of a cell between substeps, so re-depositing every substep only multiplied the cost
        if mode == 1 && (fresh || !presOk) { computePressure(); presOk = true }
        if flowAmt > 0 && !useGrid { prepField(t, compress) }
        for i in 0..<n {
            var x = Double(X[i]), y = Double(Y[i])
            var u = 0.0, v = 0.0
            if flowAmt > 0 {
                let q = useGrid ? sampleVel(x, y) : vel(x, y)
                u = q.0 * flowAmt; v = q.1 * flowAmt
            }
            if mode == 1 {
                let g = gradP(x, y)
                let kp = 0.011 * Double(KK[i]) * kpF
                u -= g.0 * kp; v -= g.1 * kp
            }
            if mode == 2 {
                // critically damped spring to the lattice site (shortest periodic path)
                var dx = Double(TX[i]) - x; dx -= A * jround(dx / A)
                let dy = Double(TY[i]) - y
                let k = 9 * Double(KK[i]), c = 2 * k.squareRoot()
                let vx0 = Double(VXa[i]), vy0 = Double(VYa[i])
                let nvx = vx0 + (k * dx - c * vx0) * h, nvy = vy0 + (k * dy - c * vy0) * h
                VXa[i] = Float(nvx); VYa[i] = Float(nvy)
                u = Double(VXa[i]); v = Double(VYa[i])
            } else {
                VXa[i] = Float(u); VYa[i] = Float(v)
            }
            x += u * h; y += v * h
            if x < 0 { x += A } else if x >= A { x -= A }
            if y < 0 { y += 1 } else if y >= 1 { y -= 1 }
            X[i] = Float(x); Y[i] = Float(y)
            let sp = u * u + v * v
            ke += sp
            if sp > umax { umax = sp }
        }
        self.umax = umax.squareRoot()
        self.ke = 0.5 * ke / Double(n)
        if mode == 1 { iter += 1 }
    }
    private func respawn() {
        // keep the tracer density even: a few particles per second re-enter at random spots (ADVECT only)
        if mode != 0 { return }
        let A = self.A, n = self.n, L = life.p, X = x.p, Y = y.p, OX = ox.p, OY = oy.p, J = jump.p, fdt = Float(frameDt)
        for i in 0..<n {
            L[i] -= fdt
            if L[i] < 0 {
                L[i] = Float(6 + Double.random(in: 0..<1) * 16)
                X[i] = Float(Double.random(in: 0..<1) * A); OX[i] = X[i]
                Y[i] = Float(Double.random(in: 0..<1)); OY[i] = Y[i]
                J[i] = 1
            }
        }
    }

    // ------------------------------------------------------------ buffers
    private func rebuild() {
        let ex = api.expanded
        tabH = ex ? 24 : clamp(jround(cv.h * 0.12), 11, 16)
        // portrait overlay (phone / tall): metrics + vortex list go under the field instead of beside it
        portrait = ex && (cv.w < 560 || cv.w / cv.h < 0.8)
        side = ex && !portrait ? clamp(jround(cv.w * 0.2), 200, 280) : 0
        below = portrait ? jround(clamp(cv.h * 0.44, 250, 420)) : 0
        let gap = ex ? 12 : max(5, jround(cv.h * 0.06))
        gapT = gap
        fw = max(10, cv.w - (side > 0 ? side + 18 : 0))
        fh = max(10, cv.h - tabH - gap - (ex ? 16 : 0) - below)
        fyOff = 0
        let oldA = A
        A = fw / fh
        // buffer resolution: device px, capped
        let maxPix = ex ? 7.5e5 : 6e5
        sc = min(cv.dpr, (maxPix / (fw * fh)).squareRoot())
        bw = max(4, Int(jround(fw * sc)))
        bh = max(4, Int(jround(fh * sc)))
        Lb = Buf(bw * bh, 0)
        Pb = Buf(bw * bh, 0)
        img = Bitmap(bw, bh)
        img.premultiplied = true
        // coarse pressure grid ~9 css px cells
        gx = Int(clamp(jround(fw / (ex ? 22 : 10)), 8, 72))
        gy = Int(clamp(jround(fh / (ex ? 22 : 10)), 4, 40))
        dens = Buf(gx * gy, 0); pres = Buf(gx * gy, 0); shade = Buf(gx * gy, 0)
        gpx = Buf(gx * gy, 0); gpy = Buf(gx * gy, 0)
        shImg = Bitmap(gx, gy)
        // tone curve
        for k in 0..<1024 { lut.p[k] = Float(1 - exp(-(Double(k) / 256) * 1.35)); let a = UInt32(lut.p[k] * 255); lutPx.p[k] = (a << 24) | (a << 16) | (a << 8) | a }
        let nn = ex ? Int(clamp(jround((fw * fh) / 140 / 256) * 256, 2048, 6144)) : 1536
        vgY = ex ? 48 : 24; vgX = max(8, Int(jround(Double(vgY) * A)))
        vgU = Buf(vgX * vgY, 0); vgV = Buf(vgX * vgY, 0)
        useGrid = Double(nn) > Double(vgX * vgY) * 0.75
        if nn != n || abs(oldA - A) > 1e-3 {
            // rescale existing positions to the new aspect so the flow doesn't jump
            if n > 0 { for i in 0..<n { x.p[i] = Float(Double(x.p[i]) * (A / oldA)) } }
            seedParticles(nn)
        }
        jump = Buf(n, 1)
        // RESOLVE sweep hairline gradient (built once per size)
        let g = ctx.createLinearGradient(0, 0, 0, fh)
        g.addColorStop(0, Color(1, 1, 1, 0)); g.addColorStop(0.5, Color(1, 1, 1, 0.22)); g.addColorStop(1, Color(1, 1, 1, 0))
        sweepGrad = g
    }

    // ------------------------------------------------------------ render
    /// RESOLVE: x of the resampling sweep that crosses the settled lattice (field units), -1 when idle
    private func scanX() -> Double {
        if mode != 2 || modeT <= 1.2 { return -1 }
        let span = MODE_DUR - 1.4
        return (((modeT - 1.2).truncatingRemainder(dividingBy: span)) / span) * A * 1.1 - A * 0.05
    }
    private func splat() {
        let X = x.p, Y = y.p, OX = ox.p, OY = oy.p, J = jump.p, WG = wgt.p, SH = shade.p, Lp = Lb.p, Pp = Pb.p
        let n = self.n, bw = self.bw, bh = self.bh, A = self.A, gx = self.gx, gy = self.gy
        let shadeAmt = self.shadeAmt, pinkMode = mode == 1, scan = scanX(), headK = mode == 2 ? 0.5 : 0.9
        // head emphasis (headK): strong in ADVECT/PROJECT (dots), lighter once tracers sit on the lattice
        let sx = Double(bw) / A, sy = Double(bh)
        for i in 0..<n {
            let xi = Double(X[i]), yi = Double(Y[i])
            let x1 = xi * sx, y1 = yi * sy
            var x0 = Double(OX[i]) * sx, y0 = Double(OY[i]) * sy
            OX[i] = X[i]; OY[i] = Y[i]
            if J[i] != 0 { J[i] = 0; x0 = x1; y0 = y1 }
            let dx = x1 - x0, dy = y1 - y0
            let len = (dx * dx + dy * dy).squareRoot()
            if len > Double(bw) * 0.3 { x0 = x1; y0 = y1 } // wrapped
            let steps = min(24, max(1, Int(len.rounded(.up))))
            var w0 = Double(WG[i]) * 0.9
            if scan >= 0 {
                // RESOLVE: a resampling sweep crosses the settled lattice
                // bright at the sweep front, a short afterglow behind it
                let d = (xi - scan) / (A * 0.026)
                w0 *= 1 + 3.2 * exp(-d * d) + (d < 0 ? 0.9 * exp(d / 4) : 0)
            }
            let w = w0 / Double(steps).squareRoot(), wh = w0 * 0.5 * headK
            var pk = 0.0
            if pinkMode {
                let ci = min(gx - 1, Int(((xi / A) * Double(gx)).rounded(.down))) + min(gy - 1, Int((yi * Double(gy)).rounded(.down))) * gx
                let pc = abs(Double(SH[ci])) * 1.1 - 0.3
                pk = (pc < 0 ? 0 : pc > 1 ? 1 : pc) * shadeAmt
            }
            for s in 1...steps {
                let f = Double(s) / Double(steps)
                let px = x0 + dx * f, py = y0 + dy * f
                let ix = Int(px), iy = Int(py)                 // px | 0
                if ix < 0 || iy < 0 || ix >= bw - 1 || iy >= bh - 1 { continue }
                let fx = px - Double(ix), fy = py - Double(iy)
                // tail -> head ramp, plus a solid head so every tracer reads as a dot with a short tail
                let ww = s == steps ? w * 0.85 + wh : w * (0.25 + 0.6 * f)
                let o = iy * bw + ix
                let a00 = Float((1 - fx) * (1 - fy) * ww), a10 = Float(fx * (1 - fy) * ww), a01 = Float((1 - fx) * fy * ww), a11 = Float(fx * fy * ww)
                Lp[o] += a00; Lp[o + 1] += a10; Lp[o + bw] += a01; Lp[o + bw + 1] += a11
                if pk > 0 { let k = Float(pk); Pp[o] += a00 * k; Pp[o + 1] += a10 * k; Pp[o + bw] += a01 * k; Pp[o + bw + 1] += a11 * k }
            }
        }
    }
    /* the per-pixel loops: float luminance (+ pink share) -> RGBA particle layer. The bitmap is written
       premultiplied (what putImageData converts to), through a 1024-entry tone table of finished pixels,
       so the loops stay branch-light and the upload needs no conversion pass */
    private func resolveGrey(_ N: Int, _ dec: Float) {
        let Lp = Lb.p, tab = lutPx.p
        img.data.withUnsafeMutableBytes { raw in
            raw.withMemoryRebound(to: UInt32.self) { u32 in
                let o = u32.baseAddress!
                for i in 0..<N {
                    let l = Lp[i] * dec
                    Lp[i] = l
                    o[i] = l < 0.003 ? 0 : tab[l < 3.99 ? Int(l * 256) : 1023]
                }
            }
        }
    }
    private func resolvePink(_ N: Int, _ dec: Float, _ decP: Float) {
        let Lp = Lb.p, Pp = Pb.p, lut = self.lut.p, tab = lutPx.p
        let pr = Float(PINK.r), pg = Float(PINK.g), pb = Float(PINK.b)
        img.data.withUnsafeMutableBytes { raw in
            raw.withMemoryRebound(to: UInt32.self) { u32 in
                let o = u32.baseAddress!
                for i in 0..<N {
                    let l = Lp[i] * dec; Lp[i] = l
                    let p = Pp[i] * decP; Pp[i] = p
                    if l < 0.003 { o[i] = 0; continue }
                    let li = l < 3.99 ? Int(l * 256) : 1023
                    if p <= 0.002 { o[i] = tab[li]; continue }
                    let q = min(1, p / (l + 0.02))
                    let r = UInt32(255 + (pr - 255) * q), g = UInt32(255 + (pg - 255) * q), b = UInt32(255 + (pb - 255) * q)
                    let a = UInt32(lut[li] * 255)
                    o[i] = (a << 24) | (((b * a + 127) / 255) << 16) | (((g * a + 127) / 255) << 8) | ((r * a + 127) / 255)
                }
            }
        }
    }
    private func resolveBuffer(_ dt: Double) {
        let N = bw * bh
        let tau = mode == 2 ? 0.06 : 0.075
        let dec = Float(exp(-dt / tau)), decP = Float(exp(-dt / (tau * 1.4)))
        if mode != 1 && pinkAge > 2 { resolveGrey(N, dec) }
        else {
            if mode != 1 && pinkAge > 1.9 { Pb.fill(0) }
            resolvePink(N, dec, decP)
        }
        img.markDirty()     // putImageData
    }
    private func updateShade(_ dt: Double) {
        let want: Double = mode == 1 ? 1 : 0
        shadeAmt = damp(shadeAmt, want, want > 0 ? 5 : 3, dt)
        if shadeAmt < 0.005 { return }
        let P = pres.p, sh = shade.p, nsh = gx * gy
        if mode == 1 {
            // normalise by the RMS captured as the stage begins, so the shading visibly relaxes as the solve converges
            if modeT < 0.6 { presRef = max(presRef, resid) }
            let inv = 1 / max(0.05, (presRef > 0 ? presRef : resid) * 1.6)
            let e = exp(-8 * dt)   // damp(cur, target, 8, dt), inlined
            for k in 0..<nsh {
                var tg = Double(P[k]) * inv; tg = tg < -1 ? -1 : tg > 1.6 ? 1.6 : tg
                sh[k] = Float(tg + (Double(sh[k]) - tg) * e)
            }
        }
        // pressure -> tiny RGBA texture (one texel per cell), drawn scaled with bilinear filtering
        shImg.data.withUnsafeMutableBytes { raw in
            let u = raw.baseAddress!
            for k in 0..<nsh {
                let v = Double(sh[k])
                let px: UInt32 = v >= 0 ? (UInt32(min(46, v * 30)) << 24) | 0x00ffffff : (UInt32(min(120, -v * 120)) << 24)
                u.storeBytes(of: px, toByteOffset: k << 2, as: UInt32.self)
            }
        }
        shImg.markDirty()
    }
    private func drawField() {
        let fw = self.fw, fh = self.fh
        let sa = shadeAmt
        if sa > 0.005 {
            ctx.save()
            ctx.globalAlpha = sa
            ctx.imageSmoothingEnabled = true
            ctx.drawImage(shImg, 0, 0, fw, fh)
            // the pressure grid itself: hairlines on cell boundaries
            ctx.beginPath()
            for i in 1..<gx { let x = jround((Double(i) / Double(gx)) * fw) + 0.5; ctx.moveTo(x, 0); ctx.lineTo(x, fh) }
            for j in 1..<gy { let y = jround((Double(j) / Double(gy)) * fh) + 0.5; ctx.moveTo(0, y); ctx.lineTo(fw, y) }
            ctx.strokeStyle = Color(1, 1, 1, 0.045)
            ctx.lineWidth = 1
            ctx.stroke()
            ctx.restore()
        }
        ctx.imageSmoothingEnabled = sc < cv.dpr * 0.98
        ctx.drawImage(img, 0, 0, fw, fh)
    }

    private func drawOverlay() {
        let ex = api.expanded
        let fw = self.fw, fh = self.fh
        // RESOLVE: the resampling sweep as a hairline
        let scv = scanX()
        if scv >= 0 && scv <= A {
            let px = jround((scv / A) * fw) + 0.5
            if let g = sweepGrad { ctx.fillGradient = g }
            ctx.fillRect(px - 0.5, 0, 1, fh)
            if ex {
                ctx.font = PL.font(8, 400); ctx.fillStyle = Color(1, 1, 1, 0.45)
                ctx.fillText("resample x=\(PL.toFixed(scv / A, 2))", px + 5, 12)
            }
        }
        // expanded: quiver, axes, frame
        if ex {
            ctx.strokeStyle = Color(1, 1, 1, 0.07)
            ctx.lineWidth = 1
            ctx.strokeRect(0.5, 0.5, fw - 1, fh - 1)
            if shadeAmt > 0.05 {
                // projection correction -grad p on a sparse lattice of pressure cells (what PROJECT subtracts).
                // Lengths use the scale captured when the stage began, so arrows shrink as the solve converges.
                let gxs = gx, gys = gy, cell = fw / Double(gxs)
                quiver.removeAll(keepingCapacity: true)
                var ms = 0.0, cnt = 0
                var j = 1
                while j < gys {
                    var i = 1
                    while i < gxs {
                        let g = gradP(((Double(i) + 0.5) / Double(gxs)) * A, (Double(j) + 0.5) / Double(gys))
                        let gxp = -g.0, gyp = -g.1
                        let m = (gxp * gxp + gyp * gyp).squareRoot()
                        ms += m * m; cnt += 1
                        quiver.append(Double(i)); quiver.append(Double(j)); quiver.append(gxp); quiver.append(gyp); quiver.append(m)
                        i += 2
                    }
                    j += 2
                }
                let rms = (ms / Double(max(1, cnt))).squareRoot()
                if mode == 1 && modeT < 0.5 { gradRef = max(gradRef, rms) }
                let ref = max(1e-6, gradRef > 0 ? gradRef : rms)
                ctx.beginPath()
                var k = 0
                while k < quiver.count {
                    defer { k += 5 }
                    let m = quiver[k + 4]
                    if m < ref * 0.3 { continue }
                    let L = cell * 1.25 * pow(min(1.6, m / ref), 0.75)
                    let ux = quiver[k + 2] / m, uy = quiver[k + 3] / m
                    let px = ((quiver[k] + 0.5) / Double(gxs)) * fw, py = ((quiver[k + 1] + 0.5) / Double(gys)) * fh
                    let ex2 = px + ux * L * 0.5, ey = py + uy * L * 0.5
                    ctx.moveTo(px - ux * L * 0.5, py - uy * L * 0.5); ctx.lineTo(ex2, ey)
                    ctx.moveTo(ex2 - ux * 3 - uy * 2, ey - uy * 3 + ux * 2); ctx.lineTo(ex2, ey); ctx.lineTo(ex2 - ux * 3 + uy * 2, ey - uy * 3 - ux * 2)
                }
                ctx.strokeStyle = Color(r255: 233, g255: 165, b255: 176, a: jround(0.42 * shadeAmt * 1000) / 1000)   // toFixed(3)
                ctx.lineWidth = 1
                ctx.stroke()
            }
            // vortex markers
            for q in vort {
                if abs(q.g) < 0.0015 || mode == 2 { continue }
                let px = (q.x / A) * fw, py = q.y * fh
                let r = 4 + min(10, abs(q.g) * 600)
                ctx.beginPath(); ctx.arc(px, py, r, 0, TAU)
                ctx.strokeStyle = q.role == "review" ? PL.rgba(PL.C.pink, 0.5) : Color(1, 1, 1, 0.28)
                ctx.stroke()
                ctx.fillStyle = Color(1, 1, 1, 0.5)
                ctx.font = PL.font(8, 400)
                ctx.fillText(q.g > 0 ? "+Γ" : "−Γ", px + r + 3, py + 3)
            }
            // axes
            ctx.font = PL.font(8, 400)
            ctx.fillStyle = Color(1, 1, 1, 0.3)
            let yt = fh + 11
            for k in 0...8 {
                let px = (Double(k) / 8) * fw
                ctx.fillRect(jround(px) - (k == 8 ? 1 : 0), fh, 1, 3)
                ctx.textAlign = k == 0 ? .left : k == 8 ? .right : .center
                ctx.fillText(PL.toFixed((Double(k) / 8) * A, 2), px, yt)
            }
            ctx.textAlign = .left
        }
    }

    /* expanded side column: metrics + sparklines + vortex list */
    private func drawSide() {
        // landscape: a column at the right; portrait: a block under the field + tabs, metrics in 2 columns
        let P = portrait
        let x0 = P ? 0 : cv.w - side, w = P ? cv.w : side
        let sim = PL.sim!
        var y = P ? jround(fh + 16 + gapT + tabH + 12) : 4
        ctx.font = PL.font(8, 500); ctx.letterSpacing = 0.8; ctx.fillStyle = Color(1, 1, 1, 0.4)
        ctx.fillText("SOLVER STAGE", x0, y + 8); ctx.letterSpacing = 0
        ctx.font = PL.font(16, 700); ctx.fillStyle = Color(hex: "#f2f2f2")
        ctx.fillText(MODES[mode], x0, y + 30)
        ctx.font = PL.font(9, 400); ctx.fillStyle = Color(1, 1, 1, 0.45)
        if P { ctx.fillText(Double(MODE_INFO[mode].unicodeScalars.count) * 5.5 < w - 110 ? MODE_INFO[mode] : "", x0 + 110, y + 30); y += 44 }
        else { wrapText(MODE_INFO[mode], x0, y + 46, w, 12); y += 78 }
        let rows: [(String, Series, Int)] = [
            ("KINETIC ENERGY", hist.ke, 0), ("MAX |u|", hist.umax, 1), ("CFL", hist.cfl, 2), ("|∇·u| RESIDUAL", hist.res, 0), ("ENSTROPHY", hist.ens, 0),
        ]
        let colW = P ? (w - 16) / 2 : w
        for (k, row) in rows.enumerated() {
            let (lab, ser, fmt) = row
            let mx0 = P ? x0 + Double(k % 2) * (colW + 16) : x0
            let my = P ? y + Double(k / 2) * 44 : y + Double(k) * 44
            ctx.font = PL.font(8, 500); ctx.letterSpacing = 0.64; ctx.fillStyle = Color(1, 1, 1, 0.4)
            ctx.fillText(lab, mx0, my + 8); ctx.letterSpacing = 0
            ctx.font = PL.font(10, 500); ctx.fillStyle = Color(hex: "#e6e6e6"); ctx.textAlign = .right
            let lv = Double(Float(ser.last()))
            ctx.fillText(fmt == 0 ? toExp(lv, 2) : fmt == 1 ? PL.toFixed(lv, 3) : PL.toFixed(lv, 2), mx0 + colW, my + 8); ctx.textAlign = .left
            // sparkline
            var mn = Double.infinity, mx = -Double.infinity
            for k2 in 0..<ser.n { let v = Double(Float(ser.get(k2))); if v < mn { mn = v }; if v > mx { mx = v } }
            if mx - mn < 1e-9 { mx = mn + 1e-9 }
            ctx.beginPath()
            for k2 in 0..<ser.n {
                let px = mx0 + (Double(k2) / Double(ser.n - 1)) * colW, py = my + 30 - ((Double(Float(ser.get(k2))) - mn) / (mx - mn)) * 16
                if k2 > 0 { ctx.lineTo(px, py) } else { ctx.moveTo(px, py) }
            }
            ctx.strokeStyle = Color(1, 1, 1, 0.55); ctx.lineWidth = 1; ctx.stroke()
            ctx.fillStyle = Color(1, 1, 1, 0.08); ctx.fillRect(mx0, my + 31, colW, 1)
        }
        y += Double(P ? (rows.count + 1) / 2 : rows.count) * 44
        // vortex table
        ctx.font = PL.font(8, 500); ctx.letterSpacing = 0.64; ctx.fillStyle = Color(1, 1, 1, 0.4)
        ctx.fillText("VORTICES · SOURCE", x0, y + 8); ctx.letterSpacing = 0
        y += 20
        ctx.font = PL.font(9, 400)
        vlist.removeAll(keepingCapacity: true)
        for q in vort where abs(q.g) > 0.0008 { vlist.append(q) }
        let keep = P ? 6 : 9
        if vlist.count > keep { vlist.removeFirst(vlist.count - keep) }
        for q in vlist {
            if y > cv.h - (P ? 6 : 30) { break }
            let src = q.paper ?? q.src
            ctx.fillStyle = q.age != nil ? Color(1, 1, 1, 0.75) : Color(1, 1, 1, 0.5)
            ctx.fillText("Γ \(q.g >= 0 ? "+" : "−")\(PL.toFixed(abs(q.g * 1000), 1))e-3", x0, y)
            ctx.fillStyle = Color(1, 1, 1, 0.35)
            ctx.fillText("(\(PL.toFixed(q.x / A, 2)), \(PL.toFixed(q.y, 2)))", x0 + 96, y)
            ctx.fillStyle = q.role == "review" ? PL.C.pink : Color(1, 1, 1, 0.55)
            ctx.textAlign = .right
            ctx.fillText(src >= 0 ? sim.papers[src].id + (q.age != nil ? " " + (q.role ?? "") : " build") : "—", x0 + w, y)
            ctx.textAlign = .left
            y += 14
        }
    }
    private func wrapText(_ s: String, _ x: Double, _ y0: Double, _ w: Double, _ lh: Double) {
        var y = y0
        var line = ""
        for wd in s.split(separator: " ", omittingEmptySubsequences: false) {
            let t = line.isEmpty ? String(wd) : line + " " + wd
            if ctx.measureText(t).width > w && !line.isEmpty { ctx.fillText(line, x, y); y += lh; line = String(wd) } else { line = t }
        }
        if !line.isEmpty { ctx.fillText(line, x, y) }
    }

    // ------------------------------------------------------------ tabs (the web build's .sv-tabs DOM buttons, drawn)
    /* CSS: .sv-tabs{left:0;bottom:0;display:flex;gap:6px} (expanded 10px), width = field width, height = tabH;
       button: padding-left 5px (expanded 10px), font 500 7px/1 (deck: clamp(tabH*.55, 7, 9) px, expanded 10px),
       letter-spacing .1em, bg #171717 / colour #5d5d5d; :hover #1c1c1c / #9c9c9c; .on #4a4a4a / #f0f0f0;
       transition background .25s, color .25s; <i> progress hairline 1px at the bottom, rgba(255,255,255,.55);
       portrait overlays put the strip right under the field (axes) instead of at the bottom */
    private var tabTop: Double { portrait ? jround(fh + 16 + gapT) : cv.h - tabH }
    private var tabGap: Double { api.expanded ? 10 : 6 }
    private var tabW: Double { (fw - 2 * tabGap) / 3 }
    private func tabAt(_ px: Double, _ py: Double) -> Int {
        let top = tabTop
        if py < top || py >= top + tabH || px < 0 || px >= fw { return -1 }
        let w = tabW, g = tabGap
        for k in 0..<3 { let x0 = Double(k) * (w + g); if px >= x0 && px < x0 + w { return k } }
        return -1
    }
    /// re-target a tab's colours after its :hover / .on state changed (starts the .25 s transition from the current value)
    private func retarget(_ k: Int) {
        let now = PL.time.real
        let (bg, fg) = tabColors(k, now)
        let tb = tabs[k].on ? cTabBgOn : tabs[k].hover ? cTabBgH : cTabBg
        let tf = tabs[k].on ? cTabFgOn : tabs[k].hover ? cTabFgH : cTabFg
        if tb == tabs[k].bgT && tf == tabs[k].fgT { return }
        tabs[k].bg = bg; tabs[k].fg = fg; tabs[k].bgT = tb; tabs[k].fgT = tf; tabs[k].t0 = now
    }
    private func tabColors(_ k: Int, _ now: Double) -> (Color, Color) {
        let e = cssEase((now - tabs[k].t0) / 0.25)
        return (mixC(tabs[k].bg, tabs[k].bgT, e), mixC(tabs[k].fg, tabs[k].fgT, e))
    }
    private var tabsAnimating: Bool { tabs.contains { PL.time.real - $0.t0 < 0.25 } }
    private func drawTabs() {
        let ex = api.expanded
        let top = tabTop, w = tabW, g = tabGap
        // deck tab labels grow with the tab height on big screens (never below 7 px); expanded uses the CSS 10 px
        let fs = ex ? 10 : (clamp(tabH * 0.55, 7, 9) * 10).rounded() / 10
        let pad: Double = ex ? 10 : 5
        let base = top + (tabH - fs) / 2 + fs * 0.86     // line-height 1, content centred in the button
        let now = PL.time.real
        ctx.font = PL.font(fs, 500)
        ctx.letterSpacing = fs * 0.1
        ctx.textAlign = .left; ctx.textBaseline = .alphabetic
        for k in 0..<3 {
            let x0 = Double(k) * (w + g)
            let (bg, fg) = tabColors(k, now)
            ctx.fillStyle = bg
            ctx.fillRect(x0, top, w, tabH)
            ctx.save()
            ctx.beginPath(); ctx.rect(x0, top, w, tabH); ctx.clip()     // overflow: hidden
            ctx.fillStyle = fg
            ctx.fillText(MODES[k], x0 + pad, base)
            if tabs[k].prog > 0 { ctx.fillStyle = cTabBar; ctx.fillRect(x0, top + tabH - 1, w * tabs[k].prog, 1) }
            ctx.restore()
        }
        ctx.letterSpacing = 0
    }
    private func setMode(_ k: Int, _ user: Bool) {
        if k == mode && !user { return }
        let prev = mode
        mode = k; modeT = 0
        if user { hold = 9 }   // a click pins the stage for a moment before the cycle resumes
        if k == 2 { assignLattice(); for i in 0..<n { vx.p[i] *= 0.5; vy.p[i] *= 0.5 } }
        if k == 1 { iter = 0; gradRef = 0; presRef = 0 }
        if prev == 2 && k == 0 { for i in 0..<n { life.p[i] = Float(2 + Double.random(in: 0..<1) * 20) } }
        for i in 0..<3 { tabs[i].on = i == k; if i != k { tabs[i].prog = 0 }; retarget(i) }
        barQ = -1
    }

    // ------------------------------------------------------------ panel
    func setup(_ api: PanelAPI) {
        self.api = api
        cv = api.canvas()
        ctx = cv.ctx
        PL.bus.on(.land) { [weak self] e in self?.onLand(e) }
        tabs[0].on = true; retarget(0); tabs[0].t0 = -1e9
        lastReal = PL.time.real
    }
    /// init(): built on the first frame, once the body has its real size (the web canvas is sized at init)
    private func boot() {
        booted = true
        rebuild()
        cv.dirty = false
        setMode(0, false)
        // pre-roll so the first frame already shows a developed flow
        frameDt = 1 / 30
        updateVortices(0.5, 0)
        for _ in 0..<40 { t += 1 / 30; step(1 / 30, true) }
        // (warmPaths(): a V8 type-feedback warm-up with no visible or simulated effect — nothing to do natively)
        for i in 0..<n { ox.p[i] = x.p[i]; oy.p[i] = y.p[i] }
        lastReal = PL.time.real
    }
    func expand(_ on: Bool, _ api: PanelAPI) { cv.dirty = true; api.invalidate() }

    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        guard booted else { return }
        let k = e.kind == .leave ? -1 : tabAt(e.x, e.y)
        switch e.kind {
        case .move, .leave:
            for i in 0..<3 where tabs[i].hover != (i == k) { tabs[i].hover = i == k; retarget(i); tabsDirty = true; api.invalidate() }
        case .click:
            if k >= 0 { setMode(k, true); tabsDirty = true; api.invalidate() }
        default: break
        }
    }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        ctx = cv.ctx
        if !booted { if cv.w < 2 || cv.h < 2 { return }; boot() }
        let now = PL.time.real
        let rdt = min(0.1, max(0, now - lastReal))
        lastReal = now
        if cv.dirty { cv.dirty = false; rebuild() }
        let paused = PL.time.paused
        let sdt = paused ? 0 : min(dt, 0.1)
        frameDt = sdt
        // stage cycle
        if !paused {
            modeT += sdt
            if hold > 0 { hold -= sdt }
            else if modeT > MODE_DUR { setMode((mode + 1) % 3, false) }
        }
        let prog = hold > 0 ? 1 - hold / 9 : clamp(modeT / MODE_DUR)
        // progress hairline, written only when its 0.1 % step changes
        let pq = Int(jround(prog * 1000))
        if pq != barQ { barQ = pq; tabs[mode].prog = Double(pq) / 1000 }
        // integrate with an adaptive (CFL-limited) step
        if sdt > 0 {
            updateVortices(sdt, self.t)
            let dx = 1.0 / 64 // nominal MAC grid: 64 cells across the field height
            if useGrid && mode != 2 { buildVelGrid(self.t + sdt * 0.5, mode == 0 ? clamp(modeT / 1.5) * 1.15 : 0) }
            var left = sdt, guardN = 0
            while left > 1e-6 && guardN < 8 {
                guardN += 1
                let nominal = clamp((0.5 * dx) / max(1e-4, umax), 1.0 / 120, 1.0 / 60)
                let h = min(left, nominal)
                self.t += h
                step(h, guardN == 1)
                self.dt = nominal
                left -= h
            }
            cfl = (umax * self.dt) / dx
            respawn()
            if mode != 1 { resid = damp(resid, mode == 0 ? 0.22 + 0.1 * sin(self.t) : 0.02, 2, sdt) }
            // enstrophy ~ Σ Γ² (vortex part)
            var e = 0.0; for q in vort { e += q.g * q.g / q.c2 }
            ens = e
            histAcc += sdt
            if histAcc > 0.1 {
                histAcc = 0
                histPush(hist.ke, ke); histPush(hist.umax, umax); histPush(hist.cfl, cfl)
                histPush(hist.res, max(1e-6, resid)); histPush(hist.ens, ens)
            }
        }
        updateShade(max(sdt, rdt * 0.5))
        // meta
        metaAcc += rdt
        if metaAcc > 0.25 {
            metaAcc = 0
            let d3 = PL.toFixed(self.dt, 3), c2 = PL.toFixed(cfl, 2)
            api.metaForms = ["n=\(n) · dt=\(d3) · cfl \(c2)", "dt=\(d3) · cfl \(c2)", "cfl \(c2)"]
        }
        if paused && !cv.dirty && drawnPaused {
            // the DOM tabs kept reacting while the canvas stood still: redraw just their strip
            if tabsAnimating || tabsDirty { tabsDirty = false; ctx.clearRect(0, tabTop, fw, tabH); drawTabs(); if tabsAnimating { api.invalidate() } }
            return
        }
        drawnPaused = paused
        // render
        pinkAge = mode == 1 ? 0 : pinkAge + rdt
        if sdt > 0 { splat() }
        resolveBuffer(sdt > 0 ? sdt : 0)
        ctx.clearRect(0, 0, cv.w, cv.h)
        drawField()
        drawOverlay()
        if side > 0 || portrait { drawSide() }
        drawTabs()
        tabsDirty = false
        if paused && tabsAnimating { api.invalidate() }
    }
    private func histPush(_ ser: Series, _ v: Double) {
        if ser.count == 0 { for k in 0..<ser.n { ser.a[k] = v } }
        ser.push(v)
    }
}
