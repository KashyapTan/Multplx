import SwiftUI
import Testing
@testable import Multplx

private enum HandoffFixture {
    static func snapshot(_ phase: String = "busy") -> NativeHostSnapshot {
        var state = AgentFixture.snapshot()
        state.questions = []
        let active = phase == "busy"
        let target = AgentFixture.target("leaf", turn: active ? "source-turn" : nil)
        var agent = NativeAgent(target: target, name: "Verify receipts", role: "reviewer", provider: "claude",
                                state: phase, parentID: "scope", projectID: "shop", requestedModel: "opus")
        agent.messages = [NativeMessage(id: "prior", role: "assistant", text: "Checked the invoice.", status: "completed")]
        agent.canHandoff = true
        agent.paused = !active
        agent.preferences = NativePreferences(model: "opus", permission: "read_only", permissions: ["read_only"],
                                              editable: false, revision: 7, providers: ["claude"])
        state.agents[2] = agent
        state.agents[1].canHandoff = true
        state.agents[1].preferences = agent.preferences
        state.providers = ChatHarness.allCases.map { harness in
            let models = switch harness {
            case .codex: ["gpt-6", "gpt-6-mini", "gpt-6", "--invalid"]
            case .claude: ["opus", "sonnet"]
            case .cursor: ["gpt-6", "composer"]
            }
            var provider = NativeProviderInfo(id: harness.rawValue, state: "connected", models: models,
                                              account: "private-" + harness.rawValue, version: "fixture", authSource: "cli",
                                              supportsCLILogin: true, roles: ["reviewer", "coordinator"])
            if harness == .cursor {
                provider.requiresPlanConsent = true
                provider.planApproved = true
            }
            provider.efforts = ["gpt-6": ["low", "high"]]
            provider.controls = ["gpt-6": [
                ModelControl(id: "detail", name: "Detail", values: ["Brief", "Full"]),
                ModelControl(id: "serviceTier", name: "Service tier", values: ["Fast"])
            ]]
            return provider
        }
        return state
    }

    static func continued(_ state: NativeHostSnapshot, id: String, model: String = "gpt-6",
                          effort: String? = nil, options: [String: String]? = nil) -> NativeHostSnapshot {
        var next = state
        let old = state.agents[2]
        let target = NativeTarget(homeID: old.target.homeID, ownerID: old.target.ownerID, epoch: old.target.epoch,
                                  conversationID: old.id, taskID: old.target.taskID, attemptID: old.target.attemptID,
                                  generation: old.target.generation, revision: old.target.revision,
                                  executionID: "next", sessionID: "codex-session", turnID: "codex-turn")
        var child = NativeAgent(target: target, name: old.name, role: old.role, provider: "codex", state: "busy",
                                messages: old.messages, parentID: old.parentID, projectID: old.projectID,
                                requestedModel: model)
        child.preferences = NativePreferences(model: model, effort: effort, permission: "read_only",
                                              permissions: ["read_only"], editable: false, revision: 8, options: options)
        child.canHandoff = true
        child.handoffID = id
        next.agents[2] = child
        return next
    }
}

