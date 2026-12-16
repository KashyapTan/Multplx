import ScrollChrome
import SwiftUI

/// Keep SwiftUI's original scrolling host for readers, lazy stacks, anchors
/// and momentum. Only the scroller controls are customized.
struct AstraScrollView<Content: View>: View {
    let axes: Axis.Set
    let content: Content

    init(_ axes: Axis.Set = .vertical, @ViewBuilder content: () -> Content) {
        self.axes = axes
        self.content = content()
    }

    var body: some View {
        ScrollView(axes) {
            content.background {
                // A document-sized AppKit view would intercept accessibility hits on rows.
                ScrollHostMarker(inDocument: true)
                    .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

extension NSScrollView {
    func installAstraScrollers() {
        let vertical = hasVerticalScroller && !(verticalScroller is AstraScroller)
        let horizontal = hasHorizontalScroller && !(horizontalScroller is AstraScroller)
        guard vertical || horizontal else { return }
        autohidesScrollers = true
        if vertical { verticalScroller = AstraScroller() }
        if horizontal { horizontalScroller = AstraScroller(horizontal: true) }
        tile()
        if documentView != nil { reflectScrolledClipView(contentView) }
    }
}

extension View {
    /// List and TextEditor have no user-supplied document view.
    func astraScrollbars() -> some View {
        overlay {
            ScrollHostMarker(inDocument: false).frame(width: 0, height: 0)
        }
    }
}

private struct ScrollHostMarker: NSViewRepresentable {
    let inDocument: Bool

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        marker.inDocument = inDocument
        marker.setAccessibilityElement(false)
        return marker
    }

    func updateNSView(_ marker: Marker, context: Context) {}

    final class Marker: NSView {
        var inDocument = true

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Let SwiftUI finish attaching the native controls and configuring axes.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                let scroll = self.inDocument ? self.enclosingScrollView : self.adjacentScrollView
                scroll?.installAstraScrollers()
            }
        }

        // Only inspect the control immediately beneath this overlay. Never walk
        // an entire window or reach inside embedded web, menu or system views.
        private var adjacentScrollView: NSScrollView? {
            guard let host = superview, let siblings = host.superview?.subviews,
                  let index = siblings.firstIndex(of: host), index > 0 else { return nil }
            let sibling = siblings[index - 1]
            return sibling as? NSScrollView ?? sibling.subviews.first { $0 is NSScrollView } as? NSScrollView
        }
    }
}
