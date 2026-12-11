// =====================================================================
// ARGUS (iPad) — Metal stage framework (port of js/stage/gl.js)
//  - HDR (RGBA16F) scene target, half-res bloom chain, long-exposure trail
//    buffer, final composite (grain, vignette, chromatic fringe, roll-off)
//    drawn straight into the frame's main pass at the stage rect
//  - camera: perspective locked top-down (true circle), dolly-zoom lens,
//    autopilot shots synced to PL.sim.phase, critically damped springs,
//    zoom anchored under the finger, glued drag, pinch / twist, tilt that
//    levels itself back
//  - adaptive quality LO / MED / HI from measured GPU time (command buffer
//    timestamps: exact, no stalls)
// Module contract (StageModule below): init / update (CPU) → encode
// (optional pre-pass GPU work) → draw (scene pass) → drawTrail (trail pass)
// → drawOverlay (2D, main pass, stage-local CSS px).
// World: ring centred at the origin in z = 0, inner rail radius 1.0.
// =====================================================================
import Foundation
import Metal
import simd

protocol StageModule: AnyObject {
    var name: String { get }
    var order: Int { get }
    /// true when the module draws into the long-exposure buffer (drawTrail)
    var wantsTrail: Bool { get }
    func setup(_ stage: Stage)
    func update(_ dt: Double, _ t: Double, _ stage: Stage)
    /// GPU work before the scene pass (blits into atlases, offscreen passes). The scene pass is not open yet.
    func encode(_ stage: Stage, _ cb: MTLCommandBuffer)
    func draw(_ stage: Stage, _ enc: MTLRenderCommandEncoder)
    func drawTrail(_ stage: Stage, _ enc: MTLRenderCommandEncoder)
    func resize(_ stage: Stage)
    /// 2D overlay over the composited stage (stage-local CSS px; ctx is already translated + clipped to the stage)
    func drawOverlay(_ stage: Stage, _ ctx: Ctx)
    /// pointer events on the stage (stage-local CSS px)
    func pointer(_ e: StagePointer, _ stage: Stage)
}
extension StageModule {
    var wantsTrail: Bool { false }
    func setup(_ stage: Stage) {}
    func update(_ dt: Double, _ t: Double, _ stage: Stage) {}
    func encode(_ stage: Stage, _ cb: MTLCommandBuffer) {}
    func draw(_ stage: Stage, _ enc: MTLRenderCommandEncoder) {}
    func drawTrail(_ stage: Stage, _ enc: MTLRenderCommandEncoder) {}
    func resize(_ stage: Stage) {}
    func drawOverlay(_ stage: Stage, _ ctx: Ctx) {}
    func pointer(_ e: StagePointer, _ stage: Stage) {}
}

struct StagePointer {
    enum Kind { case move, down, up, click, leave, cancel, hover }
    var kind: Kind
    var x: Double
    var y: Double
    var touch: Bool
    /// for .click: the press didn't turn into a drag
    var moved: Double = 0
}

struct Projected { var x: Double; var y: Double; var depth: Double; var visible: Bool; var behind: Bool }

struct CamPose { var tx = 1.4, ty = 0.1, vh = 1.9, roll = 0.0, pitch = 0.0, yaw = 0.0 }

final class Stage {
    // ------------------------------------------------------------ public state (web names)
    var ready = false
    var w: Double = 1, h: Double = 1          // CSS px (points) of the stage rect
    var pw: Int = 1, ph: Int = 1              // device px of the scene render
    var dpr: Double = 2                       // device px per CSS px of the scene render
    let hdr = true
    var samples = 0
    var quality = 2                           // 2 HI, 1 MED, 0 LO
    var qualityTarget = 2
    var autoQuality = true
    var bloomOn = true
    var bloom = (threshold: 0.62, knee: 0.35, strength: 0.85, radius: 0.85)
    var exposure = 1.0
    var trailDecay = 0.86
    var trailGain = 1.0
    var trailOn = true
    var trailPass = false
    var autopilot = true
    var gpuMs: Double = -1                    // measured GPU ms of the stage passes (EMA)
    var refreshHz: Double = 60
    var camSpeed = 0.0
    var lastShotChange = -1e9
    var lastRdt = 1.0 / 60
    static let profileModules = LaunchArgs.str("profileModules") == "1"
    var moduleGpuMs: [String: Double] = [:]
    static let ablate = LaunchArgs.str("ablate") == "1"
    static let ablateLayers = LaunchArgs.str("streaksAblate") == "1"
    static let ablatePeriod = LaunchArgs.double("ablatePeriod") ?? 4
    var ablated = ""
    var ablationLog: [String: [Double]] = [:]
    var hover = -1
    var selected = -1
    var lastInput = 0.0
    var lastTilt = 0.0
    var modules: [StageModule] = []
    /// stage rect inside the main drawable (device px), set by the layout each frame
    var rectPx = (x: 0, y: 0, w: 1, h: 1)
    /// the main pass colour format / samples (composite pipeline)
    var mainFormat: MTLPixelFormat = .bgra8Unorm
    var mainSamples = 4

    // camera
    final class Camera {
        var fov = 32 * Double.pi / 180
        var eye = SIMD3<Double>(0, 0, 4), target = SIMD3<Double>(0, 0, 0), up = SIMD3<Double>(0, 1, 0)
        var view = matrix_identity_double4x4, proj = matrix_identity_double4x4
        var viewProj = matrix_identity_double4x4, invViewProj = matrix_identity_double4x4
        var p = CamPose(), v = CamPose(tx: 0, ty: 0, vh: 0, roll: 0, pitch: 0, yaw: 0), goal = CamPose()
        var dist = 4.0
        var pxWorld = 0.002        // world units per CSS px at target
    }
    let cam = Camera()
    struct Pointer { var x = 0.0, y = 0.0, inside = false, down = false }
    var pointer = Pointer()

    // ------------------------------------------------------------ shots
    struct Key { var a: Double, r: Double, vh: Double, d: Double, pitch: Double, yaw: Double }
    struct Shot { let name: String; let k0: Key; let k1: Key }
    let SHOTS: [Shot] = [
        Shot(name: "INGEST", k0: Key(a: 0.10, r: 1.52, vh: 1.95, d: -0.10, pitch: 0, yaw: 0), k1: Key(a: -0.06, r: 1.42, vh: 1.70, d: 0.02, pitch: 0, yaw: 0)),
        Shot(name: "EXTRACT", k0: Key(a: 0.62, r: 1.92, vh: 1.32, d: -0.32, pitch: 0, yaw: 0), k1: Key(a: 0.80, r: 1.97, vh: 1.14, d: -0.42, pitch: 0, yaw: 0)),
        Shot(name: "BUILD", k0: Key(a: 1.75, r: 0.78, vh: 1.55, d: 0.22, pitch: 0, yaw: 0), k1: Key(a: 2.05, r: 0.86, vh: 1.30, d: 0.12, pitch: 0, yaw: 0)),
        Shot(name: "VALIDATE", k0: Key(a: 2.6, r: 0.20, vh: 4.5, d: 0.0, pitch: 0, yaw: 0), k1: Key(a: 3.0, r: 0.12, vh: 4.0, d: 0.0, pitch: 0, yaw: 0)),
        Shot(name: "REVIEW", k0: Key(a: 3.95, r: 1.24, vh: 0.80, d: 0.03, pitch: 0, yaw: 0), k1: Key(a: 4.15, r: 1.21, vh: 0.62, d: 0.07, pitch: 0, yaw: 0)),
    ]
    private var lastPhase = 0

