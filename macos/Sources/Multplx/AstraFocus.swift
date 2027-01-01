import SwiftUI

/// This observes input modality only. It never consumes an event, changes the
/// responder or records text. Only the focused control observes the change.
@MainActor @Observable
final class AstraInputMode {
    static let shared = AstraInputMode()
    private(set) var keyboard = true
    @ObservationIgnored private var monitor: Any?

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            self?.observe(event)
            return event
        }
    }

    func observe(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if keyboard { keyboard = false }
        case .keyDown:
            // Typing into a field that just received a click keeps its caret.
            // Resume visible keyboard navigation on Tab, arrows or a shortcut.
            if !keyboard && ([48, 115, 116, 119, 121, 123, 124, 125, 126].contains(event.keyCode)
                || event.modifierFlags.contains(.command)) { keyboard = true }
        default: break
        }
    }
}

extension View {
    func astraKeyboardFocus(inverted: Bool = false, controlFocused: Bool? = nil) -> some View {
        modifier(AstraKeyboardFocus(inverted: inverted, controlFocused: controlFocused))
    }
}

private struct AstraKeyboardFocus: ViewModifier {
    let inverted: Bool
    let controlFocused: Bool?
    @Environment(AstraInputMode.self) private var input: AstraInputMode?
    @Environment(\.isFocused) private var focused
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        // A control that owns its Tab stop reports focus directly. The
        // environment describes a surrounding focus region, if any.
        let hasFocus = controlFocused ?? focused
        content
            // Suppress the ring on the control itself. Disabling it on the
            // entire window also removes accessibility targets in scroll views.
            .focusEffectDisabled(controlFocused != nil || focused || !(input ?? .shared).keyboard)
            .overlay {
                if hasFocus && enabled && (input ?? .shared).keyboard {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder((inverted ? AstraStyle.base : Color.primary).opacity(contrast == .increased ? 1 : 0.72),
                                      lineWidth: contrast == .increased ? 2 : 1.5)
                        .shadow(color: inverted ? AstraStyle.text : AstraStyle.base, radius: 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

/// Only buttons belonging to alerts created by Multplx opt in. Leave
/// AppKit in charge of shortcuts, tracking, default actions and hit testing.
final class AstraAlertFeedback: NSView {
    static func install(on button: NSButton) {
        guard !button.subviews.contains(where: { $0 is AstraAlertFeedback }) else { return }
        button.focusRingType = .none
        let feedback = AstraAlertFeedback(frame: button.bounds)
        feedback.autoresizingMask = [.width, .height]
        feedback.setAccessibilityElement(false)
        button.addSubview(feedback)
        feedback.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: feedback))
    }

    private var showsFocus = false
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didUpdateNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(updateFocus),
            name: NSWindow.didUpdateNotification, object: window)
    }

    @objc private func updateFocus() {
        let show = window?.firstResponder === superview && AstraInputMode.shared.keyboard
        if show != showsFocus { showsFocus = show; needsDisplay = true }
    }

    override func mouseEntered(with event: NSEvent) {
        guard let button = superview as? NSButton else { return }
        button.alphaValue = AstraControlAppearance.hoverOpacity(
            enabled: button.isEnabled, hovered: true,
            increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }
    override func mouseExited(with event: NSEvent) { superview?.alphaValue = 1 }

    override func draw(_ dirtyRect: NSRect) {
        guard showsFocus else { return }
        NSColor.labelColor.setStroke()
        let cue = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 3), xRadius: 6, yRadius: 6)
        cue.lineWidth = 1.5
        cue.stroke()
    }
}
