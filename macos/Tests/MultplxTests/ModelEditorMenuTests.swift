import Foundation
import Testing
@testable import Multplx

@MainActor
struct ModelEditorMenuTests {
    @Test func automaticRolesSeeVerifiedModelsBeforeAppearanceAndOnReopen() async throws {
        let peer = SettingsPeer("connected")
        let host = await settingsHost(peer)
        let target = try #require(host.snapshot?.main?.target)
        let original = try await ModelDefaults.load(host: host, target: target)
        for role in [ModelRole.primary, .worker, .researcher] {
            #expect(original[role] == nil)
            // SwiftUI can create the native menu before onAppear. Cancel by
            // discarding the first editor and opening the same role again.
            for _ in 0..<2 {
                let editor = ModelEditor(role: role, host: host, target: target, defaults: original) { _ in
                    Issue.record("Opening a menu saved a selection")
                }
                let options = editor.providerOptions
                let codex = try #require(options.first { $0.id == .codex })
                #expect(codex.models == ["base", "custom/v2"])
                #expect(codex.firstChoice == ModelChoice(harness: .codex, model: "base"))
                #expect(options.filter { $0.id != .codex }.allSatisfy { $0.firstChoice == nil })
                let info = try #require(codex.info)
                #expect(codex.firstChoice?.efforts(in: info) == ["low", "high"])
            }
        }
        #expect(await peer.changes.isEmpty)
    }

    @Test func delayedCatalogEnablesOptionsButCannotRetargetAReviewedSave() async throws {
        let peer = SettingsPeer("connecting")
        let host = await settingsHost(peer)
        let target = try #require(host.snapshot?.main?.target)
        let editors = ModelRole.allCases.map { role in
            ModelEditor(role: role, host: host, target: target, defaults: .init()) { _ in
                Issue.record("Provider updates must not save a selection")
            }
        }
        #expect(editors.allSatisfy { $0.providerOptions.allSatisfy { $0.firstChoice == nil } })
        await peer.finish()
        await host.refresh()
        for editor in editors {
            let option = try #require(editor.providerOptions.first { $0.id == .codex })
            #expect(option.firstChoice?.model == "base")
        }
        let worker = try #require(editors.first { $0.role == .worker })
        let selected = try #require(worker.providerOptions.first { $0.id == .codex })
        let choice = try #require(selected.firstChoice)
        await peer.changeAccount()
        await host.refresh()
        do {
            _ = try await worker.defaults.saving(choice, for: .worker, host: host, target: target, provider: selected.info)
            Issue.record("A role default was saved after the account changed")
        } catch {
            #expect((error as? NativeHostError)?.code == "stale_target")
        }
        await peer.revise()
        await host.refresh()
        #expect(worker.providerOptions.allSatisfy { $0.firstChoice == nil })
        #expect(await peer.changes.isEmpty)
    }
}
