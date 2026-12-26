import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct AstraModalTests {
    @MainActor @Observable fileprivate final class State {
        var showing = false
        var confirming = false
        var nested = false
        var workspaceClicks = 0
        var decisions = 0
        var closes = 0
        var locked = false

        func close() {
            closes += 1
            showing = false
        }
    }

    private struct Fixture: View {
        @Bindable var state: State

        var body: some View {
            Color.gray.contentShape(Rectangle())
                .onTapGesture { state.workspaceClicks += 1 }
                .sheet(isPresented: $state.showing) {
                    Text(state.locked ? "Saving" : "Ready")
                        .frame(width: 380, height: 260)
                        .interactiveDismissDisabled()
                        .astraModalClose(disabled: state.locked, close: state.close)
                        .sheet(isPresented: $state.nested) {
                            Text("Detail").frame(width: 200, height: 130).astraModalClose()
                        }
                        .astraAlert("Confirm action?", isPresented: $state.confirming) {
                            Button("Approve") { state.decisions += 1 }
                            Button("Decline", role: .destructive) { state.decisions += 1 }
                            Button("Cancel", role: .cancel) {}
                        }
                }
        }
    }

    @Test func nativeBackdropDismissesOnlyTopmostWithoutDecisionOrClickThrough() async throws {
        let state = State()
        let view = HostedView(Fixture(state: state))
        defer { view.close() }
        view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))
        view.host.layoutSubtreeIfNeeded()
        let point = CGPoint(x: 18, y: 24)
        state.locked = true
        state.showing = true
        try await view.wait(for: "outer sheet") { view.window.attachedSheet?.contentView != nil }
        let outer = try #require(view.window.attachedSheet)
        outer.ignoresMouseEvents = true
        outer.alphaValue = 0
        outer.contentView?.layoutSubtreeIfNeeded()
        try view.clickMessage(point)
        #expect(state.closes == 0)
        #expect(state.workspaceClicks == 0)
        state.locked = false
        state.nested = true
        try await view.wait(for: "nested detail") { outer.attachedSheet?.contentView != nil }
        let detail = try #require(outer.attachedSheet)
        detail.ignoresMouseEvents = true
        detail.alphaValue = 0
        detail.contentView?.layoutSubtreeIfNeeded()
        try view.clickMessage(point)
        try await view.wait(for: "only detail dismissed") { !state.nested && outer.attachedSheet == nil }
        #expect(view.window.attachedSheet === outer)
        #expect(state.closes == 0)
        #expect(state.workspaceClicks == 0)

        state.confirming = true
        try await view.wait(for: "inner confirmation") { outer.attachedSheet?.defaultButtonCell != nil }
        let inner = try #require(outer.attachedSheet)
        inner.ignoresMouseEvents = true
        inner.alphaValue = 0

        try view.clickMessage(point)
        try await view.wait(for: "only confirmation dismissed") { !state.confirming && outer.attachedSheet == nil }
        #expect(view.window.attachedSheet === outer)
        #expect(state.closes == 0)
        #expect(state.decisions == 0)
        try view.clickMessage(point, draggingTo: CGPoint(x: 200, y: 120))
        #expect(state.closes == 0)
        try view.clickMessage(point)
        try await view.wait(for: "outer sheet dismissed") { view.window.attachedSheet == nil }
        #expect(state.closes == 1)
        #expect(state.decisions == 0)
        #expect(state.workspaceClicks == 0)
    }

    @Test func popoverWinsEscapeAndOutsideClickEvenWithFocusInThePresenter() async throws {
        let state = State()
        let owner = HostedView(Color.gray.contentShape(Rectangle()).onTapGesture { state.workspaceClicks += 1 })
        let popup = HostedView(Color.gray.contentShape(Rectangle()).onTapGesture { state.decisions += 1 },
                               width: 180, height: 140)
        let detail = HostedView(Color.clear)
        defer { detail.close(); popup.close(); owner.close() }
        owner.window.setFrameOrigin(CGPoint(x: -12_000, y: -12_000))
        popup.window.setFrameOrigin(CGPoint(x: -14_000, y: -12_000))
        detail.window.setFrameOrigin(CGPoint(x: -16_000, y: -12_000))
        let settings = AstraModalMonitor(.overlay)
        settings.attach(to: owner.window)
        settings.close = { state.closes += 1 }
        defer { settings.attach(to: nil) }
        let filters = AstraModalMonitor(.popover)
        filters.attach(to: owner.window)
        filters.popoverWindow = popup.window
        var filterCloses = 0
        filters.close = { filterCloses += 1 }
        defer { filters.attach(to: nil) }
        let inner = AstraModalMonitor(.popover)
        inner.attach(to: popup.window)
        inner.popoverWindow = detail.window
        var innerCloses = 0
        inner.close = { innerCloses += 1 }
        defer { inner.attach(to: nil) }

        func escape(_ window: NSWindow, repeated: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: repeated, keyCode: 53
            ))
            NSApplication.shared.sendEvent(event)
        }

        try escape(owner.window)
        try escape(detail.window)
        try escape(popup.window)
        #expect(innerCloses == 3)
        #expect(filterCloses == 0)
        #expect(state.closes == 0)
        inner.attach(to: nil)
        try escape(owner.window, repeated: true)
        #expect(filterCloses == 0)
        try escape(owner.window)
        try escape(popup.window)
        #expect(filterCloses == 2)
        let target = CGPoint(x: 18, y: 20)
        try popup.clickMessage(target)
        try await popup.wait(for: "inside popover") { state.decisions == 1 }
        #expect(filterCloses == 2)
        try owner.clickMessage(target)
        #expect(filterCloses == 3)
        #expect(state.workspaceClicks == 0)
        #expect(state.closes == 0)
        filters.attach(to: nil)
        try owner.clickMessage(target)
        try await owner.wait(for: "subsequent click reaches presenter") { state.workspaceClicks == 1 }
        try escape(owner.window)
        #expect(state.closes == 1)
    }

    @Test func customBackdropProtectsControlsAndRestoresKeyboardFocus() async throws {
        let state = State()
        let view = HostedView(
            Color.gray.contentShape(Rectangle()).onTapGesture { state.workspaceClicks += 1 }
                .overlay {
                    ZStack {
                        AstraModalBackdrop(close: state.close)
                        Color.white.frame(width: 80, height: 60).onTapGesture { state.decisions += 1 }
                    }
                }, width: 300, height: 200
        )
        defer { view.close() }
        try await view.wait(for: "backdrop anchor") { !view.views(AstraModalAnchor.Anchor.self).isEmpty }
        try view.clickMessage(CGPoint(x: 150, y: 100))
        try await view.wait(for: "inside click") { state.decisions == 1 }
        #expect(state.closes == 0)
        try view.clickMessage(CGPoint(x: 12, y: 20))
        try await view.wait(for: "outside click") { state.closes == 1 }
        #expect(state.workspaceClicks == 0)
        #expect(state.decisions == 1)

        let other = HostedView(Color.clear)
        defer { other.close() }
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        other.host.addSubview(input)
        try #require(other.window.makeFirstResponder(input))
        let first = AstraModalMonitor(.overlay)
        first.attach(to: other.window)
        defer { first.attach(to: nil) }
        first.close = { state.closes += 1 }
        let second = AstraModalMonitor(.overlay)
        second.attach(to: other.window)
        defer { second.attach(to: nil) }
        second.close = { state.closes += 10 }
        try #require(other.window.makeFirstResponder(nil))
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: other.window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        second.handlesEscape = false
        #expect(!AstraModalMonitor.route(escape))
        second.handlesEscape = true
        second.disabled = true
        #expect(AstraModalMonitor.route(escape))
        #expect(state.closes == 1)
        second.disabled = false
        #expect(AstraModalMonitor.route(escape))
        #expect(state.closes == 11)
        second.attach(to: nil)
        try await other.wait(for: "restored focus") { other.window.firstResponder === input }
        #expect(AstraModalMonitor.route(escape))
        #expect(state.closes == 12)
        #expect(state.workspaceClicks == 0)
    }
}
