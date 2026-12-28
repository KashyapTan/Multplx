import SwiftUI
import Testing
@testable import Multplx

private struct ZoomSample: View {
    let zoom: CGFloat
    let expanded: Bool
    var distributed = false
    var panel = false
    @Environment(\.displayScale) private var backing

    var body: some View {
        if distributed {
            // Exercise the same drawing adapter without a shared geometry
            // group. The surrounding text must remain at the window scale.
            VStack(spacing: 0) {
                Text("Above").foregroundStyle(Color(.sRGB, red: 0, green: 1, blue: 1))
                labels.environment(\.displayScale, backing * zoom)
                    .modifier(WorkspaceDrawingScale(zoom: zoom))
                    .scaleEffect(zoom)
                    .frame(width: 300 * zoom, height: 150 * zoom)
                Text("Below").foregroundStyle(Color(.sRGB, red: 1, green: 1, blue: 0))
            }
        } else {
            labels.workspaceScale(zoom).overlay {
                if panel {
                    Text("Settings").font(.astra(.body))
                        .foregroundStyle(Color(.sRGB, red: 1, green: 0, blue: 1))
                        .frame(width: 200, height: 120)
                        .workspaceScale(zoom)
                }
            }
        }
    }

    private var labels: some View {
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
    case heading, tasks, github, above, below, settings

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
            if red < 64, green > 120, blue > 120 { found.insert(.above) }
            if red > 120, green > 120, blue < 64 { found.insert(.below) }
            if red > 120, green < 64, blue > 120 { found.insert(.settings) }
        }
        return found
    }
}

