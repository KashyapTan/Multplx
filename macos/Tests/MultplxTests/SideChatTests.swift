import Foundation
import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@Suite @MainActor struct SideChatTests {
    private func side(_ id: String, parent: NativeAgent, state: String = "idle",
                      paused: Bool = false) -> NativeAgent {
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: id,
                                  taskID: "side_chat", attemptID: "a", generation: 1, revision: 1,
                                  executionID: "exec-" + id, sessionID: "session-" + id,
                                  turnID: state == "busy" ? "turn-" + id : nil)
        var agent = NativeAgent(target: target, name: "Question", role: "side_chat", provider: parent.provider,
                                state: state, parentID: parent.id, paused: paused)
        agent.messages = [NativeMessage(id: "answer", role: "assistant", text: "One\nTwo", status: "completed")]
        return agent
    }

    @Test(arguments: [false, true])
    func editingASideQueueItemTakesEscapeBeforePanelDismissal(docked: Bool) async throws {
        let main = ChatFixture.agent()
        var active = side("side-edit", parent: main)
        let held = NativeQueueItem(id: "later@4", text: "Queued", held: true, routed: false)
        active.queue = [held]
        var snapshot = ChatFixture.projection([main])
        snapshot.sideChats = [active]
        let (chat, peer) = try await ChatFixture.open(snapshot)
        let host = try #require(chat.host)
        let drafts = chat.drafts.drafts(for: active.target)
        drafts.draft.text = "Keep this follow-up"
        drafts.beginEditing(held)
        var closes = 0
        let close = { closes += 1 }
        let view = HostedView(ZStack {
            if !docked { AstraModalBackdrop(close: close) }
            ChatQueueComposer(controller: chat, agent: active, canSend: true,
                              onDraftStateChanged: { _ in }, dismissDockedSideChat: docked ? close : nil)
        }.environment(host), width: 408, height: 280)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        func focused(_ text: String) -> Bool {
            let field = view.window.firstResponder as? NSTextView
            return field?.accessibilityIdentifier() == "side-chat-composer" && field?.string == text
        }
        try await view.wait(for: "held side edit") { focused(held.text) }
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        try #require(AstraModalMonitor.route(escape))
        try await view.wait(for: "follow-up draft restored") { focused("Keep this follow-up") }
        #expect(closes == 0)
        try #require(AstraModalMonitor.route(escape))
        #expect(closes == 1)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["cancel_edit"])
        #expect(writes.map(\.target) == [active.target])
    }

    @Test func askingAboutBusyWorkerStartsOnceAndTargetsOnlySideAfterward() async throws {
        let parent = ChatFixture.agent("writer")
        let before = ChatFixture.projection([ChatFixture.agent(), parent])
        let (chat, peer) = try await ChatFixture.open(before)
        let main = chat.drafts.drafts(for: parent.target).draft
        main.text = "Keep this draft"
        let source = SideChats.Source(parent.target, in: before)
        let state = chat.sideChats
        state.open(parent.target, in: before, selection: "A\nB")
        let draft = try #require(state.drafts[source]?.first)
        #expect(draft.message.text == "> A\n> B\n\n")
        draft.message.text += "Why?"
        #expect(await peer.writes.isEmpty)

        let active = side(draft.conversationID, parent: parent)
        var after = ChatFixture.projection(before.agents, cursor: 3)
        after.sideChats = [active]
        await peer.afterWrite(after)
        await state.start(draft, for: source, parent: parent.target, chat: chat)
        #expect(state.drafts[source]?.isEmpty == true)
        #expect(state.selected[source] == active.id)
        #expect(chat.snapshot?.agents == before.agents)
        #expect(chat.main == before.main)
        #expect(main.text == "Keep this draft")
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["start_side_chat"])
        #expect(writes.first?.target == parent.target)
        #expect(writes.first?.id == draft.id)
        #expect(writes.first?.text == "> A\n> B\n\nWhy?")
        #expect(writes.first?.mode == nil)
        #expect(writes.first?.chatReferenceIDs == nil)

        state.new(for: source)
        state.open(parent.target, in: after, selection: nil)
        #expect(state.selected[source] == active.id)
        #expect(state.drafts[source]?.isEmpty == true)
        let followUp = chat.drafts.drafts(for: active.target).draft
        followUp.text = "And this?"
        try await chat.enqueue(followUp.text, attachments: [], target: active.target,
                               mode: "queue", from: followUp).value
        #expect(await peer.writes.map(\.target) == [parent.target, active.target])
        #expect(await peer.writes.last?.op == "send")
        #expect(main.text == "Keep this draft")
        let answer = try #require(chat.transcript(for: active).first)
        let view = HostedView(MessageComposer(placeholder: "Message", editorID: "worker-composer",
                                              retainedDraft: main) { _, _ in
            Issue.record("Adding a side reply sent the draft")
        }, width: 600, height: 155)
        defer { view.close() }
        let editor = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "worker-composer" })
        try state.add(answer, from: active.target, to: parent.target, source: source, chat: chat)
        #expect(main.text == "Keep this draft\n\n> One\n> Two\n\n")
        let withQuote = main.text
        try await view.wait(for: "side reply in parent editor") { editor.string == withQuote }
        try #require(view.window.makeFirstResponder(editor))
        // The detached test window has no application Edit menu. Use its
        // actual responder actions instead of calling UndoManager directly.
        for redo in [false, true] {
            let action = NSSelectorFromString(redo ? "redo:" : "undo:")
            let item = NSMenuItem(title: redo ? "Redo" : "Undo", action: action, keyEquivalent: "z")
            try #require(editor.validateUserInterfaceItem(item))
            #expect(view.window.firstResponder?.tryToPerform(action, with: item) == true)
            #expect(main.text == (redo ? withQuote : "Keep this draft"))
        }
        #expect(main.chatReferences.isEmpty && main.attachments.isEmpty)
        #expect(await peer.writes.count == 2)
    }

    @Test func consecutiveRepliesAddOnlyMissingLineBreaksToTheOriginalDraft() async throws {
        let parent = ChatFixture.agent()
        let first = side("side-one", parent: parent)
        var second = side("side-two", parent: parent)
        second.messages = [NativeMessage(id: "answer", role: "assistant",
                                         text: "Three\r\n\r\n  Four", status: "completed")]
        var snapshot = ChatFixture.projection([parent])
        snapshot.sideChats = [first, second]
        let (chat, peer) = try await ChatFixture.open(snapshot)
        let source = SideChats.Source(parent.target, in: snapshot)
        let main = chat.drafts.drafts(for: parent.target).draft
        let one = try #require(chat.transcript(for: first).first)
        let two = try #require(chat.transcript(for: second).first)

        for (original, separator) in [
            ("", ""), ("Notes", "\n\n"), ("Notes\n", "\n"), ("Notes\n\n", ""),
            ("Notes\n\n\n\n", ""), ("Notes\r\n", "\r\n"), ("Notes\r\n\r\n", ""),
            ("Notes\r\n\n", ""), (" \t ", "\n\n"), ("  Notes\n\tKeep indentation  ", "\n\n"), ("Notes  \n", "\n")
        ] {
            main.text = original
            chat.sideChats.select(first.id, for: source)
            try chat.sideChats.add(one, from: first.target, to: parent.target, source: source, chat: chat)
            let expected = original + separator + "> One\n> Two\n\n"
            #expect(main.text == expected)

            chat.sideChats.select(second.id, for: source)
            try chat.sideChats.add(two, from: second.target, to: parent.target, source: source, chat: chat)
            #expect(main.text == expected + "> Three\n> \n>   Four\n\n")
        }
        #expect(main.attachments.isEmpty && !main.hasReferences)
        #expect(await peer.writes.isEmpty)
    }

    @Test func draftHistoryAndDelayedActionsStayWithTheirSource() async throws {
        let parent = ChatFixture.agent()
        let other = ChatFixture.agent("writer")
        let first = side("side-1", parent: parent)
        let second = side("side-2", parent: parent)
        var snapshot = ChatFixture.projection([parent, other])
        snapshot.sideChats = [first, second, side("side-3", parent: other)]
        let (chat, peer) = try await ChatFixture.open(snapshot)
        let state = chat.sideChats
        let source = SideChats.Source(parent.target, in: snapshot)
        #expect(source.history(in: snapshot) == [first, second])
        state.open(parent.target, in: snapshot, selection: nil)
        #expect(state.selected[source] == second.id)
        let answer = try #require(chat.transcript(for: second).first)
        let saved = chat.drafts.drafts(for: first.target).draft
        saved.text = "Existing follow-up"
        state.select(first.id, for: source)
        #expect(throws: NativeHostError.self) {
            try state.add(answer, from: second.target, to: parent.target, source: source, chat: chat)
        }
        state.open(parent.target, in: snapshot, selection: "quote")
        let original = try #require(state.drafts[source]?.first)
        state.new(for: source)
        state.new(for: source)
        #expect(state.drafts[source]?.count == 2)
        #expect(original.message.text == "> quote\n\n")
        await state.start(original, for: source, parent: parent.target, chat: chat)
        state.select(original.conversationID, for: source)
        await state.start(original, for: source, parent: other.target, chat: chat)
        let changed = ChatFixture.agent(revision: 3)
        await state.start(original, for: source, parent: changed.target, chat: chat)
        var switched = snapshot
        switched.workspaceSessionID = "other-session"
        #expect(source.history(in: switched).isEmpty)
        await state.start(original, for: SideChats.Source(parent.target, in: switched),
                          parent: parent.target, chat: chat)
        #expect(await peer.writes.isEmpty)
        #expect(chat.drafts.drafts(for: first.target).draft.text == "Existing follow-up")
        #expect(!chat.drafts.hasInput(for: parent.target))
        #expect(!chat.drafts.hasInput(for: second.target))
    }

    @Test func permissionStopAndResumeBelongToSideOnly() async throws {
        let main = ChatFixture.agent()
        let active = side("side-1", parent: main, state: "busy")
        let paused = side("side-2", parent: main, state: "interrupted", paused: true)
        let permission = NativeQuestion(id: "p", target: active.target, kind: "permission", text: "Read?", status: "pending")
        var snapshot = ChatFixture.projection([main])
        snapshot.sideChats = [active, paused]
        snapshot.sideQuestions = [permission]
        let (chat, peer) = try await ChatFixture.open(snapshot)
        #expect(snapshot.affectedAttempts.map(\.id) == [main.id, active.id])
        #expect(!snapshot.permitsIdleTransition)
        #expect(chat.pendingPrompts.isEmpty)
        #expect(chat.questions(for: main).isEmpty)
        #expect(chat.questions(for: active) == [permission])
        #expect(chat.inboxDecisions.canRespond(permission, via: chat))
        try await chat.decide(permission, allow: false)
        try await chat.stop(active.target)
        try await chat.resume(paused.target)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["decide", "stop", "resume"])
        #expect(writes.map(\.target) == [active.target, active.target, paused.target])
        #expect(writes.first?.allow == false)
        #expect(AgentAction.available(for: paused.target, in: snapshot) == [.resume])
    }

    @Test func rejectsNestedOrCollidingSideChats() throws {
        let parent = ChatFixture.agent()
        var projection = ChatFixture.projection([parent])
        let first = side("side-1", parent: parent)
        projection.sideChats = [first]
        try projection.validate()
        projection.sideChats.append(side("side-2", parent: first))
        #expect(throws: NativeHostError.invalidFrame) { try projection.validate() }
        projection.sideChats = [side(parent.id, parent: parent)]
        #expect(throws: NativeHostError.invalidFrame) { try projection.validate() }
    }
}

