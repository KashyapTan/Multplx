import SwiftUI

struct ChatAppearanceSettings: View {
    @AppStorage(MacPreference.chatReadingWidth.rawValue) private var width = ChatReadingWidth.comfortable
    @AppStorage(MacPreference.chatTextSize.rawValue) private var textSize = ChatLayout.defaultTextSize

    @AppStorage(MacPreference.consoleFontSize.rawValue) private var shellSize = MacPreference.shellDefault

    @AppStorage(MacPreference.workspaceTheme.rawValue) private var theme = WorkspaceTheme.orbit

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AstraSettingRow(title: "Workspace background", icon: "moon") {
                HStack(spacing: 1) {
                    ForEach(WorkspaceTheme.allCases, id: \.self) { option in
                        AstraSegment(title: option.rawValue.capitalized, selected: theme == option) { theme = option }
                            .accessibilityIdentifier("settings-theme-" + option.rawValue)
                    }
                }
                .padding(3).astraCard(radius: 11)
            }
            AstraSettingRow(title: "Conversation width", icon: "panels-top-left") {
                HStack(spacing: 1) {
                    ForEach(ChatReadingWidth.allCases) { option in
                        AstraSegment(title: option.title, selected: width == option) { width = option }
                    }
                }
                .padding(3).astraCard(radius: 11)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Conversation width")
                .accessibilityIdentifier("chat-reading-width")
            }
            let size = min(max(textSize, ChatLayout.textSizes.lowerBound), ChatLayout.textSizes.upperBound)
            AstraSettingRow(title: "Text size", icon: "row-text") {
                AstraTextSize(scope: "chat", value: size, range: ChatLayout.textSizes,
                              defaultSize: ChatLayout.defaultTextSize) { textSize = $0 }
            }
            Text("The agent finished reviewing your changes.")
                .font(.system(size: CGFloat(size)))
                .frame(maxWidth: width.maximum / 2, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(16).astraCard()
            AstraDisclosure("Personal shell") {
                AstraSettingRow(title: "Text size", icon: "row-text") {
                    AstraTextSize(scope: "shell", value: min(max(shellSize, MacPreference.shellSizes.lowerBound),
                                                            MacPreference.shellSizes.upperBound),
                                  range: MacPreference.shellSizes, defaultSize: MacPreference.shellDefault) { shellSize = $0 }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 16)
                .accessibilityIdentifier("settings-shell-size")
        }
    }
}
