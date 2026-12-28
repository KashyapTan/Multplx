import CryptoKit
import Foundation
import HostBridge
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Multplx

enum ChatImageFixture {
    static let id = "img_" + String(repeating: "a", count: 32)

    static func image(_ data: Data, mime: String = "image/png", saved: Bool = false) -> ChatImage {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return ChatImage(id: id, mime: mime, size: UInt64(data.count), sha256: digest, saved: saved)
    }

    static func raster(_ type: UTType = .png, width: Int = 48, height: Int = 24, noise: Bool = false) throws -> Data {
        // Two solid pixels, red and green, encoded as lossless WebP.
        if type == .webP {
            return try #require(Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAQAAAA+w//Mf8x8VMqL/AQA="))
        }
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        if noise {
            let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
            var seed: UInt32 = 0
            for i in 0..<(context.bytesPerRow * height) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                bytes[i] = UInt8(seed >> 24)
            }
        }
        let pixels = try #require(context.makeImage())
        let output = NSMutableData()
        let frames = type == .gif ? 2 : 1
        let writer = try #require(CGImageDestinationCreateWithData(output, type.identifier as CFString, frames, nil))
        let options = type == .jpeg ? [kCGImagePropertyOrientation: 6] as CFDictionary : nil
        for _ in 0..<frames { CGImageDestinationAddImage(writer, pixels, options) }
        try #require(CGImageDestinationFinalize(writer))
        return output as Data
    }

    static func agent(_ image: ChatImage, name: String = "main", turn: String? = "turn") -> NativeAgent {
        var agent = ChatFixture.agent(name, turn: turn)
        var message = NativeMessage(id: "exec:answer", role: "assistant", text: "", status: "completed")
        message.images = [image]
        agent.messages = [message]
        return agent
    }
}

actor ChatImagePeer: NativeHostTransport {
    struct Request: Decodable {
        let op: String
        let target: NativeTarget?
        let image_id: String?
        let offset: UInt64?
    }

    private struct Response: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var image_id: String?
        var offset, size: UInt64?
        var sha256, data: String?
        var cursor: UInt64?
        var status, message: String?
    }

    private var snapshot: NativeHostSnapshot
    private let bytes: Data
    private let fault: Fault?
    private(set) var reads: [UInt64] = []
    private(set) var writes = 0
    private(set) var projections = 0
    private let started = AsyncStream.makeStream(of: Void.self)
    private let resume = AsyncStream.makeStream(of: Void.self)
    private var paused = false
    private var notify: (@Sendable (NativeHostChange) -> Void)?
    private var overtake = false

    func settleDuringNextProjection(advance: Bool) {
        overtake = true
        if advance { snapshot = ChatFixture.projection(snapshot.agents, cursor: snapshot.cursor + 1) }
    }

    func pause() { paused = true }
    func waitUntilReading() async { for await _ in started.stream { return } }
    func release() {
        paused = false
        resume.continuation.finish()
        notify?(.changed(owner: snapshot.ownerID, cursor: snapshot.cursor))
        notify = nil
    }

    enum Fault: CaseIterable { case id, offset, size, digest, bytes, empty, invalidBase64, unconfirmed }

    init(_ agent: NativeAgent, _ bytes: Data, fault: Fault? = nil) {
        snapshot = ChatFixture.projection(agent.target.taskID == "main" ? [agent] : [ChatFixture.agent(), agent])
        self.bytes = bytes
        self.fault = fault
    }

    func publish(_ agent: NativeAgent) {
        snapshot = ChatFixture.projection([agent], cursor: snapshot.cursor + 1)
    }

    func exchange(_ data: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try JSONDecoder().decode(Request.self, from: data)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        if request.op == "hello" || request.op == "snapshot" {
            projections += 1
            var current = snapshot
            if paused, current.agents.count == 2 {
                current.agents[1].canHandoff = false
                notify = observe
            } else if overtake {
                overtake = false
                current.agents[1].canHandoff = false
                observe(.changed(owner: current.ownerID, cursor: current.cursor))
                try await Task.sleep(for: .milliseconds(10))
            }
            return try encoder.encode(Response(id: id, type: "snapshot", snapshot: current))
        }
        guard let agent = snapshot.agents.first(where: { $0.target == request.target }),
              request.image_id == ChatImageFixture.id
        else { throw NativeHostError.invalidFrame }
        if request.op == "save_chat_image", request.offset == nil {
            writes += 1
            if fault != .unconfirmed {
                // A saved file survives the original message leaving the page.
                var saved = agent
                saved.messages = []
                saved.savedImages = [ChatImageFixture.image(bytes, saved: true)]
                publish(saved)
            }
            return try encoder.encode(Response(id: id, type: "receipt", cursor: snapshot.cursor,
                                               status: "saved", message: "Saved"))
        }
        guard request.op == "read_chat_image", let offset = request.offset, offset < bytes.count else {
            throw NativeHostError.invalidFrame
        }
        reads.append(offset)
        if paused {
            started.continuation.yield(())
            for await _ in resume.stream { break }
        }
        let metadata = ChatImageFixture.image(bytes)
        var chunk = bytes.dropFirst(Int(offset)).prefix(384 * 1024)
        if fault == .bytes { chunk[chunk.startIndex] ^= 1 }
        var response = Response(id: id, type: "chat_image", image_id: metadata.id, offset: offset,
                                size: metadata.size, sha256: metadata.sha256, data: chunk.base64EncodedString())
        switch fault {
        case .id: response.image_id = "another"
        case .offset: response.offset = offset + 1
        case .size: response.size = UInt64.max
        case .digest: response.sha256 = String(repeating: "0", count: 64)
        case .empty: response.data = ""
        case .invalidBase64: response.data = "?"
        default: break
        }
        return try encoder.encode(response)
    }
}

