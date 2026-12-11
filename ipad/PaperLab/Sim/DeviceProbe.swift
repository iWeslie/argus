// =====================================================================
// ARGUS (iPad) — real device probes (Mach / BSD / Network.framework)
//   per-core CPU ticks      host_processor_info(PROCESSOR_CPU_LOAD_INFO)
//   load averages           host_statistics(HOST_LOAD_INFO)
//   VM page counts          host_statistics64(HOST_VM_INFO64), vm.swapusage, kern.memorystatus_level
//   this app's threads      task_threads + thread_info(THREAD_EXTENDED_INFO / THREAD_IDENTIFIER_INFO)
//   network interfaces      getifaddrs (AF_LINK if_data byte / packet counters, AF_INET / AF_INET6 addresses)
//   network latency         NWConnection TCP connect time to a few well-known hosts
// iPadOS sandboxing: other apps' processes, GPU utilisation / temperature / power, CPU clocks and
// socket tables are not visible to an app, so those panels stay simulated.
// Sim.realTick (Sim.swift) folds these samples into PL.sim at 4 Hz.
// =====================================================================
import Foundation
import Darwin
import Network
import QuartzCore

struct ThreadSample {
    let tid: UInt64
    let name: String
    let cpu: Double          // % of one core
    let time: Double         // cumulative user + system seconds
    let state: String        // R / S / D / T
    let prio: Int
    let isMain: Bool
}

struct IfaceSample {
    let name: String
    var v4: String? = nil
    var v6: String? = nil
    var up = false
    var ib: UInt32 = 0, ob: UInt32 = 0, ip: UInt32 = 0, op: UInt32 = 0, drops: UInt32 = 0
    var hasLink = false
}

struct VMSample {
    var total = 0.0, app = 0.0, wired = 0.0, compressed = 0.0, cached = 0.0, free = 0.0   // GB
    var swapUsed = 0.0, swapTotal = 0.0                                                    // GB
    var level: Double? = nil                                                               // kern.memorystatus_level (0..1 available)
}

final class DeviceProbe {
    /// real data on by default; `-real 0` restores the fully simulated (web-identical) dashboard
    static let enabled: Bool = (LaunchArgs.int("real") ?? 1) != 0
    /// panels whose data come from this device (drawn with the cyan LIVE marker)
    static let livePanels: Set<String> = ["procs", "cores", "memory", "host", "netio", "latency"]
    static func isLive(_ id: String) -> Bool { enabled && livePanels.contains(id) }
    static let shared = DeviceProbe()

    private let host = mach_host_self()
    let pageSize: Double
    let userName: String = {
        if let pw = getpwuid(getuid()), let n = pw.pointee.pw_name { return String(cString: n) }
        return "mobile"
    }()
    let processName = ProcessInfo.processInfo.processName
    let pid = Int(getpid())
    /// performance-level split (hw.perflevel0 = P cores, hw.perflevel1 = E cores)
    let eCores: Int
    let pCores: Int
    /// the main thread's Mach port (the probe is created on the main thread by Sim.init)
    private let mainPort: mach_port_t = Thread.isMainThread ? pthread_mach_thread_np(pthread_self()) : 0

    private init() {
        var ps: vm_size_t = 0
        host_page_size(host, &ps)
        pageSize = Double(ps > 0 ? ps : 16384)
        pCores = DeviceProbe.sysctlInt("hw.perflevel0.logicalcpu") ?? 0
        eCores = DeviceProbe.sysctlInt("hw.perflevel1.logicalcpu") ?? 0
        _ = coreLoads()   // prime the tick counters
    }

    static func sysctlInt(_ name: String) -> Int? {
        var v: Int32 = 0
        var sz = MemoryLayout<Int32>.size
        return sysctlbyname(name, &v, &sz, nil, 0) == 0 ? Int(v) : nil
    }

