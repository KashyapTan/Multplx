import SwiftUI

extension NativeQuestion {
    struct ChatIdentity: Hashable {
        let target: NativeTarget
        let id: String
    }
    var chatIdentity: ChatIdentity { .init(target: target, id: id) }
}

struct ChatPromptView: View {
    let question: NativeQuestion
    let agent: NativeAgent
    @ObservedObject var controller: ChatController
    @State private var answer = ""
    @State private var error: String?
    @State private var uncertain = false

    var body: some View {
        if question.status == "uncertain" || question.target != agent.target {
            HistoricalChatRequest(question: question, agent: agent)
        } else {
            currentRequest
        }
    }

    private var currentRequest: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(agent.name) · \(agent.provider.capitalized) · Brief \(question.target.revision)")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(verbatim: question.text)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(verbatim: error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
            }
            if question.status != "pending" || uncertain {
                HStack {
                    Text(uncertain ? "Delivery unconfirmed" : question.status.capitalized)
                    Button("Check delivery") {
                        Task {
                            await controller.refresh()
                            if controller.isReady && controller.snapshot?.questions.contains(question) == true {
                                uncertain = false
                                error = nil
                            }
                        }
                    }
                }
            } else {
                controls.disabled(!controller.canManageQueue(question.target))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .astraCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-prompt")
        .onAppear { answer = controller.replyDraft(for: question) }
        .onChange(of: answer) { _, text in controller.saveReplyDraft(text, for: question) }
    }

    @ViewBuilder private var controls: some View {
        if question.kind == "permission" {
            HStack {
                Button("Decline") { submit { try await controller.decide(question, allow: false) } }
                    .accessibilityIdentifier("chat-decline")
                Button("Allow") { submit { try await controller.decide(question, allow: true) } }
                    .accessibilityIdentifier("chat-allow")
            }
            .buttonStyle(AstraButtonStyle())
        } else {
            HStack {
                TextField("Your answer", text: $answer, axis: .vertical)
                    .lineLimit(1...5).accessibilityIdentifier("chat-answer-field")
                Button("Answer") { submit { try await controller.answer(question, text: answer) } }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("chat-answer")
            }
        }
    }

    private func submit(_ operation: @escaping @MainActor () async throws -> Void) {
        error = nil
        Task {
            do { try await operation() }
            catch {
                self.error = error.localizedDescription
                uncertain = (error as? ChatFailure)?.isDeliveryUnconfirmed == true
            }
        }
    }
}

/// Historical requests have no reference to the controller and no writable
/// controls. Render text literally, including any provider-supplied markup.
struct HistoricalChatRequest: View {
    let question: NativeQuestion
    let agent: NativeAgent

    var body: some View {
        let target = question.target
        VStack(alignment: .leading, spacing: 8) {
            AstraLabel(question.kind == "permission" ? "Unverified permission request" : "Unverified question",
                       icon: "circle-alert").foregroundStyle(.orange)
            Text(verbatim: "\(agent.name) · Brief \(target.revision) · Request \(question.id)")
                .font(.caption.weight(.medium))
            Text(verbatim: question.text)
                .fixedSize(horizontal: false, vertical: true)
            Text("This request is read-only. Its outcome is unknown.")
                .font(.callout).foregroundStyle(.secondary)
            DisclosureGroup("Original request details") {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    identity("Workspace", target.homeID)
                    identity("Conversation", target.conversationID)
                    identity("Task", target.taskID)
                    identity("Attempt", target.attemptID)
                    identity("Generation", String(target.generation))
                    identity("Owner", target.ownerID)
                    identity("Epoch", String(target.epoch))
                    identity("Execution", target.executionID)
                    identity("Session", target.sessionID)
                    identity("Turn", target.turnID)
                }
                .font(.caption).padding(.vertical, 6)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .astraCard()
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-historical-request")
    }

    private func identity(_ label: String, _ value: String?) -> some View {
        GridRow {
            Text(verbatim: label).foregroundStyle(.secondary)
            Text(verbatim: value ?? "Unavailable").fixedSize(horizontal: false, vertical: true)
        }
    }
}
