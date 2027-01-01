import SwiftUI

extension NativeTarget {
    var isWorkerThread: Bool { taskID == conversationID && conversationID.hasPrefix("thread-") }
}

extension NativeAgent {
    var isIndividual: Bool { role == "worker" && parentID == nil && target.isWorkerThread }

    var canChooseThreadProvider: Bool {
        isIndividual && messages.isEmpty && !historyTruncated && queue.isEmpty &&
            target.sessionID == nil && target.turnID == nil && state == "idle" &&
            !paused && !archived && hasPendingEffects != true
    }

    /// A preference change before the first message keeps the same editor.
    /// Once a turn starts, only the ordinary handoff path can change providers.
    func changedThreadProvider(from previous: NativeAgent) -> Bool {
        guard previous.canChooseThreadProvider, canChooseThreadProvider,
              previous.target == target, previous.projectID == projectID, previous.provider != provider,
              let old = previous.preferences, let next = preferences else { return false }
        return old.providers?.contains(provider) == true && next.revision > old.revision
    }
}

/// The read-only preview and the first Send use the same root, project and request ID.
struct WorkerThreadIntent: Encodable, Sendable, Equatable {
    let target: NativeTarget
    let expectedWorkspaceSessionID: String
    var projectID: String?
    var choice: WorkerThreadChoice?

    init?(_ state: NativeHostSnapshot?) {
        guard let state, let main = state.main, let session = state.workspaceSessionID,
              !main.archived, !state.readOnly, state.validSessionDirectory else { return nil }
        target = main.target
        expectedWorkspaceSessionID = session
        projectID = main.projectID
    }
}

struct WorkerThreadChoice: Codable, Sendable, Equatable {
    let provider, account, model: String
    let effort: String?
    let options: [String: String]?
    let permission: String
    let pinReadOnly: Bool?
}

/// Private editor metadata. The existing shelf alone owns the actual content,
/// attachments, references and pending deliveries, including during promotion.
struct WorkerThreadDraft: Codable, Sendable, Equatable {
    let session: String
    let createdAt: Date
    let workerDefault: String?
    var agent: NativeAgent
    var choice: WorkerThreadChoice?

    var requestID: String { String(agent.id.dropFirst("thread-".count)) }

    var valid: Bool {
        agent.canChooseThreadProvider && agent.preferences != nil && agent.id.hasPrefix("thread-draft-") &&
            UUID(uuidString: String(agent.id.dropFirst("thread-draft-".count))) != nil
    }

    mutating func apply(_ next: WorkerThreadChoice) throws {
        guard let old = agent.preferences, old.revision < .max else { throw NativeHostError.stale }
        let pinned = next.pinReadOnly == true || (choice?.pinReadOnly == true && next.permission == "read_only")
        let limit = pinned || old.permission != next.permission ? next.permission : old.workerPermissionLimit
        let inherited = workerDefault.flatMap(AgentPermission.init(rawValue:))
        let ceiling = limit.flatMap(AgentPermission.init(rawValue:))
        let effective = inherited?.expands(ceiling) == true ? limit : workerDefault
        var preferences = NativePreferences(model: next.model, effort: next.effort, permission: next.permission,
            permissions: old.permissions, editable: old.editable, revision: old.revision + 1,
            providers: old.providers, workerPermission: effective,
            workerPermissionLimit: limit, options: next.options)
        preferences.reason = old.reason
        agent.preferences = preferences
        agent.provider = next.provider
        agent.requestedModel = next.model
        choice = WorkerThreadChoice(provider: next.provider, account: next.account, model: next.model,
                                    effort: next.effort, options: next.options, permission: next.permission,
                                    pinReadOnly: pinned ? true : nil)
    }
}

extension NativeHostSnapshot {
    var composerRecipients: [NativeAgent] { threadPreviews.isEmpty ? agents : agents + threadPreviews }
    fileprivate var hasWorkerCatalog: Bool { providers.contains { $0.roles?.contains("worker") == true } }

