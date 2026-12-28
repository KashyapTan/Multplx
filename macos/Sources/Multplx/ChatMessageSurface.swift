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
        var transcriptEnd: Anchor<CGPoint>?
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
    var transcriptEnd: CGFloat?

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
        let y: CGFloat
        if compact {
            y = -size.height - 6
        } else if let transcriptEnd, transcriptEnd + 6 + size.height <= bounds.height {
            // Prefer free space under the last message to covering the preceding prompt.
            y = transcriptEnd + 6
        } else {
            y = above >= 0 ? above : min(row.maxY + 6, max(0, bounds.height - size.height))
        }
        return CGPoint(x: bounds.minX + x, y: bounds.minY + y)
    }
}

private struct ChatMessageSurface: ViewModifier {
    let compact: Bool
    @State private var active: String?
    @Environment(\.askInSideChat) private var ask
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
                            ChatTrayLayout(row: row, compact: compact, trailing: anchor.trailing,
                                           transcriptEnd: anchor.transcriptEnd.map { proxy[$0].y }) {
                                anchor.body.id(anchor.id)
                                    #if MULTPLX_UI_TESTS
                                    .onAppear { ChatClickDiagnostics.record(.shown) }
                                    .onDisappear { ChatClickDiagnostics.record(.hidden) }
                                    #endif
                            }
                        }
                    }
                }
            }
            .overlayPreferenceValue(AnswerSelectionAnchor.self) { item in
                if let item, let ask, enabled, active == nil, !compact {
                    AnswerSelectionButton(item: item, ask: ask)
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
        private weak var observer: ClickObserver?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let root = window?.contentView else { detach(); return }
            if observer?.view === root { return }
            detach()
            let click = root.gestureRecognizers.compactMap { $0 as? ClickObserver }.first ?? ClickObserver()
            if click.view == nil { click.install(on: root) }
            observer = click
            click.areas.add(self)
        }

        private func cancelPress() {
            if observer?.press?.area === self { observer?.invalidate() }
        }

        func detach() {
            guard let observer else { return }
            cancelPress()
            observer.areas.remove(self)
            if observer.areas.count == 0 { observer.uninstall() }
            self.observer = nil
        }

        private func contains(_ event: NSEvent) -> Bool {
            guard available, let window, event.window === window, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor else { return false }
            return bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil))
        }

        @MainActor private final class Press {
            weak var area: Area?
            let down: NSEvent

            init(_ area: Area, down: NSEvent) {
                self.area = area
                self.down = down
            }

            func finish(_ up: NSEvent) {
                // A system release can round the text center to a whole point.
                // Even a fractional drag invalidates the press before this check.
                let start = down.locationInWindow
                let end = up.locationInWindow
                func matches(_ from: CGFloat, _ to: CGFloat) -> Bool {
                    from == to || (to == to.rounded() && abs(to - from) <= 0.5)
                }
                guard up.type == .leftMouseUp, up.timestamp >= down.timestamp,
                      up.window === down.window, matches(start.x, end.x), matches(start.y, end.y),
                      let area, area.contains(down), area.contains(up) else {
                    #if MULTPLX_UI_TESTS
                    ChatClickDiagnostics.record(.invalidated)
                    #endif
                    return
                }
                area.action?()
            }
        }

        /// Selectable text may take mouse-up inside its mouseDown. Delay the
        /// original press only on an eligible message. On drag or release we
        /// always fail recognition so AppKit forwards every event to the text.
        /// Only observe() dispatches the action, including ordinary clicks on
        /// SwiftUI content which does not enter native gesture recognition.
        private final class ClickObserver: NSGestureRecognizer, NSGestureRecognizerDelegate {
            let areas = NSHashTable<Area>.weakObjects()
            var press: Press?
            private var monitor: Any?

            func install(on root: NSView) {
                delegate = self
                delaysPrimaryMouseButtonEvents = true
                root.addGestureRecognizer(self)
                NotificationCenter.default.addObserver(self, selector: #selector(cancel(_:)),
                                                       name: NSWindow.didResignKeyNotification, object: root.window)
                monitor = NSEvent.addLocalMonitorForEvents(
                    matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
                ) { [weak self] event in
                    self?.observe(event)
                    return event
                }
                #if MULTPLX_UI_TESTS
                ChatClickDiagnostics.record(.installed)
                #endif
            }

            func uninstall() {
                if let monitor { NSEvent.removeMonitor(monitor) }
                NotificationCenter.default.removeObserver(self)
                view?.removeGestureRecognizer(self)
            }

            @objc func cancel(_ notification: Notification) { invalidate() }

            func invalidate() {
                #if MULTPLX_UI_TESTS
                if press != nil { ChatClickDiagnostics.record(.invalidated) }
                #endif
                press = nil
            }

            private func target(for event: NSEvent) -> Area? {
                guard event.clickCount == 1,
                      event.modifierFlags.intersection([.shift, .control, .command, .option]).isEmpty else { return nil }
                var hit: Area?
                for case let area as Area in areas.objectEnumerator() where area.contains(event) {
                    // A non-actionable tray protects the row beneath it.
                    guard hit == nil, area.action != nil else { return nil }
                    hit = area
                }
                return hit
            }

            private func observe(_ event: NSEvent) {
                guard let window = view?.window, event.window === window else { invalidate(); return }
                switch event.type {
                case .leftMouseDown:
                    invalidate()
                    if let hit = target(for: event) { press = Press(hit, down: event) }
                    #if MULTPLX_UI_TESTS
                    ChatClickDiagnostics.record(press == nil ? .outside : .down)
                    #endif
                case .leftMouseUp:
                    guard let click = press else { return }
                    #if MULTPLX_UI_TESTS
                    ChatClickDiagnostics.record(.up)
                    #endif
                    Task { @MainActor [weak self, weak click] in
                        guard let self, let click, self.press === click else { return }
                        self.press = nil
                        click.finish(event)
                    }
                default:
                    #if MULTPLX_UI_TESTS
                    if press != nil { ChatClickDiagnostics.record(.drag) }
                    #endif
                    press = nil
                }
            }

            func gestureRecognizer(_ recognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
                event.type == .leftMouseDown && press?.down.timestamp == event.timestamp
            }

            // AppKit offers a mouse sequence only to recognizers that implement mouseDown.
            override func mouseDown(with event: NSEvent) {
                super.mouseDown(with: event)
                if press == nil { state = .failed }
                #if MULTPLX_UI_TESTS
                ChatClickDiagnostics.record(.armed)
                #endif
            }

            override func mouseDragged(with event: NSEvent) {
                super.mouseDragged(with: event)
                state = .failed
            }

            override func mouseUp(with event: NSEvent) {
                super.mouseUp(with: event)
                state = .failed
            }
        }
    }
}

