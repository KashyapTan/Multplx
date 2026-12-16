import SwiftUI
import Testing

/// AppKit exposes SwiftUI accessibility selectors even on nodes that don't
/// formally conform to NSAccessibility. Inspect only this hidden test window.
@MainActor struct HostedWidgetElement {
    fileprivate let node: AnyObject

    var id: String { node.accessibilityIdentifier?() ?? "" }
    var role: NSAccessibility.Role? { node.accessibilityRole?() }
    var isEnabled: Bool { node.isAccessibilityEnabled?() == true }
    var help: String { node.accessibilityHelp?() ?? "" }
    var label: String { node.accessibilityLabel?() ?? node.accessibilityTitle?() ?? "" }
    var value: String { (node.accessibilityValue?() as Any?) as? String ?? "" }

    func increment() throws {
        try #require(node.accessibilityPerformIncrement?() == true, "Could not increment \(label) (\(id))")
    }

    func press() throws {
        try #require(node.accessibilityPerformPress?() == true, "Could not press \(label) (\(id))")
    }
}

extension HostedView {
    /// Mount the content with accessibilityEnabled. Scroll areas can omit
    /// SwiftUI rows from their children. Query the hosting view at the centers
    /// of the laid-out subviews and select actions only by their semantics.
    func widgetElements() -> [HostedWidgetElement] {
        var elements = [HostedWidgetElement]()
        var seen = Set<ObjectIdentifier>()
        func collect(_ nodes: [Any]) {
            for case let node as AnyObject in nodes where seen.insert(ObjectIdentifier(node)).inserted {
                elements.append(HostedWidgetElement(node: node))
                collect(node.accessibilityChildren?() ?? [])
            }
        }
        func inspect(_ view: NSView) {
            guard !view.isHidden, !view.bounds.isEmpty else { return }
            let frame = view.convert(view.bounds, to: nil)
            let point = window.convertPoint(toScreen: CGPoint(x: frame.midX, y: frame.midY))
            if let hit = host.accessibilityHitTest(point) as AnyObject?, seen.insert(ObjectIdentifier(hit)).inserted {
                elements.append(HostedWidgetElement(node: hit))
            }
            view.subviews.forEach(inspect)
        }
        host.layoutSubtreeIfNeeded()
        collect(host.accessibilityChildrenInNavigationOrder() ?? [])
        views(NSScrollView.self).forEach(inspect)
        return elements
    }

    func pressWidget(_ label: String) async throws {
        func button() -> HostedWidgetElement? {
            widgetElements().first { ($0.role == .button || $0.role == .link) && $0.label == label }
        }
        try await wait(for: label) { button() != nil }
        try #require(button()).press()
    }
}
