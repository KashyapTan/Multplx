import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Multplx

@MainActor
private final class CopyTrayFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var input: TrayContent?
    var reads = 0
    var revision = 0
    let queue = CopyTrayWrites()
    var writes: [(Data, String)] = []
    var writable = true

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func launch(id: String = "demo") -> CopyTray {
        let store = CopyTrayStore(home: root.appending(path: "Workspace"), homeID: id)
        return CopyTray(store: store, writes: queue, clipboard: TrayClipboard {
            self.reads += 1
            return self.input
        } write: { data, type, expectedChange in
            guard self.revision == expectedChange, self.writable else { return false }
            self.writes.append((data, type))
            return true
        } changeCount: { self.revision })
    }

    static func image(width: Int = 1024, type: UTType = .png) throws -> Data {
        let bitmap = try #require(CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let picture = try #require(bitmap.makeImage())
        let data = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, picture, nil)
        try #require(CGImageDestinationFinalize(encoder))
        return data as Data
    }
}

@MainActor @Test func copyTrayPersistsExactMixedPastesAndOnlyCopiesOnRequest() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    let tray = fixture.launch()
    await tray.mount(collapsed: false)
    #expect(fixture.reads == 0)
    #expect(!FileManager.default.fileExists(atPath: tray.store.directory.path))
    let snippet = "  \talpha\r\n\n👋🏾\ne\u{301}\n" + String(repeating: "line\n", count: 140)
    fixture.input = .text(snippet)
    await tray.paste()?.value
    await tray.paste()?.value
    let original = try CopyTrayFixture.image()
    fixture.input = .image(original)
    await tray.paste()?.value
    #expect(fixture.reads == 3)
    #expect(Set(tray.items.map(\.id)).count == 3)
    let restarted = fixture.launch()
    await restarted.mount(collapsed: false)
    #expect(restarted.items == tray.items)
    let image = try #require(restarted.items.first { $0.kind == .image })
    let text = try #require(restarted.items.first { $0.kind == .text })
    if case .image(let thumbnail) = try await restarted.store.display(image) {
        #expect(thumbnail.width == 320)
    } else { Issue.record("Expected an image tile") }
    restarted.show(image)
    if case .image(let full) = try await restarted.store.display(image, preview: true) {
        #expect(full.width == 1024)
    } else { Issue.record("Expected an image preview") }
    await restarted.paste()?.value
    #expect(fixture.reads == 3)
    #expect(fixture.writes.isEmpty)
    await restarted.copy(image)?.value
    #expect(fixture.writes.first?.0 == original)
    #expect(fixture.writes.first?.1 == UTType.png.identifier)
    restarted.show(text)
    if case .text(let full) = try await restarted.store.display(text, preview: true) {
        #expect(full.utf8.elementsEqual(snippet.utf8))
    } else { Issue.record("Expected multiline text") }
    await restarted.copy(text)?.value
    #expect(fixture.writes.last?.0 == Data(snippet.utf8))
    #expect(fixture.writes.last?.1 == NSPasteboard.PasteboardType.string.rawValue)
    #expect(fixture.writes.count == 2)
    let separate = fixture.launch(id: "other")
    await separate.mount(collapsed: false)
    #expect(separate.items.isEmpty)
    await restarted.confirmRemoval(image)?.value
    #expect(restarted.items.count == 3)
    await restarted.confirmRemoval(text)?.value
    #expect(try await tray.store.list().count == 2)
    #expect(fixture.reads == 3)
}

@MainActor @Test func copyTrayDisabledAndCollapsedDoNotAccessClipboard() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    fixture.input = .text("One")
    let tray = fixture.launch()
    await tray.paste()?.value
    await tray.mount(collapsed: true)
    await tray.paste()?.value
    #expect(fixture.reads == 0)
    await tray.mount(collapsed: false)
    await tray.paste()?.value
    let item = try #require(tray.items.first)
    tray.deactivate()
    tray.show(item)
    await tray.copy(item)?.value
    await tray.paste()?.value
    #expect(tray.preview == nil)
    #expect(fixture.reads == 1)
    #expect(fixture.writes.isEmpty)
}

