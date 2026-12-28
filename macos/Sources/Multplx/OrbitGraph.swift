import SwiftUI

struct OrbitStarfield: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        Canvas(opaque: true) { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            let center = CGPoint(x: size.width / 2, y: size.height * 0.37)
            let colors = Gradient(stops: [.init(color: Color(white: dark ? 0.086 : 0.934), location: 0),
                                          .init(color: Color(white: dark ? 0.047 : 0.965), location: 0.45),
                                          .init(color: Color(white: dark ? 0.024 : 0.99), location: 1)])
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
                context.fill(Path(ellipseIn: point.square(r)), with: .color((dark ? Color.white : .black).opacity(alpha)))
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
    var hasLiveProjection = true
    let onOpen: (GraphNode) -> Void

    @Binding private var filters: OrbitFilters

    init(snapshot: PortfolioSnapshot, paused: Bool, findAgent: Binding<Bool>,
         filters: Binding<OrbitFilters> = .constant(OrbitFilters()),
         focus: GraphFocusRequest? = nil, resetSequence: Int = 0, hasLiveProjection: Bool = true,
         onOpen: @escaping (GraphNode) -> Void) {
        self.snapshot = snapshot
        self.paused = paused
        _findAgent = findAgent
        _filters = filters
        self.focus = focus
        self.resetSequence = resetSequence
        self.hasLiveProjection = hasLiveProjection
        self.onOpen = onOpen
    }

    @State private var sceneCache = OrbitSceneCache()
    @Environment(NativeHostStore.self) private var host: NativeHostStore?
    @AppStorage(MacPreference.orbitReduceMotion.rawValue) private var reduceMotion = false
    @Environment(\.accessibilityReduceMotion) private var systemReducedMotion
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        let model = GraphModel(snapshot, visibility: host?.graphVisibility.pending ?? [:])
        let scene = sceneCache.scene(model, filters: filters)
        let live = hasLiveProjection && host?.hasLiveSnapshot == true
        let working = live && snapshot.primary?.nativeAgent?.hasActiveTurn == true
        OrbitCanvas(model: model, scene: scene, live: live, working: working, paused: paused || findAgent || !enabled,
                    reduced: reduceMotion || systemReducedMotion || voiceOver,
                    focus: focus, resetSequence: resetSequence, open: onOpen)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                if let id = filters.scope ?? filters.revealed, let node = model.byID[id], !node.graphHidden {
                    Button { filters.clearFocus() } label: {
                        AstraLabel("Show full graph", icon: "circle-x").lineLimit(1)
                    }
                    .buttonStyle(AstraButtonStyle())
                    .help("Clear focus on " + node.title)
                    .accessibilityLabel("Show full graph")
                }
            }
            .onChange(of: resetSequence) { filters.clearFocus() }
            .onChange(of: snapshot.revision) {
                var next = filters
                next.reconcile(model)
                if next != filters { filters = next }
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
    let live, working, paused, reduced: Bool
    let focus: GraphFocusRequest?
    let resetSequence: Int
    let open: (GraphNode) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func makeNSView(context: Context) -> OrbitSurface {
        let surface = OrbitSurface(frame: .zero)
        surface.clipsToBounds = true
        surface.wantsLayer = true
        surface.layerContentsPlacement = .center
        surface.layerContentsRedrawPolicy = .onSetNeedsDisplay
        return surface
    }

    func updateNSView(_ view: OrbitSurface, context: Context) {
        view.open = open
        view.update(model: model, scene: scene, paused: paused, reduced: reduced,
                    focus: focus, resetSequence: resetSequence, working: working, dark: scheme == .dark,
                    increasedContrast: contrast == .increased, live: live)
    }

    static func dismantleNSView(_ view: OrbitSurface, coordinator: ()) {
        view.stop()
        view.open = nil
    }
}

/// Messages and provider changes can update the selected conversation
/// without changing any orbit. Keep only the latest geometry, never agents.
final class OrbitSceneCache {
    private var previous: (branches: [GraphLayout.Branch], filters: OrbitFilters, scene: OrbitScene)?

