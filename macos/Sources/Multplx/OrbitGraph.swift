import SwiftUI

struct OrbitStarfield: View {
    var body: some View {
        Canvas(opaque: true) { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            let center = CGPoint(x: size.width / 2, y: size.height * 0.37)
            let colors = Gradient(stops: [.init(color: Color(white: 0.086), location: 0),
                                          .init(color: Color(white: 0.047), location: 0.45),
                                          .init(color: Color(white: 0.024), location: 1)])
            let radius = max(size.width * 0.52, size.height * 0.71)
            context.fill(Path(bounds), with: .radialGradient(colors, center: center, startRadius: 0, endRadius: radius))
            var noise = OrbitNoise(2)
            let stars = min(8000, Int(size.width * size.height / 1190))
            for _ in 0..<stars {
                let u = noise.next(), v = noise.next()
                let r = 0.28 + 0.65 * pow(noise.next(), 3)
                let brightness = 0.21 + pow(noise.next(), 4) * 0.58
                let alpha = brightness * (0.28 + 0.72 * exp(-8 * (pow(u - 0.5, 2) + pow(v - 0.39, 2))))
                let point = OrbitScene.Point(u * size.width, v * size.height)
                context.fill(Path(ellipseIn: point.square(r)), with: .color(.white.opacity(alpha)))
            }
        }
    }
}

struct OrbitGraph: View {
    let snapshot: PortfolioSnapshot
    let paused: Bool
    @Binding var findAgent: Bool
    var focus: GraphFocusRequest? = nil
    var resetSequence = 0
    let onOpen: (GraphNode) -> Void

    @State private var filters = OrbitFilters()
    @AppStorage("orbitReduceMotion") private var reduceMotion = false
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        let model = GraphModel(snapshot)
        let scene = filters.scene(model)
        OrbitCanvas(model: model, scene: scene, paused: paused || findAgent || !enabled,
                    reduced: reduceMotion || systemReducedMotion || voiceOver,
                    focus: focus, resetSequence: resetSequence, open: onOpen)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                if let id = filters.scope ?? filters.revealed, let node = model.byID[id] {
                    Button { filters.clearFocus() } label: {
                        Label(node.title, systemImage: "xmark.circle").lineLimit(1)
                    }
                    .help("Show full graph")
                    .accessibilityLabel("Show full graph")
                }
            }
            .popover(isPresented: $findAgent, attachmentAnchor: .point(.top), arrowEdge: .top) {
                OrbitFinder(model: model, filters: $filters, presented: $findAgent, open: onOpen)
            }
            .onChange(of: resetSequence) { filters.clearFocus() }
            .onChange(of: snapshot.revision) {
                filters.reconcile(model)
            }
            .onChange(of: focus, initial: true) {
                if let focus, scene.indices[focus.nodeID] == nil {
                    filters.reveal(focus.nodeID, in: model)
                }
            }
    }
}

private struct OrbitCanvas: NSViewRepresentable {
    let model: GraphModel
    let scene: OrbitScene
    let paused, reduced: Bool
    let focus: GraphFocusRequest?
    let resetSequence: Int
    let open: (GraphNode) -> Void

    func makeNSView(context: Context) -> OrbitSurface {
        let surface = OrbitSurface(frame: .zero)
        surface.clipsToBounds = true
        surface.wantsLayer = true
        return surface
    }

    func updateNSView(_ view: OrbitSurface, context: Context) {
        view.open = open
        view.update(model: model, scene: scene, paused: paused, reduced: reduced,
                    focus: focus, resetSequence: resetSequence)
    }

    static func dismantleNSView(_ view: OrbitSurface, coordinator: ()) {
        view.stop()
        view.open = nil
    }
}

struct OrbitFilters {
    var includeHistory = false
    var collapsed: Set<String> = []
    var scope: String?
    var revealed: String?

    mutating func clearFocus() {
        scope = nil
        revealed = nil
    }

    mutating func reconcile(_ model: GraphModel) {
        if let revealed, model.byID[revealed]?.isHistorical != true { self.revealed = nil }
        if let scope, model.byID[scope] == nil ||
            (!includeHistory && model.byID[scope]?.isHistorical == true && scope != revealed) {
            self.scope = nil
        }
    }

    /// Centering an earlier conversation should not restore unrelated history
    /// or reopen collapsed branches outside the requested path.
    mutating func reveal(_ id: String, in model: GraphModel) {
        clearFocus()
        guard let node = model.byID[id] else { return }
        if node.isHistorical && !includeHistory { revealed = id }
        var visited = Set<String>()
        var parent = node.parentID
        while let next = parent, visited.insert(next).inserted {
            collapsed.remove(next)
            parent = model.byID[next]?.parentID
        }
    }

    mutating func focusBranch(_ node: GraphNode, in model: GraphModel) {
        reveal(node.id, in: model)
        scope = node.isRoot ? nil : node.id
        collapsed.remove(node.id)
    }

