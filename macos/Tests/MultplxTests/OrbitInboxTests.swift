import SwiftUI
import Testing
import UserNotifications
@testable import Multplx

private actor InboxPeer: NativeHostTransport {
    struct Call: Decodable, Sendable {
        let op: String
        let target: NativeTarget?
        let category, before, marker, eventID, questionID, text: String?
        struct Pinned: Decodable, Sendable {
            let id: String
            let origin: NativeTarget
        }
        let selected: Pinned?
        let limit: Int?
        let allow: Bool?
        enum CodingKeys: String, CodingKey {
            case op, target, category, before, marker, text, allow, selected, limit
            case questionID = "question_id", eventID = "event_id"
        }
    }

    struct Frame: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var page: NativeEventPage?
        var cursor: UInt64?
        var status: String?
        var message: String?
    }

    static let leaf = AgentFixture.target("leaf")
    static let other = AgentFixture.target("other")
    static let ask = NativeQuestion(id: "same", target: leaf, kind: "question", text: "Which format?",
                                    status: "pending", choices: ["Print", "Web"])
    static let permit = NativeQuestion(id: "same", target: other, kind: "permission", text: "Read the file?",
                                       status: "pending")
    static let question = event("question", id: "q", status: "pending", questionID: ask.id)
    static let permission = event("permission", id: "p", origin: other, status: "pending",
                                  actor: "provider", questionID: permit.id)
    static let update = event("update", id: "u", kind: "progress")
    static let result = event("result", id: "r", status: "verified", evidenceID: "e1")
    static let history = event("update", id: "old", kind: "blocked")

    static func event(_ category: String, id: String, origin: NativeTarget = leaf,
                      kind: String? = nil, status: String = "reported", actor: String = "agent",
                      questionID: String? = nil, evidenceID: String? = nil) -> NativeEvent {
        NativeEvent(id: id, origin: origin, target: origin, category: category, kind: kind ?? category,
                    status: status, text: "Details for " + id, timestampMs: 1_000,
                    actor: actor, actorID: origin.conversationID, parentID: "scope", correlationID: questionID,
                    questionID: questionID, evidenceID: evidenceID, verified: evidenceID != nil,
                    delivered: status == "delivered")
    }

    var snapshot: NativeHostSnapshot
    var rows: [NativeEvent]
    var calls = [Call]()
    var writes: [Call] { calls.filter { !["hello", "snapshot", "read_events", "read_evidence"].contains($0.op) } }
    var fail: Bool
    let more: Bool
    private var disconnected = false
    private var holdRead = false
    private var held: CheckedContinuation<Void, Never>?

    func withdrawResult() {
        rows.removeAll { $0.id == Self.result.id }
        advance()
    }

    func blockReporting(_ reason: String, projectUnavailable: Bool) {
        for i in snapshot.agents.indices where [Self.leaf, Self.other].contains(snapshot.agents[i].target) {
            snapshot.agents[i].reportingBlocker = reason
        }
        snapshot.inboxCounts = nil
        if projectUnavailable {
            let q = Self.ask
            snapshot.questions[0] = NativeQuestion(id: q.id, target: q.target, kind: q.kind,
                text: q.text, status: "unavailable", choices: q.choices)
            let row = Self.question
            rows[0] = NativeEvent(id: row.id, origin: row.origin, category: row.category, kind: row.kind,
                status: "unavailable", text: row.text + "\n\n" + reason, actor: row.actor, actorID: row.actorID,
                parentID: row.parentID, correlationID: row.correlationID, questionID: row.questionID)
            snapshot.inboxCounts = NativeEventCounts(questions: 0, approvals: 1, results: 1)
        }
        advance()
    }

    func setWorkerAccount(_ account: String) {
        var info = NativeProviderInfo(id: "claude", state: "connected")
        info.account = account
        info.version = "1"
        info.authSource = "cli"
        snapshot.providers = [info]
        advance()
    }

    func setPrompt(_ question: NativeQuestion) { snapshot.questions = [question] }
    func disconnect() { disconnected = true }
    func holdNextPage() { holdRead = true }

    func resumePage() {
        holdRead = false
        held?.resume()
        held = nil
    }

    init(rows: [NativeEvent] = [question, permission, update, result], fail: Bool = false, more: Bool = true) {
        var state = AgentFixture.snapshot()
        state.questions = [Self.ask, Self.permit]
        state.inboxCounts = NativeEventCounts(questions: 1, approvals: 1, results: 1)
        self.snapshot = state
        self.rows = rows
        self.fail = fail
        self.more = more
    }

    func advance(withdrawPermission: Bool = false) {
        var next = NativeHostSnapshot(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: snapshot.cursor + 1,
                                      service: snapshot.service, readOnly: false, observedAtMs: 123_001)
        next.agents = snapshot.agents
        next.providers = snapshot.providers
        next.questions = snapshot.questions
        next.evidence = snapshot.evidence
        next.inboxCounts = snapshot.inboxCounts
        if withdrawPermission {
            next.questions.removeAll { $0.kind == "permission" }
            next.inboxCounts?.approvals = 0
            rows.removeAll { $0.category == "permission" }
        }
        snapshot = next
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let call = try JSONDecoder().decode(Call.self, from: request)
        guard !disconnected else { throw NativeHostError.disconnected }
        calls.append(call)
        let encoder = JSONEncoder()
        switch call.op {
        case "snapshot", "hello":
            return try encoder.encode(Frame(id: id, type: "snapshot", snapshot: snapshot))
        case "read_evidence":
            guard call.target == Self.leaf else { throw NativeHostError.stale }
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "id": id, "type": "artifact", "evidence_id": "e1", "text": "Original report", "truncated": false
            ])
        case "read_events" where rows.count > 100:
            let offset = call.before.flatMap(Int.init) ?? 0
            let end = min(rows.count, offset + (call.limit ?? 40))
            let selected = rows.first { $0.id == call.selected?.id && $0.origin == call.selected?.origin }
            let page = NativeEventPage(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: snapshot.cursor,
                                       counts: snapshot.inboxCounts ?? .init(), events: Array(rows[offset..<end]),
                                       nextBefore: end < rows.count ? String(end) : nil, selected: selected)
            return try encoder.encode(Frame(id: id, type: "events", page: page))
        case "read_events":
            if holdRead { await withCheckedContinuation { held = $0 } }
            let page = NativeEventPage(ownerID: snapshot.ownerID, homeID: snapshot.homeID,
                cursor: snapshot.cursor, counts: snapshot.inboxCounts ?? .init(),
                events: call.before == nil ? rows.filter { call.category == nil || $0.category == call.category } : [Self.history],
                nextBefore: more && call.before == nil && call.category == nil ? "earlier" : nil)
            return try encoder.encode(Frame(id: id, type: "events", page: page))
        case "mark_event":
            if let i = rows.firstIndex(where: { $0.id == call.eventID }) {
                rows[i].read = true
                rows[i].acknowledged = call.marker == "acknowledged"
                if rows[i].category == "result" { snapshot.inboxCounts?.results = 0 }
            }
        case "answer", "decide":
            if fail { fail = false; throw NativeHostError.disconnected }
            snapshot.questions.removeAll { $0.target == call.target && $0.id == call.questionID }
        default: throw NativeHostError.invalidFrame
        }
        advance()
        return try encoder.encode(Frame(id: id, type: "receipt", cursor: snapshot.cursor, status: "saved", message: "Saved"))
    }
}

