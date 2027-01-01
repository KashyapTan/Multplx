import Combine
import Foundation

enum ChatHarness: String, CaseIterable, Identifiable, Codable, Sendable {
    case codex, claude, cursor
    var id: Self { self }
    var displayName: String { rawValue.capitalized }
}

enum ChatFailure: LocalizedError {
    case unavailable(String)
    case uncertain(String)
    case rejectedImport(String)
    case attachment(UUID, String, supportedBy: String? = nil)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason), .uncertain(let reason), .rejectedImport(let reason),
             .attachment(_, let reason, _): reason
        }
    }

    var isDeliveryUnconfirmed: Bool {
        if case .uncertain = self { return true }
        return false
    }
}

extension NativeAgent {
    var isFailedWorker: Bool { target.taskID != "main" && !isIndividual && state == "failed" }
    var isWorking: Bool { ["starting", "busy"].contains(state) }
    var canInterrupt: Bool { isWorking || (state == "blocked" && target.turnID != nil) }
    var canResumeQueue: Bool {
        sideSourceUnavailable != true && !handoffPending && reportingBlocker == nil && paused &&
            ["idle", "interrupted", "failed", "completed"].contains(state)
    }
}

/// Drafts survive a verified host restart. An in-flight operation, result or
/// confirmation belongs only to the assignment and host that initiated it.
struct ChatActionScope: Hashable {
    private let assignment: ChatDraftKey
    private let owner: String
    private let epoch: UInt64

    init(_ target: NativeTarget) {
        assignment = ChatDraftKey(target)
        owner = target.ownerID
        epoch = target.epoch
    }
}

@MainActor final class ChatController: ObservableObject {
    @Published private(set) var pendingPrompts: [NativeQuestion] = []
    @Published private(set) var primaryProvider: ChatHarness?
    private(set) var snapshot: NativeHostSnapshot?
    private struct Sender {
        let id: String
        let task: Task<Void, Error>
    }
    @Published private var sending: [String: Sender] = [:]
    @Published private var writing = Set<ChatActionScope>()
    private struct Outcome {
        let target: NativeTarget
        let text: String
        let failed: Bool
        let stop: Bool
    }
    @Published private var outcomes: [String: Outcome] = [:]
    private(set) var host: NativeHostStore?
    private var recoveredSelections: [String: (original: NativeTarget, current: NativeTarget)] = [:]
    let workspaceSelection = WorkspaceSessionSelection()
    private let unboundThreads = WorkerThreadCreation()
    var threadCreation: WorkerThreadCreation { host?.threadCreation ?? unboundThreads }
    let sideChats = SideChats()
    var hasChatWrites: Bool { !sending.isEmpty || !writing.isEmpty || sideChats.writing || threadCreation.pending }

    private struct ReplyKey: Hashable {
        let id: String
        let target: NativeTarget
    }
    private var replies: [ReplyKey: String] = [:]

    func replyDraft(for question: NativeQuestion) -> String {
        if snapshot?.workspaceSessionID != nil { return drafts.answerDraft(for: question)?.text ?? "" }
        return replies[ReplyKey(id: question.id, target: question.target)] ?? ""
    }

    func saveReplyDraft(_ text: String, for question: NativeQuestion) {
        if snapshot?.workspaceSessionID != nil {
            drafts.answerDraft(for: question)?.text = text
            return
        }
        let key = ReplyKey(id: question.id, target: question.target)
        replies[key] = text.isEmpty ? nil : text
    }
    let drafts = ChatDraftShelf()
    let threadSuggestions = ThreadSuggestions()
    let inboxDecisions = InboxDecisionState()
    let modelDecisions = ModelDecisionState()

    var main: NativeAgent? { snapshot?.main }
    var suggestedHarness: ChatHarness? { primaryProvider ?? .codex }
    var messages: [ChatMessage] { main.map(transcript) ?? [] }
    var isReady: Bool { host?.isReady == true }
    var hasLiveSnapshot: Bool { host?.hasLiveSnapshot == true }
    var problem: String? { host?.problem?.localizedDescription }

    func bind(host: NativeHostStore) {
        guard self.host == nil else { return }
        self.host = host
        modelDecisions.bind(host)
        drafts.bind(home: host.home)
        threadCreation.bind(drafts)
        host.addObserver { [weak self, weak host] snapshot in
            guard let self, let host else { return }
            // Always advance the authoritative cursor. A clock tick, unrelated
            // project or evidence update alone does not invalidate every chat.
            let before = self.snapshot
            if before?.ownerID != snapshot.ownerID || before?.homeID != snapshot.homeID
                || snapshot.promptSuggestionsEnabled != true {
                self.threadSuggestions.reset()
            }
            let changed = before?.promptSuggestionsEnabled != snapshot.promptSuggestionsEnabled
                || before?.workspaceSessionID != snapshot.workspaceSessionID
                || before?.agents != snapshot.agents || before?.questions != snapshot.questions
                || before?.providers != snapshot.providers || before?.modelRequests != snapshot.modelRequests
                || before?.service != snapshot.service || before?.readOnly != snapshot.readOnly
                || before?.ownerID != snapshot.ownerID || before?.homeID != snapshot.homeID
            if changed { self.objectWillChange.send() }
            self.snapshot = snapshot
            if changed { self.threadSuggestions.updateMain(snapshot, host: host) }
            self.threadCreation.reconcile(snapshot, host: host)
            let sidesChanged = before?.sideChats != snapshot.sideChats || before?.sideQuestions != snapshot.sideQuestions
            guard changed || sidesChanged else { return }
            if sidesChanged { self.sideChats.reconcile(snapshot) }
            self.drafts.reconcile(snapshot)
            self.replies = self.replies.filter { key, _ in
                snapshot.chatQuestions.contains {
                    $0.id == key.id && $0.target == key.target && ["pending", "unavailable"].contains($0.status)
                }
            }
            let provider = snapshot.main.flatMap { ChatHarness(rawValue: $0.provider) }
            if self.primaryProvider != provider { self.primaryProvider = provider }
            let prompts = snapshot.questions.filter { question in
                question.kind == "permission" && question.status == "pending" &&
                    !question.id.isEmpty && question.target.ownerID == snapshot.ownerID &&
                    snapshot.questions.filter { $0.target == question.target && $0.id == question.id }.count == 1 &&
                    snapshot.agents.contains { $0.target == question.target && $0.allowsConversation }
            }
            if self.pendingPrompts != prompts { self.pendingPrompts = prompts }
        }
    }

