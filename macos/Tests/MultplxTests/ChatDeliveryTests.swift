import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor struct ChatDeliveryTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var home: URL { root.appending(path: "Workspace") }

    private func open(_ peer: DeliveryPeer) async -> ChatController {
        let chat = ChatController()
        chat.bind(host: NativeHostStore(home: home, transport: peer))
        await chat.refresh()
        return chat
    }

    private func wait(_ condition: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(4)
        while !(await condition()) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await condition())
    }

    @Test func rapidIdenticalSendsClearBeforeSuspendedReplyAndSurviveReservationRollback() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent()
        let worker = ChatFixture.agent("worker")
        let peer = DeliveryPeer([agent, worker], pause: true)
        let chat = await open(peer)
        let draft = chat.drafts.drafts(for: agent.target).draft
        draft.text = "Same"
        let start = ContinuousClock.now
        let first = try chat.enqueue("Same", attachments: [], target: agent.target, mode: "queue", from: draft)
        let elapsed = start.duration(to: .now)
        print("Chat local submission before host reply took \(elapsed)")
        #expect(elapsed < .milliseconds(50))
        #expect(!draft.busy && !draft.hasContent && !draft.unconfirmed)
        #expect(chat.messages.map(\.text) == ["Same"])
        #expect(chat.messages.first?.localDelivery == .pending)
        draft.text = "Same"
        let second = try chat.enqueue("Same", attachments: [], target: agent.target, mode: "queue", from: draft)
        draft.text = "Independent next input"
        let ids = chat.messages.map(\.id)
        try #require(ids.count == 2 && ids[0] != ids[1])
        try await wait { await peer.sends.count == 1 }
        #expect(chat.messages.map(\.localDelivery) == [.sending, .pending])
        #expect(chat.canSend(agent))
        #expect(!chat.canManageQueue(agent.target))
        try await chat.send("Independent", attachments: [], target: worker.target, mode: "queue")
        #expect(chat.transcript(for: worker).map(\.text) == ["Independent"])
        let restored = ChatDraftShelf()
        restored.bind(home: home)
        let local = restored.drafts(for: agent.target)
        #expect(local.deliveries.map(\.id) == ids)
        #expect(local.deliveries.map(\.state) == [.uncertain, .uncertain])
        #expect(local.draft.text == "Independent next input")
        await peer.release()
        try await first.value
        try await second.value
        #expect(await peer.sends.map(\.id) == [ids[0], chat.transcript(for: worker)[0].id, ids[1]])
        #expect(chat.messages.map(\.id) == ids)
        #expect(chat.messages.map(\.localDelivery) == [.accepted, .accepted])
        var queued = agent
        queued.queue = ids.map { NativeQueueItem(id: "token-" + $0, text: "Same", held: false,
                                                routed: false, clientMessageID: $0) }
        await peer.replace(queued)
        await chat.refresh()
        #expect(chat.messages.map(\.localDelivery) == [.queued, .queued])
        var reservation = queued
        reservation.queue.removeFirst()
        reservation.messages = [.init(id: ids[0], role: "user", text: "Same", status: "starting")]
        await peer.replace(reservation)
        await chat.refresh()
        #expect(chat.messages.map(\.id) == ids)
        queued.queue[0] = NativeQueueItem(id: "edited", text: "Edited", held: false,
                                         routed: false, clientMessageID: ids[0])
        await peer.replace(queued)
        await chat.refresh()
        #expect(chat.messages.map(\.text) == ["Edited", "Same"])
        #expect(chat.messages.map(\.id) == ids)
        var finished = agent
        finished.messages = ids.map { .init(id: $0, role: "user", text: "Same", status: "completed") }
        await peer.replace(finished)
        await chat.refresh()
        #expect(chat.messages.map(\.id) == ids)
        #expect(chat.messages.allSatisfy { $0.localDelivery == nil })
        #expect(chat.drafts.drafts(for: agent.target).deliveries.isEmpty)
        #expect(draft.text == "Independent next input")
    }

    @Test func mountedReturnKeepsOneFocusedEditorWhileTheHostIsSuspended() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent(state: "idle", turn: nil)
        let peer = DeliveryPeer([agent], pause: true)
        let host = NativeHostStore(home: home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await chat.refresh()
        let view = HostedView(ChatQueueComposer(controller: chat, agent: agent, canSend: true,
                                                 onDraftStateChanged: { _ in }).environment(host),
                              width: 460, height: 145)
        defer { view.close() }
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "chat-composer" }
        }
        try await view.wait(for: "composer") { editor() != nil }
        let field = try #require(editor())
        try #require(view.window.makeFirstResponder(field))
        for index in 1...2 {
            field.insertText("Again", replacementRange: NSRange(location: 0, length: 0))
            let start = ContinuousClock.now
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            let elapsed = start.duration(to: .now)
            print("Mounted composer Return took \(elapsed)")
            #expect(elapsed < .milliseconds(50))
            #expect(field.string.isEmpty && field.isEditable)
            #expect(chat.messages.count == index)
            #expect(chat.messages.last?.text == "Again")
            #expect(view.window.firstResponder === field)
        }
        field.insertText("Keep typing", replacementRange: NSRange(location: 0, length: 0))
        try await wait { await peer.sends.count == 1 }
        #expect(editor() === field && field.string == "Keep typing")
        await peer.release()
        try await view.wait(for: "two saved messages") {
            chat.messages.map(\.localDelivery) == [.accepted, .accepted]
        }
        #expect(view.window.firstResponder === field)
        #expect(field.string == "Keep typing")
        #expect(await peer.sends.map(\.text) == ["Again", "Again"])
    }

    @Test func turnChangeAllowsOnlyQueueAndNeverRetargetsSteer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent(canSteer: true)
        let peer = DeliveryPeer([agent], pause: true)
        let chat = await open(peer)
        let first = try chat.enqueue("One", attachments: [], target: agent.target, mode: "queue")
        let steer = try chat.enqueue("Focus on tests", attachments: [], target: agent.target, mode: "steer")
        let followUp = try chat.enqueue("Three", attachments: [], target: agent.target, mode: "queue")
        try await wait { await peer.sends.count == 1 }
        await peer.replace(ChatFixture.agent(turn: "next", canSteer: true))
        await peer.release()
        try await first.value
        await #expect(throws: NativeHostError.self) { try await steer.value }
        try await followUp.value
        #expect(await peer.sends.map(\.text) == ["One", "Three"])
        #expect(chat.messages.map(\.localDelivery) == [.accepted, .failed, .accepted])
    }

    @Test func laterAuthoritativeRowSettlesUncertaintyWithoutReplayingIdenticalContent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent], failure: "timeout")
        let chat = await open(peer)
        await #expect(throws: ChatFailure.self) { try await chat.send("Same", attachments: []) }
        let row = try #require(chat.messages.first)
        #expect(row.localDelivery == .uncertain)
        agent.messages = [.init(id: "other", role: "user", text: "Same", status: "sent")]
        await peer.replace(agent)
        await chat.refresh()
        #expect(chat.messages.map(\.id) == ["other", row.id])
        agent.messages.append(.init(id: row.id, role: "user", text: "Same", status: "sent"))
        await peer.replace(agent)
        await chat.refresh()
        chat.retry(row, for: agent)
        #expect(chat.messages.map(\.id) == ["other", row.id])
        #expect(chat.messages.allSatisfy { $0.localDelivery == nil })
        #expect(await peer.sends.count == 1)
    }

    @Test func uncertainRestartRequiresInspectionBeforeOneExplicitRetry() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent], failure: "timeout")
        let first = await open(peer)
        await #expect(throws: ChatFailure.self) { try await first.send("Unconfirmed", attachments: []) }
        let chat = await open(peer)
        let message = try #require(chat.messages.first)
        #expect(message.localDelivery == .uncertain)
        chat.retry(message, for: agent)
        chat.removeFailed(message, for: agent)
        chat.editFailed(message, for: agent)
        #expect(chat.messages == [message])
        await peer.inspect("unknown")
        chat.checkDelivery(message, for: agent)
        chat.checkDelivery(message, for: agent)
        #expect(chat.messages.first?.localDelivery == .checking)
        try await wait { chat.messages.first?.localDelivery == .uncertain }
        #expect(await peer.inspections == [message.id])
        await peer.inspect("not_saved")
        chat.checkDelivery(message, for: agent)
        try await wait { chat.messages.first?.localDelivery == .failed }
        let failed = try #require(chat.messages.first)
        chat.retry(failed, for: agent)
        chat.retry(failed, for: agent)
        try await wait { chat.messages.first?.localDelivery == .accepted }
        #expect(chat.messages.count == 1)
        #expect(chat.messages.first?.id != failed.id)
        #expect(await peer.inspections == [message.id, message.id])
        #expect(await peer.sends.map(\.text) == ["Unconfirmed", "Unconfirmed"])
        #expect(await Set(peer.sends.map(\.id)).count == 2)
        await peer.inspect("removed")
        chat.checkDelivery(try #require(chat.messages.first), for: agent)
        try await wait { chat.messages.isEmpty }
    }

    @Test func failedAttachmentCanMoveBackToEditorWithoutReplacingNewInputOrBeRemoved() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent], failure: "invalid_state")
        let chat = await open(peer)
        let local = chat.drafts.drafts(for: agent.target)
        let store = ChatAttachmentStore(home: home)
        let input = root.appending(path: "note.txt")
        try Data("draft".utf8).write(to: input)
        let file = try store.importAttachment(.file(input))
        local.draft.attachments = [file]
        let task = try chat.enqueue("", attachments: [file], target: agent.target, mode: "queue", from: local.draft)
        local.draft.text = "Next"
        await #expect(throws: NativeHostError.self) { try await task.value }
        let failed = try #require(chat.messages.first)
        #expect(failed.attachments == [file] && failed.localDelivery == .failed)
        #expect(store.validated(file))
        let reopened = await open(peer)
        let recovered = reopened.drafts.drafts(for: agent.target)
        #expect(reopened.messages.first?.attachments == [file])
        reopened.editFailed(failed, for: agent)
        #expect(reopened.messages.isEmpty)
        #expect(recovered.draft.attachments == [file] && recovered.alternates.first?.text == "Next")
        await peer.refuse("invalid_state")
        let retry = try reopened.enqueue("", attachments: [file], target: agent.target, mode: "queue",
                                         from: recovered.draft)
        await #expect(throws: NativeHostError.self) { try await retry.value }
        reopened.removeFailed(try #require(reopened.messages.first), for: agent)
        #expect(reopened.messages.isEmpty)
        try await wait { !store.validated(file) }
        #expect(try Data(contentsOf: input) == Data("draft".utf8))
    }

    @Test func completedFollowUpCarriesOnlyProvenDraftAndDoesNotAutomaticallyForwardSecondSend() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let worker = ChatFixture.agent("worker", state: "completed", turn: nil)
        let peer = DeliveryPeer([worker, ChatFixture.agent()], pause: true)
        let chat = await open(peer)
        let original = chat.drafts.drafts(for: worker.target)
        let editor = original.draft
        let store = ChatAttachmentStore(home: home)
        let input = root.appending(path: "file.txt")
        try Data("follow-up".utf8).write(to: input)
        let file = try store.importAttachment(.file(input))
        editor.attachments = [file]
        editor.text = "Start another review"
        let first = try chat.enqueue(editor.text, attachments: [file], target: worker.target,
                                     mode: "queue", from: editor)
        try await wait { await peer.sends.count == 1 }
        let id = try #require(await peer.sends.first?.id)
        editor.text = "Before receipt"
        let second = try chat.enqueue(editor.text, attachments: [], target: worker.target,
                                      mode: "queue", from: editor)
        editor.text = "Keep this draft"
        var current = ChatFixture.agent("worker", revision: worker.target.revision + 1)
        current.followUpMessageID = id
        current.messages = [.init(id: id, role: "user", text: "Start another review", status: "completed")]
        await peer.replace(current)
        await peer.release()
        try await first.value
        await #expect(throws: NativeHostError.self) { try await second.value }
        let next = chat.drafts.drafts(for: current.target)
        #expect(next === original && next.draft === editor && editor.text == "Keep this draft")
        #expect(chat.displayedAgent(for: worker.target) == current)
        #expect(chat.transcript(for: current).map(\.text) == ["Start another review", "Before receipt"])
        #expect(next.deliveries.map(\.state) == [.failed])
        #expect(await peer.sends.count == 1)
        try await wait { !store.validated(file) }
        let restored = await open(peer)
        let recovered = restored.drafts.drafts(for: current.target)
        #expect(recovered.draft.text == "Keep this draft")
        #expect(recovered.deliveries.first?.text == "Before receipt")
        #expect(!restored.drafts.drafts(for: worker.target).draft.hasContent)
    }

    @Test(arguments: [false, true])
    func restartRequiresRevisionBoundProofToAdoptAnEarlierDraft(proven: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let worker = ChatFixture.agent("worker", state: "completed", turn: nil)
        let id = UUID().uuidString
        do {
            let shelf = ChatDraftShelf()
            shelf.bind(home: home)
            let old = shelf.drafts(for: worker.target)
            try old.stage(ChatDelivery(id: id, text: "Reopen", attachments: [], timestamp: .now,
                                       state: .uncertain), from: nil, replacing: nil)
            old.draft.text = "Typed while waiting"
            ChatDrafts.flushPendingWrites()
        }
        var next = ChatFixture.agent("worker", revision: worker.target.revision + 1)
        next.messages = [.init(id: id, role: "user", text: "Reopen", status: "sent")]
        next.followUpMessageID = proven ? id : "another-submission"
        let peer = DeliveryPeer([next, ChatFixture.agent()])
        let restored = await open(peer)
        let current = restored.drafts.drafts(for: next.target)
        #expect(current.draft.text == (proven ? "Typed while waiting" : ""))
        #expect(restored.isCurrentFollowUp(from: worker.target, to: next.target) == proven)
        #expect(restored.drafts.previousDrafts(for: next.target)?.draft.text == (proven ? nil : "Typed while waiting"))
        let old = restored.drafts.drafts(for: worker.target)
        #expect(old.draft.text == (proven ? "" : "Typed while waiting"))
        #expect(await peer.sends.isEmpty)
    }

    @Test(arguments: [false, true])
    func lostAttachmentReceiptRequiresInspectionBeforeRetryOrRemoval(retry: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent])
        let chat = await open(peer)
        let local = chat.drafts.drafts(for: agent.target)
        let store = ChatAttachmentStore(home: home)
        let input = root.appending(path: "file.txt")
        try Data("draft".utf8).write(to: input)
        let file = try store.importAttachment(.file(input))
        await peer.loseAttachmentReceipt()
        let send = try chat.enqueue("Read", attachments: [file], target: agent.target, mode: "queue")
        await #expect(throws: ChatFailure.self) { try await send.value }
        let row = try #require(chat.messages.first)
        #expect(row.localDelivery == .uncertain)
        #expect(await peer.registrations == ["chat-add-" + row.id + "-0"])
        chat.retry(row, for: agent)
        chat.removeFailed(row, for: agent)
        #expect(store.validated(file))
        #expect(await peer.sends.isEmpty)
        await peer.replace(ChatFixture.agent(turn: "changed"))
        await peer.inspect("not_saved")
        chat.checkDelivery(row, for: agent)
        try await wait { local.deliveries.first?.state == .failed }
        #expect(await peer.inspections == [row.id])
        let current = try #require(chat.main)
        if retry {
            chat.retry(row, for: current)
            try await wait { local.deliveries.first?.state == .accepted }
            let newID = try #require(chat.messages.first?.id)
            #expect(await peer.registrations == ["chat-add-" + row.id + "-0", "chat-add-" + newID + "-0"])
            #expect(await peer.sends.map(\.id) == [newID])
        } else {
            chat.removeFailed(row, for: current)
            try await wait { !store.validated(file) }
            #expect(await peer.sends.isEmpty)
        }
    }

    @Test func heldEditLosingAddReceiptKeepsInputUntilInspected() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ChatFixture.agent()
        let held = NativeQueueItem(id: "held", text: "Review", held: true, routed: false)
        agent.queue = [held]
        let peer = DeliveryPeer([agent])
        let chat = await open(peer)
        let local = chat.drafts.drafts(for: agent.target)
        local.beginEditing(held)
        let editor = local.current
        let input = root.appending(path: "file.txt")
        try Data("draft".utf8).write(to: input)
        let file = try ChatAttachmentStore(home: home).importAttachment(.file(input))
        editor.attachments = [file]
        let id = UUID().uuidString
        editor.deliveryID = id
        await peer.loseAttachmentReceipt()
        await #expect(throws: ChatFailure.self) {
            try await chat.edit(held, target: agent.target, text: "Review", attachments: [file], id: id)
        }
        #expect(await peer.registrations == ["chat-edit-" + id + "-0"])
        await peer.inspect("not_saved")
        chat.checkDraftDelivery(editor, for: agent.target)
        try await wait { !editor.busy }
        #expect(await peer.editInspections == [id])
        #expect(local.edit === editor && !editor.unconfirmed && editor.attachments == [file])
        #expect(await peer.sends.isEmpty)
    }

    @Test(arguments: [true, false])
    func overtakenStopUsesOnlyCapturedTurnAndNeverRetries(_ staleAtOwner: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = ChatFixture.agent()
        let peer = OvertakenStopPeer(main, stale: staleAtOwner)
        let chat = ChatController()
        chat.bind(host: NativeHostStore(home: home, transport: peer))
        await chat.refresh()
        try #require(chat.hasLiveSnapshot && !chat.isReady)
        #expect(chat.canDisplayStop(main.target) && !chat.canManageQueue(main.target))
        if staleAtOwner {
            await #expect(throws: NativeHostError.self) { try await chat.stop(main.target) }
            #expect(chat.main?.target.turnID == "replacement")
            #expect(!chat.canDisplayStop(main.target))
            await #expect(throws: NativeHostError.self) { try await chat.stop(main.target) }
        } else {
            try await chat.stop(main.target)
            #expect(chat.outcome(for: main) == "Saved")
        }
        #expect(await peer.projections >= 3)
        #expect(await peer.requests == [main.target])
        await peer.finish()
        await chat.refresh()
        #expect(await peer.requests == [main.target])
    }

    @Test(arguments: [true, false])
    func mountedStopStaysEnabledDuringStreamButChecksCapturedTurn(_ replaced: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = ChatFixture.agent()
        let peer = StreamStopPeer(main)
        let host = NativeHostStore(home: home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await chat.refresh()
        let view = HostedView(LiveControls(chat: chat).environment(\.accessibilityEnabled, true),
                              width: 780, height: 120)
        defer { view.close() }
        func enabled() -> Bool {
            view.widgetElements().contains { $0.id == "chat-stop" && $0.isEnabled }
        }
        try await view.wait(for: "initial Stop") { enabled() }
        await peer.advance(to: replaced ? ChatFixture.agent(turn: "next") : main)
        try await wait { await peer.suspended }
        #expect(chat.hasLiveSnapshot && !chat.isReady)
        #expect(chat.canDisplayStop(main.target) && !chat.canManageQueue(main.target))
        #expect(enabled())
        try await view.pressWidget("Stop turn")
        try await view.wait(for: "Stop pending validation") {
            view.hasSessionLabel("Stopping turn…")
        }
        #expect(await peer.writes.isEmpty)
        await peer.release()
        try await view.wait(for: "Stop validation finished") {
            chat.isReady && !view.hasSessionLabel("Stopping turn…")
        }
        let commands = await peer.writes
        #expect(commands.map(\.op) == (replaced ? [] : ["stop"]))
        #expect(commands.map(\.target) == (replaced ? [] : [main.target]))
    }

    @Test func mountedStopRebindsWithoutOldPendingFailureOrOutcome() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = ChatFixture.agent()
        let initial = ChatFixture.projection([original])
        let peer = DelayedStopPeer(initial)
        let host = NativeHostStore(home: home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await chat.refresh()
        let target = NativeTarget(homeID: "main", ownerID: "new-owner", epoch: 2, conversationID: "main",
                                  taskID: "main", attemptID: "a", generation: 3, revision: 2, executionID: "exec",
                                  sessionID: "main-session", turnID: "turn")
        let next = NativeAgent(target: target, name: original.name, role: original.role,
                               provider: original.provider, state: original.state)
        let rotated = NativeHostSnapshot(ownerID: target.ownerID, homeID: "main", cursor: 3, service: "foreground",
                                         readOnly: false, observedAtMs: 25, agents: [next], providers: initial.providers)
        let local = chat.drafts.drafts(for: original.target)
        local.draft.text = "Keep me"
        let view = HostedView(LiveControls(chat: chat).environment(\.accessibilityEnabled, true),
                              width: 780, height: 120)
        defer { view.close() }
        try await view.pressWidget("Stop turn")
        try await wait { await peer.isWaiting }
        try await view.wait(for: "original Stop in flight") {
            view.hasSessionLabel("Stopping turn…")
        }
        await peer.chat.restart(with: rotated)
        await chat.refresh()
        await chat.refresh()
        try #require(chat.displayedAgent(for: original.target) == next)
        #expect(chat.canManageQueue(next.target))
        #expect(chat.drafts.drafts(for: next.target).draft === local.draft)
        try await view.wait(for: "replacement Stop available") {
            let elements = view.widgetElements()
            return elements.contains { $0.id == "chat-stop" && $0.isEnabled }
                && !view.hasSessionLabel("Stopping turn…")
        }
        try await view.pressWidget("Stop turn")
        try await wait { chat.outcome(for: next) == "Saved" }
        await peer.release()
        try await wait { await peer.returned }
        try await view.wait(for: "only current Stop result") {
            view.hasSessionLabel("Saved")
        }
        #expect(chat.outcome(for: original) == nil)
        #expect(chat.outcome(for: next) == "Saved")
        #expect(!view.widgetElements().contains { $0.id == "chat-check-delivery" })
        #expect(local.draft.text == "Keep me")
        #expect(await peer.chat.writes.map(\.target) == [original.target, target])
    }

    @Test func editReceiptCoversImmediateClippingWithoutChangingAnotherConversation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var main = ChatFixture.agent()
        let other = ChatFixture.agent("other")
        let id = UUID().uuidString
        let held = NativeQueueItem(id: "token", text: "Previous", held: true, routed: false,
                                   clientMessageID: id, attachments: ["before"])
        main.queue = [held]
        let peer = ChatPeer(ChatFixture.projection([main, other]))
        let chat = ChatController()
        chat.bind(host: NativeHostStore(home: home, transport: peer))
        await chat.refresh()
        let draft = chat.drafts.drafts(for: main.target)
        let unrelated = chat.drafts.drafts(for: other.target)
        let record = ChatDelivery(id: id, text: held.text, attachments: [.init(reference: "before")],
                                  timestamp: .now, state: .queued)
        try draft.stage(record, from: nil, replacing: nil)
        try unrelated.stage(record, from: nil, replacing: nil)
        main.queue = []
        main.historyTruncated = true
        await peer.afterWrite(ChatFixture.projection([main, other]))
        try await chat.edit(held, target: main.target, text: "Updated", attachments: [.init(reference: "after")])
        #expect(chat.messages.first?.text == "Updated")
        #expect(chat.messages.first?.attachments.first?.reference == "after")
        #expect(unrelated.deliveries == [record])
        ChatDrafts.flushPendingWrites()
    }

    @Test func clippedEditedQueueKeepsCurrentFilesUntilPositiveSettlement() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ChatFixture.agent()
        let other = ChatFixture.agent("other")
        let peer = DeliveryPeer([agent, other])
        let chat = await open(peer)
        try await chat.send("Original", attachments: [ChatAttachment(reference: "old-file")])
        let id = try #require(chat.messages.first?.id)
        agent.queue = [.init(id: "item-v2", text: "Revised", held: false, routed: false,
                             clientMessageID: id, attachments: ["new-file"])]
        await peer.replace(agent)
        await chat.refresh()
        #expect(chat.transcript(for: other).isEmpty)
        let local = chat.drafts.drafts(for: agent.target)
        #expect(local.deliveries.first?.text == "Revised")
        #expect(local.deliveries.first?.attachments.first?.reference == "new-file")
        agent.queue = []
        agent.messages = [.init(id: id, role: "user", text: "Final", status: "starting",
                                attachments: ["final-file"])]
        await peer.replace(agent)
        await chat.refresh()
        agent.messages = [.init(id: id, role: "user", text: "Final", status: "sent",
                                attachments: ["final-file"])]
        await peer.replace(agent)
        await chat.refresh()
        #expect(local.deliveries.first?.state == .accepted)
        #expect(chat.messages.map(\.id) == [id])
        agent.messages = []
        agent.historyTruncated = true
        await peer.replace(agent)
        await chat.refresh()
        ChatDrafts.flushPendingWrites()
        let reopened = await open(peer)
        let row = try #require(reopened.messages.first)
        #expect(row.id == id && row.text == "Final")
        #expect(row.attachments.map(\.reference) == ["final-file"])
        for state: String? in [nil, "active", "uncertain"] {
            await peer.inspect("saved", state: state)
            reopened.checkDelivery(row, for: agent)
            let expected: ChatDeliveryState = state == "uncertain" ? .uncertain : .accepted
            try await wait { reopened.messages.first?.localDelivery == expected }
            #expect(reopened.messages.first?.text == "Final")
            #expect(reopened.messages.first?.attachments.first?.reference == "final-file")
            if state == "uncertain" {
                #expect(reopened.messages.first?.deliveryDetail == "Message saved. Delivery remains unconfirmed.")
            }
        }
        await peer.inspect("saved", state: "settled")
        reopened.checkDelivery(row, for: agent)
        try await wait { reopened.messages.isEmpty }
        ChatDrafts.flushPendingWrites()
        let final = await open(peer)
        #expect(final.messages.isEmpty)
        #expect(await peer.sends.map(\.id) == [id])
    }

    @Test(arguments: ["idle", "completed", "failed"])
    func closedAncestorPreventsNewWorkAndKeepsDraft(_ state: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let main = ChatFixture.agent()
        var child = ChatFixture.agent("child", state: state, turn: nil)
        let peer = DeliveryPeer([child, main])
        let chat = await open(peer)
        let draft = chat.drafts.drafts(for: child.target).draft
        draft.text = "Retain this"
        let old = child
        child.reportingBlocker = "This parent is closed."
        await peer.replace(child)
        await chat.refresh()
        #expect(!chat.canSend(old) && !chat.canSend(child))
        #expect(chat.canManageQueue(child.target) && chat.showsComposer(for: child))
        #expect(chat.canSend(main))
        #expect(throws: NativeHostError.self) {
            _ = try chat.enqueue(draft.text, attachments: [], target: child.target, mode: "queue", from: draft)
        }
        child.paused = true
        await peer.replace(child)
        await chat.refresh()
        #expect(!child.canResumeQueue && AgentResume(child.target, in: chat.snapshot) == nil)
        #expect(draft.text == "Retain this")
        #expect(await peer.sends.isEmpty)
        let view = HostedView(ChatSessionControls(controller: chat, agent: child, writable: true)
            .environment(\.accessibilityEnabled, true), width: 620, height: 110)
        defer { view.close() }
        try await view.wait(for: "closed ancestor reason") {
            view.widgetElements().contains { $0.value == "This parent is closed." || $0.label == "This parent is closed." }
        }
    }

    @Test func privateStorageFailureBlocksEveryHostEffect() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent])
        let chat = await open(peer)
        let local = chat.drafts.drafts(for: agent.target)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: root.appending(path: "Drafts").path)
        local.draft.text = "Retain locally"
        let task = try chat.enqueue(local.draft.text, attachments: [], target: agent.target,
                                    mode: "queue", from: local.draft)
        await #expect(throws: ChatFailure.self) { try await task.value }
        #expect(chat.messages.first?.localDelivery == .failed)
        #expect(chat.messages.first?.text == "Retain locally")
        #expect(await peer.sends.isEmpty)
    }
}

