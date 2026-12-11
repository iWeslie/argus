// Debug: a minimal stage module exercising the primitive templates + HDR / bloom / trail (launch with -stageTest 1).
import Foundation
import Metal

final class StageTestModule: StageModule {
    let name = "stagetest"
    let order = 5
    var wantsTrail: Bool { true }
    private let lines = LineBatch()
    private let dyn = LineBatch(dynamic: true)
    private let pts = PointBatch(dynamic: true)
    func setup(_ s: Stage) {
        for r in [1.0, 1.045, 1.31, 1.325] {
            var p: [SIMD3<Float>] = []
            for k in 0...256 { let a = Double(k) / 256 * TAU; p.append(SIMD3(Float(cos(a) * r), Float(sin(a) * r), 0)) }
            lines.add(p, color: SIMD4(0.9, 0.9, 0.9, 0.9), width: 1)
        }
        for k in 0..<64 {
            let a = Double(k) / 64 * TAU
            lines.add([SIMD3(Float(cos(a) * 1.345), Float(sin(a) * 1.345), 0), SIMD3(Float(cos(a) * 2.6), Float(sin(a) * 2.6), 0)], color: { t in SIMD4(1, 0.65, 0.7, 0.8 * (1 - t)) }, width: { _ in 0.8 })
        }
        lines.upload()
    }
    func update(_ dt: Double, _ t: Double, _ s: Stage) {
        dyn.clear(); pts.clear()
        for k in 0..<12 {
            let a = t * 0.4 + Double(k) / 12 * TAU
            dyn.add([SIMD3(0, 0, 0.2), SIMD3(Float(cos(a)), Float(sin(a)), 0)], color: SIMD4(0.7, 0.85, 0.75, 1), width: 1.5)
            pts.add(Float(cos(a)), Float(sin(a)), 0, color: SIMD4(1.6, 1.6, 1.6, 1), size: 6, shape: Float(k % 5))
        }
    }
    func draw(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        lines.draw(enc, s, pipeline: s.pipeline(vs: "line_vs", fs: "line_fs", blend: .add))
        dyn.draw(enc, s, pipeline: s.pipeline(vs: "line_vs", fs: "line_fs", blend: .add))
        pts.draw(enc, s, pipeline: s.pipeline(vs: "point_vs", fs: "point_fs", blend: .add), uniforms: Optional<UnsafePointer<Float>>.none)
    }
    func drawTrail(_ s: Stage, _ enc: MTLRenderCommandEncoder) {
        pts.draw(enc, s, pipeline: s.pipeline(vs: "point_vs", fs: "point_fs", blend: .add), uniforms: Optional<UnsafePointer<Float>>.none)
    }
    func drawOverlay(_ s: Stage, _ ctx: Ctx) {
        let p = s.project(1.325, 0, 0)
        ctx.strokeStyle = PL.C.fg; ctx.lineWidth = 1
        ctx.beginPath(); ctx.moveTo(p.x, p.y); ctx.lineTo(p.x + 40, p.y - 30); ctx.lineTo(p.x + 90, p.y - 30); ctx.stroke()
        ctx.font = PL.font(9, 700); ctx.fillStyle = PL.C.fg; ctx.fillText("OVERLAY · \(s.qualityName()) · \(PL.toFixed(s.gpuMs, 2)) ms", p.x + 44, p.y - 34)
    }
}
