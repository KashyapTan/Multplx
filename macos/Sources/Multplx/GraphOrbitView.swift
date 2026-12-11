import QuartzCore
import SwiftUI
import simd

@MainActor
final class GraphOrbitControls: ObservableObject {
    weak var surface: GraphOrbitSurface?
    @Published var percent = 100
}

struct GraphOrbitView: NSViewRepresentable {
    let controls: GraphOrbitControls
    let layout: GraphLayout
    let nodes: [String: GraphNode]
    let selectedID: String?
    let focus: GraphFocusRequest?
    let onSelect: (String?) -> Void
    let unavailable: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> GraphOrbitSurface {
        let surface = GraphOrbitSurface(frame: .zero)
        controls.surface = surface
        return surface
    }

    func updateNSView(_ view: GraphOrbitSurface, context: Context) {
        view.onSelect = onSelect
        view.onFailure = unavailable
        view.onZoom = { [weak controls] percent in
            DispatchQueue.main.async {
                if controls?.percent != percent { controls?.percent = percent }
            }
        }
        guard enabled else {
            view.suspend()
            return
        }
        let cards = layout.placements.compactMap { placement in
            nodes[placement.id].map { GraphCardContent($0, placement: placement) }
        }
        view.update(layout: layout, cards: cards, dark: colorScheme == .dark, selectedID: selectedID, focus: focus)
    }

    static func dismantleNSView(_ view: GraphOrbitSurface, coordinator: ()) {
        view.suspend()
    }
}

final class GraphOrbitSurface: NSView {
    typealias V = SIMD3<Float>
    typealias Pair = SIMD2<Float>
    typealias Q = simd_quatf

    // 792 vertices × 48 bytes + 242 × 104 R8 texels per agent keeps the mesh
    // and label data below 32 MiB for 512 cards. Flat remains available
    // for larger trees and reuses the same branch and history filters.
    static let maximumCards = 512
    private(set) var renderer: GraphOrbitRenderer?
    private var lastLayout: GraphLayout?
    private(set) var tree: GraphOrbitLayout!
    var onSelect: ((String?) -> Void)?
    var onFailure: (() -> Void)?
    var onZoom: ((Int) -> Void)?
    private var lastZoom = -1
    private var pendingFocus: GraphFocusRequest?
    private var lastFocus: GraphFocusRequest?
    private var dark = false
    private var needsFit = true
    private var retryPending = false
    private var lastSize = CGSize.zero
    private(set) var rotation = Q(angle: 0, axis: V(0, 1, 0))
    var pan = Pair.zero
    private(set) var fitScale: Float = 1
    var scale: Float = 1
    var velocity = V.zero
    private(set) var link: CADisplayLink?
    private var previousTime = 0.0, lastDrag = 0.0
    private var selected = -1, hovered = -1
    private var distance: Float { max(1600, tree.radius * (tree.ids.count > 7 ? 8.0 : 2.6)) }
    var center: Pair { Pair(Float(bounds.midX), Float(bounds.midY) + 28) }
    private var pixelScale: Double { min(2, window?.backingScaleFactor ?? 2) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private func orientation(_ pitch: Float, _ yaw: Float, _ roll: Float = 0) -> Q {
        Q(angle: roll, axis: V(0, 0, 1)) * Q(angle: pitch, axis: V(1, 0, 0)) * Q(angle: yaw, axis: V(0, 1, 0))
    }

    func update(
        layout: GraphLayout, cards: [GraphCardContent], dark: Bool, selectedID: String?, focus: GraphFocusRequest?
    ) {
        guard cards.count == layout.placements.count, cards.count <= Self.maximumCards else {
            fallback()
            return
        }
        do {
            let first = renderer == nil
            if first {
                let renderer = try GraphOrbitRenderer()
                self.renderer = renderer
                wantsLayer = true
                layer?.masksToBounds = true
                layer?.addSublayer(renderer.canvas)
                lastSize = .zero
            }
            guard let renderer else { return }
            let changed = self.lastLayout != layout
            self.lastLayout = layout
            if changed {
                tree = GraphOrbitLayout(layout)
                hovered = -1
                stop()
                rotation = orientation(tree.initialPitch, tree.ids.count > 7 ? 0.02 : 0.24)
                needsFit = true
            }
            if first || changed { try renderer.setTree(tree) }
            let contentChanged = try renderer.updateCards(cards, dark: dark)
            self.dark = dark
            let previous = selected
            selected = selectedID.flatMap { tree.ids.firstIndex(of: $0) } ?? -1
            if lastFocus != focus {
                pendingFocus = focus
                lastFocus = focus
            }
            if first || changed || contentChanged || previous != selected || pendingFocus != nil {
                refresh()
            }
        } catch { fallback() }
    }

    private func fallback() {
        suspend()
        DispatchQueue.main.async { [weak self] in self?.onFailure?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(suspend), name: NSWindow.willCloseNotification, object: window)
            refresh()
        } else {
            stop()
        }
    }

