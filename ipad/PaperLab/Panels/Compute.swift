// =====================================================================
// ARGUS (iPad) — COMPUTE panels (right rail)   (port of js/panels/compute.js)
//   gpu        GPU / TENSOR CORES        132-SM heatmap (66 TPC pairs, hottest
//              SM marked), util / tensor readouts + 45 s trace, VRAM meter,
//              temp (amber > 78 °C, throttle) / power / SM clock / fan rows.
//              Expanded: big SM grid with values, VRAM breakdown, live
//              kernel table (incl. kernels of the methods agents are building),
//              GPU processes (from the process table) and 45 s history charts.
//   tokens     MODEL / TOKEN STREAM      tokens/s + trace, context-window meter
//              (cached prefix in lavender, compaction flashes), cache-hit,
//              TTFT, and a live transcript that types itself in: newest word
//              bright + lavender birth tint, older words step down to faint,
//              subword token boundaries under the newest words, tool calls.
//              Headers follow real 'dispatch' events, tool results follow
//              real 'outcome' events (green match / pink further review).
//   attention  ATTENTION / HEAD ACTIVITY 12 x 12 layer x head heatmap (eases
//              sim.attn.v toward attn.tgt each frame), focused head bracketed
//              + leader into a 16 x 16 causal token->token pattern for that
//              head (diagonal band + sink / stripe columns, evolving).
//              Hover a head to preview it, click to pin.
//   training   TRAINING / LOSS CURVE     whole-run loss (raw envelope + EMA)
//              and eval val-loss on a log axis, lr schedule dashed on a
//              secondary scale, epoch ticks, loss-spike marks, best-val
//              marker, grad-norm trace with clip line, hover crosshair.
// Reads PL.sim.{gpu,model,attn,train,series,agents,papers,procs};
// bus: 'dispatch', 'outcome', 'select'.  Writes sim.attn.v (interpolation).
// Derived locally (deterministic): tensor history, TTFT variation, request
// counter, transcript sentences (from paper / method / equation data), head
// types + token patterns, pre-window training history (same loss/lr law as
// sim.js, with warm-up), kernel table, VRAM breakdown, GPU process memory.
// DOM text of the web build (meta / footer spans) is set as coloured runs on
// the panel chrome (.cx-k dim, .cx-v fg2, .cx-sep faint, .cx-a amber).
// =====================================================================
import Foundation
import QuartzCore

// ================================================================ shared: text runs (meta / footer)
private func K(_ s: String) -> TextRun { TextRun(s, PL.C.dim) }
private func V(_ s: String, _ c: Color? = nil) -> TextRun { TextRun(s, c ?? PL.C.fg2) }
private func P(_ s: String) -> TextRun { TextRun(s, PL.C.dim) }          // plain text inherits .pm / .pf (dim)
private var SEP: TextRun { TextRun(" · ", PL.C.faint) }
private func runLen(_ r: [TextRun]) -> Int { var n = 0; for x in r { n += x.text.utf16.count }; return n }
/// longest meta variant that fits beside the un-truncated title
private func fitMeta(_ api: PanelAPI, _ variants: [[TextRun]]) {
    let hw = api.bodyW, twv = api.titleW
    let fs: Double = api.expanded ? 10 : 8
    let avail = min(hw - twv - 10, hw * 0.55 - 2)
    let adv = fs * 0.6 + fs * 0.04
    var pick: [TextRun]? = nil
    for v in variants where Double(runLen(v)) * adv <= avail { pick = v; break }
    api.metaRuns = pick
}
/// footer: longest variant that fits the panel width
private func fitFoot(_ api: PanelAPI, _ variants: [[TextRun]]) {
    let w = api.bodyW
    let fs: Double = api.expanded ? 10 : 8
    let adv = fs * 0.6 + fs * 0.03
    var pick = variants[variants.count - 1]
    for v in variants where Double(runLen(v)) * adv <= w { pick = v; break }
    api.footRuns = pick
}
/** thousands grouping of Math.round(n) */
private func grp(_ n: Double) -> String {
    let v = Int(jsRound(n))
    let s = String(abs(v))
    var out = ""
    let c = s.count
    for (i, ch) in s.enumerated() { if i > 0 && (c - i) % 3 == 0 { out.append(",") }; out.append(ch) }
    return v < 0 ? "-" + out : out
}
private func pad3(_ n: Int) -> String { PL.pad(n, 3) }
private func hl(_ l: Int, _ h: Int) -> String { "L\(PL.pad(l + 1))·H\(PL.pad(h + 1))" }   // same format as the stage overlay
/// JS Number#toString for the values used here (integers without ".0")
private func jsNum(_ v: Double) -> String {
    if v == v.rounded() && abs(v) < 1e15 { return String(Int(v)) }
    return "\(v)"
}
/// JS Number#toExponential(d)
private func toExp(_ v: Double, _ d: Int) -> String {
    if !v.isFinite { return "—" }
    let s = String(format: "%.\(d)e", v)
    guard let ei = s.firstIndex(of: "e") else { return s }
    let mant = s[s.startIndex..<ei]
    var ex = s[s.index(after: ei)...]
    var sign = "+"
    if ex.hasPrefix("-") { sign = "-"; ex = ex.dropFirst() } else if ex.hasPrefix("+") { ex = ex.dropFirst() }
    let ev = Int(ex) ?? 0
    return "\(mant)e\(sign)\(ev)"
}
/// '+(v).toFixed(d)' (trailing zeros dropped)
private func plusFixed(_ v: Double, _ d: Int) -> String { jsNum(Double(PL.toFixed(v, d)) ?? v) }

// ================================================================ shared: crosshair, busy vocabulary
/* shared time crosshair (bus 'xhair' {age: s before now | nil, source}) */
private enum XH {
    static var age: Double? = nil
    static var src = ""
    static var t = -9.0
    static var mine = ""
    static var installed = false
    static func install() {
        if installed { return }
        installed = true
        PL.bus.on(.xhair) { e in
            if let a = e.age, a.isFinite { XH.age = a } else { XH.age = nil }
            XH.src = e.source; XH.t = PL.time.real
            if XH.src != XH.mine { XH.mine = "" }
        }
    }
}
private func xhAge(_ src: String) -> Double? { (XH.age != nil && XH.src != src) ? XH.age : nil }
private func xhEmit(_ src: String, _ age: Double?) {
    // clears only what this panel set (a nil from a panel that isn't hovered must not wipe another's)
    guard let a = age else {
        if XH.mine == src { XH.mine = ""; PL.emitXhair(nil, src) }
        return
    }
    XH.mine = src
    PL.emitXhair(a, src)   // core throttles to 30 / s
}
private let cXh = Color(r255: 236, g255: 236, b255: 236, a: 0.3)
/** dim 1px crosshair at the age another panel is hovering; spx = px per second, xr = x of "now" */
private func xhDraw(_ src: String, _ ctx: Ctx, _ xr: Double, _ spx: Double, _ y0: Double, _ y1: Double, _ xmin: Double) {
    guard let a = xhAge(src) else { return }
    let x = jsRound(xr - a * spx)
    if x < xmin { return }
    ctx.fillStyle = cXh; ctx.fillRect(x, y0, 1, y1 - y0)
}
private func uptime() -> Double { PL.uptime() }
/** in-flight vocabulary shared by every panel: BUSY = dispatching + working agents */
private func busyCount() -> Int { PL.sim.stats.busy }
private func inFlight() -> Int { PL.sim.stats.dispatching }

// ================================================================ shared: canvas atoms
/* TEXT FLOOR: no canvas text in these panels renders below 7 CSS px (layouts drop or abbreviate
   labels instead); T / L / tw clamp the size so measurements and drawing always agree. */
private let FLOOR = 7.0
private func T(_ ctx: Ctx, _ s: String, _ x: Double, _ y: Double, _ size: Double, _ weight: Int, _ color: Color, _ align: TextAlign = .left) {
    ctx.font = PL.font(max(size, FLOOR), weight)
    ctx.fillStyle = color
    ctx.textAlign = align
    ctx.fillText(s, x, y)
}
/** uppercase instrument label with tracking */
private func L(_ ctx: Ctx, _ s: String, _ x: Double, _ y: Double, _ size: Double, _ color: Color? = nil, _ align: TextAlign = .left) {
    let sz = max(size, FLOOR)
    ctx.font = PL.font(sz, 500)
    ctx.fillStyle = color ?? PL.C.dim
    ctx.textAlign = align
    ctx.letterSpacing = (sz * 0.09 * 100).rounded() / 100
    ctx.fillText(s, align == .right ? x + sz * 0.09 : x, y)
    ctx.letterSpacing = 0
}
/* text widths (monospace atlas advances: no allocation, no cache needed) */
@inline(__always) private func tw(_ ctx: Ctx, _ s: String, _ size: Double, _ weight: Int = 400) -> Double {
    let f = PL.font(max(FLOOR, size), weight)
    ctx.font = f
    return ctx.textWidth(s, f)
}
/* memoised number formatting: slot i keeps its last input and string, so a readout that did not
   change between frames costs no allocation */
private var MV = [Double](repeating: .nan, count: 96)
private var MS = [String](repeating: "", count: 96)
private func mfix(_ i: Int, _ v: Double, _ d: Int) -> String { if MV[i] != v { MV[i] = v; MS[i] = PL.toFixed(v, d) }; return MS[i] }
private func mfn(_ i: Int, _ v: Double, _ fn: (Double) -> String) -> String { if MV[i] != v { MV[i] = v; MS[i] = fn(v) }; return MS[i] }
/* device-pixel snap shared by the four panels (DPRc is set at the start of each draw) */
private var DPRc = 2.0
@inline(__always) private func SN(_ v: Double) -> Double { jsRound(v * DPRc) / DPRc }
private let cF4 = Color(hex: "#f4f4f4")
/** big readout + small unit; returns the total width */
@discardableResult private func big(_ ctx: Ctx, _ s: String, _ unit: String, _ x: Double, _ y: Double, _ size: Double, _ color: Color? = nil, _ align: TextAlign = .left) -> Double {
    let us = max(FLOOR, jsRound(size * 0.4))
    let w = tw(ctx, s, size, 700), uw = !unit.isEmpty ? tw(ctx, unit, us, 500) + 2 : 0
    let x0 = align == .right ? x - w - uw : x
    T(ctx, s, x0, y, size, 700, color ?? cF4)
    if !unit.isEmpty { T(ctx, unit, x0 + w + 2, y, us, 500, PL.C.dim) }
    return w + uw
}
private func dotted(_ ctx: Ctx, _ x0: Double, _ x1: Double, _ y: Double, _ color: Color, _ on: Double = 1, _ off: Double = 2) {
    ctx.fillStyle = color
    var x = x0
    while x < x1 { ctx.fillRect(x, y, min(on, x1 - x), 1); x += on + off }
}
private func dottedV(_ ctx: Ctx, _ x: Double, _ y0: Double, _ y1: Double, _ color: Color, _ on: Double = 1, _ off: Double = 2) {
    ctx.fillStyle = color
    var y = y0
    while y < y1 { ctx.fillRect(x, y, 1, min(on, y1 - y)); y += on + off }
}
private func brackets(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ len: Double, _ color: Color, _ t: Double = 1) {
    ctx.fillStyle = color
    ctx.fillRect(x, y, len, t); ctx.fillRect(x, y, t, len)
    ctx.fillRect(x + w - len, y, len, t); ctx.fillRect(x + w - t, y, t, len)
    ctx.fillRect(x, y + h - t, len, t); ctx.fillRect(x, y + h - len, t, len)
    ctx.fillRect(x + w - len, y + h - t, len, t); ctx.fillRect(x + w - t, y + h - len, t, len)
}
/** polyline points; pooled per length (two per length, so the previous polyline of the same length stays
 *  valid while the next one is built) */
private final class Pts { var p: [Double]; let n: Int; init(_ n: Int) { self.n = n; p = [Double](repeating: 0, count: n * 2) } }
private final class PtsPool { var i = 0; let a: Pts, b: Pts; init(_ n: Int) { a = Pts(n); b = Pts(n) } }
private var PTS: [Int: PtsPool] = [:]
/** polyline of n samples of a ring series (ser.get(k0 + k), k = 0 oldest) anchored right; slots = samples per
 *  full width; frac = sub-sample scroll */
private func sPts(_ n: Int, _ ser: Series, _ k0: Int, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ lo: Double, _ hi: Double, _ slots: Int, _ frac: Double) -> Pts? {
    if n < 2 { return nil }
    let step = w / Double(max(1, slots - 1)), span = (hi - lo) != 0 ? hi - lo : 1
    var pool = PTS[n]
    if pool == nil { pool = PtsPool(n); PTS[n] = pool }
    let pl = pool!
    pl.i ^= 1
    let pts = pl.i != 0 ? pl.a : pl.b
    let N = ser.n, base = ser.i + k0
    ser.a.withUnsafeBufferPointer { A in
        pts.p.withUnsafeMutableBufferPointer { o in
            for k in 0..<n {
                var u = (A[(base + k) % N] - lo) / span
                u = u < 0 ? 0 : u > 1 ? 1 : u
                o[k * 2] = x + w - (Double(n - 1 - k) + frac) * step
                o[k * 2 + 1] = y + h - u * h
            }
        }
    }
    return pts
}
private func sStroke(_ ctx: Ctx, _ pts: Pts?, _ color: Color, _ lw: Double = 1, _ fill: Color? = nil, _ baseY: Double = 0) {
    guard let pts = pts else { return }
    let n = pts.n, p = pts.p
    if let f = fill {
        ctx.beginPath(); ctx.moveTo(p[0], baseY)
        for k in 0..<n { ctx.lineTo(p[k * 2], p[k * 2 + 1]) }
        ctx.lineTo(p[(n - 1) * 2], baseY); ctx.closePath()
        ctx.fillStyle = f; ctx.fill()
    }
    ctx.beginPath()
    for k in 0..<n { if k > 0 { ctx.lineTo(p[k * 2], p[k * 2 + 1]) } else { ctx.moveTo(p[0], p[1]) } }
    ctx.strokeStyle = color; ctx.lineWidth = lw; ctx.lineJoin = .round; ctx.stroke()
}
private func endDot(_ ctx: Ctx, _ pts: Pts?, _ color: Color, _ s: Double = 2) {
    guard let pts = pts else { return }
    let n = pts.n
    ctx.fillStyle = color
    ctx.fillRect(pts.p[(n - 1) * 2] - s / 2, pts.p[(n - 1) * 2 + 1] - s / 2, s, s)
}
private let cSegOff = Color(hex: "#1d1d1d"), cSegOn = Color(hex: "#d4d4d4")
/** segmented meter. col(i, n) -> colour for lit segment i */
private func segBar(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ f: Double, seg: Double = 2, gap: Double = 1, off: Color? = nil, col: ((Int, Int) -> Color)? = nil) {
    let n = max(1, Int(((w + gap) / (seg + gap)).rounded(.down)))
    let pitch = (w + gap) / Double(n)
    for i in 0..<n {
        let x0 = SN(x + Double(i) * pitch), x1 = SN(x + Double(i + 1) * pitch - gap)
        let lit = clamp(f * Double(n) - Double(i))
        if lit <= 0.001 { ctx.globalAlpha = 1; ctx.fillStyle = off ?? cSegOff }
        else { ctx.globalAlpha = 0.3 + 0.7 * lit; ctx.fillStyle = col?(i, n) ?? cSegOn }
        ctx.fillRect(x0, y, max(0.5, x1 - x0), h)
    }
    ctx.globalAlpha = 1
}
/** grey ramp for heatmaps (index 0..63) */
private let GREY: [Color] = (0..<64).map { i in let g = jsRound(26 + 222 * pow(Double(i) / 63, 1.1)); return Color(r255: g, g255: g, b255: g) }
@inline(__always) private func gcol(_ v: Double) -> Color { GREY[Int(clamp(v) * 63 + 0.5)] }
@inline(__always) private func greyMix(_ g: Double, _ c: Color, _ t: Double) -> Color {
    Color(r255: jsRound(lerp(g, Double(c.r), t) * 255), g255: jsRound(lerp(g, Double(c.g), t) * 255), b255: jsRound(lerp(g, Double(c.b), t) * 255))
}
/** text cut with an ellipsis (`while (s.length > minLen && measure(s + '…') > maxW) s = s.slice(0, -1); s += '…'`) */
private func ellip(_ ctx: Ctx, _ s: String, _ font: FontSpec, _ maxW: Double, _ minLen: Int) -> String {
    if ctx.textWidth(s, font) <= maxW { return s }
    let ew = ctx.textWidth("…", font)
    var chars = Array(s)
    var w = ctx.textWidth(s, font)
    while chars.count > minLen && w + ew > maxW { w -= ctx.textWidth(String(chars.removeLast()), font) }
    return String(chars) + "…"
}
private struct R4 { var x: Double, y: Double, w: Double, h: Double }
private let c24 = Color(hex: "#242424"), c33 = Color(hex: "#333333"), c26 = Color(hex: "#262626")
private struct CF {
    var title: String? = nil, right: String? = nil, rightC: Color? = nil
    var lo = 0.0, hi = 1.0
    var ticks: [Double] = [], tickS: [String]? = nil
    var xl: [(Double, String)] = []
    var gut: Double? = nil
    var fs = 9.0
}
/** framed chart for expanded views: title, dotted grid with left labels, x labels. Returns the plot rect. */
private func chartFrame(_ ctx: Ctx, _ r: R4, _ o: CF) -> R4 {
    let C = PL.C, fs = o.fs
    if let t = o.title { L(ctx, t, r.x, r.y + fs, fs, C.dim) }
    if let rt = o.right, !rt.isEmpty { T(ctx, rt, r.x + r.w, r.y + fs, fs, 400, o.rightC ?? C.fg2, .right) }
    let top = r.y + (o.title != nil ? fs + 9 : 2), bot = r.y + r.h - (!o.xl.isEmpty ? fs + 7 : 0)
    let gx = r.x + (o.gut ?? 34)
    let Pr = R4(x: gx, y: top, w: r.x + r.w - gx, h: bot - top)
    for (i, v) in o.ticks.enumerated() {
        let y = SN(Pr.y + Pr.h - ((v - o.lo) / (o.hi - o.lo)) * Pr.h)
        if y < Pr.y - 0.5 || y > Pr.y + Pr.h + 0.5 { continue }
        dotted(ctx, Pr.x, Pr.x + Pr.w, y, c24, 1, 3)
        T(ctx, o.tickS?[i] ?? jsNum(v), Pr.x - 6, y + 3, fs - 0.5, 400, C.faint, .right)
    }
    ctx.fillStyle = c33; ctx.fillRect(Pr.x, SN(Pr.y + Pr.h), Pr.w, 1)
    ctx.fillStyle = c26; ctx.fillRect(SN(Pr.x), Pr.y, 1, Pr.h)
    for (f, s) in o.xl {
        let x = Pr.x + f * Pr.w
        ctx.fillStyle = c33; ctx.fillRect(SN(x), SN(Pr.y + Pr.h) + 1, 1, 3)
        T(ctx, s, clamp(x, Pr.x + 14, Pr.x + Pr.w - 14), Pr.y + Pr.h + fs + 5, fs - 0.5, 400, C.faint, .center)
    }
    return Pr
}
/** full-length local mirror of a sim series; history older than the sim's buffer is backfilled deterministically */
private func mirror(_ src: Series, _ seed: Int, _ lo: Double, _ hi: Double, _ amp: Double) -> Series {
    let n = src.n, cnt = min(src.count, n), out = Series(n, 0)
    let first = cnt > 0 ? src.get(n - cnt) : (lo + hi) / 2
    for k in 0..<(n - cnt) {
        let back = Double(n - cnt - k)
        let e = 1 - exp(-back / 14)
        // slow, damped-looking wander (the sim's own signals are exponentially smoothed)
        let kk = Double(k)
        out.push(clamp(first + amp * e * (0.8 * noise1(kk * 0.045, seed) + 0.3 * noise1(kk * 0.13, seed + 1) + 0.06 * noise1(kk * 0.6, seed + 2)), lo, hi))
    }
    for k in 0..<cnt { out.push(src.get(n - cnt + k)) }
    return out
}
private let NUM100: [String] = (0...100).map { String($0) }
private let PCT100: [String] = (0...100).map { "\($0)%" }
@inline(__always) private func pct100(_ v: Double) -> String { PCT100[max(0, min(100, Int(jsRound(v * 100))))] }
@inline(__always) private func nowS() -> Double { CACurrentMediaTime() }
private let cPanelHov = Color(r255: 240, g255: 240, b255: 240, a: 0.9)
private let cTipBg = Color(r255: 14, g255: 14, b255: 14, a: 0.92)
private let cXhOwn = Color(r255: 244, g255: 244, b255: 244, a: 0.5)
private let c1b = Color(hex: "#1b1b1b"), c3a = Color(hex: "#3a3a3a"), c18 = Color(hex: "#181818"), c1c = Color(hex: "#1c1c1c")
private let cCf = Color(hex: "#cfcfcf"), cD8 = Color(hex: "#d8d8d8"), cE0 = Color(hex: "#e0e0e0"), c8c = Color(hex: "#8c8c8c"), c4e = Color(hex: "#4e4e4e")
private let cF0 = Color(hex: "#f0f0f0"), cBd = Color(hex: "#bdbdbd"), c9a = Color(hex: "#9a9a9a"), cE8 = Color(hex: "#e8e8e8")

// ================================================================ GPU
private let GPU_PROC: [String: Double] = ["python3": 6, "ipykernel": 3, "ollama": 4, "tensorboard": 0.4, "jupyter-lab": 0.3, "pytest-worker": 1.2, "Chrome Helper (GPU)": 0.5, "WindowServer": 0.35, "ffmpeg": 0.6, "nvcc": 0.2]
private let KERNELS: [(String, Double, String, Double)] = [
    ("sm90_xmma_gemm_bf16bf16_bf16f32_f32_tn_n_tilesize128x256x64_warpgroupsize2x1x1", 0.25, "132×2×1", 96),
    ("flash_fwd_kernel<Flash_fwd_kernel_traits<128,128,64,4,bf16>>", 0.17, "8×32×16", 47),
    ("flash_bwd_dq_dk_dv_loop_seqk_parallel_kernel<128,bf16>", 0.12, "8×32×16", 88),
    ("cutlass::Kernel<cutlass_90_tensorop_bf16_s16816gemm_256x128_32x3_tn>", 0.09, "66×4×1", 72),
    ("ncclDevKernel_AllReduce_Sum_bf16_RING_LL", 0.07, "24×1×1", 214),
    ("triton_red_fused_native_layer_norm_0", 0.05, "4096×1×1", 18),
    ("vectorized_elementwise_kernel<4,GeluCUDAKernelImpl>", 0.04, "2048×1×1", 12),
    ("multi_tensor_apply_kernel<AdamFunctor<bf16>>", 0.03, "320×1×1", 34),
    ("at::native::reduce_kernel<512,1,ReduceOp<float>>", 0.025, "1024×1×1", 9),
]
private let MKERN = ["advect", "project", "jacobi", "p2g", "g2p", "step"]
private struct HF { var p: Double, gap: Double, tg: Double, w: Double, h: Double }
/** pitch for the 12 x 11 SM grid (columns paired into TPCs) inside maxW x maxH */
private func heatFit(_ maxW: Double, _ maxH: Double) -> HF {
    var gap = 1.0, tg = 1.0
    var p = min((maxH + gap) / 11, (maxW + gap - 5 * tg) / 12)
    if p >= 18 { gap = 2; tg = 4; p = min((maxH + gap) / 11, (maxW + gap - 5 * tg) / 12) }
    else if p < 5 { tg = 0; p = min((maxH + gap) / 11, (maxW + gap) / 12) }
    return HF(p: p, gap: gap, tg: tg, w: 12 * p - gap + 5 * tg, h: 11 * p - gap)
}
private enum Viz { case temp, power, clock, fan }
private struct GRow { var k: String; var v: String; var c: Color; var viz: Viz }
private struct Kern { var name: String; var grid: String; var share: Double; var us: Double; var occ: Double; var m: Bool; var col: Color }
private let fmtTempC: (Double) -> String = { PL.toFixed($0, 1) + "°C" }
private let VRAM_COL: (Int, Int) -> Color = { i, n in Double(i) / Double(n) > 0.9 ? PL.C.amber : Color(hex: "#d6d6d6") }
private let cD2 = Color(hex: "#d2d2d2"), cA8 = Color(hex: "#a8a8a8"), cD6 = Color(hex: "#d6d6d6")
private let PWR_COL: (Int, Int) -> Color = { i, n in Double(i) / Double(n) > 0.86 ? PL.C.amber : cD2 }
private let FAN_COL: (Int, Int) -> Color = { _, _ in cA8 }
private let UTIL_TICKS = [0, 0.25, 0.5, 0.75, 1.0], UTIL_TS = ["0%", "25%", "50%", "75%", "100%"]
private let TEMP_TICKS = [30.0, 45, 60, 75, 90], POW_TICKS = [0.0, 200, 400, 600]
private let XL4: [(Double, String)] = [(0, "−45s"), (1.0 / 3, "−30s"), (2.0 / 3, "−15s"), (1, "now")], XL2: [(Double, String)] = [(0, "−45s"), (1, "now")]

