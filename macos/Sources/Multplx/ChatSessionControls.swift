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
        guard state == "uncertain", !isSettling else { return nil }
        if turnVerification == "exited_unconfirmed" {
            return "The provider exited without confirming Stop. Review possible changes before recovery."
        }
        if turnVerification == "unverified" {
            return (reason ?? "The turn is unconfirmed.") + " Check delivery and review pending actions. Recovery needs a verified exit."
        }
        return (reason ?? "Delivery is unconfirmed.") + " Check the previous turn before sending again."
    }
}

private struct SessionActions: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent
    let writable: Bool
    @Environment(Workspace.self) private var workspace: Workspace?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var replacement: NativeTarget?
    @State private var recovery: NativeTarget?
    @State private var resumeReview: AgentResume?
    @State private var operation: String?
    @State private var failure: String?

    private func perform(_ name: String, _ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        operation = name
        failure = nil
        Task {
            defer { operation = nil }
            do { try await action() }
            catch { failure = error.localizedDescription }
        }
    }

    private var warning: String? {
        if let problem = controller.problem { return problem }
        if let warning = agent.verificationWarning { return warning }
        if agent.state == "stopping" || (agent.isSettling && agent.paused) {
            return "Waiting for confirmation that this turn stopped."
        }
        if let blocker = agent.reportingBlocker { return blocker }
        if agent.paused { return agent.reason ?? "Queue paused" }
        if !controller.hasLiveSnapshot || !writable || agent.archived { return "Read-only conversation" }
        return agent.reason
    }

    var body: some View {
        let review = writable && workspace != nil ? controller.accountReview(for: agent.target) : nil
        HStack(spacing: 10) {
            let active = agent.isWorking || (agent.isSettling && !agent.paused && controller.hasLiveSnapshot)
            if ChatActivityIndicator.shouldShow(active: active,
                                                 primaryVisible: agent.target.taskID == "main", reduceMotion: reduceMotion) {
                ChatActivityIndicator()
            }
            VStack(alignment: .leading, spacing: 3) {
                if let warning {
                    Text(verbatim: warning).foregroundStyle(.orange)
                }
                if let operation {
                    Text(operation).accessibilityIdentifier("chat-operation-pending")
                } else if let failure {
                    Text(verbatim: failure).foregroundStyle(.orange)
                } else if let result = controller.outcome(for: agent, includeDelivery: false) {
                    Text(verbatim: result).foregroundStyle(.secondary)
                }
            }
            .font(.callout).lineLimit(3).textSelection(.enabled)
            Spacer(minLength: 0)
            if warning != nil || failure != nil || controller.outcome(for: agent, includeDelivery: false) != nil {
                AstraIconButton("Check delivery", icon: "refresh") {
                    perform("Checking delivery…") { await controller.refresh() }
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
            if writable && controller.canReplaceSession(agent.target) &&
                (review == nil || controller.snapshot?.providers.first(where: { $0.id == agent.provider })?.executionHold == .restoreSession) {
                Button("New session…") { replacement = agent.target }
                    .help("Keep this conversation and its queue while replacing the provider session.")
                    .accessibilityIdentifier("chat-replace-session")
            }
            if agent.offersRecovery && writable {
                Button("Recover conversation…") { recovery = agent.target }
                    .disabled(!controller.canReconcile(agent.target))
                    .accessibilityIdentifier("chat-recover")
            } else if agent.canInterrupt {
                Button {
                    perform("Stopping turn…") { try await controller.stop(agent.target) }
                } label: {
                    AstraLabel("Stop turn", icon: "stop")
                }
                .disabled(!writable || !controller.canDisplayStop(agent.target))
                .help("Stop this turn and pause this conversation’s queue. Other agents continue.")
                .accessibilityIdentifier("chat-stop")
            } else if review == nil && agent.canResumeQueue {
                let intent = AgentResume(agent.target, in: controller.snapshot)
                Button {
                    guard let intent else { return }
                    if intent.review != nil { resumeReview = intent }
                    else { perform("Resuming queue…") { try await controller.resume(intent.target, reviewed: intent) } }
                } label: {
                    AstraLabel("Resume queue", icon: "play")
                }
                .disabled(!writable || intent == nil || !controller.canManageQueue(agent.target))
                .accessibilityIdentifier("chat-resume")
            }
        }
        // Preserve the button row between Stop and the verified next action.
        .frame(minHeight: agent.isSettling ? 32 : nil)
        .disabled(operation != nil)
        .buttonStyle(AstraButtonStyle())
        .padding(.bottom, 8)
        .alert("Resume saved work?", isPresented: Binding(presenting: $resumeReview),
               presenting: resumeReview) { intent in
            Button("Resume queue") { perform("Resuming queue…") { try await controller.resume(intent.target, reviewed: intent) } }
                .disabled(!writable || intent != AgentResume(agent.target, in: controller.snapshot))
            Button("Cancel", role: .cancel) {}
        } message: { intent in
            Text(verbatim: intent.review ?? "")
        }
        .alert("Replace the saved session?", isPresented: Binding(presenting: $replacement),
               presenting: replacement) { target in
            Button("New session") { perform("Replacing session…") { try await controller.replaceSession(target) } }
                .disabled(!writable || target != agent.target || !controller.canReplaceSession(target))
                .accessibilityIdentifier("chat-confirm-replacement")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This conversation will stop using its previous provider session. The history stays on this Mac and will not be replayed. Messages stay paused for review with the original provider and account.")
        }
        .alert("Recover this conversation?", isPresented: Binding(presenting: $recovery),
               presenting: recovery) { target in
            Button("Verify and recover") { perform("Checking previous session…") { try await controller.reconcile(target) } }
                .disabled(!writable || target != agent.target || !controller.canReconcile(target))
                .accessibilityIdentifier("chat-confirm-recovery")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Multplx will check that the previous run of \(agent.name) has ended before closing its session. Earlier actions may have taken effect. Nothing will be approved or replayed. Drafts stay saved and the queue stays paused.")
        }
    }
}
