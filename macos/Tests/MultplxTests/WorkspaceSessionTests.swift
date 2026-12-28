import Foundation
import SwiftUI
import Testing
@testable import Multplx

/// Script only the transport. Exercise the real target, snapshot, receipt,
/// event page, portfolio, controller and on-disk draft boundaries.
private actor SessionPeer: NativeHostTransport {
    private struct Input: Decodable {
        let op: String
        let target: NativeTarget?
        let expected_workspace_session_id, workspace_session_id, before: String?
    }

    private struct Output: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var page: NativeEventPage?
        var value: WorkspaceSessionPages.Page?
        var cursor: UInt64?
        var status, message: String?
    }

    static let first = NativeWorkspaceSession(id: "main", title: "Review notes", updatedAtMs: 11,
                                              activeCount: 2, pendingCount: 1)
    static let second = NativeWorkspaceSession(id: "other-root", title: "", updatedAtMs: 12,
                                               activeCount: 0, pendingCount: 0)
    static let question = NativeQuestion(id: "ask", target: ChatFixture.agent("worker").target,
                                         kind: "question", text: "Which notes?", status: "pending")

    static func original(cursor: UInt64 = 1) -> NativeHostSnapshot {
        var main = ChatFixture.agent()
        main.messages = [NativeMessage(id: "first", role: "user", text: first.title, status: "sent")]
        var worker = ChatFixture.agent("worker")
        worker.parentID = main.id
        if cursor > 1 {
            worker.messages = [NativeMessage(id: "later", role: "assistant", text: "Found notes.", status: "completed")]
        }
        var hidden = ChatFixture.agent("hidden", state: "idle", turn: nil)
        hidden.graphHidden = true
        hidden.parentID = worker.id
        var state = ChatFixture.projection([main, worker, hidden], questions: [question], cursor: cursor)
        state.workspaceSessionID = main.id
        state.workspaceSessions = cursor > 1 ? [first, second] : [first]
        return state
    }

    static func fresh() -> NativeHostSnapshot {
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: second.id,
                                  taskID: "main", attemptID: "new", generation: 1, revision: 1,
                                  executionID: "", sessionID: nil, turnID: nil)
        var main = NativeAgent(target: target, name: "Orchestrator", role: "orchestrator",
                               provider: "codex", state: "idle")
        main.hasPendingEffects = false
        var state = ChatFixture.projection([main], cursor: 2)
        state.workspaceSessionID = main.id
        state.workspaceSessions = [second, first]
        return state
    }

    enum Failure { case none, loseReceipt, wrongReceipt, duplicateRow, staleCursor, repeatedAnchor }
    private let failure: Failure
    private var state = original()
    private(set) var writes: [String] = []

    init(_ failure: Failure = .none, paged: Bool = false) {
        self.failure = failure
        if paged {
            var selection = Self.fresh()
            selection.workspaceSessions = [Self.second]
            selection.workspaceSessionsBefore = "older"
            selection.workspaceBackgroundActiveCount = 2
            selection.workspaceBackgroundPendingCount = 1
            state = selection
        }
    }

    func project(_ next: NativeHostSnapshot) { state = next }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let input = try JSONDecoder().decode(Input.self, from: request)
        let encoder = JSONEncoder()
        switch input.op {
        case "hello", "snapshot":
            return try encoder.encode(Output(id: id, type: "snapshot", snapshot: state))
        case "read_workspace_sessions":
            guard input.before == "older", input.target == state.main?.target else { throw NativeHostError.stale }
            let page = WorkspaceSessionPages.Page(ownerID: state.ownerID, workspaceSessionID: Self.second.id,
                                                  cursor: failure == .staleCursor ? 1 : state.cursor,
                                                  workspaceSessions: [failure == .duplicateRow ? Self.second : Self.first],
                                                  workspaceSessionsBefore: failure == .repeatedAnchor ? "older" : nil)
            return try encoder.encode(Output(id: id, type: "settings", value: page))
        case "read_events":
            let rows = state.questions.map {
                NativeEvent(id: "event", origin: $0.target, target: $0.target, category: "question", kind: "question",
                            status: "pending", text: $0.text, actor: "agent", questionID: $0.id)
            }
            let page = NativeEventPage(ownerID: state.ownerID, homeID: state.homeID, cursor: state.cursor,
                                       counts: NativeEventCounts(), events: rows)
            return try encoder.encode(Output(id: id, type: "events", page: page))
        default:
            writes.append(input.op)
            guard input.target == state.main?.target, input.expected_workspace_session_id == state.workspaceSessionID
            else { throw NativeHostError.stale }
            switch input.op {
            case "create_workspace_session" where state.cursor == 1 && input.workspace_session_id == nil:
                state = Self.fresh()
            case "select_workspace_session" where state.cursor == 2 && input.workspace_session_id == Self.first.id:
                let paged = state.workspaceSessionsBefore != nil
                state = Self.original(cursor: 3)
                if paged {
                    state.workspaceSessions = [Self.first]
                    state.workspaceSessionsBefore = "newer"
                    state.workspaceBackgroundActiveCount = 0
                    state.workspaceBackgroundPendingCount = 0
                }
            default: throw NativeHostError.stale
            }
            if failure == .loseReceipt { throw NativeHostError.timedOut }
            let result = failure == .wrongReceipt ? "unrelated" : state.workspaceSessionID
            return try encoder.encode(Output(id: id, type: "receipt", cursor: state.cursor, status: "saved", message: result))
        }
    }
}

