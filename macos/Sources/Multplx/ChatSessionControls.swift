import SwiftUI

struct ChatSessionControls: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent
    let writable: Bool
    var body: some View {
        SessionActions(controller: controller, agent: agent, writable: writable)
            .id(ChatActionScope(agent.target))
    }
}

extension NativeAgent {
    var verificationWarning: String? {
        switch recoveryStatus {
        case .exited:
            "The provider stopped. Review any changes, then recover without repeating the request."
        case .exitedBeforeAcknowledgement:
            "The provider stopped without confirming receipt. Check for changes. Recovery won’t repeat the request."
        case .needsCheck:
            "The last result is unknown. Recovery will check whether it’s safe to continue."
        case .unavailable:
            "The last request may still be running. Check delivery before trying again."
        case nil:
            nil
        }
    }
}

private struct SessionActions: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent
    let writable: Bool
    @Environment(Workspace.self) private var workspace: Workspace?
    @State private var unavailableSession: NativeTarget?
    @State private var recovery: NativeTarget?
    @State private var resumeReview: AgentResume?
    @State private var operation: String?
    @State private var failure: String?

    private func perform(_ name: String, for target: NativeTarget? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        operation = name
        failure = nil
        Task {
            defer { operation = nil }
            do {
                if let target { try await controller.prepareChatAction(target) }
                try await action()
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private var warning: String? {
        if let problem = controller.problem { return problem }
        if agent.handoffPending { return "Handing off after the current turn stops…" }
        if let warning = agent.verificationWarning {
            guard writable, controller.hasLiveSnapshot, !agent.archived else {
                return "Read-only conversation. The last result is unknown."
            }
            if controller.hasPendingPermission(for: agent.target) {
                return "A permission request is still pending. Check delivery before continuing."
            }
            return warning
        }
        if (agent.state == "stopping" && !agent.continuingCursorConversation) || (agent.isSettling && agent.paused) {
            return "Waiting for confirmation that this turn stopped."
        }
        if let blocker = agent.reportingBlocker { return blocker }
        if agent.needsSessionRecovery == true && writable && !agent.archived {
            return agent.reason ?? "The provider session is unavailable. Try restoring the original installation and account first."
        }
        if agent.canResumeChat && agent.queue.isEmpty { return "Turn stopped. Resuming won’t send your draft." }
        if agent.paused { return agent.reason ?? "Queue paused" }
        if !controller.hasLiveSnapshot || !writable || agent.archived { return "Read-only conversation" }
        return agent.reason
    }

    var body: some View {
        let review = writable && workspace != nil ? controller.accountReview(for: agent.target) : nil
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                if let warning {
                    Text(verbatim: warning).foregroundStyle(.orange)
                        .lineLimit(agent.needsSessionRecovery == true || agent.recoveryStatus != nil ? nil : 3)
                }
                if let operation {
                    Text(operation).accessibilityIdentifier("chat-operation-pending")
                } else if let failure {
                    Text(verbatim: failure).foregroundStyle(.orange)
                } else if let result = controller.outcome(for: agent, includeDelivery: false) {
                    Text(verbatim: result).foregroundStyle(.secondary)
                }
            }
            .font(.astra(.callout)).lineLimit(3).textSelection(.enabled)
            Spacer(minLength: 0)
            if warning != nil || failure != nil || controller.actionFailed(for: agent) {
                let pausedWork = agent.hasPausedAssignment
                AstraIconButton(pausedWork ? "Refresh status" : "Check delivery", icon: "refresh") {
                    perform(pausedWork ? "Refreshing status…" : "Checking delivery…") { await controller.refresh() }
                }
                .accessibilityIdentifier("chat-check-delivery")
            }
            if let review, let workspace {
                let installation = controller.snapshot?.providers.first { $0.id == review.rawValue }?.executionHold?.installationHold == true
                Button(installation ? "Review installation" : "Review \(review.displayName) account") {
                    guard controller.accountReview(for: agent.target) == review else { return }
                    workspace.sheet = .accountReview(review)
                }
                .help("Open Models & accounts to review \(review.packageName). Messages stay paused.")
                .accessibilityIdentifier("chat-review-account-\(review.rawValue)")
            }
            if writable && controller.canDisplayReplacement(agent.target) {
                Button("New provider session…") { unavailableSession = agent.target }
                    .help("Keep this conversation and its queue if the original provider session cannot be restored.")
                    .accessibilityIdentifier("chat-new-provider-session")
            }
            if agent.offersRecovery && writable && controller.hasLiveSnapshot &&
                !controller.hasPendingPermission(for: agent.target) {
                Button("Recover Conversation…") { recovery = agent.target }
                    .fixedSize()
                    .help("Check the previous run and keep queued messages paused. No request will be repeated.")
                    .disabled(!controller.canDisplayRecovery(agent.target))
                    .accessibilityIdentifier("chat-recover")
            } else if review == nil && agent.canResumeQueue {
                let intent = AgentResume(agent.target, in: controller.snapshot)
                Button {
                    guard let intent else { return }
                    if intent.review != nil { resumeReview = intent }
                    else {
                        perform(intent.chatOnly ? "Resuming chat…" : "Resuming queue…", for: intent.target) {
                            try await controller.resume(intent.target, reviewed: intent)
                        }
                    }
                } label: {
                    AstraLabel(intent?.chatOnly == true ? "Resume chat" : "Resume queue", icon: "play")
                }
                .disabled(!writable || intent == nil || !controller.canDisplayQueueManagement(agent.target))
                .accessibilityIdentifier("chat-resume")
            }
        }
        // Preserve the button row between Stop and the verified next action.
        .frame(minHeight: agent.isSettling ? 32 : nil)
        .disabled(operation != nil)
        .buttonStyle(AstraButtonStyle())
        .padding(.bottom, 8)
        .astraAlert("Resume saved work?", isPresented: Binding(presenting: $resumeReview),
               presenting: resumeReview) { intent in
            Button("Resume queue") { perform("Resuming queue…", for: intent.target) { try await controller.resume(intent.target, reviewed: intent) } }
                .disabled(!writable || intent != AgentResume(agent.target, in: controller.snapshot))
            Button("Cancel", role: .cancel) {}
        } message: { intent in
            Text(verbatim: intent.review ?? "")
        }
        .astraAlert("Use a new provider session?", isPresented: Binding(presenting: $unavailableSession),
               presenting: unavailableSession) { target in
            Button("Use new provider session") {
                perform("Closing unavailable session…", for: target) { try await controller.replaceSession(target) }
            }
            .disabled(!writable || target != agent.target || !controller.canDisplayReplacement(target))
            .accessibilityIdentifier("chat-confirm-new-provider-session")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Only continue if you can’t restore the original session. This chat will use a fresh session with the same provider and account. History stays on this Mac and won’t be replayed. Queued messages stay paused for review.")
        }
        .astraAlert("Recover this conversation?", isPresented: Binding(presenting: $recovery),
               presenting: recovery) { target in
            Button("Verify and recover") { perform("Checking previous session…", for: target) { try await controller.reconcile(target) } }
                .disabled(!writable || target != agent.target || !controller.canDisplayRecovery(target))
                .accessibilityIdentifier("chat-confirm-recovery")
            Button("Cancel", role: .cancel) {}
        } message: { target in
            let title = workspace?.store.snapshot?.tasks.first {
                $0.nativeTarget == target && $0.threadSuffix != nil
            }?.threadTitle ?? agent.name
            Text("Multplx will check that \(title) has stopped. Earlier actions may have taken effect. Recovery keeps your history and drafts, leaves queued messages paused and never approves or repeats a request.")
        }
    }
}
