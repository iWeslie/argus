// =====================================================================
// ARGUS (iPad) — view controller: views + every input path
//   direct touch   : raw touches (the web build's pointer handlers, ported
//                    1:1 into Stage: drag = pan, two fingers = pinch + twist)
//   trackpad/mouse : hover (UIHoverGestureRecognizer), scroll = zoom over
//                    the stage, pinch / rotate gestures, right-drag rotates,
//                    shift-drag tilts
//   Apple Pencil   : like a finger; hover (M2+ iPads) shows the paper tooltip
//   keyboard       : every web shortcut (1–5 A C Q B Space ? Esc ← → + −)
// The page scrolls (portrait / Split View) through an invisible UIScrollView
// for native momentum + rubber banding; vertical swipes that start on the
// stage scroll the page, horizontal drags and pinches drive the camera.
// =====================================================================
import UIKit
import MetalKit

final class LabScrollView: UIScrollView {
    weak var lab: Lab?
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === panGestureRecognizer, let lab = lab else { return super.gestureRecognizerShouldBegin(g) }
        if UIState.modal { return false }
        let p = g.location(in: self)   // content coords
        let s = lab.layout.stageInner
        if s.contains(p) {
            if panGestureRecognizer.numberOfTouches == 0 { return false }      // trackpad scroll over the stage = zoom
            if panGestureRecognizer.numberOfTouches >= 2 { return false }
            let v = panGestureRecognizer.velocity(in: self)
            return abs(v.y) > abs(v.x) * 1.2
        }
        return super.gestureRecognizerShouldBegin(g)
    }
}

final class TouchSurface: UIView {
    weak var vc: LabViewController?
    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) { vc?.touches(t, e, .began) }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { vc?.touches(t, e, .moved) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { vc?.touches(t, e, .ended) }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) { vc?.touches(t, e, .cancelled) }
}

