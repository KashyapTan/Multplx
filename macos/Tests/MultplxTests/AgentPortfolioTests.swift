import Foundation
import Testing
@testable import Multplx

enum AgentFixture {
    static let home = URL(fileURLWithPath: "/fixture/workspace")
    static func target(_ id: String, generation: UInt64 = 1, revision: UInt64 = 2,
                       owner: String = "owner", execution: String? = nil, turn: String? = nil) -> NativeTarget {
        NativeTarget(homeID: "home-\(id)", ownerID: owner, epoch: 1, conversationID: id,
            taskID: ["main", "scope"].contains(id) ? id : "review", attemptID: "attempt-\(id)",
            generation: generation, revision: revision, executionID: execution ?? "execution-\(id)",
            sessionID: "session-\(id)", turnID: turn)
    }

    static func snapshot(generation: UInt64 = 1, readOnly: Bool = false) -> NativeHostSnapshot {
        var native = NativeHostSnapshot(ownerID: "owner", homeID: "home-main", cursor: 1, service: "foreground",
                                        readOnly: readOnly, observedAtMs: 123_000)
        let main = NativeAgent(target: target("main"), name: "Main", role: "orchestrator", provider: "codex", state: "idle")
        let scope = NativeAgent(target: target("scope"), name: "Launch", role: "coordinator", provider: "codex",
                                state: "idle", parentID: "main")
        let leaf = NativeAgent(target: target("leaf", generation: generation), name: "Details", role: "reviewer",
                               provider: "claude", state: "blocked", parentID: "scope", projectID: "shop",
                               requestedModel: "requested", actualModel: "observed")
        let other = NativeAgent(target: target("other"), name: "Dates", role: "researcher", provider: "cursor",
                                state: "idle", parentID: "main", requestedModel: "selected")
        native.agents = [main, scope, leaf, other]
        native.projects = [NativeProject(id: "shop", name: "Shop", path: "/fixture/Apps/Storefront #7")]
        native.questions = [NativeQuestion(id: "q1", target: leaf.target, kind: "question", text: "Include tax?", status: "pending")]
        native.evidence = [
            NativeEvidence(id: "e1", summary: "Report", path: "report.md", verified: true, target: leaf.target),
            NativeEvidence(id: "e2", summary: "Original", path: nil, verified: true, target: target("leaf", revision: 1)),
            NativeEvidence(id: "e3", summary: "Unconfirmed", path: "check.log", verified: false, target: leaf.target)
        ]
        return native
    }

    static func portfolio(generation: UInt64 = 1) throws -> PortfolioSnapshot {
        try PortfolioSnapshot(native: snapshot(generation: generation), home: home)
    }
}

@Test func nativePortfolioKeepsEvidenceModelAndProjectScopeDistinct() throws {
    let snapshot = try AgentFixture.portfolio()
    #expect(snapshot.tasks.count == 3)
    #expect(snapshot.generatedAt == Date(timeIntervalSince1970: 123))
    #expect(snapshot.primary?.nativeTarget == AgentFixture.target("main"))
    #expect(snapshot.tasks.map(\.updatedAt).compactMap { $0 }.isEmpty)
    let leaf = try #require(snapshot.tasks.first { $0.title == "Details" })
    #expect(leaf.requestedModel == "requested")
    #expect(leaf.actualModel == "observed")
    #expect(leaf.artifacts.map(\.isHistorical) == [false, true])
    #expect(leaf.artifacts[1].evidenceTarget?.revision == 1)
    #expect(leaf.artifacts[1].nativeTarget?.revision == 2)
    #expect(leaf.unavailableEvidence.map(\.evidenceID) == ["e3"])
    #expect(snapshot.artifacts(in: "shop").count == 2)
    #expect(snapshot.tasks.last?.actualModel == nil)
    #expect(snapshot.attention.first?.taskKey == leaf.key)
    #expect(TaskFilter(search: "observed").matches(leaf))
    #expect(TaskSections(snapshot: snapshot, filter: TaskFilter(), history: true).urgent.map(\.id) == [leaf.key])
}

