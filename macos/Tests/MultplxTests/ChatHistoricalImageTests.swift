import Foundation
import Testing
@testable import Multplx

private let recordedPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMBAAZId1sAAAAASUVORK5CYII="

private func historicalImageRecord(id: String, text: String? = nil, images: [String], event: Bool = false) throws -> Data {
    var blocks: [ChatObject] = text.map { [["type": event ? "text" : "input_text", "text": $0]] } ?? []
    blocks += images.map { [event ? "url" : "image_url": $0, "type": event ? "image" : "input_image"] }
    let record: ChatObject = event
        ? ["type": "event_msg", "payload": ["type": "item_completed", "item": ["type": "UserMessage", "id": id, "content": blocks]]]
        : ["type": "response_item", "payload": ["type": "message", "role": "user", "id": id, "content": blocks]]
    return try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) + Data([10])
}

private func verifiedImageRollout(_ body: Data) throws -> (root: URL, providerHome: URL, url: URL, thread: String, store: ChatAttachmentStore) {
    let root = FileManager.default.temporaryDirectory.appending(path: "mx-image-history-\(UUID())", directoryHint: .isDirectory)
    let providerHome = root.appending(path: "codex", directoryHint: .isDirectory)
    let sessions = providerHome.appending(path: "sessions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let url = sessions.appending(path: "rollout.jsonl")
    let thread = UUID().uuidString
    let header = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(thread)\"}}\n"
    try (Data(header.utf8) + body).write(to: url)
    return (root, providerHome, url, thread, ChatAttachmentStore(directory: root.appending(path: "attachments")))
}

@Test func historicalImagesFromAPartialRecordKeepTheExactCaptionAndBytes() async throws {
    let padding = "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"output\":\""
        + String(repeating: "x", count: 262_027) + "\"}}\n\n"
    let original = try historicalImageRecord(id: "human-image", text: "Keep [Image] in the original caption",
                                             images: ["data:image/png;base64," + recordedPNG])
    let fixture = try verifiedImageRollout(Data(padding.utf8) + Data(original.prefix(original.count / 2)))
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let observer = try ChatRolloutObserver(url: fixture.url, threadID: fixture.thread)
    defer { observer.close() }
    #expect(try await observer.readLatest().messages.isEmpty)

    let append = try FileHandle(forWritingTo: fixture.url)
    defer { try? append.close() }
    try append.seekToEnd()
    try append.write(contentsOf: original.dropFirst(original.count / 2))
    try append.write(contentsOf: historicalImageRecord(id: "image-only", images: ["data:image/png;base64," + recordedPNG]))
    let rows = try await observer.readLatest().messages
    #expect(rows.map(\.text) == ["Keep [Image] in the original caption", ""])
    #expect(rows.map { $0.historicalImages.count } == [1, 1])
    #expect(rows.allSatisfy { !$0.hasUnrestorableInput })
    #expect(!FileManager.default.fileExists(atPath: fixture.store.directory.path))

    let attachments = try await ChatHistoricalImage.materialize(rows[0].historicalImages, store: fixture.store)
    let image = try #require(attachments.first)
    #expect(image.isImage)
    #expect(try Data(contentsOf: image.url) == Data(base64Encoded: recordedPNG))
}

@Test func historicalImageMaterializationRejectsChangedAndInvalidInputsWithoutLeavingCopies() async throws {
    let first = try historicalImageRecord(id: "first", images: ["data:image/png;base64," + recordedPNG])
    let invalid = try historicalImageRecord(id: "second", images: [
        "data:image/png;base64," + recordedPNG, "data:image/png;base64,bm90LWFuLWltYWdl",
    ])
    let reference = try historicalImageRecord(id: "third", images: ["https://invalid.example/image.png"])
    let fixture = try verifiedImageRollout(first + invalid + reference)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let reader = try ChatRolloutObserver(url: fixture.url, threadID: fixture.thread)
    defer { reader.close() }
    let snapshot = try await reader.readLatest()
    #expect(snapshot.messages.last?.hasUnrestorableInput == true)
    #expect(snapshot.messages.last?.historicalImages.isEmpty == true)
    await #expect(throws: ChatFailure.self) {
        _ = try await ChatHistoricalImage.materialize(snapshot.messages[1].historicalImages, store: fixture.store)
    }
    #expect((try? FileManager.default.contentsOfDirectory(atPath: fixture.store.directory.path))?.isEmpty != false)

    let current = try Data(contentsOf: fixture.url)
    try current.write(to: fixture.url, options: .atomic)
    await #expect(throws: ChatFailure.self) {
        _ = try await ChatHistoricalImage.materialize(snapshot.messages[0].historicalImages, store: fixture.store)
    }
    #expect((try? FileManager.default.contentsOfDirectory(atPath: fixture.store.directory.path))?.isEmpty != false)
}

