import Foundation
import Testing
@testable import Multplx

@MainActor @Test func providerSetupFreshCandidateUsesOneChoiceAndOnlyOpensOnRequest() async throws {
    let peer = SettingsPeer("missing", loginURL: "https://auth.openai.com/authorize?state=private-token")
    await peer.setCandidate(["origin": "homebrew", "version": "0.174.0",
                             "path": "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex"])
    let host = await settingsHost(peer)
    var opened = 0
    let connections = ProviderConnections(open: { url in
        #expect(url.host == "auth.openai.com")
        opened += 1
        return opened > 1
    })
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    let review = connections.setup
    #expect(review.detectedPackage?.path == "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex")
    #expect(!review.title.contains("/opt/") && !review.detail.contains("/opt/"))
    #expect(review.primary?.action == .use(.detected))
    #expect(review.alternatives.contains { $0.action == .use(.choose) })
    #expect(await peer.changes.isEmpty)
    connections.select(.use(.detected), from: review)
    connections.select(.use(.detected), from: review)
    try await waitForSettings { connections.browser == .ready }
    #expect(opened == 0)
    let login = connections.setup
    #expect(login.detectedPackage == nil)
    #expect(login.primary?.title == "Open auth.openai.com")
    #expect(login.cancel?.title == "Cancel sign-in")
    #expect(!String(describing: login).contains("private-token"))
    connections.select(.open, from: login)
    #expect(opened == 1 && connections.browser == .failed)
    #expect(connections.setup.primary?.title == "Open again")
    await connections.refresh()
    #expect(opened == 1 && connections.browser == .failed)
    connections.select(.open, from: connections.setup)
    #expect(opened == 2 && connections.browser == .waiting)
    #expect(!connections.setup.title.contains("private-token"))
    #expect(await peer.changes == ["adopt_provider", "connect"])
    #expect(connections.models(.codex).isEmpty)
    await peer.finish()
    await connections.refresh()
    #expect(connections.setup.phase == .ready && connections.setup.primary == nil)
    #expect(connections.setup.detail.contains("te…@ex…"))
    connections.select(.open, from: login)
    #expect(opened == 2)
}

