import CryptoKit
import Foundation
import Testing
@testable import Multplx

private func image(_ build: UInt64, team: String = "ABCDE12345", version: String = "1.0") -> MacAppRelease {
    MacAppRelease(version: version, build: build, team: team, codeHash: "app-\(build)",
                  manifestHash: "manifest-\(build)", runtimeHash: "host-\(build)")
}

private func readImage(_ url: URL) throws -> MacAppRelease {
    try JSONDecoder().decode(MacAppRelease.self, from: Data(contentsOf: url.appending(path: "test-image")))
}

private func writeImage(_ image: MacAppRelease, at url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try JSONEncoder().encode(image).write(to: url.appending(path: "test-image"))
}

private let mainTarget = NativeTarget(homeID: "root", ownerID: "mac", epoch: 7, conversationID: "main",
    taskID: "main", attemptID: "attempt", generation: 1, revision: 1, executionID: "host", sessionID: nil, turnID: nil)

private struct Lab {
    let root, app, download, sentinel, state: URL
    var record: MacAppUpdateTransaction
    let reader: MacAppUpdateTransaction.Reader = { try readImage($0) }

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        app = root.appending(path: "My Multplx.app", directoryHint: .isDirectory)
        download = root.appending(path: "Download.app", directoryHint: .isDirectory)
        sentinel = root.appending(path: "Other.app", directoryHint: .isDirectory)
        state = root.appending(path: "Workspace")
        record = MacAppUpdateTransaction(id: UUID(), app: app, current: image(1), candidate: image(2),
                                         target: mainTarget, cursor: 19, parent: getpid())
        try writeImage(image(1), at: app)
        try writeImage(image(2), at: download)
        try writeImage(image(5), at: sentinel)
        try Data("draft, held edits and persisted messages".utf8).write(to: state)
    }

    func validate() throws {
        #expect(try readImage(sentinel) == image(5))
        #expect(try readImage(download) == image(2))
        #expect(try String(contentsOf: state, encoding: .utf8) == "draft, held edits and persisted messages")
    }
    func remove() { try? FileManager.default.removeItem(at: root) }

    mutating func prepare() throws {
        try record.stage(from: download, read: reader)
        try record.confirm(.init(id: record.id.uuidString, cursor: 20, status: "saved", message: "Stopped"))
    }
}

struct MacAppUpdateTests {
    @Test func matchingBytesAndExactProcessRequiredBeforeCommit() throws {
        var lab = try Lab()
        defer { lab.remove() }
        try lab.prepare()
        try lab.record.exchange(rollback: false, read: lab.reader)
        let recovered = try MacAppUpdateTransaction.load(lab.app)
        #expect(recovered == lab.record)
        try recovered.check(installed: true, read: lab.reader)
        #expect(throws: UpdateIssue.interrupted) { try recovered.activate(pid: 45, read: lab.reader) }
        try Data("45".utf8).write(to: recovered.ready)
        #expect(throws: UpdateIssue.interrupted) { try recovered.activate(pid: 46, read: lab.reader) }
        try recovered.activate(pid: 45, read: lab.reader)
        #expect(try MacAppUpdateTransaction.load(lab.app, archived: recovered.id) == recovered)
        #expect(!MacAppUpdateTransaction.exists(recovered.folder))
        #expect(try readImage(lab.app) == image(2))
        #expect(try readImage(recovered.archive.appending(path: "Alternate.app")) == image(1))
        #expect(throws: (any Error).self) { try recovered.exchange(rollback: true, read: lab.reader) }
        try lab.validate()
    }

    @Test func failedActivationReturnsPreviousWithoutTouchingWorkspace() throws {
        var lab = try Lab()
        defer { lab.remove() }
        try lab.prepare()
        try lab.record.exchange(rollback: false, read: lab.reader)
        try lab.record.exchange(rollback: true, read: lab.reader)
        try lab.record.check(installed: false, read: lab.reader)
        try lab.record.archiveRecord()
        #expect(try readImage(lab.app) == image(1))
        #expect(try readImage(lab.record.archive.appending(path: "Alternate.app")) == image(2))
        try lab.validate()
    }

