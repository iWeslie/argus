// Debug: exercises every Canvas-2D feature (launch with -canvasTest 1; it takes the slots of the
// first panels). Used to validate the Metal 2D renderer against Chrome's canvas.
import Foundation

final class CanvasTestPanel: Panel {
    var fps: Double { 30 }
    private var cv: Canvas!
    private var off: Canvas!
    private var bm = Bitmap(32, 16)
    private let variant: Int
    init(_ v: Int) { variant = v }

    func setup(_ api: PanelAPI) {
        cv = api.canvas()
        off = Canvas(40, 20, label: "test off")
        for y in 0..<16 { for x in 0..<32 { let o = (y * 32 + x) * 4; bm.data[o] = UInt8(x * 8); bm.data[o + 1] = UInt8(y * 16); bm.data[o + 2] = 160; bm.data[o + 3] = 255 } }
        bm.markDirty()
        api.meta = "TEST \(variant)"
        api.foot = "canvas 2d self-test · variant \(variant)"
    }

    func frame(_ dt: Double, _ t: Double, _ api: PanelAPI) {
        let ctx = cv.ctx, W = cv.w, H = cv.h
        ctx.clearRect(0, 0, W, H)
        switch variant % 4 {
        case 0:
            // text: sizes, weights, alignment, baselines, letter spacing
            var y = 10.0
            for (i, s) in [7.0, 8, 9, 10, 12].enumerated() {
                ctx.font = PL.font(s, [400, 500, 700, 800, 400][i]); ctx.fillStyle = [PL.C.fg, PL.C.pink, PL.C.green, PL.C.lav, PL.C.dim][i]
                ctx.textBaseline = .top
                ctx.fillText("P\(i) ∂ρ/∂t + ∇·(ρu) = 0 · 𝔼‖θ‖² 0123", 2, y)
                y += s * 1.45
            }
            ctx.textBaseline = .middle; ctx.textAlign = .right; ctx.font = PL.font(9, 700); ctx.letterSpacing = 1
            ctx.fillStyle = PL.C.amber; ctx.fillText("RIGHT·MIDDLE", W - 2, H - 12)
            ctx.letterSpacing = 0; ctx.textAlign = .center; ctx.fillStyle = PL.C.fg2
            ctx.fillText("center \(PL.toFixed(t, 2))", W / 2, H - 28)
            ctx.textAlign = .left; ctx.textBaseline = .alphabetic
            ctx.save(); ctx.translate(W - 8, 60); ctx.rotate(-Double.pi / 2); ctx.font = PL.font(8); ctx.fillStyle = PL.C.dim; ctx.fillText("rotated", 0, 0); ctx.restore()
        case 1:
            // strokes: polyline sparkline, dashed, round caps, rings, discs
            ctx.strokeStyle = PL.C.green; ctx.lineWidth = 1
            ctx.beginPath()
            for k in 0..<120 { let x = 4 + Double(k) / 119 * (W - 8), v = 30 + 18 * sin(Double(k) * 0.21 + t) * cos(Double(k) * 0.05); if k == 0 { ctx.moveTo(x, v) } else { ctx.lineTo(x, v) } }
            ctx.stroke()
            ctx.strokeStyle = PL.rgba(PL.C.pink, 0.6); ctx.lineWidth = 0.5
            ctx.beginPath(); ctx.moveTo(4, 56); ctx.lineTo(W - 4, 56); ctx.stroke()
            ctx.setLineDash([3, 2]); ctx.strokeStyle = PL.C.dim; ctx.lineWidth = 1
            ctx.beginPath(); ctx.moveTo(4, 62); ctx.lineTo(W - 4, 62); ctx.stroke(); ctx.setLineDash([])
            ctx.lineCap = .round; ctx.lineWidth = 4; ctx.strokeStyle = PL.C.lav
            ctx.beginPath(); ctx.moveTo(10, 74); ctx.lineTo(60, 74); ctx.stroke(); ctx.lineCap = .butt
            for k in 0..<6 {
                ctx.beginPath(); ctx.arc(80 + Double(k) * 16, 76, 3 + Double(k), 0, TAU)
                if k % 2 == 0 { ctx.fillStyle = PL.C.fg; ctx.fill() } else { ctx.strokeStyle = PL.C.amber; ctx.lineWidth = 1; ctx.stroke() }
            }
            ctx.beginPath(); ctx.arc(W - 30, 40, 18, -Double.pi / 2, -Double.pi / 2 + TAU * fract(t * 0.2)); ctx.strokeStyle = PL.C.pink; ctx.lineWidth = 2; ctx.stroke()
            ctx.strokeRect(4.5, 90.5, 40, 20)
        case 2:
            // fills: area chart (non-convex) with gradient, gradient rect, pattern, clip
            let g = ctx.createLinearGradient(0, 10, 0, 70)
            g.addColorStop(0, PL.rgba(PL.C.lav, 0.7)); g.addColorStop(1, PL.rgba(PL.C.lav, 0))
            ctx.fillGradient = g
            ctx.beginPath(); ctx.moveTo(4, 70)
            for k in 0..<80 { let x = 4 + Double(k) / 79 * (W - 8); ctx.lineTo(x, 40 - 25 * abs(sin(Double(k) * 0.17 + t))) }
            ctx.lineTo(W - 4, 70); ctx.closePath(); ctx.fill()
            let g2 = ctx.createLinearGradient(4, 0, W - 4, 0)
            g2.addColorStop(0, PL.C.green); g2.addColorStop(0.5, PL.C.amber); g2.addColorStop(1, PL.C.pink)
            ctx.fillGradient = g2; ctx.fillRect(4, 76, W - 8, 6)
            ctx.save(); ctx.beginPath(); ctx.rect(4, 86, 40, 20); ctx.clip()
            ctx.fillStyle = PL.C.fg; for k in 0..<10 { ctx.fillRect(Double(k) * 8, 84, 4, 30) }
            ctx.restore()
            ctx.fillPattern = ctx.createPattern(bm); ctx.fillRect(50, 86, 60, 20)
        default:
            // images: bitmap (nearest + smooth), offscreen canvas
            off.ctx.clearRect(0, 0, off.w, off.h)
            off.ctx.fillStyle = PL.C.pink; off.ctx.fillRect(0, 0, off.w * fract(t * 0.3), off.h)
            off.ctx.font = PL.font(8, 700); off.ctx.fillStyle = PL.C.bg; off.ctx.textBaseline = .middle; off.ctx.fillText("OFF", 3, 10)
            ctx.imageSmoothingEnabled = false; ctx.drawImage(bm, 4, 4, 64, 32)
            ctx.imageSmoothingEnabled = true; ctx.drawImage(bm, 72, 4, 64, 32)
            ctx.drawImage(off, 0, 0, Double(off.pixelWidth), Double(off.pixelHeight), 4, 44, 80, 40)
            ctx.globalAlpha = 0.5; ctx.drawImage(off, 0, 0, Double(off.pixelWidth), Double(off.pixelHeight), 90, 44, 40, 20); ctx.globalAlpha = 1
        }
    }
}
