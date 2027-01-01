import SwiftUI
import Testing
@testable import Multplx

extension AgentFixture {
    static func sidebarThread(_ number: Int, state: String = "idle", turn: String? = nil,
                              title: String? = nil) -> NativeAgent {
        let id = "thread-\(number)"
        let target = NativeTarget(homeID: "home-main", ownerID: "owner", epoch: 1, conversationID: id,
                                  taskID: id, attemptID: "attempt-\(id)", generation: 1, revision: 1,
                                  executionID: "execution-\(id)", sessionID: nil, turnID: turn)
        return NativeAgent(target: target, name: title ?? "Thread \(number)", role: "worker", provider: "claude",
                           state: state, projectID: "shop", requestedModel: "selected")
    }
}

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
        // The reviewer under Launch and the direct sibling have the same title
        // and task ID. Only their conversation IDs identify them in this session.
        #expect(tree[2].agent.target.taskID == tree[3].agent.target.taskID)
        #expect(tree[2].recipient == "Details · leaf")
        #expect(tree[3].recipient == "Details · ther")
        #expect(tree[2].node.task?.cardTitle == tree[2].recipient)
        #expect(tree[3].node.task?.cardTitle == tree[3].recipient)
        #expect(tree.map(\.status) == [.waiting, .waiting, .needsMe, .done])
        var filter = AgentThreadNavigation()
        filter.searching = true
        filter.query = "  details  "
        #expect(tree.filter(filter.matches).map(\.agent.id) == ["leaf", "other"])
        filter.query = "Details · ther"
        #expect(tree.filter(filter.matches).map(\.agent.id) == ["other"])
        filter.query = "SHOP"
        #expect(tree.filter(filter.matches).map(\.agent.id) == ["leaf"])
        filter.searching = false
        #expect(tree.filter(filter.matches).count == 4)
    }

    @Test func workerTitlesCanCollideWithTheMainChatAndIndividualThreads() throws {
        var state = AgentFixture.snapshot()
        let coordinator = NativeAgent(target: AgentFixture.target("chat-935f"), name: "Orchestrator",
                                      role: "coordinator", provider: "codex", state: "busy", parentID: "main")
        let worker = NativeAgent(target: AgentFixture.target("chat-81864"), name: "Bridge",
                                 role: "researcher", provider: "codex", state: "idle", parentID: coordinator.id)
        let individual = AgentFixture.sidebarThread(21864, title: "Bridge")
        state.agents = [state.agents[0], coordinator, worker, individual]
        state.questions = []
        state.evidence = []
        let titles = try Dictionary(uniqueKeysWithValues: rows(state).map { ($0.agent.id, $0.recipient) })
        #expect(titles["main"] == "Orchestrator")
        #expect(titles[coordinator.id] == "Orchestrator · 935f")
        #expect(titles[worker.id] == "Bridge · 81864")
        #expect(titles[individual.id] == "Bridge · 21864")
    }

    @Test func individualThreadsAreSearchablePeersWithNoTreeGuides() throws {
        var state = AgentFixture.snapshot()
        var hidden = AgentFixture.sidebarThread(1)
        hidden.graphHidden = true
        var earlier = AgentFixture.sidebarThread(2)
        earlier.archived = true
        state.agents.insert(hidden, at: 1)
        state.agents.append(earlier)
        let tree = try rows(state)
        let direct = tree.filter { $0.agent.isIndividual }
        #expect(tree.filter { !$0.agent.isIndividual }.map(\.depth) == [0, 1, 2, 1])
        #expect(direct.count == 2)
        #expect(direct.allSatisfy { $0.parent == nil && $0.depth == 0 && $0.continuing.isEmpty && !$0.node.isRoot })
        #expect(direct.allSatisfy { $0.role == "Individual thread" && $0.provider == .claude })
        let live = try #require(direct.first { $0.agent.target == hidden.target })
        let history = try #require(direct.first { $0.agent.target == earlier.target })
        #expect(live.node.graphHidden && live.node.task?.canMessage == true && live.status == .waiting)
        #expect(history.node.task?.canMessage == false && history.status == .done)
        var navigation = AgentThreadNavigation()
        navigation.mode = .status
        navigation.collapsed = [.waiting, .done]
        #expect(!navigation.entries(tree).contains { $0.id == live.id })
        navigation.searching = true
        navigation.query = "individual thread"
        #expect(tree.filter(navigation.matches).map(\.id) == direct.map(\.id))
        navigation.query = "worker"
        #expect(tree.filter(navigation.matches).map(\.id) == direct.map(\.id))
        navigation.query = "Thread 1"
        #expect(navigation.entries(tree.filter(navigation.matches)).map(\.id) == [live.id])
        navigation.reveal(group: live.status)
        #expect(navigation.entries(tree).filter { $0.id == live.id }.count == 1)
        #expect(!navigation.entries(tree).contains { $0.id == history.id })
    }

    @Test func matchingThreadTitlesKeepDistinctSuffixesThroughSearchAndRegrouping() throws {
        let title = "Review the same brief"
        let first = AgentFixture.sidebarThread(712345, title: title)
        let second = AgentFixture.sidebarThread(722345, title: title)
        let third = AgentFixture.sidebarThread(739876, title: title)
        let unique = AgentFixture.sidebarThread(742345, title: title + "?")
        var state = AgentFixture.snapshot()
        state.agents.append(contentsOf: [first, second, third, unique])
        let expected = [first.id: "12345", second.id: "22345", third.id: "9876"]
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let model = GraphModel(snapshot)
        let original = try rows(state)
        for row in original {
            if let suffix = expected[row.agent.id] {
                #expect(row.node.title == title && row.role == "Individual thread")
                #expect(row.subtitle == suffix + " · Individual thread")
                #expect(row.recipient == title + " · " + suffix)
                let scope = AgentWorkspaceScope(agent: row.agent, node: row.node, model: model,
                                                snapshot: snapshot, changed: false, readOnly: false)
                #expect(scope.recipient(row.node) == row.recipient)
                #expect(row.node.task?.cardTitle == row.recipient)
            } else {
                #expect(row.subtitle == row.role && row.recipient == row.node.title)
            }
        }

        var navigation = AgentThreadNavigation()
        navigation.mode = .status
        navigation.collapsed = [.waiting]
        navigation.searching = true
        navigation.query = "22345"
        let results = navigation.entries(original.filter(navigation.matches))
        try #require(results.count == 1)
        guard case .thread(let match) = results[0] else {
            Issue.record("Expected a thread")
            return
        }
        #expect(match.agent.target == second.target && match.recipient == title + " · 22345")
        navigation.query = match.recipient
        #expect(original.filter(navigation.matches).map(\.agent.target) == [second.target])
        let board = TaskFilter(project: "shop", search: match.recipient)
        #expect(snapshot.tasks.filter { board.matches($0) }.map(\.nativeTarget) == [second.target])
        let selectedTask = try #require(match.node.task)
        #expect(!TaskFilter(project: "other", search: match.recipient).matches(selectedTask))

        state = AgentFixture.snapshot()
        let working = AgentFixture.sidebarThread(722345, state: "busy", turn: "next", title: title)
        state.agents += [unique, third, working, first]
        let updated = try rows(state)
        navigation.reveal(group: .working)
        let visible = navigation.entries(updated).compactMap { entry -> AgentThreads.Row? in
            guard case .thread(let row) = entry, row.id == match.id else { return nil }
            return row
        }
        #expect(visible.map(\.agent.target) == [working.target])
        #expect(visible.first?.recipient == match.recipient)
    }

    @Test func individualControlsUseOnlySessionAndArchiveCapabilities() {
        var state = AgentFixture.snapshot()
        func actions(_ agent: NativeAgent) -> [AgentAction] {
            state.agents[3] = agent
            return AgentAction.available(for: agent.target, in: state)
        }
        var thread = AgentFixture.sidebarThread(1)
        #expect(actions(thread).isEmpty)
        thread.canArchive = true
        #expect(actions(thread) == [.archive])
        thread.archiveBlocker = "Pending work"
        #expect(actions(thread).isEmpty)
        thread.archived = true
        #expect(actions(thread) == [.open])
        #expect(actions(AgentFixture.sidebarThread(1, state: "busy", turn: "turn")) == [.stop])
        var paused = AgentFixture.sidebarThread(1, state: "interrupted")
        paused.paused = true
        #expect(actions(paused) == [.resume])
        #expect(AgentHandoff(paused) == nil)
        #expect(AgentTransfer.choices(for: paused.target, in: state).isEmpty)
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
