import SwiftUI

extension View {
    /// SwiftUI can miss pointer entry after a sheet closes or over embedded
    /// web content. Observe entry and exit without taking clicks or focus.
    func astraPointerHover(_ hovered: Binding<Bool>) -> some View {
        background {
            AstraPointerArea(hovered: hovered)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct AstraPointerArea: NSViewRepresentable {
    @Binding var hovered: Bool

    func makeNSView(context: Context) -> Target {
        let target = Target()
        target.setAccessibilityElement(false)
        target.addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: target))
        return target
    }

    func updateNSView(_ target: Target, context: Context) {
        target.changed = { hovered = $0 }
    }

    final class Target: NSView {
        var changed: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { changed?(true) }
        override func mouseExited(with event: NSEvent) { changed?(false) }
    }
}
