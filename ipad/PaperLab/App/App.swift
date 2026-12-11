// =====================================================================
// ARGUS (iPad) — app + scene delegates
// =====================================================================
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        if let out = LaunchArgs.str("probeOut") {
            // diagnostics: what the real-device probes return on this device (relative path = Documents/)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                let path = out.hasPrefix("/") ? out : NSHomeDirectory() + "/Documents/" + out
                try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try? DeviceProbe.shared.report().write(toFile: path, atomically: true, encoding: .utf8)
            }
        }
        #if targetEnvironment(macCatalyst)
        // launched in the background (tests, `open -g`): Catalyst sometimes never connects the window scene
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if application.connectedScenes.isEmpty { application.requestSceneSessionActivation(nil, userActivity: nil, options: nil, errorHandler: nil) }
        }
        #endif
        return true
    }
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        c.delegateClass = SceneDelegate.self
        return c
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: ws)
        w.backgroundColor = UIColor(red: 7 / 255, green: 7 / 255, blue: 7 / 255, alpha: 1)
        #if targetEnvironment(macCatalyst)
        if let tb = ws.titlebar { tb.titleVisibility = .hidden; tb.toolbar = nil }
        let sz = LaunchArgs.windowSize ?? CGSize(width: 1376, height: 1032)
        ws.sizeRestrictions?.minimumSize = CGSize(width: 480, height: 480)
        ws.sizeRestrictions?.maximumSize = CGSize(width: 4000, height: 3000)
        if LaunchArgs.windowSize != nil { ws.sizeRestrictions?.minimumSize = sz; ws.sizeRestrictions?.maximumSize = sz }
        #endif
        w.rootViewController = LabViewController()
        window = w
        w.makeKeyAndVisible()
    }
    func sceneDidBecomeActive(_ scene: UIScene) { UIApplication.shared.isIdleTimerDisabled = true }
    func sceneWillResignActive(_ scene: UIScene) { UIApplication.shared.isIdleTimerDisabled = false }
}

/// deep-link style launch arguments (the web build's URL params), for testing and screenshots:
///   -shot 3 -manual 1 -pause 1 -cinema 1 -expand feed -paper P20 -warm 30 -q 2 -solo ring,network
///   -snap /path/out.png -snapAfter 6 -window 1376x1032 -perfLog /path/perf.txt -perfFor 30 -quit 40
///   -redact 1   mask network addresses (for screen recordings)
enum LaunchArgs {
    static let args: [String: String] = {
        var d: [String: String] = [:]
        let a = ProcessInfo.processInfo.arguments
        var i = 1
        while i < a.count {
            if a[i].hasPrefix("-"), i + 1 < a.count { d[String(a[i].dropFirst())] = a[i + 1]; i += 2 } else { i += 1 }
        }
        return d
    }()
    static func int(_ k: String) -> Int? { args[k].flatMap { Int($0) } }
    static func double(_ k: String) -> Double? { args[k].flatMap { Double($0) } }
    static func str(_ k: String) -> String? { args[k] }
    static var windowSize: CGSize? {
        guard let s = args["window"] else { return nil }
        let p = s.split(separator: "x").compactMap { Double($0) }
        return p.count == 2 ? CGSize(width: p[0], height: p[1]) : nil
    }
}
