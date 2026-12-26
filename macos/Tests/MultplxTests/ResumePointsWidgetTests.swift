import Foundation
import Testing
@testable import Multplx

@MainActor struct ResumePointsWidgetTests {
    @Test func cachedMissesRefreshOnRecordAndHitsNeverRetainAnOldAgentOrSuite() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let other = try #require(UserDefaults(suiteName: suite + "-other"))
        defer {
            defaults.removePersistentDomain(forName: suite)
            other.removePersistentDomain(forName: suite + "-other")
        }
        let store = ResumePointsStore()
        var state = ChatFixture.projection([ChatFixture.agent()])
        #expect(store.points(in: state, defaults: defaults).isEmpty)
        let point = ResumePoint(id: ResumePoint.key(state.agents[0], in: state),
                                tab: AgentWorkspaceTab.transcript.rawValue, message: "row", date: Date())
        store.record(point, defaults: defaults)
        #expect(store.points(in: state, defaults: defaults).first?.1 == point)
        state.agents[0].messages = [NativeMessage(id: "row", role: "user", text: "X", status: "sent")]
        let fresh = try #require(store.points(in: state, defaults: defaults).first)
        #expect(point.resolve(in: state, agent: fresh.0) == .transcript)
        #expect(store.points(in: state, defaults: other).isEmpty)
        #expect(store.points(in: state, defaults: defaults).first?.1 == point)
        store.clearCache()
        defaults.removeObject(forKey: "widgets.resume." + point.id)
        #expect(store.points(in: state, defaults: defaults).isEmpty)
    }

    @Test func onlyTheSameAssignmentProjectAndAccountCanResume() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var agent = ChatFixture.agent("worker")
        agent.projectID = "web"
        agent.messages = [NativeMessage(id: "row1", role: "assistant", text: "private reply", status: "completed")]
        var state = ChatFixture.projection([agent])
        let point = ResumePoint(id: ResumePoint.key(agent, in: state), tab: AgentWorkspaceTab.transcript.rawValue,
                                message: "row1", date: Date())
        ResumePointsStore().record(point, defaults: defaults)
        let restarted = ResumePointsStore()
        #expect(restarted.points(in: state, defaults: defaults).first?.1 == point)
        #expect(point.resolve(in: state, agent: agent) == .transcript)
        let data = try #require(defaults.data(forKey: "widgets.resume." + point.id))
        let body = String(decoding: data, as: UTF8.self)
        #expect(!body.contains("private reply") && !body.contains("fixture") && !body.contains("worker"))
        state.providers[0].account = "other"
        #expect(restarted.points(in: state, defaults: defaults).isEmpty)
        #expect(point.resolve(in: state, agent: agent) == nil)
        state = ChatFixture.projection([agent])
        state.agents[0].projectID = "mobile"
        #expect(restarted.points(in: state, defaults: defaults).isEmpty)
        var changed = ChatFixture.agent("worker", revision: 3)
        changed.projectID = "web"
        #expect(restarted.points(in: ChatFixture.projection([changed]), defaults: defaults).isEmpty)
        agent.historyTruncated = true
        agent.messages = [NativeMessage(id: "row2", role: "assistant", text: "private reply", status: "completed")]
        #expect(point.resolve(in: ChatFixture.projection([agent]), agent: agent) == nil)
    }

    @Test func mainAnchorCannotCrossASameNameProjectSwitch() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var state = AgentFixture.snapshot()
        state.projects.append(NativeProject(id: "second", name: "Shop", path: "/fixture/another"))
        state.agents[0].projectID = "shop"
        state.agents[0].messages = [NativeMessage(id: "row", role: "user", text: "X", status: "sent")]
        let original = state.agents[0]
        let point = ResumePoint(id: ResumePoint.key(original, in: state), tab: AgentWorkspaceTab.transcript.rawValue,
                                message: "row", date: Date())
        let store = ResumePointsStore()
        store.record(point, defaults: defaults)
        #expect(point.resolve(in: state, agent: original) == .transcript)
        state.agents[0].projectID = "second"
        #expect(store.points(in: state, defaults: defaults).isEmpty)
        #expect(point.resolve(in: state, agent: original) == nil)
        #expect(point.resolve(in: state, agent: state.agents[0]) == nil)
    }

    @Test func openRestoresTheSelectedTabAndAnchorWithoutTransportWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var state = AgentFixture.snapshot()
        state.agents[2].messages = [NativeMessage(id: "answer", role: "assistant", text: "X", status: "completed")]
        let peer = ChatPeer(state)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host)
        workspace.resumePointsEnabled = true
        await host.refresh()
        let agent = state.agents[2]
        let point = ResumePoint(id: ResumePoint.key(agent, in: state), tab: AgentWorkspaceTab.files.rawValue,
                                message: "answer", date: Date())
        #expect(!point.open(state.agents[3].target, in: workspace))
        #expect(workspace.sheet == nil)
        #expect(point.open(agent.target, in: workspace))
        #expect(workspace.sheet?.agent?.node.hostAgent?.target == agent.target)
        #expect(workspace.sheet?.agent?.workspaceTab == .files)
        #expect(workspace.sheet?.agent?.resumeVisit?.destination == "answer")
        let selection = try #require(workspace.sheet?.agent)
        #expect(selection.visit(in: workspace, agent: agent)?.destination == "answer")
        selection.resumeVisit = ResumePointsVisit(id: "another binding", message: "answer")
        #expect(selection.visit(in: workspace, agent: agent) == nil)
        #expect(await peer.writes.isEmpty)
    }

    @Test func removedPagesResumeOnlyTheOriginalConversationWithoutChangingItsData() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var state = AgentFixture.snapshot()
        state.agents[2].messages = [NativeMessage(id: "answer", role: "assistant", text: "X", status: "completed")]
        let peer = ChatPeer(state)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host)
        workspace.resumePointsEnabled = true
        await host.refresh()
        let agent = state.agents[2]
        let key = ResumePoint.key(agent, in: state)
        let draft = workspace.chat.drafts.drafts(for: agent.target).draft
        draft.text = "Unsent question"
        let defaults = try #require(UserDefaults(suiteName: root.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: root.lastPathComponent) }
        let routes: [(String, AgentWorkspaceTab)] = [
            ("Activity", .timeline), ("Details", .transcript), ("Results", .timeline), ("Browser", .transcript)
        ]
        for (old, expected) in routes {
            #expect(AgentWorkspaceTab(rawValue: old) == nil)
            let point = ResumePoint(id: key, tab: old, message: "answer", date: Date())
            let raw = try JSONEncoder().encode(point)
            defaults.set(raw, forKey: "widgets.resume." + key)
            let pair = try #require(ResumePointsStore().points(in: state, defaults: defaults).first)
            let restored = pair.1
            #expect(restored.destinationTab == expected)
            #expect(restored.resolve(in: state, agent: agent) == expected)
            let removed = ResumePoint(id: key, tab: old, message: "missing", date: Date())
            #expect(!removed.open(agent.target, in: workspace))
            #expect(!restored.open(state.agents[3].target, in: workspace))
            #expect(!restored.open(AgentFixture.target("leaf", revision: 1), in: workspace))
            #expect(workspace.sheet == nil)
            #expect(restored.open(agent.target, in: workspace))
            let selected = try #require(workspace.sheet?.agent)
            #expect(selected.node.hostAgent?.target == agent.target)
            #expect(selected.workspaceTab == expected)
            #expect(selected.resumeVisit?.destination == "answer")
            #expect(defaults.data(forKey: "widgets.resume." + key) == raw)
            #expect(draft.text == "Unsent question")
            #expect(host.snapshot?.agents == state.agents)
            #expect(host.snapshot?.questions == state.questions)
            #expect(await peer.writes.isEmpty)
            workspace.sheet = nil
        }
    }

    @Test func returnsToOneExactRowWithoutFallingBackToSimilarText() {
        let rows = [ChatMessage(id: "first", role: .user, text: "repeat"),
                    ChatMessage(id: "last", role: .user, text: "repeat")]
        let visit = ResumePointsVisit(id: "assignment", message: "last")
        #expect(visit.scrollID(for: [rows[0]]) == nil)
        #expect(visit.scrollID(for: rows) == "last")
        #expect(visit.scrollID(for: rows) == nil)
    }
}
