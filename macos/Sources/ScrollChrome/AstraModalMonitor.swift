import SwiftUI

/// An active text editor may have an inline suggestion above its modal.
@MainActor package protocol AstraInlineDismissal: AnyObject {
    func dismissInlineSuggestion() -> Bool
}

/// A presentation opts in with its own safe cancel path. Never infer a button
/// from its position, title, default key equivalent or the window's responder.
@MainActor
package final class AstraModalMonitor {
    package enum Kind { case sheet, confirmation, overlay, application, popover }

    private static var layers: [WeakLayer] = []
    private static var monitor: Any?
    private static weak var pressed: AstraModalMonitor?
    private static var tracking = false

    private struct WeakLayer {
        weak var value: AstraModalMonitor?
    }

    private let kind: Kind
    private weak var window: NSWindow?
    package weak var popoverWindow: NSWindow?
    private weak var previousFocus: NSView?
    package var disabled = false
    package var handlesEscape = true
    fileprivate var focusedEditor: (() -> NSView?)?
    fileprivate var menuKey: ((NSEvent) -> Bool)?
    package var close: () -> Void = {}

    package init(_ kind: Kind) {
        self.kind = kind
    }

    package func attach(to owner: NSWindow?) {
        guard window !== owner else { return }
        let old = window
        if Self.pressed === self { Self.pressed = nil }
        Self.layers.removeAll { $0.value == nil || $0.value === self }
        window = owner
        if let owner {
            if kind == .overlay || kind == .popover {
                if let editor = owner.firstResponder as? NSTextView, editor.isFieldEditor {
                    previousFocus = editor.delegate as? NSView
                } else {
                    previousFocus = owner.firstResponder as? NSView
                }
            }
            Self.layers.append(WeakLayer(value: self))
            Self.install()
        } else {
            if kind == .overlay || kind == .popover, let old, let previousFocus {
                Self.restore(previousFocus, in: old)
            }
            Self.stopIfIdle()
        }
    }

    private static func restore(_ view: NSView, in owner: NSWindow) {
        let revealed = lastLayer(in: owner, kind: .overlay)
        DispatchQueue.main.async { [weak owner, weak view, weak revealed] in
            guard let owner, let view, view.window === owner, !view.isHiddenOrHasHiddenAncestor,
                  owner.attachedSheet == nil, lastLayer(in: owner, kind: .overlay) === revealed,
                  lastLayer(in: owner, kind: .popover) == nil,
                  owner.firstResponder == nil || owner.firstResponder === owner else { return }
            owner.makeFirstResponder(view)
        }
    }

    private static func lastLayer(in owner: NSWindow, kind: Kind) -> AstraModalMonitor? {
        layers.reversed().lazy.compactMap(\.value).first { $0.window === owner && $0.kind == kind }
    }

    // Native popovers can leave keyboard focus in their presenter. Walk
    // the actual presentation chain in either case, including a popover
    // opened by another popover. Do not rely on which window became key.
    private static func topPopover(in window: NSWindow) -> AstraModalMonitor? {
        var layer = lastLayer(in: window, kind: .popover)
            ?? layers.reversed().lazy.compactMap(\.value).first { $0.popoverWindow === window }
        while let surface = layer?.popoverWindow, let nested = lastLayer(in: surface, kind: .popover),
              nested !== layer {
            layer = nested
        }
        return layer
    }

    package static func hasPopover(in presenter: NSWindow) -> Bool {
        lastLayer(in: presenter, kind: .popover) != nil
    }

    package static func activePopover(in presenter: NSWindow) -> NSWindow? {
        topPopover(in: presenter)?.popoverWindow
    }

    private static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
        ) { route($0) ? nil : $0 }
    }

    private static func stopIfIdle() {
        guard layers.isEmpty, !tracking, let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }

    // Consume the entire gesture, even if its sheet disappears, changes
    // destination, becomes busy or is replaced before the mouse comes up.
    package static func route(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown:
            guard let owner = event.window, owner.attachedSheet == nil,
                  (owner.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            let popover = topPopover(in: owner)
            // A filter can open inside another popover and leave first responder
            // in the underlying draft. Only its topmost menu owns navigation.
            if event.keyCode != 53 {
                guard let popover, !popover.disabled, popover.popoverWindow?.attachedSheet == nil else { return false }
                return popover.menuKey?(event) ?? false
            }
            guard event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty else { return false }
            if popover == nil, !event.isARepeat,
               (owner.firstResponder as? AstraInlineDismissal)?.dismissInlineSuggestion() == true { return true }
            let kind: Kind = NSApp.modalWindow === owner ? .application : .overlay
            guard let layer = popover ?? lastLayer(in: owner, kind: kind),
                  layer.handlesEscape, layer.popoverWindow?.attachedSheet == nil else { return false }
            // Check the native first responder at key-down, including before
            // the first edit and while focus is moving between sibling fields.
            if let focusedEditor = layer.focusedEditor {
                guard let editor = focusedEditor(), owner.firstResponder === editor else { return false }
            }
            if !layer.disabled, !event.isARepeat { layer.close() }
            return true
        case .leftMouseDown:
            let layer = outside(event)
            pressed = layer?.disabled == false ? layer : nil
            tracking = layer != nil
            return tracking
        case .leftMouseDragged:
            if tracking { pressed = nil }
            return tracking
        case .leftMouseUp where tracking:
            let candidate = pressed
            tracking = false
            pressed = nil
            if let candidate, candidate === outside(event), !candidate.disabled {
                candidate.close()
            }
            stopIfIdle()
            return true
        default:
            return false
        }
    }

    private static func outside(_ event: NSEvent) -> AstraModalMonitor? {
        guard let hit = event.window else { return nil }
        let point = hit.convertPoint(toScreen: event.locationInWindow)
        if let modal = NSApp.modalWindow {
            guard modal.attachedSheet == nil, !modal.frame.contains(point),
                  let layer = lastLayer(in: modal, kind: .application) else { return nil }
            // AppKit can redirect a blocked window's click to the modal
            // window itself. Only an exposed part of this app counts.
            let overApp = hit.frame.contains(point) || (hit === modal && NSApp.windows.contains {
                $0.isVisible && $0.isOnActiveSpace && !$0.ignoresMouseEvents && $0.frame.contains(point)
            })
            return overApp ? layer : nil
        }
        var top = hit
        while let child = top.attachedSheet { top = child }
        if let popup = topPopover(in: top) {
            guard popup.popoverWindow !== hit, popup.popoverWindow?.attachedSheet == nil,
                  popup.popoverWindow?.frame.contains(point) != true else { return nil }
            return popup
        }
        guard let parent = top.sheetParent, !(top is NSSavePanel), !top.frame.contains(point) else { return nil }
        var root = parent
        while let next = root.sheetParent { root = next }
        guard root.frame.contains(point) || parent.frame.contains(point) else { return nil }

        // Do not let an outer sheet dismiss while an inner alert, panel
        // or overlay owns the interaction.
        if let overlay = lastLayer(in: top, kind: .overlay) { return overlay }
        if let sheet = lastLayer(in: top, kind: .sheet) { return sheet }
        return lastLayer(in: parent, kind: .confirmation)
    }
}

