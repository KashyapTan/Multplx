import SwiftUI

enum TaskTileCorner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    var left: Bool { self == .topLeft || self == .bottomLeft }
    var top: Bool { self == .topLeft || self == .topRight }

    @MainActor var cursor: NSCursor {
        if #available(macOS 15, *) {
            let position: NSCursor.FrameResizePosition = switch self {
            case .topLeft: .topLeft
            case .topRight: .topRight
            case .bottomLeft: .bottomLeft
            case .bottomRight: .bottomRight
            }
            return .frameResize(position: position, directions: .all)
        }
        return .crosshair
    }
}

/// Persist offsets from the bottom and outer edges, so resizing a window
/// keeps the task tile beside the composer. No task data goes into defaults.
struct TaskTilePlacement: Codable, Equatable {
    var right = false
    var inset: CGFloat = 32
    var bottom: CGFloat = 24
    var width: CGFloat = 216
    var height: CGFloat = 168

    static func restore(_ data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    var dimensions: String { "\(Int(width)) × \(Int(height))" }
    var spokenDimensions: String { "\(Int(width)) by \(Int(height)) points" }

    var description: String {
        "\(right ? "Right" : "Left"), \(spokenDimensions)"
    }

    var visibleRows: Int { max(0, Int((height - 48) / 26)) }
}

struct TaskTileArea {
    let size: CGSize
    let width: CGFloat

    init?(_ size: CGSize) {
        // Reserve the entire center column, even while a draft is expanding.
        width = min(480, (size.width - 440) / 2 - 12)
        guard width >= 96, size.height >= 96 else { return nil }
        self.size = size
    }

    /// No rail fits at extreme zoom. The menu opens the same enlarged
    /// instance using its actual viewport instead of covering the composer.
    init(overlay size: CGSize) {
        self.size = size
        width = 96
    }

    // Use the fitted maximum footprint itself so grid and gestures share
    // exactly the same edge insets, center exclusion and width cap.
    func rail(right: Bool) -> CGRect {
        frame(fitted(TaskTilePlacement(right: right, inset: 12, bottom: 12, width: width, height: size.height)))
    }

    func fitted(_ value: TaskTilePlacement, collapsed: Bool = false) -> TaskTilePlacement {
        let w = min(width, max(96, value.width))
        let h = collapsed ? 36 : min(size.height - 24, max(72, value.height))
        return TaskTilePlacement(right: value.right, inset: min(width + 12 - w, max(12, value.inset)),
                                 bottom: min(size.height - 12 - h, max(12, value.bottom)), width: w, height: h)
    }

    func frame(_ value: TaskTilePlacement) -> CGRect {
        let x = value.right ? size.width - value.inset - value.width : value.inset
        return CGRect(x: x, y: size.height - value.bottom - value.height, width: value.width, height: value.height)
    }

    func edit(_ original: TaskTilePlacement, by delta: CGSize, corner: TaskTileCorner?, collapsed: Bool = false) -> TaskTilePlacement {
        let start = frame(original)
        let dx = (delta.width / 4).rounded() * 4
        let dy = (delta.height / 4).rounded() * 4
        guard let corner else {
            let right = start.midX + dx > size.width / 2
            let inset = right ? size.width - start.maxX - dx : start.minX + dx
            return fitted(TaskTilePlacement(right: right, inset: inset, bottom: original.bottom - dy,
                                            width: start.width, height: start.height), collapsed: collapsed)
        }

        // Clamp the selected corner only. The opposite edge never drifts.
        let outside = corner.left != original.right
        let wLimit = outside ? original.width + original.inset - 12 : width + 12 - original.inset
        let hLimit = corner.top ? size.height - 12 - original.bottom : original.height + original.bottom - 12
        let w = min(wLimit, max(96, original.width + (corner.left ? -dx : dx)))
        let h = collapsed ? original.height : min(hLimit, max(72, original.height + (corner.top ? -dy : dy)))
        return TaskTilePlacement(right: original.right, inset: original.inset + (outside ? original.width - w : 0),
                                 bottom: original.bottom + (corner.top ? 0 : original.height - h), width: w, height: h)
    }
}

/// A native cursor rect exists only over the title or one invisible corner.
/// Convert both points into the same local coordinate space on every event
/// so movement of the tile and workspace zoom never distort the drag.
struct TaskTileHandle: NSViewRepresentable {
    struct Scope: Equatable {
        let size: CGSize
        let placement: TaskTilePlacement
        let enabled: Bool
    }

    enum Change {
        case preview(CGSize)
        case commit(CGSize)
        case cancel
    }

    let cursor: NSCursor
    let scope: Scope
    let change: (Change) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        if view.scope != scope { view.stopTracking() }
        view.scope = scope
        view.cursor = cursor
        view.change = change
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.stopTracking()
        view.change = nil
    }

    final class Surface: NSView {
        var cursor = NSCursor.openHand {
            didSet { if oldValue != cursor { window?.invalidateCursorRects(for: self) } }
        }
        var scope: Scope?
        var change: ((Change) -> Void)?
        private var start: CGPoint?
        private var monitor: Any?
        override var isFlipped: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
        override func mouseDown(with event: NSEvent) {
            guard scope?.enabled == true, let window else { return }
            cancelOperation(nil)
            start = event.locationInWindow
            // The composer may still own keyboard focus. Consume Escape only
            // during this drag, without changing first responder.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.start != nil, event.window === self.window,
                      event.keyCode == 53 else { return event }
                self.cancelOperation(nil)
                return nil
            }
            NotificationCenter.default.addObserver(self, selector: #selector(cancelOperation(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }

        override func mouseDragged(with event: NSEvent) { update(event, ended: false) }
        override func mouseUp(with event: NSEvent) { update(event, ended: true) }
        override func cancelOperation(_ sender: Any?) {
            guard start != nil else { return }
            stopTracking()
            change?(.cancel)
        }

        func stopTracking() {
            start = nil
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        }

        private func update(_ event: NSEvent, ended: Bool) {
            guard let start else { return }
            let a = convert(start, from: nil)
            let b = convert(event.locationInWindow, from: nil)
            let delta = CGSize(width: b.x - a.x, height: b.y - a.y)
            if ended { stopTracking() }
            change?(ended ? .commit(delta) : .preview(delta))
        }
    }
}
