import SwiftUI

struct ChatAppearanceSettings: View {
    @AppStorage(MacPreference.chatReadingWidth.rawValue) private var width = ChatReadingWidth.comfortable
    @AppStorage(MacPreference.chatTextSize.rawValue) private var textSize = ChatLayout.defaultTextSize
    @AppStorage(MacPreference.chatTextRGB.rawValue) private var text = ChatPalette.automatic
    @AppStorage(MacPreference.chatBackgroundRGB.rawValue) private var background = ChatPalette.automatic
    @AppStorage(MacPreference.workspaceTheme.rawValue) private var theme = WorkspaceTheme.orbit
    @Environment(\.colorScheme) private var scheme

    private var size: Int {
        min(max(textSize, ChatLayout.textSizes.lowerBound), ChatLayout.textSizes.upperBound)
    }

    var body: some View {
        let palette = ChatPalette(text: text, background: background, scheme: scheme)
        SettingsPage(.appearance) {
            AstraScrollView(gutter: .reserved) {
                VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                    SettingsGroup("Text & colors") {
                        row("Text size") { sizeControl }.settingsTarget("appearance.size")
                        Divider()
                        colorRow("Text color", id: "text", selection: $text, color: palette.requestedText)
                        Divider()
                        colorRow("Background", id: "background", selection: $background, color: palette.background)
                        if palette.adjusted {
                            Text("Using \(palette.text.hex) for readable text. Pick colors with more contrast or reset colors.")
                                .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                                .fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
                                .accessibilityIdentifier("appearance-contrast")
                        }
                    }
                    preview(palette).settingsTarget("appearance.preview")
                    layout
                }
            }
        } actions: {
            Button("Reset colors") {
                text = ChatPalette.automatic
                background = ChatPalette.automatic
            }
            .disabled(!palette.customized)
            .accessibilityIdentifier("appearance-reset")
            .settingsTarget("appearance.reset")
        }
    }

    private var sizeControl: some View {
        HStack(spacing: 12) {
            Button("\(size) pt") { textSize = ChatLayout.defaultTextSize }
                .astraButtonStyle(.plain).monospacedDigit().foregroundStyle(AstraStyle.muted)
                .help("Reset chat text size").accessibilityLabel("Reset chat text size")
                .accessibilityValue("\(size) points").accessibilityIdentifier("chat-font-size")
            Slider(value: Binding(get: { Double(size) }, set: { textSize = Int($0.rounded()) }),
                   in: Double(ChatLayout.textSizes.lowerBound)...Double(ChatLayout.textSizes.upperBound), step: 1)
                .frame(width: 130).tint(AstraStyle.muted)
                .astraControlHover()
                .accessibilityLabel("Chat text size").accessibilityValue("\(size) points")
                .accessibilityIdentifier("chat-text-size-slider")
        }
    }

    private func colorRow(_ title: String, id: String, selection: Binding<Int>, color: ChatRGB) -> some View {
        row(title) {
            HStack(spacing: 12) {
                Text(verbatim: color.hex).monospacedDigit().foregroundStyle(AstraStyle.muted)
                ColorPicker(title, selection: Binding(get: { color.color }, set: {
                    if let rgb = ChatRGB($0) { selection.wrappedValue = rgb.value }
                }), supportsOpacity: false)
                    .astraControlHover()
                    .labelsHidden().accessibilityLabel(title).accessibilityValue(color.hex)
                    .accessibilityIdentifier("appearance-" + id)
            }
        }
        .settingsTarget("appearance." + id)
    }

    private func preview(_ palette: ChatPalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Preview").font(SettingsLayout.sectionFont).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 18) {
                Text("How do I find a setting?")
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(palette.bubble.color, in: RoundedRectangle(cornerRadius: 15))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                HStack(alignment: .top, spacing: 12) {
                    Image(nsImage: AppBrand.workspaceMark).renderingMode(.template)
                        .resizable().scaledToFit().frame(width: 20, height: 20).accessibilityHidden(true)
                    Text("Type a name or keyword in Search settings.")
                }
            }
            .font(.astra(size: CGFloat(size))).foregroundStyle(palette.text.color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(28).frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
            .background(palette.background.color, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(AstraStyle.line))
            .accessibilityIdentifier("appearance-preview")
        }
    }

    private var layout: some View {
        SettingsGroup("Layout") {
            row("Conversation width") {
                HStack(spacing: 1) {
                    ForEach(ChatReadingWidth.allCases) { option in
                        AstraSegment(title: option.title, selected: width == option) { width = option }
                    }
                }
                .padding(3).astraCard(radius: 11)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Conversation width").accessibilityIdentifier("chat-reading-width")
            }
            .settingsTarget("appearance.width")
            Divider()
            row("Workspace background") {
                HStack(spacing: 1) {
                    ForEach(WorkspaceTheme.allCases, id: \.self) { option in
                        AstraSegment(title: option.rawValue.capitalized, selected: theme == option) { theme = option }
                            .accessibilityIdentifier("settings-theme-" + option.rawValue)
                    }
                }
                .padding(3).astraCard(radius: 11)
            }
            .settingsTarget("appearance.theme")
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { Text(title).fixedSize(); Spacer(minLength: 12); control().fixedSize() }
            VStack(alignment: .leading, spacing: 8) { Text(title); control() }.padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, minHeight: SettingsLayout.rowHeight, alignment: .leading)
    }
}
