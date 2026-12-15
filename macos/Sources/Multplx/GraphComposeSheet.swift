import SwiftUI

/// Reuse Chat's selected conversation and per-recipient drafts. A task that
/// disappears while open never falls back to the main conversation.
struct GraphComposeSheet: View {
    let request: GraphComposeRequest
    let workspaceHome: String
    let onSend: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    @EnvironmentObject private var controller: ChatController
    @Environment(\.dismiss) private var dismiss
    @Environment(NativeHostStore.self) private var host

    var body: some View {
        if request.mode == .task {
            TaskCreationSheet()
        } else {
            VStack(spacing: 14) {
                HStack {
                    Text(verbatim: request.title).font(.headline)
                        .accessibilityLabel("Recipient").accessibilityValue("To \(request.title)")
                        .accessibilityIdentifier("graph-message-recipient")
                    Spacer()
                    WorkspaceToolbarButton(symbol: "x", label: "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                Divider()
                if let agent {
                    NativeChatConversation(controller: controller, agent: agent,
                                           writable: host.isReady && agent.allowsConversation)
                } else {
                    ContentUnavailableView("Conversation changed", systemImage: "bubble.left",
                        description: Text("Reopen the agent to see the current assignment."))
                }
            }
            .padding(20).readerFrame().astraPanel()
        }
    }

    private var agent: NativeAgent? {
        guard host.home.path == workspaceHome else { return nil }
        switch request.recipient {
        case .orchestrator: return controller.main
        case .managedTask(let task):
            guard let target = task.nativeTarget, let current = controller.agent(for: target),
                  target.belongsToAssignment(current.target), target.ownerID == current.target.ownerID,
                  target.epoch == current.target.epoch, task.provider == current.provider else { return nil }
            return current
        }
    }
}
