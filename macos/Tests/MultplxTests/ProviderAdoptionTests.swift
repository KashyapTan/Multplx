import Foundation
import Observation
import Testing
@testable import Multplx

/// Claude's account check finishes after Cursor adoption commits but before
/// the client receives that adoption snapshot. No provider executable runs.
@MainActor private final class AdoptionPeer: NativeHostTransport {
    weak var host: NativeHostStore?
    let change: String
    private let versions = ["codex": "0.174.0", "claude": "2.1.332", "cursor": "2026.12.01-abc"]
    private var cursor: UInt64 = 1
    private var advanced = false
    private(set) var detections = [String]()
    private(set) var adoptions = [String]()
    private(set) var previews = [String]()

    init(_ change: String) { self.change = change }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(body["op"] as? String)
        func reply(_ type: String, _ content: [String: Any]) throws -> Data {
            var frame = content
            frame["v"] = 1
            frame["type"] = type
            frame["id"] = id
            return try JSONSerialization.data(withJSONObject: frame)
        }
        if op == "hello" || op == "snapshot" {
            let data = try reply("snapshot", ["snapshot": snapshot()])
            if adoptions.contains("cursor") && !advanced {
                // Observe the newer event reaching the store before returning
                // this older read. The event will schedule its own catch-up.
                let store = try #require(host)
                withObservationTracking { _ = store.isReady } onChange: {
                    Task { @MainActor in self.advanced = true }
                }
                cursor += 1
                observe(.changed(owner: "owner", cursor: cursor))
                try await waitForSettings { self.advanced }
            }
            return data
        }
        if op == "settings" {
            let action = try #require(body["action"] as? [String: String])
            #expect(action["kind"] == "detect_provider")
            let provider = try #require(action["provider"])
            let version = try #require(versions[provider])
            detections.append(provider)
            let candidate: [String: Any] = ["origin": "path", "path": "/fixture/" + provider, "version": version,
                                            "requires_download": provider == "cursor" && change == "cancel"]
            return try reply("settings", ["value": ["candidate": candidate]])
        }
        let provider = try #require(body["provider"] as? String)
        if op == "adopt_provider" {
            #expect(body["expected_version"] as? String == versions[provider])
            adoptions.append(provider)
        } else {
            #expect(op == "connect" && body["preview"] as? Bool == true)
            #expect(body["auth_source"] as? String == "cli")
            #expect(body["approve_codex_hooks"] == nil && body["approve_codex_workspace"] == nil)
            #expect(body["inherit_personal_instructions"] == nil && body["expected_account"] == nil)
            previews.append(provider)
        }
        cursor += 1
        return try reply("receipt", ["status": "saved", "cursor": cursor, "message": "Saved"])
    }

    private func snapshot() -> [String: Any] {
        var target: [String: Any] = ["home_id": "home", "owner_id": "owner", "epoch": 1, "conversation_id": "main",
                                      "task_id": "main", "attempt_id": "a", "generation": 1, "revision": 1, "execution_id": "e"]
        if advanced && change == "target" { target["revision"] = 2 }
        if advanced && change == "session" { target["conversation_id"] = "other" }
        let main: [String: Any] = ["name": "Main", "target": target, "state": "idle", "role": "orchestrator", "provider": "codex"]
        let providers = versions.map { provider, version -> [String: Any] in
            var row: [String: Any] = ["id": provider, "supports_cli_login": true, "state": "missing", "execution_blocked": true]
            guard adoptions.contains(provider) else { return row }
            row["state"] = "installed"
            row["version"] = version
            if previews.contains(provider) {
                if provider == "claude" && !advanced {
                    row["state"] = "connecting"
                } else {
                    row["preview"] = ["account": "fixture-" + provider, "verified_at_ms": 1]
                }
            }
            if advanced && provider == "cursor" {
                switch change {
                case "version": row["version"] = "2026.12.02-def"
                case "account": row["account"] = "other"
                case "identity": row["verified_from"] = "new-installation"
                case "provider": row["supports_cli_login"] = false
                default: break
                }
            }
            return row
        }
        return ["owner_id": "owner", "home_id": "home", "cursor": cursor, "service": "foreground",
                "read_only": false, "observed_at_ms": 1, "agents": [main], "providers": providers]
    }
}

@MainActor @Test(arguments: ["unrelated", "target", "session", "version", "account", "identity", "provider", "cancel"])
func providerAdoptionWaitsForOverlappingPreviewWithoutReplaying(change: String) async throws {
    let peer = AdoptionPeer(change)
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let host = NativeHostStore(home: home, transport: peer)
    peer.host = host
    await host.refresh()
    let connections = ProviderConnections(open: { _ in Issue.record("Unexpected login"); return false })
    connections.bind(host: host)
    await connections.previewFinished(.cursor)
    if change == "cancel" {
        let setup = connections.setup(for: .cursor)
        let candidate = try #require(setup.detectedPackage)
        host.addObserver { [weak host] snapshot in
            if snapshot.providers.contains(where: { $0.id == "cursor" && $0.state == "installed" }),
               host?.isReady == false { connections.cancel() }
        }
        connections.select(.review(candidate), from: setup)
        try await waitForSettings { connections.active == nil }
        #expect(connections.notice(.cursor) == "Connection cancelled.")
    }
    try await waitForSettings { host.isReady }
    let providers = ["codex", "claude", "cursor"]
    let expected = change == "unrelated" ? providers : ["codex", "claude"]
    #expect(peer.detections == providers)
    #expect(peer.adoptions == providers)
    #expect(peer.previews == expected)
    #expect(connections.availableProviders.filter { connections.setup(for: $0).canConnectTogether }.map(\.rawValue) == expected)
    #expect(connections.reviewedProviders.isEmpty)
    #expect(ChatHarness.allCases.allSatisfy { connections.models($0).isEmpty })
}