    func hasEditor(_ target: NativeTarget, provider: String? = nil) -> Bool {
        (chatAgents + threadPreviews).contains {
            $0.target == target && (provider == nil || $0.provider == provider)
        }
    }

    /// Require affirmative host evidence of an unused queue as well as a
    /// clean current projection. Old clients never hide an ambiguous row.
    func isEmptyThread(_ agent: NativeAgent) -> Bool {
        guard !emptyWorkerThreads.isEmpty, agent.canChooseThreadProvider, emptyWorkerThreads.contains(agent.id),
              !agent.graphHidden, agent.actualModel == nil, agent.savedImages.isEmpty,
              agent.completedAtMs == nil, agent.followUpMessageID == nil, !agent.handoffPending,
              !agents.contains(where: { $0.parentID == agent.id }),
              !sideChats.contains(where: { $0.parentID == agent.id }),
              !questions.contains(where: { $0.target.conversationID == agent.id }),
              !modelRequests.contains(where: { $0.target.conversationID == agent.id }),
              !evidence.contains(where: { $0.target?.conversationID == agent.id }) else { return false }
        return true
    }

    var threadEditors: [NativeAgent] { threadPreviews + agents.filter(isEmptyThread) }

    func draftNode(_ target: NativeTarget) -> GraphNode? {
        guard target.isWorkerThread, let agent = threadPreviews.first(where: { $0.target == target })
            ?? agents.first(where: { $0.target == target && isEmptyThread($0) }) else { return nil }
        return GraphNode(id: PortfolioTask.key(for: target), parentID: nil, title: agent.name,
                         subtitle: "Unsent draft", role: "Individual thread", symbol: "pencil",
                         status: .waiting, statusLabel: "Draft", isHistorical: false, threadDraft: agent)
    }
}

@MainActor @Observable final class WorkerThreadCreation {
    private(set) var pending = false
    private var editors: [WorkerThreadDraft] = []
    @ObservationIgnored private weak var shelf: ChatDraftShelf?
    @ObservationIgnored private(set) var recovery: Task<Void, Never>?
    @ObservationIgnored private var indexed = false
    @ObservationIgnored private var checkedLegacy = Set<ChatDraftKey>()
    @ObservationIgnored private var checkedAfterConnection = Set<NativeTarget>()
    @ObservationIgnored private var archived: [WorkerThreadDraft] = []

    func bind(_ shelf: ChatDraftShelf) {
        self.shelf = shelf
    }

    func previews(in state: NativeHostSnapshot) -> [NativeAgent] {
        guard !editors.isEmpty else { return [] }
        let ids = Set(state.agents.map(\.id))
        return editors.compactMap { record in
            let agent = record.agent
            guard record.session == state.workspaceSessionID, agent.target.homeID == state.homeID,
                  agent.target.ownerID == state.ownerID, agent.target.epoch == state.main?.target.epoch,
                  !ids.contains(agent.id) else { return nil }
            return agent
        }
    }

    private func install(_ record: WorkerThreadDraft) {
        let local = shelf?.drafts(for: record.agent.target)
        local?.bindThread(record)
        editors.append(record)
    }

    func forget(_ target: NativeTarget) {
        editors.removeAll { $0.agent.target == target }
        checkedAfterConnection.remove(target)
        shelf?.releaseBlank(target)
    }

    func choose(_ choice: WorkerThreadChoice, for original: NativeAgent) throws {
        guard let index = editors.firstIndex(where: { $0.agent == original }),
              let local = shelf?.drafts(for: original.target), local.deliveries.isEmpty else {
            throw NativeHostError.stale
        }
        try editors[index].apply(choice)
        local.bindThread(editors[index])
    }

    private struct Preview: Decodable {
        struct Value: Decodable {
            let agent: NativeAgent
            let workspace_session_id: String
        }
        let value: Value
    }

