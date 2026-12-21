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

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason), .uncertain(let reason): reason
        }
    }

    var isDeliveryUnconfirmed: Bool {
        if case .uncertain = self { return true }
        return false
    }
}

extension NativeAgent {
    var isFailedWorker: Bool { target.taskID != "main" && state == "failed" }
    var isWorking: Bool { ["starting", "busy"].contains(state) }
    var canInterrupt: Bool { isWorking || (state == "blocked" && target.turnID != nil) }
    var canResumeQueue: Bool {
        paused && ["idle", "interrupted", "failed", "completed"].contains(state)
    }
}

@MainActor final class ChatController: ObservableObject {
    @Published private(set) var pendingPrompts: [NativeQuestion] = []
    @Published private(set) var primaryProvider: ChatHarness?
    @Published private(set) var snapshot: NativeHostSnapshot?
    @Published private var outgoing: [String: (NativeTarget, ChatMessage)] = [:]
    @Published private var writing = Set<String>()
    @Published private var outcomes: [String: (NativeTarget, String)] = [:]
    private var host: NativeHostStore?
    private var recoveredSelections: [String: (original: NativeTarget, current: NativeTarget)] = [:]
    private struct ReplyKey: Hashable {
        let id: String
        let target: NativeTarget
    }
    private var replies: [ReplyKey: String] = [:]

    func replyDraft(for question: NativeQuestion) -> String {
        replies[ReplyKey(id: question.id, target: question.target)] ?? ""
    }

