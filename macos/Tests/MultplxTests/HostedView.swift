import SwiftUI
import Testing

/// Native controls can ask the window for mouse-up while still handling
/// mouse-down. Keep pending events local to this window. Posting to the application
/// queue can stop Swift Testing's main run loop before the process writes its results.
@MainActor
final class HostedWindow: NSWindow {
    private var pending: [NSEvent] = []
    private var pointerOnly = false
    private var trackingDelivery: NSEvent?
    private(set) var lastMessageRoute = ""

    // On an inactive titled window, AppKit may use a first click for
    // activation instead of offering it to the text's gesture recognizers.
    // The invisible host must not take focus for a synthetic message click.
    // A test can exercise a focused document without taking keyboard focus.
    var simulatesKeyWindow = false
    override var isKeyWindow: Bool { simulatesKeyWindow || super.isKeyWindow }
    override var canBecomeKey: Bool { !simulatesKeyWindow && !pointerOnly && super.canBecomeKey }

    func sendClick(down: NSEvent, drag: NSEvent?, up: NSEvent, pointerOnly: Bool = false,
                   dispatch: (NSEvent) -> Void) {
        self.pointerOnly = pointerOnly
        defer { self.pointerOnly = false }
        if pointerOnly { lastMessageRoute = " [active=\(NSApp.isActive) key=\(isKeyWindow)" }
        // Arm the entire gesture before AppKit enters synchronous mouse tracking.
        pending = [drag, up].compactMap { $0 }
        dispatch(down)
        while !pending.isEmpty { dispatch(pending.removeFirst()) }
        if pointerOnly { lastMessageRoute += " keyAfter=\(isKeyWindow)]" }
    }