    private func preview(_ intent: WorkerThreadIntent, id: String, host: NativeHostStore,
                         restoring prior: WorkerThreadDraft? = nil) async throws -> WorkerThreadDraft {
        // Changing the session project only affects future blank editors.
        var request = intent
        if let prior { request.projectID = prior.agent.projectID }
        let reply: Preview = try await host.request("preview_worker_thread", request, id: id)
        let agent = reply.value.agent
        var record = WorkerThreadDraft(session: intent.expectedWorkspaceSessionID, createdAt: prior?.createdAt ?? Date(),
                                      workerDefault: agent.preferences?.workerPermission, agent: agent)
        guard record.valid, record.requestID == id, reply.value.workspace_session_id == record.session,
              agent.target.homeID == intent.target.homeID, agent.target.ownerID == intent.target.ownerID,
              agent.target.epoch == intent.target.epoch, agent.projectID == request.projectID,
              WorkerThreadIntent(host.snapshot) == intent, host.hasLiveSnapshot,
              host.snapshot?.agents.contains(where: { $0.id == agent.id }) == false else {
            throw NativeHostError.stale
        }
        if let choice = prior?.choice { try record.apply(choice) }
        return record
    }

    // An editor can be restored before installation verification finishes.
    // Only the host can confirm that the choice is now editable.
    private func awaitingCatalog(in state: NativeHostSnapshot) -> [WorkerThreadDraft] {
        guard !editors.isEmpty, state.hasWorkerCatalog else { return [] }
        return editors.filter {
            $0.session == state.workspaceSessionID && $0.agent.preferences?.providers?.isEmpty == true
                && $0.agent.preferences?.editable == false && !checkedAfterConnection.contains($0.agent.target)
        }
    }

    // Drafts remain separate from the live agent inventory. After a host
    // restart, reissue a read-only preview before accepting any saved choice.
    func reconcile(_ state: NativeHostSnapshot, host: NativeHostStore) {
        guard let intent = WorkerThreadIntent(state), let shelf else { return }
        let ids = Set(state.agents.map(\.id))
        for agent in state.agents where state.isEmptyThread(agent) && checkedLegacy.insert(ChatDraftKey(agent.target)).inserted {
            shelf.loadIfSaved(agent.target)
        }
        for record in editors where record.session == intent.expectedWorkspaceSessionID {
            if ids.contains(record.agent.id) {
                shelf.drafts(for: record.agent.target).bindThread(nil)
            } else if record.agent.target.ownerID != state.ownerID || record.agent.target.epoch != intent.target.epoch {
                if shelf.hasInput(for: record.agent.target) { archived.append(record) }
            } else { continue }
            editors.removeAll { $0.agent.id == record.agent.id }
            checkedAfterConnection.remove(record.agent.target)
        }
        archived.removeAll { ids.contains($0.agent.id) }
        if !state.hasWorkerCatalog { checkedAfterConnection.removeAll() }
        guard recovery == nil, !indexed || !archived.isEmpty || !awaitingCatalog(in: state).isEmpty else { return }
        recovery = Task { [weak host, weak self] in
            guard let self, let host else { return }
            defer { recovery = nil }
            if !indexed {
                let saved = await shelf.savedWorkerThreads()
                let known = Set((editors + archived).map(\.agent.id))
                archived += saved.filter { !known.contains($0.agent.id) }
                indexed = true
            }
            // Bound startup to a single read-only request at a time. A
            // session switch invalidates an outstanding preview.
            var checked = Set<String>()
            while let current = host.snapshot, let intent = WorkerThreadIntent(current),
                  let record = archived.first(where: {
                      $0.session == intent.expectedWorkspaceSessionID && $0.agent.target.homeID == current.homeID &&
                          !checked.contains($0.agent.id)
                  }) {
                checked.insert(record.agent.id)
                if current.agents.contains(where: { $0.id == record.agent.id }) {
                    archived.removeAll { $0.agent.id == record.agent.id }
                    continue
                }
                guard let restored = try? await preview(intent, id: record.requestID, host: host, restoring: record),
                      ChatDraftKey(restored.agent.target) == ChatDraftKey(record.agent.target),
                      archived.contains(record) else { continue }
                archived.removeAll { $0.agent.id == record.agent.id }
                let local = shelf.drafts(for: restored.agent.target)
                if local.retainsThread { install(restored) }
            }
            await refreshLockedEditors(host, shelf: shelf)
        }
    }