@Test func projectionRejectsAmbiguousAuthorityAndHidesSettledOrStaleQuestions() throws {
    var snapshot = AgentFixture.snapshot()
    snapshot.agents.append(snapshot.agents[2])
    #expect(throws: NativeHostError.self) { try PortfolioSnapshot(native: snapshot, home: AgentFixture.home) }
    snapshot = AgentFixture.snapshot()
    snapshot.questions.append(snapshot.questions[0])
    #expect(throws: PortfolioError.self) { try PortfolioSnapshot(native: snapshot, home: AgentFixture.home) }
    snapshot = AgentFixture.snapshot()
    snapshot.questions = ["saved", "sent", "answered", "superseded"].map {
        NativeQuestion(id: $0, target: AgentFixture.target("leaf"), kind: "question", text: "Tax?", status: $0)
    }
    snapshot.questions.append(NativeQuestion(id: "old", target: AgentFixture.target("leaf", revision: 1),
        kind: "question", text: "Earlier scope", status: "pending"))
    snapshot.questions.append(NativeQuestion(id: "approval", target: AgentFixture.target("leaf"),
        kind: "permission", text: "Allow?", status: "pending"))
    let projection = try PortfolioSnapshot(native: snapshot, home: AgentFixture.home)
    #expect(projection.attention.isEmpty)
    #expect(projection.tasks.flatMap(\.decisions).map(\.state) == ["saved", "sent", "answered", "superseded"])
}

@Test @MainActor func typedAnswerRefusesPermissionAndEveryChangedIdentity() throws {
    let snapshot = AgentFixture.snapshot()
    let q = try #require(snapshot.questions.first)
    let body = try AgentAnswers.payload(q, text: "  Keep this  ", in: snapshot)
    #expect(body.text == "  Keep this  ")
    #expect(throws: WorkspaceFailure.self) { try AgentAnswers.payload(q, text: "\n", in: snapshot) }
    for target in [AgentFixture.target("other"), AgentFixture.target("leaf", owner: "restarted"),
                   AgentFixture.target("leaf", generation: 2), AgentFixture.target("leaf", revision: 3),
                   AgentFixture.target("leaf", execution: "new"), AgentFixture.target("leaf", turn: "next")] {
        let changed = NativeQuestion(id: q.id, target: target, kind: q.kind, text: q.text, status: q.status)
        #expect(throws: WorkspaceFailure.self) { try AgentAnswers.payload(changed, text: "X", in: snapshot) }
    }
    var permission = snapshot
    permission.questions[0] = NativeQuestion(id: q.id, target: q.target, kind: "permission", text: q.text, status: q.status)
    #expect(throws: WorkspaceFailure.self) { try AgentAnswers.payload(permission.questions[0], text: "Yes", in: permission) }
    #expect(throws: WorkspaceFailure.self) {
        try AgentAnswers.payload(q, text: "X", in: AgentFixture.snapshot(readOnly: true))
    }
}