extension SideChatTests {
    @Test func lostFirstReceiptChecksDeliveryWithoutReplayingTheQuestion() async throws {
        let main = ChatFixture.agent()
        let snapshot = ChatFixture.projection([main])
        let (chat, peer) = try await ChatFixture.open(snapshot)
        let source = SideChats.Source(main.target, in: snapshot)
        let state = chat.sideChats
        state.open(main.target, in: snapshot, selection: nil)
        let draft = try #require(state.drafts[source]?.first)
        draft.message.text = "Explain?"
        await peer.loseReply()
        await state.start(draft, for: source, parent: main.target, chat: chat)
        #expect(draft.message.unconfirmed)
        #expect(draft.message.text == "Explain?")
        await peer.restoreReply(status: "not_saved")
        await state.start(draft, for: source, parent: main.target, chat: chat)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["start_side_chat", "inspect_send"])
        #expect(writes.last?.text == nil)
        #expect(!state.writing)
        let retry = try #require(state.drafts[source]?.first)
        #expect(retry.id != draft.id && retry.message === draft.message)
        #expect(!retry.message.unconfirmed && retry.message.text == "Explain?")
        #expect(state.selected[source] == retry.conversationID)
        var after = ChatFixture.projection([main], cursor: 3)
        after.sideChats = [side(retry.conversationID, parent: main)]
        await peer.afterWrite(after)
        await state.start(retry, for: source, parent: main.target, chat: chat)
        let retried = await peer.writes
        #expect(retried.map(\.op) == ["start_side_chat", "inspect_send", "start_side_chat"])
        #expect(retried.last?.id == retry.id)
        #expect(state.drafts[source]?.isEmpty == true)
    }

    @Test func sessionSwitchCannotRebindAPendingFirstQuestion() async throws {
        let main = ChatFixture.agent()
        let worker = ChatFixture.agent("writer")
        var original = ChatFixture.projection([main, worker])
        original.workspaceSessionID = main.id
        original.workspaceSessions = [NativeWorkspaceSession(id: main.id, title: "One", updatedAtMs: 0,
                                                           activeCount: 0, pendingCount: 0)]
        let (chat, peer) = try await ChatFixture.open(original)
        let state = chat.sideChats
        let source = SideChats.Source(worker.target, in: original)
        state.open(worker.target, in: original, selection: nil)
        let draft = try #require(state.drafts[source]?.first)
        draft.message.text = "From the first session"
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "other-main",
                                  taskID: "main", attemptID: "new", generation: 1, revision: 1,
                                  executionID: "", sessionID: nil, turnID: nil)
        let next = NativeAgent(target: target, name: "Other", role: "orchestrator", provider: "codex", state: "idle")
        var changed = ChatFixture.projection([next, worker], cursor: 3)
        changed.workspaceSessionID = next.id
        changed.workspaceSessions = [NativeWorkspaceSession(id: next.id, title: "Two", updatedAtMs: 0,
                                                            activeCount: 0, pendingCount: 0)]
        await peer.restart(with: changed)
        await chat.refresh()
        await chat.refresh()
        try #require(chat.snapshot?.workspaceSessionID == next.id)
        await state.start(draft, for: source, parent: worker.target, chat: chat)
        #expect(await peer.writes.isEmpty)
        state.open(worker.target, in: changed, selection: nil)
        let switched = SideChats.Source(worker.target, in: changed)
        #expect(state.drafts[switched]?.first?.message.text == "")
        #expect(state.drafts[source]?.first?.message.text == "From the first session")
    }
}