/// Exercise real host encoding, refresh, the assignment event subscription
/// and lost replies without contacting an account or a provider.
private actor HandoffPeer: NativeHostTransport {
    private(set) var state: NativeHostSnapshot
    private(set) var writes: [Data] = []
    private(set) var feeds: [NativeTarget] = []
    private var rejection = false
    private var drop = false
    private var gate: AsyncStream<Void>?

    init(_ initial: NativeHostSnapshot) { state = initial }

    func publish(_ next: NativeHostSnapshot) { state = next }
    func rejectNext() { rejection = true }
    func dropNextReply() { drop = true }

    func pause() -> AsyncStream<Void>.Continuation {
        let (stream, release) = AsyncStream<Void>.makeStream()
        gate = stream
        return release
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Header: Decodable { let op: String }
        switch try JSONDecoder().decode(Header.self, from: request).op {
        case "hello", "snapshot":
            let snapshot = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(snapshot)}"#.utf8)
        case "read_events":
            let target = try JSONDecoder().decode(NativeTargetPayload.self, from: request).target
            feeds.append(target)
            let page = NativeEventPage(ownerID: state.ownerID, homeID: state.homeID, cursor: state.cursor,
                                       counts: NativeEventCounts(), events: [])
            let value = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
            return Data(#"{"v":1,"id":"\#(id)","type":"events","page":\#(value)}"#.utf8)
        case "handoff":
            writes.append(request)
            if let gate {
                self.gate = nil
                for await _ in gate { break }
            }
            if rejection {
                rejection = false
                return Data(#"{"v":1,"type":"error","id":"\#(id)","code":"blocked","message":"Review the pending action."}"#.utf8)
            }
            struct Choice: Decodable {
                let model: String
                let effort: String?
                let options: [String: String]?
            }
            let choice = try JSONDecoder().decode(Choice.self, from: request)
            state = HandoffFixture.continued(state, id: id, model: choice.model,
                                             effort: choice.effort, options: choice.options)
            if drop { throw NativeHostError.timedOut }
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","cursor":1,"status":"saved","message":"Accepted"}"#.utf8)
        default: throw NativeHostError.invalidFrame
        }
    }
}

@MainActor @Suite(.serialized)
struct AgentHandoffTests {
    private let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func open(_ state: NativeHostSnapshot) async throws -> (NativeHostStore, ChatController, HandoffPeer) {
        let peer = HandoffPeer(state)
        let host = NativeHostStore(home: scratch.appending(path: "Workspace"), transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        try #require(host.isReady)
        return (host, controller, peer)
    }

    private func cleanup() {
        ChatDrafts.flushPendingWrites()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func codex(_ state: NativeHostSnapshot) -> AgentHandoff.Selection {
        AgentHandoff.Selection(choice: ModelChoice(harness: .codex, model: "gpt-6"), provider: state.providers[0])
    }

    @Test func onlyEligibleChildrenAndVerifiedDestinationsAreOffered() throws {
        var state = HandoffFixture.snapshot()
        var main = state.agents[0]
        main.parentID = "other"
        main.canHandoff = true
        #expect(AgentHandoff(main) == nil)
        #expect(AgentHandoff(AgentFixture.snapshot().agents[2]) == nil)
        let coordinator = try #require(AgentHandoff(state.agents[1]))
        #expect(!coordinator.destinations(in: state).isEmpty)
        let review = try #require(AgentHandoff(state.agents[2]))
        #expect(review.stopsLiveTurn)
        let options = review.destinations(in: state)
        #expect(options.map(\.id) == [.codex, .claude, .cursor])
        #expect(options.map(\.models) == [["gpt-6", "gpt-6-mini"], ["sonnet"], ["gpt-6", "composer"]])
        // A failed account check does not establish a different signed-in user.
        state.agents[2].questionAccountMatches = false
        #expect(!review.destinations(in: state)[1].models.contains("opus"))
        state.agents[2].handoffAccountChanged = true
        #expect(review.destinations(in: state)[1].models == ["opus", "sonnet"])
        state.providers[0].roles = ["implementer"]
        state.providers[1].executionBlocked = true
        state.providers[2].planApproved = false
        #expect(review.destinations(in: state).isEmpty)
        state.providers[0].roles = ["reviewer"]
        state.providers[0].account = nil
        #expect(review.destinations(in: state).isEmpty)
        state.providers[0] = HandoffFixture.snapshot().providers[0]
        state.agents[2].handoffPending = true
        #expect(review.destinations(in: state).isEmpty)
        state.agents[2].handoffPending = false
        state.agents[2].canHandoff = false
        #expect(review.destinations(in: state).isEmpty)
    }

    @Test func revalidatesExactTurnAccountAndOptionsAndBoundsTheNote() throws {
        let state = HandoffFixture.snapshot("interrupted")
        let review = try #require(AgentHandoff(state.agents[2]))
        #expect(!review.stopsLiveTurn)
        var selection = codex(state)
        #expect(review.request(selection, note: " \n ", in: state)?.note == nil)
        let full = String(repeating: "🍿", count: 1_024)
        #expect(review.request(selection, note: full, in: state)?.note == full)
        #expect(review.request(selection, note: full + "x", in: state) == nil)
        selection.choice.effort = "high"
        selection.choice.setOption("detail", "Full")
        func rejected(_ change: (inout NativeHostSnapshot) -> Void) -> Bool {
            var modified = state
            change(&modified)
            return review.request(selection, note: "", in: modified) == nil
        }
        #expect(rejected { $0.agents[2].archived = true })
        #expect(rejected { $0.agents[2].parentID = "other" })
        #expect(rejected { $0.agents[2].preferences = nil })
        #expect(rejected {
            $0.agents[2].preferences = NativePreferences(model: "opus", permission: "read_only",
                                                         permissions: ["read_only"], editable: false, revision: 8)
        })
        #expect(rejected { $0.agents[2] = HandoffFixture.snapshot().agents[2] })
        #expect(rejected { $0.providers[0].account = "another" })
        #expect(rejected { $0.providers[0].efforts = [:] })
        #expect(rejected { $0.providers[0].controls = [:] })
        #expect(rejected { $0.providers[0].executionBlocked = true })
        #expect(!rejected { $0.providers[1].account = nil })
        selection.choice.effort = "unsupported"
        #expect(review.request(selection, note: "", in: state) == nil)
        selection.choice.effort = "default"
        selection.choice.setOption("detail", "unsupported")
        #expect(review.request(selection, note: "", in: state) == nil)
    }
}

extension AgentHandoffTests {
    @Test func oneConfirmedWritePreservesChatSelectionDraftAndTimelineSubscription() async throws {
        let state = HandoffFixture.snapshot()
        let peer = HandoffPeer(state)
        let host = NativeHostStore(home: scratch.appending(path: "Workspace"), transport: peer)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            cleanup()
            defaults.removePersistentDomain(forName: suite)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        let source = state.agents[2]
        let review = try #require(AgentHandoff(source))
        let draft = workspace.chat.drafts.drafts(for: source.target).draft
        draft.text = "Private unsent draft"
        try #require(workspace.showAgent(source.target))
        let selection = try #require(workspace.sheet?.agent)
        let modal = OrbitSheet(workspace: workspace, viewport: CGSize(width: 920, height: 640),
                               hasDraft: true, restoreStatusItem: { "" })
        let view = HostedView(modal.environment(workspace).environment(host)
            .environment(workspace.store).environmentObject(workspace.chat)
            .environment(\.accessibilityEnabled, true), width: 920, height: 640)
        defer { view.close() }
        func visible(_ model: String) -> Bool {
            view.views(NSTextView.self).contains { $0.isEditable && $0.string == draft.text } &&
                view.widgetElements().contains { $0.id == "worker-composer-model" && $0.value == model }
        }
        try await view.wait(for: "source chat") { visible("opus") }
        let header = view.widgetElements()
        let control = try #require(header.first { $0.id == "agent-handoff" })
        #expect(control.label == "Handoff")
        let icon = try #require(control.frame)
        let close = try #require(header.first { $0.label == "Close conversation" }?.frame)
        #expect(icon.maxX <= close.minX && close.minX - icon.maxX < 18)
        #expect(AstraResources.icon("handoff") != nil)
        #expect(AstraResources.icon("side-chat") != nil)
        // The side editor must coexist with the original busy assignment.
        // Dismissing it must preserve that editor and the handoff recipient.
        let editor = try #require(view.views(NSTextView.self).first { $0.isEditable && $0.string == draft.text })
        try await view.pressWidget("Open Side Chat")
        try await view.wait(for: "separate side editor") {
            view.views(NSTextView.self).contains { $0.isEditable && $0 !== editor && $0.string.isEmpty } &&
                view.widgetElements().contains { $0.id == "side-chat-close" }
        }
        try await view.pressWidget("Close side chat")
        try await view.wait(for: "original assignment and draft") {
            visible("opus") && !view.widgetElements().contains { $0.id == "side-chat-close" }
        }
        #expect(view.views(NSTextView.self).contains { $0 === editor && $0.string == draft.text })
        #expect(workspace.sheet?.agent === selection)
        #expect(await peer.writes.isEmpty)
        let hit = WorkspaceSearchHit(id: "earlier", sessionID: "main", conversationID: source.id, sourceID: "old",
                                     kind: "message", speaker: source.name, agentName: source.name,
                                     sessionTitle: "Orders", projectName: nil, timestampMs: nil,
                                     prefix: "Earlier ", matched: "invoice", suffix: "")
        selection.searchDetail = WorkspaceSearchDetail(hit: hit, target: source.target,
                                                        text: hit.snippet, truncated: false)
        try await view.wait(for: "read-only result") {
            view.widgetElements().contains { $0.label == "Show chat" }
        }
        #expect(!view.widgetElements().contains { $0.id == "agent-handoff" || $0.id == "agent-side-chat-open" })
        try await view.pressWidget("Show chat")
        try await view.wait(for: "live chat with handoff") {
            visible("opus") && view.widgetElements().contains { $0.id == "agent-handoff" }
        }
        selection.workspaceTab = .timeline
        try await view.wait(for: "no conversation actions in Timeline") {
            !view.widgetElements().contains { $0.id == "agent-handoff" || $0.id == "agent-side-chat-open" }
        }
        selection.workspaceTab = .transcript
        try await view.wait(for: "header and draft") { visible("opus") }
        try await preview(view, name: "conversation")
        let destination = codex(state)
        let gate = await peer.pause()
        defer { gate.finish() }
        let submit = Task { try await workspace.chat.handoff(review, selection: destination, note: "  Verify tax.  ", id: "once") }
        try await view.wait(for: "pending assignment change") { workspace.chat.hasChatWrites }
        await #expect(throws: NativeHostError.overloaded) {
            try await workspace.chat.handoff(review, selection: destination, note: "", id: "duplicate")
        }
        #expect(!workspace.chat.canSend(source))
        gate.finish()
        try await submit.value
        try await view.wait(for: "new provider with original draft") { visible("gpt-6") }
        let live = try #require(host.snapshot?.agents[2])
        #expect(workspace.sheet?.agent === selection)
        #expect(selection.node.hostAgent?.handoffID == "once")
        #expect(live.handoffID == "once")
        #expect(live.messages == source.messages)
        #expect(live.target.sessionID != source.target.sessionID)
        #expect(workspace.chat.drafts.drafts(for: live.target).draft === draft)
        #expect(draft.text == "Private unsent draft")
        #expect(workspace.chat.drafts.drafts(for: state.agents[0].target).draft.text.isEmpty)
        #expect(!workspace.chat.hasChatWrites && host.pendingTransfers.isEmpty)
        #expect(!workspace.chat.canSend(source))
        let writes = await peer.writes
        try #require(writes.count == 1)
        let json = try #require(JSONSerialization.jsonObject(with: writes[0]) as? [String: Any])
        #expect(Set(json.keys) == ["v", "id", "op", "target", "revision", "provider", "account", "model", "note"])
        #expect(json["op"] as? String == "handoff")
        #expect(json["revision"] as? Int == 7)
        #expect(json["note"] as? String == "Verify tax.")
        #expect(try JSONDecoder().decode(NativeTargetPayload.self, from: writes[0]).target == source.target)
        try await view.wait(for: "new event feed") { host.events(for: live.target).hasPage }
        #expect(await peer.feeds.contains(live.target))
        try #require(workspace.showAgent(state.agents[0].target))
        try await view.wait(for: "orchestrator has no handoff") {
            view.widgetElements().contains { $0.id == "chat-composer-model" } &&
                !view.widgetElements().contains { $0.id == "agent-handoff" }
        }
        try #require(workspace.showAgent(state.agents[1].target))
        try await view.wait(for: "coordinator handoff") { view.widgetElements().contains { $0.id == "agent-handoff" } }
    }

    @Test func confirmedHandoffCanStopTheExactStreamingTurnDuringRefresh() async throws {
        let state = HandoffFixture.snapshot()
        let peer = ChatPeer(state)
        let host = NativeHostStore(home: scratch.appending(path: "Workspace"), transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        defer { cleanup() }
        await host.refresh()
        let review = try #require(AgentHandoff(state.agents[2]))

        var later = NativeHostSnapshot(ownerID: state.ownerID, homeID: state.homeID, cursor: state.cursor + 1,
                                       service: state.service, readOnly: false, observedAtMs: state.observedAtMs + 1)
        later.agents = state.agents
        later.providers = state.providers
        let gate = await peer.overtakeNextProjection(with: later)
        defer { gate.finish() }
        let projection = Task { await host.refresh() }
        let deadline = ContinuousClock.now + .seconds(4)
        while host.isReady {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(host.hasLiveSnapshot)
        await peer.afterWrite(HandoffFixture.continued(later, id: "stop-stream"))
        let submit = Task { try await controller.handoff(review, selection: codex(state), note: "", id: "stop-stream") }
        while await peer.writes.isEmpty {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        gate.finish()
        await projection.value
        try await submit.value
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["handoff"])
        #expect(writes.first?.target == review.id)
        #expect(host.snapshot?.agents[2].handoffID == "stop-stream")
    }

    @Test func pendingAndCrossProviderHandoffsRequireHostProof() async throws {
        var state = HandoffFixture.snapshot()
        state.agents[2].handoffPending = true
        let source = state.agents[2]
        let next = HandoffFixture.continued(state, id: "confirmed")
        func node(_ snapshot: NativeHostSnapshot) throws -> GraphNode {
            let graph = GraphModel(try PortfolioSnapshot(native: snapshot, home: scratch))
            return try #require(graph.nodes.first { $0.hostAgent?.id == source.id })
        }
        let selection = GraphAgentSelection(node: try node(state))
        #expect(try selection.matches(node(next)))
        var changed = next
        changed.agents[2].handoffID = nil
        #expect(try !selection.matches(node(changed)))
        changed = next
        changed.agents[2].parentID = "other"
        #expect(try !selection.matches(node(changed)))
        changed = next
        changed.agents[2].projectID = "another"
        #expect(try !selection.matches(node(changed)))
        selection.adoptHandoff(try node(next))
        #expect(selection.node.hostAgent?.handoffID == "confirmed")
        changed = next
        changed.agents[2] = NativeAgent(target: next.agents[2].target, name: source.name,
                                        role: source.role, provider: "cursor", state: "busy",
                                        parentID: source.parentID, projectID: source.projectID)
        changed.agents[2].handoffID = "confirmed"
        #expect(try !selection.matches(node(changed)))
        let (_, controller, peer) = try await open(state)
        defer { cleanup() }
        #expect(!controller.canDisplayStop(source.target))
        #expect(!controller.canDisplaySend(source))
        let review = try #require(AgentHandoff(source))
        await #expect(throws: NativeHostError.stale) {
            try await controller.handoff(review, selection: codex(state), note: "", id: "busy")
        }
        #expect(await peer.writes.isEmpty)
    }

    private func preview<Content: View>(_ view: HostedView<Content>, name: String) async throws {
        guard let root = ProcessInfo.processInfo.environment["MX_HANDOFF_PREVIEW_DIR"], !root.isEmpty else { return }
        try await Task.sleep(for: .milliseconds(100))
        view.host.layoutSubtreeIfNeeded()
        let bounds = view.host.bounds
        let bitmap = try #require(view.host.bitmapImageRepForCachingDisplay(in: bounds))
        view.host.cacheDisplay(in: bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: root).appending(path: name + ".png"))
    }
}

