import SwiftUI
import Testing
@testable import Multplx

@MainActor
@Suite(.serialized)
struct ModelChoiceViewsTests {
    @Test func providerNamesAndOpaqueModelIDsStayIndependentOfAccountAndEffort() {
        let model = "Cloud/V4.1-Max"
        for harness in ChatHarness.allCases {
            let choice = ModelChoice(harness: harness, model: model, effort: "high", binding: "private")
            let name = harness == .cursor ? harness.packageName : harness.displayName
            #expect(choice.modelLabel == name + " · " + model)
        }
        #expect(ModelRole.researcher.automatic == "Same as workers")
        #expect(ModelRole.worker.automatic == "Workspace default")
    }

    @Test func duplicateModelNamesKeepProviderAndCapabilityBindings() async throws {
        func provider(_ harness: ChatHarness) -> NativeProviderInfo {
            NativeProviderInfo(id: harness.rawValue, state: "connected", models: ["shared", "shared", "--invalid"],
                               account: harness.rawValue + "-account", version: "test", authSource: "cli",
                               supportsCLILogin: true, roles: ["implementer"])
        }
        let options = [ChatHarness.codex, .claude].map { ModelEditor.ProviderOption($0, info: provider($0)) }
        var selected: ModelChoice?
        var source: NativeProviderInfo?
        let groups = ModelChoiceGroups(role: .worker, options: options, choice: .init(harness: .codex, model: "shared")) {
            selected = $0
            source = $1
        }
        let view = HostedView(groups.environment(\.accessibilityEnabled, true), width: 440, height: 420)
        defer { view.close() }
        try await view.wait(for: "provider-scoped names") {
            view.widgetElements().filter { $0.id.hasPrefix("models-choice-") }.count == 2
        }
        let buttons = view.widgetElements()
        #expect(buttons.contains { $0.id == "models-choice-codex-shared" })
        try #require(buttons.first { $0.id == "models-choice-claude-shared" }).press()
        try await view.wait(for: "selection") { selected != nil }
        #expect(selected == ModelChoice(harness: .claude, model: "shared"))
        #expect(source == provider(.claude))
    }

    @Test func enlargedCatalogChipsWrapWithoutObscuringAdjacentChoices() async throws {
        let longID = "regional/" + String(repeating: "wide-name-v2-", count: 7) + "final"
        let models = ["short", longID, "alternate"]
        let info = NativeProviderInfo(id: "codex", state: "connected", models: models,
                                      account: "fixture", version: "test", authSource: "cli",
                                      supportsCLILogin: true, roles: ["implementer"])
        var selected: ModelChoice?
        let groups = ModelChoiceGroups(role: .worker, options: [.init(.codex, info: info)],
                                       choice: .init(harness: .codex, model: longID)) { choice, _ in
            selected = choice
        }
        let view = HostedView(groups.dynamicTypeSize(.xxxLarge)
            .environment(\.accessibilityEnabled, true), width: 340, height: 520)
        defer { view.close() }
        try await view.wait(for: "all catalog buttons") {
            view.widgetElements().filter { $0.id.hasPrefix("models-choice-") }.count == models.count
        }
        let buttons = view.widgetElements()
        let frames = try models.map { id -> CGRect in
            let button = try #require(buttons.first { $0.id == "models-choice-codex-" + id })
            #expect(button.label == id)
            let frame = try #require(button.frame)
            #expect(!frame.isEmpty && frame.width <= view.host.bounds.width + 1)
            return frame
        }
        #expect(frames[1].height > frames[0].height)
        #expect(!frames[1].intersects(frames[0]))
        #expect(!frames[1].intersects(frames[2]))
        try await view.clickButton("alternate")
        try await view.wait(for: "choice following a wrapped model") { selected?.model == "alternate" }
    }

