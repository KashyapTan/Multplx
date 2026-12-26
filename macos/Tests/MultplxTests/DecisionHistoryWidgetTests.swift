import Foundation
import Testing
@testable import Multplx

@MainActor struct DecisionHistoryWidgetTests {
    private let snapshot = AgentFixture.snapshot()
    private typealias Scope = DecisionHistoryWidgetFeed.Scope

    private func event(_ kind: String, _ key: String, status: String = "saved") -> NativeEvent {
        let question = kind == "question"
        return NativeEvent(id: kind + key, origin: AgentFixture.target("leaf"),
                           category: question ? "question" : "activity", kind: kind, status: status,
                           text: "  *literal* \(kind)\n", actor: kind == "decision" ? "human" : "agent",
                           correlationID: (question ? "prompt-" : "message-") + key, questionID: "prompt-" + key)
    }

    private func decision(_ key: String, submitted: Bool = false, reply: NativeEvent? = nil) -> NativeDecision {
        let status = reply != nil ? "answered" : (submitted ? "sent" : "saved")
        return NativeDecision(question: event("question", key, status: status), decision: event("decision", key),
                              reply: reply, submitted: submitted, choices: ["Yes", "No"],
                              projectID: "shop", taskName: "Tax rule")
    }

    private func page(_ rows: [NativeDecision], project: String? = nil, next: String? = nil) -> NativeDecisionPage {
        NativeDecisionPage(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: snapshot.cursor,
                           projectID: project, rows: rows, nextBefore: next)
    }

    @Test func literalAnswersAndLinkedRepliesAreIndependentOfSubmissionTime() throws {
        let rows = [decision("first"), decision("second", submitted: true),
                    decision("third", reply: event("reply", "third"))]
        try page(rows).validateDecisions(in: snapshot)
        #expect(rows.map(\.historyStage) == ["Answer saved locally", "Provider started the message", "Reply received"])
        #expect(rows[0].decision.text == "  *literal* decision\n")
        #expect(rows[0].decision.historyTime == "Time unavailable")
        #expect(rows[2].historySource(in: snapshot) == "Details · Shop")
        #expect(rows[2].reply?.text == "  *literal* reply\n")
        #expect(!rows[2].submitted)
        var wrongReply = event("reply", "first")
        wrongReply.correlationID = "prompt-first"
        let unrelated = decision("first", reply: wrongReply)
        #expect(throws: NativeHostError.self) { try page([unrelated]).validateDecisions(in: snapshot) }
        let row = rows[0]
        let approval = NativeDecision(question: event("permission", "first"), decision: row.decision,
                                      reply: nil, submitted: false, choices: [], projectID: "shop", taskName: "Tax")
        #expect(throws: NativeHostError.self) { try page([approval]).validateDecisions(in: snapshot) }
    }

    @Test func previewShowsExactlyWhatTheUserWroteAcrossDeliveryStages() {
        let rows = [decision("stored"), decision("submitted", submitted: true),
                    decision("done", reply: event("reply", "done"))]
        for row in rows {
            #expect(row.previewAnswer == "“  *literal* decision\n”")
        }
    }

    @Test func historyUsesTheRecordedNameWhenTheAgentCannotBeResolved() {
        let input = decision("opaque")
        let row = NativeDecision(question: input.question, decision: input.decision, reply: nil, submitted: false,
                                 choices: [], projectID: "project-private", taskName: "Details")
        #expect(row.historySource(in: snapshot) == "Details · Project unavailable")
        #expect(row.historySource(in: nil) == "Details · Project unavailable")
        #expect(snapshot.decisionProjectLabel("project-private") == "Project unavailable")
    }

    @Test func mainHistoryRemainsWorkspaceWideAfterProjectSwitch() {
        var live = snapshot
        live.projects.append(NativeProject(id: "other", name: "Shop", path: "/fixture/other"))
        live.questions = ["main", "leaf"].map {
            NativeQuestion(id: "q", target: AgentFixture.target($0), kind: "question",
                           text: "Question", status: "answered")
        }
        let question = NativeEvent(id: "q", origin: AgentFixture.target("main"), category: "question",
                                   kind: "question", status: "saved", text: "Question", actor: "agent")
        let answer = NativeEvent(id: "a", origin: AgentFixture.target("main"), category: "activity",
                                 kind: "decision", status: "recorded", text: "Answer", actor: "human")
        let row = NativeDecision(question: question, decision: answer, reply: nil,
                                 submitted: false, choices: [], projectID: nil, taskName: "Main")
        for project in ["shop", "other"] {
            live.agents[0].projectID = project
            #expect(live.answeredCount(projectID: nil) == 2)
            #expect(live.answeredCount(projectID: "shop") == 1)
            #expect(live.answeredCount(projectID: "other") == 0)
            #expect(row.historySource(in: live) == "Main · Workspace")
        }
        #expect(live.decisionProjectLabel("shop") != live.decisionProjectLabel("other"))
    }

