import SwiftUI

struct TaskFilter: Equatable, Sendable {
    var project: String?
    var search = ""
    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    func matches(_ task: PortfolioTask) -> Bool {
        matches(task, term: query)
    }

    fileprivate func matches(_ task: PortfolioTask, term: String) -> Bool {
        guard project == nil || task.project.id == project else { return false }
        guard !term.isEmpty else { return true }
        if task.nativeAgent?.graphHidden == true, "Hidden from graph".localizedCaseInsensitiveContains(term) {
            return true
        }
        let fields = [task.title, task.taskID, task.project.name, task.role, task.statusLabel,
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
    let history: Bool
}

struct TaskSections: Sendable {
    private(set) var urgent: [PortfolioTask] = []
    private(set) var active: [PortfolioTask] = []
    private(set) var archived: [PortfolioTask] = []

    init() {}

    init(snapshot: PortfolioSnapshot, filter: TaskFilter, history: Bool) {
        let pending = Set(snapshot.attention.map(\.taskKey))
        let term = filter.query
        for task in snapshot.tasks {
            if Task.isCancelled { return }
            let needsAttention = pending.contains(task.id)
            // One match supplies both the collapsed heading and its selection.
            if !history && !archived.isEmpty && task.isHistory && !needsAttention { continue }
            guard filter.matches(task, term: term) else { continue }
            if needsAttention { urgent.append(task) }
            else if task.isHistory { archived.append(task) }
            else { active.append(task) }
        }
    }

    func current(selected: String?, history: Bool) -> PortfolioTask? {
        if let selected {
            if let task = urgent.first(where: { $0.id == selected }) { return task }
            if let task = active.first(where: { $0.id == selected }) { return task }
            if history, let task = archived.first(where: { $0.id == selected }) { return task }
        }
        return urgent.first ?? active.first ?? (history ? archived.first : nil)
    }

    static func icon(_ task: PortfolioTask) -> String {
        if task.decisions.contains(where: \.isOpen) { return "circle-question-mark" }
        if task.reviewURL != nil { return "git-pull-request" }
        if task.isReconciliation || task.state == "failed" { return "circle-alert" }
        if task.isHistory { return "circle-check" }
        if task.dependencies.contains(where: \.blocking) || task.state.hasPrefix("wait") || task.state == "queued" {
            return "clock-3"
        }
        return "circle-dashed"
    }
}

struct TaskBrowser: View {
    let snapshot: PortfolioSnapshot
    let store: PortfolioStore
    let readOnly: Bool
    // The New Task button owns its sheet. Keep it mounted while a receipt
    // advances the cursor, but gate every action on the current projection.
    private var actionsDisabled: Bool { readOnly || store.isStale }
    @Binding var selected: String?
    @Binding var filter: TaskFilter
    @Binding var history: Bool
    @Binding var sidebarVisible: Bool
    let extendsTitlebar: Bool
    let answer: (PortfolioAttention, String) async throws -> Void
    let send: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    let showAgent: (String) -> Void
    let showTask: (String) -> Void

    @State private var loaded: (query: TaskQuery, sections: TaskSections)?
    @State private var picking = false
    @State private var artifact: PortfolioArtifact?
    @State private var replying: PortfolioAttention?
    @State private var composing: GraphComposeRequest?
    @State private var browsing = false
    @State private var sidebarWidth: CGFloat = 328
    @GestureState private var dragWidth: CGFloat = 0
    @Environment(\.displayScale) private var displayScale

    private func boundedWidth(_ width: CGFloat) -> CGFloat {
        max(270, min(width, 455))
    }

    private var projectName: String {
        guard let id = filter.project else { return "All projects" }
        return snapshot.projects.first { $0.id == id }?.label(in: snapshot.projects) ?? WorkspaceLocation.label(id)
    }

    var body: some View {
        let query = TaskQuery(revision: snapshot.revision, filter: filter, history: history)
        // A background poll keeps the existing selection on screen until its
        // replacement is ready. Never show another search or project's rows.
        let previous = loaded?.query.filter == filter ? loaded : nil
        let sections = previous?.sections ?? TaskSections()
        let loading = previous == nil || (history && previous?.query.history == false)
        let current = loading ? nil : sections.current(selected: selected, history: history)
        HStack(spacing: 0) {
            if sidebarVisible {
                sidebar(sections, current: current, loading: loading)
                    .frame(width: boundedWidth(sidebarWidth + dragWidth))
                resizer
            }
            Group {
                if loading {
                    WorkspaceLoading(history ? "Loading completed tasks…" : "Loading tasks…")
                } else if let task = current {
                    TaskDetail(task: task, snapshot: snapshot, readOnly: actionsDisabled,
                               reply: { replying = $0 }, open: { artifact = $0 },
                               message: { composing = $0 }, showAgent: showAgent, showTask: showTask)
                        .id(task.id)
                } else if !filter.query.isEmpty && sections.archived.isEmpty {
                    ContentUnavailableView {
                        AstraIcon("search", size: 34)
                        Text("No matches for “\(filter.query)”").lineLimit(2)
                    } description: {
                        Text("Try another project or search for an artifact.")
                    } actions: {
                        Button("Reset search") { filter.search = "" }.buttonStyle(AstraButtonStyle())
                    }
                } else {
                    ContentUnavailableView {
                        AstraIcon("list-checks", size: 34)
                        Text("Select a task")
                    } description: {
                        Text("Choose a project or open completed work to see its details.")
                    } actions: {
                        if !sections.archived.isEmpty {
                            Button("Open completed work") { toggleHistory(sections) }.buttonStyle(AstraButtonStyle())
                        }
                    }
                }
            }
            .frame(minWidth: 390, maxWidth: .infinity, maxHeight: .infinity)
            .background(AstraStyle.base)
        }
        .background(AstraStyle.base)
        .foregroundStyle(AstraStyle.text)
        .task(id: query) {
            // Keep a selected assignment mounted through completion, cancellation
            // or archival, so its receipt and Restore control remain reachable.
            let prior = current?.id
            let reveal = !history && prior != nil && snapshot.tasks.contains { $0.id == prior && $0.isHistory }
            let sections = await PortfolioWork.run { [snapshot] in
                TaskSections(snapshot: snapshot, filter: query.filter, history: query.history || reveal)
            }
            guard !Task.isCancelled else { return }
            if reveal, let prior, sections.archived.contains(where: { $0.id == prior }),
               loaded?.sections.current(selected: selected, history: false)?.id == prior {
                selected = prior
                history = true
                loaded = (TaskQuery(revision: query.revision, filter: query.filter, history: true), sections)
            } else {
                loaded = (query, sections)
            }
        }
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: store) }
        .sheet(item: $replying) { ReplySheet(item: $0, answer: answer) }
        .sheet(item: $composing) { GraphComposeSheet(request: $0, workspaceHome: snapshot.home, onSend: send) }
    }

