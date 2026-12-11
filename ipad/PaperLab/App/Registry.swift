// =====================================================================
// ARGUS (iPad) — module registry (the web build's PL.panel / PL.stageModule
// calls, which ran at script load). One line per panel / stage module.
// =====================================================================
import Foundation

enum Registry {
    static func makePanel(_ id: String) -> Panel? {
        if LaunchArgs.str("canvasTest") == "1", let i = PANELS.firstIndex(where: { $0.id == id }), i >= 8 && i < 12 { return CanvasTestPanel(i - 8) }
        switch id {
        case "agents": return AgentsPanel()
        case "feed": return FeedPanel()
        case "solver": return SolverPanel()
        case "workspace": return WorkspacePanel()
        case "diff": return DiffPanel()
        case "routes": return RoutesPanel()
        case "validation": return ValidationPanel()
        case "index": return IndexPanel()
        case "pipeline": return PipelinePanel()
        case "latency": return LatencyPanel()
        case "netio": return NetioPanel()
        case "bus": return BusPanel()
        case "gpu": return GpuPanel()
        case "tokens": return TokensPanel()
        case "attention": return AttentionPanel()
        case "training": return TrainingPanel()
        case "procs": return ProcsPanel()
        case "cores": return CoresPanel()
        case "memory": return MemoryPanel()
        case "host": return HostPanel()
        default: return nil
        }
    }
    static func makeStageModules() -> [StageModule] {
        var m: [StageModule] = []
        if LaunchArgs.str("stageTest") == "1" { m.append(StageTestModule()) }
        m.append(StreaksModule())
        m.append(NetworkModule())
        m.append(RingModule())
        m.append(FibersModule())
        m.append(OverlayModule())
        return m
    }
}