    @Test func supersededHistoryPreservesTheLastProvenStageAndReportsMissingLinks() async throws {
        let row = NativeDecision(question: event("question", "q", status: "superseded"),
                                 decision: event("decision", "q"), reply: nil, submitted: true,
                                 choices: [], projectID: "shop", taskName: "Tax")
        try page([row]).validateDecisions(in: snapshot)
        #expect(row.historyStage == "Provider started the message for an earlier assignment")
        let feed = DecisionHistoryWidgetFeed()
        let scope = try #require(Scope(snapshot, projectID: nil))
        await feed.read(scope, earlier: false) { _ in
            throw NativeHostError(code: "incomplete_history", message: "missing")
        }
        #expect(feed.problem?.contains("incomplete") == true)
        #expect(feed.rows.isEmpty)
    }

    @Test func failedEarlierReadsPreserveVisibleRowsAndExposeGaps() async throws {
        let feed = DecisionHistoryWidgetFeed()
        let scope = try #require(Scope(snapshot, projectID: nil))
        let first = decision("one")
        let second = decision("two")
        await feed.read(scope, earlier: false) { before in
            #expect(before == nil)
            return page([first], next: "earlier")
        }
        for invalid in [page([first]), page([second], next: "earlier"), page([second], project: "shop")] {
            await feed.read(scope, earlier: true) { _ in invalid }
            #expect(feed.rows == [first])
            #expect(feed.problem != nil)
            #expect(feed.next == "earlier")
        }
        await feed.read(scope, earlier: true) { _ in throw NativeHostError.disconnected }
        #expect(feed.problem != nil)
        #expect(feed.rows == [first])
        await feed.read(scope, earlier: true) { before in
            #expect(before == "earlier")
            return page([second])
        }
        #expect(feed.rows == [first, second])
        #expect(feed.next == nil)
        #expect(feed.problem == nil)
        await feed.read(nil, earlier: false) { _ in
            Issue.record("No active scope must never start a read")
            throw NativeHostError.stale
        }
        #expect(feed.rows.isEmpty)
    }

    @Test func cursorRefreshRetainsOnlySameScopeRowsAndNeverMixesPagination() async throws {
        let feed = DecisionHistoryWidgetFeed()
        let first = try #require(Scope(snapshot, projectID: nil))
        let row = decision("initial")
        await feed.read(first, earlier: false) { _ in page([row], next: "earlier") }
        var next = NativeHostSnapshot(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: snapshot.cursor + 1,
                                      service: "foreground", readOnly: false, observedAtMs: 2)
        next.agents = snapshot.agents
        let second = try #require(Scope(next, projectID: nil))
        let replacement = decision("latest")
        await feed.read(second, earlier: true) { before in
            #expect(before == nil)
            #expect(second.canDisplay(feed.scope))
            #expect(feed.scope == first && feed.rows == [row])
            return NativeDecisionPage(ownerID: next.ownerID, homeID: next.homeID, cursor: next.cursor,
                                      projectID: nil, rows: [replacement], nextBefore: "earlier")
        }
        #expect(feed.scope == second && feed.rows == [replacement])
        let project = try #require(Scope(next, projectID: "shop"))
        await feed.read(project, earlier: false) { _ in
            #expect(feed.rows.isEmpty && feed.next == nil)
            throw NativeHostError.stale
        }
        #expect(feed.rows.isEmpty)
    }

    @Test func delayedPageCannotReplaceNewProject() async throws {
        let feed = DecisionHistoryWidgetFeed()
        let all = try #require(Scope(snapshot, projectID: nil))
        let project = try #require(Scope(snapshot, projectID: "shop"))
        let recent = decision("project")
        let old = decision("all")
        await feed.read(all, earlier: false) { _ in
            await feed.read(project, earlier: true) { before in
                #expect(before == nil)
                return page([recent], project: "shop")
            }
            return page([old], next: "stale")
        }
        #expect(feed.scope == project)
        #expect(feed.rows == [recent])
        #expect(feed.next == nil)
        #expect(!feed.loading)
    }
}