    private func sidebar(_ sections: TaskSections, current: PortfolioTask?, loading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SidebarHeading(scope: "task", visible: $sidebarVisible)
                if !readOnly { TaskCreationButton(disabled: actionsDisabled).padding(.trailing, 12) }
            }.frame(height: 56)
                .padding(.bottom, 1 / displayScale)
            VStack(alignment: .leading, spacing: 8) {
                Button { picking = true } label: {
                    HStack(spacing: 10) {
                        AstraIcon("folder")
                        Text(projectName).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        Spacer()
                        AstraIcon("chevrons-up-down", size: 14)
                    }.padding(10).contentShape(Rectangle())
                }
                .astraSelection(false)
                .help("Filter tasks by project · \(projectName)")
                .accessibilityIdentifier("task-project-picker")
                .popover(isPresented: $picking) {
                    ProjectChooser(projects: snapshot.projects, selection: $filter.project, readOnly: actionsDisabled) {
                        await store.refresh()
                    }
                }
                HStack(spacing: 7) {
                    TaskSearchField(prompt: "Search tasks and artifacts", text: $filter.search, id: "task-search")
                    WorkspaceToolbarButton(symbol: "files", label: "Browse artifacts") { browsing = true }
                        .foregroundStyle(AstraStyle.muted)
                        .popover(isPresented: $browsing) {
                            ArtifactList(snapshot: snapshot, projectID: filter.project, project: projectName) { file in
                                browsing = false
                                artifact = file
                            }
                        }
                }
            }.padding(.horizontal, 15)
            ScrollViewReader { reader in
                AstraScrollView(gutter: .reserved) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        group("Needs you", sections.urgent, current)
                        group("In progress", sections.active, current)
                        if !loading && sections.active.isEmpty && sections.urgent.isEmpty {
                            Text(filter.query.isEmpty ? "No active tasks" : "No matching active tasks")
                                .foregroundStyle(AstraStyle.muted).padding(12)
                        }
                        if !sections.archived.isEmpty {
                            Divider().padding(.top, 16).padding(.bottom, 5)
                            Button { toggleHistory(sections) } label: {
                                HStack(spacing: 11) {
                                    AstraIcon("history")
                                    Text("Completed & archived").lineLimit(1)
                                    Spacer()
                                    AstraIcon(history ? "chevron-down" : "chevron-right", size: 13)
                                }.font(.system(size: 14, weight: .medium)).padding(10).contentShape(Rectangle())
                            }
                            .astraSelection(false)
                            .help(history ? "Hide completed and archived tasks" : "Show completed and archived tasks")
                            .accessibilityIdentifier("task-history-heading")
                            .accessibilityValue(history ? "Expanded" : "Collapsed")
                            if history && !loading { rows(sections.archived, current) }
                        }
                    }.padding(AstraScrollGutter.reserved.insets(15)).padding(.bottom, 16)
                }
                .task(id: current?.id) {
                    // Expand the lazy stack before asking SwiftUI to find a row
                    // that did not exist in the preceding layout transaction.
                    guard let id = current?.id else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    reader.scrollTo(id)
                }
            }
        }
        .background(AstraStyle.rail.ignoresSafeArea(.container, edges: extendsTitlebar ? .top : []))
        .buttonStyle(.plain)
    }

    private var resizer: some View {
        Rectangle().fill(AstraStyle.line).frame(width: 1 / displayScale)
            .ignoresSafeArea(.container, edges: extendsTitlebar ? .top : [])
            .overlay {
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .updating($dragWidth) { value, delta, _ in delta = value.translation.width }
                        .onEnded { value in sidebarWidth = boundedWidth(sidebarWidth + value.translation.width) })
                    .onTapGesture(count: 2) { sidebarWidth = 328 }
            }
            .accessibilityElement()
            .accessibilityLabel("Task sidebar width")
            .accessibilityValue("\(Int(sidebarWidth)) points")
            .accessibilityAdjustableAction { direction in
                sidebarWidth = boundedWidth(sidebarWidth + (direction == .increment ? 12 : -12))
            }
    }

    private func toggleHistory(_ sections: TaskSections) {
        history.toggle()
        if history { selected = sections.archived.first?.id }
    }

    @ViewBuilder private func group(_ title: String, _ tasks: [PortfolioTask], _ current: PortfolioTask?) -> some View {
        if !tasks.isEmpty {
            Text("\(title) · \(tasks.count)").font(.system(size: 12, weight: .medium))
                .foregroundStyle(AstraStyle.muted).accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 10).padding(.top, 21).padding(.bottom, 8)
            rows(tasks, current)
        }
    }

    private func rows(_ tasks: [PortfolioTask], _ current: PortfolioTask?) -> some View {
        ForEach(tasks) { task in
            let chosen = current?.id == task.id
            Button { selected = task.id } label: {
                HStack(spacing: 11) {
                    AstraIcon(TaskSections.icon(task))
                    if task.nativeAgent?.graphHidden == true {
                        AstraIcon("eye-off", size: 14).accessibilityLabel("Hidden from graph")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title).font(.system(size: 14, weight: .medium)).lineLimit(2)
                        Text("\(task.project.displayName) · \(task.statusLabel)").font(.system(size: 12))
                            .foregroundStyle(AstraStyle.muted).lineLimit(1)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }.padding(11).contentShape(Rectangle())
            }
            .astraSelection(chosen)
            .help("\(task.title)\n\(task.project.displayName) · \(task.statusLabel) · \(task.role.capitalized)")
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .accessibilityIdentifier("task-row-\(task.id)")
        }
    }
}
