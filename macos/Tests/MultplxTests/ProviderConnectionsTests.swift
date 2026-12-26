import Foundation
import Testing
@testable import Multplx

@MainActor @Test func providerConnectionsCancelBeforeConsentOrRejectChangedTarget() async throws {
    for revise in [false, true] {
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true)
        let host = await settingsHost(peer)
        let connections = ProviderConnections(choose: { _ in
            guard revise else { return nil }
            await peer.revise()
            await host.refresh()
            return URL(fileURLWithPath: "/fixture/codex")
        }, open: { _ in Issue.record("Unsolicited login"); return false })
        connections.bind(host: host)
        try await waitForSettings { connections.setup.phase == .package }
        connections.select(.choose, from: connections.setup)
        try await waitForSettings { connections.active == nil }
        #expect(await peer.changes.isEmpty)
        #expect(connections.message(.codex) != nil)
    }
}

@MainActor @Test func providerConnectionsCancelTimeoutAndRejectUntrustedURL() async throws {
    for mode in ["cancel", "timeout", "untrusted"] {
        let trusted = mode != "untrusted"
        let peer = SettingsPeer(loginURL: trusted ? "https://auth.openai.com/authorize?token=secret"
                                                  : "https://auth.openai.com.example.org/login?token=secret")
        await peer.supportsCLI(true)
        let host = await settingsHost(peer)
        var opened = 0
        let connections = ProviderConnections(loginTimeout: mode == "timeout" ? .milliseconds(20) : .seconds(60),
                                               open: { _ in opened += 1; return true })
        connections.bind(host: host)
        try await waitForSettings { connections.setup.offers(.connect) }
        connections.select(.connect, from: connections.setup)
        if mode == "cancel" {
            try await waitForSettings { connections.browser == .ready }
            #expect(opened == 0)
            connections.select(.open, from: connections.setup)
            connections.cancel()
        }
        try await waitForSettings { connections.active == nil }
        #expect(opened == (mode == "cancel" ? 1 : 0))
        #expect(connections.status(.codex) == .signedOut)
        #expect(connections.message(.codex)?.contains("secret") == false)
        #expect(await peer.changes == ["connect", "cancel_login"])
    }
}

@MainActor @Test(arguments: ["failed", "signed_out", "changed"])
func providerLoginKeepsUnverifiedResultsBlocked(outcome: String) async throws {
    let peer = SettingsPeer(loginURL: "https://auth.openai.com/authorize?state=fixture")
    await peer.supportsCLI(true)
    let host = await settingsHost(peer)
    var opened = 0
    let connections = ProviderConnections(open: { _ in opened += 1; return true })
    connections.bind(host: host)
    await connections.previewFinished(.codex)
    let signIn = connections.setup
    connections.select(.connect, from: signIn)
    try await waitForSettings { connections.browser == .ready }
    connections.select(.open, from: connections.setup)
    await peer.publishLogin(outcome, version: outcome == "changed" ? "replacement" : nil)
    try await waitForSettings { connections.active == nil }
    #expect(connections.browser == nil)
    #expect(connections.setup.phase != .ready)
    #expect(connections.models(.codex).isEmpty)
    #expect(opened == 1)
    #expect(await peer.previews == 1)
    #expect(await peer.changes == ["connect"])
    if outcome == "changed" {
        #expect(connections.notice(.codex)?.contains("provider changed") == true)
        #expect(!connections.setup.offers(.connect))
    } else if outcome == "signed_out" {
        #expect(connections.setup.primary?.title == "Sign in to Codex")
    } else {
        #expect(connections.message(.codex) == "No compatible sign-in was confirmed.")
        #expect(connections.setup.primary?.title == "Check account")
        // A later passive check can find an independent CLI sign-in, but
        // cannot confer consent or reuse the earlier browser review.
        await peer.signedInExternally()
        connections.select(.check, from: connections.setup)
        await connections.previewFinished(.codex)
        let preview = connections.setup
        #expect(preview.primary?.title == "Connect Codex")
        #expect(preview.hasConnectionPreview)
        #expect(preview.detail == ProviderSetup.consent(.codex))
        connections.select(.connect, from: signIn)
        #expect(connections.active == nil)
        #expect(connections.models(.codex).isEmpty)
        #expect(await peer.previews == 2)
        #expect(await peer.changes == ["connect"])
        connections.select(.connect, from: preview)
        try await waitForSettings { connections.active == nil }
        #expect(connections.setup.phase == .ready)
        #expect(await peer.changes == ["connect", "connect"])
        #expect(opened == 1)
    }
}

@Test func providerLoginPinsHTTPSOrigin() throws {
    for value in ["http://auth.openai.com/", "https://user@auth.openai.com/", "https://auth.openai.com:8443/",
                  "file:///tmp/login", "https://example.org/"] {
        #expect(ProviderAccount.authorizationURL(value, provider: .codex) == nil)
    }
}

@Test func maskedAccountDisplayRejectsSecretsAndHandlesUnknownPlans() throws {
    #expect(ProviderAccount.maskedLabel("te…@ex… · Acme… · plus") == "te…@ex… · Workspace Acme… · Plan Plus")
    #expect(ProviderAccount.maskedLabel("ChatGPT · Personal · pro") == "ChatGPT · Workspace Personal · Plan Pro")
    #expect(ProviderAccount.maskedLabel("ChatGPT · Workspace · secret") == "ChatGPT · Workspace Unavailable · Plan Unknown")
    for raw in ["private-account", "test@example.org · Acme… · plus", "te…@ex… · Acme Corp · plus",
                "te…@ex… · sk-secret… · plus", "ChatGPT · Personal · plus · token", "ChatGPT\n · Personal · pro"] {
        #expect(ProviderAccount.maskedLabel(raw) == nil)
    }
    let failed = try JSONDecoder().decode(NativeProviderInfo.self, from: Data("""
    {"id":"codex","state":"failed","account":"private","version":"1","models":["model"],
     "reason":"Billing could not be verified","account_display":"te…@ex… · Acme… · plus"}
    """.utf8))
    let account = ProviderAccount(failed)
    #expect(account.status == .unknown && account.models.isEmpty)
    #expect(account.detail == "Billing could not be verified")
    #expect(!account.display.contains("private"))
}

