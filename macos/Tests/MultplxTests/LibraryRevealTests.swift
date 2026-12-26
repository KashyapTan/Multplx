import SwiftUI
import Testing
@testable import Multplx

extension ExtensionSettingsTests {
    @Test(arguments: [true, false])
    func libraryRevealFollowsProviderIdentityAndYieldsToNewSearch(plugin: Bool) async throws {
        let name = "project-check"
        let target = "provider-copy"
        let offset = 4 * LibraryResults.pageSize + 3
        func row(_ id: String, _ name: String, provider: String? = nil) -> [String: Any] {
            var value: [String: Any] = [
                "id": id, "revision": "revision-" + id, "name": name, "source": provider ?? "codex",
                "kind": "skill", "summary": "", "detail": "", "warnings": [], "conflicts": [],
                "incompatible": [String: String](), "disabled": false, "manual": false, "environment": [],
                "imported": false, "changed": false, "providers": [], "roles": [], "enabled": false, "saved_enabled": false
            ]
            if let provider {
                value["native"] = ["provider": provider, "authenticated": true, "enabled": true, "accessible": true,
                                   "installed": true, "selectable": false, "restricted": false, "partial": false] as [String: Any]
            }
            return value
        }
        func page(_ items: [[String: Any]], cursor: String? = nil) throws -> ExtensionSettingsPeer.Response {
            var value: [String: Any] = ["items": items, "warnings": []]
            value["native_cursor"] = cursor
            let data = try JSONSerialization.data(withJSONObject: value)
            return .catalog(String(decoding: data, as: UTF8.self))
        }

        var local = row("file-copy", name)
        if plugin { local["plugin"] = "Workspace checks" }
        local["blocked"] = "Only available through the provider."
        let drafts = (0..<32).map { row("file-\($0)", "draft-\($0)") }
        let similar = (0..<offset).map { row("tool-\($0)", "\(name)-\($0)", provider: "codex") }
        let peer = ExtensionSettingsPeer([
            try page([local] + drafts),
            try page([row("other-account", name, provider: "claude")] + similar, cursor: "next"),
            try page([row(target, name, provider: "codex"), row("guide", "project-guide", provider: "codex")])
        ])
        let host = await peer.connect()
        let domain = "LibraryReveal." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.customize(.init(destinations: ["codex"], recipients: ["reviewer"]))
        let selected = model.selected
        try #require(selected.count == drafts.count)
        model.source = "codex"
        model.filters = LibraryFilters(origin: .files)
        model.query = name
        let file = try #require(model.pageItems.first)
        try #require(file.providerPluginOnly == plugin && model.nativeMatch(for: file) == nil)
        let view = HostedView(LibraryRow(workspace: workspace, model: model, item: file, scope: "Workspace", rescan: {})
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults).astraPanel(), width: 700, height: 320)
        defer { view.close() }

        await model.refreshNative(host: host)
        try await view.pressWidget(plugin ? "View provider entry" : "View \(name) in Codex")
        try await view.wait(for: "exact provider copy on a later page") {
            !model.searching && model.anchor == target
        }
        #expect(model.query == name && model.source.isEmpty)
        #expect(model.filters == LibraryFilters(provider: "codex", type: "Skill", origin: .native))
        #expect(model.page == offset / LibraryResults.pageSize)
        let expectedPage = ((offset - 3)..<offset).map { "tool-\($0)" } + [target]
        #expect(model.pageItems.map(\.id) == expectedPage)
        #expect(model.expanded == [target] && model.selected == selected)

        // Both queries match the target. A late reveal must not move the
        // broader search away from its first page even though the ID exists.
        let match = try #require(model.nativeMatch(for: file))
        // Return to the file view before requesting the same provider again.
        // An unchanged query and filters intentionally reuse the existing results.
        model.filters = LibraryFilters(origin: .files)
        await model.waitForResults()
        try #require(model.pageItems.first?.id == file.id)
        model.reveal(match)
        try #require(model.searching)
        model.query = "project"
        await model.waitForResults()
        await Task.yield()
        #expect(model.visible.last?.id == "guide")
        #expect(model.page == 0 && model.anchor == nil && model.pageItems.first?.id == "tool-0")
        #expect(model.selected == selected && model.held.isEmpty)
        #expect(await peer.kinds == ["library_scan", "library_list", "native_page"])
    }
}
