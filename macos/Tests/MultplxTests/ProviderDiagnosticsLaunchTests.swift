import SwiftUI
import Testing
@testable import HostBridge
@testable import Multplx

@MainActor @Suite(.serialized)
struct ProviderDiagnosticsLaunchTests {
    private let endpoint = "https://proxy.invalid:8080"
    private let disclosure = "Advanced launch settings"

    @Test func savedOverridesRequireReviewAndResetIndependently() async throws {
        let suite = "ProviderDiagnosticsLaunchTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("/fixture/sample-profile", forKey: "cursor")
        defaults.set("/fixture/other-profile", forKey: "codex")
        func saved(_ key: String) -> Any? { defaults.persistentDomain(forName: suite)?[key] }
        func savedProxy() -> [String: String]? { saved("proxy") as? [String: String] }
        let preferences = DiagnosticLaunchSettings.Preferences(
            inherited: { _ in (false, false, false) },
            read: { provider in
                let profile = (saved(provider) as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
                return (profile, savedProxy()?["endpoint"] ?? "", savedProxy()?["bypass"] ?? "")
            },
            saveProfile: { url, provider in
                #expect(url == nil)
                defaults.removeObject(forKey: provider)
            },
            saveProxy: { endpoint, bypass in
                if endpoint.isEmpty && bypass.isEmpty { defaults.removeObject(forKey: "proxy") }
                else { defaults.set(try NativeEnvironment.proxyValues(endpoint, bypass), forKey: "proxy") }
            })
        let view = HostedView(DiagnosticLaunchSettings(provider: .cursor, preferences: preferences)
            .environment(\.accessibilityEnabled, true), width: 700, height: 560)
        defer { view.close() }
        view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))

