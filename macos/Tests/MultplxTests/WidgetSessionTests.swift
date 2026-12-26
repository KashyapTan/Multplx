import Foundation
import Testing
@testable import Multplx

@MainActor struct WidgetSessionTests {
    private func state(_ id: String) -> NativeHostSnapshot {
        var snapshot = AgentFixture.snapshot()
        snapshot.workspaceSessionID = id
        snapshot.workspaceSessions = ["main", "new"].map {
            NativeWorkspaceSession(id: $0, title: "Session", updatedAtMs: 7, activeCount: 0, pendingCount: 0)
        }
        if id != "main" {
            let target = NativeTarget(homeID: snapshot.homeID, ownerID: snapshot.ownerID, epoch: 1,
                                      conversationID: id, taskID: "main", attemptID: "attempt", generation: 1,
                                      revision: 1, executionID: "execution", sessionID: nil, turnID: nil)
            snapshot.agents = [NativeAgent(target: target, name: "Main", role: "orchestrator",
                                           provider: "codex", state: "idle")]
            snapshot.questions = []
            snapshot.evidence = []
        }
        return snapshot
    }

    @Test func questionsReviewAndResultPinsFollowTheGraphWithoutForgettingPreviousWork() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let widgets = WorkspaceWidgets(defaults: defaults)
        let original = state("main")
        let fresh = state("new")
        try original.validate()
        try fresh.validate()
        #expect(original.widgetScope == AgentFixture.snapshot().widgetScope)
        let review = widgets.questions(in: original)
        review.draft = "Under review"
        let other = widgets.questions(in: fresh)
        #expect(other.draft.isEmpty && other.resumeAction == nil)
        other.draft = "Independent"
        #expect(widgets.questions(in: original).draft == "Under review")
        #expect(widgets.questions(in: fresh).draft == "Independent")
        let key = ReviewGroup.storageKey(home: AgentFixture.home, homeID: original.widgetScope)
        #expect(key == ReviewGroup.storageKey(home: AgentFixture.home, homeID: original.homeID))
        #expect(key != ReviewGroup.storageKey(home: AgentFixture.home, homeID: fresh.widgetScope))
    }

    @Test func newSessionDoesNotReportMissingProjectActivityOrLoseVisitsOnReturn() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = state("main")
        let events = [NativeEvent(id: "event", origin: AgentFixture.target("leaf"), category: "update",
                                  kind: "failed", status: "reported", text: "Report", actor: "host")]
        let before = ProjectUpdatesHistory(state: original, events: events, partial: false, defaults: defaults)
        try #require(before.groups.first).markVisited(defaults: defaults)
        let fresh = ProjectUpdatesHistory(state: state("new"), events: [], partial: false, defaults: defaults)
        #expect(!fresh.incomplete && fresh.groups.isEmpty)
        let restored = ProjectUpdatesHistory(state: original, events: events, partial: false, defaults: defaults)
        #expect(restored.count == 0 && !restored.incomplete)
    }

    @Test func legacyChatPositionsSurviveVisitingAnotherSession() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = state("main")
        let agent = try #require(original.main)
        let store = ResumePointsStore()
        let point = ResumePoint(id: ResumePoint.key(agent, in: original), tab: "Transcript", message: nil, date: .now)
        store.record(point, defaults: defaults)
        #expect(store.points(in: state("new"), defaults: defaults).isEmpty)
        #expect(store.points(in: original, defaults: defaults).first?.1 == point)
        #expect(point.resolve(in: original, agent: agent) == .transcript)
    }
}
