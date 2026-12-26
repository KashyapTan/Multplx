import ScrollChrome
import SwiftUI

struct TaskFilter: Equatable, Sendable {
    var project: String?
    var search = ""
    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    func matches(_ task: PortfolioTask) -> Bool {
        matches(task, term: query)
    }

    func matches(_ task: PortfolioTask, term: String) -> Bool {
        guard project == nil || task.project.id == project else { return false }
        guard !term.isEmpty else { return true }
        if task.nativeAgent?.graphHidden == true, "Hidden from graph".localizedCaseInsensitiveContains(term) {
            return true
        }
        let fields = [task.title, task.taskID, task.project.name, task.role, task.statusLabel, task.boardStatus.label,
                      task.summary ?? "", task.latestChange ?? "", task.requestedModel ?? "",
                      task.actualModel ?? "", task.provider ?? "", task.nativeTarget?.conversationID ?? ""]
        return (fields + task.project.groupNames).contains { $0.localizedCaseInsensitiveContains(term) }
            || task.artifacts.contains { $0.matches(term) }
            || task.unavailableEvidence.contains { $0.matches(term) }
    }
}

enum PortfolioWork {
    static func run<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        let worker = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}

struct TaskQuery: Equatable, Sendable {
    let revision: UUID
    let filter: TaskFilter
}

struct TaskBoardToolbar: View {
    let snapshot: PortfolioSnapshot
    let store: PortfolioStore
    let readOnly: Bool
    @Binding var filter: TaskFilter
    @State private var picking = false
    @State private var browsing = false
    @State private var artifact: PortfolioArtifact?

    private var projectName: String {
        guard let id = filter.project else { return "All projects" }
        return snapshot.projects.first { $0.id == id }?.label(in: snapshot.projects) ?? WorkspaceLocation.label(id)
    }

    var body: some View {
        HStack(spacing: 7) {
            Button { picking = true } label: {
                HStack(spacing: 7) {
                    AstraIcon("folder", size: 15)
                    Text(verbatim: projectName).lineLimit(1).truncationMode(.middle)
                    AstraIcon("chevrons-up-down", size: 12)
                }
                .frame(maxWidth: 180).padding(.horizontal, 9).frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).astraSelection(filter.project != nil)
            .help("Filter tasks by project · \(projectName)")
            .accessibilityIdentifier("task-project-picker")
            .astraPopover(isPresented: $picking) {
                ProjectChooser(projects: snapshot.projects, selection: $filter.project,
                               readOnly: readOnly || !store.hasLiveProjection) { await store.refresh() }
            }
            TaskSearchField(prompt: "Search tasks and artifacts", text: $filter.search, id: "task-search")
                .frame(minWidth: 140, maxWidth: 240).layoutPriority(1)
            WorkspaceToolbarButton(symbol: "files", label: "Browse artifacts") { browsing = true }
                .foregroundStyle(AstraStyle.muted)
                .astraPopover(isPresented: $browsing) {
                    ArtifactList(snapshot: snapshot, projectID: filter.project, project: projectName) { file in
                        browsing = false
                        artifact = file
                    }
                }
        }
        .font(.astra(.body))
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: store) }
    }
}

struct TaskBrowser: View {
    let snapshot: PortfolioSnapshot
    let store: PortfolioStore
    @Binding var selected: String?
    @Binding var filter: TaskFilter
    let showAgent: (PortfolioTask) -> Void

    @ScaledMetric(relativeTo: .body) private var headingSize: CGFloat = 14
    @State private var loaded: (query: TaskQuery, board: TaskBoard)?
    @State private var limit = TaskBoard.pageSize