@MainActor @Test func signOutNeedsCurrentAccountAndSeparateConnect() async throws {
    let peer = SettingsPeer("connected")
    await peer.supportsCLI(true, source: "cli")
    let host = await settingsHost(peer)
    let connections = ProviderConnections(open: { _ in false })
    connections.bind(host: host)
    let stale = try #require(connections.reviewSignOut())
    #expect(stale.display == "te…@ex… · Workspace Acme… · Plan Plus")
    let diagnostic = try RuntimeSetup.diagnostics(snapshot: host.snapshot, ready: host.isReady)
    #expect(!String(decoding: diagnostic, as: UTF8.self).contains("Acme"))
    connections.select(.connect, from: connections.setup)
    #expect(connections.active == nil)
    await peer.changeAccount()
    await host.refresh()
    await connections.signOut(stale)
    #expect(await peer.signOutIDs.isEmpty)
    let current = try #require(connections.reviewSignOut())
    await connections.signOut(current)
    #expect(await peer.signOutIDs == [current.id])
    #expect(await peer.changes == ["disconnect"])
    #expect(connections.status(.codex) == .installed && connections.models(.codex).isEmpty)
    #expect(connections.reviewSignOut() == nil)
    #expect(connections.setup.primary?.title == "Check account")
    connections.preview(.codex)
    try await waitForSettings { connections.setup.offers(.connect) }
    connections.select(.connect, from: connections.setup)
    try await waitForSettings { connections.active == nil }
    #expect(await peer.changes == ["disconnect", "connect"])
    #expect(connections.status(.codex) == .connected)
}

@MainActor @Test func pendingSignOutKeepsIdentityAndBlocksAnotherAccount() async throws {
    let peer = SettingsPeer("connected")
    await peer.supportsCLI(true, source: "cli")
    await peer.setSignOutMode("pending")
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    let review = try #require(connections.reviewSignOut())
    await connections.signOut(review)
    await connections.refresh()
    let pending = try #require(connections.pendingSignOut)
    #expect(pending == review)
    #expect(await peer.signOutIDs == [review.id])
    connections.select(.connect, from: connections.setup)
    #expect(connections.active == nil)
    await connections.signOut(pending)
    #expect(await peer.signOutIDs == [review.id, review.id])
    #expect(connections.pendingSignOut == nil)
    #expect(connections.status(.codex) == .installed)
}

@MainActor @Test func failedOrContradictorySignOutNeverShowsSuccess() async throws {
    for mode in ["denied", "contradictory"] {
        let peer = SettingsPeer("connected")
    await peer.supportsCLI(true, source: "cli")
        await peer.setSignOutMode(mode)
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        let review = try #require(connections.reviewSignOut())
        await connections.signOut(review)
        let message = try #require(connections.message(.codex))
        #expect(message.contains("couldn’t be confirmed"))
        #expect(!message.contains("private-account"))
        #expect(await peer.signOutIDs == [review.id])
    }
}

@MainActor @Test func accountUsageIsExplicitBoundAndFailsWithoutLeaking() async throws {
    let peer = SettingsPeer("connected")
    await peer.supportsCLI(true, source: "cli")
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    #expect(await peer.usageIDs.isEmpty)
    #expect(connections.canRefreshUsage(.codex))
    #expect(!connections.canRefreshUsage(.claude))
    await peer.setUsageMode("no-models")
    await connections.refresh()
    #expect(!connections.canRefreshUsage(.codex))
    await connections.refreshUsage(.codex)
    #expect(await peer.usageIDs.isEmpty)
    await peer.setUsageMode("pending")
    await connections.refresh()
    await connections.refreshUsage(.codex)
    #expect(connections.usageMessage(.codex) != nil)
    await connections.refreshUsage(.codex)
    let ids = await peer.usageIDs
    #expect(ids.count == 2 && Set(ids).count == 1)
    #expect(connections.usageMessage(.codex) == nil)
    let sample = try #require(host.snapshot?.providers.first?.usage)
    #expect(sample.allowed == true)
    #expect(sample.primary == 40 && sample.primaryMinutes == 300)
    #expect(sample.secondary == 20 && sample.secondaryMinutes == 10_080)
    #expect(sample.primaryResetAt == 1_800_010_000 && sample.secondaryResetAt == nil)
    await peer.setUsageMode("denied")
    await connections.refreshUsage(.codex)
    #expect(host.snapshot?.providers.first?.usage == sample)
    #expect(connections.usageMessage(.codex)?.contains("private-account") == false)
    await peer.setUsageMode("unknown")
    await connections.refreshUsage(.codex)
    let unknown = try #require(host.snapshot?.providers.first?.usage)
    #expect(unknown.allowed == nil && unknown.allowance.contains("unverified"))
    await peer.setUsageMode("exhausted")
    await connections.refreshUsage(.codex)
    let exhausted = try #require(host.snapshot?.providers.first?.usage)
    #expect(exhausted.allowed == false && exhausted.allowance.contains("limit reached"))
}
