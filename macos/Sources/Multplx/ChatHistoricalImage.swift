import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A verified location in a Codex rollout. It holds no decoded or encoded image bytes.
struct ChatHistoricalImage: Equatable, Sendable {
    struct Source: Equatable, Sendable {
        let url: URL
        let threadID: String
        let device: dev_t
        let inode: ino_t
    }

    private struct Record: Equatable, Sendable {
        let source: Source
        let offset: UInt64
        let byteCount: Int
        let digest: SHA256.Digest

        func readContent() throws -> [ChatObject] {
            let descriptor = Darwin.open(source.url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw ChatHistoricalImage.unavailable }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_dev == source.device, info.st_ino == source.inode, info.st_size >= 0,
                  offset <= UInt64(info.st_size), UInt64(byteCount) <= UInt64(info.st_size) - offset,
                  let header = try file.read(upToCount: 32_768),
                  ChatRuntime.matchesTranscriptHeader(header, threadID: source.threadID) else {
                throw ChatHistoricalImage.unavailable
            }
            try file.seek(toOffset: offset)
            guard let bytes = try file.read(upToCount: byteCount), bytes.count == byteCount,
                  SHA256.hash(data: bytes) == digest,
                  let record = try JSONSerialization.jsonObject(with: bytes) as? ChatObject,
                  let payload = record["payload"] as? ChatObject else { throw ChatHistoricalImage.unavailable }
            if record["type"] as? String == "response_item",
               payload["type"] as? String == "message", payload["role"] as? String == "user",
               let content = payload["content"] as? [ChatObject] { return content }
            if record["type"] as? String == "event_msg", payload["type"] as? String == "item_completed",
               let user = payload["item"] as? ChatObject, user["type"] as? String == "UserMessage",
               let content = user["content"] as? [ChatObject] { return content }
            throw ChatHistoricalImage.unavailable
        }
    }

    private enum Format: String, CaseIterable, Sendable {
        case png, jpeg, gif, webp

        var contentType: UTType {
            switch self {
            case .png: .png
            case .jpeg: .jpeg
            case .gif: .gif
            case .webp: .webP
            }
        }

        var prefix: String { "data:image/\(rawValue);base64," }
    }

    private let record: Record
    let position: Int
    private let format: Format

    private static let maximumEncodedImage = 12 * 1024 * 1024
    private static let maximumEncodedImages = 32 * 1024 * 1024
    private static let maximumRecord = 64 * 1024 * 1024
    private static let unavailable = ChatFailure.unavailable("The original image data is unavailable or has changed.")

    static func references(in blocks: [ChatObject], positions: [Int], source: Source?, offset: UInt64,
                           bytes: Data) -> [Self] {
        guard let source, bytes.count <= maximumRecord else { return [] }
        let candidates = positions.compactMap { position -> (Int, Format, Int)? in
            guard let (format, data) = encoded(blocks[position]) else { return nil }
            return (position, format, data.utf8.count)
        }
        guard !candidates.isEmpty, candidates.count <= 20,
              candidates.reduce(0, { $0 + $1.2 }) <= maximumEncodedImages else { return [] }
        let record = Record(source: source, offset: offset, byteCount: bytes.count, digest: SHA256.hash(data: bytes))
        return candidates.map { Self(record: record, position: $0.0, format: $0.1) }
    }

    private static func encoded(_ block: ChatObject) -> (Format, Substring)? {
        guard let type = block["type"] as? String, type == "input_image" || type == "image",
              let value = (block["image_url"] ?? block["url"]) as? String,
              let format = Format.allCases.first(where: { value.hasPrefix($0.prefix) }) else { return nil }
        let data = value.dropFirst(format.prefix.count)
        guard !data.isEmpty, data.utf8.count <= maximumEncodedImage else { return nil }
        return (format, data)
    }

    private func validatedBytes(in content: [ChatObject]) throws -> Data {
        guard content.indices.contains(position),
              let (declared, payload) = Self.encoded(content[position]), declared == format,
              let bytes = Data(base64Encoded: String(payload)),
              let decoded = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetStatus(decoded) == .statusComplete,
              CGImageSourceGetType(decoded) as String? == format.contentType.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0, width <= 8_192,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0, height <= 8_192,
              width * height <= 40_000_000 else { throw Self.unavailable }
        return bytes
    }

    static func materialize(_ images: [Self], store: ChatAttachmentStore = ChatAttachmentStore()) async throws -> [ChatAttachment] {
        guard let first = images.first else { return [] }
        guard images.count <= 20, Set(images.map(\.position)).count == images.count,
              images.allSatisfy({ $0.record == first.record }) else { throw unavailable }

        let task = Task.detached(priority: .utility) {
            let content = try first.record.readContent()
            var attachments: [ChatAttachment] = []
            do {
                for (index, image) in images.enumerated() {
                    try Task.checkCancellation()
                    let bytes = try image.validatedBytes(in: content)
                    let name = "Historical image \(index + 1).\(image.format.rawValue)"
                    attachments.append(try store.importAttachment(.recordedImage(bytes, name: name)))
                }
                try Task.checkCancellation()
                return attachments
            } catch {
                attachments.forEach(store.discard)
                throw error
            }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