    func saveReplyDraft(_ text: String, for question: NativeQuestion) {
        let key = ReplyKey(id: question.id, target: question.target)
        replies[key] = text.isEmpty ? nil : text
    }
    let drafts = ChatDraftShelf()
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
        host.addObserver { [weak self] snapshot in
            guard let self else { return }
            self.snapshot = snapshot
            self.replies = self.replies.filter { key, _ in
                snapshot.questions.contains { $0.id == key.id && $0.target == key.target && $0.status == "pending" }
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
        snapshot?.agents.first { $0.target.belongsToAssignment(target) }
    }

    /// A verified recovery may advance the attempt while the user is viewing
    /// it. No other change of attempt is allowed to redirect a selection.
    func displayedAgent(for target: NativeTarget) -> NativeAgent? {
        if let current = agent(for: target) { return current }
        guard let recovery = recoveredSelections[target.conversationID],
              recovery.original.belongsToAssignment(target) else { return nil }
        return agent(for: recovery.current)
    }

    func transcript(for agent: NativeAgent) -> [ChatMessage] {
        let pending = outgoing[agent.id].flatMap { agent.target.belongsToAssignment($0.0) ? $0.1 : nil }
        return ChatTranscript.rows(for: agent, pending: pending)
    }

    func outcome(for agent: NativeAgent) -> String? {
        guard let (target, text) = outcomes[agent.id], agent.target.belongsToAssignment(target) else { return nil }
        return text
    }

    func questions(for agent: NativeAgent) -> [NativeQuestion] {
        snapshot?.questions.filter {
            guard ["permission", "question"].contains($0.kind) else { return false }
            // On restart the host preserves the permission's ORIGINAL owner
            // and turn as evidence. Assignment matching grants no authority.
            if $0.status == "uncertain" { return $0.target.belongsToAssignment(agent.target) }
            return $0.target == agent.target && ["pending", "saved", "sent"].contains($0.status)
        } ?? []
    }

    private func provider(_ agent: NativeAgent) -> NativeProviderInfo? {
        guard let matches = snapshot?.providers.filter({ $0.id == agent.provider }), matches.count == 1,
              ChatHarness(rawValue: agent.provider) != nil else { return nil }
        return matches.first
    }

    func accountReview(for target: NativeTarget) -> ChatHarness? {
        guard isReady, target.turnID == nil, let agent = queueAgent(target),
              agent.canResumeQueue, agent.allowsConversation, !agent.queue.isEmpty,
              let info = provider(agent), info.accountSource == .cli,
              ProviderAccount(info).status == .verificationRequired else { return nil }
        return ChatHarness(rawValue: agent.provider)
    }

    func providerReady(_ agent: NativeAgent) -> Bool {
        provider(agent)?.models(for: agent.role).isEmpty == false
    }

    func usageDeniedUntil(_ agent: NativeAgent) -> Date? {
        provider(agent)?.denialExpiry()
    }

    private func submissionAccount(_ target: NativeTarget, editing: Bool = false) throws -> NativeProviderInfo? {
        guard let agent = agent(for: target), agent.target == target else { throw NativeHostError.stale }
        // An already paused queue cannot dispatch the edit. Keep it editable offline from the provider.
        if editing && agent.paused { return nil }
        guard let info = provider(agent), !info.models(for: agent.role).isEmpty else { throw NativeHostError.stale }
        if info.denialExpiry() != nil { throw ChatFailure.unavailable(UsageDenialNotice.message) }
        return info
    }

    private func queueAgent(_ target: NativeTarget) -> NativeAgent? {
        guard target.ownerID == snapshot?.ownerID,
              let agent = agent(for: target), agent.target == target, !agent.archived,
              !writing.contains(agent.id) else { return nil }
        return agent
    }

    // Keep the same editor and queue on screen through ordinary cursor
    // refreshes. All writes still require a current snapshot.
    func canDisplayQueue(_ target: NativeTarget) -> Bool {
        guard hasLiveSnapshot, let agent = queueAgent(target) else { return false }
        return agent.allowsConversation || agent.state == "stopping"
    }

    func canManageQueue(_ target: NativeTarget) -> Bool {
        isReady && canDisplayQueue(target)
    }

    func canReplaceSession(_ target: NativeTarget) -> Bool {
        guard isReady, let current = queueAgent(target), target.sessionID != nil,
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
        isReady && queueAgent(target)?.state == "uncertain"
    }

    /// The host alone verifies that the previous execution is gone. This
    /// operation has no message, answer, permission or resume payload.
    func reconcile(_ target: NativeTarget) async throws {
        try await perform(target, recovery: true) { host in
            let receipt: NativeReceipt = try await host.request("reconcile", NativeTargetPayload(target: target))
            guard receipt.status == "saved", host.isReady,
                  let current = self.snapshot?.agents.first(where: { $0.id == target.conversationID }),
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
            drafts.current.unconfirmed || drafts.storageProblem != nil
    }

    func canSend(_ agent: NativeAgent) -> Bool {
        isReady && canDisplaySend(agent)
    }

    func canDisplaySend(_ agent: NativeAgent) -> Bool {
        canDisplayQueue(agent.target) && !agent.paused && providerReady(agent) && usageDeniedUntil(agent) == nil
            && ["idle", "starting", "busy", "blocked", "completed", "queued", "waiting"].contains(agent.state)
    }

    /// Explicit browser handoff only. Preserve the body literally, without
    /// transferring page content or writing to a held or uncertain message.
    func appendLink(_ url: URL, to target: NativeTarget) throws {
        guard main?.target == target, target.taskID == "main", canManageQueue(target) else {
            throw NativeHostError.stale
        }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else {
            throw ChatFailure.unavailable("Choose an HTTP or HTTPS link without credentials, a query or a fragment.")
        }
        let saved = drafts.drafts(for: target)
        let draft = saved.draft
        guard saved.edit == nil, !saved.managing, !draft.busy, !draft.unconfirmed else {
            throw ChatFailure.unavailable("Finish editing or check delivery in the orchestrator conversation first.")
        }
        if let issue = saved.storageProblem { throw ChatFailure.unavailable(issue) }
        let separator = draft.text.isEmpty || draft.text.hasSuffix("\n") ? "" : "\n"
        draft.text += separator + url.absoluteString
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
        _ = try submissionAccount(target)
        guard let agent = agent(for: target), agent.target == target, canSend(agent) else { throw NativeHostError.stale }
        // Steer is one mutation. Only the host verifies the whole-turn stop and
        // releases the fresh turn for this one recipient.
        let effective = mode == "steer" && agent.canInterrupt ? "steer" : "queue"
        let message = ChatMessage(id: id, role: .user, text: text, attachments: attachments,
                                  timestamp: .now, status: "sending")
        outgoing[agent.id] = (target, message)
        defer { outgoing[agent.id] = nil }
        try await submit(text, attachments: attachments, to: target, item: nil, mode: effective, id: id)
    }

    func replay(_ replay: ChatReplay, to target: NativeTarget) async throws {
        guard let agent = agent(for: target), agent.target == target,
              agent.messages.contains(where: { $0.id == replay.original.id }),
              transcript(for: agent).contains(where: replay.matches) else { throw NativeHostError.stale }
        try await send(replay.validatedContent(), attachments: replay.original.attachments, target: target, mode: BusyFollowUp.mode(for: target))
    }

    func hold(_ item: NativeQueueItem, target: NativeTarget) async throws -> NativeQueueItem {
        guard let agent = agent(for: target), canManageQueue(target),
              agent.queue.contains(item) else { throw NativeHostError.stale }
        if item.held { return item }
        try await change("hold", item, target: target)
        // Holding rotates the host's version token. Exclude existing held
        // duplicates, and refuse to guess if another hold raced this one.
        let previous = Set(agent.queue.filter(\.held).map(\.id))
        let held = self.agent(for: target)?.queue.filter { $0.held && !previous.contains($0.id) } ?? []
        guard held.count == 1, let new = held.first, new.text == item.text, new.attachments == item.attachments else {
            throw ChatFailure.uncertain("Check the queue before editing. The held message could not be verified.")
        }
        return new
    }

    func edit(_ item: NativeQueueItem, target: NativeTarget, text: String, attachments: [ChatAttachment],
              id: String = UUID().uuidString) async throws {
        guard item.held, agent(for: target)?.queue.contains(item) == true else { throw NativeHostError.stale }
        try await submit(text, attachments: attachments, to: target, item: item, mode: "queue", id: id)
    }

    func cancelEdit(_ item: NativeQueueItem, target: NativeTarget) async throws {
        guard item.held else { throw NativeHostError.stale }
        try await change("cancel_edit", item, target: target)
    }

    func delete(_ item: NativeQueueItem, target: NativeTarget) async throws {
        try await change("delete", item, target: target)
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

    func stop(_ target: NativeTarget) async throws {
        guard agent(for: target)?.canInterrupt == true else { throw NativeHostError.stale }
        try await perform(target) { host in
            try await host.request("stop", NativeTargetPayload(target: target))
        }
    }

    func resume(_ target: NativeTarget, reviewed: AgentResume? = nil) async throws {
        try await perform(target) { host in
            try await AgentAction.resume.perform(on: target, host: host, id: UUID().uuidString, reviewed: reviewed)
        }
    }

    func answer(_ question: NativeQuestion, text: String) async throws {
        guard question.kind == "question", question.status == "pending", snapshot?.questions.contains(question) == true,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NativeHostError.stale }
        try await perform(question.target) { host in
            try await AgentAnswers.submit(question, text: text, host: host)
        }
    }

    func decide(_ question: NativeQuestion, allow: Bool) async throws {
        struct Decision: Encodable {
            let target: NativeTarget
            let questionID: String
            let allow: Bool
        }
        guard question.kind == "permission", pendingPrompts.contains(question),
              !allow || !question.isCodexInput else { throw NativeHostError.stale }
        try await perform(question.target) { host in
            try await host.request("decide", Decision(target: question.target, questionID: question.id, allow: allow))
        }
    }

    func answerPrompt(_ question: NativeQuestion, text: String) async throws {
        guard question.isCodexInput, pendingPrompts.contains(question),
              snapshot?.agents.contains(where: { $0.target == question.target && $0.provider == "codex" }) == true,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 2048 else {
            throw NativeHostError.stale
        }
        let response = AgentAnswers.Answer(target: question.target, questionID: question.id, text: text)
        try await perform(question.target) { host in
            try await host.request("answer", response)
        }
    }

    private func submit(_ text: String, attachments: [ChatAttachment], to target: NativeTarget,
                        item: NativeQueueItem?, mode: String, id: String) async throws {
        struct Send: Encodable {
            let target: NativeTarget
            let text, mode: String
            let attachments: [String]
        }
        struct Edit: Encodable {
            let target: NativeTarget
            let itemID, text: String
            let attachments: [String]
        }
        struct Remove: Encodable {
            let target: NativeTarget
            let attachmentID: String
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
            throw ChatFailure.unavailable("Enter a message or add an attachment.")
        }
        let maximum = 512 * 1024
        guard attachments.count <= 8, attachments.allSatisfy({ (0...maximum).contains($0.byteCount) }),
              attachments.reduce(0, { $0 + $1.byteCount }) <= maximum else {
            throw ChatFailure.unavailable("Attach up to eight files totaling 512 KB.")
        }
        let original = try submissionAccount(target, editing: item != nil)
        var added = [String]()
        do {
            try await perform(target) { host in
                var references = [String]()
                for attachment in attachments {
                    let reference = try await attachment.register(host: host, target: target)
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
                                                               text: text, attachments: references), id: id)
                }
                return try await host.request("send", Send(target: target, text: text, mode: mode,
                                                           attachments: references), id: id)
            }
        } catch {
            if (error as? ChatFailure)?.isDeliveryUnconfirmed != true, let host {
                for reference in added {
                    let payload = Remove(target: target, attachmentID: reference)
                    let _: NativeReceipt? = try? await host.request("remove_attachment", payload)
                }
            }
            throw error
        }
    }