    func scene(_ model: GraphModel, filters: OrbitFilters) -> OrbitScene {
        let branches = filters.branches(model)
        if let previous, previous.filters == filters, previous.branches == branches { return previous.scene }
        let scene = filters.scene(branches: branches)
        previous = (branches, filters, scene)
        return scene
    }
}

struct OrbitFilters: Equatable {
    var includeHistory = false
    var collapsed: Set<String> = []
    var scope: String?
    var revealed: String?

    mutating func clearFocus() {
        scope = nil
        revealed = nil
    }

    mutating func reconcile(_ model: GraphModel) {
        if let revealed, model.byID[revealed]?.isHistorical != true || model.byID[revealed]?.graphHidden == true {
            self.revealed = nil
        }
        if let scope, model.byID[scope]?.graphHidden != false ||
            (!includeHistory && model.byID[scope]?.isHistorical == true && scope != revealed) {
            self.scope = nil
        }
    }

    /// Centering an earlier conversation should not restore unrelated history
    /// or reopen collapsed branches outside the requested path.
    mutating func reveal(_ id: String, in model: GraphModel) {
        clearFocus()
        guard let node = model.byID[id], !node.graphHidden else { return }
        if node.isHistorical && !includeHistory { revealed = id }
        var visited = Set<String>()
        var parent = node.parentID
        while let next = parent, visited.insert(next).inserted {
            collapsed.remove(next)
            parent = model.byID[next]?.parentID
        }
    }

    mutating func focusBranch(_ node: GraphNode, in model: GraphModel) {
        guard !node.graphHidden else { return }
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
        scene(branches: branches(model))
    }

    fileprivate func branches(_ model: GraphModel) -> [GraphLayout.Branch] {
        model.displayedNodes.map { node in
            let branch = Self.branch(node)
            guard branch.id == revealed else { return branch }
            return GraphLayout.Branch(id: branch.id, parentID: branch.parentID, isHistorical: false)
        }
    }

    fileprivate func scene(branches input: [GraphLayout.Branch]) -> OrbitScene {
        // Host updates can reorder records without changing the hierarchy.
        let branches = input.sorted { $0.id < $1.id }
        let history: Set<String> = if let scope, scope == revealed { [scope] } else { [] }
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: branches,
                                 showHistory: includeHistory, revealedHistory: history, collapsed: collapsed)
        return OrbitScene(layout: layout, branches: branches, scope: scope)
    }

    static func matches(_ model: GraphModel, query: String) -> [GraphNode] {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return model.nodes }
        return model.nodes.filter { node in
            if node.graphHidden && "Hidden from graph".localizedCaseInsensitiveContains(value) { return true }
            let design = OrbitCatalog.name(index: model.orbitIndices[node.id] ?? -1)
            let fields: [String?] = [node.title, node.hostAgent?.name, node.task?.title, node.subtitle,
                                     node.role, node.statusLabel, node.task?.taskID, design, node.task?.boardStatus.label]
            return fields.contains { $0?.localizedStandardContains(value) == true }
        }
    }
}

struct OrbitFinder: View {
    let model: GraphModel
    @Binding var presented: Bool
    let open: (GraphNode) -> Void
    @Environment(Workspace.self) private var workspace: Workspace?
    @State private var search = WorkspaceSearch()
    @State private var everything = false
    @State private var query = ""

    private struct Lookup: Equatable {
        let phrase: String
        let target: NativeTarget?
    }

    private var phrase: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var lookup: Lookup? {
        guard everything else { return nil }
        return Lookup(phrase: phrase, target: workspace?.host.snapshot?.main?.target)
    }

    @State private var showPrevious = false
    @FocusState private var focused: Bool
    @State private var selectedID: String?
    @State private var hoveredID: String?