    @Test func ambiguousReceiptAndInterruptedCopyDoNotSwitch() throws {
        var lab = try Lab()
        defer { lab.remove() }
        try lab.record.stage(from: lab.download, read: lab.reader)
        let id = lab.record.id.uuidString
        for result in [NativeReceipt(id: id, cursor: 20, status: "pending", message: ""),
                       NativeReceipt(id: "wrong", cursor: 20, status: "saved", message: ""),
                       NativeReceipt(id: id, cursor: 19, status: "saved", message: "")] {
            #expect(throws: UpdateIssue.interrupted) { try lab.record.confirm(result) }
        }
        #expect(throws: UpdateIssue.interrupted) { try lab.record.exchange(rollback: false, read: lab.reader) }
        #expect(throws: UpdateIssue.interrupted) { try lab.record.stage(from: lab.download, read: lab.reader) }
        #expect(try MacAppUpdateTransaction.load(lab.app).receipt == nil)
        try lab.validate()
    }

    @Test(arguments: [false, true]) func externalReplacementBlocksExchange(swapped: Bool) throws {
        var lab = try Lab()
        defer { lab.remove() }
        try lab.prepare()
        if swapped { try lab.record.exchange(rollback: false, read: lab.reader) }
        try writeImage(image(8), at: lab.app)
        #expect(throws: UpdateIssue.changed) { try lab.record.exchange(rollback: swapped, read: lab.reader) }
        #expect(try readImage(lab.app) == image(8))
        #expect(try readImage(lab.record.other) == image(swapped ? 1 : 2))
        try lab.validate()
    }

    @Test func rejectUnsignedOtherTeamAndDowngrade() throws {
        let lab = try Lab()
        defer { lab.remove() }
        #expect(throws: UpdateIssue.unsupported) { try MacAppRelease.installation(lab.app) }
        #expect(throws: UpdateIssue.identity) { _ = try MacAppRelease.validated(lab.app) }
        #expect(throws: UpdateIssue.identity) { try image(1).accepts(image(2, team: "ZYXWV09876")) }
        #expect(throws: UpdateIssue.order) { try image(1).accepts(image(1)) }
        #expect(throws: UpdateIssue.order) { try image(1, version: "1.11").accepts(image(2, version: "1.9")) }
        try image(1).accepts(image(3, version: "1.12"))
        try FileManager.default.createSymbolicLink(at: lab.record.folder, withDestinationURL: lab.sentinel)
        #expect(throws: UpdateIssue.interrupted) { try lab.record.stage(from: lab.download, read: lab.reader) }
        #expect(throws: UpdateIssue.interrupted) { _ = try MacAppUpdateTransaction.load(lab.app) }
        try lab.validate()
    }
}

private actor UpdatePeer: NativeHostTransport {
    var calls: [String] = []
    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(body["op"] as? String)
        calls.append(op)
        if op == "hello" {
            let agent = NativeAgent(target: mainTarget, name: "Main", role: "orchestrator", provider: "codex",
                                    state: "idle", hasPendingEffects: false)
            let snapshot = NativeHostSnapshot(ownerID: "mac", homeID: "root", cursor: 19, service: "foreground",
                                              readOnly: false, observedAtMs: 1, agents: [agent])
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
            return try JSONSerialization.data(withJSONObject: ["v":1, "id":id, "type":"snapshot", "snapshot":object])
        }
        #expect(op == "quit_for_update")
        #expect(body["cursor"] as? Int == 19)
        #expect((body["target"] as? [String: Any])?["owner_id"] as? String == "mac")
        return Data(#"{"v":1,"id":"\#(id)","type":"receipt","cursor":20,"status":"saved","message":"Stopped"}"#.utf8)
    }
}