    override func layout() {
        super.layout()
        if bounds.size != lastSize { refresh() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refresh()
    }

    @objc func suspend() {
        stop()
        if dragging {
            NSCursor.pop()
            dragging = false
        }
        hovered = -1
        renderer?.canvas.removeFromSuperlayer()
        renderer = nil
    }

    private func refresh() {
        guard let renderer, tree != nil, bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.canvas.frame = bounds
        CATransaction.commit()
        do { try renderer.resize(bounds.size, scale: pixelScale) } catch {
            fallback()
            return
        }
        if lastSize != bounds.size && scale == fitScale { needsFit = true }
        lastSize = bounds.size
        if needsFit {
            fit()
            needsFit = false
        }
        if let request = pendingFocus, let i = tree.ids.firstIndex(of: request.nodeID) {
            pendingFocus = nil
            focus(i)
        } else {
            drawFrame()
        }
    }

    func reset() {
        guard let tree else { return }
        stop()
        rotation = orientation(tree.initialPitch, tree.ids.count > 7 ? 0.02 : 0.24)
        fit()
    }
    func fit() {
        guard let tree else { return }
        stop()
        var lo = Pair(repeating: Float.infinity)
        var hi = -lo
        for idx in tree.positions.indices {
            let w: Float = idx == 0 ? 122 : 112
            for x in [-w, w] {
                for y: Float in [-53, 53] {
                    for z: Float in [-22, 22] {
                        let p = rotation.act(tree.positions[idx] + V(x, y, z))
                        let proj = Pair(p.x, p.y) / (1 - p.z / distance)
                        lo = simd_min(lo, proj)
                        hi = simd_max(hi, proj)
                    }
                }
            }
        }
        let range = hi - lo
        fitScale = min(1.2, max(1, Float(bounds.width - 80)) / range.x, max(1, Float(bounds.height - 126)) / range.y)
        scale = fitScale
        pan = -(lo + hi) * 0.5 * scale
        drawFrame()
    }
    func zoom(_ factor: Float, at anchor: Pair? = nil) {
        guard factor.isFinite && factor > 0 else { return }
        let p = (anchor ?? center) - center
        let next = min(3, max(fitScale * 0.33, scale * factor))
        pan = p + (pan - p) * (next / scale)
        scale = next
        drawFrame()
    }
    func projected(_ pos: V) -> Pair {
        let p = rotation.act(pos)
        return center + pan + scale * Pair(p.x, p.y) / (1 - p.z / distance)
    }
    func focus(_ i: Int) {
        stop()
        scale = 1.45
        pan = .zero
        pan = center - projected(tree.positions[i])
        drawFrame()
    }
    func drawFrame() {
        guard let renderer, let tree, window != nil, !isHiddenOrHasHiddenAncestor,
            bounds.width > 1, bounds.height > 1
        else { return }
        let camera = GraphUniforms(
            orientation: rotation.vector,
            frame: .init(Float(bounds.width), Float(bounds.height), pan.x, pan.y + 28),
            view: .init(distance, scale, Float(pixelScale), 0),
            options: .init(Float(hovered), Float(selected), Float(tree.ids.count), dark ? 1 : 0)
        )
        if !renderer.render(camera), !retryPending {
            // Coalesce fast gestures and retry the latest state once after a busy queue.
            retryPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                self?.drawFrame()
                self?.retryPending = false
            }
        }
        let percent = Int((scale * 100).rounded())
        if percent != lastZoom {
            onZoom?(percent)
            lastZoom = percent
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let tree, renderer != nil else { return }
        switch event.keyCode {
        case 53: onSelect?(nil)
        case 36 where selected >= 0: focus(selected)
        case 123, 124, 125, 126:
            let step = (event.keyCode == 123 || event.keyCode == 126) ? -1 : 1
            let index = min(tree.ids.count - 1, max(0, selected + step))
            onSelect?(tree.ids[index])
            focus(index)
        default: super.keyDown(with: event)
        }
    }

    // Cast the inverse camera ray into the stationary card solids.
    func hit(_ p: Pair) -> Int {
        guard let tree else { return -1 }
        let point = (p - center - pan) / scale
        let eye = rotation.inverse.act(V(0, 0, distance))
        var dir = rotation.inverse.act(V(point.x, point.y, -distance))
        for i in 0..<3 where abs(dir[i]) < 1e-6 { dir[i] = 1e-6 }
        var best = Float.infinity
        var which = -1
        for idx in tree.positions.indices {
            let half = GraphOrbitLayout.halfSize(idx)
            let near = (tree.positions[idx] - half - eye) / dir
            let far = (tree.positions[idx] + half - eye) / dir
            let a = simd_min(near, far).max()
            let b = simd_max(near, far).min()
            if a <= b && a > 0 && a < best {
                best = a
                which = idx
            }
        }
        return which
    }
    func locate(_ e: NSEvent) -> Pair {
        let p = convert(e.locationInWindow, from: nil)
        return Pair(Float(p.x), Float(bounds.height - p.y))
    }
    // Arcball maps the outer annulus into roll. No Euler clamps or pole singularities.
    func sphere(_ p: Pair) -> V {
        let local = (p - center) / (Float(min(bounds.width, bounds.height)) * 0.56)
        let d = length_squared(local)
        let z: Float = d <= 0.5 ? sqrt(1 - d) : 0.5 / sqrt(d)
        return normalize(V(local.x, local.y, z))
    }
    func orbit(_ start: Pair, _ end: Pair, _ dt: Double) {
        let q = Q(from: sphere(start), to: sphere(end))
        rotation = simd_normalize(q * rotation)
        if q.angle > 0.00001 {
            let speed = min(4.2, q.angle / Float(min(0.08, max(0.003, dt))))
            velocity = velocity * 0.4 + q.axis * speed * 0.6
        }
        drawFrame()
    }
    func stop() {
        link?.invalidate()
        link = nil
        velocity = .zero
    }
    func coast() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, length(velocity) > 0.045, link == nil else {
            return
        }
        previousTime = CACurrentMediaTime()
        link = displayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
    }
    @objc func tick(_ display: CADisplayLink) {
        if isHidden || window?.occlusionState.contains(.visible) != true {
            stop()
            return
        }
        let now = CACurrentMediaTime()
        let dt = Float(min(0.05, now - previousTime))
        previousTime = now
        let speed = length(velocity)
        if speed < 0.015 {
            stop()
            return
        }
        rotation = simd_normalize(Q(angle: speed * dt, axis: velocity / speed) * rotation)
        velocity *= exp(-4.3 * dt)
        drawFrame()
    }
    var last = Pair.zero, dragging = false
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp], owner: self))
    }
    override func mouseMoved(with e: NSEvent) {
        guard renderer != nil && link == nil && !dragging else { return }
        let n = hit(locate(e))
        if n != hovered {
            hovered = n
            drawFrame()
        }
    }
    override func mouseExited(with e: NSEvent) {
        if hovered != -1 {
            hovered = -1
            drawFrame()
        }
    }
    override func mouseDown(with e: NSEvent) {
        guard renderer != nil else { return }
        window?.makeFirstResponder(self)
        stop()
        last = locate(e)
        lastDrag = e.timestamp
        dragging = false
    }
    override func mouseDragged(with e: NSEvent) {
        let p = locate(e)
        if !dragging && length(p - last) < 2 { return }
        if !dragging { NSCursor.closedHand.push() }
        dragging = true
        hovered = -1
        if e.modifierFlags.contains(.shift) || e.buttonNumber != 0 {
            pan += p - last
            velocity = .zero
            drawFrame()
        } else if e.modifierFlags.contains(.option) {
            rotation = simd_normalize(orientation(0, 0, (p.x - last.x) * 0.007) * rotation)
            velocity = V(0, 0, (p.x - last.x) * 0.25)
            drawFrame()
        } else {
            orbit(last, p, e.timestamp - lastDrag)
        }
        last = p
        lastDrag = e.timestamp
    }
    override func mouseUp(with e: NSEvent) {
        if dragging {
            NSCursor.pop()
            dragging = false
            if e.timestamp - lastDrag < 0.085 { coast() }
        } else {
            let i = hit(locate(e))
            onSelect?(i >= 0 ? tree.ids[i] : nil)
            if e.clickCount > 1 { if i < 0 { reset() } else { focus(i) } }
        }
    }
    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }
    override func scrollWheel(with e: NSEvent) {
        stop()
        if e.modifierFlags.contains(.shift) {
            pan += Pair(Float(e.scrollingDeltaX), -Float(e.scrollingDeltaY))
            drawFrame()
        } else {
            zoom(exp(Float(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 0.009 : 0.085)), at: locate(e))
        }
    }
    override func magnify(with e: NSEvent) {
        stop()
        zoom(Float(1 + e.magnification), at: locate(e))
    }
    override func rotate(with e: NSEvent) {
        stop()
        rotation = simd_normalize(orientation(0, 0, Float(e.rotation) * Float.pi / 180) * rotation)
        drawFrame()
    }
}