    @Test func selectingAndClearingWorkerModelLeavesCurrentChatAndOtherDefaultsAlone() async throws {
        let peer = SettingsPeer("connected")
        let host = await settingsHost(peer)
        let main = try #require(host.snapshot?.main)
        let target = main.target
        let initial = ModelDefaults(primary: .init(harness: .codex, model: "base", effort: "low"))
        let provider = try #require(host.snapshot?.providers.first)
        let reviewed = try await ModelDefaults().saving(initial.primary, for: .primary, host: host,
                                                         target: target, provider: provider)
        var confirmed: ModelDefaults?
        func edit(_ defaults: ModelDefaults, selecting title: String) async throws -> ModelDefaults {
            confirmed = nil
            let editor = ModelEditor(role: .worker, host: host, target: target, defaults: defaults) { confirmed = $0 }
            let view = HostedView(editor.environment(\.accessibilityEnabled, true))
            defer { view.close() }
            try await view.clickButton(title)
            try await view.clickButton("Save")
            try await view.wait(for: "confirmed worker model") { confirmed != nil }
            let result = try #require(confirmed)
            #expect(result.primary == initial.primary && result.researcher == nil)
            let persisted = try await ModelDefaults.load(host: host, target: target)
            #expect(result == persisted)
            #expect(host.snapshot?.main?.requestedModel == main.requestedModel)
            #expect(host.snapshot?.main?.target == target)
            return result
        }
        let selected = try await edit(reviewed, selecting: "custom/v2")
        #expect(selected.worker == ModelChoice(harness: .codex, model: "custom/v2"))
        let cleared = try await edit(selected, selecting: ModelRole.worker.automatic)
        #expect(cleared == initial)
        #expect(await peer.changes == ["settings", "settings", "settings"])
    }

    @Test func providerReviewIsRequiredBeforeConnectingOrInstalling() async throws {
        for installing in [false, true] {
            let peer = SettingsPeer(installing ? "missing" : "installed")
            await peer.supportsCLI(true)
            if installing { await peer.enableInstallation() }
            let host = await settingsHost(peer)
            let connections = ProviderConnections()
            connections.bind(host: host)
            try await waitForSettings { connections.setup.requiresReview }
            let setup = connections.setup
            #expect(setup.primary?.action == (installing ? .install : .connect))
            let view = HostedView(ModelsPane(host: host, connections: connections)
                .environment(\.accessibilityEnabled, true))
            defer { view.close() }
            try await view.wait(for: "review action") {
                view.widgetElements().contains { $0.id == "models-setup-codex" }
            }
            #expect(!view.widgetElements().contains { $0.id == "models-provider-codex" })
            try await view.clickButton(try #require(setup.primary).title)
            try await view.wait(for: "consent details before authorization") {
                let identifiers = Set(view.widgetElements().map(\.id))
                return identifiers.contains("provider-setup-detail") && identifiers.contains("models-provider-codex")
            }
            #expect(!view.widgetElements(scanVisibleContent: true).contains { $0.id == "provider-update-manual-codex" })
            #expect(await peer.changes.isEmpty)
            #expect(await peer.adoptions.isEmpty)
            #expect(await peer.connectSources.isEmpty)
        }
    }

    @Test func readyCLIWithoutAnUpdateOfferShowsManualGuidance() async throws {
        let peer = SettingsPeer("connected")
        await peer.supportsCLI(true, source: "cli")
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        #expect(connections.setup.phase == .ready)
        let view = HostedView(ModelsPane(host: host, connections: connections)
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.clickButton("Codex account details")
        try await view.wait(for: "manual update guidance for the connected CLI") {
            view.widgetElements(scanVisibleContent: true).contains { $0.id == "provider-update-manual-codex" }
        }
        #expect(!view.widgetElements(scanVisibleContent: true).contains { $0.id == "provider-update-codex" })
        #expect(await peer.changes.isEmpty)
        #expect(await peer.adoptions.isEmpty)
        #expect(await peer.connectSources.isEmpty)
    }

    @Test func staleDisplayedAccountNeverRefreshesOrDisconnectsTheReplacement() async throws {
        let peer = SettingsPeer("connected")
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        let reviewed = try #require(connections.displayedAccount(.codex))
        await peer.changeAccount()
        await host.refresh()
        await connections.refreshDisplayedUsage(reviewed)
        await connections.disconnectDisplayedAccount(reviewed)
        #expect(await peer.changes.isEmpty)
        #expect(await peer.usageIDs.isEmpty)
        #expect(await peer.signOutIDs.isEmpty)
        #expect(connections.status(.codex) == .connected)
    }
}