    private func refreshLockedEditors(_ host: NativeHostStore, shelf: ChatDraftShelf) async {
        guard let current = host.snapshot, let intent = WorkerThreadIntent(current) else { return }
        for record in awaitingCatalog(in: current) {
            let target = record.agent.target
            // Bound retries even when the account is visible but the host
            // still denies the editor. Never move an in-flight first send.
            guard WorkerThreadIntent(host.snapshot) == intent, host.snapshot?.hasWorkerCatalog == true,
                  checkedAfterConnection.insert(target).inserted,
                  let fresh = try? await preview(intent, id: record.requestID, host: host, restoring: record),
                  fresh.agent.target == target, fresh.agent.provider == record.agent.provider,
                  fresh.agent.preferences?.editable == true,
                  fresh.agent.preferences?.permission == record.agent.preferences?.permission,
                  fresh.agent.preferences?.workerPermissionLimit == record.agent.preferences?.workerPermissionLimit,
                  let index = editors.firstIndex(of: record) else { continue }
            let local = shelf.drafts(for: target)
            guard local.deliveries.isEmpty, !local.current.busy, !local.current.changingSettings else { continue }
            editors[index] = fresh
            local.bindThread(fresh)
        }
    }

    func open(_ intent: WorkerThreadIntent, in workspace: Workspace,
              from selection: GraphAgentSelection?) async throws -> NativeTarget? {
        guard !pending else { return nil }
        pending = true
        defer { pending = false }
        let host = workspace.host
        let chat = workspace.chat
        let route = workspace.chatSelection.routeID
        func stillWanted() -> Bool {
            !Task.isCancelled && workspace.displayedSessionID == intent.expectedWorkspaceSessionID &&
                workspace.chatSelection.routeID == route && workspace.canStartThread(from: selection)
        }
        guard let before = await host.readySnapshot(for: intent.target), stillWanted(),
              WorkerThreadIntent(before) == intent, let portfolio = workspace.store.snapshot,
              portfolio.primary?.nativeTarget == intent.target else { throw NativeHostError.stale }
        let source = selection?.node.hostAgent?.target ?? intent.target
        let editor = chat.displayedAgent(for: source)?.target ?? source
        guard !chat.drafts.hasInput(for: editor) || chat.drafts.canLeave(editor) else {
            throw WorkspaceFailure("Check that the current draft is saved before starting a new thread.")
        }

        let target: NativeTarget
        let blanks = before.threadPreviews.filter {
            $0.projectID == intent.projectID && !chat.drafts.drafts(for: $0.target).retainsThread
        }
        if let blank = blanks.first(where: { $0.target == editor }) ?? blanks.first {
            target = blank.target
            for extra in blanks where extra.target != target { forget(extra.target) }
        } else {
            let record = try await preview(intent, id: "draft-" + UUID().uuidString, host: host)
            guard stillWanted() else { return nil }
            install(record)
            target = record.agent.target
        }
        guard stillWanted() else { return nil }
        let opened = selection.map { workspace.openThread(target, from: $0, in: portfolio) } ?? workspace.showAgent(target)
        guard opened else {
            throw WorkspaceFailure("Check that the previous draft is saved before switching.")
        }
        return target
    }

