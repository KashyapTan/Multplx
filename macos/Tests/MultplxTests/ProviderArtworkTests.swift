import AppKit
import SwiftUI
import Testing
@testable import Multplx

@MainActor
@Suite(.serialized)
struct ProviderArtworkTests {
    @Test func identitiesAreIndependentOfSharedArt() {
        #expect(ProviderProduct(.codex) == .codex)
        #expect(ProviderProduct(.cursor) == .cursor)
        #expect(ProviderProduct(.claude) == .claudeCode)
        #expect(ProviderProduct(source: "grok") == .grokBuild)
        #expect(ProviderProduct(source: "grok-4") == nil)
        #expect(ProviderProduct(source: "shared") == nil)
        #expect(ProviderProduct(source: "chatgpt") == nil)
        #expect(ProviderProduct.chatGPT != .codex)
        #expect(ProviderProduct.grokBuild != .cursor)
    }

    @Test func originalVectorsRenderInBothAppearancesAndInMenus() throws {
        for scheme in [ColorScheme.light, .dark] {
            for product in ProviderProduct.allCases {
                let source = try #require(AstraResources.image(product.asset(scheme)))
                let original = source.size
                let item = NSMenuItem(title: String(describing: product), action: nil, keyEquivalent: "")
                item.image = product.menuImage(scheme)
                let menu = try #require(item.image)
                #expect(menu.size == NSSize(width: 22, height: 22))
                #expect(!menu.isTemplate)
                try verify(Image(nsImage: menu), product: product, scheme: scheme, points: 22)

                for size: CGFloat in [10, 16, 28] {
                    let row = try #require(product.rowImage(scheme, size: size))
                    #expect(!row.isTemplate)
                    let ratio = row.size.width / row.size.height
                    #expect(abs(ratio - original.width / original.height) < 0.001)
                    let view = ProviderMark(product: product, size: size).environment(\.colorScheme, scheme)
                    try verify(view, product: product, scheme: scheme, points: size)
                }
                #expect(source.size == original)
            }
        }
    }

    @Test func selectedChipUsesTheOppositeBackground() throws {
        let mark = ProviderMark(product: .cursor, size: 12, inverted: true).environment(\.colorScheme, .light)
        try verify(mark, product: .cursor, scheme: .dark, points: 12)
    }

    private func verify(_ view: some View, product: ProviderProduct, scheme: ColorScheme, points: CGFloat) throws {
        // AppKit picks the menu image representation at the environment's display scale.
        // Match it to the output scale so a 1x host doesn't upscale a raster into a 2x test.
        for scale: CGFloat in [1, 2] {
            let renderer = ImageRenderer(content: view.environment(\.displayScale, scale))
            renderer.scale = scale
            let cg = try #require(renderer.cgImage)
            #expect(cg.width == Int(points * scale))
            verifyPixels(cg, product: product, scheme: scheme)
        }
    }

    private func verifyPixels(_ cg: CGImage, product: ProviderProduct, scheme: ColorScheme) {
        let pixels = NSBitmapImageRep(cgImage: cg)
        #expect(cg.height == cg.width)
        var ink = 0
        var correct = 0
        for x in 0..<cg.width {
            for y in 0..<cg.height {
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.5 else { continue }
                ink += 1
                if product == .claudeCode {
                    if color.redComponent > 0.75 && color.greenComponent < 0.6 && color.blueComponent < 0.45 {
                        correct += 1
                    }
                } else if scheme == .dark ? color.redComponent > 0.85 : color.redComponent < 0.2 {
                    correct += 1
                }
            }
        }
        #expect(ink > cg.width * cg.height / 20)
        #expect(correct == ink)
    }
}
