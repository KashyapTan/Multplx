import SwiftUI

/// displayScale aligns the workspace's geometry but SwiftUI may still draw
/// labels at the window scale before applying the zoom transform.
struct WorkspaceDrawingScale: ViewModifier {
    let zoom: CGFloat
    @State private var scope = Scope()

    func body(content: Content) -> some View {
        content.background { marker(.back) }.overlay { marker(.front) }
    }

    private func marker(_ edge: Edge) -> some View {
        Boundary(scope: scope, edge: edge, zoom: zoom)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private enum Edge { case back, front }

    private struct Boundary: NSViewRepresentable {
        let scope: Scope
        let edge: Edge
        let zoom: CGFloat

        func makeNSView(context: Context) -> Marker {
            let view = Marker()
            view.wantsLayer = true
            view.setAccessibilityElement(false)
            return view
        }

        func updateNSView(_ view: Marker, context: Context) {
            view.scope = scope
            if edge == .back { scope.back = view } else { scope.front = view }
            scope.zoom = zoom
            scope.schedule()
        }
    }

    final class Marker: NSView {
        fileprivate weak var scope: Scope?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            scope?.schedule()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scope?.schedule()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            scope?.schedule()
        }
    }

    /// SwiftUI can put the transform on a shared group or on its individual
    /// children. Locate the workspace by its back and front edges in either
    /// representation, without scanning the window or touching adjacent views.
    @MainActor fileprivate final class Scope {
        weak var back: Marker?
        weak var front: Marker?
        var zoom: CGFloat = 1
        private var drawing: Drawing?
        private var attachment: [NSKeyValueObservation] = []
        private var scheduled = false

        func schedule() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in self?.updateScale() }
        }

        private func updateScale() {
            scheduled = false
            attachment.removeAll()
            guard let window = back?.window, front?.window === window else {
                drawing = nil
                return
            }
            let target = window.backingScaleFactor * zoom
            if zoom == 1 {
                drawing?.reset(to: target)
                drawing = nil
                return
            }
            defer {
                if drawing == nil { observeAttachment() }
            }
            guard let first = back?.layer, let last = front?.layer else {
                drawing = nil
                return
            }
            let backPath = Array(sequence(first: first, next: { $0.superlayer }))
            for end in sequence(first: last, next: { $0.superlayer }) {
                if let parent = end.superlayer, let start = backPath.first(where: { $0.superlayer === parent }) {
                    if drawing?.layer !== parent || drawing?.scale != target ||
                       drawing?.start !== start || drawing?.end !== end {
                        drawing = Drawing(parent, scale: target, start: start, end: end)
                    }
                    return
                }
            }
            drawing = nil
        }

        // When a panel opens at an existing zoom, AppKit can report its
        // window before inserting the marker layers. Observe only the missing
        // links and drop the temporary observations as soon as we can bind.
        private func observeAttachment() {
            for marker in [back, front] {
                var child: NSView? = marker
                while let view = child, let parent = view.superview {
                    if let layer = parent.layer, view.layer?.superlayer == nil {
                        attachment.append(layer.observe(\.sublayers) { [weak self] _, _ in
                            DispatchQueue.main.async { [weak self] in self?.schedule() }
                        })
                        break
                    }
                    child = parent
                }
            }
        }
    }

    private static func isSwiftUI(_ view: NSView) -> Bool {
        let bundle = Bundle(for: type(of: view))
        return bundle == Bundle(for: NSHostingView<EmptyView>.self) ||
            bundle == Bundle(for: ImageRenderer<EmptyView>.self)
    }

    /// Core Animation creates a backing context for draw(in:) or delegate
    /// drawing. An explicit display implementation can supply its own image.
    private static func drawsIntoBacking(_ layer: CALayer) -> Bool {
        let delegate = layer.delegate
        let display = #selector(CALayer.display)
        guard layer.method(for: display) == CALayer.instanceMethod(for: display),
              delegate?.responds(to: #selector(CALayerDelegate.display(_:))) != true else { return false }
        let draw = #selector(CALayer.draw(in:))
        let draws = layer.method(for: draw) != CALayer.instanceMethod(for: draw)
        // A SwiftUI window can use an NSView delegate for the same drawing
        // layer that a standalone hosting view delegates to a non-view object.
        // NSView's own draw delegate method alone is not evidence of text.
        if let view = delegate as? NSView { return draws && isSwiftUI(view) }
        return draws || delegate?.responds(to: #selector(CALayerDelegate.draw(_:in:))) == true
    }

    /// A changing label can revert to the window scale. Lazy lists can also
    /// insert new labels. Observe those changes locally, without frame polling.
    @MainActor private final class Drawing {
        weak var layer: CALayer?
        weak var start: CALayer?
        weak var end: CALayer?
        let scale: CGFloat
        private let bounded: Bool
        private var resolution: NSKeyValueObservation?
        private var sublayers: NSKeyValueObservation?
        private var children: [ObjectIdentifier: Drawing] = [:]
        private var pending = false

        init?(_ layer: CALayer, scale: CGFloat, start: CALayer? = nil, end: CALayer? = nil) {
            // SwiftUI can host lazy content behind an AppKit scroll/clip view.
            // Stop at represented controls, graph surfaces and file previews.
            if start == nil, let view = layer.delegate as? NSView {
                guard view is NSScrollView || view is NSClipView ||
                    (type(of: view) == NSView.self && view.enclosingScrollView?.documentView === view) ||
                    isSwiftUI(view) else { return nil }
            }
            self.layer = layer
            self.scale = scale
            self.start = start
            self.end = end
            bounded = start != nil
            if !bounded && drawsIntoBacking(layer) {
                resolution = layer.observe(\.contentsScale) { [weak self] layer, _ in
                    guard abs(layer.contentsScale - scale) > 0.0001 else { return }
                    DispatchQueue.main.async { [weak self] in self?.redraw(at: scale) }
                }
                redraw(at: scale)
            }
            sublayers = layer.observe(\.sublayers) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.scheduleChildren() }
            }
            refresh()
        }

        func reset(to scale: CGFloat) {
            sublayers = nil
            if resolution != nil {
                resolution = nil
                redraw(at: scale)
            }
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
            var siblings = (layer.sublayers ?? [])[...]
            if bounded {
                guard let lower = siblings.firstIndex(where: { $0 === start }),
                      let upper = siblings.firstIndex(where: { $0 === end }), lower < upper else {
                    children.removeAll()
                    return
                }
                siblings = siblings[(lower + 1)..<upper]
            }
            var next: [ObjectIdentifier: Drawing] = [:]
            for child in siblings {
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
