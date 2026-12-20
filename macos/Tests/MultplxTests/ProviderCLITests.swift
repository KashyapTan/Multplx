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
        #expect(connections.reviewSignOut()?.disconnect == true)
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
        try await waitForSettings { connections.setup.phase == .package }
        let setup = connections.setup
        #expect(setup.title == "Codex 0.174.0 detected")
        #expect(setup.primary?.title == "Use Codex profile")
        #expect(setup.usesOptionsMenu && setup.alternateSignIn?.title == "Use a separate account")
        #expect(!setup.menuOptions.contains { $0.action == .use(.detected) })
        #expect(setup.primary?.action == .useCLI(.detected))
        #expect(setup.offers(.use(.detected)))
        #expect(setup.detail.contains("CLI profile") && setup.detail.contains("refresh"))
        #expect(setup.detail.contains("AGENTS.md") && setup.detail.contains("workers across projects"))
        #expect(setup.detail.contains("app-only") && setup.detail.contains("User Preferences"))
        #expect(setup.detail.contains("Codex history") && setup.detail.contains("only its own chats"))
        #expect(setup.detail.contains("private copy") && setup.detail.contains("charges apply"))
        #expect(await peer.changes.isEmpty)
        connections.select(.useCLI(.detected), from: setup)
        connections.select(.useCLI(.detected), from: setup)
        try await waitForSettings { connections.active == nil }
        #expect(await peer.changes == ["adopt_provider", "connect"])
        #expect(await peer.connectSources == ["cli"])
        #expect(await peer.adoptions.first?.expected == "0.174.0")
        #expect(connections.setup.phase == .ready && connections.browser == nil)
        #expect(connections.models(.codex) == ["base", "custom/v2"])
        #expect(host.snapshot?.providers.first?.accountSource == .cli)
        #expect(connections.reviewSignOut()?.disconnect == true)
    }

    @Test func providerCLIInlineRecoveryChecksTheSameProfileWithoutAnAutomaticFallback() async throws {
        let peer = SettingsPeer("installed")
        await peer.supportsCLI(true, mode: "failed")
        let (host, connections) = await setup(peer)
        let view = HostedView(ProviderSetupControls(connections: connections, context: .chat)
            .environment(\.accessibilityEnabled, true), width: 446, height: 580)
        defer { view.close() }
        try await view.wait(for: "visible private sign-in choice") {
            view.widgetElements().contains { $0.id == "provider-private-sign-in" && $0.isEnabled }
        }
        #expect(await peer.connectSources.isEmpty)
        try await view.pressWidget("Use Codex profile")
        try await view.wait(for: "inline retry") {
            view.widgetElements().contains { $0.id == "provider-cli-sign-in" && $0.isEnabled }
        }
        #expect(await peer.connectSources == ["cli"])
        #expect(connections.models(.codex).isEmpty)
        await peer.supportsCLI(true)
        try await view.pressWidget("Check Codex CLI profile")
        try await waitForSettings { connections.setup.phase == .ready }
        #expect(host.snapshot?.providers.first?.accountSource == .cli)
        #expect(await peer.connectSources == ["cli", "cli"])
    }

    @Test func providerCLIFailedCheckOnlyOffersPrivateLoginUntilUserChooses() async throws {
        let peer = SettingsPeer("installed", loginURL: "https://auth.openai.com/authorize?state=fixture")
        await peer.supportsCLI(true, mode: "failed")
        let (host, connections) = await setup(peer)
        let first = connections.setup
        #expect(first.primary?.action == .useCLI(.connect))
        connections.select(.useCLI(.connect), from: first)
        try await waitForSettings { connections.active == nil }
        #expect(connections.browser == nil && connections.models(.codex).isEmpty)
        #expect(await peer.connectSources == ["cli"])
        let fallback = connections.setup
        #expect(fallback.title.contains("No compatible sign-in"))
        #expect(fallback.primary?.title == "Sign in privately")
        #expect(fallback.primary?.action == .use(.connect))
        #expect(fallback.offers(.useCLI(.connect)))
        connections.select(.use(.connect), from: fallback)
        try await waitForSettings { connections.browser == .ready }
        #expect(await peer.connectSources == ["cli", "private"])
        #expect(connections.setup.primary?.title == "Open auth.openai.com")
        await peer.finish()
        await host.refresh()
        #expect(connections.reviewSignOut()?.source == .workspace)
    }

    @Test func providerCLIPreflightFailureAllowsPrivateChoiceWithoutAutomaticSwitching() async throws {
        let peer = SettingsPeer()
        await peer.supportsCLI(true, mode: "rejected")
        let (host, connections) = await setup(peer)
        connections.select(.useCLI(.connect), from: connections.setup)
        try await waitForSettings { connections.active == nil }
        #expect(host.isReady)
        #expect(connections.setup.title.contains("personal ChatGPT workspace"))
        #expect(connections.setup.primary?.action == .use(.connect))
        #expect(connections.setup.offers(.useCLI(.connect)))
        #expect(await peer.connectSources == ["cli"])
        #expect(await peer.changes.isEmpty)
    }

    @Test func providerCLIAbsentPackageOffersExplicitDownloadSources() async throws {
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true)
        let (host, connections) = await setup(peer)
        try await waitForSettings { connections.setup.phase == .package }
        let plan = connections.setup
        #if arch(arm64)
        #expect(plan.offers(.useCLI(.download)) && plan.offers(.use(.download)))
        #expect(plan.primary?.title == "Download and use profile")
        #expect(plan.alternateSignIn?.action == .use(.download))
        #expect(plan.detail.contains("176 MB") && plan.detail.contains("Codex history"))
        #endif
        #expect(plan.offers(.use(.choose)))
        #expect(host.isReady)
        #expect(await peer.changes.isEmpty)
    }

    @Test func providerCLIDisconnectUsesOnlyTheReviewedBindingAndDoesNotReconnect() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        let (host, connections) = await setup(peer)
        let prior = try #require(connections.reviewSignOut())
        #expect(prior.disconnect)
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
        #expect(connections.setup.title.contains("CLI sign-in is unchanged"))
        #expect(connections.setup.primary?.action == .useCLI(.connect))
        await connections.refresh()
        #expect(await peer.changes == ["disconnect"])
        #expect(await peer.connectSources.isEmpty)
        #expect(host.snapshot?.providers.first?.account == nil)
    }

    @Test func providerCLIPreservesPrivateSessionsAndRejectsAmbiguousSources() async throws {
        for source: String? in ["private", nil, "unrecognized"] {
            let peer = SettingsPeer("connected")
            await peer.supportsCLI(true, source: source)
            let (host, connections) = await setup(peer)
            if source == "private" {
                #expect(connections.setup.phase == .ready)
                let review = try #require(connections.reviewSignOut())
                #expect(!review.disconnect)
                await connections.signOut(review)
                #expect(await peer.changes == ["sign_out"])
            } else {
                #expect(connections.status(.codex) == .unknown)
                #expect(connections.reviewSignOut() == nil && connections.models(.codex).isEmpty)
                #expect(await peer.changes.isEmpty)
            }
            #expect(await peer.detections == 0)
            #expect(host.isReady)
        }
    }

    @Test func providerCLIRequiresHostSupportAtSelectionAndAfterAdoption() async throws {
        for enabled in [false, true] {
            let peer = SettingsPeer("missing")
            await peer.setCandidate(copy)
            await peer.supportsCLI(enabled, mode: "revoked")
            let (host, connections) = await setup(peer)
            try await waitForSettings { connections.setup.phase == .package }
            let review = connections.setup
            #expect(review.offers(.useCLI(.detected)) == enabled)
            connections.select(.useCLI(.detected), from: review)
            try await waitForSettings { connections.active == nil }
            #expect(host.isReady)
            #expect(await peer.adoptions.count == (enabled ? 1 : 0))
            #expect(await peer.connectSources.isEmpty)
            #expect(!connections.setup.offers(.useCLI(.connect)))
        }
    }

    @Test func providerCLINeverOpensAnUnexpectedBrowserOrAcceptsAnotherLoginMode() async throws {
        for mode in ["unexpected-browser", "wrong-source"] {
            let peer = SettingsPeer(loginURL: mode == "unexpected-browser" ? "https://auth.openai.com/authorize" : nil)
            await peer.supportsCLI(true, mode: mode)
            let (host, connections) = await setup(peer)
            connections.select(.useCLI(.connect), from: connections.setup)
            try await waitForSettings { connections.active == nil }
            #expect(connections.browser == nil && connections.status(.codex) != .connected)
            #expect(connections.setup.phase != .ready && connections.models(.codex).isEmpty)
            #expect(await peer.connectSources == ["cli"])
            #expect(await peer.changes == (mode == "unexpected-browser" ? ["connect", "cancel_login"] : ["connect"]))
            if mode == "wrong-source" {
                #expect(!host.isReady && host.problem?.code == "account_changed")
                #expect(host.snapshot?.providers.first?.state != "connected")
                await host.refresh()
                #expect(!host.isReady)
                await peer.supportsCLI(true, source: "cli")
                await host.refresh()
                #expect(host.isReady && connections.setup.phase == .ready)
                #expect(await peer.changes == ["connect"])
            } else { #expect(host.isReady) }
        }
    }

    @Test func providerCLIRequiresDisconnectBeforeChangingThePackage() async throws {
        let peer = SettingsPeer("connected", version: "0.174.0")
        await peer.supportsCLI(true, source: "cli")
        let (host, connections) = await setup(peer)
        connections.updateCodex()
        #expect(connections.active == nil && host.isReady)
        #expect(await peer.changes.isEmpty)
    }

    @Test func providerCLIPreservesPrivateSourceAndAccountAfterAnUpdate() async throws {
        for mode in ["ready", "wrong-account"] {
            let peer = SettingsPeer("connected", version: "0.174.0")
            await peer.supportsCLI(true, source: "private", mode: mode)
            let host = await settingsHost(peer)
            let connections = ProviderConnections(consent: { prompt in
                #expect(prompt.update && prompt.detail.contains("private account"))
                return .existing(URL(fileURLWithPath: "/fixture/codex"))
            }, open: { _ in Issue.record("Unexpected browser"); return false })
            connections.bind(host: host)
            connections.updateCodex()
            try await waitForSettings { connections.active == nil }
            #expect(await peer.connectSources == ["private"])
            #expect((connections.setup.phase == .ready) == (mode == "ready"))
            #expect(connections.models(.codex).isEmpty == (mode == "wrong-account"))
            if mode == "wrong-account" {
                #expect(!host.isReady && host.problem?.code == "account_changed")
                #expect(host.snapshot?.providers.first?.state == "installed")
            }
        }
    }
}
