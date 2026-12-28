import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Decode one composited canvas at a time, off the main actor. ImageIO
/// resolves partial-frame updates and disposal for both GIF and WebP.
actor MediaAnimation {
    struct Frame: Sendable {
        let index: Int
        let pixels: CGImage
        let delay: Duration
    }

    let count: Int
    let plays: Int
    let firstDelay: Duration?
    private static let budget = 128 * 1024 * 1024
    private var source: CGImageSource?
    private var frames = [Int: Frame]()
    private let gif: Bool
    private let width: Int
    private let height: Int

    init?(_ original: ChatImageOriginal, type: UTType) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard type == .gif || type == .webP,
              let source = CGImageSourceCreateWithData(original.data as CFData, options),
              CGImageSourceGetType(source) as String? == type.identifier,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        self.count = count
        let gif = type == .gif
        self.gif = gif
        width = original.pixels.width
        height = original.pixels.height
        // The original stays available for download even if this animation
        // would exceed the additional playback budget.
        guard Self.fits(width: width, height: height, count: count),
              original.pixels.bytesPerRow <= Self.budget / count / height,
              let root = CGImageSourceCopyProperties(source, options) as? [CFString: Any],
              let info = root[gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyWebPDictionary] as? [CFString: Any],
              let w = info[gif ? kCGImagePropertyGIFCanvasPixelWidth : kCGImagePropertyWebPCanvasPixelWidth] as? Int,
              let h = info[gif ? kCGImagePropertyGIFCanvasPixelHeight : kCGImagePropertyWebPCanvasPixelHeight] as? Int,
              Self.fits(width: w, height: h, count: count), w * h == width * height else {
            plays = 0
            firstDelay = nil
            return
        }
        let loop = info[gif ? kCGImagePropertyGIFLoopCount : kCGImagePropertyWebPLoopCount] as? Int
        // ImageIO already normalizes the GIF repeat field to a play count.
        // Zero means continuous playback for both formats.
        plays = loop ?? 1
        firstDelay = Self.delay(source, index: 0, gif: gif)
        if firstDelay != nil { self.source = source }
    }

    static func fits(width: Int, height: Int, count: Int) -> Bool {
        guard (2...4096).contains(count), ChatImageLoader.dimensionsFit(width: width, height: height),
              width * height <= 12_000_000 else { return false }
        let rowBytes = (width * 4 + 63) & ~63
        return rowBytes <= budget / count / height
    }

    private static func delay(_ source: CGImageSource, index: Int, gif: Bool) -> Duration? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              fits(width: width, height: height, count: CGImageSourceGetCount(source)) else { return nil }
        let info = props[gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyWebPDictionary] as? [CFString: Any]
        let raw = info?[gif ? kCGImagePropertyGIFUnclampedDelayTime : kCGImagePropertyWebPUnclampedDelayTime] as? Double
        let delay = info?[gif ? kCGImagePropertyGIFDelayTime : kCGImagePropertyWebPDelayTime] as? Double
        guard let seconds = raw ?? delay, seconds.isFinite, seconds > 0 else { return .milliseconds(100) }
        return .seconds(max(1 / 30, seconds))
    }

    func frame(_ index: Int) -> Frame? {
        guard !Task.isCancelled, (1..<count).contains(index) else { return nil }
        if let cached = frames[index] { return cached }
        guard let source else { return nil }
        let frame = autoreleasepool { () -> Frame? in
            defer { CGImageSourceRemoveCacheAtIndex(source, index) }
            guard let delay = Self.delay(source, index: index, gif: gif),
                  let pixels = CGImageSourceCreateThumbnailAtIndex(source, index, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCache: false,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: max(width, height)
                  ] as CFDictionary), pixels.width == width, pixels.height == height,
                  pixels.bytesPerRow <= Self.budget / count / height,
                  CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else { return nil }
            return Frame(index: index, pixels: pixels, delay: delay)
        }
        // Re-decoding the same image on every repeat can leave many native
        // buffers resident. Keep only frames we have reached and release
        // the decoder after the first pass. The existing poster is frame 0.
        guard let frame else {
            frames.removeAll()
            self.source = nil
            return nil
        }
        frames[index] = frame
        if frames.count == count - 1 { self.source = nil }
        return frame
    }
}