@Suite @MainActor struct WorkspaceSessionTests {
    @Test func rejectedSessionProjectionDropsPriorGraphAndCountsUntilRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = SessionPeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let store = workspace.store
        await store.refresh()
        let original = try #require(store.snapshot)
        #expect(workspace.displayedSessionID == SessionPeer.first.id)
        workspace.orbitFilters.includeHistory = true
        workspace.selected = original.tasks.first?.id
        #expect(original.primary?.nativeTarget?.conversationID == SessionPeer.first.id)
        #expect(store.counts?.total == 2 && !original.attention.isEmpty)

        var conflict = SessionPeer.fresh()
        let duplicate = NativeTarget(homeID: conflict.homeID, ownerID: conflict.ownerID, epoch: 1,
                                     conversationID: "conflict", taskID: "worker", attemptID: "a",
                                     generation: 1, revision: 1, executionID: "", sessionID: nil, turnID: nil)
        conflict.agents.append(NativeAgent(target: duplicate, name: "Conflict", role: "worker",
                                          provider: "codex", state: "idle"))
        try conflict.validate()
        await peer.project(conflict)
        await store.refresh()
        #expect(host.snapshot?.workspaceSessionID == SessionPeer.second.id)
        #expect(store.snapshot == nil && store.counts == nil && store.lastObservation == nil)
        #expect(workspace.displayedSessionID == nil && workspace.selected == nil)
        #expect(workspace.orbitFilters == OrbitFilters())
        #expect(store.error != nil && store.isStale && !store.hasLiveProjection)

