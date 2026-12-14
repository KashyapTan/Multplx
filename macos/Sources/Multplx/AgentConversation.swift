import Foundation
import Observation

/// Keep the original route while the sheet is open, including across portfolio refreshes.
@Observable final class GraphAgentSelection: Identifiable {
    let id = UUID()
    let node: GraphNode
    let draft = MessageDraft()
    var answers: [GraphQuestionIdentity: String] = [:]
    var hasDraft: Bool { draft.hasContent || answers.values.contains { !$0.isEmpty } }
    var session: String?
    var primaryBinding: AgentPrimaryBinding?
    var reviewRequired = false
    var provider: ChatHarness?

    init(node: GraphNode) {
        self.node = node
        provider = node.task?.harness ?? node.primary?.provider.flatMap(ChatHarness.init(rawValue:))
    }

    func matches(_ current: GraphNode?) -> Bool {
        guard let current, current.id == node.id else { return false }
        return node.task?.chatRoute == current.task?.chatRoute
            && node.task?.attemptID == current.task?.attemptID
            && node.task?.attemptGeneration == current.task?.attemptGeneration
            && node.task?.briefRevision == current.task?.briefRevision
            && node.task?.harness == current.task?.harness
            && node.primary?.provider == current.primary?.provider
            && node.native?.childID == current.native?.childID
            && node.native?.attemptID == current.native?.attemptID
    }

    static func size(in available: CGSize) -> CGSize {
        func dimension(_ length: CGFloat, minimum: CGFloat) -> CGFloat {
            min(max(0, length - min(28, length * 0.05)), max(minimum, floor(length * 0.7)))
        }
        return CGSize(width: dimension(available.width, minimum: 720),
                      height: dimension(available.height, minimum: 490))
    }
}

extension ChatRuntime.WorkerReceipt {
    /// Validate retired receipts too. A task ID alone is ambiguous across coordinator homes.
    func verifiedProvider(for task: PortfolioTask) -> ChatHarness? {
        let provider = binding.provider ?? "codex"
        let identity = binding.attempt
        guard let harness = ChatHarness(rawValue: provider), task.harness == nil || task.harness == harness,
              binding.taskID == task.taskID, let owner = task.ownerState, binding.ownerState == owner,
              let identity, identity.id == task.attemptID, identity.generation == task.attemptGeneration,
              identity.revision == task.briefRevision, !binding.sessionID.isEmpty,
              task.chatRoute.map({ matches($0) }) ??
                (bindingKind == "retained-after-retirement" || bindingKind == "current-task-attempt") else {
            return nil
        }
        return harness
    }

    func source(for task: PortfolioTask) throws -> ProviderActivitySource {
        guard let harness = verifiedProvider(for: task), let identity = binding.attempt else {
            throw WorkspaceFailure("The transcript belongs to a different assignment or session.")
        }
        guard transcriptAvailable, let path = binding.transcriptPath, path.hasPrefix("/"),
              harness != .pi || binding.leafID?.isEmpty == false else {
            throw WorkspaceFailure("No verified transcript is available for this session.")
        }
        return ProviderActivitySource(provider: harness, session: binding.sessionID, url: URL(fileURLWithPath: path),
                                      generation: identity.id, leaf: binding.leafID)
    }
}

/// This reader belongs to one presentation. Never evict a worker open in the Chat tab.
@MainActor @Observable final class AgentConversation {
    private(set) var messages: [ChatMessage] = []
    private(set) var telemetry = ChatSessionTelemetry()
    private(set) var usage: ProviderActivitySource.Usage?
    private(set) var loading = true
    private(set) var working = false
    private(set) var error: String?
    private(set) var changed = false
    private(set) var outgoing: [ChatMessage] = []
    @ObservationIgnored private var occurrences: [String: Int] = [:]
    @ObservationIgnored private var source: ProviderActivitySource?
    @ObservationIgnored private var previous: ProviderActivitySource.Snapshot?
    @ObservationIgnored private var observer: ChatRolloutObserver?