    /// Serialize writes only within one conversation. The store refreshes the
    /// projection before returning a receipt. No mutation is retried here.
    private func perform(_ target: NativeTarget, recovery: Bool = false,
                         request: (NativeHostStore) async throws -> NativeReceipt) async throws {
        guard let host, recovery ? canReconcile(target) : canManageQueue(target) else { throw NativeHostError.stale }
        let key = target.conversationID
        writing.insert(key)
        outcomes[key] = nil
        defer { writing.remove(key) }
        do {
            let receipt = try await request(host)
            switch receipt.status {
            case "uncertain": throw ChatFailure.uncertain(receipt.message)
            case "failed", "cancelled": throw ChatFailure.unavailable(receipt.message)
            case "saved", "sent", "acknowledged", "answered", "queued", "held", "completed", "interrupted":
                let label = receipt.status.capitalized
                let detail = receipt.message.isEmpty || label == receipt.message ? label : label + " · " + receipt.message
                if recovery, let current = displayedAgent(for: target) {
                    let message = current.state == "cancelled"
                        ? "Previous session closed. The assignment remains cancelled."
                        : "Previous session closed. Review pending messages before resuming."
                    outcomes[key] = (current.target, message)
                } else { outcomes[key] = (target, detail) }
            default: throw ChatFailure.uncertain("Check delivery. The workspace returned an unknown receipt.")
            }
        } catch {
            let failure: Error
            if let error = error as? NativeHostError,
               ["disconnected", "timeout", "invalid_frame", "uncertain", "unconfirmed", "storage"].contains(error.code) {
                failure = ChatFailure.uncertain("Delivery unconfirmed. " + error.message)
            } else {
                failure = error
            }
            let destination = recovery ? displayedAgent(for: target)?.target ?? target : target
            outcomes[key] = (destination, failure.localizedDescription)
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
