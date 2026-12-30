import SwiftUI

extension ProviderStatus {
    var label: String {
        switch self {
        case .checking: "Checking…"
        case .missing: "CLI missing"
        case .installed: "Installed"
        case .signedOut: "Signed out"
        case .connecting: "Connecting…"
        case .connected: "Ready"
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
            SettingsPage(.models) {
                Text("Open a workspace to connect providers and edit model defaults.")
                    .foregroundStyle(AstraStyle.muted)
            }
        } else {
            ModelsPane(host: workspace.host, connections: workspace.providerConnections, selected: workspace.settingsTarget)
        }
    }
}

private enum ReviewConnection: EnvironmentKey {
    static let defaultValue: ChatHarness? = nil
}

extension EnvironmentValues {
    var reviewConnection: ChatHarness? {
        get { self[ReviewConnection.self] }
        set { self[ReviewConnection.self] = newValue }
    }
}

struct ModelsPane: View {
    @Environment(\.reviewConnection) private var reviewConnection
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
        let defaults: ModelDefaults
        let review: AgentSettings?
        var id: ModelRole { role }
    }

    var body: some View {
        SettingsPage(.models) {
            AstraScrollView {
                VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                    if let problem = host.problem {
                        HStack {
                            AstraLabel(problem.message, icon: "circle-alert").textSelection(.enabled)
                                .accessibilityIdentifier("models-workspace-error")
                            Spacer()
                            Button("Check again") { Task { await refresh(rescan: true) } }
                                .disabled(refreshing).accessibilityIdentifier("provider-check-again")
                        }
                    }
                    SettingsGroup("Providers") {
                        ForEach(ChatHarness.allCases) { provider in
                            if provider != ChatHarness.allCases.first { Divider() }
                            connection(provider).settingsTarget("models." + provider.rawValue)
                        }
                    }
                    current
                    SettingsGroup("Defaults for new sessions") {
                        if modelLoadFailed && host.problem == nil {
                            AstraLabel("Couldn’t load model defaults. Check again to retry.", icon: "circle-alert")
                                .textSelection(.enabled).padding(.vertical, 12)
                        }
                        ForEach([ModelRole.primary, .worker, .researcher]) { role in
                            if role != .primary { Divider() }
                            roleButton(role, choice: defaults?[role])
                                .disabled(defaults == nil || modelLoadFailed || !host.hasLiveSnapshot)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
        } actions: {
            AstraRefreshIndicator(refreshing: refreshing, label: "Checking providers")
            AstraIconButton("Check again", icon: "refresh") { Task { await refresh(rescan: true) } }
                .disabled(refreshing)
                .help("Check installed providers, connection status and saved models")
                .accessibilityIdentifier("models-refresh")
                .settingsTarget("models.refresh")
        }
        .task {
            if let reviewConnection { expanded.insert(reviewConnection) }
            if host.snapshot?.agents.contains(where: { $0.provider == "cursor" && $0.paused && !$0.archived }) == true {
                expanded.insert(.cursor)
            }
            await refresh()
        }
        .onChange(of: reviewConnection) { _, provider in
            if let provider { expanded.insert(provider) }
        }
        .astraAlert(item: $signOut) { review in
            let impact = "Your CLI login and previous credentials stay unchanged. Saved chats still require the original account and workspace."
            return Alert(title: Text("Disconnect \(review.provider.settingsName) from Multplx?"),
                         message: Text(verbatim: review.display + "\n\n" + impact),
                         primaryButton: .destructive(Text("Disconnect")) {
                             Task { await connections.disconnectDisplayedAccount(review) }
                         }, secondaryButton: .cancel())
        }
        .sheet(item: $editing) { edit in
            ModelEditor(role: edit.role, host: host, target: edit.target, defaults: edit.defaults, review: edit.review) { confirmed in
                if edit.role != .current {
                    defaults = confirmed
                    modelLoadFailed = false
                }
            }
        }
    }

    @ViewBuilder private var current: some View {
        if let snapshot = host.snapshot, let agent = snapshot.settingsAgent(selected) {
            let review = AgentSettings(agent: agent, snapshot: snapshot)
            SettingsGroup(review.name) {
                roleButton(.current, choice: review.choice, review: review)
                    .disabled(!host.hasLiveSnapshot || review.restriction != nil)
                if let actual = agent.actualModel, actual != review.choice?.model {
                    note("Last used · " + actual)
                }
                if let reason = review.restriction ?? review.catalogWarning { note(reason) }
            }
        } else if selected != nil {
            Text(NativeHostError.stale.message).textSelection(.enabled).settingsTarget("models.current")
        }
    }

    private func note(_ message: String) -> some View {
        Text(verbatim: message).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.bottom, 12)
    }

    private func roleButton(_ role: ModelRole, choice: ModelChoice?, review: AgentSettings? = nil) -> some View {
        let provider = host.snapshot?.providers.first { $0.id == choice?.harness.rawValue }
        let needsReview = choice?.changedAccount(provider) == true
        let unavailable = role != .current && defaults == nil
        let title = unavailable ? (refreshing ? "Loading…" : "Unavailable") : choice?.modelLabel ?? role.automatic
        let effort = choice.flatMap { $0.effort == "default" ? nil : ModelChoice.effortName($0.effort) }
        let summary = [needsReview ? "Review account" : nil, title, effort].compactMap { $0 }.joined(separator: " · ")
        return Button {
            if let target = review?.id ?? host.snapshot?.main?.target {
                editing = Edit(role: role, target: target, defaults: defaults ?? ModelDefaults(), review: review)
            }
        } label: {
            HStack(spacing: 12) {
                AstraIcon(role.settingsIcon).foregroundStyle(AstraStyle.muted)
                Text(role.title).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack(spacing: 7) {
                    if needsReview { AstraIcon("triangle-alert") }
                    if let choice { ProviderMark(provider: choice.harness, size: 14) }
                    Text(verbatim: title).font(SettingsLayout.secondaryFont.weight(.semibold))
                        .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                    AstraIcon("chevron-down", size: 13)
                }
                .padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 34)
                .astraCard(radius: 7)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: SettingsLayout.rowHeight)
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false)
        .help(role.detail + " · " + summary)
        .accessibilityLabel("Edit " + role.title.lowercased()).accessibilityValue(summary)
        .accessibilityHint(role.detail)
        .accessibilityIdentifier("models-edit-\(role.rawValue)")
        .settingsTarget("models." + (role == .current ? "current" : role.title.lowercased()))
    }

    private func connection(_ provider: ChatHarness) -> some View {
        let info = connections.info(provider)
        let setup = connections.setup(for: provider)
        let isOpen = expanded.contains(provider)
        let pending = connections.active == provider || connections.pendingSignOut?.provider == provider
        let connected = setup.phase == .ready
        let profile = connected ? (info?.accountSource == .cli ? "CLI profile" : info?.accountSource?.label) : nil
        let status = connected ? (info?.approvalWarning != nil || info?.reason != nil ? "Connected with limits" : "Connected")
            : setup.primary?.title ?? (setup.working ? "Checking…" : connections.status(provider).label)
        let spoken = [profile, status, isOpen ? "Expanded" : "Collapsed"].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if isOpen { expanded.remove(provider) } else { expanded.insert(provider) }
                } label: {
                    HStack(spacing: 12) {
                        ProviderMark(provider: provider)
                            .frame(width: 30, height: 30)
                            .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 8))
                        Text(provider.settingsName)
                        Spacer(minLength: 0)
                        if connected && !pending {
                            HStack(spacing: 8) {
                                if let profile { Text(verbatim: profile) }
                                Circle().frame(width: 5, height: 5)
                                Text(verbatim: status)
                            }.font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                        }
                    }
                    .frame(minHeight: 40).contentShape(Rectangle())
                }
                .astraButtonStyle(.plain).astraSelection(isOpen)
                .help((isOpen ? "Hide " : "Show ") + provider.settingsName + " account details")
                .accessibilityLabel(provider.settingsName + " account details").accessibilityValue(spoken)
                .accessibilityIdentifier("models-details-\(provider.rawValue)")
                providerAction(setup, expanded: isOpen)
            }
            .padding(.vertical, 8).frame(minHeight: SettingsLayout.rowHeight)
            if host.hasLiveSnapshot {
                if let warning = info?.approvalWarning {
                    note(warning).accessibilityIdentifier("models-approval-warning")
                }
                if isOpen || pending {
                    details(setup)
                        .padding(.leading, 42).padding(.bottom, 14)
                        .font(SettingsLayout.secondaryFont)
                } else if let reason = connections.notice(provider) ?? connections.usageMessage(provider) ?? connections.updates.message(provider) {
                    note(reason)
                } else if setup.phase == .unavailable && setup.primary == nil {
                    note(setup.detail)
                }
            }
        }
    }

    @ViewBuilder private func providerAction(_ setup: ProviderSetup, expanded: Bool) -> some View {
        let provider = setup.harness
        if !host.hasLiveSnapshot {
            Text(host.snapshot?.readOnly == true ? "Read only" : "Offline")
                .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
        } else if connections.updates.working == provider {
            ProgressView().controlSize(.small).accessibilityLabel("Checking CLI")
        } else if connections.signingOut && connections.notice(provider) != nil {
            ProgressView().controlSize(.small).accessibilityLabel("Updating connection")
        } else if let pending = connections.pendingSignOut, pending.provider == provider {
            Button("Check disconnect") { Task { await connections.disconnectDisplayedAccount(pending) } }
                .accessibilityIdentifier("models-check-sign-out")
        } else if setup.phase == .ready {
            if expanded && provider == .codex {
                Button(connections.refreshingUsage == provider ? "Checking…" : "Verify") {
                    guard let review = connections.displayedAccount(provider) else { return }
                    Task { await connections.refreshDisplayedUsage(review) }
                }
                .help("Verify the connected account and refresh usage")
                .accessibilityLabel("Verify Codex")
                .accessibilityIdentifier("models-provider-codex")
                .disabled(!connections.showsRefreshUsage(provider))
            }
        } else if let primary = setup.primary {
            if setup.requiresReview {
                if !expanded {
                    Button(primary.title) { self.expanded.insert(provider) }
                        .disabled(!connections.showsAction(primary.action, from: setup))
                        .accessibilityLabel(Text(verbatim: primary.title))
                        .accessibilityIdentifier("models-setup-" + provider.rawValue)
                        .accessibilityHint("Review the details before continuing")
                }
            } else {
                ProviderSetupPrimary(connections: connections, setup: setup, settings: true)
            }
        } else if connections.info(provider) == nil {
            Text("Unavailable").font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
        } else if setup.phase == .checking || setup.working {
            AstraRefreshIndicator(refreshing: setup.working, label: setup.title)
            Text(setup.working ? "Checking…" : setup.title).font(SettingsLayout.secondaryFont)
                .foregroundStyle(AstraStyle.muted)
        } else {
            Text(connections.status(provider).label).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
        }
    }

    private func details(_ setup: ProviderSetup) -> some View {
        let provider = setup.harness
        return VStack(alignment: .leading, spacing: 10) {
            ProviderUpdateControls(connections: connections, provider: provider)
            if connections.info(provider) == nil {
                Text("This workspace can’t verify this provider. Check again to refresh available connections.")
            } else if connections.updates.working == provider {
                EmptyView()
            } else if setup.phase != .ready {
                ProviderSetupControls(connections: connections, context: .settings, provider: provider)
                if setup.requiresReview {
                    ProviderSetupPrimary(connections: connections, setup: setup, settings: true)
                }
            } else {
                if let message = connections.message(provider) ?? connections.usageMessage(provider) {
                    Text(verbatim: message).textSelection(.enabled)
                }
                if provider == .cursor {
                    Text(ProviderAccount.cursorTerms)
                    CursorTrustView(host: host, selected: selected)
                    if let review = connections.displayedAccount(provider) {
                        Button("Stop using my Cursor plan") { Task { await connections.stopUsingPlan(review) } }
                            .accessibilityIdentifier("models-cursor-plan-off")
                    }
                } else if provider == .claude {
                    Text(ProviderAccount.claudeTerms)
                }
            }
            if let review = connections.displayedAccount(provider) {
                Button("Disconnect…") { signOut = review }
                    .accessibilityLabel("Disconnect \(provider.settingsName) from Multplx")
                    .accessibilityIdentifier("models-disconnect-" + provider.rawValue)
            }
        }
    }

    private func refresh(rescan: Bool = false) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        await connections.refresh(rescan: rescan)
        do {
            guard let target = host.snapshot?.main?.target,
                  await host.readySnapshot(for: target) != nil else { throw NativeHostError.stale }
            let loaded = try await ModelDefaults.load(host: host, target: target)
            guard !Task.isCancelled else { return }
            defaults = loaded
            modelLoadFailed = false
        } catch {
            // Keep the last confirmed choices visible but never edit them as
            // though a failed read had returned an empty set of defaults.
            modelLoadFailed = true
        }
    }
}
