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
        let used = Int((usedFraction * 100).rounded())
        return "\(used)% used · \(100 - used)% available"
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

/// Borderless NSPopUpButton extracts a single, unscaled image from a
/// composite label. Use SwiftUI's button menu style so the entire label
/// keeps its typeface, template color, hit area and native menu semantics.
struct ComposerMenu<Label: View, Items: View>: View {
    @ViewBuilder let items: () -> Items
    @ViewBuilder let label: () -> Label

    var body: some View {
        Menu(content: items) {
            label().font(ComposerMetrics.controlFont)
                .foregroundStyle(AstraStyle.text)
                .frame(minWidth: ComposerMetrics.controlSize)
                .frame(height: ComposerMetrics.controlSize)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
        }
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden)
    }
}

struct ComposerSelectorLabel: View {
    let value: String
    var provider: ChatHarness? = nil

    var body: some View {
        HStack(spacing: 3) {
            if let provider { ProviderMark(provider: provider, size: ComposerMetrics.iconSize) }
            Text(verbatim: value).lineLimit(1).truncationMode(.middle)
            AstraIcon("chevron-down", size: ComposerMetrics.chevronSize)
        }
        .font(ComposerMetrics.controlFont)
        .foregroundStyle(AstraStyle.text)
    }
}

/// Only the active conversation's provider is offered here. Provider changes
/// and access expansion use the same reviewed editor as Settings.
struct ComposerSessionFooter: View {
    let host: NativeHostStore
    let recipient: NativeAgent
    let draft: MessageDraft
    let editorID: String
    let writable: Bool
    @State private var permissions: AgentSettings?
    @State private var showContext = false

    private var review: AgentSettings? {
        guard let snapshot = host.snapshot, let live = snapshot.settingsAgent(recipient.target),
              live.provider == recipient.provider else { return nil }
        return AgentSettings(agent: live, snapshot: snapshot)
    }

    var body: some View {
        let current = review
        let connected = host.hasLiveSnapshot && ProviderAccount(current?.provider).status == .connected
        let usage = connected ? current?.agent.contextWindow : nil
        HStack(spacing: 3) {
            if let current {
                settings(current)
            } else {
                Spacer(minLength: 0)
            }
            AstraIconButton("Context window", icon: "chart-pie", size: ComposerMetrics.iconSize, selected: showContext) {
                showContext.toggle()
            }
            .frame(width: ComposerMetrics.controlSize, height: ComposerMetrics.controlSize)
            .accessibilityIdentifier(editorID + "-context")
            .accessibilityValue(usage?.percentageSummary ?? "Unavailable")
            .astraPopover(isPresented: $showContext, arrowEdge: .bottom) {
                contextDetails(usage)
            }
        }
        .font(ComposerMetrics.controlFont)
        .buttonStyle(.plain)
        .foregroundStyle(AstraStyle.text)
        .sheet(item: $permissions) { captured in
            ModelEditor(role: .current, host: host, target: captured.id,
                        defaults: ModelDefaults(), review: captured) { _ in }
        }
        .onChange(of: ChatActionScope(recipient.target)) { _, _ in
            showContext = false
            permissions = nil
        }
    }

    @ViewBuilder private func settings(_ review: AgentSettings) -> some View {
        let active = writable && host.hasLiveSnapshot && !draft.busy && !draft.changingSettings
        let editable = active && review.restriction == nil
        let access = review.permission?.title ?? "Unavailable"
        let changeAccess = (review.availablePermissions.count > 1 || ChatPermissionDraft(review).canLimitWorkers)
            && (review.restriction == nil || review.reductionOnly)

        Button { permissions = review } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) {
                    AstraIcon("shield-check", size: ComposerMetrics.iconSize)
                    Text(verbatim: access)
                    AstraIcon("chevron-down", size: ComposerMetrics.chevronSize)
                }.fixedSize()
                AstraIcon("shield-check", size: ComposerMetrics.iconSize).frame(width: ComposerMetrics.controlSize)
            }
            .frame(height: ComposerMetrics.controlSize).contentShape(Rectangle())
        }
        .buttonStyle(.plain).astraSelection(false)
        .disabled(!active || !changeAccess)
        .accessibilityLabel("Permissions").accessibilityValue(access)
        .accessibilityIdentifier(editorID + "-permissions")
        .help(review.restriction ?? review.permissionNotice ?? "Permissions · " + access)

        Spacer(minLength: 0)
        let choice = review.choice
        let provider = review.provider
        let role = review.id.taskID == "main" ? "orchestrator" : review.agent.role
        let options = provider?.models(for: role) ?? []
        let model = choice?.model ?? review.agent.actualModel ?? "Choose model"
        ComposerMenu {
            if let provider, let harness = ChatHarness(rawValue: provider.id) {
                Picker("Model", selection: Binding(get: { choice?.model ?? "" }, set: { selected in
                    guard options.contains(selected), selected != choice?.model else { return }
                    let next = choice?.selecting(selected, in: provider) ?? ModelChoice(harness: harness, model: selected)
                    save(next, for: review)
                })) {
                    ForEach(options, id: \.self) { item in Text(verbatim: item).font(.astra(.body)).tag(item) }
                }.pickerStyle(.inline)
            }
        } label: {
            ComposerSelectorLabel(value: model, provider: ChatHarness(rawValue: review.agent.provider))
        }
        .disabled(!editable || options.isEmpty)
        .accessibilityLabel("Model").accessibilityValue(model)
        .accessibilityIdentifier(editorID + "-model")
        .help(review.restriction ?? review.catalogWarning ?? "Model · " + model)

        let levels = provider.flatMap { choice?.efforts(in: $0) } ?? []
        let supported = !levels.isEmpty && review.preferences != nil
        let effort = choice?.effort ?? "default"
        let effortName = supported || effort != "default" ? ModelChoice.effortName(effort) : "Unavailable"
        ComposerMenu {
            Picker("Reasoning effort", selection: Binding(get: { effort }, set: { level in
                guard var next = choice, effort != level, level == "default" || levels.contains(level) else { return }
                next.effort = level
                save(next, for: review)
            })) {
                ForEach(["default"] + levels, id: \.self) { level in
                    Text(verbatim: ModelChoice.effortName(level)).font(.astra(.body)).tag(level)
                }
            }.pickerStyle(.inline)
        } label: {
            ComposerSelectorLabel(value: effortName)
        }
        .disabled(!editable || !supported)
        .accessibilityLabel("Reasoning effort").accessibilityValue(effortName)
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

    private func contextDetails(_ usage: NativeContextWindow?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Context window").font(.astra(.headline)).accessibilityAddTraits(.isHeader)
            if let usage {
                ProgressView(value: usage.usedFraction)
                    .progressViewStyle(.linear).tint(AstraStyle.text)
                    .accessibilityHidden(true)
                Text(verbatim: usage.percentageSummary).monospacedDigit()
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(usage.usedTokens.formatted()) of \(usage.capacityTokens.formatted()) tokens used")
                    Text("\(usage.remainingTokens.formatted()) tokens available")
                }
                .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            } else {
                Text("Unavailable").foregroundStyle(AstraStyle.muted)
                    .accessibilityIdentifier(editorID + "-context-unavailable")
            }
        }
        .font(.astra(.body))
        .frame(width: 218, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(editorID + "-context-details")
    }
}
