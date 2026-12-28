import Foundation
import Testing
@testable import Multplx

struct AgentGraphVisibilityTests {
    private static func child(_ state: String, hidden: Bool = false) -> NativeAgent {
        let target = AgentFixture.target("leaf", turn: state == "busy" ? "running" : nil)
        var agent = NativeAgent(target: target, name: "Review", role: "researcher", provider: "codex",
                                state: state, parentID: "scope", parentDelivered: false, graphHidden: hidden,
                                retirementBlocker: "Finish outstanding work.", completionBlocker: "Verify a result.",
                                hasPendingEffects: false)
        if state == "failed" {
            agent.paused = true
            agent.queue = [.init(id: "next", text: "Follow up", held: false, routed: true)]
        }
        return agent
    }

    private static func state(_ child: NativeAgent) -> NativeHostSnapshot {
        var state = AgentFixture.snapshot()
        state.agents[2] = child
        state.questions = []
        return state
    }

    @Test(arguments: ["busy", "idle", "blocked", "failed", "interrupted", "completed"])
    func hiddenWorkIsSearchableAndKeepsItsActionsAndEvidence(state: String) throws {
        let agent = Self.child(state, hidden: true)
        let native = Self.state(agent)
        let snapshot = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let key = PortfolioTask.key(for: agent.target)
        let model = GraphModel(snapshot)
        let node = try #require(model.byID[key])
        #expect(node.hostAgent == agent)
        #expect(node.task?.artifacts.count == 2)
        #expect(ChatSidebarRow.rows(snapshot: snapshot, project: nil, collapsed: []).contains { $0.id == key })
        #expect(snapshot.currentGraphAgents?.contains(key) == false)
        #expect(OrbitFilters.matches(model, query: "hidden from graph").map(\.id) == [key])
        #expect(OrbitFilters(includeHistory: true, scope: key, revealed: key).scene(model).indices[key] == nil)
        let rows = TaskBoard(snapshot: snapshot, filter: TaskFilter(search: "hidden"))
        #expect(rows.lanes.flatMap(\.tasks).filter { !$0.isHistory }.map(\.id) == [key])
        let restored = GraphModel(snapshot, visibility: [agent.target: false])
        #expect(OrbitFilters().scene(restored).indices[key] != nil)
        #expect(model.orbitIndex(for: key) == restored.orbitIndex(for: key))
        #expect(AgentAction.available(for: agent.target, in: native).contains(.retire) == false)
    }

    @Test func hidingAnAncestorPreservesReportsAndNeverInventsANewParent() throws {
        var native = AgentFixture.snapshot()
        native.agents[1].graphHidden = true
        let snapshot = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let model = GraphModel(snapshot)
        let cache = OrbitSceneCache()
        let scope = PortfolioTask.key(for: native.agents[1].target)
        let leaf = PortfolioTask.key(for: native.agents[2].target)
        let scene = cache.scene(model, filters: OrbitFilters())
        #expect(scene.indices[scope] == nil)
        let index = try #require(scene.indices[leaf])
        #expect(scene.bodies[index].parent == nil)
        #expect(model.byID[leaf]?.parentID == scope)
        let restored = GraphModel(snapshot, visibility: [native.agents[1].target: false])
        let expanded = cache.scene(restored, filters: OrbitFilters())
        let child = try #require(expanded.indices[leaf])
        let parent = try #require(expanded.indices[scope])
        #expect(expanded.bodies[child].parent == parent)
        #expect(cache.scene(restored, filters: OrbitFilters(collapsed: [scope])).indices[leaf] == nil)
    }

