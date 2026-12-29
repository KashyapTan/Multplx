import Foundation
import Testing
@testable import Multplx

private actor ThreadPeer: NativeHostTransport {
    enum Mode { case success, wrongReceipt, loss, delay }
    private struct Input: Decodable {
        let op: String
        let target: NativeTarget?
        let expected_workspace_session_id, project_id, text: String?
    }
    private struct Output: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var cursor: UInt64?
        var status, message: String?
    }

    private let mode: Mode
    private var state: NativeHostSnapshot
    private(set) var writes = [String]()
    let started = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()

    init(_ mode: Mode, active: Bool) {
        self.mode = mode
        let main: NativeAgent
        if active {
            var busy = ChatFixture.agent()
            busy.projectID = "notes"
            main = busy
        } else {
            let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "blank",
                                      taskID: "main", attemptID: "a", generation: 1, revision: 1,
                                      executionID: "", sessionID: nil, turnID: nil)
            main = NativeAgent(target: target, name: "Main", role: "orchestrator", provider: "codex", state: "idle")
        }
        var snapshot = ChatFixture.projection([main])
        snapshot.workspaceSessionID = main.id
        snapshot.workspaceSessions = [NativeWorkspaceSession(id: main.id, title: "", updatedAtMs: 2,
                                                             activeCount: active ? 1 : 0, pendingCount: 0)]
        if active { snapshot.projects = [NativeProject(id: "notes", name: "Notes", path: "/fixture/notes")] }
        state = snapshot
    }

    static func thread(_ id: String, provider: String = "codex", revision: UInt64 = 1) -> NativeAgent {
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: id,
                                  taskID: id, attemptID: "t", generation: 1, revision: 1,
                                  executionID: "", sessionID: nil, turnID: nil)
        return NativeAgent(target: target, name: "Thread", role: "worker", provider: provider, state: "idle",
                           preferences: NativePreferences(model: "test-model", effort: "low", permission: "read_only",
                                                          permissions: ["read_only"], editable: true, revision: revision,
                                                          providers: ["codex", "claude"]))
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let input = try JSONDecoder().decode(Input.self, from: request)
        let encoder = JSONEncoder()
        if ["hello", "snapshot"].contains(input.op) {
            return try encoder.encode(Output(id: id, type: "snapshot", snapshot: state))
        }
        writes.append(input.op)
        guard input.op == "create_worker_thread", input.target == state.main?.target,
              input.expected_workspace_session_id == state.workspaceSessionID,
              input.project_id == state.main?.projectID, input.text == nil else { throw NativeHostError.stale }
        if mode == .delay {
            started.continuation.yield(())
            for await _ in resume.stream { break }
        }
        var next = Self.thread("thread-" + id)
        next.projectID = input.project_id
        var updated = ChatFixture.projection(state.agents + [next], cursor: state.cursor + 1)
        updated.workspaceSessionID = state.workspaceSessionID
        updated.workspaceSessions = state.workspaceSessions
        updated.projects = state.projects
        state = updated
        if mode == .loss { throw NativeHostError.timedOut }
        return try encoder.encode(Output(id: id, type: "receipt", cursor: state.cursor, status: "saved",
                                         message: mode == .wrongReceipt ? "thread-wrong" : next.id))
    }
}

