import SwiftUI

extension ProviderStatus {
    var label: String {
        switch self {
        case .checking: "Checking…"
        case .missing: "Not installed"
        case .installed: "Installed"
        case .signedOut: "Signed out"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .unavailable: "Unavailable"
        case .unknown: "Unverified"
        }
    }

    var icon: String {
        switch self {
        case .checking, .connecting, .missing: "circle-dashed"
        case .signedOut, .installed: "circle"
        case .connected: "circle-check"
        case .unknown, .unavailable: "circle-help"
        }
    }
}

struct ModelsSettings: View {
    let workspace: Workspace

    var body: some View {
        if workspace.demo {
            Text("Open a workspace to connect providers and edit model defaults.")
                .foregroundStyle(AstraStyle.muted)
        } else {
            ModelsPane(host: workspace.host, connections: workspace.providerConnections)
        }
    }
}

struct ModelsPane: View {
    let host: NativeHostStore
    @ObservedObject var connections: ProviderConnections
    @State private var defaults: ModelDefaults?
    @State private var error: String?
    @State private var refreshing = false
    @State private var editing: Edit?

    private struct Edit: Identifiable {
        let role: ModelRole
        let target: NativeTarget
        var id: ModelRole { role }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Models").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { Task { await refresh() } } label: {
                    AstraLabel(refreshing ? "Checking…" : "Check again", icon: "rotate-cw")
                }
                .disabled(refreshing)
                .help("Check installed providers, connection status and saved models")
                .accessibilityIdentifier("models-refresh")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    heading("Providers")
                    VStack(spacing: 0) {
                        ForEach(ChatHarness.allCases) { provider in
                            if provider != .codex { Divider() }
                            connection(provider)
                        }
                    }.astraCard()
                    if let main = host.snapshot?.main {
                        heading("Orchestrator").padding(.top, 4)
                        let current = ChatHarness(rawValue: main.provider).flatMap { harness in
                            main.requestedModel.map { ModelChoice(harness: harness, model: $0) }
                        }
                        roleButton(.current, choice: current).astraCard()
                            .disabled(!host.isReady || main.target.turnID != nil || !main.queue.isEmpty)
                        let actual = main.actualModel ?? "Unavailable until the provider confirms it"
                        Text("Effective model · \(actual)").font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                        if main.target.turnID != nil || !main.queue.isEmpty {
                            Text("Wait for the turn and its queue to finish before changing the model.")
                        }
                    }
                    heading("Model defaults").padding(.top, 4)
                    if let defaults {
                        VStack(spacing: 0) {
                            ForEach(ModelRole.allCases.filter { $0 != .current }) { role in
                                if role != .primary { Divider().padding(.leading, 56) }
                                roleButton(role, choice: defaults[role])
                            }
                        }.astraCard().disabled(!host.isReady)
                        Text("Defaults apply to new sessions. Effort choices depend on the model and account.")
                            .font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let error {
                        AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    } else if refreshing && defaults == nil { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
        }
        .task { await refresh() }
        .sheet(item: $editing) { edit in
            ModelEditor(role: edit.role, host: host, target: edit.target, defaults: defaults ?? ModelDefaults()) { confirmed in
                if edit.role != .current { defaults = confirmed }
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func roleButton(_ role: ModelRole, choice: ModelChoice?) -> some View {
        let summary = choice?.description ?? role.automatic
        return Button {
            if let target = host.snapshot?.main?.target { editing = Edit(role: role, target: target) }
        } label: {
            HStack(spacing: 12) {
                AstraAvatar(role: role.title, id: role == .primary ? GraphModel.rootID : role.rawValue, size: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(role.title).font(.system(size: 14, weight: .medium))
                    Text(role.detail).font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                }
                .fixedSize()
                Spacer(minLength: 0)
                Text(verbatim: summary).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.trailing)
                AstraIcon("chevron-right", size: 16).foregroundStyle(AstraStyle.muted)
            }
            .padding(16).frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).astraSelection(false)
        .help("Edit \(role.title.lowercased()) · \(summary)")
        .accessibilityLabel("Edit " + role.title.lowercased()).accessibilityValue(summary)
        .accessibilityHint(role.detail)
        .accessibilityIdentifier("models-edit-\(role.rawValue)")
    }

    private func connection(_ provider: ChatHarness) -> some View {
        let status = connections.status(provider)
        let info = host.snapshot?.providers.first { $0.id == provider.rawValue }
        let account = ProviderAccount(info)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(provider.displayName).font(.system(size: 15, weight: .semibold))
                    AstraLabel([status.label, account.version].compactMap { $0 }.joined(separator: " · "), icon: status.icon)
                        .foregroundStyle(AstraStyle.muted)
                }
                Spacer(minLength: 4)
                if connections.active == provider {
                    Button("Cancel") { connections.cancel() }
                        .accessibilityLabel("Cancel " + provider.displayName)
                } else if status == .installed || status == .signedOut || (status == .missing && provider == .codex)
                            || info?.state == "failed" || status == .connected {
                    Button(status == .connected ? "Verify account" : "Connect") { connections.connect(provider) }
                        .disabled(!host.isReady || connections.active != nil)
                        .accessibilityLabel((status == .connected ? "Verify " : "Connect ") + provider.displayName)
                        .accessibilityIdentifier("models-provider-\(provider.rawValue)")
                }
            }
            if provider == .codex, account.version == "0.174.0", [.installed, .signedOut, .connected].contains(status) {
                Button("Update Codex…") { connections.updateCodex() }
                    .disabled(!host.isReady || connections.active != nil)
                    .accessibilityIdentifier("models-update-codex")
            }
            if status == .connected, let binding = account.account {
                Text("Account · …\(binding.suffix(8))   ·   \(account.models.count) models available")
            }
            if let message = connections.message(provider) ?? account.detail {
                Text(verbatim: message).textSelection(.enabled).foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if provider == .codex {
                Text("Requires an eligible ChatGPT account. Plan limits apply.").foregroundStyle(AstraStyle.muted)
            } else if status != .connected {
                Text("Account and session support is unverified for this build.").foregroundStyle(AstraStyle.muted)
            }
        }.font(.system(size: 13)).padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        await connections.refresh()
        error = nil
        do {
            guard let target = host.snapshot?.main?.target else { throw host.problem ?? NativeHostError.disconnected }
            defaults = try await ModelDefaults.load(host: host, target: target)
        } catch {
            defaults = nil
            self.error = error.localizedDescription
        }
    }
}
