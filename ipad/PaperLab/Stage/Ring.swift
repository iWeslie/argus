// =====================================================================
// ARGUS — stage module "ring": the turntable data ring (转盘)   (port of js/stage/ring.js)
//
// Geometry (all ring-local, rotated by PL.sim.ringRot in the shaders):
//   R_IN (1.0)       inner rail: crisp circle + 1° ruler (5°/10° longer), agent progress arcs just inside it
//   R_IN..RB         dark gap
//   RB..R_BAND0      lit bevel (the slab's inner face, z 0 -> -HB) carrying the paper numbers
//   R_BAND0..R_BAND1 opaque black band = 64 "data cards", one per paper
//   R_BAND1          outer vertical wall (z 0 -> -WALL_H, seen on the near side)
//   R_BAND1..R_OUT   status pips (tiny per-paper progress bars)
//   R_OUT (1.325)    outer rail: vernier ruler (0.25°/1°/5°/10°) + degree labels
//
// Card atlas: one canvas-rendered cell per paper, x = radial (inner -> outer, text reads outward),
// y = tangential (top of a cell = the card's higher-angle edge). Native: a 64-slice 2D-array texture
// (640 x 256 texels per slice, full mip chain PER SLICE -> no bleeding between cards at any level;
// the web kept per-cell mips through MIP_CELL levels and shared the far ones).
// Cells are re-rendered on 'status' / 'outcome' / 'land' / 'complete' / 'dispatch' (and a slow live
// refresh of working cards), split over two frames like the web: raster one dirty card into the
// one-cell scratch Canvas (Canvas2D, same 2D code as the web painter), blit it into its slice + regen
// that slice's mips on the next frame. Boot renders 16 cards per frame into a tall boot canvas.
// VALIDATE refresh beam (StageBridge.streaksScan): cards re-type as it passes.
// Late web fonts: not applicable natively (the font is bundled).
//
// Per-frame shader effects (no buffer rebuilds): heat glow, active-card brightening into bloom, type-in
// reveal after a re-render, landing flash, hover / selected outlines + corner brackets, agent progress
// arcs, a slow world-space scan sweep, row glints, LOD fades (panorama calm, close-up crisp).
// Debug: -ringDump /path/prefix [-ringDumpCards 0,5,19] [-ringDumpAfter s] writes card slices as PNGs.
// =====================================================================
import Foundation
import Metal
import simd
import UIKit

private let SEG = 64
private let R_IN = PL.WORLD.R_IN, R0 = PL.WORLD.R_BAND0, R1 = PL.WORLD.R_BAND1, R_OUT = PL.WORLD.R_OUT
private let WALL_H = 0.032          // outer wall height (the slab hangs below z = 0)
private let RB = 1.0255, HB = 0.020 // inner bevel: from the band edge (R0, z 0) down to (RB, z -HB)
private let NSEG_BAND = 2048        // tangential tessellation (fragment shader does exact polar math)
private let NSEG_WALL = 1024

// ---------------------------------------------------------------- card cell (logical px)
private let CW = 640.0, CH = 256.0  // radial x tangential
private let TOP = 8.0, PITCH = 16.0 // 15 text rows per card
private let XC = 46.0               // content start (after line-number gutter)
private let XE = 538.0              // content end
private let XV = 548.0              // value column start
@inline(__always) private func by(_ k: Int) -> Double { TOP + Double(k) * PITCH + 12 }   // baseline of row k
private let BOOT_N = 16             // cards per boot batch (one tall canvas)

// ================================================================ text + colour helpers
private enum LV { static let B = 0.96, N = 0.80, M = 0.64, D = 0.47, F = 0.31, G = 0.16 }
@inline(__always) private func grey(_ v: Double) -> Color { let c = jsRound(clamp(v) * 255); return Color(r255: c, g255: c, b255: c) }
@inline(__always) private func tint(_ c: Color, _ k: Double) -> Color {
    Color(r255: jsRound(Double(c.r) * k * 255), g255: jsRound(Double(c.g) * k * 255), b255: jsRound(Double(c.b) * k * 255))
}
private let BLACK = Color(0, 0, 0, 1)
@inline(__always) private func pad3(_ n: Double) -> String { PL.pad(max(0, iround(n)), 3) }
private func hashStr(_ s: String) -> UInt32 { var h: UInt32 = 2166136261; for c in s.utf16 { h ^= UInt32(c); h = h &* 16777619 }; return h }
@inline(__always) private func ffloor(_ x: Double) -> Int { Int(x.rounded(.down)) }

private func sci(_ v: Double, _ d: Int = 1) -> String {
    let e = Int(log10(v).rounded(.down)); let m = v / pow(10, Double(e))
    return PL.toFixed(m, d) + "e" + String(e)
}
/// Number.prototype.toExponential(0)
private func toExp0(_ v: Double) -> String {
    if v == 0 { return "0e+0" }
    var e = Int(log10(abs(v)).rounded(.down)); var m = (abs(v) / pow(10, Double(e))).rounded(.toNearestOrAwayFromZero)
    if m >= 10 { m = 1; e += 1 }
    return (v < 0 ? "-" : "") + String(Int(m)) + "e" + (e < 0 ? "-" : "+") + String(abs(e))
}

// ================================================================ card content tables
private enum Kind: Int { case code = 0, table, hex, matrix, bars, eq, log }
private let NKINDS = 7
private let HEAD: [(String, [(String, String)])] = [
    ("slash", [("sigma", "context"), ("method", "source"), ("solver", "kernel"), ("port", "listing")]),
    ("box", [("channel", "residue"), ("channel", "receipt"), ("record", "store"), ("symbol", "table")]),
    ("dots", [("packet", "buffer"), ("page", "bytes"), ("blob", "stream"), ("packet", "frame")]),
    ("grid", [("route", "workers"), ("shard", "map"), ("lane", "owners"), ("route", "keys")]),
    ("rows", [("method", "scenes"), ("residual", "trace"), ("scene", "match"), ("error", "band")]),
    ("sigma", [("equation", "extract"), ("model", "terms"), ("operator", "form"), ("scheme", "order")]),
    ("chev", [("trace", "feed"), ("agent", "journal"), ("event", "tail"), ("bus", "trace")]),
]
private let STAGE_SHORT = ["QUEUE", "READ", "EXTR", "BUILD", "VALID", "DONE"]
private let TABLE_KEYS = ["record", "store", "flag", "line", "trace", "repo", "eq", "fig", "page", "ref", "seed", "scene", "cfl", "grid", "tol", "dt"]
private let HEX_WORDS = ["ready", "uint8", "sent", "ack", "f32", "u16", "sync", "lread", "spread", "queued", "flush", "ok"]
private func agentState(_ s: String) -> String? { switch s { case "idle": return "idle"; case "dispatch": return "send"; case "working": return "busy"; case "blocked": return "wait"; default: return nil } }
@inline(__always) private func roleIdx(_ r: String) -> Int { switch r { case "read": return 1; case "build": return 2; case "review": return 3; case "UI": return 4; default: return 0 } }
private func paperRng(_ p: Paper, _ salt: Int) -> Mulberry32 {
    PL.mulberry32(0x51ed27 ^ (UInt32(truncatingIfNeeded: p.i + 1) &* 0x9e3779b1) ^ (UInt32(truncatingIfNeeded: salt + 7) &* 0x85ebca6b))
}

private struct LogEntry { var seq: String; var verb: String; var text: String; var t: Double; var tint: Color? }

// mini syntax highlighter tokens (port of the JS regex /(#.*$)|("[^"]*")|(\b\d[\d._]*(?:e-?\d+)?\b)|([A-Za-z_][\w]*)|(\s+)|(.)/g)
private let KW: Set<String> = ["def", "for", "in", "return", "assert", "if", "else", "import", "from", "with", "while", "yield", "lambda", "not", "and", "or"]
@inline(__always) private func isWord(_ c: UInt16) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
@inline(__always) private func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
@inline(__always) private func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 11 || c == 12 || c == 0xa0 }

