import Foundation
import SwiftUI
import Testing
@testable import Multplx

private actor ThreadPeer: NativeHostTransport {
    enum Mode { case success, wrongReceipt, loss, delay, failSend, loseSend, delayCreate }
    private struct Input: Decodable {
        let op: String
        let draft: Bool?
        let choice: WorkerThreadChoice?
        let chat_reference_ids, attachments: [String]?
        let target: NativeTarget?
        let expected_workspace_session_id, project_id, text: String?
    }
    private struct Output: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var cursor: UInt64?
        var status, message: String?
        var value: Preview?
        var attachment_id: String?
    }
    private struct Preview: Encodable {
        let agent: NativeAgent
        let workspace_session_id: String
    }

    private var mode: Mode
    private var state: NativeHostSnapshot
    private(set) var writes = [String]()
    private(set) var previews = [String]()
    private(set) var sent: ChatPeer.Write?
    private(set) var choice: WorkerThreadChoice?
    private var previous: NativeHostSnapshot?

    func switchSession() {
        if let previous {
            var next = ChatFixture.projection(previous.agents, cursor: state.cursor + 1)
            next.workspaceSessionID = previous.workspaceSessionID
            next.workspaceSessions = previous.workspaceSessions
            next.projects = previous.projects
            next.providers = previous.providers
            state = next
            self.previous = nil
        } else {
            previous = state
            let main = ChatFixture.agent()
            var next = ChatFixture.projection([main], cursor: state.cursor + 1)
            next.workspaceSessionID = main.id
            next.workspaceSessions = [.init(id: main.id, title: "Other", updatedAtMs: 3, activeCount: 0, pendingCount: 0)]
            state = next
        }
    }

    func addLegacyThreads() {
        for index in 1...5 {
            let thread = Self.thread("thread-old-\(index)")
            state.agents.append(thread)
            state.emptyWorkerThreads.append(thread.id)
        }
        var active = Self.thread("thread-real")
        active.queue = [NativeQueueItem(id: "new", text: "Queued work", held: true, routed: false)]
        state.agents.append(active)
        state.emptyWorkerThreads.append(active.id)
        state.agents.append(Self.thread("thread-unverified"))
    }

    private var denyPreview = false
    func setWorkerCatalog(ready: Bool, denyPreview: Bool = false) {
        self.denyPreview = denyPreview
        var next = ChatFixture.projection(state.agents, cursor: state.cursor + 1)
        next.workspaceSessionID = state.workspaceSessionID
        next.workspaceSessions = state.workspaceSessions
        next.projects = state.projects
        next.providers = state.providers
        next.providers[0].roles = ready ? ["worker", "orchestrator"] : []
        next.providers[0].efforts = ["compact": ["low", "high"]]
        state = next
    }

    func clearSessionProject() {
        var agents = state.agents
        agents[0].projectID = nil
        var next = ChatFixture.projection(agents, cursor: state.cursor + 1)
        next.workspaceSessionID = state.workspaceSessionID
        next.workspaceSessions = state.workspaceSessions
        next.projects = state.projects
        next.providers = state.providers
        state = next
    }

    let started = AsyncStream<Void>.makeStream()
    let resume = AsyncStream<Void>.makeStream()

    init(_ mode: Mode, active: Bool) {
        self.mode = mode
        let main: NativeAgent
        if active {
            var busy = ChatFixture.agent()
            busy.projectID = "notes"
            main = busy
        } else {
            let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "blank",
                                      taskID: "main", attemptID: "a", generation: 1, revision: 1,
                                      executionID: "", sessionID: nil, turnID: nil)
            main = NativeAgent(target: target, name: "Main", role: "orchestrator", provider: "codex", state: "idle")
        }
        var snapshot = ChatFixture.projection([main])
        snapshot.providers[0].models = ["test-model", "compact"]
        snapshot.providers[0].roles = ["worker", "orchestrator"]
        snapshot.workspaceSessionID = main.id
        snapshot.workspaceSessions = [NativeWorkspaceSession(id: main.id, title: "", updatedAtMs: 2,
                                                             activeCount: active ? 1 : 0, pendingCount: 0)]
        if active { snapshot.projects = [NativeProject(id: "notes", name: "Notes", path: "/fixture/notes")] }
        state = snapshot
    }

    static func thread(_ id: String, provider: String = "codex", revision: UInt64 = 1) -> NativeAgent {
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: id,
                                  taskID: id, attemptID: "t", generation: 1, revision: 1,
                                  executionID: "", sessionID: nil, turnID: nil)
        return NativeAgent(target: target, name: "Thread", role: "worker", provider: provider, state: "idle",
                           preferences: NativePreferences(model: "test-model", effort: "low", permission: "read_only",
                                                          permissions: ["read_only"], editable: true, revision: revision,
                                                          providers: ["codex", "claude"]))
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let input = try JSONDecoder().decode(Input.self, from: request)
        let encoder = JSONEncoder()
        if ["hello", "snapshot"].contains(input.op) {
            return try encoder.encode(Output(id: id, type: "snapshot", snapshot: state))
        }
        if input.op == "search_chat_references", input.draft == true, input.target == state.main?.target {
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "settings", "id": id,
                "value": ["owner_id": state.ownerID, "workspace_session_id": state.workspaceSessionID ?? "",
                          "cursor": state.cursor, "chat_references": [
                            ["id": "ref", "name": "Main", "role": "orchestrator", "session_title": "Example",
                             "state": "idle", "updated_at_ms": 1, "current_session": true]
                          ]]
            ])
        }
        if input.op != "preview_worker_thread" { writes.append(input.op) }
        if input.op == "inspect_send", state.agents.contains(where: { $0.target == input.target }) {
            return try encoder.encode(Output(id: id, type: "receipt", cursor: state.cursor, status: "not_saved",
                                             message: "Submission closed"))
        }
        if input.op == "add_attachment", state.agents.contains(where: { $0.target == input.target }) {
            return try encoder.encode(Output(id: id, type: "receipt", cursor: state.cursor, status: "saved",
                                             message: "ok", attachment_id: "attachment"))
        }
        if input.op == "send", let index = state.agents.firstIndex(where: { $0.target == input.target }) {
            sent = try JSONDecoder().decode(ChatPeer.Write.self, from: request)
            if mode == .failSend {
                mode = .success
                return try encoder.encode(Output(id: id, type: "receipt", cursor: state.cursor, status: "failed",
                                                 message: "Could not send"))
            }
            if mode == .loseSend { throw NativeHostError.timedOut }
            let original = state.agents[index]
            var updated = NativeAgent(target: original.target, name: "Message review", role: "worker",
                                      provider: original.provider, state: "idle", preferences: original.preferences)
            updated.projectID = original.projectID
            updated.messages = [NativeMessage(id: id, role: "user", text: input.text ?? "", status: "completed")]
            var agents = state.agents
            agents[index] = updated
            var snapshot = ChatFixture.projection(agents, cursor: state.cursor + 1)
            snapshot.workspaceSessionID = state.workspaceSessionID
            snapshot.workspaceSessions = state.workspaceSessions
            snapshot.projects = state.projects
            snapshot.providers = state.providers
            state = snapshot
            return try encoder.encode(Output(id: id, type: "receipt", cursor: state.cursor, status: "saved", message: "Sent"))
        }
        guard ["preview_worker_thread", "create_worker_thread"].contains(input.op), input.target == state.main?.target,
              input.expected_workspace_session_id == state.workspaceSessionID,
              input.project_id == nil || state.projects.contains(where: { $0.id == input.project_id }),
              input.text == nil else { throw NativeHostError.stale }
        if mode == .delay || (mode == .delayCreate && input.op == "create_worker_thread") {
            started.continuation.yield(())
            for await _ in resume.stream { break }
        }
        var next = Self.thread("thread-" + id)
        next.projectID = input.project_id
        if input.op == "preview_worker_thread" {
            previews.append(id)
            if denyPreview || state.providers.first?.roles?.isEmpty == true {
                next.preferences = NativePreferences(model: "test-model", effort: "low", permission: "read_only",
                    permissions: ["read_only"], editable: false, revision: 1, providers: [])
                next.preferences?.reason = "Reconnect the provider"
            }
            let preview = Preview(agent: next, workspace_session_id: state.workspaceSessionID ?? "")
            return try encoder.encode(Output(id: id, type: "settings", value: preview))
        }
        choice = input.choice
        if let choice = input.choice {
            next.provider = choice.provider
            next.preferences?.model = choice.model
            next.preferences?.effort = choice.effort
        }
        var updated = ChatFixture.projection(state.agents + [next], cursor: state.cursor + 1)
        updated.workspaceSessionID = state.workspaceSessionID
        updated.workspaceSessions = state.workspaceSessions
        updated.projects = state.projects
        updated.providers = state.providers
        updated.emptyWorkerThreads = [next.id]
        state = updated
        if mode == .loss { throw NativeHostError.timedOut }
        return try encoder.encode(Output(id: id, type: "receipt", cursor: state.cursor, status: "saved",
                                         message: mode == .wrongReceipt ? "thread-wrong" : next.id))
    }
}

