import AppKit
import Testing
@testable import Multplx

private func candidate(_ version: String = "0.174.0", prefix: String = "/opt/homebrew") -> [String: String] {
    ["origin": "homebrew", "path": "\(prefix)/Caskroom/codex/\(version)/bin/codex", "version": version]
}

@MainActor @Test func providerDiscoveryOnBindIsPassiveAndCancelLeavesWorkspaceUntouched() async throws {
    let peer = SettingsPeer("missing")
    await peer.setCandidate(candidate())
    let host = await settingsHost(peer)
    var prompts = 0
    let connections = ProviderConnections(consent: { prompt in
        prompts += 1
        #expect(prompt.title == "Connect Codex?")
        #expect(prompt.choices.first?.title == "Use detected Codex 0.174.0")
        #expect(prompt.choice(for: .alertFirstButtonReturn) == .detected)
        #expect(prompt.choice(for: .cancel) == .cancel)
        #expect(prompt.choice(for: .abort) == .cancel)
        #expect(prompt.detail.contains("verify") && prompt.detail.contains("Plan limits and charges apply"))
        #expect(!prompt.detail.contains("/opt/"))
        #if arch(arm64)
        #expect(prompt.choices.map(\.consent) == [.detected, .download, .choose, .cancel])
        #expect(prompt.choice(for: .alertSecondButtonReturn) == .download)
        #expect(prompt.choice(for: .alertThirdButtonReturn) == .choose)
        #expect(prompt.choice(for: .init(rawValue: 1003)) == .cancel)
        #expect(prompt.detail.contains("171 MB"))
        #endif
        return .cancel
    }, open: { _ in Issue.record("Unexpected browser"); return false })
    connections.bind(host: host)
    #expect(connections.setup.phase == .checking && connections.setup.primary == nil)
    try await waitForSettings { connections.setup.primary != nil }
    #expect(connections.setup.primary?.title == "Use detected Codex 0.174.0")
    #expect(connections.setup.detail.contains("private copy"))
    #expect(connections.setup.detail.contains("charges apply"))
    #expect(prompts == 0)
    await connections.refresh()
    connections.connect(.claude)
    connections.connect(.cursor)
    #expect(await peer.detections == 1)
    connections.connect(.codex)
    connections.connect(.codex)
    try await waitForSettings { connections.active == nil }
    #expect(prompts == 1)
    #expect(await peer.detections == 1)
    #expect(await peer.adoptions.isEmpty)
    #expect(await peer.changes.isEmpty)
    #expect(connections.status(.codex) == .missing)
    #expect(connections.status(.codex).label == "No workspace copy")
}

@MainActor @Test func providerDiscoveryUsesExactlyTheReviewedBuildBeforeCheckingSignIn() async throws {
    for copy in [candidate(), candidate("0.177.4", prefix: "/usr/local")] {
        let peer = SettingsPeer("missing", loginURL: "https://auth.openai.com/authorize")
        await peer.setCandidate(copy)
        let host = await settingsHost(peer)
        var prompts = 0
        var opened = 0
        let connections = ProviderConnections(consent: { prompt in
            prompts += 1
            #expect(prompt.candidate?.version == copy["version"])
            #expect(await peer.adoptions.isEmpty)
            #expect(await peer.changes.isEmpty)
            return .detected
        }, open: { _ in opened += 1; return true })
        connections.bind(host: host)
        connections.connect(.codex)
        try await waitForSettings { connections.browser == .ready }
        #expect(opened == 0 && prompts == 1)
        connections.select(.open, from: connections.setup)
        #expect(opened == 1)
        let calls = await peer.adoptions
        #expect(calls.count == 1 && calls.first?.path == copy["path"] && calls.first?.expected == copy["version"])
        #expect(await peer.changes == ["adopt_provider", "connect"])
        #expect(connections.status(.codex) == .connecting)
        #expect(connections.models(.codex).isEmpty)
        await peer.finish()
        await connections.refresh()
        #expect(connections.status(.codex) == .connected)
        #expect(connections.models(.codex) == ["base", "custom/v2"])
    }
}

@MainActor @Test func providerDiscoveryCancellationDuringLookupDoesNotOpenConsentOrAdopt() async throws {
    let peer = SettingsPeer("missing")
    await peer.setCandidate(candidate())
    let host = await settingsHost(peer)
    let connections = ProviderConnections(consent: { _ in Issue.record("Unexpected prompt"); return .cancel },
                                          open: { _ in Issue.record("Unexpected browser"); return false })
    await peer.onDetection { [weak connections] in connections?.cancel() }
    connections.bind(host: host)
    connections.connect(.codex)
    try await waitForSettings { connections.active == nil }
    #expect(host.isReady)
    #expect(await peer.detections == 1)
    #expect(await peer.adoptions.isEmpty)
    #expect(await peer.changes.isEmpty)
    #expect(connections.status(.codex) == .missing)
}

@MainActor @Test func providerDiscoveryRejectsUntrustedHintsAndAllowsManualChoice() async throws {
    for field in ["valid", "version", "origin", "path"] {
        var hint = candidate()
        if field != "valid" { hint[field] = "/private/untrusted" }
        let peer = SettingsPeer("missing")
        await peer.setCandidate(hint)
        let host = await settingsHost(peer)
        let connections = ProviderConnections(consent: { prompt in
            #expect(prompt.lookupFailed == (field != "valid"))
            #expect(!prompt.detail.contains("untrusted"))
            #expect(prompt.choices.contains { $0.consent == .detected } == (field == "valid"))
            #expect(prompt.choices.contains { $0.consent == .choose })
            return .existing(URL(fileURLWithPath: "/fixture/codex"))
        }, open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        connections.connect(.codex)
        try await waitForSettings { connections.active == nil }
        #expect(await peer.changes == ["adopt_provider", "connect"])
        let calls = await peer.adoptions
        #expect(calls.count == 1 && calls.first?.path == "/fixture/codex" && calls.first?.expected == nil)
    }
}

@MainActor @Test func providerDiscoveryRejectsChangedWorkspacePackageOrAdoptionResult() async throws {
    for failure in ["workspace", "changed", "wrong"] {
        let peer = SettingsPeer("missing")
        await peer.setCandidate(candidate(), adoption: failure)
        let host = await settingsHost(peer)
        let connections = ProviderConnections(consent: { _ in
            if failure == "workspace" {
                await peer.revise()
                await host.refresh()
            }
            return .detected
        }, open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        connections.connect(.codex)
        try await waitForSettings { connections.active == nil }
        #expect(await peer.adoptions.count == (failure == "workspace" ? 0 : 1))
        #expect(await peer.changes == (failure == "wrong" ? ["adopt_provider"] : []))
        #expect(connections.message(.codex)?.isEmpty == false)
        #expect(connections.models(.codex).isEmpty)
        if failure == "changed" {
            await peer.setCandidate(candidate("0.177.4"))
            // The previously offered release is never silently replaced.
            await peer.revise()
            await host.refresh()
            try await waitForSettings { connections.setup.primary?.title == "Use detected Codex 0.177.4" }
            connections.connect(.codex)
            try await waitForSettings { connections.active == nil }
            #expect(await peer.detections == 3)
            #expect(await peer.adoptions.last?.expected == "0.177.4")
            #expect(connections.status(.codex) == .connected)
        }
    }
}
