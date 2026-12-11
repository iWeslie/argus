// =====================================================================
// ARGUS (iPad) — event bus (PL.bus)
//   PL.bus.on(.dispatch) { e in ... }  -> returns an unsubscribe token
//   PL.bus.onAny { e in ... }          ('*' listeners; e.type tells the kind)
//   PL.bus.emit(Ev(.select, paper: 3, source: "feed"))
// One flat event struct carries every payload of the web catalogue (see the
// header of js/sim.js); unused fields keep their defaults.
// =====================================================================
import Foundation

enum EvType: Int, CaseIterable {
    case dispatch, land, complete, status, outcome, log, match, annotate, phase, proc, gc, alert, plug
    case select, hover, xhair, autopilot, quality, dpr, fontsready, glrestored
}

struct Ev {
    var type: EvType
    // shared ids
    var paper: Int = -1
    var agent: Int = -1
    // dispatch / land / complete
    var role: String = ""
    var travel: Double = 0
    var ok: Bool = false
    // status
    var from: String = ""
    var to: String = ""
    // outcome: "match" | "review"
    var result: String = ""
    // log
    var line: FeedLine? = nil
    var verb: String = ""
    var seq: String = ""
    // match
    var method: Int = -1
    var scene: Int = -1
    var value: Double = 0
    var kind: Int = 0
    // annotate
    var title: String = ""
    var expr: String = ""
    var ttl: Double = 0
    // phase
    var index: Int = 0
    var name: String = ""
    // proc: procKind "spawn" | "exit"
    var procKind: String = ""
    var proc: Proc? = nil
    // gc
    var freed: Double = 0
    // alert: level "warn" | "crit", text
    var level: String = ""
    var text: String = ""
    // select / hover / xhair source
    var source: String = ""
    var age: Double? = nil
    // autopilot
    var on: Bool = false
    // quality: index = level, name
    // plug (fibers.js): kind 0 dispatch / 1 ambient / 2 probe -> plugKind; visible; angle (world); t (sim time); gain
    var plugKind: String = ""
    var visible: Bool = false
    var angle: Double = 0
    var t: Double = 0
    var gain: Double = 0
    var x: Double = 0
    var y: Double = 0
    var z: Double = 0

    init(_ type: EvType) { self.type = type }
    init(_ type: EvType, paper: Int, source: String = "") { self.type = type; self.paper = paper; self.source = source }
}

final class Bus {
    typealias Fn = (Ev) -> Void
    private var map: [[(id: Int, fn: Fn)]] = Array(repeating: [], count: EvType.allCases.count)
    private var any: [(id: Int, fn: Fn)] = []
    private var nextId = 1

    struct Token { let type: EvType?; let id: Int }

    @discardableResult func on(_ type: EvType, _ fn: @escaping Fn) -> Token {
        let id = nextId; nextId += 1
        map[type.rawValue].append((id, fn))
        return Token(type: type, id: id)
    }
    @discardableResult func onAny(_ fn: @escaping Fn) -> Token {
        let id = nextId; nextId += 1
        any.append((id, fn))
        return Token(type: nil, id: id)
    }
    func off(_ t: Token) {
        if let ty = t.type { map[ty.rawValue].removeAll { $0.id == t.id } } else { any.removeAll { $0.id == t.id } }
    }
    @discardableResult func once(_ type: EvType, _ fn: @escaping Fn) -> Token {
        var tok: Token? = nil
        tok = on(type) { [weak self] e in if let t = tok { self?.off(t) }; fn(e) }
        return tok!
    }
    func emit(_ e: Ev) {
        let list = map[e.type.rawValue]
        for l in list { l.fn(e) }
        if !any.isEmpty { for l in any { l.fn(e) } }
    }
    func emit(_ type: EvType) { emit(Ev(type)) }
}
