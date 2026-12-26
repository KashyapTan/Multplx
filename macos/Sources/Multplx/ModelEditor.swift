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
    @State private var confirmDiscard = false
    @State private var original: ModelChoice?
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
                  let model = current.requestedModel {
            initial = ModelChoice(harness: harness, model: model)
        }
        _original = State(initialValue: initial)
        _choice = State(initialValue: initial)
        _access = State(initialValue: ChatPermissionDraft(review))
        _provider = State(initialValue: review?.provider ?? snapshot?.providers.first { $0.id == initial?.harness.rawValue })
    }

    struct ProviderOption: Identifiable {
        let id: ChatHarness
        let info: NativeProviderInfo?
        let models: [String]
        let unavailable: String

        init(_ harness: ChatHarness, info: NativeProviderInfo?, unavailable: String = "Unavailable") {
            id = harness
            self.info = info
            models = ProviderAccount(info).models
            self.unavailable = unavailable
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
            if supported { return ProviderOption(harness, info: info) }
            let unavailable: String
            if info.executionHold?.installationHold == true {
                unavailable = info.recoveryExpected?.isEmpty == false ? "Recover installation" : "Recheck installation"
            } else if info.executionBlocked {
                unavailable = "Review connection in Models & accounts"
            } else {
                switch ProviderAccount(info).status {
                case .connected: unavailable = role == .current ? "Unavailable for this chat" : "Unavailable for this role"
                case .verificationRequired: unavailable = "Verify account"
                case .planReview: unavailable = "Review plan access"
                case .signedOut: unavailable = "Sign in"
                default: unavailable = ProviderAccount(info).status.label
                }
            }
            return ProviderOption(harness, info: nil, unavailable: unavailable)
        }
    }

    private var changed: Bool {
        original != choice || permission != review?.permission || access.pinReadOnly
    }

    private func close() {
        guard !saving else { return }
        if changed { confirmDiscard = true } else { dismiss() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(role.title + " model").font(SettingsLayout.sectionFont).accessibilityAddTraits(.isHeader)
                Spacer()
                AstraIconButton("Close", icon: "x") { close() }.disabled(saving)
            }
            .padding(.horizontal, 24).frame(minHeight: 62)
            Divider()
            AstraScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: role == .current ? (review?.name ?? "Current chat") + " · " + role.detail : role.detail)
                        .foregroundStyle(AstraStyle.muted)
                    ModelChoiceGroups(role: role, options: providerOptions, choice: choice) { selected, reviewed in
                        choice = selected
                        provider = reviewed
                    }
                    .disabled(reductionOnly || saving)
                    if !scoped, let provider, original?.harness == choice?.harness, original?.changedAccount(provider) == true {
                        Text("The saved account changed. Saving uses this account for future assignments.")
                        Text(verbatim: ProviderAccount(provider).display).textSelection(.enabled)
                    }
                    editorControls
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: scoped ? 432 : 362)
            Divider()
            if let error {
                Text(verbatim: error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24).padding(.top, 12)
                    .accessibilityIdentifier("models-save-error")
            } else if !saving && !validChoice && !(reductionOnly && permission == .fullAccess) {
                Text("Choose a model from a connected account. If the chat changed, reopen this editor.")
                    .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24).padding(.top, 12)
            }
            HStack {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("models-cancel")
                Spacer()
                Button(saving ? "Saving…" : "Save") {
                    if permission?.expands(review?.permission) == true { confirmEdit = true }
                    else { Task { await save() } }
                }
                    .buttonStyle(AstraButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(!host.hasLiveSnapshot || !validChoice || submission == .uncertain)
                    .accessibilityLabel(saving ? "Saving…" : "Save")
                    .accessibilityIdentifier("models-save")
            }
            .padding(.horizontal, 24).padding(.vertical, 16).disabled(saving)
        }
        .frame(width: 480)
        .font(.astra(.body))
        .astraPanel()
        .buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(saving || changed)
        .astraModalClose(disabled: saving) { close() }
        .astraAlert("Discard changes?", isPresented: $confirmDiscard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard changes", role: .destructive) { dismiss() }
        }
        .astraAlert(permission == .fullAccess ? "Allow full access?" : "Allow workspace edits?", isPresented: $confirmEdit) {
            Button("Cancel", role: .cancel) {}
            Button(permission == .fullAccess ? "Allow full access and save" : "Allow edits and save") {
                Task { await save(allowEditing: true) }
            }
        } message: {
            Text("\(review?.name ?? "This agent") · Future turns\n\n\(permission?.detail ?? "")")
        }
    }

    private var editorControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                if let choice {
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
                        .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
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
                }.font(.astra(.callout)).fixedSize(horizontal: false, vertical: true)
                Text(saveDetail).foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
            }
            if choice?.harness == .cursor || choice?.harness == .claude {
                Text(choice?.harness == .cursor ? ProviderAccount.cursorTerms : ProviderAccount.claudeTerms)
                    .font(.astra(.callout)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func optionRows(_ controls: [ModelControl], selection: ModelChoice) -> some View {
        VStack(spacing: 8) {
            ForEach(controls) { control in
                HStack {
                    Text(verbatim: control.name).fixedSize(horizontal: false, vertical: true)
                        .frame(width: 148, alignment: .leading)
                    if control.values.isEmpty {
                        Text("Provider default · editing unavailable")
                            .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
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

    private func selector<Content: View>(_ title: String, value: String, identifier: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            HStack(spacing: 8) {
                Text(verbatim: value).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                AstraIcon("chevron-down", size: 12)
            }
            .padding(.horizontal, 10).frame(minHeight: 34)
            .astraCard(radius: 9)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
        }
        .font(.astra(.body))
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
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
        guard !saving, submission != .uncertain, host.hasLiveSnapshot, validChoice else { return }
        guard !Task.isCancelled else { submission = .cancelled; error = "Save cancelled."; return }
        submission = .pending
        error = nil
        guard await host.readySnapshot(for: target) != nil, validChoice else {
            submission = .cancelled
            error = "The workspace changed. Review your selection before trying again."
            return
        }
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
                self.error = "Save unconfirmed. Close this editor and refresh Settings to check your choices."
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
            }.font(.astra(.body)).pickerStyle(.inline)
        }
    }
}