final class LabViewController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private var mtk: MTKView!
    private var scroll: LabScrollView!
    private var surface: TouchSurface!
    private(set) var lab: Lab!

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { [.bottom] }
    override var canBecomeFirstResponder: Bool { true }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = UIColor(red: 7 / 255, green: 7 / 255, blue: 7 / 255, alpha: 1)
        mtk = MTKView(frame: .zero)
        mtk.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mtk.isUserInteractionEnabled = false
        root.addSubview(mtk)
        scroll = LabScrollView(frame: .zero)
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.backgroundColor = .clear
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delaysContentTouches = false
        scroll.canCancelContentTouches = true
        scroll.alwaysBounceVertical = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.indicatorStyle = .white
        scroll.delegate = self
        root.addSubview(scroll)
        surface = TouchSurface(frame: .zero)
        surface.vc = self
        surface.isMultipleTouchEnabled = true
        surface.backgroundColor = .clear
        scroll.addSubview(surface)
        view = root
    }

    static weak var current: LabViewController?
    override func viewDidLoad() {
        super.viewDidLoad()
        LabViewController.current = self
        mtk.frame = view.bounds
        lab = Lab(view: mtk)
        scroll.lab = lab
        lab.onLayoutChange = { [weak self] L in self?.applyLayout(L) }
        applyLayout(lab.layout)
        // hover: trackpad / mouse / Apple Pencil hover
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))
        hover.delegate = self
        surface.addGestureRecognizer(hover)
        // scroll wheel / two-finger trackpad scroll over the stage = zoom
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(onWheel(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.maximumNumberOfTouches = 0
        wheel.delegate = self
        wheel.cancelsTouchesInView = false
        surface.addGestureRecognizer(wheel)
        wheelGR = wheel
        // trackpad pinch / rotate (direct touches are handled raw)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
        pinch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        pinch.cancelsTouchesInView = false
        pinch.delegate = self
        surface.addGestureRecognizer(pinch)
        let rot = UIRotationGestureRecognizer(target: self, action: #selector(onRotate(_:)))
        rot.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        rot.cancelsTouchesInView = false
        rot.delegate = self
        surface.addGestureRecognizer(rot)
    }
    private var wheelGR: UIPanGestureRecognizer?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        mtk.frame = view.bounds
        scroll.frame = view.bounds
        if lab != nil, lab.layout.viewport != view.bounds.size { lab.relayout(view.bounds.size) }
    }

    private func applyLayout(_ L: LabLayout) {
        let size = view.bounds.size
        surface.frame = CGRect(x: 0, y: 0, width: size.width, height: CGFloat(L.contentHeight))
        scroll.contentSize = surface.frame.size
        let scrolls = L.contentHeight > Double(size.height) + 0.5
        scroll.isScrollEnabled = scrolls && !UIState.modal
        scroll.alwaysBounceVertical = scrolls
        scroll.showsVerticalScrollIndicator = scrolls
    }
    func scrollViewDidScroll(_ sv: UIScrollView) {
        lab.scrollY = Double(max(0, min(sv.contentOffset.y, sv.contentSize.height - sv.bounds.height)))
    }

    // ------------------------------------------------------------ gesture arbitration
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g is UIHoverGestureRecognizer { return true }
        let p = g.location(in: surface)
        if UIState.modal { return false }
        return lab.layout.stageInner.contains(p)
    }

    // ------------------------------------------------------------ touches
    private enum Target { case stage, panel(PanelEntry, Int), title(PanelEntry), button(Int), segment(Int), scrim, xbar(Int), help, none }
    private struct Track { var target: Target; var start: CGPoint; var moved: CGFloat; var id: Int }
    private var tracks: [Int: Track] = [:]
    private var nextId = 1

    /// content point -> what is under it
    private func target(at p: CGPoint, viewport v: CGPoint) -> Target {
        let L = lab.layout
        if lab.help { return .help }
        if let ex = lab.panels.expanded {
            let xb = lab.xbarHit
            if xb.close.insetBy(dx: -6, dy: -8).contains(v) { return .xbar(-1) }
            if xb.prev.insetBy(dx: -6, dy: -8).contains(v) { return .xbar(-2) }
            if xb.next.insetBy(dx: -6, dy: -8).contains(v) { return .xbar(-3) }
            for (r, i) in xb.crumbs where r.insetBy(dx: 0, dy: -6).contains(v) { return .xbar(i) }
            if ex.titleRect.contains(v) { return .title(ex) }
            if ex.bodyRect.contains(v) { return .panel(ex, canvasIndex(ex, CGPoint(x: v.x - ex.bodyRect.minX, y: v.y - ex.bodyRect.minY))) }
            if ex.api.footPointer && ex.rect.contains(v) && v.y >= ex.bodyRect.maxY { return .panel(ex, -2) }   // footer row
            if ex.rect.contains(v) { return .none }
            return .scrim
        }
        let h = lab.header.hit(p, L)
        if let b = h.button { return .button(b) }
        if let s = h.segment { return .segment(s) }
        if L.stageInner.contains(p) { return .stage }
        if !lab.cinema {
            for e in lab.panels.live where e.rect.contains(p) {
                if e.titleRect.contains(p) { return .title(e) }
                if e.bodyRect.contains(p) { return .panel(e, canvasIndex(e, CGPoint(x: p.x - e.bodyRect.minX, y: p.y - e.bodyRect.minY))) }
                if e.api.footPointer && p.y >= e.bodyRect.maxY { return .panel(e, -2) }   // footer row
                return .none
            }
        }
        return .none
    }
    private func canvasIndex(_ e: PanelEntry, _ b: CGPoint) -> Int {
        for (i, s) in e.api.slots.enumerated().reversed() where s.rect.contains(b) { return i }
        return -1
    }
    private func panelLocal(_ e: PanelEntry, _ ci: Int, _ p: CGPoint) -> (Double, Double) {
        let b = e.bodyRect
        var x = Double(p.x - b.minX), y = Double(p.y - b.minY)
        if ci >= 0 && ci < e.api.slots.count { x -= Double(e.api.slots[ci].rect.minX); y -= Double(e.api.slots[ci].rect.minY) }
        return (x, y)
    }

    func touches(_ set: Set<UITouch>, _ ev: UIEvent?, _ phase: UITouch.Phase) {
        for t in set {
            route(key: ObjectIdentifier(t).hashValue, p: t.location(in: surface), isTouch: t.type == .direct || t.type == .pencil,
                  secondary: ev?.buttonMask.contains(.secondary) ?? false, mods: ev?.modifierFlags ?? [], phase: phase)
        }
        if UIState.modal != !scroll.isScrollEnabled { applyLayout(lab.layout) }
    }

    /// one pointer event in content coordinates (also driven by SelfTest "ui")
    func route(key: Int, p: CGPoint, isTouch: Bool, secondary: Bool = false, mods: UIKeyModifierFlags = [], phase: UITouch.Phase) {
        let L = lab.layout
        lab.lastInteract = PL.time.real
        do {
            let v = CGPoint(x: p.x, y: p.y - CGFloat(lab.scrollY))
            switch phase {
            case .began:
                let tg = target(at: p, viewport: v)
                let id = nextId; nextId += 1
                tracks[key] = Track(target: tg, start: p, moved: 0, id: id)
                switch tg {
                case .stage:
                    let s = L.stageInner
                    lab.stage.pointerDown(id: id, x: Double(p.x - s.minX), y: Double(p.y - s.minY), touch: isTouch,
                                          rotate: secondary, tilt: mods.contains(.shift) || mods.contains(.alternate))
                case .panel(let e, let ci):
                    let (x, y) = panelLocal(e, ci, e === lab.panels.expanded ? v : p)
                    e.def.pointer(PanelPointer(kind: .down, x: x, y: y, touch: isTouch, canvas: ci), e.api)
                    e.def.pointer(PanelPointer(kind: .move, x: x, y: y, touch: isTouch, canvas: ci), e.api)
                case .button(let i): lab.header.pressed = i
                default: break
                }
            case .moved:
                guard var tr = tracks[key] else { return }
                tr.moved = max(tr.moved, hypot(p.x - tr.start.x, p.y - tr.start.y))
                tracks[key] = tr
                switch tr.target {
                case .stage:
                    let s = L.stageInner
                    lab.stage.pointerMove(id: tr.id, x: Double(p.x - s.minX), y: Double(p.y - s.minY), touch: isTouch)
                case .panel(let e, let ci):
                    let (x, y) = panelLocal(e, ci, e === lab.panels.expanded ? v : p)
                    e.def.pointer(PanelPointer(kind: .move, x: x, y: y, touch: isTouch, canvas: ci), e.api)
                case .button(let i):
                    lab.header.pressed = lab.header.btnRects[i].insetBy(dx: -12, dy: -12).contains(p) ? i : -1
                default: break
                }
            case .ended, .cancelled:
                guard let tr = tracks.removeValue(forKey: key) else { return }
                let cancelled = phase == .cancelled
                let tap = !cancelled && tr.moved < (isTouch ? 12 : 4)
                switch tr.target {
                case .stage:
                    let s = L.stageInner
                    lab.stage.pointerUp(id: tr.id, x: Double(p.x - s.minX), y: Double(p.y - s.minY), touch: isTouch, cancelled: cancelled)
                case .panel(let e, let ci):
                    let (x, y) = panelLocal(e, ci, e === lab.panels.expanded ? v : p)
                    e.def.pointer(PanelPointer(kind: .up, x: x, y: y, touch: isTouch, canvas: ci), e.api)
                    if tap { e.def.pointer(PanelPointer(kind: .click, x: x, y: y, touch: isTouch, canvas: ci), e.api) }
                    // horizontal swipe on the inspector pages through the panels
                    if e === lab.panels.expanded && !cancelled && isTouch {
                        let dx = p.x - tr.start.x, dy = p.y - tr.start.y
                        if abs(dx) > 60 && abs(dy) < 0.6 * abs(dx) { lab.panels.stepExpand(dx < 0 ? 1 : -1) }
                    }
                    if isTouch { e.def.pointer(PanelPointer(kind: .leave, x: x, y: y, touch: true, canvas: ci), e.api) }
                case .title(let e):
                    if tap { lab.panels.toggleExpand(e) }
                    else if e === lab.panels.expanded && isTouch {
                        let dx = p.x - tr.start.x, dy = p.y - tr.start.y
                        if abs(dx) > 60 && abs(dy) < 0.6 * abs(dx) { lab.panels.stepExpand(dx < 0 ? 1 : -1) }
                    }
                case .button(let i):
                    lab.header.pressed = -1
                    if !cancelled && lab.header.btnRects[i].insetBy(dx: -12, dy: -12).contains(p) { lab.pressButton(i); applyLayout(lab.layout) }
                case .segment(let i): if tap { lab.shot(i) }
                case .scrim:
                    let dx = p.x - tr.start.x, dy = p.y - tr.start.y
                    if isTouch && abs(dx) > 60 && abs(dy) < 0.6 * abs(dx) { lab.panels.stepExpand(dx < 0 ? 1 : -1) }
                    else if tap { lab.panels.setExpanded(nil); applyLayout(lab.layout) }
                case .xbar(let k):
                    if tap {
                        if k == -1 { lab.panels.setExpanded(nil) } else if k == -2 { lab.panels.stepExpand(-1) } else if k == -3 { lab.panels.stepExpand(1) }
                        else if k >= 0 && k < lab.panels.order.count { lab.panels.setExpanded(lab.panels.order[k]) }
                        applyLayout(lab.layout)
                    }
                case .help: if tap { lab.setHelp(false) }
                case .none: break
                }
            default: break
            }
        }
    }

    // ------------------------------------------------------------ hover (trackpad / mouse / Pencil)
    private var hoverPanel: (PanelEntry, Int)? = nil
    private var hoverStage = false
    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        let p = g.location(in: surface)
        let v = CGPoint(x: p.x, y: p.y - CGFloat(lab.scrollY))
        lab.lastInteract = PL.time.real
        let tg: Target = (g.state == .ended || g.state == .cancelled) ? .none : target(at: p, viewport: v)
        var nowPanel: (PanelEntry, Int)? = nil
        var nowStage = false
        switch tg {
        case .stage:
            nowStage = true
            let s = lab.layout.stageInner
            lab.stage.pointerMove(id: -999, x: Double(p.x - s.minX), y: Double(p.y - s.minY), touch: false)
        case .panel(let e, let ci):
            nowPanel = (e, ci)
            let (x, y) = panelLocal(e, ci, e === lab.panels.expanded ? v : p)
            e.def.pointer(PanelPointer(kind: .move, x: x, y: y, touch: false, canvas: ci), e.api)
        default: break
        }
        if let hp = hoverPanel, nowPanel == nil || nowPanel!.0 !== hp.0 || nowPanel!.1 != hp.1 {
            hp.0.def.pointer(PanelPointer(kind: .leave, x: 0, y: 0, touch: false, canvas: hp.1), hp.0.api)
        }
        if hoverStage && !nowStage { lab.stage.pointerLeave() }
        hoverPanel = nowPanel
        hoverStage = nowStage
    }

    // ------------------------------------------------------------ trackpad scroll / pinch / rotate over the stage
    private var lastWheel = CGPoint.zero
    @objc private func onWheel(_ g: UIPanGestureRecognizer) {
        let s = lab.layout.stageInner
        let p = g.location(in: surface)
        switch g.state {
        case .began: lastWheel = .zero
        case .changed:
            let tr = g.translation(in: surface)
            let dy = tr.y - lastWheel.y
            lastWheel = tr
            lab.stage.wheel(Double(-dy), Double(p.x - s.minX), Double(p.y - s.minY))
            lab.lastInteract = PL.time.real
        default: break
        }
    }
    private var lastScale: CGFloat = 1
    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        let s = lab.layout.stageInner
        let p = g.location(in: surface)
        switch g.state {
        case .began: lastScale = g.scale
        case .changed:
            let ratio = g.scale / max(0.001, lastScale)
            lastScale = g.scale
            lab.stage.pinchZoom(Double(ratio), Double(p.x - s.minX), Double(p.y - s.minY))
            lab.lastInteract = PL.time.real
        default: lastScale = 1
        }
    }
    private var lastRot: CGFloat = 0
    @objc private func onRotate(_ g: UIRotationGestureRecognizer) {
        switch g.state {
        case .began: lastRot = g.rotation
        case .changed: lab.stage.twist(-Double(g.rotation - lastRot)); lastRot = g.rotation
        default: lastRot = 0
        }
    }

    // ------------------------------------------------------------ keyboard
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for p in presses {
            guard let k = p.key else { continue }
            if k.modifierFlags.contains(.command) || k.modifierFlags.contains(.control) { continue }
            handled = handleKey(k) || handled
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses {
            guard let k = p.key else { continue }
            let c = k.charactersIgnoringModifiers
            if c == "+" || c == "=" || c == "-" || c == "_" { lab.zoomHold = 0 }
        }
        super.pressesEnded(presses, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { lab.zoomHold = 0; super.pressesCancelled(presses, with: event) }

    private func handleKey(_ k: UIKey) -> Bool {
        lab.lastInteract = PL.time.real
        let code = k.keyCode
        if code == .keyboardEscape { lab.escape(); applyLayout(lab.layout); return true }
        if lab.panels.expanded != nil && (code == .keyboardLeftArrow || code == .keyboardRightArrow) {
            lab.panels.stepExpand(code == .keyboardLeftArrow ? -1 : 1); return true
        }
        let c = k.charactersIgnoringModifiers
        switch c {
        case "+", "=":
            lab.stage.zoomBy(exp(-log(1.35)), lab.stage.pointer.inside ? lab.stage.pointer.x : nil, lab.stage.pointer.inside ? lab.stage.pointer.y : nil)
            lab.zoomHold = 1; return true
        case "-", "_":
            lab.stage.zoomBy(exp(log(1.35)), lab.stage.pointer.inside ? lab.stage.pointer.x : nil, lab.stage.pointer.inside ? lab.stage.pointer.y : nil)
            lab.zoomHold = -1; return true
        case "1", "2", "3", "4", "5": lab.shot(Int(c)! - 1); return true
        case "a", "A": lab.toggleAuto(); return true
        case "c", "C": lab.setCinema(!lab.cinema); applyLayout(lab.layout); return true
        case "q", "Q": lab.cycleQuality(); return true
        case "b", "B": lab.toggleBloom(); return true
        case " ": lab.pause(); return true
        case "?", "/", "h", "H": lab.setHelp(!lab.help); return true
        default: return false
        }
    }
}