extension MacAppUpdateTests {
    @Test @MainActor func requiresSameHostCurrentPairAndDrainedSnapshot() async throws {
        let lab = try Lab()
        defer { lab.remove() }
        let peer = UpdatePeer()
        let host = NativeHostStore(home: lab.root.appending(path: "test"), transport: peer)
        await host.refresh()
        let snapshot = try #require(host.snapshot)
        func row(_ id: String, state: String = "current") -> UpdateComponent {
            UpdateComponent(component: id, expected: String(repeating: "f", count: 64), state: state, version: image(1).label,
                            candidate: nil, reason: nil, canRecover: false, canRollback: false, canDefer: false)
        }
        let rows = [row("app"), row("runtime")]
        let reviewed = try MacAppUpdateScope(snapshot, rows: rows, current: image(1))
        #expect(throws: UpdateIssue.changed) {
            _ = try MacAppUpdateScope(snapshot, rows: [row("app"), row("runtime", state: "blocked")], current: image(1))
        }
        var pending = snapshot
        pending.agents[0].queue = [NativeQueueItem(id: "older", text: "held", held: true)]
        #expect(throws: UpdateIssue.busy) { _ = try MacAppUpdateScope(pending, rows: rows, current: image(1)) }
        pending = snapshot
        pending.agents[0].hasPendingEffects = true
        pending.agents[0].messages = [NativeMessage(id: "m", role: "user", text: "hello", status: "uncertain")]
        #expect(throws: UpdateIssue.busy) { _ = try MacAppUpdateScope(pending, rows: rows, current: image(1)) }
        pending = snapshot
        pending.questions = [NativeQuestion(id: "approval", target: mainTarget, kind: "permission", text: "?", status: "pending")]
        #expect(throws: UpdateIssue.busy) { _ = try MacAppUpdateScope(pending, rows: rows, current: image(1)) }
        await #expect(throws: NativeHostError.stale) {
            try await host.stopForQuit(target: reviewed.target, cursor: 18, forUpdate: true)
        }
        let receipt = try await host.stopForQuit(target: reviewed.target, cursor: reviewed.cursor,
                                                 id: lab.record.id.uuidString, forUpdate: true)
        #expect(host.draining && !host.isReady)
        #expect(receipt.id == lab.record.id.uuidString)
        #expect(await peer.calls == ["hello", "quit_for_update"])
    }
}