/// The host supplies alert typography without a resource dependency
/// from the shared modal controls back to the application.
@MainActor
package enum AstraChromeTypography {
    package static var prepareAlert: ((NSAlert) -> Void)?
}

extension NSAlert {
    /// The caller names its non-committing response. Some prompts put
    /// Cancel first, while others put Later after the primary action.
    @discardableResult
    package func runModal(outsideCancel response: NSApplication.ModalResponse) -> NSApplication.ModalResponse {
        AstraChromeTypography.prepareAlert?(self)
        let layer = AstraModalMonitor(.application)
        layer.close = { NSApp.stopModal(withCode: response) }
        layer.attach(to: window)
        defer { layer.attach(to: nil) }
        return runModal()
    }
}

package struct AstraModalAnchor: NSViewRepresentable {
    let kind: AstraModalMonitor.Kind
    private var popover: AstraModalMonitor?
    private var surface = false
    private var menuKey: ((NSEvent) -> Bool)?
    let disabled: Bool
    let handlesEscape: Bool
    let focusedEditor: (() -> NSView?)?
    let close: () -> Void

    package init(_ kind: AstraModalMonitor.Kind, disabled: Bool = false, handlesEscape: Bool = true,
                 focusedEditor: (() -> NSView?)? = nil, close: @escaping () -> Void) {
        self.kind = kind
        self.disabled = disabled
        self.handlesEscape = handlesEscape
        self.focusedEditor = focusedEditor
        self.close = close
    }

    init(popover: AstraModalMonitor, surface: Bool = false, menuKey: ((NSEvent) -> Bool)? = nil,
         close: @escaping () -> Void = {}) {
        self.init(.popover, close: close)
        self.popover = popover
        self.surface = surface
        self.menuKey = menuKey
    }

    package final class Anchor: NSView {
        fileprivate var layerMonitor: AstraModalMonitor?
        fileprivate var surface = false
        package override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if surface { layerMonitor?.popoverWindow = window }
            else { layerMonitor?.attach(to: window) }
        }

        package override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    // Only window attachment matters. A full-size native background
    // can hide SwiftUI scroll content from accessibility hit testing.
    package func sizeThatFits(_ proposal: ProposedViewSize, nsView: Anchor, context: Context) -> CGSize? {
        .zero
    }

    package func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.layerMonitor = popover ?? AstraModalMonitor(kind)
        view.surface = surface
        return view
    }

    package func updateNSView(_ view: Anchor, context: Context) {
        guard !view.surface else { return }
        view.layerMonitor?.disabled = disabled
        view.layerMonitor?.handlesEscape = handlesEscape
        view.layerMonitor?.focusedEditor = focusedEditor
        view.layerMonitor?.menuKey = menuKey
        view.layerMonitor?.close = close
    }

    package static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        if view.surface { view.layerMonitor?.popoverWindow = nil }
        else {
            view.layerMonitor?.attach(to: nil)
            view.layerMonitor?.menuKey = nil
            view.layerMonitor?.focusedEditor = nil
            view.layerMonitor?.close = {}
        }
        view.layerMonitor = nil
    }
}

extension View {
    /// Register only the presenting window, and only while its own native
    /// confirmation is being shown. Dismiss by resetting presentation state.
    package func astraConfirmationDismissal(_ presented: Binding<Bool>) -> some View {
        background {
            if presented.wrappedValue {
                AstraModalAnchor(.confirmation) { presented.wrappedValue = false }
                    .accessibilityHidden(true)
            }
        }
    }
}