@MainActor @Test func copyTrayReadsOneRepresentationAndNeverFollowsURLs() {
    var requests: [NSPasteboard.PasteboardType] = []
    let selection = TrayClipboard.readItem(types: [.string, .png, .fileURL], data: { type in
        requests.append(type)
        return Data([3])
    }, string: { _ in Issue.record("Read both representations"); return "extra" })
    #expect(selection == .image(Data([3])))
    #expect(requests == [.png])
    #expect(TrayClipboard.readItem(types: [.fileURL], data: { _ in Data() }, string: { _ in "URL" }) == nil)
    #expect(TrayClipboard.readItem(types: [.string], data: { _ in nil }, string: { _ in "a\nb" }) == .text("a\nb"))
}

@MainActor @Test func copyTrayFailuresPreserveSavedEntriesAndClipboard() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    let tray = fixture.launch()
    await tray.mount(collapsed: false)
    fixture.input = .text("Kept")
    await tray.paste()?.value
    let item = try #require(tray.items.first)
    let failures: [TrayContent?] = [
        nil, .text(""), .text(String(repeating: "x", count: 1_048_577)), .image(Data("bad".utf8)),
        .image(try CopyTrayFixture.image(width: 16_385))
    ]
    for failed in failures {
        fixture.input = failed
        tray.problem = nil
        await tray.paste()?.value
        #expect(tray.problem != nil)
        #expect(try await tray.store.list() == [item])
    }
    fixture.writable = false
    await tray.copy(item)?.value
    #expect(tray.problem == CopyTrayError.clipboard.errorDescription)
    #expect(fixture.writes.isEmpty)
    let path = tray.store.directory.appending(path: item.name)
    let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    let external = fixture.root.appending(path: "unrelated")
    try Data("secret".utf8).write(to: external)
    try FileManager.default.removeItem(at: path)
    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: external)
    fixture.writable = true
    await tray.copy(item)?.value
    #expect(tray.problem == CopyTrayError.storage.errorDescription)
    #expect(fixture.writes.isEmpty)
    tray.show(item)
    await tray.confirmRemoval(item)?.value
    #expect(try Data(contentsOf: external) == Data("secret".utf8))
}

@MainActor @Test func copyTrayAdaptsMixedTilesAndRestrictsPasteToFocusedResponder() {
    let compact = CopyTrayLayout(size: CGSize(width: 144, height: 72), expanded: false, scale: 200)
    let standard = CopyTrayLayout(size: CGSize(width: 192, height: 116), expanded: false, scale: 200)
    let narrow = CopyTrayLayout(size: CGSize(width: 125, height: 190), expanded: false, scale: 200)
    let popup = CopyTrayLayout(size: CGSize(width: 820, height: 630), expanded: true, scale: 200)
    let scaled = CopyTrayLayout(size: CGSize(width: 820, height: 630), expanded: true, scale: 110)
    #expect(compact.strip && compact.tileHeight <= 72)
    #expect(standard.columns == 2 && standard.tileHeight + 32 <= 116)
    #expect(narrow.columns == 1 && !narrow.showsScale)
    #expect(popup.showsScale && popup.columns > narrow.columns)
    #expect(scaled.columns > popup.columns && scaled.tileHeight < popup.tileHeight)
    #expect(CopyTrayPasteTarget.handles(key: "v", modifiers: .command, focused: true))
    #expect(!CopyTrayPasteTarget.handles(key: "v", modifiers: .command, focused: false))
    #expect(!CopyTrayPasteTarget.handles(key: "v", modifiers: [.command, .shift], focused: true))
    #expect(!CopyTrayPasteTarget.handles(key: "c", modifiers: .command, focused: true))
    #expect(!CopyTrayPasteTarget.handles(key: "v", modifiers: [], focused: true))
}

@MainActor @Test func copyTrayRetainsTIFFAndJPEGAndRefusesCorruptImages() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    let tray = fixture.launch()
    await tray.mount(collapsed: false)
    for format in [UTType.tiff, UTType.jpeg] {
        let bytes = try CopyTrayFixture.image(type: format)
        fixture.input = .image(bytes)
        await tray.paste()?.value
        let item = try #require(tray.items.first)
        await tray.copy(item)?.value
        #expect(fixture.writes.last?.0 == bytes)
        #expect(fixture.writes.last?.1 == format.identifier)
        let url = tray.store.directory.appending(path: item.name)
        let bad = Data(bytes.prefix(14))
        try bad.write(to: url)
        let copied = fixture.writes.count
        await tray.copy(item)?.value
        #expect(fixture.writes.count == copied)
        #expect(try Data(contentsOf: url) == bad)
        #expect(tray.problem != nil)
        tray.problem = nil
    }
}

