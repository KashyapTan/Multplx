import SwiftUI
import Testing
@testable import Multplx

@MainActor private final class UpdatePeer: NativeHostTransport {
    let provider: ChatHarness
    var channel: String
    var account: String? = "original"
    var source = "cli"
    var token = String(repeating: "a", count: 64)
    var stage: String?
    var busy = false
    var paused = true
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var readOnly = false
    var hideStep = false
    var mode = "success"
    var cursor = 1
    var revision = 1
    var version = "1.0.0"
    var operations: [String] = []
    var identifiers = Set<String>()
    var stages: [String] = []
    var refreshed = false
    var pathAllowed = true
    var pathChanged: (@MainActor @Sendable (CursorArchivePath.Status) -> Void)?
    var projections = 0
    var gate: AsyncStream<Void>?

    init(_ provider: ChatHarness = .codex, stage: String? = nil) {
        self.provider = provider
        self.stage = stage
        channel = switch provider {
        case .codex: "homebrew"
        case .claude: "claude_native"
        case .cursor: "cursor_native"
        }
    }

    func start() async -> (NativeHostStore, ProviderConnections) {
        let host = NativeHostStore(home: root.appending(path: "Workspace"),
                                   transport: self)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected login"); return false })
        connections.updates.observePath = { [weak self] changed in
            self?.pathChanged = changed
            changed(self?.pathAllowed == true ? .available : .restricted)
            return NSObject()
        }
        connections.bind(host: host)
        await host.refresh()
        return (host, connections)
    }

    private func snapshot() -> [String: Any] {
        let target: [String: Any] = [
            "home_id": "home", "owner_id": "owner", "epoch": 1, "conversation_id": "main",
            "task_id": "main", "attempt_id": "first", "generation": 1, "revision": revision, "execution_id": "exec"
        ]
        let main: [String: Any] = ["name": "Main", "role": "orchestrator", "provider": provider.rawValue,
            "target": target, "state": busy ? "busy" : "idle", "paused": paused,
            "queue": paused ? [["id": "draft", "text": "Held message", "held": true]] : []]
        var info: [String: Any] = ["id": provider.rawValue, "auth_source": source, "version": version,
            "supports_cli_login": true, "roles": ["orchestrator"], "state": "connected", "requires_plan_consent": provider == .cursor,
            "plan_approved": provider == .cursor, "models": [refreshed ? "new-model" : "old-model"]]
        info["account"] = account
        if let stage {
            if !hideStep { info["automatic_update"] = stage }
            info["execution_blocked"] = true
            if stage == "adopt" { info["state"] = "changed"; info["version"] = nil }
            if stage == "recover" { info["recovery_expected"] = token }
        } else {
            info["provider_update"] = ["channel": channel, "expected": token]
        }
        return ["owner_id": "owner", "home_id": "home", "cursor": cursor, "service": "foreground",
                "read_only": readOnly, "observed_at_ms": 1, "agents": [main], "providers": [info]]
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(body["op"] as? String)
        func reply(_ type: String, _ values: [String: Any]) throws -> Data {
            var frame = values
            frame["id"] = id
            frame["v"] = 1
            frame["type"] = type
            return try JSONSerialization.data(withJSONObject: frame)
        }
        if op == "hello" || op == "snapshot" {
            projections += 1
            return try reply("snapshot", ["snapshot": snapshot()])
        }
        operations.append(op)
        #expect(identifiers.insert(id).inserted)
        if op == "send", mode == "drift" {
            stage = "adopt"
            mode = "success"
            return try reply("error", ["code": "invalid_state", "message": "CLI changed"])
        }
        #expect(body["provider"] as? String == provider.rawValue)
        let target = try #require(body["target"] as? [String: Any])
        #expect(target["revision"] as? Int == revision)
        #expect(target["task_id"] as? String == "main")
        let install = op == "update_provider_cli"
        let fields = ["v", "target", "provider", "id", "op", install ? "expected" : "account"]
        #expect(Set(body.keys) == Set(fields))
        if install {
            #expect(body["expected"] as? String == token)
        } else {
            #expect(op == "sync_provider")
            #expect(body["account"] as? String == "original")
            stages.append(try #require(stage))
        }
        if let gate { for await _ in gate {} }
        if mode == "not_sent" { throw NativeHostError.notSent }
        if mode == "overloaded" { throw NativeHostError.overloaded }
        if mode == "lost" { throw NativeHostError.unresolved }
        if ["busy", "blocked", "invalid_state", "denied", "verification_offline"].contains(mode) {
            return try reply("error", ["code": mode, "message": "Fixture detail must stay private"])
        }
        cursor += 1
        if mode == "account" { account = "replacement" }
        if mode == "revision" { revision += 1 }
        if mode == "success" {
            if install { stage = "adopt" }
            else if stage == "adopt" { version = "2.0.0"; stage = "recover" }
            else if stage == "recover" { stage = "verify" }
            else { refreshed = true; stage = nil }
        }
        return try reply("receipt", ["status": mode == "pending" ? "pending" : "saved",
                                     "cursor": cursor, "message": "Saved"])
    }
}

@MainActor struct ProviderUpdateTests {
    @Test(arguments: ChatHarness.allCases)
    func launchRepairsOnlyBoundCLI(_ provider: ChatHarness) async throws {
        let peer = UpdatePeer(provider, stage: "adopt")
        let (host, connections) = await peer.start()
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.stages == ["adopt", "recover", "verify"])
        #expect(peer.operations == Array(repeating: "sync_provider", count: 3))
        #expect(connections.models(provider) == ["new-model"])
        #expect(host.snapshot?.main?.queue.first?.held == true)
        #expect(host.snapshot?.main?.paused == true)
        #expect(connections.updates.message(provider) == nil)
    }