final class GpuPanel: Panel {
    var fps: Double { 30 }
    private var cv: Canvas!
    private var mx = -1.0, my = -1.0
    private var tick = -1, pushT = 0.0, frac = 0.0
    private var util: Series!, temp: Series!, tens: Series!, pow_: Series!
    private var hov = -1
    private var flash = [Double](repeating: 0, count: 66)
    private var txt = false
    private var xh: Double? = nil
    /* SM grid cell boxes, per column / row (12 + 11 snaps instead of 4 per cell) */
    private var SMX = [Double](repeating: 0, count: 12), SMW = [Double](repeating: 0, count: 12)
    private var SMY = [Double](repeating: 0, count: 11), SMH = [Double](repeating: 0, count: 11)
    /* the four readout rows: value strings re-formatted only when the value changes */
    private var GROWS = [GRow(k: "TEMP", v: "", c: .white, viz: .temp), GRow(k: "POWER", v: "", c: .white, viz: .power),
                         GRow(k: "SM CLK", v: "", c: .white, viz: .clock), GRow(k: "FAN", v: "", c: .white, viz: .fan)]
    private var MAXS = [String?](repeating: nil, count: 132)
    private var kerns: [Kern] = []
    private var plotsN = 0
    private var plots: [(R4, Series, Int, Double, Double)] = []

    func setup(_ api: PanelAPI) {
        XH.install()
        cv = api.canvas()
        api.expandedMetaSize = 10; api.expandedFootSize = 10; api.expandedFootGap = 10
        let S = PL.sim.series
        util = mirror(S.gpu, 801, 0.05, 0.99, 0.18)
        temp = mirror(S.gpuTemp, 802, 30, 90, 4)
        tens = Series(util.n, 0)
        pow_ = Series(util.n, 0)
        for k in 0..<util.n {
            let u = util.get(k)
            tens.push(clamp(u * 0.92 + 0.04 * noise1(Double(k) * 0.3, 5)))
            pow_.push(120 + u * 540 + 14 * noise1(Double(k) * 0.2, 9))
        }
        tick = PL.sim.tick; pushT = PL.sim.t
        // a job landing on its paper launches work: pulse the TPC pair it is scheduled on
        PL.bus.on(.land) { [weak self] d in if d.paper >= 0 { self?.flash[((d.paper * 7 + d.agent * 11) % 66 + 66) % 66] = 1 } }
        gpuText(api)
    }
    private func gpuTicks() {
        let sim = PL.sim!
        if sim.tick == tick { return }
        let m = Int(clamp(Double(sim.tick - tick), 1, Double(util.n))), S = sim.series, g = sim.gpu
        for k in stride(from: m - 1, through: 0, by: -1) {
            let u = S.gpu.last(k)
            util.push(u); temp.push(S.gpuTemp.last(k))
            tens.push(k == 0 ? g.tensor : clamp(u * 0.92))
            pow_.push(k == 0 ? g.power : 120 + u * 540)
        }
        tick = sim.tick; pushT = sim.t
        txt = true // footer / meta are written after the canvas pass
    }
    private func kernRate() -> Double { let sim = PL.sim!; return 18000 + sim.gpu.util * 46000 * (1 + 0.08 * noise1(sim.t * 0.6, 811)) }
    private func gpuText(_ api: PanelAPI) {
        let g = PL.sim.gpu
        fitMeta(api, [[V(g.name), SEP, V(jsNum(g.memTotal)), P(" GB HBM3")], [V(g.name)], [V(String(g.name.split(separator: " ")[0]))]])
        let thr = g.temp > 78
        let base: [TextRun] = [K("mem"), P(" "), V(grp(g.memClock)), P(" MHz"), SEP, K("kern"), P(" "), V(PL.si(kernRate(), 1)), P("/s")]
        fitFoot(api, [
            base + [SEP, K("pcie"), P(" "), V("5.0"), P(" ×16"), SEP, K("ecc"), P(" "), V("0")] + (thr ? [SEP, V("THERMAL THROTTLE", PL.C.amber)] : []),
            base + [SEP, K("ecc"), P(" "), V("0")] + (thr ? [SEP, V("THROTTLE", PL.C.amber)] : []),
            base + (thr ? [SEP, V("THROTTLE", PL.C.amber)] : []),
            base,
        ])
    }
    private func drawSM(_ ctx: Ctx, _ x: Double, _ y: Double, _ hf: HF, values: Bool = false) -> Int {
        let g = PL.sim.gpu, sm = g.sm, C = PL.C, thr = g.temp > 78
        let p = hf.p, gap = hf.gap, tg = hf.tg
        for c in 0..<12 { let xc = x + Double(c) * p + Double(c >> 1) * tg; SMX[c] = SN(xc); SMW[c] = SN(xc + p - gap) - SMX[c] }
        for r in 0..<11 { SMY[r] = SN(y + Double(r) * p); SMH[r] = SN(y + Double(r) * p + p - gap) - SMY[r] }
        var hot = 0
        for k in 1..<sm.count where sm[k] > sm[hot] { hot = k }
        var hv = -1
        let vals = values && p >= 22
        for k in 0..<132 {
            let r = k / 12, c = k % 12
            let x0 = SMX[c], y0 = SMY[r], w = SMW[c], h = SMH[r]
            let v = sm[k]
            // top of the ramp held at ~#dcdcdc so the white hottest / hover outlines stay the brightest marks
            ctx.fillStyle = thr && v > 0.86 ? greyMix(0.2 + 0.7 * v, C.amber, 0.55) : gcol(0.03 + 0.85 * pow(v, 1.8))
            ctx.fillRect(x0, y0, max(1, w), max(1, h))
            if mx >= x0 - tg && mx < x0 + w + gap && my >= y0 && my < y0 + h + gap { hv = k }
            if vals {
                let sv = NUM100[max(0, min(100, Int(jsRound(v * 100))))]
                T(ctx, sv, x0 + w / 2, y0 + h / 2 + 3.5, min(10, p * 0.36), 500, 0.03 + 0.85 * pow(v, 1.8) > 0.5 ? Color(0, 0, 0, 0.72) : Color(1, 1, 1, 0.4), .center)
            }
        }
        // hottest SM: crisp outline one pixel outside the cell
        do {
            let r = hot / 12, c = hot % 12
            ctx.strokeStyle = thr ? C.amber : cF4; ctx.lineWidth = 1
            ctx.strokeRect(SMX[c] - 1.5, SMY[r] - 1.5, SMW[c] + 3, SMH[r] + 3)
        }
        if hv >= 0 {
            let r = hv / 12, c = hv % 12
            let x0 = SMX[c], y0 = SMY[r], w = SMW[c], h = SMH[r]
            ctx.strokeStyle = cPanelHov; ctx.lineWidth = 1
            ctx.strokeRect(x0 - 1.5, y0 - 1.5, w + 3, h + 3)
            // crosshair ticks on the grid edges
            ctx.fillStyle = c9a
            ctx.fillRect(x0, y - 3, w, 1); ctx.fillRect(x - 3, y0, 1, h)
        }
        // TPC launch pulses
        for t in 0..<66 {
            let f = flash[t]
            if f < 0.03 { continue }
            let r = t / 6, c = (t % 6) * 2
            let x0 = SMX[c], y0 = SMY[r]
            ctx.globalAlpha = min(1, f * 1.1)
            ctx.strokeStyle = cF4; ctx.lineWidth = 1
            ctx.strokeRect(x0 - 1.5, y0 - 1.5, SMX[c + 1] + SMW[c + 1] - x0 + 3, SMY[r] + SMH[r] - y0 + 3)
            ctx.globalAlpha = 1
        }
        hov = hv
        return hot
    }
    private func gpuRows() {
        let g = PL.sim.gpu, C = PL.C, thr = g.temp > 78
        GROWS[0].v = mfn(0, g.temp, fmtTempC); GROWS[0].c = thr ? C.amber : C.fg
        GROWS[1].v = mfn(1, jsRound(g.power)) { "\(Int($0)) W" }; GROWS[1].c = C.fg
        GROWS[2].v = mfn(2, g.clock, grp); GROWS[2].c = thr ? C.amber : C.fg
        GROWS[3].v = mfn(3, jsRound(g.fan * 100)) { "\(Int($0))%" }; GROWS[3].c = C.fg
    }
    private let cB8 = Color(hex: "#b8b8b8"), cTmpLine = Color(r255: 232, g255: 203, b255: 152, a: 0.4), c2c = Color(hex: "#2c2c2c")
    private func gpuViz(_ ctx: Ctx, _ kind: Viz, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        let g = PL.sim.gpu, C = PL.C
        switch kind {
        case .temp:
            // auto-ranged around the last 45 s (≥ 8 °C span) so small thermal drifts stay visible
            let S = temp!, n = S.n
            var mn = 1e9, mxv = -1e9
            for k in 0..<n { let v = S.get(k); if v < mn { mn = v }; if v > mxv { mxv = v } }
            let mid = (mn + mxv) / 2, span = max(8, (mxv - mn) * 1.3)
            let lo = mid - span / 2, hi = mid + span / 2
            let ty = SN(y + h - ((78 - lo) / (hi - lo)) * h)
            let inR = ty >= y - 1 && ty <= y + h + 1
            if inR { dotted(ctx, x, x + w, ty, cTmpLine, 1, 2) }
            let pts = sPts(n, S, 0, x, y, w, h, lo, hi, n, frac)
            ctx.save(); ctx.beginPath(); ctx.rect(x, y - 2, w, h + 3); ctx.clip()
            sStroke(ctx, pts, cB8, 1)
            if ty > y - 2 { ctx.beginPath(); ctx.rect(x, y - 2, w, min(h + 3, ty - y + 2)); ctx.clip(); sStroke(ctx, pts, C.amber, 1) }
            ctx.restore()
            endDot(ctx, pts, g.temp > 78 ? C.amber : cF4)
        case .power:
            segBar(ctx, x, y + h - 4, w, 4, g.power / g.powerCap, col: PWR_COL)
        case .clock:
            let lo = 1000.0, hi = 2000.0, f = clamp((g.clock - lo) / (hi - lo))
            dotted(ctx, x, x + w, SN(y + h - 2), c3a, 1, 2)
            ctx.fillStyle = c2c; ctx.fillRect(SN(x + w * 0.98), y + h - 5, 1, 5) // boost ceiling
            ctx.fillStyle = c9a; ctx.fillRect(x, SN(y + h - 2), w * f, 1)
            ctx.fillStyle = g.temp > 78 ? C.amber : cF4; ctx.fillRect(SN(x + w * f) - 1, y + h - 5, 2, 5)
        case .fan:
            segBar(ctx, x, y + h - 4, w, 4, g.fan, col: FAN_COL)
        }
    }
    private func kvRows(_ ctx: Ctx, _ x: Double, _ y0: Double, _ w: Double, _ pitch: Double, _ fsIn: Double, _ nRows: Int? = nil) {
        let fs = fsIn > 0 ? fsIn : 7.5
        let labW = jsRound(fs * 3.9), valW = jsRound(fs * 4.6)
        let nr = nRows == nil ? GROWS.count : min(nRows!, GROWS.count)
        if nr <= 0 { return }
        for i in 0..<nr {
            let it = GROWS[i], y = y0 + Double(i) * pitch
            L(ctx, it.k, x, y, fs - 1, PL.C.dim)
            T(ctx, it.v, x + labW + valW, y, fs, 500, it.c, .right)
            let vx = x + labW + valW + 6, vw = x + w - vx
            if vw >= 14 { gpuViz(ctx, it.viz, vx, y - fs + 1.5, vw, fs - 1.5) }
        }
    }
    private let cCfcf = Color(hex: "#cfcfcf")
    private func gpuReadout(_ ctx: Ctx, _ x: Double, _ w: Double, _ size: Double) -> Double {
        let g = PL.sim.gpu, C = PL.C
        L(ctx, "UTIL", x, 7, 7)
        let yb = 9 + jsRound(size * 0.8)
        big(ctx, mfix(4, g.util * 100, 1), "%", x, yb, size)
        if w >= 96 {
            L(ctx, "TENSOR", x + w, 7, 7, C.dim, .right)
            big(ctx, mfix(5, g.tensor * 100, 1), "%", x + w, yb, max(9, jsRound(size * 0.5)), cCfcf, .right)
        }
        return yb
    }
    private let c55 = Color(hex: "#555555"), cSparkFill = Color(1, 1, 1, 0.07)
    private func gpuSpark(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        let S = util!, n = S.n, m = min(n, max(16, Int((w * 1.2).rounded(.down))))
        ctx.fillStyle = c26; ctx.fillRect(x, y + h, w, 1)
        let tp = sPts(m, tens, n - m, x, y, w - 2, h, 0, 1, m, frac)
        sStroke(ctx, tp, c55, 1)
        let pts = sPts(m, S, n - m, x, y, w - 2, h, 0, 1, m, frac)
        sStroke(ctx, pts, cD6, 1, cSparkFill, y + h)
        endDot(ctx, pts, cF4)
        xhDraw("gpu", ctx, x + w - 2, ((w - 2) / Double(max(1, m - 1))) * 4, y, y + h, x)
    }
    private func gpuVram(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double) {
        let g = PL.sim.gpu, C = PL.C
        L(ctx, "VRAM", x, y + 6, 6.5)
        let tot = mfn(6, g.memTotal) { " / \(jsNum($0)) GB" }
        T(ctx, mfix(7, g.memUsed, 1), x + w - tw(ctx, tot, 7, 400), y + 6, 7.5, 500, C.fg, .right)
        T(ctx, tot, x + w, y + 6, 7, 400, C.dim, .right)
        segBar(ctx, x, y + 9, w, 4, g.memUsed / g.memTotal, col: VRAM_COL)
    }
    private func heatHeader(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ hot: Int) {
        let C = PL.C, g = PL.sim.gpu
        if hov >= 0 {
            T(ctx, "SM \(pad3(hov))", x, y, 7, 700, cF4)
            T(ctx, "TPC \(PL.pad(hov >> 1))  \(Int(jsRound(g.sm[hov] * 100)))%", x + w, y, 7, 500, C.fg2, .right)
            return
        }
        let s = pct100(g.sm[hot])
        let m: String
        if let ms = MAXS[hot] { m = ms } else { m = "max \(pad3(hot)) "; MAXS[hot] = m }
        let sw = tw(ctx, s, 7, 500), mw = tw(ctx, m, 6.5, 400)
        T(ctx, s, x + w, y, 7, 500, g.temp > 78 ? C.amber : cF4, .right)
        T(ctx, m, x + w - sw, y, 6.5, 400, C.dim, .right)
        let lab = w - sw - mw >= 44 ? "SM × 132" : w - sw - mw >= 20 ? "132" : ""
        if !lab.isEmpty { L(ctx, lab, x, y, 6.5) }
    }

    private func gpuDraw(_ api: PanelAPI) {
        let ctx = cv.ctx, W = cv.w, H = cv.h
        DPRc = cv.dpr
        ctx.clearRect(0, 0, W, H)
        ctx.textBaseline = .alphabetic
        if W < 70 || H < 44 { return }
        frac = clamp((PL.sim.t - pushT) / 0.25, 0, 1)
        if api.expanded { gpuExpanded(ctx, W, H); return }
        gpuRows()
        if W >= H * 1.5 {
            /* ---- wide: readout column | SM grid */
            let hdr = 10.0
            let hf = heatFit(jsRound(W * 0.45), H - hdr)
            let hx = SN(W - hf.w), hy = SN(H - hf.h)
            let hot = drawSM(ctx, hx, hy, hf)
            heatHeader(ctx, hx, hy - 4, hf.w, hot)
            let LW = hx - 14
            let size = jsRound(clamp(min(H * 0.2, LW * 0.17), 12, 24))
            let yb = gpuReadout(ctx, 0, LW, size)
            let rowH = 9.5
            var nk = 4, sh = 0.0
            while nk >= 0 { sh = H - (yb + 6) - 15 - Double(nk) * rowH - 6; if sh >= 10 { break }; nk -= 1 }
            nk = max(0, nk)
            let sy = yb + 6
            if sh >= 6 { gpuSpark(ctx, 0, sy, LW, min(sh, 26)) }
            let vy = sy + min(sh, 26) + 4
            gpuVram(ctx, 0, vy, LW)
            let ky = vy + 15 + 4 + 7
            let pitch = nk > 1 ? min(11, (H - 1 - ky) / Double(nk - 1)) : rowH
            kvRows(ctx, 0, ky, LW, pitch, 0, nk)
        } else {
            /* ---- tall: readout + trace on top, SM grid | rows, VRAM at the bottom */
            let size = jsRound(clamp(min(H * 0.15, W * 0.12), 12, 26))
            let yb = gpuReadout(ctx, 0, W, size)
            let sh = clamp(H * 0.1, 8, 22)
            gpuSpark(ctx, 0, yb + 5, W, sh)
            let top = yb + 5 + sh + 14, bot = H - 19
            let hf = heatFit(W * 0.6, bot - top)
            let hot = drawSM(ctx, 0, SN(top), hf)
            heatHeader(ctx, 0, top - 4, hf.w, hot)
            let kx = hf.w + 12, kw = W - kx
            if kw >= 60 {
                let fs = 7.5, pitch = min(22, (hf.h - 2) / 4)
                kvRows(ctx, kx, top + 7 + (hf.h - pitch * 3 - 7) / 2, kw, pitch, fs)
            }
            gpuVram(ctx, 0, H - 14, W)
        }
    }

