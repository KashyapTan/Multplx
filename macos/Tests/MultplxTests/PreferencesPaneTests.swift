import Foundation
import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor
struct PreferencesPaneTests {
    @Test(arguments: [ColorScheme.light, .dark])
    func cardsKeepTheirTrailingInsetWhenTheScrollTrackAppears(scheme: ColorScheme) async throws {
        let domain = "PreferencesPane." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let workspace = Workspace(demo: true, welcomeDefaults: defaults)
        let page = UserPreferencesSettings(workspace: workspace, restoreStatusItem: { "" },
                                           statusItemResult: .constant(nil), backgroundIssue: .constant(nil), openInbox: {})
        let view = HostedView(page.environment(\.colorScheme, scheme).environment(\.accessibilityEnabled, true),
                              width: 560, height: 300)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        func switchRect() -> CGRect? {
            guard let frame = view.widgetElements().first(where: { $0.id == "notification-preference" })?.frame
            else { return nil }
            return view.host.convert(view.window.convertFromScreen(frame), from: nil)
        }
        var initialEdge: CGFloat?
        for height: CGFloat in [300, 660, 300] {
            view.window.setContentSize(CGSize(width: 560, height: height))
            try await view.wait(for: "preference scroller at height \(height)") {
                view.host.layoutSubtreeIfNeeded()
                guard let bar = scroll.verticalScroller as? AstraScroller else { return false }
                return bar.isHidden == (height == 660) && switchRect() != nil
            }
            let document = try #require(scroll.documentView)
            let clip = scroll.contentView.convert(scroll.contentView.bounds, to: view.host)
            let control = try #require(switchRect())
            #expect(document.frame.width <= scroll.contentView.bounds.width + 1)
            // The rounded card has an 11pt radius and an 18pt control inset.
            // A stale document loses the radius even if the switch still fits.
            #expect(clip.maxX - control.maxX >= 11)
            if let initialEdge { #expect(abs(control.maxX - initialEdge) <= 1) }
            else { initialEdge = control.maxX }
        }
    }

    @Test func localControlsStayIndependentAndDoNotRequestNotificationPermission() async throws {
        let domain = "PreferencesPane." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var restores = 0
        let delivery = Notices.Delivery(available: true, authorize: {
            Issue.record("Changing sounds or menu indicators requested notification permission.")
            return false
        }, add: { _ in Issue.record("Unexpected notification") }, remove: { _ in })
        let workspace = Workspace(demo: true, welcomeDefaults: defaults, noticeDelivery: delivery)
        let page = UserPreferencesSettings(workspace: workspace, restoreStatusItem: {
            restores += 1
            return "Restored"
        }, statusItemResult: .constant(nil), backgroundIssue: .constant(nil), openInbox: {
            Issue.record("Unexpected navigation")
        })
        let view = HostedView(page.environment(\.accessibilityEnabled, true), width: 560, height: 660)
        defer { view.close() }
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        try await view.wait(for: "notification controls") {
            control("notification-preference")?.isEnabled == true && control("notification-sounds") != nil
                && control("settings-menu-attention") != nil
        }
        #expect(control("settings-worker-access") == nil)
        #expect(view.widgetElements().allSatisfy { $0.label != "Workspace activity" })
        try #require(control("notification-sounds")).press()
        try await view.wait(for: "silent notifications") { !workspace.notices.soundsEnabled }
        try #require(control("settings-menu-attention")).press()
        try await view.wait(for: "persisted dot") {
            defaults.object(forKey: MacPreference.menuBarAttention.rawValue) as? Bool == false
        }
        try await view.pressWidget("Restore menu bar item")
        #expect(restores == 1 && !workspace.notices.enabled)
        #expect(!Notices(defaults: defaults, delivery: delivery).soundsEnabled)
    }
}

private struct TapFixture: GitHubTransport {
    let formula: String
    var code = 200
    func send(_ request: URLRequest) async throws -> GitHubResponse {
        #expect(request.url?.scheme == "https" && request.url?.host == "raw.githubusercontent.com")
        #expect(request.url?.path == "/KashyapTan/homebrew-multplx/tap/Formula/multplx.rb")
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        return GitHubResponse(code: code, payload: Data(formula.utf8))
    }
}

struct HomebrewUpdateCheckTests {
    private let app = URL(fileURLWithPath: "/prefix/Cellar/multplx/49/libexec/Multplx.app")
    private let identifier = MacAppRelease.product + ".brew"

    @Test func requiresMatchingChannelAndNumericKeg() throws {
        #expect(HomebrewUpdateCheck(channel: "release", identifier: identifier, app: app) == nil)
        #expect(HomebrewUpdateCheck(channel: "homebrew", identifier: MacAppRelease.product, app: app) == nil)
        for path in ["/Applications/Multplx.app", "/prefix/Cellar/multplx/dev/libexec/Multplx.app",
                     "/prefix/Cellar/another/49/libexec/Multplx.app"] {
            #expect(HomebrewUpdateCheck(channel: "homebrew", identifier: identifier, app: URL(fileURLWithPath: path)) == nil)
        }
    }

    @Test func checksOnlyPublishedFormulaMetadataAndRejectsMalformedVersions() async throws {
        let check = try #require(HomebrewUpdateCheck(channel: "homebrew", identifier: identifier, app: app))
        #expect(check.installed == 49)
        let formula = """
        class Multplx < Formula
          url "https://github.com/KashyapTan/Multplx/archive/\(String(repeating: "b", count: 40)).tar.gz"
          version "50"
          sha256 "\(String(repeating: "a", count: 64))"
        end
        """
        let (release, bytes) = try await check.fetchFormula(using: TapFixture(formula: formula))
        #expect(bytes == Data(formula.utf8))
        let latest = release.version
        #expect(release.revision == String(repeating: "b", count: 40))
        #expect(latest == 50)
        #expect(check.status(latest) == "Build 50 is available.")
        #expect(check.status(49) == "Up to date with the Homebrew tap.")
        #expect(check.status(48).contains("newer"))
        for bad in [formula.replacingOccurrences(of: "50", with: "500; exit"),
                    formula.replacingOccurrences(of: "50", with: "050"),
                    formula.replacingOccurrences(of: "50", with: "1.2.3"),
                    formula.replacingOccurrences(of: "50", with: "0"),
                    formula.replacingOccurrences(of: "sha256", with: "other"),
                    formula.replacingOccurrences(of: "  version", with: "  version \"51\"\n  version"),
                    formula.replacingOccurrences(of: "Multplx/archive", with: "Other/archive"),
                    formula + "\n  version \"51\"", String(repeating: "a", count: 65537)] {
            await #expect(throws: (any Error).self) { try await check.fetch(using: TapFixture(formula: bad)) }
        }
        await #expect(throws: (any Error).self) { try await check.fetch(using: TapFixture(formula: formula, code: 302)) }
    }
}