    private struct Polar { var a = 0.0, r = 0.0, lvh = 0.0, roll = 0.0, pitch = 0.0, yaw = 0.0 }
    private func smoother(_ x: Double) -> Double { x * x * x * (x * (x * 6 - 15) + 10) }
    private func wrapPi(_ x: Double) -> Double { var y = (x + Double.pi).truncatingRemainder(dividingBy: TAU); if y < 0 { y += TAU }; return y - Double.pi }
    private func nearTo(_ x: Double, _ ref: Double) -> Double { x + ((ref - x) / TAU).rounded() * TAU }

    /// authored pose of a shot at progress u, in polar terms
    private func shotPose(_ phase: Int, _ u: Double) -> Polar {
        let s = SHOTS[max(0, min(SHOTS.count - 1, phase))]
        let e = easeInOut(clamp(u.isFinite ? u : 0))
        func K(_ k: KeyPath<Key, Double>) -> Double { lerp(s.k0[keyPath: k], s.k1[keyPath: k], e) }
        let t = PL.time.t
        let a = K(\.a) + 0.02 * noise1(t * 0.13, 71)
        var r = K(\.r) + 0.03 * noise1(t * 0.11, 72)
        var vh = K(\.vh)
        let asp = w / max(1, h)
        if vh < 4 {
            if asp < 1.25 { let q = clamp((1.25 - asp) / 0.6); vh *= 1 + 0.55 * q; r = lerp(r, min(r, 1.25) * 0.82, q) }
        } else {
            vh = max(vh, 4.4 / max(0.35, asp))
        }
        var o = Polar()
        o.a = a; o.r = r
        o.lvh = log(vh * (1 + 0.025 * noise1(t * 0.09, 73)))
        o.roll = a + K(\.d) + 0.015 * noise1(t * 0.17, 74)
        o.pitch = K(\.pitch)
        o.yaw = K(\.yaw)
        return o
    }

    private func curPhase() -> Int { max(0, min(SHOTS.count - 1, PL.sim.phase)) }
    private struct Transition { var on = false, pending = false, t0 = 0.0, dur = 3.0, F = Polar(), da = 0.0, dr = 0.0, bump = 0.0 }
    private var TR = Transition()

    private func beginTransition() {
        let p = cam.p
        var F = Polar()
        F.a = atan2(p.ty, p.tx); F.r = hypot(p.tx, p.ty); F.lvh = log(p.vh)
        F.roll = p.roll; F.pitch = p.pitch; F.yaw = p.yaw
        let GP = shotPose(curPhase(), PL.sim.phaseT)
        if F.r < 0.05 { F.a = GP.a }
        TR.F = F
        TR.da = wrapPi(GP.a - F.a)
        TR.dr = wrapPi(GP.roll - F.roll)
        let dz = abs(GP.lvh - F.lvh)
        TR.dur = clamp(2.6 + 1.2 * abs(TR.dr) + 0.3 * dz, 2.8, 5.4)
        TR.bump = clamp(0.3 * (abs(TR.dr) - 0.6), 0, 0.4)
        TR.t0 = PL.time.real; TR.on = true; TR.pending = false
        lastShotChange = TR.t0
    }
    private func autopilotGoal() {
        let ph = curPhase()
        if ph != lastPhase { lastPhase = ph; TR.pending = true }
        if TR.pending { beginTransition() }
        let G = shotPose(ph, PL.sim.phaseT)
        var a = G.a, r = G.r, lvh = G.lvh, roll = G.roll, pitch = G.pitch, yaw = G.yaw
        if TR.on {
            let u = (PL.time.real - TR.t0) / TR.dur
            if u >= 1 || !(u >= 0) { TR.on = false }
            else {
                let s = smoother(u), F = TR.F
                a = F.a + nearTo(G.a - F.a, TR.da) * s
                r = lerp(F.r, G.r, s)
                lvh = lerp(F.lvh, G.lvh, s) + TR.bump * 4 * s * (1 - s)
                roll = F.roll + nearTo(G.roll - F.roll, TR.dr) * s
                pitch = lerp(F.pitch, G.pitch, s)
                yaw = lerp(F.yaw, G.yaw, s)
            }
        }
        cam.goal.tx = cos(a) * r; cam.goal.ty = sin(a) * r; cam.goal.vh = exp(lvh)
        cam.goal.roll = TR.on ? roll : nearTo(roll, cam.p.roll)
        cam.goal.pitch = pitch; cam.goal.yaw = yaw
    }

    // ------------------------------------------------------------ lens (dolly zoom below CAM_MIN_DIST)
    let BASE_FOV = 32 * Double.pi / 180, CAM_MIN_DIST = 2.4
    func lensFor(_ vh: Double) -> (dist: Double, fov: Double) {
        let d0 = vh / (2 * tan(BASE_FOV / 2)), e = 0.6
        let dist = 0.5 * (d0 + CAM_MIN_DIST + sqrt((d0 - CAM_MIN_DIST) * (d0 - CAM_MIN_DIST) + e * e))
        return (dist, 2 * atan(vh / (2 * dist)))
    }

