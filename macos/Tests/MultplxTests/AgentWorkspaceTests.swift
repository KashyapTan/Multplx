import SwiftUI
import Testing
@testable import Multplx

private enum AgentSample {
    static let brief = "Verify the storefront receipt. Compare https://store.example.org/receipt before delivery."
    static let result = "The receipt matches the invoice."
    static let update = "Checked the discount calculation."
    static let target = AgentFixture.target("leaf")

    static func task(_ target: NativeTarget = AgentSample.target, text: String = brief) -> NativeEventTask {
        NativeEventTask(target: target, parentID: "scope", role: "reviewer", name: "Details",
                        text: text, projectID: "shop", acceptedAtMs: 30_000, state: "blocked",
                        evidenceID: "e1", verified: true, delivered: false,
                        dependencies: [AgentFixture.target("other")])
    }

    static func resultEvent(_ target: NativeTarget = AgentSample.target, text: String = result,
                            status: String = "verified") -> NativeEvent {
        NativeEvent(id: "result", origin: target, target: target, category: "result", kind: "result",
                    status: status, text: text, timestampMs: 95_000, actor: "agent", actorID: target.conversationID,
                    evidenceID: "e1", verified: true)
    }

    static func page(_ target: NativeTarget) -> NativeEventPage {
        if target.taskID == "main" {
            return NativeEventPage(ownerID: "owner", homeID: "home-main", cursor: 1,
                                   counts: NativeEventCounts(), events: [])
        }
        let rows = [
            resultEvent(target),
            NativeEvent(id: "progress", origin: target, target: target, category: "update", kind: "progress",
                        status: "reported", text: update, timestampMs: 70_000, actor: "agent"),
            NativeEvent(id: "decision", origin: target, target: target, category: "question", kind: "question",
                        status: "pending", text: "Include tax?", actor: "agent", questionID: "q1")
        ]
        return NativeEventPage(ownerID: "owner", homeID: "home-main", cursor: 1,
            counts: NativeEventCounts(questions: 1, approvals: 0, results: 1), events: rows, task: task(target))
    }

    static func scope(_ native: NativeHostSnapshot, id: String = "leaf", changed: Bool = false) throws -> AgentWorkspaceScope {
        let snapshot = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let graph = GraphModel(snapshot)
        let node = try #require(graph.nodes.first { $0.hostAgent?.id == id })
        return AgentWorkspaceScope(agent: try #require(node.hostAgent), node: node, model: graph, snapshot: snapshot,
                                   changed: changed, readOnly: native.readOnly || changed)
    }
}

private actor AgentEventPeer: NativeHostTransport {
    struct Operation: Decodable {
        let op: String
        var scoped: Bool?
        var target, origin: NativeTarget?
        var marker: String?
    }

    private(set) var reads = [Operation]()
    private(set) var writes = [Operation]()
    let state: NativeHostSnapshot

    init(_ state: NativeHostSnapshot) { self.state = state }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let op = try JSONDecoder().decode(Operation.self, from: request)
        switch op.op {
        case "hello", "snapshot":
            let snapshot = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(snapshot)}"#.utf8)
        case "read_events":
            reads.append(op)
            guard op.scoped == true, let target = op.target, state.agents.contains(where: { $0.target == target }) else {
                throw NativeHostError.invalidFrame
            }
            let page = String(decoding: try JSONEncoder().encode(AgentSample.page(target)), as: UTF8.self)
            return Data(#"{"v":1,"type":"events","id":"\#(id)","page":\#(page)}"#.utf8)
        default:
            writes.append(op)
            guard op.op == "mark_event" else { throw NativeHostError.invalidFrame }
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","status":"saved","cursor":1,"message":"Saved"}"#.utf8)
        }
    }
}

