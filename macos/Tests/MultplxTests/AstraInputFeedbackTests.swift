import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct AstraInputFeedbackTests {
    private struct NativeFocusProbe: View {
        @Environment(\.isFocusEffectEnabled) private var enabled
        let report: (Bool) -> Void

        var body: some View {
            Color.clear.allowsHitTesting(false).accessibilityHidden(true)
                .onChange(of: enabled, initial: true) { _, value in report(value) }
        }
    }

    private struct Subject: View {
        @FocusState private var focused: Bool
        let toolbar: Bool
        let nativeEffect: (Bool) -> Void
        let press: () -> Void
        var body: some View {
            Group {
                if toolbar {
                    WorkspaceToolbarButton(symbol: "search", label: "Find", action: press)
                } else {
                    Button(action: press) {
                        Text("Test").frame(width: 36, height: 32).contentShape(Rectangle())
                            .background { NativeFocusProbe(report: nativeEffect) }
                    }.astraButtonStyle(.plain)
                }
            }
            .focusable()
            .focused($focused)
            .onAppear { focused = true }
        }
    }

    @Test(arguments: [false, true])
    func iconTabStopHasItsOwnKeyboardCue(_ dark: Bool) async throws {
        let input = AstraInputMode()
        let view = HostedView(
            HStack(spacing: 12) {
                AstraIconButton("Alerts", icon: "bell", minimumTarget: 36) {}
                AstraIconButton("Quit", icon: "power", minimumTarget: 36) {}
            }
                .frame(width: 108, height: 48)
                .background(dark ? Color.black : Color.white)
                .environment(input)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.accessibilityEnabled, true),
            width: 108, height: 48)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.host.layoutSubtreeIfNeeded()
        view.window.selectNextKeyView(nil)
        let first = try #require(view.window.firstResponder as? NSView)
        try #require(first.isDescendant(of: view.host))
        func hasCue(at offset: CGFloat) -> Bool {
            let host = view.host
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: rep)
            let x = Int(offset * CGFloat(rep.pixelsWide) / host.bounds.width)
            guard let color = rep.colorAt(x: x, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return false }
            return abs(color.redComponent - color.blueComponent) < 0.08
                && (dark ? color.redComponent : 1 - color.redComponent) > 0.4
        }
        // AppKit may already have focused the first icon when the window
        // was laid out. Check the actual responder on both sides of Tab.
        let edge = first.convert(first.bounds, to: view.host).minX + 1
        let other: CGFloat = edge < view.host.bounds.midX ? 61 : 13
        try await view.wait(for: "neutral cue on only the focused icon") { hasCue(at: edge) && !hasCue(at: other) }
        view.window.selectNextKeyView(nil)
        let responder = try #require(view.window.firstResponder as? NSView)
        try #require(responder !== first)
        try #require(responder.convert(responder.bounds, to: view.host).minX + 1 == other)
        try await view.wait(for: "Tab moves the cue") { hasCue(at: other) && !hasCue(at: edge) }
        input.observe(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: view.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        try await view.wait(for: "pointer removes the cue") { !hasCue(at: 61) && !hasCue(at: 13) }
        #expect(view.window.firstResponder === responder)
    }

    @Test(arguments: [false, true], [false, true])
    func focusFollowsKeyboardWithoutStealingTheClick(_ dark: Bool, _ toolbar: Bool) async throws {
        var presses = 0
        var nativeEffect: Bool?
        let input = AstraInputMode()
        let view = HostedView(
            Subject(toolbar: toolbar, nativeEffect: { nativeEffect = $0 }) { presses += 1 }
                .frame(width: 60, height: 48)
                .foregroundStyle(dark ? Color.white : Color.black)
                .background(dark ? Color.black : Color.white)
                .astraWindowControls()
                .environment(input)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.accessibilityEnabled, true),
            width: 60, height: 48)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let pointer = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: view.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let tab = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: view.window.windowNumber, context: nil,
            characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        input.observe(pointer)
        try await view.wait(for: "focused button") {
            view.host.layoutSubtreeIfNeeded()
            return view.window.firstResponder is NSView
        }
        let responder = view.window.firstResponder
        func edgeInk() -> CGFloat {
            let host = view.host
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return -1 }
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / host.bounds.width
            return (Int(12 * scale)..<Int(15 * scale)).map { x -> CGFloat in
                guard let color = rep.colorAt(x: x, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return -1 }
                return dark ? color.redComponent : 1 - color.redComponent
            }.max() ?? -1
        }
        if !toolbar {
            try await view.wait(for: "native focus effect suppressed") { nativeEffect == false }
        }
        #expect(edgeInk() < 0.06)
        input.observe(tab)
        try await view.wait(for: "monochrome focus cue") { edgeInk() > 0.4 }
        #expect(view.window.firstResponder === responder)
        input.observe(pointer)
        try await view.wait(for: "no pointer focus box") { edgeInk() < 0.06 }
        try view.click(CGPoint(x: 30, y: 24))
        try await view.wait(for: "single action") { presses == 1 }
        if !toolbar { #expect(nativeEffect == false) }
        #expect(view.window.firstResponder === responder)
        #expect(edgeInk() < 0.06)
    }
}