    func refresh() async { await host?.refresh() }

    func agent(for target: NativeTarget) -> NativeAgent? {
        snapshot?.chatAgents.first {
            $0.target.ownerID == target.ownerID && $0.target.epoch == target.epoch
                && $0.target.belongsToAssignment(target)
        } ?? host?.snapshot?.threadPreviews.first(where: { $0.target == target })
    }

    func isCurrentFollowUp(from previous: NativeTarget, to current: NativeTarget) -> Bool {
        drafts.follows(current, from: previous) && agent(for: current)?.target == current
    }

    /// A verified recovery may advance the attempt. A proven user follow-up
    /// can advance the revision within this attempt, without forwarding an
    /// earlier Send to a changed assignment.
    func displayedAgent(for target: NativeTarget) -> NativeAgent? {
        if let current = agent(for: target) { return current }
        // A verified restart can rebind the displayed conversation. Never
        // substitute this target in a command captured by the old editor.
        if let restored = host?.recoveredTarget(for: target), let current = agent(for: restored),
           current.target == restored { return current }
        if let current = snapshot?.chatAgents.first(where: { $0.id == target.conversationID }),
           isCurrentFollowUp(from: target, to: current.target) { return current }
        guard let recovery = recoveredSelections[target.conversationID],
              recovery.original.ownerID == target.ownerID, recovery.original.epoch == target.epoch,
              recovery.original.belongsToAssignment(target) else { return nil }
        return agent(for: recovery.current)
    }

    func transcript(for agent: NativeAgent) -> [ChatMessage] {
        let local = host == nil ? [] : drafts.drafts(for: agent.target).deliveries
        return ChatTranscript.rows(for: agent, deliveries: local)
    }

    func outcome(for agent: NativeAgent, includeDelivery: Bool = true) -> String? {
        if includeDelivery, host != nil, let detail = drafts.drafts(for: agent.target).deliveries.last?.detail {
            return detail
        }
        return currentOutcome(for: agent)?.text
    }

    func actionFailed(for agent: NativeAgent) -> Bool { currentOutcome(for: agent)?.failed == true }

    private func currentOutcome(for agent: NativeAgent) -> Outcome? {
        guard let result = outcomes[agent.id], ChatActionScope(agent.target) == ChatActionScope(result.target),
              !result.stop || result.target == agent.target else { return nil }
        return result
    }

    func questions(for agent: NativeAgent) -> [NativeQuestion] {
        snapshot?.chatQuestions.filter {
            guard ["permission", "question"].contains($0.kind) else { return false }
            // On restart the host preserves the permission's ORIGINAL owner
            // and turn as evidence. Assignment matching grants no authority.
            if $0.status == "uncertain" { return $0.target.belongsToAssignment(agent.target) }
            return $0.target == agent.target && ["pending", "saved", "sent", "unavailable"].contains($0.status)
        } ?? []
    }

    private func provider(_ agent: NativeAgent) -> NativeProviderInfo? {
        guard let matches = snapshot?.providers.filter({ $0.id == agent.provider }), matches.count == 1,
              ChatHarness(rawValue: agent.provider) != nil else { return nil }
        return matches.first
    }

    func accountReview(for target: NativeTarget) -> ChatHarness? {
        guard hasLiveSnapshot, target.turnID == nil, let agent = queueAgent(target),
              agent.canResumeQueue, agent.allowsConversation, !agent.queue.isEmpty,
              let info = provider(agent), info.accountSource == .cli,
              ProviderAccount(info).status == .verificationRequired || info.executionHold?.installationHold == true ||
                info.executionHold == .usageLimit else { return nil }
        return ChatHarness(rawValue: agent.provider)
    }

    func providerReady(_ agent: NativeAgent) -> Bool {
        provider(agent)?.models(for: agent.role).isEmpty == false
    }

    func usageDeniedUntil(_ agent: NativeAgent) -> Date? {
        provider(agent)?.denialExpiry()
    }

    private func submissionAccount(_ target: NativeTarget, editing: Bool = false) throws -> NativeProviderInfo? {
        guard let agent = agent(for: target), agent.target == target, agent.sideSourceUnavailable != true else {
            throw NativeHostError.stale
        }
        // An already paused queue cannot dispatch the edit. Keep it editable offline from the provider.
        if editing && agent.paused { return nil }
        guard let info = provider(agent), !info.models(for: agent.role).isEmpty else { throw NativeHostError.stale }
        if info.denialExpiry() != nil { throw ChatFailure.unavailable(UsageDenialNotice.message) }
        return info
    }

