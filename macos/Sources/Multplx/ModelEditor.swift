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
    @State private var submission: MutationOutcome?
    private var saving: Bool { submission == .pending }
    @State private var error: String?
    @State private var access: ChatPermissionDraft
    private var permission: AgentPermission? { access.permission }
    @State private var confirmEdit = false
    private var scoped: Bool { review?.preferences != nil }
    private var reductionOnly: Bool { review?.reductionOnly == true }

    init(role: ModelRole, host: NativeHostStore, target: NativeTarget, defaults: ModelDefaults,
         review: AgentSettings? = nil, onSave: @escaping (ModelDefaults) -> Void) {
        self.role = role
        self.host = host
        self.target = target
        self.defaults = defaults
        self.review = review
        self.onSave = onSave

        let snapshot = host.snapshot
        var initial = defaults[role]
        if review?.preferences != nil {
            initial = review?.choice
        } else if role == .current, let current = snapshot?.main,
                  let harness = ChatHarness(rawValue: current.provider),
                  let model = current.requestedModel ?? ProviderAccount(snapshot?.providers.first { $0.id == current.provider }).models.first {
            initial = ModelChoice(harness: harness, model: model)
        }
        _choice = State(initialValue: initial)
        _access = State(initialValue: ChatPermissionDraft(review))
        _provider = State(initialValue: review?.provider ?? snapshot?.providers.first { $0.id == initial?.harness.rawValue })
    }

    struct ProviderOption: Identifiable {
        let id: ChatHarness
        let info: NativeProviderInfo?
        let models: [String]

        init(_ harness: ChatHarness, info: NativeProviderInfo?) {
            id = harness
            self.info = info
            models = ProviderAccount(info).models
        }

        var firstChoice: ModelChoice? {
            models.first.map { ModelChoice(harness: id, model: $0) }
        }
    }

    // Build the menu from the observed snapshot before SwiftUI constructs
    // its native items. A default with no selection has no appearance-time
    // state change to invalidate a menu initially built with an empty list.
    var providerOptions: [ProviderOption] {
        let snapshot = host.snapshot
        let current = scoped ? snapshot?.settingsAgent(target) : snapshot?.main
        let ready = host.hasLiveSnapshot && current?.target == target
        return ChatHarness.allCases.map { harness in
            guard ready, let info = snapshot?.providers.first(where: { $0.id == harness.rawValue }) else {
                return ProviderOption(harness, info: nil)
            }
            let supported: Bool
            if scoped {
                supported = current?.preferences == review?.preferences && review?.eligible.contains(info) == true
            } else {
                supported = !info.models(for: role.assignmentRole).isEmpty &&
                    (role != .current || snapshot?.main?.provider == harness.rawValue)
            }
            return ProviderOption(harness, info: supported ? info : nil)
        }
    }

    var body: some View {
        let options = providerOptions
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                AstraLabel(review?.name ?? role.title, icon: role.settingsIcon)
                    .lineLimit(2).font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(role.detail).font(.callout).foregroundStyle(AstraStyle.muted).multilineTextAlignment(.trailing)
            }
            if let provider, ProviderAccount(provider).status == .connected {
                Text(verbatim: ProviderAccount(provider).display)
                    .font(.callout).foregroundStyle(AstraStyle.muted)
            }
            if !scoped, let choice, choice.changedAccount(provider) {
                Text("The saved account or team changed. Save to use the account shown above for future assignments.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    AstraLabel("Provider", icon: "user")
                    selector("Provider", value: choice?.harness.displayName ?? role.automatic) {
                        if role != .current {
                            Button(role.automatic) {
                                choice = nil
                                provider = nil
                            }
                            Divider()
                        }
                        ForEach(options) { option in
                            Button(option.id.displayName) {
                                guard let selected = option.firstChoice else { return }
                                // Keep the reviewed account fixed through Save,
                                // even if the host refreshes the list meanwhile.
                                provider = option.info
                                choice = selected
                            }.disabled(option.firstChoice == nil)
                        }
                    }
                    .id(target)
                    .disabled(reductionOnly)
                }
                if let choice {
                    GridRow {
                        AstraLabel("Model", icon: "coding-agent")
                        selector("Model", value: choice.model) {
                            ForEach(ProviderAccount(provider).models, id: \.self) { id in
                                Button(id) { self.choice = ModelChoice(harness: choice.harness, model: id) }
                            }
                        }.disabled(reductionOnly)
                    }
                    if role != .current || scoped, let provider, !choice.efforts(in: provider).isEmpty || choice.effort != "default" {
                        GridRow {
                            AstraLabel("Reasoning effort", icon: "sliders-horizontal")
                            selector("Effort", value: ModelChoice.effortName(choice.effort)) {
                                ForEach(["default"] + choice.efforts(in: provider), id: \.self) { value in
                                    Button(ModelChoice.effortName(value)) { self.choice?.effort = value }
                                }
                            }.disabled(reductionOnly)
                        }
                    }
                }
                if scoped, let review, let permission {
                    GridRow {
                        AstraLabel("Permissions", icon: "shield-check")
                        if review.availablePermissions.count > 1 {
                            selector("Permissions", value: permission.title) {
                                ForEach(review.availablePermissions) { value in
                                    Button(value.title) { access.select(value) }
                                        .disabled(reductionOnly && value == .fullAccess)
                                }
                            }
                        } else { Text(permission.title).foregroundStyle(AstraStyle.muted) }
                    }
                }
            }.disabled(saving)
            if role != .current || scoped, let choice, let provider {
                if let controls = provider.controls[choice.model], !controls.isEmpty {
                    optionRows(controls, selection: choice)
                        .disabled(reductionOnly || saving)
                    Text("Model options can affect usage and cost.")
                        .font(.callout).foregroundStyle(AstraStyle.muted)
                }
                if !choice.supportsOptions(in: provider) {
                    Button("Reset unavailable options to provider defaults") {
                        self.choice?.options = choice.options?.filter { id, value in
                            ModelControl.supports([id: value], controls: provider.controls[choice.model])
                        }
                        if self.choice?.options?.isEmpty == true { self.choice?.options = nil }
                    }.disabled(reductionOnly || saving)
                }
            }
            if scoped, let permission {
                VStack(alignment: .leading, spacing: 4) {
                    Text(permission == .readOnly ? "This chat can read files but can’t edit them." : permission.detail)
                    if let summary = access.workerSummary {
                        Text(verbatim: summary).accessibilityIdentifier("models-worker-access")
                    }
                    if access.canLimitWorkers {
                        Button("Limit new workers to Read only") { access.select(.readOnly) }
                            .buttonStyle(.link).disabled(saving)
                            .accessibilityIdentifier("models-limit-workers")
                    }
                    if let notice = review?.permissionNotice { Text(notice).foregroundStyle(AstraStyle.muted) }
                }.font(.callout).fixedSize(horizontal: false, vertical: true)
                Text(saveDetail).foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
            }
            if choice?.harness == .cursor || choice?.harness == .claude {
                Text(choice?.harness == .cursor ? ProviderAccount.cursorTerms : ProviderAccount.claudeTerms)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if !saving && !validChoice && !(reductionOnly && permission == .fullAccess) {
                Text("Choose a model from a connected account. If the chat changed, reopen this editor.")
                    .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(verbatim: error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("models-save-error")
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("models-cancel")
                Spacer()
                Button(saving ? "Saving…" : "Save") {
                    if permission?.expands(review?.permission) == true { confirmEdit = true }
                    else { Task { await save() } }
                }
                    .buttonStyle(AstraButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(!host.isReady || !validChoice || submission == .uncertain)
                    .accessibilityIdentifier("models-save")
            }.disabled(saving)
        }
        .frame(width: 406).padding(22).astraPanel()
        .buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(saving)
        .alert(permission == .fullAccess ? "Allow full access?" : "Allow workspace edits?", isPresented: $confirmEdit) {
            Button("Cancel", role: .cancel) {}
            Button(permission == .fullAccess ? "Allow full access and save" : "Allow edits and save") {
                Task { await save(allowEditing: true) }
            }
        } message: {
            Text("\(review?.name ?? "This agent") · Future turns\n\n\(permission?.detail ?? "")")
        }
    }

    private func optionRows(_ controls: [ModelControl], selection: ModelChoice) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(controls) { control in
                    HStack {
                        Text(verbatim: control.name).lineLimit(2).frame(width: 148, alignment: .leading)
                        if control.values.isEmpty {
                            Text("Provider default · editing unavailable")
                                .font(.callout).foregroundStyle(AstraStyle.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            let value = selection.options?[control.id]
                            selector(control.name, value: value.map(control.title) ?? control.defaultLabel,
                                     identifier: "models-option-" + control.id) {
                                ModelOptionItems(control: control, selection: value) { updated in
                                    self.choice?.setOption(control.id, updated)
                                }
                            }
                        }
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: CGFloat(min(controls.count, 3)) * 44)
    }

    private func selector<Content: View>(_ title: String, value: String, identifier: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            Text(verbatim: value).lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).frame(height: 34)
        .astraCard(radius: 9)
        .accessibilityLabel(title).accessibilityValue(value).help(value)
        .accessibilityIdentifier(identifier ?? "models-" + title.lowercased())
    }

    private var saveDetail: String {
        if reductionOnly {
            return "Choose a lower permission level. Saving leaves messages paused until you select Resume queue."
        }
        if let choice, choice.harness.rawValue != review?.agent.provider {
            return "Saving links this chat to the selected account. Model and effort can affect cost."
        }
        return "Model and effort can affect usage and cost."
    }

    private var validChoice: Bool {
        if scoped {
            guard let choice, let permission, let review, review.id == target else { return false }
            return review.matchesSelection(choice, permission: permission, host: host)
        }
        guard host.hasLiveSnapshot, host.snapshot?.main?.target == target else { return false }
        guard let choice else { return role != .current }
        guard let provider, host.snapshot?.providers.contains(provider) == true else { return false }
        return choice.allowed(in: provider, role: role)
    }

    private func save(allowEditing: Bool = false) async {
        guard !saving, submission != .uncertain, host.isReady, validChoice else { return }
        guard !Task.isCancelled else { submission = .cancelled; error = "Save cancelled."; return }
        submission = .pending
        error = nil
        do {
            if scoped, let choice, let permission, let review {
                try await review.save(choice, permission: permission, allowEditing: allowEditing,
                                      pinReadOnly: access.pinReadOnly, host: host)
                onSave(defaults)
            } else {
                onSave(try await defaults.saving(choice, for: role, host: host, target: target, provider: provider))
            }
            submission = .confirmed
            dismiss()
        } catch {
            submission = MutationOutcome.afterDispatch(error)
            if submission == .uncertain {
                self.error = "Save unconfirmed. Close and reopen this editor to check the saved choices."
            } else if scoped {
                self.error = "Settings couldn’t be confirmed. Reopen this conversation to check the account and current choices."
            } else { self.error = error.localizedDescription }
        }
    }
}

/// Group paths are display labels only. Keep opaque provider values intact.
struct ModelOptionItems: View {
    let control: ModelControl
    let selection: String?
    let update: @MainActor @Sendable (String?) -> Void

    var body: some View {
        if control.values.isEmpty {
            Text("Provider default · editing unavailable")
        } else {
            Picker(control.name, selection: Binding<String?>(get: { selection }, set: update)) {
                Text(verbatim: control.defaultLabel).tag(String?.none)
                ForEach(control.values, id: \.self) { value in
                    Text(verbatim: control.title(value)).tag(Optional(value))
                }
            }.pickerStyle(.inline)
        }
    }
}
