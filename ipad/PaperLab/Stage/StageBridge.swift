// =====================================================================
// Cross-module hooks between stage modules (the web build's PL.network /
// PL.streaks / PL.fibers / PL.ring / PL.overlay objects). Each module fills
// in its own entries in setup(); readers must tolerate the defaults (module
// not running), exactly as the web modules did with `PL.x && PL.x.fn`.
// =====================================================================
import Foundation
import simd

/// VALIDATE refresh beam (PL.streaks.scan): {on, fade, a (world angle), a0, k 0..1, t[i] = sim time it passed paper i}
final class ScanState {
    var on = false
    var fade = 0.0
    var a = 0.0
    var a0 = 0.0
    var k = 0.0
    var t = [Double](repeating: -1e4, count: 64)
    var passed = [Bool](repeating: false, count: 64)
}

/// a fibers.js plug-in (PL.fibers.landings()): newest last
struct Landing {
    var paper: Int
    var agent: Int
    var kind: String       // "dispatch" | "ambient" | "probe"
    var visible: Bool      // rail point on screen
    var angle: Double      // world angle of the plug point
    var t: Double          // fibers clock (sim seconds)
    var x: Double, y: Double, z: Double
}

/// a live bundle head (PL.fibers.active())
struct FiberHead {
    var kind: Int
    var agent: Int
    var paper: Int
    var h: Double
    var head: SIMD3<Double>
    var landed: Bool
}

enum StageBridge {
    // network.js
    /// CURRENT world position of agent i's output node (lens + drift applied, same as the shaders)
    static var networkOutputNode: ((Int) -> SIMD3<Double>)? = nil
    /// dispatch -> forward pass reaches the output node after this many seconds
    static var networkPassDuration: Double = 0
    static var networkRunning = false
    /// departure direction of agent i's output node (PL.network.outputDir)
    static var networkOutputDir: ((Int) -> SIMD3<Double>)? = nil
    /// PL.network.nodes.length / PL.network.nodeWorld(id): sources for ambient + probe bundles
    static var networkNodeCount: Int = 0
    static var networkNodeWorld: ((Int) -> SIMD3<Double>)? = nil

    // streaks.js
    static let streaksScan = ScanState()
    /// world radius of paper i's wedge tip right now
    static var streaksTip: ((Int) -> Double)? = nil
    /// debug: fire a synthetic landing beat (paper, age, gain)
    static var streaksBurst: ((Int, Double, Double) -> Void)? = nil
    static var streaksRunning = false

    // fibers.js
    static var fibersLandings: ((Double) -> [Landing])? = nil
    static var fibersActive: (() -> [FiberHead])? = nil
    static var fibersRunning = false

    // ring.js
    static var ringRunning = false

    // overlay.js
    static var overlayRunning = false
    /// stage-local CSS px rects the overlay keeps clear (HUD blocks)
    static var overlayKeepout: (() -> [CGRect])? = nil
    /// overlay: programmatic select (paper or -1)
    static var overlaySelect: ((Int) -> Void)? = nil
}
