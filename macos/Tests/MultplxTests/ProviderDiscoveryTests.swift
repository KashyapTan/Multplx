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
        #expect(prompt.choices.map(\.consent) == [.detected, .download, .cancel])
        #expect(prompt.choice(for: .alertSecondButtonReturn) == .download)
        #expect(prompt.choice(for: .alertThirdButtonReturn) == .cancel)
        #expect(prompt.choice(for: .init(rawValue: 1003)) == .cancel)
        #expect(prompt.detail.contains("176 MB"))
        #endif
        return .cancel
    }, open: { _ in Issue.record("Unexpected browser"); return false })
    connections.bind(host: host)
    #expect(connections.setup.phase == .checking && connections.setup.primary == nil)
    try await waitForSettings { connections.setup.primary != nil }
    #expect(connections.setup.primary?.title == "Sign in to Codex")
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
            #expect(!prompt.choices.contains { $0.consent == .choose })
            return .existing(URL(fileURLWithPath: "/fixture/codex"))
        }, open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        try await waitForSettings { connections.setup.phase == .package }
        let setup = connections.setup
        #expect(setup.menuOptions.contains { $0.action == .use(.choose) })
        #expect(setup.primary?.action != .use(.choose))
        connections.select(.use(.choose), from: setup)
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
            try await waitForSettings { connections.setup.detectedVersion == "0.177.4" }
            connections.connect(.codex)
            try await waitForSettings { connections.active == nil }
            #expect(await peer.detections == 3)
            #expect(await peer.adoptions.last?.expected == "0.177.4")
            #expect(connections.status(.codex) == .connected)
        }
    }
}

@MainActor @Test func providerDiscoveryOffersEarlierBuildOnlyAfterReviewAndShowsFailures() async throws {
    let peer = SettingsPeer("missing")
    await peer.supportsCLI(true)
    await peer.setCandidate(candidate("0.199.0"), adoption: "changed")
    await peer.setScan(alternatives: [candidate("0.177.4"), candidate("0.179.0", prefix: "/untrusted")],
                       rejected: [["origin": "homebrew", "version": "0.173.1", "reason": "too_old"],
                                  ["origin": "application", "version": "unknown", "reason": "shim"]], profile: true)
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    let original = connections.setup
    #expect(original.title.contains("0.199.0"))
    #expect(original.primary?.action == .useCLI(.detected))
    #expect(original.diagnostics.isEmpty)
    #expect(original.skippedPackages.contains { $0.contains("0.173.1") && $0.contains("0.174.0") })
    #expect(original.skippedPackages.contains("Mac app — Launcher only"))
    #expect(!original.skippedPackages.joined().contains("Choose"))
    let earlier = ProviderCandidate(origin: "homebrew", path: candidate("0.177.4")["path"]!, version: "0.177.4")
    #expect(original.offers(.review(earlier)))
    connections.select(.useCLI(.detected), from: original)
    try await waitForSettings { connections.active == nil && connections.setup.phase == .package }
    let retry = connections.setup
    #expect(retry.title.contains("0.177.4"))
    #expect(retry.diagnostics.isEmpty)
    #expect(retry.skippedPackages.contains { $0.contains("0.199.0") && $0.contains("changed") })
    #expect(await peer.adoptions.count == 1 && connections.active == nil)
    connections.select(.useCLI(.detected), from: original)
    #expect(connections.active == nil)
    #expect(await peer.connectSources.isEmpty)
    await peer.setCandidate(candidate("0.199.0"))
    connections.select(.useCLI(.detected), from: retry)
    try await waitForSettings { connections.active == nil }
    #expect(await peer.adoptions.last?.expected == "0.177.4")
    #expect(await peer.connectSources == ["cli"])
}

@MainActor @Test func providerDiscoveryProfilePresenceGuidesSetupWithoutImplyingSignIn() async throws {
    for present in [false, true] {
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true)
        await peer.setCandidate(candidate("0.179.0"))
        await peer.setScan(alternatives: [candidate()], rejected: [], profile: present)
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        try await waitForSettings { connections.setup.phase == .package }
        let setup = connections.setup
        #expect(setup.primary?.action == (present ? .useCLI(.detected) : .use(.detected)))
        #expect(setup.primary?.title == (present ? "Continue with Codex" : "Sign in to Codex"))
        #expect(setup.offers(.useCLI(.detected)) == present)
        #expect(setup.offers(.useCLI(.choose)) == present)
        #expect(setup.offers(.use(.detected)))
        #expect(setup.detail.contains("active workspace") == present)
        #expect(setup.detail.contains("Organization policies") == present)
        #expect(setup.detail.contains("trusted personal command hooks") == present)
        #expect(setup.detail.contains("Managed Codex hooks"))
        #expect(setup.detail.contains("prompts and tool activity") && setup.detail.contains("AGENTS.md"))
        let older = ProviderCandidate(origin: "homebrew", path: candidate()["path"]!, version: "0.174.0")
        connections.select(.review(older), from: setup)
        #expect(connections.setup.title.contains("0.174.0"))
        #expect(await peer.changes.isEmpty)
    }
}

