// =====================================================================
// ARGUS (iPad) — core
// Swift mirror of js/core.js. Everything that the web build reached through
// the global `PL` namespace lives on the `PL` enum with the same names, so a
// line of the web source ports almost literally:
//     PL.clamp(v, 0, 1)    PL.sim.papers[i]    PL.time.t    PL.rgba(PL.C.pink, 0.5)
// All numbers are Double (JS numbers); GPU data is converted at upload.
// Free functions clamp / lerp / smooth / damp … are also global (the web
// modules destructured them from PL).
// =====================================================================
import Foundation
import QuartzCore

let TAU: Double = Double.pi * 2

// ------------------------------------------------------------ math (global, as destructured in the web modules)
@inline(__always) func clamp(_ v: Double, _ a: Double = 0, _ b: Double = 1) -> Double { v < a ? a : (v > b ? b : v) }
@inline(__always) func clampf(_ v: Float, _ a: Float = 0, _ b: Float = 1) -> Float { v < a ? a : (v > b ? b : v) }
@inline(__always) func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
@inline(__always) func invLerp(_ a: Double, _ b: Double, _ v: Double) -> Double { (v - a) / (b - a) }
@inline(__always) func remap(_ v: Double, _ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double { c + ((v - a) / (b - a)) * (d - c) }
@inline(__always) func smooth(_ e0: Double, _ e1: Double, _ x: Double) -> Double { let t = clamp((x - e0) / (e1 - e0)); return t * t * (3 - 2 * t) }
@inline(__always) func fract(_ x: Double) -> Double { x - x.rounded(.down) }
@inline(__always) func easeInOut(_ t: Double) -> Double { t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
@inline(__always) func easeOut(_ t: Double) -> Double { let u = 1 - t; return 1 - u * u * u }
@inline(__always) func wrapAngle(_ a: Double) -> Double { let r = a.truncatingRemainder(dividingBy: TAU); return r < 0 ? r + TAU : r }
/// exponential smoothing that is frame-rate independent: k = "speed" (1/s)
@inline(__always) func damp(_ cur: Double, _ target: Double, _ k: Double, _ dt: Double) -> Double { target + (cur - target) * exp(-k * dt) }
/// JS Math.floor → Int (safe for the ranges used here)
@inline(__always) func ifloor(_ x: Double) -> Int { Int(x.rounded(.down)) }
@inline(__always) func iround(_ x: Double) -> Int { Int((x + 0.5).rounded(.down)) }   // JS Math.round (half up)
@inline(__always) func jsRound(_ x: Double) -> Double { (x + 0.5).rounded(.down) }

// ------------------------------------------------------------ seeded random (bit-exact with the web build)
final class Mulberry32 {
    var a: UInt32
    init(_ seed: UInt32) { a = seed }
    @inline(__always) func next() -> Double {
        a = a &+ 0x6d2b79f5
        var t: UInt32 = (a ^ (a >> 15)) &* (1 | a)
        t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
        return Double(t ^ (t >> 14)) / 4294967296.0
    }
    @inline(__always) func callAsFunction() -> Double { next() }
}

@inline(__always) private func hash32(_ i: Int, _ s: Int) -> Double {
    let iu = UInt32(truncatingIfNeeded: i), su = UInt32(truncatingIfNeeded: s)
    var h: UInt32 = (iu ^ (su &* 0x27d4eb2d)) &* 0x85ebca6b
    h ^= h >> 13
    h = h &* 0xc2b2ae35
    h ^= h >> 16
    return Double(h) / 4294967296.0 * 2 - 1
}
/// smooth 1D value noise in [-1,1]; seed picks an independent lattice
@inline(__always) func noise1(_ x: Double, _ seed: Int = 0) -> Double {
    let fi = x.rounded(.down), f = x - fi, u = f * f * (3 - 2 * f)
    let i = Int(fi)
    return hash32(i, seed) * (1 - u) + hash32(i + 1, seed) * u
}
func fbm1(_ x: Double, _ seed: Int = 0, _ oct: Int = 3) -> Double {
    var v = 0.0, a = 0.5, f = 1.0
    for o in 0..<oct { v += a * noise1(x * f, seed + o * 17); f *= 2; a *= 0.5 }
    return v
}

// ------------------------------------------------------------ colour (sRGB, straight alpha, 0..1)
struct Color: Equatable {
    var r: Float, g: Float, b: Float, a: Float
    init(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    init(hex: String, _ alpha: Float = 1) {
        var h = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        let n = UInt32(h, radix: 16) ?? 0xffffff
        r = Float((n >> 16) & 255) / 255; g = Float((n >> 8) & 255) / 255; b = Float(n & 255) / 255; a = alpha
    }
    /// 0..255 integer channels (what the web build's rgba(r,g,b,a) strings carried)
    init(r255: Double, g255: Double, b255: Double, a: Double = 1) {
        r = Float(clamp(r255, 0, 255) / 255); g = Float(clamp(g255, 0, 255) / 255); b = Float(clamp(b255, 0, 255) / 255); self.a = Float(clamp(a))
    }
    @inline(__always) func alpha(_ a: Double) -> Color { Color(r, g, b, Float(clamp(a))) }
    @inline(__always) func withAlpha(_ a: Float) -> Color { Color(r, g, b, a) }
    @inline(__always) func scaled(_ k: Float) -> Color { Color(r * k, g * k, b * k, a) }
    var rgb: SIMD3<Float> { SIMD3(r, g, b) }
    var rgba: SIMD4<Float> { SIMD4(r, g, b, a) }
    /// premultiplied RGBA8 packed little-endian (r in the low byte), as the 2D shader unpacks it
    @inline(__always) func packedPremul(_ alphaMul: Float = 1) -> UInt32 {
        let aa = clampf(a * alphaMul)
        let rr = UInt32(clampf(r * aa) * 255 + 0.5), gg = UInt32(clampf(g * aa) * 255 + 0.5)
        let bb = UInt32(clampf(b * aa) * 255 + 0.5), a8 = UInt32(aa * 255 + 0.5)
        return rr | (gg << 8) | (bb << 16) | (a8 << 24)
    }
    static let white = Color(1, 1, 1, 1)
    static let black = Color(0, 0, 0, 1)
    static let clear = Color(0, 0, 0, 0)
}

/// The CSS design tokens (css/style.css :root) — PL.C.pink etc.
struct Palette {
    let bg = Color(hex: "#070707"), bg2 = Color(hex: "#0b0b0b")
    let panel = Color(hex: "#101010"), panel2 = Color(hex: "#141414")
    let line = Color(hex: "#222222"), line2 = Color(hex: "#2e2e2e"), line3 = Color(hex: "#3a3a3a")
    let fg = Color(hex: "#e8e8e8"), fg2 = Color(hex: "#bcbcbc"), dim = Color(hex: "#7c7c7c")
    let faint = Color(hex: "#4c4c4c"), ghost = Color(hex: "#262626")
    let pink = Color(hex: "#e9a5b0"), pink2 = Color(hex: "#b46a78")
    let green = Color(hex: "#a9dbc0"), green2 = Color(hex: "#5e9b7c")
    let lav = Color(hex: "#bab4ec"), amber = Color(hex: "#e8cb98"), red = Color(hex: "#ff6b74")
    subscript(name: String) -> Color {
        switch name {
        case "bg": return bg; case "bg2": return bg2; case "panel": return panel; case "panel2": return panel2
        case "line": return line; case "line2": return line2; case "line3": return line3
        case "fg": return fg; case "fg2": return fg2; case "dim": return dim; case "faint": return faint; case "ghost": return ghost
        case "pink": return pink; case "pink2": return pink2; case "green": return green; case "green2": return green2
        case "lav": return lav; case "amber": return amber; case "red": return red
        default: return .white
        }
    }
}

/// font spec for the 2D canvas: JetBrains Mono at `size` CSS px, weight 400…800
struct FontSpec: Equatable {
    var size: Double
    var weight: Int
    init(_ size: Double, _ weight: Int = 400) { self.size = size; self.weight = weight }
}

// ------------------------------------------------------------ ring-buffer series (PL.Series)
final class Series {
    let n: Int
    var a: [Double]
    var i = 0
    var count = 0
    init(_ n: Int = 240, _ fill: Double = 0) { self.n = n; a = [Double](repeating: fill, count: n) }
    @discardableResult @inline(__always) func push(_ v: Double) -> Series {
        a[i] = v; i = (i + 1) % n; if count < n { count += 1 }; return self
    }
    /// k = 0 is the oldest sample, n-1 the newest
    @inline(__always) func get(_ k: Int) -> Double { a[(i + k) % n] }
    @inline(__always) func last(_ back: Int = 0) -> Double { a[(i - 1 - back + n * 2) % n] }
    func toArray(_ out: inout [Double]) { if out.count != n { out = [Double](repeating: 0, count: n) }; for k in 0..<n { out[k] = get(k) } }
    func toArray() -> [Double] { var o = [Double](); toArray(&o); return o }
    func min() -> Double { var m = Double.infinity; for v in a where v < m { m = v }; return m }
    func max() -> Double { var m = -Double.infinity; for v in a where v > m { m = v }; return m }
    /// forget the recorded history (real-data mode starts its series at launch)
    func reset(_ fill: Double = 0) { for k in 0..<n { a[k] = fill }; i = 0; count = 0 }
    func mean() -> Double { var s = 0.0; for v in a { s += v }; return s / Double(n) }
}

// ------------------------------------------------------------ time (PL.time)
struct TimeState {
    var t: Double = 0          // simulation seconds (stops while paused)
    var dt: Double = 0         // last frame's sim delta (0 while paused)
    var real: Double = 0       // seconds of animation since boot (frame deltas capped at 0.1 s)
    var rdt: Double = 0
    var frame: Int = 0
    var speed: Double = 1
    var paused: Bool = false
    var fps: Double = 60
    var frameMs: Double = 16.7
}

struct WorldGeo {
    let R_IN = 1.0, R_BAND0 = 1.045, R_BAND1 = 1.31, R_OUT = 1.325, R_STREAK0 = 1.345, R_STREAK1 = 2.9
    let SEG = 64
}

/// shared time crosshair (PL.xhair)
struct XHair { var age: Double? = nil; var source: String? = nil; var t: Double = -1 }

// =====================================================================
// PL namespace
// =====================================================================
enum PL {
    static let VERSION = "2.0.0-ipad"
    static let TAU = Double.pi * 2
    static let WORLD = WorldGeo()
    static var C = Palette()
    static var time = TimeState()
    static let bus = Bus()
    static var sim: Sim! = nil
    static var stage: Stage! = nil
    static var xhair = XHair()
    /// display scale (device px per CSS px / point). 2 on every current iPad.
    static var dpr: Double = 2

    // math (also available as free functions)
    @inline(__always) static func clamp(_ v: Double, _ a: Double = 0, _ b: Double = 1) -> Double { v < a ? a : (v > b ? b : v) }
    @inline(__always) static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    @inline(__always) static func smooth(_ e0: Double, _ e1: Double, _ x: Double) -> Double { PaperLab.smooth(e0, e1, x) }
    @inline(__always) static func damp(_ c: Double, _ t: Double, _ k: Double, _ dt: Double) -> Double { PaperLab.damp(c, t, k, dt) }
    @inline(__always) static func fract(_ x: Double) -> Double { PaperLab.fract(x) }
    @inline(__always) static func easeInOut(_ t: Double) -> Double { PaperLab.easeInOut(t) }
    @inline(__always) static func easeOut(_ t: Double) -> Double { PaperLab.easeOut(t) }
    @inline(__always) static func wrapAngle(_ a: Double) -> Double { PaperLab.wrapAngle(a) }
    @inline(__always) static func noise1(_ x: Double, _ seed: Int = 0) -> Double { PaperLab.noise1(x, seed) }
    @inline(__always) static func fbm1(_ x: Double, _ seed: Int = 0, _ oct: Int = 3) -> Double { PaperLab.fbm1(x, seed, oct) }
    @inline(__always) static func remap(_ v: Double, _ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double { PaperLab.remap(v, a, b, c, d) }

    // ------------------------------------------------ random (global stream, same seed as the web build)
    static let rand = Mulberry32(0x9e3779b9)
    static func mulberry32(_ seed: UInt32) -> Mulberry32 { Mulberry32(seed) }
    @inline(__always) static func range(_ a: Double, _ b: Double, _ r: Mulberry32? = nil) -> Double { a + (b - a) * (r ?? rand).next() }
    /// inclusive integer range
    @inline(__always) static func randi(_ a: Int, _ b: Int, _ r: Mulberry32? = nil) -> Int { Int((Double(a) + Double(b - a + 1) * (r ?? rand).next()).rounded(.down)) }
    @inline(__always) static func pick<T>(_ arr: [T], _ r: Mulberry32? = nil) -> T { arr[Int((r ?? rand).next() * Double(arr.count))] }
    @inline(__always) static func chance(_ p: Double, _ r: Mulberry32? = nil) -> Bool { (r ?? rand).next() < p }
    static func gauss(_ r: Mulberry32? = nil) -> Double {
        let g = r ?? rand
        var u = 0.0, v = 0.0
        while u == 0 { u = g.next() }
        while v == 0 { v = g.next() }
        return sqrt(-2 * log(u)) * cos(TAU * v)
    }
    static func shuffle<T>(_ arr: inout [T], _ r: Mulberry32? = nil) {
        let g = r ?? rand
        var i = arr.count - 1
        while i > 0 { let j = Int((g.next() * Double(i + 1)).rounded(.down)); arr.swapAt(i, j); i -= 1 }
    }

    // ------------------------------------------------ formatting (JS semantics)
    static func pad(_ n: Int, _ w: Int = 2, _ c: Character = "0") -> String {
        let s = String(n)
        return s.count >= w ? s : String(repeating: c, count: w - s.count) + s
    }
    static func pad(_ s: String, _ w: Int, _ c: Character = " ") -> String {
        s.count >= w ? s : String(repeating: c, count: w - s.count) + s
    }
    /// String(s).padEnd(w).slice(0, w)
    static func padR(_ s: String, _ w: Int, _ c: Character = " ") -> String {
        let n = s.count
        if n == w { return s }
        if n > w { return String(s.prefix(w)) }
        return s + String(repeating: c, count: w - n)
    }
    /// Number.prototype.toFixed (round half away from zero on the decimal value; never "-0")
    static func fx(_ n: Double, _ d: Int = 1) -> String { toFixed(n, d) }
    static func toFixed(_ n: Double, _ d: Int) -> String {
        guard n.isFinite else { return "—" }
        if abs(n) >= 1e15 || d > 9 { return String(format: "%.\(d)f", n) }
        let p = pow10(d)
        var v = (abs(n) * p).rounded(.toNearestOrAwayFromZero)
        // guard tiny binary-representation errors (e.g. 0.285*100 = 28.499999…)
        if abs(abs(n) * p - v) > 0.499999999 && abs(abs(n) * p - v) < 0.5 { v = (abs(n) * p + 1e-9).rounded(.toNearestOrAwayFromZero) }
        let iv = UInt64(v)
        let neg = n < 0 && iv != 0
        var s: String
        if d == 0 { s = String(iv) } else {
            let ip = iv / UInt64(p), fp = iv % UInt64(p)
            var f = String(fp)
            if f.count < d { f = String(repeating: "0", count: d - f.count) + f }
            s = String(ip) + "." + f
        }
        return neg ? "-" + s : s
    }
    @inline(__always) static func pow10(_ d: Int) -> Double {
        switch d { case 0: return 1; case 1: return 10; case 2: return 100; case 3: return 1000; case 4: return 1e4; case 5: return 1e5; case 6: return 1e6; default: return pow(10, Double(d)) }
    }
    static func pct(_ v: Double, _ d: Int = 0) -> String { toFixed(v * 100, d) + "%" }
    static func si(_ n: Double, _ d: Int = 1) -> String {
        let a = abs(n)
        if a >= 1e12 { return toFixed(n / 1e12, d) + "T" }
        if a >= 1e9 { return toFixed(n / 1e9, d) + "G" }
        if a >= 1e6 { return toFixed(n / 1e6, d) + "M" }
        if a >= 1e3 { return toFixed(n / 1e3, d) + "k" }
        return toFixed(n, a < 10 && d > 0 ? d : 0)
    }
    static func bytes(_ n: Double, _ d: Int = 1) -> String {
        let u = ["B", "KB", "MB", "GB", "TB"]
        var i = 0, v = n
        while abs(v) >= 1024 && i < u.count - 1 { v /= 1024; i += 1 }
        return toFixed(v, i == 0 ? 0 : d) + " " + u[i]
    }
    static func hhmmss(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded(.down)))
        return pad(s / 3600) + ":" + pad((s / 60) % 60) + ":" + pad(s % 60)
    }
    static func mmss(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded(.down)))
        return pad(s / 60) + ":" + pad(s % 60)
    }
    static func hex(_ n: Int, _ w: Int = 4) -> String {
        var s = String(UInt32(truncatingIfNeeded: n), radix: 16)
        if s.count < w { s = String(repeating: "0", count: w - s.count) + s }
        return String(s.suffix(w))
    }

    // ------------------------------------------------ colours
    static func hexToRgb(_ h: String) -> SIMD3<Float> { Color(hex: h).rgb }
    /// PL.rgba(hex, a): the colour with alpha a (quantised to 1/255 like the web cache)
    @inline(__always) static func rgba(_ c: Color, _ a: Double) -> Color { Color(c.r, c.g, c.b, Float((clamp(a) * 255).rounded() / 255)) }
    @inline(__always) static func rgba(_ hex: String, _ a: Double) -> Color { Color(hex: hex, Float(clamp(a))) }
    /// grey level 0..1 -> colour
    @inline(__always) static func grey(_ v: Double, _ a: Double = 1) -> Color {
        let c = Float((clamp(v) * 255).rounded() / 255)
        return Color(c, c, c, Float((clamp(a) * 255).rounded() / 255))
    }
    @inline(__always) static func font(_ size: Double, _ weight: Int = 400) -> FontSpec { FontSpec(size, weight) }

    // ------------------------------------------------ error isolation
    static var errors: [(label: String, message: String)] = []
    private static var reported = Set<String>()
    static func reportError(_ label: String, _ message: String) {
        if reported.contains(label) { return }
        reported.insert(label)
        errors.append((label, message))
        NSLog("[PL] %@: %@", label, message)
    }

    // ------------------------------------------------ the one uptime clock
    static let UPTIME0: Double = 3 * 3600 + 20 * 60 + 34
    static let uptimeT0 = CACurrentMediaTime()
    static func uptime() -> Double { UPTIME0 + (CACurrentMediaTime() - uptimeT0) }
    static func uptimeAt(_ simT: Double) -> Double { uptime() - max(0, (time.t - simT) / (time.speed == 0 ? 1 : time.speed)) }

    // ------------------------------------------------ selection / hover
    static var focusSel = -1, focusHov = -1
    static func selected() -> Int { if let s = stage, s.ready { return s.selected }; return focusSel }
    static func hovered() -> Int { if let s = stage, s.ready { return s.hover }; return focusHov }

    // ------------------------------------------------ shared time crosshair
    private static var xhT: Double = -1
    private static var xhLast: Double?? = .none
    static func emitXhair(_ age: Double?, _ source: String) {
        let now = CACurrentMediaTime()
        guard let a = age else {
            if case .some(.none) = xhLast { return }
            xhLast = .some(nil)
            var e = Ev(.xhair); e.age = nil; e.source = source; bus.emit(e)
            return
        }
        if now - xhT < 0.033 { return }
        xhT = now; xhLast = .some(a)
        var e = Ev(.xhair); e.age = a; e.source = source; bus.emit(e)
    }

    // ------------------------------------------------ shared pulse timing
    private static var pulses: [String: Double] = [:]
    static func pulse(_ key: String) { pulses[key] = time.real }
    @inline(__always) static func pulseEnv(_ age: Double) -> Double { age < 0 ? 0 : (age < 0.08 ? age / 0.08 : exp(-(age - 0.08) / 0.2)) }
    static func pulseV(_ key: String) -> Double {
        guard let t0 = pulses[key] else { return 0 }
        let v = pulseEnv(time.real - t0)
        if v < 0.004 && time.real - t0 > 0.1 { pulses[key] = nil; return 0 }
        return v
    }
    // integer-keyed fast paths for the hot per-paper / per-agent pulses
    private static var paperPulse = [Double](repeating: -1e9, count: 64)
    private static var agentPulse = [Double](repeating: -1e9, count: 12)
    static func pulsePaper(_ i: Int) { if i >= 0 && i < 64 { paperPulse[i] = time.real } }
    static func pulseAgent(_ i: Int) { if i >= 0 && i < 12 { agentPulse[i] = time.real } }
    @inline(__always) static func pulseVPaper(_ i: Int) -> Double { i >= 0 && i < 64 ? pulseEnv(time.real - paperPulse[i]) : 0 }
    @inline(__always) static func pulseVAgent(_ i: Int) -> Double { i >= 0 && i < 12 ? pulseEnv(time.real - agentPulse[i]) : 0 }

    static func installCoreListeners() {
        bus.on(.select) { e in focusSel = e.paper >= 0 ? e.paper : -1 }
        bus.on(.hover) { e in focusHov = e.paper >= 0 ? e.paper : -1 }
        bus.on(.xhair) { e in
            if let a = e.age, a.isFinite { xhair.age = max(0, a); xhair.source = e.source.isEmpty ? nil : e.source }
            else { xhair.age = nil; xhair.source = nil }
            xhair.t = time.real
        }
    }
}

// ------------------------------------------------------------ string helpers used by the ports
extension String {
    /// JS s.slice(a, b) on unicode scalars
    func slice(_ a: Int, _ b: Int? = nil) -> String {
        let n = count
        var s = a < 0 ? max(0, n + a) : min(a, n)
        var e = b == nil ? n : (b! < 0 ? max(0, n + b!) : min(b!, n))
        if e < s { e = s }
        if s == 0 && e == n { return self }
        s = Swift.min(s, n)
        let i0 = index(startIndex, offsetBy: s), i1 = index(i0, offsetBy: e - s)
        return String(self[i0..<i1])
    }
    func padStart(_ w: Int, _ c: Character = " ") -> String { PL.pad(self, w, c) }
    func padEnd(_ w: Int, _ c: Character = " ") -> String { count >= w ? self : self + String(repeating: c, count: w - count) }
}