@MainActor @Suite struct WorkerThreadTests {
    private func run(_ mode: ThreadPeer.Mode = .success, active: Bool = false,
                     _ body: (Workspace, ThreadPeer, WorkerThreadIntent) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            ChatDrafts.flushPendingWrites()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let peer = ThreadPeer(mode, active: active)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults,
                                  noticeDelivery: .init(available: false, authorize: { false }, add: { _ in }, remove: { _ in }))
        await host.refresh()
        let intent = try #require(WorkerThreadIntent(host.snapshot))
        try await body(workspace, peer, intent)
    }

    @Test func createsFromHomeAndSidebarWithoutSendingOrSharingDrafts() async throws {
        for active in [false, true] {
            try await run(active: active) { workspace, peer, intent in
                let chat = workspace.chat
                let creation = chat.threadCreation
                let main = chat.drafts.drafts(for: intent.target)
                main.draft.text = "Main draft"
                let first = try #require(try await creation.open(intent, in: workspace, from: nil))
                let selection = try #require(workspace.sheet?.agent)
                #expect(selection.node.hostAgent?.target == first)
                #expect(selection.node.task?.parentKey == nil)
                #expect(selection.node.hostAgent?.projectID == intent.projectID)
                #expect(selection.node.hostAgent?.messages.isEmpty == true)
                #expect(workspace.store.snapshot?.currentGraphAgents?.isEmpty == true)
                #expect(workspace.store.snapshot?.tasks.isEmpty == true)
                #expect(workspace.host.snapshot?.agents.count == 1)
                #expect(selection.node.threadDraft?.target == first)
                for _ in 0..<5 {
                    let reopened = try await creation.open(intent, in: workspace, from: selection)
                    #expect(reopened == first)
                }
                #expect(await peer.previews.count == 1)
                let original = chat.drafts.drafts(for: first)
                #expect(original.draft.text.isEmpty)
                original.draft.text = "First draft"
                let second = try #require(try await creation.open(intent, in: workspace, from: selection))
                #expect(second != first && workspace.sheet?.agent?.node.hostAgent?.target == second)
                #expect(first.homeID == second.homeID && first.homeID == intent.target.homeID)
                #expect(ChatDraftKey(first) != ChatDraftKey(second))
                #expect(chat.drafts.drafts(for: second).draft.text.isEmpty)
                #expect(chat.main?.target == intent.target && chat.main?.messages.isEmpty == true)
                #expect(workspace.displayedSessionID == intent.expectedWorkspaceSessionID)
                #expect(await peer.writes.isEmpty)
                #expect(await peer.previews.count == 2)
                let other = try #require(workspace.sheet?.agent)
                #expect(workspace.openThread(first, from: other, in: try #require(workspace.store.snapshot)))
                #expect(chat.drafts.drafts(for: first).draft.text == "First draft")
                workspace.sheet = nil
                #expect(try await creation.open(intent, in: workspace, from: nil) == second)
                #expect(await peer.previews.count == 2)
                let shelf = ChatDraftShelf()
                shelf.bind(home: workspace.host.home)
                shelf.reconcile(try #require(chat.snapshot))
                #expect(shelf.drafts(for: first).draft.text == "First draft")
                #expect(shelf.drafts(for: intent.target).draft.text == "Main draft")
            }
        }
    }

    @Test func doubleClickAndLateReceiptCannotOverrideNavigation() async throws {
        try await run(.delay) { workspace, peer, intent in
            let creation = workspace.chat.threadCreation
            let first = Task {
                defer { peer.started.continuation.finish() }
                return try await creation.open(intent, in: workspace, from: nil)
            }
            for await _ in peer.started.stream { break }
            let second = try await creation.open(intent, in: workspace, from: nil)
            #expect(second == nil && creation.pending)
            workspace.showPrimaryChat()
            peer.resume.continuation.yield(())
            let result = try await first.value
            #expect(result == nil && !creation.pending)
            #expect(workspace.sheet?.agent?.node.hostAgent?.target == intent.target)
            #expect(workspace.store.snapshot?.tasks.isEmpty == true)
            #expect(await peer.previews.count == 1)
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func changedProjectInTheSameSessionStopsCreationBeforeTheWrite() async throws {
        try await run(active: true) { workspace, peer, intent in
            var previous = try #require(workspace.host.snapshot)
            previous.agents[0].projectID = nil
            let stale = try #require(WorkerThreadIntent(previous))
            #expect(stale.target == intent.target && stale.projectID != intent.projectID)
            await #expect(throws: NativeHostError.stale) {
                try await workspace.chat.threadCreation.open(stale, in: workspace, from: nil)
            }
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func unavailableDraftStopsCreationBeforeTheWrite() async throws {
        try await run { workspace, peer, intent in
            let draft = workspace.chat.drafts.drafts(for: intent.target).draft
            draft.text = "Keep this"
            ChatDrafts.flushPendingWrites()
            let root = workspace.host.home.deletingLastPathComponent()
            let file = try ChatDraftKey(intent.target).file(in: root.appending(path: "Drafts"))
            try FileManager.default.moveItem(at: file, to: root.appending(path: "moved"))
            let creation = workspace.chat.threadCreation
            await #expect(throws: WorkspaceFailure.self) {
                try await creation.open(intent, in: workspace, from: nil)
            }
            #expect(workspace.sheet == nil && draft.text == "Keep this")
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func restartAfterSessionProjectChangeKeepsTheOriginalProject() async throws {
        try await run(active: true) { workspace, peer, intent in
            let chat = workspace.chat
            let target = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            chat.drafts.drafts(for: target).draft.text = "Use this project"
            ChatDrafts.flushPendingWrites()
            await peer.clearSessionProject()
            let restored = ChatController()
            restored.bind(host: NativeHostStore(home: workspace.host.home, transport: peer))
            await restored.refresh()
            await restored.threadCreation.recovery?.value
            #expect(restored.main?.projectID == nil)
            #expect(restored.agent(for: target)?.projectID == "notes")
            let draft = restored.drafts.drafts(for: target).draft
            #expect(draft.text == "Use this project")
            try await restored.enqueue(draft.text, attachments: [], target: target, mode: "queue", from: draft).value
            #expect(await peer.writes == ["create_worker_thread", "send"])
            #expect(restored.agent(for: target)?.projectID == "notes")
        }
    }

    @Test func failedCreationNeverSendsOrCreatesAnotherConversation() async throws {
        for mode in [ThreadPeer.Mode.wrongReceipt, .loss] {
            try await run(mode) { workspace, peer, intent in
                let chat = workspace.chat
                let target = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
                let local = chat.drafts.drafts(for: target)
                local.draft.text = "Preserve me"
                let send = try chat.enqueue(local.draft.text, attachments: [], target: target, mode: "queue", from: local.draft)
                await #expect(throws: (any Error).self) { try await send.value }
                #expect(local.draft.text == "Preserve me" && local.deliveries.isEmpty)
                #expect(await peer.writes == ["create_worker_thread"])
                #expect(workspace.store.snapshot?.tasks.isEmpty == true)
                await workspace.host.refresh()
                try await chat.enqueue(local.draft.text, attachments: [], target: target, mode: "queue", from: local.draft).value
                #expect(await peer.writes == ["create_worker_thread", "send"])
                #expect(await peer.sent?.target == target)
            }
        }
    }

    @Test func onlyTheSubmittedDraftBecomesAnAgentAndKeepsItsSettingsAndReferences() async throws {
        try await run { workspace, peer, intent in
            let chat = workspace.chat
            let first = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            let local = chat.drafts.drafts(for: first)
            let file = workspace.host.home.deletingLastPathComponent().appending(path: "sample.txt")
            try Data("fixture".utf8).write(to: file)
            let attachment = try ChatAttachmentStore(home: workspace.host.home).importAttachment(.file(file))
            local.draft.attachments = [attachment]
            let second = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            #expect(second != first)
            let other = chat.drafts.drafts(for: second)
            let reference = ChatReference(id: "ref", name: "Main", role: "orchestrator", sessionTitle: "Example",
                                          state: "idle", updatedAtMs: 1, currentSession: true)
            other.draft.chatReferences = [reference]
            let blank = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            #expect(blank != first && blank != second)
            #expect(workspace.showAgent(first))
            let state = try #require(workspace.host.snapshot)
            let review = AgentSettings(agent: try #require(state.settingsAgent(first)), snapshot: state)
            let choice = ModelChoice(harness: .codex, model: "compact", effort: "default")
            try await review.saveComposerChoice(choice, host: workspace.host)
            let agent = try #require(workspace.host.snapshot?.settingsAgent(first))
            let search = try #require(ChatReferencePage.Search(host: workspace.host, agent: agent,
                                                               token: nil, anchors: [], filter: ""))
            let page = try await ChatReferencePage.read(search, host: workspace.host, agent: agent)
            #expect(page.rows == [reference])
            #expect(agent.preferences?.model == "compact")
            #expect(workspace.showAgent(second))
            #expect(workspace.showAgent(first))
            #expect(local.draft.attachments == [attachment])
            #expect(await peer.writes.isEmpty)
            local.draft.text = "First message"
            local.draft.chatReferences = [reference]
            try await chat.enqueue(local.draft.text, attachments: [attachment], target: first, mode: "queue",
                                   from: local.draft).value
            #expect(await peer.writes == ["create_worker_thread", "add_attachment", "send"])
            #expect(await peer.choice?.model == "compact")
            #expect(await peer.sent?.target == first)
            #expect(await peer.sent?.attachments == ["attachment"])
            #expect(await peer.sent?.chatReferenceIDs == ["ref"])
            #expect(workspace.store.snapshot?.tasks.map(\.nativeTarget) == [first])
            #expect(workspace.store.snapshot?.currentGraphAgents == [PortfolioTask.key(for: first)])
            #expect(chat.agent(for: first)?.name == "Message review")
            #expect(chat.agent(for: first)?.messages.first?.text == "First message")
            #expect(local.draft.text.isEmpty && local.draft.attachments.isEmpty && local.draft.chatReferences.isEmpty)
            #expect(other.draft.chatReferences == [reference])
            #expect(workspace.host.snapshot?.draftNode(first) == nil)
            #expect(workspace.host.snapshot?.draftNode(second) != nil)
        }
    }

    @Test func rejectedFirstSendRestoresInputAndRetryUsesOnlyTheSameWorker() async throws {
        try await run(.failSend) { workspace, peer, intent in
            let chat = workspace.chat
            let first = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            let local = chat.drafts.drafts(for: first)
            local.draft.text = "Please retry"
            let send = try chat.enqueue(local.draft.text, attachments: [], target: first, mode: "queue", from: local.draft)
            await #expect(throws: ChatFailure.self) { try await send.value }
            #expect(local.draft.text == "Please retry")
            #expect(local.deliveries.isEmpty)
            #expect(workspace.store.snapshot?.tasks.isEmpty == true)
            try await chat.enqueue(local.draft.text, attachments: [], target: first, mode: "queue", from: local.draft).value
            #expect(await peer.writes == ["create_worker_thread", "send", "send"])
            #expect(await peer.sent?.target == first)
            #expect(workspace.store.snapshot?.tasks.count == 1)
        }
    }

    @Test func lostSendStaysUnconfirmedAndCannotBeDiscardedOrReused() async throws {
        try await run(.loseSend) { workspace, peer, intent in
            let chat = workspace.chat
            let target = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            let local = chat.drafts.drafts(for: target)
            local.draft.text = "Check the submission"
            let send = try chat.enqueue(local.draft.text, attachments: [], target: target, mode: "queue", from: local.draft)
            await #expect(throws: ChatFailure.self) { try await send.value }
            #expect(local.deliveries.first?.state == .uncertain && !local.canDiscardThread)
            #expect(await peer.writes == ["create_worker_thread", "send"])
        }
    }

    @Test func clearingAndDiscardingLeaveOtherDraftsUntouched() async throws {
        try await run { workspace, peer, intent in
            let chat = workspace.chat
            let first = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            let local = chat.drafts.drafts(for: first)
            local.draft.text = "Draft A"
            let second = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            let other = chat.drafts.drafts(for: second)
            other.draft.text = "Draft B"
            other.draft.text = ""
            workspace.showPrimaryChat()
            #expect(!chat.drafts.hasInput(for: second))
            #expect(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent) == second)
            other.draft.text = "Keep"
            let stale = Workspace.DiscardThreadDraft(target: first, version: local.draft.archiveVersion)
            local.draft.text = "Revision"
            #expect(throws: NativeHostError.self) { try workspace.discardThreadDraft(stale) }
            try workspace.discardThreadDraft(.init(target: first, version: local.draft.archiveVersion))
            #expect(!chat.drafts.hasInput(for: first))
            #expect(other.draft.text == "Keep")
            let saved = await chat.drafts.savedWorkerThreads()
            #expect(saved.map(\.agent.target) == [second])
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func lateFirstSendCannotStealAnotherSelectionOrConsumeItsDraft() async throws {
        try await run(.delayCreate) { workspace, peer, intent in
            let chat = workspace.chat
            let first = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            let local = chat.drafts.drafts(for: first)
            local.draft.text = "Send me"
            let send = try chat.enqueue(local.draft.text, attachments: [], target: first, mode: "queue", from: local.draft)
            for await _ in peer.started.stream { break }
            let second = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            let other = chat.drafts.drafts(for: second)
            other.draft.text = "Leave me"
            peer.resume.continuation.yield(())
            try await send.value
            #expect(workspace.sheet?.agent?.node.hostAgent?.target == second)
            #expect(other.draft.text == "Leave me" && local.draft.text.isEmpty)
        }
    }

    @Test func draftsWidgetOpensTheRightUnsentThreadWithoutExposingItsContents() async throws {
        try await run { workspace, peer, intent in
            let chat = workspace.chat
            let first = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            chat.drafts.drafts(for: first).draft.text = "Unpublished notes"
            let second = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            let reference = ChatReference(id: "ref", name: "Confidential chat", role: "orchestrator",
                                          sessionTitle: "Example", state: "idle", updatedAtMs: 1, currentSession: true)
            chat.drafts.drafts(for: second).draft.chatReferences = [reference]
            let blank = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            workspace.sheet = nil
            chat.drafts.drafts(for: intent.target).draft.text = "Private control"
            let context = WidgetContext(workspace: workspace, snapshot: try #require(workspace.store.snapshot),
                                        size: CGSize(width: 272, height: 204), collapsed: false, stale: false)
            let view = HostedView(DraftsQueuesWidget(context: context).environment(\.accessibilityEnabled, true),
                                  width: 272, height: 204)
            defer { view.close() }
            try await view.wait(for: "existing chat link") { view.widgetElements().contains { $0.label == "Main" } }
            let links = view.widgetElements().filter { $0.value == "1 draft" }
            #expect(links.count == 3)
            #expect(links.allSatisfy {
                let text = $0.label + $0.value + $0.help
                return !text.contains("Unpublished") && !text.contains("Confidential") && !text.contains("Private")
            })
            let state = try #require(workspace.host.snapshot)
            let suffixes = PortfolioSnapshot.threadSuffixes(state.threadPreviews)
            let suffix = try #require(suffixes[second.conversationID])
            let button = try #require(links.first { $0.label == "Thread · " + suffix })
            try button.press()
            try await view.wait(for: "exact unsent editor") { workspace.sheet?.agent?.node.threadDraft?.target == second }
            #expect(chat.drafts.drafts(for: second).draft.chatReferences == [reference])
            #expect(!chat.drafts.hasInput(for: blank))
            #expect(workspace.store.snapshot?.tasks.isEmpty == true)
            #expect(await peer.writes.isEmpty)
            workspace.sheet = nil
            chat.drafts.drafts(for: second).draft.chatReferences = []
            try await view.wait(for: "empty editor removed from widget") {
                view.widgetElements().filter { $0.value == "1 draft" }.count == 2
            }
        }
    }

    @Test func restoredDraftRecoversModelControlsWhenTheProviderBecomesReady() async throws {
        try await run { workspace, peer, intent in
            let chat = workspace.chat
            let target = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            chat.drafts.drafts(for: target).draft.text = "Unsent before the update"
            let state = try #require(workspace.host.snapshot)
            let review = AgentSettings(agent: try #require(state.settingsAgent(target)), snapshot: state)
            try await review.saveComposerChoice(.init(harness: .codex, model: "compact", effort: "default"),
                                                host: workspace.host)
            ChatDrafts.flushPendingWrites()

            await peer.setWorkerCatalog(ready: false)
            let restored = ChatController()
            let host = NativeHostStore(home: workspace.host.home, transport: peer)
            restored.bind(host: host)
            await host.refresh()
            await restored.threadCreation.recovery?.value
            let offline = try #require(host.snapshot?.settingsAgent(target))
            #expect(offline.preferences?.editable == false)
            #expect(restored.drafts.drafts(for: target).draft.text == "Unsent before the update")

            let footer = ComposerSessionFooter(host: host, recipient: offline,
                draft: restored.drafts.drafts(for: target).draft, editorID: "worker-composer",
                writable: true, modelEditor: .constant(nil))
            let view = HostedView(footer.padding(12).background(AstraStyle.base)
                .environment(\.colorScheme, .dark).environment(\.accessibilityEnabled, true), width: 286, height: 60)
            defer { view.close() }
            @MainActor func controls(enabled: Bool) -> Bool {
                let ids = ["worker-composer-model", "worker-composer-effort"]
                let buttons = view.widgetElements().filter { ids.contains($0.id) }
                return buttons.count == 2 && buttons.allSatisfy { $0.isEnabled == enabled }
            }
            await peer.setWorkerCatalog(ready: true, denyPreview: true)
            await host.refresh()
            await restored.threadCreation.recovery?.value
            try await view.wait(for: "host confirmation required") { controls(enabled: false) }
            await peer.setWorkerCatalog(ready: true, denyPreview: true)
            await host.refresh()
            await restored.threadCreation.recovery?.value
            #expect(await peer.previews.count == 3)
            await peer.setWorkerCatalog(ready: false)
            await host.refresh()
            await peer.setWorkerCatalog(ready: true)
            await host.refresh()
            await restored.threadCreation.recovery?.value
            try await view.wait(for: "restored model and effort") { controls(enabled: true) }
            let live = try #require(host.snapshot)
            let agent = try #require(live.settingsAgent(target))
            let editor = AgentSettings(agent: agent, snapshot: live)
            #expect(editor.restriction == nil)
            #expect(editor.choice?.model == "compact")
            #expect(editor.permission == .readOnly)
            #expect(restored.drafts.drafts(for: target).draft.text == "Unsent before the update")
            #expect(await peer.writes.isEmpty)
            let requests = await peer.previews
            #expect(requests.count == 4 && Set(requests).count == 1)
            await peer.setWorkerCatalog(ready: true)
            await host.refresh()
            await restored.threadCreation.recovery?.value
            #expect(await peer.previews == requests)
            try await editor.saveComposerChoice(.init(harness: .codex, model: "compact", effort: "low"),
                                                host: host)
            #expect(host.snapshot?.settingsAgent(target)?.preferences?.effort == "low")
            #expect(restored.drafts.drafts(for: target).draft.text == "Unsent before the update")
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func restartRestoresPopulatedDraftsAndSettingsOnlyInTheirOwnSession() async throws {
        try await run { workspace, peer, intent in
            let chat = workspace.chat
            let first = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            chat.drafts.drafts(for: first).draft.text = "Remember this draft"
            let state = try #require(workspace.host.snapshot)
            let review = AgentSettings(agent: try #require(state.settingsAgent(first)), snapshot: state)
            try await review.saveComposerChoice(.init(harness: .codex, model: "compact", effort: "default"),
                                                host: workspace.host)
            let second = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            let reference = ChatReference(id: "ref", name: "Main", role: "orchestrator", sessionTitle: "Example",
                                          state: "idle", updatedAtMs: 1, currentSession: true)
            chat.drafts.drafts(for: second).draft.chatReferences = [reference]
            let blank = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
            ChatDrafts.flushPendingWrites()

            await peer.switchSession()
            let host = NativeHostStore(home: workspace.host.home, transport: peer)
            let restored = ChatController()
            restored.bind(host: host)
            await host.refresh()
            await restored.threadCreation.recovery?.value
            #expect(host.snapshot?.threadPreviews.isEmpty == true)
            #expect(await peer.previews.count == 3)
            await peer.switchSession()
            await host.refresh()
            await restored.threadCreation.recovery?.value
            let saved = try #require(host.snapshot)
            #expect(Set(saved.threadPreviews.map(\.target)) == [first, second])
            #expect(saved.draftNode(blank) == nil)
            #expect(saved.settingsAgent(first)?.preferences?.model == "compact")
            #expect(restored.drafts.drafts(for: first).draft.text == "Remember this draft")
            #expect(restored.drafts.drafts(for: second).draft.chatReferences == [reference])
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func clearingManyDraftsReusesOnlyTheSelectedBlank() async throws {
        try await run { workspace, peer, intent in
            let chat = workspace.chat
            var targets: [NativeTarget] = []
            for index in 0..<8 {
                let target = try #require(try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent))
                targets.append(target)
                chat.drafts.drafts(for: target).draft.text = "Draft \(index)"
            }
            for target in targets.dropFirst() {
                #expect(workspace.showAgent(target))
                chat.drafts.drafts(for: target).draft.text = ""
            }
            for _ in 0..<5 {
                let next = try await chat.threadCreation.open(intent, in: workspace, from: workspace.sheet?.agent)
                #expect(next == targets.last)
            }
            #expect(workspace.host.snapshot?.threadPreviews.map(\.target) == [targets[0], targets[7]])
            #expect(chat.drafts.drafts(for: targets[0]).draft.text == "Draft 0")
            #expect(await peer.previews.count == 8)
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func discardRejectsANewerVersionSavedInAnotherWindow() async throws {
        try await run { workspace, _, intent in
            let chat = workspace.chat
            let first = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            let local = chat.drafts.drafts(for: first)
            local.draft.text = "Reviewed"
            ChatDrafts.flushPendingWrites()
            let request = Workspace.DiscardThreadDraft(target: first, version: local.draft.archiveVersion)
            let other = ChatDraftShelf()
            other.bind(home: workspace.host.home)
            other.drafts(for: first).draft.text = "Newer"
            ChatDrafts.flushPendingWrites()
            #expect(throws: WorkspaceFailure.self) { try workspace.discardThreadDraft(request) }
            #expect(local.draft.text == "Reviewed")
            let saved = ChatDraftShelf()
            saved.bind(home: workspace.host.home)
            #expect(saved.drafts(for: first).draft.text == "Newer")
        }
    }

    @Test func exitAfterStagingFirstSendUsesInspectionBeforeAllowingRetry() async throws {
        try await run { workspace, peer, intent in
            let chat = workspace.chat
            let target = try #require(try await chat.threadCreation.open(intent, in: workspace, from: nil))
            let source = chat.drafts.drafts(for: target)
            source.draft.text = "Inspect before resubmitting"
            let message = ChatDelivery(id: "first", text: source.draft.text, attachments: [], timestamp: .now)
            try source.stage(message, from: source.draft, replacing: nil)
            try await source.beginSend(message.id)

            let restored = ChatController()
            restored.bind(host: NativeHostStore(home: workspace.host.home, transport: peer))
            await restored.refresh()
            await restored.threadCreation.recovery?.value
            let agent = try #require(restored.agent(for: target))
            let local = restored.drafts.drafts(for: target)
            let pending = try #require(local.deliveries.first)
            #expect(pending.state == .uncertain && !local.canDiscardThread)
            #expect(await peer.writes.isEmpty)
            restored.checkDelivery(pending.row(in: agent), for: agent)
            let limit = ContinuousClock.now + .seconds(4)
            while local.deliveries.first?.state == .checking, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await peer.writes == ["create_worker_thread", "inspect_send"])
            #expect(local.deliveries.first?.state == .failed)
            local.restoreFailed(message.id)
            #expect(local.draft.text == message.text)
            #expect(await peer.sent == nil)
        }
    }

    @Test func legacyPlaceholdersHideOnlyWithEvidenceAndRetainSavedInput() async throws {
        try await run { workspace, peer, _ in
            let legacy = ThreadPeer.thread("thread-old-3").target
            let saved = ChatDraftShelf()
            saved.bind(home: workspace.host.home)
            saved.drafts(for: legacy).draft.text = "Retain this older draft"
            ChatDrafts.flushPendingWrites()
            await peer.addLegacyThreads()
            await workspace.host.refresh()
            let snapshot = try #require(workspace.store.snapshot)
            #expect(Set(snapshot.tasks.map(\.taskID)) == ["thread-real", "thread-unverified"])
            #expect(GraphModel(snapshot).nodes.count == 3)
            #expect(workspace.chat.drafts.hasInput(for: legacy))
            #expect(workspace.showAgent(legacy))
            #expect(workspace.chat.drafts.drafts(for: legacy).draft.text == "Retain this older draft")
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func scopedProviderChoiceKeepsTheEditorAndStopsAtFirstMessage() throws {
        let main = ChatFixture.agent()
        let first = ThreadPeer.thread("thread-one")
        var snapshot = ChatFixture.projection([main, first])
        var alternate = NativeProviderInfo(id: "claude", state: "connected")
        alternate.roles = ["worker"]
        alternate.models = ["test-model"]
        alternate.authSource = "cli"
        alternate.supportsCLILogin = true
        alternate.account = "fixture"
        alternate.version = "1"
        snapshot.providers.append(alternate)
        #expect(AgentSettings(agent: first, snapshot: snapshot).eligible.map(\.id) == ["codex", "claude"])
        func node(_ agent: NativeAgent) throws -> GraphNode {
            snapshot.agents = [main, agent]
            let portfolio = try PortfolioSnapshot(native: snapshot, home: FileManager.default.temporaryDirectory)
            return try #require(GraphModel(portfolio).byID[PortfolioTask.key(for: agent.target)])
        }
        let selection = GraphAgentSelection(node: try node(first))
        var next = ThreadPeer.thread(first.id, provider: "claude", revision: 2)
        #expect(selection.matches(try node(next)))
        selection.adoptHandoff(try node(next))
        next.messages = [NativeMessage(id: "1", role: "user", text: "Start", status: "sent")]
        #expect(selection.matches(try node(next)))
        #expect(AgentSettings(agent: next, snapshot: snapshot).eligible.map(\.id) == ["claude"])
        #expect(!next.changedThreadProvider(from: first))
    }
}
