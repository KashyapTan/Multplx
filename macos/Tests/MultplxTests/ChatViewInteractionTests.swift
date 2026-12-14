import SwiftUI
import Testing
@testable import Multplx

@Test @MainActor func conversationPreviewMountsWithoutSubmittingOrConnecting() async throws {
    let agent = ChatFixture.agent(state: "idle", turn: nil)
    let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
    let view = HostedView(NativeChatConversation(controller: chat, agent: agent, writable: true))
    defer { view.close() }
    try await view.wait(for: "native composer") {
        view.views(NSTextView.self).contains { $0.isEditable }
    }
    #expect(await peer.writes.isEmpty)
}