extension AgentHandoffTests {
    @Test func pickerSendsReviewedEffortAndOptionsOnlyOnConfirmationAndAllowsRejectedRetry() async throws {
        let state = HandoffFixture.snapshot()
        let (host, controller, peer) = try await open(state)
        defer { cleanup() }
        let review = try #require(AgentHandoff(state.agents[2]))
        let picker = AgentHandoffPicker(review: review, host: host, controller: controller)
        let view = HostedView(picker.environment(\.accessibilityEnabled, true).environment(\.colorScheme, .light),
                              width: 620, height: 475)
        view.window.appearance = NSAppearance(named: .aqua)
        defer { view.close() }
        func button(_ id: String) -> HostedWidgetElement? { view.widgetElements().first { $0.id == id } }
        try await view.wait(for: "all provider groups") {
            view.widgetElements().filter { $0.id.hasPrefix("models-choice-") }.count == 5
        }
        #expect(button("models-choice-claude-opus") == nil)
        #expect(button("handoff-confirm")?.isEnabled == false)
        let direction = "Direction for the new model (optional)"
        func note() -> ComposerPasteEditor? {
            view.views(ComposerPasteEditor.self).first { $0.isEditable && $0.accessibilityIdentifier() == "handoff-note" }
        }
        #expect(note()?.accessibilityLabel() == direction)
        try #require(button("models-choice-codex-gpt-6")).press()
        try await view.selectAstraMenu("models-effort", option: "High")
        try await view.selectAstraMenu("handoff-options", option: "Full")
        try await view.wait(for: "selected destination") { button("handoff-confirm")?.isEnabled == true }
        #expect(button("models-effort")?.value == "High")
        #expect(await peer.writes.isEmpty)
        let editor = try #require(note())
        try #require(view.window.makeFirstResponder(editor))
        #expect(view.window.firstResponder === editor)
        editor.insertText("SERVICE_TOKEN=" + UUID().uuidString, replacementRange: editor.selectedRange())
        #expect(editor.string.isEmpty && editor.undoManager?.canUndo == false)
        editor.insertText("Check the tax calculation first.", replacementRange: NSRange(location: 0, length: 0))
        try await preview(view, name: "picker")
        await peer.rejectNext()
        try await view.clickButton("Handoff")
        try await view.wait(for: "rejection with retry") {
            view.widgetElements().contains { $0.value == "Review the pending action." } &&
                button("handoff-confirm")?.isEnabled == true
        }
        try await preview(view, name: "rejected")
        #expect(host.snapshot?.agents[2].provider == "claude")
        #expect(button("models-effort")?.value == "High")
        #expect(await peer.writes.count == 1)
        try await view.clickButton("Handoff")
        try await view.wait(for: "fresh session") { host.snapshot?.agents[2].provider == "codex" }
        #expect(host.snapshot?.agents[2].preferences?.effort == "high")
        #expect(host.snapshot?.agents[2].preferences?.options == ["detail": "Full"])
        let writes = await peer.writes
        try #require(writes.count == 2)
        for data in writes {
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["provider"] as? String == "codex")
            #expect(json["account"] as? String == "private-codex")
            #expect(json["model"] as? String == "gpt-6")
            #expect(json["effort"] as? String == "high")
            #expect(json["options"] as? [String: String] == ["detail": "Full"])
            #expect(json["note"] as? String == "Check the tax calculation first.")
            #expect(json["permission"] == nil)
        }
    }

    @Test func selectionAndCancelAreLocalAndAChangedAccountForcesReselection() async throws {
        var state = HandoffFixture.snapshot("interrupted")
        let (host, controller, peer) = try await open(state)
        defer { cleanup() }
        let review = try #require(AgentHandoff(state.agents[2]))
        let picker = AgentHandoffPicker(review: review, host: host, controller: controller)
        let view = HostedView(picker.environment(\.accessibilityEnabled, true)
            .environment(\.colorScheme, .dark), width: 484, height: 475)
        defer { view.close() }
        view.window.appearance = NSAppearance(named: .darkAqua)
        try await view.clickButton("sonnet")
        func confirm() -> Bool? { view.widgetElements().first { $0.id == "handoff-confirm" }?.isEnabled }
        try await view.wait(for: "same-provider change") { confirm() == true }
        try await preview(view, name: "picker-dark")
        state.providers[1].account = "new-claude"
        await peer.publish(state)
        await host.refresh()
        try await view.wait(for: "changed account") { confirm() == false }
        try await view.clickButton("sonnet")
        try await view.wait(for: "fresh model selection") { confirm() == true }
        try await view.clickButton("Cancel")
        #expect(await peer.writes.isEmpty)
    }

    @Test func anExplicitAccountSwitchOnlyShowsTheMaskedDestinationOnReview() async throws {
        var state = HandoffFixture.snapshot("interrupted")
        state.agents[2].handoffAccountChanged = true
        state.providers[1].accountDisplay = "ab…@ex… · Claude Max"
        let peer = ChatPeer(state)
        let host = NativeHostStore(home: scratch.appending(path: "Workspace"), transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        defer { cleanup() }
        await host.refresh()
        let review = try #require(AgentHandoff(state.agents[2]))
        let view = HostedView(AgentHandoffPicker(review: review, host: host, controller: controller)
            .environment(\.accessibilityEnabled, true), width: 620, height: 540)
        defer { view.close() }
        func account() -> String? { view.widgetElements().first { $0.id == "handoff-account" }?.value }
        try await view.clickButton("gpt-6-mini")
        #expect(account() == nil)
        try await view.clickButton("opus")
        try await view.wait(for: "explicit account change") { account() == "Different account · ab…@ex… · Claude Max" }
        #expect(!view.widgetElements().contains { $0.value.contains("private-claude") })
        try await view.clickButton("Cancel")
        #expect(await peer.writes.isEmpty)
    }

    @Test func aLostResponseCanBeCheckedWithoutResending() async throws {
        let state = HandoffFixture.snapshot("interrupted")
        let (host, controller, peer) = try await open(state)
        defer { cleanup() }
        let review = try #require(AgentHandoff(state.agents[2]))
        let picker = AgentHandoffPicker(review: review, host: host, controller: controller)
        let view = HostedView(picker.environment(\.accessibilityEnabled, true), width: 620, height: 540)
        defer { view.close() }
        await peer.dropNextReply()
        try await view.clickButton("gpt-6-mini")
        try await view.clickButton("Handoff")
        try await view.wait(for: "uncertain delivery") {
            view.widgetElements().contains { $0.value.hasPrefix("Handoff unconfirmed") }
        }
        #expect(!view.widgetElements().contains { $0.id == "handoff-confirm" && $0.isEnabled })
        try await view.clickButton("Check status")
        try await view.wait(for: "settled transfer") { host.snapshot?.agents[2].handoffID != nil }
        #expect(host.snapshot?.agents[2].preferences?.model == "gpt-6-mini")
        #expect(await peer.writes.count == 1)
    }
}