@Test(arguments: [false, true]) @MainActor
func workspaceZoomDrawsChangingLabelsAtFinalResolutionAndKeepsTheEditor(distributed: Bool) async throws {
    let view = HostedView(ZoomSample(zoom: 1, expanded: false, distributed: distributed), width: 420, height: 250)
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

    // Keep a failed hosted run actionable without relying on private class
    // names. Capture placement and drawing behavior only for mismatched ink.
    func trace(_ layer: CALayer) -> String {
        let markers = view.views(WorkspaceDrawingScale.Marker.self).compactMap(\.layer)
        return sequence(first: layer, next: { $0.superlayer }).map { node in
            let edges = markers.filter { marker in
                sequence(first: marker, next: { $0.superlayer }).contains { $0 === node }
            }.count
            let draw = #selector(CALayer.draw(in:)), display = #selector(CALayer.display)
            let delegate = node.delegate
            let draws = delegate?.responds(to: #selector(CALayerDelegate.draw(_:in:))) == true
            let displays = delegate?.responds(to: #selector(CALayerDelegate.display(_:))) == true
            let ownDraw = node.method(for: draw) != CALayer.instanceMethod(for: draw)
            let ownDisplay = node.method(for: display) != CALayer.instanceMethod(for: display)
            return "edges=\(edges) scale=\(node.affineTransform().a)/\(node.contentsScale) " +
                "view=\(delegate is NSView) layer=\(ownDraw)/\(ownDisplay) delegate=\(draws)/\(displays)"
        }.joined(separator: " <- ")
    }

    func check() async throws {
        let sample = view.host.rootView
        let backing = view.window.backingScaleFactor
        let phase = "zoom=\(sample.zoom) backing=\(backing) expanded=\(sample.expanded) " +
            "distributed=\(distributed) panel=\(sample.panel)"
        var expected: Set<ZoomInk> = sample.expanded ? [.heading, .tasks, .github] : [.heading, .github]
        if distributed { expected.formUnion([.above, .below]) }
        if sample.panel { expected.insert(.settings) }
        view.window.display()
        CATransaction.flush()
        var measurements = [(ink: ZoomInk, displayed: CGFloat, raster: CGFloat, layer: CALayer)]()
        defer {
            #expect(Set(measurements.map(\.ink)) == expected, "\(phase)")
            for label in measurements {
                let context = "\(phase) \(label.ink) displayed=\(label.displayed) raster=\(label.raster)"
                #expect(label.displayed > 0, "\(context)")
                #expect(abs(label.displayed - label.raster) < 0.01, "\(context) \(trace(label.layer))")
            }
        }
        try await view.wait(for: "label drawing at \(phase)") {
            view.window.displayIfNeeded()
            guard let root = view.host.layer else { return false }
            measurements = labels(root).map { ink, layer in
                let width = layer.convert(layer.bounds, to: root).width
                return (ink, width * backing, layer.bounds.width * layer.contentsScale, layer)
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
            view.host.rootView = ZoomSample(zoom: CGFloat(percent) / 100, expanded: expanded, distributed: distributed)
            view.host.layoutSubtreeIfNeeded()
            try await check()
        }
    }

    guard !distributed else { return }
    for panel in [false, true, false, true] {
        let mounted = Set(view.views(WorkspaceDrawingScale.Marker.self))
        view.host.rootView = ZoomSample(zoom: 1.3, expanded: false, panel: panel)
        view.host.layoutSubtreeIfNeeded()
        if panel {
            // Reproduce a panel whose views already belong to the window but
            // whose two marker layers join the tree after the first update.
            view.window.display()
            CATransaction.flush()
            let inserted = view.views(WorkspaceDrawingScale.Marker.self).filter { !mounted.contains($0) }
            try #require(inserted.count >= 2)
            let edges = try inserted.map { marker in
                let layer = try #require(marker.layer)
                let parent = try #require(layer.superlayer)
                let index = try #require(parent.sublayers?.firstIndex(of: layer))
                return (layer, parent, UInt32(index))
            }
            for (layer, _, _) in edges { layer.removeFromSuperlayer() }
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            for (layer, parent, index) in edges.sorted(by: { $0.2 < $1.2 }) where layer.superlayer == nil {
                parent.insertSublayer(layer, at: index)
            }
        }
        try await check()
    }
}

// A SwiftUI document can sit behind plain AppKit scroll and clip layers.
// Exercise the delegate drawing route without relying on a particular OS
// to choose this representation for the sample's lazy stack.
private struct ZoomDocument: NSViewRepresentable {
    let layers: [CALayer]

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 120, height: 60))
        let document = NSView(frame: scroll.bounds)
        document.wantsLayer = true
        scroll.documentView = document
        for layer in layers {
            layer.frame = document.bounds
            document.layer?.addSublayer(layer)
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}
}

@Test @MainActor
func workspaceZoomAdjustsDelegateDrawingsThroughNativeScrollViewsAndPreservesImages() async throws {
    final class Drawing: NSObject, CALayerDelegate {
        func draw(_ layer: CALayer, in ctx: CGContext) { ctx.fill(layer.bounds) }
    }
    final class Replacement: NSObject, CALayerDelegate {
        func draw(_ layer: CALayer, in ctx: CGContext) {}
        func display(_ layer: CALayer) {}
    }
    // WindowGroup can put a SwiftUI NSView in charge of a drawing layer.
    // Model that ownership explicitly, including the same drawing method
    // behind an app-owned native control that must keep its own resolution.
    final class DrawingLayer: CALayer {
        override func draw(in ctx: CGContext) { ctx.fill(bounds) }
    }
    let owner = NSHostingView(rootView: EmptyView()), native = NSView()
    let label = DrawingLayer(), control = DrawingLayer()
    owner.wantsLayer = true
    native.wantsLayer = true
    label.delegate = owner.layer?.delegate
    control.delegate = native.layer?.delegate
    #expect(label.delegate is NSView)
    #expect(control.delegate is NSView)
    control.contentsScale = 3
    let drawing = Drawing(), replacement = Replacement()
    let drawn = CALayer(), image = CALayer()
    drawn.delegate = drawing
    image.delegate = replacement
    image.contentsScale = 3
    let sample = ZoomDocument(layers: [drawn, image, label, control]).frame(width: 120, height: 60)
    let view = HostedView(sample.workspaceScale(1), width: 250, height: 150)
    defer {
        view.close()
        withExtendedLifetime((drawing, replacement, owner, native)) {}
    }
    for zoom: CGFloat in [0.8, 1.3, 1] {
        view.host.rootView = sample.workspaceScale(zoom)
        view.host.layoutSubtreeIfNeeded()
        try await view.wait(for: "delegate scale at \(zoom)") {
            let target = zoom * view.window.backingScaleFactor
            return abs(drawn.contentsScale - target) < 0.0001 && abs(label.contentsScale - target) < 0.0001
        }
        #expect(image.contentsScale == 3)
        #expect(control.contentsScale == 3)
    }
}