private struct RingU { var a: SIMD4<Float>; var b: SIMD4<Float> }   // ring_U in Ring.metal

final class RingModule: StageModule {
    let name = "ring"
    let order = 30

    // ------------------------------------------------------------ state (S)
    private var ready = false
    private var kind = [UInt8](repeating: 0, count: SEG)
    private var t0 = [Double](repeating: -100, count: SEG)      // sim time of last "major" re-render (type-in)
    private var flash = [Double](repeating: 0, count: SEG)
    private var act = [Double](repeating: 0, count: SEG)
    private var hov = [Double](repeating: 0, count: SEG)
    private var sel = [Double](repeating: 0, count: SEG)
    private var tok = [Double](repeating: 0, count: SEG)        // tokens spent on each paper (k)
    private var jobs = [Int](repeating: 0, count: SEG)
    private var logs: [[LogEntry]] = []
    private var lastRender = [Double](repeating: -1e9, count: SEG)
    private var scanSeen = [Double](repeating: -1e4, count: SEG) // last refresh-beam pass handled per card
    private var dirtyOrder: [Int] = []                           // insertion-ordered Map paper -> major
    private var dirtyIn = [Bool](repeating: false, count: SEG)
    private var dirtyMajor = [Bool](repeating: false, count: SEG)
    private var pend: (i: Int, major: Bool)? = nil              // rastered into the scratch canvas, uploads next frame
    private var refreshAcc = 0.0, refreshCursor = 0
    private var busHover = -1, busSel = -1
    private var tuneGain: Float = 1.0, tuneLift: Float = 0.26
    /// per-frame shader data: [0,64) cardA (heat, activity, age, flash) · [64,128) cardB (hover, selected, progress, code)
    /// · [128,140) agents (segment or -1, progress, role index, state) · [140,145) role colours
    private var cardData = [SIMD4<Float>](repeating: .zero, count: 145)

    // GPU
    private var atlas: MTLTexture!
    private var sliceViews: [MTLTexture] = []
    private var labels: MTLTexture!
    private var bandBuf: MTLBuffer!, wallBuf: MTLBuffer!, railBuf: MTLBuffer!
    private let bandCount = NSEG_BAND * 2 + 2, wallCount = NSEG_WALL * 2 + 2
    private var scratch: Canvas!
    private var boot: Canvas? = nil
    private var labelCanvas: Canvas? = nil
    private var labelReq = false
    private var bootNext = 0, bootStart = 0, bootCount = 0
    private var uploadReq = -1
    private var ctx: Ctx!
    private var ysScratch = [Double](repeating: 0, count: 72)
    // debug dump
    private let dumpPath = LaunchArgs.str("ringDump")
    private var dumpDone = false

    // ================================================================ setup
    func setup(_ s: Stage) {
        let sim = PL.sim!
        assignKinds()
        seedLogs()
        for i in 0..<SEG {
            let p = sim.papers[i]
            let R = paperRng(p, 3)
            tok[i] = 14 + Double(p.eqs) * 1.6 + Double(p.pages) * 2.2 + Double(p.stage) * 16 + R() * 40
            jobs[i] = p.stage * 2 + ffloor(R() * 3)
        }
        cardData[140] = SIMD4(0.9, 0.9, 0.9, 0)
        for (k, r) in ["read", "build", "review", "UI"].enumerated() { let c = DATA.ROLE_COLOR[r]!.rgb; cardData[141 + k] = SIMD4(c.x, c.y, c.z, 0) }

        // ---- meshes (static, built once)
        let dev = Gfx.shared.device
        let band = annulus(R0, R1, NSEG_BAND)
        bandBuf = dev.makeBuffer(bytes: band, length: band.count * 4, options: .storageModeShared)
        var wall = slabStrip(R0, 0, RB, -HB, -1, NSEG_WALL); wall += slabStrip(R1, 0, R1, -WALL_H, 1, NSEG_WALL)
        wallBuf = dev.makeBuffer(bytes: wall, length: wall.count * 4, options: .storageModeShared)
        var rail = annulus(R_IN - 0.0115, RB, NSEG_BAND); rail += annulus(R1, R_OUT + 0.0205, NSEG_BAND)
        railBuf = dev.makeBuffer(bytes: rail, length: rail.count * 4, options: .storageModeShared)

        // ---- card atlas: 64 slices of one cell, full mip chain per slice (scale 1: 640 texels across the band)
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .rgba8Unorm
        d.width = Int(CW); d.height = Int(CH); d.arrayLength = SEG
        d.mipmapLevelCount = Int(log2(max(CW, CH)).rounded(.down)) + 1
        d.usage = [.shaderRead]
        d.storageMode = .private
        atlas = dev.makeTexture(descriptor: d)!
        atlas.label = "ring cards"
        sliceViews = (0..<SEG).map { atlas.makeTextureView(pixelFormat: .rgba8Unorm, textureType: .type2D, levels: 0..<atlas.mipmapLevelCount, slices: $0..<($0 + 1))! }
        labels = Gfx.shared.makeTexture(480, 320, .rgba8Unorm, usage: [.shaderRead], mips: true, label: "ring labels")
        scratch = Canvas(CW, CH, dpr: 1, label: "ring card")
        boot = Canvas(CW, CH * Double(BOOT_N), dpr: 1, label: "ring boot")
        labelCanvas = Canvas(480, 320, dpr: 1, label: "ring labels")
        dirtyOrder.reserveCapacity(SEG)
        bindBus()
        s.atlasRadial = CW        // texels across the band (zoom-in limit: cards never magnified > 1.3x)
        StageBridge.ringRunning = true
    }

    private func annulus(_ rA: Double, _ rB: Double, _ n: Int) -> [Float] {
        var v = [Float](); v.reserveCapacity((n + 1) * 4)
        for k in 0...n { let a = Double(k) / Double(n) * TAU, c = cos(a), s = sin(a); v += [Float(c * rA), Float(s * rA), Float(c * rB), Float(s * rB)] }
        return v
    }
    private func slabStrip(_ rTop: Double, _ zTop: Double, _ rBot: Double, _ zBot: Double, _ side: Double, _ n: Int) -> [Float] {
        var v = [Float](); v.reserveCapacity((n + 1) * 8)
        for k in 0...n {
            let a = Double(k) / Double(n) * TAU, c = cos(a), s = sin(a)
            v += [Float(c * rTop), Float(s * rTop), Float(zTop), Float(side), Float(c * rBot), Float(s * rBot), Float(zBot), Float(side)]
        }
        return v
    }

    // ---------------------------------------------------------------- kinds per card (no equal neighbours)
    private func assignKinds() {
        let R = PL.mulberry32(0x7a11)
        var prev = -1
        for i in 0..<SEG {
            var k: Int
            repeat { k = ffloor(R() * Double(NKINDS)) } while k == prev || (i == SEG - 1 && k == Int(kind[0]))
            kind[i] = UInt8(k); prev = k
        }
    }

    // ---------------------------------------------------------------- per-card journal (fed by bus events)
    private func seedLogs() {
        if !logs.isEmpty { return }
        for i in 0..<SEG {
            let R = PL.mulberry32(UInt32(4242 + i * 31))
            var L: [LogEntry] = []
            let n = 13 + ffloor(R() * 5)
            for k in 0..<n {
                let role = DATA.ROLES[ffloor(R() * 4)]
                let seq = PL.pad(ffloor(R() * 999), 3)
                let text = PL.pick(DATA.TASKS[role]!, R)
                let t = -Double(n - k) * (8 + R() * 30)
                L.append(LogEntry(seq: seq, verb: DATA.ROLE_VERB[role]!, text: text, t: t, tint: nil))
            }
            logs.append(L)
        }
    }
    private func pushLog(_ i: Int, _ verb: String, _ text: String, _ tintC: Color? = nil) {
        guard i >= 0 && i < SEG else { return }
        logs[i].append(LogEntry(seq: PL.pad(PL.sim.seq % 1000, 3), verb: verb, text: text, t: PL.sim.t, tint: tintC))
        if logs[i].count > 24 { logs[i].removeFirst(logs[i].count - 24) }
    }
    private func markDirty(_ i: Int, _ major: Bool) {
        if i < 0 || i >= SEG { return }
        if dirtyIn[i] { dirtyMajor[i] = dirtyMajor[i] || major } else { dirtyIn[i] = true; dirtyMajor[i] = major; dirtyOrder.append(i) }
    }

