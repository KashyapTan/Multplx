import Darwin
import Foundation
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor struct ChatDraftConflictTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var home: URL { root.appending(path: "Workspace") }

    private func shelf() -> ChatDraftShelf {
        let result = ChatDraftShelf()
        result.bind(home: home)
        return result
    }

    private func viewer(_ peer: DeliveryPeer) async -> ChatController {
        let controller = ChatController()
        controller.bind(host: NativeHostStore(home: home, transport: peer))
        await controller.refresh()
        return controller
    }

    private func wait(_ stage: Comment, until condition: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !(await condition()) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition(), stage)
    }

    @Test func unsupportedDocumentPreservesTheWholeDraftBeforeDispatch() async throws {
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let agent = ChatFixture.agent(state: "idle", turn: nil)
        let peer = DeliveryPeer([agent])
        let sender = await viewer(peer)
        let local = sender.drafts.drafts(for: agent.target)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "report.txt")
        let store = ChatAttachmentStore(home: home)
        try Data("notes".utf8).write(to: source)
        let notes = try store.importAttachment(.file(source))
        try Data("%PDF-1.7\n".utf8).write(to: source)
        let document = try store.importAttachment(.file(source))
        let draft = local.draft
        draft.text = "Read both"
        draft.attachments = [notes, document]
        do {
            _ = try sender.enqueue(draft.text, attachments: draft.attachments, target: agent.target,
                                   mode: "queue", from: draft)
            Issue.record("The PDF must be rejected before staging the message")
        } catch let failure as ChatFailure {
            #expect(failure.localizedDescription.contains("PDF"))
            draft.showSendError(failure)
        }
        #expect(draft.text == "Read both")
        #expect(draft.attachments == [notes, document])
        #expect(local.deliveries.isEmpty)
        #expect(await peer.sends.isEmpty)
        draft.attachments.removeAll { $0.id == notes.id }
        #expect(draft.error?.contains("PDF") == true)
        draft.checkAttachmentError(provider: "codex")
        #expect(draft.error?.contains("PDF") == true)
        draft.checkAttachmentError(provider: "claude")
        #expect(draft.error == nil)
        #expect(draft.attachments == [document])
        do {
            _ = try sender.enqueue(draft.text, attachments: draft.attachments, target: agent.target,
                                   mode: "queue", from: draft)
            Issue.record("Switching back to Codex must still reject the PDF")
        } catch {
            draft.showSendError(error)
        }
        #expect(draft.error?.contains("PDF") == true)
        draft.attachments.removeAll { $0.id == document.id }
        #expect(draft.error == nil)
        draft.attachments = [notes]
        draft.showSendError(ChatFailure.uncertain("Check delivery"))
        draft.attachments.removeAll()
        #expect(draft.error == "Check delivery")
    }

    @Test func retryFromSecondViewerSupersedesPendingDispatchOnlyAfterInspection() async throws {
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent], pause: true)
        let sender = await viewer(peer)
        let first = try sender.enqueue("First", attachments: [], target: agent.target, mode: "queue")
        let second = try sender.enqueue("Second", attachments: [], target: agent.target, mode: "queue")
        let original = try #require(sender.messages.last?.id)
        try await wait("First send is paused") { await peer.sends.count == 1 }
        let local = sender.drafts.drafts(for: agent.target)
        local.draft.text = "Next input"

        let other = await viewer(peer)
        let restored = try #require(other.messages.last)
        #expect(restored.id == original && restored.localDelivery == .uncertain)
        other.retry(restored, for: agent)
        #expect(other.messages.last?.id == original)
        await peer.inspect("not_saved")
        other.checkDelivery(restored, for: agent)
        try await wait("Negative inspection allows retry") { other.messages.last?.localDelivery == .failed }
        #expect(await peer.inspections == [original])
        let retry = try #require(other.messages.last)
        let third = await viewer(peer)
        // Opening a controller does not open its archive. Both viewers must
        // have loaded the same failure before either can consume it.
        let competing = try #require(third.messages.last)
        try #require(competing.id == original && competing.localDelivery == .failed)
        other.retry(retry, for: agent)
        try await wait("First retry is accepted") { other.messages.last?.localDelivery == .accepted }
        let accepted = try #require(other.messages.last?.id)
        #expect(accepted != original)
        third.retry(competing, for: agent)
        try await wait("Stale retry is rejected") { third.drafts.drafts(for: agent.target).problem != nil }
        await peer.release()
        try await first.value
        await #expect(throws: ChatFailure.self) { try await second.value }
        #expect(await peer.sends.map(\.text) == ["First", "Second"])
        #expect(await peer.sends.last?.id == accepted)
        local.draft.text = "Still typing"
        let reopened = shelf().drafts(for: agent.target)
        #expect(reopened.draft.text == "Still typing")
        #expect(reopened.deliveries.map(\.id) == [sender.messages.first?.id, accepted].compactMap { $0 })
        #expect(reopened.deliveries.map(\.state) == [.accepted, .accepted])
    }

    @Test(arguments: [true, false], [true, false])
    func interruptedStageRechecksSourceBeforeSending(consumed: Bool, interleavedEdit: Bool) async throws {
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent])
        let first = await viewer(peer)
        let shared = first.drafts.drafts(for: agent.target).draft
        shared.text = "Shared input"
        let other = await viewer(peer)
        let editor = other.drafts.drafts(for: agent.target).draft
        try #require(editor.text == shared.text)
        if consumed {
            try await first.enqueue(shared.text, attachments: [], target: agent.target,
                                    mode: "queue", from: shared).value
        }
        ChatDrafts.flushPendingWrites()

        // Hold the directory through the first write's deadline. Stay on the
        // main actor so beginSend cannot start until the lock has been released.
        let fd = open(root.appending(path: "Drafts").path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        let attempt = try other.enqueue(editor.text, attachments: [], target: agent.target,
                                        mode: "queue", from: editor)
        ChatDrafts.flushPendingWrites()
        try #require(flock(fd, LOCK_UN) == 0)
        if interleavedEdit { editor.text = "Independent next input" }
        if consumed {
            await #expect(throws: ChatFailure.self) { try await attempt.value }
            #expect(other.messages.isEmpty)
        } else {
            try await attempt.value
            #expect(other.messages.last?.localDelivery == .accepted)
        }
        if !interleavedEdit { editor.text = "Independent next input" }
        let recovered = shelf().drafts(for: agent.target)
        #expect(recovered.draft.text == editor.text)
        #expect(recovered.deliveries.map(\.state) == [.accepted])
        let sentIDs = await peer.sends.map(\.id)
        #expect(recovered.deliveries.map(\.id) == sentIDs)
        #expect(await peer.sends.map(\.text) == ["Shared input"])
    }

    @Test func failedBarrierCannotPublishAnUnclaimedRetryWhenStorageReturns() async throws {
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent])
        let first = await viewer(peer)
        let original = first.drafts.drafts(for: agent.target).draft
        original.text = "Shared"
        let second = await viewer(peer)
        let editor = second.drafts.drafts(for: agent.target).draft
        try #require(editor.text == original.text)
        try await first.enqueue(original.text, attachments: [], target: agent.target,
                                mode: "queue", from: original).value
        ChatDrafts.flushPendingWrites()
        let directory = root.appending(path: "Drafts")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let attempt = try second.enqueue(editor.text, attachments: [], target: agent.target,
                                         mode: "queue", from: editor)
        await #expect(throws: ChatFailure.self) { try await attempt.value }
        let retained = try #require(second.messages.first)
        #expect(retained.text == "Shared")
        ChatDrafts.flushPendingWrites()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        editor.text = "Preserve this"
        let restored = shelf().drafts(for: agent.target)
        #expect(restored.draft.text == editor.text)
        #expect(restored.deliveries.map(\.state) == [.accepted])
        second.retry(retained, for: agent)
        try await wait("Rejected unclaimed retry") { second.drafts.drafts(for: agent.target).problem != nil }
        #expect(await peer.sends.map(\.text) == ["Shared"])
        #expect(shelf().drafts(for: agent.target).deliveries.map(\.state) == [.accepted])
    }

    // The subprocess has its own dispatch queue, writer baseline and host
    // fixture. Only the temporary workspace and the two rendezvous files are shared.
    private static func waitForFile(_ url: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: url.path) {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for the other draft writer")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func runContender(_ root: URL) async throws {
        let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) { [root = root as URL] in
            try await ChatDraftConflictTests.contend(in: root)
            print("Draft contender completed")
        }
        let output = String(decoding: result.standardOutputContent, as: UTF8.self)
        try #require(output.split(separator: "\n").contains("Draft contender completed"))
    }

    private static func contend(in root: URL) async throws {
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent])
        let chat = ChatController()
        chat.bind(host: NativeHostStore(home: root.appending(path: "Workspace"), transport: peer))
        await chat.refresh()
        let local = chat.drafts.drafts(for: agent.target)
        let editor = local.draft
        try #require(editor.text == "Shared message" && editor.attachments.count == 1)
        let blocked = try chat.enqueue(editor.text, attachments: editor.attachments, target: agent.target,
                                       mode: "queue", from: editor)
        try await #require(throws: ChatFailure.self) { try await blocked.value }
        ChatDrafts.flushPendingWrites()
        let failure = try #require(chat.messages.first)
        try #require(failure.localDelivery == .failed)
        try Data(String(getpid()).utf8).write(to: root.appending(path: "blocked"), options: .atomic)
        try await waitForFile(root.appending(path: "committed"))

        editor.text = "Child note"
        chat.retry(failure, for: agent)
        let deadline = ContinuousClock.now + .seconds(3)
        while local.problem == nil || !local.deliveries.isEmpty {
            try #require(ContinuousClock.now < deadline, "Child retry did not yield to the committed send")
            try await Task.sleep(for: .milliseconds(5))
        }
        ChatDrafts.flushPendingWrites()
        try #require(await peer.registrations.isEmpty)
        try #require(await peer.sends.isEmpty)
    }

    @Test func separateProcessesRespectDraftLockAndOnlyOneCanSend() async throws {
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent])
        let chat = await viewer(peer)
        let editor = chat.drafts.drafts(for: agent.target).draft
        let store = ChatAttachmentStore(home: home)
        let source = root.appending(path: "item.txt")
        try Data("original".utf8).write(to: source)
        let file = try store.importAttachment(.file(source))
        editor.text = "Shared message"
        editor.attachments = [file]
        ChatDrafts.flushPendingWrites()

        let fd = open(root.appending(path: "Drafts").path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        async let contender: Void = Self.runContender(root)
        let blocked = root.appending(path: "blocked")
        try await Self.waitForFile(blocked)
        let pid = try #require(Int32(try String(contentsOf: blocked, encoding: .utf8)))
        try #require(pid != getpid())
        let unchanged = shelf().drafts(for: agent.target)
        try #require(unchanged.deliveries.isEmpty && unchanged.draft.attachments == [file])
        try #require(flock(fd, LOCK_UN) == 0)

        try await chat.enqueue(editor.text, attachments: editor.attachments, target: agent.target,
                               mode: "queue", from: editor).value
        editor.text = "Parent note"
        ChatDrafts.flushPendingWrites()
        try Data().write(to: root.appending(path: "committed"), options: .atomic)
        try await contender
        let reopened = shelf().drafts(for: agent.target)
        let notes = [reopened.draft] + reopened.alternates
        #expect(notes.map(\.text).sorted() == ["Child note", "Parent note"])
        let ids = await peer.sends.map(\.id)
        #expect(ids.count == 1)
        #expect(await peer.registrations.count == 1)
        #expect(reopened.deliveries.map(\.id) == ids)
        #expect(reopened.deliveries.map(\.state) == [.accepted])
        #expect(reopened.deliveries.first?.attachments == [file])
        #expect(store.validated(file))
    }

    @Test func quitFlushPersistsBothEditorsAfterRecipientSwitchAndOwnerRelease() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = ChatFixture.agent().target
        let worker = ChatFixture.agent("worker").target
        var controller: ChatController? = ChatController()
        controller?.drafts.bind(home: home)
        let first = try #require(controller?.drafts.drafts(for: main).draft)
        let second = try #require(controller?.drafts.drafts(for: worker).draft)
        let released = { [weak owner = controller?.drafts.drafts(for: main)] in owner == nil }
        let directory = root.appending(path: "Drafts")

        // Keep the writer behind a peer's lock until the owner has gone.
        // No main-actor callback can run before the synchronous quit flush.
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        withExtendedLifetime(controller) {
            first.text = "Before switch"
            second.text = "Worker input"
            first.text = "Last edit before dismissal"
        }
        controller = nil
        let gone = released()
        try #require(flock(fd, LOCK_UN) == 0)
        ChatDrafts.flushPendingWrites()
        #expect(gone)
        for (target, expected) in [(main, first.text), (worker, second.text)] {
            let key = ChatDraftKey(target)
            let archive = try ChatDrafts.archive(for: key, file: key.file(in: directory))
            #expect(archive?.draft.text == expected)
        }
    }

    @Test func conflictingEditsRemainDistinctAndClearingStaleTextDoesNotDeleteNewInput() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let target = ChatFixture.agent().target
        let first = shelf().drafts(for: target)
        first.draft.text = "Shared"
        let second = shelf().drafts(for: target)
        let stale = shelf().drafts(for: target)
        first.draft.text = "First edit"
        second.draft.text = "Second edit"
        first.draft.text = "First edit continued"
        stale.draft.text = ""
        let reopened = shelf().drafts(for: target)
        #expect(Set(([reopened.draft] + reopened.alternates).map(\.text)) == ["First edit continued", "Second edit"])
        #expect(reopened.alternates.count == 1)
    }

    @Test func staleAttachmentRemovalCannotDeleteAnotherViewersPendingFile() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let target = ChatFixture.agent().target
        let owner = shelf().drafts(for: target)
        let store = ChatAttachmentStore(home: home)
        let source = root.appending(path: "item.txt")
        try Data("draft".utf8).write(to: source)
        let copy = try store.importAttachment(.file(source))
        owner.draft.attachments = [copy]
        let stale = shelf().drafts(for: target)
        let id = UUID().uuidString
        try owner.stage(ChatDelivery(id: id, text: "", attachments: [copy], timestamp: .now),
                        from: owner.draft, replacing: nil)
        stale.draft.discardAttachments(using: store)
        let reopened = shelf().drafts(for: target)
        #expect(reopened.deliveries.first?.id == id)
        #expect(reopened.deliveries.first?.state == .uncertain)
        #expect(reopened.deliveries.first?.attachments == [copy])
        #expect(store.validated(copy))
        owner.transition(id, from: [.pending], to: .failed)
        owner.discardDelivery(id)
        ChatDrafts.flushPendingWrites()
        #expect(!store.validated(copy))
        #expect(try Data(contentsOf: source) == Data("draft".utf8))
    }

    @Test(arguments: [true, false])
    func recoveryProtectsDestinationAndRetainsOwnershipAfterStaleEdit(conflict: Bool) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let target = ChatFixture.agent().target
        let successor = NativeTarget(homeID: target.homeID, ownerID: target.ownerID, epoch: target.epoch,
                                     conversationID: target.conversationID, taskID: target.taskID,
                                     attemptID: "replacement", generation: target.generation + 1,
                                     revision: target.revision, executionID: "recovered-new",
                                     sessionID: nil, turnID: nil)
        let first = shelf()
        let draft = first.drafts(for: target).draft
        draft.text = "Original"
        let store = ChatAttachmentStore(home: home)
        let source = root.appending(path: "item.txt")
        try Data("original".utf8).write(to: source)
        let file = try store.importAttachment(.file(source))
        draft.attachments = [file]
        let stale = shelf().drafts(for: target)
        if conflict {
            // Keep the archive owner alive while its weak change callback
            // persists the other viewer's input, then verify the precondition.
            let destination = shelf().drafts(for: successor)
            withExtendedLifetime(destination) { destination.draft.text = "Existing" }
            try #require(shelf().drafts(for: successor).draft.text == "Existing")
            #expect(throws: ChatFailure.self) { try first.preserveAfterRecovery(from: target, to: successor) }
            let recovered = shelf()
            #expect(recovered.drafts(for: target).draft.text == "Original")
            #expect(recovered.drafts(for: successor).draft.text == "Existing")
        } else {
            try first.preserveAfterRecovery(from: target, to: successor)
            stale.draft.text = "New private note"
            stale.draft.discardAttachments(using: store)
            let recovered = shelf()
            #expect(recovered.drafts(for: target).draft.text == "New private note")
            #expect(recovered.drafts(for: successor).draft.text == "Original")
            #expect(recovered.drafts(for: successor).draft.attachments == [file])
        }
        #expect(store.validated(file))
    }
}
