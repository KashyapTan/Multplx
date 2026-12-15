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
    #expect(review.primary?.action == .use(.detected))
    #expect(review.alternatives.contains { $0.action == .use(.choose) })
    #expect(await peer.changes.isEmpty)
    connections.select(.use(.detected), from: review)
    connections.select(.use(.detected), from: review)
    try await waitForSettings { connections.browser == .ready }
    #expect(opened == 0)
    let login = connections.setup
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
            #expect(setup.primary?.title == "Connect Codex")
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
    #expect(original.detail.contains("171 MB") && original.detail.contains("charges apply"))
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
