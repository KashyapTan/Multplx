import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

/// Use the ordinary settings wire for saves, with a controlled multi-provider
/// catalog. The same opaque model name appears under all three providers.
private actor CatalogPeer: NativeHostTransport {
    let settings = SettingsPeer("connected")
    let models: [String]
    let multiple: Bool
    let extraControls: Int
    private var codexAccount = "fixture-codex"
    private var withdrawEffort = false

    func switchAccount(to account: String) async {
        codexAccount = account
        await settings.finish()
    }

    func withdrawEffortOnSave() { withdrawEffort = true }

    init(_ models: [String], multiple: Bool, extraControls: Int = 0) {
        self.models = models
        self.multiple = multiple
        self.extraControls = extraControls
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let data = try await settings.exchange(request, id: id, observe: observe)
        var frame = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard var snapshot = frame["snapshot"] as? [String: Any] else { return data }
        let lostEffort = await settings.changes.contains("settings") && withdrawEffort
        var providers: [[String: Any]] = []
        for harness in ChatHarness.allCases where multiple || harness == .codex {
            let catalog = switch harness {
            case .codex: models
            case .claude: ["shared", "sonnet", "opus", "haiku"]
            case .cursor: ["shared", "auto", "composer", "gpt-6.2", "regional/editor"]
            }
            var provider: [String: Any] = ["id": harness.rawValue, "models": catalog, "state": "connected",
                "version": "test", "account": "fixture-" + harness.rawValue, "auth_source": "cli",
                "supports_cli_login": true, "roles": ["orchestrator", "implementer", "researcher"]]
            if harness == .cursor {
                provider["requires_plan_consent"] = true
                provider["plan_approved"] = true
            }
            if harness == .codex {
                provider["account"] = codexAccount
                provider["efforts"] = ["shared": lostEffort ? ["low"] : ["low", "persistent", "ultra"]]
                let tier: [[String: Any]] = [["id": "serviceTier", "name": "Service tier", "values": ["fast"]]]
                let extras: [[String: Any]] = (0..<extraControls).map {
                    ["id": "fixture-\($0)", "name": "Option \($0)", "values": ["first", "second"]]
                }
                provider["controls"] = ["shared": tier + extras, "gpt-6-sol": tier]
            }
            providers.append(provider)
        }
        snapshot["providers"] = providers
        frame["snapshot"] = snapshot
        return try JSONSerialization.data(withJSONObject: frame)
    }
}

@MainActor @Suite(.serialized)
struct ModelEditorLayoutTests {
    private let models = ["shared", "gpt-5.6-luna", "gpt-6-astra", "gpt-6-luna", "gpt-6-sol", "gpt-6.1-sol",
                          "gpt-6.1-terra", "gpt-6.2-astra", "gpt-6.2-sol"]
    private let saved = ModelChoice(harness: .codex, model: "shared", effort: "ultra", options: ["serviceTier": "fast"])

