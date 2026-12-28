import SwiftUI
import Testing
@testable import Multplx

private struct ZoomSample: View {
    let zoom: CGFloat
    let expanded: Bool

    var body: some View {
        VStack {
            Text(expanded ? "Performance" : "Usage").font(.astra(size: 16, weight: .medium))
            if expanded { Text("Tasks").font(.astra(.body)) }
            ScrollView {
                LazyVStack { Text("GitHub").font(.astra(.caption)) }
            }.scrollIndicators(.hidden).frame(height: 32)
            Editor().frame(width: 180, height: 40)
        }
        .frame(width: 300, height: 150)
        .workspaceScale(zoom)
    }

    private struct Editor: NSViewRepresentable {
        func makeNSView(context: Context) -> NSTextView {
            let view = NSTextView()
            view.string = "Unsent draft"
            view.font = .astra(ofSize: 16)
            return view
        }
        func updateNSView(_ view: NSTextView, context: Context) {}
    }
}

@Test @MainActor
func workspaceZoomDrawsChangingLabelsAtFinalResolutionAndKeepsTheEditor() async throws {
    let view = HostedView(ZoomSample(zoom: 1, expanded: false), width: 420, height: 230)
    defer { view.close() }
    let editor = try #require(view.views(NSTextView.self).first)
    let root = try #require(view.host.layer)

    // This fixture has just text. Inspect its backing stores after composition,
    // independently of the layer classes used by the current SwiftUI version.
    func labels(_ layer: CALayer) -> [CALayer] {
        if layer === editor.layer { return [] }
        if layer.contents != nil, !(layer.delegate is NSView) { return [layer] }
        return (layer.sublayers ?? []).flatMap(labels)
    }

    func check() async throws {
        let sample = view.host.rootView
        let backing = view.window.backingScaleFactor
        view.window.display()
        CATransaction.flush()
        try await view.wait(for: "native label resolution at \(sample.zoom)× on \(backing)×") {
            view.window.displayIfNeeded()
            let text = labels(root)
            return text.count >= (sample.expanded ? 3 : 2) && text.allSatisfy { layer in
                let width = layer.convert(layer.bounds, to: root).width
                return abs(width * backing - layer.bounds.width * layer.contentsScale) < 0.01
            }
        }
        #expect(view.views(NSTextView.self).first === editor)
        #expect(editor.font?.pointSize == 16)
        let frame = editor.convert(editor.bounds, to: view.host)
        #expect(abs(frame.width - 180 * sample.zoom) < 1)
        let center = view.host.convert(CGPoint(x: frame.midX, y: frame.midY), to: view.host.superview)
        let hit = view.host.hitTest(center)
        #expect(hit === editor || hit?.isDescendant(of: editor) == true)
    }

    for percent in WorkspaceZoom.levels + [100] {
        for expanded in [false, true] {
            view.host.rootView = ZoomSample(zoom: CGFloat(percent) / 100, expanded: expanded)
            view.host.layoutSubtreeIfNeeded()
            try await check()
        }
    }
}
