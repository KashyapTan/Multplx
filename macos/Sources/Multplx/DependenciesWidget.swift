import SwiftUI

private struct DependencyRead: Equatable {
    let target: NativeTarget
    let cursor: UInt64
    let retry: Int

    @MainActor init?(workspace: Workspace, retry: Int) {
        guard workspace.store.hasLiveProjection, let snapshot = workspace.host.snapshot,
              let target = snapshot.main?.target else { return nil }
        self.target = target
        self.cursor = snapshot.cursor
        self.retry = retry
    }
}

@MainActor struct DependenciesWidget: View {
    let context: WidgetContext
    @State private var loaded: (key: DependencyRead, ranking: DependenciesWidgetRanking?)?
    @State private var retry = 0

    var body: some View {
        let workspace = context.workspace
        let key = context.stale ? nil : DependencyRead(workspace: workspace, retry: retry)
        Group {
            if let key {
                if let loaded, loaded.key.target == key.target {
                    if let ranking = loaded.ranking {
                        list(ranking, key: loaded.key)
                    } else {
                        Button("Retry") { retry += 1 }
                            .frame(minHeight: 22)
                            .help("Try loading task prerequisites again.")
                            .accessibilityLabel("Dependencies unavailable. Retry")
                    }
                } else {
                    Text("Loading…").lineLimit(1)
                }
            } else {
                Text(context.stale ? "Stale" : "Unavailable").foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .task(id: key) {
            guard let key, let snapshot = workspace.host.snapshot else { return }
            let ranking = try? await DependenciesWidgetRanking.load(snapshot: context.snapshot) { before in
                try await workspace.host.dependencyPage(snapshot: snapshot, before: before)
            }
            guard !Task.isCancelled, !workspace.store.isStale,
                  DependencyRead(workspace: workspace, retry: retry) == key else { return }
            loaded = (key, ranking)
        }
    }

    @ViewBuilder private func list(_ ranking: DependenciesWidgetRanking, key: DependencyRead) -> some View {
        let (value, label) = ranking.summary
        let unresolved = ranking.unresolved.count
        if context.collapsed {
            WidgetRecordSummary(value: value, label: label, stale: false)
        } else {
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if unresolved > 0 {
                        details(label, rows: ranking.unresolved, key: key)
                    }
                    ForEach(ranking.ranked) { item in
                        let question = item.task.decisions.contains(where: \.isOpen)
                        let detail = [question ? "Review the pending question" : nil, item.lastRequirement]
                            .compactMap { $0 }.joined(separator: ". ")
                        Button {
                            context.showInspector { close in
                                DependenciesWidgetDetail(workspace: context.workspace, key: key, title: item.task.title,
                                                         task: item.task, rows: item.dependents, close: close)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(alignment: .top, spacing: 6) {
                                    WidgetSymbol(.pending, label: "Waiting task")
                                    Text(verbatim: item.waiting).fontWeight(.medium).lineLimit(2)
                                }
                                HStack(alignment: .top, spacing: 6) {
                                    WidgetSymbol(.link, label: "Required task")
                                    Text(verbatim: "Waiting for " + item.task.title).lineLimit(2)
                                }
                                if question {
                                    Text("Review the pending question").foregroundStyle(.orange).font(.astra(.caption))
                                } else if !context.compact, let reason = item.lastRequirement {
                                    Text(reason).font(.astra(.caption)).foregroundStyle(.secondary)
                                }
                            }
                            .multilineTextAlignment(.leading).padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .astraSelection(false)
                        .help(Text(verbatim: [item.relationship, detail.isEmpty ? nil : detail, "Inspect tasks and other limits."]
                            .compactMap { $0 }.joined(separator: "\n")))
                        .accessibilityLabel(Text(verbatim: item.relationship))
                        .accessibilityValue(Text(verbatim: detail.isEmpty ? "Direct prerequisite" : detail))
                        .accessibilityHint("Inspect dependent tasks and other limits")
                    }
                    if !ranking.met.isEmpty {
                        details(ranking.met.count == 1 ? "1 task has met its prerequisites" : "\(ranking.met.count) tasks have met their prerequisites",
                                rows: ranking.met, key: key)
                    } else if unresolved == 0 && ranking.ranked.isEmpty {
                        Text("No dependencies").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func details(_ label: String, rows: [DependenciesWidgetRanking.Dependent], key: DependencyRead) -> some View {
        Button {
            context.showInspector { close in
                DependenciesWidgetDetail(workspace: context.workspace, key: key, title: label,
                                         task: nil, rows: rows, close: close)
            }
        } label: {
            Text(verbatim: label).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                .padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.astraSelection(false)
        .help("Inspect the tasks in this group and their prerequisites.")
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityHint("Inspect tasks")
    }
}

@MainActor private struct DependenciesWidgetDetail: View {
    let workspace: Workspace
    let key: DependencyRead
    let title: String
    let task: PortfolioTask?
    let rows: [DependenciesWidgetRanking.Dependent]
    let close: () -> Void

    private var current: Bool { DependencyRead(workspace: workspace, retry: key.retry) == key }

    var body: some View {
        WidgetRecordInspector(title: "Dependencies", close: close) {
            if workspace.host.snapshot?.main?.target.belongsToAssignment(key.target) == true {
                if !current { Text("Last known. Reopen to see current links.").fontWeight(.semibold) }
                if let task {
                    Text("Required task").font(.astra(.headline))
                    taskButton(task, subtitle: task.statusLabel)
                    Divider()
                    Text("Waiting tasks").font(.astra(.headline))
                } else {
                    Text(verbatim: title).font(.astra(.headline))
                }
                Text("Only direct prerequisites count. Decisions, capacity or provider access may still delay work.")
                    .foregroundStyle(.secondary)
                ForEach(rows) { row in
                    taskButton(row.task, subtitle: row.outstanding, extra: row.otherLimits)
                }
            } else {
                Text("Workspace changed. Reopen Dependencies to see current links.")
            }
        }
    }

    private func taskButton(_ task: PortfolioTask, subtitle: String, extra: String = "") -> some View {
        let revision = task.nativeTarget.map { "Revision \($0.revision)" } ?? "Revision unavailable"
        return Button {
            guard !workspace.store.isStale, workspace.store.snapshot?.tasks.contains(where: { $0.nativeTarget == task.nativeTarget }) == true else { return }
            close()
            workspace.showTask(task.key)
        } label: {
            WidgetRecordRow(title: task.title, badge: revision, subtitle: "\(task.project.displayName), \(subtitle)",
                            extra: extra.isEmpty ? nil : extra)
        }
        .astraSelection(false)
        .help("Show this task on the board.")
        .accessibilityLabel(Text(verbatim: "\(task.title), \(task.project.displayName)"))
        .accessibilityValue(Text(verbatim: "\(revision), \(subtitle), \(extra)"))
        .disabled(!workspace.store.hasLiveProjection)
        .accessibilityHint("Open task")
    }
}
