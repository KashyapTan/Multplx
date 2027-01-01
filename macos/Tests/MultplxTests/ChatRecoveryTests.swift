import Foundation
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite struct ChatRecoveryTests {
    private func previous(_ agent: NativeAgent, status: String = "uncertain") -> NativeQuestion {
        let current = agent.target
        let target = NativeTarget(homeID: current.homeID, ownerID: "previous-owner", epoch: 0,
            conversationID: current.conversationID, taskID: current.taskID, attemptID: current.attemptID,
            generation: current.generation, revision: current.revision, executionID: current.executionID,
            sessionID: current.sessionID, turnID: current.turnID)
        return NativeQuestion(id: "permission", target: target, kind: "permission", text: "Review file change", status: status)
    }

    @Test func pendingExitKeepsWorkingPresentationWithoutAnyTurnAction() async throws {
        var main = ChatFixture.agent(state: "uncertain")
        main.turnVerification = "awaiting_exit"
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main]))
        let current = try #require(chat.main)
        #expect(current.portfolioLabel == "Working")
        #expect(!current.needsReconciliation)
        #expect(current.verificationWarning == nil)
        #expect(!current.offersRecovery)
        #expect(!chat.canReconcile(current.target))
        #expect(!chat.canSend(current))
        #expect(!chat.canDisplayStop(current.target))
        #expect(!chat.canReplaceSession(current.target))
        #expect(!chat.canManageQueue(current.target))
        await #expect(throws: NativeHostError.self) { try await chat.reconcile(main.target) }
        #expect(await peer.writes.isEmpty)
    }

    @Test func offlineCacheCannotExtendALiveExitObservation() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NativeHostCache(home: directory.appending(path: "Workspace"))
        var main = ChatFixture.agent(state: "uncertain")
        main.turnVerification = "awaiting_exit"
        await cache.save(ChatFixture.projection([main]))
        let saved = await cache.load()
        let cached = try #require(saved?.main)
        #expect(cached.needsReconciliation)
        #expect(!cached.offersRecovery)
    }

    @Test func verificationWarningAndRecoveryFollowHostEvidenceImmediately() async throws {
        for detail: String? in ["unverified", "owner_lost", "unknown", nil] {
            var agent = ChatFixture.agent(state: "uncertain")
            agent.turnVerification = detail
            agent.reason = "Execution exit could not be verified."
            let (chat, _) = try await ChatFixture.open(ChatFixture.projection([agent]))
            let current = try #require(chat.main)
            #expect(current.needsReconciliation)
            #expect(current.portfolioLabel == "Needs verification")
            let warning = try #require(current.verificationWarning)
            #expect(!warning.contains("Execution exit"))
            #expect(warning.contains("Recovery will check") == (detail == "owner_lost" || detail == nil))
            #expect(warning.contains("Check delivery") == (detail == "unverified" || detail == "unknown"))
            #expect(chat.canReconcile(current.target) == (detail == "owner_lost" || detail == nil))
            #expect(!chat.canManageQueue(current.target))
        }
    }

    @Test func interruptedExitOffersVerificationWithoutUnlockingSendOrStop() async throws {
        var interrupted = ChatFixture.agent(state: "uncertain")
        interrupted.turnVerification = "exited_unconfirmed"
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([interrupted]))
        let agent = try #require(chat.main)
        let warning = try #require(agent.verificationWarning)
        #expect(agent.portfolioLabel == "Needs recovery")
        #expect(warning.contains("without repeating the request"))
        #expect(!warning.contains("Stop"))
        #expect(chat.canReconcile(agent.target))
        #expect(!chat.canSend(agent))
        #expect(!chat.canDisplayStop(agent.target))
        #expect(!chat.canManageQueue(agent.target))
        #expect(!agent.canResumeQueue)
        #expect(await peer.writes.isEmpty)
    }

    @Test func unresolvedRequestsAreScopedHistoryAndNeverAuthorize() async throws {
        let main = ChatFixture.agent()
        let worker = ChatFixture.agent("worker", state: "uncertain")
        let original = previous(worker)
        let oldBrief = previous(ChatFixture.agent("worker", revision: 1))
        let pending = previous(worker, status: "pending")
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection(
            [main, worker], questions: [original, pending, oldBrief, previous(ChatFixture.agent("other"))]))
        #expect(chat.questions(for: worker) == [original])
        #expect(chat.questions(for: main).isEmpty)
        #expect(chat.pendingPrompts.isEmpty)
        #expect(!chat.canManageQueue(worker.target))
        #expect(chat.canReconcile(worker.target))
        await #expect(throws: NativeHostError.self) { try await chat.decide(original, allow: true) }
        await #expect(throws: NativeHostError.self) { try await chat.decide(pending, allow: true) }
        await #expect(throws: NativeHostError.self) { try await chat.reconcile(original.target) }
        await #expect(throws: NativeHostError.self) { try await chat.reconcile(main.target) }
        await chat.refresh()
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func recoveryOnlyClosesTheCurrentExecutionAndKeepsDraftAndEdit(submitted: Bool, overtaken: Bool) async throws {
        var interrupted = ChatFixture.agent(state: "uncertain")
        interrupted.turnVerification = submitted ? "exited_unconfirmed" : "owner_lost"
        let held = NativeQueueItem(id: "slot@2", text: "Original", held: true)
        interrupted.queue = [held, .init(id: "later@0", text: "Later", held: false)]
        let original = previous(interrupted)
        let worker = ChatFixture.agent("independent")
        let peer = ChatPeer(ChatFixture.projection([interrupted, worker], questions: [original]))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = ChatController()
        chat.bind(host: NativeHostStore(home: folder.appending(path: "Workspace"), transport: peer))
        await chat.refresh()
        let drafts = chat.drafts.drafts(for: interrupted.target)
        drafts.draft.text = "Unsent"
        let source = folder.appending(path: "local.txt")
        try Data("private draft".utf8).write(to: source)
        let store = ChatAttachmentStore(home: folder.appending(path: "Workspace"))
        let attachment = try store.importAttachment(.file(source))
        drafts.draft.attachments = [attachment]
        drafts.beginEditing(held)
        drafts.current.text = "Edited locally"

        let next = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "main",
            taskID: "main", attemptID: submitted ? "successor" : "a", generation: submitted ? 4 : 3,
            revision: 2, executionID: "recovered-1",
            sessionID: nil, turnID: nil)
        var recovered = NativeAgent(target: next, name: "Main", role: interrupted.role, provider: "codex", state: "interrupted")
        recovered.paused = true
        recovered.queue = interrupted.queue
        recovered.messages = [.init(id: "prior", role: "system", text: original.text, status: "uncertain")]
        // The host publishes the successor before the reconcile receipt
        // returns to Chat. Inspect this exact gap without relying on timing.
        var earlyResume: Bool?
        chat.host?.addObserver { [weak chat] snapshot in
            guard let chat, snapshot.main?.target == next, earlyResume == nil else { return }
            earlyResume = chat.canDisplayQueueManagement(next)
            #expect(chat.host?.hasPendingAssignmentChange(next) == true)
            #expect(chat.host?.hasPendingAssignmentChange(worker.target) == false)
            #expect(chat.canDisplayQueueManagement(worker.target))
        }
        await peer.afterWrite(ChatFixture.projection([recovered, worker]))
        if overtaken {
            // The receipt and its paused successor are at cursor 2. Only the
            // independent worker can advance the expected cursor to 3.
            let later = ChatFixture.projection([recovered, ChatFixture.agent("independent", state: "idle", turn: nil)],
                                               cursor: 3)
            let gate = await peer.overtakeNextProjection(with: later)
            defer { gate.finish() }
            let action = Task { try await chat.reconcile(interrupted.target) }
            let deadline = ContinuousClock.now + .seconds(3)
            while chat.isReady {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            gate.finish()
            try await action.value
            #expect(chat.hasLiveSnapshot && !chat.isReady)
            #expect(chat.snapshot?.cursor == 2)
            #expect(!chat.canManageQueue(next))
            #expect(!chat.canSend(recovered))
        } else {
            try await chat.reconcile(interrupted.target)
        }
        #expect(earlyResume == false)
        #expect(chat.host?.hasPendingAssignmentChange(next) == false)
        #expect(chat.canDisplayQueueManagement(next))
        #expect(chat.main?.queue == interrupted.queue)
        #expect(chat.main?.canResumeQueue == true)
        #expect(!chat.canSend(recovered))
        #expect(chat.drafts.drafts(for: next).draft.text == "Unsent")
        #expect(chat.drafts.drafts(for: next).edit?.text == "Edited locally")
        #expect(chat.questions(for: recovered).isEmpty)
        #expect(chat.displayedAgent(for: interrupted.target)?.target == next)
        let reopened = ChatDraftShelf()
        reopened.bind(home: folder.appending(path: "Workspace"))
        #expect(reopened.drafts(for: next).draft.text == "Unsent")
        #expect(reopened.drafts(for: next).edit?.text == "Edited locally")
        #expect(reopened.drafts(for: next).heldID == held.id)
        #expect(reopened.drafts(for: next).draft.attachments == [attachment])
        #expect(store.validated(attachment))
        if overtaken {
            await chat.refresh()
            #expect(chat.isReady && chat.snapshot?.cursor == 3)
            #expect(chat.canManageQueue(next))
            #expect(!chat.canSend(recovered))
        }
        let row = try #require(chat.messages.first)
        #expect(row.role == .recovery)
        #expect(row.text == original.text)
        #expect(ChatReplay.unavailableReason(for: row) != nil)
        await #expect(throws: NativeHostError.self) { try await chat.reconcile(interrupted.target) }
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["reconcile"])
        #expect(writes.first?.target == interrupted.target)
        #expect(writes.first?.allow == nil && writes.first?.text == nil && writes.first?.questionID == nil)
    }

    @Test(arguments: ["readOnly", "archived", "owner", "role", "provider", "project", "parent", "generation", "unpaused"])
    func savedRecoveryNeverMovesDraftToAnUnverifiedSuccessor(_ change: String) async throws {
        var prior = ChatFixture.agent("worker", state: "uncertain")
        prior.turnVerification = "exited_unconfirmed"
        let main = ChatFixture.agent()
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main, prior]))
        let drafts = chat.drafts.drafts(for: prior.target)
        drafts.draft.text = "Keep private"
        let target = NativeTarget(homeID: "worker", ownerID: change == "owner" ? "other" : "owner", epoch: 1,
            conversationID: "worker", taskID: "task", attemptID: "new", generation: change == "generation" ? 5 : 4,
            revision: 2, executionID: "recovered-1", sessionID: nil, turnID: nil)
        var next = NativeAgent(target: target, name: "Worker", role: change == "role" ? "writer" : prior.role,
                               provider: change == "provider" ? "claude" : prior.provider, state: "interrupted")
        next.paused = change != "unpaused"
        next.archived = change == "archived"
        if change == "project" { next.projectID = "changed" }
        if change == "parent" { next.parentID = "changed" }
        await peer.afterWrite(ChatFixture.projection([main, next], readOnly: change == "readOnly"))
        await #expect(throws: ChatFailure.self) { try await chat.reconcile(prior.target) }
        #expect(chat.host?.pendingRecoveries.isEmpty == true)
        #expect(chat.drafts.drafts(for: prior.target).draft.text == "Keep private")
        #expect(!chat.drafts.hasInput(for: target))
        #expect(chat.displayedAgent(for: prior.target) == nil)
        #expect(await peer.writes.map(\.op) == ["reconcile"])
    }

    @Test func readOnlyAndArchivedRecoveryAreUnavailable() async throws {
        var agent = ChatFixture.agent(state: "uncertain")
        for readOnly in [true, false] {
            agent.archived = !readOnly
            let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent], readOnly: readOnly))
            #expect(!chat.canReconcile(agent.target))
            await #expect(throws: NativeHostError.self) { try await chat.reconcile(agent.target) }
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func noRecoveryClaimFromSavedReceiptAloneOrLostResponse() async throws {
        let main = ChatFixture.agent(state: "uncertain")
        for lost in [false, true] {
            let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main], questions: [previous(main)]))
            if lost { await peer.loseReply() }
            await #expect(throws: ChatFailure.self) { try await chat.reconcile(main.target) }
            await chat.refresh()
            #expect(chat.main?.state == "uncertain")
            #expect(chat.questions(for: main).count == 1)
            #expect(chat.outcome(for: main)?.contains("unconfirmed") == true)
            #expect(await peer.writes.map(\.op) == ["reconcile"])
        }
    }
}

