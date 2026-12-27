import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Multplx

@MainActor @Suite(.serialized)
struct MediaViewerAnimationTests {
    // Synthetic 2 × 2 animations. Only one pixel changes in the second frame.
    private static let gif =
        "R0lGODdhAgACAKIAAAAAAPAAEwBAagNv7+54kP/TI////wAAACH5BAUHAAcALAAAAAACAAIAAAMDOEKVACH5BAUXAAcALAAAAAABAAEAAAMCGAkAOw=="
    private static let webP =
        "UklGRqIAAABXRUJQVlA4WAoAAAACAAAAAQAAAQAAQU5JTQYAAAD/////AABBTk1GRgAAAAAAAAAAAAEAAAEAAFAAAAJWUDhMLQAAAC8BQAAAHyAkILL/1SDdOQUBCCBqgf8PjSAQIGKU+1GgZv7j04SpDhdoiOh/BABBTk1GKAAAAAAAAAAAAAAAAAAAAKAAAABWUDhMEAAAAC8AAAAABxCF70T/AxHR/wA="

    private func original(_ text: String) throws -> ChatImageOriginal {
        let bytes = try #require(Data(base64Encoded: text))
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return ChatImageOriginal(pixels: image, data: bytes)
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let bitmap = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        return Array(UnsafeRawBufferPointer(start: try #require(bitmap.data), count: 16))
    }

    @Test(arguments: [UTType.gif, .webP])
    func readsTimedFramesWithPartialCanvasUpdates(type: UTType) async throws {
        let first = try original(type == .gif ? Self.gif : Self.webP)
        let clip = try #require(MediaAnimation(first, type: type))
        let frameCount = await clip.count
        let firstDelay = try #require(await clip.firstDelay)
        #expect(frameCount == 2)
        #expect(firstDelay > .milliseconds(type == .gif ? 69 : 79))
        #expect(firstDelay < .milliseconds(type == .gif ? 71 : 81))
        #expect(await clip.frame(0) == nil)
        #expect(await clip.frame(2) == nil)
        let next = try #require(await clip.frame(1))
        let replay = try #require(await clip.frame(1))
        #expect(next.pixels === replay.pixels)
        #expect(next.delay > .milliseconds(type == .gif ? 229 : 159))
        #expect(next.delay < .milliseconds(type == .gif ? 231 : 161))
        #expect(next.pixels.width == 2 && next.pixels.height == 2)
        let a = try pixels(first.pixels)
        let b = try pixels(next.pixels)
        #expect(zip(a, b).filter { $0 != $1 }.count == 3)
    }

    @Test func boundedPlaybackHonorsReducedMotionVisibilityPauseAndReplay() async throws {
        #expect(MediaAnimation.fits(width: 4000, height: 3000, count: 2))
        #expect(!MediaAnimation.fits(width: 4000, height: 3001, count: 2))
        #expect(MediaAnimation.fits(width: 1280, height: 800, count: 32))
        #expect(!MediaAnimation.fits(width: 1280, height: 800, count: 33))
        #expect(!MediaAnimation.fits(width: 10, height: 10, count: 4097))
        #expect(!MediaAnimation.fits(width: Int.max, height: 100, count: 2))
        let gif = try original(Self.gif)
        #expect(MediaAnimation(gif, type: .webP) == nil)
        let clip = try #require(MediaAnimation(gif, type: .gif))
        let plays = await clip.plays
        try #require(plays == 1)
        let player = MediaPlayback(clip, reduceMotion: true)
        #expect(!player.playing)
        player.toggle()
        await player.run()
        #expect(player.playing && !player.active && player.frame == nil)
        player.visible = true
        #expect(player.active)
        await player.run()
        #expect(!player.playing && player.frame?.index == 1)
        player.toggle()
        #expect(player.active && player.frame == nil)
        let pending = Task { await player.run() }
        await Task.yield()
        player.pause()
        pending.cancel()
        await pending.value
        #expect(!player.active && player.frame == nil)
    }

    @Test func viewerExposesPlayAndPauseOnlyForAnimatedFiles() async throws {
        let picture = try original(Self.webP)
        let reader = MediaViewerImage(original: picture, type: .webP, name: "Image 1", close: {})
        let view = HostedView(reader.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func label() -> String? { view.widgetElements().first { $0.id == "media-viewer-playback" }?.label }
        try await view.wait(for: "animation control") { label() != nil }
        let initial = try #require(label())
        let toggled = initial == "Play animation" ? "Pause animation" : "Play animation"
        try await view.pressWidget(initial)
        try await view.wait(for: "toggled playback") { label() == toggled }
        try await view.pressWidget(toggled)
        try await view.wait(for: "initial mode") { label() == initial }
        let still = try original("UklGRjoAAABXRUJQVlA4TC0AAAAvAUAAAB8gJCCy/9Ug3TkFAQggaoH/D40gECBilPtRoGb+49OEqQ4XaIjofwQA")
        #expect(MediaAnimation(still, type: .webP) == nil)
    }
}
