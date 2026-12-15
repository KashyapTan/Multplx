import SwiftUI
import Testing
@testable import Multplx

// Each mounted case requests AppKit focus and drives an editor on the same
// application run loop. Finish its host round trip before mounting the next.
@MainActor @Suite(.serialized)
struct ComposerQueueTests {
    private func editor<Content: View>(in view: HostedView<Content>) -> NSTextView? {
        view.views(NSTextView.self).first {
            $0.window === view.window && $0.accessibilityIdentifier() == "chat-composer" &&
                $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
        }
    }

    private func target(_ chat: String = "main", revision: UInt64 = 1, turn: String = "one") -> NativeTarget {
        NativeTarget(homeID: "home-\(chat)", ownerID: "owner", epoch: 1, conversationID: chat, taskID: chat,
                     attemptID: "attempt", generation: 1, revision: revision, executionID: "run-\(turn)",
                     sessionID: "session", turnID: turn)
    }

    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var home: URL { root.appending(path: "Workspace", directoryHint: .isDirectory) }
    private func shelf() -> ChatDraftShelf {
        let result = ChatDraftShelf()
        result.bind(home: home)
        return result
    }

    @Test func heldEditAndInitialDraftSurviveAnOwnerRestartAndRecipientChanges() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = shelf()
        first.drafts(for: nil).draft.text = "Type immediately"
        let chat = first.drafts(for: target())
        #expect(chat.draft.text == "Type immediately")
        #expect(!chat.expanded)
        #expect(first.drafts(for: target("worker")).draft.text.isEmpty)
        #expect(first.drafts(for: target(revision: 2)).draft.text.isEmpty)
        let file = root.appending(path: "Dates.txt")
        try Data("Dates".utf8).write(to: file)
        let store = ChatAttachmentStore(home: home)
        let copy = try store.importAttachment(.file(file))
        chat.draft.attachments = [copy]
        chat.beginEditing(NativeQueueItem(id: "m1@1", text: "Original", held: false))
        #expect(chat.edit == nil)
        let hold = NativeQueueItem(id: "m1@2", text: "Original", held: true, attachments: ["att_one"])
        chat.beginEditing(hold)
        #expect(chat.current.text == hold.text)
        #expect(chat.current.attachments.first?.reference == "att_one")
        chat.current.text = "Still editing"
        chat.current.deliveryID = "pending-request"
        #expect(first.drafts(for: target(turn: "two")) === chat)
        let second = shelf()
        let restored = second.drafts(for: target(turn: "three"))
        #expect(restored.storageProblem == nil)
        #expect(restored.heldID == hold.id)
        #expect(restored.current.text == "Still editing")
        #expect(restored.current.deliveryID == "pending-request")
        #expect(restored.current.attachments == [ChatAttachment(reference: "att_one")])
        restored.finishEditing("m1@3")
        #expect(restored.heldID == hold.id)
        restored.finishEditing(hold.id)
        #expect(restored.current.text == "Type immediately")
        #expect(restored.current.attachments == [copy])
        #expect(store.validated(copy))
        #expect(shelf().drafts(for: target()).edit == nil)
    }

    @Test func startupDoesNotReplaceAnEarlierOrUncertainDraft() {
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = shelf().drafts(for: target())
        saved.draft.text = "Before restart"
        saved.draft.deliveryID = "pending-request"
        let reopened = shelf()
        reopened.drafts(for: nil).draft.text = "Typed during startup"
        let current = reopened.drafts(for: target())
        #expect(current.draft.text == "Typed during startup")
        current.switchDraft()
        #expect(current.draft.text == "Before restart")
        #expect(current.draft.unconfirmed)
        current.switchDraft()
        #expect(current.draft.text == "Typed during startup")
        #expect(!current.draft.unconfirmed)
    }

    @Test func corruptedOrMissingDraftAttachmentDoesNotBecomeSilentTextOnlySend() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = shelf().drafts(for: target())
        let original = root.appending(path: "Notes.txt")
        try Data("notes".utf8).write(to: original)
        let copy = try ChatAttachmentStore(home: home).importAttachment(.file(original))
        saved.draft.text = "Read this"
        saved.draft.attachments = [copy]
        try FileManager.default.removeItem(at: #require(copy.url))
        let recovered = shelf().drafts(for: target()).draft
        #expect(recovered.text == "Read this")
        #expect(recovered.attachments.isEmpty)
        #expect(recovered.unconfirmed && recovered.error != nil)
    }

    @Test func mountedComposerUsesSelectedSettingAndExactBusyTarget() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ComposerPeer(target: target())
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let main = try #require(controller.main)
        let suite = UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        for mode in ["queue", "steer"] {
            settings.set(mode, forKey: "busyFollowUp")
            let view = HostedView(ChatQueueComposer(controller: controller, agent: main, canSend: true,
                                                     onDraftStateChanged: { _ in })
                .environment(host).defaultAppStorage(settings), width: 460, height: 250)
            defer { view.close() }
            try await view.wait(for: "recipient editor") { editor(in: view) != nil }
            let field = try #require(editor(in: view))
            field.insertText("Stop and use the updated name.", replacementRange: NSRange(location: 0, length: 0))
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            let draft = controller.drafts.drafts(for: main.target).draft
            #expect(draft.sending && draft.unconfirmed)
            let submittedID = try #require(draft.deliveryID)
            try await view.wait(for: "saved message and cleared editor") {
                !draft.sending && editor(in: view)?.string == ""
            }
            #expect(!draft.hasContent && !draft.unconfirmed)
            let request = try #require(await peer.writes.last)
            #expect(request.id == submittedID)
            #expect(request.mode == mode)
            #expect(request.target == target())
            #expect(request.op == "send")
            #expect(request.text == "Stop and use the updated name.")
        }
        #expect(await peer.writes.count == 2)
    }

    @Test(arguments: ["edit", "cancel_edit"])
    func mountedEditorRestoresThePreviousDraftAfterReturnOrEscape(_ operation: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = [NativeQueueItem(id: "m1@4", text: "Identical", held: true, attachments: ["att_1"]),
                     NativeQueueItem(id: "m2@2", text: "Identical", held: true, attachments: ["att_1"])]
        let peer = ComposerPeer(target: target(), queue: queue)
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let agent = try #require(controller.main)
        let drafts = controller.drafts.drafts(for: agent.target)
        drafts.draft.text = "Saved independently"
        drafts.beginEditing(queue[1])
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                               onDraftStateChanged: { _ in }).environment(host), width: 460, height: 340)
        defer { view.close() }
        func field() -> NSTextView? { self.editor(in: view) }
        try await view.wait(for: "held message") { field()?.string == queue[1].text }
        let editor = try #require(field())
        editor.insertText("Edited", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        editor.doCommand(by: operation == "edit" ? #selector(NSResponder.insertNewline(_:))
                                                : #selector(NSResponder.cancelOperation(_:)))
        try #require(operation == "edit" ? drafts.current.sending : drafts.managing)
        try await view.wait(for: "earlier draft") {
            drafts.heldID == nil && field()?.string == "Saved independently"
        }
        #expect(drafts.current.text == "Saved independently")
        let sent = await peer.writes
        #expect(sent.count == 1)
        let request = try #require(sent.first)
        #expect(request.op == operation)
        #expect(request.itemID == "m2@2")
        #expect(request.target == agent.target)
        if operation == "edit" {
            #expect(request.text == "Edited")
            #expect(request.attachments == ["att_1"])
        }
    }

    @Test func attachmentRegistrationUsesOnlyTheCurrentChatAndSendsAHandle() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ComposerPeer(target: target())
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = root.appending(path: "Statement.txt")
        try Data("Synthetic".utf8).write(to: original)
        let attachment = try ChatAttachmentStore(home: home).importAttachment(.file(original))
        await #expect(throws: ChatAttachmentError.recipientChanged) {
            try await attachment.register(host: host, target: self.target("other"))
        }
        try await controller.send("Read", attachments: [attachment], target: target(), mode: "queue")
        let requests = await peer.writes
        #expect(requests.map(\.op) == ["add_attachment", "send"])
        #expect(requests.map(\.target) == [target(), target()])
        #expect(requests.first?.path == attachment.url?.path)
        #expect(requests.last?.path == nil)
        #expect(requests.last?.attachments == ["att_fixture"])
    }

    private var skill: String {
        "skill_" + String(repeating: "a", count: 64) + "_" + String(repeating: "b", count: 64) + "_release_notes"
    }

    @Test func selectingASkillPreservesTheActiveEditAndRequiresExplicitSubmission() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let held = NativeQueueItem(id: "second@4", text: "Write notes", held: true, attachments: ["att_file"])
        let peer = ComposerPeer(target: target(), queue: [held])
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let agent = try #require(controller.main)
        let drafts = controller.drafts.drafts(for: agent.target)
        drafts.draft.text = "Separate question"
        drafts.beginEditing(held)
        drafts.current.text = "Write concise notes"
        for _ in 0..<2 {
            try controller.prepareSkill(name: "release_notes", invocation: skill, expected: target())
        }
        #expect(drafts.current.text == "Write concise notes")
        #expect(drafts.current.attachments.map(\.reference) == [skill, "att_file"])
        #expect(drafts.current.attachments.first?.name == "release_notes")
        #expect(drafts.heldID == held.id)
        let restored = shelf().drafts(for: agent.target)
        #expect(restored.current.attachments == drafts.current.attachments)
        #expect(restored.draft.text == "Separate question")
        #expect(restored.draft.attachments.isEmpty)
        #expect(await peer.writes.isEmpty)

        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                               onDraftStateChanged: { _ in }).environment(host), width: 520, height: 340)
        defer { view.close() }
        try await view.wait(for: "edit with a named skill") { !view.views(NSTextView.self).isEmpty }
        let editor = try #require(view.views(NSTextView.self).first)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "restored separate question") { drafts.heldID == nil }
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["edit"])
        #expect(writes.first?.itemID == held.id)
        #expect(writes.first?.text == "Write concise notes")
        #expect(writes.first?.attachments == [skill, "att_file"])
        #expect(drafts.current.text == "Separate question")
    }

    @Test func invalidOrChangedSkillsAndStaleRecipientsLeaveTheDraftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ComposerPeer(target: target())
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let draft = controller.drafts.drafts(for: target()).draft
        draft.text = "Keep my work"
        for stale in [target("other"), target(revision: 2), target(turn: "replacement")] {
            #expect(throws: ChatFailure.self) {
                try controller.prepareSkill(name: "release_notes", invocation: skill, expected: stale)
            }
        }
        for invalid in ["skill_invalid", skill + "/path", skill + "\n", "att_file"] {
            #expect(throws: ChatFailure.self) {
                try controller.prepareSkill(name: "release_notes", invocation: invalid, expected: target())
            }
        }
        #expect(draft.attachments.isEmpty)
        try controller.prepareSkill(name: "release_notes", invocation: skill, expected: target())
        let changed = skill.replacingOccurrences(of: "bbb", with: "ccc")
        #expect(throws: ChatFailure.self) {
            try controller.prepareSkill(name: "release_notes", invocation: changed, expected: target())
        }
        #expect(draft.text == "Keep my work")
        #expect(draft.attachments.map(\.reference) == [skill])
        let prior = ChatMessage(id: "past", role: .user, text: draft.text, attachments: draft.attachments)
        #expect(throws: ChatFailure.self) { try ChatReplay(original: prior).validatedContent() }
        #expect(await peer.writes.isEmpty)
    }

    @Test func skillNeedsTextAndARemovedOrDisabledSkillKeepsTheRequestEditable() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ComposerPeer(target: target(), denySkill: true)
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let agent = try #require(controller.main)
        let draft = controller.drafts.drafts(for: agent.target).draft
        try controller.prepareSkill(name: "release_notes", invocation: skill, expected: target())
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                               onDraftStateChanged: { _ in }).environment(host), width: 430, height: 350)
        defer { view.close() }
        try await view.wait(for: "skill request") { !view.views(NSTextView.self).isEmpty }
        let editor = try #require(view.views(NSTextView.self).first)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(!draft.sending)
        #expect(await peer.writes.isEmpty)
        editor.insertText("Summarize the update", replacementRange: NSRange(location: 0, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "refused skill") { draft.error != nil && !draft.sending }
        #expect(draft.error?.contains("changed") == true)
        #expect(draft.text == "Summarize the update")
        #expect(draft.attachments.map(\.reference) == [skill])
        #expect(!draft.unconfirmed)
        #expect(await peer.writes.map(\.op) == ["send"])
    }

    @Test func droppedReceiptKeepsDraftAndSuppressesReturnAcrossReconnect() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ComposerPeer(target: target(), loseReply: true)
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let agent = try #require(controller.main)
        let drafts = controller.drafts.drafts(for: agent.target)
        drafts.draft.text = "Unconfirmed request"
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                               onDraftStateChanged: { _ in }).environment(host), width: 460, height: 340)
        defer { view.close() }
        try await view.wait(for: "retained message") { !view.views(NSTextView.self).isEmpty }
        let editor = try #require(view.views(NSTextView.self).first)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "unconfirmed") { !drafts.current.sending && drafts.current.error != nil }
        await host.refresh()
        #expect(host.isReady)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(!drafts.current.sending)
        let stored = shelf().drafts(for: agent.target).current
        #expect(stored.text == "Unconfirmed request")
        let requests = await peer.writes
        #expect(requests.count == 1)
        #expect(stored.deliveryID == requests.first?.id)
    }

}