    func follow(_ selection: GraphAgentSelection, snapshot: PortfolioSnapshot, controller: ChatController) async {
        guard let task = selection.node.task else { return }
        let worker = WorkerChatTarget(task: task, statePath: snapshot.statePath).worker
        let home = URL(fileURLWithPath: snapshot.home).resolvingSymlinksInPath()
        defer { stopReading() }
        while !Task.isCancelled {
            do {
                let receipt = try await controller.agentReceipt(worker, workspace: home)
                if receipt.verifiedProvider(for: task) == nil { changed = true }
                try await read(receipt.source(for: task), for: selection)
            } catch {
                guard !Task.isCancelled else { return }
                stopReading()
                self.error = changed ? "The agent session changed. Reopen the conversation."
                    : "No verified transcript available. " + error.localizedDescription
            }
            loading = false
            if changed || task.isHistory { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
        }
    }

    private func stopReading() {
        observer?.close()
        observer = nil
        working = false
    }

    func read(_ next: ProviderActivitySource, for selection: GraphAgentSelection) async throws {
        guard selection.session == nil || selection.session == next.session,
              selection.provider == nil || selection.provider == next.provider,
              source == nil || source?.url == next.url else {
            changed = true
            throw WorkspaceFailure("The agent session changed.")
        }
        selection.session = next.session
        selection.provider = next.provider
        source = next
        if next.provider == .codex {
            if observer == nil {
                let reader = try ChatRolloutObserver(url: next.url, threadID: next.session)
                observer = reader
                reader.start { [weak self, weak reader] update in
                    guard let self, let reader, self.observer === reader else { return }
                    if let update {
                        self.receive(update)
                    } else {
                        self.stopReading()
                        self.error = "The transcript changed. Checking the session again…"
                    }
                }
            }
            if let observer {
                let latest = try await observer.readLatest()
                try Task.checkCancellation()
                receive(latest)
            }
        } else {
            let prior = previous
            let snapshot = await Task.detached(priority: .utility) { next.read(previous: prior) }.value
            try Task.checkCancellation()
            guard let snapshot else { throw WorkspaceFailure("The provider history is unavailable.") }
            if prior?.source == next, prior?.stamp == snapshot.stamp, error == nil { return }
            previous = snapshot
            usage = snapshot.usage
            receive(snapshot.messages.map(Self.restoreAttachments), telemetry: ChatSessionTelemetry())
        }
    }

    /// Managed terminal sends carry the same file manifest as Chat. Decode only
    /// user rows that have already passed the provider's public-text filter.
    static func restoreAttachments(_ row: ChatMessage) -> ChatMessage {
        guard row.role == .user, row.attachments.isEmpty else { return row }
        let blocks = [["text": row.text]]
        guard ChatInput.hasAttachmentManifest(in: blocks) else { return row }
        let input = ChatInput.history(blocks)
        var restored = row
        restored.text = input.text
        restored.attachments = input.attachments
        restored.hasUnrestorableInput = input.hasUnrestorableInput
        return restored
    }

    private func receive(_ update: ChatTranscript.Rollout) {
        receive(update.messages, telemetry: update.telemetry)
        working = update.isWorking
        error = ActivityText.clean(update.error)
    }

    func receive(_ rows: [ChatMessage], telemetry: ChatSessionTelemetry) {
        error = nil
        if self.telemetry != telemetry { self.telemetry = telemetry }
        if messages != rows { messages = rows }
        outgoing.removeAll { sent in
            guard let occurrence = occurrences[sent.id], rows.filter({ Self.matches($0, sent) }).count >= occurrence else {
                return false
            }
            occurrences[sent.id] = nil
            return true
        }
    }

    private static func matches(_ row: ChatMessage, _ sent: ChatMessage) -> Bool {
        row.role == .user && row.text == sent.text && row.attachments.map(\.id) == sent.attachments.map(\.id)
    }

    func submit(_ text: String, attachments: [ChatAttachment], send: () async throws -> Void) async throws {
        let sent = ChatMessage(id: UUID().uuidString, role: .user, text: text, attachments: attachments, timestamp: .now)
        let prior = outgoing.last { Self.matches($0, sent) }.flatMap { occurrences[$0.id] } ?? 0
        let occurrence = max(prior, messages.filter { Self.matches($0, sent) }.count) + 1
        try await send()
        if messages.filter({ Self.matches($0, sent) }).count < occurrence {
            occurrences[sent.id] = occurrence
            outgoing.append(sent)
        }
    }
}
