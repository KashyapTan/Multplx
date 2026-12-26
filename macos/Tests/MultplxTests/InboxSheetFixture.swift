import SwiftUI
import Testing

/// Exercise the mounted inline actions. A child sheet appearing here would
/// be a regression to the separate event inspector.
extension HostedView {
    func inboxButton(_ id: String) -> AnyObject? {
        var seen = Set<ObjectIdentifier>()
        func button(in nodes: [Any]) -> AnyObject? {
            for case let node as AnyObject in nodes {
                if node.accessibilityIdentifier?() == id, node.isAccessibilityEnabled?() == true { return node }
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if let match = button(in: node.accessibilityChildren?() ?? []) { return match }
            }
            return nil
        }
        guard window.attachedSheet == nil else { return nil }
        let root = host
        root.layoutSubtreeIfNeeded()
        if let match = button(in: root.accessibilityChildrenInNavigationOrder() ?? []) { return match }
        // SwiftUI can expose a control at its rendered center without a
        // navigation-order child, particularly a native 16-point checkbox.
        func atCenter(of view: NSView) -> AnyObject? {
            guard !view.isHidden, !view.visibleRect.isEmpty else { return nil }
            let rect = view.convert(view.visibleRect, to: nil)
            let point = window.convertPoint(toScreen: CGPoint(x: rect.midX, y: rect.midY))
            if let hit = root.accessibilityHitTest(point), let match = button(in: [hit]) { return match }
            for child in view.subviews {
                if let match = atCenter(of: child) { return match }
            }
            return nil
        }
        if let match = atCenter(of: root) { return match }
        // A resized SwiftUI scroll document can omit nested controls from
        // the host's navigation order. Inspect the document directly and
        // hit-test only its visible bounds. Never substitute a label or a
        // neighboring control for a missing or disabled identifier.
        for scroll in views(NSScrollView.self) {
            guard let document = scroll.documentView else { continue }
            document.layoutSubtreeIfNeeded()
            if let match = button(in: document.accessibilityChildrenInNavigationOrder() ?? []) { return match }
            if let match = button(in: document.accessibilityChildren() ?? []) { return match }
            let bounds = document.visibleRect
            for y in stride(from: bounds.minY + 6, to: bounds.maxY, by: 12) {
                for x in stride(from: bounds.minX + 6, to: bounds.maxX, by: 12) {
                    let point = window.convertPoint(toScreen: document.convert(CGPoint(x: x, y: y), to: nil))
                    if let hit = root.accessibilityHitTest(point), let match = button(in: [hit]) { return match }
                }
            }
        }
        return nil
    }

    func pressInboxButton(_ id: String, context: String = "") async throws {
        do {
            try await wait(for: "enabled inline control " + id + context) { inboxButton(id) != nil }
        } catch {
            let controls = widgetElements().filter { !$0.id.isEmpty }.map { ($0.id, $0.isEnabled) }
            let geometry = views(NSScrollView.self).map { ($0.bounds, $0.documentView?.bounds) }
            print("Inbox fixture", id, context, "control IDs and enabled state", controls, "viewport and document", geometry)
            throw error
        }
        let button = try #require(inboxButton(id))
        try #require(button.accessibilityPerformPress?() == true)
    }
}
