import Combine
import Foundation
import Testing
@testable import Multplx

private actor InstallationPeer: NativeHostTransport {
    enum Outcome { case saved, held, denied, pending }
    let outcome: Outcome
    let gate: AsyncStream<Void>
    private(set) var changes: [String] = []
    private var cursor = 5
    private var token = "first-binding"
    private var blocked = true

    init(_ outcome: Outcome, gate: AsyncStream<Void>) {
        self.outcome = outcome
        self.gate = gate
    }

    func changeCandidate() { token = "second-binding"; cursor += 1 }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let input = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(input["op"] as? String)
        func reply(_ type: String, _ values: [String: Any]) throws -> Data {
            var frame = values
            frame["type"] = type
            frame["id"] = id
            frame["v"] = 1
            return try JSONSerialization.data(withJSONObject: frame)
        }
        if op == "hello" || op == "snapshot" {
            let target: [String: Any] = [
                "home_id": "home", "owner_id": "owner", "epoch": 1, "conversation_id": "main",
                "task_id": "main", "attempt_id": "first", "generation": 1, "revision": 1, "execution_id": "exec"
            ]
            let agent: [String: Any] = ["name": "Main", "role": "orchestrator", "provider": "codex",
                "target": target, "state": "idle", "paused": true,
                "queue": [["id": "draft", "text": "Held message", "held": true]]]
            var provider: [String: Any] = ["id": "codex", "state": "connected", "auth_source": "cli",
                "supports_cli_login": true, "models": ["base"], "version": "1", "account": "binding",
                "execution_blocked": blocked]
            if blocked {
                provider["reason"] = "Installation review required."
                provider["execution_block_reason"] = "installation_changed"
                provider["recovery_expected"] = token
            }
            let snapshot: [String: Any] = ["home_id": "home", "owner_id": "owner", "service": "foreground",
                "observed_at_ms": 1, "cursor": cursor, "read_only": false, "agents": [agent], "providers": [provider]]
            return try reply("snapshot", ["snapshot": snapshot])
        }
        changes.append(op)
        #expect(op == "update")
        let action = try #require(input["action"] as? [String: Any])
        #expect(action["kind"] as? String == "recover")
        #expect(action["component"] as? String == "codex")
        #expect(action["expected"] as? String == token)
        #expect(action["approve_codex_hooks"] as? Bool == true)
        #expect(action["approve_codex_workspace"] == nil)
        for await _ in gate {}
        if outcome == .denied {
            return try reply("error", ["code": "invalid_state", "message": "Resolve the outstanding approval first."])
        }
        cursor += 1
        blocked = outcome != .saved
        return try reply("receipt", ["cursor": cursor, "status": outcome == .pending ? "pending" : "saved",
                                      "message": "Request accepted"])
    }
}

@MainActor
struct ProviderRecoveryTests {
    @Test func advancingUnrelatedCursorDoesNotInvalidateConnectionControls() async {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        var updates = 0
        let subscription = connections.objectWillChange.sink { updates += 1 }
        defer { subscription.cancel() }
        await peer.finish()
        await host.refresh()
        #expect(updates == 0)
        await peer.changeAccount()
        await host.refresh()
        #expect(updates == 1)
        await peer.revise()
        await host.refresh()
        #expect(updates == 2)
    }

