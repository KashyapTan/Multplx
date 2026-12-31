import SwiftUI

private struct OpenModelSettingsKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

extension EnvironmentValues {
    var openModelSettings: (@MainActor @Sendable () -> Void)? {
        get { self[OpenModelSettingsKey.self] }
        set { self[OpenModelSettingsKey.self] = newValue }
    }
}

struct ModelEditor: View {
    let role: ModelRole
    let host: NativeHostStore
    let target: NativeTarget
    let defaults: ModelDefaults
    let review: AgentSettings?
    let onSave: (ModelDefaults) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choice: ModelChoice?
    @State private var provider: NativeProviderInfo?
    @State private var selectedOption: String?
    @State private var submission: MutationOutcome?
    private var saving: Bool { submission == .pending }
    @State private var error: String?
    enum Presentation { case sheet, popover }
    let presentation: Presentation
    let draft: MessageDraft?
    @State private var remembered: [ChatHarness: [String: (choice: ModelChoice, provider: NativeProviderInfo)]] = [:]
    private var permission: AgentPermission? { review?.permission }
    @State private var original: ModelChoice?
    private var scoped: Bool { review?.preferences != nil }
    private var reductionOnly: Bool { review?.reductionOnly == true }

    init(role: ModelRole, host: NativeHostStore, target: NativeTarget, defaults: ModelDefaults,
         review: AgentSettings? = nil, presentation: Presentation = .sheet, draft: MessageDraft? = nil,
         onSave: @escaping (ModelDefaults) -> Void) {
        self.role = role
        self.host = host
        self.target = target
        self.defaults = defaults
        self.review = review
        self.onSave = onSave
        self.presentation = presentation
        self.draft = draft

        let snapshot = host.snapshot
        var initial = defaults[role]
        if review?.preferences != nil {
            initial = review?.choice
        } else if role == .current, let current = snapshot?.main,
                  let harness = ChatHarness(rawValue: current.provider),
                  let model = current.requestedModel {
            initial = ModelChoice(harness: harness, model: model)
        }
        let account = review?.provider ?? snapshot?.providers.first { $0.id == initial?.harness.rawValue }
        _original = State(initialValue: initial)
        // Retain the original binding for the rebind warning. Never silently
        // enable a hidden billing option on a replacement account.
        if let account, let saved = initial, saved.changedAccount(account) {
            initial?.setOption("serviceTier", nil)
            for control in account.controls[saved.model] ?? [] where control.isServiceTier {
                initial?.setOption(control.id, nil)
            }
        }
        _choice = State(initialValue: initial)
        _provider = State(initialValue: account)
    }

    struct ProviderOption: Identifiable {
        let id: ChatHarness
        let info: NativeProviderInfo?
        let models: [String]

        init(_ harness: ChatHarness, info: NativeProviderInfo?, excluding: String? = nil) {
            id = harness
            self.info = info
            models = ProviderAccount(info).models.filter { $0 != excluding }
        }

        var firstChoice: ModelChoice? {
            models.first.map { ModelChoice(harness: id, model: $0) }
        }
    }

    // Resolve each row against the same reviewed target. A matching model ID
    // on another account or an unsupported role must not enable that row.
    var providerOptions: [ProviderOption] {
        let snapshot = host.snapshot
        let current = scoped ? snapshot?.settingsAgent(target) : snapshot?.main
        let ready = host.hasLiveSnapshot && current?.target == target
        guard ready, let snapshot else { return [] }
        return ChatHarness.allCases.compactMap { harness in
            guard let info = snapshot.providers.first(where: { $0.id == harness.rawValue }) else { return nil }
            if scoped {
                guard let review, review.id == target, current?.provider == review.agent.provider,
                      current?.role == review.agent.role, current?.preferences == review.preferences,
                      review.eligible.contains(where: info.matchesModelReview) else { return nil }
            } else {
                guard !info.models(for: role.assignmentRole).isEmpty,
                      role != .current || current?.provider == harness.rawValue else { return nil }
            }
            return ProviderOption(harness, info: info)
        }
    }

    // Background account checks can temporarily lock preferences and clear
    // their provider IDs. Only display rows still verified in the live catalog.
    // Never use these rows for edits or to validate a submission.
    var pausedOptions: [ProviderOption] {
        guard role == .current, host.hasLiveSnapshot, let snapshot = host.snapshot,
              let review, review.id == target, review.restriction == nil, let before = review.preferences,
              let assigned = review.provider, snapshot.providers.contains(where: assigned.matchesModelReview),
              let current = snapshot.settingsAgent(target), current.provider == review.agent.provider,
              current.role == review.agent.role, current.state == "idle", !current.archived, !current.paused,
              current.queue.isEmpty, current.hasPendingEffects != true, target.turnID == nil,
              let now = current.preferences, !now.editable, now.providers == [], now.canReduceAccess != true,
              now.revision == before.revision, now.permission == before.permission, now.permissions == before.permissions,
              now.workerPermission == before.workerPermission, now.workerPermissionLimit == before.workerPermissionLimit,
              now.model == before.model, now.effort == before.effort, now.options == before.options else { return [] }
        let rows = ChatHarness.allCases.compactMap { harness -> ProviderOption? in
            guard let info = snapshot.providers.first(where: { $0.id == harness.rawValue }),
                  review.eligible.contains(where: info.matchesModelReview) else { return nil }
            return ProviderOption(harness, info: info)
        }
        return rows.count == review.eligible.count ? rows : []
    }