    // zoom anchor: while a manual zoom glides, the centre is derived from the sprung zoom every sub-step
    private struct ZoomAnchor { var on = false, sx = 0.0, sy = 0.0, wx = 0.0, wy = 0.0, k = 18.0 }
    private var ZA = ZoomAnchor()
    private func anchorCentre(_ o: inout CamPose, _ vh: Double) {
        let s = vh / h, c = cos(o.roll), sn = sin(o.roll)
        let dx = ZA.sx - w / 2, dy = ZA.sy - h / 2
        o.tx = ZA.wx - (dx * c + dy * sn) * s; o.ty = ZA.wy - (dx * sn - dy * c) * s
    }
    private func springStep(_ dt: Double) {
        let auto = autopilot
        let k = auto ? 3.0 : (pointer.down ? 22.0 : 10.0)
        if !auto && cam.goal.pitch != 0 && !pointer.down && PL.time.real - lastTilt > 1.2 { cam.goal.pitch = 0 }
        let za = ZA.on && !auto && abs(cam.p.pitch) < 1e-4 && abs(cam.goal.pitch) < 1e-4
        if ZA.on && !za { ZA.on = false }
        func spring(_ x: inout Double, _ v: inout Double, _ g: Double, clampRoll: Bool = false) {
            let a = k * k * (g - x) - 2 * k * v
            v += a * dt
            if clampRoll { v = clamp(v, -0.8, 0.8) }
            x += v * dt
        }
        if !za {
            spring(&cam.p.tx, &cam.v.tx, cam.goal.tx)
            spring(&cam.p.ty, &cam.v.ty, cam.goal.ty)
        }
        spring(&cam.p.roll, &cam.v.roll, cam.goal.roll, clampRoll: auto)
        spring(&cam.p.pitch, &cam.v.pitch, cam.goal.pitch)
        spring(&cam.p.yaw, &cam.v.yaw, cam.goal.yaw)
        // zoom in log space so zoom speed feels uniform
        let lx = log(cam.p.vh), lg = log(cam.goal.vh)
        let kz = za ? ZA.k : k
        let a = kz * kz * (lg - lx) - 2 * kz * cam.v.vh
        cam.v.vh += a * dt; cam.p.vh = exp(lx + cam.v.vh * dt)
        if za {
            anchorCentre(&cam.p, cam.p.vh); cam.v.tx = 0; cam.v.ty = 0
            if abs(lg - log(cam.p.vh)) < 1e-4 && abs(cam.v.vh) < 1e-3 { ZA.on = false; cam.p.vh = cam.goal.vh; cam.p.tx = cam.goal.tx; cam.p.ty = cam.goal.ty; cam.v.vh = 0 }
        }
    }
    private func finite(_ o: CamPose) -> Bool { (o.tx + o.ty + o.vh + o.roll + o.pitch + o.yaw).isFinite && o.vh > 0 }

    private static func perspective(_ fovy: Double, _ aspect: Double, _ near: Double, _ far: Double) -> simd_double4x4 {
        let f = 1 / tan(fovy / 2), nf = 1 / (near - far)
        return simd_double4x4(columns: (SIMD4(f / aspect, 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, (far + near) * nf, -1), SIMD4(0, 0, 2 * far * near * nf, 0)))
    }
    private static func lookAt(_ e: SIMD3<Double>, _ c: SIMD3<Double>, _ up: SIMD3<Double>) -> simd_double4x4 {
        let z = simd_normalize(e - c)
        var x = simd_cross(up, z); let l = simd_length(x); x = l > 0 ? x / l : SIMD3(1, 0, 0)
        let y = simd_cross(z, x)
        return simd_double4x4(columns: (SIMD4(x.x, y.x, z.x, 0), SIMD4(x.y, y.y, z.y, 0), SIMD4(x.z, y.z, z.z, 0),
                                        SIMD4(-simd_dot(x, e), -simd_dot(y, e), -simd_dot(z, e), 1)))
    }

    private func updateCamera(_ dt: Double) {
        if autopilot { autopilotGoal() }
        if !finite(cam.goal) {
            TR.on = false
            let GP = shotPose(0, 0)
            cam.goal = CamPose(tx: cos(GP.a) * GP.r, ty: sin(GP.a) * GP.r, vh: exp(GP.lvh), roll: GP.roll, pitch: GP.pitch, yaw: GP.yaw)
        }
        var rem = min(dt, 0.25)
        while rem > 1e-6 { springStep(min(rem, 1.0 / 60)); rem -= 1.0 / 60 }
        if !finite(cam.p) { cam.p = cam.goal; cam.v = CamPose(tx: 0, ty: 0, vh: 0, roll: 0, pitch: 0, yaw: 0) }
        let p = cam.p, v = cam.v
        camSpeed = hypot(v.tx, v.ty) / p.vh + abs(v.vh) + 0.5 * abs(v.roll) + 0.5 * abs(v.pitch)
        let lens = lensFor(p.vh)
        cam.dist = lens.dist; cam.fov = lens.fov
        let T = SIMD3<Double>(p.tx, p.ty, 0)
        let upv = SIMD3<Double>(-sin(p.roll), cos(p.roll), 0)
        let rightv = SIMD3<Double>(cos(p.roll), sin(p.roll), 0)
        let tiltDir = -upv * cos(p.yaw) + rightv * sin(p.yaw)
        let cp = cos(p.pitch), sp = sin(p.pitch)
        cam.eye = SIMD3(T.x + cam.dist * sp * tiltDir.x, T.y + cam.dist * sp * tiltDir.y, cam.dist * cp)
        cam.target = T
        cam.up = upv
        cam.proj = Stage.perspective(cam.fov, w / h, cam.dist * 0.04, cam.dist * 12)
        cam.view = Stage.lookAt(cam.eye, cam.target, cam.up)
        cam.viewProj = cam.proj * cam.view
        cam.invViewProj = cam.viewProj.inverse
        cam.pxWorld = p.vh / h
    }

    /// world -> stage-local CSS px
    func project(_ x: Double, _ y: Double, _ z: Double = 0) -> Projected {
        let c = cam.viewProj * SIMD4(x, y, z, 1)
        let behind = c.w <= 0
        let nx = c.x / c.w, ny = c.y / c.w
        let sx = (nx * 0.5 + 0.5) * w, sy = (1 - (ny * 0.5 + 0.5)) * h
        return Projected(x: sx, y: sy, depth: c.z / c.w, visible: !behind && nx > -1.05 && nx < 1.05 && ny > -1.05 && ny < 1.05, behind: behind)
    }
    /// stage-local CSS px -> world point on the z = zPlane plane
    func unproject(_ sx: Double, _ sy: Double, _ zPlane: Double = 0) -> SIMD3<Double>? {
        let nx = (sx / w) * 2 - 1, ny = 1 - (sy / h) * 2
        let a = cam.invViewProj * SIMD4(nx, ny, -1, 1), b = cam.invViewProj * SIMD4(nx, ny, 1, 1)
        let p0 = SIMD3(a.x, a.y, a.z) / a.w, p1 = SIMD3(b.x, b.y, b.z) / b.w
        let dz = p1.z - p0.z
        if abs(dz) < 1e-9 { return nil }
        let t = (zPlane - p0.z) / dz
        if t < 0 { return nil }
        return p0 + (p1 - p0) * t
    }
    /// jump the camera to the current shot without the spring fly-over
    func snapToShot() {
        TR.on = false; TR.pending = false; lastPhase = curPhase()
        if autopilot { autopilotGoal() }
        else { let GP = shotPose(lastPhase, PL.sim.phaseT); cam.goal = CamPose(tx: cos(GP.a) * GP.r, ty: sin(GP.a) * GP.r, vh: exp(GP.lvh), roll: GP.roll, pitch: GP.pitch, yaw: GP.yaw) }
        cam.p = cam.goal; cam.v = CamPose(tx: 0, ty: 0, vh: 0, roll: 0, pitch: 0, yaw: 0)
        updateCamera(0)
        trailClear = true
    }
    func setShot(_ i: Int) {
        PL.sim.setPhase(((i % 5) + 5) % 5); TR.pending = true; setAutopilot(true)
    }
    func setAutopilot(_ on: Bool) {
        if on && !autopilot { TR.pending = true }
        autopilot = on
        if !on {
            TR.on = false; TR.pending = false; ZA.on = false
            cam.goal = cam.p
            cam.goal.tx = cam.p.tx + cam.v.tx / 10; cam.goal.ty = cam.p.ty + cam.v.ty / 10
            cam.goal.roll = cam.p.roll + cam.v.roll / 10; cam.goal.pitch = cam.p.pitch + cam.v.pitch / 10; cam.goal.yaw = cam.p.yaw + cam.v.yaw / 10
            cam.goal.vh = cam.p.vh * exp(cam.v.vh / 10)
        }
        var e = Ev(.autopilot); e.on = on
        PL.bus.emit(e)
    }
    func inTransition() -> Bool { TR.on || TR.pending }

