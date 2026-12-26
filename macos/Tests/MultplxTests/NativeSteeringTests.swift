import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor struct NativeSteeringTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func open(_ peer: any NativeHostTransport) async throws -> ChatController {
        let chat = ChatController()
        chat.bind(host: NativeHostStore(home: root.appending(path: "Workspace"), transport: peer))
        await chat.refresh()
        try #require(chat.isReady)
        return chat
    }

    private func connected(_ agent: NativeAgent, cursor: UInt64 = 2) -> NativeHostSnapshot {
        var snapshot = ChatFixture.projection([agent], cursor: cursor)
        let needsConsent = agent.provider == "cursor"
        snapshot.providers = [NativeProviderInfo(id: agent.provider, state: "connected", models: ["model"],
            account: "fixture", version: "1", authSource: "cli", supportsCLILogin: true,
            requiresPlanConsent: needsConsent, planApproved: needsConsent, roles: [agent.role])]
        return snapshot
    }

    @Test(arguments: ChatHarness.allCases, [false, true])
    func followsLiveCapabilityAndSendsOnlyOneIntent(provider: ChatHarness, supported: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ChatFixture.agent(provider: provider.rawValue, canSteer: supported)
        agent.queue = [NativeQueueItem(id: "prior", text: "Already queued", held: false)]
        let peer = ChatPeer(connected(agent))
        let chat = try await open(peer)
        let live = try #require(chat.main)
        let expected = supported ? "steer" : "queue"
        #expect(BusyFollowUp.effectiveMode(for: live, preference: "steer") == expected)
        #expect(BusyFollowUp.effectiveMode(for: live, preference: "queue") == "queue")
        let help = BusyFollowUp.help(for: live, preference: "steer")
        #expect(help.contains(supported ? "add guidance" : "unavailable"))
        #expect(help.contains("Return"))
        if provider == .claude && supported { #expect(help.contains("between tool rounds")) }
        if provider == .cursor && !supported { #expect(help.contains("Cursor connection")) }
        try await chat.send("Review this", attachments: [.init(reference: "attachment")],
                            target: agent.target, mode: "steer", id: "guidance")
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["send"])
        #expect(writes.first?.target == agent.target)
        #expect(writes.first?.mode == expected)
        #expect(writes.first?.id == "guidance")
        #expect(writes.first?.attachments == ["attachment"])
        #expect(chat.main?.queue == agent.queue)
        #expect(chat.canDisplayStop(agent.target))
    }

    @Test func olderHostAndMissingOrInactiveTurnCannotSteer() throws {
        let live = ChatFixture.agent(canSteer: true)
        let data = try JSONEncoder().encode(live)
        var wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let capability = wire.removeValue(forKey: "can_steer") as? Bool
        #expect(capability == true)
        wire.removeValue(forKey: "can_interrupt_and_follow_up")
        let old = try JSONDecoder().decode(NativeAgent.self, from: JSONSerialization.data(withJSONObject: wire))
        #expect(!old.canSteer && !old.canInterruptAndFollowUp)
        var paused = live
        paused.paused = true
        var archived = live
        archived.archived = true
        for agent in [old, paused, archived, ChatFixture.agent(turn: nil, canSteer: true),
                      ChatFixture.agent(turn: "", canSteer: true), ChatFixture.agent(state: "blocked", canSteer: true),
                      ChatFixture.agent(state: "starting", canSteer: true), ChatFixture.agent(state: "idle", canSteer: true)] {
            #expect(BusyFollowUp.effectiveMode(for: agent, preference: "steer") == "queue")
        }
    }

    @Test func onlyCursorCanUseTheExplicitCancelAndContinueCapability() throws {
        var agent = ChatFixture.agent(provider: "cursor")
        agent.canInterruptAndFollowUp = true
        let fallback = BusyFollowUp.effectiveMode(for: agent, preference: "steer")
        #expect(fallback == "interrupt_and_follow_up")
        #expect(BusyFollowUp.title(for: fallback) == "Steer")
        #expect(BusyFollowUp.effectiveMode(for: agent, preference: "queue") == "queue")
        #expect(BusyFollowUp.isCurrent(fallback, for: agent))
        #expect(!BusyFollowUp.isCurrent("steer", for: agent))
        let help = BusyFollowUp.help(for: agent, preference: "steer")
        #expect(help.contains("cancellation is confirmed") && help.contains("new turn in this conversation"))
        var wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
        #expect(wire["can_interrupt_and_follow_up"] as? Bool == true)
        var target = try #require(wire["target"] as? [String: Any])
        target.removeValue(forKey: "session_id")
        wire["target"] = target
        let missing = try JSONDecoder().decode(NativeAgent.self, from: JSONSerialization.data(withJSONObject: wire))
        #expect(!BusyFollowUp.isCurrent(fallback, for: missing))
        agent.canSteer = true
        #expect(!BusyFollowUp.isCurrent(fallback, for: agent))
        for provider in ["codex", "claude"] {
            var other = ChatFixture.agent(provider: provider)
            other.canInterruptAndFollowUp = true
            #expect(!BusyFollowUp.isCurrent(fallback, for: other))
        }
        var stopping = ChatFixture.agent(state: "stopping", provider: "cursor")
        #expect(stopping.continuingCursorConversation)
        stopping.paused = true
        #expect(!stopping.continuingCursorConversation)
    }

    @Test func losingCapabilityWhileWaitingDoesNotRetargetOrQueue() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let live = ChatFixture.agent(canSteer: true)
        let peer = ChatPeer(ChatFixture.projection([live]))
        let chat = try await open(peer)
        var changed = live
        changed.canSteer = false
        await peer.afterWrite(ChatFixture.projection([changed], cursor: 3))
        let first = try chat.enqueue("One", attachments: [], target: live.target, mode: "queue")
        let second = try chat.enqueue("Two", attachments: [], target: live.target, mode: "steer")
        try await first.value
        await #expect(throws: NativeHostError.stale) { try await second.value }
        let draft = chat.drafts.drafts(for: live.target).draft
        draft.text = "Keep this"
        #expect(throws: NativeHostError.stale) {
            _ = try chat.enqueue(draft.text, attachments: [], target: live.target, mode: "steer", from: draft)
        }
        #expect(draft.text == "Keep this")
        #expect(chat.messages.last?.text == "Two")
        #expect(chat.messages.last?.localDelivery == .failed)
        #expect(await peer.writes.map(\.text) == ["One"])
    }

    @Test(arguments: ["steer_accepted", "steer_rejected"])
    func statusTracksOriginalTurnAndSettlesOutboxOnce(terminal: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ChatFixture.agent(canSteer: true)
        let peer = DeliveryPeer([agent])
        let chat = try await open(peer)
        try await chat.send("Guidance", attachments: [], target: agent.target, mode: "steer", id: "guide")
        let drafts = chat.drafts.drafts(for: agent.target)
        #expect(drafts.deliveries.map(\.id) == ["guide"])
        for status in ["steer_pending", "steer_submitted", "steer_unconfirmed", terminal] {
            agent.messages = [
                .init(id: "prompt", role: "user", text: "Original", status: "sent"),
                .init(id: "guide", role: "user", text: "Guidance", status: status),
                .init(id: "reply", role: "assistant", text: "Answer", status: "sent")
            ]
            await peer.replace(agent)
            await chat.refresh()
            let rows = chat.messages
            #expect(rows.map(\.id) == ["prompt", "guide", "reply"])
            #expect(rows.last?.turnID == "prompt")
            let prompt = try #require(rows.first { $0.id == "guide" })
            #expect(!prompt.showsProgress)
            #expect((prompt.deliveryLabel != nil) == ["steer_rejected", "steer_unconfirmed"].contains(status))
            #expect((ChatReplay.unavailableReason(for: prompt) == nil) == (status == terminal))
            #expect(drafts.deliveries.isEmpty == (status == terminal))
            if status == "steer_unconfirmed" {
                #expect(prompt.localDelivery == .uncertain)
                chat.retry(prompt, for: agent)
                await peer.inspect("saved", state: "uncertain")
                chat.checkDelivery(prompt, for: agent)
                chat.checkDelivery(prompt, for: agent)
                let deadline = ContinuousClock.now + .seconds(3)
                while drafts.deliveries.first?.state == .checking && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(await peer.inspections == ["guide"])
                #expect(drafts.deliveries.first?.state == .uncertain)
                let inspected = try #require(chat.messages.first { $0.id == "guide" })
                #expect(inspected.deliveryDetail == "Message saved. Delivery remains unconfirmed.")
            }
        }
        #expect(await peer.sends.map(\.id) == ["guide"])
    }
}