@Test func recoveryAndLifecycleRequireVerifiedMatchingState() throws {
    var snapshot = AgentFixture.snapshot()
    let current = AgentFixture.target("leaf")
    #expect(AgentAction.available(for: current, in: snapshot).isEmpty)
    snapshot.questions = []
    func actions(_ state: String, paused: Bool = false, archived: Bool = false, turn: String? = nil) -> [AgentAction] {
        let target = AgentFixture.target("leaf", turn: turn)
        snapshot.agents[2] = NativeAgent(target: target, name: "Details", role: "reviewer", provider: "claude",
                                         state: state, parentID: "scope", paused: paused, archived: archived)
        return AgentAction.available(for: target, in: snapshot)
    }
    #expect(actions("busy", turn: "t") == [.stop])
    #expect(AgentAction.available(for: current, in: snapshot).isEmpty)
    #expect(actions("starting") == [.stop])
    #expect(actions("interrupted", paused: true).contains(.resume))
    #expect(actions("uncertain", paused: true).isEmpty)
    #expect(actions("some-new-state").isEmpty)
    #expect(actions("failed") == [.archive, .retire])
    #expect(actions("cancelled").contains(.retire))
    #expect(AgentAction.retire.detail.contains("unchanged and unused"))
    #expect(AgentAction.retire.detail.contains("All files stay on disk"))
    #expect(AgentAction.retire.detail.contains("Branches and conversation history"))
    let parent = AgentFixture.target("scope")
    snapshot.agents[1] = NativeAgent(target: parent, name: "Launch", role: "coordinator", provider: "codex",
                                     state: "completed", parentID: "main")
    _ = actions("completed")
    #expect(AgentAction.available(for: parent, in: snapshot).contains(.retire))
    _ = actions("busy", turn: "active")
    #expect(!AgentAction.available(for: parent, in: snapshot).contains(.retire))
    #expect(!AgentAction.archive.detail.contains("removes"))
    #expect(actions("failed", archived: true) == [.open])
    #expect(actions("retired", archived: true).isEmpty)
    #expect(actions("idle") == [.endSession, .cancel])
    #expect(AgentAction.available(for: AgentFixture.target("main"), in: snapshot) == [.endSession])
}

private actor AgentPeer: NativeHostTransport {
    let snapshot: NativeHostSnapshot
    var writes = [Data]()
    let dropAnswer: Bool
    init(_ snapshot: NativeHostSnapshot, dropAnswer: Bool = false) {
        self.snapshot = snapshot
        self.dropAnswer = dropAnswer
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let envelope = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        switch envelope?["op"] as? String {
        case "hello", "snapshot":
            let state = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(state)}"#.utf8)
        case "answer", "cancel", "stop", "end_session", "transfer":
            writes.append(request)
            if dropAnswer { throw NativeHostError.disconnected }
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","cursor":1,"status":"saved","message":"Saved"}"#.utf8)
        default: throw NativeHostError.invalidFrame
        }
    }
}

@Test @MainActor func typedWritesCarryExactRecipientAndStableAnswerIdentity() async throws {
    let peer = AgentPeer(AgentFixture.snapshot())
    let host = NativeHostStore(home: AgentFixture.home, transport: peer)
    let workspace = Workspace(demo: false, host: host)
    await host.refresh()
    let item = try #require(workspace.store.snapshot?.attention.first)
    try await workspace.answer(item, "Omit tax")
    try await workspace.answer(item, "Omit tax")
    let target = AgentFixture.target("other")
    _ = try await AgentAction.cancel.perform(on: target, host: host, id: "cancel-test")
    await #expect(throws: NativeHostError.self) {
        try await AgentAction.cancel.perform(on: AgentFixture.target("other", turn: "stale"), host: host, id: "invalid")
    }
    let writes = await peer.writes
    #expect(writes.count == 3)
    let body = try #require(JSONSerialization.jsonObject(with: writes[0]) as? [String: Any])
    let duplicate = try #require(JSONSerialization.jsonObject(with: writes[1]) as? [String: Any])
    #expect(body["id"] as? String == duplicate["id"] as? String)
    #expect(body["op"] as? String == "answer")
    #expect(body["question_id"] as? String == "q1")
    #expect(body["text"] as? String == "Omit tax")
    #expect(try JSONDecoder().decode(NativeTargetPayload.self, from: writes[0]).target == AgentFixture.target("leaf"))
    #expect(try JSONDecoder().decode(NativeTargetPayload.self, from: writes[2]).target == target)
}

@Test @MainActor func checkingDeliveryAfterLostAnswerNeverReplaysIt() async throws {
    let native = AgentFixture.snapshot()
    let peer = AgentPeer(native, dropAnswer: true)
    let host = NativeHostStore(home: AgentFixture.home, transport: peer)
    await host.refresh()
    await #expect(throws: NativeHostError.self) {
        _ = try await AgentAnswers.submit(native.questions[0], text: "No", host: host)
    }
    #expect(!host.isReady)
    await host.refresh()
    #expect(host.isReady)
    #expect(await peer.writes.count == 1)
}

