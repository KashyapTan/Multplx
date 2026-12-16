import AppKit
import SwiftUI
import Testing
@testable import Multplx

@Test @MainActor func everyWidgetHasDistinctNativeTemplateArtwork() throws {
    let names = WidgetKind.allCases.map { "widget-" + $0.rawValue } + ["lid-open", "lid-closed"]
    for size in [16, 20, 24] {
        var artwork = Set<Data>()
        for name in names {
            // A fallback system symbol can also render, so verify the SVG loads first.
            let image = try #require(AstraResources.image("Icons/\(name).svg"))
            #expect(image.size == NSSize(width: 96, height: 96))
            let renderer = ImageRenderer(content: AstraIcon(name, size: CGFloat(size)).foregroundStyle(.white))
            renderer.scale = 2
            let rendered = try #require(renderer.cgImage)
            #expect(rendered.width == size * 2)
            #expect(rendered.height == size * 2)
            let pixels = try #require(NSBitmapImageRep(cgImage: rendered).tiffRepresentation)
            #expect(artwork.insert(pixels).inserted, "Duplicate icon for \(name) at \(size) pt")
        }
    }
}

@Test @MainActor func widgetRowSymbolsResolveAtRetinaScale() throws {
    for symbol in WidgetGlyph.allCases {
        _ = try #require(AstraResources.image("Icons/\(symbol.rawValue).svg"))
        let renderer = ImageRenderer(content: WidgetSymbol(symbol, label: "Sample").foregroundStyle(.white))
        renderer.scale = 2
        let rendered = try #require(renderer.cgImage)
        #expect(rendered.width == 30 && rendered.height == 30)
    }
}

@Test func widgetCountsOmitZerosAndRetainExactAccessibleTotals() {
    #expect(WidgetCount(0, label: "Questions") == nil)
    #expect(WidgetCount(1, label: "") == nil)
    #expect(WidgetCount(30, label: "Questions")?.text == "30")
    let large = WidgetCount(134, label: "Questions")
    #expect(large?.text == "99+")
    #expect(large?.description == "Questions: 134")
}