private extension ChatPeer {
    func publishRecoverySnapshot(_ next: NativeHostSnapshot) { snapshot = next }
}

extension ChatRecoveryTests {
    private struct Controls: View {
        @ObservedObject var chat: ChatController
        var body: some View {
            if let main = chat.main {
                ChatSessionControls(controller: chat, agent: main, writable: true)
            }
        }
    }

    private func lostResult(beforeAcknowledgement: Bool = false) -> NativeAgent {
        var agent = ChatFixture.agent(state: "uncertain", turn: beforeAcknowledgement ? nil : "turn")
        agent.turnVerification = "unverified"
        agent.reason = "The provider message exceeded the size limit."
        agent.messages = [.init(id: "request", role: "user", text: "Update the sample.", status: "sent")]
        if !beforeAcknowledgement {
            agent.messages.append(.init(id: "exec:tool:1", role: "system", text: "Integration tool", status: "sent"))
        }
        return agent
    }

    private func recovered(_ prior: NativeAgent, manual: Bool, keepsAttempt: Bool = false) -> NativeAgent {
        let successor = manual && !keepsAttempt
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "main",
            taskID: "main", attemptID: successor ? "next" : "a", generation: successor ? 4 : 3,
            revision: 2, executionID: "recovered-1", sessionID: nil, turnID: nil)
        var next = NativeAgent(target: target, name: prior.name, role: prior.role, provider: prior.provider,
                               state: manual ? "interrupted" : "idle")
        next.queue = prior.queue
        next.paused = manual
        next.messages = prior.messages.map {
            NativeMessage(id: $0.id, role: $0.role, text: $0.text, status: "uncertain")
        }
        next.messages.append(.init(id: "recovery:" + target.executionID, role: "system",
                                   text: "Review changes before repeating the request.", status: "uncertain"))
        return next
    }

    @Test func recoveryConfirmsTheSameThreadAsTheSidebar() async throws {
        var snapshot = AgentFixture.snapshot()
        for number in [1234, 5678] {
            let target = IndividualThreadGraphTests.thread(number, busy: true).target
            var thread = NativeAgent(target: target, name: "New conversation", role: "worker",
                                     provider: "codex", state: "uncertain")
            thread.turnVerification = "owner_lost"
            thread.paused = true
            snapshot.agents.append(thread)
        }
        let worker = try #require(snapshot.agents.last)
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let workspace = Workspace(demo: false, host: host)
        await host.refresh()
        let expected = try #require(workspace.store.snapshot?.tasks.first { $0.nativeTarget == worker.target }?.threadTitle)
        #expect(expected == "New conversation · 5678")
        let view = HostedView(ChatSessionControls(controller: workspace.chat, agent: worker, writable: true)
            .environment(workspace).environment(\.accessibilityEnabled, true), width: 540, height: 140)
        defer { view.close() }
        view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))
        try await view.pressWidget("Recover Conversation…")
        try await view.wait(for: "recovery confirmation") { view.window.attachedSheet?.defaultButtonCell != nil }
        let sheet = try #require(view.window.attachedSheet)
        defer { view.window.endSheet(sheet) }
        let content = try #require(sheet.contentView)
        func mentionsThread(_ item: NSView) -> Bool {
            if let field = item as? NSTextField, field.stringValue.contains(expected) { return true }
            return item.subviews.contains(where: mentionsThread)
        }
        #expect(mentionsThread(content))
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func liveVerificationUnlocksOnlyTheReviewedRecovery(beforeAcknowledgement: Bool) async throws {
        var prior = lostResult(beforeAcknowledgement: beforeAcknowledgement)
        prior.paused = true
        prior.queue = [.init(id: "queued@0", text: "Later", held: false, routed: false)]
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([prior]))
        let drafts = chat.drafts.drafts(for: prior.target)
        drafts.draft.text = "Keep this draft"
        let view = HostedView(Controls(chat: chat).environment(\.accessibilityEnabled, true),
                              width: 480, height: 140)
        defer { view.close() }
        view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))
        func control(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        try await view.wait(for: "delivery check") { control("chat-check-delivery")?.isEnabled == true }
        #expect(control("chat-recover") == nil)
        #expect(control("chat-resume") == nil)
        let warning = try #require(chat.main?.verificationWarning)
        #expect(warning.contains("Check delivery"))
        #expect(!warning.contains("size limit"))
        #expect(!warning.contains("verified exit"))
        await #expect(throws: NativeHostError.self) { try await chat.reconcile(prior.target) }

        prior.turnVerification = beforeAcknowledgement ? "exited_before_ack" : "exited_unconfirmed"
        #expect(prior.homeReviewLabel.contains("1 message saved"))
        #expect(prior.verificationWarning?.contains("without confirming receipt") == beforeAcknowledgement)
        await peer.publishRecoverySnapshot(ChatFixture.projection([prior], cursor: 3))
        try await view.pressWidget("Check delivery")
        try await view.wait(for: "recover after refresh") { control("chat-recover")?.isEnabled == true }
        #expect(control("chat-resume") == nil)
        #expect(!chat.canSend(prior))
        try await view.pressWidget("Recover Conversation…")
        try await view.wait(for: "recovery review") { view.window.attachedSheet?.defaultButtonCell != nil }
        let sheet = try #require(view.window.attachedSheet)
        sheet.ignoresMouseEvents = true
        sheet.alphaValue = 0
        let confirm = try #require(sheet.defaultButtonCell)
        try #require(confirm.title == "Verify and recover")
        #expect(await peer.writes.isEmpty)
        let next = recovered(prior, manual: true)
        await peer.afterWrite(ChatFixture.projection([next], cursor: 4))
        confirm.performClick(nil)
        try await view.wait(for: "paused recovered queue") {
            view.window.attachedSheet == nil && control("chat-resume")?.isEnabled == true
        }
        #expect(control("chat-recover") == nil)
        #expect(chat.main?.queue == prior.queue)
        #expect(chat.drafts.drafts(for: next.target).draft.text == "Keep this draft")
        #expect(!chat.canSend(next))
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["reconcile"])
        #expect(writes.first?.target == prior.target)
        #expect(writes.first?.allow == nil && writes.first?.text == nil && writes.first?.questionID == nil)
    }

    @Test func automaticRecoveryShowsOneNoticeWithoutReplayingOrLosingTheDraft() async throws {
        let prior = lostResult()
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([prior]))
        let draft = chat.drafts.drafts(for: prior.target).draft
        draft.text = "Follow up"
        var next = recovered(prior, manual: false)
        await peer.publishRecoverySnapshot(ChatFixture.projection([next], cursor: 3))
        await chat.refresh()
        #expect(chat.displayedAgent(for: prior.target) == next)
        #expect(chat.drafts.drafts(for: next.target).draft === draft)
        #expect(draft.text == "Follow up")
        #expect(chat.canSend(next))
        #expect(!chat.canReconcile(next.target) && !next.canResumeQueue)
        #expect(next.verificationWarning == nil)
        #expect(next.hasRecoveryNotice && next.homeReviewLabel == "Last result unknown · Review conversation")
        let rows = chat.messages
        #expect(rows.map(\.role) == [.user, .assistant, .recovery])
        let previous = try #require(rows.first)
        #expect(ChatReplay.unavailableReason(for: previous) != nil)
        let tool = try #require(rows.first(where: { $0.activity != nil })?.activity?.entries.first)
        #expect(tool.status == .unknown)
        #expect(tool.title == "1. Integration tool · Outcome unknown")
        #expect(tool.output?.contains("may have taken effect") == true)
        #expect(await peer.writes.isEmpty)
        await #expect(throws: NativeHostError.self) { try await chat.reconcile(prior.target) }
        try await chat.send("Follow up", attachments: [])
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["send"])
        #expect(writes.first?.target == next.target)
        #expect(writes.first?.text == "Follow up")
        next.messages.append(.init(id: "next", role: "user", text: "Follow up", status: "sent"))
        #expect(!next.hasRecoveryNotice)
    }

    @Test func conflictingPermissionAndIncompleteExitNeverEnableRecovery() async throws {
        var prior = lostResult()
        prior.turnVerification = "exited_unconfirmed"
        let pending = NativeQuestion(id: "permission", target: prior.target, kind: "permission",
                                     text: "Allow this change?", status: "pending")
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([prior], questions: [pending]))
        #expect(chat.questions(for: prior) == [pending])
        #expect(!chat.canDisplayRecovery(prior.target))
        await #expect(throws: NativeHostError.self) { try await chat.reconcile(prior.target) }
        await #expect(throws: NativeHostError.self) { try await chat.decide(pending, allow: true) }
        var missing = ChatFixture.agent(state: "uncertain", turn: nil)
        missing.turnVerification = "exited_unconfirmed"
        #expect(!missing.offersRecovery && missing.recoveryStatus == .unavailable)
        for turn in ["turn", ""] {
            var invalid = ChatFixture.agent(state: "uncertain", turn: turn)
            invalid.turnVerification = "exited_before_ack"
            #expect(!invalid.offersRecovery && invalid.recoveryStatus == .unavailable)
        }
        let missingSession = NativeAgent(target: recovered(prior, manual: false).target, name: prior.name,
            role: prior.role, provider: prior.provider, state: "uncertain", turnVerification: "exited_before_ack")
        #expect(!missingSession.offersRecovery)
        prior.handoffPending = true
        #expect(!prior.offersRecovery)
        #expect(await peer.writes.isEmpty)
    }

    @Test func manualIsolationPreservesAPausedRoutedReportOnTheSameAttempt() async throws {
        var prior = lostResult()
        prior.turnVerification = "exited_unconfirmed"
        prior.paused = true
        prior.queue = [.init(id: "report@1", text: "Worker update", held: false, routed: true)]
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([prior]))
        let draft = chat.drafts.drafts(for: prior.target).draft
        draft.text = "Review this update"
        let next = recovered(prior, manual: true, keepsAttempt: true)
        await peer.afterWrite(ChatFixture.projection([next], cursor: 3))
        try await chat.reconcile(prior.target)
        #expect(chat.displayedAgent(for: prior.target) == next)
        #expect(chat.drafts.drafts(for: next.target).draft === draft)
        #expect(draft.text == "Review this update")
        #expect(chat.main?.queue == prior.queue)
        #expect(next.canResumeQueue && !chat.canSend(next))
        #expect(await peer.writes.map(\.op) == ["reconcile"])
    }

    @Test func uncertainToolRowsRemainGroupedAndDoNotRepeatRawOutput() throws {
        var agent = recovered(lostResult(), manual: false)
        agent.messages.insert(contentsOf: [
            .init(id: "exec:tool:2", role: "system", text: "Tool ended", status: "uncertain"),
            .init(id: "exec:tool:3", role: "system", text: "Private tool argument", status: "uncertain")
        ], at: 2)
        let rows = ChatTranscript.rows(for: agent)
        #expect(rows.map(\.role) == [.user, .assistant, .recovery])
        let entries = try #require(rows.first { $0.activity != nil }?.activity?.entries)
        #expect(entries.count == 3)
        #expect(entries.allSatisfy { $0.status == .unknown && $0.title.hasSuffix("Outcome unknown") })
        #expect(entries.allSatisfy { !$0.title.contains("Private") && $0.output?.contains("Private") == false })
    }
}

