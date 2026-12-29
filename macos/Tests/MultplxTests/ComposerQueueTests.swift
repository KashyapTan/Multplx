import SwiftUI
import Testing
@testable import Multplx

// Each mounted case requests AppKit focus and drives an editor on the same
// application run loop. Finish its host round trip before mounting the next.
@MainActor @Suite(.serialized)
struct ComposerQueueTests {
    private func trailingAction(in bounds: CGRect, below editor: CGRect) -> CGPoint {
        CGPoint(x: bounds.maxX - ComposerMetrics.footerInset - ComposerMetrics.iconTargetWidth / 2,
                y: editor.maxY + ComposerMetrics.footerGap + ComposerMetrics.footerHeight / 2)
    }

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
        chat.beginEditing(NativeQueueItem(id: "m1@1", text: "Original", held: false, routed: false))
        #expect(chat.edit == nil)
        let hold = NativeQueueItem(id: "m1@2", text: "Original", held: true, routed: false, attachments: ["att_one"])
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
            #expect(!draft.busy && !draft.hasContent && !draft.unconfirmed)
            #expect(field.isEditable && field.string.isEmpty)
            let submittedID = try #require(controller.messages.last?.id)
            #expect(controller.messages.last?.localDelivery == .pending)
            try await view.wait(for: "saved message and cleared editor") {
                controller.messages.last?.localDelivery == .accepted && editor(in: view) === field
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
        let queue = [NativeQueueItem(id: "m1@4", text: "Identical", held: true, routed: false, attachments: ["att_1"]),
                     NativeQueueItem(id: "m2@2", text: "Identical", held: true, routed: false, attachments: ["att_1"])]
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

    @Test func homeSendsOrdinaryDraftWithoutReplacingTheHeldTranscriptEdit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let held = NativeQueueItem(id: "later@4", text: "Review pricing", held: true, routed: false)
        let peer = ComposerPeer(target: target(), queue: [held])
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let agent = try #require(controller.main)
        let drafts = controller.drafts.drafts(for: agent.target)
        drafts.draft.text = "Separate question"
        drafts.beginEditing(held)
        drafts.current.text = "Unsaved edit"
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                               onDraftStateChanged: { _ in }, compact: true, stopTarget: agent.target)
            .environment(host).environment(\.accessibilityEnabled, true), width: 396, height: 110)
        defer { view.close() }
        try await view.wait(for: "home field") { editor(in: view)?.string == "Separate question" }
        #expect(await peer.writes.isEmpty)
        let field = try #require(editor(in: view))
        // Focus the ordinary input before measuring. Do not yield between
        // taking window-relative coordinates and delivering the click.
        try #require(view.window.makeFirstResponder(field))
        let row = try #require(field.enclosingScrollView)
        #expect(abs(row.frame.width - (396 - 28)) < 1)
        let rect = row.convert(row.bounds, to: view.host)
        let buttons = view.widgetElements()
        let stop = try #require(buttons.first { $0.id == "chat-stop" }?.frame)
        let action = try #require(buttons.first { $0.id == "chat-composer-send" })
        try #require(action.isEnabled)
        let send = try #require(action.frame)
        #expect(abs(send.height - ComposerMetrics.controlSize) < 1)
        #expect(send.maxX <= stop.minX)
        #expect(abs(send.midY - stop.midY) < 1)
        let footer = view.host.convert(view.window.convertFromScreen(stop), from: nil)
        let center = trailingAction(in: view.host.bounds, below: rect)
        #expect(abs(footer.midX - center.x) < 1)
        #expect(abs(footer.midY - center.y) < 1)
        let queue = view.host.convert(view.window.convertFromScreen(send), from: nil)
        try view.clickMessage(CGPoint(x: queue.midX, y: queue.midY))
        #expect(field.string.isEmpty && field.isEditable)
        #expect(controller.messages.last?.text == "Separate question")
        try await view.wait(for: "ordinary draft sent") {
            controller.messages.last?.localDelivery == .accepted && editor(in: view) === field
        }
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["send"])
        #expect(writes.first?.text == "Separate question")
        #expect(writes.first?.target == agent.target)
        let restored = shelf().drafts(for: agent.target)
        #expect(restored.heldID == held.id)
        #expect(restored.current.text == "Unsaved edit")
        #expect(restored.draft.text.isEmpty)
    }

    @Test func emptyHomeStopInterruptsOnlyTheMainTurnAndPreservesHeldWork() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var main = ChatFixture.agent()
        let worker = ChatFixture.agent("reviewer")
        let held = NativeQueueItem(id: "later@1", text: "Pending", held: true, routed: false)
        main.queue = [held]
        var snapshot = ChatFixture.projection([main, worker])
        snapshot.providers = [] // An active provider can disconnect before Stop.
        let peer = ChatPeer(snapshot)
        var stopped = ChatFixture.agent(state: "interrupted", turn: nil)
        stopped.paused = true
        stopped.queue = [held]
        await peer.afterWrite(ChatFixture.projection([stopped, worker]))
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        try #require(!controller.canSend(main))
        let drafts = controller.drafts.drafts(for: main.target)
        drafts.beginEditing(held)
        drafts.current.text = "Unsaved edit"
        let view = HostedView(ChatQueueComposer(controller: controller, agent: main, canSend: false,
                                               onDraftStateChanged: { _ in }, compact: true, stopTarget: main.target)
            .environment(host).environment(\.accessibilityEnabled, true), width: 396, height: 110)
        defer { view.close() }
        let field = try #require(editor(in: view))
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(await peer.writes.isEmpty)
        let row = try #require(field.enclosingScrollView)
        let rect = row.convert(row.bounds, to: view.host)
        let action = trailingAction(in: view.host.bounds, below: rect)
        try view.click(action)
        try await view.wait(for: "paused main turn") { controller.main?.paused == true }
        try view.click(action) // The stale mounted target cannot stop the next turn.
        await Task.yield()
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["stop"])
        #expect(writes.first?.target == main.target)
        #expect(writes.first?.text == nil && writes.first?.mode == nil)
        #expect(controller.agent(for: worker.target) == worker)
        #expect(controller.main?.queue == [held])
        #expect(drafts.current.text == "Unsaved edit")
        #expect(drafts.draft.deliveryID == nil)
    }

    @Test func stopShortcutKeepsTextAndAttachmentsOutOfTheStopRequest() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = ChatFixture.agent()
        let peer = ChatPeer(ChatFixture.projection([main]))
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let draft = controller.drafts.drafts(for: main.target).draft
        draft.text = "Keep this question"
        draft.attachments = [ChatAttachment(reference: "att_unsent")]
        let view = HostedView(ChatQueueComposer(controller: controller, agent: main, canSend: true,
                                               onDraftStateChanged: { _ in }, compact: true, stopTarget: main.target)
            .environment(host), width: 396, height: 130)
        defer { view.close() }
        let field = try #require(editor(in: view))
        try #require(view.window.makeFirstResponder(field))
        func shortcut(repeated: Bool) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: view.window.windowNumber, context: nil, characters: ".",
                                         charactersIgnoringModifiers: ".", isARepeat: repeated, keyCode: 47))
        }
        let repeated = try shortcut(repeated: true)
        #expect(field.performKeyEquivalent(with: repeated))
        await Task.yield()
        #expect(await peer.writes.isEmpty)
        let key = try shortcut(repeated: false)
        #expect(view.window.performKeyEquivalent(with: key))
        try await view.wait(for: "Stop receipt") { controller.outcome(for: main) != nil }
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["stop"])
        #expect(writes.first?.target == main.target)
        #expect(writes.first?.text == nil && writes.first?.attachments == nil)
        #expect(field.string == "Keep this question")
        #expect(draft.attachments.map(\.reference) == ["att_unsent"])
        #expect(draft.deliveryID == nil)
    }

    @Test func homeStopRejectsChildrenAndMissingOrReplacedTurns() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = ChatFixture.agent(turn: "replacement")
        let worker = ChatFixture.agent("reviewer")
        let old = ChatFixture.agent(turn: "previous")
        let starting = ChatFixture.agent(state: "starting", turn: nil)
        for (recipient, allowed) in [(worker, worker.target), (old, old.target), (main, nil),
                                     (main, old.target), (starting, starting.target)] {
            let current = recipient == starting ? starting : main
            let peer = ChatPeer(ChatFixture.projection([current, worker]))
            let host = NativeHostStore(home: home, transport: peer)
            let controller = ChatController()
            controller.bind(host: host)
            await host.refresh()
            try #require(controller.main == current)
            let view = HostedView(ChatQueueComposer(controller: controller, agent: recipient, canSend: true,
                                                   onDraftStateChanged: { _ in }, compact: true, stopTarget: allowed)
                .environment(host).environment(\.accessibilityEnabled, true), width: 396, height: 110)
            defer { view.close() }
            let row = try #require(editor(in: view)?.enclosingScrollView ?? view.views(NSTextView.self).first?.enclosingScrollView)
            let rect = row.convert(row.bounds, to: view.host)
            #expect(!view.widgetElements().contains { $0.id == "chat-stop" && $0.isEnabled })
            try view.click(trailingAction(in: view.host.bounds, below: rect))
            await Task.yield()
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func workerUsesOwnPreferenceAndRejectsAnEarlierTurn() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let worker = target("worker")
        let peer = ComposerPeer(target: worker, main: target())
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let agent = try #require(controller.agent(for: worker))
        try #require(controller.canSend(agent))
        let suite = UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        settings.set("steer", forKey: "busyFollowUp")
        let stale = NativeAgent(target: target("worker", turn: "old"), name: agent.name, role: agent.role,
                                provider: agent.provider, state: agent.state)
        let draft = controller.drafts.drafts(for: worker).draft
        draft.text = "Keep this"
        for recipient in [stale, agent, agent] {
            let view = HostedView(ChatQueueComposer(controller: controller, agent: recipient, canSend: true,
                                                    onDraftStateChanged: { _ in })
                .environment(host).defaultAppStorage(settings), width: 420, height: 110)
            defer { view.close() }
            let field = try #require(view.views(NSTextView.self).first {
                $0.accessibilityIdentifier() == "worker-composer"
            })
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            if recipient == stale {
                #expect(!draft.sending)
                #expect(draft.text == "Keep this")
                #expect(await peer.writes.isEmpty)
            } else {
                #expect(!draft.busy && !draft.hasContent)
                #expect(controller.transcript(for: agent).last?.localDelivery == .pending)
                try await view.wait(for: "worker request") {
                    controller.transcript(for: agent).last?.localDelivery == .accepted && field.string.isEmpty
                }
                settings.set("steer", forKey: BusyFollowUp.preferenceKey(for: worker))
                draft.text = "New direction"
            }
        }
        let writes = await peer.writes
        #expect(writes.map(\.mode) == ["queue", "steer"])
        #expect(writes.map(\.target) == [worker, worker])
        #expect(writes.map(\.text) == ["Keep this", "New direction"])
    }

    @Test func pendingHeaderHoldsAndDeletesOnlyItsOwnItem() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let queued = NativeQueueItem(id: "later@2", text: "Original", held: false, routed: false)
        let peer = ComposerPeer(target: target(), queue: [queued])
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let agent = try #require(controller.main)
        let drafts = controller.drafts.drafts(for: agent.target)
        drafts.draft.text = "Preserve this"
        var pressDelete: (() -> Void)?
        let button = HostedQueueButton { destructive, _, press in
            if destructive { pressDelete = press }
        }
        let view = HostedView(ComposerTranscript(controller: controller).buttonStyle(button)
            .environment(host), width: 530, height: 310)
        defer { view.close() }
        try await view.wait(for: "transcript draft") { editor(in: view)?.string == "Preserve this" }
        try view.click(CGPoint(x: 45, y: 15))
        try await view.wait(for: "pending messages") { drafts.expanded }
        #expect(await peer.writes.isEmpty)
        try view.click(CGPoint(x: 432, y: 42))
        try await view.wait(for: "held item in editor") { editor(in: view)?.string == "Original" }
        #expect(drafts.heldID == "held@3")
        let delete = try #require(pressDelete)
        delete()
        try await view.wait(for: "returned to draft") { editor(in: view)?.string == "Preserve this" }
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["hold", "delete"])
        #expect(writes.map(\.itemID) == ["later@2", "held@3"])
        #expect(writes.map(\.target) == [agent.target, agent.target])
        #expect(controller.main?.queue.isEmpty == true)
        #expect(!drafts.expanded)
    }

    @Test func twoPendingRowsSurviveRefreshHoldAndKeyboardSaveAtNarrowWidth() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = NativeQueueItem(id: "first@1", text: "First queued message", held: false, routed: false)
        let second = NativeQueueItem(id: "second@1", text: "Second queued message", held: false, routed: false)
        let peer = ComposerPeer(target: target(), queue: [first, second])
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let drafts = controller.drafts.drafts(for: target())
        drafts.draft.text = "Keep separately"
        var edits: [CGRect] = []
        var actions: [(rect: CGRect, press: () -> Void)] = []
        let button = HostedQueueButton { destructive, rect, press in
            if destructive { actions.append((rect, press)) } else { edits.append(rect) }
        }
        let view = HostedView(ComposerTranscript(controller: controller).buttonStyle(button)
            .environment(host), width: 366, height: 290)
        defer { view.close() }
        try await view.wait(for: "ordinary draft") { editor(in: view)?.string == "Keep separately" }
        #expect(edits.isEmpty && actions.isEmpty)
        try view.click(CGPoint(x: 45, y: 15))
        try await view.wait(for: "two edit and delete controls") {
            edits.count == 2 && actions.count == 2
        }
        let frames = edits.sorted { $0.midY < $1.midY }
        let deletes = actions.sorted { $0.rect.midY < $1.rect.midY }
        for (edit, delete) in zip(frames, deletes) {
            #expect(!edit.isEmpty && !delete.rect.isEmpty && edit.maxX <= delete.rect.minX)
            #expect(view.host.bounds.contains(edit) && view.host.bounds.contains(delete.rect))
        }
        let click = CGPoint(x: frames[0].midX, y: frames[0].midY)
        try view.click(click)
        try await view.wait(for: "first item held and focused") {
            guard let field = editor(in: view) else { return false }
            return field.string == first.text && view.window.firstResponder === field
        }
        let field = try #require(editor(in: view))
        field.setSelectedRange(NSRange(location: 0, length: 5))
        for _ in 0..<4 {
            await peer.announceRefresh()
            try await view.wait(for: "new cursor") { !host.isReady }
            #expect(controller.canDisplayQueue(target()))
            #expect(controller.canDisplayQueueManagement(target()))
            #expect(!controller.canManageQueue(target()))
            #expect(editor(in: view) === field)
            #expect(field.selectedRange() == NSRange(location: 0, length: 5))
            #expect(await peer.writes.map(\.op) == ["hold"])
            await peer.resumeRefresh()
            try await view.wait(for: "updated snapshot") { host.isReady }
            #expect(await peer.writes.map(\.op) == ["hold"])
            #expect(editor(in: view) === field && drafts.expanded)
            #expect(field.selectedRange() == NSRange(location: 0, length: 5))
        }
        field.insertText("Revised", replacementRange: field.selectedRange())
        await peer.announceRefresh()
        try await view.wait(for: "cursor changes before delete") { !host.isReady }
        deletes[1].press()
        try await view.wait(for: "pending queue validation") { drafts.managing }
        #expect(await peer.writes.map(\.op) == ["hold"])
        await peer.resumeRefresh()
        try await view.wait(for: "only the held item remains") {
            !drafts.managing && controller.main?.queue.count == 1 && editor(in: view)?.string == "Revised queued message"
        }
        #expect(drafts.heldID == "held@3")
        try #require(view.window.makeFirstResponder(field))
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "ordinary draft restored") { editor(in: view)?.string == "Keep separately" }
        let expectedTarget = target()
        let requests = await peer.writes
        #expect(requests.map(\.op) == ["hold", "delete", "edit"])
        #expect(requests.map(\.itemID) == [first.id, second.id, "held@3"])
        #expect(requests.allSatisfy { $0.target == expectedTarget })
        #expect(controller.main?.queue.first?.text == "Revised queued message")
        #expect(drafts.heldID == nil)
    }

    @Test func replacedQueueItemLeavesUnsentEditRecoverableAndCannotBecomeANewSend() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let held = NativeQueueItem(id: "later@4", text: "Original", held: true, routed: false)
        let peer = ComposerPeer(target: target(), queue: [held])
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let drafts = controller.drafts.drafts(for: target())
        drafts.draft.text = "Keep separately"
        drafts.beginEditing(held)
        let view = HostedView(ComposerTranscript(controller: controller).environment(host), width: 530, height: 310)
        defer { view.close() }
        try await view.wait(for: "editable held item") { editor(in: view)?.string == "Original" }
        let field = try #require(editor(in: view))
        field.insertText("Unsent change", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
        await peer.replaceHeldItem()
        await host.refresh()
        try await view.wait(for: "replacement projection") {
            controller.main?.queue.first?.id == "later@5" && editor(in: view)?.string == "Unsent change"
        }
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(!drafts.current.sending)
        #expect(await peer.writes.isEmpty)
        let recovered = shelf().drafts(for: target())
        #expect(recovered.heldID == held.id)
        #expect(recovered.current.text == "Unsent change")
        #expect(recovered.draft.text == "Keep separately")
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
        let held = NativeQueueItem(id: "second@4", text: "Write notes", held: true, routed: false, attachments: ["att_file"])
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
        try await view.wait(for: "refused skill") { controller.messages.last?.localDelivery == .failed }
        let row = try #require(controller.messages.last)
        #expect(row.deliveryDetail?.contains("changed") == true)
        #expect(!draft.hasContent)
        controller.editFailed(row, for: agent)
        let restored = controller.drafts.drafts(for: agent.target).draft
        #expect(restored.text == "Summarize the update")
        #expect(restored.attachments.map(\.reference) == [skill])
        #expect(!restored.unconfirmed)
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
        try await view.wait(for: "unconfirmed") { controller.messages.last?.localDelivery == .uncertain }
        #expect(!drafts.current.busy && drafts.current.text.isEmpty)
        await host.refresh()
        #expect(host.isReady)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(!drafts.current.sending)
        let stored = try #require(shelf().drafts(for: agent.target).deliveries.first)
        #expect(stored.text == "Unconfirmed request")
        #expect(stored.state == .uncertain)
        let requests = await peer.writes
        #expect(requests.count == 1)
        #expect(stored.id == requests.first?.id)
    }

}