    @Test(arguments: [false, true])
    func ordinaryCatalogAndActionsFitWithoutScrolling(multiple: Bool) async throws {
        let peer = CatalogPeer(models, multiple: multiple)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let editor = ModelEditor(role: .worker, host: host, target: target, defaults: .init(worker: saved)) { _ in
            Issue.record("Cancelled review saved a selection")
        }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true), width: 660, height: 590)
        defer { view.close() }
        try await view.wait(for: "all provider choices") {
            view.widgetElements().filter { $0.id.hasPrefix("models-choice-") }.count == (multiple ? 18 : 9)
        }
        let items = view.widgetElements()
        let ids = Set(items.map(\.id))
        #expect(ids.isSuperset(of: ["models-save", "models-cancel", "models-effort"]))
        #expect(ids.isDisjoint(with: ["models-permissions", "models-option-serviceTier", "models-filter"]))
        #expect(!ids.contains { $0.hasPrefix("models-unavailable-") })
        #expect(view.views(NSScrollView.self).allSatisfy { ($0.documentView?.bounds.height ?? 0) <= $0.contentSize.height + 1 })
        let window = view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil)).insetBy(dx: -1, dy: -1)
        for item in items where item.id.hasPrefix("models-choice-") || ["models-save", "models-cancel", "models-effort"].contains(item.id) {
            let rect = try #require(item.frame)
            #expect(item.isEnabled && !rect.isEmpty && window.contains(rect))
        }
        let other = multiple ? "models-choice-claude-shared" : "models-choice-codex-gpt-6-luna"
        try #require(items.first { $0.id == other }).press()
        try await view.wait(for: "effort unavailable on replacement") {
            !view.widgetElements().contains { $0.id == "models-effort" }
        }
        try await view.clickButton("Cancel")
        #expect(await peer.settings.changes.isEmpty)
    }

    @Test(arguments: [["cursor-shared", "codex-shared"], ["cursor-shared", "codex-gpt-6-sol"],
                      ["codex-gpt-6-luna", "codex-gpt-6-sol"]])
    func hiddenTierSurvivesIntermediateSelections(path: [String]) async throws {
        let peer = CatalogPeer(models, multiple: true)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let codex = try #require(host.snapshot?.providers.first { $0.id == "codex" })
        let previous = try await ModelDefaults().saving(saved, for: .primary, host: host, target: target, provider: codex)
        var result: ModelDefaults?
        let editor = ModelEditor(role: .primary, host: host, target: target, defaults: previous) { result = $0 }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        for step in path {
            let id = "models-choice-" + step
            try await view.wait(for: id) { view.widgetElements().contains { $0.id == id } }
            try #require(view.widgetElements().first { $0.id == id }).press()
            try await view.wait(for: "corresponding effort") {
                view.widgetElements().contains { $0.id == "models-effort" } == (step == "codex-shared")
            }
        }
        try await view.clickButton("Save")
        try await view.wait(for: "confirmed defaults") { result != nil }
        if path.last == "codex-shared" {
            #expect(result == previous)
        } else {
            #expect(result?.primary?.model == "gpt-6-sol")
            #expect(result?.primary?.effort == "default")
        }
        #expect(result?.primary?.options == ["serviceTier": "fast"])
    }

    enum Replacement { case beforeReview, beforeSelection, duringReview }

    @Test(arguments: [Replacement.beforeReview, .beforeSelection, .duringReview])
    func hiddenTierNeverTransfersToAReplacementAccount(replacement: Replacement) async throws {
        let peer = CatalogPeer(models, multiple: false)
        await peer.switchAccount(to: "cli:original")
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let account = try #require(host.snapshot?.providers.first)
        let previous = try await ModelDefaults().saving(saved, for: .worker, host: host, target: target, provider: account)
        if replacement != .duringReview {
            await peer.switchAccount(to: "cli:replacement")
            await host.refresh()
        }
        var confirmed: ModelDefaults?
        let editor = ModelEditor(role: .worker, host: host, target: target, defaults: previous) { confirmed = $0 }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        if replacement == .duringReview {
            await peer.switchAccount(to: "cli:replacement")
            await host.refresh()
            try await view.wait(for: "replacement invalidates prior review") {
                view.widgetElements().contains { $0.id == "models-save" && !$0.isEnabled }
            }
        }
        let prior = try #require(previous.worker)
        #expect(prior.binding != nil && prior.changedAccount(host.snapshot?.providers.first))
        if replacement != .beforeReview { try await view.clickButton("gpt-6-sol") }
        let warning = "The saved account changed. Saving uses this account for future assignments."
        try await view.wait(for: "visible account change warning") {
            view.widgetElements().contains { $0.role == .staticText && $0.value == warning }
        }
        let item = try #require(view.widgetElements().first { $0.value == warning })
        let frame = try #require(item.frame)
        let window = view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil))
        #expect(!frame.isEmpty && window.insetBy(dx: -1, dy: -1).contains(frame))
        try await view.clickButton("Save")
        try await view.wait(for: "confirmed replacement") { confirmed != nil }
        let choice = try #require(confirmed?.worker)
        #expect(choice.binding != previous.worker?.binding)
        #expect(choice.model == (replacement == .beforeReview ? "shared" : "gpt-6-sol"))
        #expect(choice.options == nil)
        #expect(previous.worker?.options == ["serviceTier": "fast"])
    }

    @Test func roleSaveCannotConfirmWithdrawnEffort() async throws {
        let peer = CatalogPeer(models, multiple: false)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let account = try #require(host.snapshot?.providers.first)
        await peer.withdrawEffortOnSave()
        do {
            _ = try await ModelDefaults().saving(saved, for: .worker, host: host, target: target, provider: account)
            Issue.record("A withdrawn role effort was confirmed")
        } catch {
            #expect((error as? NativeHostError)?.code == "unconfirmed")
        }
        #expect(await peer.settings.changes == ["settings"])
    }

    @Test func roleModelSaveSurvivesHealthyUsageObservationOnly() async throws {
        let peer = SettingsPeer("connected")
        let host = await settingsHost(peer)
        let target = try #require(host.snapshot?.main?.target)
        let reviewed = try #require(host.snapshot?.providers.first)
        let account = try #require(reviewed.account)
        _ = try await host.refreshUsage(target: target, provider: reviewed.id, account: account, discovery: false)
        let updated = try #require(host.snapshot?.providers.first)
        #expect(updated.usage?.allowed == true && updated != reviewed)
        let choice = ModelChoice(harness: .codex, model: "base", effort: "high")
        let confirmed = try await ModelDefaults().saving(choice, for: .worker, host: host, target: target, provider: reviewed)
        #expect(confirmed.worker == choice)
        #expect(await peer.changes == ["refresh_usage", "settings"])
    }

    @Test func persistentEffortKeepsBothActionTitlesOnOneLineInANarrowPanel() async throws {
        let peer = CatalogPeer(["shared"], multiple: false)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let selection = ModelChoice(harness: .codex, model: "shared", effort: "persistent")
        let editor = ModelEditor(role: .worker, host: host, target: target, defaults: .init(worker: selection)) { _ in }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true), width: 348, height: 306)
        defer { view.close() }
        try await view.wait(for: "advertised Persistent effort") {
            view.widgetElements().contains { $0.id == "models-effort" && $0.value == "Persistent" }
        }
        let font = NSFont.astra(ofSize: 13, weight: .medium)
        for id in ["models-save", "models-cancel"] {
            let button = try #require(view.widgetElements().first { $0.id == id })
            let frame = try #require(button.frame)
            let label = (button.label as NSString).size(withAttributes: [.font: font])
            #expect(frame.width >= label.width + 24)
        }
    }

    @Test func providerOptionsLeaveRoomForModelsAndConfirmation() async throws {
        let peer = CatalogPeer(models, multiple: false, extraControls: 128)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        var confirmed: ModelDefaults?
        let editor = ModelEditor(role: .worker, host: host, target: target, defaults: .init()) { confirmed = $0 }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true), width: 588, height: 400)
        defer { view.close() }
        try await view.clickButton("shared")
        try await view.wait(for: "provider options") {
            view.widgetElements().contains { $0.id == "models-option" && $0.isEnabled }
        }
        try #require(view.widgetElements().first { $0.id == "models-option" }).press()
        try await view.wait(for: "provider option menu") {
            guard let popup = AstraModalMonitor.activePopover(in: view.window) else { return false }
            popup.alphaValue = 0
            popup.ignoresMouseEvents = true
            return true
        }
        // Reach the last option through the real keyboard route even though
        // it is outside the initially materialized menu rows.
        for code: UInt16 in [119, 36] { // End, Return
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            #expect(AstraModalMonitor.route(event))
        }
        try await view.wait(for: "option name menu closed") { !AstraModalMonitor.hasPopover(in: view.window) }
        try await view.selectAstraMenu("models-option-fixture-127", option: "second")
        let controls = view.widgetElements().filter { $0.id.hasPrefix("models-option-") }
        #expect(controls.map(\.id) == ["models-option-fixture-127"])
        try await view.clickButton("Save")
        try await view.wait(for: "preserved model option") { confirmed != nil }
        #expect(confirmed?.worker?.options == ["fixture-127": "second"])
    }

    @Test func largeCatalogReservesFilterAndConfirmation() async throws {
        let peer = CatalogPeer(["shared"] + (0..<120).map { "regional/model-\($0)" }, multiple: true)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let editor = ModelEditor(role: .researcher, host: host, target: target, defaults: .init(researcher: saved)) { _ in }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true), width: 580, height: 530)
        defer { view.close() }
        try await view.wait(for: "oversized catalog") {
            let ids = Set(view.widgetElements().map(\.id))
            return ids.isSuperset(of: ["models-next", "models-save", "models-effort", "models-cancel"]) &&
                view.views(NSTextField.self).contains { $0.isEditable }
        }
        let controls = view.widgetElements()
        try #require(controls.first { $0.id == "models-next" }).press()
        try await view.wait(for: "next page with active previous button") {
            view.widgetElements().contains { $0.id == "models-previous" && $0.isEnabled }
        }
        #expect(!view.widgetElements().contains { $0.id == "models-choice-codex-shared" })
        #expect(view.views(NSScrollView.self).allSatisfy { ($0.documentView?.bounds.height ?? 0) <= $0.contentSize.height + 1 })
        let filter = try #require(view.views(NSTextField.self).first { $0.isEditable })
        try #require(view.window.makeFirstResponder(filter))
        let field = try #require(filter.currentEditor() as? NSTextView)
        field.insertText("model-119", replacementRange: NSRange(location: 0, length: 0))
        try await view.wait(for: "single result from the last page") {
            view.widgetElements().filter { $0.id.hasPrefix("models-choice-") }.map(\.id) ==
                ["models-choice-codex-regional/model-119"]
        }
        try #require(view.widgetElements().first { $0.id == "models-choice-codex-regional/model-119" }).press()
        try await view.wait(for: "selected model does not offer reasoning effort") {
            !view.widgetElements().contains { $0.id == "models-effort" }
        }
        let options = editor.providerOptions
        let expectedIDs: [String] = options.flatMap { provider in
            let prefix = provider.id.rawValue + "-"
            return provider.models.map { prefix + $0 }
        }
        let sizes: [CGSize] = [.init(width: 780, height: 540), .init(width: 540, height: 346), .init(width: 320, height: 208)]
        for size in sizes {
            let layout = ModelCatalogLayout(options: options, search: "", preferred: size)
            let pages = layout.pages(in: size)
            #expect(pages.count > 1)
            let ids: [String] = pages.flatMap { $0 }.flatMap { row in
                let prefix = row.provider.rawValue + "-"
                return row.items.map { prefix + $0.id }
            }
            #expect(ids == expectedIDs)
            let search = ModelCatalogLayout(options: options, search: "model-119", preferred: size)
            let filtered = search.pages(in: size)
            #expect(filtered.count == 1 && filtered.first?.first?.items.map(\.id) == ["regional/model-119"])
        }
        #expect(await peer.settings.changes.isEmpty)
    }
}
