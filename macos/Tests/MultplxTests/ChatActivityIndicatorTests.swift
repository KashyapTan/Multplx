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
        let row = Int(($0.minY * Double(ReservoirArtwork.rows)).rounded())
        return row * ReservoirArtwork.columns + column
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