    private func bindBus() {
        let B = PL.bus
        B.on(.dispatch) { [weak self] d in
            guard let self = self else { return }
            let a = d.agent >= 0 && d.agent < PL.sim.agents.count ? PL.sim.agents[d.agent] : nil
            self.pushLog(d.paper, DATA.ROLE_VERB[d.role] ?? d.role, a?.task ?? "dispatch"); self.markDirty(d.paper, false)
        }
        B.on(.land) { [weak self] d in
            guard let self = self, d.paper >= 0 && d.paper < SEG else { return }
            self.flash[d.paper] = max(self.flash[d.paper], 1)
            self.pushLog(d.paper, "land", "agent \(PL.pad(d.agent + 1)) \(d.role) attached"); self.markDirty(d.paper, true)
        }
        B.on(.complete) { [weak self] d in
            guard let self = self, d.paper >= 0 && d.paper < SEG else { return }
            self.jobs[d.paper] += 1
            self.pushLog(d.paper, d.ok ? "done" : "fail", "\(d.role) job closed", d.ok ? nil : PL.C.pink); self.markDirty(d.paper, false)
        }
        B.on(.status) { [weak self] d in
            guard let self = self else { return }
            self.pushLog(d.paper, "state", "\(d.from) -> \(d.to)"); self.markDirty(d.paper, true)
        }
        B.on(.outcome) { [weak self] d in
            guard let self = self, d.paper >= 0 && d.paper < SEG else { return }
            self.flash[d.paper] = max(self.flash[d.paper], 1.4)
            let m = d.result == "match"
            self.pushLog(d.paper, m ? "match" : "flag", m ? "reference outputs match" : "needs further review", m ? PL.C.green : PL.C.pink); self.markDirty(d.paper, true)
        }
        B.on(.hover) { [weak self] d in self?.busHover = d.paper }
        B.on(.select) { [weak self] d in self?.busSel = d.paper }
    }

