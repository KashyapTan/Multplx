import SwiftUI

struct TasksWidget: View {
    let context: WidgetContext
    @State private var history = false

    var body: some View {
        let active = context.snapshot.active
        let past = context.snapshot.tasks.filter(\.isHistory)
        let summary = active.isEmpty && !past.isEmpty ? "\(past.count) past" : "\(active.count) active"
        let expanded = context.size.width >= 236 && context.size.height >= 144
        if context.collapsed {
            Button(action: context.workspace.showTasks) {
                Text(context.size.width < 52 ? String(active.isEmpty ? past.count : active.count) :
                     context.stale ? "Last known" : active.isEmpty && past.isEmpty ? "No tasks" : summary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }.help("Show all tasks")
            .accessibilityLabel("Tasks, \(summary), \(past.count) past" + (context.stale ? ", last known" : ""))
        } else {
            VStack(alignment: .leading, spacing: 5) {
                if context.stale { Text("Last known").font(.caption).foregroundStyle(.secondary) }
                if expanded {
                    Picker("Tasks", selection: $history) {
                        Text("Active · \(active.count)").tag(false)
                        Text("History · \(past.count)").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().help("Show active tasks or task history")
                }
                let rows = expanded ? (history ? past : active) : active + past
                if rows.isEmpty {
                    Text(expanded && history ? "No past tasks" : "No active tasks").foregroundStyle(.secondary)
                } else {
                    AstraScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(rows) { row($0, expanded: expanded).frame(minHeight: rowHeight(expanded)) }
                        }
                    }
                }
            }
        }
    }

    private func rowHeight(_ expanded: Bool) -> CGFloat {
        let available = context.size.height - (context.stale ? 20 : 0) - (expanded ? 30 : 0)
        let normal: CGFloat = expanded ? 38 : 24
        let slots = max(1, floor((available + 2) / (normal + 2)))
        return max(normal, floor((available + 2) / slots) - 2)
    }

    private func row(_ task: PortfolioTask, expanded: Bool) -> some View {
        let owner = task.nativeAgent?.name ?? task.role
        let label = [task.title, task.project.displayName, owner, task.statusLabel].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            guard context.workspace.store.snapshot?.tasks.contains(where: { $0.key == task.key }) == true else { return }
            context.workspace.showTask(task.key)
        } label: {
            HStack(spacing: context.size.width < 106 ? 3 : 6) {
                AstraIcon(task.decisions.contains(where: \.isOpen) ? "circle-question-mark" :
                          task.state == "completed" ? "circle-check" : "circle", size: 14)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: task.title).lineLimit(context.size.width < 106 ? 3 : 1)
                    if expanded {
                        Text(verbatim: task.project.displayName + " · " + owner).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if context.size.width >= 205 {
                    Text(verbatim: task.statusLabel).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(minHeight: expanded ? 38 : 24)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .help(label)
    }
}