extension SideChatTests {
    @Test func privateFirstQuestionSurvivesOnlyTheParentsOwnTurnEnding() {
        let busy = ChatFixture.agent()
        let idle = ChatFixture.agent(state: "idle", turn: nil)
        func target(_ agent: NativeAgent, account: String = "fixture") -> ComposerPasteTarget {
            var snapshot = ChatFixture.projection([agent])
            snapshot.providers[0].account = account
            return ComposerPasteTarget(target: agent.target, source: .init(agent.target, in: snapshot))
        }
        let paste = target(busy)
        #expect(paste.matches(target(idle)))
        #expect(!paste.matches(target(idle, account: "different")))
        #expect(!paste.matches(target(ChatFixture.agent(state: "idle", revision: 3, turn: nil))))
        #expect(!paste.matches(target(ChatFixture.agent(turn: "new turn"))))
        #expect(!target(idle).matches(paste))
        var handoff = idle
        handoff.handoffID = "new handoff"
        #expect(!paste.matches(target(handoff)))
        let t = idle.target
        let replacement = NativeTarget(homeID: t.homeID, ownerID: t.ownerID, epoch: t.epoch,
                                       conversationID: t.conversationID, taskID: t.taskID, attemptID: t.attemptID,
                                       generation: t.generation, revision: t.revision, executionID: "new execution",
                                       sessionID: t.sessionID, turnID: nil)
        #expect(!paste.matches(.init(target: replacement, source: target(idle).source)))
        // Ordinary recipients and already started Side Chats keep exact target checks.
        let direct = ComposerPasteTarget(target: busy.target, source: nil)
        #expect(!direct.matches(.init(target: idle.target, source: nil)))
        #expect(direct.matches(direct))
    }

