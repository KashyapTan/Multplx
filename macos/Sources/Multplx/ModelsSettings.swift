import SwiftUI

extension ProviderStatus {
    var label: String {
        switch self {
        case .checking: "Checking…"
        case .missing: "Not installed"
        case .signedOut: "Signed out"
        case .connected: "Connected"
        case .unknown: "Sign-in unverified"
        }
    }

    var icon: String {
        switch self {
        case .checking, .missing: "circle-dashed"
        case .signedOut: "circle"
        case .connected: "circle-check"
        case .unknown: "circle-help"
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
            ModelsPane(home: workspace.home, connections: workspace.providerConnections, chat: workspace.chat,
                       environment: workspace.settingsEnvironment)
                .id(workspace.home)
        }
    }
}

struct ModelsPane: View {
    let home: URL?
    @ObservedObject var connections: ProviderConnections
    @ObservedObject var chat: ChatController
    let environment: [String: String]
    @State private var defaults: ModelDefaults?
    @State private var error: String?
    @State private var refreshing = false
    @State private var editing: ModelRole?
    @State private var install: ChatHarness?
    @State private var piLogin = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Models").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { Task { await refresh() } } label: {
                    AstraLabel(refreshing ? "Checking…" : "Refresh", icon: "rotate-cw")
                }
                .disabled(refreshing || connections.active != nil)
                .help("Check installed providers, sign-in status and saved models")
                .accessibilityIdentifier("models-refresh")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    heading("Providers")
                    Text("Multplx checks for existing sign-ins on this Mac. Choose a provider to install it or sign in.")
                        .font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            ForEach(ChatHarness.allCases) { provider in
                                connection(provider).frame(minWidth: 215)
                            }
                        }
                        VStack(spacing: 12) {
                            HStack(spacing: 12) { connection(.codex); connection(.claude) }
                            HStack(spacing: 12) { connection(.cursor); connection(.pi) }
                        }
                    }
                    ForEach(ChatHarness.allCases) { provider in
                        if let message = connections.message(provider) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(provider.displayName).fontWeight(.medium)
                                Text(verbatim: message).textSelection(.enabled)
                            }
                            .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    heading("Model defaults").padding(.top, 12)
                    if let defaults {
                        VStack(spacing: 0) {
                            ForEach(ModelRole.allCases) { role in
                                if role != .primary { Divider().padding(.leading, 56) }
                                roleButton(role, choice: defaults[role])
                            }
                        }
                        .astraCard()
                        Text("Defaults apply to new sessions. Ask the orchestrator for a specific model to override them for a task.")
                            .font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        if let live = chat.primaryProvider {
                            let summary = [live.displayName, chat.sessionTelemetry.model, chat.sessionTelemetry.effort]
                                .compactMap { $0 }.joined(separator: " · ")
                            AstraLabel("Current chat stays on " + summary, icon: "messages-square")
                                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                        }
                    } else if let error {
                        AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    } else {
                        WorkspaceLoading("Reading defaults…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
        }
        .task { await refresh() }
        .sheet(item: $editing) { role in
            if let home {
                ModelEditor(role: role, home: home, connections: connections, chat: chat, environment: environment) { confirmed in
                    defaults = confirmed
                    chat.refreshLaunchChoices()
                }
            }
        }
        .alert("Install \(install?.displayName ?? "provider")?", isPresented: Binding(presenting: $install),
               presenting: install) { provider in
            Button("Cancel", role: .cancel) {}
            Button("Install") { connections.install(provider) }
        } message: { provider in
            Text(verbatim: ProviderConnections.installDescription(provider))
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func roleButton(_ role: ModelRole, choice: ModelChoice?) -> some View {
        let summary = choice?.description ?? role.automatic
        return Button { editing = role } label: {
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
        let title = provider.displayName
        return Group {
            if connections.active == provider {
                Button { connections.cancel() } label: {
                    providerContent(provider, status: status, action: "Cancel")
                }.accessibilityLabel("Cancel " + title)
            } else if status == .checking || status == .connected {
                providerContent(provider, status: status, action: nil)
                    .help("Checks for local credentials. Model access depends on your account.")
                    .accessibilityElement(children: .combine)
            } else if status == .missing && connections.needsHomebrew(provider),
                      let brew = URL(string: "https://brew.sh/") {
                Button { openURL(brew) } label: {
                    providerContent(provider, status: status, action: "Get Homebrew")
                }
                .accessibilityLabel("Get Homebrew to install " + title)
            } else if provider == .pi && status != .missing {
                Button { piLogin = true } label: {
                    providerContent(provider, status: status, action: "Sign in")
                }
                .accessibilityLabel("Sign in to Pi").accessibilityValue(status.label)
                .confirmationDialog("Sign in to Pi", isPresented: $piLogin, titleVisibility: .visible) {
                    Button("Sign in with ChatGPT") { connections.signIn(.pi, piProvider: .chatGPT) }
                    Button("Sign in with Google AI Ultra") { connections.signIn(.pi, piProvider: .google) }
                    Button("Cancel", role: .cancel) {}
                }
            } else {
                let missing = status == .missing
                Button {
                    if missing { install = provider }
                    else { connections.signIn(provider) }
                } label: {
                    providerContent(provider, status: status, action: missing ? "Install" : "Sign in")
                }
                .accessibilityLabel((missing ? "Install " : "Sign in to ") + title)
                .accessibilityValue(status.label)
            }
        }
        .buttonStyle(.plain)
        .disabled(connections.active != nil && connections.active != provider)
        .accessibilityIdentifier("models-provider-\(provider.rawValue)")
    }

    private func providerContent(_ provider: ChatHarness, status: ProviderStatus, action: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(provider.displayName).font(.system(size: 15, weight: .semibold))
                Spacer(minLength: 4)
                if let action {
                    HStack(spacing: 4) {
                        Text(action).font(.system(size: 13, weight: .medium))
                        AstraIcon(action == "Install" ? "download" : action == "Cancel" ? "x" : "arrow-up-right", size: 14)
                    }
                }
            }
            AstraLabel(status.label, icon: status.icon)
                .font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle()).astraSelection(false)
        .astraCard()
    }

    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        async let discovery: Void = connections.refresh()
        error = nil
        if let home {
            do { defaults = try await ModelDefaults.load(home: home, environment: environment) }
            catch {
                defaults = nil
                self.error = error.localizedDescription
            }
        } else {
            error = "Connect a workspace to choose model defaults."
        }
        await discovery
        chat.refreshLaunchChoices()
    }
}
