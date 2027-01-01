import ScrollChrome
import SwiftUI

@MainActor
final class StatusPopupWindow: NSPanel {
    private var anchor: NSRect?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var spaceObserver: NSObjectProtocol?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        title = "Workspace activity"
        identifier = NSUserInterfaceItemIdentifier("multplx-status-popup")
        isExcludedFromWindowsMenu = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        // A status item is shared across Spaces. Its popup must also be eligible to appear over another app.
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func placement(below anchor: NSRect, in workArea: NSRect) -> NSRect {
        let gap: CGFloat = 6
        let bounds = workArea.insetBy(dx: gap, dy: gap)
        let preferred = StatusPanel.preferredSize
        let width = min(preferred.width, bounds.width)
        let top = min(anchor.minY - gap, bounds.maxY)
        let height = min(preferred.height, max(0, top - bounds.minY))
        let left = min(max(anchor.midX - width / 2, bounds.minX), bounds.maxX - width)
        return NSRect(x: left, y: top - height, width: width, height: height)
    }

    func present<Content: View>(at frame: NSRect, anchor: NSRect, statusWindow: NSWindow?,
                                @ViewBuilder content: () -> Content) {
        guard !frame.isEmpty else { return }
        let activation = NSApp.currentEvent?.type
        self.anchor = anchor
        let shape = RoundedRectangle(cornerRadius: 14)
        contentViewController = NSHostingController(rootView: content()
            .astraWindowControls()
            .font(.astra(.body))
            .background(.regularMaterial, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false) }
        )
        setFrame(frame, display: false)
        orderFrontRegardless()
        makeKey()
        resolveInitialFocus(activation, assistiveNavigation: NSWorkspace.shared.isVoiceOverEnabled
                            || NSWorkspace.shared.isSwitchControlEnabled)

        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDown) { [weak self, weak statusWindow] event in
            // A child popover can move focus or receive its own mouse
            // event. Let the shared presentation handler close it first.
            guard let self, event.window !== self, !AstraModalMonitor.hasPopover(in: self) else { return event }
            // The status button handles its own second click.
            if let statusWindow, event.window === statusWindow { return event }
            if self.anchor?.contains(NSEvent.mouseLocation) != true { self.dismiss() }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown) { [weak self] event in
            // A system-hosted status button can send its mouse-down here
            // before its own action toggles the panel on mouse-up.
            guard let self else { return }
            if event.type == .leftMouseDown, self.anchor?.contains(NSEvent.mouseLocation) == true { return }
            self.dismiss()
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.charactersIgnoringModifiers == "\u{1b}" {
            cancelOperation(nil)
            return
        }
        super.sendEvent(event)
    }

    override func resignKey() {
        super.resignKey()
        if !AstraModalMonitor.hasPopover(in: self), anchor?.contains(NSEvent.mouseLocation) != true {
            dismiss()
        }
    }

    func dismiss() {
        guard anchor != nil else { return }
        anchor = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        localMonitor = nil
        globalMonitor = nil
        spaceObserver = nil
        orderOut(nil)
        contentViewController = nil
    }
}
