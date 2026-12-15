import SwiftUI

/// A delivery check belongs to the exact question across Chat, Inbox and
/// agent sheets. Closing one surface must not expose a second send button.
@MainActor @Observable final class InboxDecisionState {
    enum Intent {
        case answer(String)
        case permission(Bool)
    }

    enum Phase: Equatable {
        case sending
        case failed(String)
        case check(String)
    }

    private var phases: [NativeQuestion.ChatIdentity: Phase] = [:]

    func phase(_ question: NativeQuestion) -> Phase? { phases[question.chatIdentity] }

    func canRespond(_ question: NativeQuestion, via controller: ChatController) -> Bool {
        switch phase(question) {
        case .sending, .check: return false
        case .failed, nil: break
        }
        guard question.status == "pending", !question.id.isEmpty,
              controller.canManageQueue(question.target),
              controller.snapshot?.questions.filter({
                  $0.id == question.id && $0.target == question.target
              }) == [question] else { return false }
        switch question.kind {
        case "permission": return controller.pendingPrompts.contains(question)
        case "question": return true
        default: return false
        }
    }

    func submit(_ intent: Intent, for question: NativeQuestion, via controller: ChatController) async {
        guard canRespond(question, via: controller) else { return }
        let key = question.chatIdentity
        do {
            switch (intent, question.kind) {
            case (.answer(let text), "question") where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                phases[key] = .sending
                try await controller.answer(question, text: text)
            case (.permission(let allow), "permission"):
                phases[key] = .sending
                try await controller.decide(question, allow: allow)
            default: return
            }
            // Permission responses can be submitted before provider settlement.
            phases[key] = controller.snapshot?.questions.contains(question) == true
                ? .check("Response submitted. Waiting for the workspace to confirm.") : nil
        } catch {
            phases[key] = (error as? ChatFailure)?.isDeliveryUnconfirmed == true
                ? .check(error.localizedDescription) : .failed(error.localizedDescription)
        }
    }

    func reconcile(_ question: NativeQuestion, via controller: ChatController) async {
        guard case .check = phase(question) else { return }
        await controller.refresh()
        if controller.isReady { phases[question.chatIdentity] = nil }
    }
}

private struct InboxResponseStatus: View {
    let question: NativeQuestion
    @ObservedObject var controller: ChatController

    var body: some View {
        switch controller.inboxDecisions.phase(question) {
        case .sending: ProgressView("Submitting…").controlSize(.small)
        case .failed(let reason): Text(verbatim: reason).foregroundStyle(.orange).textSelection(.enabled)
        case .check(let reason):
            Text(verbatim: reason).textSelection(.enabled)
            Button("Check delivery") {
                Task { await controller.inboxDecisions.reconcile(question, via: controller) }
            }
        case nil: EmptyView()
        }
    }
}

/// The caller presents the complete, verbatim operation and scope above these
/// controls. Neither button is a default action, including when Return is pressed.
struct OrbitInboxPermission: View {
    let question: NativeQuestion
    @ObservedObject var controller: ChatController

    var body: some View {
        if question.kind == "permission" {
            VStack(alignment: .leading, spacing: 10) {
                InboxResponseStatus(question: question, controller: controller)
                HStack {
                    Button("Decline") { respond(false) }.accessibilityIdentifier("chat-decline")
                    Button("Allow") { respond(true) }.accessibilityIdentifier("chat-allow")
                }
                .buttonStyle(AstraButtonStyle())
                .disabled(!controller.inboxDecisions.canRespond(question, via: controller))
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("orbit-inbox-permission")
        }
    }

    private func respond(_ allow: Bool) {
        Task { await controller.inboxDecisions.submit(.permission(allow), for: question, via: controller) }
    }
}

struct OrbitInboxReply: View {
    let question: NativeQuestion
    @ObservedObject var controller: ChatController
    @State private var draft = ""

    var body: some View {
        if question.kind == "question" {
            VStack(alignment: .leading, spacing: 10) {
                InboxResponseStatus(question: question, controller: controller)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(question.choices.indices, id: \.self) { index in
                        let choice = question.choices[index]
                        Button { setDraft(choice) } label: {
                            HStack {
                                Image(systemName: draft == choice ? "circle.inset.filled" : "circle")
                                Text(verbatim: choice).multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(draft == choice ? .isSelected : [])
                        .accessibilityIdentifier("chat-choice-\(index)")
                    }
                    HStack(alignment: .bottom) {
                        TextField(question.choices.isEmpty ? "Your answer" : "Choose or write your own answer",
                                  text: Binding(get: { draft }, set: { setDraft($0) }), axis: .vertical)
                            .lineLimit(1...6).textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("chat-answer-field")
                        Button("Answer") {
                            let answer = draft
                            Task { await controller.inboxDecisions.submit(.answer(answer), for: question, via: controller) }
                        }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("chat-answer")
                    }
                }
                .disabled(!controller.inboxDecisions.canRespond(question, via: controller))
            }
            .onChange(of: question.chatIdentity, initial: true) { _, _ in draft = controller.replyDraft(for: question) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("orbit-inbox-answer")
        }
    }

    private func setDraft(_ text: String) {
        draft = text
        controller.saveReplyDraft(text, for: question)
    }
}