@MainActor
private struct AgentWorkspaceFixture {
    let peer: AgentEventPeer
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    let model: GraphModel
    let selection: GraphAgentSelection
    let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    init(id: String = "leaf", state: NativeHostSnapshot = AgentFixture.snapshot()) async throws {
        peer = AgentEventPeer(state)
        let host = NativeHostStore(home: scratch.appending(path: "Workspace"), transport: peer)
        workspace = Workspace(demo: false, host: host)
        await host.refresh()
        snapshot = try #require(workspace.store.snapshot)
        model = GraphModel(snapshot)
        selection = GraphAgentSelection(node: try #require(model.nodes.first { $0.hostAgent?.id == id }))
    }

    func close() { try? FileManager.default.removeItem(at: scratch) }

    func open(replacement: GraphNode? = nil) -> HostedView<some View> {
        let modal = AgentModal(selection: selection, current: replacement ?? selection.node, model: model,
            snapshot: snapshot, readOnly: false, stale: false, submissions: GraphAnswerSubmissions(),
            send: workspace.send, answer: workspace.answer, focus: {}, openTask: workspace.showTask)
        return HostedView(modal.environment(workspace).environment(workspace.host)
            .environment(workspace.store).environmentObject(workspace.chat).textSelection(.enabled))
    }
}

@MainActor @Suite(.serialized)
struct AgentWorkspaceTests {
    @Test func recordedParentsAndDirectChildrenDoNotFollowLayoutFallbacks() throws {
        var state = AgentFixture.snapshot()
        state.agents[3].parentID = nil
        let root = try AgentSample.scope(state, id: "main")
        let scope = try AgentSample.scope(state, id: "scope")
        let leaf = try AgentSample.scope(state)
        #expect(root.parent == nil)
        #expect(root.children.map(\.title) == ["Launch"])
        #expect(scope.children.map(\.title) == ["Details"])
        #expect(scope.parent?.isRoot == true)
        #expect(leaf.parent?.title == "Launch")
        #expect(leaf.children.isEmpty)
        #expect(leaf.dependency(AgentFixture.target("other"))?.title == "Dates")
        let earlierPin = AgentFixture.target("other", execution: "earlier", turn: "prior-turn")
        #expect(leaf.dependency(earlierPin)?.hostAgent?.target == AgentFixture.target("other"))
        #expect(leaf.dependency(AgentFixture.target("other", revision: 1)) == nil)
        #expect(leaf.matches(state))
        #expect(!leaf.matches(AgentFixture.snapshot(generation: 2)))
        #expect(try AgentSample.scope(state, changed: true).parent == nil)
    }

    @Test func duplicateLabelsAndEvidenceAreScopedToTheSelectedAttempt() throws {
        var state = AgentFixture.snapshot()
        state.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Details", role: "reviewer",
                                      provider: "claude", state: "idle", parentID: "main")
        let scope = try AgentSample.scope(state)
        #expect(scope.recipient(scope.node) == "Details · leaf")
        #expect(scope.files.map(\.evidenceID) == ["e1", "e2"])
        #expect(scope.verifiedFile(AgentSample.resultEvent())?.displayTitle == "Report")
        #expect(scope.verifiedFile(AgentSample.resultEvent(AgentFixture.target("leaf", revision: 1))) == nil)
        #expect(scope.verifiedFile(AgentSample.resultEvent(AgentFixture.target("other"))) == nil)
        var unverified = AgentSample.resultEvent()
        unverified.verified = false
        #expect(scope.verifiedFile(unverified) == nil)
        #expect(scope.records([unverified, AgentSample.resultEvent(AgentFixture.target("other"))]) == [unverified])
    }

    @Test func onlyTheCurrentOwnerCanRecoverAnUnconfirmedTurn() throws {
        var state = AgentFixture.snapshot()
        state.agents[2] = NativeAgent(target: AgentSample.target, name: "Details", role: "reviewer",
                                     provider: "claude", state: "uncertain", parentID: "scope", paused: true)
        let scope = try AgentSample.scope(state)
        #expect(scope.canControlConversation(in: state))
        #expect(!scope.agent.allowsConversation)
        #expect(!scope.canControlConversation(in: AgentFixture.snapshot(generation: 2)))
        #expect(!scope.canControlConversation(in: nil))
        #expect(try !AgentSample.scope(state, changed: true).canControlConversation(in: state))
        state.agents[2].archived = true
        #expect(try !AgentSample.scope(state).canControlConversation(in: state))
    }