    private func gpuKernels() {
        let sim = PL.sim!, t = sim.t, g = sim.gpu
        kerns.removeAll(keepingCapacity: true)
        for (i, k) in KERNELS.enumerated() {
            kerns.append(Kern(name: k.0, grid: k.2, share: k.1 * (1 + 0.4 * noise1(t * 0.23, 820 + i)), us: k.3 * (1 + 0.18 * noise1(t * 0.5, 840 + i)), occ: clamp(0.38 + 0.52 * g.util + 0.08 * noise1(t * 0.4, 860 + i)), m: false, col: .white))
        }
        for a in sim.agents {
            if a.state != "working" || (a.role != "build" && a.role != "review") { continue }
            if a.paper < 0 || a.paper >= sim.papers.count { continue }
            let p = sim.papers[a.paper]
            let meth = DATA.METHODS[p.method]
            kerns.append(Kern(name: "\(meth)::\(MKERN[(p.i + a.i) % MKERN.count])_kernel<256>  \(p.id)", grid: "\(64 + (p.i % 4) * 32)×\(8 + (a.i % 3) * 8)×1", share: 0.03 + 0.05 * a.progress, us: 20 + 140 * (0.5 + 0.5 * noise1(t * 0.3, 870 + a.i)), occ: clamp(0.45 + 0.4 * g.util), m: true, col: a.color))
        }
        var tot = 0.0; for k in kerns { tot += k.share }
        for i in 0..<kerns.count { kerns[i].share /= tot }
        kerns.sort { $0.share > $1.share }
    }
    private func gpuProcs() -> [(p: Proc, w: Double, gb: Double)] {
        let g = PL.sim.gpu
        var rows: [(p: Proc, w: Double, gb: Double)] = []
        var wsum = 0.0
        for p in PL.sim.procs {
            guard let w = GPU_PROC[p.name], w != 0 else { continue }
            let ww = w * (0.4 + p.mem / 2600)
            rows.append((p, ww, 0)); wsum += ww
        }
        for i in 0..<rows.count { rows[i].gb = (g.memUsed - 1.2) * rows[i].w / (wsum != 0 ? wsum : 1) }
        rows.sort { $0.gb > $1.gb }
        return rows
    }
    /* ---- expanded GPU, assembled from rect-based blocks (landscape or portrait arrangement) */
    private func gxReadouts(_ ctx: Ctx, _ x0: Double, _ y0: Double, _ w: Double, _ h: Double) {
        let sim = PL.sim!, g = sim.gpu, C = PL.C, thr = g.temp > 78, X = x0 + w
        L(ctx, "UTILIZATION", x0, y0 + 10, 10)
        big(ctx, PL.toFixed(g.util * 100, 1), "%", x0, y0 + 66, 56)
        L(ctx, "TENSOR CORES", x0, y0 + 92, 9)
        big(ctx, PL.toFixed(g.tensor * 100, 1), "%", x0, y0 + 118, 24, cD8)
        let sx = x0 + w * 0.5
        L(ctx, "SM ACTIVE", sx, y0 + 92, 9)
        var act = 0; for k in 0..<132 where g.sm[k] > 0.25 { act += 1 }
        big(ctx, String(act), "/132", sx, y0 + 118, 24, cD8)
        let rows: [(String, String, Color)] = [
            ("TEMP", PL.toFixed(g.temp, 1) + " °C", thr ? C.amber : C.fg),
            ("HOTSPOT", PL.toFixed(g.temp + 7.4 + 1.5 * noise1(sim.t * 0.4, 880), 1) + " °C", g.temp + 7.4 > 85 ? C.amber : C.fg2),
            ("HBM TEMP", PL.toFixed(g.temp - 6 + 0.3 * g.util * 10, 1) + " °C", C.fg2),
            ("POWER", "\(Int(jsRound(g.power))) / \(jsNum(g.powerCap)) W", g.power / g.powerCap > 0.86 ? C.amber : C.fg),
            ("SM CLOCK", grp(g.clock) + " MHz", thr ? C.amber : C.fg),
            ("MEM CLOCK", grp(g.memClock) + " MHz", C.fg2),
            ("FAN", "\(Int(jsRound(g.fan * 100))) %", C.fg2),
            ("PCIe", "Gen5 ×16 · \(PL.toFixed(8 + 30 * g.util * (0.7 + 0.3 * noise1(sim.t, 881)), 1)) GB/s", C.fg2),
            ("NVLINK", "18 links · \(Int(jsRound(120 + 600 * g.util * (0.6 + 0.4 * noise1(sim.t * 0.7, 882))))) GB/s", C.fg2),
            ("KERNELS", PL.si(kernRate(), 1) + " launches/s", C.fg2),
            ("ECC", "0 corr · 0 uncorr", C.fg2),
            ("THROTTLE", thr ? "thermal · −\(Int(jsRound((g.temp - 78) * 40))) MHz" : "none", thr ? C.amber : C.green),
        ]
        let bot = y0 + h, vramH = 112.0
        var y = y0 + 148
        for (k, v, c) in rows {
            if y > bot - vramH { break }
            L(ctx, k, x0, y, 9)
            T(ctx, v, X, y, 10.5, 500, c, .right)
            ctx.fillStyle = c18; ctx.fillRect(x0, SN(y + 5), w, 1)
            y += 18
        }
        // VRAM breakdown (weights fixed, kv cache follows the model's context use)
        let vy = y + 16
        L(ctx, "VRAM", x0, vy, 9)
        T(ctx, "\(PL.toFixed(g.memUsed, 1)) / \(jsNum(g.memTotal)) GB", X, vy, 10.5, 500, C.fg, .right)
        let kv = clamp((sim.model.ctxUsed / sim.model.ctxMax) * 16, 2, 16)
        let wts = 26.4, rest = max(0, g.memUsed - wts - kv)
        let parts: [(String, Double, Color)] = [("weights", wts, cE0), ("kv cache", kv, C.lav), ("activations", rest * 0.72, c8c), ("workspace", rest * 0.28, c4e)]
        var x = x0
        let by = vy + 8
        ctx.fillStyle = c1b; ctx.fillRect(x0, by, w, 9)
        for (_, v, c) in parts { let ww = (v / g.memTotal) * w; ctx.fillStyle = c; ctx.fillRect(SN(x), by, max(1, SN(x + ww) - SN(x) - 1), 9); x += ww }
        var ly = by + 24
        for (k, v, c) in parts + [("free", g.memTotal - g.memUsed, c1b)] {
            ctx.fillStyle = c; ctx.fillRect(x0, ly - 7, 7, 7)
            if k == "free" { ctx.strokeStyle = c3a; ctx.lineWidth = 1; ctx.strokeRect(x0 + 0.5, ly - 6.5, 6, 6) }
            T(ctx, k, x0 + 12, ly, 9.5, 400, C.dim)
            T(ctx, PL.toFixed(v, 1) + " GB", X, ly, 9.5, 500, C.fg2, .right)
            ly += 14
        }
        // per-GPC load (SMs partitioned 16/17 per GPC, in grid order)
        ly += 16
        if ly + 8 * 13 < bot + 10 {
            L(ctx, "GPC LOAD", x0, ly, 9); T(ctx, "mean of SMs", X, ly, 9, 400, C.faint, .right)
            ly += 15
            for q in 0..<8 {
                let a = (q * 132) / 8, b = ((q + 1) * 132) / 8
                var s = 0.0; for k in a..<b { s += g.sm[k] }
                let m = s / Double(b - a)
                T(ctx, "GPC\(q)", x0, ly, 9, 400, C.faint)
                segBar(ctx, x0 + 40, ly - 6, w - 76, 6, m, col: { i, n in Double(i) / Double(n) > 0.9 ? (thr ? C.amber : cF0) : cBd })
                T(ctx, "\(Int(jsRound(m * 100)))%", X, ly, 9, 500, C.fg2, .right)
                ly += 13
            }
        }
    }
    private let c3e = Color(hex: "#3e3e3e")
    private func gxGrid(_ ctx: Ctx, _ bx: Double, _ by: Double, _ bw: Double, _ bh: Double) {
        let g = PL.sim.gpu, C = PL.C, thr = g.temp > 78
        L(ctx, "STREAMING MULTIPROCESSORS", bx, by + 10, 10)
        if bw > 380 { T(ctx, "132 SM · 66 TPC · 8 GPC", bx + bw, by + 10, 9.5, 400, C.faint, .right) }
        let gy = by + 40, gx = bx + 30
        let hf = heatFit(bw - 30, bh - 40 - 46)
        let ox = gx + max(0, (bw - 30 - hf.w) / 2)
        for c in 0..<12 { T(ctx, NUM100[c], ox + Double(c) * hf.p + Double(c >> 1) * hf.tg + (hf.p - hf.gap) / 2, gy - 6, 8.5, 400, C.faint, .center) }
        for r in 0..<11 { T(ctx, pad3(r * 12), ox - 8, gy + Double(r) * hf.p + (hf.p - hf.gap) / 2 + 3, 8.5, 400, C.faint, .right) }
        for t in 0..<6 {
            let x = ox + Double(t * 2) * hf.p + Double(t) * hf.tg
            ctx.fillStyle = c33; ctx.fillRect(SN(x), gy + hf.h + 6, SN(2 * hf.p - hf.gap), 1)
            if hf.p >= 14 { T(ctx, "TPC", x + hf.p - hf.gap / 2, gy + hf.h + 17, 8, 400, c3e, .center) }
        }
        let hot = drawSM(ctx, SN(ox), gy, hf, values: true)
        let ly = gy + hf.h + 34
        let hv = hov >= 0 ? hov : hot
        let lab = "\(hov >= 0 ? "SM" : "HOTTEST SM") \(pad3(hv)) · TPC \(PL.pad(hv >> 1)) · \(PL.toFixed(g.sm[hv] * 100, 1))%"
        if hf.w > 360 {
            for i in 0..<64 { ctx.fillStyle = GREY[i]; ctx.fillRect(ox + 26 + Double(i) * 2, ly - 7, 2, 7) }
            T(ctx, "0%", ox + 22, ly, 9, 400, C.faint, .right); T(ctx, "100%", ox + 26 + 132, ly, 9, 400, C.faint)
        }
        T(ctx, lab, ox + hf.w, ly, 10, 700, hov >= 0 ? cF4 : thr ? C.amber : C.fg2, .right)
    }
    private var ellCache: [String: (Double, String)] = [:]
    private func cut(_ ctx: Ctx, _ s: String, _ f: FontSpec, _ maxW: Double, _ minLen: Int) -> String {
        let key = s + "|\(f.weight)|\(f.size)"
        if let c = ellCache[key], c.0 == maxW { return c.1 }
        let r = ellip(ctx, s, f, maxW, minLen)
        if ellCache.count > 400 { ellCache.removeAll() }
        ellCache[key] = (maxW, r)
        return r
    }
    private let c1d = Color(hex: "#1d1d1d")
    private func gxKernels(_ ctx: Ctx, _ cx: Double, _ y0: Double, _ cw: Double, _ h: Double) {
        let C = PL.C, X = cx + cw
        L(ctx, "KERNELS · LIVE", cx, y0 + 10, 10)
        T(ctx, PL.si(kernRate(), 1) + " launches/s", X, y0 + 10, 9.5, 400, C.faint, .right)
        gpuKernels()
        let hdrY = y0 + 32
        let cOcc = X - 118, cUs = X - 72, cSh = X - 52
        L(ctx, "KERNEL", cx, hdrY, 8.5); L(ctx, "OCC", cOcc, hdrY, 8.5, C.dim, .right); L(ctx, "µs", cUs, hdrY, 8.5, C.dim, .right); L(ctx, "SHARE", X, hdrY, 8.5, C.dim, .right)
        ctx.fillStyle = c26; ctx.fillRect(cx, hdrY + 5, cw, 1)
        var ky = hdrY + 19
        let nameW = cOcc - 34 - cx - 10
        let shMax = kerns.isEmpty ? 1 : kerns[0].share
        for k in kerns {
            if ky > y0 + h { break }
            let s = cut(ctx, k.name, PL.font(9.5, k.m ? 500 : 400), nameW, 4)
            // kernels of methods the agents are building / checking right now carry the agent's role colour
            if k.m { ctx.fillStyle = k.col; ctx.fillRect(cx, ky - 6, 4, 4) }
            T(ctx, s, cx + 10, ky, 9.5, k.m ? 500 : 400, k.m ? cF0 : C.fg2)
            T(ctx, "\(Int(jsRound(k.occ * 100)))%", cOcc, ky, 9.5, 400, C.dim, .right)
            T(ctx, PL.toFixed(k.us, 0), cUs, ky, 9.5, 400, C.dim, .right)
            ctx.fillStyle = c1d; ctx.fillRect(cSh, ky - 7, X - cSh, 6)
            ctx.fillStyle = k.m ? k.col : cCf; ctx.fillRect(cSh, ky - 7, max(1, (X - cSh) * (k.share / shMax)), 6)
            ky += 17
        }
    }
    private func gxProcs(_ ctx: Ctx, _ cx: Double, _ y0: Double, _ cw: Double, _ h: Double) {
        let C = PL.C, X = cx + cw
        var py = y0 + 10
        L(ctx, "GPU PROCESSES", cx, py, 10)
        if cw > 300 { T(ctx, "C compute · G graphics", X, py, 9, 400, C.faint, .right) }
        py += 22
        L(ctx, "PID", cx, py, 8.5); L(ctx, "NAME", cx + 52, py, 8.5); L(ctx, "T", X - 74, py, 8.5); L(ctx, "MEM", X, py, 8.5, C.dim, .right)
        ctx.fillStyle = c26; ctx.fillRect(cx, py + 5, cw, 1)
        py += 19
        for r in gpuProcs() {
            if py > y0 + h { break }
            let gfx = r.p.name == "Chrome Helper (GPU)" || r.p.name == "WindowServer"
            let nm = cut(ctx, r.p.name, PL.font(9.5, 400), X - 84 - (cx + 52), 3)
            T(ctx, String(r.p.pid), cx, py, 9.5, 400, C.faint)
            T(ctx, nm, cx + 52, py, 9.5, 400, r.p.cpu > 30 ? C.fg : C.fg2)
            T(ctx, gfx ? "G" : "C", X - 74, py, 9.5, 400, C.dim)
            T(ctx, PL.toFixed(r.gb, 2) + " GB", X, py, 9.5, 500, C.fg2, .right)
            py += 16
        }
    }
    private let c6c = Color(hex: "#6c6c6c"), cE6 = Color(hex: "#e6e6e6"), cD0 = Color(hex: "#d0d0d0"), c6a = Color(hex: "#6a6a6a")
    private let cFill06 = Color(1, 1, 1, 0.06), cFill05 = Color(1, 1, 1, 0.05), cThr6 = Color(r255: 232, g255: 203, b255: 152, a: 0.6)
    private func fmtPlot(_ kind: Int, _ v: Double) -> String {
        switch kind { case 0: return PL.toFixed(v * 100, 1) + "%"; case 1: return PL.toFixed(v, 1) + " °C"; default: return "\(Int(jsRound(v))) W" }
    }
    /** the three 45 s history charts; R = [util, temp, power] rects (nil = skip). Hovering any of them
     *  puts a synced crosshair through all three and emits the shared 'xhair'. */
    private func gxCharts(_ ctx: Ctx, _ R: [R4?]) {
        let g = PL.sim.gpu, C = PL.C, thr = g.temp > 78
        let n = util.n
        plots.removeAll(keepingCapacity: true)
        let xlFor = { (w: Double) in w > 260 ? XL4 : XL2 }
        if let r = R[0] {
            let narrow = r.w < 240
            let Pp = chartFrame(ctx, r, CF(title: narrow ? "UTIL / TENSOR" : "UTIL / TENSOR · 45 s", right: narrow ? PL.toFixed(g.util * 100, 1) + "%" : "\(PL.toFixed(g.util * 100, 1)) / \(PL.toFixed(g.tensor * 100, 1)) %", lo: 0, hi: 1, ticks: UTIL_TICKS, tickS: UTIL_TS, xl: xlFor(r.w)))
            ctx.save(); ctx.beginPath(); ctx.rect(Pp.x + 1, Pp.y - 2, Pp.w, Pp.h + 3); ctx.clip()
            sStroke(ctx, sPts(n, tens, 0, Pp.x, Pp.y, Pp.w, Pp.h, 0, 1, n, frac), c6c, 1)
            let p2 = sPts(n, util, 0, Pp.x, Pp.y, Pp.w, Pp.h, 0, 1, n, frac)
            sStroke(ctx, p2, cE6, 1.25, cFill06, Pp.y + Pp.h)
            ctx.restore(); endDot(ctx, p2, cF4, 3)
            plots.append((Pp, util, 0, 0, 1))
        }
        if let r = R[1] {
            let narrow = r.w < 240
            let Pp = chartFrame(ctx, r, CF(title: narrow ? "TEMP · °C" : "TEMPERATURE · °C", right: PL.toFixed(g.temp, 1) + " °C", rightC: thr ? C.amber : C.fg2, lo: 30, hi: 90, ticks: TEMP_TICKS, xl: xlFor(r.w)))
            let ty = SN(Pp.y + Pp.h - ((78.0 - 30) / 60) * Pp.h)
            dotted(ctx, Pp.x, Pp.x + Pp.w, ty, cThr6, 3, 3)
            T(ctx, "throttle 78°", Pp.x + Pp.w - 2, ty - 4, 8.5, 400, C.amber, .right)
            let pts = sPts(n, temp, 0, Pp.x, Pp.y, Pp.w, Pp.h, 30, 90, n, frac)
            ctx.save(); ctx.beginPath(); ctx.rect(Pp.x + 1, Pp.y - 2, Pp.w, Pp.h + 3); ctx.clip()
            sStroke(ctx, pts, cD0, 1.25, cFill05, Pp.y + Pp.h)
            ctx.beginPath(); ctx.rect(Pp.x, Pp.y - 2, Pp.w, ty - Pp.y + 2); ctx.clip(); sStroke(ctx, pts, C.amber, 1.25)
            ctx.restore(); endDot(ctx, pts, thr ? C.amber : cF4, 3)
            plots.append((Pp, temp, 1, 30, 90))
        }
        if let r = R[2] {
            let Pp = chartFrame(ctx, r, CF(title: "POWER · W", right: "\(Int(jsRound(g.power))) W", lo: 0, hi: 760, ticks: POW_TICKS, xl: xlFor(r.w)))
            let cyy = SN(Pp.y + Pp.h - (g.powerCap / 760) * Pp.h)
            dotted(ctx, Pp.x, Pp.x + Pp.w, cyy, c6a, 3, 3)
            T(ctx, "cap \(jsNum(g.powerCap))", Pp.x + Pp.w - 2, cyy - 4, 8.5, 400, C.dim, .right)
            let pts = sPts(n, pow_, 0, Pp.x, Pp.y, Pp.w, Pp.h, 0, 760, n, frac)
            ctx.save(); ctx.beginPath(); ctx.rect(Pp.x + 1, Pp.y - 2, Pp.w, Pp.h + 3); ctx.clip()
            sStroke(ctx, pts, cD0, 1.25, cFill05, Pp.y + Pp.h)
            ctx.restore(); endDot(ctx, pts, cF4, 3)
            plots.append((Pp, pow_, 2, 0, 760))
        }
        // crosshair: own hover (bright, synced through all three, with values) or another panel's age (dim)
        var age: Double? = nil
        for (Pp, _, _, _, _) in plots where mx >= Pp.x && mx <= Pp.x + Pp.w && my >= Pp.y && my <= Pp.y + Pp.h { age = ((Pp.x + Pp.w - mx) / (Pp.w / Double(n - 1))) * 0.25 }
        if let age = age {
            xh = age
            for (Pp, ser, kind, lo, hi) in plots {
                let step = Pp.w / Double(n - 1), k = Int(clamp(jsRound(Double(n - 1) - frac - age / 0.25), 0, Double(n - 1)))
                let x = SN(Pp.x + Pp.w - (Double(n - 1 - k) + frac) * step), v = ser.get(k)
                ctx.fillStyle = cXhOwn; ctx.fillRect(x, Pp.y, 1, Pp.h)
                ctx.fillStyle = cF4; ctx.fillRect(x - 1.5, SN(Pp.y + Pp.h - clamp((v - lo) / (hi - lo)) * Pp.h) - 1.5, 3, 3)
                let s2 = "\(fmtPlot(kind, v))  −\(PL.toFixed(age, 1))s", w2 = tw(ctx, s2, 9, 700) + 8
                let bx = clamp(x + 6, Pp.x, Pp.x + Pp.w - w2)
                ctx.fillStyle = cTipBg; ctx.fillRect(bx, Pp.y + 2, w2, 14)
                T(ctx, s2, bx + 4, Pp.y + 12, 9, 700, cF4)
            }
        } else { for (Pp, _, _, _, _) in plots { xhDraw("gpu", ctx, Pp.x + Pp.w, (Pp.w / Double(n - 1)) * 4, Pp.y, Pp.y + Pp.h, Pp.x) } }
    }
    /** phone-width expanded readouts: big util, tensor / SM active, a two-column key list and the VRAM split */
    private func gxReadoutsPhone(_ ctx: Ctx, _ x0: Double, _ y0: Double, _ w: Double) -> Double {
        let sim = PL.sim!, g = sim.gpu, C = PL.C, thr = g.temp > 78, X = x0 + w
        L(ctx, "UTILIZATION", x0, y0 + 10, 9.5)
        big(ctx, PL.toFixed(g.util * 100, 1), "%", x0, y0 + 56, 44)
        var act = 0; for k in 0..<132 where g.sm[k] > 0.25 { act += 1 }
        L(ctx, "TENSOR", X, y0 + 10, 9, C.dim, .right)
        big(ctx, PL.toFixed(g.tensor * 100, 1), "%", X, y0 + 32, 18, cD8, .right)
        L(ctx, "SM ACTIVE", X, y0 + 46, 9, C.dim, .right)
        big(ctx, String(act), "/132", X, y0 + 66, 18, cD8, .right)
        let rows: [(String, String, Color)] = [
            ("TEMP", PL.toFixed(g.temp, 1) + " °C", thr ? C.amber : C.fg), ("POWER", "\(Int(jsRound(g.power))) W", g.power / g.powerCap > 0.86 ? C.amber : C.fg),
            ("SM CLK", grp(g.clock) + " MHz", thr ? C.amber : C.fg), ("MEM CLK", grp(g.memClock) + " MHz", C.fg2),
            ("FAN", "\(Int(jsRound(g.fan * 100))) %", C.fg2), ("HOTSPOT", PL.toFixed(g.temp + 7.4 + 1.5 * noise1(sim.t * 0.4, 880), 1) + " °C", g.temp + 7.4 > 85 ? C.amber : C.fg2),
            ("KERNELS", PL.si(kernRate(), 1) + "/s", C.fg2), ("THROTTLE", thr ? "−\(Int(jsRound((g.temp - 78) * 40))) MHz" : "none", thr ? C.amber : C.green),
        ]
        let half = (w - 20) / 2
        var y = y0 + 92
        for (i, (k, v, c)) in rows.enumerated() {
            let cx = x0 + Double(i % 2) * (half + 20), yy = y + Double(i / 2) * 17
            L(ctx, k, cx, yy, 8.5)
            T(ctx, v, cx + half, yy, 10, 500, c, .right)
            ctx.fillStyle = c18; ctx.fillRect(cx, SN(yy + 5), half, 1)
        }
        y += Double((rows.count + 1) / 2) * 17 + 14
        L(ctx, "VRAM", x0, y, 9)
        T(ctx, "\(PL.toFixed(g.memUsed, 1)) / \(jsNum(g.memTotal)) GB", X, y, 10, 500, C.fg, .right)
        let kv = clamp((sim.model.ctxUsed / sim.model.ctxMax) * 16, 2, 16), wts = 26.4, rest = max(0, g.memUsed - wts - kv)
        let parts: [(String, Double, Color)] = [("weights", wts, cE0), ("kv", kv, C.lav), ("act", rest * 0.72, c8c), ("ws", rest * 0.28, c4e)]
        var x = x0
        let by = y + 7
        ctx.fillStyle = c1b; ctx.fillRect(x0, by, w, 8)
        for (_, v, c) in parts { let ww = (v / g.memTotal) * w; ctx.fillStyle = c; ctx.fillRect(SN(x), by, max(1, SN(x + ww) - SN(x) - 1), 8); x += ww }
        var lx = x0
        let ly = by + 22
        for (k, v, c) in parts {
            let s2 = "\(k) \(PL.toFixed(v, 1))", sw = tw(ctx, s2, 8.5, 400)
            if lx + 10 + sw > X { break }
            ctx.fillStyle = c; ctx.fillRect(lx, ly - 6, 6, 6)
            T(ctx, s2, lx + 10, ly, 8.5, 400, C.dim)
            lx += sw + 22
        }
        return ly + 6
    }
    private func gpuExpanded(_ ctx: Ctx, _ W: Double, _ H: Double) {
        if W >= 880 && W >= H * 1.05 {
            // landscape: readouts | SM grid | kernels / processes, charts along the bottom
            let colA = jsRound(clamp(W * 0.21, 220, 300)), colC = jsRound(clamp(W * 0.3, 280, 430))
            let chartsH = jsRound(clamp(H * 0.25, 120, 210))
            let topH = H - chartsH - 34
            gxReadouts(ctx, 0, 0, colA, topH)
            gxGrid(ctx, colA + 44, 0, W - colA - colC - 88, topH)
            let half = jsRound(topH * 0.58)
            gxKernels(ctx, W - colC, 0, colC, half)
            gxProcs(ctx, W - colC, half + 18, colC, topH - half - 18)
            let cw = (W - 80) / 3
            gxCharts(ctx, (0..<3).map { R4(x: Double($0) * (cw + 40), y: H - chartsH, w: cw, h: chartsH) })
        } else if W < 560 {
            // phone: everything stacked at full width; kernels / processes only when height is left over
            var y = gxReadoutsPhone(ctx, 0, 0, W) + 14
            let gridH = jsRound(clamp((W - 30) * 0.92 + 86, 200, H * 0.42))
            gxGrid(ctx, 0, y, W, gridH)
            y += gridH + 16
            let left = H - y
            let nC = left >= 3 * 96 ? 3 : left >= 2 * 90 ? 2 : left >= 90 ? 1 : 0
            let extra = left - Double(nC) * 120
            if extra > 180 { gxKernels(ctx, 0, y, W, min(extra - 30, 220)); y += min(extra - 30, 220) + 24 }
            let ch = nC > 0 ? min(130, (H - y - Double(nC - 1) * 18) / Double(nC)) : 0
            var R: [R4?] = [nil, nil, nil]
            for i in 0..<nC { R[i] = R4(x: 0, y: y + Double(i) * (ch + 18), w: W, h: ch) }
            if nC > 0 { gxCharts(ctx, R) }
        } else {
            // portrait: readouts | SM grid, then kernels | processes, charts along the bottom
            let chartsH = jsRound(clamp(H * 0.2, 110, 240))
            let tall = H - chartsH >= 760
            let r1 = tall ? jsRound(clamp((H - chartsH) * 0.55, 420, 620)) : H - chartsH - 34
            let colA = jsRound(clamp(W * 0.4, 220, 300))
            gxReadouts(ctx, 0, 0, colA, r1)
            gxGrid(ctx, colA + 28, 0, W - colA - 28, min(r1, (W - colA - 58) * 0.95 + 90))
            if tall {
                let r2 = r1 + 26, r2h = H - chartsH - 40 - r2
                let kw = jsRound(W * 0.58)
                gxKernels(ctx, 0, r2, kw - 18, r2h)
                gxProcs(ctx, kw + 10, r2, W - kw - 10, r2h)
            }
            let cw = (W - 48) / 3
            gxCharts(ctx, (0..<3).map { R4(x: Double($0) * (cw + 24), y: H - chartsH, w: cw, h: chartsH) })
        }
    }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        if dt > 0 { let e = exp(-dt * 2.2); for k in 0..<66 { flash[k] *= e } }
        xh = nil
        gpuTicks(); gpuDraw(api)
        if txt { txt = false; gpuText(api) }
        xhEmit("gpu", xh)
    }
    func expand(_ on: Bool, _ api: PanelAPI) { gpuText(api); api.invalidate() }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move, .down: mx = e.x; my = e.y
        case .leave: mx = -1; my = -1
        default: break
        }
    }
}

// ================================================================ TOKENS
private final class TkItem {
    let s: String, k: Int, p: Int, first: Bool, end: Bool, t: Double, u: Double
    var d = "", dLen = 0
    var tk: [Int]? = nil
    init(_ s: String, _ k: Int, _ p: Int, _ first: Bool, _ end: Bool, _ t: Double, _ u: Double) { self.s = s; self.k = k; self.p = p; self.first = first; self.end = end; self.t = t; self.u = u }
}
private final class TkLine { var items: [(it: TkItem, col: Int)] = []; var len = 0 }
private struct TkQ { var s: String, k: Int, p: Int, first: Bool, end: Bool, cost: Double }
private struct TkReq { var t: Double, u: Double, agent: Int, paper: Int, role: String, tok0: Double, tok: Double, ttft: Double, done: Bool, ok: Bool }
private struct TkHdr { var agent: Int, paper: Int, role: String }
private final class Deck { var d: [Int] = []; var n = 0; var last: Int? = nil }
private let EQS: [(String, String)] = DATA.EQUATIONS.filter { $0.0 != "CURRENT INDEX" }
/** the sim's stream vocabulary (DATA.WORDS) is one paragraph; split it into its natural clauses once */
private let CLAUSES: [String] = {
    let W = DATA.WORDS
    var starts = [0]
    if W.count > 2 { for i in 1..<(W.count - 1) { let a = W[i], b = W[i + 1]; if (a == "we" && b == "keep") || (a == "the" && b == "solver") || (a == "mass" && b == "is") { starts.append(i) } } }
    var c: [String] = []
    for k in 0..<starts.count { c.append(W[starts[k]..<(k + 1 < starts.count ? starts[k + 1] : W.count)].joined(separator: " ")) }
    if c.count < 2 { c = []; var i = 0; while i < W.count { c.append(W[i..<min(W.count, i + 12)].joined(separator: " ")); i += 12 } }
    return c
}()
/** sentence case + full stop, so the transcript reads like model output */
private func sentence(_ s: String) -> String {
    guard let f = s.first else { return s }
    return String(f).uppercased() + s.dropFirst() + (s.hasSuffix(".") || s.hasSuffix(")") ? "" : ".")
}
/** subword token split for the tokenizer underline (deterministic per word) */
private func tkSplit(_ s: String) -> [Int] {
    let u = Array(s.utf16), n = u.count
    if n <= 4 { return [n] }
    var h: UInt32 = 2166136261
    for c in u { h = (h ^ UInt32(c)) &* 16777619 }
    var out: [Int] = []
    var i = 0
    while i < n {
        let rem = n - i
        if rem <= 5 { out.append(rem); break }
        let seg = 2 + Int((h >> UInt32((i * 3) & 31)) & 3)
        out.append(seg); i += seg
    }
    return out
}
private let SI1: (Double) -> String = { PL.si($0, 1) }
private let SIK: (Double) -> String = { PL.si($0 * 100, 1) }