    // ================================================================ interaction (port of bindInput)
    let ZOOM_MIN = 0.22
    /// ring-card atlas texels across the band (set by the ring module)
    var atlasRadial: Double = 640
    func zoomMin() -> Double { max(ZOOM_MIN, h * dpr * (PL.WORLD.R_BAND1 - PL.WORLD.R_BAND0) / (atlasRadial * 1.3)) }
    func zoomMax() -> Double { 2 * PL.WORLD.R_STREAK1 * 1.08 / min(1, w / max(1, h)) }
    func zoomLimits() -> (Double, Double) { (zoomMin(), zoomMax()) }

    private func goalUnproject(_ sx: Double, _ sy: Double) -> SIMD2<Double>? {
        let p = cam.goal
        let lens = lensFor(p.vh), dist = lens.dist
        let upv = SIMD3<Double>(-sin(p.roll), cos(p.roll), 0), rightv = SIMD3<Double>(cos(p.roll), sin(p.roll), 0)
        let td = -upv * cos(p.yaw) + rightv * sin(p.yaw)
        let sp = sin(p.pitch), cp = cos(p.pitch)
        let eye = SIMD3(p.tx + dist * sp * td.x, p.ty + dist * sp * td.y, dist * cp)
        let proj = Stage.perspective(lens.fov, w / h, dist * 0.04, dist * 12)
        let view = Stage.lookAt(eye, SIMD3(p.tx, p.ty, 0), upv)
        let inv = (proj * view).inverse
        let nx = (sx / w) * 2 - 1, ny = 1 - (sy / h) * 2
        let a = inv * SIMD4(nx, ny, -1, 1), b = inv * SIMD4(nx, ny, 1, 1)
        let p0 = SIMD3(a.x, a.y, a.z) / a.w, p1 = SIMD3(b.x, b.y, b.z) / b.w
        let dz = p1.z - p0.z; if abs(dz) < 1e-9 { return nil }
        let t = -p0.z / dz; if t < 0 { return nil }
        return SIMD2(p0.x + (p1.x - p0.x) * t, p0.y + (p1.y - p0.y) * t)
    }
    func panBy(_ dx: Double, _ dy: Double) {
        let s = cam.goal.vh / h
        let c = cos(cam.goal.roll), sn = sin(cam.goal.roll)
        cam.goal.tx += (-dx * c - dy * sn) * s
        cam.goal.ty += (-dx * sn + dy * c) * s
    }
    func zoomAt(_ sx: Double, _ sy: Double, _ f: Double, kz: Double = 18, fx fxIn: Double? = nil, fy fyIn: Double? = nil) {
        let fx = fxIn ?? sx, fy = fyIn ?? sy
        if abs(cam.goal.pitch) < 1e-4 && abs(cam.p.pitch) < 1e-4 {
            var o = CamPose(tx: cam.p.tx, ty: cam.p.ty, vh: cam.p.vh, roll: cam.p.roll, pitch: 0, yaw: 0)
            if ZA.on { anchorCentre(&o, cam.p.vh) }
            let s = cam.p.vh / h, c = cos(o.roll), sn = sin(o.roll), dx = fx - w / 2, dy = fy - h / 2
            let wx = o.tx + (dx * c + dy * sn) * s, wy = o.ty + (dx * sn - dy * c) * s
            cam.goal.vh = clamp(cam.goal.vh * f, zoomMin(), max(zoomMax(), cam.goal.vh))
            ZA.on = true; ZA.sx = sx; ZA.sy = sy; ZA.wx = wx; ZA.wy = wy; ZA.k = kz
            anchorCentre(&cam.goal, cam.goal.vh)
            return
        }
        let before = goalUnproject(sx, sy)
        cam.goal.vh = clamp(cam.goal.vh * f, zoomMin(), max(zoomMax(), cam.goal.vh))
        let after = goalUnproject(sx, sy)
        if let b = before, let a = after { cam.goal.tx += b.x - a.x; cam.goal.ty += b.y - a.y }
    }
    func zoomBy(_ f: Double, _ sx: Double? = nil, _ sy: Double? = nil) { takeControl(); zoomAt(sx ?? w / 2, sy ?? h / 2, f) }

    // gesture state (pointer map, drag, pinch)
    private struct PtrRec { var x: Double; var y: Double }
    private var ptrs: [Int: PtrRec] = [:]
    private var ptrOrder: [Int] = []
    private struct Drag { var id: Int; var x: Double; var y: Double; var sx: Double; var sy: Double; var rot: Bool; var touch: Bool; var moved: Double; var engaged: Bool; var tilt: Bool }
    private var drag: Drag? = nil
    private struct Pinch { var d: Double; var ang: Double; var mx: Double; var my: Double; var engaged: Bool }
    private var pinch: Pinch? = nil
    private var gTook = false, gCancelled = false
    /// stacked (scrolling) layout: vertical swipes belong to the page (set by the shell)
    var panYScrolls = false
    private var downAt = (x: 0.0, y: 0.0, t: 0.0)
    private var lastTap = (x: -1e9, y: -1e9, t: -1e9)

    private func takeControl() {
        if autopilot {
            setAutopilot(false)
            cam.goal = cam.p
            cam.v = CamPose(tx: 0, ty: 0, vh: 0, roll: 0, pitch: 0, yaw: 0)
            if !ptrs.isEmpty { gTook = true }
        }
    }
    private func pinchState() -> Pinch {
        let a = ptrs[ptrOrder[0]]!, b = ptrs[ptrOrder[1]]!
        return Pinch(d: hypot(b.x - a.x, b.y - a.y), ang: atan2(b.y - a.y, b.x - a.x), mx: (a.x + b.x) / 2, my: (a.y + b.y) / 2, engaged: false)
    }
    private func startDrag(_ id: Int, _ x: Double, _ y: Double, rot: Bool, touch: Bool, engaged: Bool, tilt: Bool = false) {
        drag = Drag(id: id, x: x, y: y, sx: x, sy: y, rot: rot, touch: touch, moved: 0, engaged: engaged, tilt: tilt)
    }
    private func dispatch(_ e: StagePointer) { for m in modules { m.pointer(e, self) } }
    /// a module may claim a press in its .down handler (the web's stopPropagation on an overlay control,
    /// e.g. the mini-map): no camera drag, click or double-tap follows from that press
    var claimPointer = false

