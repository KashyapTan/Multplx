import SwiftUI

struct TaskFilter {
    var project: String?
    var search = ""
    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    func matches(_ task: PortfolioTask) -> Bool {
        guard project == nil || task.project.id == project else { return false }
        let term = query
        guard !term.isEmpty else { return true }
        let fields = [task.title, task.taskID, task.project.name, task.role, task.statusLabel,
                      task.summary ?? "", task.latestChange ?? ""]
        return fields.contains { $0.localizedCaseInsensitiveContains(term) }
            || (task.artifacts + task.unavailableEvidence).contains { $0.matches(term) }
    }
}

struct TaskSections {
    let urgent: [PortfolioTask]
    let active: [PortfolioTask]
    let archived: [PortfolioTask]
    let current: PortfolioTask?

    init(snapshot: PortfolioSnapshot, filter: TaskFilter, selected: String?, history: Bool) {
        let pending = Set(snapshot.attention.map(\.taskKey))
        let matches = snapshot.tasks.filter(filter.matches)
        urgent = matches.filter { pending.contains($0.id) }
        active = matches.filter { !$0.isHistory && !pending.contains($0.id) }
        archived = matches.filter { $0.isHistory && !pending.contains($0.id) }
        let visible = urgent + active + (history ? archived : [])
        current = visible.first { $0.id == selected } ?? visible.first
    }

    static func icon(_ task: PortfolioTask) -> String {
        if task.decisions.contains(where: \.isOpen) { return "circle-question-mark" }
        if task.reviewURL != nil { return "git-pull-request" }
        if task.isReconciliation { return "circle-alert" }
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
    @Binding var selected: String?
    @Binding var filter: TaskFilter
    @Binding var history: Bool
    @Binding var sidebarVisible: Bool
    let extendsTitlebar: Bool
    let answer: (PortfolioAttention, String) async throws -> Void
    let send: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    let showAgent: (String) -> Void
    let showTask: (String) -> Void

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
        return snapshot.projects.first { $0.id == id }?.name ?? id
    }

    var body: some View {
        let sections = TaskSections(snapshot: snapshot, filter: filter, selected: selected, history: history)
        HStack(spacing: 0) {
            if sidebarVisible {
                sidebar(sections).frame(width: boundedWidth(sidebarWidth + dragWidth))
                resizer
            }
            Group {
                if let task = sections.current {
                    TaskDetail(task: task, snapshot: snapshot, readOnly: readOnly,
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
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: store) }
        .sheet(item: $replying) { ReplySheet(item: $0, answer: answer) }
        .sheet(item: $composing) { GraphComposeSheet(request: $0, workspaceHome: snapshot.home, onSend: send) }
    }

    private func sidebar(_ sections: TaskSections) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarHeading(scope: "task", visible: $sidebarVisible).frame(height: 56)
            Divider()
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
                .accessibilityIdentifier("task-project-picker")
                .popover(isPresented: $picking) {
                    ProjectChooser(projects: snapshot.projects, selection: $filter.project, readOnly: readOnly) {
                        await store.refresh()
                    }
                }
                HStack(spacing: 7) {
                    TaskSearchField(prompt: "Search tasks and artifacts", text: $filter.search, id: "task-search")
                    WorkspaceToolbarButton(symbol: "files", label: "Browse artifacts") { browsing = true }
                        .foregroundStyle(AstraStyle.muted)
                        .popover(isPresented: $browsing) {
                            ArtifactList(files: snapshot.artifacts(in: filter.project), project: projectName) { file in
                                browsing = false
                                artifact = file
                            }
                        }
                }
            }.padding(.horizontal, 15)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        group("Needs you", sections.urgent, sections.current)
                        group("In progress", sections.active, sections.current)
                        if sections.active.isEmpty && sections.urgent.isEmpty {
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
                            .accessibilityIdentifier("task-history-heading")
                            .accessibilityValue(history ? "Expanded" : "Collapsed")
                            if history { rows(sections.archived, sections.current) }
                        }
                    }.padding(.horizontal, 15).padding(.bottom, 16)
                }
                .onChange(of: sections.current?.id, initial: true) { _, id in
                    if let id { reader.scrollTo(id) }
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
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title).font(.system(size: 14, weight: .medium)).lineLimit(2)
                        Text("\(task.project.name) · \(task.statusLabel)").font(.system(size: 12))
                            .foregroundStyle(AstraStyle.muted).lineLimit(1)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }.padding(11).contentShape(Rectangle())
            }
            .astraSelection(chosen).help(task.title)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .accessibilityIdentifier("task-row-\(task.id)")
        }
    }
}