@MainActor @Observable final class MediaPlayback {
    private let decoder: MediaAnimation
    private var completed = 0
    private(set) var frame: MediaAnimation.Frame?
    private(set) var playing: Bool
    private(set) var failed: Bool
    var visible = false
    var active: Bool { playing && visible }

    init(_ decoder: MediaAnimation, reduceMotion: Bool) {
        self.decoder = decoder
        failed = decoder.firstDelay == nil
        playing = !reduceMotion && decoder.firstDelay != nil
    }

    func pause() { playing = false }

    func toggle() {
        guard !failed else { return }
        if decoder.plays > 0, completed == decoder.plays {
            completed = 0
            frame = nil
        }
        playing.toggle()
    }

    /// SwiftUI cancels the task on pause, occlusion and removal. Decode
    /// only the next frame while the current one is visible.
    func run() async {
        while active, !Task.isCancelled, let delay = frame?.delay ?? decoder.firstDelay {
            let deadline = ContinuousClock.now + delay
            let index = ((frame?.index ?? 0) + 1) % decoder.count
            let next = index == 0 ? nil : await decoder.frame(index)
            guard !Task.isCancelled, active else { return }
            guard index == 0 || next != nil else {
                playing = false
                failed = true
                frame = nil
                return
            }
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, active else { return }
            if index == 0, decoder.plays > 0 {
                completed += 1
                if completed == decoder.plays { playing = false; return }
            }
            frame = next
        }
    }
}

struct MediaViewerImage: View {
    let original: ChatImageOriginal
    let type: UTType?
    let name: String
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playback: MediaPlayback?

    var body: some View {
        MediaViewport(image: playback?.frame?.pixels ?? original.pixels, name: name,
                      identifier: "media-viewer-image", close: close) {
            if let playback {
                if playback.failed {
                    Text("Still preview").font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                        .help("Playback is unavailable. Download the original to open it in another app.")
                } else {
                    AstraIconButton(playback.playing ? "Pause animation" : "Play animation",
                                    icon: playback.playing ? "pause" : "play", action: playback.toggle)
                        .accessibilityIdentifier("media-viewer-playback")
                }
                Divider().frame(height: 16)
            }
        }
        .background {
            if let playback {
                MediaPlaybackWindow(playback: playback).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .task {
            guard let type, type == .gif || type == .webP else { return }
            let clip = await PortfolioWork.run { [original] in MediaAnimation(original, type: type) }
            guard !Task.isCancelled, let clip else { return }
            playback = MediaPlayback(clip, reduceMotion: reduceMotion)
        }
        .onChange(of: reduceMotion) { if reduceMotion { playback?.pause() } }
        .task(id: playback?.active == true) { await playback?.run() }
    }
}

/// AppKit can leave the SwiftUI view mounted while its window is minimized,
/// hidden or completely covered. Suspend decoding in each of those cases.
private struct MediaPlaybackWindow: NSViewRepresentable {
    let playback: MediaPlayback

    func makeNSView(context: Context) -> Visibility {
        let marker = Visibility()
        marker.playback = playback
        return marker
    }

    func updateNSView(_ marker: Visibility, context: Context) {}

    final class Visibility: NSView {
        weak var playback: MediaPlayback?
        private var reported = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for event in [NSWindow.didChangeOcclusionStateNotification,
                              NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(refresh), name: event, object: window)
                }
                for event in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                    center.addObserver(self, selector: #selector(refresh), name: event, object: nil)
                }
            }
            refresh()
        }

        override func viewDidHide() { super.viewDidHide(); refresh() }
        override func viewDidUnhide() { super.viewDidUnhide(); refresh() }
        override func layout() { super.layout(); refresh() }

        @objc private func refresh() {
            let visible = window?.isVisible == true && window?.isMiniaturized == false &&
                window?.occlusionState.contains(.visible) == true && !NSApplication.shared.isHidden &&
                !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
            guard reported != visible else { return }
            reported = visible
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reported == visible else { return }
                self.playback?.visible = visible
            }
        }
    }
}
