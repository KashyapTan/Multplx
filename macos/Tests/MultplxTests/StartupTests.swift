import Foundation
import Testing
@testable import Multplx

actor NativePortfolioPeer: NativeHostTransport {
    let source: String
    let path: String?
    let summary: String
    let count: Int
    private(set) var calls: [String] = []
    private var error: NativeHostError?

    init(count: Int = 1, source: String = "Example", path: String? = "reader.html", summary: String = "Document") {
        self.count = count
        self.source = source
        self.path = path
        self.summary = summary
    }

    func fail(_ error: NativeHostError?) { self.error = error }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        if let error { throw error }
        let payload = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(payload["op"] as? String)
        calls.append(op)
        if op == "read_evidence" {
            #expect(payload["evidence_id"] as? String == "artifact")
            return try JSONSerialization.data(withJSONObject: [
                "id": id, "v": 1, "type": "artifact", "text": source, "evidence_id": "artifact", "truncated": false
            ])
        }
        #expect(op == "hello" || op == "snapshot")
        let agents = (0...count).map { index in
            let identifier = index == 0 ? "main" : "worker-\(index)"
            let target = NativeTarget(homeID: identifier, ownerID: "live", epoch: 2, conversationID: identifier,
                                      taskID: identifier, attemptID: "current", generation: 1, revision: 2,
                                      executionID: "execution-\(index)", sessionID: nil, turnID: nil)
            return NativeAgent(target: target, name: identifier, role: index == 0 ? "orchestrator" : "worker",
                               provider: "codex", state: index > 1 ? "completed" : "idle",
                               parentID: index == 0 ? nil : "main")
        }
        struct Reply: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        let evidence = NativeEvidence(id: "artifact", summary: summary, path: path,
                                      verified: true, target: agents.last?.target)
        let snapshot = NativeHostSnapshot(ownerID: "live", homeID: "main", cursor: 2, service: "foreground",
                                          readOnly: false, observedAtMs: 1000, agents: agents, evidence: [evidence])
        return try JSONEncoder().encode(Reply(id: id, snapshot: snapshot))
    }
}

@Test @MainActor func startupUsesOnlyAnOwnedHandshakeAndKeepsTheLastView() async throws {
    let peer = NativePortfolioPeer()
    let host = NativeHostStore(transport: peer)
    let portfolio = PortfolioStore(host: host)
    await host.refresh()
    let revision = try #require(portfolio.snapshot?.revision)
    #expect(portfolio.snapshot?.home == host.home.path)
    #expect(await peer.calls == ["hello"])
    await peer.fail(.disconnected)
    await portfolio.refresh()
    #expect(!host.isReady)
    #expect(portfolio.isStale)
    #expect(portfolio.showsStaleWarning)
    #expect(portfolio.snapshot?.revision == revision)
    await peer.fail(nil)
    await portfolio.refresh()
    #expect(!portfolio.isStale)
    #expect(await peer.calls == ["hello", "hello"])
}

@Test @MainActor func startupDoesNotOpenSettingsOrLaunchProviderOnFailure() async {
    let peer = NativePortfolioPeer()
    await peer.fail(.invalidFrame)
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/Workspace")
    let host = NativeHostStore(home: home, transport: peer)
    let workspace = Workspace(demo: false, host: host)
    await workspace.reconcile()
    #expect(workspace.startupError != nil)
    #expect(workspace.sheet == nil)
    #expect(workspace.home == nil)
    #expect(!workspace.opening)
    #expect(await peer.calls.isEmpty)
}