    private func canEdit(_ info: NativeProviderInfo) -> Bool {
        !scoped || providerOptions.contains { $0.info.map(info.matchesModelReview) == true }
    }

    struct Bounds {
        let width, height: CGFloat

        init(count: Int, available: CGSize) {
            let preferred: CGFloat = switch count {
            case ...4: 484
            case ...10: 620
            case ...18: 732
            default: 824
            }
            width = min(preferred, max(320, available.width - 56))
            height = min(770, max(280, available.height - 100))
        }
    }

    var body: some View {
        let available = providerOptions.filter { !$0.models.isEmpty }
        let options = available.isEmpty ? pausedOptions : available
        let paused = available.isEmpty && !options.isEmpty
        let count = options.reduce(0) { $0 + $1.models.count }
        let bounds = Bounds(count: count, available: NSScreen.main?.visibleFrame.size ?? CGSize(width: 900, height: 720))
        let panel = VStack(alignment: .leading, spacing: 0) {
            header(paused: paused)
            Divider()
            catalog(options, bounds: bounds)
                .disabled(saving || reductionOnly || paused)
                .layoutPriority(-1)
            Divider()
            feedback(paused: paused)
            footer
        }
        .frame(minWidth: min(340, bounds.width), idealWidth: bounds.width, maxWidth: bounds.width)
        .frame(maxHeight: bounds.height)
        .font(.astra(.body))
        .astraPanel()
        .buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(saving)
        if presentation == .sheet {
            panel.astraModalClose(disabled: saving)
        } else {
            panel
        }
    }

    private var title: String {
        switch role {
        case .current: "Current chat model"
        case .primary: "Orchestrator model"
        case .worker: "Worker model"
        case .researcher: "Researcher model"
        }
    }

    private var resetHelp: String {
        switch role {
        case .current: ""
        case .primary: "Let the workspace choose the model for new conversations."
        case .worker: "Use the workspace’s default model for new workers."
        case .researcher: "Use the worker model for new research tasks."
        }
    }

    private func header(paused: Bool) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(SettingsLayout.sectionFont.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if paused {
                Text("Editing paused")
                    .font(SettingsLayout.secondaryFont)
                    .accessibilityIdentifier("models-paused")
            }
            if role != .current, choice != nil {
                Button { choose(nil, nil) } label: {
                    Text(role == .primary ? "Use automatic" : role.automatic)
                        .font(SettingsLayout.secondaryFont)
                        .padding(.horizontal, 8).frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                .astraButtonStyle(.plain).astraSelection(false)
                .help(Text(resetHelp))
                .accessibilityIdentifier("models-automatic")
            }
            AstraIconButton("Close", icon: "x") { dismiss() }
        }
        .padding(.horizontal, 20).frame(minHeight: 56)
        .disabled(saving)
    }

    private func choose(_ value: ModelChoice?, _ reviewed: NativeProviderInfo?) {
        if let reviewed, !canEdit(reviewed) { return }
        selectedOption = nil
        if let choice, let provider {
            remembered[choice.harness, default: [:]][choice.model] = (choice, provider)
        }
        defer { provider = reviewed }
        guard var next = value, let reviewed else {
            choice = nil
            return
        }
        if let previous = remembered[next.harness]?[next.model], previous.provider.matchesModelReview(reviewed) {
            choice = previous.choice
            return
        }
        // A harness can acquire a different account while this editor is
        // open. Only carry options from the exact provider we inspected.
        if let choice, choice.harness == next.harness, provider?.matchesModelReview(reviewed) == true,
           !choice.changedAccount(reviewed) {
            next = choice.selecting(next.model, in: reviewed)
        }
        // An intermediate model may lack a tier the destination supports.
        if let original, original.harness == next.harness, let source = remembered[next.harness]?[original.model],
           source.provider.matchesModelReview(reviewed), !source.choice.changedAccount(reviewed) {
            let compatible = source.choice.selecting(next.model, in: reviewed)
            for control in reviewed.controls[next.model] ?? [] where control.isServiceTier {
                if let tier = compatible.options?[control.id] { next.setOption(control.id, tier) }
            }
        }
        choice = next
    }

