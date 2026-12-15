import Foundation
import Testing
@testable import Multplx

@Test func modelSelectionRequiresVerifiedAccountVersionAndCatalog() throws {
    for bad in ["", "bad id", "hidden\n", "-option", String(repeating: "x", count: 161)] {
        #expect(!ProviderAccount.validModel(bad))
    }
    for fields in ["", ",\"account\":\"acct\"", ",\"version\":\"1\""] {
        let data = Data("""
        {"id":"codex","state":"connected","models":["one"]\(fields)}
        """.utf8)
        let account = ProviderAccount(try JSONDecoder().decode(NativeProviderInfo.self, from: data))
        #expect(account.status == .unknown)
        #expect(account.models.isEmpty)
    }
}

@MainActor @Test func modelsRoundTripSeparateRolesAndRejectStaleSaves() async throws {
    let peer = SettingsPeer("connected")
    let host = await settingsHost(peer)
    let target = try #require(host.snapshot?.main?.target)
    let info = try #require(host.snapshot?.providers.first)
    let initial = try await ModelDefaults.load(host: host, target: target)
    let choice = ModelChoice(harness: .codex, model: "base", effort: "high")
    #expect(choice.allowed(in: info, role: .worker))
    #expect(!choice.allowed(in: info, role: .current))
    #expect(!ModelChoice(harness: .codex, model: "other").allowed(in: info, role: .primary))
    #expect(!ModelChoice(harness: .codex, model: "base", effort: "max").allowed(in: info, role: .worker))
    var current = initial
    for role in [ModelRole.primary, .worker, .researcher] {
        current = try await current.saving(choice, for: role, host: host, target: target, provider: info)
        #expect(current[role] == choice)
    }
    #expect(current == ModelDefaults(primary: choice, worker: choice, researcher: choice))
    do {
        _ = try await initial.saving(nil, for: .worker, host: host, target: target, provider: nil)
        Issue.record("Stale model defaults accepted")
    } catch { #expect((error as? NativeHostError)?.code == "conflict") }
    let after = try await current.saving(nil, for: .worker, host: host, target: target, provider: nil)
    #expect(after.worker == nil && after.researcher == choice)
    let next = ModelChoice(harness: .codex, model: "custom/v2")
    _ = try await after.saving(next, for: .current, host: host, target: target, provider: info)
    #expect(host.snapshot?.main?.requestedModel == next.model)
    #expect(host.snapshot?.main?.actualModel == nil)
    await peer.changeAccount()
    await host.refresh()
    do {
        _ = try await after.saving(next, for: .current, host: host, target: target, provider: info)
        Issue.record("Model saved against a different account")
    } catch { #expect((error as? NativeHostError)?.code == "stale_target") }
    #expect(await peer.changes == ["settings", "settings", "settings", "settings", "set_model"])
}