extension AgentHandoffTests {
    @Test func handoffStatusIsVisibleAndCannotBeReplayed() async throws {
        var agent = HandoffFixture.snapshot().agents[2]
        let token = String(repeating: "a0", count: 32)
        let progress = "Handoff requested. Waiting for the current turn to stop."
        let failure = "Handoff stopped. Review this task."
        let notice = "Handoff · Continuation queued."
        agent.messages = [
            NativeMessage(id: "handoff-" + token, role: "system", text: progress, status: "completed"),
            NativeMessage(id: "handoff-" + token + "-tool", role: "system", text: "Tool", status: "completed"),
            NativeMessage(id: "handoff-" + String(repeating: "f", count: 64), role: "system", text: failure, status: "failed"),
            NativeMessage(id: "handoff-notice-" + token, role: "system", text: notice, status: "sent"),
            NativeMessage(id: "handoff-" + String(repeating: "z", count: 64), role: "system", text: "Invalid", status: "completed")
        ]
        let rows = ChatTranscript.rows(for: agent)
        let notices = rows.filter { $0.role == .handoff }
        #expect(notices.map(\.text) == [progress, failure, notice])
        #expect(notices.allSatisfy { ChatReplay.unavailableReason(for: $0) != nil })
        #expect(ChatTranscript.recent(rows).isEmpty)
        let view = HostedView(ChatMessageRows(messages: rows).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "handoff notices") {
            view.widgetElements().filter { $0.id == "chat-handoff-notice" }.count == 3
        }
    }

