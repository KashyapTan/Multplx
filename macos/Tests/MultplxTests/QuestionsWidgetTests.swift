import SwiftUI
import Testing
@testable import Multplx

private actor QuestionsWidgetPeer: NativeHostTransport {
    struct Call: Decodable {
        let op: String
        let target: NativeTarget?
        let questionID, text: String?
        enum CodingKeys: String, CodingKey {
            case op, target, text, questionID = "question_id"
        }
    }

    struct Frame: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var cursor: UInt64?
        var status, message: String?
    }

    enum Mode: Equatable { case success, changeAccount, loseMatch, failSecond, receipt(String) }
    let mode: Mode
    var snapshot = QuestionsWidgetPeer.fixture()
    private(set) var writes = [Call]()

    init(_ mode: Mode = .success) { self.mode = mode }

    static func fixture() -> NativeHostSnapshot {
        var snapshot = AgentFixture.snapshot()
        snapshot.providers = [NativeProviderInfo(id: "codex", state: "connected", models: ["model"],
                                                 account: "private-id", version: "1")]
        snapshot.agents[0].questionAccountMatches = true
        snapshot.agents[1].questionAccountMatches = true
        snapshot.questions = ["scope", "main"].map {
            NativeQuestion(id: "q", target: AgentFixture.target($0), kind: "question", text: "When?",
                           status: "pending", choices: $0 == "scope" ? ["Now", "Later"] : ["Later", "Soon"])
        }
        return snapshot
    }

    func useSimilarRecipients() {
        let main = snapshot.agents[0]
        let workers = ["chat-beta", "chat-alpha"].map { id in
            NativeAgent(target: AgentFixture.target(id), name: "Researcher", role: "researcher",
                        provider: "codex", state: "idle", parentID: "main", questionAccountMatches: true)
        }
        snapshot.agents = [main] + workers
        snapshot.questions = workers.map {
            NativeQuestion(id: "tool-shared", target: $0.target, kind: "question", text: "Choose the release date",
                           status: "pending", choices: ["Monday", "Tuesday"])
        }
        snapshot.questions.append(NativeQuestion(id: "tool-second", target: workers[0].target,
            kind: "question", text: "Choose the release date", status: "pending", choices: ["Monday", "Tuesday"]))
    }

    func switchLogin(match: Bool?) {
        snapshot.providers[0].account = "other-account"
        snapshot.providers[0].accountDisplay = "ChatGPT · Personal · pro"
        snapshot.agents[0].questionAccountMatches = match
    }

    func selectProject(_ id: String) {
        snapshot.projects = ["a", "b"].map { NativeProject(id: $0, name: "Same", path: "/fixture/" + $0) }
        snapshot.agents[0].projectID = id
        snapshot.agents[1].projectID = id
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let call = try JSONDecoder().decode(Call.self, from: request)
        if ["hello", "snapshot"].contains(call.op) {
            let data = try JSONEncoder().encode(Frame(id: id, type: "snapshot", snapshot: snapshot))
            // NativeProviderInfo.encode strips the masked display from cached
            // snapshots. The live host includes this field on the wire.
            guard let label = snapshot.providers.first?.accountDisplay else { return data }
            guard var frame = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var body = frame["snapshot"] as? [String: Any],
                  var providers = body["providers"] as? [[String: Any]], providers.count == 1 else {
                throw NativeHostError.invalidFrame
            }
            providers[0]["account_display"] = label
            body["providers"] = providers
            frame["snapshot"] = body
            return try JSONSerialization.data(withJSONObject: frame)
        }
        writes.append(call)
        guard call.op == "answer" else { throw NativeHostError.invalidFrame }
        if mode == .failSecond && writes.count == 2 { throw NativeHostError.timedOut }
        if case .receipt(let status) = mode {
            return try JSONEncoder().encode(Frame(id: id, type: "receipt", cursor: snapshot.cursor,
                                                  status: status, message: status))
        }
        snapshot.questions.removeAll { $0.target == call.target && $0.id == call.questionID }
        if mode == .changeAccount { snapshot.providers[0].account = "replacement-id" }
        if mode == .loseMatch { snapshot.agents[0].questionAccountMatches = false }
        return try JSONEncoder().encode(Frame(id: id, type: "receipt", cursor: snapshot.cursor,
                                              status: "saved", message: "Saved"))
    }
}

@MainActor struct QuestionsWidgetTests {
    private typealias Peer = QuestionsWidgetPeer

    private func controller(_ peer: Peer) async -> ChatController {
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        return chat
    }

