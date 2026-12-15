import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Multplx

@Test func attachmentCopiesTheSelectedBytesWithItsFilename() throws {
    let fixture = try AttachmentFixture()
    defer { fixture.remove() }
    let source = fixture.root.appending(path: "Release Notes [Dec].txt")
    let bytes = Data([0x00, 0x41, 0xF0, 0x5C, 0x0D, 0x0A, 0x7F])
    try bytes.write(to: source)

    let first = try fixture.store.importAttachment(.file(source))
    let second = try fixture.store.importAttachment(.file(source))
    try FileManager.default.removeItem(at: source)

    #expect(first.name == "Release Notes [Dec].txt")
    #expect(first.byteCount == bytes.count)
    #expect(!first.isImage)
    #expect(first.id != second.id)
    #expect(try Data(contentsOf: #require(first.url)) == bytes)
    #expect(try Data(contentsOf: #require(second.url)) == bytes)
    #expect(fixture.store.validated(first))
    #expect(fixture.store.restored(id: first.id, name: first.name, isImage: false, byteCount: bytes.count) == first)

    fixture.store.discard(first)
    let file = try #require(first.url)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(fixture.store.validated(second))
}

@MainActor
@Test func attachmentPasteboardCapturesImageAndFilesWithNativeTextFallback() throws {
    let fixture = try AttachmentFixture()
    defer { fixture.remove() }
    let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
    defer { pasteboard.releaseGlobally() }
    let text = "Paste native text with\nmore than one line."
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)

    #expect(ChatAttachmentSource.read(from: pasteboard).isEmpty)
    #expect(pasteboard.string(forType: .string) == text)

    let document = fixture.root.appending(path: "Pasted Report.txt")
    try Data(text.utf8).write(to: document)
    let file = NSPasteboardItem()
    file.setString(document.absoluteString, forType: .fileURL)
    file.setString(document.path, forType: .string)
    let png = try fixture.imageData(type: .png)
    let image = NSPasteboardItem()
    image.setData(png, forType: .png)
    pasteboard.clearContents()
    #expect(pasteboard.writeObjects([file, image]))

    let sources = ChatAttachmentSource.read(from: pasteboard)
    #expect(sources.count == 2)
    let attachments = try sources.map(fixture.store.importAttachment)
    let first = try #require(attachments.first)
    let screenshot = try #require(attachments.last)
    #expect(first.name == "Pasted Report.txt")
    #expect(try Data(contentsOf: #require(first.url)) == Data(text.utf8))
    #expect(screenshot.name == "Pasted Image.png")
    #expect(screenshot.isImage)
    #expect(try Data(contentsOf: #require(screenshot.url)) == png)
    #expect(screenshot.preview(maxPixelSize: 32) != nil)

    pasteboard.clearContents()
    pasteboard.setData(try fixture.imageData(type: .tiff), forType: .tiff)
    let converted = try #require(ChatAttachmentSource.read(from: pasteboard).first)
    let convertedAttachment = try fixture.store.importAttachment(converted)
    #expect(convertedAttachment.name == "Pasted Image.png")
    #expect(try Data(contentsOf: #require(convertedAttachment.url)).prefix(8) == png.prefix(8))
}

@Test func attachmentStoreRejectsUntrustedPathsAndModifiedFiles() throws {
    let fixture = try AttachmentFixture()
    defer { fixture.remove() }
    let source = fixture.root.appending(path: "Original.txt")
    let bytes = Data("Attachment content".utf8)
    try bytes.write(to: source)
    let original = try fixture.store.importAttachment(.file(source))
    let forged = ChatAttachment(id: original.id, name: original.name, url: source,
                                isImage: false, byteCount: bytes.count)

    #expect(!fixture.store.validated(forged))
    #expect(fixture.store.restored(id: original.id, name: "../Original.txt", isImage: false, byteCount: bytes.count) == nil)
    #expect(throws: ChatAttachmentError.self) { try fixture.store.importAttachment(.file(fixture.root)) }
    #expect(throws: ChatAttachmentError.self) { try fixture.store.importAttachment(.image(Data("Not an image".utf8))) }

    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: #require(original.url).path)
    #expect(!fixture.store.validated(original))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: #require(original.url).path)
    try Data("Changed".utf8).write(to: #require(original.url))
    #expect(!fixture.store.validated(original))

    try FileManager.default.removeItem(at: #require(original.url))
    try FileManager.default.createSymbolicLink(at: #require(original.url), withDestinationURL: source)
    #expect(!fixture.store.validated(original))
    let invalidURL = try #require(original.url)
    #expect(throws: ChatAttachmentError.self) { try fixture.store.importAttachment(.file(invalidURL)) }
}

private struct AttachmentFixture {
    let root: URL
    let store: ChatAttachmentStore

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        store = ChatAttachmentStore(directory: root.appending(path: "Attachments", directoryHint: .isDirectory))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func imageData(type: UTType) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.12, green: 0.57, blue: 0.81, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

@Test func registeredAttachmentsNeverOpenOpaqueHandlesAsFiles() throws {
    let fixture = try AttachmentFixture()
    defer { fixture.remove() }
    let url = fixture.root.appending(path: "do-not-open.png")
    try fixture.imageData(type: .png).write(to: url)
    let handle = ChatAttachment(reference: url.path)
    #expect(handle == ChatAttachment(reference: url.path))
    #expect(handle.url == nil)
    #expect(!handle.name.contains(url.lastPathComponent))
    #expect(handle.preview(maxPixelSize: 8) == nil)
    #expect(!fixture.store.validated(handle))
    fixture.store.discard(handle)
    #expect(FileManager.default.fileExists(atPath: url.path))
}

@Test func attachmentStagingUsesWorkspaceParentAndRejectsOversizeFiles() throws {
    let fixture = try AttachmentFixture()
    defer { fixture.remove() }
    let store = ChatAttachmentStore(home: fixture.root.appending(path: "Workspace", directoryHint: .isDirectory))
    #expect(store.directory == fixture.store.directory)
    let url = fixture.root.appending(path: "too-large.bin")
    try Data(repeating: 0, count: 512 * 1024 + 1).write(to: url)
    #expect(throws: ChatAttachmentError.limit) { try store.importAttachment(.file(url)) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty)
}