    private func queueAgent(_ target: NativeTarget) -> NativeAgent? {
        guard target.ownerID == snapshot?.ownerID,
              let agent = agent(for: target), agent.target == target, !agent.archived, !agent.handoffPending,
              !writing.contains(ChatActionScope(target)), host?.isRecovering(target) != true else { return nil }
        return agent
    }

    // Keep the same editor and queue on screen through ordinary cursor
    // refreshes. All writes still require a current snapshot.
    func canDisplayQueue(_ target: NativeTarget) -> Bool {
        guard hasLiveSnapshot, let agent = queueAgent(target) else { return false }
        return agent.allowsConversation || agent.state == "stopping"
    }

    func canDisplayQueueManagement(_ target: NativeTarget) -> Bool {
        sending[target.conversationID] == nil && canDisplayQueue(target)
    }

    func canManageQueue(_ target: NativeTarget) -> Bool {
        isReady && canDisplayQueueManagement(target)
    }

    /// Serialize with local sends and assignment changes. A stalled source
    /// account need not be able to send or edit preferences to hand off.
    func handoff(_ review: AgentHandoff, selection: AgentHandoff.Selection, note: String, id: String) async throws {
        let target = review.id
        guard let host, !workspaceSelection.switching, host.hasLiveSnapshot else { throw NativeHostError.stale }
        let key = ChatActionScope(target)
        let editor = drafts.drafts(for: target)
        guard sending[target.conversationID] == nil, !writing.contains(key),
              !editor.managing, !editor.current.busy, !editor.current.changingSettings,
              !host.hasPendingAssignmentChange(target) else {
            throw NativeHostError.overloaded
        }
        host.pendingTransfers.insert(target)
        writing.insert(key)
        defer {
            writing.remove(key)
            host.pendingTransfers.remove(target)
        }
        let active = review.stopsLiveTurn
        if !active, await host.readySnapshot(for: target) == nil { throw NativeHostError.stale }
        guard host.hasLiveSnapshot, let snapshot = host.snapshot,
              let request = review.request(selection, note: note, in: snapshot) else { throw NativeHostError.stale }
        let receipt = try await host.handoff(request, id: id, active: active)
        guard receipt.status == "saved", receipt.id == id else { throw NativeHostError.unresolved }
    }

    func prepareChatAction(_ target: NativeTarget) async throws {
        guard await host?.readySnapshot(for: target) != nil else { throw NativeHostError.stale }
    }

    func canReplaceSession(_ target: NativeTarget) -> Bool {
        isReady && canDisplayReplacement(target)
    }

    func canDisplayReplacement(_ target: NativeTarget) -> Bool {
        guard canDisplayQueueManagement(target), let current = queueAgent(target),
              current.sideSourceUnavailable != true, current.needsSessionRecovery == true,
              target.sessionID?.isEmpty == false,
              target.turnID == nil, current.queue.isEmpty || current.paused else { return false }
        return ["idle", "interrupted", "failed", "completed"].contains(current.state)
    }

    func replaceSession(_ target: NativeTarget) async throws {
        guard canReplaceSession(target), let previous = agent(for: target) else { throw NativeHostError.stale }
        try await perform(target) { host in
            let receipt: NativeReceipt = try await host.request("replace_session", NativeTargetPayload(target: target))
            guard receipt.status == "saved", host.isReady, let current = self.agent(for: target),
                  current.target.ownerID == target.ownerID, current.target.epoch == target.epoch,
                  current.target.executionID == "replaced:" + target.executionID, current.paused,
                  current.target.sessionID == nil, current.target.turnID == nil,
                  current.queue == previous.queue, current.provider == previous.provider else {
                throw ChatFailure.uncertain("Session replacement is unconfirmed. Check the conversation before continuing.")
            }
            return receipt
        }
    }

    func canReconcile(_ target: NativeTarget) -> Bool {
        isReady && canDisplayRecovery(target)
    }

    // A prior owner's permission is history. Never act on a conflicting
    // projection that still carries a live request for this exact turn.
    func hasPendingPermission(for target: NativeTarget) -> Bool {
        snapshot?.chatQuestions.contains {
            $0.target == target && $0.kind == "permission" && $0.status == "pending"
        } == true
    }

    func canDisplayRecovery(_ target: NativeTarget) -> Bool {
        hasLiveSnapshot && sending[target.conversationID] == nil &&
            queueAgent(target)?.offersRecovery == true && !hasPendingPermission(for: target)
    }

