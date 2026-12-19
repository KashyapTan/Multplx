import SwiftUI
import Testing
@testable import Multplx

private func libraryRow(_ name: String, source: String = "codex", kind: String = "skill",
                        imported: Bool = false, enabled: Bool = false, changed: Bool = false,
                        disabled: Bool = false, blocked: String? = nil, serviceAuth: String? = nil,
                        incompatible: [String: String] = [:], environment: [String] = []) -> [String: Any] {
    var row: [String: Any] = [
        "id": source + name, "revision": "revision-" + name, "name": name, "source": source,
        "kind": kind, "summary": "Synthetic", "detail": "Local fixture", "warnings": [],
        "conflicts": name == "same" ? ["codexsame", "sharedsame"] : [],
        "incompatible": incompatible, "disabled": disabled, "manual": false, "environment": environment,
        "imported": imported, "changed": changed, "providers": imported ? ["codex"] : [],
        "roles": imported ? ["reviewer"] : [], "enabled": enabled && !changed, "saved_enabled": enabled
    ]
    row["blocked"] = blocked
    row["service_auth"] = serviceAuth
    return row
}

private func libraryScan(_ rows: [[String: Any]]) throws -> ExtensionSettingsPeer.Response {
    let data = try JSONSerialization.data(withJSONObject: ["items": rows, "warnings": []])
    return .catalog(String(decoding: data, as: UTF8.self))
}

extension ExtensionSettingsTests {
    @Test func librarySelectsVisibleCompatibleItemsAndRequiresExplicitServiceConsent() async throws {
        let scan = try libraryScan([
            libraryRow("query", kind: "mcp", incompatible: ["cursor": "Unavailable"], environment: ["QUERY_KEY"]),
            libraryRow("disabled", disabled: true),
            libraryRow("unsafe", blocked: "Unsupported"),
            libraryRow("other", source: "claude"),
            libraryRow("saved", imported: true)
        ])
        let peer = ExtensionSettingsPeer([scan, .saved, scan])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host, project: "fixture")
        #expect(model.visible.count == 5 && model.selected.isEmpty)
        #expect(model.visible.map(\.status) == ["Available", "Disabled at source", "Unsupported", "Available", "Off"])
        model.source = "codex"
        model.query = "QUERY"
        #expect(model.visible.map(\.name) == ["query"])
        model.query = ""
        model.selectCompatible()
        #expect(model.selected.count == 2 && model.review.first?.choice.providers == ["codex", "claude"])
        #expect(model.review.last?.choice.enabled == false)
        let server = try #require(model.visible.first)
        model.customize(LibraryAudience(destinations: ["claude"], recipients: ["reviewer"]), item: server)
        model.beginReview()
        #expect(model.reviewing && !model.canApply)
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan"])
        model.approvals.insert(server.id)
        #expect(model.canApply)
        model.back()
        model.beginReview()
        #expect(!model.canApply)
        model.approvals.insert(server.id)
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan", "library_apply", "library_scan"])
        #expect(model.result == "Saved 2 items.")
        let calls = await peer.calls
        for call in calls { #expect(try extensionAction(call)["project_id"] as? String == "fixture") }
        let action = try extensionAction(calls[1])
        let choices = try #require(action["choices"] as? [[String: Any]])
        #expect(choices[0]["providers"] as? [String] == ["claude"])
        #expect(choices[0]["roles"] as? [String] == ["reviewer"])
        #expect(choices[0]["approve_environment"] as? Bool == true)
        #expect(choices[1]["enabled"] as? Bool == false)
        #expect(choices[1]["approve_environment"] as? Bool == false)
        #expect(!String(decoding: calls[1], as: UTF8.self).contains("QUERY_KEY"))
    }

