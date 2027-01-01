import Foundation
import HostBridge
import SwiftUI
import Testing
@testable import Multplx

private actor SentFilePeer: NativeHostTransport {
    private var snapshot: NativeHostSnapshot
    private(set) var reads = 0
    private var pause = false
    private let started = AsyncStream.makeStream(of: Void.self)
    private let release = AsyncStream.makeStream(of: Void.self)

    init(_ agent: NativeAgent) { snapshot = ChatFixture.projection([agent]) }

    func pauseNextRead() { pause = true }
    func waitUntilReading() async { for await _ in started.stream { break } }
    func resume() { release.continuation.finish() }
    func replace(_ agent: NativeAgent) {
        snapshot = ChatFixture.projection([agent], cursor: snapshot.cursor + 1)
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let wire = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        if wire["op"] as? String == "hello" || wire["op"] as? String == "snapshot" {
            return try await ChatPeer(snapshot).exchange(request, id: id, observe: observe)
        }
        try #require(wire["op"] as? String == "read_sent_attachment")
        try #require(wire["message_id"] as? String == "original")
        let file = try #require(wire["attachment_id"] as? String)
        #expect(wire["path"] == nil && wire["name"] == nil)
        reads += 1
        if pause {
            started.continuation.yield()
            for await _ in release.stream { break }
        }
        return try JSONSerialization.data(withJSONObject: [
            "v": 1, "id": id, "type": "sent_attachment", "attachment_id": file,
            "message_id": "original", "mime": "text/plain",
            "data": Data("[link](file:///untrusted)".utf8).base64EncodedString()
        ])
    }
}

@MainActor @Suite(.serialized)
struct SentAttachmentTests {
    private let file = "att_" + String(repeating: "a", count: 32)

    private func sender() -> NativeAgent {
        var main = ChatFixture.agent(state: "idle", turn: nil)
        main.questionAccountMatches = true
        main.sentFilePreviews = ["original"]
        main.messages = [NativeMessage(id: "original", role: "user", text: "Read", status: "completed",
                                       attachments: [file])]
        return main
    }

    @Test func retainedHistoryOnlyOffersTheHostSelectedRowEvenWithoutTheSeparator() throws {
        var main = sender()
        main.historyTruncated = true
        main.messages.insert(.init(id: "previous", role: "user", text: "Read", status: "completed",
                                   attachments: [file]), at: 0)
        let live = try JSONDecoder().decode(NativeAgent.self, from: JSONEncoder().encode(main))
        let rows = ChatTranscript.rows(for: live)
        #expect(rows.map(\.id) == ["previous", "original"])
        #expect(rows.first?.sentFileTarget == nil)
        #expect(rows.last?.sentFileTarget == live.target)
        main.prepareForOfflineCache()
        #expect(main.sentFilePreviews == nil)
        #expect(ChatTranscript.rows(for: main).allSatisfy { $0.sentFileTarget == nil })
    }

