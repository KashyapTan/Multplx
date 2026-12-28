import SwiftUI

extension NativeQuestion {
    var isCodexInput: Bool { kind == "permission" && id.hasPrefix("codex-input.") }
    var isCodexMCPScope: Bool { isCodexInput && id.hasPrefix("codex-input.mcp-scope.") }
}

/// Only Inbox decisions have a pinned event. A Chat reply uses the exact
/// prompt from the current conversation without depending on the Inbox page.
@MainActor struct InboxReview {
    let selection: InboxSelection
    let feed: NativeEventFeed

    func accepts(_ question: NativeQuestion) -> Bool {
        guard selection.question == question, let row = selection.current(in: feed),
              row.target == selection.event.target, feed.matchesPinnedRecipient(row) else { return false }
        return feed.question(for: row) == question
    }
}

/// A delivery check belongs to the exact question across Chat, Inbox and
/// agent sheets. Closing one surface must not expose a second send button.
@MainActor @Observable final class InboxDecisionState {
    enum MCPScope: String { case once, session }

    enum Intent {
        case answer(String)
        case permission(Bool)
        case prompt(String)
        case mcpScope(MCPScope)
    }

    enum Phase: Equatable {
        case sending
        case failed(String)
        case check(String)
    }

    private var phases: [NativeQuestion.ChatIdentity: Phase] = [:]
    private var accepted = Set<NativeQuestion.ChatIdentity>()

    func phase(_ question: NativeQuestion) -> Phase? { phases[question.chatIdentity] }

    func canRespond(_ question: NativeQuestion, via controller: ChatController) -> Bool {
        controller.canManageQueue(question.target) && canDisplayResponse(question, via: controller)
    }

    func canDisplayResponse(_ question: NativeQuestion, via controller: ChatController) -> Bool {
        switch phase(question) {
        case .sending, .check: return false
        case .failed, nil: break
        }
        guard controller.canDisplayQueueManagement(question.target),
              controller.snapshot?.actionable(question) == true else { return false }
        switch question.kind {
        case "permission": return controller.hasPendingPrompt(question)
        case "question": return true
        default: return false
        }
    }

    func respond(_ intent: Intent, for question: NativeQuestion, via controller: ChatController, review: InboxReview?) {
        // Never defer a click made on an unvalidated page for a later cursor.
        guard validate(question, via: controller, review: review) else { return }
        Task { await submit(intent, for: question, via: controller, review: review) }
    }

    private func validate(_ question: NativeQuestion, via controller: ChatController, review: InboxReview?) -> Bool {
        if canRespond(question, via: controller), review?.accepts(question) != false { return true }
        if canDisplayResponse(question, via: controller) {
            phases[question.chatIdentity] = .failed("Activity is updating. Check the request and try again.")
        }
        return false
    }

    @discardableResult
    func submit(_ intent: Intent, for question: NativeQuestion, via controller: ChatController,
                review: InboxReview? = nil) async -> Bool {
        guard validate(question, via: controller, review: review) else { return false }
        let key = question.chatIdentity
        do {
            switch (intent, question.kind) {
            case (.answer(let text), "question") where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                phases[key] = .sending
                try await controller.answer(question, text: text)
            case (.mcpScope(let scope), "permission") where question.isCodexMCPScope:
                phases[key] = .sending
                try await controller.answerPrompt(question, text: scope.rawValue)
            case (.prompt(let text), "permission") where question.isCodexInput && !question.isCodexMCPScope:
                phases[key] = .sending
                try await controller.answerPrompt(question, text: text)
            case (.permission(let allow), "permission"):
                phases[key] = .sending
                try await controller.decide(question, allow: allow)
            default: return false
            }
            // Permission responses can be submitted before provider settlement.
            if controller.snapshot?.chatQuestions.contains(question) == true {
                accepted.insert(key)
                phases[key] = .check("Response submitted. Waiting for the workspace to confirm.")
            } else {
                phases[key] = nil
            }
            return true
        } catch {
            phases[key] = (error as? ChatFailure)?.isDeliveryUnconfirmed == true
                ? .check(error.localizedDescription) : .failed(error.localizedDescription)
            return false
        }
    }

