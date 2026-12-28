import SwiftUI
import Testing
@testable import Multplx

struct AgentThreadSplitTests {
    @Test func draggingMovesOnlyTheDividerAndKeepsTheEditorUsableAtEveryZoom() {
        // At 861 the editor and side panel fit. At 1125 Threads fits too.
        // Neither boundary leaves any room to drag until the window grows.
        for threshold: CGFloat in [861, 1125] {
            for spare: CGFloat in [0, 15] {
                let layout = AgentThreadLayout(width: threshold + spare, showThreads: true, showRail: true,
                                               sideChat: true)
                #expect(layout.rail && !layout.railDrawer)
                #expect(layout.threads == (threshold == 1125))
                #expect(layout.resized(by: 60) == 320)
                #expect(layout.resized(by: -60) == 320 + spare)
            }
        }
        for percent in WorkspaceZoom.levels {
            let zoom = CGFloat(percent) / 100
            let width = 1920 / zoom
            for side in [false, true] {
                let layout = AgentThreadLayout(width: width, showThreads: true, showRail: true,
                                               sideChat: side, preferredWidth: 400)
                #expect(layout.threads && layout.rail)
                #expect(layout.resized(by: -56) == 456)
                #expect(layout.resized(by: 32) == 368)
                #expect(layout.resized(by: 10_000) == (side ? 320 : 270))
                let largest = layout.resized(by: -10_000)
                #expect(abs(width - layout.threadsWidth - largest - 2 - 540) < 0.01)
                // Shrinking the window only fits the saved preference.
                let smaller = AgentThreadLayout(width: 1240, showThreads: true, showRail: true,
                                                sideChat: side, preferredWidth: largest)
                #expect(smaller.railWidth == 435)
                #expect(smaller.resized(by: 16) == 419)
                #expect(smaller.resized(by: -16) == 435)
            }
        }
    }

    @Test func sideChatRestoresTheOriginalPanelAndRejectsStaleDismissal() {
        let origin = UUID(), other = UUID()
        for visible in [true, false] {
            var panels = AgentThreadPanels(showRail: visible)
            let original = panels.layout(width: 1240, parent: origin, preferredWidth: 304)
            #expect(original.rail == visible)
            #expect(!original.interceptsEscape)
            panels.sideChat = origin
            let active = panels.layout(width: 1240, parent: origin, preferredWidth: 420)
            #expect(active.rail && active.sideChat)
            #expect(active.railWidth == 420)
            #expect(!active.coversConversation && active.interceptsEscape)
            #expect(!panels.layout(width: 1240, parent: other).sideChat)
            #expect(!panels.layout(width: 1240, parent: nil).sideChat)
            let stale = panels.closeSideChat(for: other)
            #expect(!stale && panels.sideChat == origin)
            let closed = panels.closeSideChat(for: origin)
            let repeated = panels.closeSideChat(for: origin)
            #expect(closed && !repeated)
            #expect(panels.layout(width: 1240, parent: origin, preferredWidth: 304) == original)
        }
    }

    @Test func narrowerWindowsPrioritizeSideChatThenIsolateDrawerFocus() {
        let origin = UUID()
        var panels = AgentThreadPanels(sideChat: origin)
        let medium = panels.layout(width: 1050, parent: origin)
        #expect(!medium.threads && medium.rail && !medium.railDrawer)
        panels.open(.threads, width: 1050, parent: origin)
        let search = panels.layout(width: 1050, parent: origin)
        #expect(search.threadsDrawer && search.coversConversation && search.interceptsEscape)
        #expect(search.sideChat && search.rail)
        panels.drawer = nil
        let small = panels.layout(width: 850 / 1.3, parent: origin)
        #expect(!small.rail && small.railDrawer && small.coversConversation && small.interceptsEscape)
        #expect(small.resized(by: 500) == 320)
        #expect(small.resized(by: -500) <= 850 / 1.3 - 40)
        #expect(panels.layout(width: 250, parent: origin).railWidth == 250)
        #expect(panels.layout(width: 1240, parent: origin).threads)
        let closed = panels.closeSideChat(for: origin)
        #expect(closed)
        panels.open(.rail, width: 850, parent: origin)
        let tasks = panels.layout(width: 850, parent: origin)
        #expect(tasks.railDrawer && tasks.coversConversation && tasks.interceptsEscape)
        #expect(tasks.resized(by: -100) == 370)
        panels.closeTasks()
        #expect(!panels.layout(width: 850, parent: origin).interceptsEscape)
        #expect(panels.layout(width: 1240, parent: origin).rail)
        panels.closeTasks()
        #expect(!panels.layout(width: 1240, parent: origin).rail)
    }
}