    /// The archived delivery is already durable. Create exactly this draft's
    /// destination once, then let the ordinary Send path own all message I/O.
    func materialize(_ original: NativeAgent, host: NativeHostStore) async throws {
        guard let record = editors.first(where: { $0.agent.target == original.target }) else { return }
        guard record.agent == original, var intent = WorkerThreadIntent(host.snapshot),
              intent.expectedWorkspaceSessionID == record.session,
              let before = await host.readySnapshot(for: intent.target), WorkerThreadIntent(before) == intent,
              before.threadPreviews.contains(original) else { throw NativeHostError.stale }
        if let project = original.projectID, !before.projects.contains(where: { $0.id == project }) {
            throw ChatFailure.unavailable("The project for this draft is unavailable. Reconnect it before sending.")
        }
        intent.projectID = original.projectID
        intent.choice = record.choice
        let receipt: NativeReceipt = try await host.request("create_worker_thread", intent, id: record.requestID)
        guard receipt.status == "saved", receipt.id == record.requestID, receipt.message == original.id,
              receipt.cursor > before.cursor, let current = host.snapshot, current.cursor >= receipt.cursor,
              current.workspaceSessionID == record.session, current.ownerID == before.ownerID,
              let agent = current.agents.first(where: { $0.target == original.target }),
              agent.isIndividual, agent.canChooseThreadProvider, agent.projectID == original.projectID,
              agent.provider == original.provider, agent.preferences?.model == original.preferences?.model,
              agent.preferences?.effort == original.preferences?.effort,
              agent.preferences?.options == original.preferences?.options,
              agent.preferences?.permission == original.preferences?.permission,
              agent.preferences?.workerPermissionLimit == original.preferences?.workerPermissionLimit else {
            throw ChatFailure.unavailable("The thread changed before sending. Review its settings and try again.")
        }
    }
}

extension Workspace {
    struct DiscardThreadDraft {
        let target: NativeTarget
        let version: UUID?
    }

    func discardThreadDraft(_ request: DiscardThreadDraft) throws {
        let target = request.target
        guard host.isReady, host.snapshot?.draftNode(target) != nil, !chat.workspaceSelection.switching,
              !chat.threadCreation.pending else { throw NativeHostError.stale }
        let local = chat.drafts.drafts(for: target)
        guard local.draft.archiveVersion == request.version else { throw NativeHostError.stale }
        try local.discardThread()
        chat.threadCreation.forget(target)
        if sheet?.agent?.node.threadDraft?.target == target { showPrimaryChat() }
    }

    func canStartThread(from selection: GraphAgentSelection?) -> Bool {
        guard !demo, home == host.home, setupHomeID == nil, !findingAgent, displayedSessionID != nil,
              store.hasLiveProjection, !chat.workspaceSelection.switching else { return false }
        if let selection { return sheet?.agent === selection }
        return sheet == nil
    }
}

struct NewThreadButton<Label: View>: View {
    let workspace: Workspace
    let selection: GraphAgentSelection?
    var onOpen: (NativeTarget) -> Void = { _ in }
    @ViewBuilder let label: () -> Label
    @State private var failure: String?

    var body: some View {
        let creation = workspace.chat.threadCreation
        let session = workspace.displayedSessionID
        Button {
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            guard !creation.pending, session == workspace.displayedSessionID,
                  workspace.canStartThread(from: selection),
                  let intent = WorkerThreadIntent(workspace.host.snapshot) else { return }
            Task {
                do {
                    if let target = try await creation.open(intent, in: workspace, from: selection) {
                        onOpen(target)
                    }
                } catch {
                    guard workspace.sheet?.agent === selection, workspace.displayedSessionID == session else { return }
                    failure = error.localizedDescription
                }
            }
        } label: { label() }
        .accessibilityLabel("New Thread")
        .help(creation.pending ? "Creating thread…" : "New Thread")
        .disabled(creation.pending || !workspace.canStartThread(from: selection))
        .astraAlert("Couldn’t open a new thread", isPresented: Binding(presenting: $failure),
                    presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(verbatim: message)
        }
    }
}
