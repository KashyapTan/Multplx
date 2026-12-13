import Foundation
import Testing
@testable import Multplx

@Test @MainActor func replayUsesOriginalAttachmentsAndOnlyChangesEditedText() async throws {
    let attachment = ChatAttachment(id: UUID(), name: "Report.txt", url: URL(fileURLWithPath: "/tmp/Report.txt"),
                                    isImage: false, byteCount: 10)
    let original = ChatMessage(id: "original", role: .user, text: "Original\nrequest", attachments: [attachment])
    try await ChatReplay(original: original).deliver { text, attachments in
        #expect(text == original.text)
        #expect(attachments == [attachment])
    }
    let edit = ChatReplay(original: original, editedText: "  Revised\nrequest ")
    try await edit.deliver { text, attachments in
        #expect(text == "Revised\nrequest")
        #expect(attachments == [attachment])
    }
    #expect(try ChatReplay(original: original, editedText: "").validatedContent() == "")
    #expect(throws: ChatFailure.self) { try ChatReplay(original: original, editedText: original.text + " ").validatedContent() }
    #expect(throws: ChatFailure.self) { try ChatReplay(original: original, editedText: "  /review").validatedContent() }
    #expect(throws: ChatFailure.self) { try ChatReplay(original: original, editedText: "  !ls").validatedContent() }
    #expect(original.text == "Original\nrequest")
}

@Test(arguments: [
    " /model",
    "!ls",
    "\u{2063}MULTPLX_OP: v1 launch-brief: worker input",
    " \n[mx-from-parent]\u{2063}Private task input",
    "<environment_context>\nHidden environment",
    "# AGENTS.md instructions for a checkout",
    "My reply concerns Task example.\nVerify the open question and revision through Multplx."
])
func replayRejectsCommandsAndOperationalMessages(text: String) {
    let message = ChatMessage(id: "private", role: .user, text: text)
    #expect(ChatReplay.unavailableReason(for: message) != nil)
    #expect(throws: ChatFailure.self) { try ChatReplay(original: message, editedText: "Replacement").validatedContent() }
}

@Test func replayRequiresCompleteHistoricalInputs() throws {
    let nativeImage = [["type": "image", "url": "https://example.com/image.png"]]
    let items: [ChatObject] = [
        ["type": "text", "text": "External image"],
        ["type": "text", "text": "Open file", "text_elements": [["byteRange": ["start": 0, "end": 4]]]],
        ["type": "skill", "name": "survey", "path": "/path/survey"]
    ]
    let original = try #require(ChatTranscript.visibleItem(
        ["id": "historical", "type": "userMessage", "content": items + nativeImage]))
    #expect(original.hasUnrestorableInput)
    #expect(ChatReplay.unavailableReason(for: original) == "Some of this message’s input is no longer available.")
    #expect(ChatReplay.unavailableReason(for: ChatMessage(id: "agent", role: .assistant, text: "Answer")) != nil)
}

