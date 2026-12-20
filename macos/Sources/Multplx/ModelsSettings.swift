import SwiftUI

extension ProviderStatus {
    var label: String {
        switch self {
        case .checking: "Checking…"
        case .missing: "No workspace copy"
        case .installed: "Installed"
        case .signedOut: "Signed out"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .verificationRequired: "Verification required"
        case .planReview: "Signed in"
        case .unavailable: "Unavailable"
        case .unknown: "Check connection"
        }
    }

    var icon: String {
        switch self {
        case .checking, .connecting, .missing: "circle-dashed"
        case .signedOut, .installed, .planReview: "circle"
        case .connected: "circle-check"
        case .unknown, .verificationRequired, .unavailable: "circle-help"
        }
    }
}

extension ModelRole {
    var settingsIcon: String {
        switch self {
        case .current: "message-square"
        case .primary: "coding-agent"
        case .worker: "agent"
        case .researcher: "search"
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
            ModelsPane(host: workspace.host, connections: workspace.providerConnections, selected: workspace.settingsTarget)
        }
    }
}

struct ModelsPane: View {
    let host: NativeHostStore
    @ObservedObject var connections: ProviderConnections
    var selected: NativeTarget? = nil
    @State private var defaults: ModelDefaults?
    @State private var modelLoadFailed = false
    @State private var refreshing = false
    @State private var editing: Edit?
    @State private var signOut: ProviderConnections.AccountReview?
    @State private var expanded: Set<ChatHarness> = []

