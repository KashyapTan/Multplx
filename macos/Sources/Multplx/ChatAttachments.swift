import AppKit
import ImageIO
import UniformTypeIdentifiers

struct ChatAttachment: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let url: URL
    let isImage: Bool
    let byteCount: Int

    func preview(maxPixelSize: Int) -> CGImage? {
        guard isImage, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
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
    case recordedImage(Data, name: String)
}

struct ChatAttachmentStore: Sendable {
    let directory: URL

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Multplx/Attachments", directoryHint: .isDirectory)) {
        // Resolve the system's Application Support ancestors while keeping the storage directory itself verifiable.
        self.directory = directory.deletingLastPathComponent().resolvingSymlinksInPath()
            .appending(path: directory.lastPathComponent, directoryHint: .isDirectory)
    }

    func importAttachment(_ source: ChatAttachmentSource) throws -> ChatAttachment {
        let manager = FileManager.default
        let id = UUID()
        let folder = folder(for: id)
        let name: String
        switch source {
        case .file(let url): name = url.lastPathComponent
        case .image: name = "Pasted Image.png"
        case .recordedImage(_, let originalName): name = originalName
        }
        guard Self.isValidName(name) else { throw ChatAttachmentError.invalidFile }

        try ensureDirectory()
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let destination = folder.appending(path: name, directoryHint: .notDirectory)
        do {
            switch source {
            case .file(let url):
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard url.isFileURL, let metadata = Self.metadata(for: url),
                      (metadata.st_mode & S_IFMT) == S_IFREG else { throw ChatAttachmentError.invalidFile }
                try manager.copyItem(at: url, to: destination)
            case .image(let data):
                try Self.writeImage(data, to: destination)
            case .recordedImage(let data, _):
                try data.write(to: destination)
            }

            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let file = try destination.resourceValues(forKeys: [.fileSizeKey])
            let imageSource = CGImageSourceCreateWithURL(destination as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            let imageType = imageSource.flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
            let attachment = ChatAttachment(
                id: id, name: name, url: destination, isImage: imageType?.conforms(to: .image) == true,
                byteCount: file.fileSize ?? 0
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
              attachment.url.isFileURL, expected.path == attachment.url.path,
              Self.isPrivate(directory, type: S_IFDIR), Self.isPrivate(expected.deletingLastPathComponent(), type: S_IFDIR),
              let metadata = Self.metadata(for: expected), Self.isPrivate(metadata, type: S_IFREG) else { return false }
        return metadata.st_nlink == 1 && metadata.st_size == attachment.byteCount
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

    private static func writeImage(_ data: Data, to destination: URL) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw ChatAttachmentError.invalidImage
        }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier {
            guard CGImageSourceGetStatus(source) == .statusComplete else { throw ChatAttachmentError.invalidImage }
            try data.write(to: destination)
            return
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw ChatAttachmentError.invalidImage }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw ChatAttachmentError.invalidImage }
    }
}

enum ChatAttachmentError: LocalizedError {
    case invalidFile, invalidStorage, invalidImage

    var errorDescription: String? {
        switch self {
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
        var sources: [Self] = []
        for item in pasteboard.pasteboardItems ?? [] {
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
