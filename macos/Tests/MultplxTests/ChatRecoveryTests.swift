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
            #expect(current.verificationWarning?.contains("could not be verified") == true)
            #expect(chat.canReconcile(current.target) == (detail == "owner_lost" || detail == nil))
            #expect(!chat.canManageQueue(current.target))
        }
    }

    @Test func interruptedExitOffersVerificationWithoutUnlockingSendOrStop() async throws {
        var interrupted = ChatFixture.agent(state: "uncertain")
        interrupted.turnVerification = "exited_unconfirmed"
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([interrupted]))
        let agent = try #require(chat.main)
        #expect(agent.verificationWarning?.contains("without confirming Stop") == true)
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