@MainActor @Suite struct WorkerThreadTests {
    private func run(_ mode: ThreadPeer.Mode = .success, active: Bool = false,
                     _ body: (Workspace, ThreadPeer, WorkerThreadIntent) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            ChatDrafts.flushPendingWrites()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let peer = ThreadPeer(mode, active: active)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults,
                                  noticeDelivery: .init(available: false, authorize: { false }, add: { _ in }, remove: { _ in }))
        await host.refresh()
        let intent = try #require(WorkerThreadIntent(host.snapshot))
        try await body(workspace, peer, intent)
    }

    @Test func createsFromHomeAndSidebarWithoutSendingOrSharingDrafts() async throws {
        for active in [false, true] {
            try await run(active: active) { workspace, peer, intent in
                let chat = workspace.chat
                let creation = chat.threadCreation
                let main = chat.drafts.drafts(for: intent.target)
                main.draft.text = "Main draft"
                let first = try #require(try await creation.open(intent, in: workspace, from: nil))
                let selection = try #require(workspace.sheet?.agent)
                #expect(selection.node.hostAgent?.target == first)
                #expect(selection.node.task?.parentKey == nil)
                #expect(selection.node.hostAgent?.projectID == intent.projectID)
                #expect(selection.node.hostAgent?.messages.isEmpty == true)
                #expect(workspace.store.snapshot?.currentGraphAgents?.contains(selection.node.id) == true)
                let original = chat.drafts.drafts(for: first)
                #expect(original.draft.text.isEmpty)
                original.draft.text = "First draft"
                let second = try #require(try await creation.open(intent, in: workspace, from: selection))
                #expect(second != first && workspace.sheet?.agent?.node.hostAgent?.target == second)
                #expect(first.homeID == second.homeID && first.homeID == intent.target.homeID)
                #expect(ChatDraftKey(first) != ChatDraftKey(second))
                #expect(chat.drafts.drafts(for: second).draft.text.isEmpty)
                #expect(chat.main?.target == intent.target && chat.main?.messages.isEmpty == true)
                #expect(workspace.displayedSessionID == intent.expectedWorkspaceSessionID)
                #expect(await peer.writes == ["create_worker_thread", "create_worker_thread"])
                let shelf = ChatDraftShelf()
                shelf.bind(home: workspace.host.home)
                shelf.reconcile(try #require(chat.snapshot))
                #expect(shelf.drafts(for: first).draft.text == "First draft")
                #expect(shelf.drafts(for: intent.target).draft.text == "Main draft")
            }
        }
    }

    @Test func doubleClickAndLateReceiptCannotOverrideNavigation() async throws {
        try await run(.delay) { workspace, peer, intent in
            let creation = workspace.chat.threadCreation
            let first = Task {
                defer { peer.started.continuation.finish() }
                return try await creation.open(intent, in: workspace, from: nil)
            }
            for await _ in peer.started.stream { break }
            let second = try await creation.open(intent, in: workspace, from: nil)
            #expect(second == nil && creation.pending)
            workspace.showPrimaryChat()
            peer.resume.continuation.yield(())
            let result = try await first.value
            #expect(result == nil && !creation.pending)
            #expect(workspace.sheet?.agent?.node.hostAgent?.target == intent.target)
            #expect(workspace.store.snapshot?.tasks.count == 1)
            #expect(await peer.writes == ["create_worker_thread"])
        }
    }

    @Test func changedProjectInTheSameSessionStopsCreationBeforeTheWrite() async throws {
        try await run(active: true) { workspace, peer, intent in
            var previous = try #require(workspace.host.snapshot)
            previous.agents[0].projectID = nil
            let stale = try #require(WorkerThreadIntent(previous))
            #expect(stale.target == intent.target && stale.projectID != intent.projectID)
            await #expect(throws: NativeHostError.stale) {
                try await workspace.chat.threadCreation.open(stale, in: workspace, from: nil)
            }
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func unavailableDraftStopsCreationBeforeTheWrite() async throws {
        try await run { workspace, peer, intent in
            let draft = workspace.chat.drafts.drafts(for: intent.target).draft
            draft.text = "Keep this"
            ChatDrafts.flushPendingWrites()
            let root = workspace.host.home.deletingLastPathComponent()
            let file = try ChatDraftKey(intent.target).file(in: root.appending(path: "Drafts"))
            try FileManager.default.moveItem(at: file, to: root.appending(path: "moved"))
            let creation = workspace.chat.threadCreation
            await #expect(throws: WorkspaceFailure.self) {
                try await creation.open(intent, in: workspace, from: nil)
            }
            #expect(workspace.sheet == nil && draft.text == "Keep this")
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func uncertainRepliesNeverReplayOrOpenAnotherConversation() async throws {
        for mode in [ThreadPeer.Mode.wrongReceipt, .loss] {
            try await run(mode) { workspace, peer, intent in
                let creation = workspace.chat.threadCreation
                await #expect(throws: ChatFailure.self) {
                    try await creation.open(intent, in: workspace, from: nil)
                }
                #expect(workspace.sheet == nil && !creation.pending)
                #expect(await peer.writes == ["create_worker_thread"])
            }
        }
    }

    @Test func scopedProviderChoiceKeepsTheEditorAndStopsAtFirstMessage() throws {
        let main = ChatFixture.agent()
        let first = ThreadPeer.thread("thread-one")
        var snapshot = ChatFixture.projection([main, first])
        var alternate = NativeProviderInfo(id: "claude", state: "connected")
        alternate.roles = ["worker"]
        alternate.models = ["test-model"]
        alternate.authSource = "cli"
        alternate.supportsCLILogin = true
        alternate.account = "fixture"
        alternate.version = "1"
        snapshot.providers.append(alternate)
        #expect(AgentSettings(agent: first, snapshot: snapshot).eligible.map(\.id) == ["codex", "claude"])
        func node(_ agent: NativeAgent) throws -> GraphNode {
            snapshot.agents = [main, agent]
            let portfolio = try PortfolioSnapshot(native: snapshot, home: FileManager.default.temporaryDirectory)
            return try #require(GraphModel(portfolio).byID[PortfolioTask.key(for: agent.target)])
        }
        let selection = GraphAgentSelection(node: try node(first))
        var next = ThreadPeer.thread(first.id, provider: "claude", revision: 2)
        #expect(selection.matches(try node(next)))
        selection.adoptHandoff(try node(next))
        next.messages = [NativeMessage(id: "1", role: "user", text: "Start", status: "sent")]
        #expect(selection.matches(try node(next)))
        #expect(AgentSettings(agent: next, snapshot: snapshot).eligible.map(\.id) == ["claude"])
        #expect(!next.changedThreadProvider(from: first))
    }
}
