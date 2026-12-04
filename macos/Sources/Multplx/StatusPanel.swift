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

struct StatusPanel: View {
    let workspace: Workspace
    @ObservedObject var notices: Notices
    @Environment(\.openWindow) private var open
    @Environment(\.dismiss) private var dismiss

    private func reveal(_ tab: SectionTab, task: String? = nil) {
        if let task { workspace.showTask(task) } else { workspace.tab = tab }
        dismiss()
        open(id: "workspace")
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("Multplx").font(.title2.weight(.semibold))
                Spacer()
                if workspace.demo { Text("Sample") }
                else if workspace.store.isStale || workspace.store.error != nil { Text("Last known state") }
                else if let date = workspace.store.snapshot?.generatedAt {
                    Text(date, style: .relative).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let prompt = workspace.prompts.first {
                Button(prompt.body) { reveal(.chat) }
            }
            if !workspace.demo {
                ConversationStatus(controller: workspace.chat) { reveal(.chat) }
            }
            if let snapshot = workspace.store.snapshot {
                Inbox(items: snapshot.attention) { reveal(.tasks, task: $0) }
                Divider()
                HStack {
                    Text("Active tasks").font(.headline)
                    Spacer()
                    Text(String(snapshot.active.count)).foregroundStyle(.secondary)
                }
                if snapshot.active.isEmpty { Text("No work in progress").foregroundStyle(.secondary) }
                ForEach(snapshot.active.prefix(5)) { task in
                    Button { reveal(.tasks, task: task.id) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(task.title).lineLimit(1)
                            Text("\(task.project.name) · \(task.statusLabel)").font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            } else { Text(workspace.store.error ?? "Connecting…").lineLimit(4) }
            HStack {
                ForEach(SectionTab.allCases) { tab in
                    Button { reveal(tab) } label: {
                        Label(tab.rawValue, systemImage: tab.icon).frame(maxWidth: .infinity)
                    }
                }
            }
            Divider()
            HStack {
                if !workspace.demo {
                    Button { Task { await notices.setEnabled(!notices.enabled) } } label: {
                        Label(notices.enabled ? "Alerts on" : "Enable alerts", systemImage: notices.enabled ? "bell.fill" : "bell")
                    }.buttonStyle(.plain)
                }
                Spacer()
                Button("Quit Multplx") { NSApp.terminate(nil) }.buttonStyle(.plain)
            }.foregroundStyle(.secondary)
            if let issue = notices.issue { Text(issue).font(.caption) }
        }.padding(18).frame(width: 350).tint(.primary)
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
