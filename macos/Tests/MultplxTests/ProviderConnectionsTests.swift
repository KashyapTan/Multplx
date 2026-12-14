import Foundation
import Testing
@testable import Multplx

@MainActor @Test func providerConnectionsCancelBeforeConsentOrRejectChangedTarget() async throws {
    for revise in [false, true] {
        let peer = SettingsPeer()
        let host = await settingsHost(peer)
        let connections = ProviderConnections(consent: { _, _, _ in
            guard revise else { return .cancel }
            await peer.revise()
            await host.refresh()
            return .connect
        }, open: { _ in Issue.record("Unsolicited login"); return false })
        connections.bind(host: host)
        connections.connect(.codex)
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
        let host = await settingsHost(peer)
        var opened = 0
        let connections = ProviderConnections(loginTimeout: mode == "timeout" ? .milliseconds(20) : .seconds(60),
                                               consent: { _, _, _ in .connect }, open: { _ in opened += 1; return true })
        connections.bind(host: host)
        connections.connect(.codex)
        if mode == "cancel" {
            try await waitForSettings { opened == 1 }
            connections.cancel()
        }
        try await waitForSettings { connections.active == nil }
        #expect(opened == (trusted ? 1 : 0))
        #expect(connections.status(.codex) == .signedOut)
        #expect(connections.message(.codex)?.contains("secret") == false)
        #expect(await peer.changes == ["connect", "cancel_login"])
    }
}

@Test func providerDownloadPinsOriginSizeAndDigest() throws {
    for value in ["http://auth.openai.com/", "https://user@auth.openai.com/", "https://auth.openai.com:8443/",
                  "file:///tmp/login", "https://example.org/"] {
        #expect(ProviderAccount.authorizationURL(value, provider: .codex) == nil)
    }
    let asset = URL(string: "https://release-assets.githubusercontent.com/download?example")!
    #expect(ProviderDownload.permitsRedirect(asset))
    #expect(!ProviderDownload.permitsRedirect(URL(string: "https://release-assets.githubusercontent.com.example.org/")!))
    #expect(!ProviderDownload.permitsRedirect(URL(string: "http://release-assets.githubusercontent.com/")!))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("abc".utf8).write(to: file)
    let download = ProviderDownload(url: asset, size: 3,
                                    digest: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    try download.verify(file)
    for invalid in ["", "aa", "abcd", "def"] {
        try Data(invalid.utf8).write(to: file)
        #expect(throws: ProviderDownload.Failure.self) { try download.verify(file) }
    }
}
