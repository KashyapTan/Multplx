import SwiftUI
import Testing

/// Read only the child sheet attached to this invisible test fixture.
/// The list and sheet are distinct SwiftUI hosting trees.
extension HostedView {
    var inboxSheetViews: [NSView] {
        guard let root = window.attachedSheet?.contentView else { return [] }
        func collect(_ view: NSView) -> [NSView] {
            guard !view.isHidden else { return [] }
            return [view] + view.subviews.flatMap(collect)
        }
        root.layoutSubtreeIfNeeded()
        return collect(root)
    }

    func inboxSheetShows(_ text: String) -> Bool {
        inboxSheetViews.contains { node in
            if let field = node as? NSTextField, !field.isEditable, field.stringValue == text { return true }
            return node.accessibilityValue() as? String == text
        }
    }

    func inboxSheetButton(_ id: String) -> AnyObject? {
        var seen = Set<ObjectIdentifier>()
        func button(in nodes: [Any]) -> AnyObject? {
            for case let node as AnyObject in nodes where seen.insert(ObjectIdentifier(node)).inserted {
                if node.accessibilityIdentifier?() == id, node.isAccessibilityEnabled?() == true { return node }
                if let match = button(in: node.accessibilityChildren?() ?? []) { return match }
            }
            return nil
        }
        guard let sheet = window.attachedSheet, let root = sheet.contentView else { return nil }
        let views = inboxSheetViews
        if let match = button(in: root.accessibilityChildrenInNavigationOrder() ?? []) { return match }
        // SwiftUI omits some scroll area children from navigation order.
        // Sample only the visible document of this fixture at intervals
        // narrower than a button, then match the exact identifier.
        for scroll in views.compactMap({ $0 as? NSScrollView }) {
            guard let document = scroll.documentView else { continue }
            let bounds = document.visibleRect
            for y in stride(from: bounds.minY + 10, to: bounds.maxY, by: 20) {
                for x in stride(from: bounds.minX + 10, to: bounds.maxX, by: 20) {
                    let point = document.convert(CGPoint(x: x, y: y), to: nil)
                    let hit = root.accessibilityHitTest(sheet.convertPoint(toScreen: point)) as AnyObject
                    if hit.accessibilityIdentifier?() == id, hit.isAccessibilityEnabled?() == true { return hit }
                }
            }
        }
        return nil
    }

    func pressInboxButton(_ id: String) async throws {
        try await wait(for: "enabled sheet control " + id) { inboxSheetButton(id) != nil }
        let button = try #require(inboxSheetButton(id))
        try #require(button.accessibilityPerformPress?() == true)
    }
}
