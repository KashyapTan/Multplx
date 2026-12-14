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
    @State private var signOut: ProviderConnections.AccountReview?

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
        .alert(item: $signOut) { review in
            Alert(title: Text("Sign out of Codex?"),
                  message: Text(verbatim: review.display + "\n\nThis signs out the private Codex profile in Multplx. Saved chats still require this account and workspace. Choose Connect separately to sign in again."),
                  primaryButton: .destructive(Text("Sign Out")) { Task { await connections.signOut(review) } },
                  secondaryButton: .cancel())
        }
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
                if provider == .codex && connections.signingOut {
                    ProgressView().controlSize(.small).accessibilityLabel("Signing out")
                } else if provider == .codex, let pending = connections.pendingSignOut {
                    Button("Check sign-out") { Task { await connections.signOut(pending) } }
                        .disabled(!host.isReady)
                        .accessibilityIdentifier("models-check-sign-out")
                } else if connections.active == provider {
                    Button("Cancel") { connections.cancel() }
                        .accessibilityLabel("Cancel " + provider.displayName)
                } else if provider == .codex, let review = connections.reviewSignOut() {
                    Button("Sign Out…") { signOut = review }
                        .accessibilityLabel("Sign Out of Codex")
                        .accessibilityIdentifier("models-sign-out-codex")
                } else if status == .installed || status == .signedOut || (status == .missing && provider == .codex)
                            || info?.state == "failed" {
                    Button("Connect") { connections.connect(provider) }
                        .disabled(!host.isReady || connections.active != nil || connections.signingOut || connections.pendingSignOut != nil)
                        .accessibilityLabel("Connect " + provider.displayName)
                        .accessibilityIdentifier("models-provider-\(provider.rawValue)")
                }
            }
            if provider == .codex, account.version == "0.174.0", [.installed, .signedOut, .connected].contains(status) {
                Button("Update Codex…") { connections.updateCodex() }
                    .disabled(!host.isReady || connections.active != nil || connections.signingOut || connections.pendingSignOut != nil)
                    .accessibilityIdentifier("models-update-codex")
            }
            if status == .connected {
                Text(verbatim: account.display)
                    .fontWeight(.medium).accessibilityIdentifier("models-account-\(provider.rawValue)")
                Text("\(account.models.count) models available").foregroundStyle(AstraStyle.muted)
                if provider == .codex {
                    HStack {
                        Text(verbatim: connections.usageMessage(provider) ?? info?.usage?.allowance ?? "Included usage unverified")
                            .foregroundStyle(AstraStyle.muted)
                        Spacer()
                        Button(connections.refreshingUsage == provider ? "Checking…" : "Refresh usage") {
                            Task { await connections.refreshUsage(provider) }
                        }
                        .disabled(!connections.canRefreshUsage(provider))
                        .accessibilityIdentifier("models-refresh-usage")
                    }
                }
            }
            if let message = connections.message(provider) ?? account.detail {
                Text(verbatim: message).textSelection(.enabled).foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if provider == .codex && status != .connected {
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
