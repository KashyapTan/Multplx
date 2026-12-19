import SwiftUI

struct ChatSessionControls: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent
    let writable: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var recovery: NativeTarget?
    @State private var resumeReview: AgentResume?
    private var warning: String? {
        if let problem = controller.problem { return problem }
        if agent.state == "uncertain" { return agent.reason ?? "Turn unverified. Pending messages are held." }
        if agent.state == "stopping" { return "Waiting for confirmation that this turn stopped." }
        if agent.paused { return agent.reason ?? "Queue paused" }
        if !controller.hasLiveSnapshot || !writable || agent.archived { return "Read-only conversation" }
        return agent.reason
    }

    var body: some View {
        HStack(spacing: 10) {
            if ChatActivityIndicator.shouldShow(active: agent.isWorking,
                                                 primaryVisible: agent.target.taskID == "main", reduceMotion: reduceMotion) {
                ChatActivityIndicator()
            }
            VStack(alignment: .leading, spacing: 3) {
                if let warning {
                    Text(verbatim: warning).foregroundStyle(.orange)
                }
                if let result = controller.outcome(for: agent) {
                    Text(verbatim: result).foregroundStyle(.secondary)
                }
            }
            .font(.callout).lineLimit(3).textSelection(.enabled)
            Spacer(minLength: 0)
            if warning != nil || controller.outcome(for: agent) != nil {
                AstraIconButton("Check delivery", icon: "refresh") { Task { await controller.refresh() } }
                    .accessibilityIdentifier("chat-check-delivery")
            }
            if agent.state == "uncertain" && writable {
                Button("Recover conversation…") { recovery = agent.target }
                    .disabled(!controller.canReconcile(agent.target))
                    .accessibilityIdentifier("chat-recover")
            } else if agent.canInterrupt {
                Button {
                    Task { try? await controller.stop(agent.target) }
                } label: {
                    AstraLabel("Stop turn", icon: "stop")
                }
                .disabled(!writable || !controller.canManageQueue(agent.target))
                .help("Stop this turn and pause this conversation’s queue. Other agents continue.")
                .accessibilityIdentifier("chat-stop")
            } else if agent.canResumeQueue {
                let intent = AgentResume(agent.target, in: controller.snapshot)
                Button {
                    guard let intent else { return }
                    if intent.review != nil { resumeReview = intent }
                    else { Task { try? await controller.resume(intent.target, reviewed: intent) } }
                } label: {
                    AstraLabel("Resume queue", icon: "play")
                }
                .disabled(!writable || intent == nil || !controller.canManageQueue(agent.target))
                .accessibilityIdentifier("chat-resume")
            }
        }
        .buttonStyle(AstraButtonStyle())
        .padding(.bottom, 8)
        .alert("Resume saved work?", isPresented: Binding(presenting: $resumeReview),
               presenting: resumeReview) { intent in
            Button("Resume queue") { Task { try? await controller.resume(intent.target, reviewed: intent) } }
                .disabled(!writable || intent != AgentResume(agent.target, in: controller.snapshot))
            Button("Cancel", role: .cancel) {}
        } message: { intent in
            Text(verbatim: intent.review ?? "")
        }
        .alert("Recover this conversation?", isPresented: Binding(presenting: $recovery),
               presenting: recovery) { target in
            Button("Verify and recover") { Task { try? await controller.reconcile(target) } }
                .disabled(!writable || target != agent.target || !controller.canReconcile(target))
                .accessibilityIdentifier("chat-confirm-recovery")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Multplx will check that the previous run of \(agent.name) has ended before closing its session. Earlier actions may have taken effect. Nothing will be approved or replayed. Drafts stay saved and the queue stays paused.")
        }
    }
}
