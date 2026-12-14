import SwiftUI

struct ChatSessionControls: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent
    let writable: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var warning: String? {
        if let problem = controller.problem { return problem }
        if agent.state == "uncertain" { return agent.reason ?? "Turn unverified. Pending messages are held." }
        if agent.state == "stopping" { return "Waiting for confirmation that this turn stopped." }
        if agent.paused { return agent.reason ?? "Queue paused" }
        if !controller.isReady || !writable || agent.archived { return "Read-only conversation" }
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
                Button("Check delivery") { Task { await controller.refresh() } }
                    .accessibilityIdentifier("chat-check-delivery")
            }
            if agent.canInterrupt {
                Button("Stop turn") { Task { try? await controller.stop(agent.target) } }
                    .disabled(!writable || !controller.canManageQueue(agent.target))
                    .help("Stop this turn and pause this conversation’s queue. Other agents continue.")
                    .accessibilityIdentifier("chat-stop")
            } else if agent.canResumeQueue {
                Button("Resume queue") { Task { try? await controller.resume(agent.target) } }
                    .disabled(!writable || !controller.canManageQueue(agent.target))
                    .accessibilityIdentifier("chat-resume")
            }
        }
        .buttonStyle(AstraButtonStyle())
        .padding(.bottom, 8)
    }
}
