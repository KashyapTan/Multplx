import Foundation
import Testing
@testable import Multplx

private actor ParentArchivePeer: NativeHostTransport {
    private var state: NativeHostSnapshot
    private(set) var writes: [String] = []
    init(_ state: NativeHostSnapshot) { self.state = state }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(frame["op"] as? String)
        if op == "hello" || op == "snapshot" {
            let data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "snapshot", "snapshot": data])
        }
        writes.append(op)
        try #require(op == "open")
        let payload = try JSONDecoder().decode(NativeTargetPayload.self, from: request)
        try #require(payload.target == state.agents[1].target)
        state.agents[1].archived = false
        return try JSONSerialization.data(withJSONObject: [
            "v": 1, "id": id, "type": "receipt", "cursor": 1, "status": "saved", "message": "Restored"
        ])
    }
}

struct ParentArchiveTests {
    private func state(child: String, delivered: Bool = false, legacy: Bool = false) -> NativeHostSnapshot {
        var snapshot = AgentFixture.snapshot()
        snapshot.questions = []
        var parent = NativeAgent(target: AgentFixture.target("scope"), name: "Lead", role: "coordinator",
                                 provider: "codex", state: legacy ? "completed" : "idle", parentID: "main")
        if !legacy {
            parent.hasPendingEffects = false
            parent.retirementBlocker = "Complete the assignment first."
            parent.completionBlocker = "Review pending reports."
        }
        snapshot.agents[1] = parent
        snapshot.agents[2] = NativeAgent(target: AgentFixture.target("leaf"), name: "Review", role: "reviewer",
                                        provider: child == "blocked" ? "pending" : "codex", state: child, parentID: parent.id,
                                        parentDelivered: delivered, hasPendingEffects: false)
        return snapshot
    }

    private func request(_ parent: NativeTarget) -> NativeModelRequest {
        .init(id: "batch", revision: "current", target: parent, items: [
            .init(id: "review", name: "Review", role: "reviewer", reason: "Choose a model")
        ], options: [.init(id: "one", provider: "codex", model: "base", efforts: [])])
    }

    private func available(_ state: NativeHostSnapshot) -> Bool {
        AgentAction.available(for: state.agents[1].target, in: state).contains(.archive)
    }

    @Test(arguments: [false, true])
    func parentStaysReachableUntilAllReportsAndDecisionsSettle(legacy: Bool) {
        for child in ["busy", "failed", "idle", "blocked", "completed"] {
            #expect(!available(state(child: child, legacy: legacy)))
        }
        var snapshot = state(child: "completed", delivered: true, legacy: legacy)
        #expect(available(snapshot))
        snapshot.modelRequests = [request(snapshot.agents[1].target)]
        #expect(!available(snapshot))
        snapshot.modelRequests = []
        snapshot.agents[2].hasPendingEffects = true
        #expect(!available(snapshot))
        snapshot.agents[2].hasPendingEffects = false
        snapshot.agents[2].queue = [.init(id: "followup", text: "More work", held: false)]
        #expect(!available(snapshot))
        #expect(available(state(child: "cancelled", legacy: legacy)))
        #expect(available(state(child: "retired", legacy: legacy)))
    }

    @Test func graphAttributesDirectAcceptanceOnlyToTheVerifiedUserDisposition() throws {
        var snapshot = state(child: "completed", delivered: true)
        let child = snapshot.agents[2]
        let key = PortfolioTask.key(for: child.target)
        snapshot.agents[2].acceptedByUser = true
        let encoded = try JSONEncoder().encode(snapshot.agents[2])
        let frame = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(frame["accepted_by_user"] as? Bool == true)
        let graph = try GraphModel(PortfolioSnapshot(native: snapshot, home: AgentFixture.home))
        #expect(graph.byID[key]?.statusLabel == "Accepted by you")
        snapshot.agents[2].parentDelivered = false
        let pending = try GraphModel(PortfolioSnapshot(native: snapshot, home: AgentFixture.home))
        #expect(pending.byID[key]?.statusLabel == "Awaiting parent acceptance")
    }

    @Test func projectedRestrictionOverridesOtherwiseIdlePresentation() throws {
        var snapshot = state(child: "completed", delivered: true)
        snapshot.agents[1].canArchive = false
        #expect(!available(snapshot))
        let reason = "A child still needs a model."
        snapshot.agents[1].archiveBlocker = reason
        let encoded = try JSONEncoder().encode(snapshot.agents[1])
        let frame = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(frame["archive_blocker"] as? String == reason)
        #expect(frame["can_archive"] as? Bool == false)
        #expect(AgentAction.archiveRestriction(snapshot.agents[1], in: snapshot) == reason)
        snapshot.agents[1].canArchive = true
        snapshot.agents[1].archiveBlocker = nil
        #expect(available(snapshot))
    }

    @Test @MainActor func restoreArchivedParentLeavesTheExactModelRequestForExplicitReview() async throws {
        var snapshot = state(child: "blocked")
        let parent = snapshot.agents[1].target
        let batch = request(parent)
        snapshot.modelRequests = [batch]
        snapshot.agents[1].archived = true
        let peer = ParentArchivePeer(snapshot)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let decisions = ModelDecisionState()
        decisions.bind(host)
        #expect(ModelReview(batch, in: host.snapshot) == nil)
        #expect(decisions.archivedParent(for: batch)?.target == parent)
        let stale = request(AgentFixture.target("scope", generation: 3))
        #expect(await decisions.restoreParent(for: stale) != nil)
        #expect(await peer.writes.isEmpty)
        #expect(await decisions.restoreParent(for: batch) == nil)
        #expect(decisions.archivedParent(for: batch) == nil)
        #expect(ModelReview(batch, in: host.snapshot)?.request == batch)
        #expect(await decisions.restoreParent(for: batch) != nil)
        #expect(await peer.writes == ["open"])
    }
}