@MainActor @Test func providerLoginKeepsAccountAndPolicyReasonsSeparateAfterRefresh() async throws {
    let peer = SettingsPeer("installed")
    await peer.supportsCLI(true, mode: "rejected")
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    connections.select(.useCLI(.connect), from: connections.setup)
    try await waitForSettings { connections.active == nil }
    await peer.supportsCLI(true, mode: "policy")
    connections.select(.use(.connect), from: connections.setup)
    try await waitForSettings { connections.active == nil }
    await connections.refresh()
    let setup = connections.setup
    let summary = ([setup.title] + setup.diagnostics).joined(separator: " ")
    #expect(summary.contains("personal ChatGPT workspace") && summary.contains("Managed hooks"))
    #expect(summary.contains("CLI profile") && summary.contains("Private sign-in"))
    #expect(await peer.connectSources == ["cli", "private"])
}

@MainActor @Test func providerDiscoveryEarlierReleaseAfterFailedSetupIsAnExplicitChoice() async throws {
    let peer = SettingsPeer("failed", version: "0.181.0")
    await peer.setCandidate(candidate("0.181.0"))
    await peer.setScan(alternatives: [candidate("0.180.0")], rejected: [], profile: false)
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    #expect(await peer.detections == 0)
    connections.select(.changePackage, from: connections.setup)
    try await waitForSettings { connections.setup.phase == .package }
    let review = connections.setup
    #expect(review.title.contains("0.180.0") && review.detail.contains("replaces Codex 0.181.0"))
    connections.select(.keepPackage, from: review)
    connections.select(.use(.detected), from: review)
    #expect(connections.setup.phase == .account && connections.active == nil)
    #expect(await peer.changes.isEmpty)
    connections.select(.changePackage, from: connections.setup)
    try await waitForSettings { connections.setup.phase == .package }
    connections.select(.use(.detected), from: connections.setup)
    try await waitForSettings { connections.active == nil }
    #expect(await peer.adoptions.first?.expected == "0.180.0")
    #expect(connections.setup.phase == .ready && !connections.setup.offers(.changePackage))
}

@MainActor @Test func providerDiscoveryRetriesBusyMetadataOnceWithoutStartingSetup() async throws {
    let peer = SettingsPeer("missing")
    await peer.setCandidate(candidate(), adoption: "busy")
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    #expect(connections.setup.detectedVersion == "0.174.0")
    #expect(await peer.detections == 2)
    #expect(await peer.changes.isEmpty)
}

@MainActor @Test func providerDiscoveryCheckAgainFindsNewInstallWithoutOpeningPickerOrSigningIn() async throws {
    let peer = SettingsPeer("missing")
    await peer.supportsCLI(true)
    await peer.setScan(alternatives: [], rejected: [], profile: false)
    let host = await settingsHost(peer)
    let connections = ProviderConnections(consent: { _ in
        Issue.record("Rescanning must not start package selection")
        return .cancel
    }, open: { _ in Issue.record("Unexpected browser"); return false })
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    let empty = connections.setup
    #if arch(arm64)
    #expect(empty.primary?.action == .use(.download))
    #expect(empty.primary?.title == "Download and Connect")
    #endif
    #expect(empty.offers(.check) && empty.offers(.use(.choose)))
    #expect(empty.usesOptionsMenu && empty.menuOptions.contains { $0.action == .use(.choose) })
    #expect(empty.rescan?.title == "Check again" && !empty.menuOptions.contains { $0.action == .check })
    #expect(await peer.detections == 1)
    await peer.setCandidate(candidate("0.179.0"))
    await peer.setScan(alternatives: [], rejected: [], profile: true)
    connections.select(.check, from: empty)
    try await waitForSettings { connections.setup.detectedVersion == "0.179.0" }
    let found = connections.setup
    #expect(found.primary?.title == "Continue with Codex" && found.primary?.action == .useCLI(.detected))
    #expect(found.offers(.check) && found.offers(.use(.detected)))
    connections.select(.use(.download), from: empty)
    #expect(connections.active == nil)
    #expect(await peer.detections == 2)
    #expect(await peer.adoptions.isEmpty)
    #expect(await peer.changes.isEmpty)
}

@Test func providerDiscoveryLegacyPromptNeverOffersAnImplicitFileChooser() {
    for failure in [false, true] {
        let prompt = ProviderPrompt(provider: .codex, acquire: true, update: false,
                                    candidate: nil, lookupFailed: failure)
        #if arch(arm64)
        #expect(prompt.choices.map(\.consent) == [.download, .cancel])
        #expect(prompt.choice(for: .alertFirstButtonReturn) == .download)
        #else
        #expect(prompt.choices.map(\.consent) == [.cancel])
        #endif
        #expect(prompt.choice(for: .alertSecondButtonReturn) == .cancel)
        #expect(prompt.choice(for: .alertThirdButtonReturn) == .cancel)
    }
}