    @Test func timelineNeverInventsAClockOrCarriesTimeAcrossRevisions() {
        var result = AgentSample.resultEvent()
        let task = AgentSample.task()
        #expect(AgentEventTime.elapsed(result, since: task) != nil)
        #expect(AgentEventTime.elapsed(result, since: nil) == nil)
        #expect(AgentEventTime.elapsed(result, since: AgentSample.task(AgentFixture.target("leaf", revision: 1))) == nil)
        result.timestampMs = 29_999
        #expect(AgentEventTime.elapsed(result, since: task) == nil)
        result.timestampMs = nil
        #expect(result.agentDate == nil)
        #expect(AgentEventTime.date(0) == nil)
        #expect(AgentEventTime.date(.max) == nil)
        #expect(AgentSample.page(AgentSample.target).events.map(\.agentLabel) == ["Result", "Progress update", "Question"])
    }

    @Test func browserRequiresAnExplicitWebLinkFromTheCurrentAssignment() throws {
        let scope = try AgentSample.scope(AgentFixture.snapshot())
        let body = "Open https://shop.example.org/receipts, not file:///tmp/notes or https://user:pass@shop.example.org."
        let verified = AgentSample.resultEvent(text: body)
        let links = AgentWebResource.links(in: scope, task: AgentSample.task(), rows: [verified, verified])
        #expect(links.map(\.id) == ["https://store.example.org/receipt", "https://shop.example.org/receipts"])
        let revoked = AgentSample.resultEvent(text: body, status: "revoked")
        var unknown = verified
        unknown.verified = false
        var historical = verified
        historical.target = nil
        let old = AgentSample.task(AgentFixture.target("leaf", generation: 2))
        #expect(AgentWebResource.links(in: scope, task: old, rows: [revoked, unknown, historical]).isEmpty)
        #expect(AgentWorkspaceTab.visible(browser: false) == [.task, .timeline, .results, .files, .activity, .transcript])
        #expect(AgentWorkspaceTab.visible(browser: true).last == .browser)
    }

    @Test func transcriptAndAllDataTabsStayOnOneAssignmentWithoutImplicitEffects() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let worker = fixture.workspace.chat.drafts.drafts(for: AgentSample.target)
        let main = fixture.workspace.chat.drafts.drafts(for: AgentFixture.target("main"))
        worker.draft.text = "Only for the reviewer"
        main.draft.text = "Only for main"
        let view = fixture.open()
        defer { view.close() }
        #expect(fixture.selection.workspaceTab == .transcript)
        try await view.wait(for: "question in direct conversation") { view.displayedText("Include tax?") != nil }