    /// pointer down at stage-local CSS px. rotate: secondary button / modifier; tilt: shift/alt
    func pointerDown(id: Int, x: Double, y: Double, touch: Bool, rotate: Bool = false, tilt: Bool = false) {
        lastInput = PL.time.real
        if ptrs.isEmpty { gTook = false; gCancelled = false }
        ptrs[id] = PtrRec(x: x, y: y); ptrOrder.append(id)
        pointer.down = true; pointer.x = x; pointer.y = y; pointer.inside = true
        if ptrs.count == 1 {
            startDrag(id, x, y, rot: rotate || tilt, touch: touch, engaged: false, tilt: tilt)
            downAt = (x, y, PL.time.real)
            claimPointer = false
            dispatch(StagePointer(kind: .down, x: x, y: y, touch: touch))
            if claimPointer { drag = nil; claimPointer = false }
        } else if ptrs.count == 2 { drag = nil; pinch = pinchState() }
    }
    func pointerMove(id: Int, x: Double, y: Double, touch: Bool) {
        pointer.x = x; pointer.y = y; pointer.inside = true
        lastInput = PL.time.real
        guard ptrs[id] != nil else { dispatch(StagePointer(kind: .hover, x: x, y: y, touch: touch)); return }
        ptrs[id] = PtrRec(x: x, y: y)
        if var pn = pinch, ptrs.count >= 2 {
            let n0 = pinchState()
            var n = n0
            if !pn.engaged {
                if abs(n.d - pn.d) + hypot(n.mx - pn.mx, n.my - pn.my) < 6 { return }
                takeControl(); n.engaged = true; pinch = n; return
            }
            cam.goal.roll -= wrapPi(n.ang - pn.ang)
            if abs(cam.goal.pitch) < 1e-4 && abs(cam.p.pitch) < 1e-4 {
                zoomAt(n.mx, n.my, n.d > 4 && pn.d > 4 ? pn.d / n.d : 1, kz: 28, fx: pn.mx, fy: pn.my)
            } else {
                panBy(n.mx - pn.mx, n.my - pn.my)
                if n.d > 4 && pn.d > 4 { zoomAt(n.mx, n.my, pn.d / n.d) }
            }
            n.engaged = true; pn = n; pinch = pn
            return
        }
        guard var d = drag, d.id == id else { return }
        var dx = x - d.x, dy = y - d.y
        d.x = x; d.y = y; d.moved += abs(dx) + abs(dy)
        if !d.engaged {
            let ox = x - d.sx, oy = y - d.sy
            if d.touch {
                if hypot(ox, oy) < 10 { drag = d; dispatch(StagePointer(kind: .move, x: x, y: y, touch: touch)); return }
                if panYScrolls && abs(oy) > abs(ox) { drag = d; return }
            } else if d.moved < 3 { drag = d; dispatch(StagePointer(kind: .move, x: x, y: y, touch: touch)); return }
            d.engaged = true
            takeControl()
            dx = x - d.sx; dy = y - d.sy
        }
        if d.rot {
            cam.goal.roll -= dx * 0.004
            if d.tilt { cam.goal.pitch = clamp(cam.goal.pitch + dy * 0.003, 0, 0.45); lastTilt = PL.time.real }
        } else {
            if ZA.on || cam.goal.vh != cam.p.vh { ZA.on = false; cam.goal.vh = cam.p.vh; cam.v.vh = 0; cam.goal.tx = cam.p.tx; cam.goal.ty = cam.p.ty }
            panBy(dx, dy); cam.p.tx = cam.goal.tx; cam.p.ty = cam.goal.ty; cam.v.tx = 0; cam.v.ty = 0
        }
        drag = d
        dispatch(StagePointer(kind: .move, x: x, y: y, touch: touch))
    }
    func pointerUp(id: Int, x: Double, y: Double, touch: Bool, cancelled: Bool = false) {
        guard ptrs[id] != nil else { return }
        let wasDrag = drag
        ptrs[id] = nil; ptrOrder.removeAll { $0 == id }
        if cancelled { gCancelled = true }
        if ptrs.count < 2 { pinch = nil }
        if ptrs.count == 1 && (drag == nil || ptrs[drag!.id] == nil) {
            let oid = ptrOrder[0], p = ptrs[oid]!
            startDrag(oid, p.x, p.y, rot: false, touch: true, engaged: !autopilot)
        }
        if ptrs.isEmpty {
            drag = nil; pointer.down = false
            if gCancelled && gTook && !autopilot { setAutopilot(true) }
            let clickish = !cancelled && wasDrag != nil && wasDrag!.id == id && !wasDrag!.engaged
            dispatch(StagePointer(kind: cancelled ? .cancel : .up, x: x, y: y, touch: touch))
            if clickish {
                dispatch(StagePointer(kind: .click, x: x, y: y, touch: touch, moved: wasDrag!.moved))
                // double tap / double click -> back to the autopilot
                let now = PL.time.real
                if now - lastTap.t < 0.32 && hypot(x - lastTap.x, y - lastTap.y) < 24 { setAutopilot(true); lastTap = (-1e9, -1e9, -1e9) }
                else { lastTap = (x, y, now) }
            }
            if touch { pointer.inside = false; dispatch(StagePointer(kind: .leave, x: x, y: y, touch: touch)) }
            gTook = false; gCancelled = false
        }
    }
    func pointerLeave() { if ptrs.isEmpty { pointer.inside = false; dispatch(StagePointer(kind: .leave, x: pointer.x, y: pointer.y, touch: false)) } }

    /// scroll wheel / trackpad scroll (CSS px, positive = zoom out), at stage-local x, y
    func wheel(_ deltaY: Double, _ sx: Double, _ sy: Double, pinchLike: Bool = false) {
        if abs(deltaY) < 1e-6 { return }
        lastInput = PL.time.real
        takeControl()
        let step = pinchLike ? deltaY * 0.01 : deltaY * 0.0026
        zoomAt(sx, sy, exp(clamp(step, -0.7, 0.7)), kz: pinchLike ? 28 : 18)
    }
    /// trackpad pinch (UIPinchGestureRecognizer scale ratio since the last change) at stage-local x, y
    func pinchZoom(_ ratio: Double, _ sx: Double, _ sy: Double) {
        if !(ratio > 0) { return }
        lastInput = PL.time.real
        takeControl()
        zoomAt(sx, sy, 1 / ratio, kz: 28)
    }
    func twist(_ dRad: Double) { lastInput = PL.time.real; takeControl(); cam.goal.roll -= dRad }