final class TokensPanel: Panel {
    var fps: Double { 60 }   // drawn every display frame: the tokens/s trace scrolls continuously
    fileprivate static weak var shared: TokensPanel?
    private var cv: Canvas!
    private var mx = -1.0, my = -1.0
    fileprivate var items: [TkItem] = []
    private var lines: [TkLine] = []
    private var queue: [TkQ] = []
    private var qHead = 0
    private var acc = 0.0, cols = 0, fs = 0.0, cw = 0.0, brk = false, scroll = 0.0, nLines = 0
    private var ctxH: TkHdr? = nil, pendHdr: TkHdr? = nil
    private var pendOut: [(paper: Int, result: String)] = []
    private var sinceHdr = 9, sinceTool = 0, wcur = 0
    private let r = PL.mulberry32(0x70c3a1)
    private var reqs = 0, ttft = 0.0, compactT = -99.5, compactN = 0, ctxPrev = 0.0
    private var hist: Series!, histAcc = 0.0, hi = 1.0, lo = 0.0, last = 0.0
    private var reqLog: [TkReq] = []
    private var recent: [String] = []
    private var xh: Double? = nil, tt = 0.0, lastOpen = "", tpsI = -1, tpsPushT = 0.0, tpsFrac = 0.0, rdt = 1.0 / 30
    private var DECK: [String: Deck] = [:]

    private func rpick<T>(_ arr: [T]) -> T { arr[Int((r() * Double(arr.count)).rounded(.down)) % arr.count] }
    private func tkPaper() -> Paper { let ps = PL.sim.papers; let i = ctxH?.paper ?? 0; return i >= 0 && i < ps.count ? ps[i] : ps[0] }
    /** draw from a shuffled deck per key so a template never repeats until all were used */
    private func deal(_ key: String, _ n: Int) -> Int {
        var d = DECK[key]
        if d == nil || d!.d.isEmpty || d!.n != n {
            let last = d?.last
            let nd = Deck()
            nd.d = Array(0..<n); PL.shuffle(&nd.d, r); nd.n = n
            if nd.d.count > 1 && nd.d[nd.d.count - 1] == last { nd.d.insert(nd.d.removeLast(), at: 0) }
            DECK[key] = nd; d = nd
        }
        let i = d!.d.removeLast(); d!.last = i; return i
    }
    /** sentence generator: opener x body x closer per role, filled from the paper / method / equation data
     *  of the request in context (every template evaluated eagerly like the web object literal, so the
     *  random stream advances identically). Never repeats an opener back to back. */
    private func tkSentence(_ role: String, _ p: Paper) -> String {
        let meth = DATA.METHODS[p.method], eq = rpick(EQS)
        let page = 1 + Int((r() * Double(p.pages)).rounded(.down)), res = toExp(p.residual, 1), sc = PL.pad(p.scene + 1)
        let dx = p.eqs * 8, steps = 120 + p.refs * 3, sec = 2 + (p.i % 5), fig = 1 + (p.i % p.figs)
        let dt = PL.toFixed(1 / Double(40 + p.eqs), 4), cfl = PL.toFixed(0.3 + r() * 0.6, 2)
        let rv1 = toExp(1e-7 * (1 + r() * 9), 1), rv2 = PL.toFixed(1.6 + r() * 0.5, 2), rv3 = PL.toFixed(r() * 4, 2)
        let G: [String: [[String]]] = [
            "read": [
                ["\(p.id) \(p.short.lowercased())", "Section \(sec) of \(p.id)", "The appendix of \(p.id)", "Page \(page)", "The supplementary material", "Figure \(fig)", "The \(p.venue) \(p.year) version"],
                ["states \(eq.1) as the \(eq.0.lowercased())", "gives dx = 1/\(dx) and a cfl of \(cfl)", "lists the boundary conditions but omits the damping constant", "defines the initial condition as a smoothed step of width \(PL.toFixed(2 / Double(dx), 4))", "reports second order convergence in space", "uses u for velocity and q for the advected field", "fixes the time step at \(dt)", "cites \(p.refs) works and three of them define the reference scene"],
                ["which we attach as a page reference", "so it is retained as an unresolved detail", "and is mapped onto the shared scene schema", "and is recorded verbatim", "with \(p.eqs) equations parsed in total", "before extraction continues", ""],
            ],
            "build": [
                ["The \(meth) implementation", "The \(meth) port", "The clean checkout", "The pressure solve", "The inner loop of \(meth)", "Boundary handling", "The solver kernel"],
                ["keeps the staggered grid layout from the paper", "uses a preconditioned conjugate gradient with tolerance 1e-6", "is vectorized and seeded with 1337", "follows page \(page) with free slip walls and one ghost layer", "runs at \(dx) by \(dx) with time step \(dt)", "takes its inputs from the shared reference scene \(sc)", "is reproducible from the pinned lockfile"],
                ["so every rerun is bit for bit identical", "as stated in section \(sec)", "and builds without warnings", "before it is handed to review", "in the notation of the paper", "and keeps the cfl below one", ""],
            ],
            "review": [
                ["Comparing \(meth) against reference scene \(sc)", "Against the shared scene \(sc)", "On the \(dx) by \(dx) grid", "After \(steps) steps", "For \(p.id)", "Across two refinements"],
                ["the relative residual is \(res)", "the max abs difference is \(toExp(p.residual * 2.2, 1))", "mass drift stays under \(rv1)", "the measured convergence order is \(rv2)", "energy decays by \(rv3) percent", "the cfl number peaks at \(cfl)", "the stability bound \(DATA.EQUATIONS[2].1) holds at every step"],
                ["which is inside the reported error band", "consistent with figure \(fig)", "so the check passes", "matching the plot on page \(page)", "and the wake region carries most of the difference", "with no drift between reruns", ""],
            ],
            "UI": [
                ["Rendering", "Exporting", "Laying out", "Annotating", "Publishing"],
                ["the difference field for scene \(sc)", "the comparison sheet for \(p.id)", "scene thumbnails side by side", "\(eq.0.lowercased()) next to the page \(page) excerpt", "the residual history for \(p.id)"],
                ["with the shared colour scale", "with page references attached", "for the review packet", "at the same input for both methods", ""],
            ],
        ]
        let ANY = [
            "\(p.id) is at stage \(p.status) and its \(p.eqs) equations are tracked against the \(meth) reference",
            "the shared scene \(sc) fixes the inputs so any difference comes from the method itself",
            "page \(page) is linked next to each number so a reviewer can check the source directly",
            "residual history for \(p.id) has been flat for the last \(40 + (p.i % 9) * 10) steps so the solver has converged",
            "nothing in \(p.id) is tuned by hand and every constant is either quoted from the paper or flagged",
            "the run is deterministic so a second checkout reproduces \(p.id) to the last digit",
            "\(p.figs) reference figures are matched one to one against renders of the clean checkout",
        ]
        if r() < 0.2 {
            var s = ANY[deal("any", ANY.count)]
            if recent.contains(s) { s = ANY[deal("any", ANY.count)] }
            recent.append(s); if recent.count > 16 { recent.removeFirst() }
            return s
        }
        let g = G[role] ?? G["read"]!, key = "g:" + role
        var a = deal(key + ":a", g[0].count)
        if lastOpen == key + String(a) { a = deal(key + ":a", g[0].count) }
        lastOpen = key + String(a)
        let b = deal(key + ":b", g[1].count), c = g[2][deal(key + ":c", g[2].count)]
        return "\(g[0][a]) \(g[1][b])\(c.isEmpty ? "" : " " + c)"
    }
    private func tkProse() -> String { let c = CLAUSES; let s = c[wcur % c.count]; wcur += 1; return s }
    private func dxCells(_ p: Paper) -> String { grp(Double(p.eqs * 8) * Double(p.eqs * 8)) }
    private func tkTool(_ role: String, _ p: Paper) -> (String, String) {
        let meth = DATA.METHODS[p.method], code = DATA.CODE
        let fl = { (v: Double) in Int(v.rounded(.down)) }
        let g1 = 2 + fl(r() * 9), g2 = 1 + fl(r() * 4)
        let b1 = PL.toFixed(1 + r() * 9, 1)
        let e1 = 8 + fl(r() * 60), e2 = fl(r() * 30)
        let w1 = 12 + fl(r() * 30)
        let cd = code[fl(r() * Double(code.count))].components(separatedBy: "(")[0].trimmingCharacters(in: .whitespaces), ok = PL.toFixed(0.1 + r() * 2, 2)
        let tst = rpick(["mass", "stability", "convergence", "boundary"]), np = 6 + fl(r() * 30), ts = PL.toFixed(0.3 + r() * 3, 2)
        let dl = toExp(p.residual * (1 + r()), 1)
        let res = rpick(["1024×512", "2048×1024", "960×540"]), kb = 80 + fl(r() * 400)
        let pg = 2 + fl(r() * 5)
        let T2: [String: [(String, String)]] = [
            "read": [
                ("Read(papers/\(p.arxiv).pdf)", "\(p.pages) pages · \(p.eqs) equations · \(p.figs) figures"),
                ("Grep(\"boundary\", papers/\(p.arxiv).pdf)", "\(g1) matches on \(g2) pages"),
                ("WebFetch(arxiv.org/abs/\(p.arxiv))", "\(p.venue) \(p.year) · \(p.refs) references"),
            ],
            "build": [
                ("Bash(python -m \(meth).build --seed 1337)", "built in \(b1)s · 0 warnings"),
                ("Edit(\(meth)/solver.py)", "+\(e1) −\(e2) lines"),
                ("Write(\(meth)/scene_\(PL.pad(p.scene + 1)).toml)", "\(w1) keys · shared inputs"),
                ("Bash(\(cd) --dry-run)", "ok · \(ok)s"),
            ],
            "review": [
                ("Bash(pytest -q tests/test_\(tst).py)", "\(np) passed in \(ts)s"),
                ("Bash(python compare.py --scene \(PL.pad(p.scene + 1)) --ref)", "max |Δ| \(dl) · \(dxCells(p)) cells"),
            ],
            "UI": [
                ("Write(figures/\(p.id.lowercased())_diff.png)", "\(res) · \(kb) KB"),
                ("Write(review/\(p.id.lowercased())_sheet.pdf)", "\(pg) pages · \(p.figs) panels"),
            ],
        ]
        let arr = T2[role] ?? T2["read"]!
        return arr[deal("t:" + role, arr.count)]
    }
    private func tkEnq(_ str: String, _ k: Int, _ paper: Int, _ cost: Double) {
        let parts = str.split(separator: " ").map(String.init)
        for (i, s) in parts.enumerated() { queue.append(TkQ(s: s, k: k, p: paper, first: i == 0, end: i == parts.count - 1, cost: cost)) }
    }
    private var qEmpty: Bool { qHead >= queue.count }
    private func qShift() -> TkQ {
        let q = queue[qHead]; qHead += 1
        if qHead > 256 { queue.removeFirst(qHead); qHead = 0 }
        return q
    }
    private func tkRefill() {
        let sim = PL.sim!
        if let h = pendHdr, sinceHdr >= 2 {
            pendHdr = nil; ctxH = h; sinceHdr = 0; reqs += 1
            let p = sim.papers[h.paper]
            tkEnq("▸ \(p.id) · \(h.role) · agent \(PL.pad(h.agent + 1))", 1, h.paper, 0.25)
            return
        }
        if !pendOut.isEmpty && sinceHdr >= 1 {
            let o = pendOut.removeFirst(), p = sim.papers[o.paper]
            tkEnq("● compare_reference(\(p.id))", 2, o.paper, 0.3)
            tkEnq(o.result == "match" ? "└ match · residual \(toExp(p.residual, 1))" : "└ further review · residual \(toExp(p.residual, 1))", o.result == "match" ? 3 : 4, o.paper, 0.3)
            sinceTool = 0
            return
        }
        let role = ctxH?.role ?? "read", p = tkPaper(), x = r()
        if x < 0.16 && sinceTool >= 2 {
            let (call, res) = tkTool(role, p)
            tkEnq("● " + call, 2, p.i, 0.3)
            tkEnq("└ " + res, 3, p.i, 0.3)
            sinceTool = 0
        } else if x < 0.29 { tkEnq(sentence(tkProse()), 0, p.i, 1) }
        else { tkEnq(sentence(tkSentence(role, p)), 0, p.i, 1) }
        sinceHdr += 1; sinceTool += 1
    }
    private func tkLay(_ it: TkItem) {
        if cols == 0 { return }
        let sl = it.s.utf16.count
        it.d = sl > cols ? it.s.slice(0, cols - 1) + "…" : it.s
        it.dLen = it.d.utf16.count
        var ln = lines.last
        let isBrk = it.k != 0 && it.first
        if ln == nil || brk || (isBrk && ln!.len > 0) || ln!.len + (ln!.len > 0 ? 1 : 0) + it.dLen > cols { ln = TkLine(); lines.append(ln!) }
        brk = false
        let col = ln!.len > 0 ? ln!.len + 1 : 0
        ln!.items.append((it, col))
        ln!.len = col + it.dLen
        if it.k != 0 && it.end { brk = true }
    }
    private func tkRelayout() {
        lines.removeAll(keepingCapacity: true); brk = false
        for it in items { tkLay(it) }
        nLines = lines.count; scroll = 0
    }
    private func tkEmit(_ q: TkQ, _ t: Double) {
        let it = TkItem(q.s, q.k, q.p, q.first, q.end, t, uptime())
        items.append(it)
        tkLay(it)
        if items.count > 900 { items.removeFirst(300); tkRelayout() }
        if lines.count > 600 { lines.removeFirst(lines.count - 400) }
    }
    func setup(_ api: PanelAPI) {
        XH.install()
        TokensPanel.shared = self
        cv = api.canvas()
        api.expandedMetaSize = 10; api.expandedFootSize = 10; api.expandedFootGap = 10
        let sim = PL.sim!, M = sim.model
        reqs = Int(jsRound(M.total / 14300))
        ttft = M.ttft; ctxPrev = M.ctxUsed
        let w = sim.agents.first { $0.state == "working" } ?? sim.agents[0]
        let a0 = sim.agents[(w.i + 5) % 12]
        pendHdr = TkHdr(agent: a0.i, paper: ((w.paper + 23) % 64 + 64) % 64, role: a0.role)
        // pre-roll so the transcript is already mid-flight at boot (ends on the agent that is working now)
        let t0 = PL.time.t, NP = 460, u0 = uptime()
        for k in 0..<NP {
            if qEmpty {
                // let a few earlier requests "arrive" during the pre-roll so the transcript has structure
                if k > 0 && k % 48 == 0 {
                    let lastOne = k + 48 >= NP
                    let a = lastOne ? w : sim.agents[((k / 48) * 5 + w.i) % 12]
                    pendHdr = TkHdr(agent: a.i, paper: a.paper >= 0 ? a.paper : (k * 7) % 64, role: a.role)
                }
                tkRefill()
            }
            let q = qShift()
            items.append(TkItem(q.s, q.k, q.p, q.first, q.end, t0 - Double(NP - k) * 0.1, u0 - Double(NP - k) * 0.1))
        }
        for a in sim.agents where a.state != "idle" && a.paper >= 0 {
            let back = a.progress * (a.dur != 0 ? a.dur : 4)
            reqLog.append(TkReq(t: t0 - back, u: u0 - back, agent: a.i, paper: a.paper, role: a.role, tok0: a.tokens - a.progress * 4000, tok: 0, ttft: M.ttft * (0.8 + 0.45 * r()), done: false, ok: true))
        }
        reqLog.sort { $0.t < $1.t }
        let S = sim.series.tps
        hist = Series(240, 0)
        let mean = S.mean(), base = mean != 0 ? mean : M.tps
        for k in 0..<240 {
            let kk = Double(k)
            hist.push(max(0, base * (1 + 0.28 * noise1(kk * 0.11, 901) + 0.1 * noise1(kk * 0.7, 902)) * (1 - exp(-(240 - kk) / 12)) + M.tps * exp(-(240 - kk) / 12)))
        }
        PL.bus.on(.dispatch) { [weak self] d in
            guard let s = self, d.paper >= 0 else { return }
            s.pendHdr = TkHdr(agent: d.agent, paper: d.paper, role: d.role)
            let a: Agent? = d.agent >= 0 && d.agent < PL.sim.agents.count ? PL.sim.agents[d.agent] : nil
            s.reqLog.append(TkReq(t: PL.time.t, u: uptime(), agent: d.agent, paper: d.paper, role: d.role, tok0: a?.tokens ?? 0, tok: 0, ttft: s.ttft * (0.8 + 0.45 * s.r()), done: false, ok: true))
            if s.reqLog.count > 40 { s.reqLog.removeFirst() }
        }
        PL.bus.on(.complete) { [weak self] d in
            guard let s = self else { return }
            for k in stride(from: s.reqLog.count - 1, through: 0, by: -1) where s.reqLog[k].agent == d.agent && !s.reqLog[k].done {
                s.reqLog[k].done = true; s.reqLog[k].ok = d.ok
                if d.agent >= 0 && d.agent < PL.sim.agents.count { s.reqLog[k].tok = PL.sim.agents[d.agent].tokens - s.reqLog[k].tok0 }
                break
            }
        }
        PL.bus.on(.outcome) { [weak self] d in guard let s = self, d.paper >= 0 else { return }; s.pendOut.append((d.paper, d.result)); if s.pendOut.count > 2 { s.pendOut.removeFirst() } }
        tkText(api)
    }
    private func tkUpdate(_ dt: Double, _ rdt: Double) {
        let sim = PL.sim!, M = sim.model
        if dt > 0 {
            let rate = clamp(M.tps / 1300, 2.2, 14)
            acc = min(acc + dt * rate, 3)
            var guardN = 0
            while acc >= 1 && guardN < 24 {
                guardN += 1
                if qEmpty { tkRefill() }
                let q = qShift()
                tkEmit(q, PL.time.t)
                acc -= q.cost
            }
            let busy = Double(busyCount()) / 12
            ttft = damp(ttft, M.ttft * (0.72 + 0.6 * busy) * (1 + 0.16 * noise1(sim.t * 0.35, 903)), 1.5, dt)
            if M.ctxUsed < ctxPrev - 20000 { compactT = PL.time.t; compactN += 1 }
            ctxPrev = M.ctxUsed
            histAcc += dt
            while histAcc >= 0.5 { histAcc -= 0.5; hist.push(M.tps) }
        }
        scroll = damp(scroll, 0, 9, rdt)
        if scroll < 0.05 { scroll = 0 }
    }
    private func tkText(_ api: PanelAPI) {
        let M = PL.sim.model
        fitMeta(api, [[V(M.name), SEP, V(String(Int(jsRound(M.ctxMax / 1000)))), P("k ctx")], [V(M.name)], [V(M.name.replacingOccurrences(of: "claude-", with: ""))]])
        let tot: [TextRun] = [K("Σ"), P(" "), V(PL.si(M.total, 2)), P(" tok")], cost: [TextRun] = [V("$" + PL.toFixed(M.cost, 2))]
        let inf: [TextRun] = [K("busy"), P(" "), V(String(busyCount())), K("/12")] // BUSY = dispatching + working (shared vocabulary)
        fitFoot(api, [tot + [SEP] + cost + [SEP] + inf + [SEP, V(grp(Double(reqs))), P(" "), K("req")], tot + [SEP] + cost + [SEP] + inf, tot + [SEP] + cost, tot])
    }
    private let cF8 = Color(hex: "#f8f8f8")
    private func tkStream(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ fsz: Double, _ lh: Double, _ ex: Bool) {
        let C = PL.C
        if fs != fsz { fs = fsz; cw = tw(ctx, "0000000000", fsz, 400) / 10 }
        let ncols = max(8, Int(((w - (ex ? 66 : 0)) / cw).rounded(.down)))
        if ncols != cols { cols = ncols; tkRelayout() }
        if lines.count > nLines { scroll = min(scroll + Double(lines.count - nLines) * lh, lh * 2.5) }
        nLines = lines.count
        let x0 = x + (ex ? 66 : 0)
        let nVis = Int((h / lh).rounded(.up)) + 2
        let first = max(0, lines.count - nVis)
        // newest prose word + prose ranks
        var visWords = 0
        if first < lines.count { for li in first..<lines.count { for e in lines[li].items where e.it.k == 0 { visWords += 1 } } }
        let tnow = PL.time.t, sel = PL.selected()
        ctx.save()
        ctx.beginPath(); ctx.rect(x - 2, y, w + 4, h); ctx.clip()
        ctx.textAlign = .left
        var rank = 0, lastX = x0, lastY = y + h - lh * 0.35
        let fRegular = PL.font(fsz, 400), fBold = PL.font(fsz, 700)
        let rankN = ex ? 22.0 : 12.0
        var li = lines.count - 1
        while li >= first {
            let ln = lines[li]
            let b = lines.count - 1 - li
            let by = y + h - lh * 0.35 - Double(b) * lh + scroll
            if by < y - 2 { break }
            let topFade = clamp((by - y - fsz * 0.9) / (lh * 1.2), 0, 1)
            if topFade <= 0.01 { li -= 1; continue }
            if li == lines.count - 1 { lastX = x0 + Double(ln.len) * cw; lastY = by }
            var e = ln.items.count - 1
            while e >= 0 {
                let (it, col) = ln.items[e]
                e -= 1
                let age = tnow - it.t
                var a = (0.4 + 0.6 * clamp(age / 0.09)) * topFade
                var color: Color, font = fRegular
                if it.k == 0 {
                    let f = visWords > 1 ? Double(rank) / Double(visWords - 1) : 0
                    let gl = 0.93 - 0.62 * pow(f, 0.6)
                    let lavT = pow(clamp(1 - age / 0.55), 2) * 0.8
                    color = lavT > 0.02 ? greyMix(gl, C.lav, lavT) : PL.grey(gl)
                    if rank == 0 { font = fBold; color = lavT > 0.02 ? greyMix(0.98, C.lav, lavT * 0.45) : cF8; a = topFade }
                    if Double(rank) < rankN && it.dLen > 1 {
                        // tokenizer view: one hairline per subword token under the newest words
                        if it.tk == nil { it.tk = tkSplit(it.d) }
                        var c0 = 0
                        ctx.fillStyle = C.lav
                        ctx.globalAlpha = 0.5 * (1 - Double(rank) / rankN) * a
                        for sg in it.tk! { ctx.fillRect(x0 + Double(col + c0) * cw + 0.5, by + 2, Double(sg) * cw - 1.5, 1); c0 += sg }
                    }
                    rank += 1
                } else if it.k == 1 {
                    color = it.p == sel ? C.pink : C.lav; font = fBold
                    a *= 0.95
                } else if it.k == 2 {
                    color = it.s == "●" ? C.green : C.fg2
                    if it.s == "●" { font = fBold }
                } else {
                    color = it.s == "└" ? C.faint : it.k == 3 ? C.green : C.pink
                    if it.s != "└" { a *= 0.82 }
                }
                if it.k != 0 && rank > 0 { a *= clamp(1 - (Double(rank) / Double(max(1, visWords))) * 0.6, 0.35, 1) }
                // paper focus: with a paper selected anywhere, the transcript keeps its lines and dims everyone else's
                if sel >= 0 && it.p != sel { a *= 0.38 }
                ctx.globalAlpha = a
                ctx.font = font
                ctx.fillStyle = color
                ctx.fillText(it.d, x0 + Double(col) * cw, by)
            }
            if ex, let hd = ln.items.first?.it, hd.k == 1 && hd.first {
                ctx.globalAlpha = topFade
                T(ctx, PL.hhmmss(hd.u), x, by, fsz - 2, 400, C.faint) // header UPTIME clock
            }
            li -= 1
        }
        ctx.globalAlpha = 1
        // caret
        let on = PL.time.real.truncatingRemainder(dividingBy: 1) < 0.55
        ctx.fillStyle = C.lav
        ctx.globalAlpha = on ? 0.9 : 0.18
        ctx.fillRect(lastX + cw * 0.45, lastY - fsz * 0.78, max(2, cw * 0.7), fsz * 0.98)
        ctx.globalAlpha = 1
        ctx.restore()
    }
    private func tkCtxBar(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        let M = PL.sim.model, C = PL.C
        let used = M.ctxUsed / M.ctxMax
        let cached = used * M.cacheHit
        let flash = clamp(1 - (PL.time.t - compactT) / 2.5)
        segBar(ctx, x, y, w, h, used, col: { i, n in (Double(i) + 0.5) / Double(n) < cached ? C.lav : cSegOn })
        if flash > 0 { ctx.globalAlpha = flash * 0.5; ctx.fillStyle = C.amber; ctx.fillRect(x, y + h + 1, w, 1); ctx.globalAlpha = 1 }
    }
    private let c2a = Color(hex: "#2a2a2a"), cLavFill = Color(r255: 186, g255: 180, b255: 236, a: 0.08)
    private func tkDraw(_ api: PanelAPI) {
        let ctx = cv.ctx, W = cv.w, H = cv.h, C = PL.C, M = PL.sim.model
        DPRc = cv.dpr
        ctx.clearRect(0, 0, W, H)
        ctx.textBaseline = .alphabetic
        if W < 70 || H < 40 { return }
        if api.expanded { tkExpanded(ctx, W, H); return }
        let S = PL.sim.series.tps, n = min(S.count, S.n)
        var mxv = 0.0, mn = 1e12
        for k in 0..<n { let v = S.last(k); if v > mxv { mxv = v }; if v < mn { mn = v } }
        // auto-range (≥ 2k tok/s span) so the trace shows the texture of the last 6 s
        let span = max(2000, (mxv - mn) * 1.4), mid = (mxv + mn) / 2
        if hi == 0 || hi == 1 { lo = mid - span / 2; hi = mid + span / 2 }
        // eased per real second
        lo = damp(lo, max(0, mid - span / 2), 2, rdt); hi = damp(hi, mid + span / 2, 2, rdt)
        let wide = W >= H * 1.5
        let L0 = wide ? jsRound(W * 0.44) : W
        // ---- tokens / s
        L(ctx, "TOKENS / S", 0, 6.5, 6.5)
        let size = jsRound(clamp(min(H * 0.19, W * 0.085), 12, 20))
        let yb = 8 + jsRound(size * 0.82)
        // readouts re-formatted only when the shown digits change (tok/s is quantised to the 0.1k it prints)
        let bw = big(ctx, M.tps >= 1000 && M.tps < 1e6 ? mfn(8, jsRound(M.tps / 100), SIK) : mfn(12, M.tps, SI1), "", 0, yb, size)
        let sx = bw + 8, sw = L0 - sx
        if sw > 20 {
            let m = min(n, Int((sw * 1.5).rounded(.down)))
            ctx.fillStyle = c26; ctx.fillRect(sx, yb, sw, 1)
            // sub-sample scroll (30 Hz samples, drawn every display frame)
            let pts = sPts(m, S, S.n - m, sx, yb - size * 0.75, sw - 2, size * 0.75 - 1, lo, hi, m, tpsFrac)
            sStroke(ctx, pts, C.lav, 1, cLavFill, yb)
            endDot(ctx, pts, cF4)
            xhDraw("tokens", ctx, sx + sw - 2, ((sw - 2) / Double(max(1, m - 1))) * 30, yb - size * 0.75, yb, sx) // 30 Hz samples
        }
        // ---- context / cache / ttft block
        let rx = wide ? L0 + 12 : 0, rw = W - rx
        let ry = wide ? 0 : yb + 7
        let compact = PL.time.t - compactT < 3
        L(ctx, compact ? "COMPACTED" : "CONTEXT", rx, ry + 6.5, 6.5, compact ? C.amber : C.dim)
        let cs = mfn(9, jsRound(M.ctxUsed / 100)) { PL.toFixed($0 / 10, 1) + "k" }, ms = mfn(10, jsRound(M.ctxMax / 1000)) { " / \(Int($0))k" }
        T(ctx, ms, rx + rw, ry + 6.5, 7, 400, C.dim, .right)
        T(ctx, cs, rx + rw - tw(ctx, ms, 7, 400), ry + 6.5, 7.5, 500, C.fg, .right)
        tkCtxBar(ctx, rx, ry + 10, rw, 4)
        let r3 = ry + 23
        L(ctx, "CACHE", rx, r3, 6.5)
        T(ctx, pct100(M.cacheHit), rx + tw(ctx, "CACHE", 6.5, 500) + 8, r3, 7.5, 500, C.lav)
        let tts = mfn(11, jsRound(ttft)) { "\(Int($0))ms" }
        T(ctx, tts, rx + rw, r3, 7.5, 500, C.fg, .right)
        L(ctx, "TTFT", rx + rw - tw(ctx, tts, 7.5, 500) - 5, r3, 6.5, C.dim, .right)
        // ---- transcript
        let top = SN((wide ? max(yb, r3) : r3) + 5)
        dotted(ctx, 0, W, top, c2a, 1, 2)
        tkStream(ctx, 0, top + 2, W, H - top - 2, 8.5, 11.5, false)
    }
    /* ---- expanded tokens, assembled from blocks (landscape: left column + transcript; portrait: stacked) */
    private func tkxHead(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ chartH: Double) -> Double {
        let C = PL.C, M = PL.sim.model, X = x + w
        L(ctx, "TOKENS / S", x, y + 10, 10)
        let bs: Double = w < 330 ? 40 : 48
        let bw = big(ctx, PL.si(M.tps, 2), "tok/s", x, y + 58, bs)
        // Σ / cost sit right of the big readout only when both fit; else the long cost drops, else they move below it
        let sig = "Σ \(PL.si(M.total, 2))", costL = "$\(PL.toFixed(M.cost, 2)) · $\(PL.toFixed(M.tps * 0.000015 * 60, 2))/min", costS = "$\(PL.toFixed(M.cost, 2))"
        let room = X - (x + bw + 14)
        var dy = 0.0
        if tw(ctx, sig, 13, 500) <= room && tw(ctx, costS, 10.5, 400) <= room {
            T(ctx, sig, X, y + 30, 13, 500, C.fg2, .right)
            T(ctx, tw(ctx, costL, 10.5, 400) <= room ? costL : costS, X, y + 50, 10.5, 400, C.dim, .right)
        } else {
            let line = "\(sig) tok · \(tw(ctx, "\(sig) tok · \(costL)", 10.5, 400) <= w ? costL : costS)"
            T(ctx, line, x, y + 78, 10.5, 400, C.fg2)
            dy = 18
        }
        let hn = hist.n
        var hmx = 1000.0; for k in 0..<hn { hmx = max(hmx, hist.get(k)) }
        let hiv = ((hmx * 1.15) / 5000).rounded(.up) * 5000
        var ticks: [Double] = []; var tv = 0.0; while tv <= hiv { ticks.append(tv); tv += hiv / 4 }
        let Pp = chartFrame(ctx, R4(x: x, y: y + 80 + dy, w: w, h: chartH), CF(title: "THROUGHPUT · 2 min", right: "tok/s", lo: 0, hi: hiv, ticks: ticks, tickS: ticks.map { PL.si($0, 0) }, xl: [(0, "−120s"), (0.5, "−60s"), (1, "now")]))
        let fr = clamp(histAcc / 0.5)
        let pts = sPts(hn, hist, 0, Pp.x, Pp.y, Pp.w, Pp.h, 0, hiv, hn, fr)
        ctx.save(); ctx.beginPath(); ctx.rect(Pp.x + 1, Pp.y - 2, Pp.w, Pp.h + 3); ctx.clip()
        sStroke(ctx, pts, C.lav, 1.25, cLavFill, Pp.y + Pp.h)
        ctx.restore(); endDot(ctx, pts, cF4, 3)
        // crosshair: one sample per 0.5 s
        let step = Pp.w / Double(hn - 1)
        if mx >= Pp.x && mx <= Pp.x + Pp.w && my >= Pp.y && my <= Pp.y + Pp.h {
            let k = Int(clamp(jsRound(Double(hn - 1) - fr - (Pp.x + Pp.w - mx) / step), 0, Double(hn - 1)))
            let xx = SN(Pp.x + Pp.w - (Double(hn - 1 - k) + fr) * step), v = hist.get(k)
            let a = (Double(hn - 1 - k) + fr) * 0.5
            xh = a
            ctx.fillStyle = cXhOwn; ctx.fillRect(xx, Pp.y, 1, Pp.h)
            let s2 = "\(PL.si(v, 1)) tok/s  −\(PL.toFixed(a, 1))s", w2 = tw(ctx, s2, 9, 700) + 8, bx = clamp(xx + 6, Pp.x, Pp.x + Pp.w - w2)
            ctx.fillStyle = cTipBg; ctx.fillRect(bx, Pp.y + 2, w2, 14)
            T(ctx, s2, bx + 4, Pp.y + 12, 9, 700, cF4)
        } else { xhDraw("tokens", ctx, Pp.x + Pp.w, step * 2, Pp.y, Pp.y + Pp.h, Pp.x) }
        return y + 80 + dy + chartH
    }
    private func tkxAgents(_ ctx: Ctx, _ x: Double, _ y0: Double, _ w: Double, _ rowH: Double, _ ncol: Int) -> Double {
        let C = PL.C
        L(ctx, "AGENT STREAMS", x, y0, 9.5)
        let fl = inFlight(), bz = busyCount()
        T(ctx, w >= 300 ? "\(bz)/12 busy · \(fl) in flight" : "\(bz)/12 busy", x + w, y0, 9.5, 400, C.dim, .right)
        let y = y0 + 18
        let per = (12 + ncol - 1) / ncol, gap = 28.0, cwid = (w - gap * Double(ncol - 1)) / Double(ncol)
        for a in PL.sim.agents {
            let c = a.i / per, cx = x + Double(c) * (cwid + gap), X = cx + cwid
            let yy = y + Double(a.i % per) * rowH
            T(ctx, a.id, cx, yy, 9.5, 400, C.faint)
            T(ctx, a.role, cx + 22, yy, 9.5, 400, a.color)
            let bx = cx + 74, bwid = cwid - 74 - 92
            ctx.fillStyle = c1b; ctx.fillRect(bx, yy - 7, bwid, 6)
            ctx.fillStyle = a.color; ctx.globalAlpha = a.state == "working" ? 0.9 : 0.35
            ctx.fillRect(bx, yy - 7, max(1, bwid * clamp(a.rate / 2600)), 6)
            ctx.globalAlpha = 1
            T(ctx, PL.si(a.rate, 1) + "/s", X - 40, yy, 9.5, 500, a.state == "working" ? C.fg : C.dim, .right)
            T(ctx, a.state == "working" ? "work" : a.state == "dispatch" ? "disp" : a.state, X, yy, 9, 400, a.state == "dispatch" ? C.pink : a.state == "working" ? C.fg2 : C.faint, .right)
        }
        return y + Double(per) * rowH
    }
    private let c8a = Color(hex: "#8a8a8a")
    private func tkxContext(_ ctx: Ctx, _ x: Double, _ y0: Double, _ w: Double, _ H: Double) -> Double {
        let C = PL.C, M = PL.sim.model, X = x + w
        var y = y0
        L(ctx, "CONTEXT WINDOW", x, y, 9.5)
        T(ctx, "\(grp(M.ctxUsed)) / \(grp(M.ctxMax))", X, y, 10, 500, C.fg, .right)
        y += 8
        let used = M.ctxUsed / M.ctxMax, sys = 9200 / M.ctxMax, cached = max(0, used * M.cacheHit - sys)
        ctx.fillStyle = c1b; ctx.fillRect(x, y, w, 10)
        let parts: [(String, Double, Color)] = [("system", sys, c8a), ("cached", cached, C.lav), ("fresh", max(0, used - sys - cached), cE0)]
        var xx = x
        for (_, f, c) in parts { let ww = f * w; ctx.fillStyle = c; ctx.fillRect(SN(xx), y, max(0, SN(xx + ww) - SN(xx) - 1), 10); xx += ww }
        if PL.time.t - compactT < 2.5 { ctx.globalAlpha = clamp(1 - (PL.time.t - compactT) / 2.5); ctx.fillStyle = C.amber; ctx.fillRect(x, y + 12, w, 1); ctx.globalAlpha = 1 }
        y += 24
        var lx = x
        for (k, f, c) in parts + [("free", 1 - used, c1b)] {
            let s = "\(k) \(PL.si(f * M.ctxMax, 1))", sw = tw(ctx, s, 9, 400)
            if lx + 10 + sw > X + 2 { lx = x; y += 14 }
            ctx.fillStyle = c; ctx.fillRect(lx, y - 6, 6, 6)
            if k == "free" { ctx.strokeStyle = c3a; ctx.lineWidth = 1; ctx.strokeRect(lx + 0.5, y - 5.5, 5, 5) }
            T(ctx, s, lx + 10, y, 9, 400, C.dim)
            lx += sw + 22
        }
        y += 22
        let kv: [(String, String, Color)] = [
            ("CACHE HIT", "\(Int(jsRound(M.cacheHit * 100))) %", C.lav), ("TTFT", "\(Int(jsRound(ttft))) ms", C.fg),
            ("REQUESTS", grp(Double(reqs)), C.fg2), ("COMPACTIONS", String(compactN), compactN > 0 ? C.amber : C.fg2),
            ("AVG OUT", grp(M.total / Double(max(1, reqs))) + " tok", C.fg2), ("FREE", grp(M.ctxMax - M.ctxUsed), C.fg2),
        ]
        for i in 0..<kv.count {
            let cx = x + Double(i % 2) * (w / 2 + 8), cy = y + Double(i / 2) * 17
            if cy > H - 4 { break }
            L(ctx, kv[i].0, cx, cy, 8.5)
            T(ctx, kv[i].1, cx + w / 2 - 8, cy, 10, 500, kv[i].2, .right)
        }
        return y + 3 * 17
    }
    private let c22 = Color(hex: "#222222"), cSelRow = Color(r255: 233, g255: 165, b255: 176, a: 0.08)
    private func tkxRequests(_ ctx: Ctx, _ tx: Double, _ ry0: Double, _ w: Double, _ H: Double) {
        let C = PL.C, X = tx + w, sim = PL.sim!
        var ry = ry0
        ctx.fillStyle = c26; ctx.fillRect(tx, ry - 12, w, 1)
        L(ctx, "RECENT REQUESTS", tx, ry + 4, 10)
        T(ctx, "\(grp(Double(reqs))) total", X, ry + 4, 9.5, 400, C.faint, .right)
        ry += 24
        // column set by width: TIME / ROLE / TITLE drop out as it narrows (phone keeps agent, paper, ttft, tokens, status)
        let narrow = w < 420
        let cTime: Double? = narrow ? nil : tx
        let cAgent = narrow ? tx : tx + 74, cRole = narrow ? tx + 24 : tx + 116, cPaper = narrow ? tx + 72 : tx + 180
        let cTitle: Double? = narrow ? nil : tx + 236
        let cTtft = narrow ? X - 122 : X - 170, cOut = narrow ? X - 62 : X - 92, cSt = X
        let showT = !narrow && X - 170 - 60 - (tx + 236) >= 90
        if let ct = cTime { L(ctx, "TIME", ct, ry, 8.5, C.dim) }
        L(ctx, narrow ? "AG" : "AGENT", cAgent, ry, 8.5, C.dim)
        L(ctx, "ROLE", cRole, ry, 8.5, C.dim)
        L(ctx, "PAPER", cPaper, ry, 8.5, C.dim)
        if let ct = cTitle, showT { L(ctx, "TITLE", ct, ry, 8.5, C.dim) }
        L(ctx, "TTFT", cTtft, ry, 8.5, C.dim, .right); L(ctx, "OUT TOK", cOut, ry, 8.5, C.dim, .right); L(ctx, "STATUS", cSt, ry, 8.5, C.dim, .right)
        ctx.fillStyle = c22; ctx.fillRect(tx, ry + 5, w, 1)
        ry += 19
        let rows = max(0, Int(((H - ry + 12) / 16).rounded(.down)))
        let sel = PL.selected()
        var k = reqLog.count - 1
        let stop = max(0, reqLog.count - rows)
        while k >= stop {
            let q = reqLog[k]; k -= 1
            let a: Agent? = q.agent >= 0 && q.agent < sim.agents.count ? sim.agents[q.agent] : nil
            let p: Paper? = q.paper >= 0 && q.paper < sim.papers.count ? sim.papers[q.paper] : nil
            let tok = q.done ? q.tok : (a != nil ? a!.tokens - q.tok0 : 0)
            let live = !q.done
            if q.paper == sel { ctx.fillStyle = cSelRow; ctx.fillRect(tx, ry - 11, w, 15); ctx.fillStyle = C.pink; ctx.fillRect(tx, ry - 11, 1, 15) }
            if let ct = cTime { T(ctx, PL.hhmmss(q.u), ct, ry, 9.5, 400, C.faint) }
            T(ctx, PL.pad(q.agent + 1), cAgent, ry, 9.5, 400, C.fg2)
            T(ctx, q.role, cRole, ry, 9.5, 400, DATA.ROLE_COLOR[q.role] ?? C.fg2)
            T(ctx, p?.id ?? "—", cPaper, ry, 9.5, 500, q.paper == sel ? C.pink : C.fg)
            if showT, let ct = cTitle {
                let s2 = ellip(ctx, p?.title ?? "", PL.font(9.5, 400), cTtft - 60 - ct, 4)
                T(ctx, s2, ct, ry, 9.5, 400, C.dim)
            }
            T(ctx, "\(Int(jsRound(q.ttft))) ms", cTtft, ry, 9.5, 400, C.fg2, .right)
            T(ctx, grp(max(0, tok)), cOut, ry, 9.5, 500, live ? cF4 : C.fg2, .right)
            T(ctx, live ? "streaming" : q.ok ? "done" : "flagged", cSt, ry, 9.5, live ? 500 : 400, live ? C.lav : q.ok ? C.green : C.pink, .right)
            ry += 16
            if ry > H + 2 { break }
        }
    }
    private func tkxTranscript(_ ctx: Ctx, _ tx: Double, _ y: Double, _ w: Double, _ h: Double) {
        let C = PL.C
        L(ctx, "TRANSCRIPT · LIVE", tx, y + 10, 10)
        if w > 560 { T(ctx, "newest token bright · subword boundaries underlined", tx + w, y + 10, 9.5, 400, C.faint, .right) }
        dotted(ctx, tx, tx + w, y + 20, c2a, 1, 2)
        tkStream(ctx, tx, y + 26, w, h - 26, 12, 18, true)
    }
    private func tkExpanded(_ ctx: Ctx, _ W: Double, _ H: Double) {
        if W >= 880 && W >= H * 1.05 {
            let LW = jsRound(clamp(W * 0.3, 300, 420))
            var y = tkxHead(ctx, 0, 0, LW, 150) + 38
            let rowH = clamp((H - y - 18 - 190) / 12, 12, 17)
            y = tkxAgents(ctx, 0, y, LW, rowH, 1) + 18
            _ = tkxContext(ctx, 0, y, LW, H)
            let tx = LW + 48, reqH = jsRound(clamp(H * 0.26, 120, 220))
            tkxTranscript(ctx, tx, 0, W - tx, H - reqH - 18)
            tkxRequests(ctx, tx, H - reqH, W - tx, H)
        } else if W < 560 {
            // phone: head, context, agent streams, transcript, recent requests, all full width
            var y = tkxHead(ctx, 0, 0, W, 96) + 30
            y = tkxContext(ctx, 0, y, W, H) + 12
            y = tkxAgents(ctx, 0, y, W, 15, 1) + 16
            var reqH = jsRound(clamp(H * 0.2, 110, 200))
            if H - reqH - 18 - y < 110 { reqH = 0 }
            tkxTranscript(ctx, 0, y, W, H - (reqH > 0 ? reqH + 18 : 0) - y)
            if reqH > 0 { tkxRequests(ctx, 0, H - reqH, W, H) }
        } else {
            let half = jsRound((W - 32) / 2)
            let b1 = tkxHead(ctx, 0, 0, half, 130)
            _ = tkxContext(ctx, half + 32, 10, W - half - 32, H)
            var y = b1 + 34
            y = tkxAgents(ctx, 0, y, W, 16, W >= 560 ? 2 : 1) + 18
            var reqH = jsRound(clamp(H * 0.24, 120, 230))
            if H - reqH - 18 - y < 120 { reqH = 0 } // short box: the transcript wins
            tkxTranscript(ctx, 0, y, W, H - (reqH > 0 ? reqH + 18 : 0) - y)
            if reqH > 0 { tkxRequests(ctx, 0, H - reqH, W, H) }
        }
    }
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let tr = nowS(), rd = min(0.1, max(0, tr - (last != 0 ? last : tr))); last = tr
        let sim = PL.sim!, tps = sim.series.tps
        if tps.i != tpsI { tpsI = tps.i; tpsPushT = sim.t }
        tpsFrac = clamp((sim.t - tpsPushT) * 30, 0, 1)
        rdt = rd
        tkUpdate(dt, rd)
        xh = nil
        tkDraw(api)
        tt += rd
        if tt > 0.25 { tt = 0; tkText(api) } // DOM after canvas
        xhEmit("tokens", xh)
    }
    func expand(_ on: Bool, _ api: PanelAPI) { cols = 0; tkText(api); api.invalidate() }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move, .down: mx = e.x; my = e.y
        case .leave: mx = -1; my = -1
        default: break
        }
    }
}