private struct DelayedSendReceipt: NativeHostTransport {
    let peer: ChatPeer
    let release: AsyncStream<Void>

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let result = try await peer.exchange(request, id: id, observe: observe)
        if let write = try? JSONDecoder().decode(ChatPeer.Write.self, from: request), write.op == "send" {
            for await _ in release { break }
        }
        return result
    }
}

private struct SteeringConversation: View {
    @ObservedObject var chat: ChatController

    var body: some View {
        NativeChatConversation(controller: chat, agent: chat.main, writable: true)
    }
}

extension NativeSteeringTests {
    @Test(arguments: ["idle", "queue", "steer", "interrupt_and_follow_up"])
    func returnEchoesOnceAndKeepsTheEditorLiveBeforeAndAfterReceipt(action: String) async throws {
        let suite = "ImmediateEcho." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let busy = action != "idle"
        let cursor = action == "interrupt_and_follow_up"
        var agent = ChatFixture.agent(state: busy ? "busy" : "idle", turn: busy ? "current" : nil,
                                      provider: cursor ? "cursor" : "codex", canSteer: busy && !cursor)
        agent.canInterruptAndFollowUp = cursor
        defaults.set(action == "queue" ? "queue" : "steer", forKey: BusyFollowUp.preferenceKey(for: agent.target))
        let peer = ChatPeer(connected(agent))
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let transport = DelayedSendReceipt(peer: peer, release: stream)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: transport)
        let chat = ChatController()
        chat.bind(host: host)
        await chat.refresh()
        let view = HostedView(SteeringConversation(chat: chat).environment(host)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true), width: 720, height: 500)
        defer { view.close() }
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "chat-composer" && $0.isEditable }
        }
        func oneEcho(_ id: String) -> Bool {
            // Check the visible native targets independently of accessibility,
            // which can omit children inside an embedded scroll view.
            view.host.layoutSubtreeIfNeeded()
            let rows = view.views(ChatMessageHitArea.Area.self).filter {
                $0.messageID != nil && $0.window === view.window && $0.enclosingScrollView != nil
                    && !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
            }
            guard rows.count == 1, rows.first?.messageID == id,
                  chat.messages.map(\.text) == ["Review the output"] else { return false }
            // The root hit test reaches the prompt even if the scroll area
            // exposes only its disclosure in its accessibility traversal.
            return view.widgetElements(scanVisibleContent: true).filter {
                $0.id == "chat-message-details" && $0.label == "Review the output" && $0.isEnabled
            }.count == 1
        }
        func assertQuiet() {
            #expect(chat.messages.allSatisfy { !$0.showsProgress && $0.deliveryLabel == nil })
            #expect(!view.widgetElements().contains {
                ["chat-message-status", "chat-delivery-check", "chat-operation-pending"].contains($0.id)
                    || ["Pending", "Sending", "Sending…", "Accepted"].contains($0.label)
            })
            #expect(!view.views(NSProgressIndicator.self).contains { !$0.isHiddenOrHasHiddenAncestor })
        }
        try await view.wait(for: "message editor") { editor() != nil }
        let field = try #require(editor())
        field.insertText("Review the output", replacementRange: NSRange(location: 0, length: 0))
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let id = try #require(chat.messages.first?.id)
        #expect(chat.messages.map(\.text) == ["Review the output"])
        #expect(chat.messages.first?.localDelivery == .pending)
        #expect(field.string.isEmpty && field.isEditable)
        try await view.wait(for: "single visible prompt before acknowledgement") { oneEcho(id) }
        let deadline = ContinuousClock.now + .seconds(3)
        while await peer.writes.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let sent = await peer.writes
        #expect(sent.map(\.op) == ["send"])
        #expect(sent.first?.mode == (busy ? action : "queue"))
        #expect(sent.first?.target == agent.target)
        #expect(sent.first?.id == id)
        #expect(chat.messages.first?.localDelivery == .sending)
        assertQuiet()
        if busy { #expect(view.widgetElements().contains { $0.id == "chat-stop" && $0.isEnabled }) }
        field.insertText("Next draft", replacementRange: NSRange(location: 0, length: 0))
        #expect(chat.drafts.drafts(for: agent.target).draft.text == "Next draft")
        gate.finish()
        try await view.wait(for: "receipt without a second echo") {
            chat.messages.first?.localDelivery == .accepted && oneEcho(id)
        }
        #expect(chat.messages.map(\.id) == [id])
        #expect(field.string == "Next draft" && editor() === field)
        #expect(await peer.writes.count == 1)
        assertQuiet()
    }

    @Test func stopWaitsForTheSendButNeverInterruptsTheSuccessor() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var cursor = ChatFixture.agent(provider: "cursor")
        cursor.canInterruptAndFollowUp = true
        let peer = ChatPeer(connected(cursor))
        let replacement = ChatFixture.agent(turn: "replacement", provider: "cursor")
        await peer.afterWrite(connected(replacement, cursor: 3))
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let chat = try await open(DelayedSendReceipt(peer: peer, release: stream))
        let submission = try chat.enqueue("Guidance", attachments: [], target: cursor.target,
                                          mode: BusyFollowUp.interruptAndFollowUp)
        #expect(chat.canDisplayStop(cursor.target))
        let stopping = Task { try await chat.stop(cursor.target) }
        await Task.yield()
        gate.finish()
        try await submission.value
        await #expect(throws: NativeHostError.stale) { try await stopping.value }
        #expect(await peer.writes.map(\.op) == ["send"])
        #expect(chat.main?.target == replacement.target)
    }
}
