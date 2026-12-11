// Debug self-tests driven from launch arguments (no UI automation needed):
//   -selfTest gestures   synthesises touch sequences into the stage (drag, pinch + twist, double tap)
//                        and logs how far the world point under the fingers drifts (px) — the web
//                        build's zoomprobe, for the native input path.
import Foundation
import QuartzCore
import UIKit

final class SelfTest {
    private weak var lab: Lab?
    private var step = 0
    private var t0 = 0.0
    private var log: [String] = []
    private var anchorWorld = SIMD2<Double>(0, 0)
    private var maxDrift = 0.0
    private let mode: String
    private var lastX = 0.0

    init?(lab: Lab) {
        guard let m = LaunchArgs.str("selfTest") else { return nil }
        self.lab = lab; mode = m
    }

    private func worldAt(_ s: Stage, _ x: Double, _ y: Double) -> SIMD2<Double> {
        guard let p = s.unproject(x, y) else { return .zero }
        return SIMD2(p.x, p.y)
    }
    private func screenOf(_ s: Stage, _ w: SIMD2<Double>) -> SIMD2<Double> { let p = s.project(w.x, w.y, 0); return SIMD2(p.x, p.y) }

    /// called once per frame by the Lab after the stage update
    func frame() {
        if mode == "ui" { uiFrame(); return }
        guard let lab = lab, mode == "gestures" else { return }
        let s = lab.stage
        let now = PL.time.real
        if now < 3 { return }
        if t0 == 0 { t0 = now }
        let t = now - t0
        let cx = s.w * 0.5, cy = s.h * 0.5
        switch step {
        case 0:   // one-finger drag 200 px right over 0.5 s; the grabbed point must stay under the finger
            s.pointerDown(id: 1, x: cx, y: cy, touch: true)
            anchorWorld = worldAt(s, cx, cy)
            step = 1; t0 = now
        case 1:
            // the camera was updated with the previous move: the anchor must sit under that finger position
            if lastX > cx + 20 { let sp = screenOf(s, anchorWorld); maxDrift = max(maxDrift, hypot(sp.x - lastX, sp.y - cy)) }
            let k = min(1, t / 0.5)
            let x = cx + 200 * k
            s.pointerMove(id: 1, x: x, y: cy, touch: true)
            lastX = x
            if k >= 1 { s.pointerUp(id: 1, x: x, y: cy, touch: true); log.append(String(format: "drag: max drift %.2f px (autopilot %@)", maxDrift, s.autopilot ? "on" : "off")); step = 2; t0 = now; maxDrift = 0 }
        case 2:   // pinch out 2x around a point off-centre + 20° twist over 0.8 s, then let the glide settle
            let px = cx + 120, py = cy - 60
            s.pointerDown(id: 2, x: px - 50, y: py, touch: true)
            s.pointerDown(id: 3, x: px + 50, y: py, touch: true)
            anchorWorld = worldAt(s, px, py)
            step = 3; t0 = now
        case 3:
            let px = cx + 120, py = cy - 60
            let k = min(1, t / 0.8)
            let d = 50 * (1 + k), a = k * 20 * Double.pi / 180
            s.pointerMove(id: 2, x: px - d * cos(a), y: py - d * sin(a), touch: true)
            s.pointerMove(id: 3, x: px + d * cos(a), y: py + d * sin(a), touch: true)
            if k >= 1 {
                s.pointerUp(id: 2, x: px - d * cos(a), y: py - d * sin(a), touch: true)
                s.pointerUp(id: 3, x: px + d * cos(a), y: py + d * sin(a), touch: true)
                step = 4; t0 = now
            }
        case 4:
            let px = cx + 120, py = cy - 60
            let sp = screenOf(s, anchorWorld)
            maxDrift = max(maxDrift, hypot(sp.x - px, sp.y - py))
            if t > 1.2 {
                log.append(String(format: "pinch 2x + twist: anchor drift after settle %.2f px (max during glide %.2f px), vh %.3f", hypot(sp.x - px, sp.y - py), maxDrift, s.cam.p.vh))
                step = 5; t0 = now
            }
        case 5:   // double tap -> autopilot back on
            s.pointerDown(id: 4, x: cx, y: cy, touch: true); s.pointerUp(id: 4, x: cx, y: cy, touch: true)
            s.pointerDown(id: 5, x: cx + 2, y: cy + 1, touch: true); s.pointerUp(id: 5, x: cx + 2, y: cy + 1, touch: true)
            log.append("double tap: autopilot \(s.autopilot ? "on" : "off")")
            step = 6
        case 6:
            for l in log { NSLog("[PL selftest] %@", l) }
            if let p = LaunchArgs.str("selfTestOut") { try? log.joined(separator: "\n").write(toFile: p, atomically: true, encoding: .utf8) }
            exit(0)
        default: break
        }
    }