    @Test func handoffAndAccountChangesNeverRetargetAnUnsentQuote() async throws {
        let worker = ChatFixture.agent("worker")
        let before = ChatFixture.projection([ChatFixture.agent(), worker])
        let (chat, peer) = try await ChatFixture.open(before)
        let source = SideChats.Source(worker.target, in: before)
        let state = chat.sideChats
        state.open(worker.target, in: before, selection: "original quote")
        let original = try #require(state.drafts[source]?.first)
        var changed = before
        changed.providers[0].account = "different"
        #expect(source != SideChats.Source(worker.target, in: changed))
        changed = before
        changed.agents[1].handoffID = "new handoff"
        var stale = side("side-original", parent: worker)
        stale.sideSourceUnavailable = true
        changed.sideChats = [stale]
        let newSource = SideChats.Source(worker.target, in: changed)
        #expect(source != newSource)
        await peer.restart(with: changed)
        await chat.refresh()
        await chat.refresh()
        try #require(chat.snapshot == changed)
        state.open(worker.target, in: changed, selection: nil)
        #expect(newSource.history(in: changed) == [stale])
        #expect(state.selected[newSource] != stale.id)
        #expect(state.drafts[newSource]?.first?.message.text == "")
        await state.start(original, for: source, parent: worker.target, chat: chat)
        #expect(original.message.text == "> original quote\n\n")
        #expect(!chat.canDisplaySend(stale))
        #expect(await peer.writes.isEmpty)
    }
}