    @Test func installationReviewIsBoundAndNeverResumesOrSignsIn() async throws {
        for outcome in [InstallationPeer.Outcome.saved, .held, .denied, .pending] {
            let gate = AsyncStream<Void>.makeStream()
            defer { gate.continuation.finish() }
            let peer = InstallationPeer(outcome, gate: gate.stream)
            let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let host = NativeHostStore(home: home, transport: peer)
            await host.refresh()
            let connections = ProviderConnections()
            connections.bind(host: host)
            let stale = connections.setup
            #expect(stale.primary?.action == .recoverInstallation)
            #expect(!stale.offers(.verifyAccount))
            #expect(stale.recovery?.action.approveCodexHooks == nil)
            #expect(!connections.canRefreshUsage(.codex))
            let cached = String(decoding: try JSONEncoder().encode(host.snapshot), as: UTF8.self)
            #expect(!cached.contains("first-binding"))
            connections.select(.recoverInstallation, from: stale)
            await connections.updateInstallation(stale, confirmed: false)
            await peer.changeCandidate()
            await host.refresh()
            await connections.updateInstallation(stale, confirmed: true)
            #expect(await peer.changes.isEmpty)
            let review = connections.setup
            let recovery = Task { await connections.updateInstallation(review, confirmed: true) }
            try await waitForSettings { connections.setup.working }
            #expect(connections.models(.codex).isEmpty)
            await connections.updateInstallation(review, confirmed: true)
            gate.continuation.finish()
            await recovery.value
            #expect(await peer.changes == ["update"])
            #expect(host.snapshot?.main?.paused == true)
            #expect(host.snapshot?.main?.queue.first?.text == "Held message")
            #expect(!connections.setup.working)
            let notice = try #require(connections.notice(.codex))
            switch outcome {
            case .saved:
                #expect(connections.setup.phase == .ready)
                #expect(connections.models(.codex) == ["base"])
                #expect(notice.contains("Installation verified"))
            case .held: #expect(notice.contains("Further review"))
            case .denied: #expect(notice.contains("outstanding approval"))
            case .pending: #expect(notice.contains("pending"))
            }
            if outcome != .saved { #expect(connections.models(.codex).isEmpty) }
        }
    }

    @Test func providerActionFollowsTheTypedHoldWithoutParsingText() {
        let target = NativeTarget(homeID: "home", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                                  attemptID: "first", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
        var info = NativeProviderInfo(id: "codex", state: "connected", models: ["base"], reason: "Verify account",
                                      account: "binding", version: "1", authSource: "cli", supportsCLILogin: true,
                                      executionBlocked: true, recoveryExpected: "fresh")
        func setup(_ hold: String) -> ProviderSetup {
            info.executionBlockReason = hold
            return ProviderSetup(target: target, provider: info, discovery: .failed, browser: nil, active: false,
                                 cancelling: false, notice: nil, hostError: nil)
        }
        #expect(setup("workspace_changed").recovery?.action.component == "app")
        #expect(setup("workspace_changed").recovery?.action.confirmed().approveCodexHooks == nil)
        #expect(setup("usage_limit").primary?.action == .refreshUsage)
        #expect(setup("installation_unverified").primary?.action == .recheckInstallation)
        #expect(setup("workspace_unverified").primary?.action == .recheckInstallation)
        #expect(setup("recovery_running").working)
        #expect(!setup("unknown").offers(.verifyAccount))
        info = NativeProviderInfo(id: "codex", state: "verification_required", account: "binding", version: "1",
                                  authSource: "cli", supportsCLILogin: true, executionBlocked: true, recoveryExpected: "fresh")
        #expect(setup("installation_changed").primary?.action == .recoverInstallation)
        info.recoveryExpected = nil
        #expect(setup("installation_changed").primary?.action == .recheckInstallation)
        #expect(setup("account_changed").primary?.title == "Verify original account")
        #expect(setup("authentication_expired").primary?.title == "Verify renewed login")
        #expect(setup("provider_policy").title == "Review provider policy")
        info = NativeProviderInfo(id: "codex", state: "changed", reason: "Restore the original login or choose New session.",
                                  account: "binding", authSource: "cli", supportsCLILogin: true, executionBlocked: true)
        let joint = setup("restore_session")
        #expect(!info.needsPackage && !info.canChoosePackage)
        #expect(joint.primary?.action == .recheckInstallation)
        #expect(joint.detail.contains("New session"))
        #expect(!joint.offers(.verifyAccount))
        #expect(!joint.offers(.connect))
    }

    @Test func copiedDiagnosticsIncludeMeasuredDeadlinesAndExcludeEveryFreeformField() throws {
        for stage in ["discovery", "secret-stage"] {
            let wire = Data("""
            {"provider":"cursor","checked_at_ms":10,"custom_certificate":false,"proxy":false,
             "recovery_ready":false,"recovery":"secret-chat","executable":"/secret/path",
             "last_failure":{"operation":"discovery","category":"timeout","stage":"\(stage)","capability":"secret-command",
             "recommendation":"secret-token","retryable":true,"at_ms":1,"timeout_ms":90000,"elapsed_ms":90012,"correlation_id":42}}
            """.utf8)
            let diag = try JSONDecoder().decode(ProviderDiagnostics.self, from: wire)
            let info = NativeProviderInfo(id: "cursor", state: "verification_required", reason: "secret-query",
                                          executionBlocked: true, executionBlockReason: "installation_changed",
                                          recoveryExpected: "secret-hash")
            let report = ProviderHealth(provider: .cursor, info: info, diagnostics: diag, inventory: nil, now: .now).sanitizedReport
            #expect(!report.contains("secret"))
            #expect(report.contains("discovery / timeout"))
            #expect(report.contains("Stage: " + (stage == "discovery" ? stage : "unknown")))
            #expect(report.contains("Timeout: 90000 ms"))
            #expect(report.contains("Elapsed: 90012 ms"))
            #expect(report.contains("Host reference: 42"))
            #expect(report.contains("Execution hold: installation_changed"))
        }
    }
}