    // ------------------------------------------------------------ CPU
    private var prevTicks: [UInt32] = []
    /// per-core busy fraction since the previous call, plus the aggregate user / system split (0..1)
    func coreLoads() -> (loads: [Double], usr: Double, sys: Double)? {
        var n: natural_t = 0
        var arr: processor_info_array_t? = nil
        var cnt: mach_msg_type_number_t = 0
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &n, &arr, &cnt) == KERN_SUCCESS, let a = arr else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: a)), vm_size_t(Int(cnt) * MemoryLayout<integer_t>.stride)) }
        let m = Int(CPU_STATE_MAX)
        var ticks = [UInt32](repeating: 0, count: Int(n) * m)
        for i in 0..<ticks.count { ticks[i] = UInt32(bitPattern: a[i]) }
        defer { prevTicks = ticks }
        if prevTicks.count != ticks.count { return nil }
        var loads = [Double](repeating: 0, count: Int(n))
        var su = 0.0, ss = 0.0, st = 0.0
        for c in 0..<Int(n) {
            let b = c * m
            let du = Double(ticks[b + Int(CPU_STATE_USER)] &- prevTicks[b + Int(CPU_STATE_USER)]) + Double(ticks[b + Int(CPU_STATE_NICE)] &- prevTicks[b + Int(CPU_STATE_NICE)])
            let ds = Double(ticks[b + Int(CPU_STATE_SYSTEM)] &- prevTicks[b + Int(CPU_STATE_SYSTEM)])
            let di = Double(ticks[b + Int(CPU_STATE_IDLE)] &- prevTicks[b + Int(CPU_STATE_IDLE)])
            let tot = du + ds + di
            loads[c] = tot > 0 ? (du + ds) / tot : 0
            su += du; ss += ds; st += tot
        }
        return (loads, st > 0 ? su / st : 0, st > 0 ? ss / st : 0)
    }

    /// 1 / 5 / 15 minute load averages
    func loadAverages() -> [Double]? {
        var li = host_load_info_data_t()
        var c = mach_msg_type_number_t(MemoryLayout<host_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &li) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { host_statistics(host, HOST_LOAD_INFO, $0, &c) }
        }
        if kr != KERN_SUCCESS { return nil }
        let s = Double(LOAD_SCALE)
        return [Double(li.avenrun.0) / s, Double(li.avenrun.1) / s, Double(li.avenrun.2) / s]
    }

    // ------------------------------------------------------------ memory
    func vm() -> VMSample? {
        var v = vm_statistics64_data_t()
        var c = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &v) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { host_statistics64(host, HOST_VM_INFO64, $0, &c) }
        }
        if kr != KERN_SUCCESS { return nil }
        let g = pageSize / 1073741824
        var s = VMSample()
        s.total = Double(ProcessInfo.processInfo.physicalMemory) / 1073741824
        s.wired = Double(v.wire_count) * g
        s.compressed = Double(v.compressor_page_count) * g
        s.app = max(0, Double(v.internal_page_count) - Double(v.purgeable_count)) * g
        s.cached = (Double(v.external_page_count) + Double(v.purgeable_count)) * g
        s.free = (Double(v.free_count) + Double(v.speculative_count)) * g
        var xs = xsw_usage()
        var sz = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &xs, &sz, nil, 0) == 0 {
            s.swapUsed = Double(xs.xsu_used) / 1073741824
            s.swapTotal = Double(xs.xsu_total) / 1073741824
        }
        if let lv = DeviceProbe.sysctlInt("kern.memorystatus_level"), lv > 0, lv <= 100 { s.level = Double(lv) / 100 }
        return s
    }

    // ------------------------------------------------------------ threads of this process
    private var prevThreadTime: [UInt64: Double] = [:]
    private var prevThreadT = 0.0
    func threads() -> [ThreadSample] {
        var list: thread_act_array_t? = nil
        var n: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &n) == KERN_SUCCESS, let L = list else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: L)), vm_size_t(Int(n) * MemoryLayout<thread_t>.stride)) }
        let now = CACurrentMediaTime()
        let dt = prevThreadT > 0 ? now - prevThreadT : 0
        var out: [ThreadSample] = []
        out.reserveCapacity(Int(n))
        var times: [UInt64: Double] = [:]
        for i in 0..<Int(n) {
            let th = L[i]
            defer { mach_port_deallocate(mach_task_self_, th) }
            var ext = thread_extended_info_data_t()
            var c = mach_msg_type_number_t(MemoryLayout<thread_extended_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &ext) { p in
                p.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { thread_info(th, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &c) }
            }
            if kr != KERN_SUCCESS { continue }
            var idi = thread_identifier_info_data_t()
            var c2 = mach_msg_type_number_t(MemoryLayout<thread_identifier_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr2 = withUnsafeMutablePointer(to: &idi) { p in
                p.withMemoryRebound(to: integer_t.self, capacity: Int(c2)) { thread_info(th, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &c2) }
            }
            let tid = kr2 == KERN_SUCCESS ? idi.thread_id : UInt64(th)
            var name = withUnsafeBytes(of: ext.pth_name) { raw -> String in
                let b = raw.bindMemory(to: UInt8.self)
                let len = b.firstIndex(of: 0) ?? b.count
                return String(decoding: b[0..<len], as: UTF8.self)
            }
            let isMain = th == mainPort && mainPort != 0
            if isMain { name = "main" } else if name.isEmpty { name = "worker" }
            let time = Double(ext.pth_user_time + ext.pth_system_time) / 1e9
            times[tid] = time
            var cpu = Double(ext.pth_cpu_usage) / Double(TH_USAGE_SCALE) * 100
            if dt > 0.05, let p = prevThreadTime[tid] { cpu = max(0, (time - p) / dt * 100) }
            let st: String
            switch ext.pth_run_state {
            case TH_STATE_RUNNING: st = "R"
            case TH_STATE_UNINTERRUPTIBLE: st = "D"
            case TH_STATE_STOPPED, TH_STATE_HALTED: st = "T"
            default: st = "S"
            }
            out.append(ThreadSample(tid: tid, name: name, cpu: cpu, time: time, state: st, prio: Int(ext.pth_curpri), isMain: isMain))
        }
        prevThreadTime = times
        prevThreadT = now
        return out
    }

    /// whole-process CPU seconds (live + exited threads)
    func processCPUTime() -> Double {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        return Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6 + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
    }

    // ------------------------------------------------------------ network interfaces
    func interfaces() -> [IfaceSample] {
        var ifap: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        var map: [String: IfaceSample] = [:]
        var order: [String] = []
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let q = p {
            let ifa = q.pointee
            p = ifa.ifa_next
            let name = String(cString: ifa.ifa_name)
            if map[name] == nil { map[name] = IfaceSample(name: name); order.append(name) }
            let fl = Int32(ifa.ifa_flags)
            if fl & IFF_UP != 0 && fl & IFF_RUNNING != 0 { map[name]!.up = true }
            guard let sa = ifa.ifa_addr else { continue }
            switch Int32(sa.pointee.sa_family) {
            case AF_LINK:
                if let d = ifa.ifa_data {
                    let data = d.assumingMemoryBound(to: if_data.self).pointee
                    map[name]!.ib = data.ifi_ibytes; map[name]!.ob = data.ifi_obytes
                    map[name]!.ip = data.ifi_ipackets; map[name]!.op = data.ifi_opackets
                    map[name]!.drops = data.ifi_iqdrops
                    map[name]!.hasLink = true
                }
            case AF_INET:
                if map[name]!.v4 == nil { map[name]!.v4 = DeviceProbe.numericHost(sa, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            case AF_INET6:
                if map[name]!.v6 == nil, let s = DeviceProbe.numericHost(sa, socklen_t(MemoryLayout<sockaddr_in6>.size)), !s.lowercased().hasPrefix("fe80") { map[name]!.v6 = s }
            default: break
            }
        }
        return order.compactMap { map[$0] }
    }
    private static func numericHost(_ sa: UnsafeMutablePointer<sockaddr>, _ len: socklen_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sa, len, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return redacted(String(cString: buf))
    }
    /// `-redact 1` (screen recordings / screenshots): keep only the first group of every address
    private static let redact = LaunchArgs.int("redact") == 1
    private static func redacted(_ s: String) -> String {
        guard redact else { return s }
        if s.contains(":") { return (s.split(separator: ":").first.map(String.init) ?? "x") + ":x:x::x" }
        return (s.split(separator: ".").first.map(String.init) ?? "x") + ".x.x.x"
    }
    /// short kind label for an interface name (the table's 4-char protocol column)
    static func ifaceKind(_ n: String) -> String {
        if n == "en0" { return "wifi" }
        if n.hasPrefix("en") { return "eth" }
        if n.hasPrefix("pdp_ip") { return "cell" }
        if n.hasPrefix("utun") || n.hasPrefix("ipsec") { return "vpn" }
        if n.hasPrefix("awdl") { return "awdl" }
        if n.hasPrefix("llw") { return "llw" }
        if n.hasPrefix("lo") { return "lo" }
        if n.hasPrefix("ap") { return "ap" }
        if n.hasPrefix("bridge") { return "brdg" }
        if n.hasPrefix("anpi") { return "anpi" }
        return "if"
    }
    /// counted in the totals (VPN tunnels and loopback would double-count traffic)
    static func countsTraffic(_ n: String) -> Bool { !(n.hasPrefix("lo") || n.hasPrefix("utun") || n.hasPrefix("ipsec")) }

    /// plain-text dump of every probe (`-probeOut file`)
    func report() -> String {
        var o: [String] = ["perflevels P \(pCores) E \(eCores) · page \(Int(pageSize))"]
        o.append("cores " + (coreLoads().map { $0.loads.map { String(format: "%.2f", $0) }.joined(separator: " ") } ?? "nil"))
        o.append("load " + (loadAverages().map { $0.map { String(format: "%.2f", $0) }.joined(separator: " ") } ?? "nil"))
        if let v = vm() { o.append(String(format: "vm total %.1f app %.2f wired %.2f compr %.2f cached %.2f free %.2f swap %.2f/%.2f level %@", v.total, v.app, v.wired, v.compressed, v.cached, v.free, v.swapUsed, v.swapTotal, v.level.map { String($0) } ?? "nil")) } else { o.append("vm nil") }
        let th = threads()
        o.append("threads \(th.count): " + th.prefix(12).map { "\($0.name)[\($0.state) \(String(format: "%.1f", $0.cpu))]" }.joined(separator: " "))
        for f in interfaces() where f.hasLink && (f.ib > 0 || f.v4 != nil) { o.append("if \(f.name) up \(f.up) v4 \(f.v4 ?? "-") rx \(f.ib) tx \(f.ob) drops \(f.drops)") }
        let lat = PL.sim?.latency
        o.append("latency n \(lat?.n ?? -1) fails \(lat?.fails ?? -1) p50 \(lat?.p50 ?? -1) p99 \(lat?.p99 ?? -1)")
        return o.joined(separator: "\n") + "\n"
    }

    // ------------------------------------------------------------ latency probes
    let latency = LatencyProber()
}

/// TCP connect round trips to a rotating set of hosts (one probe every 0.4 s, 3 s timeout)
final class LatencyProber {
    struct Target { let host: String; let port: UInt16; var label: String { "\(host):\(port)" } }
    struct Result { let ms: Double; let label: String; let ok: Bool }
    let targets = [
        Target(host: "www.apple.com", port: 443), Target(host: "captive.apple.com", port: 80), Target(host: "1.1.1.1", port: 443),
        Target(host: "8.8.8.8", port: 443), Target(host: "github.com", port: 443), Target(host: "www.icloud.com", port: 443),
    ]
    private let q = DispatchQueue(label: "argus.latency", qos: .utility)
    private let lock = NSLock()
    private var pending: [Result] = []
    private var timer: DispatchSourceTimer? = nil
    private var k = 0
    private(set) var inflight = 0
    /// per target: last RTT (ms, -1 = failed / never) and whether a probe is in flight
    private var last: [String: Double] = [:]
    private var busy: Set<String> = []

    func start() {
        if timer != nil { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.2, repeating: 0.4, leeway: .milliseconds(40))
        t.setEventHandler { [weak self] in self?.fire() }
        t.resume()
        timer = t
    }
    func stop() { timer?.cancel(); timer = nil }

    private func fire() {
        let tg = targets[k % targets.count]; k += 1
        if busy.contains(tg.label) { return }
        busy.insert(tg.label)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 3
        tcp.noDelay = true
        let c = NWConnection(host: NWEndpoint.Host(tg.host), port: NWEndpoint.Port(rawValue: tg.port)!, using: NWParameters(tls: nil, tcp: tcp))
        let t0 = CACurrentMediaTime()
        var done = false
        let finish: (Bool) -> Void = { [weak self] ok in
            guard let s = self, !done else { return }
            done = true
            let ms = (CACurrentMediaTime() - t0) * 1000
            c.cancel()
            s.busy.remove(tg.label)
            s.last[tg.label] = ok ? ms : -1
            s.lock.lock(); s.pending.append(Result(ms: ms, label: tg.label, ok: ok)); if s.pending.count > 256 { s.pending.removeFirst(s.pending.count - 256) }; s.lock.unlock()
        }
        c.stateUpdateHandler = { st in
            switch st {
            case .ready: finish(true)
            case .failed, .waiting: finish(false)
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 3) { finish(false) }
    }

    /// results since the last drain (main thread)
    func drain() -> [Result] {
        lock.lock(); defer { lock.unlock() }
        let r = pending; pending.removeAll(keepingCapacity: true)
        return r
    }
}