@MainActor @Test func copyTrayRejectsRedirectedStorage() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    let tray = fixture.launch()
    let redirected = fixture.root.appending(path: "redirected", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: false,
                                             attributes: [.posixPermissions: 0o700])
    try FileManager.default.createSymbolicLink(at: tray.store.directory, withDestinationURL: redirected)
    await tray.mount(collapsed: false)
    #expect(tray.problem == CopyTrayError.storage.errorDescription)
    fixture.input = .text("private")
    await tray.paste()?.value
    #expect(tray.items.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: redirected.path).isEmpty)
}

@MainActor @Test func copyTrayYieldsToOtherEditorsDisabledWidgetsAndPreviewSheets() {
    for enabled in [true, false] {
        for firstResponder in [true, false] {
            for hasSheet in [true, false] {
                for hidden in [true, false] {
                    let focused = CopyTrayPasteTarget.acceptsPaste(enabled: enabled, isFirstResponder: firstResponder,
                                                                  hasSheet: hasSheet, hidden: hidden)
                    let handles = CopyTrayPasteTarget.handles(key: "v", modifiers: .command, focused: focused)
                    #expect(handles == (enabled && firstResponder && !hasSheet && !hidden))
                }
            }
        }
    }
}

@MainActor @Test func copyTrayGuardsQuitImmediatelyAndSavesEveryRapidPasteInOrder() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    let tray = fixture.launch()
    await tray.mount(collapsed: false)
    #expect(!fixture.queue.busy)
    let sequence = ["one", "two", "three"]
    for text in sequence {
        fixture.input = .text(text)
        tray.paste()
        // No suspension between pressing Paste and deciding whether to allow quit.
        #expect(fixture.queue.busy)
    }
    #expect(fixture.reads == 3)
    fixture.input = .text("never pasted")
    tray.deactivate()
    let next = fixture.launch()
    await next.mount(collapsed: false)
    #expect(!fixture.queue.busy)
    var restored: [String] = []
    for entry in next.items.reversed() {
        if case .text(let text) = try await next.store.display(entry, preview: true) {
            restored.append(text)
        }
    }
    #expect(restored == sequence)
    let item = try #require(next.items.first)
    next.show(item)
    next.confirmRemoval(item)
    #expect(fixture.queue.busy)
    await fixture.queue.drain()
    #expect(!fixture.queue.busy)
    #expect(next.items.count == 2)
}

@MainActor @Test func copyTrayReleasesWriteGuardAfterCancellationAndFailures() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    let tray = fixture.launch()
    await tray.mount(collapsed: false)
    fixture.input = .text("first")
    tray.paste()
    fixture.input = .text("cancelled")
    let pending = try #require(tray.paste())
    pending.cancel()
    fixture.input = .image(Data([0]))
    tray.paste()
    #expect(fixture.queue.busy)
    await fixture.queue.drain()
    #expect(!fixture.queue.busy)
    #expect(tray.problem == CopyTrayError.unreadable.errorDescription)
    #expect(tray.items.count == 1)
    let files = try FileManager.default.contentsOfDirectory(atPath: tray.store.directory.path)
    #expect(files == tray.items.map(\.name))
}

@MainActor @Test func copyTrayDiscardsStaleCopiesAfterClipboardFocusOrIntentChanges() async throws {
    let fixture = try CopyTrayFixture()
    defer { fixture.remove() }
    let tray = fixture.launch()
    await tray.mount(collapsed: false)
    fixture.input = .image(try CopyTrayFixture.image())
    await tray.paste()?.value
    fixture.input = .text("latest")
    await tray.paste()?.value
    let image = try #require(tray.items.first { $0.kind == .image })
    let text = try #require(tray.items.first { $0.kind == .text })

    let external = try #require(tray.copy(image))
    fixture.revision += 1
    await external.value
    #expect(tray.problem == CopyTrayError.changed.errorDescription)
    #expect(fixture.writes.isEmpty)
    tray.problem = nil

    let oldSession = try #require(tray.copy(image))
    tray.deactivate()
    await tray.mount(collapsed: false)
    await oldSession.value
    #expect(fixture.writes.isEmpty)

    tray.show(image)
    let dismissed = try #require(tray.copy(image))
    tray.preview = nil
    tray.show(image)
    await dismissed.value
    tray.preview = nil
    #expect(fixture.writes.isEmpty)

    let superseded = try #require(tray.copy(image))
    let latest = try #require(tray.copy(text))
    await superseded.value
    await latest.value
    #expect(fixture.writes.map(\.0) == [Data("latest".utf8)])
    #expect(tray.copied == text.id)
}
