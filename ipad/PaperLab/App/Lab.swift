// =====================================================================
// ARGUS (iPad) — boot + frame loop (port of js/main.js)
// Order per frame (MTKView display link, up to 120 Hz on ProMotion):
//   sim.update -> stage.update (camera, modules) -> CPU governor -> panels
//   (each due panel records into its retained canvas) -> header -> record
//   the main pass (chrome, panel textures, stage composite, overlay, header,
//   inspector, help) -> GPU: [canvas passes] [stage passes] [main pass].
// The stage passes get their own command buffer so their GPU time is
// measured exactly (adaptive quality); the arena slot is released when the
// last command buffer of the frame completes.
// =====================================================================
import UIKit
import MetalKit
import QuartzCore

final class Lab: NSObject, MTKViewDelegate {
    let view: MTKView
    let gfx: Gfx
    let stage: Stage
    let panels: PanelHost
    let header: Header
    let telemetry = Telemetry()
    let main = Canvas("main", main: true)
    var layout = LabLayout()
    private var layoutSize = CGSize.zero
    var scrollY: Double = 0 { didSet { if scrollY != oldValue { updateVisibility() } } }
    var cinema = false
    var help = false
    private var userQuality = false
    private var last = CACurrentMediaTime()
    private var fpsAcc = 0.0, fpsN = 0, fpsT = 0.0
    private var cpuMsEMA = 0.0
    private let bootT = CACurrentMediaTime()
    var zoomHold = 0.0            // +1 zoom in / -1 zoom out while + / − is held
    private var stAccD = 0.0, stAccR = 0.0
    var lastInteract = -1e9
    var onLayoutChange: ((LabLayout) -> Void)? = nil
    private var stageVisible = true
    private lazy var selfTest: SelfTest? = SelfTest(lab: self)
    // snapshots / perf log (launch arguments)
    /// absolute path, or relative to the app's Documents folder (on device: `devicectl device copy from --domain-type appDataContainer`)
    private var snapPath: String? = LaunchArgs.str("snap").map { $0.hasPrefix("/") ? $0 : NSHomeDirectory() + "/Documents/" + $0 }
    private var snapDone = false
    private var perfFile: FileHandle? = nil
    private var perfAcc = 0.0
    private var perfStart = CACurrentMediaTime()

