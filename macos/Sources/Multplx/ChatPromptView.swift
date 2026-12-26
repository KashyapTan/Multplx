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
                .font(.astra(.caption, weight: .medium)).foregroundStyle(.secondary)
            PermissionRequestText(text: question.text, review: CodexPermissionReview(question, provider: agent.provider))
            if let reason = question.answerBlocker(for: agent) {
                Text(verbatim: reason).foregroundStyle(.secondary).textSelection(.enabled)
            } else if question.status != "pending" {
                HStack {
                    Text(verbatim: question.status.capitalized)
                    AstraIconButton("Check delivery", icon: "refresh") { Task { await controller.refresh() } }
                }
            } else if question.kind == "permission" {
                OrbitInboxPermission(question: question, controller: controller)
                    .disabled(!controller.canDisplayQueueManagement(question.target))
            } else if question.kind == "question" {
                OrbitInboxReply(question: question, controller: controller)
                    .disabled(!controller.canDisplayQueueManagement(question.target))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .astraCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-prompt")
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
                .font(.astra(.caption, weight: .medium))
            PermissionRequestText(text: question.text, review: CodexPermissionReview(question, provider: agent.provider))
            Text("This request is read-only. Its outcome is unknown.")
                .font(.astra(.callout)).foregroundStyle(.secondary)
            AstraDisclosure("Original request details") {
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
                .font(.astra(.caption)).padding(.vertical, 6)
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
