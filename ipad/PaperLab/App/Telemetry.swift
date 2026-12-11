// =====================================================================
// ARGUS (iPad) — real device telemetry -> PL.sim.host
// (the web build read browser APIs; here: Metal device, memory footprint,
// thermal state, Low Power Mode, battery, display, network path)
// =====================================================================
import UIKit
import Metal
import Network

final class Telemetry {
    private var acc = 1.0
    private let monitor = NWPathMonitor()
    private var online = true
    private var conn: String? = nil
    private var netFlags = (exp: false, con: false, v4: false, v6: false)
    private let model: String = {
        var u = utsname(); uname(&u)
        let m = Mirror(reflecting: u.machine).children.compactMap { $0.value as? Int8 }.filter { $0 != 0 }.map { Character(UnicodeScalar(UInt8($0))) }
        return String(m)
    }()

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        monitor.pathUpdateHandler = { [weak self] p in
            let on = p.status == .satisfied
            let c: String? = p.usesInterfaceType(.wifi) ? "wifi" : p.usesInterfaceType(.cellular) ? "cellular" : p.usesInterfaceType(.wiredEthernet) ? "ethernet" : nil
            let fl = (exp: p.isExpensive, con: p.isConstrained, v4: p.supportsIPv4, v6: p.supportsIPv6)
            DispatchQueue.main.async { self?.online = on; self?.conn = c; self?.netFlags = fl }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    static func footprint() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) : nil
    }

    func frame(_ rdt: Double, view: UIView, cpuMs: Double) {
        acc += rdt
        if acc < 0.5 { return }
        acc = 0
        let h = PL.sim.host
        h.fps = PL.time.fps
        h.frameMs = PL.time.frameMs
        h.cpuMs = cpuMs
        h.gpuMs = PL.stage?.gpuMs ?? -1
        h.memFootprint = Telemetry.footprint()
        #if os(iOS) && !targetEnvironment(macCatalyst)
        let avail = Double(os_proc_available_memory())
        if let f = h.memFootprint, avail > 0 { h.memLimit = f + avail }
        #endif
        let scr = view.window?.windowScene?.screen ?? UIScreen.main
        h.dpr = Double(scr.scale)
        h.screenW = Double(scr.bounds.width); h.screenH = Double(scr.bounds.height)
        h.nativeW = Double(scr.nativeBounds.width); h.nativeH = Double(scr.nativeBounds.height)
        h.viewportW = Double(view.bounds.width); h.viewportH = Double(view.bounds.height)
        h.maxFPS = scr.maximumFramesPerSecond
        #if targetEnvironment(macCatalyst)
        h.platform = "macOS (Catalyst) " + ProcessInfo.processInfo.operatingSystemVersionString
        #else
        h.platform = UIDevice.current.systemName + " " + UIDevice.current.systemVersion
        #endif
        h.model = model
        h.deviceName = UIDevice.current.model
        h.online = online
        h.connType = conn
        h.netExpensive = netFlags.exp; h.netConstrained = netFlags.con; h.netIPv4 = netFlags.v4; h.netIPv6 = netFlags.v6
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: h.thermal = "nominal"
        case .fair: h.thermal = "fair"
        case .serious: h.thermal = "serious"
        case .critical: h.thermal = "critical"
        @unknown default: h.thermal = "nominal"
        }
        h.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let bl = UIDevice.current.batteryLevel
        if bl >= 0 { let s = UIDevice.current.batteryState; h.battery = (Double(bl), s == .charging || s == .full) } else { h.battery = nil }
        h.uptime = PL.uptime()
        h.pageUptime = PL.time.real
        h.gpu = Gfx.shared.device.name
        if let st = PL.stage, st.ready {
            h.stageW = st.pw; h.stageH = st.ph; h.stageDpr = st.dpr; h.quality = st.qualityName(); h.hdr = st.hdr; h.samples = st.samples
        }
        h.errors = PL.errors.count
        let sz = view.bounds.size
        h.orientation = sz.width >= sz.height ? "landscape" : "portrait"
        PL.sim.series.fps.push(PL.time.fps)
        PL.sim.series.frameMs.push(PL.time.frameMs)
        if let f = h.memFootprint { PL.sim.series.heap.push(f / 1048576) }
    }
}