    private func catalog(_ options: [ProviderOption], bounds: Bounds) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ModelChoiceGroups(role: role, options: options, choice: choice,
                              preferred: CGSize(width: bounds.width - 40, height: bounds.height - 152),
                              select: choose)
                .layoutPriority(-1)
            if !scoped, let provider, original?.harness == choice?.harness, original?.changedAccount(provider) == true {
                Text("The saved account changed. Saving uses this account for future assignments.")
                Text(verbatim: ProviderAccount(provider).display).textSelection(.enabled)
            }
            if role != .current || scoped, let choice, let provider {
                modelOptions(choice, provider: provider).disabled(!canEdit(provider))
                if !choice.supportsOptions(in: provider) {
                    Button("Reset unavailable options to provider defaults") {
                        guard canEdit(provider) else { return }
                        self.choice = choice.selecting(choice.model, in: provider)
                    }
                    .disabled(!canEdit(provider))
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
    }

    // A provider can advertise dozens of extra controls. Reserve a single
    // row for them so the model catalog and confirmation always fit together.
    @ViewBuilder private func modelOptions(_ choice: ModelChoice, provider: NativeProviderInfo) -> some View {
        let options = (provider.controls[choice.model] ?? []).filter { !$0.isServiceTier && !$0.values.isEmpty }
        if let control = options.first(where: { $0.id == selectedOption }) ?? options.first {
            HStack {
                if options.count == 1 {
                    Text(verbatim: control.name).lineLimit(1).help(Text(verbatim: control.name))
                } else {
                    AstraMenu("Model option", value: control.name, items: options.map { option in
                        AstraMenuItem(option.name, selected: option.id == control.id) { selectedOption = option.id }
                    })
                    .accessibilityIdentifier("models-option")
                }
                Spacer(minLength: 0)
                let value = choice.options?[control.id]
                AstraMenu(control.name, value: value.map(control.title) ?? control.defaultLabel,
                          items: control.menuItems(selection: value) { updated in
                    guard self.choice == choice, self.provider == provider, canEdit(provider) else { return }
                    self.choice?.setOption(control.id, updated)
                })
                .id(control.id)
                .accessibilityIdentifier("models-option-" + control.id)
            }
        }
    }

    @ViewBuilder private func feedback(paused: Bool) -> some View {
        if let error {
            Text(verbatim: error).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.top, 12)
                .accessibilityIdentifier("models-save-error")
        } else if !saving, !paused, !validChoice, choice != nil {
            Text("Review the available model and effort. If the chat changed, reopen this editor.")
                .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.top, 12)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if role != .current || scoped, let choice, let provider,
               !choice.efforts(in: provider).isEmpty || choice.effort != "default" {
                ViewThatFits(in: .horizontal) {
                    AstraLabel("Reasoning effort", icon: "sliders-horizontal").fixedSize()
                    Text("Effort").fixedSize()
                    AstraIcon("sliders-horizontal", size: 14).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                ModelEffortPicker(efforts: choice.efforts(in: provider),
                                  selection: choice.effort == "default" ? nil : choice.effort) { selected in
                    guard self.choice == choice, self.provider == provider, canEdit(provider) else { return }
                    self.choice?.effort = selected ?? "default"
                }
                .disabled(reductionOnly || !canEdit(provider))
            }
            Spacer(minLength: 0)
            Button("Cancel") { dismiss() }
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("models-cancel")
            Button(saving ? "Saving…" : "Save", action: save)
                .buttonStyle(AstraButtonStyle(primary: true)).fixedSize().keyboardShortcut(.defaultAction)
                .disabled(!host.hasLiveSnapshot || !validChoice || submission == .uncertain)
                .accessibilityIdentifier("models-save")
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .disabled(saving)
    }

    private var validChoice: Bool {
        if scoped {
            guard let choice, let permission, let review, review.id == target else { return false }
            return review.matchesSelection(choice, permission: permission, host: host)
        }
        guard host.hasLiveSnapshot, let snapshot = host.snapshot, let main = snapshot.main, main.target == target else { return false }
        if role == .current, let review {
            guard review.id == target, main.provider == review.agent.provider,
                  main.requestedModel == review.agent.requestedModel, main.preferences == nil,
                  AgentSettings(agent: main, snapshot: snapshot).restriction == nil else { return false }
        }
        guard let choice else { return role != .current && original != nil }
        guard let provider, host.snapshot?.providers.contains(where: provider.matchesModelReview) == true else { return false }
        return choice.allowed(in: provider, role: role)
    }

    private func save() {
        guard !saving, submission != .uncertain, host.hasLiveSnapshot, validChoice else { return }
        guard draft?.busy != true, draft?.changingSettings != true else {
            error = "Wait for the current request to finish."
            return
        }
        draft?.changingSettings = true
        submission = .pending
        error = nil
        Task { await commit() }
    }

    private func commit() async {
        guard await host.readySnapshot(for: target) != nil, validChoice else {
            draft?.changingSettings = false
            submission = .cancelled
            error = "The workspace changed. Review your selection before trying again."
            return
        }
        do {
            if scoped, let choice, let permission, let review {
                try await review.save(choice, permission: permission, allowEditing: false, host: host)
                onSave(defaults)
            } else {
                onSave(try await defaults.saving(choice, for: role, host: host, target: target, provider: provider))
            }
            draft?.changingSettings = false
            submission = .confirmed
            dismiss()
        } catch {
            draft?.changingSettings = false
            submission = MutationOutcome.afterDispatch(error)
            if submission == .uncertain {
                self.error = "Save unconfirmed. Check your selection in Settings before trying again."
                draft?.error = self.error
            } else if scoped {
                self.error = "Settings couldn’t be confirmed. Reopen this conversation to check the account and current choices."
            } else { self.error = error.localizedDescription }
        }
    }
}
