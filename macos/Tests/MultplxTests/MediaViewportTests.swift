import SwiftUI
import Testing
@testable import Multplx

struct MediaViewportTests {
    private let size = CGSize(width: 2400, height: 1600)
    private let window = CGSize(width: 600, height: 600)

    private func layout(_ transform: MediaTransform = MediaTransform()) throws -> MediaLayout {
        try #require(transform.layout(pixels: size, viewport: window, displayScale: 2))
    }

    @Test func fitAndActualSizeAccountForBackingScale() throws {
        let fit = try layout()
        #expect(fit.rect == CGRect(x: 0, y: 100, width: 600, height: 400))
        #expect(!fit.canPan)
        #expect(fit.percent == "50%")
        let actual = try layout(fit.magnify(to: 1))
        #expect(actual.rect == CGRect(x: -300, y: -100, width: 1200, height: 800))
        #expect(actual.canPan)
        #expect(actual.percent == "100%")
        let narrow = try #require(MediaTransform().layout(pixels: size,
            viewport: CGSize(width: 300, height: 900), displayScale: 1))
        #expect(narrow.rect == CGRect(x: 0, y: 350, width: 300, height: 200))
    }

    @Test func pinchKeepsThePointUnderThePointerAndPanStopsAtEdges() throws {
        let anchor = CGPoint(x: 250, y: 310)
        let fit = try layout()
        let zoomed = try layout(fit.magnify(to: 2, at: anchor))
        #expect((anchor.x - fit.rect.minX) * 4 == anchor.x - zoomed.rect.minX)
        #expect((anchor.y - fit.rect.minY) * 4 == anchor.y - zoomed.rect.minY)
        let first = try layout(zoomed.pan(by: CGSize(width: 1_000_000, height: 1_000_000)))
        #expect(first.rect.origin == .zero)
        let last = try layout(first.pan(by: CGSize(width: -1_000_000, height: -1_000_000)))
        #expect(last.rect.maxX == window.width)
        #expect(last.rect.maxY == window.height)
        #expect(try layout(last.magnify(to: 0)).zoom == fit.minimum)
        #expect(try layout(last.magnify(to: 1_000_000)).zoom == MediaLayout.maximum)
    }

    @Test func invalidDimensionsNeverReachTheCanvas() {
        for invalid in [CGFloat.zero, -1, .infinity, .nan] {
            let bad = CGSize(width: invalid, height: 256)
            let state = MediaTransform()
            #expect(state.layout(pixels: bad, viewport: window, displayScale: 1) == nil)
            #expect(state.layout(pixels: size, viewport: bad, displayScale: 1) == nil)
            #expect(state.layout(pixels: size, viewport: window, displayScale: invalid) == nil)
        }
    }
}
