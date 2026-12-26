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
            try verifyPixels(cg, product: product, scheme: scheme)
        }
    }

    private func verifyPixels(_ cg: CGImage, product: ProviderProduct, scheme: ColorScheme) throws {
        #expect(cg.height == cg.width)
        // colorAt can tag display-space samples as Generic RGB. Convert the image to
        // sRGB once, then read the premultiplied RGBA bytes without another conversion.
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var rgba = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                bytesPerRow: cg.width * 4, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }
        var ink = 0
        var correct = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let alpha = Double(rgba[i + 3])
            guard alpha > 0.5 * 255 else { continue }
            ink += 1
            let red = Double(rgba[i]) / alpha
            if product == .claudeCode {
                if red > 0.75 && Double(rgba[i + 1]) / alpha < 0.6 && Double(rgba[i + 2]) / alpha < 0.45 {
                    correct += 1
                }
            } else if scheme == .dark ? red > 0.85 : red < 0.2 {
                correct += 1
            }
        }
        #expect(ink > cg.width * cg.height / 20)
        #expect(correct == ink)
    }
}
