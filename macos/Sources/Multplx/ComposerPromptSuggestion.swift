import SwiftUI

/// A rendered suggestion is bound to the exact live target and provider.
struct ComposerPromptSuggestion: Equatable {
    /// A completed turn loses its turn ID. Keep dismissal for that execution
    /// but always compare the full rendered target when handling an input.
    struct Execution: Equatable {
        private let scope: ChatActionScope
        private let session: String?
        private let execution: String

        init(_ target: NativeTarget) {
            scope = ChatActionScope(target)
            session = target.sessionID
            execution = target.executionID
        }
    }

    // A message's timestamp may be the first streamed token. The host stamps
    // the verified end separately, without changing transcript ordering.
    static func replyTime(_ agent: NativeAgent, answer: NativeMessage) -> UInt64? {
        agent.promptReplyAtMs ?? answer.timestampMs
    }

    static func inWindow(_ agent: NativeAgent, at stamp: UInt64, now: Date) -> Bool {
        agent.target.taskID == "main" || (0...172_800).contains(now.timeIntervalSince1970 - Double(stamp) / 1000)
    }

    let expiresAt: Date?
    let target: NativeTarget
    let text: String
    private let token: String
    private let account, source, version, connection: String?
    private let workspaceSession: String?

    // Reading and rendering use identical guards, even across a provider
    // reconnect while an outstanding read is still returning.
    static func provider(for agent: NativeAgent, in snapshot: NativeHostSnapshot) -> NativeProviderInfo? {
        guard snapshot.promptSuggestionsEnabled == true, !snapshot.readOnly,
              let current = snapshot.chatAgents.first(where: { $0.target == agent.target }),
              current.sideSourceUnavailable != true, current.promptReplyAtMs == agent.promptReplyAtMs,
              current.promptSuggestion == agent.promptSuggestion, current.provider == agent.provider,
              current.role == agent.role, current.projectID == agent.projectID,
              current.preferences == agent.preferences, current.actualModel == agent.actualModel,
              current.requestedModel == agent.requestedModel, current.target.sessionID?.isEmpty == false,
              !current.target.executionID.isEmpty, Self.eligible(current),
              !current.paused, !current.archived, current.queue.isEmpty,
              current.pendingApplicationApproval != true, current.needsSessionRecovery != true,
              !snapshot.chatQuestions.contains(where: {
                  $0.target == current.target && !["answered", "superseded"].contains($0.status)
              }),
              !snapshot.modelRequests.contains(where: { $0.target == current.target }),
              let provider = snapshot.providers.first(where: { $0.id == current.provider }),
              ProviderAccount(provider).status == .connected else { return nil }
        return provider
    }

    init?(agent: NativeAgent, snapshot: NativeHostSnapshot, prediction: NativePromptSuggestion? = nil,
          now: Date = Date()) {
        guard let suggestion = agent.promptSuggestion ?? prediction, !suggestion.id.isEmpty,
              let provider = Self.provider(for: agent, in: snapshot),
              Self.isDisplayable(suggestion.text) else { return nil }
        if agent.target.taskID != "main",
           let answer = agent.messages.last(where: { $0.role == "assistant" || $0.role == "user" }) {
            guard answer.role == "assistant", answer.status == "completed",
                  let stamp = Self.replyTime(agent, answer: answer),
                  Self.inWindow(agent, at: stamp, now: now) else { return nil }
            expiresAt = Date(timeIntervalSince1970: Double(stamp) / 1000 + 172_800)
        } else {
            expiresAt = nil
        }
        target = agent.target
        token = suggestion.id
        text = suggestion.text
        account = provider.account
        source = provider.authSource
        version = provider.version
        connection = provider.connectID
        workspaceSession = snapshot.workspaceSessionID
    }

    static func eligible(_ agent: NativeAgent) -> Bool {
        switch agent.state {
        case "idle", "completed": agent.target.turnID == nil && agent.hasPendingEffects != true
        default: false
        }
    }

