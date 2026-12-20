import Foundation
import Testing
@testable import Multplx

private actor ProjectReviewPeer: NativeHostTransport {
    enum Mode { case normal, wrongArtifact, invalidPath, retired }
    private var mode: Mode = .normal
    private var directory: String
    init(directory: String) { self.directory = directory }
    func setDirectory(_ path: String) { directory = path }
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
            let path = mode == .invalidPath ? "../unverified" : directory
            let summary = mode == .retired ? "Retired worktree kept on disk.\n\(path)" :
                "HEAD def\n\nWorking tree\n\nTracked changes from base\n+Hello"
            return try frame("artifact", [
                "evidence_id": mode == .wrongArtifact ? "other" : "work",
                "text": "\(path)\nBranch local\nBase abc\n\(summary)",
                "truncated": true
            ])
        case "cleanup":
            return try frame("receipt", ["cursor": 1, "status": "saved", "message": "Retained for review."])
        default: throw NativeHostError.invalidFrame
        }
    }
}

@MainActor struct ProjectWorkReviewTests {
    // A real, existing checkout exercises macOS's /private/tmp presentation alias.
    private let folder = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
        .appending(path: "multplx-review-" + UUID().uuidString + " work tree", directoryHint: .isDirectory)

    private func fixture() throws -> ProjectReviewPeer {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return ProjectReviewPeer(directory: folder.path)
    }

    @Test func exposesOnlyVerifiedWorkAndReviewsWithoutDeleting() async throws {
        let peer = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.agents.first?.target)
        let work = try await ProjectWorkSnapshot.read(target, host: host)
        #expect(work.directory.path == folder.path)
        #expect(work.summary.hasPrefix("Branch local"))
        #expect(work.summary.hasSuffix("+Hello"))
        #expect(work.cleanupLabel("Worktree retained at \(work.path). Modified.") == "Worktree retained. Modified.")
        #expect(work.cleanupLabel("Other") == "Other")
        let path = "/folder/name. with spaces."
        #expect(ProjectWorkSnapshot.recoveryPath("Agent retired. Branch and files kept on disk at \(path).") == path)
        #expect(ProjectWorkSnapshot.recoveryPath("Agent retired. No worktree was created.") == nil)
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

    @Test func onlyCanonicalExistingWorkDirectoriesAreAccepted() async throws {
        let peer = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let host = NativeHostStore(home: folder.appending(path: "Workspace"), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.agents.first?.target)
        let checkout = folder.appending(path: ".multplx-worktrees-abc/" + String(repeating: "1", count: 64))
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let link = folder.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: checkout)
        let file = checkout.appending(path: "tracked")
        try Data("work".utf8).write(to: file)
        for path in [checkout.path + "/.", checkout.path + "/..", link.path, file.path,
                     checkout.path + "/missing", checkout.path + "\0suffix"] {
            await peer.setDirectory(path)
            await #expect(throws: NativeHostError.invalidFrame) {
                try await ProjectWorkSnapshot.read(target, host: host)
            }
        }
        await peer.setDirectory(checkout.path)
        let read = try await ProjectWorkSnapshot.read(target, host: host)
        #expect(read.directory.path == checkout.path)
        #expect(read.summary.hasSuffix("+Hello"))
    }

    @Test func retiredRecoveryIsReadOnly() async throws {
        let peer = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        await peer.respond(.retired)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.agents.first?.target)
        let work = try await ProjectWorkSnapshot.read(target, host: host)
        #expect(work.directory.path == folder.path)
        #expect(work.path.utf8.elementsEqual(folder.path.utf8))
        #expect(work.summary.hasSuffix("Retired worktree kept on disk."))
        #expect(!work.summary.contains(folder.path))
        #expect(!ProjectWorkSnapshot.canReviewCleanup(target, host: host))
        #expect(await peer.actions == ["read_work"])
    }

    @Test func changingTurnFencesReadResultAndCleanupRequest() async throws {
        let peer = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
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
