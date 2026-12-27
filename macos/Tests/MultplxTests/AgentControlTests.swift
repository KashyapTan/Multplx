import SwiftUI
import Testing
@testable import Multplx

private actor ControlPeer: NativeHostTransport {
    private var snapshot: NativeHostSnapshot
    private(set) var writes: [Data] = []
    private var disconnect = false

    init(_ snapshot: NativeHostSnapshot) { self.snapshot = snapshot }
    func publish(_ next: NativeHostSnapshot) { snapshot = next }
    func loseNextReceipt() { disconnect = true }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        switch frame?["op"] as? String {
        case "hello", "snapshot":
            let state = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(state)}"#.utf8)
        default:
            writes.append(request)
            if disconnect {
                disconnect = false
                throw NativeHostError.disconnected
            }
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","cursor":1,"status":"saved","message":"Recorded"}"#.utf8)
        }
    }
}

@MainActor
private struct ControlFixture {
    let peer: ControlPeer
    let host: NativeHostStore
    let store: PortfolioStore
    let chat = ChatController()
    let snapshot: PortfolioSnapshot
    let model: GraphModel
    let leaf: PortfolioTask
    let selection: GraphAgentSelection
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    init(_ state: NativeHostSnapshot = AgentFixture.snapshot()) async throws {
        peer = ControlPeer(state)
        host = NativeHostStore(home: directory.appending(path: "Workspace"), transport: peer)
        store = PortfolioStore(host: host)
        chat.bind(host: host)
        await host.refresh()
        snapshot = try #require(store.snapshot)
        model = GraphModel(snapshot)
        leaf = try #require(snapshot.tasks.first { $0.nativeTarget?.conversationID == "leaf" })
        selection = GraphAgentSelection(node: try #require(model.byID[leaf.key]))
    }

    func close() { try? FileManager.default.removeItem(at: directory) }

    func show(_ content: some View) -> HostedView<some View> {
        HostedView(content.environment(host).environment(store).environmentObject(chat), width: 1080, height: 760)
    }

    func modal(current: GraphNode?, readOnly: Bool = false, focus: @escaping () -> Void = {}) -> AgentModal {
        AgentModal(selection: selection, current: current, model: model, snapshot: snapshot,
            readOnly: readOnly, stale: false, submissions: GraphAnswerSubmissions(),
            send: { _, _, _ in Issue.record("Unexpected message") },
            answer: { _, _ in Issue.record("Unexpected submission") }, focus: focus, openTask: nil)
    }
}

@MainActor @Suite(.serialized)
struct AgentControlTests {
    @Test func agentModalStandaloneGraphUsesTheCurrentWindow() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        let graph = AgentGraphView(snapshot: fixture.snapshot, focusedTask: fixture.leaf.key,
                                   onMessage: { _, _, _ in Issue.record("Unexpected message") },
                                   onAnswer: { _, _ in Issue.record("Unexpected answer") })
            .environment(\.accessibilityEnabled, true)
        let view = fixture.show(graph)
        defer { view.close() }
        func conversation() -> CGRect? {
            view.widgetElements().first { $0.id == "agent-window" }?.frame
        }
        try await view.wait(for: "standalone agent") { conversation() != nil }
        let frame = try #require(conversation())
        #expect(abs(frame.width - view.host.bounds.width) < 2)
        #expect(abs(frame.height - view.host.bounds.height) < 2)
        #expect(view.window.attachedSheet == nil)
        try await view.pressWidget("Close conversation")
        try await view.wait(for: "standalone graph restored") {
            conversation() == nil && view.views(NSButton.self).contains { $0.accessibilityIdentifier().hasPrefix("agent-branch-") }
        }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func standaloneModalKeepsDirectChatWithoutAnIdentityInspector() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        let view = fixture.show(fixture.modal(current: fixture.selection.node).textSelection(.enabled))
        defer { view.close() }
        try await view.wait(for: "conversation question") { view.displayedText("Include tax?") != nil }
        #expect(fixture.selection.workspaceTab == .transcript)
        #expect(view.displayedText("Identity and ownership") == nil)
        #expect(view.displayedText("attempt-leaf") == nil)
        #expect(view.displayedText("session-leaf") == nil)
        #expect(fixture.selection.node.hostAgent?.requestedModel == "requested")
        #expect(fixture.selection.node.hostAgent?.actualModel == "observed")
        fixture.selection.workspaceTab = .timeline
        try await view.wait(for: "empty timeline") { view.displayedText("No timed events recorded.") != nil }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func replacedAssignmentKeepsOldAnswerDetachedUntilExplicitlyCleared() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        let replacement = GraphModel(try AgentFixture.portfolio(generation: 2))
        let node = try #require(replacement.nodes.first { $0.hostAgent?.id == "leaf" })
        let key = GraphQuestionIdentity(try #require(fixture.snapshot.attention.first))
        fixture.selection.answers[key] = "Only the earlier quote"
        var focused = false
        let view = fixture.show(fixture.modal(current: node, focus: { focused = true }))
        defer { view.close() }
        try await view.wait(for: "changed assignment") {
            view.displayedText { $0.contains("assignment or owner changed") } != nil
        }
        // The center control now lives inside the recipient popover.
        let center = fixture.show(fixture.modal(current: node, readOnly: true, focus: { focused = true }).centerControl
            .environment(\.accessibilityEnabled, true))
        defer { center.close() }
        try await center.wait(for: "disabled center control") {
            center.widgetElements().contains { $0.label == "Center this agent" && !$0.isEnabled }
        }
        fixture.selection.workspaceTab = .task
        try await view.wait(for: "detached answer") { view.displayedText("Only the earlier quote") != nil }
        #expect(!focused)
        #expect(fixture.selection.hasDraft)
        #expect(view.views(NSTextView.self).allSatisfy { !$0.isEditable })
        let draft = try #require(view.displayedText("Only the earlier quote"))
        let rect = draft.convert(draft.bounds, to: view.host)
        try view.click(CGPoint(x: rect.midX, y: rect.maxY + 30)) // Clear unsent answer.
        try await view.wait(for: "draft removed") { !fixture.selection.hasDraft }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func modalTaskExpandsAndCollapsesTheOriginalLongReport() async throws {
        var state = AgentFixture.snapshot()
        let report = "Check the pricing draft.\n\n" + String(repeating: "Fees  ¥25   🎟️ ", count: 180) + "End of report"
        state.agents[2].reason = report
        let fixture = try await ControlFixture(state)
        defer { fixture.close() }
        let view = fixture.show(fixture.modal(current: fixture.selection.node)
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "conversation") { view.displayedText("Include tax?") != nil }
        fixture.selection.workspaceTab = .task
        let preview = try #require(AgentDisclosure.preview(report))
        try await view.wait(for: "collapsed report") { view.displayedText(preview) != nil }
        let reader = try #require(view.displayedText(preview)?.enclosingScrollView)
        func shows(_ text: String) -> Bool { view.displayedText(text, in: reader) != nil }
        #expect(!shows(report))
        try await view.pressWidget("Show full summary")
        try await view.wait(for: "full report") { shows(report) && !shows(preview) }
        try await view.pressWidget("Show less")
        try await view.wait(for: "collapsed again") { shows(preview) && !shows(report) }
        #expect(fixture.host.snapshot?.agents[2].reason == report)
    }

    @Test func taskCardRoutesToOnlyTheReviewedRecipient() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        var opened = [NativeTarget]()
        let target = try #require(fixture.leaf.nativeTarget)
        let card = TaskBoardCard(task: fixture.leaf, selected: true, toggle: {}, chat: { opened.append(target) })
        let view = fixture.show(card.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.pressInboxButton("task-view-agent")
        try await view.wait(for: "one exact chat action") { opened == [target] }
        #expect(view.window.attachedSheet == nil)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func deliveryCheckAfterReplacementNeverReplaysOrClaimsTheSuccessor() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        let agent = try #require(fixture.leaf.nativeAgent)
        let view = fixture.show(AgentLifecycle(agent: agent, readOnly: false)
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "check delivery") {
            view.widgetElements().contains { $0.id == "agent-check-delivery" }
        }
        await fixture.peer.publish(AgentFixture.snapshot(generation: 2))
        try await view.pressWidget("Check delivery")
        try await view.wait(for: "unverified delivery") { view.displayedText("Delivery remains unverified.") != nil }
        #expect(fixture.host.snapshot?.agents[2].target.generation == 2)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func transferReviewExpiresWhenTheOriginalParentChangesOrGainsAPrompt() async throws {
        let state = AgentFixture.snapshot()
        let fixture = try await ControlFixture(state)
        defer { fixture.close() }
        let worker = state.agents[3]
        let transfer = try #require(AgentTransfer.choices(for: worker.target, in: state).first)
        let view = fixture.show(AgentTransferButton(agent: worker))
        defer { view.close() }
        // The menu is the sole content before a transfer. Its intrinsic width
        // drops to zero when the current assignment has no eligible parent.
        try await view.wait(for: "transfer menu") { view.host.fittingSize.width > 20 }

        var prompting = state
        prompting.questions.append(NativeQuestion(id: "pending", target: transfer.previousParent,
            kind: "permission", text: "Create a file?", status: "pending"))
        await fixture.peer.publish(prompting)
        await fixture.host.refresh()
        try await view.wait(for: "menu removed after prompt") { view.host.fittingSize.width < 20 }
        await #expect(throws: NativeHostError.self) {
            try await transfer.submit(host: fixture.host, drafts: ChatDrafts())
        }

        var replaced = state
        replaced.agents[0] = NativeAgent(target: AgentFixture.target("main", execution: "new"),
            name: "Main", role: "orchestrator", provider: "codex", state: "idle")
        await fixture.peer.publish(replaced)
        await fixture.host.refresh()
        try await view.wait(for: "new choices available") { view.host.fittingSize.width > 20 }
        #expect(!transfer.isCurrent(in: replaced))
        await #expect(throws: NativeHostError.self) {
            try await transfer.submit(host: fixture.host, drafts: ChatDrafts())
        }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func teamStopLosingFirstReceiptLeavesOtherTurnsUnsent() async throws {
        var state = AgentFixture.snapshot()
        state.questions = []
        state.agents[1] = NativeAgent(target: AgentFixture.target("scope", turn: "parent-turn"),
            name: "Launch", role: "coordinator", provider: "codex", state: "busy", parentID: "main")
        state.agents[2] = NativeAgent(target: AgentFixture.target("leaf", turn: "child-turn"),
            name: "Details", role: "reviewer", provider: "claude", state: "busy", parentID: "scope")
        let fixture = try await ControlFixture(state)
        defer { fixture.close() }
        let plan = try #require(AgentTeamStop(root: state.agents[1].target, in: state))
        #expect(plan.members.map(\.id) == ["scope", "leaf"])
        let view = fixture.show(AgentTeamStopButton(root: plan.root))
        defer { view.close() }
        try await view.wait(for: "separate team stop control") { view.host.fittingSize.width > 20 }
        await fixture.peer.loseNextReceipt()
        let result = await plan.submit(host: fixture.host)
        #expect(result.count == 2)
        #expect(result.first?.contains("Details · leaf · Stop unconfirmed.") == true)
        #expect(result.last?.contains("Launch · scope · Skipped.") == true)
        #expect(!fixture.host.isReady)
        await fixture.host.refresh()
        #expect(fixture.host.isReady)
        let requests = await fixture.peer.writes
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        let payload = try JSONDecoder().decode(NativeTargetPayload.self, from: request)
        #expect(payload.target == state.agents[2].target)
        let wire = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(wire["id"] as? String == plan.members.last?.requestID)
        #expect(wire["op"] as? String == "stop")

        state.agents[2].parentID = "main"
        await fixture.peer.publish(state)
        await fixture.host.refresh()
        try await view.wait(for: "team stop removed for lone coordinator") { view.host.fittingSize.width < 20 }
        #expect(await fixture.peer.writes.count == 1)
    }