private actor ComposerPeer: NativeHostTransport {
    struct Request: Decodable, Sendable {
        let id, op: String
        let mode, itemID, text, path: String?
        enum CodingKeys: String, CodingKey {
            case id, op, mode, itemID = "item_id", text, path, attachments, target
        }
        let attachments: [String]?
        let target: NativeTarget?
    }

    let target: NativeTarget
    private(set) var writes = [Request]()
    private var queue: [NativeQueueItem]
    private let loseReply: Bool
    private let denySkill: Bool

    init(target: NativeTarget, queue: [NativeQueueItem] = [], loseReply: Bool = false, denySkill: Bool = false) {
        self.target = target
        self.queue = queue
        self.loseReply = loseReply
        self.denySkill = denySkill
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let input = try JSONDecoder().decode(Request.self, from: request)
        var reply: [String: Any] = ["v": 1, "id": id]
        if ["hello", "snapshot"].contains(input.op) {
            let agent = NativeAgent(target: target, name: "Orchestrator", role: "orchestrator", provider: "codex",
                                    state: "busy", queue: queue)
            var provider = NativeProviderInfo(id: "codex", state: "connected", models: ["fixture-model"])
            provider.account = "fixture"
            provider.version = "1"
            let snapshot = NativeHostSnapshot(ownerID: target.ownerID, homeID: target.homeID, cursor: UInt64(writes.count),
                                              service: "foreground", readOnly: false, observedAtMs: 1,
                                              agents: [agent], providers: [provider])
            reply["type"] = "snapshot"
            reply["snapshot"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
        } else {
            writes.append(input)
            if loseReply { throw NativeHostError.disconnected }
            if denySkill {
                reply["type"] = "error"
                reply["code"] = "invalid_state"
                reply["message"] = "The selected skill changed. Remove it or choose it again."
                return try JSONSerialization.data(withJSONObject: reply)
            }
            if let index = queue.firstIndex(where: { $0.id == input.itemID }) {
                let old = queue[index]
                queue[index] = NativeQueueItem(id: "updated", text: input.text ?? old.text, held: false,
                                               attachments: input.attachments ?? old.attachments)
            }
            if input.op == "add_attachment" { reply["attachment_id"] = "att_fixture" }
            reply["type"] = "receipt"
            reply["status"] = "saved"
            reply["message"] = "Message saved."
            reply["cursor"] = writes.count
        }
        return try JSONSerialization.data(withJSONObject: reply)
    }
}
