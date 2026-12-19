import SwiftUI
import Testing

/// AppKit exposes SwiftUI accessibility selectors even on nodes that don't
/// formally conform to NSAccessibility. Inspect only this hidden test window.
@MainActor struct HostedWidgetElement {
    fileprivate let node: AnyObject

    var id: String { node.accessibilityIdentifier?() ?? "" }
    var frame: CGRect? { node.accessibilityFrame?() }
    var role: NSAccessibility.Role? { node.accessibilityRole?() }
    var isEnabled: Bool { node.isAccessibilityEnabled?() == true }
    var help: String { node.accessibilityHelp?() ?? "" }
    var label: String { node.accessibilityLabel?() ?? node.accessibilityTitle?() ?? "" }
    // AppKit can report the name of an icon-only menu as a title and an empty label.
    var menuName: String? {
        guard role == .menuButton else { return nil }
        return label.isEmpty ? node.accessibilityTitle?() : label
    }
    var value: String { (node.accessibilityValue?() as Any?) as? String ?? "" }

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

    /// Exercise the pointer target even when an icon or a shorter title changes the row layout.
    func clickButton(_ label: String, nearY: CGFloat? = nil) async throws {
        func target() -> CGRect? {
            let buttons = widgetElements().filter { $0.role == .button && $0.label == label && $0.isEnabled }
            guard let nearY else { return buttons.first?.frame }
            let point = host.convert(CGPoint(x: 0, y: nearY), to: nil)
            let row = window.convertPoint(toScreen: point).y
            return buttons.compactMap(\.frame).min { abs($0.midY - row) < abs($1.midY - row) }
        }
        try await wait(for: "enabled button " + label) { target() != nil }
        let frame = host.convert(window.convertFromScreen(try #require(target())), from: nil)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        try #require(!frame.isEmpty && host.bounds.contains(center), "Clipped button \(label)")
        try click(center)
    }

    func pressWidget(_ label: String) async throws {
        func button() -> HostedWidgetElement? {
            widgetElements().first { ($0.role == .button || $0.role == .link) && $0.label == label }
        }
        try await wait(for: label) { button() != nil }
        try #require(button()).press()
    }
}