    /// The host alone verifies that the previous execution is gone. This
    /// operation has no message, answer, permission or resume payload.
    func reconcile(_ target: NativeTarget) async throws {
        try await perform(target, recovery: true) { host in
            guard !host.hasPendingAssignmentChange(target),
                  let previous = host.snapshot?.chatAgents.first(where: { $0.target == target }) else {
                throw NativeHostError.stale
            }
            host.pendingRecoveries.insert(target)
            defer { host.pendingRecoveries.remove(target) }
            let receipt: NativeReceipt = try await host.request("reconcile", NativeTargetPayload(target: target))
            // An unrelated worker may already have advanced the write fence.
            // This receipt can carry a draft to its verified paused successor.
            // Resume and Send still require readiness and their own account checks.
            guard receipt.status == "saved", host.hasLiveSnapshot, let snapshot = host.snapshot,
                  snapshot.cursor >= receipt.cursor, snapshot.ownerID == target.ownerID,
                  let current = snapshot.chatAgents.first(where: { $0.id == target.conversationID }),
                  current.provider == previous.provider, current.parentID == previous.parentID,
                  current.projectID == previous.projectID, current.role == previous.role,
                  current.paused, !current.archived, current.target.isRecovery(of: target),
                  current.state == "interrupted" || (current.state == "cancelled" && target.taskID != "main"
                      && current.target.belongsToAssignment(target)) else {
                throw ChatFailure.uncertain("Recovery is unconfirmed. Check the conversation before continuing.")
            }
            // A closed assignment never moves its drafts or opens a new attempt.
            if current.state == "cancelled" { return receipt }
            let prior = self.recoveredSelections[current.id]
            let original = prior?.current.belongsToAssignment(target) == true ? prior?.original : nil
            self.recoveredSelections[current.id] = (original ?? target, current.target)
            try self.drafts.preserveAfterRecovery(from: target, to: current.target)
            return receipt
        }
    }

    func showsComposer(for agent: NativeAgent) -> Bool {
        if agent.awaitingModel { return false }
        guard agent.isFailedWorker else { return true }
        let drafts = drafts.drafts(for: agent.target)
        return drafts.edit != nil || drafts.current.hasContent || drafts.current.busy ||
            drafts.current.unconfirmed || !drafts.deliveries.isEmpty || drafts.storageProblem != nil ||
            self.drafts.previousDrafts(for: agent.target) != nil
    }

    func canSend(_ agent: NativeAgent) -> Bool {
        isReady && canDisplaySend(agent)
    }

    func canDisplaySend(_ agent: NativeAgent) -> Bool {
        guard let current = self.agent(for: agent.target),
              current.sideSourceUnavailable != true, agent.sideSourceUnavailable != true else { return false }
        return agent.reportingBlocker == nil && current.reportingBlocker == nil &&
            canDisplayQueue(agent.target) && !agent.paused && providerReady(agent) && usageDeniedUntil(agent) == nil
            && ["idle", "starting", "busy", "blocked", "completed", "queued", "waiting"].contains(agent.state)
    }

    func send(_ text: String, attachments: [ChatAttachment]) async throws {
        guard let main else { throw NativeHostError.stale }
        try await send(text, attachments: attachments, target: main.target, mode: BusyFollowUp.mode(for: main.target))
    }

    func send(_ text: String, attachments: [ChatAttachment], to task: PortfolioTask) async throws {
        guard let target = task.nativeTarget, target.taskID != "main" else { throw NativeHostError.stale }
        try await send(text, attachments: attachments, target: target, mode: BusyFollowUp.mode(for: target))
    }

    func send(_ text: String, attachments: [ChatAttachment], target: NativeTarget, mode: String,
              id: String = UUID().uuidString) async throws {
        guard isReady else { throw NativeHostError.stale }
        let effective = BusyFollowUp.effectiveMode(for: agent(for: target), preference: mode)
        try await enqueue(text, attachments: attachments, target: target, mode: effective, id: id).value
    }

    /// Capture and publish synchronously. Each recipient drains in submission
    /// order, even when several Returns arrive before the first host read.
    @discardableResult
    func enqueue(_ text: String, attachments: [ChatAttachment], target: NativeTarget, mode: String,
                 id: String = UUID().uuidString, from source: MessageDraft? = nil,
                 replacing failedID: String? = nil, chatReferences: [ChatReference] = []) throws -> Task<Void, Error> {
        guard let account = try submissionAccount(target), let agent = agent(for: target),
              target == agent.target, canDisplaySend(agent), !id.isEmpty,
              !agent.messages.contains(where: { $0.id == id }),
              !agent.queue.contains(where: { $0.clientMessageID == id }) else { throw NativeHostError.stale }
        try validate(text, attachments: attachments)
        if let host, !attachments.isEmpty {
            try ChatAttachmentStore(home: host.home).validateDelivery(attachments, provider: agent.provider)
        }
        // The composer already showed the effective action. If the capability
        // changed, keep the draft instead of silently switching actions.
        guard BusyFollowUp.isCurrent(mode, for: agent) else { throw NativeHostError.stale }
        let local = drafts.drafts(for: target)
        let chats = source?.chatReferences ?? chatReferences
        try ChatReference.validate(chats, for: agent)
        let delivery = ChatDelivery(id: id, text: text, attachments: attachments, timestamp: .now, chatReferences: chats)
        let firstSend = host?.snapshot?.draftNode(target) != nil
        let original = firstSend ? source.map { ChatDrafts.SavedMessage($0) } : nil
        try local.stage(delivery, from: source, replacing: failedID)
        let previous = sending[agent.id]
        let task = Task<Void, Error> {
            defer {
                if sending[agent.id]?.id == id { sending[agent.id] = nil }
            }
            _ = await previous?.task.result
            do {
                guard self.agent(for: target) != nil else { throw NativeHostError.stale }
                try await local.beginSend(id)
                if firstSend {
                    guard let host, !workspaceSelection.switching else { throw NativeHostError.stale }
                    try await threadCreation.materialize(agent, host: host)
                    guard host.snapshot?.agents.contains(where: { $0.id == agent.id }) == true else {
                        throw NativeHostError.stale
                    }
                }
                if mode != "queue" {
                    try await prepareChatAction(target)
                } else if !isReady && hasLiveSnapshot {
                    await refresh()
                }
                try await dispatch(delivery, to: target, mode: mode, account: account, handoffID: agent.handoffID)
                local.transition(id, from: [.sending], to: .accepted)
            } catch {
                let uncertain = (error as? ChatFailure)?.isDeliveryUnconfirmed == true
                if local.transition(id, from: [.pending, .sending], to: uncertain ? .uncertain : .failed,
                                    detail: error.localizedDescription), !uncertain, let original,
                   !local.draft.hasContent, !local.draft.unconfirmed, !local.draft.changingSettings {
                    local.restoreFailed(id, original: original)
                    local.draft.error = error.localizedDescription
                }
                throw error
            }
        }
        sending[agent.id] = Sender(id: id, task: task)
        return task
    }

