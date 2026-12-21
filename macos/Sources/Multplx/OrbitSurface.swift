import AppKit
import QuartzCore
import simd

/// Capture the identity, not the slot in a changing hierarchy. A dragged press
/// stays a drag even when the pointer later comes back to its starting point.
struct OrbitPress {
    struct Identity: Equatable, Sendable {
        let id: String
        let target: NativeTarget?
        init(_ node: GraphNode) {
            id = node.id
            target = node.hostAgent?.target
        }
    }

    let origin: OrbitScene.Point
    let identity: Identity?
    let camera: OrbitCamera
    var dragging = false

    mutating func update(_ point: OrbitScene.Point) -> OrbitScene.Point? {
        let delta = point - origin
        guard dragging || length(delta) >= 4 else { return nil }
        dragging = true
        return delta
    }

    func accepts(_ point: OrbitScene.Point, _ node: GraphNode?) -> Bool {
        !dragging && length(point - origin) < 4 && identity == node.map(Identity.init)
    }
}

final class OrbitSurface: NSView {
    typealias Point = OrbitScene.Point
    private(set) var camera = OrbitCamera()
    private(set) var clock = OrbitClock()
    private(set) var points: [OrbitScene.Projection] = []
    private(set) var scene: OrbitScene?
    private(set) var link: CADisplayLink?
    private(set) var selected: String?
    private var model: GraphModel?
    private struct Appearance: Equatable {
        let identity: OrbitPress.Identity
        let parent: Int?
        let title, subtitle, status: String
        let index: Int
        let question: Bool
    }
    private var nodeAppearances: [Appearance] = []
    private var indices: [String: Int] = [:]
    private var badges = Set<Int>()
    private var hover: Int?
    private var pointer: Point?
    private var press: OrbitPress?
    private var suspended = true, reduceMotion = false
    private var resetSequence = 0
    private var lastFocus: GraphFocusRequest?
    private var pendingFocus: GraphFocusRequest?
    private var tracking: NSTrackingArea?
    private var lastSize = CGSize.zero
    private var lastDrawnYaw = 0.0, lastDrawnZoom = 1.0
    private(set) var refinement: Task<Void, Never>?
    private var dirty = CGRect.null
    var open: ((GraphNode) -> Void)?
    private var buttons: [String: OrbitAgentButton] = [:]

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !suspended }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var center: Point { Point(bounds.midX, bounds.midY) }

    func update(model: GraphModel, scene: OrbitScene, paused: Bool, reduced: Bool,
                focus: GraphFocusRequest?, resetSequence: Int) {
        // Keep hit targets current even when only a transcript changed.
        // Rebuilding accessibility children on every token interrupts focus.
        let next = scene.bodies.compactMap { body -> Appearance? in
            guard let node = model.byID[body.id] else { return nil }
            return Appearance(identity: OrbitPress.Identity(node), parent: body.parent,
                              title: node.title, subtitle: node.subtitle, status: node.statusLabel,
                              index: model.orbitIndex(for: node.id),
                              question: node.attention.contains { $0.kind == .question })
        }
        if next == nodeAppearances, paused == suspended, reduced == reduceMotion,
           focus == lastFocus, resetSequence == self.resetSequence {
            self.model = model
            return
        }
        nodeAppearances = next
        if let id = selected, self.model?.byID[id]?.hostAgent?.target != model.byID[id]?.hostAgent?.target {
            selected = nil
        }
        self.model = model
        self.scene = scene
        indices = model.orbitIndices
        badges = Set(scene.bodies.indices.filter { i in
            model.byID[scene.bodies[i].id]?.attention.contains { $0.kind == .question } == true
        })
        if let selected, scene.indices[selected] == nil { self.selected = nil }
        suspended = paused
        updateAccessibility(scene, model)
        reduceMotion = reduced
        if paused {
            pointer = nil
            press = nil
            stop()
        }
        if focus != lastFocus {
            pendingFocus = focus
            lastFocus = focus
        }
        if self.resetSequence != resetSequence {
            self.resetSequence = resetSequence
            reset()
        } else { refresh() }
    }

    /// Keep stable accessibility objects while the camera and hierarchy move.
    /// Their frames are resolved on demand from the same projection as clicks.
    private func updateAccessibility(_ scene: OrbitScene, _ model: GraphModel) {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("orbit-graph")
        setAccessibilityLabel("Agent hierarchy")
        setAccessibilityEnabled(!suspended)
        let children = scene.bodies.compactMap { body -> OrbitAgentButton? in
            guard let node = model.byID[body.id] else { return nil }
            let identity = OrbitPress.Identity(node)
            let button = buttons[body.id].flatMap { $0.identity == identity ? $0 : nil }
                ?? OrbitAgentButton(identity: identity, surface: self)
            let parent = body.parent.flatMap { model.byID[scene.bodies[$0].id]?.title }
            let label = [node.title, node.subtitle, node.statusLabel, parent.map { "Reports to \($0)" }]
                .compactMap { $0 }.joined(separator: ", ")
            button.setAccessibilityLabel(label)
            button.setAccessibilityEnabled(!suspended)
            return button
        }
        buttons = Dictionary(uniqueKeysWithValues: children.map { ($0.identity.id, $0) })
        setAccessibilityChildren(children)
    }

    override func accessibilityValue() -> Any? { "\(Int((camera.zoom * 100).rounded()))%" }

    fileprivate func frame(for identity: OrbitPress.Identity) -> NSRect {
        let id = identity.id
        guard let window, buttons[id]?.identity == identity, let i = scene?.indices[id], points.indices.contains(i) else {
            return .zero
        }
        let rect = points[i].center.square(max(10, points[i].radius)).intersection(bounds)
        return rect.isNull ? .zero : window.convertToScreen(convert(rect, to: nil))
    }

    fileprivate func activate(_ identity: OrbitPress.Identity) -> Bool {
        let id = identity.id
        guard !suspended, buttons[id]?.identity == identity, let node = model?.byID[id], let open,
              OrbitPress.Identity(node) == identity else { return false }
        open(node)
        return true
    }

    fileprivate func focus(_ identity: OrbitPress.Identity, active: Bool) {
        let id = identity.id
        guard !suspended, buttons[id]?.identity == identity else { return }
        if active {
            pointer = nil
            selected = id
        } else if selected == id { selected = nil }
        refresh()
    }

    func reset() {
        selected = nil
        pendingFocus = nil
        press = nil
        camera = OrbitCamera()
        refresh()
    }

    override func layout() {
        super.layout()
        if lastSize != bounds.size {
            lastSize = bounds.size
            refresh()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let visibility = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                          NSWindow.didResignKeyNotification]
        for name in visibility + [NSWindow.willCloseNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
        if let window {
            for name in visibility {
                NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: name, object: window)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(stop), name: NSWindow.willCloseNotification,
                                                   object: window)
        }
        visibilityChanged()
    }

    override func viewDidHide() {
        super.viewDidHide()
        stop()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        visibilityChanged()
    }

    @objc private func visibilityChanged() {
        if window?.isKeyWindow != true {
            pointer = nil
            press = nil
        }
        refresh()
    }

    private var active: Bool {
        !suspended && !isHiddenOrHasHiddenAncestor && window?.isKeyWindow == true
            && window?.occlusionState.contains(.visible) == true
    }

    private func cancelRefinement() {
        refinement?.cancel()
        refinement = nil
    }

    @objc func stop() {
        cancelRefinement()
        pauseClock()
    }

    private func pauseClock() {
        link?.invalidate()
        link = nil
        clock.pause()
    }

    var wantsMotion: Bool {
        !suspended && !reduceMotion && hover == nil && selected == nil && press == nil && points.count > 1
    }

    private func schedule() {
        guard active else { stop(); return }
        guard wantsMotion else { pauseClock(); return }
        guard link == nil else { return }
        let display = displayLink(target: self, selector: #selector(tick(_:)))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 20, preferred: 15)
        display.add(to: .main, forMode: .common)
        link = display
    }

    @objc private func tick(_ display: CADisplayLink) {
        guard link === display else { return }
        clock.tick(display.timestamp)
        refresh()
    }

    private func refresh() {
        guard let scene, bounds.width > 1, bounds.height > 1 else { stop(); return }
        points = scene.project(at: clock.time, camera: camera, size: bounds.size)
        if let request = pendingFocus, let i = scene.indices[request.nodeID] {
            pendingFocus = nil
            selected = request.nodeID
            camera.pan += center - points[i].center
            points = scene.project(at: clock.time, camera: camera, size: bounds.size)
        }
        hover = press == nil ? pointer.flatMap(hit) : nil
        // Invalidate only the previous and current system, including the preview
        // bubble when visible. The static star field lives in a separate layer.
        var next = CGRect.null
        for (i, point) in points.enumerated() {
            next = next.union(Self.spriteBounds(point, center: i == 0))
        }
        if hover != nil || selected != nil { next = bounds }
        let repaint = next.union(dirty).intersection(bounds)
        if !repaint.isNull { setNeedsDisplay(repaint) }
        dirty = next
        schedule()
    }

    // Cover even the rotated diagonal of 8r by 4r artwork, plus a
    // question badge or enlarged hovered worker. Hit areas stay unchanged.
    static func spriteBounds(_ point: OrbitScene.Projection, center: Bool) -> CGRect {
        point.center.square(point.radius * (center ? 4.5 : 2.1) + 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let scene, let model,
              points.count == scene.bodies.count else { return }
        let changing = lastDrawnZoom != camera.zoom || lastDrawnYaw != camera.yaw
        if changing { cancelRefinement() }
        let detail = (changing || refinement != nil) && active ? OrbitPainter.Refinement() : nil
        let start = CACurrentMediaTime()
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds.intersection(dirtyRect))
        context.interpolationQuality = .high
        context.setShouldAntialias(true)
        let focus = hover ?? selected.flatMap { scene.indices[$0] }
        OrbitPainter.links(context, scene: scene, points: points, focus: focus)
        for i in points.indices.sorted(by: { points[$0].z < points[$1].z }) {
            guard Self.spriteBounds(points[i], center: i == 0).intersects(dirtyRect) else { continue }
            let index = indices[scene.bodies[i].id] ?? -1
            OrbitPainter.sprite(context, point: points[i], index: index, camera: camera,
                                highlighted: i == focus, question: badges.contains(i), refinement: detail)
        }
        if !suspended, let angle = Self.upcomingAngle(camera, from: lastDrawnYaw, count: points.count - 1) {
            prepareMiniatures(angle, scene: scene, transform: context.ctm, start: start)
        }
        lastDrawnYaw = camera.yaw
        lastDrawnZoom = camera.zoom
        // Wait for input to settle before preparing the remaining textures.
        // A new turn, zoom or pause cancels this work before the next slice.
        if refinement == nil, let detail, !detail.pending.isEmpty {
            refinement = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(40))
                    guard self?.active == true else {
                        self?.refinement = nil
                        return
                    }
                    try await detail.prepare()
                } catch { return }
                self?.refinement = nil
                self?.needsDisplay = true
            }
        }
        if let i = focus, let node = model.byID[scene.bodies[i].id] {
            let parent = scene.bodies[i].parent.flatMap { model.byID[scene.bodies[$0].id]?.title }
            OrbitPainter.peek(points[i], in: bounds.size, title: node.title, detail: node.statusLabel, parent: parent)
        }
    }

    // Large graphs can request all 64 turntable images at once on a yaw
    // boundary. Predict just the next pose during a continuous turn.
    static func upcomingAngle(_ camera: OrbitCamera, from previous: Double, count: Int) -> Int? {
        let velocity = camera.yaw - previous
        guard count > 30, camera.yaw != 0, abs(velocity) > 0.0001, abs(velocity) <= 0.18 else { return nil }
        var predicted = camera
        predicted.yaw += velocity * 5
        let delta = predicted.angle - camera.angle
        return delta == 0 ? nil : camera.angle + delta.signum()
    }

    // No timer or queued work to survive a pause. Spend at most the spare
    // part of an 8 ms draw, checking the budget before each visible miniature.
    private func prepareMiniatures(_ angle: Int, scene: OrbitScene, transform: CGAffineTransform, start: Double) {
        let deadline = min(start + 0.008, CACurrentMediaTime() + 0.0035)
        let scale = max(hypot(transform.a, transform.b), hypot(transform.c, transform.d))
        for i in points.indices.dropFirst() {
            guard CACurrentMediaTime() < deadline else { return }
            let pixels = points[i].radius * 2.52 * scale
            guard pixels <= 96, Self.spriteBounds(points[i], center: false).intersects(bounds),
                  let index = indices[scene.bodies[i].id], index > 0 else { continue }
            _ = OrbitPainter.texture(index: index, angle: angle, pixels: pixels)
        }
    }

    func hit(_ point: Point) -> Int? {
        OrbitScene.hit(point, in: points, badges: badges)
    }

    private func node(at point: Point) -> GraphNode? {
        guard let index = hit(point), let scene else { return nil }
        return model?.byID[scene.bodies[index].id]
    }

    private func locate(_ event: NSEvent) -> Point {
        let point = convert(event.locationInWindow, from: nil)
        return Point(point.x, point.y)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow,
                                                       .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        guard !suspended else { return }
        pointer = locate(event)
        if hover != pointer.flatMap(hit) { refresh() }
    }
    override func mouseExited(with event: NSEvent) {
        pointer = nil
        if hover != nil { refresh() }
    }

    override func mouseDown(with event: NSEvent) {
        guard !suspended else { return }
        let p = locate(event)
        window?.makeFirstResponder(self)
        selected = nil
        press = OrbitPress(origin: p, identity: node(at: p).map(OrbitPress.Identity.init), camera: camera)
        stop()
    }

    override func mouseDragged(with event: NSEvent) {
        guard !suspended, let delta = press?.update(locate(event)), let press else { return }
        camera = press.camera
        if event.modifierFlags.contains(.shift) { camera.pan += delta }
        else { camera.turn(delta) }
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        guard !suspended, let press else { return }
        self.press = nil
        let p = locate(event)
        pointer = bounds.contains(p.cg) ? p : nil
        refresh()
        let node = node(at: p)
        guard press.accepts(p, node), pointer != nil else { return }
        if let node { open?(node) }
        else if event.clickCount > 1 { reset() }
    }

    override func scrollWheel(with event: NSEvent) {
        guard !suspended else { return }
        pointer = locate(event)
        if event.modifierFlags.contains(.shift) { camera.pan += Point(event.scrollingDeltaX, event.scrollingDeltaY) }
        else {
            let rate = event.hasPreciseScrollingDeltas ? 0.009 : 0.085
            camera.magnify(exp(event.scrollingDeltaY * rate), around: locate(event) - center)
        }
        refresh()
    }

    override func magnify(with event: NSEvent) {
        guard !suspended else { return }
        pointer = locate(event)
        camera.magnify(1 + event.magnification, around: locate(event) - center)
        refresh()
    }

    override func rotate(with event: NSEvent) {
        guard !suspended else { return }
        camera.roll -= Double(event.rotation) * .pi / 180
        refresh()
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if selected == nil { selected = scene?.bodies.first?.id }
        refresh()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        selected = nil
        refresh()
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard !suspended, let scene, !scene.bodies.isEmpty,
              event.modifierFlags.intersection([.command, .control]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        let current = selected.flatMap { scene.indices[$0] } ?? 0
        switch event.keyCode {
        case 53: selected = nil
        case 15, 115, 29: reset(); return
        case 24, 69: camera.magnify(1.17)
        case 27, 78: camera.magnify(1 / 1.17)
        case 36, 49, 76:
            if let selected, let node = model?.byID[selected] { open?(node) }
            return
        case 123...126:
            if event.modifierFlags.contains(.option) {
                camera.turn([Point(-14, 0), Point(14, 0), Point(0, 14), Point(0, -14)][Int(event.keyCode) - 123])
            } else {
                let next: Int
                switch event.keyCode {
                case 123: next = max(0, current - 1)
                case 124: next = min(scene.bodies.count - 1, current + 1)
                case 125: next = scene.children[current].first ?? current
                default: next = scene.bodies[current].parent ?? 0
                }
                pointer = nil
                selected = scene.bodies[next].id
                if points.indices.contains(next), !bounds.insetBy(dx: 32, dy: 32).contains(points[next].center.cg) {
                    camera.pan += center - points[next].center
                }
            }
        default: super.keyDown(with: event); return
        }
        refresh()
    }
}

private final class OrbitAgentButton: NSAccessibilityElement {
    let identity: OrbitPress.Identity
    private weak var surface: OrbitSurface?

    @MainActor init(identity: OrbitPress.Identity, surface: OrbitSurface) {
        self.identity = identity
        self.surface = surface
        super.init()
        setAccessibilityParent(surface)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("orbit-node-\(identity.id)")
        setAccessibilityElement(true)
    }

    // These synchronous AppKit accessibility entry points predate main
    // actor annotations. Resolve frames and actions only on the UI thread.
    override func accessibilityFrame() -> NSRect {
        guard Thread.isMainThread else { return .zero }
        return MainActor.assumeIsolated { [surface, identity] in surface?.frame(for: identity) ?? .zero }
    }
    override func accessibilityPerformPress() -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { [surface, identity] in surface?.activate(identity) ?? false }
    }
    override func setAccessibilityFocused(_ focused: Bool) {
        guard Thread.isMainThread else { return }
        super.setAccessibilityFocused(focused)
        MainActor.assumeIsolated { [surface, identity] in surface?.focus(identity, active: focused) }
    }
}
