import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct AstraReservedGutterTests {
    @MainActor private final class Probe: ObservableObject {
        @Published var overflow = false
        var columns: [CGRect] = []
    }

    private struct Reader: View {
        @ObservedObject var probe: Probe
        let compact: Bool

        var body: some View {
            AstraScrollView(gutter: compact ? ChatLayout.compactGutter : .reserved) {
                if compact {
                    rows
                } else {
                    rows.chatConversationColumn(gutter: .reserved)
                }
            }
            .defaultScrollAnchor(.bottom)
            .padding(compact ? ChatLayout.compactGutter.insets(13) : EdgeInsets())
            .chatMessageSurface(compact: compact)
            .coordinateSpace(name: "reader")
        }

        private var rows: some View {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear.frame(height: probe.overflow ? 520 : 0)
                ForEach(ChatMessageGroup.rows([
                    ChatMessage(id: "ask", role: .user, text: "Review changes\nInclude tests"),
                    ChatMessage(id: "reply", role: .assistant, text: "Ready")
                ])) { group in
                    ChatMessageView(group: group, assistant: "Reviewer",
                                    openConversation: compact ? {} : nil, homeStrip: compact) { EmptyView() }
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("reader")) }) { frame in
                if frame.width > 0 { probe.columns.append(frame) }
            }
        }
    }

    @Test(arguments: [CGFloat(396), 540, 1_140], [false, true])
    func fittingAndOverflowingKeepTheSameCenteredColumn(width: CGFloat, initiallyTall: Bool) async throws {
        let probe = Probe()
        probe.overflow = initiallyTall
        let compact = width == 396
        let view = HostedView(Reader(probe: probe, compact: compact)
            .environment(\.accessibilityEnabled, true), width: width, height: 210)
        defer { view.close() }

        // Capture native text coordinates before the deferred scrollbar install.
        let initial = view.views(ChatMessageHitArea.Area.self)
        try #require(initial.count == 2)
        let starts = initial.map { $0.convert($0.bounds, to: view.host).minX }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let margin = compact ? 13 : ChatLayout.columnInset
        let expected = min(width - margin * 2, ChatReadingWidth.comfortable.maximum)

        // SwiftUI can omit scroll-area children from navigation order, and
        // this icon-only button need not own a native subview. Hit-test beside
        // the actual prompt, then measure and activate the returned AX node.
        let prompt = try #require(initial.first(where: { $0.messageID == "ask" }))
        func disclosure() -> AnyObject? {
            view.host.layoutSubtreeIfNeeded()
            let text = view.window.convertToScreen(prompt.convert(prompt.bounds, to: nil))
            let half: CGFloat = compact ? 11 : 13
            let point = CGPoint(x: text.maxX + 4 + half, y: text.maxY - half)
            guard let node = view.host.accessibilityHitTest(point) as AnyObject?,
                  node.accessibilityIdentifier?() == "chat-message-expand",
                  node.accessibilityRole?() == .button, node.isAccessibilityEnabled?() == true else { return nil }
            return node
        }
        func checkControls() throws {
            let clip = scroll.contentView
            let visible = clip.convert(clip.bounds, to: view.host)
            let button = try #require(disclosure(), "Missing accessible disclosure beside the prompt")
            let expand = try #require(button.accessibilityFrame?())
            #expect(!expand.isEmpty)
            let control = view.host.convert(view.window.convertFromScreen(expand), from: nil)
            for area in initial {
                let text = area.convert(area.bounds, to: view.host)
                #expect(text.minX >= visible.minX && text.maxX <= visible.maxX)
            }
            #expect(control.minX >= visible.minX && control.maxX <= visible.maxX)
            if compact {
                let reply = try #require(initial.first(where: { $0.messageID == "reply" }))
                #expect(abs(reply.convert(reply.bounds, to: view.host).minX - 13) < 1)
                #expect(abs(control.maxX - (width - 17)) < 1)
            }
        }
        func waitForVisibility(_ tall: Bool) async throws {
            try await view.wait(for: "reserved gutter, overflow \(tall)") {
                view.host.layoutSubtreeIfNeeded()
                guard let bar = scroll.verticalScroller as? AstraScroller else { return false }
                return bar.isHidden == !tall && (!tall || (bar.isEnabled && bar.knobProportion < 1))
                    && !probe.columns.isEmpty
            }
            for (area, x) in zip(initial, starts) {
                #expect(area.window === view.window)
                #expect(abs(area.convert(area.bounds, to: view.host).minX - x) < 1)
            }
            let clip = scroll.contentView
            let document = try #require(scroll.documentView)
            try checkControls()
            #expect(abs(clip.bounds.minX) < 1)
            #expect(document.frame.width <= clip.frame.width + 1)
            #expect(abs(clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 100, dy: 0)).minX) < 1)
        }

        try checkControls()
        try await waitForVisibility(initiallyTall)
        let bar = try #require(scroll.verticalScroller as? AstraScroller)
        for tall in [!initiallyTall, initiallyTall, false] {
            probe.overflow = tall
            try await waitForVisibility(tall)
            #expect(scroll.verticalScroller === bar)
            if tall {
                #expect(!bar.frame.intersects(scroll.contentView.frame))
                #expect(bar.accessibilityRole() == .scrollBar)
                let event = try #require(NSEvent.enterExitEvent(
                    with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: view.window.windowNumber, context: nil, eventNumber: 1,
                    trackingNumber: 0, userData: nil))
                bar.mouseEntered(with: event)
                bar.updateLayer()
                let thumb = try #require(bar.layer?.sublayers?.first)
                #expect(thumb.frame.width == 6)
                #expect(bar.bounds.contains(thumb.frame))
                bar.mouseExited(with: event)
                bar.updateLayer()
            }
        }

        for title in ["Collapse prompt", "Expand prompt"] {
            let button = try #require(disclosure())
            try #require(button.accessibilityPerformPress?() == true)
            try await view.wait(for: title) {
                guard let node = disclosure() else { return false }
                return (node.accessibilityLabel?() ?? node.accessibilityTitle?()) == title
            }
            try checkControls()
            #expect(bar.isHidden)
        }
        // Include the first frame, hover, both threshold crossings and disclosure.
        for frame in probe.columns {
            #expect(abs(frame.width - expected) < 1)
            #expect(abs(frame.midX - width / 2) < 1)
        }
    }
}