@Suite @MainActor struct ChatImageTests {
    private var home: URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) }

    @Test func oldAndMalformedMediaDoNotPoisonHistory() async throws {
        let bytes = try ChatImageFixture.raster()
        let image = ChatImageFixture.image(bytes)
        let legacy = #"{"id":"r","role":"assistant","status":"completed","text":"A"}"#
        let decoder = JSONDecoder()
        #expect(try decoder.decode(NativeMessage.self, from: Data(legacy.utf8)).images.isEmpty)
        var record = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(image)) as? [String: Any])
        record["data"] = bytes.base64EncodedString()
        var oversized = record
        oversized["size"] = 16 * 1024 * 1024 + 1
        var message = try #require(JSONSerialization.jsonObject(with: Data(legacy.utf8)) as? [String: Any])
        message["images"] = [["id": "missing fields"], oversized, record, record]
        let valid = try decoder.decode(NativeMessage.self, from: JSONSerialization.data(withJSONObject: message))
        #expect(valid.text == "A" && valid.images == [image])
        var agent = ChatImageFixture.agent(image)
        agent.messages = [valid]
        agent.savedImages = [ChatImageFixture.image(bytes, saved: true)]
        let root = home
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appending(path: "Workspace")
        await NativeHostCache(home: workspace).save(ChatFixture.projection([agent]))
        let offline = try #require(await NativeHostCache(home: workspace).load())
        #expect(offline.readOnly && offline.main?.messages == [valid] && offline.main?.savedImages == agent.savedImages)
        let archive = try String(contentsOf: root.appending(path: "History/last-workspace.json"), encoding: .utf8)
        #expect(!archive.contains(bytes.base64EncodedString()) && !archive.contains("\"data\""))
    }

    @Test func nativeReadersPreserveFormatOrientationAndOriginalBytes() async throws {
        for (type, mime, width, height) in [(UTType.png, "image/png", 48, 24), (.jpeg, "image/jpeg", 24, 48),
                                            (.gif, "image/gif", 48, 24), (.webP, "image/webp", 2, 1)] {
            let bytes = try ChatImageFixture.raster(type)
            let image = ChatImageFixture.image(bytes, mime: mime)
            let item = ChatImageItem(target: ChatFixture.agent().target, image: image)
            let loader = ChatImageLoader()
            let read: ChatImageLoader.Read = { offset in
                ChatImageChunk(imageID: item.id, offset: offset, size: image.size, sha256: image.sha256, data: bytes)
            }
            let small = try await loader.thumbnail(item, read: read)
            let full = try await loader.original(item, read: read)
            #expect(small.width == width && small.height == height)
            #expect(full.pixels.width == width && full.pixels.height == height)
            #expect(full.data == bytes)
        }
    }

    @Test func sizeAndContentChecksPrecedeRendering() async throws {
        #expect(ChatImageLoader.dimensionsFit(width: 10_000, height: 4_000))
        #expect(!ChatImageLoader.dimensionsFit(width: 10_000, height: 4_001))
        #expect(!ChatImageLoader.dimensionsFit(width: Int.max, height: 1))
        #expect(!ChatImageLoader.dimensionsFit(width: 1, height: 16_385))
        #expect(!ChatImageLoader.dimensionsFit(width: 0, height: 0))
        for bytes in [try ChatImageFixture.raster(.jpeg), try ChatImageFixture.raster(width: 16_385, height: 1),
                      Data("Not a picture".utf8)] {
            let image = ChatImageFixture.image(bytes)
            let item = ChatImageItem(target: ChatFixture.agent().target, image: image)
            await #expect(throws: NativeHostError.self) {
                try await ChatImageLoader().original(item) { offset in
                    ChatImageChunk(imageID: item.id, offset: offset, size: image.size, sha256: image.sha256, data: bytes)
                }
            }
        }
    }

    @Test func boundedReadsCachePreviewsAndOpenSavedFilesAfterRelaunch() async throws {
        #expect(HostOperation("read_chat_image", ordinary: 15).readOnly)
        #expect(!HostOperation("save_chat_image", ordinary: 15).readOnly)
        let bytes = try ChatImageFixture.raster(width: 960, height: 480, noise: true)
        try #require(bytes.count > NativeFrame.byteLimit)
        let image = ChatImageFixture.image(bytes)
        let agent = ChatImageFixture.agent(image)
        let item = ChatImageItem(target: agent.target, image: image)
        let peer = ChatImagePeer(agent, bytes)
        let location = home
        let host = NativeHostStore(home: location, transport: peer)
        await host.refresh()
        #expect(agent.hasFinalReply("exec:answer", in: ChatTranscript.rows(for: agent)))
        let offsets = stride(from: 0, to: bytes.count, by: 384 * 1024).map(UInt64.init)
        async let first = host.chatImageThumbnail(item)
        async let second = host.chatImageThumbnail(item)
        let previews = try await (first, second)
        #expect(previews.0.width == 768 && previews.0.height == 384)
        #expect(previews.0 === previews.1)
        #expect(await peer.reads == offsets)
        let original = try await host.chatImageOriginal(item)
        #expect(original.pixels.width == 960 && original.pixels.height == 480 && original.data == bytes)
        #expect(await peer.reads == offsets + offsets)
        #expect(host.canSaveChatImage(item))
        try await host.saveChatImage(item)
        #expect(!host.canSaveChatImage(item))
        try await host.saveChatImage(item)
        #expect(await peer.writes == 1)
        #expect(host.currentChatImage(item)?.image.saved == true)
        #expect(host.snapshot?.main?.messages.isEmpty == true)

        let relaunched = NativeHostStore(home: location, transport: peer)
        let portfolio = PortfolioStore(host: relaunched)
        await relaunched.refresh()
        let file = try #require(portfolio.snapshot?.artifacts.first)
        #expect(portfolio.snapshot?.artifacts.count == 1)
        #expect(file.chatImage?.id == image.id && file.chatImage?.image.saved == true)
        #expect(file.evidenceID == nil && file.copyPath == nil)
        #expect(file.matches("image") && file.fileExtension == "png")
        if case .image(let pixels) = try await portfolio.artifactPreview(file) {
            #expect(pixels.width == 960)
        } else { Issue.record("Saved image opened as text") }
        #expect(await peer.reads == offsets + offsets + offsets)
    }

    @Test(arguments: [false, true])
    func handoffRefreshesAfterAnOverlappingImageTransfer(cancel: Bool) async throws {
        let bytes = try ChatImageFixture.raster(width: 960, height: 480, noise: true)
        try #require(bytes.count > NativeFrame.byteLimit)
        let image = ChatImageFixture.image(bytes)
        var agent = ChatImageFixture.agent(image, name: "worker", turn: nil)
        agent.canHandoff = true
        let item = ChatImageItem(target: agent.target, image: image)
        let peer = ChatImagePeer(agent, bytes)
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let before = try #require(host.snapshot)
        try #require(before.agents.last?.canHandoff == true)

        await peer.pause()
        let transfer = Task { try await host.chatImageThumbnail(item) }
        await peer.waitUntilReading()
        if cancel {
            transfer.cancel()
            await #expect(throws: CancellationError.self) { try await transfer.value }
        }
        // The app waiter can be gone while the host still has the reader.
        await host.refresh()
        #expect(host.snapshot?.agents.last?.canHandoff == false)
        await peer.release()
        if cancel {
            #expect(await peer.reads == [0])
        } else {
            let preview = try await transfer.value
            #expect(try await host.chatImageThumbnail(item) === preview)
            #expect(await peer.reads == stride(from: 0, to: bytes.count, by: 384 * 1024).map(UInt64.init))
        }
        try await waitForSettings { host.snapshot?.agents.last?.canHandoff == true }
        #expect(host.snapshot == before)
        // Observe several catch-up intervals. The restored snapshot is stable.
        try await Task.sleep(for: .milliseconds(160))
        #expect(await peer.projections == 3)
        #expect(await peer.writes == 0)
    }

    @Test(arguments: [false, true])
    func readerSettlementCanOvertakeHelloOrANewerSnapshot(opening: Bool) async throws {
        let bytes = try ChatImageFixture.raster()
        var worker = ChatImageFixture.agent(ChatImageFixture.image(bytes), name: "worker", turn: nil)
        worker.canHandoff = true
        let peer = ChatImagePeer(worker, bytes)
        let host = NativeHostStore(home: home, transport: peer)
        if !opening { await host.refresh() }
        await peer.settleDuringNextProjection(advance: !opening)
        await host.refresh()
        try await waitForSettings { host.snapshot?.agents.last?.canHandoff == true }
        #expect(host.snapshot?.cursor == (opening ? 2 : 3))
        #expect(await peer.projections == (opening ? 2 : 3))
        #expect(await peer.writes == 0)
    }

    @Test func corruptOrUnconfirmedRepliesStayLocalToTheOperation() async throws {
        let bytes = try ChatImageFixture.raster()
        let image = ChatImageFixture.image(bytes)
        let agent = ChatImageFixture.agent(image)
        let item = ChatImageItem(target: agent.target, image: image)
        for fault in ChatImagePeer.Fault.allCases {
            let peer = ChatImagePeer(agent, bytes, fault: fault)
            let host = NativeHostStore(home: home, transport: peer)
            await host.refresh()
            if fault == .unconfirmed {
                await #expect(throws: NativeHostError.self) { try await host.saveChatImage(item) }
                #expect(await peer.writes == 1)
                #expect(host.currentChatImage(item)?.image.saved == false)
            } else {
                await #expect(throws: NativeHostError.self) { try await host.chatImageThumbnail(item) }
                #expect(await peer.reads == [0])
                #expect(await peer.writes == 0)
            }
            #expect(host.isReady && host.problem == nil && host.snapshot?.main == agent)
        }
    }

    @Test func currentProjectionFencesOldTargetsEvenWithCachedPixels() async throws {
        let bytes = try ChatImageFixture.raster()
        let image = ChatImageFixture.image(bytes)
        let agent = ChatImageFixture.agent(image)
        let item = ChatImageItem(target: agent.target, image: image)
        let peer = ChatImagePeer(agent, bytes)
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        _ = try await host.chatImageThumbnail(item)
        let next = ChatImageFixture.agent(image, turn: nil)
        await peer.publish(next)
        await host.refresh()
        #expect(host.currentChatImage(item)?.target == next.target)
        #expect(!host.canSaveChatImage(item))
        #expect(host.canSaveChatImage(ChatImageItem(target: next.target, image: image)))
        await #expect(throws: NativeHostError.self) { try await host.saveChatImage(item) }
        for target in [ChatFixture.agent("another").target, ChatFixture.agent(revision: 3).target] {
            let other = ChatImageItem(target: target, image: image)
            #expect(host.currentChatImage(other) == nil)
            await #expect(throws: NativeHostError.self) { try await host.chatImageThumbnail(other) }
        }
        await peer.publish(ChatFixture.agent(turn: nil))
        await host.refresh()
        await #expect(throws: NativeHostError.self) { try await host.chatImageThumbnail(item) }
        #expect(await peer.reads == [0])
        #expect(await peer.writes == 0)
    }

    @Test func archivedAndRetiredImagesStillReadWithoutOfferingArtifactWrites() async throws {
        let bytes = try ChatImageFixture.raster()
        let image = ChatImageFixture.image(bytes)
        for state in ["completed", "retired"] {
            var agent = ChatFixture.agent(state: state, turn: nil)
            agent.archived = state == "completed"
            agent.messages = ChatImageFixture.agent(image).messages
            let item = ChatImageItem(target: agent.target, image: image)
            let peer = ChatImagePeer(agent, bytes)
            let host = NativeHostStore(home: home, transport: peer)
            await host.refresh()
            #expect(host.currentChatImage(item) == item)
            #expect(!host.canSaveChatImage(item))
            let original = try await host.chatImageOriginal(item)
            #expect(original.data == bytes)
            await #expect(throws: NativeHostError.self) { try await host.saveChatImage(item) }
            #expect(await peer.writes == 0)
            #expect(host.isReady)
        }
    }

    @Test func cancelledPreviewDoesNotBlockOrPopulateTheCache() async throws {
        let data = try ChatImageFixture.raster()
        let image = ChatImageFixture.image(data)
        let item = ChatImageItem(target: ChatFixture.agent().target, image: image)
        let loader = ChatImageLoader()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await loader.thumbnail(item) { offset in
                signal.finish()
                for await _ in held {}
                return ChatImageChunk(imageID: item.id, offset: offset, size: image.size, sha256: image.sha256, data: data)
            }
        }
        for await _ in started {}
        let queued = Task { try await loader.original(item) { _ in throw NativeHostError.stale } }
        await Task.yield()
        queued.cancel()
        task.cancel()
        release.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
        await #expect(throws: CancellationError.self) { try await queued.value }
        await #expect(throws: NativeHostError.self) {
            try await loader.thumbnail(item) { _ in throw NativeHostError.stale }
        }
    }

    @Test func onlySavedFilesAppearInWorkerHistoryAndReportsRemainSeparate() throws {
        let bytes = try ChatImageFixture.raster()
        let saved = ChatImageFixture.image(bytes, saved: true)
        var worker = ChatImageFixture.agent(saved, name: "worker")
        worker.savedImages = [saved, saved, ChatImageFixture.image(bytes)]
        var projection = ChatFixture.projection([ChatFixture.agent(), worker])
        projection.evidence = [NativeEvidence(id: saved.id, summary: "Report", path: nil, verified: true, target: worker.target)]
        let snapshot = try PortfolioSnapshot(native: projection, home: home)
        #expect(Set(snapshot.artifacts.map(\.id)).count == 2)
        #expect(snapshot.tasks.first?.artifacts == snapshot.artifacts)
        #expect(snapshot.artifacts.compactMap(\.chatImage).map(\.image) == [saved])
        #expect(ArtifactsWidgetRow.rows(snapshot).map(\.report.title) == ["Report"])
        #expect(ArtifactsWidgetRow.images(snapshot).compactMap(\.chatImage).map(\.image) == [saved])
    }
}