    // Reject malformed hints instead of silently changing what Tab would insert.
    static func isDisplayable(_ text: String) -> Bool {
        guard text.utf8.count <= 1024 else { return false }
        var sentences = 0
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.bySentences, .substringNotRequired]) {
            _, _, _, stop in
            sentences += 1
            if sentences > 3 { stop = true }
        }
        return sentences <= 3 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !text.unicodeScalars.contains {
                $0.properties.generalCategory == .control || (0x2028...0x202E).contains($0.value)
                    || (0x2066...0x2069).contains($0.value)
            }
    }

    var help: String { "Suggested prompt — " + text + "\nPress Tab or Right Arrow to insert or Escape to dismiss." }
}

/// Reserve the key's width even for a long suggestion in the compact composer.
/// The text is never part of the draft and the key adds no Tab stop.
struct ComposerPromptHint: View {
    let suggestion: ComposerPromptSuggestion
    let size: CGFloat
    let accept: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: suggestion.text).font(.astra(size: size)).lineLimit(4)
                .help(suggestion.help)
                .foregroundStyle(.primary.opacity(contrast == .increased ? 0.94 : 0.68))
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false).accessibilityHidden(true)
            Button(action: accept) {
                HStack(spacing: 4) {
                    Text("Tab").font(.astra(size: 11, weight: .semibold))
                    Image(systemName: "arrow.right.to.line").font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(AstraStyle.text)
                .padding(.horizontal, 6).frame(height: 20)
                .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.38)))
                .frame(height: ComposerMetrics.minimumEditorHeight)
                .contentShape(Rectangle())
            }
            .astraButtonStyle(.plain).focusable(false).fixedSize().layoutPriority(1)
            .accessibilityIdentifier("composer-insert-suggestion")
            .accessibilityLabel("Insert suggested prompt")
            .help("Insert the suggestion as an editable draft")
        }
    }
}

/// The host owns provider access. Both composers share the result of a
/// single read for this exact completed reply, including a silent result.
@MainActor @Observable final class ThreadSuggestions {
    struct Key: Hashable {
        let target: NativeTarget
        let workspace, account, connection, model, authSource, version: String?
        let provider, answer: String
        let timestamp: UInt64
        let preferenceRevision: UInt64?

        init?(_ agent: NativeAgent, snapshot: NativeHostSnapshot, now: Date = Date()) {
            guard ["codex", "cursor"].contains(agent.provider),
                  agent.promptSuggestion == nil, ComposerPromptSuggestion.eligible(agent),
                  let answer = agent.messages.last(where: { $0.role == "assistant" || $0.role == "user" }),
                  answer.role == "assistant", answer.status == "completed", !answer.text.isEmpty,
                  let stamp = ComposerPromptSuggestion.replyTime(agent, answer: answer),
                  ComposerPromptSuggestion.inWindow(agent, at: stamp, now: now),
                  let provider = ComposerPromptSuggestion.provider(for: agent, in: snapshot) else { return nil }
            preferenceRevision = agent.preferences?.revision
            target = agent.target
            workspace = snapshot.workspaceSessionID
            authSource = provider.authSource
            version = provider.version
            account = provider.account
            connection = provider.connectID
            model = agent.actualModel ?? agent.requestedModel
            self.provider = agent.provider
            self.answer = answer.id
            timestamp = stamp
        }
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let answer_id: String
    }

    private struct Reply: Decodable, Sendable {
        struct Value: Decodable, Sendable {
            let text: String?
            let retryable: Bool?
        }
        let value: Value
    }

    /// Only the main conversation and a mounted thread may warm an ACP
    /// connection. There is no draft text or inference in this operation.
    static func preparationTarget(_ agent: NativeAgent?, snapshot: NativeHostSnapshot?) -> NativeTarget? {
        guard let agent, agent.provider == "cursor", agent.state == "busy",
              !agent.archived, !agent.paused, agent.target.sessionID != nil,
              agent.promptSuggestion == nil, agent.sideSourceUnavailable != true,
              let snapshot, snapshot.promptSuggestionsEnabled == true, !snapshot.readOnly,
              snapshot.chatAgents.contains(where: { $0.target == agent.target && $0.state == "busy" }),
              let provider = snapshot.providers.first(where: { $0.id == agent.provider }),
              ProviderAccount(provider).status == .connected else { return nil }
        return agent.target
    }

