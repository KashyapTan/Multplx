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

    func modal(current: GraphNode?, focus: @escaping () -> Void = {}) -> AgentModal {
        AgentModal(selection: selection, current: current, model: model, snapshot: snapshot,
            readOnly: false, stale: false, submissions: GraphAnswerSubmissions(),
            send: { _, _, _ in Issue.record("Unexpected message") },
            answer: { _, _ in Issue.record("Unexpected submission") }, focus: focus, openTask: nil)
    }
}

@MainActor @Suite(.serialized)
struct AgentControlTests {
    // At the fixed 1080-point test width the modal uses a single header row.
    private enum Tab: CGFloat {
        case tasks = 823, activity = 887, details = 947
        var point: CGPoint { CGPoint(x: rawValue, y: 31) }
    }

    @Test func modalShowsBothModelsAndRevealsOnlyTheSelectedAgentIdentity() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        // Expose the SwiftUI label to the local text selector. The native
        // disclosure and its binding still receive the click.
        let view = fixture.show(fixture.modal(current: fixture.selection.node).textSelection(.enabled))
        defer { view.close() }
        try await view.wait(for: "conversation question") { view.displayedText("Include tax?") != nil }
        try view.click(Tab.details.point)
        try await view.wait(for: "reported model") { view.displayedText("observed") != nil }
        #expect(view.displayedText("requested") != nil)
        #expect(view.displayedText("Launch") != nil)
        #expect(view.displayedText("Blocked") != nil)
        #expect(view.displayedText("attempt-leaf") == nil)

        let identity = try #require(view.displayedText("Identity and ownership"))
        // SwiftUI gives the arrow its own focus frame beside the label.
        // Locate that leading sibling in the same row, even if the text
        // has a backing view nested inside a selection overlay.
        func disclosureFrame(beside label: NSView) -> CGRect? {
            let row = label.convert(label.bounds, to: view.host)
            var child = label
            while let parent = child.superview, child !== view.host {
                let frames = parent.subviews.filter { $0 !== child && !$0.isHidden }
                    .map { $0.convert($0.bounds, to: view.host) }
                    .filter { !$0.isEmpty && $0.maxX <= row.minX && row.minY...row.maxY ~= $0.midY }
                if let arrow = frames.max(by: { $0.maxX < $1.maxX }) { return arrow }
                child = parent
            }
            return nil
        }
        let arrow = try #require(disclosureFrame(beside: identity))
        try view.click(CGPoint(x: arrow.midX, y: arrow.midY))
        try await view.wait(for: "selected attempt") { view.displayedText("attempt-leaf") != nil }
        #expect(view.displayedText("session-leaf") != nil)
        #expect(view.displayedText("attempt-scope") == nil)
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
        try view.click(CGPoint(x: 1014, y: 31)) // Center this agent is disabled on a replaced assignment.
        try view.click(Tab.tasks.point)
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

    @Test func modalActivityExpandsAndCollapsesTheOriginalLongReport() async throws {
        var state = AgentFixture.snapshot()
        let report = "Check the pricing draft.\n\n" + String(repeating: "Fees  ¥25   🎟️ ", count: 180) + "End of report"
        state.agents[2].reason = report
        let fixture = try await ControlFixture(state)
        defer { fixture.close() }
        let view = fixture.show(fixture.modal(current: fixture.selection.node))
        defer { view.close() }
        try await view.wait(for: "conversation") { view.displayedText("Include tax?") != nil }
        try view.click(Tab.activity.point)
        let preview = try #require(AgentDisclosure.preview(report))
        try await view.wait(for: "collapsed activity") { view.displayedText(preview) != nil }
        let activity = try #require(view.displayedText(preview)?.enclosingScrollView)
        // Chat stays mounted behind Activity with another copy of the report.
        // This fixture's only Activity action is the report disclosure.
        func shows(_ text: String) -> Bool { view.displayedText(text, in: activity) != nil }
        #expect(!shows(report))
        func toggle() throws {
            let controls = view.views(NSButton.self).filter {
                $0.enclosingScrollView === activity && $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor
            }
            try #require(controls.count == 1)
            let button = controls[0]
            let rect = button.convert(button.bounds, to: view.host)
            let point = CGPoint(x: rect.midX, y: rect.midY)
            let hit = try #require(view.host.hitTest(view.host.convert(point, to: view.host.superview)))
            try #require(hit.isDescendant(of: button))
            try view.click(point)
        }
        try toggle()
        try await view.wait(for: "full activity") { shows(report) && !shows(preview) }
        try toggle()
        try await view.wait(for: "collapsed again") { shows(preview) && !shows(report) }
        #expect(fixture.host.snapshot?.agents[2].reason == report)
    }

