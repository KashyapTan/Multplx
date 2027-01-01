import SwiftUI

struct ProjectsWidgetRow: Identifiable {
    let project: NativeProject
    let label: String
    let isDefault: Bool
    let work: [PortfolioTask]

    var id: String { project.id }
    var active: [PortfolioTask] { work.filter { !$0.isHistory } }
    var running: Int { active.filter { ["busy", "starting"].contains($0.state) }.count }
    var waiting: Int {
        active.filter { task in
            ["waiting", "queued", "blocked"].contains(task.state)
                || (task.state == "idle" && task.nativeAgent?.queue.isEmpty == false)
        }.count
    }
    var totals: String { "\(active.count) active, \(work.count - active.count) past" }
    var status: String {
        let live = active
        if live.isEmpty { return work.isEmpty ? "No tasks yet" : "No active tasks" }
        let busy = running
        let pending = waiting
        if live.count == 1, let task = live.first, task.threadTitle != label {
            let title = task.threadTitle
            if task.nativeAgent?.paused == true { return "Queue paused for \(title)" }
            if task.state == "blocked" { return "\(title) is blocked" }
            if busy == 1 { return "\(title) is running" }
            if pending == 1 { return "\(title) is waiting" }
            return "\(title), \(task.statusLabel)"
        }
        let other = live.count - busy - pending
        return [busy > 0 ? "\(busy) running" : nil, pending > 0 ? "\(pending) waiting" : nil,
                other > 0 ? "\(other) active" : nil].compactMap { $0 }.joined(separator: ", ")
    }

    static func rows(_ snapshot: PortfolioSnapshot) -> [Self] {
        let registered = snapshot.projects.filter(\.registered)
        let counts = Dictionary(grouping: registered, by: \.displayName)
        let work = Dictionary(grouping: snapshot.tasks, by: \.project.id)
        let current = snapshot.primary?.nativeAgent?.projectID
        return registered.compactMap { project in
            guard let path = project.path, !path.isEmpty else { return nil }
            let name = project.displayName
            let label = counts[name]?.count == 1 ? name : WorkspaceLocation.distinguish(name, id: project.id)
            return Self(project: NativeProject(id: project.id, name: project.name, path: path),
                        label: label, isDefault: project.id == current, work: work[project.id] ?? [])
        }.sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    func current(in snapshot: PortfolioSnapshot?, home: NativeTarget) -> Bool {
        guard let snapshot, snapshot.primary?.nativeTarget?.belongsToAssignment(home) == true,
              snapshot.primary?.nativeTarget?.ownerID == home.ownerID else { return false }
        return snapshot.projects.contains {
            $0.registered && $0.id == id && $0.path == project.path && $0.name == project.name
        }
    }
}

@MainActor struct ProjectsWidget: View {
    let context: WidgetContext

    var body: some View {
        let count = context.snapshot.projects.filter(\.registered).count
        let summary = count == 1 ? "1 project" : "\(count) projects"
        if context.collapsed {
            WidgetRecordSummary(value: String(count), label: summary, stale: context.stale)
        } else {
            let rows = ProjectsWidgetRow.rows(context.snapshot)
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if context.stale { Text("Last known projects").foregroundStyle(.secondary) }
                    ForEach(rows) { row in
                        let status = row.status
                        Button {
                            guard let home = context.snapshot.primary?.nativeTarget else { return }
                            context.showInspector { close in
                                ProjectsWidgetDetail(workspace: context.workspace, row: row, home: home, close: close)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                WidgetRecordRow(title: row.label, badge: row.isDefault ? "Default" : nil,
                                                subtitle: status, extra: context.expanded ? row.totals : nil)
                                WidgetSymbol(.open, label: "Inspect project")
                            }.contentShape(Rectangle())
                        }
                        .astraSelection(false)
                        .help(Text(verbatim: "\(row.label)\n\(row.totals)\nInspect the checkout and tasks."))
                        .accessibilityLabel(Text(verbatim: row.label))
                        .accessibilityValue(Text(verbatim: "\(row.isDefault ? "Default for new work, " : "")\(row.totals), \(status)"))
                        .accessibilityHint("Inspect project and open tasks")
                        .disabled(context.snapshot.primary?.nativeTarget == nil)
                    }
                    if rows.isEmpty {
                        Text(count == 0 ? "Register a checkout in Settings." : "Project checkouts unavailable.")
                            .foregroundStyle(.secondary)
                    }
                }
            }.widgetCount(context.stale || count < 2 ? 0 : count, label: "Registered projects")
        }
    }
}

