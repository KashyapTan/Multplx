import SwiftUI

struct SecretsSettings: View {
    let workspace: Workspace
    @Environment(\.settingsPageActive) private var active

    var body: some View {
        // RuntimeSetup retains visited pages. Unmount this editor whenever
        // the person leaves Secrets, including navigation by shortcut.
        if active {
            if let scope = workspace.secretSettingsScope {
                SecretsSettingsPane(model: SecretsSettingsModel(
                    scope: scope, vault: workspace.widgets.extensions.secretVault,
                    ready: { workspace.host.isReady },
                    currentScope: { workspace.secretSettingsScope },
                    options: { workspace.widgets.extensions.privateReadOptions }
                )).id(scope)
            } else {
                SettingsPage(.secrets) {
                    Text("Connect a workspace to manage secrets.").foregroundStyle(AstraStyle.muted)
                }
            }
        }
    }
}

struct SecretsSettingsPane: View {
    @State var model: SecretsSettingsModel
    @State private var refresh = UUID()

    var body: some View {
        SettingsPage(.secrets) {
            VStack(alignment: .leading, spacing: 16) {
                if let ticket = model.repairTicket {
                    HStack(spacing: 12) {
                        AstraLabel("Saved agent permissions can’t be verified.", icon: "circle-alert")
                        Spacer(minLength: 0)
                        Button("Repair…") { model.open(.repair(ticket)) }
                            .accessibilityLabel("Repair saved agent permissions")
                            .accessibilityIdentifier("secret-permissions-repair")
                    }
                    .padding(12).astraCard().disabled(model.saving)
                }
                inventory.settingsTarget("secrets.list")
            }
        } actions: {
            if model.status == .locked {
                Button { model.present(.unlock) } label: { AstraLabel("Unlock…", icon: "credentials") }
                    .accessibilityIdentifier("secrets-unlock")
            } else if model.status == .unlocked {
                Button("Lock") { Task { await model.lock() } }
                    .help("Lock your vault and disconnect its widgets. Temporary secrets remain available.")
                    .accessibilityLabel("Lock vault and disconnect its widgets")
                    .accessibilityIdentifier("secrets-lock")
            }
            Button { model.open(.add) } label: { AstraLabel("Add secret", icon: "plus") }
                .buttonStyle(AstraButtonStyle(primary: true))
                .disabled(model.records == nil || model.saving)
                .accessibilityIdentifier("secrets-add")
                .settingsTarget("secrets.add")
        }
        .task(id: refresh) { await model.load() }
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretVaultDidChange, object: model.vault)) { _ in
            refresh = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretSessionDidLock, object: model.vault)) { _ in
            model.close()
            // Wait for the actor's change notification after it has locked.
        }
        .onChange(of: model.saving) { _, saving in
            if !saving && model.records == nil && model.issue == nil { refresh = UUID() }
        }
        .onDisappear { model.close() }
        .sheet(item: model.reviewBinding) { [model] opened in
            SecretReviewSheet(model: model, opened: opened)
        }
        .sheet(item: model.panelBinding, onDismiss: { refresh = UUID() }) { [model] panel in
            switch panel.content {
            case .unlock:
                model.unlockSheet(for: panel)
            case .permissions(let item):
                SecretPermissionsSheet(model: SecretPermissionsModel(
                    vault: model.vault, record: item, visible: { model.isShowing(panel) },
                    ready: model.ready, foreground: { NSApp?.isActive == true }
                ))
            }
        }
    }

    @ViewBuilder private var inventory: some View {
        if model.vault.storage == .unavailable {
            Text("Secure storage is unavailable. No secrets can be saved in this build.")
                .foregroundStyle(AstraStyle.muted)
        } else if let records = model.records, let status = model.status {
            if records.isEmpty {
                VStack(spacing: 10) {
                    AstraIcon("credentials", size: 28).foregroundStyle(AstraStyle.muted)
                    Text(verbatim: status.emptyTitle).font(SettingsLayout.sectionFont)
                    Text(verbatim: status.storageHint)
                        .foregroundStyle(AstraStyle.muted).font(SettingsLayout.secondaryFont)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 42)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: status.storageHint).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                    AstraScrollView(gutter: .reserved) {
                        let titles = Dictionary(uniqueKeysWithValues: model.sources.map { ($0.source, $0.settingsTitle) })
                        LazyVStack(spacing: 0) {
                            ForEach(records) { record in
                                row(record, titles: titles)
                                Divider()
                            }
                        }
                    }
                }
                .disabled(model.saving)
            }
        } else if let issue = model.issue {
            HStack(spacing: 12) {
                AstraLabel(issue, icon: "circle-alert")
                Button("Try again") { refresh = UUID() }
            }
        } else {
            ProgressView().controlSize(.small).accessibilityLabel("Loading secrets")
        }
    }

    private func row(_ item: WidgetSecretRecord, titles: [WidgetSecretSource: String]) -> some View {
        let alias = item.alias
        let renewal = item.binding.flatMap { titles[$0.source] == nil ? model.reconnectBinding(for: item) : nil }
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(verbatim: alias).font(.astra(size: 14, weight: .medium)).textSelection(.enabled)
                    if item.storage == .session && model.status != .session {
                        // AstraIcon hides its decorative image. Give the lifetime its own element.
                        ZStack {
                            AstraIcon("clock-3", size: 14).foregroundStyle(AstraStyle.muted)
                                .help("Until you quit")
                        }
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Temporary, until you quit")
                        .accessibilityAddTraits(.isImage)
                    }
                }
                if let source = item.binding?.source {
                    let title = item.hasCurrentAccess ? titles[source] : nil
                    let inactive = renewal.flatMap { titles[$0.source] }.map { $0 + " · Inactive" }
                    Text(verbatim: title ?? inactive ?? "Inactive")
                        .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                        .help(Text(verbatim: source.requestLabel))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Permissions") { model.present(.permissions(item)) }
                .help("Manage agent permissions for \(alias)")
                .accessibilityLabel("Agent permissions for \(alias)")
                .accessibilityIdentifier("secret-permissions")
            if renewal != nil {
                Button("Reconnect") { model.open(.authorize(item)) }
                    .help("Review the unchanged widget request and its saved address.")
                    .accessibilityLabel("Reconnect \(alias)")
                AstraIconButton("Disconnect \(alias)", icon: "circle-x", role: .destructive) {
                    model.open(.revoke(item))
                }
            } else if item.binding != nil {
                Button("Disconnect") { model.open(.revoke(item)) }
                    .help("Review and revoke access to \(alias)")
                    .accessibilityLabel("Disconnect \(alias)")
            } else if item.canBind {
                Button("Connect") { model.open(.authorize(item)) }
                    .help("Choose one widget request for \(alias)")
                    .accessibilityLabel("Connect \(alias)")
            }
            AstraIconButton("Replace \(alias)", icon: "refresh") { model.open(.replace(item)) }
            AstraIconButton("Delete \(alias)", icon: "trash", role: .destructive) { model.open(.delete(item)) }
        }
        .padding(.vertical, 12).frame(minHeight: SettingsLayout.rowHeight)
        .accessibilityElement(children: .contain)
    }
}