#if MULTPLX_UI_TESTS
import Darwin
import Foundation

/// Aggregate event routing in the signed UI fixture. The only output is
/// integer counts under a fixed set of keys. Never capture the event itself.
enum ChatClickDiagnostics {
    enum Phase: String {
        case installed, down, outside, armed, drag, up, invalidated, linked, committed, closed, shown, hidden
    }

    private static let writer = DispatchQueue(label: "Multplx.UITests.ChatClickDiagnostics")
    @MainActor private static var counts = [String: Int]()
    @MainActor private static var pending = false

    // Consume UI-test web links without launching another app.
    // Record only the expected loopback click, never the URL itself.
    @MainActor static func recordLink(_ url: URL) {
        guard let value = ProcessInfo.processInfo.environment["MX_UI_TEST_LINK_PORT"],
              let port = UInt16(value), port > 0,
              url.absoluteString == "http://127.0.0.1:\(port)/" else { return }
        record(.linked)
    }

    @MainActor static func record(_ phase: Phase) {
        counts[phase.rawValue, default: 0] += 1
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async {
            pending = false
            let snapshot = counts
            writer.async { save(snapshot) }
        }
    }

    private static func save(_ counts: [String: Int]) {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard let path = ProcessInfo.processInfo.environment["MX_UI_TEST_HOME"],
              let home = NativeUITestHome.validate(path, temporary: temporary) else { return }
        let directory = home.deletingLastPathComponent().appending(path: ".host-e2e")
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o7777 == 0o700,
              let data = try? JSONEncoder().encode(counts) else { return }
        let file = directory.appending(path: "message-click.json")
        if lstat(file.path, &info) == 0 {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return }
        } else if errno != ENOENT { return }
        try? data.write(to: file, options: .atomic)
    }
}
#endif
