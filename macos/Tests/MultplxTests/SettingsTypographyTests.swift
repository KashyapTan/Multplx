import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct SettingsTypographyTests {
    // The minimum sidebar and the desktop capture that exposed the clipped
    // selection. All 13 rows fit with the private font and a reserved track.
    @Test(arguments: [CGSize(width: 850, height: 672), CGSize(width: 1207, height: 771)])
    func sidebarFitsTheWholeNavigationAtCommonHeights(viewport: CGSize) async throws {
        let width = SettingsLayout.sidebarWidth(for: viewport.width)
        let sidebar = SettingsSidebar(section: .chat, registry: SettingsRegistry(demo: false),
                                      width: width, height: viewport.height, search: .constant(SettingsSearch())) { _, _ in }
        let page = HostedView(sidebar.environment(\.accessibilityEnabled, true), width: width, height: viewport.height)
        defer { page.close() }
        let ids = Set(SetupSection.navigation.map(\.identifier))
        try await page.wait(for: "all Settings destinations") {
            ids.isSubset(of: Set(page.widgetElements().map(\.id)))
        }
        let bounds = page.host.bounds
        for element in page.widgetElements() where ids.contains(element.id) && element.role == .button {
            let screen = try #require(element.frame)
            let local = page.host.convert(page.window.convertFromScreen(screen), from: nil)
            #expect(local.minX >= 14 && local.maxX <= bounds.maxX - 14)
            #expect(abs(local.midX - bounds.midX) <= 1)
            #expect(local.minY >= 12 && local.maxY <= bounds.maxY - 12)
        }
        let scroll = try #require(page.views(NSScrollView.self).max { $0.bounds.width < $1.bounds.width })
        let document = try #require(scroll.documentView)
        #expect(document.frame.height <= scroll.contentView.bounds.height + 1)
    }

    @Test func coldAndRepeatedSearchRevealsUseTheActualViewport() async throws {
        func pane(_ target: String) -> some View {
            SettingsPage(.tools) {
                AstraScrollView(gutter: .reserved) {
                    VStack(spacing: 0) {
                        Toggle("First", isOn: .constant(false)).toggleStyle(.switch)
                            .frame(height: 60).settingsTarget("tools.workspace")
                        Color.clear.frame(height: 920)
                        Toggle("Last", isOn: .constant(false)).toggleStyle(.switch)
                            .frame(height: 60).settingsTarget("tools.pause")
                    }
                }
            }
            .environment(\.settingsReveal, SettingsReveal(target: target))
        }
        let page = HostedView(pane("tools.pause"), width: 560, height: 420)
        defer { page.close() }
        func visible(_ last: Bool) -> Bool {
            let switches = page.views(NSSwitch.self)
            guard switches.count == 2, let clip = switches.first?.enclosingScrollView?.contentView else { return false }
            let rows = switches.map { $0.convert($0.bounds, to: clip) }.sorted { $0.minY < $1.minY }
            let index = last == clip.isFlipped ? 1 : 0
            return clip.bounds.contains(rows[index]) && !clip.bounds.intersects(rows[1 - index])
        }
        try await page.wait(for: "offscreen target on initial presentation") { visible(true) }
        page.host.rootView = pane("tools.workspace")
        try await page.wait(for: "return to a previously hidden first control") { visible(false) }
        page.host.rootView = pane("tools.pause")
        try await page.wait(for: "repeat reveal of the last control") { visible(true) }
        #expect(page.views(NSSwitch.self).allSatisfy { $0.state == .off })
    }
}
