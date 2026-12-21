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