        func button(_ label: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.role == .button && $0.label == label }
        }
        func shows(_ fragment: String) -> Bool {
            view.widgetElements().contains { $0.value.contains(fragment) || $0.label.contains(fragment) }
        }
        func enter(_ text: String, in placeholder: String) throws {
            let field = try #require(view.views(NSTextField.self).first { $0.placeholderString == placeholder })
            field.stringValue = text
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        func review(_ action: String, title: String, beforeApplying: () -> Void) async throws {
            try await view.pressWidget(action)
            try await view.wait(for: title) { view.window.attachedSheet?.defaultButtonCell != nil }
            let sheet = try #require(view.window.attachedSheet)
            sheet.ignoresMouseEvents = true
            sheet.alphaValue = 0
            func containsTitle(_ node: NSView) -> Bool {
                if let field = node as? NSTextField, field.stringValue == title { return true }
                return node.subviews.contains(where: containsTitle)
            }
            let content = try #require(sheet.contentView)
            #expect(containsTitle(content))
            let confirm = try #require(sheet.defaultButtonCell)
            try #require(confirm.title == "Apply after restart")
            beforeApplying()
            confirm.performClick(nil)
            try await view.wait(for: "review dismissed") { view.window.attachedSheet == nil }
        }

        try await view.wait(for: disclosure) { button(disclosure)?.value == "Collapsed" }
        #expect(button("Reset folder") == nil)
        try await view.pressWidget(disclosure)
        try await view.wait(for: "saved profile") { button("Reset folder")?.isEnabled == true }
        #expect(button("Save proxy")?.isEnabled == false)
        #expect(button("Reset proxy") == nil)

        try enter("https://proxy.invalid:8080?query", in: "https://host:port")
        try await view.wait(for: "input warning") { shows("omit credentials and query strings") }
        #expect(button("Save proxy")?.isEnabled == false)
        try enter(endpoint + "/path", in: "https://host:port")
        try await view.wait(for: "review enabled") { button("Save proxy")?.isEnabled == true }
        try await review("Save proxy", title: "Use this shared proxy?") { #expect(savedProxy() == nil) }
        try await view.wait(for: "invalid proxy") { shows("Check the proxy address and bypass list") }
        #expect(savedProxy() == nil)
        #expect(button("Save proxy")?.isEnabled == false)

        try enter(endpoint, in: "https://host:port")
        try enter("localhost, .example.invalid", in: "Comma-separated hosts, domains or IP addresses")
        try await view.wait(for: "corrected input") { button("Save proxy")?.isEnabled == true }
        try await review("Save proxy", title: "Use this shared proxy?") { #expect(savedProxy() == nil) }
        try await view.wait(for: "saved proxy") { button("Reset proxy") != nil && shows("Restart Multplx") }
        #expect(savedProxy() == ["endpoint": endpoint, "bypass": "localhost,.example.invalid"])
        try await review("Reset folder", title: "Reset profile folder?") {
            #expect((saved("cursor") as? String) == "/fixture/sample-profile")
        }
        try await view.wait(for: "profile cleared") { button("Reset folder") == nil }
        #expect((saved("cursor") as? String) == nil)
        #expect((saved("codex") as? String) == "/fixture/other-profile")
        try await review("Reset proxy", title: "Reset the shared proxy?") {
            #expect(savedProxy()?["endpoint"] == endpoint)
        }
        try await view.wait(for: "proxy cleared") { button("Reset proxy") == nil }
        #expect(savedProxy() == nil)
        #expect(button("Save proxy")?.isEnabled == false)
    }

    @Test(arguments: [true, false])
    func inheritedSettingsProtectTheControls(proxy: Bool) async throws {
        let preferences = DiagnosticLaunchSettings.Preferences(
            inherited: { _ in (true, proxy, true) }, read: { _ in (nil, "", "") },
            saveProfile: { _, _ in Issue.record("Unexpected profile change") },
            saveProxy: { _, _ in Issue.record("Unexpected proxy change") })
        let view = HostedView(DiagnosticLaunchSettings(provider: .cursor, preferences: preferences)
            .environment(\.accessibilityEnabled, true), width: 700, height: 560)
        defer { view.close() }
        try await view.pressWidget(disclosure)
        let message = "The launch environment specifies " + (proxy ? "a proxy." : "the bypass list.")
        try await view.wait(for: message) { view.widgetElements().contains { $0.label == message || $0.value == message } }
        let buttons = view.widgetElements().filter { $0.role == .button }
        #expect(buttons.first { $0.label == "Choose profile folder…" }?.isEnabled == false)
        #expect(buttons.contains { $0.label == "Save proxy" } == !proxy)
        let fields = view.views(NSTextField.self).filter(\.isEditable)
        #expect(fields.count == (proxy ? 0 : 1))
    }
}

extension ProviderDiagnosticsLaunchTests {
    @Test func sharedProxyUpdatesCleanPanelsAndProtectsDraftsAndReviews() async throws {
        let suite = "SharedProxyTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func saved() -> String { defaults.persistentDomain(forName: suite)?["proxy"] as? String ?? "" }
        defaults.set(endpoint, forKey: "proxy")
        let preferences = DiagnosticLaunchSettings.Preferences(
            inherited: { _ in (false, false, false) }, read: { _ in (nil, saved(), "") },
            saveProfile: { _, _ in Issue.record("Unexpected profile change") },
            saveProxy: { url, _ in defaults.set(url, forKey: "proxy") })
        let first = HostedView(DiagnosticLaunchSettings(provider: .codex, preferences: preferences)
            .environment(\.accessibilityEnabled, true))
        let second = HostedView(DiagnosticLaunchSettings(provider: .cursor, preferences: preferences)
            .environment(\.accessibilityEnabled, true))
        defer { first.close(); second.close() }
        for view in [first, second] {
            view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))
            try await view.pressWidget(disclosure)
            try await view.wait(for: "shared proxy") { view.proxyField?.stringValue == endpoint }
        }
        let next = "https://next.invalid:8080"
        try first.editProxy(next)
        try await first.confirmProxy()
        #expect(saved() == next)
        try await second.wait(for: "updated proxy without reopening") { second.proxyField?.stringValue == next }

        let draft = "https://draft.invalid:8080"
        try second.editProxy(draft)
        try await second.pressWidget("Save proxy")
        try await second.wait(for: "review of draft") { second.window.attachedSheet?.defaultButtonCell != nil }
        try first.editProxy(endpoint)
        try await first.confirmProxy()
        #expect(saved() == endpoint)
        try await second.confirmProxy(openReview: false)
        #expect(saved() == endpoint)
        #expect(second.proxyField?.stringValue == draft)
        try await second.wait(for: "shared change warning") {
            second.widgetElements().contains { $0.label.contains("shared proxy changed") || $0.value.contains("shared proxy changed") }
        }
        try await second.confirmProxy()
        #expect(saved() == draft)
        try await first.wait(for: "reviewed draft") { first.proxyField?.stringValue == draft }
    }
}

private extension HostedView {
    var proxyField: NSTextField? { views(NSTextField.self).first { $0.placeholderString == "https://host:port" } }

    func editProxy(_ value: String) throws {
        let field = try #require(proxyField)
        field.stringValue = value
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    func confirmProxy(openReview: Bool = true) async throws {
        if openReview { try await pressWidget("Save proxy") }
        try await wait(for: "proxy review") { window.attachedSheet?.defaultButtonCell != nil }
        let sheet = try #require(window.attachedSheet)
        sheet.ignoresMouseEvents = true
        sheet.alphaValue = 0
        let confirm = try #require(sheet.defaultButtonCell)
        try #require(confirm.title == "Apply after restart")
        confirm.performClick(nil)
        try await wait(for: "review dismissed") { window.attachedSheet == nil }
    }
}
