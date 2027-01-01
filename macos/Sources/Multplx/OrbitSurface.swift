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

extension GraphNode {
    // A timer can project "busy" without a provider turn. Conversely, a
    // turn can stay bound while awaiting an answer, approval or safe exit.
    var workingInOrbit: Bool {
        guard !isRoot, !isHistorical, !graphHidden, let task, task.observationQuality == "current",
              let agent = task.nativeAgent, agent.state == "busy", agent.hasActiveTurn else { return false }
        return task.boardStatus == .working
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
    private var lightStarts: [String: Double] = [:]
    var inspectedIndex: Int? {
        guard !suspended else { return nil }
        return hover ?? selected.flatMap { scene?.indices[$0] }
    }
    private var inspecting: Bool { hover != nil || selected != nil || press != nil }
    var staticTurn: Bool { turn.working && (turn.reduced || unavailable || inspecting) }
    private(set) var turn = OrbitTurn()
    private(set) var turnFrame: OrbitTurn.Frame?
    private var rendering: Task<Void, Never>?
    private var unavailable = false
    private var conservingPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
    private var previousVisibility: UInt64?
    private var previousScale: UInt64?
    private func traceVisibility() {
        guard RenderTrace.active else { return }
        var flags: UInt64 = 0
        if window?.isKeyWindow == true { flags |= 1 }
        if window?.occlusionState.contains(.visible) == true { flags |= 2 }
        if suspended { flags |= 4 }
        if reduceMotion { flags |= 8 }
        if hover != nil || selected != nil { flags |= 16 }
        if press != nil { flags |= 32 }
        if NSApp.isActive { flags |= 64 }
        if isHiddenOrHasHiddenAncestor { flags |= 128 }
        if flags != previousVisibility {
            previousVisibility = flags
            RenderTrace.event("Orbit visibility", value: flags)
        }
    }
    #endif
    private var indices: [String: Int] = [:]
    private var badges = Set<Int>()
    private var hover: Int?
    private var pointer: Point?
    private var press: OrbitPress?
    private var suspended = true, reduceMotion = false, dark = true
    private var increasedContrast = false
    private var resetSequence = 0
    private var lastFocus: GraphFocusRequest?
    private var pendingFocus: GraphFocusRequest?
    private var tracking: NSTrackingArea?
    private var lastSize = CGSize.zero
    private var lastDrawnYaw = 0.0, lastDrawnZoom = 1.0
    private(set) var refinement: Task<Void, Never>?
    private var dirty = CGRect.null
    private var buffers: [CGContext?] = [nil, nil]
    private var nextBuffer = 0
    var open: ((GraphNode) -> Void)?
    private var buttons: [String: OrbitAgentButton] = [:]

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { !suspended }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var center: Point { Point(bounds.midX, bounds.midY) }

    func update(model: GraphModel, scene: OrbitScene, paused: Bool, reduced: Bool,
                focus: GraphFocusRequest?, resetSequence: Int, working: Bool = false, dark: Bool = true,
                increasedContrast: Bool = false, live: Bool = false) {
        let working = working && scene.bodies.first?.id == GraphModel.rootID
        // Keep hit targets current even when only a transcript changed.
        // Rebuilding accessibility children on every token interrupts focus.
        var starts: [String: Double] = [:]
        let next = scene.bodies.compactMap { body -> Appearance? in
            guard let node = model.byID[body.id] else { return nil }
            if live && !reduced && node.workingInOrbit {
                starts[node.id] = lightStarts[node.id] ?? clock.time
            }
            return Appearance(identity: OrbitPress.Identity(node), parent: body.parent,
                              title: node.threadTitle, subtitle: node.subtitle, status: node.statusLabel,
                              index: model.orbitIndex(for: node.id),
                              question: node.attention.contains { $0.kind == .question })
        }
        if next == nodeAppearances, starts == lightStarts, working == turn.working,
           paused == suspended, reduced == reduceMotion, dark == self.dark,
           increasedContrast == self.increasedContrast, focus == lastFocus, resetSequence == self.resetSequence {
            self.model = model
            return
        }
        if reduced != turn.reduced || dark != self.dark { cancelFrame() }
        if unavailable && dark != self.dark { turnFrame = nil }
        turn.update(working: working, reduced: reduced)
        if scene.bodies.first?.id != GraphModel.rootID {
            cancelFrame()
            turn.freeze()
        }
        self.dark = dark
        self.increasedContrast = increasedContrast
        nodeAppearances = next
        lightStarts = starts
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
            let parent = body.parent.flatMap { model.byID[scene.bodies[$0].id]?.threadTitle }
            let status = node.isRoot && turn.working && node.statusLabel != "Working"
                ? "Working · " + node.statusLabel : node.statusLabel
            let worker = node.hostAgent?.isIndividual == true ? "Worker" : nil
            let label = [node.threadTitle, node.subtitle, worker, status, parent.map { "Reports to \($0)" }]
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
        for name in visibility + [NSWindow.willCloseNotification, .NSProcessInfoPowerStateDidChange] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(powerChanged),
                                                   name: .NSProcessInfoPowerStateDidChange, object: nil)
            conservingPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            for name in visibility {
                NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: name, object: window)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(stop), name: NSWindow.willCloseNotification,
                                                   object: window)
        }
        visibilityChanged()
    }

    @objc private func powerChanged() {
        conservingPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        schedule()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refresh()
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
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        traceVisibility()
        #endif
        cancelRefinement()
        cancelFrame()
        buffers[0] = nil
        buffers[1] = nil
        if !turn.working { turn.freeze() }
        pauseClock()
    }

    private func pauseClock() {
        link?.invalidate()
        link = nil
        clock.pause()
        turn.pause()
    }

    var wantsMotion: Bool {
        guard !suspended, !reduceMotion, !inspecting else { return false }
        if points.count > 1 { return true }
        // A focused branch can consist solely of its working coordinator.
        guard !lightStarts.isEmpty, let point = points.first else { return false }
        return point.center.square(point.radius * 1.26).intersects(visibleRect)
    }

    private var visibleRoot: OrbitScene.Projection? {
        guard scene?.bodies.first?.id == GraphModel.rootID, let root = points.first,
              root.center.square(root.radius * 3.4).intersects(visibleRect) else { return nil }
        return root
    }

    private func cancelFrame() {
        rendering?.cancel()
        rendering = nil
    }

    /// One outstanding frame at most. Compilation, rendering and the GPU
    /// fence are all off the main actor. A late completion after a pause,
    /// a turn change or a switch to reduced motion cannot replace the pose.
    private func prepareTurn() {
        guard !unavailable, rendering == nil, let root = visibleRoot else { return }
        let pose = turn.pose(radius: root.radius, scale: Double(window?.backingScaleFactor ?? 2), dark: dark)
        guard pose != (turnFrame ?? OrbitCatalog.restingTurn(dark: dark))?.pose else { return }
        rendering = Task { [weak self] in
            let image = await OrbitAccretion.shared.frame(radius: pose.radius, seconds: pose.seconds, dark: pose.dark)
            guard let self, !Task.isCancelled else { return }
            self.rendering = nil
            guard let image else {
                // Hardware or device failure retains the illustration and
                // a static working cue without scheduling empty frames.
                self.unavailable = true
                if self.turnFrame?.pose.dark != self.dark { self.turnFrame = nil }
                self.schedule()
                self.needsDisplay = true
                return
            }
            guard self.active, let root = self.visibleRoot else { return }
            self.turnFrame = OrbitTurn.Frame(pose: pose, image: image)
            // A moving graph draws this sprite with the next projection.
            // Avoid an additional drawing pass per GPU completion.
            if !self.wantsMotion {
                if self.wantsLayer, let layer = self.layer {
                    self.publish(to: layer)
                } else {
                    self.setNeedsDisplay(root.center.square(root.radius * 3.4 + 2))
                }
            }
            if !self.turn.animating { self.prepareTurn() }
        }
    }

    private var animateTurn: Bool { !inspecting && !unavailable && turn.animating && visibleRoot != nil }

    static func preferredRate(conservingPower: Bool, workersMoving: Bool) -> Float {
        conservingPower || !workersMoving ? 30 : 60
    }

    private func schedule() {
        guard active else { stop(); return }
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        traceVisibility()
        #endif
        let recolor = turnFrame.map { $0.pose.dark != dark } ?? false
        if inspecting && turn.animating && !recolor { cancelFrame() }
        if !turn.animating || (inspecting && recolor) { prepareTurn() }
        let busy = animateTurn
        if !busy { turn.pause() }
        if !wantsMotion { clock.pause() }
        guard wantsMotion || busy else { pauseClock(); return }
        let display = link ?? displayLink(target: self, selector: #selector(tick(_:)))
        let fps = Self.preferredRate(conservingPower: conservingPower, workersMoving: wantsMotion && points.count > 1)
        if display.preferredFrameRateRange.preferred != fps {
            display.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: fps, preferred: fps)
        }
        if link == nil {
            display.add(to: .main, forMode: .common)
            link = display
        }
    }

    @objc private func tick(_ display: CADisplayLink) {
        guard link === display else { return }
        // Project to the intended presentation time, including adaptive
        // refresh displays. The orbit speed never depends on frame count.
        advance(at: display.targetTimestamp)
    }

    func advance(at timestamp: Double) {
        guard active else { stop(); return }
        if animateTurn {
            if rendering != nil && turn.working {
                // A cold pipeline or a busy GPU must not let the clock
                // run ahead of the last submitted pose.
                turn.pause()
            } else {
                turn.advance(timestamp)
                prepareTurn()
                if !turn.animating { schedule() }
            }
        } else if !wantsMotion { schedule() }
        // Never couple the workers to the central sprite's GPU latency.
        let moving = wantsMotion
        if moving { clock.tick(timestamp) }
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        if RenderTrace.active { RenderTrace.event("Orbit tick", value: UInt64(clock.time * 1e6)) }
        #endif
        if moving { refresh(present: true) }
    }

    private func refresh(present: Bool = false) {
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
        dirty = next
        if present, wantsLayer, let layer {
            publish(to: layer)
        } else if !repaint.isNull {
            setNeedsDisplay(repaint)
        }
        schedule()
    }

    // Cover even the rotated diagonal of 8r by 4r artwork, plus a
    // question badge or enlarged selected worker. Hit areas stay unchanged.
    static func spriteBounds(_ point: OrbitScene.Projection, center: Bool) -> CGRect {
        point.center.square(point.radius * (center ? 4.5 : 2.1) + 8)
    }

    // NSView.draw may record drawing commands in point space, even on
    // Retina. Rasterize the projected group in backing pixels instead,
    // keeping fractional sprite positions inside the image. A symmetric
    // inset lets the layer center it without stretching or moving the view.
    struct Raster {
        let rect: CGRect
        let width, height: Int
        let scale: CGFloat

        init?(bounds: CGRect, coverage: CGRect, scale: CGFloat) {
            let visible = bounds.intersection(coverage)
            guard scale > 0, !visible.isEmpty else { return nil }
            // Keep a small margin so normal motion rarely resizes the buffers.
            func inset(_ distance: CGFloat) -> Int {
                max(0, Int(distance * scale) / 32 * 32)
            }
            let dx = inset(min(visible.minX - bounds.minX, bounds.maxX - visible.maxX))
            let dy = inset(min(visible.minY - bounds.minY, bounds.maxY - visible.maxY))
            width = Int(ceil(bounds.width * scale)) - 2 * dx
            height = Int(ceil(bounds.height * scale)) - 2 * dy
            self.scale = scale
            let w = CGFloat(width) / scale, h = CGFloat(height) / scale
            rect = CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
        }

        func bitmap(reusing previous: CGContext?, colorSpace: CGColorSpace? = nil) -> CGContext? {
            // Match the display at draw time so Core Animation can publish the
            // frame without converting the entire image on every tick.
            let destination = colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            let space = destination ?? CGColorSpaceCreateDeviceRGB()
            if let previous, previous.width == width, previous.height == height,
               previous.colorSpace == space {
                previous.clear(CGRect(x: 0, y: 0, width: width, height: height))
                return previous
            }
            func makeContext(_ profile: CGColorSpace) -> CGContext? {
                CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                          space: profile,
                          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            }
            if let context = makeContext(space) { return context }
            return destination == nil ? nil : makeContext(CGColorSpaceCreateDeviceRGB())
        }

        func project(_ context: CGContext) {
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -rect.minX, y: -rect.maxY)
        }
    }

    override func updateLayer() {
        if let layer { publish(to: layer) }
    }

    private func publish(to layer: CALayer) {
        let scale = window?.backingScaleFactor ?? layer.contentsScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let colorSpace = window?.colorSpace?.cgColorSpace ?? window?.screen?.colorSpace?.cgColorSpace
        guard let raster = Raster(bounds: bounds, coverage: dirty, scale: scale),
              let context = raster.bitmap(reusing: buffers[nextBuffer], colorSpace: colorSpace) else {
            layer.contents = nil
            return
        }
        // Alternate small stores so the previously submitted image can
        // stay with the compositor. Never pin a pair of full-screen images.
        if wantsMotion && active && context.height * context.bytesPerRow <= 4 * 1024 * 1024 {
            buffers[nextBuffer] = context
            nextBuffer = 1 - nextBuffer
        } else {
            buffers[0] = nil
            buffers[1] = nil
        }
        context.saveGState()
        raster.project(context)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        paint(context, in: raster.rect)
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.contentsGravity != .center { layer.contentsGravity = .center }
        layer.contents = context.makeImage()
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        if RenderTrace.active { RenderTrace.event("Orbit publish", value: UInt64(clock.time * 1e6)) }
        #endif
    }

    override func draw(_ dirtyRect: NSRect) {
        if let context = NSGraphicsContext.current?.cgContext { paint(context, in: dirtyRect) }
    }

    private func paint(_ context: CGContext, in dirtyRect: NSRect) {
        guard let scene, let model, points.count == scene.bodies.count else { return }
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        if RenderTrace.active {
            let scale = UInt64((hypot(context.ctm.a, context.ctm.b) * 1000).rounded())
            if scale != previousScale {
                previousScale = scale
                RenderTrace.event("Orbit scale", value: scale)
            }
            RenderTrace.event("Orbit draw", value: UInt64(clock.time * 1e6))
        }
        #endif
        let changing = lastDrawnZoom != camera.zoom || lastDrawnYaw != camera.yaw
        if changing { cancelRefinement() }
        let detail = (changing || refinement != nil) && active ? OrbitPainter.Refinement() : nil
        let start = CACurrentMediaTime()
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds.intersection(dirtyRect))
        context.interpolationQuality = .high
        context.setShouldAntialias(true)
        let focus = suspended ? nil : selected.flatMap { scene.indices[$0] }
        OrbitPainter.links(context, scene: scene, points: points, focus: focus, dark: dark,
                           increasedContrast: increasedContrast)
        let lighting = !lightStarts.isEmpty && active
        for i in points.indices.sorted(by: { points[$0].z < points[$1].z }) {
            guard Self.spriteBounds(points[i], center: i == 0).intersects(dirtyRect) else { continue }
            let id = scene.bodies[i].id
            let index = indices[id] ?? -1
            let lightTime = lighting ? lightStarts[id].map { clock.time - $0 } : nil
            if i == hover {
                context.saveGState()
                context.setAlpha(AstraControlAppearance.hoverOpacity(
                    enabled: !suspended, hovered: true, increasedContrast: increasedContrast))
            }
            OrbitPainter.sprite(context, point: points[i], index: index, camera: camera,
                                highlighted: i == focus, question: badges.contains(i), refinement: detail,
                                turn: index == 0 ? turnFrame : nil, dark: dark, staticTurn: staticTurn,
                                lightTime: lightTime)
            if i == hover { context.restoreGState() }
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
        if let i = inspectedIndex, let node = model.byID[scene.bodies[i].id] {
            let parent = scene.bodies[i].parent.flatMap { model.byID[scene.bodies[$0].id]?.threadTitle }
            OrbitPainter.peek(points[i], in: bounds.size, title: node.threadTitle, detail: node.statusLabel, parent: parent)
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

    var keyboardSelection: OrbitPress.Identity? {
        selected.flatMap { buttons[$0]?.identity }
    }

    func restoreKeyboardSelection(_ identity: OrbitPress.Identity) {
        guard !suspended, window?.firstResponder === self,
              buttons[identity.id]?.identity == identity else { return }
        selected = identity.id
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
                default: next = scene.bodies[current].parent ?? current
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
