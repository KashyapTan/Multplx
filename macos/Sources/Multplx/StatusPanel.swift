import SwiftUI

struct Inbox: View {
    let items: [PortfolioAttention]
    let select: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Needs you").font(.headline)
            if items.isEmpty { Text("No pending task decisions or reviews").foregroundStyle(.secondary) }
            else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(items) { item in
                            Button { select(item.taskKey) } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Label(item.kind == .question ? "Answer a question" : "Review a pull request",
                                          systemImage: item.kind == .question ? "bubble.left" : "arrow.up.right")
                                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    Text(item.kind == .question ? item.text : item.title).lineLimit(3)
                                        .multilineTextAlignment(.leading)
                                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: min(238, CGFloat(items.count * 90)))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum StatusScope: String, CaseIterable, Identifiable {
    case attention, active, completed
    var id: Self { self }
    var title: String {
        switch self {
        case .attention: "Needs attention"
        case .active: "Active"
        case .completed: "Completed"
        }
    }

    func tasks(in snapshot: PortfolioSnapshot?) -> [PortfolioTask] {
        guard let snapshot else { return [] }
        switch self {
        case .attention: return []
        case .active: return snapshot.active.filter { !$0.isCompletedForStatus }
        case .completed: return snapshot.tasks.filter(\.isCompletedForStatus)
        }
    }
}

private extension PortfolioTask {
    var isCompletedForStatus: Bool {
        let completed = ["done", "complete", "completed"].contains(state)
        return (isHistory && (completed || deliveryStatus == "merged"))
            || (completed && completionKind == "implementation-complete" && reviewURL != nil)
    }
}

struct StatusPanel: View {
    let workspace: Workspace
    @ObservedObject var notices: Notices
    let openWorkspace: () -> Void
    @State private var scope: StatusScope?

    private var selection: StatusScope { scope ?? (workspace.attentionCount > 0 ? .attention : .active) }

    private func reveal(_ tab: SectionTab, task: String? = nil) {
        if let task { workspace.showTask(task) } else { workspace.tab = tab }
        openWorkspace()
    }

    private func count(for section: StatusScope) -> Int {
        section == .attention ? workspace.attentionCount : section.tasks(in: workspace.store.snapshot).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(nsImage: AppBrand.statusMark)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 30)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text("Multplx").font(.headline).foregroundStyle(.primary)
                Spacer()
                if workspace.demo { Text("Sample workspace") }
                else if workspace.store.isStale || workspace.store.error != nil { Text("Last known state") }
                else if let date = workspace.store.snapshot?.generatedAt {
                    Text(date, style: .relative)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !workspace.demo {
                ConversationStatus(controller: workspace.chat) { reveal(.chat) }
            }
            HStack(spacing: 2) {
                ForEach(StatusScope.allCases) { section in
                    Button { scope = section } label: {
                        Text("\(section.title) · \(count(for: section))")
                            .font(.caption.weight(selection == section ? .semibold : .medium))
                            .foregroundStyle(selection == section ? .primary : .secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background {
                                if selection == section {
                                    RoundedRectangle(cornerRadius: 6).fill(.background)
                                        .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("status-tab-\(section.rawValue)")
                    .accessibilityAddTraits(selection == section ? .isSelected : [])
                }
            }
            .padding(3)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))

            if let snapshot = workspace.store.snapshot {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if selection == .attention {
                            attentionRows(snapshot)
                        } else {
                            taskRows(snapshot, scope: selection)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(selection)
            } else {
                Text(workspace.store.error ?? "Connecting to the workspace…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity, alignment: .top)
            }

            Divider()
            HStack(spacing: 12) {
                Button("Open workspace", systemImage: "arrow.up.forward.app", action: openWorkspace)
                Spacer()
                if !workspace.demo {
                    Button {
                        Task { await notices.setEnabled(!notices.enabled) }
                    } label: {
                        Image(systemName: notices.enabled ? "bell.fill" : "bell.slash")
                    }
                    .help(notices.enabled ? "Turn alerts off" : "Enable alerts")
                    .accessibilityLabel(notices.enabled ? "Turn alerts off" : "Enable alerts")
                }
                Button("Quit", systemImage: "power") { NSApp.terminate(nil) }
                    .labelStyle(.iconOnly)
                    .help("Quit Multplx")
                    .accessibilityLabel("Quit Multplx")
            }
            .controlSize(.small)
            if let issue = notices.issue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 370, height: 354)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("multplx-status-panel")
    }

    @ViewBuilder
    private func attentionRows(_ snapshot: PortfolioSnapshot) -> some View {
        ForEach(workspace.prompts, id: \.key) { prompt in
            StatusRow(title: prompt.body, detail: "Orchestrator prompt", icon: "terminal") { reveal(.chat) }
        }
        ForEach(snapshot.attention) { item in
            StatusRow(title: item.title,
                      detail: item.kind == .question ? item.text : "Pull request ready for review",
                      icon: item.kind == .question ? "bubble.left" : "arrow.up.right") {
                reveal(.tasks, task: item.taskKey)
            }
            .accessibilityIdentifier("status-attention-\(item.id)")
        }
        if workspace.attentionCount == 0 { empty("Nothing needs your attention") }
    }

    @ViewBuilder
    private func taskRows(_ snapshot: PortfolioSnapshot, scope: StatusScope) -> some View {
        let tasks = scope.tasks(in: snapshot)
        if tasks.isEmpty { empty(scope == .active ? "No active tasks" : "No completed tasks") }
        ForEach(tasks) { task in
            StatusRow(title: task.title, detail: "\(task.project.name) · \(task.statusLabel)",
                      icon: scope == .active ? "circle.dotted" : "checkmark.circle") {
                reveal(.tasks, task: task.id)
            }
            .accessibilityIdentifier("status-task-\(task.id)")
        }
    }

    private func empty(_ message: String) -> some View {
        Text(message).font(.callout).foregroundStyle(.secondary).padding(8)
    }
}

private struct StatusRow: View {
    let title: String
    let detail: String
    let icon: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).frame(width: 16).padding(.top, 1)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.callout.weight(.medium)).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).padding(.top, 3)
            }
            .multilineTextAlignment(.leading)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(hovered ? 0.09 : 0.035), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct ConversationStatus: View {
    @ObservedObject var controller: ChatController
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack {
                Image(systemName: "bubble.left.and.bubble.right")
                Text(controller.needsNativeInput ? "Review console prompt" :
                        controller.isWorking ? "Orchestrator working" : controller.status.label)
                Spacer()
                if controller.isWorking { ProgressView().controlSize(.small) }
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct NotificationSettings: View {
    @ObservedObject var notices: Notices

    var body: some View {
        Form {
            Toggle("Notify me about questions and pull requests", isOn: Binding(
                get: { notices.enabled }, set: { value in Task { await notices.setEnabled(value) } }))
                .accessibilityIdentifier("notification-preference")
            Text("Alerts include task titles. Click an alert to open the task. Keep Multplx running in the menu bar to receive updates.")
                .foregroundStyle(.secondary)
            if let issue = notices.issue { Text(issue) }
        }.padding(24).frame(width: 420)
    }
}