@MainActor @Test func providerSetupPrivateCopyDoesNotScanOrConnectAgainUntilAsked() async throws {
    for state in ["installed", "signed_out", "connected"] {
        let peer = SettingsPeer(state)
        let host = await settingsHost(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        await connections.refresh()
        #expect(await peer.detections == 0)
        #expect(await peer.changes.isEmpty)
        if state != "connected" {
            let setup = connections.setup
            #expect(setup.primary?.title == "Sign in to Codex")
            #expect(setup.alternatives.isEmpty)
            connections.select(.use(.detected), from: setup)
            #expect(connections.active == nil)
            connections.select(.use(.connect), from: setup)
            try await waitForSettings { connections.active == nil }
            #expect(await peer.changes == ["connect"])
        }
        #expect(connections.setup.phase == .ready)
        #expect(connections.setup.primary == nil)
        #expect(await peer.adoptions.isEmpty)
    }
}

@MainActor @Test func providerSetupCancellationSettlesBeforeStartingAgainAndRendersReady() async throws {
    let peer = SettingsPeer("installed", loginURL: "https://auth.openai.com/authorize?state=private-token")
    let host = await settingsHost(peer)
    var opened = 0
    let connections = ProviderConnections(open: { _ in opened += 1; return true })
    connections.bind(host: host)
    var ready = 0
    let view = HostedView(ProviderSetupView(connections: connections, onSkip: { Issue.record("Unexpected skip") },
                                            onReady: { ready += 1 }), width: 446, height: 460)
    defer { view.close() }
    connections.select(.use(.connect), from: connections.setup)
    try await waitForSettings { connections.browser == .ready }
    let original = connections.setup
    connections.select(.cancel, from: original)
    connections.select(.cancel, from: original)
    try await waitForSettings { connections.active == nil }
    #expect(connections.setup.primary?.title == "Start again")
    #expect(connections.setup.title == "Connection cancelled.")
    #expect(ready == 0)
    connections.select(.use(.connect), from: connections.setup)
    try await waitForSettings { connections.browser == .ready }
    connections.select(.open, from: original)
    #expect(opened == 0)
    connections.select(.open, from: connections.setup)
    #expect(opened == 1)
    await peer.finish()
    await connections.refresh()
    try await view.wait(for: "guided setup completion") { ready == 1 }
    #expect(await peer.changes == ["connect", "cancel_login", "connect"])
}

@MainActor @Test func providerSetupRechecksStaleWorkspaceAndDeclinesAnUnreviewedDownload() async throws {
    let peer = SettingsPeer("missing")
    let host = await settingsHost(peer)
    let connections = ProviderConnections(consent: { _ in Issue.record("Unexpected prompt"); return .cancel },
                                          open: { _ in Issue.record("Unexpected browser"); return false })
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    let original = connections.setup
    #if arch(arm64)
    #expect(original.primary?.title == "Download and Connect")
    #expect(original.detail.contains("176 MB") && original.detail.contains("charges apply"))
    #endif
    await peer.revise()
    await host.refresh()
    try await waitForSettings { connections.setup.phase == .package }
    connections.select(.use(.download), from: original)
    connections.select(.use(.detected), from: connections.setup)
    #expect(connections.active == nil)
    #expect(await peer.detections == 2)
    #expect(await peer.changes.isEmpty)
}

@MainActor @Test func providerSetupDownloadsOnlyVerifiedPublisherPackagesWhenMissing() async throws {
    let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                              attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
    for harness in [ChatHarness.claude, .cursor] {
        let provider = NativeProviderInfo(id: harness.rawValue, state: "missing", supportsCLILogin: harness == .claude,
                                          supportsPrivateLogin: true)
        let scan = ProviderScan(candidate: nil, rejected: [
            .init(origin: "vendor", version: harness == .claude ? "2.1.330" : "2026.09.26-abc", reason: "too_old"),
            .init(origin: "path", version: "secret", reason: "shim")
        ], cliProfile: false)
        let setup = ProviderSetup(target: target, provider: provider, discovery: .complete(scan), browser: nil,
                                  active: false, interrupted: false, cancelling: false, notice: nil, hostError: nil,
                                  attemptedSource: nil, harness: harness)
        #if arch(arm64)
        #expect(setup.primary?.action == .use(.download))
        #expect(!setup.offers(.useCLI(.download)) && !setup.offers(.useCLI(.choose)))
        #expect(!setup.detail.contains("CLI profile"))
        #expect(setup.detail.contains(ProviderDownload.version(for: harness)))
        #endif
        #expect(setup.offers(.use(.choose)) && setup.offers(.check))
        #expect(setup.usesOptionsMenu && setup.menuOptions.contains { $0.action == .use(.choose) })
        #expect(setup.rescan?.title == "Check again")
        #expect(!setup.menuOptions.contains { $0.action == .check })
        #expect(setup.diagnostics.contains { $0.contains(harness.minimumRelease) })
        #expect(!setup.diagnostics.joined().contains("secret"))
        let package = try ProviderDownload.package(for: harness)
        #expect(package.url.scheme == "https")
        #expect(package.digest.count == 64)
        if harness == .claude {
            #expect(package.url.host == "downloads.claude.ai" && package.size == 332_306_800)
        } else {
            #expect(package.url.host == "downloads.cursor.com" && package.size == 169_836_000)
            #expect(setup.title.contains("Grok Build") && setup.detail.contains("Cursor Agent"))
        }
    }
}

@Test func providerSetupAdmitsNewVersionShapesWithoutTrustingArbitraryPaths() {
    for build in ["2.1.352", "2.2.0", "3.0.0-rc.1+arm"] {
        let path = "/fixture/.local/share/claude/versions/" + build
        #expect(ProviderCandidate(origin: "vendor", path: path, version: build).matches(.claude))
    }
    for build in ["2026.12.15-99da7c2", "2027.01.03-abc-def"] {
        let path = "/opt/homebrew/Caskroom/cursor-agent/" + build + "/cursor-agent"
        #expect(ProviderCandidate(origin: "homebrew", path: path, version: build).matches(.cursor))
        let cask = "/Caskroom/cursor-cli/" + build + "/dist-package/cursor-agent"
        #expect(ProviderCandidate(origin: "homebrew", path: "/opt/homebrew" + cask, version: build).matches(.cursor))
        #expect(ProviderCandidate(origin: "path", path: "/custom" + cask, version: build).matches(.cursor))
        #expect(!ProviderCandidate(origin: "homebrew", path: "/custom" + cask, version: build).matches(.cursor))
    }
    let standalone = ProviderCandidate(origin: "path", path: "/fixture/bin/claude", version: "unversioned")
    #expect(standalone.matches(.claude) && !standalone.matches(.codex) && standalone.build == nil)
    #expect(!ProviderCandidate(origin: "vendor", path: "/fixture/bin/claude", version: "unversioned").matches(.claude))
    let codex = "/Applications/Codex.app/Contents/Resources/codex/bin/codex"
    #expect(ProviderCandidate(origin: "application", path: codex, version: "0.180.0").matches(.codex))
    #expect(!ProviderCandidate(origin: "path", path: "/fixture/bin/grok", version: "2.1.0").matches(.cursor))
    #expect(!ProviderCandidate(origin: "path", path: "/fixture/bin/codex", version: "0.180.0\n").matches(.codex))
    #expect(ProviderDownload.canUpdate("0.177.4") && !ProviderDownload.canUpdate("0.180.0"))
    let account = "te…@ex… · Acme… · team · Managed hooks"
    #expect(ProviderAccount.maskedLabel(account)?.hasSuffix(" · Managed hooks") == true)
    #expect(ProviderAccount.maskedLabel(account + " · secret") == nil)
}

@Test func providerSetupManualApprovalRestrictionIsSeparateFromLoginAndAccountLabel() throws {
    let info = try JSONDecoder().decode(NativeProviderInfo.self, from: Data("""
    {"id":"codex","state":"connected","account":"binding","version":"0.179.0","models":["base"],
     "account_display":"te…@ex… · Acme… · team","manual_approvals_unavailable":true}
    """.utf8))
    #expect(ProviderAccount(info).status == .connected)
    #expect(info.approvalWarning?.contains("MCP servers") == true)
    #expect(info.approvalWarning?.contains("PermissionRequest") == true)
    var regular = info
    regular.manualApprovalsUnavailable = false
    #expect(regular.approvalWarning == nil)
}

@Test func providerSetupInstalledProfilesGuideOnePrimaryActionAndKeepAccountChoiceExplicit() throws {
    let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                              attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
    for provider in [ChatHarness.codex, .claude] {
        for present in [true, false] {
            let info = try JSONDecoder().decode(NativeProviderInfo.self, from: Data("""
            {"id":"\(provider.rawValue)","state":"installed","version":"1.2.3",
             "supports_cli_login":true,"supports_private_login":true,"cli_profile":\(present)}
            """.utf8))
            let setup = ProviderSetup(target: target, provider: info, discovery: .checking, browser: nil,
                                      active: false, interrupted: false, cancelling: false, notice: nil,
                                      hostError: nil, attemptedSource: nil, harness: provider)
            #expect(setup.primary?.title == (present ? "Use \(provider.displayName) profile" : "Sign in to \(provider.displayName)"))
            #expect(!setup.usesOptionsMenu)
            #expect(setup.offers(.useCLI(.connect)) == present)
            #expect(setup.offers(.use(.connect)))
            #expect(setup.detail.contains("CLI profile") == present)
            if present {
                #expect(setup.alternateSignIn?.title == "Use a separate account")
                #expect(setup.alternateSignIn?.action == .use(.connect))
            } else {
                #expect(setup.alternatives.isEmpty && setup.alternateSignIn == nil)
            }
            if present && provider == .codex {
                let details = try #require(setup.profileDetails)
                #expect(details.contains("shell environment filters") && details.contains("native subagents"))
                #expect(details.contains("Tool library") && details.contains("optional CLI extensions"))
            } else {
                #expect(setup.profileDetails == nil)
            }
        }
    }
}

@Test func providerSetupPrivateFallbackDescribesOnlyExplicitCLIReuse() {
    let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                              attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
    for provider in [ChatHarness.codex, .claude] {
        for state in ["failed", "signed_out"] {
            let info = NativeProviderInfo(id: provider.rawValue, state: state, version: "2.1.352",
                                          supportsCLILogin: true, supportsPrivateLogin: true, cliProfile: true)
            let setup = ProviderSetup(target: target, provider: info, discovery: .checking, browser: nil,
                                      active: false, interrupted: false, cancelling: false, notice: nil,
                                      hostError: nil, attemptedSource: .cli, harness: provider)
            #expect(setup.primary?.title == "Sign in privately")
            #expect(setup.primary?.action == .use(.connect))
            #expect(setup.detail.hasPrefix("Private sign-in") && setup.detail.contains("browser"))
            #expect(setup.offers(.useCLI(.connect)))
            #expect(setup.alternateSignIn?.title == "Check \(provider.displayName) CLI profile")
            #expect(setup.alternateSignIn?.action == .useCLI(.connect))
            #expect(setup.detail.contains("With your CLI profile"))
            #expect(setup.detail.contains("refresh") && setup.detail.contains("history"))
            #expect(setup.detail.contains(provider == .codex ? "Managed Codex hooks" : "extra usage off"))
        }
    }
}

@Test func providerSetupProfileDiscoveryCannotReplaceSavedSignInOrSuppressApprovalWarnings() {
    let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                              attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
    for harness in [ChatHarness.codex, .claude] {
        var info = NativeProviderInfo(id: harness.rawValue, state: "connected", models: ["fixture"],
                                      account: "private-binding", version: "1.2.3", authSource: "private",
                                      supportsCLILogin: true, supportsPrivateLogin: true, cliProfile: true,
                                      manualApprovalsUnavailable: harness == .codex)
        let setup = ProviderSetup(target: target, provider: info, discovery: .checking, browser: nil,
                                  active: false, interrupted: false, cancelling: false, notice: nil,
                                  hostError: nil, attemptedSource: nil, harness: harness)
        #expect(setup.phase == .ready && setup.primary == nil && setup.alternateSignIn == nil)
        #expect(!setup.offers(.useCLI(.connect)))
        #expect(ProviderAccount(info).models == ["fixture"])
        #expect(!setup.detail.contains("private-binding"))
        #expect(info.profileSwitchGuidance?.contains(harness == .codex ? "sign out" : "disconnect") == true)
        if harness == .codex {
            #expect(setup.title.contains("signed in") && setup.detail.contains("PermissionRequest"))
        }
        info.cliProfile = false
        #expect(info.profileSwitchGuidance == nil)
        info.cliProfile = true
        info.authSource = "cli"
        #expect(info.profileSwitchGuidance == nil)
    }
}