    var body: some View {
        let matches = everything ? [] : OrbitFilters.matches(model, query: query)
        let browsing = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let current = browsing ? matches.filter { !$0.isHistorical && !$0.graphHidden } : matches
        let hidden = browsing ? matches.filter(\.graphHidden) : []
        let previous = browsing ? matches.filter { $0.isHistorical && !$0.graphHidden } : []
        let visible = current + hidden + (showPrevious ? previous : [])
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Search").font(.astra(.title3, weight: .medium)).accessibilityAddTraits(.isHeader)
                Spacer()
                HStack(spacing: 1) {
                    AstraSegment(title: "Agents", selected: !everything) { switchScope(false) }
                        .accessibilityIdentifier("orbit-search-agents")
                        .keyboardShortcut("1", modifiers: [.command, .option])
                        .help("Search agents (⌥⌘1)")
                    AstraSegment(title: "Everything", selected: everything) { switchScope(true) }
                        .accessibilityIdentifier("orbit-search-everything")
                        .keyboardShortcut("2", modifiers: [.command, .option])
                        .help("Search all sessions (⌥⌘2)")
                }
                .padding(3).astraCard(radius: 11)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Search scope")
                .disabled(search.opening)
                WorkspaceToolbarButton(symbol: "x", label: "Close search") { presented = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("orbit-agent-search-close")
            }
            .padding(.leading, 22).padding(.trailing, 14).frame(minHeight: 56)
            Divider()
            searchField(visible)
            ScrollViewReader { proxy in
                AstraScrollView {
                    if everything {
                        WorkspaceSearchResults(search: search, selectedID: selectedID, choose: choose,
                            retry: {
                                selectedID = nil
                                Task { await search.find(phrase, host: workspace?.host, debounce: false) }
                            }, loadMore: { more() })
                    } else {
                        WorkspaceFinderRows(count: visible.count) {
                            if matches.isEmpty {
                                Text("No matching agents").foregroundStyle(AstraStyle.muted)
                                    .frame(maxWidth: .infinity).padding(.top, 30)
                            }
                            ForEach(current) { node in row(node) }
                            if !hidden.isEmpty {
                                AstraLabel("Hidden from graph · \(hidden.count)", icon: "eye-off")
                                    .font(.astra(.subheadline, weight: .medium)).foregroundStyle(AstraStyle.muted)
                                    .accessibilityAddTraits(.isHeader).padding(8)
                                ForEach(hidden) { node in row(node) }
                            }
                            if !previous.isEmpty {
                                Button {
                                    selectedID = nil
                                    showPrevious.toggle()
                                } label: {
                                    AstraLabel("Previous agents · \(previous.count)", icon: showPrevious ? "chevron-down" : "chevron-right")
                                        .font(.astra(.subheadline, weight: .medium)).foregroundStyle(AstraStyle.muted)
                                        .padding(.horizontal, 8)
                                        .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("orbit-previous-agents")
                                .accessibilityValue(showPrevious ? "Expanded" : "Collapsed")
                                if showPrevious {
                                    ForEach(previous) { node in row(node) }
                                }
                            }
                        }.padding(.horizontal, 12).padding(.bottom, 10)
                    }
                }
                .onChange(of: selectedID) {
                    if let selectedID { proxy.scrollTo(selectedID) }
                }
                .onChange(of: search.rows.first?.id) { _, id in
                    if everything, let id { proxy.scrollTo(id, anchor: .top) }
                }
                .onChange(of: query) {
                    selectedID = nil
                    if let first = visible.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
        }
        .frame(maxHeight: everything ? 486 : panelHeight)
        .task(id: lookup) {
            guard !search.opening else { return }
            await search.find(everything ? phrase : "", host: workspace?.host)
        }
    }

    private func switchScope(_ all: Bool) {
        selectedID = nil
        everything = all
        focused = true
    }

    private func choose(_ hit: WorkspaceSearchHit) {
        guard let workspace, everything, search.query == phrase else { return }
        let presentation = workspace.finderID
        Task {
            guard workspace.finderID == presentation else { return }
            await search.open(hit, in: workspace)
        }
    }

    private func more(movingFrom id: String? = nil) {
        guard let workspace, everything, search.query == phrase else { return }
        Task {
            await search.next(workspace.host)
            if let id, selectedID == id, everything, let index = search.rows.firstIndex(where: { $0.id == id }),
               index + 1 < search.rows.count {
                selectedID = search.rows[index + 1].id
            }
        }
    }

    // Size from the complete directory so typing doesn't move the search
    // field. Short directories don't need an empty panel below their rows.
    private var panelHeight: CGFloat {
        let hidden = model.nodes.contains { $0.graphHidden }
        let previous = model.nodes.lazy.filter { $0.isHistorical && !$0.graphHidden }.count
        let rows = model.nodes.count - (showPrevious ? 0 : previous)
        let groups: CGFloat = (hidden ? 40 : 0) + (previous > 0 ? 36 : 0)
        return min(408, 131 + CGFloat(rows) * 44 + groups)
    }

    private func searchField(_ visible: [GraphNode]) -> some View {
        HStack(spacing: 8) {
            AstraIcon("search").foregroundStyle(AstraStyle.muted)
            TextField(everything ? "Search all sessions" : "Search by agent or task", text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityIdentifier("orbit-agent-search")
                // AppKit can resign the field when a segment is activated.
                // Reacquire only on an explicit scope change, never on typing.
                .background {
                    if !search.opening { WorkspaceSearchFocus().id(everything).allowsHitTesting(false) }
                }
                .onSubmit {
                    if everything {
                        if let hit = Self.result(in: search.rows, selected: selectedID) { choose(hit) }
                    } else if let node = Self.result(in: visible, selected: selectedID) { choose(node) }
                }
                .onKeyPress(.downArrow) { step(1, in: visible); return .handled }
                .onKeyPress(.upArrow) { step(-1, in: visible); return .handled }
            if !query.isEmpty {
                AstraIconButton("Clear search", icon: "x") { query = ""; focused = true }
            }
        }
        .disabled(search.opening)
        .padding(.horizontal, 10).frame(minHeight: 36)
        .background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? AstraStyle.muted : AstraStyle.line)
                .allowsHitTesting(false)
        }
        .padding(14)
    }

    // A refresh may retire the selected result while Return is in flight.
    // Only an unselected search may fall back to the first match.
    static func result<Row: Identifiable>(in visible: [Row], selected: String?) -> Row? where Row.ID == String {
        guard let selected else { return visible.first }
        return visible.first { $0.id == selected }
    }

    private func step(_ delta: Int, in visible: [GraphNode]) {
        let ids = everything ? search.rows.map(\.id) : visible.map(\.id)
        guard !ids.isEmpty else { return }
        if everything, delta > 0, let selectedID, selectedID == ids.last, search.more != nil {
            more(movingFrom: selectedID)
            return
        }
        let index = selectedID.flatMap(ids.firstIndex(of:)) ?? (delta > 0 ? -1 : ids.count)
        selectedID = ids[min(max(0, index + delta), ids.count - 1)]
    }

    private func choose(_ node: GraphNode) {
        presented = false
        open(node)
    }

    private func row(_ node: GraphNode) -> some View {
        let status = node.task?.boardStatus.label ?? node.statusLabel
        return Button { choose(node) } label: {
            HStack(spacing: 10) {
                OrbitAvatar(index: model.orbitIndex(for: node.id), size: 26)
                    .frame(width: 30, height: 30)
                    .background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 8))
                Text(verbatim: node.title).lineLimit(1).truncationMode(.middle).help(node.title)
                Spacer(minLength: 4)
                Text(verbatim: status)
                    .font(.astra(.caption)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                    .layoutPriority(1).help(node.statusLabel)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity).frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("orbit-open-\(node.id)")
        .accessibilityLabel(Text(verbatim: node.title))
        .accessibilityValue(Text(verbatim: status))
        .accessibilityHint(node.graphHidden ? "Hidden from graph" : "")
        .accessibilityAddTraits(selectedID == node.id ? .isSelected : [])
        .background {
            RoundedRectangle(cornerRadius: 8).fill(selectedID == node.id ? AstraStyle.selection :
                (hoveredID == node.id ? AstraStyle.hover : Color.clear))
        }
        .onHover { inside in
            if inside { hoveredID = node.id }
            else if hoveredID == node.id { hoveredID = nil }
        }
        .id(node.id)
    }
}