    @Test func hidingPendingQuestionKeepsInboxAndTaskAttention() throws {
        var native = AgentFixture.snapshot()
        native.agents[2].graphHidden = true
        let snapshot = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let model = GraphModel(snapshot)
        let key = PortfolioTask.key(for: native.agents[2].target)
        #expect(snapshot.attention.map(\.taskKey) == [key])
        #expect(TaskBoard(snapshot: snapshot).lanes.first { $0.id == .needsAnswer }?.tasks.map(\.id) == [key])
        #expect(OrbitFilters().scene(model).indices[key] == nil)
        #expect(OrbitFilters(includeHistory: true).scene(model).indices[key] == nil)
        var filters = OrbitFilters(scope: key, revealed: key)
        filters.reconcile(model)
        #expect(filters.scope == nil && filters.revealed == nil)
    }

    @Test(arguments: ["completed", "cancelled", "archived", "retired"])
    func restorationHonorsHistory(state: String) throws {
        var agent = Self.child(state == "archived" ? "idle" : state, hidden: true)
        agent.archived = state == "archived" || state == "retired"
        agent.parentDelivered = true
        let snapshot = try PortfolioSnapshot(native: Self.state(agent), home: AgentFixture.home)
        let model = GraphModel(snapshot, visibility: [agent.target: false])
        let key = PortfolioTask.key(for: agent.target)
        #expect(OrbitFilters().scene(model).indices[key] == nil)
        #expect(OrbitFilters(includeHistory: true).scene(model).indices[key] != nil)
        #expect(TaskBoard(snapshot: snapshot).lanes.flatMap(\.tasks).filter(\.isHistory).map(\.id) == [key])
    }

    @Test func closedCoordinatorAllowsExplicitReviewAndCancellationWithoutResuming() {
        var agent = Self.child("completed")
        agent.reportingBlocker = "A coordinator has closed."
        agent.paused = true
        agent.completionBlocker = nil
        agent.canArchive = false
        let review = AgentAction.available(for: agent.target, in: Self.state(agent))
        #expect(review.contains(.complete))
        #expect(review.contains(.cancel))
        #expect(!review.contains(.resume))
        agent.completionBlocker = "The report no longer verifies."
        let decline = AgentAction.available(for: agent.target, in: Self.state(agent))
        #expect(!decline.contains(.complete))
        #expect(decline.contains(.cancel))
    }

    @Test func projectedEligibilityIsRecheckedAndFailuresCannotBeCompleted() throws {
        var agent = Self.child("failed")
        func actions(_ agent: NativeAgent) -> [AgentAction] {
            AgentAction.available(for: agent.target, in: Self.state(agent))
        }
        #expect(actions(agent) == [.resume, .cancel])
        agent.cancellationBlocker = "Send or delete queued drafts first."
        #expect(actions(agent) == [.resume])
        var idle = Self.child("idle")
        idle.completionBlocker = nil
        #expect(actions(idle).contains(.complete))
        #expect(actions(idle).contains(.archive))
        #expect(!actions(idle).contains(.retire))
        var accepted = Self.child("completed")
        accepted.parentDelivered = true
        accepted.cancellationBlocker = "Already complete."
        accepted.retirementBlocker = nil
        #expect(actions(accepted).contains(.retire))
        accepted.retirementBlocker = "A dependent assignment needs this checkout."
        #expect(!actions(accepted).contains(.retire))
        accepted.archived = true
        #expect(actions(accepted) == [.open])
    }

    @Test @MainActor func exactTargetVisibilityUsesOnlyReversibleOperationsAndRejectsDuplicates() async throws {
        var agent = Self.child("busy")
        let peer = GraphPeer(Self.state(agent))
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let visibility = host.graphVisibility
        let native = try #require(host.snapshot)
        #expect(visibility.toggle(native.agents[0], host: host) == nil)
        #expect(visibility.toggle(Self.child("idle"), host: host) == nil)
        let task = try #require(visibility.toggle(agent, host: host))
        #expect(visibility.pending[agent.target] == true)
        #expect(visibility.toggle(agent, host: host) == nil)
        let before = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let pending = GraphModel(before, visibility: visibility.pending)
        #expect(!pending.displayedNodes.contains { $0.hostAgent?.target == agent.target })
        await task.value
        #expect(visibility.pending.isEmpty && visibility.errors.isEmpty)
        agent.graphHidden = true
        #expect(host.snapshot?.agents[2] == agent)
        let restore = try #require(visibility.toggle(agent, host: host))
        await restore.value
        #expect(host.snapshot?.agents[2].graphHidden == false)
        #expect(await peer.operations == ["hide_from_graph", "restore_to_graph"])
    }

