import SwiftUI

/// SwiftUI uses displayScale to align layout but still draws glyphs at the
/// window's backing resolution *before* scaleEffect. Keep the geometry group
/// and AppKit controls intact and redraw its Core Graphics layers at final size.
struct WorkspaceDrawingScale: NSViewRepresentable {
    let zoom: CGFloat

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        marker.setAccessibilityElement(false)
        return marker
    }

    func updateNSView(_ view: Marker, context: Context) {
        view.zoom = zoom
    }

    final class Marker: NSView {
        var zoom: CGFloat = 1 {
            didSet { if zoom != 1 || drawing != nil { schedule() } }
        }
        private var drawing: Drawing?
        private var scheduled = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            schedule()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { drawing = nil } else { schedule() }
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            schedule()
        }

        private func schedule() {
            guard !scheduled else { return }
            scheduled = true
            // Wait for SwiftUI to attach the geometry group and set its transform.
            DispatchQueue.main.async { [weak self] in self?.updateScale() }
        }

        private func updateScale() {
            scheduled = false
            guard let window else { return }
            let target = window.backingScaleFactor * zoom
            if zoom == 1 {
                drawing?.reset(to: target)
                drawing = nil
                return
            }
            // Only the enclosing workspace geometry group carries this transform.
            var group = layer?.superlayer
            while let current = group {
                let transform = current.affineTransform()
                if abs(transform.a - zoom) < 0.0001, abs(transform.d - zoom) < 0.0001 {
                    if drawing?.layer !== current || drawing?.scale != target {
                        drawing = Drawing(current, scale: target)
                    }
                    return
                }
                group = current.superlayer
            }
            drawing = nil
        }
    }

    /// A changing label can revert to the window scale. Lazy lists can also
    /// insert new labels. Observe those changes locally, without frame polling.
    @MainActor private final class Drawing {
        weak var layer: CALayer?
        let scale: CGFloat
        private let redraws: Bool
        private var observation: NSKeyValueObservation?
        private var children: [ObjectIdentifier: Drawing] = [:]
        private var pending = false

        init?(_ layer: CALayer, scale: CGFloat) {
            // Stop at represented AppKit views, including the graph, text
            // editors and file previews, which manage their own backing.
            if let view = layer.delegate as? NSView,
               Bundle(for: type(of: view)) != Bundle(for: NSHostingView<EmptyView>.self) { return nil }
            self.layer = layer
            self.scale = scale
            // Only layers that draw into Core Animation's graphics context.
            // Images, shapes with their own display pipeline and backing
            // layers must retain their original resolution.
            let draw = #selector(CALayer.draw(in:)), display = #selector(CALayer.display)
            redraws = layer.method(for: draw) != CALayer.instanceMethod(for: draw) &&
                layer.method(for: display) == CALayer.instanceMethod(for: display)
            if redraws {
                observation = layer.observe(\.contentsScale) { [weak self] layer, _ in
                    guard abs(layer.contentsScale - scale) > 0.0001 else { return }
                    DispatchQueue.main.async { [weak self] in self?.refresh() }
                }
            } else {
                observation = layer.observe(\.sublayers) { [weak self] _, _ in
                    DispatchQueue.main.async { [weak self] in self?.scheduleChildren() }
                }
            }
            refresh()
        }

        func reset(to scale: CGFloat) {
            observation = nil
            if redraws { redraw(at: scale) }
            for child in children.values { child.reset(to: scale) }
        }

        // A list replacement may emit a notification per insertion. Reconcile
        // the final sibling set once after the current batch of notifications.
        private func scheduleChildren() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                self?.pending = false
                self?.refresh()
            }
        }

        private func refresh() {
            guard let layer else { return }
            if redraws { redraw(at: scale); return }
            var next: [ObjectIdentifier: Drawing] = [:]
            for child in layer.sublayers ?? [] {
                let id = ObjectIdentifier(child)
                if let existing = children[id], existing.layer === child {
                    next[id] = existing
                } else {
                    next[id] = Drawing(child, scale: scale)
                }
            }
            children = next
        }

        private func redraw(at scale: CGFloat) {
            guard let layer, abs(layer.contentsScale - scale) > 0.0001 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contentsScale = scale
            layer.setNeedsDisplay()
            CATransaction.commit()
        }
    }
}