    @Test func previewNamesTheSourceAndOnlyOffersAnExistingReview() throws {
        var snapshot = Peer.fixture()
        snapshot.agents[1].projectID = "shop"
        let rows = QuestionsWidgetItem.open(in: snapshot)
        let task = try #require(rows.first { $0.question.target.taskID == "scope" })
        let main = try #require(rows.first { $0.question.target.taskID == "main" })
        #expect(task.previewOrigin == "From Launch in Shop")
        #expect(main.previewOrigin == "From Main")
        let review = QuestionsWidgetReview()
        #expect(review.resumeAction == nil)
        review.toggle(task)
        #expect(review.resumeAction == "Review selection")
        review.draft = "Keep receipts"
        review.toggle(task)
        #expect(review.resumeAction == "Continue draft")
    }

    @Test func excludesPermissionsChangedTargetsAndDuplicateKeys() {
        var snapshot = Peer.fixture()
        snapshot.questions.append(snapshot.questions[0])
        snapshot.questions.append(NativeQuestion(id: "p", target: AgentFixture.target("scope"),
                                                 kind: "permission", text: "Allow?", status: "pending"))
        snapshot.questions.append(NativeQuestion(id: "old", target: AgentFixture.target("main", revision: 1),
                                                 kind: "question", text: "When?", status: "pending"))
        let rows = QuestionsWidgetItem.open(in: snapshot)
        #expect(rows.map(\.question.target.taskID) == ["main"])
        #expect(rows.first?.reviewedAccount(in: snapshot)?.contains("private-id") == false)
    }

    @Test func indexedRowsMatchIndividualChecksAcrossLargeMixedSnapshot() {
        var snapshot = Peer.fixture()
        snapshot.projects = ["a", "b"].map { NativeProject(id: $0, name: "App", path: "/fixture/" + $0) }
        var agents = snapshot.agents
        var questions = snapshot.questions
        for index in 0..<496 {
            let target = AgentFixture.target("worker-\(index)")
            let agent = NativeAgent(target: target, name: "Worker", role: "worker", provider: "codex",
                                    state: "idle", projectID: index.isMultiple(of: 2) ? "a" : "b",
                                    archived: index == 495, questionAccountMatches: index.isMultiple(of: 3))
            agents.append(agent)
            questions.append(NativeQuestion(id: "history", target: target, kind: "question", text: "Previous",
                                            status: "answered"))
            if index >= 476 {
                // Equal IDs on different targets are distinct. Conversely,
                // any same-target duplicate must hide the ambiguous prompt.
                questions.append(NativeQuestion(id: "q", target: target, kind: "question", text: "Now?", status: "pending"))
                if index == 477 || index == 478 {
                    questions.append(NativeQuestion(id: "q", target: target, kind: index == 477 ? "permission" : "question",
                                                    text: "Other", status: index == 477 ? "pending" : "answered"))
                }
            }
        }
        snapshot.agents = agents
        snapshot.questions = questions
        let single = questions.compactMap { QuestionsWidgetItem($0, in: snapshot) }
        let rows = QuestionsWidgetItem.open(in: snapshot)
        #expect(rows.count == 19)
        #expect(rows == single)
        snapshot.agents[0].questionAccountMatches = false
        #expect(QuestionsWidgetItem.open(in: snapshot) != rows)
        snapshot.agents.append(agents[0])
        #expect(QuestionsWidgetItem.open(in: snapshot).isEmpty)
    }

    @Test func reviewAndSubmissionUseDistinctHumanNamesWithoutChangingDelivery() async throws {
        let peer = Peer()
        await peer.useSimilarRecipients()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host)
        await host.refresh()
        let chat = workspace.chat
        let review = QuestionsWidgetReview()
        let items = QuestionsWidgetItem.open(in: chat.snapshot)
        try #require(items.count == 3)
        for item in items { review.toggle(item) }
        review.draft = "Monday"
        let view = HostedView(QuestionsWidgetInspector(workspace: workspace, controller: chat,
            review: review, focus: items[1].id, close: {}).environment(\.accessibilityEnabled, true),
            width: 490, height: 1800)
        defer { view.close() }
        func spoken() -> [String] {
            view.widgetElements().flatMap { [$0.label, $0.value, $0.help] }
        }
        func expectPrivateReferences() {
            let labels = spoken()
            for token in ["chat-alpha", "chat-beta", "tool-shared", "tool-second", "private-id"] {
                #expect(!labels.contains { $0.contains(token) })
                #expect(view.displayedText(in: nil, matching: { $0.contains(token) }) == nil)
            }
        }
        try await view.wait(for: "review recipients") {
            view.widgetElements().filter { $0.label.hasPrefix("Remove ") && $0.role == .button }.count == 3
        }
        let titles = ["Researcher 1", "Researcher 2 · Question 1", "Researcher 2 · Question 2"]
        let removals = view.widgetElements().filter { $0.id == "widget-question-remove" }
        #expect(Set(removals.map(\.label)) == Set(titles.map { "Remove \($0) from review" }))
        expectPrivateReferences()
        let submission = try #require(review.submit(via: chat))
        await submission.value
        let writes = await peer.writes
        #expect(writes.compactMap(\.target) == items.map(\.question.target))
        #expect(writes.compactMap(\.questionID) == items.map(\.question.id))
        #expect(writes.compactMap(\.text) == ["Monday", "Monday", "Monday"])
        #expect(review.results.map(\.accepted) == [true, true, true])
        // SwiftUI can omit static headings from a scroll area's navigation
        // children. Include the actual AX hit targets across its visible text.
        try await view.wait(for: "submission results") {
            view.widgetElements(scanVisibleContent: true).contains { $0.value == "Last submission" }
        }
        expectPrivateReferences()
        for title in titles { #expect(spoken().contains { $0.contains(title) }) }
        #expect(spoken().contains { $0.contains("Choose the release date") })
        #expect(spoken().contains { $0.contains("Answer saved by the workspace.") })
        let details = view.widgetElements().filter { $0.id == "widget-question-submission-details" }
        try #require(details.count == 3)
        try details[0].press()
        try await view.wait(for: "selected question references") {
            spoken().contains("Conversation chat-beta") && spoken().contains("Question tool-shared")
        }
        #expect(!spoken().contains("Conversation chat-alpha"))
    }