        // Return directly to the original graph, including exactly the
        // same portfolio inputs. A discarded cache must never suppress it.
        var restored = ChatFixture.projection(SessionPeer.original().agents, questions: [SessionPeer.question], cursor: 3)
        restored.workspaceSessionID = SessionPeer.first.id
        restored.workspaceSessions = [SessionPeer.first, SessionPeer.second]
        await peer.project(restored)
        await store.refresh()
        let rebuilt = try #require(store.snapshot)
        #expect(rebuilt.revision != original.revision && rebuilt.tasks.count == 2)
        #expect(workspace.displayedSessionID == SessionPeer.first.id && workspace.orbitFilters.includeHistory)
        #expect(store.counts?.total == 2 && store.hasLiveProjection && store.error == nil)
        #expect(await peer.writes.isEmpty)
    }

    @Test func invalidQuestionsKeepOnlySameSessionHistoryAndNeverCarryItAcrossGraphs() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = SessionPeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let store = PortfolioStore(host: host)
        await store.refresh()
        let first = try #require(store.snapshot)
        let counts = store.counts
        var same = SessionPeer.original()
        same.questions.append(SessionPeer.question)
        await peer.project(same)
        await store.refresh()
        #expect(store.snapshot?.revision == first.revision && store.counts == counts)
        #expect(store.showsStaleWarning && !store.hasLiveProjection)

        var next = SessionPeer.fresh()
        let main = try #require(next.main)
        let question = NativeQuestion(id: "duplicate", target: main.target, kind: "question",
                                      text: "Which branch?", status: "pending")
        next.questions = [question, question]
        try next.validate()
        await peer.project(next)
        await store.refresh()
        #expect(host.snapshot?.workspaceSessionID == SessionPeer.second.id)
        #expect(store.snapshot == nil && store.counts == nil && store.error != nil)

        await peer.project(SessionPeer.fresh())
        await store.refresh()
        #expect(store.snapshot?.primary?.nativeTarget?.conversationID == SessionPeer.second.id)
        #expect(store.counts?.total == 0 && store.snapshot?.attention.isEmpty == true)
        #expect(store.error == nil && store.hasLiveProjection)
        #expect(await peer.writes.isEmpty)
    }

    @Test func newAndRestoredSessionUseLiveTargetsAndNeverReplayWork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = SessionPeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        let old = try #require(chat.main?.target)
        let worker = SessionPeer.question.target
        chat.drafts.drafts(for: old).draft.text = "First draft"
        chat.drafts.drafts(for: worker).draft.text = "Worker draft"
        chat.saveReplyDraft("Private reply", for: SessionPeer.question)
        await host.events.refresh()
        let ask = try #require(host.events.rows.first)
        host.events.pin(ask)
        #expect(host.events.detail == ask)
        let create = try #require(WorkspaceSessionIntent(from: host.snapshot))
        try await chat.workspaceSelection.perform(create, host: host, chat: chat)
        let new = try #require(chat.main?.target)
        #expect(new.conversationID != old.conversationID && new.homeID == old.homeID)
        #expect(new.taskID == "main" && new.sessionID == nil && chat.messages.isEmpty)
        #expect(chat.agent(for: old) == nil && chat.agent(for: worker) == nil)
        #expect(host.events.rows.isEmpty && host.events.displayedDetail == nil)
        let oldPageReady = await host.events.readyPage(for: ask)
        #expect(!oldPageReady)
        #expect(chat.replyDraft(for: SessionPeer.question).isEmpty)
        chat.saveReplyDraft("Late edit", for: SessionPeer.question)
        #expect(chat.drafts.drafts(for: new).draft.text.isEmpty)
        chat.drafts.drafts(for: new).draft.text = "Second draft"
        let fresh = try #require(host.snapshot)
        let blank = try PortfolioSnapshot(native: fresh, home: host.home)
        #expect(blank.tasks.isEmpty && blank.attention.isEmpty && blank.artifacts.isEmpty)
        #expect(GraphModel(blank).nodes.count == 1)
        #expect(!fresh.permitsIdleTransition && fresh.otherSessionsNeedAttention)
        #expect(fresh.otherSessionSummaries == ["Review notes · 2 active · 1 pending request"])
        await host.events.refresh()
        #expect(host.events.isCurrent && host.events.rows.isEmpty)
        await #expect(throws: NativeHostError.self) { try await chat.workspaceSelection.perform(create, host: host, chat: chat) }
        let restore = try #require(WorkspaceSessionIntent(from: fresh, selecting: old.conversationID))
        try await chat.workspaceSelection.perform(restore, host: host, chat: chat)
        let restored = try #require(host.snapshot)
        let portfolio = try PortfolioSnapshot(native: restored, home: host.home)
        #expect(restored.agents[1].messages.last?.text == "Found notes.")
        #expect(portfolio.tasks.count == 2 && portfolio.tasks.first?.parentKey == GraphModel.rootID)
        #expect(portfolio.tasks.last?.nativeAgent?.graphHidden == true)
        #expect(chat.main?.messages.first?.text == SessionPeer.first.title)
        #expect(chat.replyDraft(for: SessionPeer.question) == "Private reply")
        #expect(chat.drafts.drafts(for: old).draft.text == "First draft")
        #expect(chat.drafts.drafts(for: worker).draft.text == "Worker draft")
        await host.events.refresh()
        #expect(host.events.rows == [ask] && host.events.detail == nil)
        let reopened = ChatDraftShelf()
        reopened.bind(home: host.home)
        reopened.reconcile(restored)
        #expect(reopened.answerDraft(for: SessionPeer.question)?.text == "Private reply")
        #expect(reopened.drafts(for: old).draft.text == "First draft")
        #expect(reopened.drafts(for: new).draft.text == "Second draft")
        #expect(reopened.drafts(for: worker).draft.text == "Worker draft")
        #expect(await peer.writes == ["create_workspace_session", "select_workspace_session"])
    }

    @Test func lostAndMismatchedReceiptsDoNotRetryOrResetAProvider() async throws {
        for failure in [SessionPeer.Failure.loseReceipt, .wrongReceipt] {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let peer = SessionPeer(failure)
            let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
            let chat = ChatController()
            chat.bind(host: host)
            await host.refresh()
            let create = try #require(WorkspaceSessionIntent(from: host.snapshot))
            do {
                try await chat.workspaceSelection.perform(create, host: host, chat: chat)
                Issue.record("An unconfirmed selection was accepted.")
            } catch {
                #expect(!chat.workspaceSelection.switching)
            }
            await host.refresh()
            #expect(host.snapshot?.workspaceSessionID == SessionPeer.second.id)
            #expect(await peer.writes == ["create_workspace_session"])
        }
    }

    @Test func pagedHistoryVerifiesTheEarlierGraphAndCountsAllBackgroundWork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = SessionPeer(paged: true)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        let reviewed = try #require(host.snapshot)
        #expect(!reviewed.permitsIdleTransition)
        #expect(reviewed.otherSessionSummaries == ["Other sessions · 2 active · 1 pending request"])
        #expect(WorkspaceSessionIntent(from: reviewed, selecting: SessionPeer.first.id) == nil)
        let empty = WorkspaceSessionPages()
        #expect(empty.hasMore(in: reviewed))
        let pages = try await empty.loadingEarlier(host: host, reviewed: reviewed)
        #expect(!pages.hasMore(in: reviewed))
        #expect(ConversationHistory.sessions(reviewed, order: [], search: "notes", pages: pages) == [SessionPeer.first])
        #expect(await peer.writes.isEmpty)
        let request = try #require(WorkspaceSessionIntent(from: reviewed, selecting: SessionPeer.first.id, pages: pages))
        try await chat.workspaceSelection.perform(request, host: host, chat: chat)
        let selected = try #require(host.snapshot)
        #expect(selected.workspaceSessionID == SessionPeer.first.id)
        #expect(pages.older(in: selected).isEmpty)
        #expect(await peer.writes == ["select_workspace_session"])
    }

    @Test func staleRepeatedAndOverlappingPagesCannotAddDestinations() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for failure in [SessionPeer.Failure.staleCursor, .duplicateRow, .repeatedAnchor] {
            let peer = SessionPeer(failure, paged: true)
            let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
            await host.refresh()
            let reviewed = try #require(host.snapshot)
            let empty = WorkspaceSessionPages()
            await #expect(throws: NativeHostError.self) {
                _ = try await empty.loadingEarlier(host: host, reviewed: reviewed)
            }
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func oldHostsStillDisplayAndCorruptedDirectoriesFailClosed() throws {
        let legacy = ChatFixture.projection([ChatFixture.agent()])
        try legacy.validate()
        #expect(WorkspaceSessionIntent(from: legacy) == nil)
        #expect(SessionPeer.original().orbitDeckScope(home: "original") == "original")
        var projection = SessionPeer.fresh()
        #expect(projection.orbitDeckScope(home: "original") != "original")
        #expect(WorkspaceSessionIntent(from: projection, selecting: "unknown") == nil)
        #expect(WorkspaceSessionIntent(from: projection, selecting: projection.workspaceSessionID) == nil)
        projection.workspaceSessions.append(SessionPeer.second)
        #expect(throws: NativeHostError.self) { try projection.validate() }
        projection.workspaceSessions = [SessionPeer.first]
        #expect(throws: NativeHostError.self) { try projection.validate() }
        projection.workspaceSessionID = SessionPeer.first.id
        #expect(throws: NativeHostError.self) { try projection.validate() }
    }

    @Test func graphPreferencesReturnOnlyForKnownBranchesOfTheReviewedSession() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = SessionPeer.original()
        let b = SessionPeer.fresh()
        let previous = try #require(SessionGraphVisibility(a, displaying: a.workspaceSessionID))
        let next = try #require(SessionGraphVisibility(b, displaying: b.workspaceSessionID))
        let worker = PortfolioTask.key(for: SessionPeer.question.target)
        let filters = OrbitFilters(includeHistory: true, collapsed: [worker, GraphModel.rootID])
        previous.save(filters, defaults: defaults)
        #expect(next.restore(agents: b.agents, defaults: defaults) == OrbitFilters())
        next.save(OrbitFilters(), defaults: defaults)
        #expect(previous.restore(agents: a.agents, defaults: defaults) == filters)
        let onlyRoot = try #require(a.main)
        #expect(previous.restore(agents: [onlyRoot], defaults: defaults).collapsed == [GraphModel.rootID])
        #expect(SessionGraphVisibility(a, displaying: b.workspaceSessionID) == nil)
        let stored = String(describing: defaults.persistentDomain(forName: suite))
        #expect(!stored.contains(worker) && !stored.contains(GraphModel.rootID))
    }

    @Test func failedDraftSavePreventsLeavingWithoutAnyHostWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = SessionPeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        let original = try #require(chat.main?.target)
        let draft = chat.drafts.drafts(for: original).draft
        draft.text = "Keep the original"
        ChatDrafts.flushPendingWrites()
        let file = try ChatDraftKey(original).file(in: root.appending(path: "Drafts"))
        try FileManager.default.moveItem(at: file, to: root.appending(path: "saved"))
        let create = try #require(WorkspaceSessionIntent(from: host.snapshot))
        await #expect(throws: ChatFailure.self) { try await chat.workspaceSelection.perform(create, host: host, chat: chat) }
        #expect(draft.text == "Keep the original")
        #expect(chat.main?.target == original)
        #expect(await peer.writes.isEmpty)
    }

    @Test func settledAnswerRemovesOnlyItsSubmittedArchiveAfterTurnClears() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "Workspace")
        let directory = root.appending(path: "Drafts")
        let question = SessionPeer.question
        try #require(question.target.turnID != nil)
        var before = SessionPeer.original()
        let other = NativeQuestion(id: question.id, target: before.agents[2].target, kind: "question",
                                   text: question.text, status: "pending")
        before.questions.append(other)
        let peer = ChatPeer(before)
        let host = NativeHostStore(home: home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        chat.saveReplyDraft("Keep this", for: other)
        ChatDrafts.flushPendingWrites()
        let keep = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let original = try Data(contentsOf: keep)
        let answer = "  Submit this\nPlease  "
        chat.saveReplyDraft(answer, for: question)
        ChatDrafts.flushPendingWrites()
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)

        var after = SessionPeer.original(cursor: 2)
        var settled = ChatFixture.agent("worker", state: "idle", turn: nil)
        settled.parentID = after.main?.id
        after.agents[1] = settled
        after.questions = [NativeQuestion(id: question.id, target: settled.target, kind: "question",
                                          text: question.text, status: "answered"), other]
        await peer.afterWrite(after)
        try await chat.answer(question, text: answer)
        ChatDrafts.flushPendingWrites()
        #expect(chat.snapshot == after)
        #expect(await peer.writes.map(\.target) == [question.target])
        let sent = try #require(await peer.writes.first?.text)
        #expect(sent.utf8.elementsEqual(answer.utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [keep.lastPathComponent])
        #expect(try Data(contentsOf: keep) == original)
        let reopened = ChatDraftShelf()
        reopened.bind(home: home)
        reopened.reconcile(after)
        #expect(reopened.answerDraft(for: other)?.text == "Keep this")
        #expect(reopened.answerDraft(for: question) == nil)
    }

    @Test(arguments: [true, false])
    func answerReceiptCannotClearANewerEdit(terminalFirst: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "Workspace")
        let question = SessionPeer.question
        var snapshot = SessionPeer.original()
        let shelf = ChatDraftShelf()
        shelf.bind(home: home)
        shelf.reconcile(snapshot)
        let draft = try #require(shelf.answerDraft(for: question))
        draft.text = "Blue"
        #expect(shelf.answerConfirmation(for: question, text: "Other reply") == nil)
        let confirm = try #require(shelf.answerConfirmation(for: question, text: "Blue"))
        draft.text = "Red"
        draft.text = "Blue" // Same bytes, distinct version.
        if !terminalFirst { confirm() }
        snapshot.questions = [NativeQuestion(id: question.id, target: question.target, kind: "question",
                                             text: question.text, status: "answered")]
        shelf.reconcile(snapshot)
        if terminalFirst { confirm() }
        ChatDrafts.flushPendingWrites()
        #expect(draft.text == "Blue")
        let reopened = ChatDraftShelf()
        reopened.bind(home: home)
        reopened.reconcile(SessionPeer.original())
        #expect(reopened.answerDraft(for: question)?.text == "Blue")
    }

    @Test func unconfirmedAnswerRetainsThePrivateDraftAcrossRestartAndReadOnlyHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "Workspace")
        let question = SessionPeer.question
        let before = SessionPeer.original()
        let peer = ChatPeer(before)
        let host = NativeHostStore(home: home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        chat.saveReplyDraft("Check again", for: question)
        await peer.loseReply()
        await #expect(throws: ChatFailure.self) { try await chat.answer(question, text: "Check again") }
        ChatDrafts.flushPendingWrites()
        let directory = root.appending(path: "Drafts")
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        #expect(ChatDrafts.isPrivate(directory, type: S_IFDIR))
        #expect(ChatDrafts.isPrivate(file, type: S_IFREG))
        let original = try Data(contentsOf: file)
        let reopened = ChatDraftShelf()
        reopened.bind(home: home)
        reopened.reconcile(before)
        #expect(reopened.answerDraft(for: question)?.text == "Check again")
        var offline = ChatFixture.projection(before.agents, questions: before.questions, readOnly: true)
        offline.workspaceSessionID = before.workspaceSessionID
        reopened.reconcile(offline)
        #expect(reopened.answerConfirmation(for: question, text: "Check again") == nil)
        offline.questions = [NativeQuestion(id: question.id, target: question.target, kind: question.kind,
                                            text: question.text, status: "answered")]
        reopened.reconcile(offline)
        var held = before
        let unavailable = NativeQuestion(id: question.id, target: question.target, kind: question.kind,
                                         text: question.text, status: "unavailable")
        held.questions = [unavailable]
        reopened.reconcile(held)
        #expect(reopened.answerDraft(for: unavailable)?.text == "Check again")
        #expect(reopened.answerConfirmation(for: unavailable, text: "Check again") == nil)
        ChatDrafts.flushPendingWrites()
        #expect(try Data(contentsOf: file) == original)
        #expect(await peer.writes.map(\.target) == [question.target])
    }

    @Test func answerReceiptPreservesAnotherWindowsNewerDraft() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "Workspace")
        let question = SessionPeer.question
        func openShelf() -> ChatDraftShelf {
            let shelf = ChatDraftShelf()
            shelf.bind(home: home)
            shelf.reconcile(SessionPeer.original())
            return shelf
        }
        let first = openShelf()
        first.answerDraft(for: question)?.text = "Blue"
        ChatDrafts.flushPendingWrites()
        let sending = openShelf()
        #expect(sending.answerDraft(for: question)?.text == "Blue")
        let confirm = try #require(sending.answerConfirmation(for: question, text: "Blue"))
        first.answerDraft(for: question)?.text = "Newer edit"
        ChatDrafts.flushPendingWrites()
        confirm()
        ChatDrafts.flushPendingWrites()
        #expect(openShelf().answerDraft(for: question)?.text == "Newer edit")
    }

    @Test func answerArchiveRequiresTheSamePromptAndExcludesPermissions() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = ChatDraftShelf()
        shelf.bind(home: root.appending(path: "Workspace"))
        var snapshot = SessionPeer.original()
        let question = SessionPeer.question
        shelf.reconcile(snapshot)
        let reply = try #require(shelf.answerDraft(for: question))
        reply.text = "Original answer"
        ChatDrafts.flushPendingWrites()
        let changed = NativeQuestion(id: question.id, target: question.target, kind: "question",
                                     text: "Another question?", status: "pending")
        let permission = NativeQuestion(id: "permission", target: question.target, kind: "permission",
                                        text: "Confirm access?", status: "pending")
        snapshot.questions = [changed, permission]
        shelf.reconcile(snapshot)
        #expect(shelf.answerDraft(for: changed)?.text == "")
        #expect(shelf.answerDraft(for: permission) == nil)
        #expect(shelf.answerDraft(for: question) == nil)
        #expect(shelf.drafts(for: question.target).draft.text.isEmpty)
        let legacy = try JSONEncoder().encode(ChatDraftKey(question.target))
        #expect(!String(decoding: legacy, as: UTF8.self).contains("questionFingerprint"))
    }

    @Test func offlineDirectoryIsReadOnlyAndSearchRetainsCurrentSession() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = NativeHostCache(home: root.appending(path: "Workspace"))
        await cache.save(SessionPeer.fresh())
        let offline = try #require(await cache.load())
        #expect(offline.readOnly && offline.workspaceSessionID == SessionPeer.second.id)
        #expect(WorkspaceSessionIntent(from: offline, selecting: SessionPeer.first.id) == nil)
        let rows = ConversationHistory.sessions(offline, order: [SessionPeer.first.id, SessionPeer.second.id], search: "")
        #expect(rows.map(\.label) == ["New session", "Review notes"])
        #expect(ConversationHistory.sessions(offline, order: [], search: "NOTE") == [SessionPeer.first])
        #expect(ConversationHistory.sessions(offline, order: [], search: "absent").isEmpty)
    }
}

