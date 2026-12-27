import SwiftUI
import Testing
@testable import Multplx

/// The host reserves compaction on the existing session, with no user turn.
private struct CompactPeer: NativeHostTransport {
    let peer: ChatPeer
    var reject = false

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        if let write = try? JSONDecoder().decode(ChatPeer.Write.self, from: request), write.op == "compact" {
            if reject {
                return try JSONSerialization.data(withJSONObject: [
                    "v": 1, "type": "error", "id": id, "code": "blocked", "message": "Wait for capacity."
                ])
            }
            let snapshot = await peer.snapshot
            var team = snapshot.agents
            let index = try #require(team.firstIndex { $0.target == write.target })
            team[index].canCompact = false
            team[index].compaction = NativeCompaction(id: write.id, status: "running", message: "Compacting…")
            await peer.afterWrite(ChatFixture.projection(team, cursor: snapshot.cursor + 1))
        }
        return try await peer.exchange(request, id: id, observe: observe)
    }
}

@MainActor
struct ContextCompactionTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func agent(_ name: String = "main", execution: String = "original") -> NativeAgent {
        let target = NativeTarget(homeID: name, ownerID: "owner", epoch: 1, conversationID: name,
                                  taskID: name, attemptID: "attempt", generation: 1, revision: 2,
                                  executionID: execution, sessionID: name + "-session", turnID: nil)
        let role = name == "main" ? "orchestrator" : name == "scope" ? "coordinator" : "researcher"
        return NativeAgent(target: target, name: name, role: role, provider: "codex", state: "idle",
                           parentID: name == "leaf" ? "scope" : nil, canCompact: true)
    }

    @Test func capabilitiesAreOptionalAndNeverInferredFromUsage() throws {
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent())) as? [String: Any])
        #expect(fields.removeValue(forKey: "can_compact") as? Bool == true)
        let old = try JSONDecoder().decode(NativeAgent.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(!old.canCompact && old.compaction == nil)
        fields["compaction"] = ["id": "attempt", "status": "unconfirmed", "message": "Check the connection."]
        fields["compact_unavailable"] = "Wait for this turn to finish."
        let current = try JSONDecoder().decode(NativeAgent.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(current.compaction?.id == "attempt")
        #expect(current.compaction?.status == "unconfirmed")
        #expect(current.compactUnavailable == "Wait for this turn to finish.")
    }

    @Test(arguments: ["main", "scope", "leaf"])
    func compactsOnlyTheChosenSessionAndBlocksReentry(name: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let team = [agent(), agent("scope"), agent("leaf")]
        let selected = try #require(team.first { $0.name == name })
        let peer = ChatPeer(ChatFixture.projection(team))
        let host = NativeHostStore(home: root, transport: CompactPeer(peer: peer))
        await host.refresh()
        let request = try #require(host.compactions.start(selected, in: host))
        #expect(host.compactions.start(selected, in: host) == nil)
        await request.value
        let running = try #require(host.snapshot?.settingsAgent(selected.target))
        #expect(running.compaction?.status == "running")
        #expect(host.snapshot?.agents.filter { $0.name != name } == team.filter { $0.name != name })
        #expect(host.compactions.message(for: running) == "Compacting…")
        #expect(!host.compactions.canStart(running, in: host))
        #expect(host.compactions.start(selected, in: host) == nil)
        let writes = await peer.writes
        #expect(running.compaction?.id == writes.first?.id)
        #expect(writes.map(\.op) == ["compact"])
        #expect(writes.map(\.target) == [selected.target])
        #expect(writes.first?.text == nil && writes.first?.attachments == nil)
        #expect(host.snapshot?.agents.allSatisfy { $0.messages.isEmpty && $0.queue.isEmpty } == true)
    }

    @Test(arguments: [false, true])
    func noOutcomeOrLostReplyNeverClaimsSuccessOrReplays(drop: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = agent()
        let projection = ChatFixture.projection([main])
        let peer = ChatPeer(projection)
        let host = NativeHostStore(home: root, transport: peer)
        await host.refresh()
        // Hold the sole read that can establish no intake. Older projections
        // must not lift the fence, even for exactly the same public target.
        let release = drop ? await peer.overtakeNextProjection(with: projection) : nil
        defer { release?.finish() }
        if drop { await peer.loseReply() }
        let request = try #require(host.compactions.start(main, in: host))
        await request.value
        host.compactions.reconcile(projection)
        #expect(host.compactions.message(for: main)?.contains("unconfirmed") == true)
        #expect(host.compactions.start(main, in: host) == nil)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["compact"])
        let id = try #require(writes.first?.id)
        release?.finish()
        await host.refresh()
        if drop {
            #expect(host.compactions.canStart(main, in: host))
            #expect(host.compactions.message(for: main)?.contains("No compaction was recorded") == true)
        } else {
            host.compactions.reconcile(projection, verified: [id])
            #expect(!host.compactions.canStart(main, in: host))
        }
        #expect(await peer.writes.count == 1)
        var confirmed = main
        confirmed.compaction = NativeCompaction(id: id, status: "completed", message: "Context compacted.")
        host.compactions.reconcile(ChatFixture.projection([confirmed], cursor: 3))
        #expect(host.compactions.message(for: confirmed) == "Context compacted.")
    }

    @Test func rejectionAllowsManualRetryAndDoesNotMaskANewerOperation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = agent()
        let peer = ChatPeer(ChatFixture.projection([main]))
        let host = NativeHostStore(home: root, transport: CompactPeer(peer: peer, reject: true))
        await host.refresh()
        let request = try #require(host.compactions.start(main, in: host))
        await request.value
        #expect(host.compactions.message(for: main) == "Wait for capacity.")
        #expect(host.compactions.canStart(main, in: host))
        var newer = main
        newer.compaction = NativeCompaction(id: "other", status: "running", message: "Compacting…")
        host.compactions.reconcile(ChatFixture.projection([newer], cursor: 3))
        #expect(host.compactions.message(for: newer) == "Compacting…")
    }

    @Test func staleUnsupportedAndReadOnlyDoNotWrite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var unsupported = agent("leaf")
        unsupported.canCompact = false
        let main = agent()
        for readOnly in [false, true] {
            let peer = ChatPeer(ChatFixture.projection([main, unsupported], readOnly: readOnly))
            let host = NativeHostStore(home: root, transport: peer)
            await host.refresh()
            #expect(host.compactions.canStart(main, in: host) == !readOnly)
            #expect(host.compactions.start(unsupported, in: host) == nil)
            #expect(host.compactions.start(agent(execution: "stale"), in: host) == nil)
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func runningCompactionKeepsOneAccessibleUsageBarAndNoStatusRow() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var main = agent()
        main.actualModel = "test-model"
        main.reportedContext = NativeContextWindow(usedTokens: 81_600, capacityTokens: 240_000)
        main.canCompact = false
        main.compaction = NativeCompaction(id: "request", status: "running", message: "Compacting context…")
        let peer = ChatPeer(ChatFixture.projection([main]))
        let host = NativeHostStore(home: root, transport: peer)
        await host.refresh()
        let view = HostedView(ContextWindowDetails(host: host, recipient: main, draft: MessageDraft(),
                                                   editorID: "chat-composer", writable: true)
            .environment(\.accessibilityEnabled, true), width: 300, height: 180)
        defer { view.close() }
        try await view.wait(for: "one accessible context bar") {
            view.widgetElements().contains { $0.id == "chat-composer-context-usage" }
        }
        let items = view.widgetElements()
        let summary = items.filter { $0.id == "chat-composer-context-usage" }
        #expect(summary.count == 1)
        #expect(summary.first?.value == main.reportedContext?.spokenUsage)
        #expect(items.contains { $0.id == "chat-composer-compact" && !$0.isEnabled && $0.value == "Compacting context…" })
        #expect(!items.contains { $0.id == "chat-composer-compact-status" })
    }

    @Test func disabledControlExplainsTheHostsReasonWithoutSubstitutingAnotherAction() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var main = agent()
        main.canCompact = false
        main.compactUnavailable = "Wait for this turn to finish."
        let peer = ChatPeer(ChatFixture.projection([main]))
        let host = NativeHostStore(home: root, transport: peer)
        await host.refresh()
        let view = HostedView(ContextWindowDetails(host: host, recipient: main, draft: MessageDraft(),
                                                   editorID: "chat-composer", writable: true)
            .environment(\.accessibilityEnabled, true), width: 300, height: 200)
        defer { view.close() }
        try await view.wait(for: "disabled Compact with reason") {
            view.widgetElements().contains {
                $0.id == "chat-composer-compact" && $0.label == "Compact" && !$0.isEnabled
                    && $0.value == main.compactUnavailable
            }
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test func accessibleControlCompactsWithoutClearingDraftAndShowsFailure() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var worker = agent("leaf")
        worker.compaction = NativeCompaction(id: "failed", status: "failed", message: "The provider declined compaction.")
        let peer = ChatPeer(ChatFixture.projection([agent(), worker]))
        let host = NativeHostStore(home: root, transport: peer)
        await host.refresh()
        let draft = MessageDraft()
        draft.text = "Unsent local text"
        let view = HostedView(ContextWindowDetails(host: host, recipient: worker, draft: draft,
                                                   editorID: "worker-composer", writable: true)
            .environment(\.accessibilityEnabled, true), width: 300, height: 220)
        defer { view.close() }
        func button() -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "worker-composer-compact" }
        }
        try await view.wait(for: "compact worker control") { button()?.isEnabled == true }
        let control = try #require(button())
        #expect(control.label == "Compact")
        #expect(control.value == worker.compaction?.message)
        #expect(view.widgetElements().contains { $0.id == "worker-composer-compact-status" })
        #expect(control.help == "Compact")
        #expect(AstraResources.icon("compact", size: 14)?.isTemplate == true)
        draft.changingSettings = true
        try await view.wait(for: "pending settings") { button()?.isEnabled == false }
        draft.changingSettings = false
        try await view.wait(for: "settings settled") { button()?.isEnabled == true }
        try await view.pressWidget("Compact")
        try await view.wait(for: "unconfirmed compaction") { button()?.value.contains("unconfirmed") == true }
        #expect(button()?.isEnabled == false)
        #expect(draft.text == "Unsent local text")
        #expect(await peer.writes.map(\.target) == [worker.target])
    }
}