@Test @MainActor func replayStagesAnInlineImageOnlyWhenSendingAndKeepsItWhenDeliveryIsPossible() async throws {
    let fixture = try ChatProviderFixture()
    try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMBAAZId1sAAAAASUVORK5CYII="))
    let header: ChatObject = ["type": "session_meta", "payload": ["id": ChatProviderFixture.thread]]
    let image: ChatObject = ["type": "input_image", "image_url": "data:image/png;base64," + bytes.base64EncodedString()]
    let row: ChatObject = ["type": "response_item", "payload": [
        "id": "image-only", "type": "message", "role": "user",
        "content": [
            ["type": "input_text", "text": #"<image name=[Image #1] path="/fixture/original.png">"#],
            image,
            ["type": "input_text", "text": "</image>"]
        ],
        "internal_chat_message_metadata_passthrough": ["content_item_kinds": ["user.text", "user.image", "user.text"]]
    ]]
    let transcript = try [header, row].reduce(into: Data()) { data, line in
        try data.append(JSONSerialization.data(withJSONObject: line))
        data.append(0x0A)
    }
    try transcript.write(to: fixture.rollout)
    let observer = try ChatRolloutObserver(url: fixture.rollout, threadID: ChatProviderFixture.thread)
    defer { observer.close() }
    let snapshot = try await observer.readLatest()
    let original = try #require(snapshot.messages.first)
    #expect(original.historicalImages.count == 1)
    #expect(original.text.isEmpty)
    #expect(ChatReplay.unavailableReason(for: original) == nil)

    let store = ChatAttachmentStore(directory: fixture.root.appending(path: "Attachments", directoryHint: .isDirectory))
    #expect(!FileManager.default.fileExists(atPath: store.directory.path))
    var rejected: URL?
    do {
        try await ChatReplay(original: original, editedText: "Edited caption").deliver(stagingStore: store) { text, attachments in
            #expect(text == "Edited caption")
            let image = try #require(attachments.first)
            rejected = image.url
            #expect(try Data(contentsOf: image.url) == bytes)
            let providerInput = try ChatInput(text, attachments: attachments, store: store).nativeInput()
            #expect(providerInput.last?["path"] as? String == image.url.path)
            throw ChatFailure.unavailable("Fixture rejected delivery.")
        }
        Issue.record("A rejected delivery should throw.")
    } catch let error as ChatFailure {
        #expect(!error.isDeliveryUnconfirmed)
    }
    let removed = try #require(rejected)
    #expect(!FileManager.default.fileExists(atPath: removed.path))

    var unconfirmed: URL?
    do {
        try await ChatReplay(original: original).deliver(stagingStore: store) { text, attachments in
            #expect(text.isEmpty)
            unconfirmed = try #require(attachments.first).url
            throw ChatFailure.uncertain
        }
        Issue.record("Unconfirmed delivery should throw.")
    } catch let error as ChatFailure {
        #expect(error.isDeliveryUnconfirmed)
    }
    let retained = try #require(unconfirmed)
    #expect(try Data(contentsOf: retained) == bytes)
}

@Suite(.serialized)
struct ChatReplayDeliveryTests {
    @Test @MainActor func primaryEditAndRetrySubmitSeparateTurnsAndRejectAnOldConnection() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready && controller.messages.count == 2 })
        let original = try #require(controller.messages.first)
        let destination = try #require(controller.primaryReplayDestination)
        let edit = ChatReplay(original: original, editedText: "Composer root edited replay")
        try await controller.replay(edit, to: destination)
        let edited = try #require(controller.messages.last)
        #expect(edited.text == edit.editedText)
        #expect(edited.id != original.id)

        let retry = ChatReplay(original: edited)
        try fixture.mark("hold-replay-response")
        defer { try? fixture.unmark("hold-replay-response") }
        let pending = Task { try await controller.replay(retry, to: destination) }
        try #require(await chatEventually { fixture.calls("turn/start").count == 2 })
        #expect(controller.sendingMessage)
        await #expect(throws: ChatFailure.self) { try await controller.replay(retry, to: destination) }
        try fixture.unmark("hold-replay-response")
        try await pending.value

        let calls = fixture.calls("turn/start")
        let requests = calls.compactMap { fixture.request($0)?["params"] as? ChatObject }
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0["threadId"] as? String == ChatProviderFixture.thread })
        #expect(Set(requests.compactMap { $0["clientUserMessageId"] as? String }).count == 2)
        #expect(requests.compactMap { ($0["input"] as? [ChatObject])?.first?["text"] as? String }
                == [edited.text, edited.text])
        #expect(controller.messages.map(\.text) == ["Previous request", "Previous response", edited.text, edited.text])

        controller.reconnect()
        try #require(await chatEventually { controller.status == .ready })
        await #expect(throws: ChatFailure.self) { try await controller.replay(edit, to: destination) }
        #expect(fixture.calls("turn/start").count == 2)
    }

    @Test @MainActor func detachedReplayConfirmsBothCommandsInTheCodexQueue() async throws {
        let fixture = try ChatProviderFixture()
        try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let header = #"{"type":"session_meta","payload":{"id":"\#(ChatProviderFixture.thread)"}}"#
        let user = #"{"type":"response_item","payload":{"id":"stored-user","type":"message","role":"user","content":[{"type":"input_text","text":"Stored request"}]}}"#
        try (header + "\n" + user + "\n").write(to: fixture.rollout, atomically: true, encoding: .utf8)
        try await fixture.bind(webSocket: false)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canSend && controller.messages.count == 1 })
        let original = try #require(controller.messages.first)
        let destination = try #require(controller.primaryReplayDestination)
        try await controller.replay(ChatReplay(original: original, editedText: "Updated request"), to: destination)
        try await controller.replay(ChatReplay(original: original), to: destination)

        #expect(fixture.calls("queue").compactMap { $0["args"] as? [String] } == [
            ["queue", "--thread", ChatProviderFixture.thread, "--message=Updated request"],
            ["queue", "--thread", ChatProviderFixture.thread, "--message=Stored request"]
        ])
        #expect(controller.messages.map(\.text) == ["Stored request"])
        #expect(fixture.calls("thread/resume").isEmpty)
        #expect(fixture.calls("turn/start").isEmpty)
        try fixture.mark("queue-uncertain")
        await #expect(throws: ChatFailure.self) {
            try await controller.replay(ChatReplay(original: original), to: destination)
        }
        #expect(fixture.calls("queue").count == 3)
        try fixture.writeOwnerLock(valid: false)
        await #expect(throws: ChatFailure.self) {
            try await controller.replay(ChatReplay(original: original), to: destination)
        }
        #expect(fixture.calls("queue").count == 3)
    }

    @Test @MainActor func workerReplayChecksTheExactTranscriptSessionBeforeDelivery() async throws {
        let fixture = try ChatProviderFixture()
        let worker = ChatWorker(id: "worker", title: "Worker", status: "running", provider: "codex",
                                statePath: fixture.state.path)
        let route = ManagedChatRoute(task: worker.id, ownerHome: fixture.home.path, ownerState: fixture.state.path,
                                     attempt: "attempt-worker", generation: 3, revision: 5, backend: "tmux", endpoint: "%40")
        let receiptURL = fixture.root.appendingPathComponent("worker-receipt.json")
        func writeReceipt(session: String, generation: Int) throws {
            let binding: ChatObject = ["task_id": route.task, "owner_state": route.ownerState, "backend": route.backend,
                                       "session_id": session, "transcript_path": fixture.rollout.path,
                                       "attempt": ["id": route.attempt, "generation": generation, "brief_revision": route.revision]]
            try JSONSerialization.data(withJSONObject: ["provider_session": binding, "transcript_available": true,
                                                        "binding": "current-task-attempt"]).write(to: receiptURL)
            try writeTranscript(session: session)
        }
        func writeTranscript(session: String) throws {
            let header = #"{"type":"session_meta","payload":{"id":"\#(session)"}}"#
            let user = #"{"type":"response_item","payload":{"id":"worker-user","type":"message","role":"user","content":[{"type":"input_text","text":"Worker request"}]}}"#
            try (header + "\n" + user + "\n").write(to: fixture.rollout, atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try writeReceipt(session: ChatProviderFixture.thread, generation: route.generation)

        let environment = fixture.environment.merging(["MX_TEST_COMPOSER_VIZ": "1"]) { _, value in value }
        let controller = ChatController(environment: environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        let snapshot = try await controller.workerConversation(worker, route: route)
        let preview = try await controller.workerConversation(worker, route: route, preview: true)
        #expect(preview.messages == snapshot.messages)
        let original = try #require(snapshot.messages.first)
        let destination = try #require(snapshot.replayDestination)
        let action = ChatReplay(original: original, editedText: "Edited worker request")
        let send: (String, [ChatAttachment]) async throws -> Void = { text, attachments in
            try await controller.send(text, attachments: attachments, to: route, home: fixture.home)
        }
        try await controller.replay(action, worker: worker, to: destination, onSend: send)
        let delivered = try #require(fixture.calls("workspace-send").first?["payload"] as? ChatObject)
        #expect(delivered["text"] as? String == "Edited worker request")
        #expect((delivered["route"] as? ChatObject)?["endpoint"] as? String == route.endpoint)

        try writeReceipt(session: ChatProviderFixture.olderThread, generation: route.generation)
        await #expect(throws: ChatFailure.self) {
            try await controller.replay(action, worker: worker, to: destination, onSend: send)
        }
        try writeReceipt(session: ChatProviderFixture.thread, generation: route.generation + 1)
        let replaced = try await controller.workerConversation(worker, route: route)
        #expect(replaced.replayDestination == nil)
        await #expect(throws: ChatFailure.self) {
            _ = try await controller.workerConversation(worker, route: route, preview: true)
        }
        #expect(fixture.calls("workspace-send").count == 1)

        try writeReceipt(session: ChatProviderFixture.thread, generation: route.generation)
        try fixture.mark("worker-send-uncertain")
        do {
            try await controller.replay(action, worker: worker, to: destination, onSend: send)
            Issue.record("Unconfirmed worker delivery cannot be treated as success.")
        } catch let failure as ChatFailure {
            #expect(failure.isDeliveryUnconfirmed)
        }
        #expect(fixture.calls("workspace-send").count == 2)
    }

    @Test @MainActor func workerHistoryRetainsOlderMessagesAndReadsAppendsAndReplacement() async throws {
        let fixture = try ChatProviderFixture()
        let worker = ChatWorker(id: "worker", title: "Worker", status: "completed", provider: "codex",
                                statePath: fixture.state.path)
        let receipt: ChatObject = ["provider_session": ["session_id": ChatProviderFixture.thread,
                                                         "transcript_path": fixture.rollout.path],
                                   "transcript_available": true, "binding": "retained-after-retirement"]
        try JSONSerialization.data(withJSONObject: receipt)
            .write(to: fixture.root.appendingPathComponent("worker-receipt.json"))
        try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let header = #"{"type":"session_meta","payload":{"id":"\#(ChatProviderFixture.thread)"}}"# + "\n"
        func row(_ index: Int) -> String {
            #"{"type":"response_item","payload":{"id":"\#(index)","type":"message","role":"user","content":[{"type":"input_text","text":"Worker request \#(index)"}]}}"# + "\n"
        }
        let toolEvent = #"{"type":"response_item","payload":{"type":"function_call_output","output":"\#(String(repeating: "x", count: 7_000))"}}"# + "\n"
        var history = header
        for index in 0..<525 {
            history += row(index)
            history += toolEvent
        }
        #expect(history.utf8.count > 3 * 1024 * 1024)
        try history.write(to: fixture.rollout, atomically: true, encoding: .utf8)

        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        let original = try await controller.workerConversation(worker, route: nil)
        #expect(original.messages.count == 525)
        #expect(original.messages.first?.text == "Worker request 0")
        #expect(original.messages.last?.text == "Worker request 524")
        #expect(original.replayDestination == nil)

        let handle = try FileHandle(forWritingTo: fixture.rollout)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let latest = row(525)
        try handle.write(contentsOf: Data(latest.dropLast().utf8))
        let partial = try await controller.workerConversation(worker, route: nil)
        #expect(partial.messages == original.messages)
        try handle.write(contentsOf: Data(latest.suffix(1).utf8))
        let appended = try await controller.workerConversation(worker, route: nil)
        #expect(appended.messages.count == 526)
        #expect(appended.messages.last?.text == "Worker request 525")

        try (header + row(1000)).write(to: fixture.rollout, atomically: true, encoding: .utf8)
        let replacement = try await controller.workerConversation(worker, route: nil)
        #expect(replacement.messages.map(\.text) == ["Worker request 1000"])
    }
}

