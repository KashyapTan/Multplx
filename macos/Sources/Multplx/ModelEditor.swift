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

/// The same primary choice is available during setup, before Chat starts, and in Models.
struct OrchestratorModelSetting: View {
    let workspace: Workspace

    var body: some View {
        if !workspace.demo, let home = workspace.home {
            PrimaryModelButton(controller: workspace.chat, home: home, connections: workspace.providerConnections, environment: workspace.settingsEnvironment)
        }
    }
}

struct PrimaryModelButton: View {
    @ObservedObject var controller: ChatController
    let home: URL
    let connections: ProviderConnections
    var selected: ChatHarness?
    var environment = PortfolioRuntime.environment
    var onSelect: (() -> Void)?
    @State private var editing = false

    var body: some View {
        let choice = controller.preferredModel
        Group {
            if onSelect != nil {
                let label = choice?.harness == selected ? choice?.description : nil
                Button { editing = true } label: {
                    AstraLabel(label ?? "Choose model", icon: "sliders-horizontal")
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 335)
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .help("Choose the default orchestrator model for new conversations")
                .accessibilityIdentifier("chat-choose-model")
            } else {
                AstraSettingRow(title: "Orchestrator model", detail: choice?.description ?? "Automatic for new conversations") {
                    Button("Choose model") { editing = true }
                        .accessibilityIdentifier("setup-choose-model")
                }
            }
        }
        .sheet(isPresented: $editing) {
            ModelEditor(role: .primary, home: home, connections: connections, chat: controller,
                        initialProvider: selected, environment: environment) { _ in
                controller.refreshLaunchChoices()
                onSelect?()
            }
            .task { await connections.refresh() }
        }
    }
}

struct ModelEditor: View {
    let role: ModelRole
    let home: URL
    @ObservedObject var connections: ProviderConnections
    let chat: ChatController
    var initialProvider: ChatHarness?
    @State private var activeModels: [CodexSlashModel] = []
    var environment = PortfolioRuntime.environment
    let onSave: (ModelDefaults) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var defaults: ModelDefaults?
    @State private var choice: ModelChoice?
    @State private var custom = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(role.title).font(.system(size: 19, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if defaults != nil {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("Provider")
                        selector("Provider", value: choice?.harness.displayName ?? role.automatic) {
                            Button(role.automatic) { choose(nil) }
                            Divider()
                            ForEach(ChatHarness.allCases) { provider in
                                let status = connections.status(provider)
                                let name = provider.displayName + (status == .connected ? "" : " · " + status.label)
                                Button(name) { choose(provider) }.disabled(status == .missing)
                            }
                        }
                    }
                    if let choice {
                        GridRow {
                            Text("Model")
                            selector("Model", value: custom ? "Custom ID" :
                                        choice.model == "default" ? "Provider default" : choice.model) {
                                Button("Provider default") { selectModel("default") }
                                ForEach(catalog(choice.harness), id: \.self) { id in
                                    Button(id) { selectModel(id) }
                                }
                                Divider()
                                Button("Custom ID…") { selectModel("", custom: true) }
                            }
                        }
                        if custom {
                            GridRow {
                                Text("Model ID")
                                TextField("Enter the exact model ID", text: Binding(
                                    get: { self.choice?.model ?? "" },
                                    set: { selectModel($0, custom: true) }
                                ))
                                .astraField().accessibilityIdentifier("models-custom-id")
                            }
                        }
                        if !efforts(choice).isEmpty || choice.effort != "default" {
                            GridRow {
                                Text("Effort")
                                selector("Effort", value: ModelChoice.effortName(choice.effort)) {
                                    ForEach(["default"] + efforts(choice), id: \.self) { value in
                                        Button(ModelChoice.effortName(value)) { self.choice?.effort = value }
                                    }
                                }
                            }
                        }
                    }
                }
                .disabled(saving)
                Text(hint).font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if error == nil {
                WorkspaceLoading("Loading models…")
            }
            if let error {
                ScrollView { Text(verbatim: error).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 52).accessibilityIdentifier("models-save-error")
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("models-cancel")
                Spacer()
                if error != nil {
                    Button("Reload") { Task { await load() } }
                }
                Button(saving ? "Saving…" : "Save") { Task { await save() } }
                    .buttonStyle(AstraButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                    .disabled(defaults == nil || !validChoice)
                    .accessibilityIdentifier("models-save")
            }.disabled(saving)
        }
        .frame(width: 406).padding(22).astraPanel()
        .buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(saving)
        .task(id: home) { await load() }
        .task(id: home) { activeModels = await chat.modelsForSettings(home: home) }
    }

    private func selector<Content: View>(_ title: String, value: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            HStack {
                Text(verbatim: value).lineLimit(1).truncationMode(.middle)
                Spacer()
                AstraIcon("chevrons-up-down", size: 14)
            }
            .padding(.horizontal, 10).frame(height: 34)
            .astraCard(radius: 9).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .accessibilityLabel(title).accessibilityValue(value).help(value)
        .accessibilityIdentifier("models-" + title.lowercased())
    }

    private func catalog(_ provider: ChatHarness) -> [String] {
        var ids = provider == .codex ? activeModels.map(\.id) : []
        ids += connections.models(provider)
        var seen = Set<String>()
        return ids.filter { $0 != "default" && seen.insert($0).inserted }
    }

    private func efforts(_ choice: ModelChoice) -> [String] {
        guard choice.harness == .codex, let active = activeModels.first(where: { $0.id == choice.model })
        else { return choice.efforts }
        let supported = active.efforts.map(\.id)
        return choice.efforts.filter(supported.contains)
    }

    private var validChoice: Bool {
        guard let choice else { return true }
        return choice.validModel && (choice.effort == "default" || efforts(choice).contains(choice.effort))
    }

    private var hint: String {
        guard let choice else { return role.automaticDetail }
        if !choice.validModel { return "Enter one model ID without spaces, up to 512 bytes." }
        if !validChoice { return "Choose an effort level supported by this model." }
        switch connections.status(choice.harness) {
        case .missing, .signedOut:
            return "Connect \(choice.harness.displayName) in Models before starting a session."
        default:
            return "Applies to new sessions only. Available models and effort levels depend on your provider."
        }
    }

    private func choose(_ provider: ChatHarness?) {
        guard provider != choice?.harness else { return }
        choice = provider.map { ModelChoice(harness: $0) }
        custom = false
    }

    private func selectModel(_ model: String, custom: Bool = false) {
        self.custom = custom
        choice?.model = model
        if let choice, !efforts(choice).contains(choice.effort) { self.choice?.effort = "default" }
    }

    private func load() async {
        defaults = nil
        error = nil
        do {
            let result = try await ModelDefaults.load(home: home, environment: environment)
            defaults = result
            choice = result[role]
            if let initialProvider { choose(initialProvider) }
            custom = choice.map { $0.model != "default" && !catalog($0.harness).contains($0.model) } ?? false
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() async {
        guard let defaults, !saving, validChoice else { return }
        saving = true
        defer { saving = false }
        do {
            let confirmed = try await defaults.saving(choice, for: role, home: home, environment: environment)
            onSave(confirmed)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