// ================================================================ ATTENTION
private let HTYPES = [["previous", "local", "positional", "local", "previous"], ["induction", "local", "copy", "stripe", "induction"], ["sink", "broad", "retrieval", "sink", "stripe"]]
private final class HeadInfo {
    var type = "", seed = 0, band = 2.6, w = 1.2, off = 0.0, sinkS = 0.0, temp = 1.0
    var stripes: [(c: Int, s: Double)] = []
}
private let HLS: [String] = (0..<144).map { hl($0 / 12, $0 % 12) }   // 'L01·H01' head labels, built once
private let LPAD: [String] = (0..<12).map { "L" + PL.pad($0 + 1) }
private let HPAD: [String] = (0..<12).map { "H" + PL.pad($0 + 1) }
private let fx2: (Double) -> String = { PL.toFixed($0, 2) }

final class AttentionPanel: Panel {
    var fps: Double { 30 }
    private var cv: Canvas!
    private var mx = -1.0, my = -1.0, hov = -1, pin = -1, cur = -1, bx = 0.0, by = 0.0, inited = false
    private var pat = [Double](repeating: 0, count: 256), prev = [Double](repeating: 0, count: 256), blend = 1.0, ent = 0.0, sink = 0.0, pmax = 1.0
    private var info: [HeadInfo] = []
    private var lh: [Series] = []
    private var tick = -1, pushT = 0.0, last = 0.0
    private var txt = false, tt = 0.0, type = "", smn = 0.0, smx = 0.0, sInit = false
    /* scratch for headPattern (reused) */
    private var HP_ROW = [Double](repeating: 0, count: 16), HP_SC = [Int](repeating: 0, count: 8), HP_SS = [Double](repeating: 0, count: 8)
    private var hpEnt = 0.0, hpSink = 0.0, hpPmax = 0.0, hpType = ""
    private var heatGeo: (x: Double, y: Double, p: Double)? = nil
    private var order = Array(0..<144)
    private var typeCounts: [(String, Int)] = []
    private var dist = [Double](repeating: 0, count: 16)
    private var toks = [String](repeating: "·", count: 16)
    private var items: [(String, String, Color)] = [("TYPE", "", .white), ("ENTROPY", "", .white), ("SINK", "", .white), ("PEAK", "", .white)]

