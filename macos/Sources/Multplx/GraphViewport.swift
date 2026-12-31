import AppKit
import SwiftUI

struct GraphFocusRequest: Equatable {
    let nodeID: String
    let sequence: Int
}

struct GraphViewport: View {
    @Binding var spatial: Bool
    let layout: GraphLayout
    let nodes: [String: GraphNode]
    let selectedID: String?
    let focus: GraphFocusRequest?
    let footnote: String?
    let revealedHistory: Set<String>
    let onSelect: (String?) -> Void
    let onSetBranchCollapsed: (_ id: String, _ collapsed: Bool) -> Bool
    let onRevealHistory: (String) -> Void
    var onNavigate: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var camera = GraphCamera()
    @StateObject private var orbit = GraphOrbitControls()
    @State private var unavailable = false
    @State private var hasMoved = false
    @State private var branchAnchor: String?
    @GestureState private var dragOffset: CGSize = .zero

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let fitted = GraphCamera.fit(layout.bounds, in: size)
            let minimumScale = min(0.13, fitted.scale)
            let visibleCamera = GraphCamera(
                scale: camera.scale,
                offset: CGPoint(x: camera.offset.x + dragOffset.width, y: camera.offset.y + dragOffset.height)
            )
            let visibleRect = visibleCamera.visibleRect(in: size).insetBy(dx: -24, dy: -24)
            ZStack(alignment: .bottomTrailing) {
                if spatial {
                    orbitView
                } else {
                    ZStack {
                        grid(camera: visibleCamera)
                            .contentShape(Rectangle())
                            .onTapGesture { onSelect(nil) }
                            .simultaneousGesture(DragGesture(minimumDistance: 4)
                                .updating($dragOffset) { value, state, _ in state = value.translation }
                                .onEnded { value in pan(value.translation) })
                        connections(camera: visibleCamera, visibleRect: visibleRect)
                        ForEach(layout.placements.filter { $0.frame.intersects(visibleRect) }) { placement in
                            if let node = nodes[placement.id] {
                                GraphNodeCard(
                                    node: node,
                                    placement: placement,
                                    selected: selectedID == node.id,
                                    compact: visibleCamera.scale < 0.40,
                                    showingHistory: revealedHistory.contains(node.id),
                                    onSelect: { onSelect(node.id) },
                                    onToggleBranch: {
                                        if onSetBranchCollapsed(node.id, placement.collapsedDescendants == 0) {
                                            branchAnchor = node.id
                                        }
                                    },
                                    onRevealHistory: { onRevealHistory(node.id) }
                                )
                                .scaleEffect(visibleCamera.scale)
                                .position(visibleCamera.viewportPoint(CGPoint(x: placement.frame.midX, y: placement.frame.midY)))
                            }
                        }
                    }
                    .background {
                        GraphScrollEvents(
                            enabled: isEnabled,
                            pan: pan,
                            zoom: { factor, location in zoom(factor, at: location, minimum: minimumScale) },
                            fit: { fit(fitted) }
                        )
                    }
                }
                if let footnote {
                    Text(footnote)
                        .font(.astra(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .padding(20)
                        .allowsHitTesting(false)
                }

                VStack(alignment: .trailing, spacing: 8) {
                    if !spatial && layout.placements.count > 1 && size.width > 280 && size.height > 235 {
                        GraphMinimap(layout: layout, camera: visibleCamera, viewportSize: size) { point in
                            hasMoved = true
                            camera = GraphCamera(centeredOn: point, scale: camera.scale, in: size)
                        }
                    }
                    if spatial { orbitActions }
                    zoomControls(at: CGPoint(x: size.width / 2, y: size.height / 2), minimum: minimumScale) {
                        fit(fitted)
                    }
                }
                .padding(18)
            }
            .clipped()
            .astraAlert("3D view unavailable", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Showing the flat hierarchy. 3D needs Metal and supports up to 512 visible agents. Collapse a branch to reduce the count.")
            }
            .onAppear {
                camera = fitted
                locate(focus, in: size)
            }
            .onChange(of: size) { previous, current in
                guard hasMoved else {
                    camera = fitted
                    return
                }
                camera.pan(by: CGSize(width: (current.width - previous.width) / 2, height: (current.height - previous.height) / 2))
            }
            .onChange(of: layout) { previous, current in
                let anchorID = branchAnchor ?? selectedID ?? GraphModel.rootID
                let preserveAnchor = hasMoved || branchAnchor != nil
                branchAnchor = nil
                if preserveAnchor, let before = previous[anchorID]?.frame, let after = current[anchorID]?.frame {
                    camera.pan(by: CGSize(width: (before.midX - after.midX) * camera.scale, height: (before.midY - after.midY) * camera.scale))
                } else if !hasMoved {
                    camera = fitted
                }
            }
            .onChange(of: focus) { _, request in locate(request, in: size) }
        }
    }

