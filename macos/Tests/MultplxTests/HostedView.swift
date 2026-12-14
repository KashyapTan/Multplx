import SwiftUI
import Testing

/// Keep SwiftUI mounted for layout and interaction without activating the test process
/// or allowing the test window to receive the user's clicks.
@MainActor
final class HostedView<Content: View> {
    let window: NSWindow
    let host: NSHostingView<Content>

    init(_ content: Content, width: CGFloat = 1080, height: CGFloat = 760) {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: content)
        window.contentView = host
        host.frame = frame
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
    }

    func close() {
        window.contentView = nil
        window.close()
    }

    func views<T: NSView>(_ type: T.Type) -> [T] {
        func collect(_ view: NSView) -> [T] {
            if let match = view as? T { return [match] }
            return view.subviews.flatMap(collect)
        }
        host.layoutSubtreeIfNeeded()
        return collect(host)
    }

    /// Selectable SwiftUI text may be drawn in a view with an accessibility
    /// value instead of an NSTextField. Inspect only this synthetic window.
    func displayedText(_ text: String) -> NSView? {
        displayedText { $0 == text }
    }

    func displayedText(matching matches: (String) -> Bool) -> NSView? {
        func find(_ view: NSView) -> NSView? {
            guard !view.isHidden else { return nil }
            if let field = view as? NSTextField {
                return !field.isEditable && matches(field.stringValue) ? field : nil
            }
            if let value = view.accessibilityValue() as? String, matches(value) { return view }
            for child in view.subviews {
                if let match = find(child) { return match }
            }
            return nil
        }
        host.layoutSubtreeIfNeeded()
        return find(host)
    }

    /// Send events to this host alone, in the SwiftUI view's coordinates.
    func click(_ point: CGPoint) throws {
        host.layoutSubtreeIfNeeded()
        try #require(host.bounds.contains(point))
        let location = host.convert(point, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
        }
    }

    /// SwiftUI can commit an event on the next run loop turn or after an animation.
    func wait(for description: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for \(description)")
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