    private func headInfo(_ l: Int, _ h: Int) -> HeadInfo {
        let k = l * 12 + h
        if k < info.count { return info[k] }
        let r = PL.mulberry32(UInt32(0xa77e0 + l * 131 + h * 17))
        let grpI = l < 4 ? 0 : l < 8 ? 1 : 2
        let I = HeadInfo()
        I.type = HTYPES[grpI][Int((r() * 5).rounded(.down))]
        I.seed = 1200 + k
        I.sinkS = 0.5 + 0.6 * r()
        I.temp = 1
        let ns = 1 + Int((r() * 3).rounded(.down))
        for _ in 0..<ns { let c = 1 + Int((r() * 12).rounded(.down)); I.stripes.append((c, 0.6 + 1.0 * r())) }
        switch I.type {
        case "previous": I.off = 1; I.w = 0.45; I.band = 3.6
        case "local": I.w = 1.1 + 1.3 * r(); I.band = 2.4
        case "positional": I.w = 0.55; I.band = 2.0; I.stripes.append((2, 1.6))
        case "induction": I.off = Double(3 + Int((r() * 4).rounded(.down))); I.w = 0.5; I.band = 3.2; I.sinkS += 0.4
        case "copy": I.w = 0.4; I.band = 3.8
        case "stripe": I.band = 1.2; I.w = 1; for i in 0..<I.stripes.count { I.stripes[i].s += 1.2 }
        case "sink": I.band = 1.0; I.w = 1.6; I.sinkS = 3.4
        case "broad": I.band = 0.7; I.w = 5; I.temp = 1.7
        case "retrieval": I.band = 0.8; I.w = 1.2; for i in 0..<I.stripes.count { I.stripes[i].s += 1.8 }
        default: break
        }
        info.append(I)
        return I
    }
    /** 16 x 16 causal attention pattern for head (l,h) at sim time t; rows softmax over j <= i */
    private func headPattern(_ l: Int, _ h: Int, _ t: Double) {
        let I = headInfo(l, h), sd = I.seed
        let w = I.w * (1 + 0.25 * noise1(t * 0.13, sd + 1))
        let temp = I.temp * (1 + 0.12 * noise1(t * 0.11, sd + 2))
        let ns = min(8, I.stripes.count)
        for k in 0..<ns {
            let st = I.stripes[k]
            HP_SC[k] = Int(clamp(jsRound(Double(st.c) + 1.6 * noise1(t * 0.06 + Double(k) * 7.1, sd + 3)), 0, 15))
            HP_SS[k] = st.s * (0.75 + 0.25 * noise1(t * 0.5 + Double(k), sd + 4))
        }
        var en = 0.0, sk = 0.0, pm = 0.0
        let band = I.band, off = I.off, sinkS = I.sinkS, w2 = 2 * w * w
        for i in 0..<16 {
            var mxv = -1e9
            for j in 0...i {
                let d = Double(i - j) - off
                var lg = band * exp(-(d * d) / w2)
                if j == 0 { lg += sinkS }
                for k in 0..<ns where j == HP_SC[k] { lg += HP_SS[k] }
                lg += 0.4 * noise1(t * 0.35 + Double(i) * 0.91 + Double(j) * 1.37, sd + 5)
                lg /= temp
                HP_ROW[j] = lg; if lg > mxv { mxv = lg }
            }
            var sum = 0.0
            for j in 0...i { HP_ROW[j] = exp(HP_ROW[j] - mxv); sum += HP_ROW[j] }
            for j in 0..<16 {
                let p = j <= i ? HP_ROW[j] / sum : -1
                pat[i * 16 + j] = p
                if p > 0 { en -= p * log(p); if i >= 3 && p > pm { pm = p } }
            }
            sk += HP_ROW[0] / sum
        }
        hpEnt = en / 16; hpSink = sk / 16; hpPmax = max(pm, 0.05); hpType = I.type
    }
    func setup(_ api: PanelAPI) {
        XH.install()
        // every head's descriptor up front
        for l in 0..<12 { for h in 0..<12 { _ = headInfo(l, h) } }
        var cnt: [String: Int] = [:], ord: [String] = []
        for k in 0..<144 { let t = info[k].type; if cnt[t] == nil { ord.append(t) }; cnt[t, default: 0] += 1 }
        typeCounts = ord.map { ($0, cnt[$0]!) }.enumerated().sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }.map { $0.element }
        cv = api.canvas()
        api.expandedMetaSize = 10; api.expandedFootSize = 10; api.expandedFootGap = 10
        // layer x time history (4 Hz, 24 s): run the sim's own attention process forward from the current state
        // with a seeded stream, then play it backwards in time, so the backfill ends exactly at the current state.
        let A = PL.sim.attn, r = PL.mulberry32(0xa77e5)
        var v = A.v.map { Float($0) }, tg = A.tgt.map { Float($0) }
        let e = Float(exp(-2.4 * 0.25))
        var means: [[Double]] = []
        for _ in 0..<96 {
            var row = [Double](repeating: 0, count: 12)
            for l in 0..<12 { var s: Float = 0; for h in 0..<12 { s += v[l * 12 + h] }; row[l] = Double(Float(s / 12)) }
            means.append(row)
            for i in 0..<144 { if r() < 0.12 { tg[i] = Float(pow(r(), 2.6)) }; v[i] = tg[i] + (v[i] - tg[i]) * e }
            if r() < 0.1 { tg[Int((r() * 144).rounded(.down))] = 1 }
        }
        for l in 0..<12 {
            let s = Series(96, 0)
            for k in stride(from: 95, through: 0, by: -1) { s.push(means[k][l]) }
            lh.append(s)
        }
        tick = PL.sim.tick; pushT = PL.sim.t
        atText(api)
    }
    private func atUpdate(_ dt: Double, _ rdt: Double) {
        let sim = PL.sim!, A = sim.attn
        if dt > 0 { for k in 0..<144 { A.v[k] = damp(A.v[k], A.tgt[k], 2.4, dt) } }
        if sim.tick != tick {
            let m = Int(clamp(Double(sim.tick - tick), 1, 96))
            for l in 0..<12 {
                var s = 0.0; for h in 0..<12 { s += A.v[l * 12 + h] }
                for _ in 0..<m { lh[l].push(s / 12) }
            }
            tick = sim.tick; pushT = sim.t
            txt = true // written after the canvas pass
        }
        let f = A.focus
        let focus = pin >= 0 ? pin : hov >= 0 ? hov : f.l * 12 + f.h
        if focus != cur {
            prev = pat; blend = cur < 0 ? 1 : 0; cur = focus
            if !inited { bx = Double(focus % 12); by = Double(focus / 12); inited = true }
        }
        headPattern(focus / 12, focus % 12, sim.t)
        ent = hpEnt; sink = hpSink; pmax = damp(pmax, hpPmax, 4, rdt); type = hpType
        blend = min(1, blend + rdt / 0.35)
        bx = damp(bx, Double(focus % 12), 14, rdt); by = damp(by, Double(focus / 12), 14, rdt)
    }
    private func atText(_ api: PanelAPI) {
        let A = PL.sim.attn
        var act = 0; for k in 0..<144 where A.v[k] > 0.5 { act += 1 }
        fitMeta(api, [[V(String(act)), K("/144 active")], [V(String(act)), K("/144")]])
        let f = cur >= 0 ? cur : A.focus.l * 12 + A.focus.h
        let I = headInfo(f / 12, f % 12)
        let e2 = PL.toFixed(ent, 2), sk = "\(Int(jsRound(sink * 100)))%"
        fitFoot(api, [
            [K("entropy"), P(" "), V(e2), P(" "), K("nats"), SEP, K("sink"), P(" "), V(sk), SEP, K("type"), P(" "), V(I.type), SEP, V("12L × 12H")],
            [K("entropy"), P(" "), V(e2), SEP, K("sink"), P(" "), V(sk), SEP, K("type"), P(" "), V(I.type)],
            [K("H"), P(" "), V(e2), SEP, K("sink"), P(" "), V(sk), SEP, K("type"), P(" "), V(I.type)],
            [K("H"), P(" "), V(e2), SEP, K("sink"), P(" "), V(sk)],
        ])
    }
    private let cHeatHi = Color(0, 0, 0, 0.7), cHeatLo = Color(1, 1, 1, 0.32)
    /** heatmap of sim.attn.v at (x,y) with pitch p; returns hovered index */
    private func atHeat(_ ctx: Ctx, _ x: Double, _ y: Double, _ p: Double, _ gap: Double, _ ex: Bool) -> Int {
        let A = PL.sim.attn
        heatGeo = (x, y, p)
        var hv = -1
        for l in 0..<12 {
            for h in 0..<12 {
                let k = l * 12 + h, v = A.v[k]
                let x0 = SN(x + Double(h) * p), y0 = SN(y + Double(l) * p), w = SN(x + Double(h) * p + p - gap) - x0, hh = SN(y + Double(l) * p + p - gap) - y0
                ctx.fillStyle = gcol(0.03 + 0.97 * pow(v, 0.85))
                ctx.fillRect(x0, y0, max(1, w), max(1, hh))
                if ex && p >= 24 { T(ctx, NUM100[max(0, min(100, Int(jsRound(v * 100))))], x0 + w / 2, y0 + hh / 2 + 3.5, 9, 500, v > 0.55 ? cHeatHi : cHeatLo, .center) }
                if mx >= x0 && mx < x0 + p && my >= y0 && my < y0 + p { hv = k }
            }
        }
        return hv
    }
    /** head under (px, py) in the last drawn heat map (the same test as atHeat) */
    private func heatHit(_ px: Double, _ py: Double) -> Int {
        guard let g = heatGeo else { return -1 }
        for l in 0..<12 { for h in 0..<12 {
            let x0 = SN(g.x + Double(h) * g.p), y0 = SN(g.y + Double(l) * g.p)
            if px >= x0 && px < x0 + g.p && py >= y0 && py < y0 + g.p { return l * 12 + h }
        } }
        return -1
    }
    private func atFocus(_ ctx: Ctx, _ x: Double, _ y: Double, _ p: Double, _ gap: Double, _ col: Color) -> (fx: Double, fy: Double, s: Double) {
        let fx = x + bx * p, fy = y + by * p, s = p - gap
        brackets(ctx, SN(fx - 2), SN(fy - 2), SN(s + 4), SN(s + 4), max(2, jsRound(p * 0.38)), col)
        // row / column guides: hairlines just outside the grid, the length of one cell
        ctx.globalAlpha = 0.7
        ctx.fillStyle = col
        ctx.fillRect(SN(x - 3), SN(fy), 1, max(1, SN(s)))
        ctx.fillRect(SN(fx), SN(y - 3), max(1, SN(s)), 1)
        ctx.globalAlpha = 1
        return (fx, fy, s)
    }
    private func atPattern(_ ctx: Ctx, _ x: Double, _ y: Double, _ q: Double) -> Int {
        let C = PL.C, b = blend
        let inv = 1 / pow(pmax, 0.55)
        var hv = -1
        let g1: Double = q >= 4 ? 1 : 0
        for i in 0..<16 {
            for j in 0..<16 {
                let x0 = SN(x + Double(j) * q), y0 = SN(y + Double(i) * q), w = SN(x + Double(j) * q + q - g1) - x0, hh = SN(y + Double(i) * q + q - g1) - y0
                if j > i {
                    // causal mask: masked keys as faint dots
                    ctx.fillStyle = c1c
                    ctx.fillRect(SN(x0 + w / 2 - 0.5), SN(y0 + hh / 2 - 0.5), 1, 1)
                    continue
                }
                let pv = pat[i * 16 + j], pp = prev[i * 16 + j]
                let v = lerp(pp > 0 ? pp : 0, pv, b)
                let d = clamp(pow(max(0, v), 0.55) * inv)
                ctx.fillStyle = gcol(0.04 + 0.96 * d)
                ctx.fillRect(x0, y0, max(1, w), max(1, hh))
                if mx >= x0 && mx < x0 + q && my >= y0 && my < y0 + q { hv = i * 16 + j }
            }
        }
        // argmax per query row: a tiny pink tick on the strongest key
        if q >= 4 {
            ctx.fillStyle = C.pink
            for i in 1..<16 {
                var bj = 0, bv = -1.0
                for j in 0...i where pat[i * 16 + j] > bv { bv = pat[i * 16 + j]; bj = j }
                ctx.globalAlpha = 0.85
                ctx.fillRect(SN(x + Double(bj) * q), SN(y + Double(i) * q + q - 1 - g1), max(1, SN(q - 1)), 1)
            }
            ctx.globalAlpha = 1
        }
        if hv >= 0 {
            let i = hv >> 4, j = hv & 15
            ctx.strokeStyle = cPanelHov; ctx.lineWidth = 1
            ctx.strokeRect(SN(x + Double(j) * q) - 1.5, SN(y + Double(i) * q) - 1.5, SN(q) + 2, SN(q) + 2)
        }
        return hv
    }
    /** last 16 prose words of the token stream (cross-link: the pattern is over the live transcript) */
    private func atTokens() {
        var n = 0
        if let tk = TokensPanel.shared {
            var k = tk.items.count - 1
            while k >= 0 && n < 16 { if tk.items[k].k == 0 { toks[15 - n] = tk.items[k].s; n += 1 }; k -= 1 }
        }
        // fewer than 16 words: '·' padding in front (out.reverse() of the web build)
        if n < 16 { for i in 0..<(16 - n) { toks[i] = "·" } }
    }
    private let cSel = Color(hex: "#5a5a5a"), cSel2 = Color(hex: "#5e5e5e")
    private func atDraw(_ api: PanelAPI) {
        let ctx = cv.ctx, W = cv.w, H = cv.h, C = PL.C, A = PL.sim.attn
        DPRc = cv.dpr
        ctx.clearRect(0, 0, W, H)
        ctx.textBaseline = .alphabetic
        heatGeo = nil
        if W < 80 || H < 24 { return }
        if api.expanded { atExpanded(ctx, W, H); return }
        // short rails: no axis row, the two grids use the full height and the readouts become one line each;
        // taller: axis labels on top, two-line readouts, layer × time strip
        let short = H < 72
        let top: Double = short ? 0 : 11, gut: Double = short ? 0 : 14, marg = 9.0, gap: Double = short ? 8 : 12
        let readW = W >= 200 ? jsRound(clamp(W * 0.24, 58, 78)) : 0
        var S = min(H - top, (W - gut - marg - gap - (readW > 0 ? readW + 8 : 0)) / 2)
        S = S.rounded(.down)
        let p = S / 12, q = S / 16
        let hx = gut, hy = top, px = gut + S + marg + gap, py = top
        if !short {
            for l in [0, 5, 11] { T(ctx, NUM100[l + 1], gut - 4, hy + Double(l) * p + p / 2 + 2.5, 7, 400, C.faint, .right) }
            L(ctx, "HEAD", hx, 7, 7, C.faint)
            for h in [5, 11] { T(ctx, NUM100[h + 1], hx + Double(h) * p + p / 2, 7, 7, 400, C.faint, .center) }
        }
        hov = atHeat(ctx, hx, hy, p, p >= 6 ? 1 : 0.5, false)
        // layer marginals (mean activity per layer)
        for l in 0..<12 {
            var m = 0.0; for h in 0..<12 { m += A.v[l * 12 + h] }; m /= 12
            ctx.fillStyle = l == cur / 12 ? cE8 : cSel
            ctx.fillRect(SN(hx + S + 3), SN(hy + Double(l) * p + p * 0.3), max(1, SN(m * (marg - 3))), max(1, SN(p * 0.4)))
        }
        let fcol = pin >= 0 ? cF4 : C.pink
        let F = atFocus(ctx, hx, hy, p, p >= 6 ? 1 : 0.5, fcol)
        // leader: focused head -> its pattern
        do {
            let yL = SN(clamp(F.fy + F.s / 2, py + 2, py + S - 2))
            ctx.globalAlpha = 0.55; ctx.fillStyle = fcol
            let x0 = SN(F.fx + F.s + 3), xm = SN(hx + S + marg + 2)
            if xm > x0 { dotted(ctx, x0, xm, SN(F.fy + F.s / 2), fcol, 1, 2) }
            ctx.fillRect(xm, min(yL, SN(F.fy + F.s / 2)), 1, abs(yL - SN(F.fy + F.s / 2)) + 1)
            ctx.fillRect(xm, yL, px - 3 - xm, 1)
            ctx.globalAlpha = 1
        }
        // pattern
        let ph = atPattern(ctx, px, py, q)
        let fl = cur / 12, fh = cur % 12
        if !short {
            if ph >= 0 {
                let i = ph >> 4, j = ph & 15, v = pat[ph]
                T(ctx, "q\(PL.pad(i))→k\(PL.pad(j))", px, 7, 7, 700, cF4)
                T(ctx, PL.toFixed(v, 2), px + S, 7, 7, 500, C.fg2, .right)
            } else {
                T(ctx, HLS[fl * 12 + fh], px, 7, 7.5, 700, fcol)
                if S >= 64 { T(ctx, mfn(13, A.v[cur], fx2), px + S, 7, 7, 500, C.fg2, .right) }
            }
        }
        // readout column (row arrays reused; value strings re-formatted only when they change)
        if readW > 0 {
            let rx = px + S + 9, rw = W - rx
            var top2 = 0; for k in 1..<144 where A.v[k] > A.v[top2] { top2 = k }
            items[0].1 = type; items[0].2 = C.fg
            items[1].1 = mfn(14, ent, fx2); items[1].2 = C.fg2
            items[2].1 = pct100(sink); items[2].2 = C.fg2
            if pin >= 0 { items[3] = ("PINNED", "click ✕", cF4) }
            else if hov >= 0 { items[3] = ("PREVIEW", "click pin", C.fg2) }
            else { items[3] = ("PEAK", HLS[top2], C.fg2) }
            if short {
                // focused head first (it replaces the label row above the pattern), then one line per readout
                let first: (String, String, Color) = ph >= 0 ? ("q\(PL.pad(ph >> 4))→k\(PL.pad(ph & 15))", PL.toFixed(pat[ph], 2), cF4) : (HLS[fl * 12 + fh], mfn(13, A.v[cur], fx2), fcol)
                let rows = [first, items[0], items[1], items[2]]
                let pitch = max(10, min(13, H / Double(rows.count)))
                for i in 0..<rows.count {
                    let yy = jsRound(pitch * Double(i) + pitch * 0.5 + 3)
                    if yy > H { break }
                    if i == 0 { T(ctx, rows[0].0, rx, yy, 7.5, 700, rows[0].2); T(ctx, rows[0].1, W, yy, 7, 500, C.fg2, .right); continue }
                    L(ctx, rows[i].0 == "ENTROPY" && rw < 74 ? "ENT" : rows[i].0, rx, yy, 7, C.dim)
                    T(ctx, rows[i].1, W, yy, 7.5, 500, rows[i].2, .right)
                }
            } else {
                let pitch = min(22, S / 4)
                let two = pitch >= 17 // label above value, else label + value on one line
                for i in 0..<items.count {
                    let yy = py + Double(i) * pitch
                    if yy + (two ? 15 : 8) > H { break }
                    let lc = i == 3 && pin >= 0 ? cBd : C.dim
                    var s2 = items[i].1
                    if two {
                        L(ctx, items[i].0, rx, yy + 7, 7, lc)
                        while s2.count > 2 && tw(ctx, s2, 7, 500) > rw { s2 = String(s2.dropLast()) }   // measured at the label font
                        T(ctx, s2, rx, yy + 16, 7.5, 500, items[i].2)
                    } else {
                        L(ctx, items[i].0 == "ENTROPY" ? "ENT" : items[i].0, rx, yy + 8, 7, lc)
                        T(ctx, s2, W, yy + 8, 7.5, 500, items[i].2, .right)
                    }
                }
            }
        }
        // tall: layer x time strip under the grids
        let sy = top + S + 14, shh = H - sy
        if shh >= 30 {
            L(ctx, "LAYER × TIME · 24 s", 0, sy + 1, 7)
            atStrip(ctx, gut, sy + 5, W - gut, shh - 5)
        }
    }
    private func atStrip(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        let n = 96, rh = h / 12, cw = w / Double(n - 1)
        let frac = clamp((PL.sim.t - pushT) / 0.25, 0, 1)
        // contrast-stretch over the visible window (eased so the scale never jumps)
        var mn = 1.0, mxv = 0.0
        for l in 0..<12 { for k in 0..<n { let v = lh[l].get(k); if v < mn { mn = v }; if v > mxv { mxv = v } } }
        if !sInit { sInit = true; smn = mn; smx = mxv }
        smn = lerp(smn, mn, 0.05); smx = lerp(smx, mxv, 0.05)
        let lo = smn, inv = 1 / max(0.05, smx - smn)
        ctx.save(); ctx.beginPath(); ctx.rect(x, y, w, h); ctx.clip()
        for l in 0..<12 {
            let s = lh[l]
            let y0 = SN(y + Double(l) * rh), y1 = SN(y + Double(l + 1) * rh) - (rh >= 3 ? 1 : 0)
            for k in 0..<n {
                let x0 = SN(x + w - (Double(n - 1 - k) + frac) * cw), x1 = SN(x + w - (Double(n - 2 - k) + frac) * cw)
                ctx.fillStyle = gcol(0.04 + 0.86 * pow(clamp((s.get(k) - lo) * inv), 1.3))
                ctx.fillRect(x0, y0, max(0.5, x1 - x0 - (cw >= 3 ? 1 : 0)), max(0.5, y1 - y0))
            }
        }
        ctx.restore()
        let fl = cur / 12
        ctx.fillStyle = PL.C.pink; ctx.fillRect(SN(x - 4), SN(y + Double(fl) * rh + rh / 2 - 0.5), 2, 1)
        xhDraw("attention", ctx, x + w, cw * 4, y, y + h, x) // one column per 0.25 s tick
    }
    private func atTopHeads(_ ctx: Ctx, _ lx: Double, _ y0: Double, _ listW: Double, _ bot: Double, _ fcol: Color) -> Double {
        let C = PL.C, A = PL.sim.attn, X = lx + listW
        var y = y0
        L(ctx, "TOP HEADS", lx, y + 10, 10)
        for k in 0..<144 { order[k] = k }
        order.sort { A.v[$0] > A.v[$1] }
        y += 34
        L(ctx, "HEAD", lx, y, 8.5); L(ctx, "TYPE", lx + 64, y, 8.5); L(ctx, "ACT", X, y, 8.5, C.dim, .right)
        ctx.fillStyle = c26; ctx.fillRect(lx, y + 5, listW, 1)
        y += 19
        var r = 0
        while r < 14 && y < bot {
            let k = order[r], v = A.v[k], I = info[k], isF = k == cur
            T(ctx, HLS[k], lx, y, 9.5, isF ? 700 : 400, isF ? fcol : C.fg2)
            T(ctx, I.type, lx + 64, y, 9.5, 400, C.dim)
            let bx = lx + 140, bw = listW - 140 - 40
            ctx.fillStyle = c1c; ctx.fillRect(bx, y - 7, bw, 6)
            ctx.fillStyle = isF ? fcol : cCf; ctx.fillRect(bx, y - 7, max(1, bw * v), 6)
            T(ctx, PL.toFixed(v, 2), X, y, 9.5, 500, C.fg, .right)
            y += 17; r += 1
        }
        return y
    }
    private let c4a = Color(hex: "#4a4a4a")
    private func atTypes(_ ctx: Ctx, _ lx: Double, _ y0: Double, _ w: Double, _ bot: Double, _ fcol: Color) {
        let C = PL.C, X = lx + w
        var y = y0
        if y > bot - 30 { return }
        L(ctx, "HEAD TYPES", lx, y, 9); y += 16
        for (t, c) in typeCounts {
            if y > bot { break }
            T(ctx, t, lx, y, 9.5, 400, t == type ? cF4 : C.dim)
            ctx.fillStyle = t == type ? fcol : c4a; ctx.fillRect(lx + 90, y - 6, min(Double(c) * 3, w - 120), 5)
            T(ctx, String(c), X, y, 9.5, 400, C.fg2, .right)
            y += 14
        }
    }
    private func atDistance(_ ctx: Ctx, _ px: Double, _ y0: Double, _ PS: Double, _ y1: Double, _ fcol: Color) {
        let C = PL.C
        if y1 - y0 < 34 { return }
        var hm = 0.0
        for d in 0..<16 {
            var s = 0.0; for i in d..<16 { s += max(0, pat[i * 16 + i - d]) }
            dist[d] = s / Double(16 - d); if dist[d] > hm { hm = dist[d] }
        }
        L(ctx, "MASS BY DISTANCE  i − j", px, y0, 8.5)
        let by0 = y0 + 8, bh = y1 - by0 - 12, bw = PS / 16
        var pk = 0; for d in 1..<16 where dist[d] > dist[pk] { pk = d }
        for d in 0..<16 {
            let h = (dist[d] / (hm != 0 ? hm : 1)) * bh
            ctx.fillStyle = d == pk ? fcol : c8a
            ctx.fillRect(SN(px + Double(d) * bw), SN(by0 + bh - h), max(1, SN(bw - 2)), max(1, SN(h)))
        }
        ctx.fillStyle = c33; ctx.fillRect(px, SN(by0 + bh) + 1, PS, 1)
        for d in [0, 5, 10, 15] { T(ctx, String(d), px + Double(d) * bw + bw / 2 - 1, by0 + bh + 11, 8.5, 400, C.faint, .center) }
    }
    private let c8a = Color(hex: "#8a8a8a")
    /** rotated key labels under the pattern */
    private func keyLabel(_ ctx: Ctx, _ s: String, _ x: Double, _ y: Double, _ size: Double) {
        ctx.save(); ctx.translate(x, y); ctx.rotate(Double.pi / 2)
        T(ctx, s, 0, 0, max(7, size), 400, PL.C.dim); ctx.restore()
    }
    private func trunc(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) : s }
    /** phone-width expanded attention: heat map, pattern (with token labels), readouts, top heads and the
     *  layer × time strip stacked at full width */
    private func atExpandedPhone(_ ctx: Ctx, _ W: Double, _ H: Double) {
        let C = PL.C, A = PL.sim.attn
        let stripH = jsRound(clamp(H * 0.14, 70, 130))
        let hx = 30.0, hy = 34.0
        let p = min((W - hx - 36) / 12, (H * 0.27) / 12).rounded(.down)
        let S = 12 * p
        L(ctx, "LAYER × HEAD · MEAN ACTIVATION", 0, 10, 9.5)
        for i in 0..<12 {
            if p >= 17 || i % 2 == 0 { T(ctx, p >= 17 ? HPAD[i] : String(i + 1), hx + Double(i) * p + (p - 1) / 2, hy - 7, 8.5, 400, C.faint, .center) }
            if p >= 11 || i % 2 == 0 { T(ctx, LPAD[i], hx - 5, hy + Double(i) * p + p / 2 + 3, 8.5, 400, C.faint, .right) }
        }
        hov = atHeat(ctx, hx, hy, p, p >= 8 ? 2 : 1, true)
        for l in 0..<12 {
            var m = 0.0; for h in 0..<12 { m += A.v[l * 12 + h] }; m /= 12
            ctx.fillStyle = l == cur / 12 ? cE8 : cSel2
            ctx.fillRect(hx + S + 5, SN(hy + Double(l) * p + p * 0.32), max(1, m * 28), max(2, SN(p * 0.34)))
        }
        let fcol = pin >= 0 ? cF4 : C.pink
        _ = atFocus(ctx, hx, hy, p, p >= 8 ? 2 : 1, fcol)
        // pattern over the last 16 words of the live transcript
        atTokens()
        let fl = cur / 12, fh = cur % 12
        let ly = hy + S + 26
        T(ctx, HLS[cur], 0, ly, 11, 700, fcol)
        T(ctx, "\(type) · \(PL.toFixed(A.v[cur], 2))", tw(ctx, HLS[fl * 12 + fh], 11, 700) + 10, ly, 10, 400, C.fg2)
        let px = 64.0, py = ly + 12
        let q = min((W - px - 4) / 16, (H - stripH - 40 - py - 110) / 16).rounded(.down)
        let PS = 16 * q, lfs = min(8.5, q * 0.72), every = lfs >= 7 ? 1 : 2
        for i in stride(from: 0, to: 16, by: every) { T(ctx, trunc(toks[i], 9), px - 5, py + Double(i) * q + q / 2 + 3, max(7, lfs), 400, i == 15 ? cF4 : C.dim, .right) }
        for j in stride(from: 0, to: 16, by: every) { keyLabel(ctx, trunc(toks[j], 8), px + Double(j) * q + q / 2 + 3, py + PS + 5, lfs) }
        let ph = atPattern(ctx, px, py, q)
        var y = py + PS + 58
        if ph >= 0 { T(ctx, "q \(toks[ph >> 4]) → k \(toks[ph & 15])  \(PL.toFixed(pat[ph], 3))", 0, y, 10, 700, cF4) }
        else { T(ctx, "entropy \(PL.toFixed(ent, 2)) nats · sink \(Int(jsRound(sink * 100)))%\(pin >= 0 ? " · pinned" : "")", 0, y, 9.5, 400, C.dim) }
        y += 18
        let room = H - stripH - 34 - y
        if room > 150 { _ = atTopHeads(ctx, 0, y, W, H - stripH - 34, fcol) }
        else if room >= 46 { atDistance(ctx, 0, y + 6, W, min(y + 6 + 110, H - stripH - 30), fcol) }
        let sy = H - stripH
        L(ctx, "LAYER ACTIVITY × TIME · 24 s", 0, sy - 10, 9.5)
        let stepL = (stripH - 16) / 12 >= 9 ? 1 : 2
        for l in stride(from: 0, to: 12, by: stepL) { T(ctx, LPAD[l], 24, sy + (Double(l) + 0.5) * (stripH - 16) / 12 + 3, 8.5, 400, l == fl ? fcol : C.faint, .right) }
        atStrip(ctx, 30, sy, W - 30, stripH - 16)
        for s2 in [0.0, 12, 24] { T(ctx, s2 > 0 ? "−\(Int(s2))s" : "now", clamp(W - (s2 / 24) * (W - 30), 44, W - 12), H - 2, 8.5, 400, C.faint, .center) }
    }
    private func atExpanded(_ ctx: Ctx, _ W: Double, _ H: Double) {
        let C = PL.C, A = PL.sim.attn
        if W < 560 { atExpandedPhone(ctx, W, H); return }
        let portrait = W < 880 || W < H * 1.05
        let stripH = jsRound(portrait ? clamp(H * 0.17, 100, 180) : clamp(H * 0.24, 110, 210))
        let topH = H - stripH - 40
        let listW = portrait ? 0 : jsRound(clamp(W * 0.22, 240, 330))
        // heat pitch p and pattern pitch q = 0.75 p give two squares of equal size
        let p = portrait
            ? min((W - 30 - 54 - 74 - 4) / 24, (H * 0.34) / 12).rounded(.down)
            : min((topH - 60) / 12, (W - listW - 40 - 30 - 54 - 60 - 90) / 24).rounded(.down)
        let q = p * 0.75
        let S = 12 * p, PS = 16 * q
        let hx = 30.0, hy = 40.0
        L(ctx, "LAYER × HEAD · MEAN ACTIVATION", 0, 10, 10)
        for i in 0..<12 {
            T(ctx, HPAD[i], hx + Double(i) * p + (p - 1) / 2, hy - 8, 8.5, 400, C.faint, .center)
            T(ctx, LPAD[i], hx - 6, hy + Double(i) * p + p / 2 + 3, 8.5, 400, C.faint, .right)
        }
        hov = atHeat(ctx, hx, hy, p, 2, true)
        // marginals: layer means (right), head means (below)
        for l in 0..<12 {
            var m = 0.0; for h in 0..<12 { m += A.v[l * 12 + h] }; m /= 12
            ctx.fillStyle = l == cur / 12 ? cE8 : cSel2
            ctx.fillRect(hx + S + 6, SN(hy + Double(l) * p + p * 0.32), max(1, m * 40), max(2, SN(p * 0.34)))
        }
        for h in 0..<12 {
            var m = 0.0; for l in 0..<12 { m += A.v[l * 12 + h] }; m /= 12
            ctx.fillStyle = h == cur % 12 ? cE8 : cSel2
            ctx.fillRect(SN(hx + Double(h) * p + p * 0.32), hy + S + 6, max(2, SN(p * 0.34)), max(1, m * 34))
        }
        let fcol = pin >= 0 ? cF4 : C.pink
        let F = atFocus(ctx, hx, hy, p, 2, fcol)
        // pattern with token labels (the last 16 words of the live transcript)
        let px = hx + S + 54 + 74, py = hy
        atTokens()
        T(ctx, HLS[cur], px, 10, 11, 700, fcol)
        T(ctx, "\(type) · \(PL.toFixed(A.v[cur], 2))", px + tw(ctx, HLS[cur], 11, 700) + 10, 10, 10, 400, C.fg2)
        if PS > 300 { T(ctx, "query ↓ · key →", px + PS, 10, 9, 400, C.faint, .right) }
        let lfs = min(8.5, q * 0.7), every = lfs >= 7 ? 1 : 2
        for i in stride(from: 0, to: 16, by: every) { T(ctx, trunc(toks[i], 10), px - 6, py + Double(i) * q + q / 2 + 3, max(7, lfs), 400, i == 15 ? cF4 : C.dim, .right) }
        for j in stride(from: 0, to: 16, by: every) { keyLabel(ctx, trunc(toks[j], 9), px + Double(j) * q + q / 2 + 3, py + PS + 6, lfs) }
        do {
            let yL = clamp(F.fy + F.s / 2, py + 4, py + PS - 4), xm = hx + S + 54
            ctx.globalAlpha = 0.5; ctx.fillStyle = fcol
            dotted(ctx, SN(F.fx + F.s + 4), xm, SN(F.fy + F.s / 2), fcol, 1, 2)
            ctx.fillRect(SN(xm), SN(min(yL, F.fy + F.s / 2)), 1, abs(yL - (F.fy + F.s / 2)) + 1)
            dotted(ctx, SN(xm), px - 66, SN(yL), fcol, 1, 2)
            ctx.globalAlpha = 1
        }
        let ph = atPattern(ctx, px, py, q)
        let sy0 = py + PS + 74
        if ph >= 0 { T(ctx, "q \(toks[ph >> 4]) → k \(toks[ph & 15])  \(PL.toFixed(pat[ph], 3))", px, sy0, 10, 700, cF4) }
        else {
            let room = (portrait ? W : W - listW - 24) - px
            let long = "entropy \(PL.toFixed(ent, 2)) nats · sink \(Int(jsRound(sink * 100)))% · \(pin >= 0 ? "pinned (click to release)" : "hover a head to preview · click to pin")"
            T(ctx, tw(ctx, long, 9.5, 400) <= room ? long : "entropy \(PL.toFixed(ent, 2)) · sink \(Int(jsRound(sink * 100)))%\(pin >= 0 ? " · pinned" : "")", px, sy0, 9.5, 400, C.dim)
        }
        if !portrait {
            atDistance(ctx, px, py + PS + 100, PS, H - stripH - 30, fcol)
            atTypes(ctx, W - listW, atTopHeads(ctx, W - listW, 0, listW, topH, fcol) + 10, listW, topH, fcol)
        } else {
            // portrait: distance histogram under the heat map, then top heads | head types
            let dy = hy + S + 74
            let dh = clamp(topH - dy - 300, 50, 120)
            atDistance(ctx, hx, dy, S, dy + dh, fcol)
            let ry = max(dy + dh + 24, sy0 + 30)
            let lw = jsRound(W * 0.56)
            _ = atTopHeads(ctx, 0, ry, lw, topH, fcol)
            atTypes(ctx, lw + 32, ry + 10, W - lw - 32, topH, fcol)
        }
        // layer x time strip
        let sy = H - stripH
        L(ctx, "LAYER ACTIVITY × TIME · 24 s", 0, sy - 10, 10)
        for l in 0..<12 { T(ctx, LPAD[l], 24, sy + (Double(l) + 0.5) * (stripH - 16) / 12 + 3, 8.5, 400, l == cur / 12 ? fcol : C.faint, .right) }
        atStrip(ctx, 30, sy, W - 30, stripH - 16)
        for s in [0.0, 6, 12, 18, 24] { T(ctx, s > 0 ? "−\(Int(s))s" : "now", clamp(W - (s / 24) * (W - 30), 44, W - 12), H - 2, 8.5, 400, C.faint, .center) }
    }
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let tr = nowS(), rdt = min(0.1, max(0, tr - (last != 0 ? last : tr))); last = tr
        atUpdate(dt, rdt)
        atDraw(api)
        tt += rdt
        if txt || tt > 0.5 { tt = 0; txt = false; atText(api) }
    }
    func expand(_ on: Bool, _ api: PanelAPI) { atText(api); api.invalidate() }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move, .down: mx = e.x; my = e.y
        case .leave: mx = -1; my = -1
        case .click:
            // click: pin the head under the pointer (again = release), elsewhere = release
            let hv = heatHit(e.x, e.y)
            if hv >= 0 { pin = pin == hv ? -1 : hv } else { pin = -1 }
            api.invalidate()
        default: break
        }
    }
}