    @Test func reusedQuestionIDsKeepPinnedAndCurrentReferencesDistinct() throws {
        func item(_ generation: UInt64) throws -> QuestionsWidgetItem {
            let snapshot = AgentFixture.snapshot(generation: generation)
            return try #require(QuestionsWidgetItem.open(in: snapshot).first)
        }
        let older = try item(1)
        let current = try item(2)
        #expect(older.question.id == current.question.id)
        #expect(older.id != current.id)
        for order in [[older, current], [current, older, older]] {
            let names = DecisionRecipientNames(in: AgentFixture.snapshot(generation: 2), questions: order)
            #expect(names.title(older) == "Details · Shop · Question 1")
            #expect(names.title(current) == "Details · Shop · Question 2")
        }
    }

    @Test func requiresExplicitSelectionAndExactSharedOption() async throws {
        let peer = Peer()
        let chat = await controller(peer)
        let review = QuestionsWidgetReview()
        let items = QuestionsWidgetItem.open(in: chat.snapshot)
        review.draft = "Now"
        #expect(review.submit(via: chat) == nil)
        review.toggle(items[0])
        #expect(review.selected == [items[0]])
        #expect(review.ready(via: chat))
        review.toggle(items[1])
        #expect(review.sharedChoices == ["Later"])
        #expect(review.submit(via: chat) == nil)
        review.draft = "Later "
        #expect(review.submit(via: chat) == nil)
        review.draft = "Later"
        let running = try #require(review.submit(via: chat))
        #expect(review.submit(via: chat) == nil)
        await running.value
        let writes = await peer.writes
        #expect(writes.compactMap(\.target) == items.map(\.question.target))
        #expect(writes.map(\.text) == ["Later", "Later"])
        #expect(review.results.map(\.accepted) == [true, true])
        #expect(review.draft.isEmpty && review.selected.isEmpty)
        #expect(review.submit(via: chat) == nil)
    }

    @Test func eachRecipientRevalidatedAndPartialFailuresPreserveDraft() async throws {
        for mode in [Peer.Mode.changeAccount, .loseMatch, .failSecond] {
            let peer = Peer(mode)
            let chat = await controller(peer)
            let review = QuestionsWidgetReview()
            let items = QuestionsWidgetItem.open(in: chat.snapshot)
            for item in items { review.toggle(item) }
            review.draft = "Later"
            let running = try #require(review.submit(via: chat))
            await running.value
            #expect(review.results.map(\.accepted) == [true, false])
            #expect(review.selected == [items[1]])
            #expect(review.draft == "Later")
            await chat.refresh()
            #expect(review.submit(via: chat) == nil)
            let writes = await peer.writes
            #expect(writes.count == (mode == .failSecond ? 2 : 1))
            if mode == .failSecond {
                guard case .check = chat.inboxDecisions.phase(items[1].question) else {
                    Issue.record("An uncertain submission must block duplicate delivery")
                    return
                }
            }
        }
    }

    @Test func rejectionIsRetryableButUnknownReceiptsRequireDeliveryCheck() async throws {
        for status in ["failed", "cancelled", "uncertain", "unknown"] {
            let peer = Peer(.receipt(status))
            let chat = await controller(peer)
            let review = QuestionsWidgetReview()
            let item = try #require(QuestionsWidgetItem.open(in: chat.snapshot).first)
            review.toggle(item)
            review.draft = "  Exact words  "
            let running = try #require(review.submit(via: chat))
            await running.value
            let rejected = ["failed", "cancelled"].contains(status)
            #expect(review.ready(via: chat) == rejected)
            #expect(review.results.first?.accepted == false)
            let expected = rejected ? "Answer not saved. Review the question and try again." :
                "Delivery unconfirmed. Check Inbox before retrying."
            #expect(review.results.first?.message == expected)
            #expect(review.draft == "  Exact words  ")
            let writes = await peer.writes
            #expect(writes.compactMap(\.text) == ["  Exact words  "])
        }
    }