@Test @MainActor func workspaceSendResolvesOnlyTheRootHomeAndPreservesTheRecordedRoute() async throws {
    let fixture = try ChatProviderFixture()
    let alias = fixture.root.appendingPathComponent("Linked workspace")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.home)
    let canonical = try ChatRuntime.canonicalSlashHome(fixture.home)
    let owner = canonical.appendingPathComponent("Coordinator Home")
    let route = ManagedChatRoute(task: "nested", ownerHome: owner.path, ownerState: owner.appendingPathComponent("state").path,
                                 attempt: "attempt-nested", generation: 1, revision: 3, backend: "tmux", endpoint: "session:mx-nested")
    let env = fixture.environment.merging(["MX_TEST_COMPOSER_VIZ": "1"]) { _, value in value }
    let input = try ChatInput("Check the nested task", attachments: [])
    try await ChatRuntime.send(input, to: route, home: alias, environment: env)
    let delivery = try #require(fixture.calls("workspace-send").first)
    #expect(delivery["home"] as? String == canonical.path)
    #expect(delivery["env_home"] as? String == canonical.path)
    let payload = try #require(delivery["payload"] as? ChatObject)
    let recorded = try #require(payload["route"] as? ChatObject)
    #expect(recorded["owner_home"] as? String == route.ownerHome)
    #expect(recorded["owner_state"] as? String == route.ownerState)
    #expect(recorded["attempt"] as? String == route.attempt)

    try FileManager.default.removeItem(at: alias)
    await #expect(throws: ChatFailure.self) {
        try await ChatRuntime.send(input, to: route, home: alias, environment: env)
    }
    #expect(fixture.calls("workspace-send").count == 1)
}
