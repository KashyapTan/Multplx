import ScrollChrome
import SwiftUI

/// Reserve the larger of the initial native track and the installed
/// Astra track. A document can mount before AppKit installs its scrollers.
enum AstraScrollGutter: Equatable {
    case automatic, reserved
    /// The document already sets its interactive content this far inside
    /// its trailing edge. The installed track always stays fully outside.
    case padded(trailing: CGFloat)

    @MainActor var width: CGFloat {
        guard self != .automatic else { return 0 }
        var native = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        if case let .padded(trailing) = self { native -= trailing }
        return max(native, AstraScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy))
    }

    /// Take the gutter out of the trailing margin to keep centered readers
    /// aligned with their surrounding controls at every window width.
    @MainActor func insets(_ margin: CGFloat) -> EdgeInsets {
        let track = width
        let leading = max(track, margin)
        return EdgeInsets(top: 0, leading: leading, bottom: 0, trailing: leading - track)
    }
}

/// Keep SwiftUI's original scrolling host for readers, lazy stacks, anchors
/// and momentum. Only the scroller controls are customized.
struct AstraScrollView<Content: View>: View {
    let axes: Axis.Set
    let content: Content
    private let gutter: AstraScrollGutter

    init(_ axes: Axis.Set = .vertical, gutter: AstraScrollGutter = .automatic,
         @ViewBuilder content: () -> Content) {
        self.axes = axes
        self.gutter = gutter
        self.content = content()
    }

    var body: some View {
        if axes == .vertical && gutter != .automatic {
            // Pin the document to the outside width before the clip view is
            // tiled. No observer, state update or visibility-dependent padding.
            GeometryReader { viewport in
                scroll(content
                    .frame(width: max(0, viewport.size.width - gutter.width))
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading))
            }
        } else {
            scroll(content)
        }
    }

    private func scroll<Document: View>(_ document: Document) -> some View {
        ScrollView(axes) {
            document.background {
                // A document-sized AppKit view would intercept accessibility hits on rows.
                ScrollHostMarker(inDocument: true, gutter: axes == .vertical ? gutter : .automatic)
                    .frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

extension NSScrollView {
    func installAstraScrollers(gutter: AstraScrollGutter = .automatic) {
        let vertical = hasVerticalScroller && !(verticalScroller is AstraScroller)
        let horizontal = hasHorizontalScroller && !(horizontalScroller is AstraScroller)
        guard vertical || horizontal else { return }
        autohidesScrollers = true
        if vertical { verticalScroller = AstraScroller() }
        if horizontal { horizontalScroller = AstraScroller(horizontal: true) }
        tile()
        guard let documentView else { return }
        // If the initial content already overflows, tiling the new non-overlay
        // track can narrow the clip without updating SwiftUI's document until
        // the next content change. Drop only the reserved empty trailing strip.
        let width = contentView.bounds.width
        if vertical, gutter != .automatic, !hasHorizontalScroller, width > 0,
           documentView.frame.width > width, documentView.frame.width <= width + gutter.width {
            documentView.setFrameSize(NSSize(width: width, height: documentView.frame.height))
        }
        reflectScrolledClipView(contentView)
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
    var gutter: AstraScrollGutter = .automatic

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        marker.inDocument = inDocument
        marker.gutter = gutter
        marker.setAccessibilityElement(false)
        return marker
    }

    func updateNSView(_ marker: Marker, context: Context) {}

    final class Marker: NSView {
        var inDocument = true
        var gutter: AstraScrollGutter = .automatic

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // Let SwiftUI finish attaching the native controls and configuring axes.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                let scroll = self.inDocument ? self.enclosingScrollView : self.adjacentScrollView
                scroll?.installAstraScrollers(gutter: self.gutter)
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