    private struct Edit: Identifiable {
        let role: ModelRole
        let target: NativeTarget
        var review: AgentSettings?
        var id: ModelRole { role }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Models").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if refreshing { ProgressView().controlSize(.small).accessibilityLabel("Checking providers") }
                AstraIconButton("Check again", icon: "refresh") { Task { await refresh(rescan: true) } }
                    .disabled(refreshing)
                    .help("Check installed providers, connection status and saved models")
                    .accessibilityIdentifier("models-refresh")
            }
            AstraScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = host.problem {
                        AstraLabel(problem.message, icon: "circle-alert").textSelection(.enabled)
                            .accessibilityIdentifier("models-workspace-error")
                    }
                    heading("Providers")
                    VStack(spacing: 0) {
                        ForEach(ChatHarness.allCases) { provider in
                            if provider != .codex { Divider() }
                            connection(provider)
                        }
                    }.astraCard()
                    if let snapshot = host.snapshot, let agent = snapshot.settingsAgent(selected) {
                        let review = AgentSettings(agent: agent, snapshot: snapshot)
                        heading(review.name).padding(.top, 4)
                        roleButton(.current, choice: review.choice, review: review).astraCard()
                            .disabled(!host.hasLiveSnapshot || review.restriction != nil)
                        if let actual = agent.actualModel, actual != review.choice?.model {
                            Text("Last used · \(actual)").font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                        }
                        if let restriction = review.restriction ?? review.catalogWarning { Text(verbatim: restriction) }
                    } else if selected != nil { Text(NativeHostError.stale.message).textSelection(.enabled) }
                    HStack {
                        heading("Model defaults")
                        AstraInfoButton("About model defaults", detail: "These defaults apply to new sessions. Existing chats keep their current model.")
                    }.padding(.top, 4)
                    if let defaults {
                        VStack(spacing: 0) {
                            ForEach(ModelRole.allCases.filter { $0 != .current }) { role in
                                if role != .primary { Divider().padding(.leading, 48) }
                                roleButton(role, choice: defaults[role])
                            }
                        }.astraCard().disabled(!host.hasLiveSnapshot)
                    }
                    if modelLoadFailed && host.problem == nil {
                        AstraLabel("Couldn’t load model defaults. Check again to retry.", icon: "circle-alert")
                            .textSelection(.enabled)
                    } else if refreshing && defaults == nil { ProgressView().controlSize(.small) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
        }
        .task { await refresh() }
        .alert(item: $signOut) { review in
            let disconnect = review.disconnect
            let identity = review.source == .cli ? review.provider.displayName + " CLI" : "private profile"
            let impact = disconnect
                ? "Your \(identity) login stays unchanged. Saved chats still require the same profile, account and workspace."
                : "Only Multplx signs out. Saved chats still require this account and workspace."
            return Alert(title: Text(disconnect ? "Disconnect \(review.provider.displayName) from Multplx?" : "Sign out of Codex?"),
                         message: Text(verbatim: review.display + "\n\n" + impact),
                         primaryButton: .destructive(Text(disconnect ? "Disconnect" : "Sign Out")) {
                             Task { await connections.signOut(review) }
                         }, secondaryButton: .cancel())
        }
        .sheet(item: $editing) { edit in
            ModelEditor(role: edit.role, host: host, target: edit.target, defaults: defaults ?? ModelDefaults(), review: edit.review) { confirmed in
                if edit.role != .current { defaults = confirmed }
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func roleButton(_ role: ModelRole, choice: ModelChoice?, review: AgentSettings? = nil) -> some View {
        let summary = choice?.description ?? role.automatic
        return Button {
            if let target = review?.id ?? host.snapshot?.main?.target {
                editing = Edit(role: role, target: target, review: review)
            }
        } label: {
            HStack(spacing: 12) {
                AstraIcon(role.settingsIcon).frame(width: 22)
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
        let identified = (info?.state == "connected" || status == .verificationRequired) &&
            host.hasLiveSnapshot && info?.account?.isEmpty == false
        let source: String? = if identified, let method = info?.accountSource {
            method == .cli ? provider.displayName + " CLI profile" : method.label
        } else { nil }
        let setup = connections.setup(for: provider)
        let summary = info?.approvalWarning != nil ? "Signed in · Approval limits" : setup.detectedVersion.map { "Detected " + $0 } ?? status.label
        let statusParts: [String?] = [summary, source, identified ? account.display : nil,
                                      details ? "Expanded" : "Collapsed"]
        let spokenStatus = statusParts.compactMap { $0 }.joined(separator: " · ")
        let pending = connections.active == provider || connections.pendingSignOut?.provider == provider
        let showSetup = provider == .codex || (info?.supportsSetup == true &&
            (details || pending || connections.notice(provider) != nil || setup.phase == .account || setup.alternateSignIn != nil))
        let guided = !connections.signingOut && connections.pendingSignOut == nil &&
            ((!identified && showSetup) || status == .planReview)
        let reason = setup.offers(.verifyAccount) ? setup.detail : connections.message(provider) ?? account.detail
        let sharedError = setup.phase == .unavailable && setup.detail == host.problem?.message
        let important = pending || connections.notice(provider) != nil || status == .unknown || status == .verificationRequired || info?.state == "changed"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if details { expanded.remove(provider) } else { expanded.insert(provider) }
                } label: {
                    HStack(spacing: 8) {
                        AstraIcon(details ? "chevron-down" : "chevron-right", size: 14)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(provider == .cursor ? provider.packageName : provider.displayName).font(.system(size: 14, weight: .medium))
                                AstraLabel(summary, icon: info?.approvalWarning == nil ? status.icon : "triangle-alert").foregroundStyle(AstraStyle.muted)
                            }
                            if identified {
                                if let source { Text(verbatim: source).foregroundStyle(AstraStyle.muted) }
                                Text(verbatim: account.display).foregroundStyle(AstraStyle.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("models-account-\(provider.rawValue)")
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help((details ? "Hide " : "Show ") + provider.displayName + " account details")
                .accessibilityLabel(provider.displayName + " account details")
                .accessibilityValue(spokenStatus)
                .accessibilityIdentifier("models-details-\(provider.rawValue)")
                if guided {
                    ProviderSetupPrimary(connections: connections, setup: setup, settings: true)
                } else if info?.supportsSetup == true, !identified, !pending, status != .unavailable {
                    Button("Set up…") { expanded.insert(provider) }
                        .disabled(!canConnect)
                        .accessibilityIdentifier("models-setup-" + provider.rawValue)
                } else {
                    providerAction(provider, status: status)
                }
            }
            if guided && !sharedError {
                ProviderSetupControls(connections: connections, context: .settings, provider: provider).padding(.leading, 22)
            } else if let reason, reason != host.problem?.message, details || important {
                Text(verbatim: reason).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(AstraStyle.muted).padding(.leading, 22)
            }
            if let warning = info?.approvalWarning {
                Text(verbatim: warning).fixedSize(horizontal: false, vertical: true).padding(.leading, 22)
                    .accessibilityIdentifier("models-approval-warning")
            }
            if status == .connected && provider == .codex {
                if let issue = connections.usageMessage(provider) {
                    Text(verbatim: issue).foregroundStyle(AstraStyle.muted).padding(.leading, 22)
                } else if info?.usage?.allowed != true {
                    Text(verbatim: info?.usage?.allowance ?? "Included usage unverified")
                        .foregroundStyle(AstraStyle.muted).padding(.leading, 22)
                }
            }
            if details {
                VStack(alignment: .leading, spacing: 8) {
                    if let version = account.version { Text("Version \(version)") }
                    if status == .connected {
                        Text("\(account.models.count) models available")
                        if provider == .cursor {
                            Text(ProviderAccount.cursorTerms)
                            if let review = connections.displayedAccount(.cursor) {
                                Button("Stop using my Cursor plan") { Task { await connections.changePlan(review, approved: false) } }
                                    .accessibilityIdentifier("models-cursor-plan-off")
                            }
                        } else if provider == .claude {
                            Text(ProviderAccount.claudeTerms)
                        } else if let usage = info?.usage, usage.allowed == true, connections.usageMessage(provider) == nil {
                            Text(verbatim: usage.allowance)
                        }
                    } else if info == nil || (status == .unavailable && reason == nil) {
                        Text("This build can’t verify this provider.")
                    }
                    if let review = connections.displayedAccount(provider) {
                        if let guidance = info?.profileSwitchGuidance {
                            Text(verbatim: guidance).fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("models-profile-switch-" + provider.rawValue)
                        }
                        Button(review.disconnect ? "Disconnect…" : "Sign Out…") { signOut = review }
                            .accessibilityLabel(review.disconnect ? "Disconnect \(provider.displayName) from Multplx" : "Sign Out of Codex")
                            .accessibilityIdentifier(review.disconnect ? "models-disconnect-" + provider.rawValue : "models-sign-out-codex")
                    }
                    if provider == .codex, ProviderDownload.canUpdate(account.version), [.installed, .signedOut, .connected].contains(status) {
                        if status == .connected && info?.accountSource == .cli {
                            Text("Update your own Codex CLI separately. To update the private copy, disconnect first. Saved CLI chats block replacement even after disconnecting.")
                        } else {
                            Button("Update Codex…") { connections.updateCodex() }
                                .disabled(!canConnect)
                                .accessibilityIdentifier("models-update-codex")
                        }
                    }
                }
                .padding(.leading, 22).padding(.top, 4)
            }
        }
        .font(.system(size: 13)).padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var canConnect: Bool {
        host.isReady && !connections.changingPlan && connections.active == nil && !connections.signingOut &&
            connections.pendingSignOut == nil && connections.refreshingUsage == nil
    }

    @ViewBuilder private func providerAction(_ provider: ChatHarness, status: ProviderStatus) -> some View {
        if connections.signingOut && connections.notice(provider) != nil {
            ProgressView().controlSize(.small).accessibilityLabel("Updating connection")
        } else if let pending = connections.pendingSignOut, pending.provider == provider {
            Button(pending.disconnect ? "Check disconnect" : "Check sign-out") { Task { await connections.signOut(pending) } }
                .disabled(!host.isReady)
                .accessibilityIdentifier("models-check-sign-out")
        } else if connections.active == provider {
            Button("Cancel") { connections.cancel() }
                .accessibilityLabel("Cancel " + provider.displayName)
        } else if status == .verificationRequired {
            ProviderSetupPrimary(connections: connections, setup: connections.setup(for: provider), settings: true)
        } else if provider == .codex && status == .connected {
            VerifyCodexButton(host: host, connections: connections)
        }
    }

    private func refresh(rescan: Bool = false) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        await connections.refresh(rescan: rescan)
        modelLoadFailed = false
        do {
            guard let target = host.snapshot?.main?.target else { throw host.problem ?? NativeHostError.disconnected }
            defaults = try await ModelDefaults.load(host: host, target: target)
        } catch {
            defaults = nil
            modelLoadFailed = true
        }
    }
}

/// Only the tint can linger across a short cursor gap. Native action and
/// accessibility availability always use the current authorization.
private struct VerifyCodexButton: View {
    let host: NativeHostStore
    @ObservedObject var connections: ProviderConnections
    @Environment(\.isEnabled) private var enabled
    @State private var wasAvailable = false

    private enum Phase { case available, catchingUp, unavailable }

    private var phase: Phase {
        guard enabled else { return .unavailable }
        if connections.canRefreshUsage(.codex) { return .available }
        guard host.hasLiveSnapshot, !host.isReady, connections.status(.codex) == .connected,
              connections.displayedAccount(.codex) != nil else { return .unavailable }
        return .catchingUp
    }

    var body: some View {
        let state = phase
        Button(connections.refreshingUsage == .codex ? "Checking…" : "Verify") {
            guard connections.canRefreshUsage(.codex) else { return }
            Task { await connections.refreshUsage(.codex) }
        }
        .buttonStyle(AstraButtonStyle(deferDimming: state == .catchingUp && wasAvailable))
        .help(state == .catchingUp ? "Waiting for the latest workspace status" : "Verify the connected account and refresh usage")
        .accessibilityLabel("Verify Codex")
        .accessibilityIdentifier("models-provider-codex")
        .disabled(state != .available)
        .task(id: state) {
            if state == .catchingUp {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            wasAvailable = state == .available
        }
    }
}