extension ChatRecoveryTests {
    @Test(arguments: ["closed", "successor", "session", "unpaused", "unverified"])
    func cancelledRecoveryClosesOnlyTheCurrentAttempt(_ result: String) async throws {
        let main = ChatFixture.agent()
        let worker = ChatFixture.agent("worker", state: "uncertain")
        let snapshot = ChatFixture.projection([main, worker])
        let (chat, peer) = try await ChatFixture.open(snapshot)
        let portfolio = try PortfolioSnapshot(native: snapshot, home: AgentFixture.home)
        let rows = ChatSidebarRow.rows(snapshot: portfolio, project: nil, collapsed: [])
        let task = try #require(rows.first { $0.node.task?.nativeTarget == worker.target }?.node.task)
        var selection = ChatSelection()
        let selected = selection.select(WorkerChatTarget(task: task, statePath: nil), in: chat)
        #expect(selected)
        #expect(chat.canReconcile(worker.target))

        let next = NativeTarget(homeID: "worker", ownerID: "owner", epoch: 1, conversationID: "worker",
            taskID: "task", attemptID: result == "successor" ? "new" : "a", generation: result == "successor" ? 4 : 3,
            revision: 2, executionID: result == "unverified" ? "exec" : "recovered-1",
            sessionID: result == "session" ? "still-open" : nil, turnID: nil)
        var closed = NativeAgent(target: next, name: "Worker", role: "researcher", provider: "codex", state: "cancelled")
        closed.paused = result != "unpaused"
        closed.queue = [NativeQueueItem(id: "first@0", text: "Unsent", held: true)]
        await peer.afterWrite(ChatFixture.projection([main, closed]))
        if result == "closed" {
            try await chat.reconcile(worker.target)
            #expect(chat.displayedAgent(for: worker.target) == closed)
            #expect(chat.outcome(for: closed)?.contains("remains cancelled") == true)
            #expect(!closed.canResumeQueue)
            #expect(!chat.canManageQueue(next))
            #expect(!chat.canSend(closed))
            #expect(!chat.canReconcile(next))
        } else {
            await #expect(throws: ChatFailure.self) { try await chat.reconcile(worker.target) }
        }
        #expect(await peer.writes.map(\.op) == ["reconcile"])
    }
}

