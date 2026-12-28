import SwiftUI

/// Retiring a worker removes its composer. Read only ordinary drafts for
/// this assignment, never held edits, delivery attempts or prior revisions.
struct ReadOnlyChatDraft: Identifiable, Equatable {
    let id: ObjectIdentifier
    let text: String
    let hasAttachments: Bool
    private let session: String?

    @MainActor static func saved(for agent: NativeAgent, in controller: ChatController) -> [Self] {
        guard let state = controller.snapshot, state.ownerID == agent.target.ownerID,
              state.validSessionDirectory, controller.agent(for: agent.target) == agent else { return [] }
        let drafts = controller.drafts.drafts(for: agent.target)
        return ([drafts.draft] + drafts.alternates).compactMap { input in
            guard !input.busy, input.deliveryID == nil, !input.text.isEmpty else { return nil }
            return Self(id: ObjectIdentifier(input), text: input.text,
                        hasAttachments: input.missingAttachment || !input.attachments.isEmpty || !input.chatReferences.isEmpty,
                        session: state.workspaceSessionID)
        }
    }

    @MainActor func copy(for agent: NativeAgent, in controller: ChatController, to board: NSPasteboard) -> Bool {
        // A session change or an edit can overtake a press on the outgoing view.
        guard Self.saved(for: agent, in: controller).contains(self) else { return false }
        board.clearContents()
        return board.setString(text, forType: .string)
    }
}

struct ReadOnlyChatDraftRow: View {
    let draft: ReadOnlyChatDraft
    let copy: () -> Bool
    @Environment(\.chatTextSize) private var textSize
    @State private var copied: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Unsent draft").font(.astra(.headline))
                Spacer()
                Button(copied == true ? "Copied" : "Copy draft") { copied = copy() }
                    .buttonStyle(AstraButtonStyle())
                    .help("Copy the full draft text")
                    .accessibilityIdentifier("chat-copy-draft")
            }
            AgentDisclosure(text: draft.text, subject: "draft").font(.astra(size: textSize))
            if draft.hasAttachments {
                Text("Copy includes text only.").font(.astra(.callout)).foregroundStyle(.secondary)
            }
            if copied == false {
                Text("Couldn’t copy this draft.").font(.astra(.callout)).foregroundStyle(.orange)
            }
        }
        .padding(12).astraCard()
        .onChange(of: draft) { copied = nil }
    }
}
