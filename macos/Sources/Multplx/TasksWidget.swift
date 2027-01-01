import SwiftUI

struct TasksWidget: View {
    let context: WidgetContext
    @State private var history = false
    @ScaledMetric private var fontSize: CGFloat = 13
    @Environment(\.colorSchemeContrast) private var contrast

    private var statusColor: Color { contrast == .increased ? AstraStyle.text : AstraStyle.muted }

    var body: some View {
        let active = context.snapshot.active
        let past = context.snapshot.tasks.filter(\.isHistory)
        let summary = active.isEmpty && !past.isEmpty ? "\(past.count) past" : "\(active.count) active"
        // Resizing on the graph changes only the room for status text.
        // Keep the history filter in the separate enlarged view.
        let expanded = context.expanded && context.size.width >= 236 && context.size.height >= 144
        if context.collapsed {
            Button(action: context.workspace.showTasks) {
                Text(context.size.width < 52 ? String(active.isEmpty ? past.count : active.count) :
                     context.stale ? "Last known" : active.isEmpty && past.isEmpty ? "No tasks" : summary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }.help("Show all tasks")
            .accessibilityLabel("Tasks, \(active.count) active, \(past.count) past" + (context.stale ? ", last known" : ""))
        } else {
            VStack(alignment: .leading, spacing: 5) {
                if context.stale { Text("Last known").font(.astra(.caption)).foregroundStyle(statusColor) }
                if expanded {
                    Picker("Tasks", selection: $history) {
                        Text("Active · \(active.count)").tag(false)
                        Text("History · \(past.count)").tag(true)
                    }.pickerStyle(.segmented).astraControlHover().labelsHidden().help("Show active tasks or task history")
                }
                let rows = expanded ? (history ? past : active) : active + past
                if rows.isEmpty {
                    Text(expanded && history ? "No past tasks" : "No active tasks").foregroundStyle(statusColor)
                } else {
                    AstraScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(rows) { row($0) }
                        }
                    }
                }
            }
        }
    }

    private func row(_ task: PortfolioTask) -> some View {
        let state = task.boardStatus
        let owner = task.nativeAgent?.name ?? task.role
        // A portfolio label can already include the board state alongside
        // another detail, such as “Failed · Queue paused”.
        var statuses = task.statusLabel.components(separatedBy: " · ")
        if !statuses.contains(state.label) { statuses.append(state.label) }
        let detail = ([task.project.displayName, owner == task.title ? "" : owner] + statuses)
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            guard context.workspace.store.snapshot?.tasks.contains(where: { $0.key == task.key }) == true else { return }
            context.workspace.showTask(task.key)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: state.symbol)
                    .font(.system(size: fontSize))
                    .frame(width: 18)
                    .foregroundStyle(AstraStyle.text)
                    .accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        title(task).frame(minWidth: 13 * fontSize, idealWidth: 13 * fontSize, maxWidth: .infinity)
                        Text(verbatim: state.label)
                            .font(.astra(size: fontSize - 1))
                            .foregroundStyle(statusColor)
                            .lineLimit(1).fixedSize()
                    }
                    title(task)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(verbatim: task.threadTitle))
        .accessibilityValue(Text(verbatim: detail))
        .help(Text(verbatim: task.threadTitle + "\n" + detail))
    }

    private func title(_ task: PortfolioTask) -> some View {
        Text(verbatim: task.threadTitle)
            .font(.astra(size: fontSize))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
