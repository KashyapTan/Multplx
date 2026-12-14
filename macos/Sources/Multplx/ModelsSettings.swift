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
    @State private var expanded: Set<ChatHarness> = []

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
                        heading("Chat").padding(.top, 4)
                        let current = ChatHarness(rawValue: main.provider).flatMap { harness in
                            main.requestedModel.map { ModelChoice(harness: harness, model: $0) }
                        }
                        roleButton(.current, choice: current).astraCard()
                            .disabled(!host.isReady || main.target.turnID != nil || !main.queue.isEmpty)
                        if let actual = main.actualModel, actual != main.requestedModel {
                            Text("Running model · \(actual)").font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                        }
                        if main.target.turnID != nil || !main.queue.isEmpty {
                            Text("Wait for the turn and its queue to finish before changing the model.")
                        }
                    }
                    heading("Model defaults").padding(.top, 4)
                    if let defaults {
                        VStack(spacing: 0) {
                            ForEach(ModelRole.allCases.filter { $0 != .current }) { role in
                                if role != .primary { Divider().padding(.leading, 48) }
                                roleButton(role, choice: defaults[role])
                            }
                        }.astraCard().disabled(!host.isReady)
                        Text("Applies to new sessions only.")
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
                  message: Text(verbatim: review.display + "\n\nOnly Multplx signs out. Saved chats still require this account and workspace. Choose Connect to sign in again."),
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
                Text(role.title).font(.system(size: 14, weight: .medium)).fixedSize()
                Spacer(minLength: 0)
                Text(verbatim: summary).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.trailing)
                AstraIcon("chevron-right", size: 16).foregroundStyle(AstraStyle.muted)
            }
            .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).astraSelection(false)
        .help(role.detail + " · " + summary)
        .accessibilityLabel("Edit " + role.title.lowercased()).accessibilityValue(summary)
        .accessibilityHint(role.detail)
        .accessibilityIdentifier("models-edit-\(role.rawValue)")
    }

    private func connection(_ provider: ChatHarness) -> some View {
        let status = connections.status(provider)
        let info = host.snapshot?.providers.first { $0.id == provider.rawValue }
        let account = ProviderAccount(info)
        let details = expanded.contains(provider)
        let identified = info?.state == "connected" && host.isReady && info?.account?.isEmpty == false
        let pending = connections.active == provider || (provider == .codex && connections.pendingSignOut != nil)
        let reason = connections.message(provider) ?? account.detail
        let important = pending || connections.notice(provider) != nil || status == .unknown || info?.state == "changed"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if details { expanded.remove(provider) } else { expanded.insert(provider) }
                } label: {
                    HStack(spacing: 8) {
                        AstraIcon(details ? "chevron-down" : "chevron-right", size: 14)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(provider.displayName).font(.system(size: 14, weight: .medium))
                                AstraLabel(status.label, icon: status.icon).foregroundStyle(AstraStyle.muted)
                            }
                            if identified {
                                Text(verbatim: account.display).foregroundStyle(AstraStyle.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("models-account-\(provider.rawValue)")
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(provider.displayName + " account details")
                .accessibilityValue(status.label + (identified ? " · " + account.display : "") +
                                    (details ? " · Expanded" : " · Collapsed"))
                .accessibilityIdentifier("models-details-\(provider.rawValue)")
                providerAction(provider, info: info, status: status)
            }
            if let reason, details || important {
                Text(verbatim: reason).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(AstraStyle.muted).padding(.leading, 22)
            }
            if status == .connected && provider == .codex {
                if let issue = connections.usageMessage(provider) {
                    Text(verbatim: issue).foregroundStyle(AstraStyle.muted).padding(.leading, 22)
                } else if info?.usage?.allowed != true {
                    Text(verbatim: info?.usage?.allowance ?? "Included usage unverified")
                        .foregroundStyle(AstraStyle.muted).padding(.leading, 22)
                }
            } else if provider == .codex && (status == .missing || status == .installed || status == .signedOut) {
                Text("Requires ChatGPT. Plan limits and charges apply.").foregroundStyle(AstraStyle.muted).padding(.leading, 22)
            }
            if details {
                VStack(alignment: .leading, spacing: 8) {
                    if let version = account.version { Text("Version \(version)") }
                    if status == .connected {
                        Text("\(account.models.count) models available")
                        if let usage = info?.usage, usage.allowed == true, connections.usageMessage(provider) == nil {
                            Text(verbatim: usage.allowance)
                        }
                    } else if info == nil || (status == .unavailable && reason == nil) {
                        Text("This build can’t verify this provider.")
                    } else if status == .missing && provider == .codex {
                        Text("Connect to select or download a verified copy.")
                    }
                    if provider == .codex, let review = connections.reviewSignOut() {
                        Button("Sign Out…") { signOut = review }
                            .accessibilityLabel("Sign Out of Codex")
                            .accessibilityIdentifier("models-sign-out-codex")
                    }
                    if provider == .codex, account.version == "0.174.0", [.installed, .signedOut, .connected].contains(status) {
                        Button("Update Codex…") { connections.updateCodex() }
                            .disabled(!canConnect)
                            .accessibilityIdentifier("models-update-codex")
                    }
                }
                .padding(.leading, 22).padding(.top, 4)
            }
        }
        .font(.system(size: 13)).padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var canConnect: Bool {
        host.isReady && connections.active == nil && !connections.signingOut &&
            connections.pendingSignOut == nil && connections.refreshingUsage == nil
    }

    @ViewBuilder private func providerAction(_ provider: ChatHarness, info: NativeProviderInfo?, status: ProviderStatus) -> some View {
        if provider == .codex && connections.signingOut {
            ProgressView().controlSize(.small).accessibilityLabel("Signing out")
        } else if provider == .codex, let pending = connections.pendingSignOut {
            Button("Check sign-out") { Task { await connections.signOut(pending) } }
                .disabled(!host.isReady)
                .accessibilityIdentifier("models-check-sign-out")
        } else if connections.active == provider {
            Button("Cancel") { connections.cancel() }
                .accessibilityLabel("Cancel " + provider.displayName)
        } else if provider == .codex && status == .connected {
            Button(connections.refreshingUsage == provider ? "Checking…" : "Verify") {
                Task { await connections.refreshUsage(provider) }
            }
            .help("Verify the connected account and refresh usage")
            .accessibilityLabel("Verify Codex")
            .accessibilityIdentifier("models-provider-codex")
            .disabled(!connections.canRefreshUsage(provider))
        } else if status == .installed || status == .signedOut || (status == .missing && provider == .codex)
                    || info?.state == "failed" {
            Button("Connect") { connections.connect(provider) }
                .disabled(!canConnect)
                .accessibilityLabel("Connect " + provider.displayName)
                .accessibilityIdentifier("models-provider-\(provider.rawValue)")
        }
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
            self.error = host.problem?.message ?? "Couldn’t load model defaults. Check again to retry."
        }
    }
}
