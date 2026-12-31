import SwiftUI

/// Session-wide, even when the selected thread is a leaf or hidden on the graph.
/// No board preferences, expanded widget selection or task browser filters here.
struct AgentThreadRail: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    @Binding var inspector: WidgetInspector?
    let select: (NativeTarget) -> Void
    var covered = false
    let close: () -> Void

    @State private var expandedChildren = false
    @State private var selectedWidget: String?

    private var stale: Bool {
        !workspace.store.hasLiveProjection || scope.snapshot.freshness.partial ||
            scope.snapshot.primary?.nativeTarget?.conversationID != workspace.displayedSessionID
    }

    var body: some View {
        let tasks = AgentRailTask.rows(scope: scope, state: workspace.host.snapshot)
        let children = ChatChild.rows(scope: scope, state: workspace.host.snapshot, select: select)
        let widgets = stale || scope.readOnly ? [] : workspace.conversationWidgets(.sidebar)
        let showingWidget = widgets.contains { $0.id == selectedWidget }
        GeometryReader { proxy in
            let compact = proxy.size.height < 460
            let childHeight = children.isEmpty ? 0 : AgentRailSubagents.height(
                count: children.count, expanded: expandedChildren, available: proxy.size.height)
            let height = min(max(0, proxy.size.height - childHeight) * 0.55, max(compact ? 104 : 140,
                             CGFloat(tasks.count) * 61 + (compact ? 62 : 87)))
            VStack(spacing: 0) {
                AgentRailTasks(tasks: tasks, stale: stale, compact: compact, widgets: widgets,
                               selectedWidget: $selectedWidget, select: select, close: close)
                    .frame(height: height)
                Divider()
                GeometryReader { area in
                    let context = WidgetContext(workspace: workspace, snapshot: scope.snapshot,
                                                size: area.size, collapsed: false, stale: stale) { detail in
                        guard !stale, GitWidgetSurface.thread.isVisible(in: workspace),
                              inspector == nil else { return }
                        inspector = WidgetInspector(kind: .gitPullRequests, detail: detail)
                    }
                    GitPullRequestsWidget(context: context, surface: .thread)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                if !children.isEmpty {
                    Divider()
                    AgentRailSubagents(children: children, expanded: $expandedChildren, stale: stale)
                        .frame(height: childHeight)
                }
            }
            .disabled(showingWidget)
            .allowsHitTesting(!showingWidget)
            .accessibilityHidden(showingWidget)
            .opacity(showingWidget ? 0 : 1)
            .overlay {
                if showingWidget, !covered {
                    WidgetConversationPanel(workspace: workspace, placement: .sidebar, items: widgets,
                                            selection: $selectedWidget) { selectedWidget = nil }
                }
            }
        }
        .onChange(of: scope.target.conversationID) {
            selectedWidget = nil
            expandedChildren = false
        }
        .onChange(of: showingWidget) { if !showingWidget { selectedWidget = nil } }
        .background(AstraStyle.rail)
        .agentPanelCovered(covered, identifier: "agent-thread-rail")
    }
}

struct AgentRailHeading: View {
    let title: String
    let icon: String
    var count: Int?
    var filter: String?

