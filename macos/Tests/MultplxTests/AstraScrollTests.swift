import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx
@testable import PersonalShell

@MainActor struct AstraScrollTests {
    @Test func nativeScrollersStayOutsideBothAxesAndFollowDocument() async throws {
        let view = HostedView(AstraScrollView([.horizontal, .vertical]) {
            Color.clear.frame(width: 800, height: 900)
        }, width: 240, height: 132)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        try await view.wait(for: "both scrollers") {
            view.host.layoutSubtreeIfNeeded()
            return scroll.verticalScroller is AstraScroller && scroll.horizontalScroller is AstraScroller
        }
        let vertical = try #require(scroll.verticalScroller as? AstraScroller)
        let horizontal = try #require(scroll.horizontalScroller as? AstraScroller)
        let clip = scroll.contentView
        let viewport = clip.frame
        #expect(!vertical.frame.intersects(viewport))
        #expect(!horizontal.frame.intersects(viewport))
        #expect(!vertical.frame.intersects(horizontal.frame))
        #expect(vertical.accessibilityRole() == .scrollBar)
        #expect(abs(vertical.knobProportion - viewport.height / 900) < 0.01)
        #expect(abs(horizontal.knobProportion - viewport.width / 800) < 0.01)
        for bar in [vertical, horizontal] {
            let event = try #require(NSEvent.enterExitEvent(
                with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: view.window.windowNumber, context: nil, eventNumber: 1,
                trackingNumber: 0, userData: nil))
            bar.updateLayer()
            let thumb = try #require(bar.layer?.sublayers?.first)
            #expect(min(thumb.frame.width, thumb.frame.height) <= 3)
            bar.mouseEntered(with: event)
            bar.updateLayer()
            #expect(min(thumb.frame.width, thumb.frame.height) == 6)
            #expect(bar.bounds.contains(thumb.frame))
            #expect(clip.frame == viewport)
            bar.mouseExited(with: event)
            bar.updateLayer()
            #expect(min(thumb.frame.width, thumb.frame.height) <= 3)
        }
        clip.scroll(to: NSPoint(x: 800 - viewport.width, y: 900 - viewport.height))
        scroll.reflectScrolledClipView(clip)
        #expect(vertical.doubleValue > 0.99)
        #expect(horizontal.doubleValue > 0.99)
    }

    @Test func fitsThenOverflowsAndFitsAgain() async throws {
        let view = HostedView(AstraScrollView {
            Color.clear.frame(height: 150)
        }, width: 172, height: 180)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        for height: CGFloat in [180, 78, 180] {
            view.window.setContentSize(CGSize(width: 172, height: height))
            try await view.wait(for: "automatic scroller visibility at \(height)") {
                view.host.layoutSubtreeIfNeeded()
                guard let bar = scroll.verticalScroller as? AstraScroller else { return false }
                return bar.isHidden == (height > 150)
            }
            let clip = scroll.contentView
            #expect(clip.frame.width == (height > 150 ? 172 : 160))
            #expect((scroll.documentView?.frame.width ?? 0) <= clip.frame.width)
        }
    }

    @Test func bottomAnchoredTranscriptReflectsChangingContentWithoutReplacingItsBar() async throws {
        struct History: View {
            let lines: Int

            var body: some View {
                AstraScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<lines, id: \.self) { row in
                            Text("Message \(row)").frame(height: 25)
                        }
                    }
                }.defaultScrollAnchor(.bottom)
            }
        }
        let view = HostedView(History(lines: 40), width: 240, height: 200)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        try await view.wait(for: "bottom anchor") {
            view.host.layoutSubtreeIfNeeded()
            return scroll.verticalScroller is AstraScroller && scroll.contentView.bounds.minY > 790
        }
        let bar = try #require(scroll.verticalScroller)
        for count in [1, 80] {
            view.host.rootView = History(lines: count)
            try await view.wait(for: "transcript length \(count)") {
                view.host.layoutSubtreeIfNeeded()
                return bar.isHidden == (count == 1) && (count == 1 || abs(bar.knobProportion - 0.1) < 0.01)
            }
            #expect(scroll.verticalScroller === bar)
        }
    }

    @Test func nativeEditorAndHistoryListKeepTheirOwnScroller() async throws {
        let view = HostedView(HStack {
            List(0..<50) { index in Text("Thread \(index)") }.astraScrollbars()
            TextEditor(text: .constant(String(repeating: "Reply\n", count: 120))).astraScrollbars()
        }, width: 480, height: 160)
        defer { view.close() }
        try await view.wait(for: "editor and list") {
            view.views(NSScrollView.self).filter { $0.verticalScroller is AstraScroller }.count == 2
        }
        let editor = try #require(view.views(NSTextView.self).first)
        editor.setSelectedRange(NSRange(location: 1, length: 4))
        editor.scrollRangeToVisible(NSRange(location: 600, length: 2))
        #expect(editor.selectedRange() == NSRange(location: 1, length: 4))
        let scroll = try #require(editor.enclosingScrollView)
        #expect(scroll.contentView.bounds.minY > 0)
        #expect(editor.frame.width <= scroll.contentView.frame.width)
    }

    @Test(arguments: [CGFloat(16), 22])
    func horizontalTableHasRoomForItsLastRowInTheTranscript(size: CGFloat) async throws {
        let message = """
        | Entirely visible column | Final table column |
        |---|---|
        | Final visible row | Right edge of the table |
        """
        let view = HostedView(AstraScrollView {
            ChatMarkdown(source: message, size: size)
        }, width: 168, height: 240)
        defer { view.close() }
        let outer = try #require(view.views(NSScrollView.self).first)
        func nested(_ node: NSView) -> NSScrollView? {
            if let inner = node as? NSScrollView, inner !== outer { return inner }
            for child in node.subviews {
                if let inner = nested(child) { return inner }
            }
            return nil
        }
        try await view.wait(for: "horizontal table scroller") {
            view.host.layoutSubtreeIfNeeded()
            return nested(outer)?.horizontalScroller is AstraScroller
        }
        let table = try #require(nested(outer))
        let grid = try #require(table.documentView)
        #expect(table.contentView.frame.height >= grid.frame.height)
        #expect(table.contentView.frame.width < grid.frame.width)
    }

    @Test func terminalKeepsRealColumnsFreeAndTracksScrollback() async throws {
        _ = NSApplication.shared
        let terminal = ShellTerminal(frame: CGRect(x: 0, y: 0, width: 440, height: 240),
                                     font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                                     options: ShellTerminal.configuration)
        terminal.installScroller()
        terminal.layoutSubtreeIfNeeded()
        let bar = try #require(terminal.subviews.compactMap { $0 as? AstraScroller }.first)
        let source = try #require(terminal.subviews.compactMap { $0 as? NSScroller }.first { $0 !== bar })
        #expect(terminal.scrollerStyle == .legacy)
        #expect(source.alphaValue == 0)
        #expect(bar.frame == source.frame)
        terminal.feed(text: String(repeating: "local sample line\r\n", count: 90))
        let deadline = ContinuousClock.now + .seconds(3)
        while !terminal.canScroll {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(20))
        }
        bar.isEnabled = true
        bar.doubleValue = 0
        #expect(bar.sendAction(bar.action, to: bar.target))
        #expect(terminal.scrollPosition == 0)
        bar.doubleValue = 1
        #expect(bar.sendAction(bar.action, to: bar.target))
        #expect(terminal.scrollPosition == 1)
        source.isEnabled = true
        source.knobProportion = 0.3
        source.doubleValue = 0.75
        #expect(bar.isEnabled)
        #expect(abs(bar.knobProportion - 0.3) < 0.01)
        #expect(bar.doubleValue == 0.75)
    }
}