    @Test func explicitClickRoutesTheCurrentSentRowOnlyAndLeavesTextInert() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let main = sender()
        let peer = SentFilePeer(main)
        let host = NativeHostStore(home: root.appending(path: "workspace"), transport: peer)
        let store = PortfolioStore(host: host)
        await host.refresh()
        let message = try #require(ChatTranscript.rows(for: main).first)
        let target = try #require(message.sentFileTarget)
        let previews = FilePreviewNavigation()
        let view = HostedView(AttachmentRow(attachments: message.attachments, sentRow: (target, message.id))
            .environment(previews).environment(host).environment(\.accessibilityEnabled, true), width: 350, height: 60)
        defer { view.close() }
        #expect(await peer.reads == 0)
        try await view.pressWidget("Preview File")
        let request = try #require(previews.current?.request)
        #expect(request.displayName == "File" && request.path == nil && request.baseDirectory == nil)
        guard case .text(let source) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Expected a literal text preview")
            return
        }
        #expect(source == "[link](file:///untrusted)")
        #expect(await peer.reads == 1)
        #expect(HostOperation("read_sent_attachment", ordinary: 15).readOnly)
        var changed = main
        changed.questionAccountMatches = false
        await peer.replace(changed)
        await host.refresh()
        guard case .failure = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Another account inherited the preview")
            return
        }
        #expect(await peer.reads == 1)
    }

    @Test func openPreviewSurvivesTurnSettlementOnlyWhileTheFileIsStillAuthorized() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let main = sender()
        var busy = ChatFixture.agent()
        busy.questionAccountMatches = true
        busy.sentFilePreviews = main.sentFilePreviews
        busy.messages = main.messages
        let peer = SentFilePeer(busy)
        let host = NativeHostStore(home: root.appending(path: "workspace"), transport: peer)
        await host.refresh()
        let item = try #require(SentAttachment(target: busy.target, messageID: "original", file: ChatAttachment(reference: file)))
        try #require(host.canRead(item))
        await peer.pauseNextRead()
        let loading = Task { await host.preview(item) }
        await peer.waitUntilReading()
        await peer.replace(main)
        await host.refresh()
        await peer.resume()
        #expect(host.canRead(item))
        guard case .text = await loading.value else {
            Issue.record("A settled turn closed a still-authorized sent file")
            return
        }
        var changed = main
        changed.sentFilePreviews = []
        await peer.replace(changed)
        await host.refresh()
        #expect(!host.canRead(item))
        #expect(await peer.reads == 1)
    }

    @Test func staleReplyCannotFollowAnotherSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let main = sender()
        let peer = SentFilePeer(main)
        let host = NativeHostStore(home: root.appending(path: "workspace"), transport: peer)
        await host.refresh()
        let item = try #require(SentAttachment(target: main.target, messageID: "original",
                                                file: ChatAttachment(reference: file)))
        try #require(host.canRead(item))
        await peer.pauseNextRead()
        let task = Task { await host.preview(item) }
        await peer.waitUntilReading()
        await peer.replace(ChatFixture.agent(revision: 3))
        await host.refresh()
        await peer.resume()
        guard case .failure = await task.value else {
            Issue.record("A preview escaped its original assignment")
            return
        }
        #expect(!host.canRead(item))
    }

    @Test func decoderRejectsUnrelatedIDsUnsafeTextInvalidImagesAndOversizedReplies() throws {
        let main = sender()
        let item = try #require(SentAttachment(target: main.target, messageID: "original",
                                               file: ChatAttachment(reference: file)))
        func render(_ bytes: Data, mime: String, id: String = "original") -> FilePreviewResult {
            SentAttachmentReply(messageID: id, attachmentID: file, mime: mime, data: bytes).render(for: item)
        }
        let raster = try ChatImageFixture.raster()
        guard case .image = render(raster, mime: "image/png") else {
            Issue.record("Expected raster preview")
            return
        }
        for result in [render(Data([0]), mime: "text/plain"),
                       render(Data("x".utf8), mime: "image/png"),
                       render(Data(repeating: 65, count: 512 * 1024 + 1), mime: "text/plain"),
                       render(raster, mime: "image/png", id: "other"),
                       render(Data(), mime: "application/octet-stream")] {
            if case .failure = result { continue }
            Issue.record("Unexpected preview")
        }
        for ref in ["/private/name", "skill_other", "opaque", "att_" + String(repeating: "/", count: 32)] {
            #expect(SentAttachment(target: main.target, messageID: "original", file: .init(reference: ref)) == nil)
        }
        for status in ["queued", "uncertain", "starting", "held", "sent"] {
            var other = main
            other.messages = [.init(id: "unsettled", role: "user", text: "Read", status: status, attachments: [file])]
            #expect(ChatTranscript.rows(for: other).first?.sentFileTarget == nil)
        }
    }
}