    @Test func taskActionsRouteToTheExactQuestionAndRecipient() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        var replies: [PortfolioAttention] = []
        var messages: [GraphComposeRequest] = []
        var agents: [String] = []
        let view = fixture.show(TaskDetail(task: fixture.leaf, snapshot: fixture.snapshot, readOnly: false,
            reply: { replies.append($0) }, open: { _ in Issue.record("Unexpected preview") },
            message: { messages.append($0) }, showAgent: { agents.append($0) },
            showTask: { _ in Issue.record("Unexpected navigation") }))
        defer { view.close() }
        try await view.wait(for: "task decision") { view.displayedText("Include tax?") != nil }
        let question = try #require(view.displayedText("Include tax?"))
        let rect = question.convert(question.bounds, to: view.host)
        try view.click(CGPoint(x: rect.minX + 64, y: rect.maxY + 28))
        // The task column is centered at a maximum width of 742.
        let edge = view.host.bounds.midX + 371
        try view.click(CGPoint(x: edge - 55, y: 33))
        try view.click(CGPoint(x: edge - 17, y: 33))
        try await view.wait(for: "three task actions") { replies.count == 1 && messages.count == 1 && agents.count == 1 }
        #expect(replies[0].nativeQuestion == fixture.snapshot.attention.first?.nativeQuestion)
        guard case .managedTask(let recipient) = messages[0].recipient else {
            Issue.record("Worker message was redirected to main")
            return
        }
        #expect(recipient.nativeTarget == fixture.leaf.nativeTarget)
        #expect(agents == [fixture.leaf.key])
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func deliveryCheckAfterReplacementNeverReplaysOrClaimsTheSuccessor() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        let agent = try #require(fixture.leaf.nativeAgent)
        let view = fixture.show(AgentInspection(agent: agent, snapshot: fixture.snapshot, readOnly: false))
        defer { view.close() }
        try await view.wait(for: "pending decision") { view.displayedText("Include tax?") != nil }
        await fixture.peer.publish(AgentFixture.snapshot(generation: 2))
        let question = try #require(view.displayedText("Include tax?"))
        let rect = question.convert(question.bounds, to: view.host)
        // Check delivery follows Identity and Review work.
        try view.click(CGPoint(x: rect.midX, y: rect.maxY + 111))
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

    @Test func workerComposerLosesItsRecipientInsteadOfWritingToMainAfterReassignment() async throws {
        let fixture = try await ControlFixture()
        defer { fixture.close() }
        let request = GraphComposeRequest(mode: .message, recipient: .managedTask(fixture.leaf),
            title: fixture.leaf.title, symbol: "message-square")
        let view = fixture.show(GraphComposeSheet(request: request, workspaceHome: fixture.host.home.path) {
            _, _, _ in Issue.record("Unexpected fallback send")
        })
        defer { view.close() }
        try await view.wait(for: "worker's pending question") { view.displayedText("Include tax?") != nil }
        await fixture.peer.publish(AgentFixture.snapshot(generation: 2))
        await fixture.host.refresh()
        try await view.wait(for: "prior conversation detached") { view.displayedText("Include tax?") == nil }
        #expect(fixture.chat.main != nil)
        #expect(view.views(NSTextView.self).allSatisfy { !$0.isEditable })
        #expect(view.views(NSTextField.self).allSatisfy { !$0.isEditable })
        #expect(await fixture.peer.writes.isEmpty)
    }
}
