import Foundation
import Testing
@testable import Multplx

@Test @MainActor func nativeChatIsReadOnlyWithoutVerifiedAuthority() async throws {
    let unavailable = ChatFixture.agent(provider: "unverified")
    let (disconnected, peer) = try await ChatFixture.open(ChatFixture.projection([unavailable]))
    #expect(!disconnected.canSend(unavailable))
    #expect(await peer.writes.isEmpty)

    let main = ChatFixture.agent()
    let (recovery, recoveryPeer) = try await ChatFixture.open(ChatFixture.projection([main], readOnly: true))
    #expect(!recovery.canManageQueue(main.target))
    await #expect(throws: NativeHostError.self) { try await recovery.stop(main.target) }
    #expect(await recoveryPeer.writes.isEmpty)
}

@Test @MainActor func nativeChatSuppressesWritesForUnknownOrUncertainState() async throws {
    for state in ["uncertain", "unknown", "stopping", "cancelled"] {
        let agent = ChatFixture.agent(state: state)
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
        #expect(!chat.canSend(agent))
        await #expect(throws: NativeHostError.self) { try await chat.send("try", attachments: []) }
        await #expect(throws: NativeHostError.self) { try await chat.resume(agent.target) }
        #expect(await peer.writes.isEmpty)
    }
}

@Test @MainActor func nativeChatPausedQueueRequiresExplicitResume() async throws {
    var paused = ChatFixture.agent(state: "interrupted", turn: nil)
    paused.paused = true
    let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([paused]))
    #expect(!chat.canSend(paused))
    try await chat.resume(paused.target)
    #expect(chat.outcome(for: paused, includeDelivery: false) == nil)
    #expect(await peer.writes.map(\.op) == ["resume"])
}

@Test @MainActor func nativeChatIgnoresSteerWhenIdleAndValidatesAttachmentBoundsBeforeSubmission() async throws {
    let agent = ChatFixture.agent(state: "idle", turn: nil)
    let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
    let files = (0...8).map { ChatAttachment(reference: "opaque-\($0)") }
    await #expect(throws: ChatFailure.self) { try await chat.send(" ", attachments: files) }
    await #expect(throws: ChatFailure.self) { try await chat.send(" ", attachments: []) }
    try await chat.send("new request", attachments: [files[0]], target: agent.target, mode: "steer", id: "request")
    let sent = await peer.writes
    #expect(sent.count == 1)
    #expect(sent.first?.mode == "queue")
    #expect(sent.first?.id == "request")
    #expect(sent.first?.attachments == ["opaque-0"])
}

@Test @MainActor func replyDraftStaysWithItsRevisionAndDuplicatePermissionsAreNotActionable() async throws {
    let agent = ChatFixture.agent()
    let first = NativeQuestion(id: "p", target: agent.target, kind: "permission", text: "Read?", status: "pending")
    let second = NativeQuestion(id: "p", target: agent.target, kind: "permission", text: "Write?", status: "pending")
    let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent], questions: [first, second]))
    #expect(chat.pendingPrompts.isEmpty)
    await #expect(throws: NativeHostError.self) { try await chat.decide(first, allow: true) }
    #expect(await peer.writes.isEmpty)
    let original = NativeQuestion(id: "x", target: agent.target, kind: "question", text: "Price?", status: "pending")
    let next = NativeQuestion(id: "x", target: ChatFixture.agent(revision: 3).target,
                              kind: "question", text: "Price?", status: "pending")
    chat.saveReplyDraft("draft", for: original)
    #expect(chat.replyDraft(for: next).isEmpty)
}
