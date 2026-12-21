import SwiftUI
import Testing
@testable import Multplx

/// Hold the verify receipt until SwiftUI has displayed the host's connecting
/// snapshot, in which setup.rs publishes the probe ID instead of an account.
private actor DiagnosticsPeer: NativeHostTransport {
    let peer = SettingsPeer("connected")
    private let gate: AsyncStream<Void>
    private let outcome: String
    private var probe: String?
    private(set) var readsDuringVerification = 0
    private(set) var reads = 0

    init(_ outcome: String, gate: AsyncStream<Void>) {
        self.outcome = outcome
        self.gate = gate
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        func reply(_ type: String, _ fields: [String: Any]) throws -> Data {
            var frame = fields
            frame["id"] = id
            frame["v"] = 1
            frame["type"] = type
            return try JSONSerialization.data(withJSONObject: frame)
        }
        switch body["op"] as? String {
        case "verify_account":
            #expect(body["account"] as? String == "private-account")
            #expect(body["provider"] as? String == "codex")
            probe = outcome == "other-probe" ? "other" : id
            await peer.finish()
            observe(.changed(owner: "owner", cursor: 3))
            for await _ in gate {}
            probe = nil
            if outcome == "changed" { await peer.changeAccount() } else { await peer.finish() }
            if outcome == "timeout" { throw NativeHostError.timedOut }
            return try reply("receipt", ["cursor": 4, "status": "saved", "message": "Saved"])
        case "snapshot" where probe != nil:
            let data = try await peer.exchange(request, id: id, observe: observe)
            let frame = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var snapshot = try #require(frame["snapshot"] as? [String: Any])
            snapshot["providers"] = [["id": "codex", "state": "connecting", "connect_id": try #require(probe),
                                      "supports_cli_login": true, "auth_source": "cli", "version": "1.2.3"]]
            return try reply("snapshot", ["snapshot": snapshot])
        case "settings":
            let kind = (body["action"] as? [String: Any])?["kind"] as? String
            if kind == "provider_diagnostics" {
                reads += 1
                if probe != nil { readsDuringVerification += 1 }
                return try reply("settings", ["value": [
                    "provider": "codex", "checked_at_ms": 1800000000000, "custom_certificate": false,
                    "proxy": false, "recovery_ready": false, "recovery": "Not connected"
                ]])
            }
            if kind == "library_list" { return try reply("settings", ["value": ["items": [], "warnings": []]]) }
        default: break
        }
        return try await peer.exchange(request, id: id, observe: observe)
    }
}

@MainActor @Test func providerDiagnosticsPreservesOnlyTheReviewedVerification() async throws {
    for outcome in ["saved", "changed", "other-probe", "timeout"] {
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let transport = DiagnosticsPeer(outcome, gate: gate.stream)
        await transport.peer.supportsCLI(true, source: "cli")
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: transport)
        await host.refresh()
        let connections = ProviderConnections()
        connections.bind(host: host)
        let view = HostedView(ProviderDiagnosticsView(connections: connections, provider: .codex)
            .environment(\.accessibilityEnabled, true), width: 780, height: 920)
        defer { view.close() }
        func ready() -> Bool {
            view.widgetElements().contains { $0.id == "diagnostics-refresh-codex" && $0.isEnabled }
        }
        try await view.pressWidget("Provider diagnostics")
        try await view.wait(for: "initial diagnostics", until: ready)
        try await view.pressWidget("Session recovery")
        try await view.wait(for: "expanded recovery information") { view.displayedText("Not connected") != nil }
        let review = try #require(connections.reviewAccount(.codex))
        let verification = Task { await connections.verify(review) }
        try await view.wait(for: "connecting projection") {
            connections.info(.codex)?.account == nil && view.widgetElements().contains {
                $0.id == "diagnostics-readiness-codex" &&
                ($0.value == "Discovering capabilities" || $0.label == "Discovering capabilities")
            }
        }
        gate.continuation.finish()
        let accepted = await verification.value
        #expect(accepted == (outcome == "saved" || outcome == "other-probe"), "Receipt for \(outcome)")
        try await view.wait(for: "finished diagnostics for \(outcome)") {
            connections.refreshingUsage == nil && connections.status(.codex) == .connected && ready()
        }
        if outcome != "other-probe" { #expect(await transport.readsDuringVerification == 0) }
        if outcome == "saved" {
            #expect(await transport.reads == 1)
            #expect(view.displayedText("Not connected") != nil)
        } else {
            #expect(view.displayedText("Not connected") == nil, "Outcome \(outcome)")
        }
        if outcome == "changed" { #expect(connections.info(.codex)?.account == "new-account") }
        if outcome == "timeout" { #expect(connections.notice(.codex) != nil) }
    }
}