@Test func rpcHistoryJoinsAnInlineImageOnlyToTheMatchingItemAndCaption() throws {
    let record = try historicalImageRecord(id: "user-item", text: "Recorded caption",
                                           images: ["data:image/png;base64," + recordedPNG], event: true)
    let fixture = try verifiedImageRollout(record)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let metadata = ChatRolloutObserver.historyMetadata(in: fixture.url, codexHome: fixture.providerHome,
                                                       threadID: fixture.thread, ids: ["user-item"])
    let matching = ChatMessage(id: "user-item", role: .user, text: "Recorded caption\n[Image]", hasUnrestorableInput: true)
    let differentCaption = ChatMessage(id: "user-item", role: .user, text: "Different caption\n[Image]", hasUnrestorableInput: true)
    let other = ChatMessage(id: "other-item", role: .user, text: matching.text, hasUnrestorableInput: true)
    let rows = ChatTranscript.enriched([matching, differentCaption, other], with: metadata)
    #expect(rows.map { $0.historicalImages.count } == [1, 0, 0])
    #expect(rows[0].text == "Recorded caption")
    #expect(rows[1] == differentCaption)
    #expect(rows[2] == other)
}

@Test func codexImageWrappersAndPreparationErrorsDoNotBecomeReplayText() async throws {
    let open = #"<image name=[Image #1] path="/private/fixture image.png">"#
    let closed = "</image>"
    let caption = "Keep the words [Image] and <image> in this caption"
    func line(id: String, media: ChatObject, kind: String) throws -> Data {
        let content: [ChatObject] = [
            ["type": "input_text", "text": open],
            media,
            ["type": "input_text", "text": closed],
            ["type": "input_text", "text": caption],
        ]
        let payload: ChatObject = ["type": "message", "role": "user", "id": id, "content": content,
                                   "internal_chat_message_metadata_passthrough": ["content_item_kinds": ["user.text", kind, "user.text", "user.text"]]]
        return try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": payload]) + Data([10])
    }
    let available = try line(id: "actual-image", media: ["type": "input_image", "image_url": "data:image/png;base64," + recordedPNG],
                             kind: "user.image")
    let broken = try line(id: "missing-image", media: ["type": "input_text", "text": "Provider image error detail"],
                          kind: "images.preparation_error")
    let authored = try historicalImageRecord(id: "authored-markup", text: open + "\nLiteral wording\n" + closed, images: [])
    let fixture = try verifiedImageRollout(available + broken + authored)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let observer = try ChatRolloutObserver(url: fixture.url, threadID: fixture.thread)
    defer { observer.close() }
    let rows = try await observer.readLatest().messages
    #expect(rows[0].text == caption)
    #expect(rows[0].historicalImages.count == 1)
    #expect(rows[1].text == caption + "\n[Image unavailable]")
    #expect(rows[1].hasUnrestorableInput)
    #expect(rows[2].text == open + "\nLiteral wording\n" + closed)
}