    // ---------------------------------------------------------------- UI routing test (-selfTest ui)
    private var uiStep = 0, uiT = 0.0, uiKey = 1000, uiPaper = -1
    private func tap(_ p: CGPoint, touch: Bool = true) {
        guard let vc = LabViewController.current else { return }
        uiKey += 1
        vc.route(key: uiKey, p: p, isTouch: touch, phase: .began)
        vc.route(key: uiKey, p: p, isTouch: touch, phase: .ended)
    }
    private func swipe(_ a: CGPoint, _ b: CGPoint) {
        guard let vc = LabViewController.current else { return }
        uiKey += 1
        vc.route(key: uiKey, p: a, isTouch: true, phase: .began)
        for k in 1...6 { let t = CGFloat(k) / 6; vc.route(key: uiKey, p: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), isTouch: true, phase: .moved) }
        vc.route(key: uiKey, p: b, isTouch: true, phase: .ended)
    }
    private func check(_ name: String, _ ok: Bool, _ detail: String = "") { log.append("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  (" + detail + ")")") }
    private func uiFrame() {
        guard let lab = lab else { return }
        let now = PL.time.real
        if now < 3 || now - uiT < 0.4 { return }
        uiT = now
        let L = lab.layout
        let hdr = lab.header
        func mid(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
        switch uiStep {
        case 0: tap(mid(hdr.btnRects[0]))
        case 1: check("tap AUTO turns the autopilot off", !lab.stage.autopilot); tap(mid(hdr.btnRects[0]))
        case 2: check("tap AUTO again turns it back on", lab.stage.autopilot)
            if let e = lab.panels.entry("feed") { tap(CGPoint(x: e.titleRect.minX + 30, y: e.titleRect.midY)) }
        case 3: check("tap a panel title opens the inspector", lab.panels.expanded?.info.id == "feed", lab.panels.expanded?.info.id ?? "none")
            let r = L.inspector; swipe(CGPoint(x: r.midX + 150, y: r.minY + 20), CGPoint(x: r.midX - 150, y: r.minY + 24))
        case 4: check("swipe left on the inspector pages to the next panel", lab.panels.expanded?.info.id == "solver", lab.panels.expanded?.info.id ?? "none")
            tap(mid(lab.xbarHit.prev))
        case 5: check("tap ← goes back", lab.panels.expanded?.info.id == "feed", lab.panels.expanded?.info.id ?? "none")
            tap(CGPoint(x: 8, y: L.viewport.height - 8))
        case 6: check("tap the scrim closes the inspector", lab.panels.expanded == nil)
            // tap paper 20's band segment on the stage
            let s = lab.stage
            uiPaper = -1
            for i in 0..<64 {
                let a = PL.sim.paperAngle(i), pr = s.project(cos(a) * 1.18, sin(a) * 1.18, 0)
                if pr.visible && pr.x > 120 && pr.x < s.w - 120 && pr.y > 120 && pr.y < s.h - 120 { uiPaper = i; tap(CGPoint(x: L.stageInner.minX + pr.x, y: L.stageInner.minY + pr.y)); break }
            }
        case 7: check("tap a paper on the ring selects it", uiPaper >= 0 && PL.selected() == uiPaper, "tapped P\(uiPaper + 1), selected \(PL.selected())")
            tap(CGPoint(x: L.stageInner.minX + 40, y: L.stageInner.maxY - 300))
        case 8: check("tap empty stage clears the selection", PL.selected() == -1, "selected \(PL.selected())")
            if let e = lab.panels.entry("agents") { tap(CGPoint(x: e.bodyRect.minX + 20, y: e.bodyRect.minY + 6)) }
        case 9:
            let ap = PL.sim.agents[0].paper
            check("tap an agent row selects its paper", PL.selected() >= 0, "selected \(PL.selected()) agent01 paper \(ap)")
            tap(mid(hdr.btnRects[4]))
        case 10: check("tap ? opens help", lab.help); tap(CGPoint(x: 20, y: 20))
        case 11: check("tap closes help", !lab.help); tap(mid(hdr.btnRects[1]))
        case 12: check("CINEMA hides the panels", lab.cinema && lab.layout.stage.width > 1300, "stage w \(Int(lab.layout.stage.width))"); tap(mid(hdr.btnRects[1]))
        case 13: check("CINEMA off restores the dashboard", !lab.cinema && lab.layout.panels["feed"] != nil)
            tap(CGPoint(x: lab.layout.phasebar.minX + lab.layout.phasebar.width * 0.65, y: lab.layout.phasebar.midY))
        case 14: check("tap phase segment 4 jumps to VALIDATE", PL.sim.phase == 3, "phase \(PL.sim.phase)")
            for l in log { NSLog("[PL selftest] %@", l) }
            if let p = LaunchArgs.str("selfTestOut") { try? log.joined(separator: "\n").write(toFile: p, atomically: true, encoding: .utf8) }
            exit(0)
        default: break
        }
        uiStep += 1
    }
}
