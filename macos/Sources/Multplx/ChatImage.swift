import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// A reference to immutable bytes managed by the workspace host. There are
/// no paths or provider payloads in either the live or offline transcript.
struct ChatImage: Codable, Hashable, Identifiable, Sendable {
    let id, mime: String
    let size: UInt64
    let sha256: String
    let saved: Bool

    struct Record: Decodable {
        let image: ChatImage?
        init(from decoder: Decoder) { image = try? ChatImage(from: decoder) }
    }

    var type: UTType? {
        switch mime {
        case "image/png": .png
        case "image/jpeg": .jpeg
        case "image/gif": .gif
        case "image/webp": .webP
        default: nil
        }
    }

    var isValid: Bool {
        func hex(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (97...102).contains(byte) }
        return size > 0 && size <= 16 * 1024 * 1024 && type != nil &&
            id.utf8.count == 36 && id.hasPrefix("img_") && id.utf8.suffix(32).allSatisfy(hex) &&
            sha256.utf8.count == 64 && sha256.utf8.allSatisfy(hex)
    }

    func matches(_ other: Self) -> Bool {
        id == other.id && mime == other.mime && size == other.size && sha256 == other.sha256
    }
}

struct ChatImageItem: Hashable, Identifiable, Sendable {
    let target: NativeTarget
    let image: ChatImage
    var id: String { image.id }

    // A new turn within the same conversation can keep the same result
    // visible. This comparison never authorizes a mutation.
    func belongs(to current: NativeTarget) -> Bool {
        current.ownerID == target.ownerID && current.epoch == target.epoch &&
            current.sessionID == target.sessionID && current.belongsToAssignment(target)
    }
}

struct ChatImageOriginal: Sendable {
    let pixels: CGImage
    let data: Data
}

struct ChatImageChunk: Decodable, Sendable {
    let imageID: String
    let offset, size: UInt64
    let sha256: String
    let data: Data

    enum CodingKeys: String, CodingKey {
        case imageID = "image_id", offset, size, sha256, data
    }
}

private struct ChatImageRequest: Encodable, Sendable {
    let target: NativeTarget
    let imageID: String
    var offset: UInt64?
}

extension NativeHostStore {
    /// Recheck the host's current visibility even when returning a cached
    /// thumbnail. Saved originals can outlive the bounded transcript.
    func currentChatImage(_ item: ChatImageItem) -> ChatImageItem? {
        guard hasLiveSnapshot, let snapshot, snapshot.ownerID == item.target.ownerID, item.image.isValid,
              let agent = snapshot.chatAgents.first(where: { item.belongs(to: $0.target) }) else { return nil }
        if let saved = agent.savedImages.first(where: { $0.saved && item.image.matches($0) }) {
            return ChatImageItem(target: agent.target, image: saved)
        }
        for message in agent.messages where message.role == "assistant" || message.role == "system" {
            if let image = message.images.first(where: item.image.matches) {
                return ChatImageItem(target: agent.target, image: image)
            }
        }
        return nil
    }

    private func readChatImage(_ item: ChatImageItem, offset: UInt64,
                               loader: ChatImageLoader, transfer: UUID) async throws -> ChatImageChunk {
        guard loader === chatImages, let current = currentChatImage(item) else { throw NativeHostError.stale }
        if offset == 0 { beginImageRead(transfer) }
        let payload = ChatImageRequest(target: current.target, imageID: current.id, offset: offset)
        return try await request("read_chat_image", payload, decodeInBackground: true)
    }

    func chatImageThumbnail(_ item: ChatImageItem) async throws -> CGImage {
        let loader = chatImages
        let transfer = UUID()
        defer { finishImageRead(transfer) }
        guard let current = currentChatImage(item) else { throw NativeHostError.stale }
        let pixels = try await loader.thumbnail(current) { offset in
            try await self.readChatImage(current, offset: offset, loader: loader, transfer: transfer)
        }
        try Task.checkCancellation()
        guard loader === chatImages, currentChatImage(current) != nil else { throw NativeHostError.stale }
        return pixels
    }

    func chatImageOriginal(_ item: ChatImageItem) async throws -> ChatImageOriginal {
        let loader = chatImages
        let transfer = UUID()
        defer { finishImageRead(transfer) }
        guard let current = currentChatImage(item) else { throw NativeHostError.stale }
        let original = try await loader.original(current) { offset in
            try await self.readChatImage(current, offset: offset, loader: loader, transfer: transfer)
        }
        try Task.checkCancellation()
        guard loader === chatImages, currentChatImage(current) != nil else { throw NativeHostError.stale }
        return original
    }

    func saveChatImage(_ item: ChatImageItem) async throws {
        guard await readySnapshot(for: item.target) != nil,
              let current = currentChatImage(item), current.target == item.target else { throw NativeHostError.stale }
        if current.image.saved { return }
        guard canSaveChatImage(current) else { throw NativeHostError.stale }
        let payload = ChatImageRequest(target: item.target, imageID: item.id)
        let receipt: NativeReceipt = try await request("save_chat_image", payload)
        guard receipt.status == "saved", hasLiveSnapshot, let snapshot, snapshot.cursor >= receipt.cursor,
              snapshot.chatAgents.contains(where: { agent in
                  item.belongs(to: agent.target) && agent.savedImages.contains { $0.saved && item.image.matches($0) }
              }) else {
            throw NativeHostError(code: "unconfirmed",
                                  message: "Couldn’t confirm the save. Check Artifacts before trying again.")
        }
    }
}

extension NativeAgent {
    var savedImageArtifacts: [PortfolioArtifact] {
        var seen = Set<String>()
        return savedImages.reversed().compactMap { image in
            guard image.saved, image.isValid, seen.insert(image.id).inserted,
                  let suffix = image.type?.preferredFilenameExtension else { return nil }
            let title = "Image \(image.id.dropFirst(4).prefix(8)).\(suffix)"
            return PortfolioArtifact(title: title, kind: "Image", sourcePath: nil, route: nil, nativeTarget: target,
                                     chatImage: ChatImageItem(target: target, image: image))
        }
    }
}
