import SwiftUI
import Testing
@testable import Multplx

/// Intercept selected settings operations on an otherwise connected synthetic workspace.
private actor ReviewPeer: NativeHostTransport {
    let workspace = SettingsPeer("connected")
    private(set) var operations: [String] = []
    private var offline = false

    func disconnect() { offline = true }
    func reconnect() { offline = false }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        if offline { throw NativeHostError.disconnected }
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard request["op"] as? String == "settings", let action = request["action"] as? [String: Any],
              let kind = action["kind"] as? String else {
            return try await workspace.exchange(data, id: id, observe: observe)
        }
        operations.append(kind)
        var reply: [String: Any] = ["id": id, "v": 1]
        switch kind {
        case "models" where operations.count == 1:
            reply["type"] = "error"
            reply["code"] = "unavailable"
            reply["message"] = "private-account"
        case "legacy_status":
            // The status belongs to someone else's archive and must never unlock rollback.
            reply["type"] = "settings"
            reply["value"] = ["digest": String(repeating: "b", count: 64), "status": "archived",
                              "message": "Wrong archive"]
        case "rollback_legacy":
            reply["type"] = "receipt"
            reply["status"] = "pending"
            reply["cursor"] = 1
            reply["message"] = "Rollback is awaiting verification."
        default: return try await workspace.exchange(data, id: id, observe: observe)
        }
        return try JSONSerialization.data(withJSONObject: reply)
    }

    @MainActor func connectedHost() async -> NativeHostStore {
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: self)
        await host.refresh()
        return host
    }
}

@MainActor
@Suite(.serialized)
struct SettingsSurfaceTests {
    @Test func compactSettingsHaveDistinctArtworkAndStableNavigation() throws {
        let sections = SetupSection.navigation
        #expect(Set(sections.map(\.icon)).count == sections.count)
        #expect(Set(sections.map(\.identifier)).count == sections.count)
        #expect(SetupSection.workspace.identifier == "settings-panels-top-left")
        #expect(SetupSection.appearance.identifier == "settings-messages-square")
        #expect(SetupSection.projects.identifier == "settings-folders")
        #expect(SetupSection.library.identifier == "settings-library")
        #expect(SetupSection.library.label == "Tool library")
        let roles = ModelRole.allCases.map(\.settingsIcon)
        #expect(Set(roles).count == roles.count)
        for name in roles + sections.map(\.icon) {
            _ = try #require(AstraResources.image("Icons/\(name).svg"))
        }
    }

    private func models(_ host: NativeHostStore, connections: ProviderConnections) -> HostedView<some View> {
        connections.bind(host: host)
        return HostedView(ModelsPane(host: host, connections: connections).buttonStyle(AstraButtonStyle())
            .environment(\.accessibilityEnabled, true),
                          width: 1080, height: 760)
    }

    @Test(arguments: [false, true])
    func modelsShareWorkspaceFailuresAcrossProviderRows(previouslyConnected: Bool) async throws {
        let peer = ReviewPeer()
        if !previouslyConnected { await peer.disconnect() }
        let host = await peer.connectedHost()
        await peer.disconnect()
        let connections = ProviderConnections()
        connections.bind(host: host)
        let view = HostedView(ModelsPane(host: host, connections: connections)
            .environment(\.accessibilityEnabled, true), width: 620, height: 720)
        defer { view.close() }
        try await view.wait(for: "workspace warning and available refresh") {
            view.displayedText(NativeHostError.disconnected.message) != nil &&
                view.widgetElements().contains { $0.id == "models-refresh" && $0.isEnabled }
        }
        let elements = view.widgetElements()
        let recovery = elements.filter { $0.id == "provider-check-again" }
        try #require(recovery.count == 1)
        let check = try #require(recovery.first)
        #expect(check.role == .button && check.label == "Check again" && check.isEnabled)
        #expect(elements.allSatisfy { $0.id != "provider-open-login" && $0.id != "provider-choose-existing" })
        await peer.reconnect()
        try check.press()
        try await view.wait(for: "provider recovery") {
            host.hasLiveSnapshot && host.problem == nil && view.displayedText(NativeHostError.disconnected.message) == nil
        }
        #expect(await peer.workspace.changes.isEmpty)
    }

