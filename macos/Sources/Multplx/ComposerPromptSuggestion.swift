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

    init?(agent: NativeAgent, snapshot: NativeHostSnapshot) {
        guard snapshot.promptSuggestionsEnabled == true, !snapshot.readOnly,
              let suggestion = agent.promptSuggestion, !suggestion.id.isEmpty,
              let current = snapshot.settingsAgent(agent.target),
              current.promptSuggestion == suggestion, current.provider == agent.provider,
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

    private static func eligible(_ agent: NativeAgent) -> Bool {
        switch agent.state {
        // While streaming, the sent user message counts as a pending effect.
        case "busy": agent.target.turnID?.isEmpty == false
        case "idle", "completed": agent.target.turnID == nil && agent.hasPendingEffects != true
        default: false
        }
    }

    // Reject malformed hints instead of silently changing what Tab would insert.
    static func isDisplayable(_ text: String) -> Bool {
        text.utf8.count <= 1024 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
            Text(verbatim: suggestion.text).font(.astra(size: size)).lineLimit(1)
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
            .buttonStyle(.plain).focusable(false).fixedSize().layoutPriority(1).astraControlHover()
            .accessibilityIdentifier("composer-insert-suggestion")
            .accessibilityLabel("Insert suggested prompt")
            .help("Insert the suggestion as an editable draft")
        }
    }
}