    override func sendEvent(_ event: NSEvent) {
        // This exact event is on its way to a control's nextEvent call.
        // Let that call deliver it, rather than invoking the control twice.
        if event === trackingDelivery {
            lastMessageRoute += event.type == .leftMouseUp ? " routed-up" : " routed-drag"
            trackingDelivery = nil
            return
        }
        if pointerOnly {
            switch event.type {
            case .leftMouseDown: lastMessageRoute += " down"
            case .leftMouseDragged: lastMessageRoute += " drag"
            case .leftMouseUp: lastMessageRoute += " up"
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue: Bool) -> NSEvent? {
        if mode == .eventTracking, let index = pending.firstIndex(where: {
            mask.contains($0.type == .leftMouseDragged ? .leftMouseDragged : .leftMouseUp)
        }) {
            let event = pending[index]
            // A control asking only for up must not receive a skipped drag afterward.
            if dequeue {
                if pointerOnly { lastMessageRoute += event.type == .leftMouseUp ? " tracked-up" : " tracked-drag" }
                let consumed = pending.prefix(index + 1)
                pending.removeFirst(index + 1)
                // Synchronous tracking took these events before the ordinary
                // dispatch loop could route them through the application.
                // Preserve the entire sequence, even a drag skipped by a
                // control waiting only for up. A peek never sends anything.
                if pointerOnly {
                    for next in consumed {
                        trackingDelivery = next
                        NSApplication.shared.sendEvent(next)
                        if trackingDelivery != nil {
                            Issue.record("Tracked mouse event did not return to the fixture window")
                            trackingDelivery = nil
                        }
                    }
                }
            }
            return event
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
        try click(point, draggingTo: nil, dispatch: window.sendEvent)
    }

    /// Let a native selection loop take its own drag and release. Forwarding
    /// dequeued events through the app can leave a recognizer tracking the
    /// previous gesture during the next mouse-down.
    func drag(from start: CGPoint, to end: CGPoint) throws {
        try click(start, draggingTo: end, dispatch: window.sendEvent)
    }

    /// Message observers need AppKit's normal local-event path, including drag cancellation.
    func clickMessage(_ point: CGPoint, draggingTo destination: CGPoint? = nil,
                      releasingAt release: CGPoint? = nil) throws {
        try click(point, draggingTo: destination, releasingAt: release,
                  pointerOnly: true, dispatch: NSApplication.shared.sendEvent)
    }

    private func click(_ point: CGPoint, draggingTo destination: CGPoint?, releasingAt release: CGPoint? = nil,
                       pointerOnly: Bool = false,
                       dispatch: (NSEvent) -> Void) throws {
        host.layoutSubtreeIfNeeded()
        func mouse(_ type: NSEvent.EventType, at location: CGPoint) throws -> NSEvent {
            try #require(host.bounds.contains(location))
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: host.convert(location, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            try #require(event.window === window)
            return event
        }
        try window.sendClick(down: mouse(.leftMouseDown, at: point),
                             drag: destination.map { try mouse(.leftMouseDragged, at: $0) },
                             up: mouse(.leftMouseUp, at: release ?? destination ?? point),
                             pointerOnly: pointerOnly, dispatch: dispatch)
    }

    /// SwiftUI can commit an event on the next run loop turn or after an animation.
    func wait(for description: String, fileID: String = #fileID, filePath: String = #filePath,
              line: Int = #line, column: Int = #column, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for \(description)\(window.lastMessageRoute)",
                         sourceLocation: SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column))
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Match a native control that consumes mouse-up during mouse-down tracking,
/// then a SwiftUI control that expects the ordinary separate delivery.
@Test @MainActor func hostedClickReleasesTrackingAndOrdinaryControlsExactlyOnce() async throws {
    try await PromptTrackingLoop().run { try checkClickRouting() }
}

@MainActor private func checkClickRouting() throws {
    final class Probe: NSView {
        var track = true
        var trackDrag = false
        var keyEligibleOnDown: Bool?
        var receivedUp: NSEvent?
        enum Delivery { case trackedDrag, trackedUp, ordinaryDrag, ordinaryUp }
        var events: [Delivery] = []
        func takeEvents() -> [Delivery] {
            defer { events.removeAll() }
            return events
        }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            keyEligibleOnDown = window?.canBecomeKey
            guard track, let window else { return }
            if trackDrag, let drag = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                                      until: .distantPast, inMode: .eventTracking, dequeue: true) {
                #expect(drag.type == .leftMouseDragged)
                #expect(drag.window === window)
                events.append(.trackedDrag)
            }
            let peek = window.nextEvent(matching: .leftMouseUp, until: .distantPast,
                                        inMode: .eventTracking, dequeue: false)
            if let up = window.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 0.2),
                                         inMode: .eventTracking, dequeue: true),
               up === peek, up.window === window {
                receivedUp = up
                events.append(.trackedUp)
            }
        }

        override func mouseDragged(with event: NSEvent) { events.append(.ordinaryDrag) }
        override func mouseUp(with event: NSEvent) {
            receivedUp = event
            events.append(.ordinaryUp)
        }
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
    #expect(control.keyEligibleOnDown == true)
    #expect(control.takeEvents() == [.trackedUp])
    control.track = false
    try view.click(point)
    #expect(control.takeEvents() == [.ordinaryUp])

    // Local event monitors and synchronous tracking must coexist on the message path.
    var observed = [NSEvent]()
    let monitor = try #require(NSEvent.addLocalMonitorForEvents(
        matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
    ) { event in
        if event.window === view.window { observed.append(event) }
        return event
    })
    defer { NSEvent.removeMonitor(monitor) }
    func verifyDelivery(drag: Bool = false) {
        let expected: [NSEvent.EventType] = drag
            ? [.leftMouseDown, .leftMouseDragged, .leftMouseUp] : [.leftMouseDown, .leftMouseUp]
        #expect(observed.map(\.type) == expected)
        #expect(observed.last === control.receivedUp)
        observed.removeAll()
    }
    control.track = true
    try view.clickMessage(point)
    verifyDelivery()
    #expect(control.keyEligibleOnDown == false)
    #expect(view.window.canBecomeKey)
    #expect(control.takeEvents() == [.trackedUp])
    control.track = false
    try view.clickMessage(point)
    verifyDelivery()
    #expect(control.takeEvents() == [.ordinaryUp])
    let destination = CGPoint(x: 75, y: 50)
    try view.clickMessage(point, draggingTo: destination)
    verifyDelivery(drag: true)
    #expect(control.takeEvents() == [.ordinaryDrag, .ordinaryUp])
    control.track = true
    try view.clickMessage(point, draggingTo: destination)
    verifyDelivery(drag: true)
    #expect(control.takeEvents() == [.trackedUp])
    control.trackDrag = true
    try view.clickMessage(point, draggingTo: destination)
    verifyDelivery(drag: true)
    #expect(control.takeEvents() == [.trackedDrag, .trackedUp])

    view.window.simulatesKeyWindow = true
    try view.drag(from: point, to: destination)
    #expect(control.takeEvents() == [.trackedDrag, .trackedUp])
    #expect(observed.isEmpty)
    control.track = false
    try view.clickMessage(point)
    verifyDelivery()
    #expect(control.takeEvents() == [.ordinaryUp])
}