    private func dispatch(_ delivery: ChatDelivery, to target: NativeTarget, mode: String,
                          account: NativeProviderInfo, handoffID: String?) async throws {
        // A queued follow-up can span a turn boundary in this assignment.
        // Both Steer variants require the exact turn visible at submission.
        for attempt in 0...1 {
            guard let current = agent(for: target), current.handoffID == handoffID, canSend(current),
                  BusyFollowUp.isCurrent(mode, for: current),
                  current.target == target || (mode == "queue" && current.target.ownerID == target.ownerID
                    && current.target.epoch == target.epoch && !current.target.executionID.hasPrefix("replaced:")
                    && !current.target.executionID.hasPrefix("recovered-")
                    && (target.sessionID == nil || current.target.sessionID == target.sessionID)),
                  let info = try submissionAccount(current.target),
                  info.id == account.id, info.version == account.version, info.account == account.account,
                  info.authSource == account.authSource else { throw NativeHostError.stale }
            do {
                try await submit(delivery.text, attachments: delivery.attachments, to: current.target,
                                 item: nil, mode: mode, id: delivery.id, chatReferences: delivery.chatReferences)
                return
            } catch let error as NativeHostError where attempt == 0 && mode == "queue"
                && error.code == "stale_target" && !delivery.attachments.contains(where: { $0.reference == nil }) {
                // Only a definite refusal permits this retry, with the same ID.
                await refresh()
                guard agent(for: target)?.target != current.target else { throw error }
            }
        }
    }

    func retry(_ message: ChatMessage, for agent: NativeAgent) {
        let local = drafts.drafts(for: agent.target)
        guard let input = local.deliveries.first(where: { $0.id == message.id && $0.state == .failed }),
              !input.missingAttachment else { return }
        do {
            // Retry explicitly queues a new request, never guidance for a later turn.
            try enqueue(input.text, attachments: input.attachments, target: agent.target,
                        mode: "queue", replacing: input.id, chatReferences: input.chatReferences)
        } catch {
            local.transition(input.id, from: [.failed], to: .failed, detail: error.localizedDescription)
        }
    }

    func editFailed(_ message: ChatMessage, for agent: NativeAgent) {
        drafts.drafts(for: agent.target).restoreFailed(message.id)
    }

    func removeFailed(_ message: ChatMessage, for agent: NativeAgent) {
        let local = drafts.drafts(for: agent.target)
        guard local.deliveries.contains(where: { $0.id == message.id && $0.state == .failed }) else { return }
        local.discardDelivery(message.id)
    }

    struct Inspection: Encodable {
        let target: NativeTarget
        let requestID: String
    }

    /// Held edits and pre-upgrade draft markers need authoritative inspection
    /// before the editor may discard or resubmit their input.
    func checkDraftDelivery(_ message: MessageDraft, for target: NativeTarget, earlier: Bool = false) {
        guard let local = earlier ? drafts.previousDrafts(for: target) : drafts.drafts(for: target) else { return }
        let editing = local.edit === message
        guard let id = message.deliveryID, !message.busy, !local.managing,
              editing || local.draft === message || local.alternates.contains(where: { $0 === message }),
              let host else { return }
        message.sending = true
        message.error = nil
        Task {
            defer { message.sending = false }
            do {
                await refresh()
                guard isReady, let live = agent(for: target), message.deliveryID == id else {
                    throw NativeHostError.stale
                }
                let request = Inspection(target: live.target, requestID: id)
                let receipt: NativeReceipt = try await host.request(editing ? "inspect_edit" : "inspect_send", request)
                guard message.deliveryID == id else { return }
                switch receipt.status {
                case "saved", "removed":
                    if editing, let held = local.heldID, local.edit === message {
                        local.finishEditing(held)
                    } else if !editing, local.draft === message || local.alternates.contains(where: { $0 === message }) {
                        message.text = ""
                        message.discardAttachments(using: ChatAttachmentStore(home: host.home))
                        message.deliveryID = nil
                    }
                case "not_saved":
                    message.deliveryID = nil
                    message.error = "This change wasn’t saved. Check the draft before trying again."
                default:
                    throw NativeHostError.invalidFrame
                }
            } catch {
                message.error = "Couldn’t confirm delivery. Check again after reconnecting."
            }
        }
    }

