import SwiftUI
import Testing
@testable import Multplx

struct AgentThreadsTests {
    private func rows(_ state: NativeHostSnapshot) throws -> [AgentThreads.Row] {
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        return AgentThreads(model: GraphModel(snapshot), state: state).rows
    }

    @Test func treeUsesRecordedDelegationsWithoutLosingHiddenOrHistoricalAgents() throws {
        var state = AgentFixture.snapshot()
        state.agents[1].graphHidden = true
        state.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Details", role: "reviewer",
                                       provider: "cursor", state: "completed", parentID: "main",
                                       parentDelivered: true, hasPendingEffects: false)
        let tree = try rows(state)
        #expect(tree.map(\.agent.id) == ["main", "scope", "leaf", "other"])
        #expect(tree.map(\.depth) == [0, 1, 2, 1])
        #expect(tree[0].role == "Head orchestrator")
        #expect(tree[1].role == "Sub-orchestrator")
        #expect(tree[1].node.graphHidden)
        #expect(tree[2].continuing == IndexSet(integer: 0))
        #expect(tree[3].node.isHistorical)
        #expect(tree.map(\.status) == [.waiting, .waiting, .needsMe, .done])
        var filter = AgentThreadNavigation()
        filter.searching = true
        filter.query = "  details  "
        #expect(tree.filter(filter.matches).map(\.agent.id) == ["leaf", "other"])
        filter.query = "SHOP"
        #expect(tree.filter(filter.matches).map(\.agent.id) == ["leaf"])
        filter.searching = false
        #expect(tree.filter(filter.matches).count == 4)
    }

    @Test func openingATaskRevealsTheSelectedThreadAndKeepsOtherGroupsCollapsed() throws {
        let tree = try rows(AgentFixture.snapshot())
        let selected = try #require(tree.first { $0.agent.id == "leaf" })
        var navigation = AgentThreadNavigation()
        navigation.mode = .status
        navigation.collapsed = [.needsMe, .working, .done]
        navigation.searching = true
        navigation.query = "Dates"
        #expect(!navigation.matches(selected))
        navigation.reveal(group: selected.status)
        #expect(navigation.matches(selected))
        #expect(!navigation.searching && navigation.query.isEmpty)
        #expect(navigation.mode == .status)
        #expect(navigation.collapsed == [.working, .done])
        let first = navigation.revealRequest
        navigation.reveal(group: selected.status)
        #expect(navigation.revealRequest != first)
        navigation.reveal(group: nil)
        #expect(navigation.collapsed == [.working, .done])
    }

    @Test func statusSearchAndTreePreserveOneStableRowPerVisibleRecipient() throws {
        let tree = try rows(AgentFixture.snapshot())
        let keys = tree.map(\.id)
        var navigation = AgentThreadNavigation()
        #expect(navigation.entries(tree).map(\.id) == keys)
        navigation.mode = .status
        let status = navigation.entries(tree).map(\.id)
        #expect(status == [keys[0], "group:Needs me", keys[2], "group:Waiting", keys[1], keys[3]])
        navigation.collapsed.insert(.waiting)
        #expect(navigation.entries(tree).map(\.id) == Array(status.prefix(4)))
        navigation.searching = true
        navigation.query = "Dates"
        #expect(navigation.entries(tree.filter(navigation.matches)).map(\.id) == [keys[3]])
        navigation.reveal(group: .waiting)
        #expect(navigation.entries(tree).map(\.id) == status)
    }

    @Test func detachedAndCyclicBranchesDoNotInventRootEdges() throws {
        var state = AgentFixture.snapshot()
        state.agents[1].parentID = "leaf"
        state.agents[3].parentID = nil
        let tree = try rows(state)
        #expect(Set(tree.map(\.agent.id)).count == 4 && tree.count == 4)
        #expect(tree.allSatisfy { $0.parent != GraphModel.rootID })
        #expect(tree.first(where: { $0.agent.id == "other" })?.depth == 0)
    }

    @Test func decisionsPrecedeActivityAndOnlyExactPendingDecisionsCount() throws {
        var state = AgentFixture.snapshot()
        let main = state.agents[0]
        state.agents[0] = NativeAgent(target: main.target, name: main.name, role: main.role, provider: "codex", state: "busy")
        state.questions.append(NativeQuestion(id: "perm", target: main.target, kind: "permission",
                                              text: "Approve?", status: "pending"))
        let pending = try rows(state)
        #expect(pending[0].status == .needsMe)
        state.questions = [NativeQuestion(id: "perm", target: AgentFixture.target("main", turn: "old"),
                                          kind: "permission", text: "Approve?", status: "pending")]
        let active = try rows(state)
        #expect(active.map(\.status) == [.working, .waiting, .waiting, .waiting])
    }

    @Test func providerMarkFollowsHostRatherThanTheModelName() throws {
        var state = AgentFixture.snapshot()
        let original = try rows(state)
        #expect(original[0].provider == .codex)
        #expect(original[2].modelDescription == "Claude · observed")
        #expect(original[3].modelDescription == "Cursor · Requested selected")
        state.agents[2] = NativeAgent(target: AgentFixture.target("leaf"), name: "Details", role: "reviewer",
                                      provider: "cursor", state: "idle", parentID: "scope", actualModel: "claude-sonnet",
                                      preferences: NativePreferences(effort: "high", permission: "read_only",
                                                                     permissions: [], editable: true, revision: 2))
        state.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Dates", role: "researcher",
                                      provider: "pending", state: "blocked", parentID: "main")
        let switched = try rows(state)
        #expect(switched[2].provider == .cursor)
        #expect(switched[2].modelDescription.contains("Cursor · claude-sonnet · Effort"))
        #expect(switched[3].provider == nil)
        #expect(switched[3].modelDescription == "Provider pending · Model unconfirmed")
    }

    @Test func shellUsesLogicalWidthsAndKeepsTheEditorVisible() {
        for width: CGFloat in [653, 800, 850, 1090, 1440, 2400] {
            let both = AgentThreadLayout(width: width, showThreads: true, showRail: true)
            #expect(both.threads == (width >= 850))
            #expect(both.rail == (width >= 1090))
            let footprint = (both.threads ? both.threadsWidth : 0) + (both.rail ? both.railWidth : 0)
            #expect(width - footprint >= 540)
        }
        let hidden = AgentThreadLayout(width: 850, showThreads: false, showRail: true)
        #expect(!hidden.threads && hidden.rail)
    }
}