extension NativeSessionTests {
    @Test @MainActor func newSessionRetainsTheOriginatingSurfaceAndPriorDraft() async throws {
        for fromChat in [false, true] {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { ChatDrafts.flushPendingWrites(); try? FileManager.default.removeItem(at: root) }
            let suite = "ThreadSession.\(UUID())"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let peer = SessionPeer()
            let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
            let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
            await host.refresh()
            let worker = SessionPeer.question.target
            let draft = workspace.chat.drafts.drafts(for: worker)
            draft.draft.text = "Prior worker draft"
            if fromChat { try #require(workspace.showAgent(worker)) }
            workspace.showNewSession()
            try #require(workspace.sheet?.id == WorkspaceSheet.newSession.id)
            let panel = HostedView(NewSessionView(workspace: workspace).defaultAppStorage(defaults)
                .environment(\.accessibilityEnabled, true), width: 530, height: 320)
            defer { panel.close() }
            try await panel.pressWidget("Start new session")
            try await panel.wait(for: "verified fresh session") {
                workspace.displayedSessionID == SessionPeer.second.id && workspace.sheet?.id != WorkspaceSheet.newSession.id
            }
            let current = try #require(workspace.chat.main?.target)
            if fromChat {
                #expect(workspace.sheet?.agent?.node.hostAgent?.target == current)
                #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
            } else {
                #expect(workspace.sheet == nil)
            }
            #expect(workspace.sessionOrigin == nil)
            #expect(draft.draft.text == "Prior worker draft")
            #expect(workspace.chat.drafts.drafts(for: current).draft.text.isEmpty)
            #expect(await peer.writes == ["create_workspace_session"])
        }
    }

    @Test @MainActor func orbitShellHistoryRecoversFromARejectedSessionGraph() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "RejectedGraph.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = SessionPeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        #expect(!workspace.canOpenHistory)
        await host.refresh()
        try #require(workspace.store.counts != nil)

        // Host directory and targets are valid, but this session's duplicate
        // question prevents building a safe portfolio.
        var conflict = SessionPeer.fresh()
        let main = try #require(conflict.main)
        let question = NativeQuestion(id: "duplicate", target: main.target, kind: "question",
                                      text: "Which branch?", status: "pending")
        conflict.questions = [question, question]
        try conflict.validate()
        await peer.project(conflict)
        await host.refresh()
        try #require(host.hasLiveSnapshot && workspace.store.counts == nil && workspace.store.snapshot == nil)
        #expect(workspace.canOpenHistory)
        let header = HostedView(OrbitHeader(workspace: workspace).defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true), width: 850, height: 60)
        defer { header.close() }
        try await header.clickButton("Chat history")
        try await header.wait(for: "history opened from the unavailable graph") {
            workspace.sheet?.id.hasPrefix("conversations-") == true
        }
        #expect(!workspace.canOpenHistory)
        #expect(await peer.writes.isEmpty)

        let history = HostedView(ConversationHistory(workspace: workspace).defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true), width: 530, height: 320)
        defer { history.close() }
        func previous() -> HostedWidgetElement? {
            history.widgetElements().first { $0.id == "history-row-" + SessionPeer.first.id && $0.role == .button }
        }
        try await history.wait(for: "previous graph") { previous()?.isEnabled == true }
        try #require(previous()).press()
        try await history.wait(for: "verified graph restored") {
            workspace.sheet == nil && workspace.store.hasLiveProjection &&
                host.snapshot?.workspaceSessionID == SessionPeer.first.id
        }
        #expect(workspace.store.counts?.total == 2)
        #expect(workspace.canOpenHistory)
        #expect(await peer.writes == ["select_workspace_session"])
    }
}