    func checkDelivery(_ message: ChatMessage, for agent: NativeAgent, earlier: Bool = false) {
        guard let local = earlier ? drafts.previousDrafts(for: agent.target) : drafts.drafts(for: agent.target),
              let host, local.transition(message.id, from: [.queued, .accepted, .uncertain], to: .checking) else { return }
        Task {
            do {
                await refresh()
                guard let current = self.agent(for: agent.target), isReady,
                      local.deliveries.contains(where: { $0.id == message.id && $0.state == .checking }) else {
                    throw NativeHostError.stale
                }
                if current.queue.contains(where: { $0.clientMessageID == message.id }) {
                    local.transition(message.id, from: [.checking], to: .queued)
                    return
                }
                // A crash may leave the durable first delivery without its
                // destination. Reuse the original creation ID so inspect_send
                // can fence a late submission before offering a new retry.
                if !earlier, host.snapshot?.threadPreviews.contains(current) == true {
                    guard !workspaceSelection.switching else { throw NativeHostError.stale }
                    try await threadCreation.materialize(current, host: host)
                }
                let request = Inspection(target: current.target, requestID: message.id)
                let receipt: NativeReceipt = try await host.request("inspect_send", request)
                switch receipt.status {
                case "saved":
                    // Saved may mean queued, reserved or complete. A clipped
                    // history alone never proves that a reservation settled.
                    let projected = earlier && current.messages.contains {
                        $0.id == message.id && $0.settlesSubmission
                    }
                    if projected || receipt.submissionState == "settled" {
                        local.discardDelivery(message.id)
                    } else if receipt.submissionState == "uncertain" {
                        local.transition(message.id, from: [.checking], to: .uncertain,
                                         detail: "Message saved. Delivery remains unconfirmed.")
                    } else {
                        local.transition(message.id, from: [.checking], to: .accepted)
                    }
                case "removed":
                    local.discardDelivery(message.id)
                case "not_saved":
                    local.transition(message.id, from: [.checking], to: .failed,
                                     detail: earlier ? "This message was not sent. Copy the text to a new draft if needed."
                                         : "The workspace did not save this message. You can retry.")
                default:
                    throw NativeHostError.invalidFrame
                }
            } catch {
                local.transition(message.id, from: [.checking], to: .uncertain,
                                 detail: "Couldn’t confirm delivery. Check again after reconnecting.")
            }
        }
    }

    func replay(_ replay: ChatReplay, to target: NativeTarget) throws {
        guard let agent = agent(for: target), agent.target == target,
              agent.messages.contains(where: { $0.id == replay.original.id }),
              transcript(for: agent).contains(where: replay.matches) else { throw NativeHostError.stale }
        // The replay confirmation explicitly promises a new turn.
        try enqueue(replay.validatedContent(), attachments: replay.original.attachments,
                    target: target, mode: "queue", chatReferences: replay.original.chatReferences)
    }

    func hold(_ item: NativeQueueItem, target: NativeTarget) async throws -> NativeQueueItem {
        guard let agent = agent(for: target), canManageQueue(target), agent.sideSourceUnavailable != true,
              agent.queue.contains(item) else { throw NativeHostError.stale }
        if item.held { return item }
        try await change("hold", item, target: target)
        // Holding rotates the host's version token. Exclude existing held
        // duplicates, and refuse to guess if another hold raced this one.
        let previous = Set(agent.queue.filter(\.held).map(\.id))
        let held = self.agent(for: target)?.queue.filter { $0.held && !previous.contains($0.id) } ?? []
        guard held.count == 1, let new = held.first, new.clientMessageID == item.clientMessageID,
              new.text == item.text, new.attachments == item.attachments else {
            throw ChatFailure.uncertain("Check the queue before editing. The held message could not be verified.")
        }
        return new
    }

    func edit(_ item: NativeQueueItem, target: NativeTarget, text: String, attachments: [ChatAttachment],
              id: String = UUID().uuidString, chatReferences: [ChatReference] = []) async throws {
        guard item.held, agent(for: target)?.queue.contains(item) == true else { throw NativeHostError.stale }
        try await submit(text, attachments: attachments, to: target, item: item, mode: "queue", id: id, chatReferences: chatReferences)
    }

    func cancelEdit(_ item: NativeQueueItem, target: NativeTarget) async throws {
        guard item.held else { throw NativeHostError.stale }
        try await change("cancel_edit", item, target: target)
    }

    func delete(_ item: NativeQueueItem, target: NativeTarget) async throws {
        try await change("delete", item, target: target)
        if let id = item.clientMessageID {
            drafts.drafts(for: target).discardDelivery(id)
        }
    }

    private func change(_ operation: String, _ item: NativeQueueItem, target: NativeTarget) async throws {
        struct Item: Encodable {
            let target: NativeTarget
            let itemID: String
        }
        guard agent(for: target)?.queue.contains(item) == true else { throw NativeHostError.stale }
        try await perform(target) { host in
            try await host.request(operation, Item(target: target, itemID: item.id))
        }
    }

    /// A stream invalidation arrives before each new character. Keep Stop
    /// available on a healthy projection and verify the exact turn on click.
    func canDisplayStop(_ target: NativeTarget) -> Bool {
        guard canDisplayQueue(target), let current = agent(for: target), current.canInterrupt else { return false }
        if target.turnID == nil { return sending[target.conversationID] == nil }
        return target.turnID?.isEmpty == false && !target.executionID.isEmpty
            && (current.state == "busy" || current.state == "blocked")
    }

