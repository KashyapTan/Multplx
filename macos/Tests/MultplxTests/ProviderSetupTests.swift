import Foundation
import Testing
@testable import Multplx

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

@Test func providerSetupKeepsInstallationAndConsentSeparateForEveryCLI() {
    let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                              attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
    for harness in ChatHarness.allCases {
        let candidate = ProviderCandidate(origin: "path", path: "/fixture/cli", version: "unversioned", requiresDownload: true)
        let scan = ProviderScan(candidate: candidate, alternatives: [], rejected: [], cliProfile: false)
        let missing = NativeProviderInfo(id: harness.rawValue, state: "missing", supportsCLILogin: true)
        func setup(_ info: NativeProviderInfo) -> ProviderSetup {
            ProviderSetup(target: target, provider: info, discovery: .complete(scan), browser: nil,
                          active: false, cancelling: false, notice: nil, hostError: nil, harness: harness)
        }
        #expect(setup(missing).primary?.action == .review(candidate))
        #expect(!setup(missing).offers(.connect))
        #expect(setup(missing).offers(.choose))
        let signedOut = NativeProviderInfo(id: harness.rawValue, state: "signed_out", version: "future", supportsCLILogin: true)
        #expect(setup(signedOut).primary?.action == .connect)
        #expect(setup(signedOut).detail.contains("official CLI"))
        #expect(!setup(signedOut).detail.contains("private"))
        #expect(harness.installGuide?.scheme == "https")
        let preview = NativeAccountPreview(account: "opaque", accountDisplay: "raw@example.com",
                                           organization: nil, matchesLegacy: nil, verifiedAtMs: 1)
        let installed = NativeProviderInfo(id: harness.rawValue, state: "installed", version: "future",
                                           supportsCLILogin: true, preview: preview)
        #expect(setup(installed).title == "Authenticated")
        #expect(setup(installed).primary?.action == .connect)
        #expect(setup(installed).profileDetails?.contains("MCP") == true)
        #expect(ProviderAccount(installed).models.isEmpty)
    }
}

@Test func providerSetupAcceptsUserLocalAndVersionedNativeCLIPaths() {
    let path = "/fixture/tools/local/bin/codex"
    for origin in ["path", "homebrew", "npm", "vendor", "application"] {
        for version in ["0.174.0", "2.10.7-beta+future", "unversioned"] {
            #expect(ProviderCandidate(origin: origin, path: path, version: version).matches(.codex))
        }
    }
    for bad in ["0", "unknown", "version 2.1.352", "2.1.352\n"] {
        #expect(!ProviderCandidate(origin: "path", path: path, version: bad).matches(.claude))
    }
}

@MainActor @Test(.serialized, arguments: [false, true])
func providerSetupAutomaticLoginNeverOpensBrowserBeforeConsent(closePanel: Bool) async throws {
    let peer = SettingsPeer("installed", loginURL: "https://auth.openai.com/authorize?state=private-token")
    await peer.supportsCLI(true)
    let host = await settingsHost(peer)
    var opened = 0
    let connections = ProviderConnections(open: { _ in opened += 1; return true })
    connections.bind(host: host)
    var ready = false
    func panel() -> HostedView<ProviderSetupView> {
        HostedView(ProviderSetupView(connections: connections, onSkip: { Issue.record("Unexpected skip") },
                                     onReady: { ready = true }), width: 480, height: 620)
    }
    var view: HostedView<ProviderSetupView>? = panel()
    defer { view?.close() }
    await connections.previewFinished(.codex)
    let signIn = connections.setup
    #expect(signIn.primary?.title == "Sign in to Codex")
    let consent = try #require(signIn.connectionConsent)
    #expect(consent.access.contains("CLI account"))
    #expect(consent.billing.contains("existing billing settings"))
    #expect(consent.workspace?.contains("AGENTS.md") == true)
    #expect(consent.workspace?.contains("run commands and see prompts") == true)
    #expect(await peer.changes.isEmpty)
    connections.select(.connect, from: signIn)
    try await waitForSettings { connections.browser == .ready }
    #expect(opened == 0)
    #expect(!connections.setup.detail.contains("private-token"))
    connections.select(.open, from: connections.setup)
    #expect(opened == 1)
    #expect(!ready)
    if closePanel {
        view?.close()
        view = nil
    }
    await peer.publishLogin("connected")
    try await waitForSettings { connections.active == nil }
    #expect(connections.browser == nil)
    #expect(connections.notice(.codex) == nil)
    #expect(connections.setup.phase == .ready)
    #expect(connections.models(.codex) == ["base", "custom/v2"])
    #expect(await peer.changes == ["connect"])
    #expect(await peer.previews == 1)
    #expect(opened == 1)
    if closePanel { view = panel() }
    let mounted = try #require(view)
    try await mounted.wait(for: "ready account") { ready }
}

@Test func providerSetupDistinguishesUnknownUsageFromExplicitExecutionHold() throws {
    let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                              attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
    var info = NativeProviderInfo(id: "codex", state: "connected", models: ["current"], reason: "Usage unavailable",
                                  account: "bound", version: "future", authSource: "cli", supportsCLILogin: true,
                                  roles: ["orchestrator"])
    func setup(_ value: NativeProviderInfo) -> ProviderSetup {
        ProviderSetup(target: target, provider: value, discovery: .failed, browser: nil,
                      active: false, cancelling: false, notice: nil, hostError: nil)
    }
    #expect(setup(info).phase == .ready)
    #expect(info.models(for: "orchestrator") == ["current"])
    info.executionBlocked = true
    info.reason = "Review the updated CLI."
    let decoded = try JSONDecoder().decode(NativeProviderInfo.self, from: JSONEncoder().encode(info))
    #expect(decoded.executionBlocked)
    #expect(ProviderAccount(decoded).status == .connected)
    #expect(setup(decoded).phase == .unavailable)
    #expect(setup(decoded).detail == "Review the updated CLI.")
    #expect(decoded.models(for: "orchestrator").isEmpty)
}

@Test func providerSetupDistinguishesGrokAndOffersOtherCursorInstallations() {
    let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                              attemptID: "attempt", generation: 1, revision: 1, executionID: "exec", sessionID: nil, turnID: nil)
    let primary = ProviderCandidate(origin: "path", path: "/fixture/first", version: "2026.11.20-abc", requiresDownload: true)
    let alternate = ProviderCandidate(origin: "vendor", path: "/fixture/other", version: "2026.12.01-abc", requiresDownload: true)
    let rejected = ProviderScan.Rejection(origin: "path", version: "3.0.0", reason: "grok")
    let scan = ProviderScan(candidate: primary, alternatives: [alternate], rejected: [rejected])
    let info = NativeProviderInfo(id: "cursor", state: "missing", supportsCLILogin: true)
    let setup = ProviderSetup(target: target, provider: info, discovery: .complete(scan), browser: nil, active: false,
                              cancelling: false, notice: nil, hostError: nil, harness: .cursor)
    #expect(setup.otherInstallations == [alternate])
    #expect(setup.primary?.action == .review(primary))
    #expect(setup.offers(.review(alternate)))
    #expect(setup.skippedPackages.first?.contains("Grok Build") == true)
}