    // ================================================================ render targets + post
    private var scene: MTLTexture? = nil
    private var sceneMS: MTLTexture? = nil
    private var bloomTex: [MTLTexture] = []
    private var trail: MTLTexture? = nil
    private var allocW = 0, allocH = 0, allocKey = ""
    private var trailVW = 1, trailVH = 1
    private var trailK = 0.0
    var trailClear = true
    let sceneFormat: MTLPixelFormat = .rgba16Float

    private struct Q { let name: String; let dpr: Double }
    private let QUALITY = [Q(name: "LO", dpr: 1.0), Q(name: "MED", dpr: 1.5), Q(name: "HI", dpr: 3.0)]
    private var renderDpr = 0.0
    private var levelChanged = false
    var screenScale = 2.0
    /// MSAA samples of the scene pass (analytic AA everywhere; 1 on Retina like the web build)
    var sceneSamples = 1

    func setQuality(_ q: Int) {
        quality = ((q % 3) + 3) % 3
        levelChanged = true
        var e = Ev(.quality); e.index = quality; e.name = QUALITY[quality].name
        PL.bus.emit(e)
    }
    func qualityName() -> String { QUALITY[max(0, min(2, quality))].name }

    private func levelDpr(_ q: Int, _ w: Double, _ h: Double) -> Double {
        let d = min(QUALITY[max(0, min(2, q))].dpr, screenScale)
        return d * min(1, sqrt(8.5e6 / (w * h * d * d)))
    }
    private func buildTargets(_ W: Int, _ H: Int, _ wantTrail: Bool) {
        let g = Gfx.shared!
        scene = g.makeTexture(W, H, sceneFormat, label: "scene")
        sceneMS = sceneSamples > 1 ? g.transientTexture(W, H, sceneFormat, samples: sceneSamples) : nil
        bloomTex.removeAll()
        var bw = max(1, W >> 1), bh = max(1, H >> 1)
        var i = 0
        while i < 6 && bw > 4 && bh > 4 { bloomTex.append(g.makeTexture(bw, bh, sceneFormat, label: "bloom \(i)")); bw = max(1, bw >> 1); bh = max(1, bh >> 1); i += 1 }
        trail = wantTrail ? g.makeTexture(max(1, W >> 1), max(1, H >> 1), sceneFormat, label: "trail") : nil
        trailClear = true
        allocW = W; allocH = H
    }
    /// size + quality (call once per frame before rendering)
    private func checkSize(_ rdt: Double) -> Bool {
        let tq = max(0, min(2, qualityTarget))
        let allocQ = max(quality, tq)
        let allocDpr = levelDpr(allocQ, w, h)
        let W = max(1, Int((w * allocDpr).rounded())), H = max(1, Int((h * allocDpr).rounded()))
        let wantTrail = modules.contains { $0.wantsTrail }
        var realloc = false
        let key = "\(W)x\(H):\(wantTrail):\(sceneSamples)"
        if key != allocKey { buildTargets(W, H, wantTrail); allocKey = key; realloc = true }
        let target = min(levelDpr(quality, w, h), allocDpr)
        if !(renderDpr > 0) || realloc || sizeChanged { renderDpr = target }
        else if renderDpr != target { renderDpr = damp(renderDpr, target, 9, rdt > 0 ? rdt : 1.0 / 60); if abs(renderDpr - target) < 0.01 { renderDpr = target } }
        renderDpr = min(renderDpr, allocDpr)
        dpr = renderDpr
        pw = min(W, max(1, Int((w * renderDpr).rounded())))
        ph = min(H, max(1, Int((h * renderDpr).rounded())))
        samples = sceneSamples > 1 ? sceneSamples : 0
        let changed = realloc || sizeChanged || levelChanged
        if changed {
            if realloc || sizeChanged { trailClear = true }
            levelChanged = false
            sizeChanged = false
            for m in modules { m.resize(self) }
        }
        return changed
    }
    private var sizeChanged = true
    /// set the stage rect (CSS px size + device px rect inside the main pass) — called by the layout
    func setRect(w nw: Double, h nh: Double, px: (x: Int, y: Int, w: Int, h: Int)) {
        let cw = max(2, nw), ch = max(2, nh)
        if cw != w || ch != h { w = cw; h = ch; sizeChanged = true }
        rectPx = px
    }

    // ------------------------------------------------------------ GPU timing + adaptive quality
    private var costT = -1e9
    private func noteCost(_ ms: Double, _ k: Double) { gpuMs = gpuMs < 0 ? ms : gpuMs + (ms - gpuMs) * k; costT = PL.time.real }
    private struct AQState { var slow = 0.0, good = 0.0, lastUp = -1e9, blockedUntil = 0.0, fails = 0 }
    private var AQ = AQState()
    private func adaptQuality(_ rdt: Double) {
        if autoQuality == false { return }
        let now = PL.time.real, fps = PL.time.fps
        let cost = now - costT < 3 ? gpuMs : -1
        let target = min(refreshHz, 120)
        let slow = fps < 0.88 * target && cost >= 0 && cost > 0.45 * (1000 / max(1, fps))
        AQ.slow = slow ? AQ.slow + rdt : (fps >= 0.95 * target ? 0 : max(0, AQ.slow - rdt * 0.5))
        AQ.good = fps >= 0.93 * target ? AQ.good + rdt : 0
        let calm = !inTransition() && now - lastShotChange > 2 && camSpeed < 0.12
        if !calm { return }
        let q = quality
        let tq = max(0, min(2, qualityTarget))
        if AQ.fails > 0 && now - AQ.lastUp > 120 { AQ.fails = 0 }
        if AQ.slow > 3 && q > 0 {
            if q == 1 && tq >= 2 && fps >= 28 && target <= 60 { return }
            if now - AQ.lastUp < 25 { AQ.fails += 1; AQ.blockedUntil = now + 60 * min(8, pow(2, Double(AQ.fails - 1))) }
            setQuality(q - 1); AQ.slow = 0; AQ.good = 0
        } else if AQ.good > 6 && q < tq && now > AQ.blockedUntil {
            if cost < 0 { return }
            if cost < 0.7 * (1000 / target) { setQuality(q + 1); AQ.lastUp = now; AQ.slow = 0 }
            AQ.good = 0
        }
    }

    // ================================================================ setup + frame
    func setup(modules mods: [StageModule]) {
        quality = 2; qualityTarget = 2
        lastPhase = curPhase(); TR.on = false; TR.pending = false
        autopilotGoal(); cam.p = cam.goal
        updateCamera(0)
        modules = mods.sorted { $0.order < $1.order }
        for m in modules { m.setup(self) }
        ready = true
    }

    private var uniforms = StageU()
    /// the shared uniforms of this frame (copied into a constant buffer by bindCommon)
    var common: StageU { uniforms }