    var body: some View {
        let query = TaskQuery(revision: snapshot.revision, filter: filter)
        VStack(spacing: 0) {
            if store.showsStaleWarning {
                HStack {
                    AstraIcon("triangle-alert")
                    Text(store.error ?? "Tasks are read-only while disconnected.").lineLimit(2)
                    Spacer()
                    Button("Refresh") { Task { await store.refresh() } }.buttonStyle(AstraButtonStyle())
                }.foregroundStyle(AstraStyle.muted).padding(.horizontal, 22).padding(.top, 10)
            }
            if let loaded, loaded.query.filter == filter {
                if loaded.board.lanes.isEmpty {
                    empty
                } else {
                    board(loaded.board)
                }
            } else {
                WorkspaceLoading("Loading tasks…")
            }
        }
        .font(.astra(.body))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AstraStyle.base).foregroundStyle(AstraStyle.text)
        .accessibilityElement(children: .contain)
        .onChange(of: filter) { limit = TaskBoard.pageSize }
        .task(id: query) {
            // Keep the old board during cursor churn. Never borrow rows from
            // another search, project or workspace session.
            let board = await PortfolioWork.run { [snapshot] in
                TaskBoard(snapshot: snapshot, filter: query.filter)
            }
            guard !Task.isCancelled else { return }
            loaded = (query, board)
        }
    }

    private var empty: some View {
        let filtered = filter.project != nil || !filter.query.isEmpty
        return ContentUnavailableView {
            AstraIcon(filtered ? "search" : "list-checks", size: 34)
            Text(filtered ? "No matching tasks" : "No active tasks").font(.astra(.headline))
        } description: {
            if filtered {
                Text("Try another project or search for an artifact.").font(.astra(.body))
            } else {
                Text("Tasks will appear here as work begins.").font(.astra(.body))
            }
        } actions: {
            if filtered {
                Button("Reset search") { filter = TaskFilter() }.buttonStyle(AstraButtonStyle())
            }
        }
    }

    private func board(_ model: TaskBoard) -> some View {
        let laneID = model.lane(for: selected)?.id
        return GeometryReader { viewport in
            let available = viewport.size.width - 44 - CGFloat(model.lanes.count - 1) * 16
            let width = max(212, min(330, floor(available / CGFloat(model.lanes.count))))
            let lanes = HStack(alignment: .top, spacing: 16) {
                ForEach(model.lanes) { lane in
                    column(lane, selection: laneID == lane.id ? selected : nil)
                        .frame(width: width)
                        .background {
                            if let selected, lane.id == laneID, width * CGFloat(model.lanes.count) > available {
                                TaskLaneReveal(width: width)
                                    .frame(width: 0, height: 0)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                                    .id(selected)
                            }
                        }
                }
            }
            .padding(.horizontal, 22).padding(.top, 20)
            if width * CGFloat(model.lanes.count) <= available {
                // A redundant horizontal scroll area can swallow accessibility
                // hits on the per-lane vertical documents.
                lanes.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                AstraScrollView(.horizontal) { lanes }
            }
        }
    }

    // A lazy stack can omit a visible card's actions from the accessibility
    // tree. Mount ordinary lanes in full while keeping large histories lazy.
    @ViewBuilder private func rows<Content: View>(count: Int, @ViewBuilder content: () -> Content) -> some View {
        if count > 100 {
            LazyVStack(spacing: 8, content: content)
        } else {
            VStack(spacing: 8, content: content)
        }
    }

    private func column(_ lane: TaskBoard.Lane, selection: String?) -> some View {
        let tasks = lane.visible(limit: limit, selected: selection)
        return VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 7) {
                Image(systemName: lane.id.symbol).foregroundStyle(AstraStyle.muted).accessibilityHidden(true)
                Text(lane.id.label).font(.astra(size: headingSize, weight: .semibold))
                Text(lane.tasks.count.formatted()).font(.astra(.callout).monospacedDigit()).foregroundStyle(AstraStyle.muted)
            }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("task-lane-\(lane.id.rawValue)")
            ScrollViewReader { vertical in
                AstraScrollView {
                    rows(count: tasks.count) {
                        ForEach(tasks) { task in
                            TaskBoardCard(task: task, selected: selection == task.id,
                                          toggle: { selected = selected == task.id ? nil : task.id },
                                          chat: { showAgent(task) })
                        }
                        if tasks.count < lane.tasks.count {
                            Button("Load more") {
                                limit = tasks.count + TaskBoard.pageSize
                            }
                            .buttonStyle(.plain).foregroundStyle(AstraStyle.muted)
                            .padding(.vertical, 10).accessibilityIdentifier("task-load-more")
                            .accessibilityHint("Show more completed tasks")
                        }
                    }
                    .padding(.bottom, 22)
                }
                .task(id: selection) {
                    guard let selection else { return }
                    await Task.yield()
                    if !Task.isCancelled { vertical.scrollTo(selection) }
                }
            }
        }
    }
}

