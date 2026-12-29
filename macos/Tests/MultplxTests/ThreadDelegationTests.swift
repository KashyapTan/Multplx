import Foundation
import Testing
@testable import Multplx

struct ThreadDelegationTests {
    private let thread = AgentFixture.sidebarThread(1)
    private let sibling = AgentFixture.sidebarThread(2)

    private func child(_ name: String, of parent: String, role: String = "researcher",
                       state: String = "idle") -> NativeAgent {
        let target = AgentFixture.target(name, turn: state == "busy" ? "turn-" + name : nil)
        return NativeAgent(target: target, name: name, role: role, provider: "claude", state: state,
                           parentID: parent, projectID: "shop")
    }

    @Test func sidebarAndQuestionsFollowTheThreadEvenWhenItsGraphNodeIsHidden() throws {
        var state = AgentFixture.snapshot()
        var direct = thread
        direct.graphHidden = true
        let worker = child("worker", of: direct.id, state: "blocked")
        state.agents += [worker, sibling, direct]
        state.questions.append(NativeQuestion(id: "decision", target: worker.target, kind: "question",
                                              text: "Which date?", status: "pending"))
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let model = GraphModel(snapshot)
        let rows = AgentThreads(model: model, state: state).rows
        let root = try #require(rows.first { $0.agent.id == direct.id })
        let report = try #require(rows.first { $0.agent.id == worker.id })
        #expect(root.node.graphHidden && root.depth == 0 && root.parent == nil)
        #expect(root.role == "Individual thread" && root.node.task?.ownerHome == direct.id)
        #expect(report.parent == root.id && report.depth == 1 && report.status == .needsMe)
        #expect(report.node.task?.parentHome == direct.id && report.node.task?.parentKey == root.id)
        #expect(report.node.task?.project.id == "shop")
        #expect(report.node.task?.decisions.first?.parentRoute == root.id)
        #expect(snapshot.attention.contains { $0.taskKey == report.id && $0.nativeQuestion?.target == worker.target })
        let scope = AgentWorkspaceScope(agent: direct, node: root.node, model: model, snapshot: snapshot,
                                        changed: false, readOnly: false)
        #expect(scope.parent == nil && scope.children.map(\.id) == [report.id])
    }

    @Test func transfersStayInsideTheOwningThreadAndCanReturnToIt() throws {
        var state = AgentFixture.snapshot()
        let local = child("local", of: thread.id, role: "coordinator")
        let other = child("remote", of: sibling.id, role: "coordinator")
        let worker = child("worker", of: thread.id)
        let nested = child("nested", of: local.id)
        state.agents += [thread, sibling, local, other, worker, nested]
        func choices(_ target: NativeTarget) -> [NativeTarget] {
            AgentTransfer.choices(for: target, in: state).map(\.parent)
        }
        #expect(choices(thread.target).isEmpty && choices(sibling.target).isEmpty)
        #expect(choices(worker.target) == [local.target])
        #expect(choices(nested.target) == [thread.target])
        #expect(choices(AgentFixture.target("other")) == [AgentFixture.target("scope")])
        let intent = try #require(AgentTransfer.choices(for: worker.target, in: state).first)
        let index = try #require(state.agents.firstIndex(where: { $0.id == local.id }))
        state.agents[index].parentID = sibling.id
        #expect(!intent.isCurrent(in: state) && choices(worker.target).isEmpty)
        state.agents[index].parentID = nested.id
        #expect(choices(nested.target).isEmpty)
    }

    @Test func teamStopCoversOnlyReviewedDescendantsOfOneRoot() throws {
        var state = AgentFixture.snapshot()
        let local = child("local", of: thread.id, role: "coordinator", state: "busy")
        let nested = child("nested", of: local.id, state: "busy")
        let other = child("other-worker", of: sibling.id, state: "busy")
        let mainWorker = child("main-worker", of: "main", state: "busy")
        state.agents += [thread, sibling, local, nested, other, mainWorker]
        let team = try #require(AgentTeamStop(root: thread.target, in: state))
        #expect(team.members.map(\.target) == [local.target, nested.target])
        #expect(AgentTeamStop(root: sibling.target, in: state)?.members.map(\.target) == [other.target])
        #expect(AgentTeamStop(root: AgentFixture.target("main"), in: state)?.members.map(\.target) == [mainWorker.target])
    }

    @Test func endingAThreadWaitsForItsOwnChildResult() {
        var state = AgentFixture.snapshot()
        let target = NativeTarget(homeID: thread.target.homeID, ownerID: thread.target.ownerID, epoch: 1,
                                  conversationID: thread.id, taskID: thread.id, attemptID: "attempt", generation: 1,
                                  revision: 1, executionID: "run", sessionID: "session", turnID: nil)
        var direct = NativeAgent(target: target, name: thread.name, role: "worker", provider: "claude", state: "idle")
        var result = child("result", of: direct.id, state: "completed")
        state.agents += [sibling, child("other-worker", of: sibling.id, state: "busy")]
        func actions() -> [AgentAction] {
            var current = state
            current.agents += [direct, result]
            return AgentAction.available(for: direct.target, in: current)
        }
        result.parentDelivered = false
        direct.archiveBlocker = "Deliver the child result first."
        #expect(actions().isEmpty)
        result.parentDelivered = true
        direct.canArchive = true
        direct.archiveBlocker = nil
        #expect(actions() == [.endSession, .archive])
    }

    @Test @MainActor func limitAppliesToWorkersOfTheReviewedThreadOnly() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func state(pinned: Bool) -> NativeHostSnapshot {
            let version: UInt64 = pinned ? 2 : 1
            let preferences = NativePreferences(model: "test-model", permission: "read_only",
                                                permissions: ["read_only"], editable: true, revision: version,
                                                providers: ["codex"], workerPermission: pinned ? "read_only" : "workspace_edit",
                                                workerPermissionLimit: pinned ? "read_only" : "full_access")
            let direct = NativeAgent(target: thread.target, name: thread.name, role: "worker", provider: "codex",
                                     state: "idle", preferences: preferences)
            return NativeHostSnapshot(ownerID: "owner", homeID: "home-main", cursor: version, service: "foreground",
                                      readOnly: false, observedAtMs: 123,
                                      agents: [AgentFixture.snapshot().agents[0], direct, sibling],
                                      providers: ChatFixture.projection([]).providers)
        }
        let peer = ChatPeer(state(pinned: false))
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let before = try #require(host.snapshot)
        let review = AgentSettings(agent: try #require(before.settingsAgent(thread.target)), snapshot: before)
        var draft = ChatPermissionDraft(review)
        #expect(draft.workerSummary == "New workers · Workspace edit (workspace default)")
        #expect(draft.canLimitWorkers && !draft.pinReadOnly)
        draft.select(.readOnly)
        #expect(draft.pinReadOnly && !draft.canLimitWorkers)
        await peer.afterWrite(state(pinned: true))
        let choice = try #require(review.choice)
        try await review.save(choice, permission: .readOnly, allowEditing: false,
                              pinReadOnly: draft.pinReadOnly, permissionOnly: true, host: host)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["set_preferences"] && writes.map(\.target) == [thread.target])
        let after = try #require(host.snapshot)
        #expect(after.settingsAgent(thread.target)?.preferences?.workerPermissionLimit == "read_only")
        #expect(after.main == before.main && after.settingsAgent(sibling.target) == sibling)
    }
}
