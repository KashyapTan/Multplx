import SwiftUI
import Testing

/// Native controls can ask the window for mouse-up while still handling
/// mouse-down. Keep both events local. Posting to the application queue can
/// stop Swift Testing's main run loop before the process writes its results.
@MainActor
final class HostedWindow: NSWindow {
    private var releaseEvent: NSEvent?

    func sendClick(down: NSEvent, up: NSEvent) {
        releaseEvent = up
        sendEvent(down)
        if let releaseEvent {
            self.releaseEvent = nil
            sendEvent(releaseEvent)
        }
    }

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue: Bool) -> NSEvent? {
        if let releaseEvent, mode == .eventTracking, mask.contains(.leftMouseUp) {
            if dequeue { self.releaseEvent = nil }
            return releaseEvent
        }
        return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: dequeue)
    }
}

/// Keep SwiftUI mounted for layout and interaction without activating the test process
/// or allowing the test window to receive the user's clicks.
@MainActor
final class HostedView<Content: View> {
    let window: HostedWindow
    let host: NSHostingView<Content>

    init(_ content: Content, width: CGFloat = 1080, height: CGFloat = 760) {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        window = HostedWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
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
    func displayedText(_ text: String, in root: NSView? = nil) -> NSView? {
        displayedText(in: root) { $0 == text }
    }

    func displayedText(in root: NSView? = nil, matching matches: (String) -> Bool) -> NSView? {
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
        if let root, !root.isDescendant(of: host) || root.isHiddenOrHasHiddenAncestor { return nil }
        return find(root ?? host)
    }

    /// Send events to this host alone, in the SwiftUI view's coordinates.
    func click(_ point: CGPoint) throws {
        host.layoutSubtreeIfNeeded()
        try #require(host.bounds.contains(point))
        let location = host.convert(point, to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        try window.sendClick(down: mouse(.leftMouseDown), up: mouse(.leftMouseUp))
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

/// Match a native control that consumes mouse-up during mouse-down tracking,
/// then a SwiftUI control that expects the ordinary separate delivery.
@Test @MainActor func hostedClickReleasesTrackingAndOrdinaryControlsExactlyOnce() throws {
    final class Probe: NSView {
        var track = true
        var tracked = 0
        var delivered = 0
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard track, let window else { return }
            let peek = window.nextEvent(matching: .leftMouseUp, until: .distantPast,
                                        inMode: .eventTracking, dequeue: false)
            if let up = window.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 0.2),
                                         inMode: .eventTracking, dequeue: true),
               up === peek, up.window === window {
                tracked += 1
            }
        }

        override func mouseUp(with event: NSEvent) { delivered += 1 }
    }
    struct Content: NSViewRepresentable {
        let probe: Probe
        func makeNSView(context: Context) -> Probe { probe }
        func updateNSView(_ view: Probe, context: Context) {}
    }
    let control = Probe()
    let view = HostedView(Content(probe: control), width: 100, height: 100)
    defer { view.close() }
    view.host.layoutSubtreeIfNeeded()
    let point = CGPoint(x: 50, y: 50)
    try #require(view.host.hitTest(point) === control)
    try view.click(point)
    #expect(control.tracked == 1)
    #expect(control.delivered == 0)
    control.track = false
    try view.click(point)
    #expect(control.tracked == 1)
    #expect(control.delivered == 1)
}
