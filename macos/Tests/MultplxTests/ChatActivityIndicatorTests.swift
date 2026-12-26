import AppKit
import CoreGraphics
import QuartzCore
import Testing
@testable import Multplx

@Test func reservoirArtworkContainsBothAppearancesAndExactlyOneLoop() throws {
    let tiles = ReservoirArtwork.frameRects
    #expect(ReservoirArtwork.pointSize == CGSize(width: 56, height: 18))
    #expect(ReservoirArtwork.duration == 4.8)
    #expect(tiles.count == 289)
    #expect(tiles.last == tiles.first)
    let indices = tiles.dropLast().map {
        let column = Int(($0.minX * Double(ReservoirArtwork.columns)).rounded())
        let layerRow = Int(($0.minY * Double(ReservoirArtwork.rows)).rounded())
        let imageRow = ReservoirArtwork.rows - 1 - layerRow
        return imageRow * ReservoirArtwork.columns + column
    }
    #expect(indices == Array(0..<288))
    for theme in ReservoirArtwork.Theme.allCases {
        let atlas = try #require(ReservoirArtwork.image(theme: theme, still: false))
        let still = try #require(ReservoirArtwork.image(theme: theme, still: true))
        #expect(atlas.width == 1792 && atlas.height == 648)
        #expect(still.width == 112 && still.height == 36)
        #expect(atlas.width * atlas.height * 4 == 4_644_864)
    }
}

@MainActor
@Test func reservoirPlaybackUsesOneCompositorAnimationAndReleasesHiddenArtwork() throws {
    let playback = ReservoirPlayback()
    let layer = playback.layer
    let key = ReservoirPlayback.animationKey
    #expect(layer.contents == nil)
    #expect(layer.animationKeys()?.isEmpty ?? true)

    playback.show(.animated(.dark))
    let animation = try #require(layer.animation(forKey: key) as? CAKeyframeAnimation)
    #expect(layer.contents != nil)
    #expect(layer.animationKeys() == [key])
    #expect(animation.keyPath == "contentsRect")
    #expect(animation.values?.count == 289)
    #expect(animation.keyTimes?.first == 0)
    #expect(animation.keyTimes?.last == 1)
    #expect(animation.duration == 4.8)
    #expect(animation.calculationMode == .discrete)
    #expect(animation.repeatCount.isInfinite)

    playback.show(.hidden)
    #expect(layer.animation(forKey: key) == nil)
    #expect(layer.contents == nil)

    playback.show(.still(.light))
    #expect(layer.contents != nil)
    #expect(layer.contentsRect == CGRect(x: 0, y: 0, width: 1, height: 1))
    #expect(layer.animation(forKey: key) == nil)

    playback.show(.animated(.light))
    #expect(layer.animation(forKey: key) != nil)
    playback.show(.hidden)
    #expect(layer.animation(forKey: key) == nil)
    #expect(layer.contents == nil)
}

@Test func reservoirPaletteStaysWithinTheNeutralMatteRanges() throws {
    for theme in ReservoirArtwork.Theme.allCases {
        for still in [false, true] {
            let image = try #require(ReservoirArtwork.image(theme: theme, still: still))
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let data = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
            var neutral = true
            var minimum = 255
            var maximum = 0
            for pixel in 0..<(image.width * image.height) {
                let offset = pixel * 4
                if data[offset + 3] == 255 {
                    let gray = Int(data[offset])
                    neutral = neutral && data[offset] == data[offset + 1] && data[offset] == data[offset + 2]
                    minimum = min(minimum, gray)
                    maximum = max(maximum, gray)
                }
            }
            let range = theme == .dark ? 86...98 : 170...184
            #expect(neutral)
            #expect(range.contains(minimum) && range.contains(maximum))
        }
    }
}

@Test @MainActor func reduceMotionRemovesTheComposerIndicator() {
    #expect(!ChatActivityIndicator.shouldShow(active: true, primaryVisible: true, reduceMotion: true))
    #expect(!ChatActivityIndicator.shouldShow(active: true, primaryVisible: false, reduceMotion: false))
    #expect(!ChatActivityIndicator.shouldShow(active: false, primaryVisible: true, reduceMotion: false))
    #expect(ChatActivityIndicator.shouldShow(active: true, primaryVisible: true, reduceMotion: false))
}

@MainActor
@Test func mountedReservoirKeepsArtworkWhileWindowVisibilitySettles() async throws {
    let view = HostedView(ChatActivityIndicator(), width: 160, height: 40)
    defer { view.close() }
    func hasFrame(_ current: NSView) -> Bool {
        if current.bounds.size == ReservoirArtwork.pointSize,
           let layer = current.layer, let artwork = layer.contents,
           CFGetTypeID(artwork as CFTypeRef) == CGImage.typeID {
            return true
        }
        return current.subviews.contains { hasFrame($0) }
    }
    try await view.wait(for: "working indicator artwork in its visible host") {
        view.host.layoutSubtreeIfNeeded()
        return hasFrame(view.host)
    }
}
