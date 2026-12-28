import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct SideChatLabelTests {
    @Test(arguments: [320, 408, 520], [false, true])
    @available(macOS 15, *)
    func addToChatSurvivesWorkspaceZoom(width: Int, dark: Bool) async throws {
        let messages = [
            ChatMessage(id: "a", role: .user, text: "Why check the harvest?"),
            ChatMessage(id: "b", role: .assistant, text: "Received: Why check the harvest?"),
            ChatMessage(id: "c", role: .user, text: "No directory"),
            ChatMessage(id: "d", role: .assistant, text: "Received: No directory")
        ]
        let window: CGFloat = width > 408 ? 1820 : 1105
        var added = [String]()
        struct Report: Equatable {
            let zoom: Int
            let truncated: [Bool]
        }
        var report: Report?
        func pane(_ percent: Int) -> some View {
            let zoom = CGFloat(percent) / 100
            let layout = AgentThreadLayout(width: window / zoom, showThreads: true, showRail: false,
                                           sideChat: true, preferredWidth: CGFloat(width))
            return ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ChatMessageRows(messages: messages, assistant: "Side Chat", lazyHistorySpacing: 14,
                                    addToChat: { added.append($0.id) }) { _ in EmptyView() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .overlayPreferenceValue(Text.LayoutKey.self) { labels in
                    // Accessibility reports the full title even for an ellipsized label.
                    let result = Report(zoom: percent, truncated: labels.map { $0.layout.isTruncated })
                    Color.clear.onChange(of: result, initial: true) { _, value in report = value }
                }
            }
            .chatMessageSurface().chatAppearance()
            .background(AstraStyle.rail)
            .frame(width: layout.railWidth)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .font(.astra(.body))
            .workspaceScale(zoom)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(pane(100), width: window, height: 730)
        defer { view.close() }
        func buttons() -> [HostedWidgetElement] {
            view.widgetElements().filter { $0.id == "side-chat-add" }
                .sorted { ($0.frame?.midY ?? 0) > ($1.frame?.midY ?? 0) }
        }
        for percent in [100, 110, 120, 130] {
            view.host.rootView = pane(percent)
            try await view.wait(for: "two answers at \(percent)%") {
                report?.zoom == percent && buttons().count == 2
            }
            let truncated = try #require(report?.truncated)
            #expect(truncated.count >= 2)
            #expect(!truncated.contains(true))
            for button in buttons() {
                #expect(button.label == "Add to chat")
                let frame = try #require(button.frame)
                let zoom = CGFloat(percent) / 100
                // Reserve the full title, icon, gap and room to click around the label.
                let font = NSFont.astra(ofSize: AstraTypography.size(for: .caption))
                let title = ("Add to chat" as NSString).size(withAttributes: [.font: font]).width
                #expect(frame.width >= (title + 16 + 8 + 8) * zoom)
                #expect(frame.height >= 24 * zoom - 1)
                try button.press()
            }
            try await view.wait(for: "both answers added once") { added.count == 2 }
            #expect(added == ["b", "d"])
            added.removeAll()
        }
    }
}