    @Test func libraryReviewsAndRemovesChangedItemsWithoutReenabling() async throws {
        let changed = try libraryScan([libraryRow("old", imported: true, enabled: true, changed: true)])
        let disabled = try libraryScan([libraryRow("old", imported: true)])
        let peer = ExtensionSettingsPeer([changed, .saved, disabled, .saved, try libraryScan([])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let original = try #require(model.visible.first)
        #expect(original.status == "Review changes" && !original.active)
        await model.disable(original, host: host)
        let copy = try #require(model.visible.first)
        #expect(!copy.active)
        model.select(copy, true)
        model.beginReview()
        #expect(model.review.first?.choice.roles == ["reviewer"])
        #expect(model.review.first?.choice.providers == ["codex"])
        #expect(model.review.first?.choice.enabled == true)
        model.back(clear: true)
        model.removing = copy
        await model.remove(host: host)
        #expect(model.visible.isEmpty)
        #expect(await peer.kinds == ["library_scan", "library_apply", "library_scan", "library_remove", "library_scan"])
        let calls = await peer.calls
        let disable = try extensionAction(calls[1])
        let choices = try #require(disable["choices"] as? [[String: Any]])
        #expect(choices.first?["enabled"] as? Bool == false)
        #expect(try extensionAction(calls[3])["revision"] as? String == copy.revision)
    }

    @Test func libraryRequiresValidDestinationsAndFreshWorkspace() async throws {
        let scan = try libraryScan([libraryRow("same"), libraryRow("same", source: "shared")])
        let peer = ExtensionSettingsPeer([scan])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectCompatible()
        model.beginReview()
        #expect(model.issue != nil && !model.reviewing)
        let first = try #require(model.visible.first)
        model.customize(LibraryAudience(destinations: [], recipients: ["reviewer"]), item: first)
        #expect(model.issue != nil)
        model.customize(LibraryAudience(destinations: ["codex"], recipients: ["reviewer"]))
        model.customize(LibraryAudience(destinations: ["cursor"], recipients: ["researcher"]), item: first)
        model.beginReview()
        #expect(model.canApply)
        await peer.advance()
        await host.refresh()
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryKeepsOnlySameScopeUnchangedSelectionsOnRescan() async throws {
        let service = libraryRow("service", kind: "mcp", environment: ["KEY"])
        var skill = libraryRow("skill")
        let scan = try libraryScan([service, skill])
        skill["revision"] = "new"
        let changed = try libraryScan([service, skill])
        let peer = ExtensionSettingsPeer([scan, changed, changed])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectCompatible()
        model.customize(LibraryAudience(destinations: ["cursor"], recipients: ["reviewer"]))
        model.beginReview()
        model.approvals.insert("codexservice")
        #expect(model.canApply)
        await peer.advance()
        await host.refresh()
        await model.scan(host: host)
        #expect(model.selected.count == 1 && model.approvals.isEmpty && !model.reviewing)
        #expect(model.review.first?.choice.providers == ["cursor"])
        model.beginReview()
        #expect(!model.canApply)
        await model.scan(host: host, project: "other")
        #expect(model.selected.isEmpty)
        #expect(await peer.kinds == ["library_scan", "library_scan", "library_scan"])
    }

    @Test func libraryRequiresRescanAfterUnconfirmedChangesAndHidesTransportDetails() async throws {
        let scan = try libraryScan([libraryRow("one"), libraryRow("auth", kind: "mcp", imported: true,
                                                                 enabled: true, serviceAuth: "required")])
        let peer = ExtensionSettingsPeer([scan, .uncertain, scan, .rejected, .lost])
        let host = await peer.connect()
        let model = LibraryModel()
        for _ in 0..<2 {
            await model.scan(host: host)
            #expect(model.visible.last?.status == "Needs sign-in")
            model.selectCompatible()
            model.beginReview()
            await model.apply(host: host)
            #expect(model.error?.contains("Rescan") == true)
            #expect(model.catalog == nil && model.target == nil && !model.reviewing)
        }
        await model.scan(host: host)
        #expect(model.error?.contains("fixture-secret") == false)
        #expect(model.catalog == nil)
    }
}

extension ExtensionSettingsTests {
    @Test func librarySelectionDisclosesIndividualAccessWithoutChangingIt() async throws {
        let peer = ExtensionSettingsPeer([try libraryScan([libraryRow("team-docs", kind: "mcp")])])
        let host = await peer.connect()
        let domain = "LibraryAccess." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        await model.scan(host: host)
        let item = try #require(model.visible.first)
        model.select(item, true)
        let view = HostedView(LibraryRow(workspace: workspace, model: model, item: item, scope: "Workspace", rescan: {})
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults).astraPanel(), width: 320, height: 300)
        defer { view.close() }
        // AppKit exposes the popup cells as named AXMenuButtons without the
        // SwiftUI identifier. Exercise the same enabled targets VoiceOver sees.
        func visibleControls() -> [String] {
            view.widgetElements().filter { $0.role == .menuButton && $0.isEnabled }.map(\.label).sorted()
        }
        let menus = ["Destinations", "Roles"]
        let summary = "All 3 providers · All roles"
        try await view.wait(for: "access summary") { view.widgetElements().contains { $0.label == summary } }
        #expect(visibleControls().isEmpty)
        try await view.pressWidget(summary)
        try await view.wait(for: "expanded access summary") {
            view.widgetElements().contains { $0.label == summary && $0.value == "Expanded" }
        }
        try await captureLayout(view.host, name: "library-access-320")
        try await view.wait(for: "individual access controls") { visibleControls() == menus }
        let popups = view.views(NSPopUpButton.self)
        #expect(popups.count == menus.count)
        for popup in popups {
            let frame = popup.convert(popup.bounds, to: view.host)
            #expect(!frame.isEmpty && view.host.bounds.contains(frame))
            let point = view.host.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            let hit = view.host.accessibilityHitTest(view.window.convertPoint(toScreen: point)) as AnyObject
            #expect(hit.accessibilityRole?() == .menuButton)
            #expect(hit.isAccessibilityEnabled?() == true)
            #expect(hit.accessibilityLabel?() == popup.accessibilityLabel())
        }
        let access = LibraryAudience(destinations: ["codex"], recipients: ["reviewer"])
        model.customize(access, item: item)
        try await view.pressWidget("Codex · Reviewer")
        try await view.wait(for: "collapsed access controls") {
            view.widgetElements().contains { $0.label == "Codex · Reviewer" && $0.value == "Collapsed" }
                && visibleControls().isEmpty
        }
        #expect(model.selected[item.id] == access)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryLayout() async throws {
        var service = libraryRow("team-docs", source: "claude", kind: "mcp")
        service["summary"] = "HTTPS server"
        service["detail"] = "docs.example.org"
        var skill = libraryRow("release-notes", source: "cursor")
        skill["summary"] = "Draft release notes from a change list."
        skill["detail"] = "Includes 2 supporting files."
        let scan = try libraryScan([
            libraryRow("design-review", imported: true, enabled: true),
            service, skill,
            libraryRow("project-audit", source: "shared", disabled: true, blocked: "Enable this skill at the source and rescan."),
            libraryRow("calendar", kind: "mcp", blocked: "Remove inline credentials and use an environment variable.")
        ])
        for width in [340, 720] {
            let peer = ExtensionSettingsPeer([scan])
            let host = await peer.connect()
            let domain = "LibraryLayout." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: domain))
            defer {
                defaults.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: host.home)
            }
            let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
            await host.refresh()
            let model = LibraryModel()
            let view = HostedView(LibrarySettings(workspace: workspace, model: model)
                .environment(\.accessibilityEnabled, true).buttonStyle(AstraButtonStyle())
                .padding(16).font(.system(size: 14)).astraPanel().tint(.primary).defaultAppStorage(defaults),
                width: CGFloat(width), height: 680)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: .darkAqua)
            try await view.wait(for: "local tools") { model.visible.count == 5 }
            try await captureLayout(view.host, name: "library-\(width)")
            model.selectCompatible()
            #expect(model.selected.count == 2)
            try await captureLayout(view.host, name: "selection-\(width)")
            model.beginReview()
            #expect(model.canApply)
            #expect(model.commonAccess?.accessSummary == "All 3 providers · All roles")
            #expect(model.serverPermissions?.contains("Local commands") == false)
            try await captureLayout(view.host, name: "review-\(width)")
            #expect(await peer.kinds == ["library_scan"])
            let invitation = HostedView(LibraryInvitation(workspace: workspace).padding().astraPanel(),
                                        width: CGFloat(width), height: 112)
            defer { invitation.close() }
            invitation.window.appearance = NSAppearance(named: .darkAqua)
            try await captureLayout(invitation.host, name: "invite-\(width)")
        }
    }
}