    init(view: MTKView) {
        self.view = view
        Gfx.shared = Gfx()
        gfx = Gfx.shared
        GlyphAtlas.shared = GlyphAtlas(device: gfx.device)
        Renderer2D.shared = Renderer2D()
        PL.dpr = Double(view.contentScaleFactor)
        PL.installCoreListeners()
        PL.sim = Sim()
        PL.sim.warmup(16 + (LaunchArgs.double("warm") ?? 0))
        stage = Stage()
        PL.stage = stage
        stage.screenScale = PL.dpr
        header = Header()
        panels = PanelHost()
        super.init()
        view.device = gfx.device
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.sampleCount = 1
        view.framebufferOnly = snapPath == nil
        view.preferredFramesPerSecond = view.window?.windowScene?.screen.maximumFramesPerSecond ?? UIScreen.main.maximumFramesPerSecond
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.clearColor = MTLClearColor(red: 7 / 255, green: 7 / 255, blue: 7 / 255, alpha: 1)
        if let ml = view.layer as? CAMetalLayer {
            ml.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            ml.maximumDrawableCount = 3
            ml.presentsWithTransaction = false
        }
        stage.mainFormat = view.colorPixelFormat
        stage.mainSamples = gfx.samples2D
        stage.refreshHz = Double(view.preferredFramesPerSecond)
        var mods = Registry.makeStageModules()
        if let solo = LaunchArgs.str("solo") { let keep = Set(solo.split(separator: ",").map(String.init)); mods = mods.filter { keep.contains($0.name) } }
        relayout(view.bounds.size)
        stage.setup(modules: mods)
        panels.setupAll()
        panels.needsLayout = true
        applyLaunchArgs()
        view.delegate = self
        if LaunchArgs.str("bench") == "1" { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.startBench() } }
        if let p = LaunchArgs.str("perfLog") {
            FileManager.default.createFile(atPath: p, contents: nil)
            perfFile = FileHandle(forWritingAtPath: p)
        }
    }

    private func applyLaunchArgs() {
        if let q = LaunchArgs.int("q") { stage.setQuality(q); stage.autoQuality = false; userQuality = true }
        if let s = LaunchArgs.int("shot") { PL.sim.setPhase(s); stage.snapToShot() }
        if LaunchArgs.str("manual") == "1" { stage.setAutopilot(false) }
        if LaunchArgs.str("pause") == "1" { pause(true) }
        if LaunchArgs.str("cinema") == "1" { setCinema(true) }
        if let p = LaunchArgs.str("paper") {
            let digits = p.trimmingCharacters(in: CharacterSet.decimalDigits.inverted)
            if let n = Int(digits), n >= 1, n <= 64 { PL.bus.emit(Ev(.select, paper: n - 1, source: "url")) }
        }
        if let ex = LaunchArgs.str("expand"), let e = panels.entry(ex) { panels.setExpanded(e) }
    }

    // ------------------------------------------------------------ layout
    private var snappedInitial = false
    func relayout(_ size: CGSize) {
        layoutSize = size
        layout = Layout.compute(size, cinema: cinema)
        UIState.narrow = layout.mode == .narrow
        UIState.cinema = cinema
        let maxScroll = max(0, layout.contentHeight - Double(size.height))
        if scrollY > maxScroll { scrollY = maxScroll }
        panels.applyLayout(layout)
        panels.needsLayout = false
        stage.panYScrolls = layout.mode != .dashboard
        updateStageRect()
        updateVisibility()
        // the first real size: put the camera on the current shot (no fly-in from the 2x2 boot frame)
        if !snappedInitial && size.width > 100 && size.height > 100 && stage.ready { snappedInitial = true; stage.snapToShot() }
        onLayoutChange?(layout)
    }
    private func updateStageRect() {
        let r = layout.stageInner
        let d = PL.dpr
        let x0 = Int((Double(r.minX) * d).rounded()), y0 = Int(((Double(r.minY) - scrollY) * d).rounded())
        let x1 = Int((Double(r.maxX) * d).rounded()), y1 = Int(((Double(r.maxY) - scrollY) * d).rounded())
        stage.setRect(w: Double(r.width), h: Double(r.height), px: (x0, y0, x1 - x0, y1 - y0))
    }
    private func updateVisibility() {
        let vh = Double(layoutSize.height)
        for e in panels.live {
            if e === panels.expanded { e.api.visible = true; continue }
            let r = e.rect
            e.api.visible = !cinema && r.width > 1 && Double(r.maxY) - scrollY > 0 && Double(r.minY) - scrollY < vh
        }
        let s = layout.stageInner
        stageVisible = Double(s.maxY) - scrollY > 0 && Double(s.minY) - scrollY < vh
        updateStageRect()
    }

    // ------------------------------------------------------------ actions (buttons / keys)
    func toggleAuto() { stage.setAutopilot(!stage.autopilot) }
    func setCinema(_ on: Bool) {
        if on && panels.expanded != nil { panels.setExpanded(nil) }
        cinema = on
        header.buttonOn[1] = on
        if !userQuality { stage.qualityTarget = 2; if stage.quality < 2 { stage.setQuality(2) }; stage.autoQuality = true }
        relayout(layoutSize)
    }
    func cycleQuality() { stage.setQuality(stage.quality + 1); stage.autoQuality = false; userQuality = true }
    func pause(_ force: Bool? = nil) {
        PL.time.paused = force ?? !PL.time.paused
        header.buttonOn[3] = PL.time.paused
        header.buttonLabels[3] = PL.time.paused ? "RESUME" : "PAUSE"
    }
    func toggleBloom() { stage.bloomOn.toggle() }
    func setHelp(_ on: Bool) { help = on; UIState.help = on }
    func shot(_ i: Int) { stage.setShot(i) }
    func escape() {
        if help { setHelp(false); return }
        if panels.expanded != nil { panels.setExpanded(nil); return }
        if !StageBridge.overlayRunning && PL.selected() >= 0 { PL.bus.emit(Ev(.select, paper: -1, source: "key")) }
        else if let sel = StageBridge.overlaySelect, PL.selected() >= 0 { sel(-1) }
    }
    func pressButton(_ i: Int) {
        switch i {
        case 0: toggleAuto()
        case 1: setCinema(!cinema)
        case 2: cycleQuality()
        case 3: pause()
        default: setHelp(!help)
        }
    }

    // ------------------------------------------------------------ MTKViewDelegate
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        PL.dpr = Double(view.contentScaleFactor)
        stage.screenScale = PL.dpr
        relayout(view.bounds.size)
    }

    func draw(in view: MTKView) {
        let t0 = CACurrentMediaTime()
        // ---------------------------------------------------- time
        var rdt = t0 - last
        last = t0
        if !(rdt > 0) { rdt = 1.0 / 60 }
        if bench != nil { rdt = 1.0 / 120 }
        rdt = min(rdt, 0.1)
        let dt = PL.time.paused ? 0 : rdt * PL.time.speed
        PL.time.rdt = rdt; PL.time.dt = dt; PL.time.t += dt; PL.time.real += rdt; PL.time.frame += 1
        fpsAcc += rdt; fpsN += 1
        if fpsAcc >= 0.5 { PL.time.fps = Double(fpsN) / fpsAcc; PL.time.frameMs = fpsT / Double(fpsN); fpsAcc = 0; fpsN = 0; fpsT = 0 }

        if view.bounds.size != layoutSize || panels.needsLayout { relayout(view.bounds.size) }

        gfx.frameSemaphore.wait()
        gfx.beginFrame()

        // ---------------------------------------------------- CPU
        if dt > 0 { PL.sim.update(dt) }
        if zoomHold != 0 {
            let f = exp(-zoomHold * 1.2 * rdt)
            stage.zoomBy(f, stage.pointer.inside ? stage.pointer.x : nil, stage.pointer.inside ? stage.pointer.y : nil)
        }
        let runStage = frameStageDue(dt, rdt) && !(bench?.noStage ?? false)
        if runStage { stage.update(dt: stAccD, rdt: stAccR); stAccD = 0; stAccR = 0 }
        selfTest?.frame()
        panels.cpuGovernor(rdt, refreshHz: stage.refreshHz, gpuMs: stage.gpuMs)
        if !(bench?.noPanels ?? false) { panels.framePanels(rdt, refreshHz: 120) }
        header.frame(rdt)
        telemetry.frame(rdt, view: view, cpuMs: cpuMsEMA)

        // ---------------------------------------------------- record the main pass
        let dw = Int(view.drawableSize.width), dh = Int(view.drawableSize.height)
        main.setTarget(pixelWidth: dw, pixelHeight: dh, dpr: PL.dpr)
        main.list.reset()
        recordMain()

        // ---------------------------------------------------- GPU
        let q = gfx.queue
        if !Renderer2D.shared.pending.isEmpty, let cb0 = q.makeCommandBuffer() {
            cb0.label = "canvases"
            Renderer2D.shared.encodePending(cb0)
            cb0.commit()
        }
        if runStage, let cbS = q.makeCommandBuffer() {
            cbS.label = "stage"
            stage.encode(cbS, rdt: stage.lastRdt)
            cbS.addCompletedHandler { [weak self] cb in
                let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000
                DispatchQueue.main.async { self?.stage.noteGPU(ms: ms) }
            }
            cbS.commit()
        }
        guard let cb = q.makeCommandBuffer() else { gfx.frameSemaphore.signal(); return }
        cb.label = "main"
        let sem = gfx.frameSemaphore
        cb.addCompletedHandler { _ in sem.signal() }
        let drawable: CAMetalDrawable? = bench == nil ? view.currentDrawable : nil
        let targetTex: MTLTexture? = drawable?.texture ?? benchTarget(dw, dh)
        if let targetTex = targetTex {
            let s = gfx.samples2D
            let rpd = MTLRenderPassDescriptor()
            if s > 1 {
                rpd.colorAttachments[0].texture = gfx.transientTexture(dw, dh, view.colorPixelFormat, samples: s)
                rpd.colorAttachments[0].resolveTexture = targetTex
                rpd.colorAttachments[0].storeAction = .multisampleResolve
            } else {
                rpd.colorAttachments[0].texture = targetTex
                rpd.colorAttachments[0].storeAction = .store
            }
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 7 / 255, green: 7 / 255, blue: 7 / 255, alpha: 1)
            rpd.stencilAttachment.texture = gfx.transientTexture(dw, dh, .stencil8, samples: s)
            rpd.stencilAttachment.loadAction = .clear
            rpd.stencilAttachment.storeAction = .dontCare
            if let enc = cb.makeRenderCommandEncoder(descriptor: rpd) {
                enc.label = "main"
                Renderer2D.shared.drawList(main.list, enc, format: view.colorPixelFormat, samples: s, w: dw, h: dh)
                enc.endEncoding()
            }
            if let path = snapPath, !snapDone, PL.time.real > (LaunchArgs.double("snapAfter") ?? 5) {
                snapDone = true
                snapshot(cb, targetTex, path)
            }
            if let d = drawable { cb.present(d) }
        }
        cb.commit()
        main.list.reset()

        let cpu = (CACurrentMediaTime() - t0) * 1000
        fpsT += cpu
        cpuMsEMA = cpuMsEMA == 0 ? cpu : cpuMsEMA + (cpu - cpuMsEMA) * 0.1
        perfTick(rdt, cpu)
        adaptFrameRate()
    }

    // ------------------------------------------------------------ offline benchmark (-bench 1)
    /// renders frames back to back into an offscreen target (no vsync, fixed 1/120 s step) and measures the
    /// throughput of each configuration: everything, then without one stage module / the panels / the stage
    struct Bench { var configs: [(String, String)]; var idx = 0; var frame = 0; var t0 = 0.0; var noStage = false; var noPanels = false; var results: [String] = [] }
    var bench: Bench? = nil
    private var benchTex: MTLTexture? = nil
    private func benchTarget(_ w: Int, _ h: Int) -> MTLTexture? {
        if let t = benchTex, t.width == w, t.height == h { return t }
        benchTex = gfx.makeTexture(w, h, view.colorPixelFormat, usage: [.renderTarget, .shaderRead], label: "bench")
        return benchTex
    }
    func startBench() {
        var cfg: [(String, String)] = [("all", "")]
        for m in stage.modules { cfg.append(("-" + m.name, m.name)) }
        cfg.append(("-panels", "#panels")); cfg.append(("-stage", "#stage")); cfg.append(("all (again)", ""))
        bench = Bench(configs: cfg)
        view.isPaused = true
        DispatchQueue.main.async { [weak self] in self?.benchStep() }
    }
    private func benchStep() {
        guard var b = bench else { return }
        let (label, key) = b.configs[b.idx]
        stage.ablated = key.hasPrefix("#") ? "" : key
        b.noStage = key == "#stage"; b.noPanels = key == "#panels"
        bench = b
        autoreleasepool { draw(in: view) }
        b = bench!
        b.frame += 1
        if b.frame == 90 { b.t0 = CACurrentMediaTime() }
        if b.frame == 90 + 360 {
            let ms = (CACurrentMediaTime() - b.t0) * 1000 / 360
            b.results.append(String(format: "%-14@ %.2f ms/frame  (%.0f fps)", label, ms, 1000 / ms))
            NSLog("[PL bench] %@ %.2f ms", label, ms)
            b.idx += 1; b.frame = 0
            if b.idx >= b.configs.count {
                if let p = LaunchArgs.str("benchOut") { try? b.results.joined(separator: "\n").write(toFile: p, atomically: true, encoding: .utf8) }
                exit(0)
            }
        }
        bench = b
        DispatchQueue.main.async { [weak self] in self?.benchStep() }
    }

    /// stage cadence (main.js frameStage): skipped while scrolled away, 30 fps behind a modal, 12 fps when paused + idle
    private func frameStageDue(_ dt: Double, _ rdt: Double) -> Bool {
        stAccD += dt; stAccR += rdt
        if !stage.ready { return false }
        if !stageVisible { stAccD = min(stAccD, 0.25); stAccR = min(stAccR, 0.25); return false }
        var minDt = 0.0
        let camMoving = abs(stage.cam.v.tx) + abs(stage.cam.v.ty) + abs(stage.cam.v.vh) + abs(stage.cam.v.roll) + abs(stage.cam.v.pitch) > 0.05
        if PL.time.paused && PL.time.real - lastInteract > 1.5 && !camMoving { minDt = 1.0 / 12 }
        else if panels.expanded != nil || help { minDt = 1.0 / 30 }
        if stAccR < minDt - 0.002 { return false }
        stAccD = min(stAccD, 0.25); stAccR = min(stAccR, 0.25)
        stage.lastRdt = stAccR
        return true
    }

    /// Frame-rate policy (iPad): ProMotion 120 Hz while things move; 60 Hz in Low Power Mode or when the device
    /// runs warm (thermal .serious: also caps the stage at MED), 30 Hz + LO at .critical; 30 Hz when paused and idle.
    /// Changes are debounced (2 s) so a borderline state never makes the cadence flap.
    private var thermalCap = 0
    private var policyT = -1e9
    private func adaptFrameRate() {
        let maxFps = view.window?.windowScene?.screen.maximumFramesPerSecond ?? 60
        let now = PL.time.real
        if now - policyT > 2 {
            policyT = now
            let th = ProcessInfo.processInfo.thermalState
            let cap = th == .critical ? 2 : th == .serious ? 1 : 0
            if cap != thermalCap {
                thermalCap = cap
                if !userQuality {
                    stage.qualityTarget = cap == 2 ? 0 : cap == 1 ? 1 : 2
                    if stage.quality > stage.qualityTarget { stage.setQuality(stage.qualityTarget) }
                }
            }
        }
        var want = maxFps
        if ProcessInfo.processInfo.isLowPowerModeEnabled || thermalCap == 1 { want = min(want, 60) }
        if thermalCap == 2 { want = min(want, 30) }
        let idle = PL.time.paused && now - lastInteract > 2 && panels.expanded == nil
        if idle { want = min(want, 30) }
        if want != view.preferredFramesPerSecond { view.preferredFramesPerSecond = want }
        stage.refreshHz = Double(max(30, want))
    }

    // ------------------------------------------------------------ main pass content
    private func recordMain() {
        let ctx = main.ctx
        let L = layout
        let d = PL.dpr
        ctx.resetState()
        ctx.setTransform(d, 0, 0, d, 0, 0)
        ctx.setScissor(x: 0, y: 0, w: main.pixelWidth, h: main.pixelHeight)
        let sy = scrollY
        // stage wrap: 1px #161616 border, #050505 ground, the composited scene
        let so = L.stage.offsetBy(dx: 0, dy: -sy)
        if so.maxY > 0 && Double(so.minY) < Double(L.viewport.height) {
            ctx.fillStyle = Color(hex: "#050505")
            ctx.fillRect(Double(so.minX), Double(so.minY), Double(so.width), Double(so.height))
            panels.hairRect(ctx, Double(so.minX), Double(so.minY), Double(so.width), Double(so.height), Color(hex: "#161616"))
            if stage.ready {
                let mw = main.pixelWidth, mh = main.pixelHeight
                let st = stage
                ctx.custom { enc in
                    st.encodeComposite(enc, mainW: mw, mainH: mh)
                    enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(mw), height: Double(mh), znear: 0, zfar: 1))
                }
                // overlay (stage-local CSS px, clipped to the stage)
                let si = L.stageInner.offsetBy(dx: 0, dy: -sy)
                ctx.save()
                ctx.setScissorCSS(Double(si.minX), Double(si.minY), Double(si.width), Double(si.height), dpr: d)
                ctx.translate(Double(si.minX), Double(si.minY))
                for m in stage.modules where m.name != stage.ablated { ctx.save(); m.drawOverlay(stage, ctx); ctx.restore() }
                ctx.restore()
            }
        }
        // panels
        if !cinema {
            for e in panels.live where e !== panels.expanded { panels.drawPanel(e, ctx, L, scrollY: sy) }
        }
        header.draw(ctx, L, scrollY: sy)
        // inspector: scrim, the expanded panel (fixed), the paging bar
        if let ex = panels.expanded {
            ctx.fillStyle = Color(r255: 3, g255: 3, b255: 3, a: 0.84)
            ctx.fillRect(0, 0, Double(L.viewport.width), Double(L.viewport.height))
            panels.drawPanel(ex, ctx, L, scrollY: 0)
            drawXbar(ctx, L, ex)
        }
        if help { drawHelp(ctx, L) }
        // boot veil
        let age = CACurrentMediaTime() - bootT
        if age < 1.0 {
            let a = 1 - clamp((age - 0.06) / 0.9)
            ctx.globalAlpha = a
            ctx.fillStyle = Color(hex: "#050505")
            ctx.fillRect(0, 0, Double(L.viewport.width), Double(L.viewport.height))
            ctx.font = PL.font(9, 400); ctx.letterSpacing = 9 * 0.14; ctx.fillStyle = PL.C.dim; ctx.textAlign = .center; ctx.textBaseline = .middle
            ctx.fillText("INITIALISING ARGUS", Double(L.viewport.width) / 2, Double(L.viewport.height) / 2)
            ctx.globalAlpha = 1; ctx.letterSpacing = 0; ctx.textAlign = .left; ctx.textBaseline = .alphabetic
        }
    }

    // inspector bar: crumbs · ← 07/20 → · ESC ✕
    struct XbarHit { var crumbs: [(CGRect, Int)] = []; var prev = CGRect.zero; var next = CGRect.zero; var close = CGRect.zero }
    private(set) var xbarHit = XbarHit()
    private func drawXbar(_ ctx: Ctx, _ L: LabLayout, _ ex: PanelEntry) {
        let r = L.xbar
        var hit = XbarHit()
        let compact = L.xbarCompact
        if compact {
            ctx.fillStyle = Color(hex: "#0b0b0b"); ctx.fillRect(Double(r.minX), Double(r.minY), Double(r.width), Double(r.height))
            ctx.fillStyle = PL.C.line2; ctx.fillRect(Double(r.minX), Double(r.maxY) - 1, Double(r.width), 1)
        }
        let fs = compact ? 10.0 : 8.0
        let ls = 8 * 0.08
        ctx.textBaseline = .middle
        let cy = Double(r.midY)
        // nav (right): ← nn/20 → ESC ✕
        let pos = "\(PL.pad((panels.order.firstIndex { $0 === ex } ?? 0) + 1))/\(PL.pad(panels.order.count))"
        ctx.font = PL.font(fs, 400); ctx.letterSpacing = ls
        let padX = compact ? 14.0 : 7.0, padY = compact ? 8.0 : 2.0
        let wArrow = ctx.textWidth("←", ctx.font, ls) + 2 * padX + 2
        let wPos = ctx.textWidth(pos, ctx.font, ls) + 12
        let wClose = ctx.textWidth("ESC ✕", ctx.font, ls) + 8
        let bh = fs * 1.45 + 2 * padY + 2
        var x = Double(r.maxX) - (compact ? 6 : 0) - wClose
        hit.close = CGRect(x: x, y: cy - bh / 2, width: wClose, height: bh)
        ctx.fillStyle = PL.C.faint; ctx.textAlign = .left
        ctx.fillText("ESC ✕", x + 4, cy)
        x -= 3 + wArrow
        hit.next = CGRect(x: x, y: cy - bh / 2, width: wArrow, height: bh)
        panels.hairRect(ctx, x, cy - bh / 2, wArrow, bh, PL.C.line2)
        ctx.fillStyle = PL.C.dim; ctx.textAlign = .center; ctx.fillText("→", x + wArrow / 2, cy)
        x -= 3 + wPos
        ctx.fillStyle = PL.C.fg2; ctx.fillText(pos, x + wPos / 2, cy)
        x -= 3 + wArrow
        hit.prev = CGRect(x: x, y: cy - bh / 2, width: wArrow, height: bh)
        panels.hairRect(ctx, x, cy - bh / 2, wArrow, bh, PL.C.line2)
        ctx.fillStyle = PL.C.dim; ctx.fillText("←", x + wArrow / 2, cy)
        let navX = x
        // crumbs (left)
        if !L.crumbsHidden {
            var cx = Double(r.minX)
            var group = -1
            ctx.textAlign = .left
            for (i, e) in panels.order.enumerated() {
                if group >= 0 && e.info.group != group { ctx.fillStyle = PL.C.line3; ctx.fillRect(cx + 7, cy - 4.5, 1, 9); cx += 15 }
                group = e.info.group
                let s = PANEL_SHORT[e.info.id] ?? e.info.id.uppercased()
                let cur = e === ex
                ctx.font = PL.font(8, cur ? 700 : 400)
                let w = ctx.textWidth(s, ctx.font, ls) + 8
                if cx + w > navX - 16 { break }
                ctx.fillStyle = cur ? PL.C.fg : PL.C.faint
                ctx.fillText(s, cx + 4, cy)
                hit.crumbs.append((CGRect(x: cx, y: cy - 8, width: w, height: 16), i))
                cx += w
            }
        }
        ctx.letterSpacing = 0; ctx.textAlign = .left; ctx.textBaseline = .alphabetic
        xbarHit = hit
    }

    private(set) var helpRect = CGRect.zero
    private func drawHelp(_ ctx: Ctx, _ L: LabLayout) {
        let vw = Double(L.viewport.width), vh = Double(L.viewport.height)
        ctx.fillStyle = Color(r255: 3, g255: 3, b255: 3, a: 0.82)
        ctx.fillRect(0, 0, vw, vh)
        let rows: [(String, String)] = [
            ("1 – 5", "jump to camera shot"), ("A", "toggle autopilot camera"), ("C", "cinema mode (stage only)"), ("Q", "cycle render quality"),
            ("Space", "pause / resume simulation"), ("B", "toggle bloom"), ("drag", "pan the stage"), ("pinch / wheel", "zoom toward the fingers / cursor"),
            ("twist", "rotate the stage"), ("+ / −", "zoom in / out"), ("shift + drag", "rotate / tilt (levels back to top-down)"),
            ("double-tap", "reset to autopilot"), ("tap a paper", "select it in every panel"), ("tap panel title", "inspect panel"),
            ("← / → · swipe", "previous / next panel (inspector)"), ("Esc", "close inspector / help, then clear selection"),
        ]
        let fs = 10.0, lh = fs * 1.45
        ctx.font = PL.font(fs, 400)
        let dtW = rows.map { ctx.textWidth($0.0, ctx.font) }.max() ?? 0
        let ddW = rows.map { ctx.textWidth($0.1, ctx.font) }.max() ?? 0
        let cw = max(320, 22 + dtW + 18 + ddW + 22)
        let ch = 16 + lh + 12 + Double(rows.count) * lh + Double(rows.count - 1) * 6 + 18
        let x = (vw - cw) / 2, y = (vh - ch) / 2
        helpRect = CGRect(x: x, y: y, width: cw, height: ch)
        ctx.fillStyle = Color(hex: "#0f0f0f"); ctx.fillRect(x, y, cw, ch)
        panels.hairRect(ctx, x, y, cw, ch, PL.C.line3)
        ctx.font = PL.font(10, 700); ctx.letterSpacing = 1; ctx.fillStyle = PL.C.fg
        ctx.fillText("KEYBOARD / TOUCH", x + 22, y + 16 + Layout.baseline(fs, 1.45))
        ctx.letterSpacing = 0
        var yy = y + 16 + lh + 12
        ctx.font = PL.font(fs, 400)
        for (k, v) in rows {
            let base = yy + Layout.baseline(fs, 1.45)
            ctx.fillStyle = PL.C.fg; ctx.fillText(k, x + 22, base)
            ctx.fillStyle = PL.C.dim; ctx.fillText(v, x + 22 + dtW + 18, base)
            yy += lh + 6
        }
    }

    // ------------------------------------------------------------ snapshot + perf log (launch arguments)
    private func snapshot(_ cb: MTLCommandBuffer, _ tex: MTLTexture, _ path: String) {
        let w = tex.width, h = tex.height
        let bpr = w * 4
        guard let buf = gfx.device.makeBuffer(length: bpr * h, options: .storageModeShared), let blit = cb.makeBlitCommandEncoder() else { return }
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: buf, destinationOffset: 0, destinationBytesPerRow: bpr, destinationBytesPerImage: bpr * h)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            guard let prov = CGDataProvider(data: Data(bytes: buf.contents(), count: bpr * h) as CFData),
                  let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr, space: cs, bitmapInfo: info, provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { return }
            let ui = UIImage(cgImage: img)
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if let png = ui.pngData() { try? png.write(to: URL(fileURLWithPath: path)) }
            NSLog("[PL] snapshot written %@", path)
            if LaunchArgs.str("quitAfterSnap") == "1" { DispatchQueue.main.async { exit(0) } }
        }
    }
    private func perfTick(_ rdt: Double, _ cpu: Double) {
        if let quitAt = LaunchArgs.double("quit"), PL.time.real > quitAt {
            if Stage.ablate || Stage.ablateLayers, let p = LaunchArgs.str("ablateOut") {
                let rows = stage.ablationLog.sorted { $0.key < $1.key }.map { k, v -> String in let a = v.sorted(); return String(format: "%-10@ median %.2f ms  p25 %.2f  p75 %.2f  n=%d", k, a[a.count / 2], a[a.count / 4], a[a.count * 3 / 4], a.count) }
                try? rows.joined(separator: "\n").write(toFile: p, atomically: true, encoding: .utf8)
            }
            perfFile?.closeFile(); exit(0)
        }
        guard let f = perfFile else { return }
        perfAcc += rdt
        if perfAcc < 1 { return }
        perfAcc = 0
        let line = String(format: "t=%.1f fps=%.1f frameMs=%.2f cpuMs=%.2f stageGpuMs=%.2f q=%@ dpr=%.2f panelScale=%.2f pw=%d ph=%d thermal=%@\n",
                          PL.time.real, PL.time.fps, PL.time.frameMs, cpu, stage.gpuMs, stage.qualityName(), stage.dpr, panels.panelScale, stage.pw, stage.ph, PL.sim.host.thermal)
        f.write(line.data(using: .utf8)!)
        if !stage.moduleGpuMs.isEmpty {
            let mods = stage.moduleGpuMs.sorted { $0.key < $1.key }.map { String(format: "%@=%.2f", $0.key, $0.value) }.joined(separator: " ")
            f.write(("   modules " + mods + "\n").data(using: .utf8)!)
        }
        if let d = LaunchArgs.double("perfFor"), CACurrentMediaTime() - perfStart > d { f.closeFile(); exit(0) }
    }
}
