import ScrollChrome
import SwiftUI

extension ModelChoice {
    /// Model IDs are opaque. Carry only options and effort the new model
    /// advertises, even when two providers happen to use the same model ID.
    func selecting(_ model: String, in provider: NativeProviderInfo) -> ModelChoice {
        var next = self
        next.model = model
        if !next.efforts(in: provider).contains(effort) { next.effort = "default" }
        let supported = options?.filter { key, value in
            ModelControl.supports([key: value], controls: provider.controls[model])
        }
        next.options = supported?.isEmpty == true ? nil : supported
        return next
    }
}

extension NativeContextWindow {
    var percentageSummary: String {
        if roundedPercent == 0 && usedTokens > 0 { return "<1% used · >99% available" }
        if roundedPercent == 100 && remainingTokens > 0 { return ">99% used · <1% available" }
        return "\(percentageLabel) used · \(100 - roundedPercent)% available"
    }
}

extension AgentSettings {
    /// Carry the reviewed choice through cursor catch-up. A selection cannot
    /// switch accounts, retarget an assignment, or change access or defaults.
    @MainActor func saveComposerChoice(_ choice: ModelChoice, host: NativeHostStore) async throws {
        guard choice.harness.rawValue == agent.provider, restriction == nil,
              let snapshot = await host.readySnapshot(for: id), let current = snapshot.settingsAgent(id),
              current.preferences == preferences, current.provider == agent.provider else {
            throw NativeHostError.stale
        }
        if preferences != nil, let permission {
            try await save(choice, permission: permission, allowEditing: false, host: host)
        } else {
            guard preferences == nil, current == snapshot.main, current.requestedModel == agent.requestedModel,
                  AgentSettings(agent: current, snapshot: snapshot).restriction == nil else { throw NativeHostError.stale }
            _ = try await ModelDefaults().saving(choice, for: .current, host: host, target: id, provider: provider)
        }
    }
}

struct ComposerAddMenu: View {
    let editorID: String
    let pickFiles: () -> Void
    let showTools: () -> Void

    var body: some View {
        AstraMenu("Add files, skills or tools", items: [
            AstraMenuItem("Attach files…", icon: "paperclip", id: editorID + "-attach", action: pickFiles),
            AstraMenuItem("Skills and tools…", icon: "skill", id: editorID + "-tools", action: showTools)
        ]) {
            AstraIcon("plus", size: ComposerMetrics.iconSize)
                .foregroundStyle(AstraStyle.text)
                .frame(width: ComposerMetrics.controlSize, height: ComposerMetrics.controlSize)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
        }
        .astraSelection(false)
        .accessibilityIdentifier(editorID + "-add")
        .help("Add files, skills or tools. Type / or @ in chat to search.")
    }
}

struct ComposerSelectorLabel: View {
    let value: String
    var provider: ChatHarness? = nil

    var body: some View {
        HStack(spacing: ComposerMetrics.selectorSpacing) {
            if let provider { ProviderMark(provider: provider, size: ComposerMetrics.iconSize) }
            Text(verbatim: value).lineLimit(1).truncationMode(.middle)
            AstraIcon("chevron-down", size: ComposerMetrics.chevronSize)
        }
        .font(ComposerMetrics.controlFont)
        .foregroundStyle(AstraStyle.text)
        .frame(minWidth: ComposerMetrics.controlSize)
        .frame(height: ComposerMetrics.controlSize)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
    }
}

/// Model changes use the same reviewed target and provider catalog as Settings.
/// The effort shortcut changes only the selected conversation’s effort.
struct ComposerSessionFooter: View {
    let host: NativeHostStore
    let recipient: NativeAgent
    let draft: MessageDraft
    let editorID: String
    let writable: Bool
    @Binding var modelEditor: AgentSettings?
    @State private var showContext = false

    // A different chat, account or revision can offer identical effort labels.
    // Dismiss the menu instead of applying its pending selection to that replacement.
    private struct EffortScope: Hashable {
        let target: NativeTarget
        let revision: UInt64?
        let provider: String
        let account, source, version: String?
    }

    private var modelPresentation: Binding<AgentSettings?> {
        Binding(get: { modelEditor }, set: { if !draft.changingSettings { modelEditor = $0 } })
    }

    private var review: AgentSettings? {
        guard let snapshot = host.snapshot, let live = snapshot.settingsAgent(recipient.target),
              live.provider == recipient.provider else { return nil }
        return AgentSettings(agent: live, snapshot: snapshot)
    }

    var body: some View {
        let current = review
        let connected = host.hasLiveSnapshot && ProviderAccount(current?.provider).status == .connected
        let usage = connected ? current?.agent.contextWindow : nil
        HStack(spacing: ComposerMetrics.selectorSpacing) {
            if let current {
                settings(current)
            } else {
                Spacer(minLength: 0)
            }
            AstraIconButton("Context window", icon: "chart-pie", size: ComposerMetrics.iconSize,
                            minimumTarget: ComposerMetrics.controlSize, selected: showContext) {
                showContext.toggle()
            }
            .accessibilityIdentifier(editorID + "-context")
            .accessibilityValue(usage?.percentageSummary ?? "Unavailable")
            .astraPopover(isPresented: $showContext, arrowEdge: .bottom) {
                ContextWindowDetails(host: host, recipient: recipient, draft: draft, editorID: editorID,
                                     writable: writable)
            }
        }
        .font(ComposerMetrics.controlFont)
        .buttonStyle(.plain)
        .foregroundStyle(AstraStyle.text)
        .onChange(of: ChatActionScope(recipient.target)) { _, _ in
            showContext = false
            modelEditor = nil
        }
    }