// Capture the mounted destructive button's own action. The invisible
// test window remains inactive, so macOS ignores a destructive first click.
private struct HostedQueueButton: PrimitiveButtonStyle {
    let capture: (Bool, CGRect, @escaping () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration)
            .buttonStyle(.automatic)
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("queue")) }) { rect in
                capture(configuration.role == .destructive, rect, configuration.trigger)
            }
    }
}

private struct ComposerTranscript: View {
    @ObservedObject var controller: ChatController

    var body: some View {
        if let agent = controller.main {
            VStack(spacing: 0) {
                ChatPendingMessages(controller: controller, agent: agent)
                Spacer()
                ChatQueueComposer(controller: controller, agent: agent, canSend: true, onDraftStateChanged: { _ in })
            }
            .coordinateSpace(name: "queue")
        }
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
    private var refreshes: UInt64 = 0
    private var paused = false
    private var onChange: (@Sendable (NativeHostChange) -> Void)?
    private var cursor: UInt64 { UInt64(writes.count) + refreshes }
    private let main: NativeTarget?
    private let loseReply: Bool
    private let denySkill: Bool

    init(target: NativeTarget, main: NativeTarget? = nil, queue: [NativeQueueItem] = [],
         loseReply: Bool = false, denySkill: Bool = false) {
        self.target = target
        self.main = main
        self.queue = queue
        self.loseReply = loseReply
        self.denySkill = denySkill
    }

    func announceRefresh() {
        paused = true
        refreshes += 1
        onChange?(.changed(owner: target.ownerID, cursor: cursor))
    }

    func resumeRefresh() { paused = false }

    func replaceHeldItem() {
        queue = [NativeQueueItem(id: "later@5", text: "Original", held: true, routed: false)]
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        onChange = observe
        let input = try JSONDecoder().decode(Request.self, from: request)
        var reply: [String: Any] = ["v": 1, "id": id]
        if ["hello", "snapshot"].contains(input.op) {
            let deadline = ContinuousClock.now + .seconds(3)
            while paused && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let agent = NativeAgent(target: target, name: "Orchestrator", role: main == nil ? "orchestrator" : "worker",
                                    provider: "codex", state: "busy", queue: queue, canSteer: true)
            var agents = [agent]
            if let main {
                agents.append(NativeAgent(target: main, name: agent.name, role: "orchestrator",
                                          provider: agent.provider, state: "busy"))
            }
            var provider = NativeProviderInfo(id: "codex", state: "connected", models: ["fixture-model"])
            provider.account = "fixture"
            provider.version = "1"
            let snapshot = NativeHostSnapshot(ownerID: target.ownerID, homeID: main?.homeID ?? target.homeID,
                                              cursor: cursor, service: "foreground", readOnly: false,
                                              observedAtMs: 1, agents: agents, providers: [provider])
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
                if input.op == "delete" {
                    queue.remove(at: index)
                } else {
                    let held = input.op == "hold"
                    queue[index] = NativeQueueItem(id: held ? "held@3" : "updated", text: input.text ?? old.text,
                                                   held: held, routed: false, attachments: input.attachments ?? old.attachments)
                }
            }
            if input.op == "add_attachment" { reply["attachment_id"] = "att_fixture" }
            reply["type"] = "receipt"
            reply["status"] = "saved"
            reply["message"] = "Message saved."
            reply["cursor"] = cursor
        }
        return try JSONSerialization.data(withJSONObject: reply)
    }
}