    private func makeUniforms() -> StageU {
        var u = StageU()
        let m = cam.viewProj
        u.viewProj = simd_float4x4(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1), SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3)))
        u.res = SIMD2(Float(pw), Float(ph))
        u.time = Float(PL.time.t.truncatingRemainder(dividingBy: 100000))
        u.rtime = Float(PL.time.real.truncatingRemainder(dividingBy: 100000))
        u.dpr = Float(dpr)
        u.ringRot = Float(PL.sim.ringRot)
        u.pxWorld = Float(cam.pxWorld / dpr)
        u.widthScale = 1
        u.eye = SIMD3<Float>(Float(cam.eye.x), Float(cam.eye.y), Float(cam.eye.z))
        u.trailPass = trailPass ? 1 : 0
        return u
    }
    /// bind StageU at buffer(1) for both stages (call from module draw before drawing)
    func bindCommon(_ enc: MTLRenderCommandEncoder, widthScale: Float = 1) {
        var u = uniforms
        u.widthScale = widthScale
        enc.setVertexBytes(&u, length: MemoryLayout<StageU>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<StageU>.stride, index: 1)
    }
    /// cached pipeline for the current scene / trail pass (format rgba16Float, sample count of the pass being encoded)
    func pipeline(vs: String, fs: String, blend: Gfx.Blend = .add) -> MTLRenderPipelineState {
        Gfx.shared.pipeline(vs: vs, fs: fs, format: sceneFormat, samples: trailPass ? 1 : sceneSamples, blend: blend)
    }

    /// CPU part of the stage frame: size, camera, module updates
    func update(dt: Double, rdt: Double) {
        guard ready else { return }
        _ = checkSize(rdt)
        updateCamera(rdt)
        uniforms = makeUniforms()
        // modules see the stage frame's own deltas in PL.time.dt / rdt (gl.js withTime), whatever the stage cadence
        let saved = (PL.time.dt, PL.time.rdt)
        PL.time.dt = dt; PL.time.rdt = rdt
        for m in modules { m.update(dt, PL.time.t, self) }
        PL.time.dt = saved.0; PL.time.rdt = saved.1
        uniforms = makeUniforms()
        let throttled = PL.time.paused || UIState.modal
        if !throttled { adaptQuality(rdt) } else { AQ.good = 0; AQ.slow = 0 }
    }

    /// GPU part: trail, scene, bloom (composite happens later inside the main pass)
    func encode(_ cb: MTLCommandBuffer, rdt: Double) {
        guard ready, let scene = scene else { return }
        let g = Gfx.shared!
        for m in modules { m.encode(self, cb) }
        // long exposure
        var trailDrawn = false
        if let T = trail, trailOn {
            let tw = max(1, min(T.width, Int((Double(pw) / 2).rounded(.up)))), th = max(1, min(T.height, Int((Double(ph) / 2).rounded(.up))))
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = T
            rpd.colorAttachments[0].loadAction = trailClear ? .clear : .load
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rpd.colorAttachments[0].storeAction = .store
            trailClear = false
            if let enc = cb.makeRenderCommandEncoder(descriptor: rpd) {
                enc.label = "trail"
                enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(tw), height: Double(th), znear: 0, zfar: 1))
                enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: tw, height: th))
                let d = pow(clamp(trailDecay, 0, 0.995), clamp(rdt, 0, 0.25) * 60)
                enc.setRenderPipelineState(g.pipeline(vs: "post_vs", fs: "zero_fs", format: sceneFormat, samples: 1, blend: .decay))
                enc.setBlendColor(red: 0, green: 0, blue: 0, alpha: Float(d))
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                let sw = pw, sh = ph, sd = dpr
                pw = tw; ph = th; dpr = sd * Double(tw) / Double(sw)
                trailPass = true
                uniforms = makeUniforms()
                for m in modules where m.wantsTrail && m.name != ablated { m.drawTrail(self, enc) }
                trailPass = false
                pw = sw; ph = sh; dpr = sd
                uniforms = makeUniforms()
                enc.endEncoding()
                trailVW = tw; trailVH = th
                trailK = (1 - d) * trailGain
                trailDrawn = true
            }
        }
        trailActive = trailDrawn
        // scene
        let rpd = MTLRenderPassDescriptor()
        if let ms = sceneMS {
            rpd.colorAttachments[0].texture = ms
            rpd.colorAttachments[0].resolveTexture = scene
            rpd.colorAttachments[0].storeAction = .multisampleResolve
        } else {
            rpd.colorAttachments[0].texture = scene
            rpd.colorAttachments[0].storeAction = .store
        }
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.012, green: 0.012, blue: 0.012, alpha: 1)
        if Stage.ablate && (PL.stage === self) && LaunchArgs.str("bench") != "1" {
            // debug (-ablate 1): every 4 s skip one more module's scene + trail draws (none, -streaks, …) and log the stage GPU time
            let phase = Int(PL.time.real / Stage.ablatePeriod) % (modules.count + 1)
            ablated = phase == 0 ? "" : modules[phase - 1].name
        }
        if Stage.profileModules && sceneMS == nil {
            // debug (-profileModules 1): every module's scene draw in its own command buffer, GPU time per module
            for (i, m) in modules.enumerated() {
                guard let cbm = g.queue.makeCommandBuffer() else { continue }
                rpd.colorAttachments[0].loadAction = i == 0 ? .clear : .load
                if let enc = cbm.makeRenderCommandEncoder(descriptor: rpd) {
                    enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pw), height: Double(ph), znear: 0, zfar: 1))
                    enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: pw, height: ph))
                    m.draw(self, enc)
                    enc.endEncoding()
                }
                let name = m.name
                cbm.addCompletedHandler { [weak self] c in
                    let ms = (c.gpuEndTime - c.gpuStartTime) * 1000
                    DispatchQueue.main.async { guard let s = self else { return }; let o = s.moduleGpuMs[name] ?? ms; s.moduleGpuMs[name] = o + (ms - o) * 0.1 }
                }
                cbm.commit()
            }
        } else if let enc = cb.makeRenderCommandEncoder(descriptor: rpd) {
            enc.label = "scene"
            enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pw), height: Double(ph), znear: 0, zfar: 1))
            enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: pw, height: ph))
            for m in modules where m.name != ablated { m.draw(self, enc) }
            enc.endEncoding()
        }
        // bloom
        bloomActive = bloomOn && bloomTex.count > 1
        if bloomActive { encodeBloom(cb, scene) }
    }
    private var trailActive = false
    private var bloomActive = false
    private var BVw = [Int](repeating: 1, count: 8), BVh = [Int](repeating: 1, count: 8)

    private func postU() -> PostU { PostU() }
    private func srcU(_ u: inout PostU, _ tw: Int, _ th: Int, _ vw: Int, _ vh: Int, _ texelK: Float) {
        u.scale = SIMD2(Float(vw) / Float(tw), Float(vh) / Float(th))
        u.maxUv = SIMD2((Float(vw) - 0.5) / Float(tw), (Float(vh) - 0.5) / Float(th))
        u.texel = SIMD2(texelK / Float(tw), texelK / Float(th))
    }
    private func trailU(_ u: inout PostU) {
        if trailActive, let T = trail {
            u.tScale = SIMD2(Float(trailVW) / Float(T.width), Float(trailVH) / Float(T.height))
            u.tMax = SIMD2((Float(trailVW) - 0.5) / Float(T.width), (Float(trailVH) - 0.5) / Float(T.height))
            u.tGain = Float(trailK)
        } else { u.tScale = .zero; u.tMax = .zero; u.tGain = 0 }
    }
    private func encodeBloom(_ cb: MTLCommandBuffer, _ scene: MTLTexture) {
        let g = Gfx.shared!
        let B = bloomTex
        for i in 0..<B.count {
            BVw[i] = max(1, min(B[i].width, Int((Double(pw) / Double(2 << i)).rounded(.up))))
            BVh[i] = max(1, min(B[i].height, Int((Double(ph) / Double(2 << i)).rounded(.up))))
        }
        func pass(_ dst: MTLTexture, _ vw: Int, _ vh: Int, load: Bool, _ body: (MTLRenderCommandEncoder) -> Void) {
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = dst
            rpd.colorAttachments[0].loadAction = load ? .load : .dontCare
            rpd.colorAttachments[0].storeAction = .store
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
            enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(vw), height: Double(vh), znear: 0, zfar: 1))
            body(enc)
            enc.endEncoding()
        }
        let far = smooth(1.6, 6.0, cam.p.vh)
        // prefilter -> level 0
        pass(B[0], BVw[0], BVh[0], load: false) { enc in
            enc.label = "bloom prefilter"
            var u = PostU()
            srcU(&u, scene.width, scene.height, pw, ph, 1)
            u.threshold = Float(bloom.threshold + 0.12 * far); u.knee = Float(bloom.knee)
            trailU(&u)
            enc.setRenderPipelineState(g.pipeline(vs: "post_vs", fs: "prefilter_fs", format: sceneFormat, samples: 1, blend: .none))
            enc.setFragmentTexture(scene, index: 0)
            enc.setFragmentTexture(trail ?? scene, index: 2)
            enc.setFragmentBytes(&u, length: MemoryLayout<PostU>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        // down chain
        for i in 1..<B.count {
            pass(B[i], BVw[i], BVh[i], load: false) { enc in
                var u = PostU()
                srcU(&u, B[i - 1].width, B[i - 1].height, BVw[i - 1], BVh[i - 1], 0.5)
                enc.setRenderPipelineState(g.pipeline(vs: "post_vs", fs: "down_fs", format: sceneFormat, samples: 1, blend: .none))
                enc.setFragmentTexture(B[i - 1], index: 0)
                enc.setFragmentBytes(&u, length: MemoryLayout<PostU>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        }
        // up chain (additive)
        var i = B.count - 1
        while i > 0 {
            let src = B[i]
            let sw = BVw[i], sh = BVh[i]
            pass(B[i - 1], BVw[i - 1], BVh[i - 1], load: true) { enc in
                var u = PostU()
                srcU(&u, src.width, src.height, sw, sh, 1)
                u.radius = Float(bloom.radius)
                enc.setRenderPipelineState(g.pipeline(vs: "post_vs", fs: "up_fs", format: sceneFormat, samples: 1, blend: .add))
                enc.setFragmentTexture(src, index: 0)
                enc.setFragmentBytes(&u, length: MemoryLayout<PostU>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            i -= 1
        }
    }

    /// composite into the open main pass at rectPx (main target size mw x mh device px)
    func encodeComposite(_ enc: MTLRenderCommandEncoder, mainW: Int, mainH: Int) {
        guard ready, let scene = scene else { return }
        let g = Gfx.shared!
        var u = PostU()
        let r = rectPx
        let fw = Float(mainW), fh = Float(mainH)
        u.dst = SIMD4(Float(r.x) / fw * 2 - 1, 1 - Float(r.y) / fh * 2, Float(r.x + r.w) / fw * 2 - 1, 1 - Float(r.y + r.h) / fh * 2)
        u.sScale = SIMD2(Float(pw) / Float(scene.width), Float(ph) / Float(scene.height))
        u.sMax = SIMD2((Float(pw) - 0.5) / Float(scene.width), (Float(ph) - 0.5) / Float(scene.height))
        let B = bloomTex
        if bloomActive {
            u.bScale = SIMD2(Float(BVw[0]) / Float(B[0].width), Float(BVh[0]) / Float(B[0].height))
            u.bMax = SIMD2((Float(BVw[0]) - 0.5) / Float(B[0].width), (Float(BVh[0]) - 0.5) / Float(B[0].height))
        } else { u.bScale = u.sScale; u.bMax = u.sMax }
        let far = smooth(1.6, 6.0, cam.p.vh)
        u.bloomK = bloomActive ? Float(bloom.strength * (1 - 0.5 * far)) : 0
        u.res = SIMD2(Float(r.w), Float(r.h))
        u.time = Float(PL.time.real.truncatingRemainder(dividingBy: 10000))
        u.exposure = Float(exposure)
        u.caPx = 0.55
        trailU(&u)
        enc.setRenderPipelineState(g.pipeline(vs: "composite_vs", fs: "composite_fs", format: mainFormat, samples: mainSamples, blend: .none, stencil: .stencil8))
        enc.setDepthStencilState(g.dssOff)
        let sx0 = max(0, r.x), sy0 = max(0, r.y), sx1 = min(mainW, r.x + r.w), sy1 = min(mainH, r.y + r.h)
        if sx1 <= sx0 || sy1 <= sy0 { return }
        enc.setScissorRect(MTLScissorRect(x: sx0, y: sy0, width: sx1 - sx0, height: sy1 - sy0))
        enc.setVertexBytes(&u, length: MemoryLayout<PostU>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<PostU>.stride, index: 0)
        enc.setFragmentTexture(scene, index: 0)
        enc.setFragmentTexture(bloomActive ? B[0] : scene, index: 1)
        enc.setFragmentTexture(trail ?? scene, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    /// called from the command buffer completion handler with the stage passes' GPU time
    func noteGPU(ms: Double) {
        if ms > 0 && ms < 200 { noteCost(ms, 0.12) }
        if (Stage.ablate || Stage.ablateLayers) && PL.time.real.truncatingRemainder(dividingBy: Stage.ablatePeriod) > Stage.ablatePeriod * 0.3 { ablationLog[ablated.isEmpty ? "(all)" : "-" + ablated, default: []].append(ms) }
    }
}

/// shared UI flags the stage / panels read (PL.ui)
enum UIState {
    static var expanded: String? = nil
    static var help = false
    static var narrow = false
    static var cinema = false
    static var modal: Bool { expanded != nil || help }
}