    @Test func ineligibleSourceOrMissingProviderNeverOffersAnUnreviewedWrite() async throws {
        var state = HandoffFixture.snapshot("interrupted")
        state.agents[2].canHandoff = false
        state.agents[2].handoffUnavailable = "Resolve pending approvals first."
        let (host, controller, peer) = try await open(state)
        defer { cleanup() }
        let review = try #require(AgentHandoff(state.agents[2]))
        let view = HostedView(AgentHandoffPicker(review: review, host: host, controller: controller)
            .environment(\.accessibilityEnabled, true), width: 480, height: 300)
        defer { view.close() }
        try await view.wait(for: "precise blocker") {
            view.widgetElements().contains { $0.value == "Resolve pending approvals first." }
        }
        state.agents[2].canHandoff = true
        state.agents[2].handoffUnavailable = nil
        state.providers = []
        await peer.publish(state)
        try await view.clickButton("Check status")
        try await view.wait(for: "setup guidance") {
            view.widgetElements().contains { $0.value.hasPrefix("No other model is available") }
        }
        #expect(!view.widgetElements().contains { $0.id == "handoff-confirm" && $0.isEnabled })
        #expect(await peer.writes.isEmpty)
    }

    @Test func aLargeCatalogKeepsTheNoteAndActionsReachable() async throws {
        var state = HandoffFixture.snapshot()
        state.providers[0].models += (0...100).map { "regional/model-\($0)" }
        let (host, controller, peer) = try await open(state)
        defer { cleanup() }
        let review = try #require(AgentHandoff(state.agents[2]))
        let view = HostedView(AgentHandoffPicker(review: review, host: host, controller: controller)
            .environment(\.accessibilityEnabled, true), width: 480, height: 390)
        defer { view.close() }
        func control(_ id: String) -> HostedWidgetElement? { view.widgetElements().first { $0.id == id } }
        try await view.wait(for: "catalog paging") { control("models-next") != nil }
        try #require(control("models-choice-codex-gpt-6")).press()
        try await view.wait(for: "selection") { control("models-effort") != nil }
        try await preview(view, name: "compact")
        let window = view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil)).insetBy(dx: -1, dy: -1)
        let filters = view.views(NSTextField.self).filter(\.isEditable)
        let notes = view.views(ComposerPasteEditor.self).filter(\.isEditable)
        try #require(filters.count == 1 && notes.count == 1)
        #expect(filters[0].placeholderString == "Filter models")
        #expect(notes[0].accessibilityIdentifier() == "handoff-note")
        let note = try #require(notes[0].enclosingScrollView)
        for field in [filters[0], note] as [NSView] {
            let frame = view.window.convertToScreen(field.convert(field.bounds, to: nil))
            #expect(!frame.isEmpty && window.contains(frame))
        }
        for id in ["models-next", "models-effort", "handoff-options",
                   "handoff-confirm", "handoff-cancel"] {
            let item = try #require(control(id))
            let rect = try #require(item.frame)
            #expect(item.isEnabled && !rect.isEmpty && window.contains(rect), "Clipped \(id)")
        }
        try #require(control("models-next")).press()
        try await view.wait(for: "next page") { control("models-previous")?.isEnabled == true }
        #expect(control("handoff-confirm")?.isEnabled == true)
        #expect(await peer.writes.isEmpty)
    }
}
