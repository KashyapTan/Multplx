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

@MainActor @Suite struct ChatSessionRecoveryPresentationTests {
    @Test(arguments: ["orchestrator", "coordinator", "researcher"])
    func idleConversationKeepsOnlyItsPrompt(_ role: String) async throws {
        let main = role == "orchestrator"
        let target = ChatFixture.agent(main ? "main" : "worker", state: "idle", turn: nil).target
        let agent = NativeAgent(target: target, name: role, role: role, provider: "codex", state: "idle",
                                requestedModel: "model-for-private-workspace")
        var snapshot = ChatFixture.projection(main ? [agent] : [ChatFixture.agent(), agent])
        snapshot.providers[0].accountDisplay = "ab…@ex… · Team… · enterprise"
        let (chat, peer) = try await ChatFixture.open(snapshot)
        try #require(chat.providerReady(agent))
        let display = ProviderAccount(chat.snapshot?.providers.first).display
        try #require(display == "ab…@ex… · Workspace Team… · Plan Enterprise")
        let view = HostedView(NativeChatConversation(controller: chat, agent: agent, writable: true, inChatModal: true)
            .environment(\.accessibilityEnabled, true), width: main ? 1100 : 720, height: 620)
        defer { view.close() }
        let prompt = main ? "What would you like to work on?" : "No messages yet"
        try await view.wait(for: "empty conversation prompt") {
            view.widgetElements(scanVisibleContent: true).contains {
                $0.id == "chat-empty-prompt" && ($0.label == prompt || $0.value == prompt)
            }
        }
        let elements = view.widgetElements(scanVisibleContent: true)
        let labels = elements.flatMap { [$0.label, $0.value, $0.help] }.joined(separator: " ")
        #expect(!labels.contains("ab…@ex…"))
        #expect(!labels.contains("Workspace Team…"))
        #expect(!labels.contains("Plan Enterprise"))
        #expect(!labels.contains(" · model-for-private-workspace"))
        #expect(!elements.contains { $0.id == "chat-replace-session" || $0.id == "chat-new-provider-session" })
        #expect(!chat.canReplaceSession(target))
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: ["missing", "ordinary", "read-only", "worker"])
    func onlyAHostVerifiedSessionFailureOffersReplacement(_ scenario: String) async throws {
        let worker = scenario == "worker"
        let writable = scenario != "read-only"
        var agent = ChatFixture.agent(worker ? "worker" : "main", state: "failed", turn: nil)
        agent.paused = true
        agent.reason = "The provider could not reopen this session."
        agent.queue = [.init(id: "saved", text: "Saved", held: false)]
        // An old host can report the same words without verifying this session.
        if scenario != "ordinary" {
            var wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
            wire["needs_session_recovery"] = true
            agent = try JSONDecoder().decode(NativeAgent.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection(worker ? [ChatFixture.agent(), agent] : [agent]))
        let controls = ChatSessionControls(controller: chat, agent: agent, writable: writable)
        let view = HostedView(controls.environment(\.accessibilityEnabled, true), width: 720, height: 140)
        defer { view.close() }
        try await view.wait(for: "paused queue") { view.widgetElements().contains { $0.id == "chat-resume" } }
        let elements = view.widgetElements()
        #expect(!elements.contains { $0.id == "chat-replace-session" || $0.label.contains("Reset provider context") })
        let recovery = elements.first { $0.id == "chat-new-provider-session" }
        if writable && scenario != "ordinary" {
            let button = try #require(recovery)
            #expect(button.label == "New provider session…")
            #expect(button.isEnabled)
        } else {
            #expect(recovery == nil)
        }
        if scenario == "ordinary" {
            await #expect(throws: NativeHostError.self) { try await chat.replaceSession(agent.target) }
        }
        #expect(await peer.writes.isEmpty)
    }
}