extension SideChatTests {
    @Test func historyTitlesAndSideImagesUseTheExistingChatBoundaries() async throws {
        #expect(SideChatPane.title("Why /tmp/notes.md?").contains("/tmp/") == false)
        #expect(SideChatPane.title("What changed?") == "What changed?")
        let main = ChatFixture.agent()
        let image = ChatImageFixture.image(Data([1, 2, 3]))
        var child = side("side-image", parent: main)
        child.messages[0].images = [image]
        var snapshot = ChatFixture.projection([main])
        snapshot.sideChats = [child]
        let (chat, peer) = try await ChatFixture.open(snapshot)
        let host = try #require(chat.host)
        let item = ChatImageItem(target: child.target, image: image)
        #expect(host.currentChatImage(item) == item)
        #expect(host.canSaveChatImage(item))
        #expect(host.currentChatImage(ChatImageItem(target: main.target, image: image)) == nil)
        var saved = ChatFixture.projection([main], cursor: 3)
        child.savedImages = [ChatImageFixture.image(Data([1, 2, 3]), saved: true)]
        saved.sideChats = [child]
        await peer.afterWrite(saved)
        try await host.saveChatImage(item)
        let writes = await peer.writes
        #expect(writes.map(\.target) == [child.target])
        #expect(writes.map(\.op) == ["save_chat_image"])
    }
}

extension SideChatTests {
    @Test func detachedSideCanClearSavedWorkWithoutSendingOrGrantingAccess() async throws {
        let main = ChatFixture.agent()
        var stale = side("side-stale", parent: main, state: "interrupted", paused: true)
        stale.sideSourceUnavailable = true
        stale.needsSessionRecovery = true
        let held = NativeQueueItem(id: "held", text: "Saved", held: true, routed: false)
        stale.queue = [held]
        var active = side("side-active", parent: main, state: "busy")
        active.sideSourceUnavailable = true
        let permission = NativeQuestion(id: "permission", target: active.target, kind: "permission",
                                        text: "Change files?", status: "pending")
        var snapshot = ChatFixture.projection([main])
        snapshot.sideChats = [stale, active]
        snapshot.sideQuestions = [permission]
        let (chat, peer) = try await ChatFixture.open(snapshot)
        #expect(!chat.canSend(stale) && !chat.canSend(active))
        #expect(!stale.canResumeQueue && !chat.canDisplayReplacement(stale.target))
        await #expect(throws: NativeHostError.stale) { try await chat.decide(permission, allow: true) }
        await #expect(throws: NativeHostError.stale) { try await chat.resume(stale.target) }
        await #expect(throws: NativeHostError.stale) { _ = try await chat.hold(held, target: stale.target) }
        await #expect(throws: NativeHostError.stale) {
            try await chat.edit(held, target: stale.target, text: "Changed", attachments: [])
        }
        try await chat.cancelEdit(held, target: stale.target)
        try await chat.delete(held, target: stale.target)
        try await chat.decide(permission, allow: false)
        try await chat.stop(active.target)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["cancel_edit", "delete", "decide", "stop"])
        #expect(writes.map(\.target) == [stale.target, stale.target, active.target, active.target])
    }

    @Test func detachedSideCanRecoverAnUncertainRun() async throws {
        let main = ChatFixture.agent()
        var previous = side("side-recovery", parent: main, state: "uncertain")
        previous.sideSourceUnavailable = true
        previous.turnVerification = "owner_lost"
        var snapshot = ChatFixture.projection([main])
        snapshot.sideChats = [previous]
        let (chat, peer) = try await ChatFixture.open(snapshot)
        let restored = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: previous.id,
                                    taskID: "side_chat", attemptID: "a", generation: 1, revision: 1,
                                    executionID: "recovered-exec", sessionID: nil, turnID: nil)
        var after = ChatFixture.projection([main], cursor: 3)
        after.sideChats = [NativeAgent(target: restored, name: previous.name, role: previous.role, provider: previous.provider,
                                      state: "interrupted", parentID: main.id, paused: true, sideSourceUnavailable: true)]
        await peer.afterWrite(after)
        try #require(chat.canReconcile(previous.target))
        try await chat.reconcile(previous.target)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["reconcile"])
        #expect(writes.first?.target == previous.target)
        #expect(chat.agent(for: restored)?.canResumeQueue == false)
    }
}
