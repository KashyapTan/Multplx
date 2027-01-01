import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

struct ChatAttachment: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let url: URL?
    let reference: String?
    let isImage: Bool
    let byteCount: Int

    init(id: UUID, name: String, url: URL, isImage: Bool, byteCount: Int) {
        self.id = id
        self.name = name
        self.url = url
        self.isImage = isImage
        self.byteCount = byteCount
        reference = nil
    }

    /// A host handle is opaque. Never open it as a path or use it as a filename.
    init(reference: String) {
        let hash = SHA256.hash(data: Data(reference.utf8))
        id = hash.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        if Self.isSkillReference(reference) {
            name = Self.skillName(reference) ?? "Selected skill"
        } else {
            name = "Saved attachment · " + id.uuidString.prefix(6)
        }
        url = nil
        isImage = false
        byteCount = 0
        self.reference = reference
    }

    @MainActor
    func register(host: NativeHostStore, target: NativeTarget, id: String = UUID().uuidString) async throws -> String {
        guard host.isReady, host.snapshot?.agents.contains(where: { $0.target == target }) == true else {
            throw ChatAttachmentError.recipientChanged
        }
        if let reference {
            if isSkill && Self.skillName(reference) == nil {
                throw ChatFailure.unavailable("This skill changed. Remove it and choose it again in Skills.")
            }
            return reference
        }
        guard let url, ChatAttachmentStore(home: host.home).validated(self) else { throw ChatAttachmentError.invalidFile }
        let payload = AddAttachment(target: target, path: url.path)
        let receipt: NativeReceipt = try await host.request("add_attachment", payload, id: id)
        guard let handle = receipt.attachmentID, !handle.isEmpty else {
            throw ChatFailure.uncertain("The workspace did not confirm the saved attachment. Check delivery.")
        }
        return handle
    }

    private struct AddAttachment: Encodable, Sendable {
        let target: NativeTarget
        let path: String
    }

    func preview(maxPixelSize: Int) -> CGImage? {
        guard isImage, let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }
}

enum ChatAttachmentSource: Sendable {
    case file(URL)
    case image(Data)
}

struct ChatAttachmentStore: Sendable {
    let directory: URL