// ================================================================ TRAINING
/* Whole-run history is bounded: once it holds CAP buckets, neighbouring buckets fold pairwise (mean
   loss / val / lr / grad, min / max loss envelope, last EMA) and the stride doubles, so memory and the
   per-sample aggregation stay O(CAP) however long the app runs. The last RN raw samples (72 s at
   5 Hz) are kept separately at full resolution for the RECENT / GRAD NORM charts. */
private let DSTEP = 25, EVAL = 20, CLIP = 1.5, CAP = 8192, RN = 360 // one sim sample per 25 steps; eval every 20 samples (500 steps)
private let LOGT: [Double] = [0.1, 0.15, 0.2, 0.25, 0.3, 0.35, 0.4, 0.5, 0.6, 0.7, 0.8, 1, 1.25, 1.5, 2, 2.5, 3, 4, 5]
private let LOGT_S: [Double] = [0.1, 0.2, 0.3, 0.4, 0.5, 0.7, 1, 1.5, 2, 3, 5] // compact set: labels stay ≤ 3 chars
private let LOGT_STR: [String] = LOGT.map(jsNum)
private let LOGT_S_STR: [String] = LOGT_S.map(jsNum)
private let GRAD_TICKS = [0.0, 0.5, 1, 1.5, 2], GRAD_TS = ["0.0", "0.5", "1.0", "1.5", "2.0"]
/** 1 / 2 / 5 × 10^k tick spacing giving about `n` intervals over [0, max] */
private func niceStep(_ mx: Double, _ n: Double) -> Double {
    let raw = max(1e-9, mx / n), p = pow(10, log10(raw).rounded(.down)), m = raw / p
    return (m <= 1.5 ? 1 : m <= 3 ? 2 : m <= 7 ? 5 : 10) * p
}
private func fmtSteps(_ v: Double) -> String { v >= 1e6 ? plusFixed(v / 1e6, 2) + "M" : v >= 1e3 ? plusFixed(v / 1e3, 1) + "k" : String(Int(jsRound(v))) }
private final class TrAgg {
    var c = 0, mn: [Float], mx: [Float], sm: [Float], lr: [Float], lo = 9.0, hi = 0.0, lrHi = 0.0
    var evK = [Int](repeating: 0, count: 64), evV = [Float](repeating: 0, count: 64), evN = 0
    init(_ cols: Int) { mn = [Float](repeating: 0, count: cols); mx = mn; sm = mn; lr = mn }
}

final class TrainingPanel: Panel {
    // polled every display frame but redrawn only when something on it moved: a new sample (5 Hz), the
    // eased y range, the pointer, a resize; the expanded view (scrolling 72 s charts) draws every frame.
    var fps: Double { 60 }
    private var cv: Canvas!
    private var mx = -1.0, my = -1.0, n = 0, cap = 0, stride_ = 1, fill = 0, raw = 0, ema = 0.0
    private var accL = 0.0, accV = 0.0, accLr = 0.0, accGn = 0.0
    private var loss: [Float] = [], lmin: [Float] = [], lmax: [Float] = [], val: [Float] = [], lr: [Float] = [], gn: [Float] = [], sm: [Float] = []
    private let rl = Series(RN, 0), rv = Series(RN, 0), rg = Series(RN, 0), rs = Series(RN, 0)
    private var iFlag = false, easing = true, force = true, draws = 0, dw = -1.0, dh = -1.0, dmx = -2.0, dmy = -2.0, dex: Bool? = nil, pushT = 0.0, frac = 0.0
    private var lastStep = 0, agg: TrAgg? = nil, aggRaw = -1, aggCols = -1, lo = 0.3, hi = 2.2
    private var spikes: [(k: Int, step: Int, v: Double, ema: Double)] = [], bests: [(k: Int, step: Int, v: Double)] = []
    private var bestStep = 0, bestK = 0, best = 9.0, last = 0.0, xh: Double? = nil
    private var items: [(String, String, Color, Int)] = [("LOSS", "", cF4, 700), ("VAL", "", .white, 500), ("BEST VAL", "", .white, 500), ("‖∇‖", "", .white, 500)]

