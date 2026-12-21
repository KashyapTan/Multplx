import Foundation
import SwiftUI
import Testing
@testable import Multplx

@MainActor
struct ProviderCLITests {
    private let copy = ["origin": "homebrew", "version": "0.174.0",
                        "path": "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex"]

    private func setup(_ peer: SettingsPeer) async -> (NativeHostStore, ProviderConnections) {
        let host = await settingsHost(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        return (host, connections)
    }

    @Test func providerCLIVerificationHoldsModelsAndAllowsOnlyLocalRecovery() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        await peer.setUsageMode("changed")
        let (host, connections) = await setup(peer)
        await connections.refreshUsage(.codex)
        #expect(connections.status(.codex) == .verificationRequired)
        #expect(connections.models(.codex).isEmpty)
        #expect(connections.reviewSignOut()?.source == .cli)
        let review = connections.setup
        #expect(review.primary?.action == .verifyAccount)
        #expect(review.alternatives.isEmpty)
        connections.select(.verifyAccount, from: review)
        try await waitForSettings { connections.status(.codex) == .connected && connections.refreshingUsage == nil }
        #expect(connections.models(.codex) == ["base", "custom/v2"])
        await connections.refreshUsage(.codex)
        let removal = try #require(connections.reviewSignOut())
        await connections.signOut(removal)
        #expect(host.snapshot?.providers.first?.account == nil)
        #expect(await peer.changes == ["verify_account", "disconnect"])
        #expect(await peer.connectSources.isEmpty)
    }

    @Test func providerCLIDetectedPackageUsesExistingLoginAfterConsentOnly() async throws {
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true)
        await peer.setCandidate(copy)
        let (host, connections) = await setup(peer)
        try await waitForSettings { connections.setup.offers(.connect) }
        let setup = connections.setup
        #expect(setup.title.contains("te…@ex…") && setup.title.contains("Ac…"))
        #expect(setup.primary?.title == "Connect Codex")
        #expect(setup.detail.contains("AGENTS.md") && setup.detail.contains("charges"))
        #expect(await peer.changes == ["adopt_provider"])
        #expect(await peer.previews == 1)
        #expect(await peer.connectSources.isEmpty)
        #expect(connections.models(.codex).isEmpty)
        let cache = String(decoding: try JSONEncoder().encode(host.snapshot), as: UTF8.self)
        #expect(!cache.contains("preview") && !cache.contains("private-account") && !cache.contains("Acme"))
        connections.select(.connect, from: setup)
        connections.select(.connect, from: setup)
        try await waitForSettings { connections.active == nil }
        #expect(await peer.changes == ["adopt_provider", "connect"])
        #expect(await peer.connectSources == ["cli"])
        #expect(await peer.adoptions.first?.expected == "0.174.0")
        #expect(connections.setup.phase == .ready && connections.browser == nil)
        #expect(connections.models(.codex) == ["base", "custom/v2"])
        #expect(host.snapshot?.providers.first?.accountSource == .cli)
    }

    @Test func providerCLIMigrationComparesAccountsBeforeGrantingAccess() async throws {
        for mode in ["ready", "mismatch", "wrong-account"] {
            let peer = SettingsPeer("verification_required")
            await peer.supportsCLI(true, source: "private", mode: mode)
            let (host, connections) = await setup(peer)
            try await waitForSettings { connections.setup.phase == .account }
            let original = connections.setup
            #expect(original.detail.contains("previous private profile") || original.detail.contains("Previous private profile"))
            #expect(connections.models(.codex).isEmpty)
            connections.select(.connect, from: original)
            try await waitForSettings { connections.active == nil }
            if mode == "mismatch" {
                #expect(!original.offers(.connect))
                #expect(await peer.changes.isEmpty)
                #expect(connections.reviewSignOut()?.source == .workspace)
                #expect(original.detail.contains("original account"))
            } else {
                #expect(original.primary?.title == "Reconnect Codex")
                #expect(await peer.migration == "private-account")
                #expect(await peer.changes == ["connect"])
                if mode == "ready" {
                    #expect(connections.setup.phase == .ready)
                    #expect(connections.reviewSignOut()?.source == .cli)
                } else {
                    #expect(!host.isReady && host.problem?.code == "account_changed")
                    #expect(connections.models(.codex).isEmpty)
                }
            }
        }
    }

    @Test func providerCLIInlineFailureRequiresRetryWithoutAutomaticFallback() async throws {
        let peer = SettingsPeer()
        await peer.supportsCLI(true, mode: "failed")
        let (host, connections) = await setup(peer)
        let view = HostedView(ProviderSetupControls(connections: connections, context: .chat)
            .environment(\.accessibilityEnabled, true), width: 446, height: 580)
        defer { view.close() }
        try await view.wait(for: "explicit retry") {
            view.widgetElements().contains { $0.id == "chat-connect" && $0.isEnabled }
        }
        #expect(await peer.connectSources.isEmpty)
        #expect(connections.models(.codex).isEmpty)
        await peer.supportsCLI(true)
        try await view.pressWidget("Check account")
        try await waitForSettings { connections.setup.offers(.connect) }
        try await view.pressWidget("Connect Codex")
        try await waitForSettings { connections.setup.phase == .ready }
        #expect(host.snapshot?.providers.first?.accountSource == .cli)
        #expect(await peer.connectSources == ["cli"])
    }

    @Test func providerCLIDisconnectUsesOnlyTheReviewedBindingAndDoesNotReconnect() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        let (host, connections) = await setup(peer)
        let prior = try #require(connections.reviewSignOut())
        #expect(prior.source == .cli)
        await peer.supportsCLI(true, source: "private")
        await host.refresh()
        await connections.signOut(prior)
        #expect(await peer.signOutIDs.isEmpty)
        await peer.supportsCLI(true, source: "cli")
        await host.refresh()
        let review = try #require(connections.reviewSignOut())
        await peer.setSignOutMode("pending")
        await connections.signOut(review)
        #expect(connections.pendingSignOut == review)
        await connections.signOut(review)
        #expect(await peer.signOutIDs == [review.id, review.id])
        #expect(connections.setup.diagnostics.first?.contains("CLI sign-in is unchanged") == true)
        #expect(connections.setup.primary?.action == .check)
        await connections.refresh()
        #expect(await peer.changes == ["disconnect"])
        #expect(await peer.connectSources.isEmpty)
        #expect(host.snapshot?.providers.first?.account == nil)
    }

    @Test func providerCLIRejectsAmbiguousSourcesAndImpossibleHostResults() async throws {
        for source: String? in [nil, "unrecognized"] {
            let peer = SettingsPeer("connected")
            await peer.supportsCLI(true, source: source)
            let (host, connections) = await setup(peer)
            #expect(connections.status(.codex) == .unknown && host.isReady)
            #expect(connections.reviewSignOut() == nil && connections.models(.codex).isEmpty)
            #expect(await peer.changes.isEmpty)
        }
        let peer = SettingsPeer()
        await peer.supportsCLI(true, mode: "wrong-source")
        let (host, connections) = await setup(peer)
        try await waitForSettings { connections.setup.offers(.connect) }
        connections.select(.connect, from: connections.setup)
        try await waitForSettings { connections.active == nil }
        #expect(!host.isReady && host.problem?.code == "account_changed")
        #expect(host.snapshot?.providers.first?.state != "connected")
        await host.refresh()
        #expect(!host.isReady)
        await peer.supportsCLI(true, source: "cli")
        await host.refresh()
        #expect(host.isReady && connections.setup.phase == .ready)
        #expect(await peer.changes == ["connect"])
    }
}