// The horizontal scroll document may not be laid out when SwiftUI first
// publishes the selection. Reveal its actual column once on attachment,
// never on routine board updates or while the user scrolls through lanes.
private struct TaskLaneReveal: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        marker.setAccessibilityElement(false)
        marker.width = width
        return marker
    }

    func updateNSView(_ marker: Marker, context: Context) { marker.width = width }

    final class Marker: NSView {
        var width: CGFloat = 0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let scroll = self.enclosingScrollView,
                      let document = scroll.documentView else { return }
                document.layoutSubtreeIfNeeded()
                let center = self.convert(self.bounds, to: document).midX
                let rect = NSRect(x: center - self.width / 2, y: document.visibleRect.minY,
                                  width: self.width, height: 1)
                document.scrollToVisible(rect)
            }
        }
    }
}

extension Workspace {
    /// A row key survives retries. Only open the exact assignment whose
    /// model and title the user saw, including across a board refresh.
    func openTaskChat(_ task: PortfolioTask, in snapshot: PortfolioSnapshot) {
        guard let current = store.snapshot, current.home == snapshot.home,
              current.primary?.nativeTarget?.conversationID == snapshot.primary?.nativeTarget?.conversationID,
              let match = current.tasks.first(where: { $0.key == task.key }),
              match.nativeTarget == task.nativeTarget, match.provider == task.provider,
              match.attemptID == task.attemptID, match.attemptGeneration == task.attemptGeneration,
              match.briefRevision == task.briefRevision else { return }
        if let target = task.nativeTarget {
            _ = showAgent(target)
        } else if demo, let node = GraphModel(current).byID[task.key] {
            showAgent(node, in: current)
        }
    }
}

struct TaskCardModel {
    let provider: ChatHarness?
    let model: String
    let label: String

    init(_ task: PortfolioTask) {
        // A previous session and the requested model are not evidence of
        // this assignment's actual provider or model.
        let source = task.nativeAgent?.provider
            ?? task.sessions.first { $0.current && $0.source != "native-observation" }?.provider
        let unassigned = source == "pending" || task.state == "unassigned"
        provider = unassigned ? nil : source.flatMap(ChatHarness.init(rawValue:))
        let reported = task.actualModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if unassigned {
            model = "Unassigned"
        } else if let reported, !reported.isEmpty, !["unknown", "unreported"].contains(reported.lowercased()) {
            model = reported
        } else if task.boardStatus == .queued {
            model = "Queued"
        } else {
            model = "Model not reported"
        }
        let name = provider?.settingsName ?? "Provider unknown"
        label = "\(name), \(model)"
    }
}

struct TaskBoardCard: View {
    let task: PortfolioTask
    let selected: Bool
    let toggle, chat: () -> Void

    @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 14
    @ScaledMetric(relativeTo: .callout) private var modelSize: CGFloat = 12
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(spacing: 0) {
            Button(action: toggle) {
                Text(verbatim: task.cardTitle).font(.astra(size: titleSize))
                    .multilineTextAlignment(.leading).lineSpacing(2).lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 15).padding(.vertical, 14)
                    .frame(maxWidth: .infinity, minHeight: 49, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(task.cardTitle)
            .accessibilityLabel(Text(verbatim: task.cardTitle))
            .accessibilityValue(Text(verbatim: task.boardStatusLabel))
            .accessibilityHint(selected ? "Collapse" : "Show model and chat")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("task-row-\(task.id)")
            if selected {
                Divider()
                footer
            }
        }
        .accessibilityElement(children: .contain)
        .background(AstraStyle.card, in: shape)
        .overlay {
            shape.fill(selected ? AstraStyle.text.opacity(0.035) : (hovering ? AstraStyle.hover : .clear))
                .allowsHitTesting(false)
            shape.strokeBorder(selected ? AstraStyle.muted.opacity(0.7) : AstraStyle.line)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
    }

    private var footer: some View {
        let details = TaskCardModel(task)
        return HStack(spacing: 5) {
            HStack(spacing: 7) {
                if let provider = details.provider {
                    ProviderMark(provider: provider, size: 14)
                }
                Text(verbatim: details.model)
                    .font(.astra(size: modelSize, weight: .medium))
                    .foregroundStyle(AstraStyle.muted)
                    .lineLimit(1).truncationMode(.middle)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(Text(verbatim: details.label))
            .accessibilityIdentifier("task-model-\(task.id)")
            .help(details.label)
            Spacer(minLength: 0)
            WorkspaceToolbarButton(symbol: "arrow-up-right", label: "Open chat", action: chat)
                .accessibilityIdentifier("task-view-agent")
        }
        .padding(.leading, 15).padding(.trailing, 6).padding(.vertical, 3)
    }
}