    private var orbitView: some View {
        GraphOrbitView(
            controls: orbit, layout: layout, nodes: nodes, selectedID: selectedID, focus: focus,
            onSelect: onSelect,
            unavailable: { spatial = false; unavailable = true }, onNavigate: onNavigate
        )
        .accessibilityRepresentation {
            ForEach(layout.placements) { placement in
                if let node = nodes[placement.id] {
                    Button("\(node.title), \(node.subtitle), \(node.statusLabel)") { onSelect(node.id) }
                        .accessibilityAddTraits(node.id == selectedID ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder private var orbitActions: some View {
        if let id = selectedID, let p = layout[id] {
            HStack {
                if p.visibleChildren > 0 || p.collapsedDescendants > 0 {
                    let collapsed = p.collapsedDescendants > 0
                    Button(collapsed ? "Expand branch" : "Collapse branch") {
                        _ = onSetBranchCollapsed(id, !collapsed)
                    }
                    .accessibilityIdentifier("agent-branch-\(id)")
                }
                if p.collapsedDescendants == 0 && (p.hiddenHistory > 0 || revealedHistory.contains(id)) {
                    Button(revealedHistory.contains(id) ? "Hide history" : "+\(p.hiddenHistory) history") {
                        onRevealHistory(id)
                    }
                }
            }
            .buttonStyle(AstraButtonStyle())
        }
    }

    private func grid(camera: GraphCamera) -> some View {
        let spacing: CGFloat = 23
        let startX = camera.offset.x.truncatingRemainder(dividingBy: spacing)
        let startY = camera.offset.y.truncatingRemainder(dividingBy: spacing)
        return Canvas { context, size in
            var dots = Path()
            for x in stride(from: startX, to: size.width, by: spacing) {
                for y in stride(from: startY, to: size.height, by: spacing) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 2, height: 2))
                }
            }
            let tone = colorScheme == .dark ? 0.105 : 0.10
            context.fill(dots, with: .color(Color.primary.opacity(tone)))
        }
        .background(Color(white: colorScheme == .dark ? 0.098 : 0.975))
        .accessibilityHidden(true)
    }

    private func connections(camera: GraphCamera, visibleRect: CGRect) -> some View {
        Canvas { context, _ in
            var ordinary = Path()
            var selected = Path()
            for placement in layout.placements {
                guard let parentID = placement.parentID, let parent = layout[parentID] else { continue }
                let start = CGPoint(x: parent.frame.midX, y: parent.frame.maxY)
                let end = CGPoint(x: placement.frame.midX, y: placement.frame.minY)
                guard visibleRect.intersects(parent.frame.union(placement.frame)) else { continue }
                let points = (camera.viewportPoint(start), camera.viewportPoint(end))
                if placement.id == selectedID {
                    Self.connect(&selected, points.0, points.1, radius: 13 * camera.scale)
                } else {
                    Self.connect(&ordinary, points.0, points.1, radius: 13 * camera.scale)
                }
            }
            let light = colorScheme == .light
            context.stroke(ordinary, with: .color(.primary.opacity(light ? 0.23 : 0.32)), style: StrokeStyle(lineWidth: 1, lineCap: .round))
            context.stroke(selected, with: .color(.primary.opacity(0.7)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func connect(_ path: inout Path, _ start: CGPoint, _ end: CGPoint, radius: CGFloat) {
        let midpoint = (start.y + end.y) / 2
        let radius = min(radius, abs(start.x - end.x) / 2, (end.y - start.y) / 4)
        let direction: CGFloat = start.x < end.x ? 1 : -1
        path.move(to: start)
        path.addLine(to: CGPoint(x: start.x, y: midpoint - radius))
        path.addQuadCurve(to: CGPoint(x: start.x + direction * radius, y: midpoint), control: CGPoint(x: start.x, y: midpoint))
        path.addLine(to: CGPoint(x: end.x - direction * radius, y: midpoint))
        path.addQuadCurve(to: CGPoint(x: end.x, y: midpoint + radius), control: CGPoint(x: end.x, y: midpoint))
        path.addLine(to: end)
    }

    private func zoomControls(at center: CGPoint, minimum: CGFloat, onFit: @escaping () -> Void) -> some View {
        HStack(spacing: 2) {
            if spatial {
                Button { orbit.surface?.reset() } label: { controlLabel("rotate-cw") }
                    .help("Reset orbit. Drag to orbit, Shift-drag to pan, Option-drag to roll, scroll to zoom.")
                    .accessibilityLabel("Reset orbit")
            }
            Button { if spatial { orbit.surface?.zoom(0.8) } else { zoom(1 / 1.25, at: center, minimum: minimum, animated: true) } } label: {
                controlLabel("minus")
            }
            .disabled(!spatial && camera.scale <= minimum)
            .keyboardShortcut("-", modifiers: [.command, .option])
            .help("Zoom out (⌥⌘−)")
            .accessibilityLabel("Zoom out")

            Text((spatial ? Double(orbit.percent) / 100 : Double(camera.scale)).formatted(.percent.precision(.fractionLength(0))))
                .font(.astra(size: 11, weight: .medium)).monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 38)
                .accessibilityIdentifier("graph-zoom-level")

            Button { if spatial { orbit.surface?.zoom(1.25) } else { zoom(1.25, at: center, minimum: minimum, animated: true) } } label: {
                controlLabel("plus")
            }
            .disabled(spatial ? orbit.percent >= 300 : camera.scale >= GraphCamera.maximumScale)
            .keyboardShortcut("=", modifiers: [.command, .option])
            .help("Zoom in (⌥⌘=)")
            .accessibilityLabel("Zoom in")

            Divider().frame(height: 14).padding(.horizontal, 3)

            Button { spatial.toggle() } label: {
                AstraLabel(spatial ? "Flat" : "3D orbit", icon: spatial ? "panel-top" : "rotate-3d")
                    .font(.astra(size: 13, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("graph-orbit-toggle")
            .help(spatial ? "Return to flat hierarchy" : "Orbit the hierarchy in 3D")

            Button { if spatial { orbit.surface?.fit() } else { onFit() } } label: { controlLabel("maximize") }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .help("Fit hierarchy (⌥⌘0)")
                .accessibilityLabel("Fit hierarchy")
        }
        .astraButtonStyle(.borderless)
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false) }
    }

    private func controlLabel(_ symbol: String) -> some View {
        AstraIcon(symbol, size: 16)
            .frame(width: 29, height: 28)
            .contentShape(Rectangle())
    }

    private func pan(_ delta: CGSize) {
        hasMoved = true
        camera.pan(by: delta)
    }

    private func zoom(_ factor: CGFloat, at location: CGPoint, minimum: CGFloat, animated: Bool = false) {
        hasMoved = true
        if animated {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { camera.zoom(by: factor, around: location, minimumScale: minimum) }
        } else {
            camera.zoom(by: factor, around: location, minimumScale: minimum)
        }
    }

    private func fit(_ fitted: GraphCamera) {
        hasMoved = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { camera = fitted }
    }

    private func locate(_ request: GraphFocusRequest?, in size: CGSize) {
        guard let request, let placement = layout[request.nodeID] else { return }
        let point = CGPoint(x: placement.frame.midX, y: placement.frame.midY)
        hasMoved = true
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            camera = GraphCamera(centeredOn: point, scale: max(0.85, camera.scale), in: size)
        }
    }
}

private struct GraphMinimap: View {
    let layout: GraphLayout
    let camera: GraphCamera
    let viewportSize: CGSize
    let onNavigate: (CGPoint) -> Void

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let projection = GraphCamera(
                centeredOn: CGPoint(x: layout.bounds.midX, y: layout.bounds.midY),
                scale: min((size.width - 16) / layout.bounds.width, (size.height - 16) / layout.bounds.height),
                in: size
            )
            Canvas { context, _ in
                func project(_ frame: CGRect) -> CGRect {
                    CGRect(
                        origin: projection.viewportPoint(frame.origin),
                        size: CGSize(width: frame.width * projection.scale, height: frame.height * projection.scale)
                    )
                }

                for placement in layout.placements {
                    let card = project(placement.frame)
                    context.fill(Path(roundedRect: card, cornerRadius: 1.5), with: .color(.primary.opacity(0.23)))
                }
                let viewport = project(camera.visibleRect(in: viewportSize)).intersection(CGRect(origin: .zero, size: size).insetBy(dx: 3, dy: 3))
                if !viewport.isNull {
                    let path = Path(roundedRect: viewport, cornerRadius: 3)
                    context.fill(path, with: .color(.primary.opacity(0.05)))
                    context.stroke(path, with: .color(.primary.opacity(0.45)), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { onNavigate(projection.graphPoint($0.location)) })
        }
        .frame(width: 140, height: 82)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false) }
        .help("Click or drag to navigate the hierarchy")
        .accessibilityHidden(true)
    }
}

private struct GraphScrollEvents: NSViewRepresentable {
    var enabled: Bool
    var pan: (CGSize) -> Void
    var zoom: (CGFloat, CGPoint) -> Void
    var fit: () -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.actions = self
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.stopMonitoring()
    }

    final class Surface: NSView {
        var actions: GraphScrollEvents?
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            if window != nil {
                var events: NSEvent.EventTypeMask = [.scrollWheel, .magnify, .smartMagnify]
                if CommandLine.arguments.contains("--demo") { events.insert(.leftMouseDown) }
                monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                    guard let self else { return event }
                    return self.handle(event)
                }
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let actions, actions.enabled, let window, event.window === window,
                  !isHiddenOrHasHiddenAncestor else { return event }
            let location = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(location) else { return event }
            switch event.type {
            case .leftMouseDown:
                if let content = window.contentView, let container = content.superview {
                    let point = container.convert(event.locationInWindow, from: nil)
                    let hit = content.hitTest(point).map { String(describing: type(of: $0)) } ?? "none"
                    sampleGraphLog.notice("Graph pointer hit AppKit view \(hit, privacy: .public)")
                }
                return event
            case .magnify:
                actions.zoom(1 + event.magnification, location)
            case .smartMagnify:
                actions.fit()
            case .scrollWheel:
                if event.modifierFlags.contains(.command) || !event.hasPreciseScrollingDeltas {
                    let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 175 : 18
                    actions.zoom(exp(event.scrollingDeltaY / sensitivity), location)
                } else {
                    let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 14
                    actions.pan(CGSize(width: event.scrollingDeltaX * step, height: event.scrollingDeltaY * step))
                }
            default:
                return event
            }
            return nil
        }
    }
}