@MainActor private struct ProjectsWidgetDetail: View {
    let workspace: Workspace
    let row: ProjectsWidgetRow
    let home: NativeTarget
    let close: () -> Void
    @State private var model = ProjectSettingsModel()

    var body: some View {
        let snapshot = workspace.store.snapshot
        let current = snapshot.flatMap { state -> ProjectsWidgetRow? in
            guard row.current(in: state, home: home) else { return nil }
            return ProjectsWidgetRow.rows(state).first { $0.id == row.id }
        }
        let copy = current.map { WorkspacePathButton(path: $0.project.path, actionLabel: "Copy project path") }
        WidgetRecordInspector(title: "Project", close: close, pathButton: copy) {
            if let snapshot, let current {
                let stale = !workspace.store.hasLiveProjection || snapshot.freshness.partial
                Text(verbatim: current.label).font(.astra(.headline))
                if stale { Text("Last known. Reconnect to make changes.") }
                if current.isDefault {
                    AstraLabel("Default for new work", icon: "check")
                        .help("New assignments use this project by default.")
                        .accessibilityLabel("Default for new work")
                        .accessibilityValue(Text(verbatim: current.label))
                } else if let target = snapshot.primary?.nativeTarget {
                    Button("Use for new work") {
                        Task {
                            guard await workspace.host.readySnapshot(for: target) != nil,
                                  row.current(in: workspace.store.snapshot, home: home),
                                  !workspace.store.isStale else { return }
                            await model.use(row.project, target: target)
                        }
                    }
                    .buttonStyle(AstraButtonStyle())
                    .help("Make this project the default for new work. Existing assignments keep their project.")
                    .accessibilityValue(Text(verbatim: current.label))
                    .disabled(stale || model.busy || model.availableTarget != target)
                    .accessibilityHint("Existing assignments keep their project.")
                }
                if let error = model.error { Text(verbatim: error) }
                Divider()
                Text(current.totals).fontWeight(.semibold)
                Text(current.status).foregroundStyle(.secondary)
                if !current.work.isEmpty {
                    Button("Browse project tasks") {
                        guard row.current(in: workspace.store.snapshot, home: home) else { return }
                        close()
                        workspace.selected = nil
                        workspace.history = true
                        workspace.filter = TaskFilter(project: row.id)
                        workspace.showTasks()
                    }.buttonStyle(AstraButtonStyle())
                    .help("Show this project’s active and past tasks.")
                    .accessibilityValue(Text(verbatim: current.label))
                    ForEach(current.active) { task in
                        Button {
                            guard row.current(in: workspace.store.snapshot, home: home),
                                  workspace.store.snapshot?.tasks.contains(where: {
                                      $0.nativeTarget == task.nativeTarget && $0.project.id == row.id
                                  }) == true else { return }
                            close()
                            workspace.showTask(task.key)
                        } label: {
                            WidgetRecordRow(title: task.threadTitle, badge: nil, subtitle: task.statusLabel)
                                .truncationMode(.middle)
                        }.astraSelection(false)
                        .help("Show this task on the board.")
                        .accessibilityLabel(Text(verbatim: "Open \(task.threadTitle)"))
                        .accessibilityValue(Text(verbatim: task.statusLabel))
                    }
                }
            } else {
                Text("This checkout changed. Open the project again.")
            }
        }
        .onAppear { model.bind(home: workspace.home, host: workspace.host) }
    }
}