    private func trGrow() {
        let nc = min(CAP, max(1024, cap * 2))
        func g(_ a: inout [Float]) { var b = [Float](repeating: 0, count: nc); for i in 0..<min(n, a.count) { b[i] = a[i] }; a = b }
        g(&loss); g(&lmin); g(&lmax); g(&val); g(&lr); g(&gn); g(&sm)
        cap = nc
    }
    /** halve the whole-run history: pairs of buckets merge, the stride doubles, event indices follow */
    private func trFold() {
        let h = n >> 1
        for i in 0..<h {
            let a = 2 * i, b = a + 1
            loss[i] = (loss[a] + loss[b]) / 2; val[i] = (val[a] + val[b]) / 2
            lr[i] = (lr[a] + lr[b]) / 2; gn[i] = (gn[a] + gn[b]) / 2
            lmin[i] = min(lmin[a], lmin[b]); lmax[i] = max(lmax[a], lmax[b]); sm[i] = sm[b]
        }
        n = h; stride_ *= 2; fill = 0
        for i in 0..<spikes.count { spikes[i].k >>= 1 }
        for i in 0..<bests.count { bests[i].k >>= 1 }
        bestK >>= 1
    }
    private func trPush(_ l: Double, _ v: Double, _ lrv: Double, _ g: Double) {
        let sIdx = raw; raw += 1
        let step = sIdx * DSTEP
        let prevEma = sIdx > 0 ? ema : l
        ema = sIdx > 0 ? prevEma * 0.85 + l * 0.15 : l
        rl.push(l); rv.push(v); rg.push(g); rs.push(ema)
        if fill == 0 {
            if n >= cap { trGrow() }
            let k = n; n += 1
            lmin[k] = Float(l); lmax[k] = Float(l)
            accL = 0; accV = 0; accLr = 0; accGn = 0
        }
        let k = n - 1
        accL += l; accV += v; accLr += lrv; accGn += g; fill += 1
        let f = Double(fill)
        loss[k] = Float(accL / f); val[k] = Float(accV / f); lr[k] = Float(accLr / f); gn[k] = Float(accGn / f)
        if Float(l) < lmin[k] { lmin[k] = Float(l) }
        if Float(l) > lmax[k] { lmax[k] = Float(l) }
        sm[k] = Float(ema)
        if sIdx > 8 && l > prevEma + 0.14 { spikes.append((k, step, l, prevEma)); if spikes.count > 200 { spikes.removeFirst() } }
        if v < best { if v < best - 0.003 { bests.append((k, step, v)); if bests.count > 40 { bests.removeFirst() } }; best = v; bestStep = step; bestK = k }
        if fill >= stride_ { fill = 0; if n >= CAP { trFold() } }
        aggRaw = -1
    }
    /** step of whole-run bucket k (its last sample) */
    private func trStep(_ k: Int) -> Int { min(raw - 1, k * stride_ + stride_ - 1) * DSTEP }
    private func trAnalytic(_ st: Int, _ r: Mulberry32) -> (Double, Double, Double, Double) {
        let x = Double(st) / 12400
        let l = max(0.05, 0.35 + 1.6 * exp(-x * 3.2) + (0.03 + 0.06 * exp(-x * 6)) * PL.gauss(r))
        let lrv = 3e-4 * (0.5 + 0.5 * cos(min(x, 3) * 1.2)) * min(1, Double(st + DSTEP) / 750)
        let v = l + 0.06 + 0.04 * abs(PL.gauss(r))
        return (l, v, lrv, max(0.1, 0.9 + 0.35 * PL.gauss(r) + 1.4 * exp(-Double(st) / 900)))
    }
    func setup(_ api: PanelAPI) {
        XH.install()
        cv = api.canvas()
        api.expandedMetaSize = 10; api.expandedFootSize = 10; api.expandedFootGap = 10
        let T0 = PL.sim.train, S = PL.sim.series
        let N0 = min(S.loss.count, S.loss.n)
        let first = T0.step - (N0 - 1) * DSTEP
        let r = PL.mulberry32(0x7a11e)
        var st = 0
        while st < first { let a = trAnalytic(st, r); trPush(a.0, a.1, a.2, a.3); st += DSTEP }
        for k in 0..<N0 { let i = S.loss.n - N0 + k; trPush(S.loss.get(i), S.valLoss.get(i), S.lr.get(i), S.gradNorm.get(i)) }
        lastStep = T0.step
        trText(api)
    }
    private func trUpdate() -> Bool {
        let T0 = PL.sim.train, S = PL.sim.series
        if T0.step == lastStep { return false }
        let m = Int(jsRound(Double(T0.step - lastStep) / Double(DSTEP)))
        let r = PL.mulberry32(UInt32(truncatingIfNeeded: T0.step))
        for k in Swift.stride(from: m - 1, through: 0, by: -1) {
            if k < S.loss.n { trPush(S.loss.last(k), S.valLoss.last(k), S.lr.last(k), S.gradNorm.last(k)) }
            else { let a = trAnalytic(T0.step - k * DSTEP, r); trPush(a.0, a.1, a.2, a.3) }
        }
        lastStep = T0.step
        return true
    }
    private func trText(_ api: PanelAPI) {
        let T0 = PL.sim.train
        fitMeta(api, [[V(T0.run)], [V(String(T0.run.split(separator: "/").last ?? ""))]])
        let st: [TextRun] = [K("step"), P(" "), V(grp(Double(T0.step)))], ep: [TextRun] = [K("epoch"), P(" "), V(String(T0.epoch))]
        fitFoot(api, [
            st + [SEP] + ep + [SEP, V(PL.si(T0.tokensSeen, 2)), P(" "), K("tok"), SEP, K("lr"), P(" "), V(toExp(T0.lr, 2))],
            st + [SEP] + ep + [SEP, K("lr"), P(" "), V(toExp(T0.lr, 2))],
            st + [SEP] + ep,
        ])
    }
    /** per-column aggregates of the whole run for a plot `cols` wide (≤ CAP buckets, recomputed per sample) */
    private func trAgg(_ colsIn: Double) -> TrAgg {
        let cols = max(2, Int(colsIn.rounded(.down)))
        if aggRaw == raw && aggCols == cols, let A = agg { return A }
        aggRaw = raw; aggCols = cols
        let c = min(cols, n)
        // buffers are reused while the column count holds
        var A = agg
        if A == nil || A!.mn.count < c { A = TrAgg(cols); agg = A }
        let G = A!
        G.c = c; G.lo = 9; G.hi = 0; G.lrHi = 0
        for i in 0..<c {
            let a = (i * n) / c, b = max(a + 1, ((i + 1) * n) / c)
            var mn: Float = 9, mxv: Float = 0, lrs: Float = 0
            for k in a..<b { if lmin[k] < mn { mn = lmin[k] }; if lmax[k] > mxv { mxv = lmax[k] }; lrs += lr[k] }
            G.mn[i] = mn; G.mx[i] = mxv; G.sm[i] = sm[b - 1]; G.lr[i] = lrs / Float(b - a)
            if Double(mn) < G.lo { G.lo = Double(mn) }
            if Double(mxv) > G.hi { G.hi = Double(mxv) }
            if Double(G.lr[i]) > G.lrHi { G.lrHi = Double(G.lr[i]) }
        }
        // eval points: mean val over each 500-step window (fewer buckets per window once the history has folded)
        let ew = max(1, Int(jsRound(Double(EVAL) / Double(stride_))))
        var ne = 0
        var e = ew
        while e <= n {
            var s2: Float = 0; for k in (e - ew)..<e { s2 += val[k] }
            let v = s2 / Float(ew)
            if ne >= G.evK.count { G.evK += [Int](repeating: 0, count: ne); G.evV += [Float](repeating: 0, count: ne) }
            G.evK[ne] = e - 1; G.evV[ne] = v; ne += 1
            if Double(v) < G.lo { G.lo = Double(v) }
            e += ew
        }
        G.evN = ne
        return G
    }
    private let c20 = Color(hex: "#202020"), c2e = Color(hex: "#2e2e2e"), c1e = Color(hex: "#1e1e1e"), c45 = Color(hex: "#454545")
    private let c5c = Color(hex: "#5c5c5c"), c4e2 = Color(hex: "#4e4e4e"), cEnv = Color(1, 1, 1, 0.10), cLegBg = Color(r255: 16, g255: 16, b255: 16, a: 0.88)
    private let cHov = Color(r255: 232, g255: 232, b255: 232, a: 0.45)
    /** main chart: whole run, log-y loss + eval val, lr dashed on a secondary scale */
    private func trChart(_ ctx: Ctx, _ P: R4, _ ex: Bool, _ rdt: Double) {
        let C = PL.C, A = trAgg(P.w)
        let loT = A.lo * 0.93, hiT = A.hi * 1.06
        lo = lo == 0.3 && !iFlag ? loT : damp(lo, loT, 3, rdt)
        hi = hi == 2.2 && !iFlag ? hiT : damp(hi, hiT, 3, rdt)
        iFlag = true
        let llo = log(lo), lhi = log(hi)
        // still easing toward the auto range by a visible amount (> 0.05 px)? The panel redraws every frame only while it is.
        easing = (P.h * (abs(llo - log(loT)) + abs(lhi - log(hiT)))) / (lhi - llo) > 0.05
        let yOf = { (v: Double) in P.y + P.h - ((log(max(v, 1e-3)) - llo) / (lhi - llo)) * P.h }
        let xOf = { (k: Int) in P.x + (self.n > 1 ? (Double(k) / Double(self.n - 1)) * P.w : 0) }
        let yB = P.y + P.h, yK = P.h / (lhi - llo), xK = n > 1 ? P.w / Double(n - 1) : 0
        let fs: Double = ex ? 9 : 7
        // log grid
        var lastY = 1e9
        let LT = ex ? LOGT : LOGT_S, LS = ex ? LOGT_STR : LOGT_S_STR
        for t in 0..<LT.count {
            let v = LT[t]
            if v < lo || v > hi { continue }
            let y = SN(yOf(v))
            if lastY - y < (ex ? 22 : 11) { continue }
            lastY = y
            dotted(ctx, P.x, P.x + P.w, y, ex ? c24 : c20, 1, ex ? 3 : 2)
            T(ctx, LS[t], P.x - (ex ? 6 : 3), y + (ex ? 3 : 2.5), fs, 400, C.faint, .right)
        }
        ctx.fillStyle = c2e; ctx.fillRect(P.x, SN(P.y + P.h), P.w, 1)
        // epoch ticks every 2000 steps
        let steps = Double(max(1, (raw - 1) * DSTEP)), eps = Int((steps / 2000).rounded(.down))
        let epx = (P.w * 2000) / steps
        let every = max(1, Int(((ex ? 30 : 7) / epx).rounded(.up)))
        var labX = -1e9
        if eps >= 1 {
            for e in 1...eps {
                if e % every != 0 { continue }
                let x = SN(P.x + (Double(e) * 2000 / steps) * P.w)
                ctx.fillStyle = c3a; ctx.fillRect(x, SN(P.y + P.h) - 2, 1, 3)
                if ex {
                    dottedV(ctx, x, P.y, P.y + P.h - 3, c1e, 1, 3)
                    let lab = "ep \(e + 1)"
                    if x - labX > tw(ctx, lab, 8.5, 400) + 14 && x < P.x + P.w - 190 { T(ctx, lab, x + 3, P.y + 9, 8.5, 400, c45); labX = x }
                }
            }
        }
        ctx.save(); ctx.beginPath(); ctx.rect(P.x, P.y - 2, P.w + 2, P.h + 3); ctx.clip()
        // lr (secondary scale 0 .. lrHi)
        let lrHi = A.lrHi * 1.12 != 0 ? A.lrHi * 1.12 : 3.3e-4
        let cN = Double(A.c)
        ctx.beginPath()
        for i in 0..<A.c { let x = P.x + ((Double(i) + 0.5) / cN) * P.w, y = P.y + P.h - (Double(A.lr[i]) / lrHi) * P.h * 0.92; if i > 0 { ctx.lineTo(x, y) } else { ctx.moveTo(x, y) } }
        ctx.setLineDash(ex ? [4, 4] : [2, 2]); ctx.strokeStyle = ex ? c5c : c4e2; ctx.lineWidth = 1; ctx.stroke(); ctx.setLineDash([])
        // loss raw envelope + EMA
        ctx.fillStyle = cEnv
        for i in 0..<A.c {
            let x0 = SN(P.x + (Double(i) / cN) * P.w), x1 = SN(P.x + ((Double(i) + 1) / cN) * P.w)
            let mxv = Double(A.mx[i]), mnv = Double(A.mn[i])
            let y0 = yB - (log(mxv > 1e-3 ? mxv : 1e-3) - llo) * yK, y1 = yB - (log(mnv > 1e-3 ? mnv : 1e-3) - llo) * yK
            ctx.fillRect(x0, y0, max(0.5, x1 - x0), max(0.75, y1 - y0))
        }
        ctx.beginPath()
        for i in 0..<A.c {
            let smv = Double(A.sm[i])
            let x = P.x + ((Double(i) + 0.5) / cN) * P.w, y = yB - (log(smv > 1e-3 ? smv : 1e-3) - llo) * yK
            if i > 0 { ctx.lineTo(x, y) } else { ctx.moveTo(x, y) }
        }
        ctx.strokeStyle = cE8; ctx.lineWidth = ex ? 1.5 : 1; ctx.lineJoin = .round; ctx.stroke()
        // eval val-loss: line + square markers (thinned to keep ≥ 6 px spacing)
        let evN = A.evN
        if evN > 1 {
            ctx.beginPath()
            for i in 0..<evN {
                let v = Double(A.evV[i])
                let x = P.x + Double(A.evK[i]) * xK, y = yB - (log(v > 1e-3 ? v : 1e-3) - llo) * yK
                if i > 0 { ctx.lineTo(x, y) } else { ctx.moveTo(x, y) }
            }
            ctx.strokeStyle = PL.rgba(C.lav, 0.75); ctx.lineWidth = 1; ctx.stroke()
            let sp = P.w / Double(max(1, evN))
            let evEvery = max(1, Int(((ex ? 9 : 6) / sp).rounded(.up)))
            ctx.fillStyle = C.lav
            let ms: Double = ex ? 3 : 2
            var i = evN - 1
            while i >= 0 {
                let v = Double(A.evV[i])
                ctx.fillRect(SN(P.x + Double(A.evK[i]) * xK - ms / 2), SN(yB - (log(v > 1e-3 ? v : 1e-3) - llo) * yK - ms / 2), ms, ms)
                i -= evEvery
            }
        }
        ctx.restore()
        // loss spikes (pink ticks along the top) + best val marker
        ctx.fillStyle = C.pink
        ctx.globalAlpha = 0.8
        for sp in spikes { let x = SN(P.x + Double(sp.k) * xK); ctx.fillRect(x, P.y, 1, ex ? 5 : 3) }
        ctx.globalAlpha = 1
        do {
            let x = xOf(bestK), y = yOf(best)
            ctx.strokeStyle = C.lav; ctx.lineWidth = 1
            ctx.strokeRect(SN(x) - 2.5, SN(y) - 2.5, 5, 5)
            if ex { T(ctx, "best val \(PL.toFixed(best, 4)) @ \(grp(Double(bestStep)))", x - 6, y + 16, 9, 400, C.lav, .right) }
        }
        // current point
        do {
            let k = n - 1, x = xOf(k), y = yOf(Double(sm[k]))
            ctx.fillStyle = cF4; ctx.fillRect(SN(x) - 1.5, SN(y) - 1.5, 3, 3)
        }
        // legend (on a knockout so spike ticks / curves never run through the words)
        do {
            let ly = P.y + (ex ? 12 : 7), fsz: Double = ex ? 9 : 7
            var x = P.x + P.w - 2
            let leg: [(String, Int, Color)] = [("lr", 0, c5c), ("val", 1, C.lav), ("loss", 2, cE8)]
            var lw = 0.0; for it in leg { lw += tw(ctx, it.0, fsz, 400) + 3 + (ex ? 24 : 13) }
            if ex || P.x + P.w - lw > P.x + 40 { ctx.fillStyle = cLegBg; ctx.fillRect(P.x + P.w - lw - 2, ly - fsz - 1, lw + 4, fsz + 4) }
            for (s2, kind, c) in leg {
                T(ctx, s2, x, ly, fsz, 400, C.dim, .right)
                x -= tw(ctx, s2, fsz, 400) + 3
                let sw: Double = ex ? 12 : 7
                ctx.fillStyle = c
                if kind == 2 { ctx.fillRect(x - sw, ly - fsz * 0.35, sw, 1) }
                else if kind == 1 { ctx.fillRect(x - sw / 2 - 1, ly - fsz * 0.35 - 1, 2, 2); ctx.fillRect(x - sw, ly - fsz * 0.35, sw, 1) }
                else { ctx.fillRect(x - sw, ly - fsz * 0.35, 2, 1); ctx.fillRect(x - sw + 4, ly - fsz * 0.35, 2, 1); if ex { ctx.fillRect(x - sw + 8, ly - fsz * 0.35, 2, 1) } }
                x -= sw + (ex ? 12 : 6)
                if !ex && x < P.x + 40 { break }
            }
        }
        // hover crosshair
        if mx >= P.x && mx <= P.x + P.w && my >= P.y - 4 && my <= P.y + P.h + 4 {
            let k = Int(clamp(jsRound(((mx - P.x) / P.w) * Double(n - 1)), 0, Double(n - 1)))
            let x = SN(xOf(k))
            ctx.fillStyle = cHov; ctx.fillRect(x, P.y, 1, P.h)
            ctx.fillStyle = cF4; ctx.fillRect(x - 1.5, SN(yOf(Double(sm[k]))) - 1.5, 3, 3)
            ctx.fillStyle = C.lav; ctx.fillRect(x - 1, SN(yOf(Double(val[k]))) - 1, 2, 2)
            let s2 = ex || P.w >= 200 ? "\(grp(Double(trStep(k))))  \(PL.toFixed(Double(sm[k]), 3))  \(PL.toFixed(Double(val[k]), 3))\(ex ? "  " + toExp(Double(lr[k]), 1) : "")" : "\(fmtSteps(Double(trStep(k)))) \(PL.toFixed(Double(sm[k]), 3))"
            let f2: Double = ex ? 10 : 7
            let w = tw(ctx, s2, f2, 500) + 8
            let bx = clamp(x + 6, P.x, P.x + P.w - w)
            ctx.fillStyle = cTipBg; ctx.fillRect(bx, P.y + P.h - (ex ? 22 : 12), w, ex ? 18 : 11)
            T(ctx, s2, bx + 4, P.y + P.h - (ex ? 9 : 4), f2, 500, cF0)
        }
    }
    private let cClip55 = Color(r255: 232, g255: 203, b255: 152, a: 0.55), cClip35 = Color(r255: 232, g255: 203, b255: 152, a: 0.35)
    /** grad-norm trace over the last m raw samples (full-resolution recent ring) */
    private func trGrad(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ nn: Int, _ ex: Bool) {
        let C = PL.C, lo2 = 0.0, hi2 = 2.4, R = rg
        let cy = SN(y + h - (CLIP / hi2) * h)
        dotted(ctx, x, x + w, cy, ex ? cClip55 : cClip35, 1, 2)
        let m = min(nn, R.count, RN)
        let pts = sPts(m, R, RN - m, x, y, w - 2, h, lo2, hi2, m, ex ? frac : 0)
        ctx.save(); ctx.beginPath(); ctx.rect(x, y - 1, w, h + 2); ctx.clip()
        sStroke(ctx, pts, cA8, 1)
        ctx.beginPath(); ctx.rect(x, y - 1, w, cy - y + 1); ctx.clip()
        sStroke(ctx, pts, C.amber, 1)
        ctx.restore()
        endDot(ctx, pts, PL.sim.train.gradNorm > CLIP ? C.amber : cF4)
    }
    /* readout rows reused; the value strings are re-formatted only when the sim values change (5 Hz) */
    private func trItems() {
        let C = PL.C, T0 = PL.sim.train
        items[0].1 = mfix(20, T0.loss, 4)
        items[1].1 = mfix(21, T0.valLoss, 4); items[1].2 = C.lav
        items[2].1 = mfix(22, T0.bestVal, 4); items[2].2 = C.fg2
        items[3].1 = mfix(23, T0.gradNorm, 2); items[3].2 = T0.gradNorm > CLIP ? C.amber : C.fg2
    }
    private func trReadouts(_ ctx: Ctx, _ cells: Int, _ x: Double, _ y: Double, _ w: Double, _ cols: Int) {
        let C = PL.C
        trItems()
        let cw = w / Double(cols)
        for i in 0..<min(cells, items.count) {
            let cx = x + Double(i % cols) * cw, cy = y + Double(i / cols) * 21
            L(ctx, items[i].0, cx, cy + 7, 7)
            if i == 3 {
                let vs = items[i].1, vw = tw(ctx, vs, 8.5, 500)
                T(ctx, vs, cx, cy + 17, 8.5, 500, items[i].2)
                let gx = cx + vw + 5, gw = cw - vw - 9
                if gw > 14 { trGrad(ctx, gx, cy + 9, gw, 9, Int((gw * 1.4).rounded(.down)), false) }
            } else {
                T(ctx, items[i].1, cx, cy + 17, i > 0 ? 8.5 : 9.5, items[i].3, items[i].2)
                if i == 2 {
                    let vw = tw(ctx, items[i].1, 8.5, 500), at = mfn(24, Double(bestStep)) { "@" + PL.si($0, 1) }
                    if vw + 4 + tw(ctx, at, 7, 400) <= cw - 6 { T(ctx, at, cx + vw + 4, cy + 17, 7, 400, C.faint) }
                }
            }
        }
    }
    /** one line of readouts for short rails: label + value pairs, as many as fit */
    private func trReadLine(_ ctx: Ctx, _ W: Double) {
        trItems()
        var x = 0.0
        for (k, v, c, wt) in items {
            let lw = tw(ctx, k, 7, 500) + Double(k.utf16.count) * 0.63, vw = tw(ctx, v, 8, wt)
            if x + lw + 3 + vw > W { break }
            L(ctx, k, x, 8, 7)
            T(ctx, v, x + lw + 3, 8, 8, wt, c)
            x += lw + 3 + vw + 10
        }
    }
    private func trDraw(_ api: PanelAPI, _ rdt: Double) {
        let ctx = cv.ctx, W = cv.w, H = cv.h
        DPRc = cv.dpr
        ctx.clearRect(0, 0, W, H)
        ctx.textBaseline = .alphabetic
        if W < 80 || H < 26 || n < 2 { return }
        if api.expanded { trExpanded(ctx, W, H, rdt); return }
        let gut = 15.0
        if H < 64 {
            // short rail: one readout line, the whole-run curve fills the rest
            trReadLine(ctx, W)
            let P = R4(x: gut, y: 14, w: W - gut - 1, h: H - 15)
            if P.h >= 10 { trChart(ctx, P, false, rdt) }
            return
        }
        let wide = W >= H * 1.5 && W >= 200
        let cols = wide ? 4 : 2, rowsH: Double = wide ? 21 : 42
        trReadouts(ctx, 4, 0, 0, W, cols)
        let P = R4(x: gut, y: rowsH + 6, w: W - gut - 1, h: H - rowsH - 8)
        if P.h < 16 { return }
        trChart(ctx, P, false, rdt)
    }
    private func trxReadouts(_ ctx: Ctx, _ x0: Double, _ y0: Double, _ W: Double, _ cols: Int) -> Double {
        let C = PL.C, T0 = PL.sim.train
        let its: [(String, String, Color, Double)] = [
            ("LOSS", PL.toFixed(T0.loss, 4), cF4, 34), ("VAL LOSS", PL.toFixed(T0.valLoss, 4), C.lav, 34),
            ("BEST VAL", PL.toFixed(T0.bestVal, 4), C.fg, 22), ("GAP", PL.toFixed(T0.valLoss - T0.loss, 4), C.fg2, 22),
            ("LR", toExp(T0.lr, 2), C.fg2, 22), ("GRAD NORM", PL.toFixed(T0.gradNorm, 3), T0.gradNorm > CLIP ? C.amber : C.fg2, 22),
            ("STEP", grp(Double(T0.step)), C.fg2, 22), ("EPOCH", String(T0.epoch), C.fg2, 22),
        ]
        let cw = W / Double(cols)
        for (i, (k, v, c, s2)) in its.enumerated() {
            let x = x0 + Double(i % cols) * cw, y = y0 + Double(i / cols) * 64
            let size = min(s2, ((cw - 14) / (Double(v.utf16.count) * 0.62)).rounded(.down))
            L(ctx, k, x, y + 10, 9.5)
            big(ctx, v, "", x, y + 20 + 34 * 0.85, size, c)
        }
        return y0 + Double((its.count + cols - 1) / cols) * 64 - 6
    }
    private func trxMain(_ ctx: Ctx, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ rdt: Double) {
        let T0 = PL.sim.train, n1 = Double(max(1, (raw - 1) * DSTEP))
        // round step ticks (1 / 2 / 5 × 10^k), never crowding the right edge
        let nt: Double = w > 520 ? 5 : 3, st = niceStep(n1, nt)
        var xl: [(Double, String)] = []
        var v = 0.0
        while v <= n1 + 1e-6 { if v == 0 || (n1 - v) / n1 * (w - 74) > 46 { xl.append((v / n1, fmtSteps(v))) }; v += st }
        let P = chartFrame(ctx, R4(x: x, y: y, w: w - 34, h: h), CF(title: "LOSS · WHOLE RUN · LOG SCALE", right: w > 520 ? "\(grp(Double(raw * DSTEP))) steps · \(PL.si(T0.tokensSeen, 2)) tokens" : "\(grp(Double(raw * DSTEP))) steps", lo: 0, hi: 1, ticks: [], xl: xl, gut: 40))
        trChart(ctx, P, true, rdt)
        // lr secondary axis labels
        let A = trAgg(P.w), lrHi = A.lrHi * 1.12 != 0 ? A.lrHi * 1.12 : 3.3e-4
        for f in [0.0, 0.5, 1] { T(ctx, f > 0 ? toExp(lrHi * f, 0) : "0", P.x + P.w + 4, P.y + P.h - f * P.h * 0.92 + 3, 8.5, 400, c4e2) }
    }
    /** shared crosshair for the 72 s charts (0.2 s per raw sample) */
    private func trxXhair(_ ctx: Ctx, _ R: R4, _ nn: Int) -> Bool {
        let step = R.w / Double(max(1, nn - 1))
        if mx >= R.x && mx <= R.x + R.w && my >= R.y && my <= R.y + R.h {
            let a = ((R.x + R.w - mx) / step + frac) * 0.2
            xh = a
            ctx.fillStyle = cXhOwn; ctx.fillRect(SN(mx), R.y, 1, R.h)
            T(ctx, "−\(PL.toFixed(a, 1))s", clamp(mx + 5, R.x, R.x + R.w - 40), R.y + 10, 9, 700, cF4)
            return true
        }
        return false
    }
    private let cRaw = Color(1, 1, 1, 0.25), cEc = Color(hex: "#ececec")
    private func trxRecent(_ ctx: Ctx, _ rx: Double, _ y: Double, _ w: Double, _ h: Double) {
        let C = PL.C
        let nn = min(RN, rl.count), o = RN - nn
        var lo2 = 9.0, hi2 = 0.0
        for k in o..<RN { lo2 = min(lo2, rl.get(k), rv.get(k)); hi2 = max(hi2, rl.get(k), rv.get(k)) }
        lo2 = (lo2 * 20).rounded(.down) / 20; hi2 = (hi2 * 20).rounded(.up) / 20 + 0.05
        var ticks: [Double] = []; var tv = lo2
        while tv <= hi2 + 1e-6 { ticks.append(Double(PL.toFixed(tv, 3)) ?? tv); tv += (hi2 - lo2) / 4 }
        let R = chartFrame(ctx, R4(x: rx, y: y, w: w, h: h), CF(title: "RECENT · 72 s · LINEAR", right: w > 260 ? "raw + ema" : "", lo: lo2, hi: hi2, ticks: ticks, tickS: ticks.map { PL.toFixed($0, 2) }, xl: [(0, "−72s"), (0.5, "−36s"), (1, "now")]))
        ctx.save(); ctx.beginPath(); ctx.rect(R.x + 1, R.y - 2, R.w, R.h + 3); ctx.clip()
        sStroke(ctx, sPts(nn, rl, o, R.x, R.y, R.w, R.h, lo2, hi2, nn, frac), cRaw, 1)
        sStroke(ctx, sPts(nn, rv, o, R.x, R.y, R.w, R.h, lo2, hi2, nn, frac), PL.rgba(C.lav, 0.55), 1)
        let pe = sPts(nn, rs, o, R.x, R.y, R.w, R.h, lo2, hi2, nn, frac)
        sStroke(ctx, pe, cEc, 1.5)
        ctx.restore(); endDot(ctx, pe, cF4, 3)
        if !trxXhair(ctx, R, nn) { xhDraw("training", ctx, R.x + R.w - frac * (R.w / Double(max(1, nn - 1))), (R.w / Double(max(1, nn - 1))) * 5, R.y, R.y + R.h, R.x) }
    }
    private let cClipBg = Color(r255: 14, g255: 14, b255: 14, a: 0.88)
    private func trxGrad(_ ctx: Ctx, _ rx: Double, _ y: Double, _ w: Double, _ h: Double) {
        let C = PL.C, T0 = PL.sim.train
        let R = chartFrame(ctx, R4(x: rx, y: y, w: w, h: h), CF(title: "GRAD NORM · CLIP " + PL.toFixed(CLIP, 1), right: PL.toFixed(T0.gradNorm, 3), rightC: T0.gradNorm > CLIP ? C.amber : C.fg2, lo: 0, hi: 2.4, ticks: GRAD_TICKS, tickS: GRAD_TS, xl: [(0, "−72s"), (1, "now")]))
        trGrad(ctx, R.x + 1, R.y, R.w - 1, R.h, RN, true)
        var clip = 0
        let nn = min(RN, rg.count)
        for k in (RN - nn)..<RN where rg.get(k) > CLIP { clip += 1 }
        let cs = "clipped \(Int(jsRound(Double(clip) / Double(max(1, nn)) * 100)))% of steps", cw2 = tw(ctx, cs, 9, 400)
        ctx.fillStyle = cClipBg; ctx.fillRect(R.x + R.w - cw2 - 4, R.y + R.h - 16, cw2 + 4, 13)
        T(ctx, cs, R.x + R.w, R.y + R.h - 6, 9, 400, C.amber, .right)
        if !trxXhair(ctx, R, nn) { xhDraw("training", ctx, R.x + R.w - frac * (R.w / Double(max(1, nn - 1))), (R.w / Double(max(1, nn - 1))) * 5, R.y, R.y + R.h, R.x) }
    }
    private func trxEvents(_ ctx: Ctx, _ rx: Double, _ y0: Double, _ w: Double, _ bot: Double, _ ncol: Int) {
        let C = PL.C
        var y = y0
        L(ctx, "EVENTS", rx, y, 10); y += 18
        var ev: [(Int, String, Color)] = []
        for sp in spikes.suffix(6) { ev.append((sp.step, "loss spike \(PL.toFixed(sp.v, 3)) · +\(PL.toFixed(sp.v - sp.ema, 2)) over ema", C.pink)) }
        for b in bests.suffix(3) { ev.append((b.step, "new best val \(PL.toFixed(b.v, 4))", C.lav)) }
        let cur = (raw - 1) * DSTEP
        for e in 0..<3 { let st = (cur / 2000 - e) * 2000; if st > 0 { ev.append((st, "epoch \(st / 2000 + 1) start", C.fg2)) } }
        for c in 0..<3 { let st = (cur / 1000 - c) * 1000; if st > 0 { ev.append((st + 1, "checkpoint step_\(PL.pad(st, 6)).pt · \(PL.toFixed(2.1 + 0.002 * (Double(st) / 1000), 2)) GB", C.dim)) } }
        ev = ev.enumerated().sorted { $0.element.0 != $1.element.0 ? $0.element.0 > $1.element.0 : $0.offset < $1.offset }.map { $0.element }
        let per = max(1, Int(((bot - y + 15) / 15).rounded(.down))), cw = w / Double(ncol)
        for (i, (st, s2, c)) in ev.prefix(per * ncol).enumerated() {
            let cx = rx + Double(i / per) * cw, yy = y + Double(i % per) * 15
            T(ctx, grp(Double(st)), cx + 52, yy, 9.5, 400, C.faint, .right)
            T(ctx, ellip(ctx, s2, PL.font(9.5, 400), cw - 70, 4), cx + 62, yy, 9.5, 400, c)
        }
    }
    private func trExpanded(_ ctx: Ctx, _ W: Double, _ H: Double, _ rdt: Double) {
        if W >= 880 && W >= H * 1.05 {
            let top = trxReadouts(ctx, 0, 0, W, 8) + 16
            let right = jsRound(clamp(W * 0.3, 280, 420))
            trxMain(ctx, 0, top, W - right - 6, H - top, rdt)
            let rx = W - right, rh = (H - top - 40) / 3
            trxRecent(ctx, rx, top, right, rh)
            trxGrad(ctx, rx, top + rh + 20, right, rh)
            trxEvents(ctx, rx, top + 2 * (rh + 20) + 12, right, H - 4, 1)
        } else {
            let top = trxReadouts(ctx, 0, 0, W, 4) + 16
            let evH: Double = H > 900 ? 120 : 70, sideH = jsRound(clamp(H * 0.2, 110, 220))
            let mainH = H - top - sideH - evH - 40
            trxMain(ctx, 0, top, W, mainH, rdt)
            let y2 = top + mainH + 24, hw = (W - 30) / 2
            trxRecent(ctx, 0, y2, hw, sideH)
            trxGrad(ctx, hw + 30, y2, hw, sideH)
            trxEvents(ctx, 0, y2 + sideH + 26, W, H - 4, W >= 640 ? 2 : 1)
        }
    }
    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let upd = trUpdate()
        if upd { pushT = PL.sim.t }
        let ex = api.expanded
        if upd || easing || ex || force || cv.dirty || cv.w != dw || cv.h != dh || mx != dmx || my != dmy || ex != dex {
            let tr = nowS(), rdt = min(0.1, max(0, tr - (last != 0 ? last : tr))); last = tr
            force = false; cv.dirty = false; dw = cv.w; dh = cv.h; dmx = mx; dmy = my; dex = ex
            frac = ex ? clamp((PL.sim.t - pushT) / 0.2, 0, 1) : 0
            xh = nil
            draws += 1
            trDraw(api, rdt)
        }
        if upd { trText(api) } // DOM after canvas
        xhEmit("training", xh)
    }
    func expand(_ on: Bool, _ api: PanelAPI) { trText(api); force = true; api.invalidate() }
    func pointer(_ e: PanelPointer, _ api: PanelAPI) {
        switch e.kind {
        case .move, .down: mx = e.x; my = e.y
        case .leave: mx = -1; my = -1
        default: break
        }
    }
}