    @Test func pendingQuestionThatBecomesAPermissionCannotReceiveTheOldAnswer() async throws {
        var state = AgentFixture.snapshot()
        let fixture = try await ControlFixture(state)
        defer { fixture.close() }
        let original = try #require(state.questions.first)
        state.questions[0] = NativeQuestion(id: original.id, target: original.target,
            kind: "permission", text: original.text, status: "pending")
        await fixture.peer.publish(state)
        await fixture.host.refresh()
        #expect(fixture.store.snapshot?.attention.isEmpty == true)
        await #expect(throws: WorkspaceFailure.self) {
            try await AgentAnswers.submit(original, text: "Yes", host: fixture.host)
        }
        #expect(await fixture.peer.writes.isEmpty)
        #expect(fixture.host.snapshot?.questions.first?.kind == "permission")
    }

    @Test func staleCardCannotOpenTheReplacementOrFallBackToMain() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        let workspace = Workspace(demo: false, host: fixture.host)
        await fixture.host.refresh()
        workspace.showTask(fixture.leaf.key)
        await fixture.peer.publish(AgentFixture.snapshot(generation: 2))
        await fixture.host.refresh()
        let current = try #require(workspace.store.snapshot?.tasks.first { $0.key == fixture.leaf.key })
        #expect(current.nativeTarget != fixture.leaf.nativeTarget)
        workspace.openTaskChat(fixture.leaf, in: fixture.snapshot)
        #expect(workspace.sheet?.id == WorkspaceSheet.tasks.id)
        #expect(workspace.chat.main != nil)
        #expect(workspace.chatSelection.selectedWorker == nil)
        #expect(await fixture.peer.writes.isEmpty)
    }
}