    func reconcile(_ question: NativeQuestion, via controller: ChatController) async {
        guard case .check = phase(question) else { return }
        await controller.refresh()
        let key = question.chatIdentity
        guard controller.isReady, case .check = phase(question) else { return }
        // Rechecking a successful receipt cannot expose a second submission
        // while a provider is still settling the first one.
        if accepted.contains(key), controller.snapshot?.chatQuestions.contains(question) == true { return }
        accepted.remove(key)
        phases[key] = nil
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
            AstraIconButton("Check delivery", icon: "refresh") {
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
    var review: InboxReview?

    var body: some View {
        if question.kind == "permission" {
            VStack(alignment: .leading, spacing: 10) {
                InboxResponseStatus(question: question, controller: controller)
                Group {
                    if controller.agent(for: question.target)?.sideSourceUnavailable == true {
                        decline
                    } else if question.isCodexMCPScope {
                        ViewThatFits(in: .horizontal) {
                            HStack { scopeActions }
                            VStack(alignment: .leading, spacing: 8) { scopeActions }
                        }
                    } else {
                        HStack {
                            if review == nil { decline }
                            if question.isCodexInput {
                                CodexInputEditor(question: question, controller: controller, review: review)
                                    .id(question.chatIdentity)
                            } else {
                                Button("Allow") { respond(true) }
                                    .buttonStyle(AstraButtonStyle(primary: review != nil))
                                    .accessibilityIdentifier("chat-allow")
                            }
                            if review != nil { decline }
                        }
                    }
                }
                .buttonStyle(AstraButtonStyle())
                .disabled(!controller.inboxDecisions.canDisplayResponse(question, via: controller))
            }
            .font(.astra(.body))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("orbit-inbox-permission")
        }
    }

    @ViewBuilder private var scopeActions: some View {
        if review == nil { decline }
        Button("Allow once") { grant(.once) }.accessibilityIdentifier("chat-allow")
        Button("Allow for session") { grant(.session) }.accessibilityIdentifier("chat-allow-session")
        if review != nil { decline }
    }

    private var decline: some View {
        Button("Decline") { respond(false) }.accessibilityIdentifier("chat-decline")
    }

    private func grant(_ scope: InboxDecisionState.MCPScope) {
        controller.inboxDecisions.respond(.mcpScope(scope), for: question, via: controller, review: review)
    }

    private func respond(_ allow: Bool) {
        controller.inboxDecisions.respond(.permission(allow), for: question, via: controller, review: review)
    }
}

/// A draft belongs only to this live request. Never copy it to saved chat drafts.
private struct CodexInputEditor: View {
    let question: NativeQuestion
    @ObservedObject var controller: ChatController
    let review: InboxReview?
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Your answer", text: $draft, axis: .vertical)
                .font(.astra(.body)).lineLimit(1...6).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("codex-input-field")
            Text("Never enter passwords, tokens or other credentials.")
                .font(.astra(.caption)).foregroundStyle(.secondary)
            if draft.utf8.count > 2048 {
                Text("Shorten your answer to 2,048 bytes or fewer.").foregroundStyle(.orange)
            }
            Button("Submit answer") {
                controller.inboxDecisions.respond(.prompt(draft), for: question, via: controller, review: review)
            }
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.utf8.count > 2048
                      || !controller.inboxDecisions.canDisplayResponse(question, via: controller))
            .accessibilityIdentifier("codex-input-submit")
        }
    }
}

struct OrbitInboxReply: View {
    let question: NativeQuestion
    @ObservedObject var controller: ChatController
    var review: InboxReview?
    @State private var draft = ""

    var body: some View {
        if question.kind == "question" {
            // Keep the draft editable while the feed catches up. A transient
            // cursor change must never enqueue a deferred Answer action.
            let ready = controller.inboxDecisions.canDisplayResponse(question, via: controller)
            VStack(alignment: .leading, spacing: 10) {
                InboxResponseStatus(question: question, controller: controller)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(AstraStringItem.rows(question.choices).enumerated()), id: \.element) { index, item in
                        let choice = item.text
                        Button { setDraft(choice) } label: {
                            HStack {
                                AstraIcon(draft == choice ? "circle-dot" : "circle", size: 15)
                                Text(verbatim: choice).multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .buttonStyle(.plain)
                        .astraSelection(draft == choice)
                        .accessibilityAddTraits(draft == choice ? .isSelected : [])
                        .accessibilityIdentifier("chat-choice-\(index)")
                    }
                    HStack(alignment: .bottom) {
                        TextField(question.choices.isEmpty ? "Write a reply…" : "Choose or type an answer",
                                  text: Binding(get: { draft }, set: { setDraft($0) }), axis: .vertical)
                            .font(.astra(.body)).lineLimit(1...6).textFieldStyle(.roundedBorder)
                            // Match the reply button on one line. Taller drafts
                            // still grow upward with the action at the bottom.
                            .frame(minHeight: 32)
                            .accessibilityIdentifier("chat-answer-field")
                        Button(review == nil ? "Answer" : "Reply") {
                            controller.inboxDecisions.respond(.answer(draft), for: question,
                                                             via: controller, review: review)
                        }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .disabled(!ready || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("chat-answer")
                    }
                }
                .disabled(!controller.inboxDecisions.canDisplayResponse(question, via: controller))
            }
            .onChange(of: question.chatIdentity, initial: true) { _, _ in draft = controller.replyDraft(for: question) }
            .font(.astra(.body))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("orbit-inbox-answer")
        }
    }

    private func setDraft(_ text: String) {
        draft = text
        controller.saveReplyDraft(text, for: question)
    }
}