    var body: some View {
        HStack(spacing: 9) {
            AstraIcon(icon, size: 16)
            Text(verbatim: title).font(.astra(size: 15, weight: .semibold))
            if let count {
                Text(count.formatted()).font(.astra(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(AstraStyle.muted)
            }
            if let filter {
                HStack(spacing: 4) {
                    if !filter.isEmpty { Text(verbatim: filter).font(.astra(size: 11, weight: .medium)) }
                    AstraIcon("chevron-down", size: 11)
                }.foregroundStyle(AstraStyle.muted)
            }
        }
        .lineLimit(1).padding(8)
    }
}

struct AgentRailTask: Identifiable {
    let task: PortfolioTask
    let status: AgentThreadStatus
    let date: Date?
    var id: String { task.key }

    @MainActor static func rows(scope: AgentWorkspaceScope, state: NativeHostSnapshot?) -> [Self] {
        scope.model.nodes.compactMap { node -> Self? in
            guard let task = node.task else { return nil }
            let agent = task.nativeAgent
            let dates = [task.updatedAt, agent?.completedAtMs.flatMap(AgentEventTime.date),
                         agent?.messages.last(where: { $0.recordedDate != nil })?.recordedDate]
            return Self(task: task, status: AgentThreadStatus(node: node, state: state),
                        date: dates.compactMap { $0 }.max())
        }
        .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    func age(at now: Date) -> String? {
        guard let date, date <= now else { return nil }
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        return minutes < 1440 ? "\(minutes / 60)h" : "\(minutes / 1440)d"
    }
}

private struct AgentRailTasks: View {
    let tasks: [AgentRailTask]
    let stale: Bool
    let compact: Bool
    let widgets: [WidgetExtensionItem]
    @Binding var selectedWidget: String?
    let select: (NativeTarget) -> Void
    let close: () -> Void

    @State private var filter = Filter.all
    private enum Filter: String, CaseIterable {
        case all = "All", active = "Active", history = "History"
        func includes(_ row: AgentRailTask) -> Bool {
            self == .all || (self == .history) == row.task.isHistory
        }
    }

    var body: some View {
        let rows = tasks.filter(filter.includes)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                AstraMenu("Filter tasks", value: "\(filter.rawValue), \(rows.count)", items: Filter.allCases.map { option in
                    AstraMenuItem("\(option.rawValue) · \(tasks.filter(option.includes).count)",
                                  selected: option == filter) { filter = option }
                }) {
                    AgentRailHeading(title: "Tasks", icon: "widget-tasks", count: rows.count,
                                     filter: filter == .all ? "" : filter.rawValue)
                }
                .help("Filter tasks")
                .accessibilityIdentifier("agent-rail-tasks-filter")
                Spacer(minLength: 0)
                if !widgets.isEmpty {
                    WidgetConversationPicker(items: widgets, placement: .sidebar, selection: $selectedWidget)
                }
                AstraIconButton("Close Tasks and Git", icon: "panel-left", size: 16, action: close)
                    .scaleEffect(x: -1, y: 1)
                    .accessibilityIdentifier("agent-rail-close")
            }.frame(height: compact ? 40 : 59)
            if stale {
                Text("Last known").font(.astra(.caption)).foregroundStyle(AstraStyle.muted).padding(.horizontal, 8)
            }
            if rows.isEmpty {
                Text(filter == .all ? "No tasks in this session." : filter == .active ? "No active tasks." : "No past tasks.")
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted).padding(8)
                Spacer(minLength: 0)
            } else {
                progress(rows).padding(.horizontal, 8).padding(.bottom, compact ? 4 : 12)
                TimelineView(.everyMinute) { tick in
                    AstraScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in taskButton(row, now: tick.date) }
                        }
                    }.id(filter)
                }
            }
        }.padding(.horizontal, 12)
    }

    private func progress(_ rows: [AgentRailTask]) -> some View {
        let counts = Dictionary(grouping: rows, by: \.status).mapValues(\.count)
        let states: [AgentThreadStatus] = [.done, .working, .waiting, .needsMe].filter { counts[$0] != nil }
        let summary = states.map { "\(counts[$0, default: 0]) \($0.rawValue)" }.joined(separator: ", ")
        return GeometryReader { area in
            // Distinct segments for small teams, exact proportions for large ones.
            let grouped = CGFloat(rows.count) * 9 > area.size.width
            let segments = grouped ? states : states.flatMap { Array(repeating: $0, count: counts[$0, default: 0]) }
            let gap: CGFloat = grouped ? 0 : 4
            let unit = max(0, area.size.width - gap * CGFloat(segments.count - 1)) / CGFloat(rows.count)
            HStack(spacing: gap) {
                ForEach(segments.indices, id: \.self) { index in
                    let state = segments[index]
                    let weight = grouped ? counts[state, default: 0] : 1
                    Capsule().fill(state.color.opacity(0.75)).frame(width: unit * CGFloat(weight))
                }
            }
        }
        .frame(height: 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Task progress")
        .accessibilityValue(summary)
        .help(summary)
    }

    private func taskButton(_ row: AgentRailTask, now: Date) -> some View {
        let task = row.task
        let subtitle = [task.project.registered ? task.project.displayName : nil,
                        task.boardStatusLabel].compactMap { $0 }.joined(separator: " · ")
        let detail = [subtitle, row.date?.formatted()].compactMap { $0 }.joined(separator: ", ")
        return Button {
            if !stale, let target = task.nativeTarget { select(target) }
        } label: {
            HStack(alignment: .top, spacing: 11) {
                AgentThreadMark(status: row.status).frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(verbatim: task.cardTitle).font(.astra(size: 12.5, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let age = row.age(at: now) {
                            Text(verbatim: age).font(.astra(size: 11).monospacedDigit())
                                .foregroundStyle(AstraStyle.muted).fixedSize()
                        }
                    }
                    Text(verbatim: subtitle).font(.astra(size: 11.5)).foregroundStyle(AstraStyle.muted)
                }
            }
            .lineLimit(1).padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: compact ? 49 : 61, alignment: .leading)
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .astraSelection(false)
        .disabled(stale || task.nativeTarget == nil)
        .accessibilityIdentifier("agent-rail-task-" + task.key)
        .accessibilityLabel(Text(verbatim: task.cardTitle))
        .accessibilityValue(Text(verbatim: detail))
        .accessibilityHint("Open chat")
        .help(Text(verbatim: task.cardTitle + "\n" + detail))
    }
}

/// Keep the exact session reference available even when GitHub access has
/// expired or the reader has not resolved its state yet.
struct AgentRailPull: View {
    let row: GitPullRequestRow
    let icon: String
    let compact: Bool

    private var tint: Color {
        guard let summary = row.summary, !summary.isDraft, !row.stale else { return AstraStyle.muted }
        switch summary.state {
        case .open: return .green
        case .merged: return .purple
        case .closed: return .red
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            AstraIcon(icon, size: 16).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: row.summary?.title ?? row.id.displayName)
                    .truncationMode(row.summary == nil ? .middle : .tail)
                    .font(.astra(size: 12.5, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    Text(verbatim: row.summary == nil ? row.status : row.id.displayName)
                        .truncationMode(.middle)
                    if row.stale {
                        Text("Stale").fixedSize()
                    } else if let plus = row.summary?.additions, let minus = row.summary?.deletions {
                        Text("·")
                        GitDelta(plus: plus, minus: minus).layoutPriority(1)
                    }
                }
                .font(.astra(size: 11.5)).foregroundStyle(AstraStyle.muted)
            }
        }
        .multilineTextAlignment(.leading)
        .lineLimit(1).padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: compact ? 49 : 60, alignment: .leading)
    }
}