    @ObservationIgnored private var preparedMain: NativeTarget?

    func prepare(_ target: NativeTarget, host: NativeHostStore) async {
        guard !Task.isCancelled, host.hasLiveSnapshot, let snapshot = host.snapshot,
              let agent = snapshot.chatAgents.first(where: { $0.target == target }),
              Self.preparationTarget(agent, snapshot: snapshot) == target else { return }
        let _: Reply? = try? await host.request("prepare_prompt_suggestion", NativeTargetPayload(target: target))
    }

    private var dismissed: [String: ComposerPromptSuggestion.Execution] = [:]

    func dismiss(_ hint: ComposerPromptSuggestion) {
        dismissed[hint.target.conversationID] = .init(hint.target)
    }

    func isDismissed(_ hint: ComposerPromptSuggestion) -> Bool {
        dismissed[hint.target.conversationID] == .init(hint.target)
    }

    private(set) var values: [Key: NativePromptSuggestion] = [:]
    @ObservationIgnored private var pending: [Key: Task<String?, Error>] = [:]
    @ObservationIgnored private var finished: Set<Key> = []

    func reset() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        preparedMain = nil
        if !dismissed.isEmpty { dismissed.removeAll() }
        finished.removeAll()
        if !values.isEmpty { values.removeAll() }
    }

    /// This is driven by the selected session, independent of graph visibility.
    /// All other requests originate from a mounted chat composer.
    func updateMain(_ snapshot: NativeHostSnapshot, host: NativeHostStore) {
        guard host.hasLiveSnapshot, let main = snapshot.main else { return }
        if let target = Self.preparationTarget(main, snapshot: snapshot), target != preparedMain {
            preparedMain = target
            Task { await prepare(target, host: host) }
        }
        guard main.promptSuggestion == nil,
              let key = Key(main, snapshot: snapshot),
              !finished.contains(key), pending[key] == nil else { return }
        Task { await load(key, host: host) }
    }

    func load(_ key: Key, host: NativeHostStore) async {
        func current() -> Bool {
            guard host.hasLiveSnapshot, let snapshot = host.snapshot,
                  let agent = snapshot.chatAgents.first(where: { $0.target == key.target }) else { return false }
            return Key(agent, snapshot: snapshot) == key
        }
        await load(key) {
            // Only the host knows if a provider has seen the prompt. Never
            // resample on a silent answer, lost reply or generation timeout.
            for attempt in 0...1 {
                guard !Task.isCancelled, current() else { throw NativeHostError.stale }
                do {
                    let reply: Reply = try await host.request("read_prompt_suggestion",
                        Request(target: key.target, answer_id: key.answer))
                    guard current() else { throw NativeHostError.stale }
                    if reply.value.retryable != true { return reply.value.text }
                } catch let failure as NativeHostError where failure == .notSent || failure.code == "overloaded" {
                    // The request was never admitted. Retry once while the reply still matches.
                }
                guard attempt == 0 else { throw NativeHostError.stale }
                try await Task.sleep(for: .milliseconds(300))
            }
            return nil
        }
    }

    func load(_ key: Key, predict: @escaping @MainActor () async throws -> String?) async {
        guard !finished.contains(key), pending[key] == nil else { return }
        for old in pending.keys where old.target.conversationID == key.target.conversationID {
            pending.removeValue(forKey: old)?.cancel()
        }
        let task = Task { try await predict() }
        pending[key] = task
        let response = await task.result
        guard !task.isCancelled else { return }
        pending[key] = nil
        // A failed transport read is not a negative prediction. A later
        // presentation may re-read it. Rust deduplicates dispatched requests.
        guard case let .success(result) = response else { return }
        if finished.count >= 64, let oldest = finished.min(by: { $0.timestamp < $1.timestamp }) {
            values[oldest] = nil
            finished.remove(oldest)
        }
        finished.insert(key)
        if let result, ComposerPromptSuggestion.isDisplayable(result) {
            values[key] = NativePromptSuggestion(id: key.answer, text: result)
        }
    }
}