    // The older card view can place an unresolved native task at the root.
    // Keep it reachable here without claiming the orchestrator is its parent.
    static func branch(_ node: GraphNode) -> GraphLayout.Branch {
        guard let task = node.task, task.nativeAgent != nil else { return node.branch }
        return .init(id: node.id, parentID: task.parentKey, isHistorical: node.isHistorical)
    }

    func scene(_ model: GraphModel) -> OrbitScene {
        // Host updates can reorder records without changing the hierarchy.
        let branches = model.nodes.map { node in
            let branch = Self.branch(node)
            guard branch.id == revealed else { return branch }
            return GraphLayout.Branch(id: branch.id, parentID: branch.parentID, isHistorical: false)
        }.sorted { $0.id < $1.id }
        let history: Set<String> = if let scope, scope == revealed { [scope] } else { [] }
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: branches,
                                 showHistory: includeHistory, revealedHistory: history, collapsed: collapsed)
        return OrbitScene(layout: layout, branches: branches, scope: scope)
    }

    static func matches(_ model: GraphModel, query: String) -> [GraphNode] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return model.nodes }
        return model.nodes.filter { node in
            let design = OrbitCatalog.name(index: model.orbitIndices[node.id] ?? -1)
            return [node.title, node.subtitle, node.role, node.statusLabel, node.task?.taskID ?? "", design]
                .contains { $0.localizedCaseInsensitiveContains(value) }
        }
    }
}

struct OrbitFinder: View {
    let model: GraphModel
    @Binding var filters: OrbitFilters
    @Binding var presented: Bool
    let open: (GraphNode) -> Void
    @State private var query = ""
    @State private var showPrevious = false
    @FocusState private var focused: Bool

    var body: some View {
        let matches = OrbitFilters.matches(model, query: query)
        let browsing = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let previous = browsing ? matches.filter(\.isHistorical) : []
        let parents = Set(model.nodes.compactMap { OrbitFilters.branch($0).parentID })
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Find agent").font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark") { presented = false }
                    .labelStyle(.iconOnly).buttonStyle(.plain).keyboardShortcut(.cancelAction)
            }
            TextField("Name, task, role or space object", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .accessibilityIdentifier("orbit-agent-search")
                .onSubmit { if let node = matches.first { choose(node) } }
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if matches.isEmpty { Text("No matches").foregroundStyle(.secondary).padding() }
                    ForEach(browsing ? matches.filter { !$0.isHistorical } : matches) { node in
                        row(node, hasReports: parents.contains(node.id))
                    }
                    if !previous.isEmpty {
                        Button {
                            showPrevious.toggle()
                        } label: {
                            Label("Previous agents · \(previous.count)", systemImage: showPrevious ? "chevron.down" : "chevron.right")
                                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("orbit-previous-agents")
                        .accessibilityValue(showPrevious ? "Expanded" : "Collapsed")
                        if showPrevious {
                            ForEach(previous) { node in
                                row(node, hasReports: parents.contains(node.id))
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                Toggle("Show history on graph", isOn: $filters.includeHistory)
                    .onChange(of: filters.includeHistory) { filters.clearFocus() }
                Spacer()
                Button("Show all") { filters = OrbitFilters(includeHistory: true) }
            }
        }
        .padding(18)
        .frame(width: 410, height: 420)
        .onAppear { focused = true }
    }

    private func choose(_ node: GraphNode) {
        presented = false
        open(node)
    }

    private func row(_ node: GraphNode, hasReports: Bool) -> some View {
        HStack(spacing: 8) {
            Button { choose(node) } label: {
                HStack(spacing: 10) {
                    OrbitAvatar(index: model.orbitIndices[node.id] ?? -1, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.title).fontWeight(.medium).lineLimit(1)
                        Text("\(node.subtitle) · \(node.statusLabel)").foregroundStyle(.secondary).font(.caption).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 40).contentShape(Rectangle())
            }
            .accessibilityIdentifier("orbit-open-\(node.id)")
            if hasReports {
                let hidden = filters.collapsed.contains(node.id)
                Button {
                    _ = GraphLayout.setCollapsed(!hidden, branch: node.id, in: &filters.collapsed)
                    filters.clearFocus()
                } label: {
                    Label(hidden ? "Expand branch" : "Collapse branch", systemImage: hidden ? "plus.circle" : "minus.circle")
                        .labelStyle(.iconOnly)
                }
                .accessibilityIdentifier("agent-branch-\(node.id)")
                .help(hidden ? "Expand branch" : "Collapse branch")
                Button("Focus branch", systemImage: "scope") {
                    filters.focusBranch(node, in: model)
                    presented = false
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("orbit-scope-\(node.id)")
                .help("Focus branch")
            }
        }
        .buttonStyle(.plain)
    }
}