    @Test func modelsRefreshReplacesTheFriendlyFailureWithoutLeakingDetails() async throws {
        let peer = ReviewPeer()
        let host = await peer.connectedHost()
        let view = models(host, connections: ProviderConnections())
        defer { view.close() }
        let failure = "Couldn’t load model defaults. Check again to retry."
        try await view.wait(for: "model read failure") { view.displayedText(failure) != nil }
        #expect(view.displayedText { $0.contains("private-account") } == nil)
        try await view.clickButton("Check again")
        try await view.wait(for: "refreshed model list") { view.displayedText(failure) == nil }
        #expect(await peer.operations == ["models", "models"])
        #expect(await peer.workspace.changes.isEmpty)
    }

    @Test func missingProviderRequiresConsentBeforeAnyDownloadOrSignIn() async throws {
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true)
        let host = await settingsHost(peer)
        var prompts = 0
        let connections = ProviderConnections(open: { url in
            #expect(url == ChatHarness.codex.installGuide)
            prompts += 1
            return true
        })
        let view = models(host, connections: connections)
        defer { view.close() }
        try await view.wait(for: "providers") { connections.setup.primary != nil && !view.views(NSScrollView.self).isEmpty }
        let guide = try #require(connections.setup.primary)
        #expect(guide.action == .guide)
        try await view.clickButton(guide.title)
        try await view.wait(for: "declined consent") { prompts == 1 && connections.active == nil }
        #expect(await peer.changes.isEmpty)
        #expect(connections.status(.codex) == .missing)
    }

    @Test func verifyChecksUsageWithoutChangingAccounts() async throws {
        let peer = SettingsPeer("connected")
        let host = await settingsHost(peer)
        let connections = ProviderConnections()
        let view = models(host, connections: connections)
        defer { view.close() }
        try await view.wait(for: "connected provider") { !view.views(NSScrollView.self).isEmpty }
        let account = try #require(view.widgetElements().first { $0.id == "models-details-codex" })
        #expect(account.value.contains("Connected"))
        #expect(!account.value.contains("Plan") && !account.value.contains("@"))
        #expect(!view.widgetElements().contains { $0.id == "models-provider-codex" })
        try await view.clickButton("Codex account details")
        try await view.clickButton("Verify Codex")
        try await view.wait(for: "verified usage") { host.snapshot?.providers.first?.usage?.primary == 40 }
        #expect(await peer.changes == ["refresh_usage"])
        #expect(connections.status(.codex) == .connected)
        #expect(connections.reviewSignOut()?.display == "te…@ex… · Workspace Acme… · Plan Plus")
    }

    @Test func currentModelEditorSavesTheConfirmedModelOnly() async throws {
        let peer = SettingsPeer("connected")
        let host = await settingsHost(peer)
        let target = try #require(host.snapshot?.main?.target)
        var confirmation: ModelDefaults?
        let editor = ModelEditor(role: .current, host: host, target: target, defaults: ModelDefaults()) { confirmation = $0 }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "verified models grouped by provider") {
            view.widgetElements().contains { $0.id == "models-choice-codex-base" } &&
                view.widgetElements().contains { $0.id == "models-choice-codex-custom/v2" }
        }
        #expect(!view.widgetElements().contains { $0.id == "models-automatic" })
        try await view.clickButton("Save")
        try await view.wait(for: "confirmed selection") { confirmation != nil }
        #expect(confirmation == ModelDefaults())
        #expect(await peer.changes == ["set_model"])
        #expect(host.snapshot?.main?.requestedModel == "base")
    }

    @Test func roleEditorDisplaysAConflictInsteadOfOverwritingNewerDefaults() async throws {
        let peer = SettingsPeer("connected")
        let host = await settingsHost(peer)
        let target = try #require(host.snapshot?.main?.target)
        let reviewed = ModelDefaults(worker: ModelChoice(harness: .codex, model: "base", effort: "high"))
        let editor = ModelEditor(role: .worker, host: host, target: target, defaults: reviewed) { _ in
            Issue.record("Unconfirmed defaults accepted")
        }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "effort menu and inherited choice") {
            view.widgetElements().contains { $0.id == "models-effort" } &&
                view.widgetElements().contains { $0.id == "models-automatic" }
        }
        try await view.clickButton("Save")
        try await view.wait(for: "visible conflict") { view.displayedText("Settings changed.") != nil }
        #expect(await peer.changes.isEmpty)
    }

    @Test func archiveLookupRejectsAResponseForAnotherArchive() async throws {
        let peer = ReviewPeer()
        let host = await peer.connectedHost()
        let pane = LegacySettings(host: host)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .transaction { $0.animation = nil }
        let view = HostedView(pane)
        defer { view.close() }
        view.window.displayIfNeeded()
        await Task.yield()
        try view.click(CGPoint(x: 12, y: view.host.bounds.maxY - 13))
        try await view.wait(for: "archive ID field") { view.views(NSTextField.self).contains { $0.isEditable } }
        let field = try #require(view.views(NSTextField.self).first { $0.isEditable })
        try #require(view.window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(String(repeating: "a", count: 64), replacementRange: NSRange(location: 0, length: 0))
        view.window.makeFirstResponder(view.host)
        try await view.wait(for: "archive ID committed") {
            view.host.layoutSubtreeIfNeeded()
            return field.stringValue.count == 64 && field.convert(field.bounds, to: view.host).maxY <= view.host.bounds.maxY + 1
        }
        // The Check archive button shares the trailing end of the field's row.
        let row = field.convert(field.bounds, to: view.host)
        try view.click(CGPoint(x: (row.maxX + view.host.bounds.maxX) / 2, y: row.midY))
        try await view.wait(for: "archive verification error") {
            view.displayedText(NativeHostError.invalidFrame.message + " Check archive status before trying again.") != nil
        }
        #expect(await peer.operations == ["legacy_status"])
    }

    @Test func recoveryNeverRetriesUnconfirmedRollback() async throws {
        let peer = ReviewPeer()
        let host = await peer.connectedHost()
        let action = LegacyAction(kind: "rollback_legacy", digest: String(repeating: "a", count: 64))
        do {
            _ = try await action.perform(host, target: host.snapshot?.main?.target)
            Issue.record("Pending rollback reported as completed")
        } catch {
            #expect((error as? NativeHostError)?.code == "pending")
        }
        #expect(await peer.operations == ["rollback_legacy"])
    }

    @Test func notificationSwitchRespectsDenialAndPersistsOnlyAuthorizedChanges() async throws {
        let suite = "SettingsSurfaceTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var attempts = 0
        let delivery = Notices.Delivery(available: true, authorize: {
            attempts += 1
            return attempts == 2
        }, add: { _ in Issue.record("Unexpected delivery") }, remove: { _ in })
        let notices = Notices(defaults: defaults, delivery: delivery)
        let view = HostedView(NotificationOptions(notices: notices).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func desktopToggle() -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "notification-preference" }
        }
        try await view.wait(for: "notification switch") { desktopToggle()?.frame != nil }
        func toggle() throws {
            let rect = view.host.convert(view.window.convertFromScreen(try #require(desktopToggle()?.frame)), from: nil)
            try view.click(CGPoint(x: rect.midX, y: rect.midY))
        }
        try toggle()
        try await view.wait(for: "permission denied") { notices.issue != nil }
        #expect(notices.issue == "Allow Multplx in System Settings → Notifications.")
        #expect(!Notices(defaults: defaults, delivery: delivery).enabled)
        try toggle()
        try await view.wait(for: "permission granted") { notices.enabled }
        #expect(notices.issue == nil)
        #expect(Notices(defaults: defaults, delivery: delivery).enabled)
        try toggle()
        try await view.wait(for: "notifications disabled") { !notices.enabled }
        #expect(!Notices(defaults: defaults, delivery: delivery).enabled)
        #expect(attempts == 2)
    }
}
