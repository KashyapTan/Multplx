import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One active transfer per workspace bounds the assembled bytes and the
/// ImageIO working set. A viewer jumps ahead of queued thumbnails.
actor ChatImageLoader {
    typealias Read = @Sendable (UInt64) async throws -> ChatImageChunk
    static let chunkLimit = 384 * 1024
    static let thumbnailEdge = 768
    private var loading = false
    private var waiting = [(id: UUID, continuation: CheckedContinuation<Void, Error>)]()

    private final class Preview {
        let item: ChatImageItem
        let pixels: CGImage
        init(_ item: ChatImageItem, _ pixels: CGImage) { self.item = item; self.pixels = pixels }
    }

    private let cache: NSCache<NSString, Preview> = {
        let cache = NSCache<NSString, Preview>()
        cache.countLimit = 64
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    private func cached(_ item: ChatImageItem) -> CGImage? {
        guard let preview = cache.object(forKey: item.id as NSString), preview.item.belongs(to: item.target),
              preview.item.image.matches(item.image) else { return nil }
        return preview.pixels
    }

    func thumbnail(_ item: ChatImageItem, read: Read) async throws -> CGImage {
        try Task.checkCancellation()
        if let pixels = cached(item) { return pixels }
        try await acquire(original: false)
        defer { release() }
        try Task.checkCancellation()
        if let pixels = cached(item) { return pixels }
        let bytes = try await load(item.image, read: read)
        let pixels = try decode(bytes, image: item.image, thumbnail: true)
        try Task.checkCancellation()
        cache.setObject(Preview(item, pixels), forKey: item.id as NSString, cost: pixels.bytesPerRow * pixels.height)
        return pixels
    }

    func original(_ item: ChatImageItem, read: Read) async throws -> ChatImageOriginal {
        try await acquire(original: true)
        defer { release() }
        let bytes = try await load(item.image, read: read)
        let pixels = try decode(bytes, image: item.image, thumbnail: false)
        return ChatImageOriginal(pixels: pixels, data: bytes)
    }

    private func acquire(original: Bool) async throws {
        try Task.checkCancellation()
        if !loading { loading = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiting.insert((id, continuation), at: original ? 0 : waiting.count)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiting.isEmpty { loading = false }
        else { waiting.removeFirst().continuation.resume() }
    }

    private static let invalid = NativeHostError(code: "invalid_payload",
        message: "This image couldn’t be verified. Try opening it again.")

    private func load(_ image: ChatImage, read: Read) async throws -> Data {
        guard image.isValid else { throw Self.invalid }
        let size = Int(image.size)
        var bytes = Data(capacity: size)
        while bytes.count < size {
            try Task.checkCancellation()
            let offset = UInt64(bytes.count)
            let chunk = try await read(offset)
            guard chunk.offset == offset, chunk.imageID == image.id, chunk.size == image.size,
                  chunk.sha256 == image.sha256, chunk.data.count == min(Self.chunkLimit, size - bytes.count)
            else { throw Self.invalid }
            bytes.append(chunk.data)
        }
        try Task.checkCancellation()
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == image.sha256 else { throw Self.invalid }
        return bytes
    }

    static func dimensionsFit(width: Int, height: Int) -> Bool {
        (1...16_384).contains(width) && (1...16_384).contains(height) && width * height <= 40_000_000
    }

    // Decode only the first frame of animated images. The verified original
    // retains the remaining frames and metadata for download.
    private func decode(_ data: Data, image: ChatImage, thumbnail: Bool) throws -> CGImage {
        try Task.checkCancellation()
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == image.type?.identifier,
              CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete,
              let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = fields[kCGImagePropertyPixelWidth] as? Int,
              let height = fields[kCGImagePropertyPixelHeight] as? Int,
              Self.dimensionsFit(width: width, height: height) else { throw Self.invalid }
        let edge = thumbnail ? min(Self.thumbnailEdge, max(width, height)) : max(width, height)
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: edge
        ] as CFDictionary), CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              max(pixels.width, pixels.height) <= edge,
              thumbnail || (min(pixels.width, pixels.height) == min(width, height) &&
                            max(pixels.width, pixels.height) == edge) else { throw Self.invalid }
        return pixels
    }
}
