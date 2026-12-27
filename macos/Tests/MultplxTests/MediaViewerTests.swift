import ImageIO
import ScrollChrome
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Multplx

@MainActor @Suite(.serialized)
struct MediaViewerTests {
    @MainActor @Observable fileprivate final class Source: MediaViewerSource {
        let payload: ChatImageOriginal
        let items: [ChatImageItem]
        var available = true
        var writable = true
        var fail = false
        var reads = [String]()
        var saves = [String]()
        var onRead: (() -> Void)?

        init(_ type: UTType = .png) throws {
            let data = try Self.encoded(type)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            payload = ChatImageOriginal(pixels: image, data: data)
            let target = NativeTarget(homeID: "fixture", ownerID: "owner", epoch: 1, conversationID: "chat",
                                      taskID: "example", attemptID: "first", generation: 1, revision: 1,
                                      executionID: "example", sessionID: "session", turnID: "turn")
            let mime = try #require(type.preferredMIMEType)
            items = (1...3).map { number in
                let id = "img_" + String(repeating: String(number), count: 32)
                let image = ChatImage(id: id, mime: mime, size: UInt64(data.count),
                                      sha256: String(repeating: "a", count: 64), saved: number == 3)
                return ChatImageItem(target: target, image: image)
            }
        }

        private static func encoded(_ type: UTType) throws -> Data {
            if type == .webP {
                // A lossless 2 × 2 fixture. ImageIO can read WebP without a WebP writer.
                return try #require(Data(base64Encoded:
                    "UklGRjoAAABXRUJQVlA4TC0AAAAvAUAAAB8gJCCy/9Ug3TkFAQggaoH/D40gECBilPtRoGb+49OEqQ4XaIjofwQA"))
            }
            let context = try #require(CGContext(data: nil, width: 1024, height: 640, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let colors = [CGColor(srgbRed: 0.09, green: 0.18, blue: 0.36, alpha: 1),
                          CGColor(srgbRed: 0.14, green: 0.64, blue: 0.75, alpha: 1)]
            let gradient = try #require(CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil))
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1024, y: 640), options: [])
            let bytes = NSMutableData()
            let count = type == .gif ? 2 : 1
            let writer = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, count, nil))
            for i in 0..<count {
                context.setFillColor(red: 1, green: 0.85, blue: 0.6, alpha: 1)
                context.fillEllipse(in: CGRect(x: 712 - i * 44, y: 380, width: 150, height: 150))
                CGImageDestinationAddImage(writer, try #require(context.makeImage()), nil)
            }
            try #require(CGImageDestinationFinalize(writer))
            return bytes as Data
        }

        func currentChatImage(_ item: ChatImageItem) -> ChatImageItem? { available ? item : nil }

        func chatImageOriginal(_ item: ChatImageItem) async throws -> ChatImageOriginal {
            reads.append(item.id)
            onRead?()
            if fail { throw CancellationError() }
            return payload
        }

        func canSaveChatImage(_ item: ChatImageItem) -> Bool { available && writable && !item.image.saved }

        func saveChatImage(_ item: ChatImageItem) async throws {
            saves.append(item.id)
            if fail { throw CancellationError() }
        }
    }

    @Test(arguments: [UTType.png, .jpeg, .gif, .webP])
    func preservesOriginalBytesOnPrivateClipboardAndDisk(type: UTType) async throws {
        let source = try Source(type)
        let gallery = MediaGallery(items: source.items, selectedID: source.items[1].id)
        await gallery.load(from: source)
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        gallery.copy(using: source, to: board)
        #expect(board.data(forType: .init(type.identifier)) == source.payload.data)
        #expect(NSImage(pasteboard: board) != nil)

        let suffix = try #require(type.preferredFilenameExtension)
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + suffix)
        defer { try? FileManager.default.removeItem(at: file) }
        await gallery.download(using: source) { _, _ in nil }
        #expect(gallery.notice == nil)
        await gallery.download(using: source) { export, number in
            #expect(number == 2)
            #expect(export.type == type)
            return file
        }
        #expect(try Data(contentsOf: file) == source.payload.data)
        #expect(gallery.notice == "Original saved")
        #expect(source.reads == [source.items[1].id])
        #expect(source.saves.isEmpty)
    }

    @Test func rejectsWrongFormatsSymlinksOverwritesAndStaleDestinations() async throws {
        let source = try Source()
        let gallery = MediaGallery(items: source.items, selectedID: source.items[0].id)
        await gallery.load(from: source)
        let export = try #require(MediaViewerExport(source.items[0].image, original: source.payload))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let existing = folder.appending(path: "original.png")
        let link = folder.appending(path: "link.png")
        let bytes = Data("untouched".utf8)
        try bytes.write(to: existing)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: existing)
        #expect(throws: Error.self) { try export.write(to: existing) }
        #expect(throws: Error.self) { try export.write(to: link) }
        #expect(throws: Error.self) { try export.write(to: folder.appending(path: "wrong.jpg")) }
        #expect(try Data(contentsOf: existing) == bytes)
        await gallery.download(using: source) { _, _ in existing }
        #expect(gallery.notice?.contains("new name") == true)
        let changed = folder.appending(path: "changed.png")
        await gallery.download(using: source) { _, _ in
            source.available = false
            return changed
        }
        #expect(!FileManager.default.fileExists(atPath: changed.path))
        await gallery.saveArtifact(source.items[0], using: source)
        source.available = true
        source.writable = false
        await gallery.saveArtifact(source.items[0], using: source)
        #expect(gallery.notice == MediaGallery.readOnlyHint)
        #expect(source.saves.isEmpty)
    }

    @Test func skipsLateRepliesRetriesErrorsAndSavesOnlyOnce() async throws {
        let source = try Source()
        let items = source.items
        let gallery = MediaGallery(items: items, selectedID: items[0].id)
        #expect(!gallery.hasPrevious)
        gallery.move(-1)
        #expect(gallery.selected == items[0])
        source.onRead = { gallery.move(1) }
        await gallery.load(from: source)
        #expect(gallery.selected == items[1])
        #expect(gallery.original == nil)
        source.onRead = nil
        source.fail = true
        await gallery.load(from: source)
        #expect(gallery.failed)
        source.fail = false
        gallery.reset()
        await gallery.load(from: source)
        #expect(!gallery.failed && gallery.original != nil)
        source.fail = true
        await gallery.saveArtifact(items[1], using: source)
        #expect(gallery.saved.isEmpty)
        #expect(gallery.notice?.contains("unconfirmed") == true)
        source.fail = false
        await gallery.saveArtifact(items[1], using: source)
        await gallery.saveArtifact(items[1], using: source)
        #expect(gallery.saved == [items[1].id])
        gallery.move(1)
        #expect(!gallery.hasNext && gallery.original == nil)
        await gallery.load(from: source)
        await gallery.saveArtifact(items[2], using: source)
        #expect(source.saves == [items[1].id, items[1].id])
        let unknown = MediaGallery(items: [], selectedID: "missing")
        await unknown.load(from: source)
        #expect(unknown.failed && !unknown.hasNext && !unknown.hasPrevious)
    }

    @Test func arrowKeysStepThroughOriginals() async throws {
        let source = try Source()
        let viewer = MediaViewerPanel(items: source.items, selectedID: source.items[1].id, source: source) { }
        let view = HostedView(viewer.environment(\.accessibilityEnabled, true), width: 850, height: 540)
        defer { view.close() }
        try await view.wait(for: "image") { view.views(MediaCanvasView.self).first?.geometry != nil }
        func arrow(_ key: UInt16, _ character: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character,
                isARepeat: false, keyCode: key))
            view.window.sendEvent(event)
        }
        try arrow(123, "\u{f702}")
        try await view.wait(for: "previous image") { source.reads.last == source.items[0].id }
        try arrow(124, "\u{f703}")
        try await view.wait(for: "next image") { source.reads.last == source.items[1].id }
    }

    @Test func tabsReachEachEnabledGalleryControlInBothDirections() async throws {
        let source = try Source(.gif)
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        var panel = MediaViewerPanel(items: source.items, selectedID: source.items[1].id, source: source) { }
        panel.pasteboard = { board }
        panel.chooseDestination = { _, _ in nil }
        let view = HostedView(panel.environment(\.accessibilityEnabled, true), width: 850, height: 540)
        defer { view.close() }
        try await view.wait(for: "animated image") {
            view.widgetElements().contains { $0.id == "media-viewer-playback" }
        }
        let enabled = Set(view.widgetElements().filter { $0.role == .button && $0.isEnabled }.map(\.id))
        #expect(enabled.contains("media-viewer-copy"))
        #expect(enabled.contains("media-viewer-actual"))
        #expect(!enabled.contains("media-viewer-fit"))
        func focusedID() -> String? {
            guard let responder = view.window.firstResponder as? NSView,
                  responder.isDescendant(of: view.host) else { return nil }
            let frame = responder.convert(responder.bounds, to: nil)
            let point = view.window.convertPoint(toScreen: CGPoint(x: frame.midX, y: frame.midY))
            let hit = view.host.accessibilityHitTest(point) as AnyObject?
            return hit?.accessibilityIdentifier?()
        }
        for forward in [true, false] {
            var reached = Set<String>()
            for _ in enabled {
                if forward { view.window.selectNextKeyView(nil) }
                else { view.window.selectPreviousKeyView(nil) }
                reached.insert(try #require(focusedID()))
            }
            #expect(reached == enabled)
        }
        for _ in enabled where focusedID() != "media-viewer-actual" {
            view.window.selectNextKeyView(nil)
        }
        try #require(focusedID() == "media-viewer-actual")
        let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        view.window.sendEvent(space)
        try await view.wait(for: "actual size from keyboard") {
            view.views(MediaCanvasView.self).first?.geometry?.zoom == 1
        }
    }

    @Test func nativeViewerControlsAndPresentation() async throws {
        try await PromptTrackingLoop().run { try await checkControls() }
    }

    private func checkControls() async throws {
        let source = try Source()
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        var closes = 0
        var panel = MediaViewerPanel(items: source.items, selectedID: source.items[1].id, source: source) {
            closes += 1
        }
        panel.pasteboard = { board }
        panel.chooseDestination = { _, _ in file }
        let view = HostedView(panel.environment(\.accessibilityEnabled, true).environment(\.displayScale, 2),
                              width: 850, height: 540)
        defer { view.close() }
        func canvas() -> MediaCanvasView? { view.views(MediaCanvasView.self).first }
        try await view.wait(for: "full-resolution image") { canvas()?.geometry != nil }
        #expect(source.reads == [source.items[1].id])
        let initial = try #require(canvas()?.geometry)
        #expect(canvas()?.accessibilityIdentifier() == "media-viewer-image")
        try await view.pressWidget("Actual size")
        try await view.wait(for: "actual pixels") { canvas()?.geometry?.zoom == 1 }
        try await view.pressWidget("Zoom in")
        try await view.wait(for: "zoomed image") { canvas()?.geometry?.zoom == 1.5 }
        let before = try #require(canvas()?.geometry)
        let center = CGPoint(x: 425, y: 245)
        try view.clickMessage(center, draggingTo: CGPoint(x: 455, y: 265))
        try await view.wait(for: "panned image") { canvas()?.geometry?.rect != before.rect }
        #expect(closes == 0)
        try await view.pressWidget("Zoom out")
        try await view.wait(for: "smaller image") { canvas()?.geometry?.zoom == 1 }
        try await view.pressWidget("Fit to window")
        try await view.wait(for: "refitted image") { canvas()?.geometry == initial }
        source.writable = false
        try await view.wait(for: "read-only artifact action") {
            view.widgetElements().contains { $0.label == "Save as artifact" && !$0.isEnabled }
        }
        try await view.pressWidget("Copy image")
        #expect(board.data(forType: .png) == source.payload.data)
        try await view.pressWidget("Download original")
        try await view.wait(for: "saved original") { (try? Data(contentsOf: file)) == source.payload.data }
        source.writable = true
        try await view.wait(for: "writable artifact action") {
            view.widgetElements().contains { $0.label == "Save as artifact" && $0.isEnabled }
        }
        try await view.pressWidget("Save as artifact")
        try await view.wait(for: "artifact confirmation") {
            view.widgetElements().contains { $0.label == "Saved as artifact" && !$0.isEnabled }
        }
        #expect(source.saves == [source.items[1].id])
        source.fail = true
        try await view.pressWidget("Previous image")
        try await view.wait(for: "failed image") {
            canvas() == nil && view.widgetElements().contains { $0.label == "Retry" }
        }
        source.fail = false
        try await view.pressWidget("Retry")
        try await view.wait(for: "retried load") { canvas()?.geometry == initial }
        try await view.pressWidget("Next image")
        try await view.wait(for: "next image") {
            source.reads.last == source.items[1].id && canvas()?.geometry == initial
        }

        let surface = try #require(canvas())
        let viewport = surface.convert(initial.viewport, to: view.host)
        let image = surface.convert(initial.rect, to: view.host)
        // Exercise both the outer gutter and the blank area inside the fitted viewport.
        let edge = CGPoint(x: viewport.minX / 2, y: center.y)
        let letterbox = CGPoint(x: (viewport.minX + image.minX) / 2, y: center.y)
        try #require(!viewport.contains(edge) && viewport.contains(letterbox))
        try #require(image.contains(center) && !image.contains(letterbox))
        try view.clickMessage(center)
        try view.clickMessage(center, draggingTo: CGPoint(x: 20, y: 245))
        for margin in [edge, letterbox] {
            #expect(view.host.hitTest(margin) === surface)
            try view.clickMessage(center, draggingTo: margin)
            try view.clickMessage(margin, draggingTo: center)
        }
        #expect(closes == 0)
        try view.clickMessage(edge)
        try await view.wait(for: "backdrop dismissal") { closes == 1 }
        try view.clickMessage(letterbox)
        try await view.wait(for: "letterbox dismissal") { closes == 2 }
        try await view.pressWidget("Close image")
        try await view.wait(for: "button dismissal") { closes == 3 }
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        #expect(AstraModalMonitor.route(escape))
        #expect(closes == 4)
        source.available = false
        try await view.wait(for: "stale image cleared") {
            canvas() == nil && !view.widgetElements().contains { $0.label == "Copy image" }
        }
    }
}
