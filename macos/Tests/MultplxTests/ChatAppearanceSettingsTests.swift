import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct ChatAppearanceSettingsTests {
    @Test(arguments: [ColorScheme.light, .dark])
    func messagesAndBubblesStayReadable(scheme: ColorScheme) {
        let samples = [-1, 0, 0xFFFFFF, 0x747474, 0x757575, 0x767676, 0x777777, 0x787878,
                       0xDE0055, 0x234D97, 0x00FF00, 0xFF0088, 0xA4A497, 0x188148]
        for background in samples {
            for text in samples {
                let palette = ChatPalette(text: text, background: background, scheme: scheme)
                #expect(palette.text.contrast(with: palette.background) >= 4.5)
                #expect(palette.text.contrast(with: palette.bubble) >= 4.5)
                #expect(palette.adjusted == (palette.requestedText.contrast(with: palette.background) < 4.5))
                #expect(palette.customized == (text != -1 || background != -1))
                if background != -1 { #expect(palette.background.value == background) }
            }
        }
    }

    @Test func colorsRoundTripAndRespectAutomaticMode() {
        let color = ChatRGB(0x017AC7)
        #expect(ChatRGB(color.color) == color)
        #expect(color.hex == "#017AC7")
        let light = ChatPalette(text: -1, background: -1, scheme: .light)
        let dark = ChatPalette(text: -1, background: -1, scheme: .dark)
        #expect(light.text != dark.text && light.background != dark.background)
        #expect(!light.adjusted && !dark.adjusted)
        #expect(light.surfaceScheme == .light && dark.surfaceScheme == .dark)
        #expect(ChatPalette(text: -1, background: 0, scheme: .light).surfaceScheme == .dark)
        #expect(ChatPalette(text: -1, background: 0xFFFFFF, scheme: .dark).surfaceScheme == .light)
        #expect(ChatRGB(0).contrast(with: ChatRGB(0xFFFFFF)) == 21)
        #expect(ChatPalette(text: -2, background: 0x1000000, scheme: .light) == light)
        for setting in [MacPreference.chatTextRGB, .chatBackgroundRGB] {
            #expect(setting.definition.default == .integer(-1))
            #expect(setting.definition.validated(.integer(0xFFFFFF)) == .integer(0xFFFFFF))
            #expect(setting.definition.validated(.integer(-2)) == nil)
            #expect(setting.definition.validated(.integer(0x1000000)) == nil)
        }
    }

    @Test func resetPreservesTextSizeAndLayout() async throws {
        let suite = "ChatAppearance.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0x123456, forKey: MacPreference.chatTextRGB.rawValue)
        defaults.set(0xFFFFFF, forKey: MacPreference.chatBackgroundRGB.rawValue)
        defaults.set(19, forKey: MacPreference.chatTextSize.rawValue)
        defaults.set("compact", forKey: MacPreference.chatReadingWidth.rawValue)
        let page = HostedView(ChatAppearanceSettings().defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true), width: 740, height: 700)
        defer { page.close() }
        try await page.clickButton("Reset colors")
        try await page.wait(for: "automatic chat colors") {
            defaults.integer(forKey: MacPreference.chatTextRGB.rawValue) == -1 &&
                defaults.integer(forKey: MacPreference.chatBackgroundRGB.rawValue) == -1
        }
        #expect(defaults.integer(forKey: MacPreference.chatTextSize.rawValue) == 19)
        #expect(defaults.string(forKey: MacPreference.chatReadingWidth.rawValue) == "compact")
    }

    @Test(arguments: [SetupSection.chat, .appearance])
    func zoomedCardsFitOnFirstOpen(_ section: SetupSection) async throws {
        let suite = "ChatSettings.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = await settingsHost(SettingsPeer("connected"))
        @ViewBuilder func pane() -> some View {
            if section == .appearance {
                ChatAppearanceSettings()
            } else {
                ChatSettings(host: host, target: nil) { _ in }
            }
        }

        // Mount with overflowing content. A resize can mask stale document
        // widths left by the initial transition to a non-overlay scrollbar.
        let page = HostedView(pane().defaultAppStorage(defaults).workspaceScale(1.3), width: 784, height: 420)
        defer { page.close() }
        let scroll = try #require(page.views(NSScrollView.self).first)
        try await page.wait(for: "installed settings scrollbar") {
            page.host.layoutSubtreeIfNeeded()
            guard let bar = scroll.verticalScroller as? AstraScroller else { return false }
            return !bar.isHidden && bar.knobProportion < 1
        }
        let clip = scroll.contentView
        let document = try #require(scroll.documentView)
        #expect(document.frame.width <= clip.bounds.width + 1)
        #expect(abs(clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 100, dy: 0)).minX) < 1)
    }

    @Test func historicalToolbarFlagsCannotRecreateRemovedControls() async throws {
        let suite = "ChatToolbar.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "showTerminalShortcut")
        defaults.set(true, forKey: "showBrowserShortcut")
        let peer = SettingsPeer()
        let pane = ChatSettings(host: await settingsHost(peer), target: nil) { _ in
            Issue.record("Unexpected navigation while opening Chat")
        }
        let page = HostedView(pane.defaultAppStorage(defaults).environment(\.accessibilityEnabled, true))
        defer { page.close() }
        try await page.wait(for: "current conversation controls") {
            page.widgetElements(scanVisibleContent: true).contains { $0.id == "settings-busy-queue" }
        }
        #expect(page.views(NSSwitch.self).isEmpty)
        #expect(!page.widgetElements(scanVisibleContent: true).contains { $0.id.hasPrefix("settings-shortcut-") })
        #expect(await peer.changes.isEmpty)
    }
}