    @Test @MainActor func individualThreadVisibilityDoesNotRequireAssignmentActions() async throws {
        var thread = IndividualThreadGraphTests.thread(1)
        #expect(!thread.hasLifecycleProjection)
        let peer = GraphPeer(Self.state(thread))
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        for hidden in [true, false] {
            let task = try #require(host.graphVisibility.toggle(thread, host: host))
            await task.value
            thread.graphHidden = hidden
            #expect(host.snapshot?.agents[2] == thread)
            #expect(host.graphVisibility.errors.isEmpty)
        }
        #expect(await peer.operations == ["hide_from_graph", "restore_to_graph"])
    }

    @Test @MainActor func matchingGraphStateAloneDoesNotConfirmAnUncertainReceipt() async throws {
        let agent = Self.child("idle")
        let peer = GraphPeer(Self.state(agent), mode: .uncertain)
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let task = try #require(host.graphVisibility.toggle(agent, host: host))
        await task.value
        #expect(host.snapshot?.agents[2].graphHidden == true)
        #expect(host.graphVisibility.pending.isEmpty)
        #expect(host.graphVisibility.errors[agent.target]?.contains("unconfirmed") == true)
    }

    @Test @MainActor func failedAndUnconfirmedVisibilityChangesRollBack() async throws {
        for mode in [GraphPeer.Mode.reject, .unconfirmed] {
            let agent = Self.child("failed")
            let peer = GraphPeer(Self.state(agent), mode: mode)
            let host = NativeHostStore(home: AgentFixture.home, transport: peer)
            await host.refresh()
            let visibility = host.graphVisibility
            let task = try #require(visibility.toggle(agent, host: host))
            await task.value
            #expect(visibility.pending.isEmpty)
            #expect(visibility.errors[agent.target]?.contains(mode == .reject ? "declined" : "unconfirmed") == true)
            #expect(host.snapshot?.agents[2] == agent)
            #expect(await peer.operations == ["hide_from_graph"])
        }
    }
}

private actor GraphPeer: NativeHostTransport {
    enum Mode { case accept, reject, unconfirmed, uncertain }
    private var snapshot: NativeHostSnapshot
    private let mode: Mode
    private(set) var operations: [String] = []

    init(_ snapshot: NativeHostSnapshot, mode: Mode = .accept) {
        self.snapshot = snapshot
        self.mode = mode
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let envelope = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        switch envelope?["op"] as? String {
        case "hello", "snapshot":
            let state = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(state)}"#.utf8)
        case let operation? where ["hide_from_graph", "restore_to_graph"].contains(operation):
            operations.append(operation)
            guard try JSONDecoder().decode(NativeTargetPayload.self, from: request).target == snapshot.agents[2].target else {
                throw NativeHostError.stale
            }
            switch mode {
            case .accept: snapshot.agents[2].graphHidden = operation == "hide_from_graph"
            case .reject:
                return Data(#"{"v":1,"type":"error","id":"\#(id)","code":"blocked","message":"Change declined."}"#.utf8)
            case .unconfirmed: break
            case .uncertain:
                snapshot.agents[2].graphHidden = true
                return Data(#"{"v":1,"type":"receipt","id":"\#(id)","cursor":1,"status":"uncertain","message":"Check delivery."}"#.utf8)
            }
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","cursor":1,"status":"saved","message":"Saved"}"#.utf8)
        default: throw NativeHostError.invalidFrame
        }
    }
}
