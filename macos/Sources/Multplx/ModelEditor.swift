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
    let onSave: (ModelDefaults) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choice: ModelChoice?
    @State private var providers: [NativeProviderInfo] = []
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(role.title).font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(role.detail).foregroundStyle(AstraStyle.muted)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("Provider")
                    selector("Provider", value: choice?.harness.displayName ?? role.automatic) {
                        if role != .current {
                            Button(role.automatic) { choice = nil }
                            Divider()
                        }
                        ForEach(ChatHarness.allCases) { harness in
                            let available = models(harness)
                            Button(harness.displayName) {
                                if let model = available.first { choice = ModelChoice(harness: harness, model: model) }
                            }.disabled(available.isEmpty)
                        }
                    }
                }
                if let choice {
                    GridRow {
                        Text("Model")
                        selector("Model", value: choice.model) {
                            ForEach(models(choice.harness), id: \.self) { id in
                                Button(id) { self.choice = ModelChoice(harness: choice.harness, model: id) }
                            }
                        }
                    }
                    if role != .current, let provider, !choice.efforts(in: provider).isEmpty || choice.effort != "default" {
                        GridRow {
                            Text("Effort")
                            selector("Effort", value: ModelChoice.effortName(choice.effort)) {
                                ForEach(["default"] + choice.efforts(in: provider), id: \.self) { value in
                                    Button(ModelChoice.effortName(value)) { self.choice?.effort = value }
                                }
                            }
                        }
                    }
                }
            }.disabled(saving)
            if !validChoice {
                Text("Select an available model from a connected account. If the conversation changed, reopen this editor.")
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
                Button(saving ? "Saving…" : "Save") { Task { await save() } }
                    .buttonStyle(AstraButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(!validChoice)
                    .accessibilityIdentifier("models-save")
            }.disabled(saving)
        }
        .frame(width: 406).padding(22).astraPanel()
        .buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(saving)
        .onAppear {
            providers = host.snapshot?.providers ?? []
            choice = defaults[role]
            if role == .current, let current = host.snapshot?.main,
               let harness = ChatHarness(rawValue: current.provider),
               let model = current.requestedModel ?? models(harness).first {
                choice = ModelChoice(harness: harness, model: model)
            }
        }
    }

    private func selector<Content: View>(_ title: String, value: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            Text(verbatim: value).lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10).frame(height: 34)
        .astraCard(radius: 9)
        .accessibilityLabel(title).accessibilityValue(value).help(value)
        .accessibilityIdentifier("models-" + title.lowercased())
    }

    private var provider: NativeProviderInfo? { providers.first { $0.id == choice?.harness.rawValue } }

    private func models(_ harness: ChatHarness) -> [String] {
        if role == .current, target.sessionID != nil, host.snapshot?.main?.provider != harness.rawValue { return [] }
        return ProviderAccount(providers.first { $0.id == harness.rawValue }).models
    }

    private var validChoice: Bool {
        guard host.isReady, host.snapshot?.main?.target == target else { return false }
        guard let choice else { return role != .current }
        guard let provider, host.snapshot?.providers.contains(provider) == true else { return false }
        return choice.allowed(in: provider, role: role)
    }

    private func save() async {
        guard !saving, validChoice else { return }
        saving = true
        defer { saving = false }
        do {
            onSave(try await defaults.saving(choice, for: role, host: host, target: target, provider: provider))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
