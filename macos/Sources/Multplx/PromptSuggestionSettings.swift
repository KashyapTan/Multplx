import SwiftUI

/// The workspace host owns consent. A missing field means the host does not
/// offer this setting, so an older snapshot cannot opt anyone in.
struct PromptSuggestionPreference: Equatable, Sendable {
    let target: NativeTarget
    let enabled: Bool

    init?(_ snapshot: NativeHostSnapshot?) {
        guard let target = snapshot?.main?.target, let enabled = snapshot?.promptSuggestionsEnabled else { return nil }
        self.target = target
        self.enabled = enabled
    }

    private struct Request: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind = "set_prompt_suggestions"
            let expected: Bool
            let enabled: Bool
        }
        let target: NativeTarget
        let action: Action
    }

    @MainActor func save(_ proposed: Bool, host: NativeHostStore) async throws {
        guard proposed != enabled,
              Self(await host.readySnapshot(for: target)) == self else { throw NativeHostError.stale }
        let request = Request(target: target, action: .init(expected: enabled, enabled: proposed))
        let receipt: NativeReceipt = try await host.request("settings", request)
        guard receipt.status == "saved", host.isReady, let current = host.snapshot,
              current.cursor >= receipt.cursor, current.main?.target == target,
              current.promptSuggestionsEnabled == proposed else { throw NativeHostError.unresolved }
    }
}

struct PromptSuggestionSettings: View {
    let host: NativeHostStore
    let reviewed: PromptSuggestionPreference
    @State private var saving = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PreferenceSwitch(title: "Prompt suggestions",
                             detail: "Press or click Tab to insert a follow-up. Escape dismisses it. Codex requests low effort and can share the first suggestion request with the title. Claude may omit suggestion costs from Usage.",
                             identifier: "settings-prompt-suggestions",
                             isOn: Binding(get: { reviewed.enabled }, set: { submit($0) }),
                             blocked: !host.hasLiveSnapshot || saving || issue != nil,
                             reason: "Titles and suggestions can count toward plan limits or incur API charges. With suggestions off, Codex can still request one title per new chat.")
            if let issue {
                HStack {
                    Text(issue).font(SettingsLayout.secondaryFont).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    AstraIconButton("Check again", icon: "retry") {
                        Task {
                            await host.refresh()
                            if host.isReady, host.snapshot?.main?.target == reviewed.target { self.issue = nil }
                        }
                    }
                    .accessibilityIdentifier("settings-check-prompt-suggestions")
                }.padding(.bottom, 10)
            }
        }
    }

    private func submit(_ proposed: Bool) {
        guard !saving, issue == nil, host.hasLiveSnapshot, proposed != reviewed.enabled else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await reviewed.save(proposed, host: host)
            } catch {
                issue = MutationOutcome.afterDispatch(error) == .failed
                    ? "Couldn’t save prompt suggestions. Check the current setting and try again."
                    : "Change unconfirmed. Check the saved setting before trying again."
            }
        }
    }
}