    @Test func switchedLoginBeforeOpeningInspectorShowsReviewAndBlocksSubmission() async throws {
        let peer = Peer()
        await peer.switchLogin(match: false)
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host)
        await host.refresh()
        let chat = workspace.chat
        let review = QuestionsWidgetReview()
        let main = try #require(QuestionsWidgetItem.open(in: chat.snapshot).first { $0.question.target.taskID == "main" })
        #expect(chat.snapshot?.main?.queue.isEmpty == true)
        let switchedLabel = ProviderAccount(chat.snapshot?.providers.first).display
        #expect(switchedLabel.contains("Personal"))
        review.toggle(main)
        review.draft = "Later"
        let view = HostedView(QuestionsWidgetInspector(workspace: workspace, controller: chat,
                              review: review, focus: main.id, close: {}), width: 440, height: 930)
        defer { view.close() }
        try await view.wait(for: "account review guidance") {
            view.displayedText(in: nil, matching: { $0.contains("Review the original account in Models & accounts") }) != nil
        }
        #expect(view.displayedText(in: nil, matching: { $0.contains(switchedLabel) }) == nil)
        #expect(main.reviewedAccount(in: chat.snapshot) == nil)
        #expect(review.submit(via: chat) == nil)
        #expect(review.draft == "Later")
        #expect(await peer.writes.isEmpty)
    }

    @Test func missingAccountProofRequiresFreshSelectionEvenAfterVerification() async throws {
        let peer = Peer()
        await peer.switchLogin(match: nil)
        let chat = await controller(peer)
        let main = try #require(QuestionsWidgetItem.open(in: chat.snapshot).first { $0.question.target.taskID == "main" })
        #expect(main.reviewedAccount(in: chat.snapshot) == nil)
        #expect(!main.canAnswer(via: chat))
        await peer.switchLogin(match: true)
        await chat.refresh()
        #expect(!main.canAnswer(via: chat))
        let fresh = try #require(QuestionsWidgetItem.open(in: chat.snapshot).first { $0.id == main.id })
        #expect(fresh.canAnswer(via: chat))
        #expect(fresh.reviewedAccount(in: chat.snapshot) == "Codex · ChatGPT · Workspace Personal · Plan Pro")
        #expect(await peer.writes.isEmpty)
    }

    @Test func mainProjectSelectionInvalidatesReviewEvenWithIdenticalNames() async throws {
        let peer = Peer()
        await peer.selectProject("a")
        let chat = await controller(peer)
        let review = QuestionsWidgetReview()
        let initial = QuestionsWidgetItem.open(in: chat.snapshot)
        let main = try #require(initial.first { $0.question.target.taskID == "main" })
        let scope = try #require(initial.first { $0.question.target.taskID == "scope" })
        #expect(main.project == nil)
        #expect(main.title == "Main · Workspace")
        #expect(scope.project == WorkspaceLocation.distinguish("Same", id: "a"))
        #expect(scope.project != WorkspaceLocation.distinguish("Same", id: "b"))
        review.toggle(main)
        review.draft = "Later"
        #expect(review.ready(via: chat))
        await peer.selectProject("b")
        await chat.refresh()
        let refreshed = QuestionsWidgetItem.open(in: chat.snapshot)
        let current = try #require(refreshed.first { $0.id == main.id })
        #expect(current.title == main.title)
        #expect(current != main)
        #expect(!scope.canAnswer(via: chat))
        #expect(review.submit(via: chat) == nil)
        #expect(review.draft == "Later")
        #expect(await peer.writes.isEmpty)
        review.toggle(main)
        review.toggle(current)
        let sending = try #require(review.submit(via: chat))
        await sending.value
        let writes = await peer.writes
        #expect(writes.compactMap(\.target) == [current.question.target])
    }

    @Test func closingBeforeDispatchDoesNotSendLater() async throws {
        let peer = Peer()
        let chat = await controller(peer)
        let review = QuestionsWidgetReview()
        let item = try #require(QuestionsWidgetItem.open(in: chat.snapshot).first)
        review.toggle(item)
        review.draft = "  literal *answer*  "
        let running = try #require(review.submit(via: chat))
        review.stopRemaining()
        await running.value
        await chat.refresh()
        #expect(await peer.writes.isEmpty)
        #expect(review.draft == "  literal *answer*  ")
        #expect(review.selected == [item])
    }
}