// Use copied test manifests around the actual Mach-O host. The synthetic
// generation reader does not stand in for Developer ID or notarization.
extension MacAppUpdateTests {
    @Test @MainActor func privateHostExitsBeforeExchangeAndRequiresExplicitRecovery() async throws {
        let env = ProcessInfo.processInfo.environment
        let binary = try #require(env["MX_TEST_PRIVATE_HOST"]
            ?? env["MX_MAC_TEST_BUNDLE"].map { $0 + "/Contents/MacOS/multplx-host" })
        let lab = try Lab()
        defer { lab.remove() }
        let manager = FileManager.default
        let home = lab.root.appending(path: "test-home")
        try manager.createDirectory(at: home, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        for (app, build) in [(lab.app, 1), (lab.download, 2)] {
            let contents = app.appending(path: "Contents")
            let mac = contents.appending(path: "MacOS")
            let resources = contents.appending(path: "Resources")
            try manager.createDirectory(at: mac, withIntermediateDirectories: true)
            try manager.createDirectory(at: resources, withIntermediateDirectories: true)
            try manager.copyItem(at: URL(fileURLWithPath: binary).resolvingSymlinksInPath(),
                                 to: mac.appending(path: "multplx-host"))
            for entry in ["MultplxService", "Multplx"] {
                try Data("test fixture \(build)".utf8).write(to: mac.appending(path: entry))
            }
            func digest(_ name: String) throws -> String {
                let data = try Data(contentsOf: mac.appending(path: name))
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            let manifest: [String: Any] = [
                "identifier": "com.kashyaptan.multplx.tests", "channel": "testing", "version": "1.0", "build": build,
                "protocolMin": 1, "protocolMax": 1, "schemaMin": 1, "schemaMax": 1,
                "files": ["MacOS/multplx-host": try digest("multplx-host"), "MacOS/MultplxService": try digest("MultplxService")]
            ]
            try JSONSerialization.data(withJSONObject: manifest).write(to: resources.appending(path: "RuntimeManifest.json"))
        }
        struct Status: Decodable, Sendable {
            struct Rows: Decodable, Sendable { let components: [UpdateComponent] }
            let value: Rows
        }
        let executable = lab.app.appending(path: "Contents/MacOS/multplx-host")
        func connected() async throws -> (NativeHostStore, NativeHostSnapshot, [UpdateComponent]) {
            let host = NativeHostStore(home: home, transport: NativeHostPipe(home: home, executable: executable))
            await host.refresh()
            guard host.isReady, let snapshot = host.snapshot, let main = snapshot.main else {
                throw host.problem ?? NativeHostError.disconnected
            }
            let rows: Status = try await host.request("update", UpdateRequest(target: main.target, action: .init(kind: "status")))
            return (host, snapshot, rows.value.components)
        }
        let (first, original, initial) = try await connected()
        // An unsuccessful package update may leave this exact image linked.
        // Prove the same transport can acquire a new lease and drain again.
        let previous = try MacAppUpdateScope(original, rows: initial, current: image(1))
        #expect(await !first.reconnectAfterUpdate(previous.target, through: original.cursor))
        let stopped = try await first.stopForQuit(target: previous.target, cursor: previous.cursor, forUpdate: true)
        #expect(first.draining && !first.isReady)
        try #require(await first.reconnectAfterUpdate(previous.target, through: stopped.cursor))
        let old = try #require(first.snapshot)
        let restored = try #require(old.main?.target)
        #expect(old.homeID == original.homeID && old.ownerID != original.ownerID)
        #expect(restored.conversationID == previous.target.conversationID && restored.epoch > previous.target.epoch)
        let rows = try await MacAppUpdateScope.components(first, target: restored)
        let scope = try MacAppUpdateScope(old, rows: rows, current: image(1))
        var record = MacAppUpdateTransaction(id: UUID(), app: lab.app, current: image(1), candidate: image(2),
                                              target: scope.target, cursor: scope.cursor, parent: getpid())
        try record.stage(from: lab.download, read: lab.reader)
        let receipt = try await first.stopForQuit(target: scope.target, cursor: scope.cursor,
                                                  id: record.id.uuidString, forUpdate: true)
        try record.confirm(receipt)
        #expect(!first.isReady)
        try record.exchange(rollback: false, read: lab.reader)
        try Data("45".utf8).write(to: record.ready)
        try record.activate(pid: 45, read: lab.reader)
        let (second, newer, updates) = try await connected()
        #expect(newer.ownerID != old.ownerID)
        #expect(newer.homeID == old.homeID)
        let main = try #require(newer.main)
        #expect(main.target.conversationID == scope.target.conversationID && main.messages.isEmpty)
        let app = try #require(updates.first { $0.component == "app" })
        #expect(app.canRecover && app.candidate == "1.0 (2)")
        let recovery: NativeReceipt = try await second.request("update", UpdateRequest(target: main.target,
            action: .init(kind: "recover", component: "app", expected: app.expected)))
        #expect(recovery.status == "saved")
        let final = try #require(second.snapshot)
        #expect(final.main?.messages.isEmpty == true && final.main?.target.turnID == nil)
        try await second.stopForQuit(target: main.target, cursor: final.cursor, forUpdate: true)
        try lab.validate()
    }
}

struct IdleTransitionTests {
    private func workspace(owner: String = "owner") -> NativeHostSnapshot {
        let main = NativeAgent(target: AgentFixture.target("main", owner: owner), name: "Main",
                               role: "orchestrator", provider: "codex", state: "idle", hasPendingEffects: false)
        return NativeHostSnapshot(ownerID: owner, homeID: main.target.homeID, cursor: 7, service: "foreground",
                                  readOnly: false, observedAtMs: 1, agents: [main])
    }