        func visit(_ tab: AgentWorkspaceTab, _ text: String) async throws {
            fixture.selection.workspaceTab = tab
            try await view.wait(for: tab.rawValue) { view.displayedText(text) != nil }
        }
        try await visit(.task, AgentSample.brief)
        #expect(view.displayedText("observed") != nil)
        try await visit(.results, AgentSample.result)
        try await visit(.timeline, AgentSample.update)
        try await visit(.files, "Files and evidence")
        try await visit(.activity, AgentSample.update)
        try await visit(.browser, "https://store.example.org/receipt")
        try await visit(.transcript, "Include tax?")
        let reads = await fixture.peer.reads
        #expect(!reads.isEmpty)
        #expect(reads.allSatisfy { $0.target == AgentSample.target && $0.scoped == true })
        #expect(await fixture.peer.writes.isEmpty)
        #expect(worker.draft.text == "Only for the reviewer")
        #expect(main.draft.text == "Only for main")
    }

    @Test func mainConversationHasItsOwnScopeAndNoImplicitAgentSelection() async throws {
        let fixture = try await AgentWorkspaceFixture(id: "main")
        defer { fixture.close() }
        let view = fixture.open()
        defer { view.close() }
        let host = fixture.workspace.host
        let target = AgentFixture.target("main")
        try await view.wait(for: "root subscription") { host.events(for: target).isCurrent }
        #expect(fixture.selection.workspaceTab == .transcript)
        #expect(view.displayedText("Include tax?") == nil)
        #expect(await fixture.peer.reads.allSatisfy { $0.target == target })
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func emptyRootShowsItsChildrenWithoutInventingMilestonesOrResults() async throws {
        let fixture = try await AgentWorkspaceFixture(id: "main")
        defer { fixture.close() }
        let view = fixture.open()
        defer { view.close() }
        let feed = fixture.workspace.host.events(for: AgentFixture.target("main"))
        try await view.wait(for: "root page") { feed.isCurrent }
        let panes: [(AgentWorkspaceTab, String)] = [
            (.task, "Delegated to"),
            (.timeline, "No timed events recorded."),
            (.results, "No results in these events."),
            (.files, "No verified artifacts for this agent."),
            (.activity, "No activity recorded.")
        ]
        for (tab, expected) in panes {
            fixture.selection.workspaceTab = tab
            try await view.wait(for: expected) { view.displayedText(expected) != nil }
        }
        #expect(feed.task == nil)
        #expect(feed.rows.isEmpty)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func inspectingAPermissionAndHeldQueueDoesNotApproveOrResume() async throws {
        var state = AgentFixture.snapshot()
        let target = AgentSample.target
        let prompt = "Allow the reviewer to read the pricing fixture?"
        state.questions = [NativeQuestion(id: "permission", target: target, kind: "permission",
                                          text: prompt, status: "pending")]
        state.agents[2].reason = "Waiting for access"
        state.agents[2].queue = [NativeQueueItem(id: "held", text: "Preserve my edit", held: true)]
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        fixture.selection.workspaceTab = .task
        let view = fixture.open()
        defer { view.close() }
        try await view.wait(for: "verbatim permission") { view.displayedText(prompt) != nil }
        #expect(view.displayedText("Waiting for access") != nil)
        fixture.selection.workspaceTab = .activity
        try await view.wait(for: "queued item count") { view.displayedText("Queued messages (1)") != nil }
        #expect(fixture.workspace.host.snapshot?.agents[2].queue == state.agents[2].queue)
        #expect(fixture.workspace.host.snapshot?.questions == state.questions)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func replacedTargetIsFrozenEvenWhenNewConversationHasTheSameName() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let node = try AgentSample.scope(AgentFixture.snapshot(generation: 2)).node
        let view = fixture.open(replacement: node)
        defer { view.close() }
        try await view.wait(for: "replacement notice") {
            view.displayedText { $0.contains("assignment or owner changed") } != nil
        }
        #expect(view.displayedText("Include tax?") == nil)
        #expect(view.views(NSTextView.self).allSatisfy { !$0.isEditable })
        fixture.selection.workspaceTab = .task
        try await view.wait(for: "frozen model") { view.displayedText("observed") != nil }
        #expect(view.displayedText("Include tax?") == nil)
        #expect(await fixture.peer.reads.isEmpty)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func explicitReadAndAcknowledgementNeverApproveOrDeliver() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let feed = fixture.workspace.host.events(for: AgentSample.target)
        await feed.refresh()
        let events = feed.rows
        #expect(await fixture.peer.writes.isEmpty)
        for category in ["result", "update"] {
            let row = try #require(events.first { $0.category == category })
            let view = HostedView(AgentWorkspaceMarker(feed: feed, event: row)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center))
            defer { view.close() }
            view.host.layoutSubtreeIfNeeded()
            let reads = await fixture.peer.reads.count
            try view.click(CGPoint(x: view.host.bounds.midX, y: view.host.bounds.midY))
            let deadline = ContinuousClock.now + .seconds(3)
            while await fixture.peer.reads.count == reads {
                try #require(ContinuousClock.now < deadline, "No marker refresh for \(category)")
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let writes = await fixture.peer.writes
        #expect(writes.map(\.op) == ["mark_event", "mark_event"])
        #expect(writes.map(\.marker) == ["read", "acknowledged"])
        #expect(writes.allSatisfy { $0.target == AgentFixture.target("main") && $0.origin == AgentSample.target })
        #expect(fixture.workspace.host.snapshot?.questions.first?.status == "pending")
        #expect(feed.task?.delivered == false)
    }
}