@Test @MainActor func teamStopListsOnlySelectedBranchAndSkipsReplacementTurn() async throws {
    func busy(_ id: String, parent: String, turn: String) -> NativeAgent {
        NativeAgent(target: AgentFixture.target(id, turn: turn), name: id, role: id == "scope" ? "coordinator" : "reviewer",
                    provider: "codex", state: "busy", parentID: parent)
    }
    var original = AgentFixture.snapshot()
    original.questions = []
    original.agents[1] = busy("scope", parent: "main", turn: "owner-turn")
    original.agents[2] = busy("leaf", parent: "scope", turn: "old")
    original.agents[3] = busy("other", parent: "main", turn: "other-task")
    original.agents.append(busy("nested", parent: "leaf", turn: "nested-turn"))
    let scope = original.agents[1].target
    let plan = try #require(AgentTeamStop(root: scope, in: original))
    #expect(plan.members.map(\.id) == ["scope", "leaf", "nested"])
    #expect(AgentTeamStop(root: original.agents[3].target, in: original) == nil)
    var changed = original
    changed.agents[2] = busy("leaf", parent: "scope", turn: "replacement")
    let peer = AgentPeer(changed)
    let host = NativeHostStore(home: AgentFixture.home, transport: peer)
    await host.refresh()
    let outcomes = await plan.submit(host: host)
    #expect(outcomes.count == 3)
    #expect(outcomes.filter { $0.contains("Skipped") }.count == 1)
    let writes = await peer.writes
    #expect(try writes.map { try JSONDecoder().decode(NativeTargetPayload.self, from: $0).target.turnID }
        == ["nested-turn", "owner-turn"])
    for write in writes {
        let request = try #require(JSONSerialization.jsonObject(with: write) as? [String: Any])
        #expect(request["op"] as? String == "stop")
        #expect(request["text"] == nil)
    }
}

@Test func projectGroupSearchKeepsExactCheckoutAndStaleOwnersAreHistory() throws {
    var native = AgentFixture.snapshot()
    native.groups = [NativeProjectGroup(id: "one", name: "Store group", projectIDs: ["shop"])]
    native.agents[3] = NativeAgent(target: AgentFixture.target("other", owner: "old"), name: "Previous",
                                   role: "researcher", provider: "cursor", state: "idle")
    let portfolio = try PortfolioSnapshot(native: native, home: AgentFixture.home)
    #expect(portfolio.projects.filter { $0.matches("store group") }.map(\.id) == ["shop"])
    #expect(portfolio.tasks.filter(TaskFilter(search: "store GROUP").matches).map(\.title) == ["Details"])
    let old = try #require(portfolio.tasks.last)
    #expect(old.isHistory)
    #expect(!old.canMessage)
    #expect(AgentAction.available(for: native.agents[3].target, in: native).isEmpty)
}

