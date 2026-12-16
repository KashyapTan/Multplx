import Foundation
import Testing
@testable import Multplx

private actor ProjectReviewPeer: NativeHostTransport {
    enum Mode { case normal, wrongArtifact, invalidPath, retired }
    private var mode: Mode = .normal
    private var turn: String?
    private var change: (@Sendable () async -> Void)?
    private(set) var actions: [String] = []

    func respond(_ mode: Mode) { self.mode = mode }
    func replaceTurn(atRead change: @escaping @Sendable () async -> Void) { self.change = change }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(body["op"] as? String)
        var target: [String: Any] = [
            "home_id": "worker", "owner_id": "owner", "epoch": 2, "conversation_id": "c", "task_id": "worker",
            "attempt_id": "a", "generation": 1, "revision": 2, "execution_id": "e", "session_id": "s"
        ]
        target["turn_id"] = turn
        func frame(_ type: String, _ fields: [String: Any]) throws -> Data {
            var response = fields
            response["v"] = 1
            response["id"] = id
            response["type"] = type
            return try JSONSerialization.data(withJSONObject: response)
        }
        if ["hello", "snapshot"].contains(op) {
            let root: [String: Any] = [
                "home_id": "workspace", "owner_id": "owner", "epoch": 2, "conversation_id": "main",
                "task_id": "main", "attempt_id": "main-a", "generation": 1, "revision": 1, "execution_id": "main-e"
            ]
            let snapshot: [String: Any] = [
                "home_id": "workspace", "owner_id": "owner", "cursor": 1, "observed_at_ms": 1,
                "service": "foreground", "read_only": false, "agents": [
                    ["target": target, "name": "Worker", "role": "implementer", "project_id": "p",
                     "state": mode == .retired ? "retired" : "idle", "archived": mode == .retired, "provider": "codex"] as [String: Any],
                    ["target": root, "name": "Root", "role": "orchestrator", "state": "idle", "provider": "codex"]
                ]
            ]
            return try frame("snapshot", ["snapshot": snapshot])
        }
        guard (body["target"] as? NSDictionary)?.isEqual(to: target) == true, body["path"] == nil else {
            throw NativeHostError.stale
        }
        actions.append(op)
        switch op {
        case "read_work":
            if let change {
                self.change = nil
                turn = "second"
                await change()
            }
            let path = mode == .invalidPath ? "../unverified" : "/fixture/work tree"
            return try frame("artifact", [
                "evidence_id": mode == .wrongArtifact ? "other" : "work",
                "text": "\(path)\nBranch local\nBase abc\nHEAD def\n\nWorking tree\n\nTracked changes from base\n+Hello",
                "truncated": true
            ])
        case "cleanup":
            return try frame("receipt", ["cursor": 1, "status": "saved", "message": "Retained for review."])
        default: throw NativeHostError.invalidFrame
        }
    }
}

@MainActor struct ProjectWorkReviewTests {
    @Test func exposesOnlyVerifiedWorkAndReviewsWithoutDeleting() async throws {
        let peer = ProjectReviewPeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.agents.first?.target)
        let work = try await ProjectWorkSnapshot.read(target, host: host)
        #expect(work.directory.path == "/fixture/work tree")
        #expect(work.summary.hasPrefix("Branch local"))
        #expect(work.summary.hasSuffix("+Hello"))
        #expect(work.truncated)
        #expect(try await ProjectWorkSnapshot.reviewCleanup(target, host: host) == "Retained for review.")
        #expect(await peer.actions == ["read_work", "cleanup"])
        for mode in [ProjectReviewPeer.Mode.wrongArtifact, .invalidPath] {
            await peer.respond(mode)
            await #expect(throws: NativeHostError.invalidFrame) {
                try await ProjectWorkSnapshot.read(target, host: host)
            }
        }
    }

    @Test func retiredRecoveryIsReadOnly() async throws {
        let peer = ProjectReviewPeer()
        await peer.respond(.retired)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.agents.first?.target)
        let work = try await ProjectWorkSnapshot.read(target, host: host)
        #expect(work.directory.path == "/fixture/work tree")
        #expect(!ProjectWorkSnapshot.canReviewCleanup(target, host: host))
        #expect(await peer.actions == ["read_work"])
    }

    @Test func changingTurnFencesReadResultAndCleanupRequest() async throws {
        let peer = ProjectReviewPeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.agents.first?.target)
        await peer.replaceTurn { await host.refresh() }
        await #expect(throws: NativeHostError.stale) { try await ProjectWorkSnapshot.read(target, host: host) }
        await #expect(throws: NativeHostError.stale) { try await ProjectWorkSnapshot.reviewCleanup(target, host: host) }
        let replacement = try #require(host.snapshot?.agents.first?.target)
        #expect(!ProjectWorkSnapshot.canReviewCleanup(replacement, host: host))
        #expect(await peer.actions == ["read_work"])
    }
}
