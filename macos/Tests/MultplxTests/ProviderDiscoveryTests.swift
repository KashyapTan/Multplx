import AppKit
import Testing
@testable import Multplx

private func candidate(_ version: String = "0.174.0", prefix: String = "/opt/homebrew") -> [String: String] {
    ["origin": "homebrew", "path": "\(prefix)/Caskroom/codex/\(version)/bin/codex", "version": version]
}

@MainActor @Test func providerDiscoveryUsesNativeCLIAndChecksAccountOnlyOnce() async throws {
    for mode in ["saved", "changed", "wrong", "busy", "revoked"] {
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true, mode: mode)
        await peer.setCandidate(candidate("0.190.0"), adoption: mode)
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        try await waitForSettings { connections.setup.phase != .checking }
        await host.refresh()
        #expect(await peer.detections == (mode == "busy" ? 2 : 1))
        #expect(await peer.adoptions.count == 1)
        #expect(await peer.adoptions.first?.expected == "0.190.0")
        #expect(await peer.connectSources.isEmpty)
        let success = ["saved", "busy"].contains(mode)
        #expect(await peer.previews == (success ? 1 : 0))
        #expect(connections.setup.offers(.connect) == success)
        #expect(connections.models(.codex).isEmpty)
    }
}

@MainActor @Test func providerDiscoveryRescansExplicitlyAndRejectsStalePreviews() async throws {
    let peer = SettingsPeer("missing")
    await peer.supportsCLI(true)
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    let missing = connections.setup
    #expect(missing.offers(.guide) && missing.offers(.choose) && !missing.offers(.install))
    await peer.setCandidate(candidate())
    connections.select(.check, from: missing)
    try await waitForSettings { connections.setup.offers(.connect) }
    let first = connections.setup
    await peer.changeAccount()
    connections.preview(.codex)
    try await waitForSettings { connections.setup.offers(.connect) && connections.setup != first }
    connections.select(.connect, from: first)
    #expect(connections.active == nil)
    #expect(await peer.connectSources.isEmpty)
    #expect(await peer.detections == 2)
    #expect(await peer.previews == 2)
}

@MainActor @Test func providerDiscoveryInstallOnlyWithConsentAndRequiresSeparateAccountApproval() async throws {
    let peer = SettingsPeer("missing")
    await peer.enableInstallation()
    await peer.supportsCLI(true)
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    let review = connections.setup
    #expect(review.offers(.install))
    #expect(review.detail.contains("brew install --cask codex"))
    #expect(await peer.changes.isEmpty)
    connections.select(.install, from: review)
    connections.select(.install, from: review)
    try await waitForSettings { connections.setup.offers(.connect) }
    #expect(await peer.adoptions.count == 1)
    #expect(await peer.adoptions.first?.path == "")
    #expect(await peer.adoptions.first?.expected == nil)
    #expect(await peer.connectSources.isEmpty)
    #expect(await peer.previews == 1)
}

@MainActor @Test func providerDiscoveryRejectsUntrustedHintsAndNeverLaunchesAProvider() async throws {
    for path in ["relative", "/tmp/../cli", "/tmp/\ncli", "/tmp//cli"] {
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true)
        await peer.setCandidate(["path": path, "origin": "path", "version": "0.179.0"])
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        try await waitForSettings { connections.setup.phase == .package }
        #expect(connections.setup.offers(.choose))
        #expect(await peer.adoptions.isEmpty)
        #expect(await peer.previews == 0)
    }
}

/// Simulate the cursor advance of an overlapping settings write while
/// detection returns. Hold the snapshot so the intermediate state is visible.
private actor DiscoveryProjection: NativeHostTransport {
    let peer = SettingsPeer("missing")
    let gate: AsyncStream<Void>
    let change: String
    private var nextCursor: UInt64 = 0
    private var scanned = false
    private var updating = false
    private let requested = AsyncStream<Void>.makeStream()

    init(_ change: String, gate: AsyncStream<Void>) {
        self.change = change
        self.gate = gate
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        if body["op"] as? String == "snapshot", updating {
            updating = false
            requested.continuation.finish()
            for await _ in gate {}
            if change == "timeout" { throw NativeHostError.timedOut }
        }
        let reply = try await peer.exchange(request, id: id, observe: observe)
        if body["op"] as? String == "hello" {
            let frame = try NativeFrame.decode(reply)
            nextCursor = try #require(frame.snapshot?.cursor) + 1
        }
        if !scanned, (body["action"] as? [String: Any])?["kind"] as? String == "detect_provider" {
            scanned = true
            updating = true
            switch change {
            case "target": await peer.revise()
            case "provider": await peer.supportsCLI(false)
            case "account": await peer.finish()
            default: await peer.setInstructions(.init(text: "updated"))
            }
            observe(.changed(owner: "owner", cursor: nextCursor))
            for await _ in requested.stream {}
        }
        return reply
    }
}

@MainActor @Test func providerDiscoveryWaitsForLiveCursorAndRejectsChangedInputs() async throws {
    for change in ["cursor", "target", "provider", "account", "timeout"] {
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let transport = DiscoveryProjection(change, gate: gate.stream)
        let peer = transport.peer
        await peer.supportsCLI(true, source: "cli")
        await peer.setCandidate(candidate())
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                   transport: transport)
        await host.refresh()
        let connections = ProviderConnections()
        connections.bind(host: host)
        try await waitForSettings { host.hasLiveSnapshot && !host.isReady }
        #expect(connections.setup.phase == .checking)
        #expect(await peer.adoptions.isEmpty)
        gate.continuation.finish()
        await connections.previewFinished(.codex)
        try await waitForSettings { host.isReady || host.problem != nil }
        if change == "timeout" {
            #expect(host.problem == .timedOut)
            #expect(connections.setup.phase == .unavailable)
        } else if change == "account" {
            #expect(connections.info(.codex)?.account == "private-account")
        }
        #expect(await peer.detections == 1)
        #expect(await peer.adoptions.count == (change == "cursor" ? 1 : 0))
        #expect(await peer.previews == (change == "cursor" ? 1 : 0))
        #expect(await peer.connectSources.isEmpty)
        #expect(connections.setup.offers(.connect) == (change == "cursor"))
    }
}
