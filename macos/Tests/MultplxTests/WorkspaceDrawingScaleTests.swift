import SwiftUI
import Testing
@testable import Multplx

private struct ZoomSample: View {
    let zoom: CGFloat
    let expanded: Bool

    var body: some View {
        VStack {
            Text(expanded ? "Performance" : "Usage").font(.astra(size: 16, weight: .medium))
                .foregroundStyle(Color(.sRGB, red: 1, green: 0, blue: 0))
            if expanded {
                Text("Tasks").font(.astra(.body)).foregroundStyle(Color(.sRGB, red: 0, green: 1, blue: 0))
            }
            ScrollView {
                LazyVStack {
                    Text("GitHub").font(.astra(.caption)).foregroundStyle(Color(.sRGB, red: 0, green: 0, blue: 1))
                }
            }.scrollIndicators(.hidden).frame(height: 32)
            Editor().frame(width: 180, height: 40)
        }
        // An image can share the zoom without sharing the text backing scale.
        .overlay(alignment: .topLeading) { Image(systemName: "star").foregroundStyle(.white) }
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

// A hidden window can defer populating CALayer.contents. Draw the layer
// directly and identify each label by its own ink, independent of SwiftUI's
// layer classes, scroll chrome and system-managed backing images.
private enum ZoomInk {
    case heading, tasks, github

    static func labels(on layer: CALayer) -> Set<ZoomInk> {
        let width = Int(ceil(layer.bounds.width)), height = Int(ceil(layer.bounds.height))
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        var found = Set<ZoomInk>()
        layer.displayIfNeeded()
        context.translateBy(x: -layer.bounds.minX, y: -layer.bounds.minY)
        layer.render(in: context)
        for offset in stride(from: 0, to: width * height * 4, by: 4) where pixels[offset + 3] > 128 {
            let red = pixels[offset], green = pixels[offset + 1], blue = pixels[offset + 2]
            if red > 120, green < 64, blue < 64 { found.insert(.heading) }
            if green > 120, red < 64, blue < 64 { found.insert(.tasks) }
            if blue > 120, red < 64, green < 64 { found.insert(.github) }
        }
        return found
    }
}

@Test @MainActor
func workspaceZoomDrawsChangingLabelsAtFinalResolutionAndKeepsTheEditor() async throws {
    let view = HostedView(ZoomSample(zoom: 1, expanded: false), width: 420, height: 230)
    defer { view.close() }
    let editor = try #require(view.views(NSTextView.self).first)
    func labels(_ layer: CALayer) -> [(ZoomInk, CALayer)] {
        if layer === editor.layer { return [] }
        let descendants = (layer.sublayers ?? []).flatMap(labels)
        // Keep every tile, allow multiple labels in a single draw, and
        // avoid counting a descendant's ink again in a containing layer.
        if !descendants.isEmpty && layer.contents == nil { return descendants }
        let own = ZoomInk.labels(on: layer).subtracting(descendants.map(\.0))
        return descendants + own.map { ($0, layer) }
    }

    func check() async throws {
        let sample = view.host.rootView
        let backing = view.window.backingScaleFactor
        let phase = "zoom=\(sample.zoom) backing=\(backing) expanded=\(sample.expanded)"
        let expected: Set<ZoomInk> = sample.expanded ? [.heading, .tasks, .github] : [.heading, .github]
        view.window.display()
        CATransaction.flush()
        var measurements = [(ink: ZoomInk, displayed: CGFloat, raster: CGFloat)]()
        defer {
            #expect(Set(measurements.map(\.ink)) == expected, "\(phase)")
            for label in measurements {
                #expect(label.displayed > 0, "\(phase) \(label)")
                #expect(abs(label.displayed - label.raster) < 0.01, "\(phase) \(label)")
            }
        }
        try await view.wait(for: "label drawing at \(phase)") {
            view.window.displayIfNeeded()
            guard let root = view.host.layer else { return false }
            measurements = labels(root).map { ink, layer in
                let width = layer.convert(layer.bounds, to: root).width
                return (ink, width * backing, layer.bounds.width * layer.contentsScale)
            }
            return Set(measurements.map(\.ink)) == expected &&
                measurements.allSatisfy { abs($0.displayed - $0.raster) < 0.01 }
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
