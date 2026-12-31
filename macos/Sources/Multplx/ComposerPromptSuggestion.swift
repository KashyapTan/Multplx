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

    let target: NativeTarget
    let text: String
    private let token: String
    private let account, source, version, connection: String?
    private let workspaceSession: String?

    init?(agent: NativeAgent, snapshot: NativeHostSnapshot, prediction: NativePromptSuggestion? = nil) {
        guard snapshot.promptSuggestionsEnabled == true, !snapshot.readOnly,
              let suggestion = agent.promptSuggestion ?? prediction, !suggestion.id.isEmpty,
              let current = snapshot.settingsAgent(agent.target),
              current.promptSuggestion == agent.promptSuggestion, current.provider == agent.provider,
              current.role == agent.role, current.projectID == agent.projectID,
              current.preferences == agent.preferences, current.actualModel == agent.actualModel,
              current.requestedModel == agent.requestedModel, current.target.sessionID?.isEmpty == false,
              !current.target.executionID.isEmpty, Self.eligible(current),
              !current.paused, !current.archived, current.queue.isEmpty,
              current.pendingApplicationApproval != true, current.needsSessionRecovery != true,
              !snapshot.questions.contains(where: {
                  $0.target == current.target && !["answered", "superseded"].contains($0.status)
              }),
              !snapshot.modelRequests.contains(where: { $0.target == current.target }),
              let provider = snapshot.providers.first(where: { $0.id == current.provider }),
              ProviderAccount(provider).status == .connected,
              Self.isDisplayable(suggestion.text) else { return nil }
        target = current.target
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

    var help: String { "Suggested prompt — " + text + "\nPress Tab to insert or Escape to dismiss." }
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
        let workspace, account, connection, model: String?
        let provider, answer: String
        let timestamp: UInt64

        init?(_ agent: NativeAgent, snapshot: NativeHostSnapshot, now: Date = Date()) {
            guard agent.role != "side_chat",
                  agent.promptSuggestion == nil, ComposerPromptSuggestion.eligible(agent),
                  let answer = agent.messages.last(where: { $0.role == "assistant" || $0.role == "user" }),
                  answer.role == "assistant", answer.status == "completed", !answer.text.isEmpty,
                  let stamp = answer.timestampMs ?? agent.completedAtMs,
                  agent.target.taskID == "main" || (0...172800).contains(now.timeIntervalSince1970 - Double(stamp) / 1000),
                  let provider = snapshot.providers.first(where: { $0.id == agent.provider }),
                  ComposerPromptSuggestion(agent: agent, snapshot: snapshot,
                      prediction: .init(id: answer.id, text: "…")) != nil else { return nil }
            target = agent.target
            workspace = snapshot.workspaceSessionID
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
        struct Value: Decodable, Sendable { let text: String? }
        let value: Value
    }

    private(set) var values: [Key: NativePromptSuggestion] = [:]
    @ObservationIgnored private var pending: [Key: Task<String?, Never>] = [:]
    @ObservationIgnored private var finished: Set<Key> = []

    func reset() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        finished.removeAll()
        if !values.isEmpty { values.removeAll() }
    }

    func load(_ key: Key, host: NativeHostStore) async {
        await load(key) {
            guard host.isReady, let snapshot = host.snapshot,
                  let agent = snapshot.settingsAgent(key.target),
                  Key(agent, snapshot: snapshot) == key else { return nil }
            let reply: Reply? = try? await host.request("read_prompt_suggestion",
                Request(target: key.target, answer_id: key.answer))
            guard let current = host.snapshot, let live = current.settingsAgent(key.target),
                  Key(live, snapshot: current) == key else { return nil }
            return reply?.value.text
        }
    }

    func load(_ key: Key, predict: @escaping @MainActor () async -> String?) async {
        guard !finished.contains(key), pending[key] == nil else { return }
        for old in pending.keys where old.target.conversationID == key.target.conversationID {
            pending.removeValue(forKey: old)?.cancel()
        }
        let task = Task { await predict() }
        pending[key] = task
        let result = await task.value
        guard !task.isCancelled else { return }
        pending[key] = nil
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