extension SecretsSettingsModel {
    var reviewBinding: Binding<PresentedReview?> {
        let opened = review
        return Binding(get: { opened }, set: { next in
            if next == nil, let opened { self.cancel(opened) }
        })
    }

    var panelBinding: Binding<Panel?> {
        let opened = panel
        return Binding(get: { opened }, set: { next in
            if next == nil, let opened { self.dismiss(opened) }
        })
    }

    func unlockSheet(for opened: Panel) -> SecretVaultAccessSheet {
        SecretVaultAccessSheet(vault: vault, scope: scope, request: .unlock, isCurrent: {
            guard case .unlock = opened.content else { return false }
            return self.isShowing(opened)
        })
    }
}

private extension WidgetSecretStatus {
    var emptyTitle: String {
        switch self {
        case .locked: "Vault locked"
        case .unavailable: "Vault unavailable"
        default: "No secrets yet"
        }
    }

    var storageHint: String {
        switch self {
        case .needsSetup: "Set up an encrypted vault when you save a secret."
        case .locked: "Unlock to see your saved secrets."
        case .unlocked: "Encrypted on this Mac. Locking disconnects widgets from saved secrets."
        case .unavailable: "Only temporary secrets are available. They last until you quit."
        case .keychain: "Saved in Keychain on this Mac."
        case .session: "In memory until you quit."
        }
    }
}

extension WidgetPrivateReadOption {
    var settingsTitle: String { SettingsRegistry.publicLabel(title) ? title : source.widgetID }
}

extension WidgetSecretSource {
    var requestLabel: String { "\(widgetID) · v\(version) · \(name)" }
}