extension ChatRecoveryTests {
    @Test func replacementStartsNoTurnAndPreservesTheQueue() async throws {
        var original = ChatFixture.agent(state: "failed", turn: nil)
        original.paused = true
        original.needsSessionRecovery = true
        original.queue = [.init(id: "first@1", text: "Saved", held: false)]
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([original]))
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "main",
            taskID: "main", attemptID: "a", generation: 3, revision: 2, executionID: "replaced:exec",
            sessionID: nil, turnID: nil)
        var next = NativeAgent(target: target, name: "main", role: "researcher", provider: "codex", state: "interrupted")
        next.paused = true
        next.queue = original.queue
        await peer.afterWrite(ChatFixture.projection([next]))
        #expect(chat.canReplaceSession(original.target))
        try await chat.replaceSession(original.target)
        #expect(chat.main?.queue == original.queue)
        #expect(!chat.canReplaceSession(target))
        #expect(!chat.canReplaceSession(original.target))
        #expect(await peer.writes.map(\.op) == ["replace_session"])
        #expect(await peer.writes.first?.text == nil)
    }

    @Test(arguments: ["uncertain", "busy", "starting", "stopping", "blocked"])
    func unverifiedSessionsCannotBeReplaced(_ state: String) async throws {
        var agent = ChatFixture.agent(state: state, turn: nil)
        agent.needsSessionRecovery = true
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
        await #expect(throws: NativeHostError.self) { try await chat.replaceSession(agent.target) }
        #expect(await peer.writes.isEmpty)
    }
}

