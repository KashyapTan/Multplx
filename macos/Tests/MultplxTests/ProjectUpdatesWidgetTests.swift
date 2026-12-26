import Foundation
import Testing
@testable import Multplx

struct ProjectUpdatesWidgetTests {
    private func update(_ id: String, _ chat: String = "leaf") -> NativeEvent {
        NativeEvent(id: id, origin: AgentFixture.target(chat), category: "update", kind: "failed",
                    status: "reported", text: "Identical failure reports", timestampMs: 10, actor: "host")
    }

    @Test @MainActor func projectEventOpensOnlyItsCurrentAgentsTimeline() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ProjectTimeline.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = ChatPeer(AgentFixture.snapshot())
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        try #require(workspace.store.hasLiveProjection)
        var event = update("source")
        #expect(!workspace.openProjectTimeline(for: event, project: "shop"))
        event.target = AgentFixture.target("leaf", generation: 2)
        #expect(!workspace.openProjectTimeline(for: event, project: "shop"))
        event.target = AgentFixture.target("other")
        #expect(!workspace.openProjectTimeline(for: event, project: "shop"))
        event.target = event.origin
        #expect(!workspace.openProjectTimeline(for: event, project: "different"))
        #expect(workspace.sheet == nil)
        let draft = workspace.chat.drafts.drafts(for: event.origin).draft
        draft.text = "Keep this reply"
        #expect(workspace.openProjectTimeline(for: event, project: "shop"))
        let selected = try #require(workspace.sheet?.agent)
        #expect(selected.node.hostAgent?.target == event.origin)
        #expect(selected.workspaceTab == .timeline && selected.resumeVisit == nil)
        workspace.sheet = nil
        #expect(workspace.showAgent(event.origin))
        #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
        #expect(draft.text == "Keep this reply")
        #expect(await peer.writes.isEmpty)
    }

    @Test func statusAppearsOnceAndAcknowledgementPreservesTheOutcome() {
        var failure = update("id")
        #expect(failure.projectUpdateLabel == "Failed")
        failure.acknowledged = true
        #expect(failure.projectUpdateLabel == "Failed, acknowledged")
        #expect(failure.text == "Identical failure reports")
    }

    @Test func mainEventsNeverFollowTheDefaultProject() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var state = AgentFixture.snapshot()
        state.projects.append(NativeProject(id: "second", name: "Shop", path: "/fixture/another"))
        let main = state.agents[0].target
        let events = [
            NativeEvent(id: "question", origin: main, category: "question", kind: "question",
                        status: "pending", text: "Workspace question", actor: "agent"),
            NativeEvent(id: "permission", origin: main, category: "permission", kind: "permission",
                        status: "pending", text: "Workspace permission", actor: "provider"),
            NativeEvent(id: "decision", origin: main, category: "activity", kind: "decision",
                        status: "recorded", text: "Workspace reply", actor: "human"),
            NativeEvent(id: "turn", origin: main, category: "activity", kind: "note",
                        status: "completed", text: "Workspace turn", actor: "host"),
            update("assigned")
        ]
        for project in ["shop", "second"] {
            state.agents[0].projectID = project
            let history = ProjectUpdatesHistory(state: state, events: events, partial: false, defaults: defaults)
            #expect(history.groups.map(\.id) == ["shop"])
            #expect(history.groups.first?.events.map(\.id) == ["assigned"])
            #expect(!history.incomplete)
        }
    }

    @Test func usesLocalProjectVisitsAndHostOrderWithoutTimestampInference() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var state = AgentFixture.snapshot()
        state.agents[3].projectID = "web"
        let events = [update("newer"), update("other", "other"), update("earlier")]
        let history = ProjectUpdatesHistory(state: state, events: events, partial: false, defaults: defaults)
        #expect(history.count == 3)
        let shop = try #require(history.groups.first { $0.id == "shop" })
        #expect(shop.events.map(\.id) == ["newer", "earlier"])
        shop.markVisited(defaults: defaults)
        let next = ProjectUpdatesHistory(state: state, events: events + [update("late")],
                                         partial: false, defaults: defaults)
        #expect(next.count == 2)
        #expect(next.groups.first(where: { $0.id == "shop" })?.events.map(\.id) == ["late"])
        #expect(next.groups.first(where: { $0.id == "web" })?.events.map(\.id) == ["other"])
        let missing = ProjectUpdatesHistory(state: state, events: [events[0]], partial: false, defaults: defaults)
        #expect(missing.incomplete)
    }

    @Test func refusesToAdvanceIncompleteProjectsAndDoesNotPromoteUnverifiedResults() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AgentFixture.snapshot()
        var result = NativeEvent(id: "done", origin: AgentFixture.target("leaf"), category: "result", kind: "result",
                                 status: "verified", text: "Report", actor: "agent")
        #expect(!ProjectUpdatesHistory.includes(result))
        result.verified = true
        let partial = ProjectUpdatesHistory(state: state, events: [result], partial: true, defaults: defaults)
        #expect(partial.count == 1 && partial.incomplete)
        partial.groups.first?.markVisited(defaults: defaults)
        let full = ProjectUpdatesHistory(state: state, events: [result], partial: false, defaults: defaults)
        #expect(full.count == 1 && !full.incomplete)
        full.groups.first?.markVisited(defaults: defaults)
        result.verified = false
        let revoked = ProjectUpdatesHistory(state: state, events: [result], partial: false, defaults: defaults)
        #expect(revoked.count == 0 && !revoked.incomplete)
        let changed = ProjectUpdatesHistory(state: state, events: [update("missing", "deleted")],
                                            partial: false, defaults: defaults)
        #expect(changed.unbound == 1 && changed.incomplete && changed.count == 0)
    }
}
