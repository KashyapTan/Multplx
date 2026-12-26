import Foundation
import Testing
@testable import Multplx

@MainActor
struct ConversationDraftSessionTests {
    private func snapshot(_ conversation: String) throws -> NativeHostSnapshot {
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1,
                                  conversationID: conversation, taskID: "main", attemptID: "a",
                                  generation: 1, revision: 1, executionID: "e", sessionID: nil, turnID: nil)
        let main = NativeAgent(target: target, name: "Orchestrator", role: "orchestrator", provider: "codex", state: "idle")
        var state = ChatFixture.projection([main])
        state.workspaceSessionID = conversation
        state.workspaceSessions = ["main", "fresh"].map {
            NativeWorkspaceSession(id: $0, title: "Conversation", updatedAtMs: 123, activeCount: 0, pendingCount: 0)
        }
        try state.validate()
        return state
    }

    @Test func startupPinsTheFirstSessionBeforeItsComposerAppears() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try snapshot("fresh")
        let second = try snapshot("main")
        let shelf = ChatDraftShelf(directory: directory)
        shelf.drafts(for: nil).draft.text = "Typed while connecting"
        let worker = ChatFixture.agent("worker")
        #expect(shelf.drafts(for: worker.target).draft.text.isEmpty)
        shelf.reconcile(first)
        shelf.reconcile(second)
        let other = shelf.drafts(for: second.main?.target)
        #expect(other.draft.text.isEmpty)
        other.draft.text = "Separate conversation"
        shelf.reconcile(first)
        let original = shelf.drafts(for: first.main?.target)
        #expect(original.draft.text == "Typed while connecting")
        #expect(other.draft.text == "Separate conversation")
        ChatDrafts.flushPendingWrites()
        let reloaded = ChatDraftShelf(directory: directory)
        reloaded.reconcile(second)
        #expect(reloaded.drafts(for: second.main?.target).draft.text == "Separate conversation")
        reloaded.reconcile(first)
        #expect(reloaded.drafts(for: first.main?.target).draft.text == "Typed while connecting")
    }
}