@MainActor @Suite struct ChatAccountReviewTests {
    private func account(_ harness: ChatHarness, state: String = "verification_required") -> NativeProviderInfo {
        var info = NativeProviderInfo(id: harness.rawValue, state: state)
        info.supportsCLILogin = true
        info.authSource = "cli"
        info.account = "private-binding"
        info.reason = "unrelated diagnostic"
        info.version = "1"
        info.models = ["test-model"]
        return info
    }

    @Test(arguments: ChatHarness.allCases)
    func reviewOpensOnlyThePausedProviderAndDoesNotResume(_ provider: ChatHarness) async throws {
        let main = ChatFixture.agent(provider: provider == .codex ? "claude" : "codex")
        var worker = ChatFixture.agent("worker", state: "interrupted", turn: nil, provider: provider.rawValue)
        worker.paused = true
        worker.reason = "Renew the original CLI login before resuming."
        worker.queue = [.init(id: "pending", text: "Keep paused", held: false)]
        var snapshot = ChatFixture.projection([main, worker])
        snapshot.providers = ChatHarness.allCases.map { account($0) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: folder.appending(path: "home"), transport: peer)
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let controls = ChatSessionControls(controller: workspace.chat, agent: worker, writable: true)
        let view = HostedView(controls.environment(workspace).environment(\.accessibilityEnabled, true),
                              width: 760, height: 120)
        defer { view.close() }
        try await view.pressWidget("Review \(provider.displayName) account")
        try await view.wait(for: "provider settings") { workspace.sheet != nil }
        guard case .accountReview(let selected) = workspace.sheet else {
            Issue.record("The paused chat opened the wrong settings pane")
            return
        }
        #expect(selected == provider)
        #expect(workspace.sheet?.isSettings == true)
        let labels = view.widgetElements().flatMap { [$0.label, $0.value, $0.help] }.joined(separator: " ")
        #expect(!labels.contains("private-binding"))
        #expect(!labels.contains("unrelated diagnostic"))
        #expect(workspace.chat.agent(for: worker.target) == worker)
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: ["project", "account", "retry", "failed"])
    func failedWorkerShowsOnlyTheApplicableRecovery(_ reason: String) async throws {
        let main = ChatFixture.agent(state: "idle", turn: nil)
        let target = NativeTarget(homeID: "child", ownerID: "owner", epoch: 1, conversationID: "child",
            taskID: "task", attemptID: "attempt", generation: 1, revision: 1, executionID: "run",
            sessionID: nil, turnID: nil)
        let project = "This project overlaps the provider’s CLI profile. Start a new session with a separate project folder."
        let accountHold = reason == "account"
        let paused = reason != "failed"
        var child = NativeAgent(target: target, name: "Review", role: "researcher", provider: "codex",
                                state: "failed", parentID: main.id, projectID: "project")
        if paused {
            child.paused = true
            child.queue = [.init(id: "brief", text: "Review project", held: false, routed: true)]
            child.reason = accountHold ? "Connect a verified provider before resuming saved work."
                : reason == "project" ? project : "The provider was unavailable."
        }
        // Decode the host's signal. Missing is the legacy wire shape.
        if reason == "project" {
            var wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(child)) as? [String: Any])
            wire["project_profile_overlap"] = true
            child = try JSONDecoder().decode(NativeAgent.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        var snapshot = ChatFixture.projection([main, child])
        snapshot.providers = [account(.codex, state: accountHold ? "verification_required" : "connected")]
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: peer)
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let worker = try #require(workspace.chat.agent(for: target))
        // Mount the same text-selection environment as the worker sheet. Forcing
        // selectable text globally replaces the queue notice's SwiftUI AX node.
        let view = HostedView(NativeChatConversation(controller: workspace.chat, agent: worker, writable: true, inChatModal: true)
            .environment(workspace).environment(host).environment(\.accessibilityEnabled, true),
            width: 650, height: 440)
        defer { view.close() }
        try await view.wait(for: "worker actions") {
            view.widgetElements().contains { $0.id == "failed-worker-orchestrator" }
        }
        let elements = view.widgetElements()
        let resume = elements.first { $0.id == "chat-resume" }
        let review = elements.first { $0.id == "chat-review-account-codex" }
        #expect((resume?.isEnabled == true) == (paused && !accountHold))
        #expect((review?.isEnabled == true) == accountHold)
        let text = Set(elements.flatMap { [$0.label, $0.value] })
        #expect(text.contains("This worker failed and can’t receive new messages.") == !paused)
        #expect(text.contains("Resume uses the same checkout.") == (reason == "project"))
        if let warning = worker.reason {
            #expect(view.displayedText(warning) != nil)
            let refresh = try #require(elements.first { $0.id == "chat-check-delivery" })
            #expect(refresh.label == "Refresh status")
            let saved = try #require(elements.first { $0.id == "queue-saved-local" })
            let notice = "Queued messages are saved on this Mac. They have not been sent."
            #expect(saved.value == notice || saved.label == notice)
            #expect(elements.contains { $0.id == "queue-toggle" && $0.isEnabled })
        }
        #expect(!workspace.chat.canSend(worker))
        #expect(await peer.writes.isEmpty)
    }

    @Test func unknownDeliveryStillOffersAVerificationCheckInsteadOfResume() async throws {
        var worker = ChatFixture.agent("worker", state: "uncertain")
        worker.paused = true
        worker.turnVerification = "owner_lost"
        worker.queue = [.init(id: "brief", text: "Review project", held: false, routed: true)]
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([ChatFixture.agent(), worker]))
        let controls = ChatSessionControls(controller: chat, agent: worker, writable: true)
        let view = HostedView(controls.environment(\.accessibilityEnabled, true), width: 700, height: 110)
        defer { view.close() }
        try await view.wait(for: "delivery check") {
            view.widgetElements().contains { $0.id == "chat-check-delivery" && $0.label == "Check delivery" }
        }
        let actions = view.widgetElements()
        #expect(actions.contains { $0.id == "chat-recover" && $0.isEnabled })
        #expect(!actions.contains { $0.id == "chat-resume" })
        #expect(await peer.writes.isEmpty)
    }

    @Test func cancelledAssignmentHistoryDoesNotSuggestAnEmptyQueueCanResume() {
        var worker = ChatFixture.agent("worker", state: "cancelled", turn: nil)
        worker.paused = true
        worker.messages = [.init(id: "brief", role: "system", text: "Review project", status: "cancelled")]
        #expect(worker.portfolioLabel == "Cancelled")
        #expect(!worker.canResumeQueue)
        #expect(worker.paused && worker.queue.isEmpty)
        #expect(worker.messages.first?.status == "cancelled")
    }

    @Test func reviewRequiresLivePausedMessagesAndUnambiguousVerification() async throws {
        var main = ChatFixture.agent(state: "interrupted", turn: nil)
        main.paused = true
        main.queue = [.init(id: "pending", text: "Keep paused", held: false)]
        var snapshot = ChatFixture.projection([main])
        snapshot.providers = [account(.codex)]
        let (chat, _) = try await ChatFixture.open(snapshot)
        #expect(chat.accountReview(for: main.target) == .codex)
        #expect(chat.accountReview(for: ChatFixture.agent(revision: 1, turn: nil).target) == nil)
        var unknown = account(.codex)
        unknown.authSource = nil
        for info in [account(.codex, state: "connected"), account(.claude), unknown] {
            snapshot.providers = [info]
            let (other, _) = try await ChatFixture.open(snapshot)
            #expect(other.accountReview(for: main.target) == nil)
        }
        snapshot.providers = [account(.codex)]
        var offline = ChatFixture.projection([main], readOnly: true)
        offline.providers = snapshot.providers
        let (readOnly, _) = try await ChatFixture.open(offline)
        #expect(readOnly.accountReview(for: main.target) == nil)
        main.paused = false
        snapshot.agents = [main]
        let (active, _) = try await ChatFixture.open(snapshot)
        #expect(active.accountReview(for: main.target) == nil)
    }
}