    func stop(_ target: NativeTarget) async throws {
        guard canDisplayStop(target) else { throw NativeHostError.stale }
        // Keep Stop available during submission without interleaving writes.
        // If the follow-up ended this turn, never stop its successor.
        if let prior = sending[target.conversationID] {
            _ = await prior.task.result
            guard !Task.isCancelled, sending[target.conversationID] == nil, canDisplayStop(target) else {
                throw NativeHostError.stale
            }
        }
        if !isReady { await refresh() }
        // A stream can overtake even the second read. Only the typed Stop
        // can use that live projection, with the same captured provider turn.
        // Starts and timers without provider turn IDs still require readiness.
        let turn = target.turnID?.isEmpty == false && !target.executionID.isEmpty
        guard sending[target.conversationID] == nil, canDisplayStop(target) else { throw NativeHostError.stale }
        try await perform(target, stoppingTurn: turn) { host in
            if turn { return try await host.stopCurrentTurn(target) }
            return try await host.request("stop", NativeTargetPayload(target: target))
        }
    }

    func resume(_ target: NativeTarget, reviewed: AgentResume? = nil) async throws {
        try await perform(target) { host in
            try await AgentAction.resume.perform(on: target, host: host, id: UUID().uuidString, reviewed: reviewed)
        }
    }

