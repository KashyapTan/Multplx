import SwiftUI

struct GraphInspector: View {
    let node: GraphNode
    let isReadOnly: Bool
    let submitted: Set<GraphQuestionIdentity>
    let onClose: () -> Void
    let onFocus: () -> Void
    let onCompose: (GraphComposeMode) -> Void
    let onAnswer: (PortfolioAttention, String) async throws -> Void
    let onOpenTask: ((String) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(node.role, systemImage: node.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(action: onFocus) {
                    Image(systemName: "location.viewfinder")
                }
                .help("Center this agent")
                .accessibilityLabel("Center this agent")
                Button(action: onClose) { Image(systemName: "xmark") }
                    .help("Close details")
                    .accessibilityLabel("Close details")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(node.title)
                            .font(.system(size: 21, weight: .semibold))
                            .textSelection(.enabled)
                            .layoutPriority(1)
                        Label(node.statusLabel, systemImage: node.status.symbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    if !isReadOnly {
                        if node.chatRecipient != nil {
                            HStack {
                                Button("Message") { onCompose(.message) }
                                    .accessibilityIdentifier("graph-agent-message")
                                    .accessibilityLabel("Message \(node.title)")
                                if node.isRoot { Button("New task") { onCompose(.task) } }
                            }
                        } else if node.native != nil || node.task != nil {
                            Label("No direct message connection", systemImage: "bubble.left")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(node.attention) { item in
                        if item.kind == .question {
                            let identity = GraphQuestionIdentity(item)
                            GraphInlineAnswer(
                                item: item, isReadOnly: isReadOnly, submitted: submitted.contains(identity), onAnswer: onAnswer
                            )
                            .id(identity)
                        } else if let url = item.url {
                            Link(destination: url) { Label("Review pull request", systemImage: "arrow.up.right") }
                                .font(.system(size: 12, weight: .semibold))
                        }
                    }

                    if let task = node.task {
                        if let summary = task.summary, !summary.isEmpty, summary != task.title {
                            Text(summary).font(.system(size: 12)).lineSpacing(3).textSelection(.enabled)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 10) {
                            if task.project.id != "unassigned" { fact("Project", task.project.name) }
                            if let provider = task.provider { fact("Provider", GraphModel.display(provider)) }
                            if let workflow = task.workflowName { fact("Workflow", workflow) }
                            if let stage = task.workflowStage { fact("Stage", stage) }
                            if let revision = task.briefRevision { fact("Brief", "Revision \(revision)") }
                            fact("Task", task.taskID)
                        }
                        if let onOpenTask {
                            Button { onOpenTask(task.id) } label: {
                                Label("Open task details", systemImage: "arrow.right")
                            }
                        }
                    } else if let child = node.native {
                        Divider()
                        VStack(alignment: .leading, spacing: 10) {
                            if let provider = child.provider { fact("Provider", GraphModel.display(provider)) }
                            fact("Session", child.childID)
                            if let attempt = child.attemptID { fact("Parent attempt", attempt) }
                        }
                    } else if let primary = node.primary {
                        if let reason = primary.reason, !reason.isEmpty {
                            Text(reason).font(.system(size: 12)).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 10) {
                            if let provider = primary.provider { fact("Provider", GraphModel.display(provider)) }
                            fact("Workspace", primary.home)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }
        }
        .background(.background)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 79, alignment: .leading)
            Text(value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11))
    }
}

private struct GraphInlineAnswer: View {
    @State private var consoleDraft: ConsoleDraft?
    let item: PortfolioAttention
    let isReadOnly: Bool
    let submitted: Bool
    let onAnswer: (PortfolioAttention, String) async throws -> Void

    @State private var draft = ""
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Answer needed", systemImage: "bubble.left")
                .font(.system(size: 11, weight: .semibold))
            Text(item.text)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if submitted {
                Label("Sent to orchestrator", systemImage: "checkmark.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            } else if !isReadOnly {
                GraphTextInput(text: $draft, placeholder: "Write an answer…")
                    .frame(height: 72)
                    .disabled(sending)

                if let error { Text(error).font(.caption).textSelection(.enabled) }

                HStack {
                    Spacer()
                    if sending { ProgressView().controlSize(.small) }
                    Button("Send answer", action: send)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.12), lineWidth: 1) }
        .consoleDraft($consoleDraft)
    }

    private func send() {
        let answer = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, !sending else { return }
        sending = true
        error = nil
        Task { @MainActor in
            defer { sending = false }
            do {
                try await onAnswer(item, answer)
                draft = ""
            } catch {
                consoleDraft = error as? ConsoleDraft
                self.error = error.localizedDescription
            }
        }
    }
}

enum GraphComposeMode {
    case message, task
    var title: String { self == .task ? "New task" : "New message" }
    var placeholder: String { self == .task ? "Describe the task…" : "Write a message…" }

    func message(for draft: String) -> String {
        switch self {
        case .message: draft
        case .task: "Please start a new task for this request.\n\n\(draft)"
        }
    }
}

struct GraphComposeRequest: Identifiable {
    let id = UUID()
    let mode: GraphComposeMode
    let recipient: ChatRecipient
    let title: String
    let symbol: String
}

struct GraphComposeSheet: View {
    let request: GraphComposeRequest
    let workspaceHome: String
    let onSend: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    @EnvironmentObject private var controller: ChatController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: request.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 42, height: 42)
                    .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.mode.title).font(.title2.weight(.semibold))
                    Text("To \(request.title)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("graph-message-recipient")
                }
            }
            MessageComposer(
                placeholder: request.mode.placeholder, editorID: "graph-composer",
                sendLabel: "Send to \(request.title)", editorHeight: 125, focusOnAppear: true,
                slash: controller.home?.path == workspaceHome ? controller.slashContext(for: request.recipient) : nil,
                onCancel: { dismiss() }, onSent: { dismiss() }
            ) { text, attachments in
                try await onSend(request.mode.message(for: text), request.recipient, attachments)
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }
}

private struct GraphTextInput: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 12))
            .scrollContentBackground(.hidden)
            .padding(5)
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 10)
                        .padding(.top, 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.16), lineWidth: 1).allowsHitTesting(false) }
            .accessibilityLabel(placeholder)
    }
}
