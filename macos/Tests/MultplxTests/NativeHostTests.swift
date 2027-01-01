import Foundation
import Testing
@testable import Multplx

private actor NativePeer: NativeHostTransport {
    private var calls: [String] = []
    private var cursor: UInt64 = 1
    private var callback: (@Sendable (NativeHostChange) -> Void)?
    private var mode = "ready"

    func set(_ value: String) { mode = value }
    func changeWhileQuitting(_ value: String) {
        mode = value
        cursor += 1
    }
    func requests() -> [String] { calls }
    func advance(to next: UInt64, owner: String = "new") {
        cursor = next
        callback?(.changed(owner: owner, cursor: next))
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        callback = observe
        let object = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["v"] as? Int == 1)
        #expect(object["id"] as? String == id)
        let op = try #require(object["op"] as? String)
        calls.append(op)
        if mode == "disconnect" { throw NativeHostError.disconnected }
        if mode == "wrongID" { return Data(#"{"v":1,"id":"someone-else","type":"receipt"}"#.utf8) }
        if mode == "rejected" {
            return Data(#"{"v":1,"id":"\#(id)","type":"error","code":"blocked","message":"Pending","retryable":false}"#.utf8)
        }
        if op == "hello" || op == "snapshot" {
            if ["idle", "pending", "replacement", "working"].contains(mode) {
                let target = AgentFixture.target("main", generation: mode == "replacement" ? 2 : 1, owner: "new")
                let main = NativeAgent(target: target, name: "Main", role: "orchestrator", provider: "codex",
                                       state: mode == "working" ? "working" : "idle", hasPendingEffects: false)
                var value = NativeHostSnapshot(ownerID: target.ownerID, homeID: target.homeID, cursor: cursor,
                                               service: "foreground", readOnly: false, observedAtMs: 5, agents: [main])
                value.workspaceSessionID = main.id
                value.workspaceSessions = [.init(id: main.id, title: "Home", updatedAtMs: 1,
                                                 activeCount: mode == "working" ? 1 : 0, pendingCount: 0)]
                value.workspaceBackgroundActiveCount = 0
                value.workspaceBackgroundPendingCount = mode == "pending" ? 1 : 0
                let snapshot = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
                return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "snapshot", "snapshot": snapshot])
            }
            let frame = #"""
            {"v":1,"id":"\#(id)","type":"snapshot","snapshot":{"owner_id":"new","home_id":"root","cursor":\#(cursor),
            "service":"foreground","read_only":\#(mode == "readonly"),"observed_at_ms":5,
            "agents":[{"target":{"home_id":"root","owner_id":"new","epoch":2,"conversation_id":"main","task_id":"main",
              "attempt_id":"a","generation":1,"revision":1,"execution_id":"exec"},"name":"Main","role":"orchestrator","provider":"codex","state":"idle"},
              {"target":{"home_id":"alice","owner_id":"old","epoch":1,"conversation_id":"A","task_id":"writer",
              "attempt_id":"a","generation":1,"revision":1,"execution_id":"x"},"name":"Writer","role":"worker","provider":"codex","state":"failed"},
              {"target":{"home_id":"bob","owner_id":"new","epoch":2,"conversation_id":"B","task_id":"writer",
              "attempt_id":"b","generation":1,"revision":1,"execution_id":"y","turn_id":"active"},"name":"Writer","role":"worker","provider":"codex","state":"busy"}],
            "providers":[{"id":"codex","state":"connecting","login_url":"https://example.invalid/ephemeral",
              "connect_id":"live-connection-marker"}]}}
            """#
            return Data(frame.utf8)
        }
        let target = try #require(object["target"] as? [String: Any])
        if op == "quit_confirmed" || op == "quit_for_update" {
            #expect(target["conversation_id"] as? String == "main")
            if ["idle", "pending", "replacement", "working"].contains(mode), object["cursor"] as? UInt64 != cursor {
                return Data(#"{"v":1,"id":"\#(id)","type":"error","code":"stale_target","message":"Changed"}"#.utf8)
            }
            #expect(object["cursor"] as? UInt64 == cursor)
            if mode == "stale_target" || mode == "invalid_state" {
                cursor += 1
                return Data(#"{"v":1,"id":"\#(id)","type":"error","code":"\#(mode)","message":"Changed","retryable":true}"#.utf8)
            }
        } else {
            #expect(target["conversation_id"] as? String == "B")
            #expect(target["turn_id"] as? String == "active")
        }
        cursor += 1
        return Data(#"{"v":1,"id":"\#(id)","type":"receipt","cursor":\#(cursor),"status":"saved","message":"Recorded"}"#.utf8)
    }
}

@MainActor
struct NativeHostTests {
    @Test func exactTargetAcrossHomesAndMalformedIdentity() async throws {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let snapshot = try #require(host.snapshot)
        #expect(host.isReady)
        #expect(snapshot.agents.count == 3)
        #expect(snapshot.projects.isEmpty)
        #expect(snapshot.agents[2].messages.isEmpty)
        let provider = try #require(snapshot.providers.first)
        #expect(provider.loginURL == "https://example.invalid/ephemeral")
        #expect(provider.connectID == "live-connection-marker")
        // Match the live values independently of schema keys such as secret_requests.
        let retained = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!retained.contains("ephemeral"))
        #expect(!retained.contains("live-connection-marker"))
        #expect(!retained.contains(#""login_url""#))
        #expect(!retained.contains(#""connect_id""#))
        var ambiguous = snapshot
        ambiguous.agents.append(snapshot.agents[1])
        #expect(throws: NativeHostError.invalidFrame) { try ambiguous.validate() }
        let old = NativeTargetPayload(target: snapshot.agents[1].target)
        await #expect(throws: NativeHostError.stale) { let _: NativeReceipt = try await host.request("stop", old) }
        let live = NativeTargetPayload(target: snapshot.agents[2].target)
        let receipt: NativeReceipt = try await host.request("stop", live, id: "stop-once")
        #expect(receipt.id == "stop-once")
        #expect(host.snapshot?.cursor == receipt.cursor)
        #expect(await peer.requests() == ["hello", "stop", "snapshot"])
    }

    @Test func failedSendRequiresReconciliationAndNeverReplays() async throws {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let before = try #require(host.snapshot)
        let live = NativeTargetPayload(target: before.agents[2].target)
        await peer.set("disconnect")
        await #expect(throws: NativeHostError.disconnected) { let _: NativeReceipt = try await host.request("stop", live) }
        #expect(!host.isReady)
        #expect(host.snapshot == before)
        await peer.set("readonly")
        await host.refresh()
        #expect(!host.isReady)
        await #expect(throws: NativeHostError.stale) { let _: NativeReceipt = try await host.request("stop", live) }
        #expect(await peer.requests() == ["hello", "stop", "hello"])
    }

    @Test func invalidReplyAndStartupErrorStayVisible() async throws {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await peer.set("wrongID")
        await host.refresh()
        #expect(host.problem == .invalidFrame)
        await peer.set("rejected")
        await host.refresh()
        #expect(host.problem?.code == "blocked")
        #expect(host.snapshot == nil)
        #expect(throws: NativeHostError.invalidFrame) { try NativeFrame.decode(Data(#"{"v":0,"type":"snapshot"}"#.utf8)) }
        struct Huge: Encodable { let text: String }
        let request = NativeRequest(id: "big", operation: "send", payload: Huge(text: String(repeating: "a", count: NativeFrame.byteLimit)))
        #expect(throws: NativeHostError.tooLarge) { try request.bytes() }
    }

    @Test func eventGapRecoversFromOneSnapshot() async throws {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        await peer.advance(to: 10, owner: "old")
        await peer.advance(to: 20)
        for _ in 0..<100 where host.snapshot?.cursor != 20 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(host.snapshot?.cursor == 20)
        #expect(await peer.requests() == ["hello", "snapshot"])
    }

    @Test func wakeDoesNotLaunchOrReplayAfterDisconnect() async {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await host.revalidateAfterWake()
        #expect(await peer.requests().isEmpty)
        await host.refresh()
        await peer.set("disconnect")
        await host.revalidateAfterWake()
        #expect(host.problem == .disconnected)
        await host.revalidateAfterWake()
        #expect(await peer.requests() == ["hello", "snapshot"])
    }

    @Test func offlineCacheIsPrivateReadOnlyAndHomeBound() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let home = folder.appending(path: "Workspace")
        let cache = NativeHostCache(home: home)
        let peer = NativePeer()
        let online = NativeHostStore(home: home, transport: peer)
        await online.refresh()
        let snapshot = try #require(online.snapshot)
        await cache.save(snapshot)
        let other = NativeHostCache(home: folder.appending(path: "Other"))
        #expect(await other.load() == nil)
        await peer.set("disconnect")
        let offline = NativeHostStore(home: home, transport: peer, cache: cache)
        await offline.refresh()
        let saved = try #require(offline.snapshot)
        #expect(saved.readOnly && !offline.isReady)
        #expect(saved.service == "recovery")
        #expect(saved.agents == snapshot.agents)
        #expect(saved.providers.isEmpty)
        let file = folder.appending(path: "History/last-workspace.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(await cache.load() == nil)
        await peer.set("ready")
        await offline.refresh()
        #expect(offline.isReady)
    }

    @Test func refusesToStopAllWorkFromAWorkerTarget() async throws {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let snapshot = try #require(host.snapshot)
        #expect(snapshot.affectedAttempts.map(\.id) == ["B"])
        await #expect(throws: NativeHostError.stale) {
            try await host.stopForQuit(target: snapshot.agents[2].target, cursor: snapshot.cursor)
        }
        #expect(await peer.requests() == ["hello"])
    }

    @Test(arguments: ["idle", "pending", "replacement", "working"])
    func idleQuitChecksTheLatestWorkBeforeItsOnlyStop(_ change: String) async throws {
        let peer = NativePeer()
        await peer.set("idle")
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let reviewed = try #require(host.snapshot)
        #expect(reviewed.permitsIdleTransition)
        await peer.changeWhileQuitting(change)
        if change == "idle" {
            try await host.stopForUserQuit(reviewed)
            #expect(await peer.requests() == ["hello", "snapshot", "quit_confirmed"])
            #expect(!host.isReady)
        } else {
            await #expect(throws: NativeHostError.stale) {
                try await host.stopForUserQuit(reviewed)
            }
            #expect(await peer.requests() == ["hello", "snapshot"])
            #expect(host.isReady)
        }
    }

    @Test func quitIsBoundToTheReviewedCursor() async throws {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let snapshot = try #require(host.snapshot)
        let main = try #require(snapshot.main)
        await #expect(throws: NativeHostError.stale) {
            try await host.stopForQuit(target: main.target, cursor: snapshot.cursor - 1)
        }
        #expect(await peer.requests() == ["hello"])
        let result = try await host.stopForQuit(target: main.target, cursor: snapshot.cursor, id: "one-quit")
        #expect(result.id == "one-quit")
        #expect(await peer.requests() == ["hello", "quit_confirmed"])
        #expect(!host.isReady)
    }

    @Test(arguments: ["stale_target", "invalid_state", "disconnect"])
    func quitNeverReplaysWhenTheHostChangedOrTheReceiptWasLost(_ reason: String) async throws {
        let peer = NativePeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let snapshot = try #require(host.snapshot)
        #expect(!snapshot.permitsIdleTransition)
        await peer.set(reason)
        await #expect(throws: NativeHostError.self) {
            try await host.stopForUserQuit(snapshot)
        }
        let calls = await peer.requests()
        #expect(calls == (reason == "disconnect" ? ["hello", "quit_confirmed"] : ["hello", "quit_confirmed", "snapshot"]))
        #expect(!host.draining)
        #expect(host.isReady == (reason != "disconnect"))
    }

    @Test
    func realPipeHandshake() async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["MX_TEST_PRIVATE_HOST"]
            ?? environment["MX_MAC_TEST_BUNDLE"].map { $0 + "/Contents/MacOS/multplx-host" })
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = NativeHostPipe(home: home, executable: URL(filePath: path).resolvingSymlinksInPath())
        let host = NativeHostStore(home: home, transport: transport)
        await host.refresh()
        let main = try #require(host.snapshot?.main)
        #expect(main.messages.isEmpty)
        #expect(main.target.turnID == nil)
        await host.checkHealth()
        #expect(host.isReady && host.diagnostics.isEmpty)
        await host.refresh()
        #expect(host.isReady)
        let reviewed = try #require(host.snapshot)
        try await host.stopForQuit(target: main.target, cursor: reviewed.cursor)
        #expect(!host.isReady)
    }
}
