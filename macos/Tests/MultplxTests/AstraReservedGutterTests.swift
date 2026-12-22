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
        let prompt = ChatMessage(id: "ask", role: .user, text: "Review changes\nInclude tests")

        func row(_ group: ChatMessageGroup) -> some View {
            ChatMessageView(group: group, assistant: "Reviewer",
                            openConversation: compact ? {} : nil, homeStrip: compact) { EmptyView() }
        }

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
                    prompt, ChatMessage(id: "reply", role: .assistant, text: "Ready")
                ]), content: row)
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("reader")) }) { frame in
                if frame.width > 0 { probe.columns.append(frame) }
            }
        }
    }

    @Test(arguments: [CGFloat(396), 540, 1_140], [false, true])
    func fittingAndOverflowingKeepTheSameCenteredColumn(width: CGFloat, initiallyTall: Bool) async throws {
        try await checkReader(width: width, compact: width == 396, initiallyTall: initiallyTall)
    }

    @Test(arguments: [CGFloat(302), 396], [NSScroller.Style.overlay, .legacy])
    func compactReplyFitsBeforeCustomScrollerInstall(width: CGFloat, style: NSScroller.Style) async throws {
        try await checkReader(width: width, compact: true, initiallyTall: true, style: style)
    }

    private func checkReader(width: CGFloat, compact: Bool, initiallyTall: Bool,
                             style: NSScroller.Style? = nil) async throws {
        // Use the same local tracking loop and event route as the other
        // chat fixtures. An inactive window can consume the first mouse
        // down for activation when events go directly to NSWindow.
        try await PromptTrackingLoop().run {
            try await mountedReader(width: width, compact: compact, initiallyTall: initiallyTall, style: style)
        }
    }

    private func mountedReader(width: CGFloat, compact: Bool, initiallyTall: Bool,
                               style: NSScroller.Style?) async throws {
        let probe = Probe()
        probe.overflow = initiallyTall
        let margin = compact ? 13 : ChatLayout.columnInset
        let expected = min(width - margin * 2, ChatReadingWidth.comfortable.maximum)
        let reader = Reader(probe: probe, compact: compact)

        // SwiftUI may omit an icon-only button from an NSScrollView's
        // accessibility children. Measure its real AX frame on the identical
        // row at the same column width, then prove the scrolled hit target
        // with native pointer events at both edges.
        let reference = HostedView(reader.row(ChatMessageGroup(first: reader.prompt))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.accessibilityEnabled, true), width: expected, height: 180)
        defer { reference.close() }
        func disclosure() -> HostedWidgetElement? {
            reference.widgetElements().first {
                $0.id == "chat-message-expand" && $0.role == .button && $0.isEnabled
            }
        }
        try await reference.wait(for: "accessible prompt disclosure") {
            disclosure()?.label == "Expand prompt" && disclosure()?.frame?.isEmpty == false
        }
        let referencePrompt = try #require(reference.views(ChatMessageHitArea.Area.self).first)
        let view = HostedView(reader.environment(\.accessibilityEnabled, true), width: width, height: 210)
        defer { view.close() }

        // Capture native text coordinates before the deferred scrollbar install.
        let initial = view.views(ChatMessageHitArea.Area.self)
        try #require(initial.count == 2)
        let starts = initial.map { $0.convert($0.bounds, to: view.host).minX }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let prompt = try #require(initial.first(where: { $0.messageID == "ask" }))
        let reply = try #require(initial.first(where: { $0.messageID == "reply" }))
        @discardableResult func checkControls() throws -> CGRect {
            let clip = scroll.contentView
            let visible = clip.convert(clip.bounds, to: view.host)
            let expand = try #require(disclosure()?.frame)
            let button = reference.host.convert(reference.window.convertFromScreen(expand), from: nil)
            let source = referencePrompt.convert(referencePrompt.bounds, to: reference.host)
            let actual = prompt.convert(prompt.bounds, to: view.host)
            #expect(source.size == actual.size)
            #expect(!button.isEmpty && button.minX >= source.maxX)
            let control = button.offsetBy(dx: actual.minX - source.minX, dy: actual.minY - source.minY)
            for area in initial {
                let text = area.convert(area.bounds, to: view.host)
                #expect(text.minX >= visible.minX && text.maxX <= visible.maxX,
                        "Row \(area.messageID ?? "?") \(text) outside clip \(visible), track \(scroll.verticalScroller?.frame.width ?? 0)")
            }
            #expect(control.minX >= visible.minX && control.maxX <= visible.maxX,
                    "Disclosure \(control) outside clip \(visible)")
            if compact {
                let answer = reply.convert(reply.bounds, to: view.host)
                #expect(abs(answer.minX - 13) < 1)
                #expect(abs(answer.maxX - control.maxX) < 1, "Reply \(answer), disclosure \(control)")
                #expect(abs(control.maxX - (width - 17)) < 1)
            } else {
                #expect(abs(control.maxX - ((width + expected) / 2 - 6)) < 1)
            }
            return control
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
        if let style {
            // Exercise both native policies before the deferred replacement.
            // This setting only affects the test's own scroll view.
            try #require(!(scroll.verticalScroller is AstraScroller))
            scroll.scrollerStyle = style
            scroll.tile()
            view.host.layoutSubtreeIfNeeded()
            if style == .legacy {
                let reserved = scroll.bounds.width - scroll.contentView.frame.width
                let native = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
                #expect(reserved >= native, "Reserved \(reserved), native track \(native)")
            }
            try checkControls()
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

        let collapsed = prompt.bounds.height
        for (expanded, title) in [(true, "Collapse prompt"), (false, "Expand prompt")] {
            let button = try checkControls()
            let clip = scroll.contentView
            try #require(clip.convert(clip.bounds, to: view.host).contains(button))
            let x = expanded ? button.maxX - 2 : button.minX + 2
            let point = CGPoint(x: x, y: button.midY)
            try view.clickMessage(point)
            try await view.wait(for: "native \(title) at \(point) in \(button), collapsed height \(collapsed)") {
                view.host.layoutSubtreeIfNeeded()
                return expanded ? prompt.bounds.height > collapsed : prompt.bounds.height == collapsed
            }
            #expect(prompt.window === view.window)
            try #require(disclosure()).press()
            try await reference.wait(for: title) { disclosure()?.label == title }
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