@Test @MainActor func transferRequiresCurrentParentAndNeverSelectsItsOwnSubtree() async throws {
    var snapshot = AgentFixture.snapshot()
    let worker = AgentFixture.target("other")
    let normal = AgentTransfer.choices(for: worker, in: snapshot)
    #expect(normal.count == 1)
    let transfer = try #require(normal.first)
    #expect(transfer.parent == AgentFixture.target("scope"))
    #expect(AgentTransfer.choices(for: AgentFixture.target("main"), in: snapshot).isEmpty)
    #expect(AgentTransfer.choices(for: AgentFixture.target("leaf"), in: snapshot).isEmpty)
    snapshot.agents[1].parentID = "other"
    #expect(AgentTransfer.choices(for: worker, in: snapshot).isEmpty)
    snapshot.agents[1] = NativeAgent(target: AgentFixture.target("scope", execution: "changed"), name: "Launch",
                                     role: "coordinator", provider: "codex", state: "idle", parentID: "main")
    #expect(!transfer.isCurrent(in: snapshot))
    let stalePeer = AgentPeer(snapshot)
    let staleHost = NativeHostStore(home: AgentFixture.home, transport: stalePeer)
    await staleHost.refresh()
    await #expect(throws: NativeHostError.self) { try await transfer.submit(host: staleHost, drafts: ChatDrafts()) }
    #expect(await stalePeer.writes.isEmpty)

    let peer = AgentPeer(AgentFixture.snapshot())
    let host = NativeHostStore(home: AgentFixture.home, transport: peer)
    await host.refresh()
    let drafts = ChatDrafts()
    drafts.draft.text = "Keep this draft"
    await #expect(throws: WorkspaceFailure.self) { try await transfer.submit(host: host, drafts: drafts) }
    #expect(drafts.draft.text == "Keep this draft")
    #expect(await peer.writes.isEmpty)
    drafts.draft.text = ""
    _ = try await transfer.submit(host: host, drafts: drafts)
    _ = try await AgentAction.endSession.perform(on: worker, host: host, id: "end-test")
    let writes = await peer.writes
    #expect(writes.count == 2)
    struct TransferRequest: Decodable { let target, parent: NativeTarget; let op: String }
    let wire = try JSONDecoder().decode(TransferRequest.self, from: writes[0])
    #expect(wire.op == "transfer")
    #expect(wire.target == worker)
    #expect(wire.parent == AgentFixture.target("scope"))
    let end = try #require(JSONSerialization.jsonObject(with: writes[1]) as? [String: Any])
    #expect(end["op"] as? String == "end_session")
    #expect(end["parent"] == nil)
    #expect(end["text"] == nil)
    #expect(try JSONDecoder().decode(NativeTargetPayload.self, from: writes[1]).target == worker)
}

@Test func endingSessionPreservesQueueAndNeedsSavedIdleSession() throws {
    var native = AgentFixture.snapshot()
    let target = AgentFixture.target("other")
    #expect(AgentAction.available(for: target, in: native).contains(.endSession))
    native.agents[3].queue = [NativeQueueItem(id: "pending@1", text: "Retained", held: true)]
    #expect(AgentAction.available(for: target, in: native).isEmpty)
    #expect(AgentTransfer.choices(for: target, in: native).isEmpty)
    native.agents[3].queue = []
    native.agents[3].paused = true
    #expect(AgentAction.available(for: target, in: native).contains(.resume))
    let ended = AgentFixture.target("other", execution: "ended:execution-other")
    native.agents[3] = NativeAgent(target: ended, name: "Dates", role: "researcher", provider: "codex", state: "idle")
    #expect(!AgentAction.available(for: ended, in: native).contains(.endSession))
    let noSession = NativeTarget(homeID: target.homeID, ownerID: target.ownerID, epoch: target.epoch,
        conversationID: target.conversationID, taskID: target.taskID, attemptID: target.attemptID,
        generation: target.generation, revision: target.revision, executionID: target.executionID,
        sessionID: nil, turnID: nil)
    native.agents[3] = NativeAgent(target: noSession, name: "Dates", role: "researcher", provider: "codex", state: "idle")
    #expect(!AgentAction.available(for: noSession, in: native).contains(.endSession))
}

@Test func activityShowsCurrentRecoveryWithoutReopeningResolvedOrArchivedFailures() throws {
    var native = AgentFixture.snapshot()
    native.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Dates", role: "researcher",
                                   provider: "codex", state: "failed", reason: "Provider unavailable")
    let failed = try PortfolioSnapshot(native: native, home: AgentFixture.home)
    #expect(StatusScope.attention.tasks(in: failed).map(\.title) == ["Dates"])
    #expect(!StatusScope.active.tasks(in: failed).contains { $0.title == "Dates" })
    #expect(!StatusScope.completed.tasks(in: failed).contains { $0.title == "Dates" })
    native.agents[3].archived = true
    let archived = try PortfolioSnapshot(native: native, home: AgentFixture.home)
    #expect(StatusScope.attention.tasks(in: archived).isEmpty)
    #expect(StatusScope.attention.tasks(in: try AgentFixture.portfolio()).isEmpty)
}