    private func verify(_ snapshot: NativeHostSnapshot, allowed: Bool) throws {
        // The mode switch applies this test before requesting any shutdown.
        #expect(snapshot.permitsIdleTransition == allowed)
        let current = image(1)
        let rows = ["app", "runtime"].map { id in
            UpdateComponent(component: id, expected: String(repeating: "f", count: 64), state: "current",
                            version: current.label, candidate: nil, reason: nil,
                            canRecover: false, canRollback: false, canDefer: false)
        }
        if allowed {
            let scope = try MacAppUpdateScope(snapshot, rows: rows, current: current)
            #expect(scope.target == snapshot.main?.target)
            #expect(scope.cursor == snapshot.cursor)
        } else {
            #expect(throws: UpdateIssue.busy) { _ = try MacAppUpdateScope(snapshot, rows: rows, current: current) }
        }
    }

    @Test func acknowledgmentReleasesBothGatesOnlyOnTheExactRestartedTarget() throws {
        var snapshot = workspace()
        let original = snapshot.agents[0].target
        func decision(_ status: String, _ target: NativeTarget) -> NativeQuestion {
            NativeQuestion(id: "Q", target: target, kind: "question", text: "Use Monday?", status: status)
        }
        for status in ["pending", "saved", "sent", "uncertain", "unknown", "superseded"] {
            snapshot.questions = [decision(status, original)]
            try verify(snapshot, allowed: false)
        }
        snapshot.questions = [decision("answered", original)]
        try verify(snapshot, allowed: true)
        var restarted = workspace(owner: "next")
        restarted.questions = snapshot.questions
        try verify(restarted, allowed: false)
        let current = restarted.agents[0].target
        restarted.questions = [decision("answered", current)]
        try verify(restarted, allowed: true)
        restarted.questions.append(decision("answered", AgentFixture.target("other", owner: "next")))
        try verify(restarted, allowed: false)
        for status in ["pending", "saved", "uncertain", "answered"] {
            restarted.questions = [NativeQuestion(id: "P", target: current, kind: "permission",
                                                   text: "Edit notes?", status: status)]
            try verify(restarted, allowed: false)
        }
    }

    @Test func retiredAndPriorRevisionsRemainVisibleWithoutHidingNewActivity() throws {
        var snapshot = workspace()
        let target = AgentFixture.target("leaf")
        snapshot.agents.append(NativeAgent(target: target, name: "Reviewed", role: "reviewer", provider: "codex",
                                            state: "retired", parentID: "main", archived: true, hasPendingEffects: false))
        snapshot.questions = [NativeQuestion(id: "old", target: AgentFixture.target("leaf", revision: 1),
                                              kind: "question", text: "Original?", status: "superseded")]
        try verify(snapshot, allowed: true)
        snapshot.questions.append(NativeQuestion(id: "later", target: target, kind: "question",
                                                 text: "Later?", status: "pending"))
        try verify(snapshot, allowed: false)
    }

    @Test func isolationProofDistinguishesQuarantinedHistoryFromLiveEffectsBeforeTruncation() throws {
        var snapshot = workspace()
        snapshot.agents[0].messages = [NativeMessage(id: "m", role: "user", text: "Prior", status: "uncertain")]
        try verify(snapshot, allowed: true)
        snapshot.agents[0].hasPendingEffects = true
        try verify(snapshot, allowed: false)
        snapshot.agents[0].messages = []
        snapshot.agents[0].historyTruncated = true
        try verify(snapshot, allowed: false)
        snapshot.agents[0].hasPendingEffects = nil
        let legacy = try JSONDecoder().decode(NativeHostSnapshot.self, from: JSONEncoder().encode(snapshot))
        try verify(legacy, allowed: false)
        snapshot.agents[0].hasPendingEffects = false
        snapshot.agents[0].queue = [NativeQueueItem(id: "held", text: "Unsent", held: true)]
        try verify(snapshot, allowed: false)
    }
}