    // ================================================================ card painter (2D canvas, same code as the web)
    @inline(__always) private func txt(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ weight: Int, _ color: Color, _ align: TextAlign = .left) {
        ctx.font = PL.font(size, weight); ctx.fillStyle = color; ctx.textAlign = align; ctx.fillText(s, x, y)
    }
    private func spaced(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ weight: Int, _ color: Color, _ sp: Double) {
        ctx.letterSpacing = sp; txt(s, x, y, size, weight, color); ctx.letterSpacing = 0
    }
    @inline(__always) private func charW(_ size: Double, _ weight: Int = 400) -> Double { ctx.textWidth("0000000000", PL.font(size, weight)) / 10 }
    @inline(__always) private func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: Color) { ctx.fillStyle = c; ctx.fillRect(x, y, w, h) }
    private func frame(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: Color) {
        ctx.fillStyle = c; ctx.fillRect(x, y, w, 1); ctx.fillRect(x, y + h - 1, w, 1); ctx.fillRect(x, y, 1, h); ctx.fillRect(x + w - 1, y, 1, h)
    }
    private func hline(_ x: Double, _ y: Double, _ w: Double, _ c: Color, _ dash: Double = 0) {
        ctx.fillStyle = c
        if dash == 0 { ctx.fillRect(x, y, w, 1); return }
        var k = 0.0; while k < w { ctx.fillRect(x + k, y, min(dash, w - k), 1); k += dash * 2 }
    }
    private func vline(_ x: Double, _ y: Double, _ h: Double, _ c: Color, _ dash: Double = 0) {
        ctx.fillStyle = c
        if dash == 0 { ctx.fillRect(x, y, 1, h); return }
        var k = 0.0; while k < h { ctx.fillRect(x, y + k, 1, min(dash, h - k)); k += dash * 2 }
    }

    /// tiny prefix glyphs drawn with primitives (no font fallback surprises)
    private func prefix(_ kind: String, _ x: Double, _ y: Double, _ c: Color) {
        ctx.fillStyle = c
        let t = y - 8
        switch kind {
        case "box": frame(x, t, 8, 8, c)                                                         // []
        case "dots": for (dx, dy) in [(0.0, 0.0), (5, 0), (0, 5), (5, 5)] { ctx.fillRect(x + dx, t + dy, 2, 2) }   // ∷
        case "slash": txt("//", x - 1, y, 11, 700, c)
        case "rows": frame(x, t, 9, 8, c); ctx.fillRect(x + 2, t + 2, 5, 1); ctx.fillRect(x + 2, t + 5, 5, 1)  // ▤
        case "sigma": txt("Σ", x, y, 11, 700, c)
        case "chev":                                                                               // »
            ctx.fillRect(x, t + 1, 2, 2); ctx.fillRect(x + 2, t + 3, 2, 2); ctx.fillRect(x, t + 5, 2, 2)
            ctx.fillRect(x + 5, t + 1, 2, 2); ctx.fillRect(x + 7, t + 3, 2, 2); ctx.fillRect(x + 5, t + 5, 2, 2)
        case "grid": for i in 0..<3 { for j in 0..<3 where (i + j) % 2 == 0 { ctx.fillRect(x + Double(i) * 3, t + Double(j) * 3, 2, 2) } }
        default: ctx.fillRect(x, t + 3, 6, 2)
        }
    }

    /// braille-like dot strip; bits from a hash stream
    private func dotStrip(_ x: Double, _ y: Double, _ w: Double, _ rows: Int, _ seed: UInt32, _ c: Color, _ density: Double) {
        let R = PL.mulberry32(seed)
        ctx.fillStyle = c
        let cell = 7.0
        var cx = 0.0
        while cx + 5 <= w {
            if R() < 0.12 { cx += cell; continue }   // word gaps
            for ry in 0..<rows { for dx in 0..<2 { if R() < density { ctx.fillRect(x + cx + Double(dx) * 3, y + Double(ry) * 3, 2, 2) } } }
            cx += cell
        }
    }

    /// mini syntax highlighter for the code cards
    private func codeLine(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ accent: Color?) {
        ctx.font = PL.font(size, 400)
        let cw = charW(size, 400)
        let u = Array(s.utf16), n = u.count
        var i = 0, cx = x
        @inline(__always) func at(_ k: Int) -> UInt16 { k < n ? u[k] : 0 }
        @inline(__always) func boundary(_ p: Int) -> Bool { let a = p > 0 && isWord(u[p - 1]), b = p < n && isWord(u[p]); return a != b }
        while i < n {
            let c = u[i]
            var end = i + 1
            var col: Color
            var space = false
            var ident = false
            if c == 35 { end = n; col = grey(LV.F) }                                                          // # comment
            else if c == 34, let q = (i + 1..<n).first(where: { u[$0] == 34 }) { end = q + 1; col = accent.map { tint($0, 0.86) } ?? grey(LV.B) }   // "string"
            else if isDigit(c) && boundary(i), let e = numberEnd(u, i, boundary) { end = e; col = grey(LV.B * 0.92) }
            else if isWord(c) && !isDigit(c) { while end < n && isWord(u[end]) { end += 1 }; ident = true; col = grey(LV.N * 0.9) }
            else if isSpace(c) { while end < n && isSpace(u[end]) { end += 1 }; space = true; col = grey(0) }
            else { col = grey(LV.D) }
            let len = end - i
            if space { cx += Double(len) * cw; i = end; continue }
            let tokS = String(utf16CodeUnits: Array(u[i..<end]), count: len)
            if ident { col = KW.contains(tokS) ? grey(LV.B) : (at(end) == 40 ? grey(0.84) : grey(LV.N * 0.9)) }
            ctx.fillStyle = col; ctx.textAlign = .left
            ctx.fillText(tokS, cx, y)
            cx += Double(len) * cw
            i = end
            if cx > XE { break }
        }
    }
    /// \d[\d._]*(?:e-?\d+)?\b with backtracking (regex semantics)
    private func numberEnd(_ u: [UInt16], _ i: Int, _ boundary: (Int) -> Bool) -> Int? {
        let n = u.count
        var jmax = i + 1
        while jmax < n && (isDigit(u[jmax]) || u[jmax] == 46 || u[jmax] == 95) { jmax += 1 }
        var j = jmax
        while j >= i + 1 {
            if j < n && u[j] == 101 {
                var k = j + 1
                if k < n && u[k] == 45 { k += 1 }
                var d = k
                while d < n && isDigit(u[d]) { d += 1 }
                var e = d
                while e >= k + 1 { if boundary(e) { return e }; e -= 1 }
            }
            if boundary(j) { return j }
            j -= 1
        }
        return nil
    }

    // ---------------------------------------------------------------- card content
    private func codeFor(_ p: Paper, _ R: Mulberry32) -> [(Int, String)] {
        let sim = PL.sim!
        let mid = p.method < sim.methods.count ? sim.methods[p.method].id : "M" + PL.pad(p.method + 1)
        let steps = [600, 800, 1200, 1600, 2400][ffloor(R() * 5)]
        var L: [(Int, String)] = []
        L.append((0, "def reproduce_\(p.id.lowercased())(paper):"))
        L.append((1, "cfg = paper.settings(page=\(2 + ffloor(R() * Double(p.pages - 2))))"))
        L.append((1, "# \(p.short.lowercased()) / \(p.venue) \(p.year)"))
        var pool = DATA.CODE
        PL.shuffle(&pool, R)
        L.append((1, pool[0]))
        L.append((1, "for step in range(\(steps)):"))
        L.append((2, pool[1]))
        L.append((2, pool[2]))
        if R() < 0.5 { L.append((3, pool[3])) }
        L.append((1, "r = norm(u - u_ref) / norm(u_ref)  # \(sci(p.residual, 2))"))
        if let res = p.result, !res.isEmpty { L.append((1, "emit(\"\(res)\", \"\(mid)\")")) }
        else { L.append((1, "assert r < 2.5e-3, \"residual\"")) }
        L.append((1, "return state  # v\(p.version)"))
        while L.count < 12 { L.append((1, pool[4 + L.count % 8])) }
        return Array(L.prefix(12))
    }

    // per-kind bodies (rows 2..13)
    private func bodyCode(_ p: Paper, _ R: Mulberry32, _ acc: Color?) {
        let lines = codeFor(p, R)
        let ag = p.agent >= 0 ? PL.sim.agents[p.agent] : nil
        let cur = ag != nil && ag!.state == "working" ? min(11, ffloor(ag!.progress * 12)) : -1
        let cw = charW(11, 400)
        for j in 0..<lines.count {
            let y = by(2 + j)
            let (ind, s) = lines[j]
            if j == cur { rect(XC - 3, y - 11, 330, 15, grey(0.13)); rect(XC - 3, y - 11, 2, 15, grey(LV.B)) }
            let changed = hashStr(p.id + String(j) + String(p.version)) % 7 == 0
            if changed { txt(j % 2 != 0 ? "~" : "+", 33, y, 10, 700, acc.map { tint($0, 0.8) } ?? grey(LV.M)) }
            codeLine(s, XC + Double(ind) * 2 * cw, y, 11, acc != nil && j > 2 && j < 9 ? acc : nil)
        }
        // right side: call-graph stub (tiny boxes + connectors), reads as structure
        let gx = 404.0, gy = by(2) - 9
        let n = 4 + ffloor(R() * 3)
        var px = -1.0, py = -1.0
        for k in 0..<n {
            let x = gx + Double(ffloor(R() * 7)) * 16, y = gy + Double(k) * 30
            let w = 28 + Double(ffloor(R() * 4)) * 8
            frame(x, y, w, 12, grey(LV.F))
            rect(x + 3, y + 5, max(4, w - 10 - Double(ffloor(R() * 12))), 2, grey(k == n / 2 ? LV.N : LV.D))
            if px >= 0 { vline(px + 6, py + 12, y - py - 12, grey(LV.G)); hline(px + 6, y + 6, max(1, x - px - 6), grey(LV.G)) }
            px = x; py = y
        }
    }

    private func tableVal(_ p: Paper, _ k: String) -> Double {
        switch k {
        case "record": return Double(p.refs); case "store": return Double(p.pages * 64); case "flag": return Double(p.stage)
        case "line": return Double(100 + p.eqs * 7); case "trace": return Double(p.figs * 13); case "repo": return Double(p.year)
        case "eq": return Double(p.eqs); case "fig": return Double(p.figs); case "page": return Double(p.pages); case "ref": return Double(p.refs)
        case "seed": return 1337; case "scene": return Double(p.scene + 1); case "cfl": return 0.42; case "grid": return 256
        case "tol": return 1e-6; default: return 1.0 / 240
        }
    }
    private func bodyTable(_ p: Paper, _ R: Mulberry32, _ acc: Color?) {
        let sim = PL.sim!
        var keys = TABLE_KEYS
        PL.shuffle(&keys, R)
        let base = 1200 + p.i * 16
        for j in 0..<10 {
            let y = by(2 + j) - 1
            let k = keys[j]
            txt(String(base + j * 2), XC, y, 10, 400, grey(LV.F))
            txt(k, XC + 34, y, 10, 400, grey(LV.N))
            txt("sym:" + PL.hex(Int(hashStr(p.arxiv + k)), 4), XC + 92, y, 10, 400, grey(LV.D))
            let v = tableVal(p, k)
            let vs = v < 0.01 ? toExp0(v) : v < 1 ? PL.toFixed(v, 3) : String(iround(v))
            txt(vs, XC + 236, y, 10, j == 0 || k == "flag" ? 700 : 400, j == 0 ? grey(LV.B) : grey(LV.M), .right)
        }
        // right sub-table: this paper's pipeline, boxed indices like the reference "[01] llread"
        let x0 = 318.0
        vline(x0 - 12, by(2) - 10, 6 * PITCH, grey(LV.G), 2)
        for s in 0..<6 {
            let y = by(2 + s) - 1
            let done = s < p.stage || (s == 5 && p.stage == 5)
            let cur = s == p.stage && p.stage < 5
            let bx = x0, bw = 22.0
            if done { rect(bx, y - 9, bw, 12, grey(0.62)); txt(PL.pad(s + 1), bx + 11, y, 9, 700, BLACK, .center) }
            else if cur { let c = acc.map { tint($0, 0.9) } ?? grey(LV.B); frame(bx, y - 9, bw, 12, c); txt(PL.pad(s + 1), bx + 11, y, 9, 700, c, .center) }
            else { frame(bx, y - 9, bw, 12, grey(LV.G)); txt(PL.pad(s + 1), bx + 11, y, 9, 400, grey(LV.F), .center) }
            txt(DATA.STAGES[s], bx + 30, y, 10, cur ? 700 : 400, done ? grey(LV.N) : cur ? grey(LV.B) : grey(LV.F))
            txt(done ? "ok" : cur ? (p.agent >= 0 ? "run" : "next") : "--", XE, y, 9, 400,
                done ? (s == 5 && p.result == "review" ? tint(PL.C.pink, 0.9) : grey(LV.D)) : grey(LV.F), .right)
        }
        // receipt block under the pipeline (two key/value columns)
        let rc: [(String, String)] = [
            ("jobs", PL.pad(jobs[p.i], 2)), ("ver", "v\(p.version)"),
            ("refs", String(p.refs)), ("figs", PL.pad(p.figs, 2)),
            ("heat", PL.toFixed(sim.heat[p.i], 2)), ("M", p.method < sim.methods.count ? sim.methods[p.method].id : "--"),
            ("tok", "\(iround(tok[p.i]))k"), ("agt", p.agent >= 0 ? sim.agents[p.agent].id : "--"),
        ]
        hline(x0, by(8) - 13, XE - x0, grey(0.1), 2)
        for j in 0..<rc.count {
            let cx = x0 + Double(j % 2) * 116, y = by(8 + (j >> 1)) - 1
            txt(rc[j].0, cx, y, 9, 400, grey(LV.F))
            txt(rc[j].1, cx + 100, y, 10, 400, j == 7 && p.agent >= 0 ? grey(LV.B) : grey(LV.N), .right)
        }
        // braille strip across the card
        dotStrip(XC, by(12) - 8, XE - XC, 4, hashStr(p.arxiv) ^ UInt32(truncatingIfNeeded: p.version), grey(LV.M), 0.38)
    }

    private func bodyHex(_ p: Paper, _ R: Mulberry32, _ acc: Color?) {
        let src = Array("\(p.title) | arXiv:\(p.arxiv) | \(p.venue) \(p.year) | \(p.field) | eq=\(p.eqs) fig=\(p.figs) pp=\(p.pages) | r=\(sci(p.residual, 3)) | v\(p.version) ".utf16)
        var bytes = [Int](repeating: 0, count: 96)
        for k in 0..<96 { bytes[k] = Int(src[k % src.count]) & 0xff }
        let hot = Int(hashStr(p.id + String(p.version)) % 96)
        let ha = Int(hashStr(p.arxiv))
        for row in 0..<11 {
            let y = by(2) + Double(row) * 17 - 1
            txt(PL.hex(row * 8 + p.i * 0x100, 4), XC, y, 10, 400, grey(LV.F))
            var asc = ""
            for j in 0..<8 {
                let b = bytes[row * 8 + j]
                let x = XC + 42 + Double(j) * 21 + (j >= 4 ? 8 : 0)
                let isHot = abs(row * 8 + j - hot) < 3
                if isHot { rect(x - 2, y - 9, 18, 12, grey(0.55)) }
                txt(PL.hex(b, 2), x, y, 10, 400, isHot ? BLACK : (b > 0x60 ? grey(LV.N) : grey(LV.D)))
                asc.append(b > 32 && b < 127 ? Character(Unicode.Scalar(UInt8(b))) : ".")    // ' ' -> '.' as the JS replace
            }
            txt(asc, XC + 234, y, 10, 400, acc.map { tint($0, 0.8) } ?? grey(LV.M))
            // per-row byte histogram + a word column
            var sum = 0; for j in 0..<8 { sum += bytes[row * 8 + j] }
            let w = jsRound(Double(sum) / (8 * 127) * 70)
            rect(XC + 300, y - 6, w, 4, grey(row == 0 ? LV.N : LV.D))
            txt(HEX_WORDS[(ha + row * 5) % HEX_WORDS.count], XE, y, 9, 400, grey(LV.F), .right)
        }
        dotStrip(XC, by(13) - 2, XE - XC, 2, hashStr(p.title) ^ 0x55, grey(LV.D), 0.45)
    }

    private func bodyMatrix(_ p: Paper, _ R: Mulberry32, _ acc: Color?) {
        let sim = PL.sim!
        var order = sim.agents.map { $0.i }
        PL.shuffle(&order, R)
        order = Array(order.prefix(11))
        if p.agent >= 0 && !order.contains(p.agent) { order[3] = p.agent }
        for j in 0..<order.count {
            let a = sim.agents[order[j]]
            let y = by(2 + j) - 1
            let mine = a.i == p.agent
            let rc = DATA.ROLE_COLOR[a.role] ?? .white
            txt("worker", XC, y, 10, 400, mine ? grey(LV.B) : grey(LV.M))
            let bx = XC + 38
            if mine { rect(bx, y - 9, 22, 12, tint(rc, 0.85)); txt(a.id, bx + 11, y, 9, 700, BLACK, .center) }
            else { frame(bx, y - 9, 22, 12, tint(rc, 0.38)); txt(a.id, bx + 11, y, 9, 400, tint(rc, 0.7), .center) }
            txt(a.role, bx + 30, y, 10, 400, grey(LV.D))
            txt(mine ? "busy" : agentState(a.state) ?? "idle", bx + 80, y, 10, mine ? 700 : 400, mine ? grey(LV.B) : grey(LV.F))
            txt(pad3(Double(a.jobs)), bx + 150, y, 10, 400, grey(LV.F), .right)
        }
        // dot-matrix fingerprint of the arXiv id: braille-like 2x4 cells, a 1 px frame and a tiny caption
        // (a step dimmer than the text rows so it never out-shines them)
        let Rq = PL.mulberry32(hashStr("fp" + p.arxiv + String(p.version)))
        let x0 = 352.0, y0 = by(2) - 2, CWc = 8.0, CHc = 15.0, nx = 20, ny = 11
        txt("FP \(p.arxiv.slice(-5)) · \(PL.hex(Int(hashStr(p.title)), 4))", x0, y0 - 4, 7, 400, grey(LV.F))
        frame(x0 - 4, y0, Double(nx) * CWc + 6, Double(ny) * CHc + 5, grey(LV.G))
        for gy in 0..<ny {
            let gap = Rq() < 0.5 ? 2 + ffloor(Rq() * Double(nx - 4)) : -1          // one word gap in some rows
            for gx in 0..<nx {
                if gx == gap || (gap >= 0 && gx == gap + 1 && Rq() < 0.5) { continue }
                let hi = Rq() < 0.12
                ctx.fillStyle = grey(hi ? LV.M : LV.D * 0.86)
                let cx = x0 + Double(gx) * CWc, cy = y0 + 4 + Double(gy) * CHc
                for dy in 0..<4 { for dx in 0..<2 { if Rq() < 0.5 { ctx.fillRect(cx + Double(dx) * 3, cy + Double(dy) * 3, 2, 2) } } }
            }
        }
    }

    private func bodyBars(_ p: Paper, _ R: Mulberry32, _ acc: Color?) {
        let sim = PL.sim!
        let M = sim.methods[p.method]
        txt(M.id, XC, by(2) - 1, 11, 700, grey(LV.B))
        txt(M.name, XC + 30, by(2) - 1, 10, 400, grey(LV.N))
        txt("scene \(PL.pad(p.scene + 1)) / \(sim.scenes)", XE, by(2) - 1, 9, 400, grey(LV.D), .right)
        // the method's 14 reference-scene cells (live from PL.sim.methods)
        let y0 = by(3) - 8
        for s in 0..<14 {
            let x = XC + Double(s) * 35, k = M.kind[s]
            let mine = s == p.scene % 14
            if k == 2 { rect(x, y0, 30, 14, tint(PL.C.green, 0.25 + 0.45 * M.cells[s])) }
            else if k == 3 { rect(x, y0, 30, 14, tint(PL.C.pink, 0.3 + 0.5 * M.cells[s])) }
            else if k == 1 { var q = 0.0; while q < 30 { rect(x + q, y0, 2, 14, grey(0.32)); q += 4 } }
            else { frame(x, y0, 30, 14, grey(LV.G)) }
            if mine { frame(x - 2, y0 - 2, 34, 18, grey(LV.B)) }
            txt(PL.pad(s + 1), x + 15, y0 + 26, 8, 400, mine ? grey(LV.B) : grey(LV.F), .center)
        }
        // residual history (log scale), decaying toward this paper's residual
        let cx0 = XC + 34, cy0 = by(6) - 6, ch = 78.0, cwid = 340.0
        hline(cx0, cy0 + ch, cwid, grey(LV.F))
        vline(cx0 - 4, cy0, ch, grey(LV.G))
        for (lab, f) in [("1e-1", 0.0), ("1e-3", 0.5), ("1e-5", 1.0)] { txt(lab, cx0 - 8, cy0 + f * ch + 3, 8, 400, grey(LV.F), .right); hline(cx0, jsRound(cy0 + f * ch), cwid, grey(0.07), 2) }
        let target = log10(p.residual)
        let nB = 72
        for b in 0..<nB {
            let u = Double(b) / Double(nB - 1)
            let spike = R() < 0.06 ? 0.6 * R() : 0
            let v = -0.6 + (target + 0.6) * pow(u, 0.65) + 0.28 * (R() - 0.5) * (1 - u * 0.7) + spike
            ysScratch[b] = cy0 + clamp((-v - 1) / 4 + 0.0, -0.05, 1) * ch
        }
        let ys = ysScratch
        @inline(__always) func xs(_ b: Int) -> Double { cx0 + Double(b) / Double(nB - 1) * cwid }
        // filled area under the residual curve (no regular bar pitch -> no moire when minified)
        ctx.beginPath(); ctx.moveTo(xs(0), cy0 + ch)
        for b in 0..<nB { ctx.lineTo(xs(b), max(cy0, ys[b])) }
        ctx.lineTo(xs(nB - 1), cy0 + ch); ctx.closePath()
        ctx.fillStyle = grey(0.085); ctx.fill()
        // a few sparse sample ticks inside the area
        var b = 4
        while b < nB { vline(jsRound(xs(b)), jsRound(max(cy0, ys[b])), jsRound(cy0 + ch - max(cy0, ys[b])), grey(0.3)); b += 9 }
        ctx.beginPath()
        for b in 0..<nB { if b == 0 { ctx.moveTo(xs(b), max(cy0, ys[b])) } else { ctx.lineTo(xs(b), max(cy0, ys[b])) } }
        ctx.strokeStyle = grey(LV.B * 0.9); ctx.lineWidth = 1.3; ctx.stroke()
        rect(xs(nB - 1) - 2, max(cy0, ys[nB - 1]) - 2, 5, 5, grey(LV.B))
        let tol = cy0 + ((-log10(2.5e-3) - 1) / 4) * ch
        hline(cx0, jsRound(tol), cwid, p.result == "review" ? tint(PL.C.pink, 0.8) : tint(PL.C.green, 0.55), 3)
        txt("tol", cx0 + cwid + 4, tol + 3, 8, 400, grey(LV.D))
        // stats block
        let sx = 446.0
        let st: [(String, String)] = [("r", sci(p.residual, 2)), ("cfl", PL.toFixed(0.25 + R() * 0.5, 2)), ("dt", "1/\([120, 240, 480][ffloor(R() * 3)])"),
                                      ("n", String(256 * (1 + ffloor(R() * 3)))), ("ord", PL.toFixed(1.5 + R() * 1.1, 2))]
        for (j, kv) in st.enumerated() {
            txt(kv.0, sx, by(6 + j), 9, 400, grey(LV.D))
            txt(kv.1, XE, by(6 + j), 10, j == 0 ? 700 : 400, j == 0 ? grey(LV.B) : grey(LV.N), .right)
        }
    }

    private func bodyEq(_ p: Paper, _ R: Mulberry32, _ acc: Color?) {
        let E = DATA.EQUATIONS
        let eq = E[(p.i * 5 + p.version) % (E.count - 1)]
        spaced(eq.0, XC, by(2) - 1, 9, 400, grey(LV.D), 1.2)
        txt(eq.1, XC, by(3) + 6, 17, 700, acc.map { tint($0, 1.0) } ?? grey(LV.B))
        txt("(\(PL.pad(1 + p.i % 9)))", XE, by(3) + 4, 10, 400, grey(LV.F), .right)
        hline(XC, by(4) + 4, XE - XC, grey(LV.G), 2)
        let params: [(String, String)] = [("ν", sci(pow(10, -2 - R() * 3), 1)), ("Δx", "1/\([64, 128, 256, 512][ffloor(R() * 4)])"), ("C", PL.toFixed(0.3 + R() * 0.6, 2)),
                                          ("ρ", PL.toFixed(0.9 + R() * 0.2, 3)), ("steps", String(400 * (1 + ffloor(R() * 6)))), ("eqs", String(p.eqs)), ("pages", String(p.pages))]
        for (j, kv) in params.enumerated() {
            let y = by(6 + j) - 2
            txt(kv.0, XC, y, 10, 400, grey(LV.D))
            txt(kv.1, XC + 130, y, 10, 400, grey(j == 0 ? LV.B : LV.N), .right)
            hline(XC + 44, y + 2, 40, grey(0.08), 1)
        }
        // convergence plot (log-log), slope ≈ order
        let x0 = 250.0, y0 = by(6) - 12, w = 230.0, h = 100.0
        vline(x0, y0, h, grey(LV.F)); hline(x0, y0 + h, w, grey(LV.F))
        for k in 1..<5 { vline(x0 + Double(k) * w / 5, y0 + h - 3, 3, grey(LV.F)); hline(x0, y0 + Double(k) * h / 5, 3, grey(LV.F)) }
        let order = 1.6 + R() * 0.9
        var pts: [(Double, Double)] = []
        for k in 0..<5 { let xx = x0 + 18 + Double(k) * 48; let yy = y0 + 10 + Double(k) * (order * 9.5) + (R() - 0.5) * 6; pts.append((xx, min(y0 + h - 6, yy))) }
        ctx.strokeStyle = grey(LV.N); ctx.lineWidth = 1.2; ctx.beginPath()
        for (k, q) in pts.enumerated() { if k > 0 { ctx.lineTo(q.0, q.1) } else { ctx.moveTo(q.0, q.1) } }
        ctx.stroke()
        for q in pts { rect(q.0 - 2, q.1 - 2, 5, 5, grey(LV.B)) }
        ctx.strokeStyle = grey(LV.F); ctx.setLineDash([3, 3]); ctx.beginPath(); ctx.moveTo(x0 + 18, y0 + 4); ctx.lineTo(x0 + 210, y0 + 4 + 4 * 2 * 9.5 * 1.0); ctx.stroke(); ctx.setLineDash([])
        txt("p = \(PL.toFixed(order, 2))", x0 + w, y0 + 8, 10, 700, grey(LV.B), .right)
        txt("h", x0 + w, y0 + h + 12, 8, 400, grey(LV.F), .right)
        txt("err", x0 - 4, y0 + 6, 8, 400, grey(LV.F), .right)
    }

    private func bodyLog(_ p: Paper, _ R: Mulberry32, _ acc: Color?) {
        let L = logs[p.i]
        let n = min(L.count, 12)
        let start = L.count - n
        let now = PL.sim.t
        for j in 0..<n {
            let e = L[start + j]
            let y = by(2 + j) - 1
            let newest = j == n - 1
            let age = max(0, now - e.t)
            let jn = Double(j) / Double(n)
            txt(e.seq, XC, y, 10, 400, grey(LV.F))
            txt(PL.padR(e.verb, 6), XC + 26, y, 10, newest ? 700 : 400, newest ? grey(LV.B) : grey(LV.M))
            let col = e.tint.map { tint($0, newest ? 0.95 : 0.7) } ?? (newest ? grey(LV.B) : grey(LV.N * (0.65 + 0.35 * jn)))
            txt(e.text.slice(0, 40), XC + 72, y, 10, newest ? 700 : 400, col)
            // job duration strip (from the entry's own hash: stable per line)
            let dur = 0.15 + 0.85 * (Double(hashStr(e.seq + e.text) % 997) / 997)
            let bx = 392.0, bw = jsRound(8 + 78 * dur)
            rect(bx, y - 5, 86, 1, grey(0.08))
            rect(bx, y - 7, bw, 4, newest ? grey(LV.N) : e.tint.map { tint($0, 0.55) } ?? grey(0.22 + 0.16 * jn))
            txt(age < 99 ? "-\(PL.toFixed(age, 1))s" : "-\(iround(age))s", XE, y, 9, 400, grey(LV.F), .right)
        }
    }

    // ---------------------------------------------------------------- full card (drawn at canvas y offset oy)
    private func renderCard(_ i: Int, _ c: Ctx, oy: Double) {
        ctx = c
        let sim = PL.sim!
        let p = sim.papers[i]
        let kd = Kind(rawValue: Int(kind[i]))!
        let R = paperRng(p, p.version)
        let Rh = paperRng(p, 991)
        let hues: [Color?] = [nil, PL.C.pink, PL.C.green, PL.C.lav]
        let acc: Color? = p.result == "review" ? PL.C.pink : (p.result == "match" && p.hue == 2 ? PL.C.green : (p.hue >= 0 && p.hue < 4 ? hues[p.hue] : nil))
        ctx.save()
        ctx.setTransform(1, 0, 0, 1, 0, oy)
        ctx.beginPath(); ctx.rect(0, 0, CW, CH); ctx.clip(); ctx.beginPath()   // one cell (the web's scratch canvas bounds)
        ctx.textBaseline = .alphabetic
        rect(0, 0, CW, CH, BLACK)

        // separator (top edge = boundary with the next card) + edge notches
        hline(10, 0, CW - 20, grey(0.2))
        rect(0, 0, 14, 2, grey(0.5)); rect(CW - 14, 0, 14, 2, grey(0.42))
        // subtle header band
        rect(4, 4, XE - 4 + 2, 19, grey(0.026))

        // ---- header row
        let head = HEAD[kd.rawValue]
        let words = head.1[ffloor(Rh() * Double(head.1.count))]
        prefix(head.0, XC - 2, by(0), grey(LV.N))
        txt(p.id, XC + 14, by(0), 12, 700, grey(LV.B))
        txt("\(words.0) / \(words.1)", XC + 48, by(0), 11, 400, grey(LV.N))
        txt("\(p.field) · \(p.venue)", XC + 48 + charW(11) * Double(words.0.count + words.1.count + 4), by(0), 9, 400, grey(LV.F))
        txt(p.arxiv, XE, by(0), 10, 400, grey(LV.D), .right)
        // title line
        let title = p.title.uppercased()
        spaced(title.count > 58 ? title.slice(0, 57) + "…" : title, XC, by(1), 8, 400, grey(LV.D), 0.6)

        // ---- gutter: line numbers (dim), marks the code-listing feel of the reference
        let ln0 = 100 + (p.i * 37) % 800
        if kd == .code { for k in 2..<14 { txt(String(ln0 + k), 30, by(k), 8, 400, grey(LV.F), .right) } }
        else { var k = 2; while k < 14 { rect(6, by(k) - 4, 10, 1, grey(LV.G)); k += 3 } }
        vline(40, by(2) - 10, 12 * PITCH, grey(0.08))

        // ---- body
        switch kd {
        case .code: bodyCode(p, R, acc)
        case .table: bodyTable(p, R, acc)
        case .hex: bodyHex(p, R, acc)
        case .matrix: bodyMatrix(p, R, acc)
        case .bars: bodyBars(p, R, acc)
        case .eq: bodyEq(p, R, acc)
        case .log: bodyLog(p, R, acc)
        }

        // ---- footer row: agent at work, or the newest journal line for this paper
        let ag = p.agent >= 0 ? sim.agents[p.agent] : nil
        let fy = by(14) - 1
        hline(XC, by(13) + 5, XE - XC, grey(0.09))
        if let ag = ag {
            let rc = DATA.ROLE_COLOR[ag.role] ?? .white
            rect(XC, fy - 9, 26, 12, tint(rc, 0.9))
            txt(ag.id, XC + 13, fy, 9, 700, BLACK, .center)
            txt("\(ag.role) · \(ag.task)".slice(0, 52), XC + 34, fy, 10, 700, grey(LV.B))
            txt(ag.state == "working" ? "run" : "inbound", XE, fy, 9, 400, tint(rc, 0.8), .right)
        } else {
            if kd != .log, let e = logs[i].last { txt("›", XC, fy, 10, 700, grey(LV.D)); txt("\(e.seq) \(e.verb) \(e.text)".slice(0, 56), XC + 12, fy, 10, 400, grey(LV.D)) }
            else { txt("v\(p.version) · \(jobs[i]) jobs · touched \(PL.mmss(max(0, sim.t - p.touched)))", XC, fy, 9, 400, grey(LV.F)) }
        }

        // ---- value column (outer side): "128 k" style readouts
        vline(XV - 5, by(1) - 8, CH - by(1), grey(0.1), 3)
        // status chip
        let chip = STAGE_SHORT[max(0, min(5, p.stage))]
        let chipW = 50.0, chipX = CW - 6 - chipW, chipY = by(0) - 10
        if p.result == "match" { rect(chipX, chipY, chipW, 13, tint(PL.C.green, 0.62)); txt("MATCH", chipX + chipW / 2, by(0) - 0.5, 9, 700, BLACK, .center) }
        else if p.result == "review" { rect(chipX, chipY, chipW, 13, tint(PL.C.pink, 0.72)); txt("REVIEW", chipX + chipW / 2, by(0) - 0.5, 9, 700, BLACK, .center) }
        else if ag != nil { rect(chipX, chipY, chipW, 13, grey(0.62)); txt(chip, chipX + chipW / 2, by(0) - 0.5, 9, 700, BLACK, .center) }
        else { frame(chipX, chipY, chipW, 13, grey(LV.D)); txt(chip, chipX + chipW / 2, by(0) - 0.5, 9, 700, grey(LV.N), .center) }
        let working = ag != nil && ag!.state == "working"
        let prog = Double(iround(clamp(p.progress + (working ? ag!.progress * 0.2 : 0)) * 100))
        let vals: [(String, String)] = [
            ("TOKENS", "\(pad3(tok[i])) k"),
            ("PROGRESS", "\(pad3(prog)) %"),
            ("EQUATIONS", "\(pad3(Double(p.eqs))) eq"),
            ("RESIDUAL", sci(p.residual, 1)),
        ]
        for (k, lv) in vals.enumerated() {
            let y = by(2 + k * 3)
            spaced(lv.0, XV, y - 1, 7, 400, grey(LV.F), 0.5)
            let hi = k == 1 && ag != nil
            let col = k == 3 && p.result == "review" ? tint(PL.C.pink, 0.95) : k == 3 && p.result == "match" ? tint(PL.C.green, 0.9) : hi ? grey(LV.B) : grey(0.86)
            txt(lv.1, CW - 8, y + 16, 14, 700, col, .right)
            // micro bar under each value
            let f = k == 0 ? clamp(tok[i] / 400) : k == 1 ? prog / 100 : k == 2 ? Double(p.eqs) / 64 : clamp((-log10(p.residual) - 1) / 4)
            rect(XV, y + 21, 76, 1, grey(0.12))
            rect(XV, y + 21, max(1, jsRound(76 * f)), 1, grey(LV.D))
        }
        ctx.restore()
    }

    private func renderLabels(_ c: Canvas) {
        let x = c.ctx
        x.clearRect(0, 0, 480, 320)
        x.fillStyle = BLACK; x.fillRect(0, 0, 480, 320)
        x.fillStyle = .white; x.textAlign = .center; x.textBaseline = .alphabetic
        for k in 0..<100 {
            let cx = Double(k % 10) * 48 + 24, cy = Double(k / 10) * 32
            if k < 64 { x.font = PL.font(23, 700); x.fillText(PL.pad(k + 1), cx, cy + 24) }
            else { x.font = PL.font(21, 700); x.fillText(PL.pad((k - 64) * 10, 3), cx, cy + 23) }
        }
    }

    // ================================================================ update
    func update(_ dt: Double, _ t: Double, _ s: Stage) {
        let sim = PL.sim!
        let rdt = s.lastRdt > 0 ? s.lastRdt : 1.0 / 60
        // boot: labels + 16 cards per frame (blitted in encode)
        if !ready {
            if let lc = labelCanvas, !labelReq { renderLabels(lc); labelReq = true }
            if bootCount == 0 && bootNext < SEG, let bc = boot {
                bc.ctx.clearRect(0, 0, bc.w, bc.h)
                let n = min(BOOT_N, SEG - bootNext)
                for k in 0..<n { renderCard(bootNext + k, bc.ctx, oy: Double(k) * CH); lastRender[bootNext + k] = PL.time.real }
                bootStart = bootNext; bootCount = n; bootNext += n
            }
        }
        // live tokens per paper (from the agents actually working on it)
        for a in sim.agents where a.state == "working" && a.paper >= 0 { tok[a.paper] += a.rate * dt / 1000 }
        // hover / selection: the overlay writes stage.hover / selected; bus events are the fallback (no overlay)
        let hv = s.hover >= 0 || StageBridge.overlayRunning ? s.hover : busHover
        let sl = s.selected >= 0 || StageBridge.overlayRunning ? s.selected : busSel
        let clk = sim.t
        for i in 0..<SEG {
            let p = sim.papers[i]
            let ag = p.agent >= 0 ? sim.agents[p.agent] : nil
            let working = ag != nil && ag!.state == "working"
            act[i] = PL.damp(act[i], working ? 1 : 0, working ? 4 : 1.6, rdt)
            hov[i] = PL.damp(hov[i], i == hv ? 1 : 0, 10, rdt)
            sel[i] = PL.damp(sel[i], i == sl ? 1 : 0, 8, rdt)
            flash[i] *= exp(-rdt * 2.2)
            let res = p.result == "match" ? 1 : p.result == "review" ? 2 : 0
            let role = ag != nil ? roleIdx(ag!.role) : 0
            cardData[i] = SIMD4(Float(sim.heat[i]), Float(act[i]), Float(clk - t0[i]), Float(flash[i]))
            cardData[64 + i] = SIMD4(Float(hov[i]), Float(sel[i]), Float(clamp(p.progress + (working ? ag!.progress * 0.2 : 0))), Float(res + 4 * role))
        }
        for k in 0..<12 {
            let a: Agent? = k < sim.agents.count ? sim.agents[k] : nil
            if let a = a, a.paper >= 0 && (a.state == "working" || a.state == "dispatch") {
                let travel = a.state == "dispatch" ? clamp((sim.t - (a.t0 != 0 ? a.t0 : sim.t)) / (a.travel != 0 ? a.travel : 1)) : a.progress
                cardData[128 + k] = SIMD4(Float(a.paper), Float(clamp(travel)), Float(roleIdx(a.role)), a.state == "working" ? 1 : 0.5)
            } else { cardData[128 + k] = SIMD4(-1, 0, 0, 0) }
        }
        if !ready { return }
        // slow live refresh of working cards (token counters, current line), no type-in
        refreshAcc += rdt
        if refreshAcc > 0.7 {
            refreshAcc = 0
            for n in 0..<SEG {
                let i = (refreshCursor + n) % SEG
                if sim.papers[i].agent >= 0 && PL.time.real - lastRender[i] > 2.5 { markDirty(i, false); refreshCursor = (i + 1) % SEG; break }
            }
        }
        // VALIDATE refresh beam (streaks): each card re-types as the beam passes it
        let scan = StageBridge.streaksScan
        for i in 0..<SEG where scan.t[i] > scanSeen[i] && scan.t[i] > -1e3 { scanSeen[i] = scan.t[i]; flash[i] = max(flash[i], 0.45); markDirty(i, true) }
        // card refresh, split over two frames so no frame pays for both halves: raster one dirty card into
        // the scratch canvas, then upload it (blit + that slice's mips) on the next frame
        if let pd = pend {
            pend = nil
            uploadReq = pd.i
            lastRender[pd.i] = PL.time.real
            if pd.major { t0[pd.i] = clk }
        } else if !dirtyOrder.isEmpty {
            let i = dirtyOrder.removeFirst()
            let major = dirtyMajor[i]
            dirtyIn[i] = false; dirtyMajor[i] = false
            scratch.ctx.clearRect(0, 0, CW, CH)
            renderCard(i, scratch.ctx, oy: 0)
            pend = (i, major)
        }
    }

    // ================================================================ GPU uploads
    func encode(_ s: Stage, _ cb: MTLCommandBuffer) {
        if labelReq, let lc = labelCanvas, let src = lc.gpuTexture {
            Gfx.shared.blitCanvas(cb, from: src, to: labels)
            labelCanvas = nil
        }
        if bootCount > 0, let bc = boot, let src = bc.gpuTexture, let b = cb.makeBlitCommandEncoder() {
            for k in 0..<bootCount {
                b.copy(from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: k * Int(CH), z: 0), sourceSize: MTLSize(width: Int(CW), height: Int(CH), depth: 1),
                       to: atlas, destinationSlice: bootStart + k, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            }
            for k in 0..<bootCount { b.generateMipmaps(for: sliceViews[bootStart + k]) }
            b.endEncoding()
            bootCount = 0
            if bootNext >= SEG { boot = nil; ready = true }
        }
        if uploadReq >= 0, let src = scratch.gpuTexture {
            Gfx.shared.blitCanvas(cb, from: src, to: atlas, slice: uploadReq)
            uploadReq = -1
        }
        if ready, let path = dumpPath, !dumpDone, PL.time.real > (LaunchArgs.double("ringDumpAfter") ?? 0) { dumpDone = true; dumpCards(cb, path) }
    }

    /// debug: write card slices (level 0) as PNGs: <path>_<i>.png
    private func dumpCards(_ cb: MTLCommandBuffer, _ path: String) {
        let list = (LaunchArgs.str("ringDumpCards") ?? "0").split(separator: ",").compactMap { Int($0) }.filter { $0 >= 0 && $0 < SEG }
        let w = Int(CW), h = Int(CH), bpr = w * 4
        guard let buf = Gfx.shared.device.makeBuffer(length: bpr * h * list.count, options: .storageModeShared), let b = cb.makeBlitCommandEncoder() else { return }
        for (n, i) in list.enumerated() {
            b.copy(from: atlas, sourceSlice: i, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                   to: buf, destinationOffset: n * bpr * h, destinationBytesPerRow: bpr, destinationBytesPerImage: bpr * h)
        }
        b.endEncoding()
        cb.addCompletedHandler { _ in
            for (n, i) in list.enumerated() {
                let data = Data(bytes: buf.contents() + n * bpr * h, count: bpr * h)
                let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
                guard let prov = CGDataProvider(data: data as CFData),
                      let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                      let png = UIImage(cgImage: img).pngData() else { continue }
                try? png.write(to: URL(fileURLWithPath: "\(path)_\(i).png"))
            }
            NSLog("[PL] ring cards dumped %@", path)
        }
    }

    // ================================================================ draw
    func draw(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        if !ready { return }
        let clk = PL.sim.t
        let sweep = (clk * 0.165 + 1.1).truncatingRemainder(dividingBy: TAU)
        var u = RingU(a: SIMD4(Float(clk), tuneGain, tuneLift, Float(sweep)), b: SIMD4(Float(WALL_H), Float(HB), Float(RB), 0))
        s.bindCommon(enc)
        enc.setVertexBytes(&u, length: MemoryLayout<RingU>.stride, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<RingU>.stride, index: 2)
        cardData.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }
        enc.setFragmentTexture(atlas, index: 0)
        enc.setFragmentTexture(labels, index: 1)
        // 1) slab walls (opaque, below z = 0, visible where the camera tilts)
        enc.setRenderPipelineState(s.pipeline(vs: "ring_wall_vs", fs: "ring_wall_fs", blend: .none))
        enc.setVertexBuffer(wallBuf, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: wallCount)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: wallCount, vertexCount: wallCount)
        // 2) the band (opaque, occludes the network behind it)
        enc.setRenderPipelineState(s.pipeline(vs: "ring_band_vs", fs: "ring_band_fs", blend: .none))
        enc.setVertexBuffer(bandBuf, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: bandCount)
        // 3) rails, rulers, labels, arcs, pips (additive light)
        enc.setRenderPipelineState(s.pipeline(vs: "ring_band_vs", fs: "ring_rail_fs", blend: .add))
        enc.setVertexBuffer(railBuf, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: bandCount)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: bandCount, vertexCount: bandCount)
    }
}
