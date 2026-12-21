import SwiftUI

/// A read-only preview of the workspace projection, across all providers.
/// Selecting history never warms a model or resumes paused work.
struct ConversationHistory: View {
    let home: URL
    @ObservedObject var controller: ChatController
    let hasDraft: Bool
    let select: (WorkerChatTarget?) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?
    @State private var search = ""
    @State private var error: String?

    static func filtered(_ agents: [NativeAgent], search: String) -> [NativeAgent] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return agents.filter { agent in
            term.isEmpty || agent.name.localizedCaseInsensitiveContains(term) ||
                agent.provider.localizedCaseInsensitiveContains(term) ||
                agent.messages.contains { $0.role != "system" && $0.text.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        let agents = Self.filtered(controller.snapshot?.agents ?? [], search: search)
        let current = agents.first { $0.id == selection } ?? agents.first
        VStack(spacing: 12) {
            HStack {
                Text("Conversation history").font(.title3.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HSplitView {
                VStack {
                    TaskSearchField(prompt: "Search conversations", text: $search, id: "Search conversations")
                    List(agents, selection: $selection) { agent in
                        VStack(alignment: .leading) {
                            Text(verbatim: agent.name).lineLimit(1).help(agent.name)
                            Text(verbatim: "\(agent.provider.capitalized) · \(agent.state.capitalized)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(agent.id)
                        .accessibilityIdentifier("history-row-" + agent.id)
                    }.astraScrollbars()
                }
                .frame(minWidth: 200, idealWidth: 230, maxWidth: 340)
                if let current {
                    VStack(alignment: .leading) {
                        AstraScrollView(gutter: .reserved) {
                            VStack(alignment: .leading, spacing: 18) {
                                if current.historyTruncated { EarlierMessagesNotice() }
                                if let reason = current.reason {
                                    AgentDisclosure(text: reason, subject: "details")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                ChatMessageRows(messages: controller.transcript(for: current), assistant: current.name)
                                ForEach(controller.questions(for: current).filter { $0.status == "uncertain" },
                                        id: \.chatIdentity) { request in
                                    HistoricalChatRequest(question: request, agent: current)
                                }
                            }
                            .chatConversationColumn(inset: 18, gutter: .reserved)
                            .padding(.vertical)
                            if current.messages.isEmpty && !current.historyTruncated { Text("No messages available").foregroundStyle(.secondary) }
                        }
                        .chatMessageSurface()
                        .id(current.id)
                        if let error { Text(error).foregroundStyle(.orange) }
                        HStack {
                            if hasDraft { Text("Your draft stays in its original conversation.").font(.caption) }
                            Spacer()
                            Button("Open conversation") { open(current.target) }
                                .buttonStyle(AstraButtonStyle(primary: true))
                                .accessibilityIdentifier("history-open")
                        }
                    }
                    .padding(.leading, 12)
                } else {
                    ContentUnavailableView {
                        AstraIcon("messages-square", size: 34)
                        Text("No conversations found")
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 760, minHeight: 480)
    }

    private func open(_ target: NativeTarget) {
        guard let snapshot = controller.snapshot, controller.agent(for: target)?.target == target else {
            error = NativeHostError.stale.message
            return
        }
        var worker: WorkerChatTarget?
        if target.taskID != "main" {
            guard let portfolio = try? PortfolioSnapshot(native: snapshot, home: home),
                  let task = portfolio.tasks.first(where: { $0.nativeTarget == target }) else {
                error = "Only the saved conversation is available for this assignment."
                return
            }
            worker = WorkerChatTarget(task: task, statePath: portfolio.statePath)
        }
        guard select(worker) else {
            error = "Check the latest assignment and make sure the previous draft is saved."
            return
        }
    }
}

struct EarlierMessagesNotice: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("Recent messages only").font(.callout).foregroundStyle(.secondary)
                .accessibilityIdentifier("chat-history-truncated")
            AstraInfoButton("Earlier messages", detail: "The workspace retains earlier messages.")
        }
    }
}
