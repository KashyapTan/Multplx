import SwiftUI

private struct ActiveChatMessage: EnvironmentKey {
    static var defaultValue: Binding<String?> { .constant(nil) }
}

extension EnvironmentValues {
    var activeChatMessage: Binding<String?> {
        get { self[ActiveChatMessage.self] }
        set { self[ActiveChatMessage.self] = newValue }
    }
}

/// Render at the viewport, outside the row's layout. Opening metadata never
/// changes the measured transcript or leaves copy buttons in the tab order.
struct ChatTrayAnchor: PreferenceKey {
    struct Item {
        let id: String
        let bounds: Anchor<CGRect>
        let trailing: Bool
        let body: AnyView
        var viewport: Anchor<CGRect>?
    }

    static var defaultValue: Item? { nil }
    static func reduce(value: inout Item?, nextValue: () -> Item?) {
        if let item = nextValue() { value = item }
    }
}

struct ChatTrayLayout: Layout {
    let row: CGRect
    let compact: Bool
    let trailing: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let tray = subviews.first else { return }
        let width = min(450, bounds.width)
        let size = tray.sizeThatFits(.init(width: width, height: nil))
        tray.place(at: origin(in: bounds, size: size), anchor: .topLeading, proposal: .init(width: width, height: nil))
    }

    func origin(in bounds: CGRect, size: CGSize) -> CGPoint {
        let preferredX = trailing ? row.maxX - size.width : row.minX
        let x = min(max(0, preferredX), max(0, bounds.width - size.width))
        let above = row.minY - size.height - 6
        let y = above >= 0 ? above : min(row.maxY + 6, max(0, bounds.height - size.height))
        return CGPoint(x: bounds.minX + x, y: bounds.minY + (compact ? -size.height - 6 : y))
    }
}

private struct ChatMessageSurface: ViewModifier {
    let compact: Bool
    @State private var active: String?
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .environment(\.activeChatMessage, $active)
            .overlayPreferenceValue(ChatTrayAnchor.self) { anchor in
                if let anchor, anchor.id == active {
                    GeometryReader { proxy in
                        let row = proxy[anchor.bounds]
                        let viewport = anchor.viewport.map { proxy[$0] } ?? CGRect(origin: .zero, size: proxy.size)
                        if row.intersects(viewport) {
                            ChatTrayLayout(row: row, compact: compact, trailing: anchor.trailing) {
                                anchor.body.id(anchor.id)
                            }
                        }
                    }
                }
            }
            .onChange(of: enabled) { _, enabled in if !enabled { active = nil } }
            .onDisappear { active = nil }
    }
}

extension View {
    func chatMessageSurface(compact: Bool = false) -> some View {
        modifier(ChatMessageSurface(compact: compact))
    }
}

/// A SwiftUI Button around Text disables native selection. Leave the text as
/// the hit target and observe local single clicks in visible message bounds.
/// Never consume an event or change the first responder.
struct ChatMessageHitArea: NSViewRepresentable {
    var messageID: String?
    let action: (() -> Void)?
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) {
        view.messageID = messageID
        view.action = action
        view.available = enabled
    }
    static func dismantleNSView(_ view: Area, coordinator: ()) { view.detach() }

    final class Area: NSView {
        var action: (() -> Void)?
        var messageID: String? {
            didSet { if messageID != oldValue { cancelPress() } }
        }
        var available = true {
            didSet { if !available { cancelPress() } }
        }
        private static let areas = NSHashTable<Area>.weakObjects()
        private static var monitor: Any?
        private static var pressed: Press? {
            didSet { if let oldValue { NotificationCenter.default.removeObserver(oldValue) } }
        }

        @MainActor private final class Press: NSObject {
            weak var area: Area?
            let down: NSEvent

            init(_ area: Area, down: NSEvent) {
                self.area = area
                self.down = down
                super.init()
                NotificationCenter.default.addObserver(self, selector: #selector(cancel(_:)),
                                                       name: NSWindow.didResignKeyNotification, object: down.window)
            }

            @objc private func cancel(_ notification: Notification) {
                if Area.pressed === self { Area.pressed = nil }
            }

            func finish(_ up: NSEvent) {
                guard Area.pressed === self else { return }
                Area.pressed = nil
                // Text centers can be fractional while the release lands at
                // the nearest point. A drag cancels the press before this check.
                let start = down.locationInWindow
                let end = up.locationInWindow
                func matches(_ from: CGFloat, _ to: CGFloat) -> Bool {
                    from == to || (to == to.rounded() && abs(to - from) <= 0.5)
                }
                guard up.type == .leftMouseUp, up.timestamp >= down.timestamp,
                      up.window === down.window,
                      matches(start.x, end.x), matches(start.y, end.y),
                      let area, area.contains(down), area.contains(up) else { return }
                area.action?()
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { detach(); return }
            Self.areas.add(self)
            guard Self.monitor == nil else { return }
            Self.monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
            ) { event in
                Self.track(event)
                return event
            }
        }

        private func cancelPress() {
            if Self.pressed?.area === self { Self.pressed = nil }
        }

        func detach() {
            cancelPress()
            Self.areas.remove(self)
            if Self.areas.allObjects.isEmpty, let monitor = Self.monitor {
                NSEvent.removeMonitor(monitor)
                Self.monitor = nil
            }
        }

        private func contains(_ event: NSEvent) -> Bool {
            guard available, let window, event.window === window, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor else { return false }
            return bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil))
        }

        private static func track(_ event: NSEvent) {
            switch event.type {
            case .leftMouseDown:
                pressed = nil
                guard event.clickCount == 1,
                      event.modifierFlags.intersection([.shift, .control, .command, .option]).isEmpty else { return }
                let hits = areas.allObjects.filter { $0.contains(event) }
                // The tray registers a non-actionable area, protecting the row under it.
                guard hits.count == 1, let area = hits.first, area.action != nil else { return }
                let press = Press(area, down: event)
                pressed = press
                // Selectable text can take mouse-up inside mouseDown using nextEvent.
                // That release becomes the window's current event without passing
                // through local monitors. Check once after native tracking exits.
                RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak press] in
                    MainActor.assumeIsolated {
                        guard let press, let up = press.area?.window?.currentEvent,
                              up.type == .leftMouseUp, up.timestamp >= press.down.timestamp else { return }
                        press.finish(up)
                    }
                }
            case .leftMouseUp:
                guard let pressed else { return }
                Task { @MainActor [weak pressed] in pressed?.finish(event) }
            default:
                pressed = nil // A drag cancels the pending click.
            }
        }
    }
}