    init(home: URL) {
        self.init(directory: home.deletingLastPathComponent().appending(path: "Attachments", directoryHint: .isDirectory))
    }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Multplx/Attachments", directoryHint: .isDirectory)) {
        self.directory = URL(fileURLWithPath: Self.systemPath(directory), isDirectory: true)
    }

    // Foundation can shorten /private/var to /var even after resolving links.
    // Expand only the two system aliases. Refuse arbitrary symlinks at open.
    private static func systemPath(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    func importAttachment(_ source: ChatAttachmentSource) throws -> ChatAttachment {
        let manager = FileManager.default
        let id = UUID()
        let folder = folder(for: id)
        let name: String
        switch source {
        case .file(let url): name = url.lastPathComponent
        case .image: name = "Pasted Image.png"
        }
        guard Self.isValidName(name) else { throw ChatAttachmentError.invalidFile }

        try ensureDirectory()
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let destination = folder.appending(path: name, directoryHint: .notDirectory)
        do {
            let bytes: Data
            switch source {
            case .file(let url): bytes = try Self.readSelectedFile(url)
            case .image(let data): bytes = try Self.pastedImage(data)
            }
            guard bytes.count <= 512 * 1024 else { throw ChatAttachmentError.limit }
            let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
            guard descriptor >= 0 else { throw ChatAttachmentError.invalidStorage }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try output.write(contentsOf: bytes)
            try output.close()
            let imageSource = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            let imageType = imageSource.flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
            let attachment = ChatAttachment(
                id: id, name: name, url: destination, isImage: imageType?.conforms(to: .image) == true,
                byteCount: bytes.count
            )
            guard validated(attachment) else { throw ChatAttachmentError.invalidFile }
            return attachment
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    func validated(_ attachment: ChatAttachment) -> Bool {
        guard let expected = Self.expectedFileURL(name: attachment.name, inside: folder(for: attachment.id)),
              let url = attachment.url, url.isFileURL, expected.path == url.path,
              Self.isPrivate(directory, type: S_IFDIR), Self.isPrivate(expected.deletingLastPathComponent(), type: S_IFDIR),
              let metadata = Self.metadata(for: expected), Self.isPrivate(metadata, type: S_IFREG) else { return false }
        return metadata.st_nlink == 1 && metadata.st_size == attachment.byteCount
    }

    // Check the bounded private copy before the composer hands off its draft.
    // Only the host can inspect opaque handles and confirm model capabilities.
    func validateDelivery(_ files: [ChatAttachment], provider: String) throws {
        for file in files where file.reference == nil {
            guard let url = file.url, validated(file) else { throw ChatAttachmentError.invalidFile }
            let bytes = try Self.readSelectedFile(url)
            if bytes.starts(with: "%PDF-".utf8) {
                guard provider == "claude" else {
                    throw ChatFailure.attachment(file.id, "Remove the PDF or send it with Claude.", supportedBy: "claude")
                }
            } else if !Self.isSupportedImage(bytes) &&
                      (bytes.contains(0) || String(data: bytes, encoding: .utf8) == nil) {
                throw ChatFailure.attachment(file.id, "Remove the unsupported file. Use plain text, PNG, JPEG, GIF or WebP.")
            }
        }
    }

    private static func isSupportedImage(_ bytes: Data) -> Bool {
        bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) || bytes.starts(with: [255, 216, 255]) ||
            bytes.starts(with: "GIF87a".utf8) || bytes.starts(with: "GIF89a".utf8) ||
            (bytes.starts(with: "RIFF".utf8) && bytes.dropFirst(8).starts(with: "WEBP".utf8))
    }

    func restored(id: UUID, name: String, isImage: Bool, byteCount: Int) -> ChatAttachment? {
        guard let url = Self.expectedFileURL(name: name, inside: folder(for: id)) else { return nil }
        let attachment = ChatAttachment(id: id, name: name, url: url, isImage: isImage, byteCount: byteCount)
        return validated(attachment) ? attachment : nil
    }

    func discard(_ attachment: ChatAttachment) {
        guard validated(attachment) else { return }
        try? FileManager.default.removeItem(at: folder(for: attachment.id))
    }

    private func ensureDirectory() throws {
        if Self.metadata(for: directory) == nil {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
        guard Self.isPrivate(directory, type: S_IFDIR) else { throw ChatAttachmentError.invalidStorage }
    }

    private func folder(for id: UUID) -> URL {
        directory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\u{0}")
    }

    private static func expectedFileURL(name: String, inside folder: URL) -> URL? {
        guard isValidName(name) else { return nil }
        return folder.appending(path: name, directoryHint: .notDirectory)
    }

    private static func metadata(for url: URL) -> stat? {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { return nil }
        return metadata
    }

    private static func isPrivate(_ url: URL, type: mode_t) -> Bool {
        metadata(for: url).map { isPrivate($0, type: type) } ?? false
    }

    private static func isPrivate(_ metadata: stat, type: mode_t) -> Bool {
        (metadata.st_mode & S_IFMT) == type && metadata.st_uid == geteuid() && (metadata.st_mode & 0o077) == 0
    }

    // Validate the opened descriptor and read a bounded number of bytes. A
    // replacement symlink, directory or pipe must never become the input.
    private static func readSelectedFile(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw ChatAttachmentError.invalidFile }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let descriptor = open(systemPath(url), O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw ChatAttachmentError.invalidFile }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw ChatAttachmentError.invalidFile
        }
        guard metadata.st_size <= 512 * 1024 else { throw ChatAttachmentError.limit }
        let data = try input.read(upToCount: Int(metadata.st_size) + 1) ?? Data()
        guard data.count == metadata.st_size else { throw ChatAttachmentError.invalidFile }
        return data
    }

    private static func pastedImage(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw ChatAttachmentError.invalidImage
        }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier {
            guard CGImageSourceGetStatus(source) == .statusComplete else { throw ChatAttachmentError.invalidImage }
            return data
        }
        let output = NSMutableData()
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let writer = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { throw ChatAttachmentError.invalidImage }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw ChatAttachmentError.invalidImage }
        return output as Data
    }
}

enum ChatAttachmentError: LocalizedError {
    case invalidFile, invalidStorage, invalidImage, recipientChanged, unavailable, limit

    var errorDescription: String? {
        switch self {
        case .limit: "Attach up to 8 files totaling 512 KiB or less."
        case .recipientChanged: "This chat changed. Check the recipient before sending."
        case .unavailable: "The app couldn’t confirm that the attachment was saved."
        case .invalidFile: "Choose a readable file."
        case .invalidStorage: "Multplx couldn’t open its private attachment folder."
        case .invalidImage: "Multplx couldn’t read the copied image."
        }
    }
}

extension ChatAttachmentSource {
    @MainActor
    static func canRead(from pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains { $0 == .fileURL || isImageType($0) } == true
    }

    @MainActor
    static func read(from pasteboard: NSPasteboard) -> [Self] {
        read(items: pasteboard.pasteboardItems ?? [])
    }

    @MainActor
    static func read(items: [NSPasteboardItem]) -> [Self] {
        var sources: [Self] = []
        for item in items {
            if let urlString = item.string(forType: .fileURL), let url = URL(string: urlString), url.isFileURL {
                sources.append(.file(url))
            } else if let type = item.types.first(where: isImageType),
                      let data = item.data(forType: type) {
                sources.append(.image(data))
            }
        }
        return sources
    }

    private static func isImageType(_ type: NSPasteboard.PasteboardType) -> Bool {
        UTType(type.rawValue)?.conforms(to: .image) == true
    }
}