    func answer(_ question: NativeQuestion, text: String) async throws {
        guard question.kind == "question", question.status == "pending", snapshot?.chatQuestions.contains(question) == true,
              agent(for: question.target)?.sideSourceUnavailable != true,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NativeHostError.stale }
        let confirm = drafts.answerConfirmation(for: question, text: text)
        try await perform(question.target) { host in
            try await AgentAnswers.submit(question, text: text, host: host)
        }
        confirm?()
    }

    // Side permissions stay local to the panel. Only team prompts drive notices.
    func hasPendingPrompt(_ question: NativeQuestion) -> Bool {
        pendingPrompts.contains(question) || (question.kind == "permission" &&
            snapshot?.sideQuestions.contains(question) == true && snapshot?.actionable(question) == true)
    }

    func decide(_ question: NativeQuestion, allow: Bool) async throws {
        struct Decision: Encodable {
            let target: NativeTarget
            let questionID: String
            let allow: Bool
        }
        guard question.kind == "permission", hasPendingPrompt(question),
              !allow || (!question.isCodexInput && agent(for: question.target)?.sideSourceUnavailable != true) else {
            throw NativeHostError.stale
        }
        try await perform(question.target) { host in
            try await host.request("decide", Decision(target: question.target, questionID: question.id, allow: allow))
        }
    }

    func answerPrompt(_ question: NativeQuestion, text: String) async throws {
        guard question.isCodexInput, hasPendingPrompt(question), agent(for: question.target)?.sideSourceUnavailable != true,
              snapshot?.chatAgents.contains(where: { $0.target == question.target && $0.provider == "codex" }) == true,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 2048 else {
            throw NativeHostError.stale
        }
        let response = AgentAnswers.Answer(target: question.target, questionID: question.id, text: text)
        try await perform(question.target) { host in
            try await host.request("answer", response)
        }
    }

    private func validate(_ text: String, attachments: [ChatAttachment]) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
            throw ChatFailure.unavailable("Enter a message or add an attachment.")
        }
        let maximum = 512 * 1024
        guard attachments.count <= 8, attachments.allSatisfy({ (0...maximum).contains($0.byteCount) }),
              attachments.reduce(0, { $0 + $1.byteCount }) <= maximum else {
            throw ChatFailure.unavailable("Attach up to eight files totaling 512 KB.")
        }
    }

    private func submit(_ text: String, attachments: [ChatAttachment], to target: NativeTarget,
                        item: NativeQueueItem?, mode: String, id: String, chatReferences: [ChatReference]) async throws {
        struct Send: Encodable {
            let target: NativeTarget
            let text, mode: String
            let attachments: [String]
            let chatReferenceIds: [String]?
        }
        struct Edit: Encodable {
            let target: NativeTarget
            let itemID, text: String
            let attachments: [String]
            let chatReferenceIds: [String]?
        }
        struct Remove: Encodable {
            let target: NativeTarget
            let attachmentID: String
        }
        try validate(text, attachments: attachments)
        guard let destination = agent(for: target) else { throw NativeHostError.stale }
        if item != nil, let host, !attachments.isEmpty {
            try ChatAttachmentStore(home: host.home).validateDelivery(attachments, provider: destination.provider)
        }
        try ChatReference.validate(chatReferences, for: destination)
        let chatIDs = chatReferences.isEmpty ? nil : chatReferences.map(\.id)
        let original = try submissionAccount(target, editing: item != nil)
        var added = [String]()
        var references = [String]()
        do {
            try await perform(target, submission: item == nil) { host in
                for attachment in attachments {
                    // A lost add receipt can be reconciled from the durable Send ID alone.
                    let prefix = item == nil ? "chat-add" : "chat-edit"
                    let request = "\(prefix)-\(id)-\(added.count)"
                    let reference = try await attachment.register(host: host, target: target, id: request)
                    if attachment.reference == nil { added.append(reference) }
                    references.append(reference)
                }
                // Registering attachments can refresh the provider projection
                // without rotating this conversation's target.
                let current = try self.submissionAccount(target, editing: item != nil)
                guard current?.id == original?.id, current?.account == original?.account,
                      current?.version == original?.version else {
                    throw ChatFailure.unavailable("The account changed. Review the connection before sending.")
                }
                if let item {
                    guard self.agent(for: target)?.queue.contains(item) == true else { throw NativeHostError.stale }
                    return try await host.request("edit", Edit(target: target, itemID: item.id,
                                                               text: text, attachments: references, chatReferenceIds: chatIDs), id: id)
                }
                // Attachment registration can also change live input support.
                guard let recipient = self.agent(for: target), recipient.target == target, self.canSend(recipient),
                      BusyFollowUp.isCurrent(mode, for: recipient) else {
                    throw NativeHostError.stale
                }
                return try await host.request("send", Send(target: target, text: text, mode: mode,
                                                           attachments: references, chatReferenceIds: chatIDs), id: id)
            }
            if let originalID = item?.clientMessageID, let current = agent(for: target) {
                drafts.drafts(for: target).retainEdit(originalID, text: text, files: references,
                                                         chatReferences: chatReferences, in: current)
            }
        } catch {
            if (error as? ChatFailure)?.isDeliveryUnconfirmed != true, let host {
                for reference in added {
                    guard let current = agent(for: target) else {
                        throw ChatFailure.uncertain("Check delivery to release the saved attachment.")
                    }
                    let payload = Remove(target: current.target, attachmentID: reference)
                    guard let receipt: NativeReceipt = try? await host.request("remove_attachment", payload),
                          receipt.status == "saved" else {
                        throw ChatFailure.uncertain("Check delivery to release the saved attachment.")
                    }
                }
            }
            throw error
        }
    }

    /// Sends already own a serialized per-conversation task. Keep the editor
    /// live while that task waits, without interleaving queue mutations.
    private func perform(_ target: NativeTarget, recovery: Bool = false, submission: Bool = false,
                         stoppingTurn: Bool = false, request: (NativeHostStore) async throws -> NativeReceipt) async throws {
        let allowed = submission ? (isReady && canDisplayQueue(target))
            : recovery ? canReconcile(target) : stoppingTurn ? canDisplayStop(target) : canManageQueue(target)
        guard let host, allowed else { throw NativeHostError.stale }
        let key = target.conversationID
        let scope = ChatActionScope(target)
        if !submission { writing.insert(scope) }
        if outcomes[key] != nil { outcomes[key] = nil }
        defer { if !submission { writing.remove(scope) } }
        func record(_ message: String, for destination: NativeTarget, failed: Bool = false) {
            guard !submission, destination.ownerID == target.ownerID, destination.epoch == target.epoch,
                  agent(for: destination) != nil else { return }
            outcomes[key] = Outcome(target: destination, text: message, failed: failed, stop: stoppingTurn)
        }
        do {
            let receipt = try await request(host)
            switch receipt.status {
            case "uncertain": throw ChatFailure.uncertain(receipt.message)
            case "failed", "cancelled": throw ChatFailure.unavailable(receipt.message)
            case "saved", "sent", "acknowledged", "answered", "queued", "held", "completed", "interrupted":
                if recovery, let current = displayedAgent(for: target) {
                    let message = current.state == "cancelled"
                        ? "Previous session closed. The assignment remains cancelled."
                        : "Previous session closed. Review pending messages before resuming."
                    record(message, for: current.target)
                } else if stoppingTurn {
                    let label = receipt.status.capitalized
                    let detail = receipt.message.isEmpty || label == receipt.message ? label : label + " · " + receipt.message
                    record(detail, for: target)
                }
            default: throw ChatFailure.uncertain("Check delivery. The workspace returned an unknown receipt.")
            }
        } catch {
            let failure: Error
            if recovery, let error = error as? NativeHostError, error.code == "blocked" {
                failure = ChatFailure.unavailable("The previous run may still be active. Check delivery before recovering.")
            } else if let error = error as? NativeHostError,
               ["disconnected", "timeout", "invalid_frame", "uncertain", "unconfirmed", "storage", "conflict"].contains(error.code) {
                failure = ChatFailure.uncertain(recovery
                    ? "Recovery is unconfirmed. Check delivery before continuing."
                    : "Delivery unconfirmed. " + error.message)
            } else if submission && !(error is NativeHostError) && !(error is ChatFailure)
                        && !(error is ChatAttachmentError) {
                failure = ChatFailure.uncertain("Delivery unconfirmed. Check this message before retrying.")
            } else {
                failure = error
            }
            let destination = recovery ? displayedAgent(for: target)?.target ?? target : target
            record(failure.localizedDescription, for: destination, failed: true)
            throw failure
        }
    }
}

extension NativeTarget {
    /// Submitted input requires a new attempt. A proven pre-submission loss
    /// keeps the old attempt. Both retire the original execution and session.
    func isRecovery(of previous: NativeTarget) -> Bool {
        guard homeID == previous.homeID, ownerID == previous.ownerID, epoch == previous.epoch,
              taskID == previous.taskID, conversationID == previous.conversationID,
              revision == previous.revision, executionID != previous.executionID,
              executionID.hasPrefix("recovered-"), sessionID == nil, turnID == nil else { return false }
        if attemptID == previous.attemptID { return generation == previous.generation }
        return !attemptID.isEmpty && previous.generation < UInt64.max && generation == previous.generation + 1
    }
}