    @ViewBuilder private func settings(_ review: AgentSettings) -> some View {
        let active = writable && host.hasLiveSnapshot && !draft.busy && !draft.changingSettings
        let editable = active && review.restriction == nil
        let choice = review.choice
        let provider = review.provider
        let model = choice?.model ?? review.agent.actualModel ?? "Choose model"
        let available = review.preferences == nil
            ? provider?.models(for: "orchestrator").isEmpty == false : !review.eligible.isEmpty

        Spacer(minLength: 0)
        Button { modelEditor = review } label: {
            ComposerSelectorLabel(value: model, provider: ChatHarness(rawValue: review.agent.provider))
        }
        .buttonStyle(.plain).astraSelection(modelEditor != nil)
        .disabled(!editable || !available)
        .accessibilityLabel("Model").accessibilityValue(model)
        .accessibilityIdentifier(editorID + "-model")
        .help(review.restriction ?? review.catalogWarning ?? "Model · " + model)
        .astraPopover(item: modelPresentation, arrowEdge: .bottom) { captured in
            ModelEditor(role: .current, host: host, target: captured.id, defaults: ModelDefaults(),
                        review: captured, presentation: .popover, draft: draft) { _ in }
        }
        .onDisappear { modelEditor = nil }

        let levels = provider.flatMap { choice?.efforts(in: $0) } ?? []
        let supported = !levels.isEmpty && review.preferences != nil
        let effort = choice?.effort ?? "default"
        let effortName = supported || effort != "default" ? ModelChoice.effortName(effort) : "Unavailable"
        let items = (["default"] + levels).map { level in
            AstraMenuItem(ModelChoice.effortName(level), selected: effort == level,
                          id: editorID + "-effort-" + level) {
                guard var next = choice, effort != level else { return }
                next.effort = level
                save(next, for: review)
            }
        }
        AstraMenu("Reasoning effort", value: effortName, items: items) {
            ComposerSelectorLabel(value: effortName)
        }
        .id(EffortScope(target: review.id, revision: review.preferences?.revision, provider: review.agent.provider,
                        account: provider?.account, source: provider?.authSource, version: provider?.version))
        .astraSelection(false)
        .disabled(!editable || !supported)
        .accessibilityIdentifier(editorID + "-effort")
        .help(review.restriction ?? "Reasoning effort · " + effortName)
    }

    private func save(_ choice: ModelChoice, for review: AgentSettings) {
        guard writable, !draft.changingSettings, !draft.busy, review.restriction == nil else { return }
        draft.changingSettings = true
        Task {
            defer { draft.changingSettings = false }
            do {
                try await review.saveComposerChoice(choice, host: host)
            } catch {
                draft.error = error.localizedDescription
            }
        }
    }
}

struct ContextWindowDetails: View {
    let host: NativeHostStore
    let recipient: NativeAgent
    let draft: MessageDraft
    let editorID: String
    let writable: Bool

    private func unavailable(for agent: NativeAgent) -> String? {
        guard writable, host.hasLiveSnapshot else { return "Compact requires a writable connection." }
        if draft.busy || draft.changingSettings { return "Wait for the current request to finish." }
        if host.compactions.canStart(agent, in: host) { return nil }
        return agent.compactUnavailable ?? host.compactions.message(for: agent)
            ?? "Compact is unavailable for this session."
    }

    var body: some View {
        let current = host.snapshot?.settingsAgent(recipient.target)
        let provider = host.snapshot?.providers.first { $0.id == recipient.provider }
        let connected = host.hasLiveSnapshot && ProviderAccount(provider).status == .connected
        let usage = connected && current?.provider == recipient.provider ? current?.contextWindow : nil
        let agent = current ?? recipient
        let reason = current?.provider == recipient.provider ? unavailable(for: agent) : NativeHostError.stale.message
        let message = host.compactions.message(for: agent)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Context window").font(.astra(.headline)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                AstraIconButton("Compact", icon: "compact", size: 14, help: reason) {
                    guard writable, !draft.busy, !draft.changingSettings else { return }
                    host.compactions.start(agent, in: host)
                }
                .disabled(reason != nil)
                .accessibilityIdentifier(editorID + "-compact")
                .accessibilityValue(reason ?? message ?? "")
            }
            if let message, agent.compaction?.status != "running" {
                Text(verbatim: message).font(.astra(.callout))
                    .frame(maxWidth: 218, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(editorID + "-compact-status")
            }
            if let usage {
                UsageQuotaGauge(fraction: usage.usedFraction, label: usage.tokenSummary(), roomy: true, labelPadding: 12)
                    .lineLimit(1)
                    .accessibilityLabel(Text(verbatim: usage.spokenUsage))
                    .accessibilityIdentifier(editorID + "-context-usage")
            } else {
                Text("Unavailable").foregroundStyle(AstraStyle.muted)
                    .accessibilityIdentifier(editorID + "-context-unavailable")
            }
        }
        .font(.astra(.body))
        .frame(minWidth: 218, alignment: .leading).fixedSize(horizontal: true, vertical: true)
        .padding(16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(editorID + "-context-details")
    }
}