private struct DividerFixture: View {
    let side: Bool
    let dismiss: () -> Void
    let resized: (Int) -> Void
    @State private var width = 408

    var body: some View {
        let layout = AgentThreadLayout(width: 1105, showThreads: true, showRail: true,
                                       sideChat: side, preferredWidth: CGFloat(width))
        AgentThreadSplit(layout: layout, dismiss: dismiss, preferredWidth: $width) {
            Color.clear
        } panel: {
            Color.gray
        }
        .onChange(of: width) { resized(width) }
    }
}

extension AgentThreadSplitTests {
    @MainActor @Test(arguments: [false, true], [false, true])
    func focusedDividerHandlesEscapeOnlyForDockedSideChat(side: Bool, useArrows: Bool) async throws {
        // Test without a header cancel shortcut. An empty Side Chat may
        // receive focus on the divider before that shortcut is available.
        var closes = 0
        var widths = [Int]()
        let split = DividerFixture(side: side, dismiss: { closes += 1 }, resized: { widths.append($0) })
        // Match the signed drag test's viewport. Here AppKit's key loop and
        // accessibility actions exercise the divider in a hidden window.
        let scale: CGFloat = 0.8
        let view = HostedView(split.workspaceScale(scale).environment(\.accessibilityEnabled, true),
                              width: 1105 * scale, height: 730 * scale)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        func frame() -> CGRect? {
            view.widgetElements().first { $0.id == "agent-rail-divider" }?.frame
        }
        func key(_ code: UInt16, _ text: String, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            view.window.sendEvent(event)
        }
        func matches(_ width: Int) -> Bool {
            guard let rect = frame(), !rect.isEmpty else { return false }
            let hit = view.host.accessibilityHitTest(CGPoint(x: rect.midX, y: rect.midY)) as AnyObject?
            return hit?.accessibilityIdentifier?() == "agent-rail-divider" &&
                hit?.accessibilityValueDescription?() == "\(width) points"
        }
        let initial = side ? 408 : 300
        try await view.wait(for: "divider accepts a hit at its initial width") { matches(initial) }
        let screen = try #require(frame())
        let center = CGPoint(x: screen.midX, y: screen.midY)
        let handle = try #require(view.host.accessibilityHitTest(center) as AnyObject?)
        view.window.selectNextKeyView(nil)
        let focused = try #require(view.window.firstResponder as? NSView)
        try #require(focused.isDescendant(of: view.host))
        let bounds = focused.convert(focused.bounds, to: nil)
        let point = view.window.convertPoint(toScreen: CGPoint(x: bounds.midX, y: bounds.midY))
        let focusHit = view.host.accessibilityHitTest(point) as AnyObject?
        try #require(focusHit?.accessibilityIdentifier?() == "agent-rail-divider")

        // Tasks starts at its upper limit. Shrink it before testing the
        // left arrow. Side Chat has room to expand from its saved width.
        if side { _ = handle.accessibilityPerformIncrement?() }
        else { _ = handle.accessibilityPerformDecrement?() }
        try await view.wait(for: "accessibility adjustment") { !widths.isEmpty }
        let expected = initial + (side ? 16 : -16)
        let travel = CGFloat(initial - expected) * scale
        try #require(widths == [expected])
        try await view.wait(for: "resized divider") { matches(expected) }
        let moved = try #require(frame())
        #expect(abs(moved.midX - screen.midX - travel) <= 1)
        if useArrows {
            try key(123, "\u{f702}", modifiers: [.function, .numericPad])
            try await view.wait(for: "left arrow delivery") { widths.count >= 2 }
            try #require(widths == [expected, expected + 16])
            try key(124, "\u{f703}", modifiers: [.function, .numericPad])
            try await view.wait(for: "right arrow delivery") { widths.count >= 3 }
            try #require(widths == [expected, expected + 16, expected])
        }
        try key(53, "\u{1b}", modifiers: .option)
        #expect(closes == 0)
        try key(53, "\u{1b}")
        #expect(closes == (side ? 1 : 0))
    }
}