actor DeliveryPeer: NativeHostTransport {
    struct Write: Decodable, Sendable {
        let id, op: String
        let requestID, text: String?
        enum CodingKeys: String, CodingKey { case id, op, requestID = "request_id", text }
    }

    private var agents: [NativeAgent]
    private var paused: Bool
    private var failure: String?
    private var inspection = "saved"
    private var submissionState: String?
    private var cursor: UInt64 = 1
    private(set) var sends: [Write] = []
    private(set) var inspections: [String] = []
    private(set) var editInspections: [String] = []
    private(set) var registrations: [String] = []
    private var loseAdd = false
    func loseAttachmentReceipt() { loseAdd = true }

    init(_ agents: [NativeAgent], pause: Bool = false, failure: String? = nil) {
        self.agents = agents
        paused = pause
        self.failure = failure
    }

    func release() { paused = false }
    func replace(_ main: NativeAgent) { agents[0] = main }
    func inspect(_ status: String, state: String? = nil) {
        inspection = status
        submissionState = state
    }
    func refuse(_ code: String) { failure = code }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let write = try JSONDecoder().decode(Write.self, from: request)
        cursor += 1
        var reply: [String: Any] = ["v": 1, "type": "receipt", "id": id, "cursor": cursor,
                                    "status": "saved", "message": "Saved"]
        switch write.op {
        case "hello", "snapshot":
            var snapshot = ChatFixture.projection(agents)
            snapshot = NativeHostSnapshot(ownerID: snapshot.ownerID, homeID: snapshot.homeID,
                                          cursor: cursor, service: snapshot.service, readOnly: false,
                                          observedAtMs: cursor, agents: agents, providers: snapshot.providers)
            reply["type"] = "snapshot"
            reply["snapshot"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
        case "add_attachment":
            registrations.append(write.id)
            if loseAdd {
                loseAdd = false
                throw NativeHostError.timedOut
            }
            reply["attachment_id"] = "reference"
        case "remove_attachment": break
        case "send":
            sends.append(write)
            if sends.count == 1 {
                let deadline = ContinuousClock.now + .seconds(5)
                while paused && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            }
            if let failure {
                self.failure = nil
                if failure == "timeout" { throw NativeHostError.timedOut }
                reply["type"] = "error"
                reply["code"] = failure
            }
        case "inspect_edit":
            editInspections.append(try #require(write.requestID))
            reply["status"] = inspection
        case "inspect_send":
            inspections.append(try #require(write.requestID))
            reply["status"] = inspection
            reply["submission_state"] = submissionState
        default:
            throw NativeHostError.invalidFrame
        }
        return try JSONSerialization.data(withJSONObject: reply)
    }
}

private extension HostedView {
    // Selectable SwiftUI text can expose only its value, without its identifier.
    func hasSessionLabel(_ expected: String) -> Bool {
        displayedText(expected) != nil || widgetElements().contains {
            $0.label == expected || $0.value == expected
        }
    }
}

private struct LiveControls: View {
    @ObservedObject var chat: ChatController
    var body: some View {
        if let agent = chat.main {
            VStack(spacing: 0) {
                ChatSessionControls(controller: chat, agent: agent, writable: true)
                ChatQueueComposer(controller: chat, agent: agent, canSend: chat.canDisplaySend(agent),
                                  onDraftStateChanged: { _ in })
            }
        }
    }
}

private actor DelayedStopPeer: NativeHostTransport {
    let chat: ChatPeer
    private(set) var isWaiting = false
    private(set) var returned = false
    private var released = false
    init(_ initial: NativeHostSnapshot) { chat = ChatPeer(initial) }
    func release() { released = true }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let reply = try await chat.exchange(request, id: id, observe: observe)
        if let command = try? JSONDecoder().decode(ChatPeer.Write.self, from: request),
           command.op == "stop", command.target.epoch == 1 {
            isWaiting = true
            let deadline = ContinuousClock.now + .seconds(8)
            while !released && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            returned = true
            throw NativeHostError.disconnected
        }
        return reply
    }
}

private actor StreamStopPeer: NativeHostTransport {
    private var chat: ChatPeer
    private var signal: (@Sendable (NativeHostChange) -> Void)?
    private var holding = false
    private(set) var suspended = false
    var writes: [ChatPeer.Write] { get async { await chat.writes } }
    init(_ agent: NativeAgent) { chat = ChatPeer(ChatFixture.projection([agent])) }

    func advance(to agent: NativeAgent) {
        let original = ChatFixture.projection([agent])
        chat = ChatPeer(NativeHostSnapshot(ownerID: original.ownerID, homeID: original.homeID,
                                          cursor: 3, service: original.service, readOnly: false,
                                          observedAtMs: 24, agents: [agent], providers: original.providers))
        holding = true
        signal?(.changed(owner: original.ownerID, cursor: 3))
    }

    func release() { holding = false }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Header: Decodable { let op: String }
        signal = observe
        if try JSONDecoder().decode(Header.self, from: request).op == "snapshot", holding {
            suspended = true
            let deadline = ContinuousClock.now + .seconds(8)
            while holding && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        return try await chat.exchange(request, id: id, observe: observe)
    }
}

/// Every read is already behind by the time its reply reaches the client.
/// The server can also retire the turn after the final preflight snapshot.
private actor OvertakenStopPeer: NativeHostTransport {
    private var agent: NativeAgent
    private let stale: Bool
    private var streaming = true
    private(set) var projections: UInt64 = 0
    private(set) var requests: [NativeTarget] = []

    init(_ agent: NativeAgent, stale: Bool) {
        self.agent = agent
        self.stale = stale
    }
    func finish() { streaming = false }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Header: Decodable { let op: String }
        switch try JSONDecoder().decode(Header.self, from: request).op {
        case "hello", "snapshot":
            projections += 1
            let snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "main", cursor: projections,
                                              service: "foreground", readOnly: false, observedAtMs: projections,
                                              agents: [agent], providers: ChatFixture.projection([]).providers)
            if streaming && projections < 30 {
                observe(.changed(owner: "owner", cursor: projections + 1))
                try await Task.sleep(for: .milliseconds(10))
            }
            let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "snapshot", "id": id, "snapshot": body
            ])
        case "stop":
            let target = try JSONDecoder().decode(NativeTargetPayload.self, from: request).target
            requests.append(target)
            if stale { agent = ChatFixture.agent(turn: "replacement") }
            if target != agent.target {
                return try JSONSerialization.data(withJSONObject: [
                    "v": 1, "type": "error", "id": id, "code": "stale_target", "message": "Turn changed"
                ])
            }
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "receipt", "id": id, "cursor": projections + 1,
                "status": "saved", "message": "Saved"
            ])
        default: throw NativeHostError.invalidFrame
        }
    }
}
