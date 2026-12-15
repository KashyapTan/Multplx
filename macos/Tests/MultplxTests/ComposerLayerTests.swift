import SwiftUI
import Testing
@testable import Multplx

private struct ComposerLayers: View {
    let showWorker: Bool

    var body: some View {
        ZStack {
            MessageComposer(placeholder: "Message primary", editorID: "primary",
                            layout: .primary) { _, _ in }
                .opacity(showWorker ? 0 : 1).disabled(showWorker).allowsHitTesting(!showWorker).accessibilityHidden(showWorker)
            MessageComposer(placeholder: "Message worker", editorID: "worker") { _, _ in }
                .opacity(showWorker ? 1 : 0).disabled(!showWorker).allowsHitTesting(showWorker).accessibilityHidden(!showWorker)
        }
    }
}

@Test @MainActor func onlyTheVisibleConversationAcceptsComposerInput() throws {
    _ = NSApplication.shared
    let frame = NSRect(x: 0, y: 0, width: 776, height: 240)
    let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(rootView: ComposerLayers(showWorker: false))
    window.contentView = host
    host.frame = frame

    func editors(in view: NSView) -> [NSTextView] {
        if let editor = view as? NSTextView { return [editor] }
        return view.subviews.flatMap { editors(in: $0) }
    }

    for showWorker in [false, true, false] {
        host.rootView = ComposerLayers(showWorker: showWorker)
        host.layoutSubtreeIfNeeded()
        let inputs = editors(in: host)
        #expect(inputs.count == 2)
        let active = try #require(inputs.first { $0.accessibilityIdentifier() == (showWorker ? "worker" : "primary") })
        let inactive = try #require(inputs.first { $0 !== active })
        #expect(active.isEditable && active.isAccessibilityEnabled())
        #expect(!inactive.isEditable && !inactive.isAccessibilityEnabled())
        let center = NSPoint(x: active.bounds.midX, y: active.bounds.midY)
        #expect(host.hitTest(active.convert(center, to: host.superview)) === active)
        let point = window.convertPoint(toScreen: active.convert(center, to: nil))
        #expect(window.accessibilityHitTest(point) as? NSTextView === active)
    }
}
