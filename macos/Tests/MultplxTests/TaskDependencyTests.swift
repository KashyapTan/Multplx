import Foundation
import Testing
@testable import Multplx

// The host returns the complete assignment (including pins) alongside each
// page of scoped events. Only the visible task should request that history.
private actor DependencyPeer: NativeHostTransport {
    let state: NativeHostSnapshot
    let task: NativeEventTask
    private(set) var reads = [String?]()
    private(set) var unexpected = [String]()

    init(_ state: NativeHostSnapshot, task: NativeEventTask) {
        self.state = state
        self.task = task
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Request: Decodable {
            let op: String
            var target: NativeTarget?
            var scoped: Bool?
            var before: String?
            var limit: Int?
        }
        let op = try JSONDecoder().decode(Request.self, from: request)
        if op.op == "hello" || op.op == "snapshot" {
            let snapshot = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(snapshot)}"#.utf8)
        }
        guard op.op == "read_events", op.scoped == true, op.target == task.target,
              let limit = op.limit, op.before == nil || op.before == "earlier" else {
            unexpected.append(op.op)
            throw NativeHostError.invalidFrame
        }
        reads.append(op.before)
        let rows = (0..<(op.before == nil ? limit : 1)).map { index in
            NativeEvent(id: "\(op.before ?? "first")-\(index)", origin: task.target, category: "activity",
                        kind: "note", status: "recorded", text: "Scoped event", actor: "host")
        }
        let page = NativeEventPage(ownerID: state.ownerID, homeID: state.homeID, cursor: state.cursor,
                                   counts: NativeEventCounts(), events: rows,
                                   nextBefore: op.before == nil ? "earlier" : nil, task: task)
        let json = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        return Data(#"{"v":1,"type":"events","id":"\#(id)","page":\#(json)}"#.utf8)
    }
}

@MainActor struct TaskDependencyTests {
    private func record(_ pins: [NativeTarget]) -> NativeEventTask {
        NativeEventTask(target: AgentFixture.target("leaf"), parentID: "scope", role: "reviewer",
                        name: "Reviewer", projectID: "shop", state: "blocked", verified: false,
                        delivered: false, dependencies: pins)
    }

    private func worker(_ target: NativeTarget, state: String = "busy") -> NativeAgent {
        NativeAgent(target: target, name: "Same title", role: "implementer", provider: "codex",
                    state: state, parentID: "main", projectID: "shop")
    }

    private func scope(_ snapshot: PortfolioSnapshot) throws -> AgentWorkspaceScope {
        let graph = GraphModel(snapshot)
        let node = try #require(graph.byID[PortfolioTask.key(for: AgentFixture.target("leaf"))])
        return AgentWorkspaceScope(agent: try #require(node.hostAgent), node: node, model: graph,
                                   snapshot: snapshot, changed: false, readOnly: false)
    }

    @Test func linksSurviveExecutionChangesAndEventPagination() async throws {
        var state = AgentFixture.snapshot()
        let live = AgentFixture.target("other", execution: "running", turn: "turn")
        state.agents[3] = worker(live)
        for index in 0..<100 {
            state.agents.append(worker(AgentFixture.target("sibling-\(index)")))
        }
        let pin = NativeTarget(homeID: live.homeID, ownerID: live.ownerID, epoch: live.epoch,
                               conversationID: live.conversationID, taskID: live.taskID, attemptID: live.attemptID,
                               generation: live.generation, revision: live.revision,
                               executionID: "scheduled", sessionID: nil, turnID: nil)
        let subject = record([pin])
        let peer = DependencyPeer(state, task: subject)
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let feed = NativeEventFeed(host: host, target: subject.target)
        await feed.refresh()
        let snapshot = try PortfolioSnapshot(native: state, home: home)
        let selected = try scope(snapshot)
        for page in 1...2 {
            if page == 2 { await feed.loadMore() }
            #expect(feed.isCurrent)
            let task = try #require(feed.task)
            #expect(selected.dependency(pin)?.hostAgent?.target == live)
            let links = task.prerequisites(in: snapshot)
            #expect(links.map(\.nativeTarget) == [live])
            let link = try #require(links.first)
            #expect(link.statusLabel == "Working")
            #expect(task.canOpenPrerequisite(link, in: state))
            #expect(!record([]).canOpenPrerequisite(link, in: state))
        }
        #expect(await peer.reads == [nil, "earlier"])
        #expect(await peer.unexpected.isEmpty)
        #expect(!feed.hasMore)
    }

    @Test func completedTasksRemainVisibleButClicksRequireBothCurrentTargets() throws {
        var state = AgentFixture.snapshot()
        let pin = AgentFixture.target("other")
        let finished = AgentFixture.target("other", execution: "finished")
        state.agents[3] = worker(finished, state: "completed")
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let selected = try scope(snapshot)
        let task = record([pin])
        let link = try #require(task.prerequisites(in: snapshot).first)
        #expect(selected.dependency(pin)?.hostAgent?.target == finished)
        #expect(link.isHistory && link.statusLabel == "Task complete")
        #expect(task.canOpenPrerequisite(link, in: state))
        state.agents[3] = worker(AgentFixture.target("other", execution: "started-again"))
        #expect(!task.canOpenPrerequisite(link, in: state))
        state.agents[3] = worker(finished, state: "completed")
        state.agents[2] = worker(AgentFixture.target("leaf", revision: 3))
        #expect(!task.canOpenPrerequisite(link, in: state))
    }

    @Test func changedAssignmentsNeverInheritLinksDecisionsOrProof() throws {
        var state = AgentFixture.snapshot()
        let prior = AgentFixture.target("other", revision: 1)
        state.evidence.append(NativeEvidence(id: "prior", summary: "Previous report", path: nil,
                                             verified: true, target: prior))
        state.questions.append(NativeQuestion(id: "old", target: prior, kind: "question",
                                              text: "Previous question", status: "pending"))
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let selected = try scope(snapshot)
        let invalid = [prior, AgentFixture.target("other", generation: 2), AgentFixture.target("missing"),
                       AgentFixture.target("leaf"), AgentFixture.target("main")]
        #expect(record(invalid).prerequisites(in: snapshot).isEmpty)
        for pin in invalid { #expect(selected.dependency(pin) == nil) }
        let current = try #require(record([AgentFixture.target("other")]).prerequisites(in: snapshot).first)
        #expect(!current.isHistory)
        #expect(current.decisions.isEmpty)
        #expect(current.artifacts.count == 1 && current.artifacts.allSatisfy(\.isHistorical))
        #expect(!snapshot.attention.contains { $0.nativeQuestion?.id == "old" })
        state.agents[3] = worker(AgentFixture.target("other", owner: "historical"))
        let replaced = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        #expect(record([AgentFixture.target("other")]).prerequisites(in: replaced).isEmpty)
        #expect(try scope(replaced).dependency(AgentFixture.target("other")) == nil)
    }
}