@Suite(.serialized) @MainActor
struct OrbitInboxTests {
    private typealias Peer = InboxPeer

    private func workspace(_ peer: Peer) async throws -> Workspace {
        try #require(Bundle.main.bundleURL.pathExtension != "app")
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host)
        await host.refresh()
        try #require(host.isReady)
        return workspace
    }

    @Test func inboxSummaryUsesTheCountOfEachCategory() {
        #expect(NativeEventCounts(questions: 1, approvals: 1, results: 1).inboxSummary ==
            "1 open question, 1 approval, 1 unread result")
        #expect(NativeEventCounts(questions: 0, approvals: 2, results: 3).inboxSummary ==
            "0 open questions, 2 approvals, 3 unread results")
    }

    @Test func categoriesKeepOriginalsDistinctAndPrioritizeCurrentWork() throws {
        let settled = Peer.event("question", id: "settled", status: "answered")
        let activity = Peer.event("activity", id: "meta", kind: "evidence")
        let events = [Peer.result, Peer.update, settled, Peer.question, Peer.permission, activity]
        let groups = InboxCategory.all.groups(in: events)
        #expect(groups.map(\.category.title) == ["Questions", "Approvals", "Updates", "Results"])
        #expect(groups.first?.rows.map(\.id) == ["q", "settled"])
        #expect(InboxCategory.question.groups(in: events).count == 1)
        #expect(InboxCategory.all.groups(in: [activity]).isEmpty)
        #expect(InboxCategory.all.filter == nil)
        #expect(InboxCategory.permission.filter == "permission")
        #expect(settled.inboxStatus == "Answer acknowledged")
        #expect(Peer.question.inboxDate == Date(timeIntervalSince1970: 1))
        #expect(Peer.event("question", id: "a", status: "saved").inboxStatus == "Answer saved")
        #expect(Peer.event("question", id: "b", status: "sent").inboxStatus.contains("Awaiting"))
        #expect(Peer.event("permission", id: "c", status: "uncertain").inboxStatus.contains("unconfirmed"))
        var item = Peer.result
        item.target = nil
        #expect(!item.inboxPriority)
        var update = Peer.update
        update.acknowledged = true
        #expect(update.inboxStatus == "Acknowledged")
        let earlier = Peer.event("update", id: "older", kind: "progress")
        let another = Peer.event("update", id: "other", origin: Peer.other, kind: "progress")
        let batches = InboxBatch.group([Peer.update, earlier, another, Peer.history])
        #expect(batches.map(\.id) == ["u", "other", "old"])
        #expect(batches[0].earlier == [earlier])
        let counts = NativeEventCounts(questions: 1, approvals: 1, results: 1)
        #expect(InboxCategory.earlier(in: events, counts: counts).isEmpty)
        #expect(InboxCategory.earlier(in: [Peer.question], counts: counts) == [.permission, .result])
        var snapshot = AgentFixture.snapshot()
        #expect(InboxCategory.all.groups(in: [Peer.history], snapshot: snapshot).isEmpty)
        snapshot.agents[1].paused = true
        #expect(InboxCategory.all.groups(in: [Peer.history], snapshot: snapshot).count == 1)
        snapshot.agents.remove(at: 1)
        #expect(!Peer.history.handledByParent(in: snapshot))
    }

    @Test func reviewKeepsEvidenceAndResponsesOnTheirOwnAssignment() throws {
        var snapshot = AgentFixture.snapshot()
        let portfolio = try AgentFixture.portfolio()
        #expect(Peer.result.evidence(in: snapshot)?.summary == "Report")
        #expect(Peer.result.artifact(in: portfolio)?.sourcePath == "report.md")
        #expect(Peer.result.artifact(in: try AgentFixture.portfolio(generation: 2)) == nil)
        #expect(Peer.update.artifact(in: portfolio) == nil)
        snapshot.evidence.append(snapshot.evidence[0])
        #expect(Peer.result.evidence(in: snapshot) == nil)
        let accepted = Peer.event("result", id: "reviewed", status: "delivered", evidenceID: "e1")
        #expect(accepted.inboxStatus == "Verified · Accepted by parent")
        var personal = accepted
        personal.acceptedByUser = true
        #expect(personal.inboxStatus == "Verified · Accepted by you")
        #expect(personal.acceptanceLabel == "Accepted by you")
        let answer = Peer.event("activity", id: "decision", kind: "decision", actor: "human", questionID: "same")
        let reply = Peer.event("activity", id: "reply", kind: "reply", questionID: "same")
        let wrong = Peer.event("activity", id: "other", origin: Peer.other, kind: "reply", questionID: "same")
        let old = Peer.event("activity", id: "old", origin: AgentFixture.target("leaf", revision: 1),
                             kind: "reply", questionID: "same")
        #expect(Peer.question.responses(in: [wrong, old, reply, answer]) == [answer, reply])
        #expect(Peer.permission.responses(in: [old, answer]).isEmpty)
        #expect(Peer.result.responses(in: [answer]).isEmpty)
        #expect(answer.author(in: snapshot) == "You")
        #expect(reply.author(in: snapshot) == "Details")
        #expect(Peer.permission.author(in: snapshot) == "Cursor")
        #expect(Peer.event("update", id: "h", actor: "host").author(in: snapshot) == "Workspace")
        #expect(Peer.event("update", id: "f", actor: "future").author(in: snapshot) == "Unknown sender")
        let selection = InboxSelection(event: Peer.question, question: Peer.ask)
        #expect(!selection.matches(Peer.permission))
        #expect(selection.matches(Peer.question))
    }

    @Test func disappearingFilteredRowRestoresFocusToASurvivingNeighbor() {
        let another = Peer.event("permission", id: "p2", status: "pending")
        let approved = Peer.event("permission", id: "p", status: "resolved")
        func pending(_ rows: [NativeEvent]) -> InboxListProjection {
            InboxListProjection(category: .permission, search: "pending", rows: rows, requests: [], snapshot: nil)
        }
        let before = pending([Peer.question, Peer.permission, another])
        #expect(before.focus(after: "p", previous: before) == "p")
        #expect(pending([approved, another]).focus(after: "p", previous: before) == "p2")
        #expect(pending([Peer.permission]).focus(after: "p2", previous: before) == "p")
        #expect(pending([approved]).focus(after: "p", previous: before) == nil)
    }

    @Test func onlyApplicationProposalsCanFollowAnOrdinaryMainTurnChange() {
        let target = AgentFixture.target("main", turn: "previous")
        let actor = NativeApplicationAction(id: "proposal", actor: "Main", operation: "set",
                                            conversationID: "main", requesterID: "main")
        let event = NativeEvent(id: "app", origin: target, target: target, category: "permission", kind: "application",
                                status: "pending", text: "Change a preference", actor: "agent", actorID: "main",
                                correlationID: "proposal", applicationAction: actor)
        let selection = InboxSelection(event: event, question: nil)
        var row = event
        row.target = AgentFixture.target("main")
        #expect(selection.acceptsTarget(row))
        row.applicationAction?.validation = "No longer available"
        #expect(selection.acceptsTarget(row))
        for target in [AgentFixture.target("leaf"), AgentFixture.target("main", revision: 3),
                       AgentFixture.target("main", owner: "other"), AgentFixture.target("main", generation: 2),
                       AgentFixture.target("main", execution: "new")] {
            row.target = target
            #expect(!selection.acceptsTarget(row))
        }
        row.target = AgentFixture.target("main")
        row.applicationAction?.requesterID = "different"
        #expect(!selection.acceptsTarget(row))
        var permission = Peer.permission
        permission.target = AgentFixture.target("other", turn: "next")
        #expect(!InboxSelection(event: Peer.permission, question: Peer.permit).acceptsTarget(permission))
    }

    @Test(arguments: ["once", "session", "approved", "denied", "expired"])
    func permissionHistoryDoesNotInferExecutionOrNeedActivityRows(_ scope: String) async throws {
        let decision = scope == "expired" ? nil : scope
        let audit = NativePermissionAudit(choice: decision, decidedAtMs: decision == nil ? nil : 1_000, closedAtMs: 2_000)
        let event = NativeEvent(id: "prompt", origin: Peer.other, category: "permission", kind: "permission",
                                status: "resolved", text: "Use tool?", actor: "provider",
                                correlationID: "correlation", questionID: "codex-input.mcp-scope.example", permissionAudit: audit)
        let expected = ["once": "Allowed once", "session": "Allowed for session", "approved": "Approved",
                        "denied": "Declined", "expired": "Closed · No decision recorded"]
        #expect(event.inboxStatus == expected[scope])
        let peer = Peer(rows: [event], more: false)
        let workspace = try await workspace(peer)
        let feed = workspace.host.events
        await feed.refresh(category: "permission")
        feed.pin(event)
        let selected = try #require(feed.detail)
        #expect(feed.rows == [event])
        #expect(selected.permissionAudit == audit)
        #expect(feed.question(for: selected) == nil)
        let view = HostedView(OrbitInboxDetail(workspace: workspace, selection: .init(event: selected, question: nil),
                                               busy: false, mark: { _, _ in Issue.record("Unexpected mark") })
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "typed decision retained in Approvals") {
            view.displayedText(audit.decision ?? "No decision recorded") != nil
        }
        #expect(!view.widgetElements().contains { $0.id == "chat-allow" || $0.id == "chat-decline" })
        #expect(await peer.writes.isEmpty)
    }

    @Test func reusedPermissionIDRequiresOriginalTurnAndCorrelation() {
        let prompt = Peer.permission
        let matching = Peer.event("activity", id: "resolved", origin: Peer.other,
                                  kind: "decision", actor: "human", questionID: prompt.questionID)
        var unrelated = Peer.event("activity", id: "another", origin: Peer.other,
                                   kind: "decision", actor: "human", questionID: prompt.questionID)
        unrelated.correlationID = "different"
        let anotherTurn = Peer.event("activity", id: "later", origin: AgentFixture.target("other", turn: "next"),
                                     kind: "decision", actor: "human", questionID: prompt.questionID)
        #expect(prompt.responses(in: [unrelated, matching, anotherTurn]) == [matching])
        var legacy = prompt
        legacy.correlationID = nil
        unrelated.correlationID = nil
        #expect(legacy.responses(in: [unrelated]).isEmpty)
    }

    @Test func closedParentPreservesQuestionHistoryAndLiveProviderActions() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let chat = workspace.chat
        let state = chat.inboxDecisions
        let feed = workspace.host.events
        await feed.refresh()
        feed.pin(Peer.question)
        let selection = InboxSelection(event: Peer.question, question: Peer.ask)
        let review = InboxReview(selection: selection, feed: feed)
        try #require(review.accepts(Peer.ask))
        chat.saveReplyDraft("Print", for: Peer.ask)
        let reason = "The parent task is closed. Reopen it before answering."

        // A reporting blocker already invalidates an old pending projection.
        await peer.blockReporting(reason, projectUnavailable: false)
        await workspace.host.refresh()
        let pending = try #require(chat.snapshot)
        let agent = try #require(chat.agent(for: Peer.leaf))
        #expect(Peer.ask.answerBlocker(for: agent) == reason)
        #expect(!pending.actionable(Peer.ask))
        #expect(QuestionsWidgetItem.open(in: pending).isEmpty)
        #expect(!state.canRespond(Peer.ask, via: chat))
        #expect(feed.displayedQuestion(for: Peer.question) == nil)
        #expect(feed.counts.questions == 0 && feed.counts.approvals == 1)
        #expect(workspace.inbox.pendingCount(for: Peer.leaf, in: workspace) == 0)
        #expect(workspace.inbox.pendingCount(for: Peer.other, in: workspace) == 1)
        #expect(throws: WorkspaceFailure.self) { try AgentAnswers.payload(Peer.ask, text: "Print", in: pending) }
        let portfolio = try PortfolioSnapshot(native: pending, home: AgentFixture.home)
        #expect(portfolio.attention.isEmpty)
        #expect(portfolio.tasks.flatMap(\.decisions).map(\.state) == ["unavailable"])
        await state.submit(.answer("Print"), for: Peer.ask, via: chat)
        #expect(await peer.writes.isEmpty)

        // The pinned review updates to the remedy without acquiring a fresh target.
        await peer.blockReporting(reason, projectUnavailable: true)
        await workspace.host.refresh()
        await feed.refresh()
        let unavailable = try #require(selection.current(in: feed))
        #expect(unavailable.text.hasSuffix(reason))
        #expect(!unavailable.inboxPriority && unavailable.inboxStatus == "Unavailable")
        #expect(!selection.acceptsTarget(unavailable))
        #expect(!review.accepts(Peer.ask))
        #expect(chat.questions(for: agent).first?.status == "unavailable")
        #expect(chat.replyDraft(for: Peer.ask) == "Print")
        #expect(feed.counts.questions == 0 && feed.counts.approvals == 1)
        #expect(feed.question(for: Peer.permission) == Peer.permit)
        #expect(state.canRespond(Peer.permit, via: chat))
        await state.submit(.permission(false), for: Peer.permit, via: chat)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["decide"])
        #expect(writes.first?.allow == false)
    }

    @Test func codexInputDoesNotNeedAnOpenParentReportingPath() throws {
        var snapshot = AgentFixture.snapshot()
        let target = AgentFixture.target("scope")
        let index = try #require(snapshot.agents.firstIndex { $0.target == target })
        snapshot.agents[index].reportingBlocker = "Parent closed"
        let input = NativeQuestion(id: "codex-input.prompt", target: target, kind: "question",
                                   text: "Enter input", status: "pending")
        let permission = NativeQuestion(id: "codex-input.mcp-scope.request", target: target, kind: "permission",
                                        text: "Use tool?", status: "pending")
        snapshot.questions = [input, permission]
        #expect(snapshot.actionable(input))
        #expect(snapshot.actionable(permission))
        let answer = try AgentAnswers.payload(input, text: "Data", in: snapshot)
        #expect(answer.questionID == input.id)
        #expect(throws: WorkspaceFailure.self) { try AgentAnswers.payload(permission, text: "Data", in: snapshot) }
    }

    @Test func exactChoiceAndPermissionNeverCrossEvenWithMatchingIDs() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let chat = workspace.chat
        let state = chat.inboxDecisions
        let changed = NativeQuestion(id: Peer.ask.id, target: Peer.leaf, kind: "question",
                                     text: "Different scope", status: "pending")
        await state.submit(.answer(" "), for: Peer.ask, via: chat)
        await state.submit(.answer("Print"), for: changed, via: chat)
        await state.submit(.answer("Allow"), for: Peer.permit, via: chat)
        await state.submit(.permission(true), for: Peer.ask, via: chat)
        #expect(await peer.writes.isEmpty)
        await state.submit(.answer(Peer.ask.choices[1]), for: Peer.ask, via: chat)
        await state.submit(.answer("duplicate"), for: Peer.ask, via: chat)
        await state.submit(.permission(false), for: Peer.permit, via: chat)
        let calls = await peer.writes
        try #require(calls.map(\.op) == ["answer", "decide"])
        #expect(calls.map(\.target) == [Peer.leaf, Peer.other])
        #expect(calls[0].text == "Web")
        #expect(calls[1].allow == false && calls[1].text == nil)
        #expect(calls.allSatisfy { $0.questionID == "same" })
    }

    @Test(arguments: ["once", "session", "deny"])
    func codexScopedConsentRequiresExplicitChoice(_ scope: String) async throws {
        let prompt = NativeQuestion(id: "codex-input.mcp-scope.request", target: AgentFixture.target("main"),
                                    kind: "permission", text: "Use this tool?", status: "pending")
        let peer = Peer()
        await peer.setPrompt(prompt)
        let workspace = try await workspace(peer)
        let chat = workspace.chat
        let view = HostedView(OrbitInboxPermission(question: prompt, controller: chat)
            .environment(\.accessibilityEnabled, true), width: 480, height: 100)
        defer { view.close() }
        await chat.inboxDecisions.submit(.prompt("session"), for: prompt, via: chat)
        #expect(await peer.writes.isEmpty)
        #expect(!view.widgetElements().contains { $0.id == "codex-input-field" })
        let label = scope == "deny" ? "Decline" : (scope == "once" ? "Allow once" : "Allow for session")
        try await view.pressWidget(label)
        try await view.wait(for: "confirmed scope") { chat.snapshot?.questions.isEmpty == true }
        let writes = await peer.writes
        try #require(writes.count == 1)
        #expect(writes.first?.op == (scope == "deny" ? "decide" : "answer"))
        #expect(writes.first?.text == (scope == "deny" ? nil : scope))
        #expect(writes.first?.allow == (scope == "deny" ? false : nil))
    }

    @Test func unconfirmedReplyRequiresExplicitReadBeforeRetry() async throws {
        let peer = Peer(fail: true)
        let workspace = try await workspace(peer)
        let chat = workspace.chat
        let state = chat.inboxDecisions
        chat.saveReplyDraft("  custom  ", for: Peer.ask)
        await state.submit(.answer(chat.replyDraft(for: Peer.ask)), for: Peer.ask, via: chat)
        guard case .check = state.phase(Peer.ask) else { Issue.record("Lost delivery status"); return }
        #expect(!state.canRespond(Peer.ask, via: chat))
        await state.submit(.answer("retry"), for: Peer.ask, via: chat)
        await state.reconcile(Peer.ask, via: chat)
        #expect(await peer.writes.count == 1)
        #expect(state.canRespond(Peer.ask, via: chat))
        #expect(chat.replyDraft(for: Peer.ask) == "  custom  ")
        #expect(chat.replyDraft(for: Peer.permit).isEmpty)
        await state.submit(.answer(chat.replyDraft(for: Peer.ask)), for: Peer.ask, via: chat)
        #expect(await peer.writes.map(\.text) == ["  custom  ", "  custom  "])
    }

    @Test func noticeTargetsArePrivateAndCannotAuthorizeReplacement() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let feed = workspace.host.events
        await feed.refresh()
        let session = workspace.inbox
        let permission = WorkspaceNotice.prompt(Peer.permit, home: workspace.host.home)
        let question = WorkspaceNotice.attention(try #require(workspace.store.snapshot?.attention.first))
        #expect(!session.route(nil, in: workspace))
        #expect(!session.route("github:task", in: workspace))
        #expect(!question.body.contains(Peer.ask.text))
        #expect(!permission.body.contains(Peer.permit.text))
        #expect(session.route(permission.inboxRoute, in: workspace))
        #expect(session.destination(in: workspace) == Peer.permission)
        #expect(session.route(question.inboxRoute, in: workspace))
        #expect(session.destination(in: workspace) == Peer.question)
        let replacement = NativeQuestion(id: Peer.ask.id, target: AgentFixture.target("leaf", generation: 2),
                                         kind: "question", text: Peer.ask.text, status: "pending")
        #expect(session.route(WorkspaceNotice.prompt(replacement, home: nil).inboxRoute, in: workspace))
        #expect(session.destination(in: workspace) == nil)
        #expect(await peer.writes.isEmpty)
    }

    @Test func hostedInboxAndSharedDetailReadOnlyUntilReview() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let feed = workspace.host.events
        let header = HostedView(OrbitInboxButton(workspace: workspace), width: 180, height: 42)
        defer { header.close() }
        #expect(workspace.attentionCount == 3)
        try header.click(CGPoint(x: 90, y: 21))
        try await header.wait(for: "inbox sheet") { workspace.sheet != nil }
        let view = HostedView(OrbitInbox(workspace: workspace), width: 820, height: 660)
        defer { view.close() }
        try await view.wait(for: "host activity") { feed.isCurrent && feed.hasMore }
        await feed.loadMore()
        #expect(feed.rows.last == Peer.history)
        for event in [Peer.question, Peer.permission, Peer.result, Peer.update] {
            let selection = InboxSelection(event: event, question: feed.question(for: event))
            #expect(selection.current(in: feed) == nil)
            feed.pin(event)
            #expect(selection.current(in: feed) == event)
            let detail = HostedView(OrbitInboxDetail(workspace: workspace, selection: selection,
                busy: false, mark: { _, _ in Issue.record("Reading cannot acknowledge") }), width: 510, height: 600)
            try await detail.wait(for: "review with original text") {
                detail.displayedText(selection.question?.text ?? event.text) != nil
            }
            detail.close()
            feed.pin(nil)
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func benignRefreshKeepsInboxGeometryAndDraft(openQuestion: Bool) async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let feed = workspace.host.events
        let draft = "Keep the draft"
        if openQuestion {
            workspace.chat.saveReplyDraft(draft, for: Peer.ask)
            let prompt = WorkspaceNotice.prompt(Peer.ask, home: nil)
            try #require(workspace.inbox.route(prompt.inboxRoute, in: workspace))
        }
        let view = HostedView(OrbitInbox(workspace: workspace), width: 768, height: 620)
        defer {
            view.close()
            Task { await peer.resumePage() }
        }
        func scroll() -> NSScrollView? {
            view.views(NSScrollView.self).first { $0.bounds.width > 500 }
        }
        func editor() -> NSView? {
            if let field = view.inboxSheetViews.compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && $0.stringValue == draft }) {
                return field
            }
            return view.inboxSheetViews.compactMap { $0 as? NSTextView }.first { $0.isEditable && $0.string == draft }
        }
        try await view.wait(for: "loaded Inbox") {
            feed.isCurrent && scroll() != nil && (!openQuestion || (feed.detail == Peer.question && editor() != nil))
        }
        let original = try #require(scroll())
        let frame = view.host.convert(original.bounds, from: original)
        let field = editor()
        await peer.holdNextPage()
        await peer.advance()
        await workspace.host.refresh()
        try await view.wait(for: "holding the newer Inbox page") { feed.isLoading }
        #expect(!feed.isCurrent)
        #expect(feed.question(for: Peer.question) == nil)
        #expect(feed.question(for: Peer.permission) == nil)
        func checkLayout() throws {
            let visible = try #require(scroll())
            #expect(view.host.convert(visible.bounds, from: visible) == frame)
            if openQuestion {
                #expect(editor() === field)
                #expect(workspace.chat.replyDraft(for: Peer.ask) == draft)
            }
        }
        try checkLayout()
        await peer.resumePage()
        try await view.wait(for: "same Inbox at the new cursor") { feed.isCurrent }
        try checkLayout()
        #expect(!openQuestion || feed.detail == Peer.question)
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func displayedReviewCannotSendOnAnOldCursor(permission: Bool) async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let chat = workspace.chat
        let state = chat.inboxDecisions
        let feed = workspace.host.events
        let (row, prompt) = permission ? (Peer.permission, Peer.permit) : (Peer.question, Peer.ask)
        let intent: InboxDecisionState.Intent = permission ? .permission(true) : .answer("Print")
        await feed.refresh()
        feed.pin(row)
        let review = InboxReview(selection: InboxSelection(event: row, question: prompt), feed: feed)
        try #require(review.accepts(prompt))
        await peer.advance()
        await workspace.host.refresh()
        #expect(feed.displayedDetail == row)
        #expect(feed.displayedQuestion(for: row) == prompt)
        #expect(state.canDisplayResponse(prompt, via: chat))
        #expect(!review.accepts(prompt))
        state.respond(intent, for: prompt, via: chat, review: review)
        guard case .failed = state.phase(prompt) else { Issue.record("Deferred stale decision"); return }
        await feed.refresh()
        #expect(review.accepts(prompt))
        feed.pin(nil)
        await state.submit(intent, for: prompt, via: chat, review: review)
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func answerRequiresUnchangedRecipientAndExplicitClickAfterActivity(accountChanged: Bool) async throws {
        let peer = Peer()
        await peer.setWorkerAccount("first")
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        let feed = host.events
        await feed.refresh()
        feed.pin(Peer.question)
        let review = InboxReview(selection: InboxSelection(event: Peer.question, question: Peer.ask), feed: feed)
        try #require(review.accepts(Peer.ask))
        chat.saveReplyDraft("Print", for: Peer.ask)
        if accountChanged { await peer.setWorkerAccount("replacement") }
        else { await peer.advance() }
        await host.refresh()
        #expect(!review.accepts(Peer.ask))
        #expect(chat.inboxDecisions.canDisplayResponse(Peer.ask, via: chat))
        await feed.refresh()
        #expect(review.accepts(Peer.ask) == !accountChanged)
        #expect(chat.replyDraft(for: Peer.ask) == "Print")
        #expect(await peer.writes.isEmpty)
        for _ in 0..<2 {
            await chat.inboxDecisions.submit(.answer("Print"), for: Peer.ask, via: chat, review: review)
        }
        let writes = await peer.writes
        if accountChanged {
            #expect(writes.isEmpty)
            #expect(chat.replyDraft(for: Peer.ask) == "Print")
        } else {
            #expect(writes.map(\.op) == ["answer"])
            #expect(writes.first?.target == Peer.leaf && writes.first?.text == "Print")
        }
    }

    @Test func disconnectedInboxShowsTheHostErrorAndStopsResponses() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let view = HostedView(OrbitInbox(workspace: workspace), width: 768, height: 620)
        defer { view.close() }
        try await view.wait(for: "loaded Inbox") { workspace.host.events.isCurrent }
        await peer.disconnect()
        await workspace.host.refresh()
        try await view.wait(for: "host disconnect message") {
            view.displayedText(NativeHostError.disconnected.message) != nil
        }
        let chat = workspace.chat
        #expect(!chat.inboxDecisions.canDisplayResponse(Peer.permit, via: chat))
        #expect(!chat.inboxDecisions.canRespond(Peer.ask, via: chat))
        #expect(await peer.writes.isEmpty)
    }

    @Test func resultReceiptSurvivesAdjacentActivityUntilTheResultDisappears() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let feed = workspace.host.events
        await feed.refresh()
        feed.pin(Peer.result)
        let selection = InboxSelection(event: Peer.result, question: nil)
        let detail = HostedView(OrbitInboxDetail(workspace: workspace, selection: selection,
                                                  busy: false, mark: { _, _ in Issue.record("Unexpected mark") }))
        defer {
            detail.close()
            Task { await peer.resumePage() }
        }
        try await feed.markRead(Peer.result)
        let read = try #require(selection.current(in: feed))
        try #require(read.read && !read.acknowledged)
        try await detail.wait(for: "read result") { detail.displayedText(read.text) != nil }
        await peer.advance()
        await workspace.host.refresh()
        // Before the page read starts, and also while it is in flight, show
        // the latest confirmed receipt rather than the original unread pin.
        #expect(selection.displayed(in: feed) == read)
        #expect(selection.current(in: feed) == nil)
        await peer.holdNextPage()
        let refresh = Task { await feed.refresh() }
        try await detail.wait(for: "holding the next page") { feed.isLoading }
        #expect(selection.displayed(in: feed) == read)
        #expect(selection.current(in: feed) == nil)
        await #expect(throws: NativeHostError.stale) { try await feed.acknowledge(read) }
        await peer.resumePage()
        await refresh.value
        #expect(selection.current(in: feed) == read)
        #expect(feed.problem == nil)
        #expect(read.artifact(in: workspace.store.snapshot) != nil)
        try await feed.acknowledge(read)
        #expect(selection.current(in: feed)?.acknowledged == true)
        await peer.withdrawResult()
        await workspace.host.refresh()
        await feed.refresh()
        #expect(feed.isCurrent)
        #expect(selection.displayed(in: feed) == nil)
        #expect(selection.current(in: feed) == nil)
        await #expect(throws: NativeHostError.stale) { try await feed.acknowledge(read) }
        #expect(await peer.writes.map(\.marker) == ["read", "acknowledged"])
    }

    @Test func clickingAResultOnlyRecordsReadAndUpdatesTheBadge() async throws {
        let peer = Peer(rows: [Peer.result], more: false)
        let workspace = try await workspace(peer)
        let feed = workspace.host.events
        let view = HostedView(OrbitInbox(workspace: workspace), width: 768, height: 620)
        defer { view.close() }
        try await view.wait(for: "one native result") {
            feed.isCurrent && view.views(NSScrollView.self).contains { $0.bounds.width > 500 }
        }
        let scroll = try #require(view.views(NSScrollView.self).first { $0.bounds.width > 500 })
        let frame = view.host.convert(scroll.bounds, from: scroll)
        #expect(await peer.writes.isEmpty)
        try view.click(CGPoint(x: frame.midX, y: frame.minY + 66))
        try await view.wait(for: "read receipt without delivery") { feed.counts.results == 0 }
        let calls = await peer.writes
        try #require(calls.map(\.op) == ["mark_event"])
        #expect(calls[0].marker == "read")
        #expect(calls[0].eventID == Peer.result.id)
        #expect(calls[0].target == AgentFixture.target("main"))
    }

    @Test func compactInboxLooksPastPrivateActivityAndRoutesAQuestion() async throws {
        let assignment = Peer.event("activity", id: "assigned", kind: "assignment")
        let peer = Peer(rows: [assignment])
        let workspace = try await workspace(peer)
        let view = HostedView(OrbitInbox(workspace: workspace), width: 470, height: 490)
        defer { view.close() }
        try await view.wait(for: "bounded next page") { workspace.host.events.rows.last == Peer.history }
        #expect(await peer.writes.isEmpty)
        let other = Peer(rows: [Peer.question], more: false)
        let live = try await self.workspace(other)
        let prompt = WorkspaceNotice.prompt(Peer.ask, home: nil)
        #expect(live.inbox.route(prompt.inboxRoute, in: live))
        let detail = HostedView(OrbitInbox(workspace: live), width: 470, height: 490)
        defer { detail.close() }
        try await detail.wait(for: "notice opened original decision") {
            live.inbox.routeKey == nil && detail.inboxSheetShows(Peer.ask.text)
        }
        #expect(await other.writes.isEmpty)
    }

    private func openOlderDetail(_ event: NativeEvent) async throws -> (Peer, Workspace, HostedView<AnyView>) {
        var history = (0..<120).map { Peer.event("activity", id: "private-\($0)", kind: "assignment") }
        history[110] = event
        let peer = Peer(rows: history, more: false)
        let workspace = try await workspace(peer)
        let feed = workspace.host.events
        let view = HostedView(AnyView(OrbitInbox(workspace: workspace).environment(\.accessibilityEnabled, true)),
                              width: 768, height: 620)
        do {
            try await view.wait(for: "three pages including the older row") {
                feed.rows.count == 120 && view.views(NSScrollView.self).contains { $0.bounds.width > 500 }
            }
            let scroll = try #require(view.views(NSScrollView.self).first { $0.bounds.width > 500 })
            let frame = view.host.convert(scroll.bounds, from: scroll)
            try view.click(CGPoint(x: frame.midX, y: frame.minY + 66))
            try await view.wait(for: "opened older detail") {
                view.inboxSheetShows(event.category == "permission" ? Peer.permit.text : event.text)
            }
            #expect(view.views(NSScrollView.self).contains { $0 === scroll })
            #expect(view.window.attachedSheet?.defaultButtonCell == nil)
            return (peer, workspace, view)
        } catch {
            view.close()
            throw error
        }
    }

    @Test func olderResultRemainsReviewableAfterItsOwnReadWithoutReplayingHistory() async throws {
        let (peer, workspace, view) = try await openOlderDetail(Peer.result)
        defer { view.close() }
        let feed = workspace.host.events
        let selection = InboxSelection(event: Peer.result, question: nil)
        try await view.wait(for: "validated read marker on a result beyond the new head") {
            feed.isCurrent && feed.detail?.read == true && feed.rows.count <= 100
        }
        #expect(!feed.rows.contains { $0.id == Peer.result.id })
        let checked = try #require(selection.current(in: feed))
        let artifact = try #require(checked.artifact(in: workspace.store.snapshot))
        #expect(try await workspace.store.readArtifact(artifact) == "Original report")
        try await feed.acknowledge(checked)
        try await view.wait(for: "only the selected result was acknowledged") {
            selection.current(in: feed)?.acknowledged == true
        }
        let calls = await peer.calls
        #expect(calls.filter { $0.op == "mark_event" }.map(\.marker) == ["read", "acknowledged"])
        #expect(calls.compactMap(\.before) == ["40", "80"])
        #expect(calls.compactMap(\.selected).allSatisfy { $0.id == Peer.result.id && $0.origin == Peer.leaf })
        try await view.pressInboxButton("orbit-inbox-detail-close")
        try await view.wait(for: "Close cleared pin and restored all loaded pages") {
            view.window.attachedSheet == nil && feed.isCurrent && feed.detail == nil && feed.rows.count == 120
        }
        // Restoring the list can read another page. It must never replay
        // the evidence fetch or either receipt for the pinned result.
        let afterClose = await peer.calls
        #expect(afterClose.filter { $0.op == "read_evidence" }.map(\.target) == [Peer.leaf])
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["mark_event", "mark_event"])
        #expect(writes.map(\.marker) == ["read", "acknowledged"])
        #expect(writes.allSatisfy { $0.eventID == Peer.result.id })
    }

    @Test func olderPermissionSurvivesUnrelatedCursorButLosesAuthorityOnWithdrawal() async throws {
        let (peer, workspace, view) = try await openOlderDetail(Peer.permission)
        defer { view.close() }
        let host = workspace.host
        let feed = host.events
        let selection = InboxSelection(event: Peer.permission, question: Peer.permit)
        await peer.advance()
        await host.refresh()
        try await view.wait(for: "older permission revalidated") {
            feed.isCurrent && feed.detail == Peer.permission && feed.rows.count <= 100
        }
        let current = try #require(selection.current(in: feed))
        #expect(feed.question(for: current) == Peer.permit)
        #expect(workspace.chat.inboxDecisions.canRespond(Peer.permit, via: workspace.chat))
        #expect(await peer.calls.compactMap(\.before) == ["40", "80"])
        await peer.advance(withdrawPermission: true)
        await host.refresh()
        try await view.wait(for: "withdrawal rejected the saved decision") { feed.isCurrent && feed.detail == nil }
        #expect(selection.current(in: feed) == nil)
        #expect(feed.question(for: current) == nil)
        await workspace.chat.inboxDecisions.submit(.permission(true), for: Peer.permit, via: workspace.chat)
        #expect(await peer.writes.isEmpty)
    }

    private func waitForDelivery(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func mountedChoiceNeedsAnExplicitAnswerAndAllowUsesOnlyItsOwnPrompt() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        let chat = workspace.chat
        let reply = HostedView(OrbitInboxReply(question: Peer.ask, controller: chat), width: 360, height: 128)
        defer { reply.close() }
        try reply.click(CGPoint(x: 30, y: 32))
        func selectedField() -> NSView? {
            if let field = reply.views(NSTextField.self).first(where: { $0.isEditable && $0.stringValue == "Print" }) {
                return field
            }
            return reply.views(NSTextView.self).first { $0.isEditable && $0.string == "Print" }
        }
        try await reply.wait(for: "selected label in original draft and editor") {
            chat.replyDraft(for: Peer.ask) == "Print" && selectedField() != nil
        }
        #expect(await peer.writes.isEmpty)
        let field = try #require(selectedField())
        let frame = reply.host.convert(field.bounds, from: field)
        try reply.click(CGPoint(x: frame.maxX + 38, y: frame.midY))
        try await reply.wait(for: "explicit answer") { chat.snapshot?.questions == [Peer.permit] }
        let approval = HostedView(OrbitInboxPermission(question: Peer.permit, controller: chat), width: 280, height: 60)
        defer { approval.close() }
        try approval.click(CGPoint(x: 180, y: 30))
        try await approval.wait(for: "reviewed permission") { chat.snapshot?.questions.isEmpty == true }
        let writes = await peer.writes
        try #require(writes.map(\.op) == ["answer", "decide"])
        #expect(writes[0].target == Peer.leaf && writes[0].text == "Print")
        #expect(writes[1].target == Peer.other && writes[1].allow == true)
    }

    @Test func liveMenuUsesBadgeCountsAndOpensInboxWithoutSending() async throws {
        let peer = Peer()
        let workspace = try await workspace(peer)
        var opens = 0
        let panel = StatusPanel(workspace: workspace, notices: workspace.notices) { opens += 1 }
        let size = StatusPanel.preferredSize
        let view = HostedView(panel, width: size.width, height: size.height)
        defer { view.close() }
        try await view.wait(for: "live activity list") {
            view.views(NSScrollView.self).contains { $0.bounds.width > 250 }
        }
        let scroll = try #require(view.views(NSScrollView.self).first { $0.bounds.width > 250 })
        let frame = view.host.convert(scroll.bounds, from: scroll)
        try view.click(CGPoint(x: frame.midX, y: frame.minY + 23))
        try await view.wait(for: "Inbox from status menu") { opens == 1 && workspace.sheet != nil }
        #expect(workspace.attentionCount == 3)
        #expect(await peer.writes.isEmpty)
    }

    @Test func applicationAndModelNoticesStayPrivateAndFollowTheirOwnResolution() async throws {
        let domain = "Multplx.InboxTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var sent = [UNNotificationRequest]()
        var removed = [String]()
        let delivery = Notices.Delivery(available: true, authorize: { true }, add: { sent.append($0) },
                                        remove: { removed += $0 })
        let notices = Notices(defaults: defaults, delivery: delivery)
        let model = NativeModelRequest(id: "private-task", revision: "1", target: Peer.leaf,
                                      items: [], options: [])
        let change = WorkspaceNotice.application(home: "private-home", id: "private-proposal")
        let choose = WorkspaceNotice.model(model)
        notices.updateModels([choose])
        notices.updateApplications([change])
        #expect(sent.isEmpty)
        await notices.setEnabled(true)
        notices.updateApplications([change])
        try await waitForDelivery { sent.count == 2 }
        #expect(sent.allSatisfy { !$0.identifier.contains("private") && !$0.content.body.contains("private") })
        #expect(Set(sent.compactMap { $0.content.userInfo["task"] as? String }) ==
                Set([change.inboxRoute, choose.inboxRoute].compactMap { $0 }))
        #expect(InboxCategory(route: change.inboxRoute ?? "") == .permission)
        #expect(InboxCategory(route: choose.inboxRoute ?? "") == .question)
        let restarted = Notices(defaults: defaults, delivery: delivery)
        restarted.updateApplications([])
        restarted.updateModels([choose])
        #expect(removed == [change.key])
        restarted.updateModels([])
        #expect(removed == [change.key, choose.key])
        #expect(sent.count == 2)
    }

    @Test func quietResultsAreDeduplicatedAcrossNewSnapshotsAndRestart() async throws {
        let domain = "Multplx.InboxTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var sent = [UNNotificationRequest]()
        var removed = [String]()
        let delivery = Notices.Delivery(available: true, authorize: { true }, add: { sent.append($0) },
                                        remove: { removed += $0 })
        let notices = Notices(defaults: defaults, delivery: delivery)
        await notices.setEnabled(true)
        notices.updateResults(home: "session", unread: 2)
        notices.updateResults(home: "session", unread: 3)
        try await waitForDelivery { sent.count == 1 }
        let request = try #require(sent.first)
        #expect(request.content.sound == nil)
        #expect((request.content.userInfo["task"] as? String)?.hasPrefix("inbox-result:") == true)
        let restarted = Notices(defaults: defaults, delivery: delivery)
        restarted.updateResults(home: "session", unread: 1)
        restarted.updateResults(home: "session", unread: 0)
        #expect(removed == [request.identifier])
        restarted.updateResults(home: "session", unread: 1)
        try await waitForDelivery { sent.count == 2 }
        #expect(sent.count == 2)
    }
}
