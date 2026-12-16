import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum CopyTrayError: LocalizedError {
    case queueFull, changed, textTooLarge, noContent, unreadable, tooLarge, storage, clipboard

    var errorDescription: String? {
        switch self {
        case .queueFull: "Copy Tray is still saving. Try pasting again when it finishes."
        case .changed: "The clipboard changed. Copy again to replace its new contents."
        case .textTooLarge: "Choose text up to 1 MiB."
        case .noContent: "Copy text or a PNG, TIFF or JPEG image, then paste it here."
        case .unreadable: "This item couldn’t be read."
        case .tooLarge: "Choose an image up to 128 MiB, 32 megapixels and 16,384 pixels per side."
        case .storage: "Check the private Copy Tray folder and available disk space."
        case .clipboard: "Couldn’t copy this item. Try again."
        }
    }
}

enum TrayContent: Sendable, Equatable {
    case image(Data)
    case text(String)

    var byteCount: Int {
        switch self {
        case .text(let text): text.utf8.count
        case .image(let bytes): bytes.count
        }
    }
}

enum TrayDisplay: Sendable {
    case image(CGImage)
    case text(String)
}

struct TrayEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date

    enum Kind: String, Sendable { case image, text }
    let kind: Kind

    var name: String { id.uuidString + "." + kind.rawValue }
}

// ImageIO only receives raster bytes, never a URL or pasteboard object. Preserve
// the input representation so copying a screenshot never copies its thumbnail.
struct ScreenshotRaster {
    static let byteLimit = 128 * 1024 * 1024
    let type: String
    private let source: CGImageSource

    init(_ bytes: Data) throws {
        guard bytes.count <= Self.byteLimit else { throw CopyTrayError.tooLarge }
        let format: UTType
        if bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) {
            format = .png
        } else if bytes.starts(with: [73, 73, 42, 0]) || bytes.starts(with: [77, 77, 0, 42]) {
            format = .tiff
        } else if bytes.starts(with: [255, 216, 255]) {
            format = .jpeg
        } else {
            throw CopyTrayError.unreadable
        }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              CGImageSourceGetType(source) as String? == format.identifier,
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { throw CopyTrayError.unreadable }
        guard width <= 16_384, height <= 16_384, width * height <= 32_000_000 else {
            throw CopyTrayError.tooLarge
        }
        self.source = source
        type = format.identifier
    }

    func image(edge: Int) throws -> CGImage {
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ] as CFDictionary), CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { throw CopyTrayError.unreadable }
        return image
    }
}

// A single serial decoder per tray bounds peak memory even in a very wide grid.
// There is no manifest to overwrite or prune. A single atomic rename publishes a paste.
actor CopyTrayStore {
    nonisolated let directory: URL

    init(home: URL, homeID: String) {
        let identity = SHA256.hash(data: Data((home.path + "\u{0}" + homeID).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let path = home.deletingLastPathComponent().path
        let parent = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        directory = URL(fileURLWithPath: parent, isDirectory: true)
            .appending(path: "CopyTray-" + identity, directoryHint: .isDirectory)
    }

    func list() throws -> [TrayEntry] {
        try Task.checkCancellation()
        guard let folder = try openFolder() else { return [] }
        guard let stream = fdopendir(folder) else {
            close(folder)
            throw CopyTrayError.storage
        }
        defer { closedir(stream) }
        var entries: [TrayEntry] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw CopyTrayError.storage }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), parts[0] == id.uuidString,
                  let kind = TrayEntry.Kind(rawValue: String(parts[1])) else { continue }
            var info = stat()
            guard fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw CopyTrayError.storage }
            let time = info.st_birthtimespec
            let date = Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
            entries.append(TrayEntry(id: id, date: date, kind: kind))
        }
        return entries.sorted { $0.date > $1.date }
    }

    private static let textLimit = 1024 * 1024

    func save(_ content: TrayContent) throws {
        try Task.checkCancellation()
        let data: Data
        let kind: TrayEntry.Kind
        switch content {
        case .image(let bytes):
            _ = try ScreenshotRaster(bytes).image(edge: 320)
            data = bytes
            kind = .image
        case .text(let string):
            guard !string.isEmpty else { throw CopyTrayError.noContent }
            guard string.utf8.count <= Self.textLimit else { throw CopyTrayError.textTooLarge }
            data = Data(string.utf8)
            kind = .text
        }
        guard let folder = try openFolder(create: true) else { throw CopyTrayError.storage }
        defer { close(folder) }
        let item = TrayEntry(id: UUID(), date: Date(), kind: kind)
        let temporary = "." + item.name + ".partial"
        let descriptor = openat(folder, temporary, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CopyTrayError.storage }
        defer { unlinkat(folder, temporary, 0) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try output.write(contentsOf: data)
        try output.synchronize()
        try output.close()
        guard renameatx_np(folder, temporary, folder, item.name, UInt32(RENAME_EXCL)) == 0 else {
            throw CopyTrayError.storage
        }
    }

    func display(_ item: TrayEntry, preview: Bool = false) throws -> TrayDisplay {
        try Task.checkCancellation()
        switch item.kind {
        case .image: return .image(try ScreenshotRaster(read(item)).image(edge: preview ? 4096 : 320))
        case .text:
            let string = try text(item)
            return .text(preview ? string : String(string.prefix(512)))
        }
    }

    func original(_ item: TrayEntry) throws -> (data: Data, type: String) {
        try Task.checkCancellation()
        switch item.kind {
        case .image:
            let data = try read(item)
            let raster = try ScreenshotRaster(data)
            _ = try raster.image(edge: 320)
            return (data, raster.type)
        case .text:
            return (Data(try text(item).utf8), UTType.utf8PlainText.identifier)
        }
    }

    private func text(_ item: TrayEntry) throws -> String {
        guard let string = String(data: try read(item), encoding: .utf8), !string.isEmpty else {
            throw CopyTrayError.unreadable
        }
        return string
    }

    func remove(_ item: TrayEntry) throws {
        guard let folder = try openFolder() else { throw CopyTrayError.storage }
        defer { close(folder) }
        guard unlinkat(folder, item.name, 0) == 0 else { throw CopyTrayError.storage }
    }

    private func read(_ item: TrayEntry) throws -> Data {
        guard let folder = try openFolder() else { throw CopyTrayError.storage }
        defer { close(folder) }
        let descriptor = openat(folder, item.name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw CopyTrayError.storage }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw CopyTrayError.storage }
        if item.kind == .text && info.st_size > Self.textLimit { throw CopyTrayError.textTooLarge }
        guard info.st_size <= ScreenshotRaster.byteLimit else { throw CopyTrayError.tooLarge }
        guard let data = try input.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size else {
            throw CopyTrayError.unreadable
        }
        return data
    }

    private func openFolder(create: Bool = false) throws -> Int32? {
        if create {
            let parent = open(directory.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
            guard parent >= 0 else { throw CopyTrayError.storage }
            defer { close(parent) }
            guard mkdirat(parent, directory.lastPathComponent, 0o700) == 0 || errno == EEXIST else {
                throw CopyTrayError.storage
            }
        }
        let folder = open(directory.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        if folder < 0, errno == ENOENT { return nil }
        guard folder >= 0 else { throw CopyTrayError.storage }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(folder)
            throw CopyTrayError.storage
        }
        return folder
    }
}