    @Test func activationAndRepeatedEventsWaitForIdle() async throws {
        let peer = UpdatePeer()
        let (host, connections) = await peer.start()
        peer.busy = true
        peer.stage = "verify"
        await connections.updates.becameActive()
        #expect(connections.models(.codex).isEmpty)
        #expect(peer.operations.isEmpty)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        peer.gate = gate.stream
        peer.busy = false
        peer.revision += 1
        await host.refresh()
        try await waitForSettings { peer.operations.count == 1 }
        for _ in 0..<3 { await connections.updates.becameActive() }
        #expect(peer.operations == ["sync_provider"])
        gate.continuation.finish()
        try await waitForSettings { connections.updates.working == nil }
        #expect(peer.refreshed)
        #expect(peer.operations.count == 1)
    }

    @Test func busyRefusalWaitsForANewerProjection() async throws {
        let peer = UpdatePeer(stage: "verify")
        peer.mode = "busy"
        let (host, connections) = await peer.start()
        try await waitForSettings { peer.operations.count == 1 && connections.updates.working == nil }
        await connections.updates.becameActive()
        #expect(peer.operations.count == 1)
        peer.mode = "success"
        peer.cursor += 1
        await host.refresh()
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.identifiers.count == 2)
    }

    @Test func repeatedBusyAndNewerIdleProjectionEventuallySync() async throws {
        let peer = UpdatePeer(stage: "verify")
        peer.mode = "busy"
        let (host, connections) = await peer.start()
        try await waitForSettings { peer.operations.count == 1 && connections.updates.working == nil }
        peer.cursor += 1
        await host.refresh()
        try await waitForSettings { peer.operations.count == 2 && connections.updates.working == nil }
        peer.mode = "success"
        peer.cursor += 1
        await host.refresh()
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.identifiers.count == 3)
    }

    @Test(arguments: ["not_sent", "overloaded"])
    func unsentRequestCanRetryOnActivation(_ code: String) async throws {
        let peer = UpdatePeer(stage: "verify")
        peer.mode = code
        let (host, connections) = await peer.start()
        defer { _ = host }
        try await waitForSettings { peer.operations.count == 1 && connections.updates.working == nil }
        peer.mode = "success"
        await connections.updates.becameActive()
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.identifiers.count == 2)
    }

    @Test func automaticCursorAdoptionWaitsForUnrestrictedPath() async throws {
        let peer = UpdatePeer(.cursor, stage: "adopt")
        peer.pathAllowed = false
        let (host, connections) = await peer.start()
        #expect(peer.operations.isEmpty)
        #expect(connections.updates.message(.cursor)?.contains("unrestricted") == true)
        peer.pathChanged?(.available)
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.stages == ["adopt", "recover", "verify"])
        #expect(host.snapshot?.main?.paused == true)
    }

    @Test func turnRefusalRefreshesWithoutLosingInputOrReplaying() async throws {
        let peer = UpdatePeer()
        defer { try? FileManager.default.removeItem(at: peer.root) }
        peer.paused = false
        peer.mode = "drift"
        let (host, connections) = await peer.start()
        let chat = ChatController()
        chat.bind(host: host)
        let target = try #require(chat.main?.target)
        let drafts = chat.drafts.drafts(for: target)
        drafts.draft.text = "Keep this message"
        let send = try chat.enqueue("Keep this message", attachments: [], target: target,
                                    mode: "queue", from: drafts.draft)
        drafts.draft.text = "Next draft"
        await #expect(throws: NativeHostError.self) { try await send.value }
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.operations == ["send", "sync_provider", "sync_provider", "sync_provider"])
        #expect(drafts.draft.text == "Next draft")
        #expect(drafts.deliveries.first?.state == .failed)
        #expect(drafts.deliveries.first?.text == "Keep this message")
        #expect(chat.main.map { chat.canSend($0) } == true)
    }

    @Test(arguments: ["success", "offlineAgain", "changedAccount", "lost"])
    func cursorComparisonOnlyRetriesOnceOnConfirmedOutage(_ result: String) async throws {
        let peer = UpdatePeer(.cursor, stage: "adopt")
        peer.mode = result == "lost" ? "lost" : "verification_offline"
        let (host, connections) = await peer.start()
        try await waitForSettings { peer.operations.count == 1 && connections.updates.working == nil }
        peer.pathChanged?(.restricted)
        peer.pathChanged?(.available)
        await connections.updates.becameActive()
        #expect(peer.operations.count == 1)
        peer.pathChanged?(.offline)
        if result == "changedAccount" { peer.account = "replacement"; await host.refresh() }
        if result == "success" { peer.mode = "success" }
        peer.pathChanged?(.available)
        await connections.updates.becameActive()
        if result == "success" {
            try await waitForSettings { peer.refreshed && connections.updates.working == nil }
            #expect(peer.stages == ["adopt", "adopt", "recover", "verify"])
        } else if result == "offlineAgain" {
            try await waitForSettings { peer.operations.count == 2 && connections.updates.working == nil }
            peer.pathChanged?(.offline)
            peer.pathChanged?(.available)
            await connections.updates.becameActive()
            #expect(peer.operations.count == 2)
        } else {
            #expect(peer.operations.count == 1)
            #expect(connections.updates.working == nil)
        }
    }

    @Test func manualCursorRepairSupersedesAnOfflineComparison() async throws {
        let peer = UpdatePeer(.cursor, stage: "adopt")
        peer.mode = "verification_offline"
        let (host, connections) = await peer.start()
        try await waitForSettings { peer.operations.count == 1 && connections.updates.working == nil }
        #expect(connections.updates.message(.cursor)?.contains("Updates & recovery") == true)
        // The route never changed. Manual verification produced a fresh
        // recovery step for the same provider, account and workspace.
        peer.mode = "success"
        peer.stage = "recover"
        peer.cursor += 1
        await host.refresh()
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.stages == ["adopt", "recover", "verify"])
    }

    @Test func archivePathRespectsCostAndDataLimits() {
        typealias Status = CursorArchivePath.Status
        #expect(Status(connected: true, expensive: false, constrained: false) == .available)
        #expect(Status(connected: false, expensive: false, constrained: false) == .offline)
        #expect(Status(connected: true, expensive: true, constrained: false) == .restricted)
        #expect(Status(connected: true, expensive: false, constrained: true) == .restricted)
    }

    @Test(arguments: ["pending", "lost", "denied", "blocked", "invalid_state", "unchanged", "revision", "account"])
    func noReplayOrCrossAccountCompletion(_ mode: String) async throws {
        let peer = UpdatePeer(stage: "verify")
        peer.mode = mode
        let (host, connections) = await peer.start()
        try await waitForSettings { !peer.operations.isEmpty && connections.updates.working == nil }
        peer.cursor += 1
        peer.hideStep = true
        await host.refresh()
        peer.hideStep = false
        await connections.updates.becameActive()
        #expect(peer.operations == ["sync_provider"])
        #expect(connections.updates.message(.codex)?.contains("Fixture detail") != true)
        if mode == "account" { #expect(connections.updates.message(.codex) == nil) }
    }

    @Test(arguments: ["offline", "source", "unbound", "unknown", "deferred"])
    func noAuthorityNoWrite(_ mode: String) async {
        let peer = UpdatePeer(stage: "verify")
        if mode == "offline" { peer.readOnly = true }
        if mode == "source" { peer.source = "private" }
        if mode == "unbound" { peer.account = nil }
        if mode == "unknown" { peer.stage = "replace" }
        if mode == "deferred" { peer.stage = nil }
        let (host, connections) = await peer.start()
        await connections.updates.becameActive()
        #expect(host.snapshot != nil)
        #expect(connections.updates.working == nil)
        #expect(peer.operations.isEmpty)
    }

    @Test(arguments: ChatHarness.allCases)
    func installerRequiresCurrentExplicitReview(_ provider: ChatHarness) async throws {
        let peer = UpdatePeer(provider)
        let (host, connections) = await peer.start()
        let stale = try #require(connections.updates.review(provider))
        peer.token = String(repeating: "b", count: 64)
        await host.refresh()
        connections.updates.install(stale)
        #expect(peer.operations.isEmpty)
        let view = HostedView(ProviderUpdateControls(connections: connections, provider: provider)
            .environment(\.accessibilityEnabled, true), width: 500, height: 160)
        defer { view.close() }
        let key = "provider-update-" + provider.rawValue
        try await view.wait(for: key) { view.widgetElements().contains { $0.id == key && $0.isEnabled } }
        try #require(view.widgetElements().first { $0.id == key }).press()
        try await waitForSettings { peer.refreshed && connections.updates.working == nil }
        #expect(peer.operations == ["update_provider_cli", "sync_provider", "sync_provider", "sync_provider"])
        #expect(connections.models(provider) == ["new-model"])
        #expect(connections.updates.message(provider) == "CLI update finished.")
        let original = try #require(connections.info(provider))
        let cached = try JSONDecoder().decode(NativeProviderInfo.self, from: JSONEncoder().encode(original))
        #expect(cached.providerUpdate == nil)
    }

    @Test(arguments: ["unchanged", "pending", "lost", "busy", "invalid_state"])
    func nativeInstallerNeverReplaysOrAssumesANewerVersion(_ mode: String) async throws {
        let peer = UpdatePeer()
        peer.channel = "codex_native"
        peer.mode = mode
        let (host, connections) = await peer.start()
        let review = try #require(connections.updates.review(.codex))
        #expect(review.installer == "Codex")
        connections.updates.install(review)
        connections.updates.install(review)
        try await waitForSettings { connections.updates.working == nil }
        await connections.updates.becameActive()
        #expect(peer.operations == ["update_provider_cli"])
        let status = try #require(connections.updates.message(.codex))
        #expect((status == "No newer CLI was installed.") == (mode == "unchanged"))
        #expect(status != "CLI update finished.")
        #expect(!status.contains("Fixture detail"))
        peer.version = "3.0.0"
        await host.refresh()
        #expect(connections.updates.message(.codex) == nil)
    }

    @Test func unknownInstallerAndStaleReviewCannotWrite() async throws {
        let peer = UpdatePeer()
        let (host, connections) = await peer.start()
        let old = try #require(connections.updates.review(.codex))
        peer.account = "replacement"
        await host.refresh()
        connections.updates.install(old)
        for channel in ["claude_native", "unknown"] {
            peer.channel = channel
            await host.refresh()
            #expect(connections.updates.review(.codex) == nil)
        }
        #expect(peer.operations.isEmpty)
    }
}
