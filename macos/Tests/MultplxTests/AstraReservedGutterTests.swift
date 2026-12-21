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
            AstraScrollView(gutter: .reserved) {
                if compact {
                    rows
                } else {
                    rows.chatConversationColumn(gutter: .reserved)
                }
            }
            .defaultScrollAnchor(.bottom)
            .padding(compact ? AstraScrollGutter.reserved.insets(13) : EdgeInsets())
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
        let margin = compact ? max(13, AstraScrollGutter.reserved.width) : ChatLayout.columnInset
        let expected = min(width - margin * 2, ChatReadingWidth.comfortable.maximum)

        func disclosure() -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "chat-message-expand" && $0.role == .button }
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
            let visible = clip.convert(clip.bounds, to: view.host)
            let expand = try #require(disclosure()?.frame)
            let control = view.host.convert(view.window.convertFromScreen(expand), from: nil)
            for area in initial {
                let text = area.convert(area.bounds, to: view.host)
                #expect(text.minX >= visible.minX && text.maxX <= visible.maxX)
            }
            #expect(control.minX >= visible.minX && control.maxX <= visible.maxX)
            #expect(abs(clip.bounds.minX) < 1)
            #expect(document.frame.width <= clip.frame.width + 1)
            #expect(abs(clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 100, dy: 0)).minX) < 1)
        }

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
            try #require(disclosure()).press()
            try await view.wait(for: title) { disclosure()?.label == title }
            #expect(bar.isHidden)
        }
        // Include the first frame, hover, both threshold crossings and disclosure.
        for frame in probe.columns {
            #expect(abs(frame.width - expected) < 1)
            #expect(abs(frame.midX - width / 2) < 1)
        }
    }
}