@Test @MainActor func cancelledQueueDiscardOnlyRemovesReviewedUnsentItem() async throws {
    let main = ChatFixture.agent(state: "idle", turn: nil)
    var cancelled = ChatFixture.agent("cancelled-worker", state: "cancelled", turn: nil)
    let draft = NativeQueueItem(id: "draft@2", text: "same text", held: true)
    let retained = NativeQueueItem(id: "other@1", text: draft.text, held: false)
    cancelled.queue = [draft, retained]
    let snapshot = ChatFixture.projection([main, cancelled])
    let peer = ChatPeer(snapshot)
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/Workspace")
    let host = NativeHostStore(home: home, transport: peer)
    let chat = ChatController()
    chat.bind(host: host)
    await host.refresh()
    #expect(!chat.canManageQueue(cancelled.target))
    #expect(!chat.canSend(cancelled))
    let discard = CancelledQueueDiscard(target: cancelled.target, item: draft)
    #expect(discard.available(in: snapshot))
    let stale = NativeQueueItem(id: "draft@1", text: draft.text, held: true)
    await #expect(throws: NativeHostError.self) {
        try await CancelledQueueDiscard(target: cancelled.target, item: stale).perform(host: host)
    }
    let wrong = CancelledQueueDiscard(target: main.target, item: draft)
    #expect(!wrong.available(in: snapshot))
    var live = ChatFixture.agent("cancelled-worker", state: "idle", turn: nil)
    live.queue = cancelled.queue
    #expect(!discard.available(in: ChatFixture.projection([main, live])))
    #expect(await peer.writes.isEmpty)
    cancelled.queue = [retained]
    await peer.afterWrite(ChatFixture.projection([main, cancelled]))
    try await discard.perform(host: host)
    await #expect(throws: NativeHostError.self) { try await discard.perform(host: host) }
    let writes = await peer.writes
    #expect(writes.map(\.op) == ["delete"])
    #expect(writes.first?.itemID == draft.id)
    #expect(writes.first?.target == cancelled.target)
    #expect(host.snapshot?.agents.last == cancelled)
    #expect(!chat.canSend(cancelled))
}

@Test @MainActor func queuedWorkerCancellationSendsOnlyAnExplicitCancel() async throws {
    var snapshot = AgentFixture.snapshot()
    let target = AgentFixture.target("leaf")
    let queued = NativeQueueItem(id: "saved@0", text: "Unsubmitted", held: false)
    snapshot.agents[2].queue = [queued]
    #expect(!AgentAction.available(for: target, in: snapshot).contains(.cancel)) // pending question
    snapshot.questions = []
    #expect(AgentAction.available(for: target, in: snapshot) == [.cancel])
    let peer = AgentPeer(snapshot)
    let host = NativeHostStore(home: AgentFixture.home, transport: peer)
    await host.refresh()
    _ = try await AgentAction.cancel.perform(on: target, host: host, id: "reviewed")
    let writes = await peer.writes
    try #require(writes.count == 1)
    let request = try #require(JSONSerialization.jsonObject(with: writes[0]) as? [String: Any])
    #expect(request["op"] as? String == "cancel")
    #expect(request["item_id"] == nil)
    #expect(try JSONDecoder().decode(NativeTargetPayload.self, from: writes[0]).target == target)
    snapshot.agents[2] = NativeAgent(target: target, name: "Details", role: "reviewer", provider: "claude",
                                     state: "interrupted", parentID: "scope", paused: true)
    snapshot.agents[2].queue = [queued]
    #expect(AgentAction.available(for: target, in: snapshot) == [.resume, .cancel])
    snapshot.agents[2].queue.append(NativeQueueItem(id: "held@1", text: "Draft", held: true))
    #expect(!AgentAction.available(for: target, in: snapshot).contains(.cancel))
}
