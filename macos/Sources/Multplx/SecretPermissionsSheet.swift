import SwiftUI

struct SecretPermissionsSheet: View {
    @State var model: SecretPermissionsModel
    @Environment(\.dismiss) private var dismiss
    @State private var refresh = UUID()
    @State private var operation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AstraLabel("Permissions for \(model.record.alias)", icon: "shield-check")
                .font(.astra(.title3, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if model.forgettingAll {
                Text("Forget all agent permissions for this secret across every account and session?")
                Text("The saved value and widget connection stay in place.")
                    .foregroundStyle(AstraStyle.muted)
                HStack {
                    Button("Cancel", role: .cancel, action: model.back).keyboardShortcut(.cancelAction)
                    AstraRefreshIndicator(refreshing: model.saving, label: "Removing permissions")
                    Spacer()
                    Button("Forget all", role: .destructive) {
                        guard !repeatedKey else { return }
                        operation = Task { await model.forgetAll() }
                    }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .accessibilityIdentifier("secret-permissions-forget-all")
                }
            } else if let selected = model.selection, let change = model.change {
                bounded {
                    details(selected, change: change)
                }
            } else {
                inventory
                HStack {
                    if model.entries != nil {
                        Button("Forget all…", role: .destructive, action: model.reviewForgetAll)
                            .help("Remove all agent permissions for this secret across accounts and sessions.")
                    }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .font(SettingsLayout.rowFont)
        .padding(22).frame(width: 506, alignment: .leading)
        .astraPanel().buttonStyle(AstraButtonStyle())
        .disabled(model.saving)
        .interactiveDismissDisabled(model.saving)
        .astraModalClose(disabled: model.saving)
        .task(id: refresh) { await model.load() }
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretVaultDidChange, object: model.vault)) { _ in
            refresh = UUID()
        }
        .onChange(of: model.current) { _, current in
            if !current { dismiss() }
        }
        .onDisappear {
            operation?.cancel()
            model.close()
        }
    }

    private var repeatedKey: Bool {
        guard let event = NSApp?.currentEvent, event.type == .keyDown else { return false }
        return event.isARepeat
    }

    @ViewBuilder private var inventory: some View {
        if model.record.scope.principal == nil {
            Text("Connect an account and open a workspace session to see agent permissions.")
        } else if let entries = model.entries {
            if entries.isEmpty {
                Text("No permissions saved for this account and session. Review new requests in Inbox.")
            } else {
                Text("Choose an operation to change its approval or revoke access.")
                    .foregroundStyle(AstraStyle.muted)
                // Mount each interactive row only once. Keep the title and
                // footer outside the scrolling area even in a compact sheet.
                let rows = VStack(spacing: 0) {
                    ForEach(entries) { entry in
                        Divider()
                        row(entry)
                    }
                    Divider()
                }
                if entries.count <= 5 {
                    rows.fixedSize(horizontal: false, vertical: true)
                } else {
                    AstraScrollView(gutter: .reserved) { rows }.frame(height: 330)
                }
            }
        } else if let issue = model.issue {
            AstraLabel(issue, icon: "circle-alert").fixedSize(horizontal: false, vertical: true)
            Button("Try again") { refresh = UUID() }
        } else {
            ProgressView().controlSize(.small).accessibilityLabel("Loading agent permissions")
        }
    }

    private func row(_ entry: WidgetSecretPermission) -> some View {
        Button { model.review(entry) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(verbatim: entry.requester.name).fontWeight(.medium).lineLimit(2)
                        if model.hasNamesake(entry.requester) {
                            Text(verbatim: entry.requester.fingerprint)
                                .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                                .fixedSize()
                                .accessibilityLabel("Agent ID \(entry.requester.fingerprint)")
                        }
                    }
                    Text(verbatim: entry.recipient.reviewDestination ?? "Unavailable recipient")
                        .lineLimit(1).truncationMode(.middle)
                        .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                        .environment(\.layoutDirection, .leftToRight)
                }
                Spacer(minLength: 0)
                Text(verbatim: entry.approvalLabel).fixedSize()
                AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted)
            }
            .padding(10).frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false)
        .accessibilityHint("Review this exact agent and recipient")
    }

    private func details(_ entry: WidgetSecretPermission, change: SecretPermissionsModel.Change) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: entry.requester.name).fontWeight(.medium)
                    Text(verbatim: "\(entry.accessLabel) · Agent ID \(entry.requester.fingerprint)")
                        .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                }
                Spacer(minLength: 0)
                Text(verbatim: entry.approvalLabel).fixedSize()
            }
            SecretActionSummary(recipient: entry.recipient)
            switch change {
            case .always:
                if model.record.storage == .archive {
                    Text("Allow this agent to repeat this exact operation without asking whenever the vault is unlocked?")
                } else if model.record.storage == .session {
                    Text("Allow this agent to repeat this exact operation without asking until you quit?")
                } else {
                    Text("Allow this agent to repeat this exact operation without asking?")
                }
            case .ask:
                Text("Ask in Inbox before each use. Keep this recipient for review.")
            case .revoke:
                Text("Forget this recipient and require a new review in Inbox. The secret stays saved.")
            }
            HStack(spacing: 10) {
                Button(model.revoking ? "Cancel" : "Back", action: model.back)
                    .keyboardShortcut(.cancelAction)
                AstraRefreshIndicator(refreshing: model.saving, label: "Updating permission")
                Spacer()
                if !model.revoking {
                    Button("Revoke…", role: .destructive, action: model.reviewRevocation)
                }
                Button(change.title, role: model.revoking ? .destructive : nil) {
                    guard !repeatedKey else { return }
                    operation = Task {
                        _ = await model.apply(change, confirming: entry)
                    }
                }
                .buttonStyle(AstraButtonStyle(primary: true))
                .disabled(!model.canConfirm)
                .accessibilityIdentifier("secret-permission-confirm")
            }
        }
    }

    /// Keep the confirmation after all recipient details, including long
    /// executable paths. It can never cover or truncate the review.
    private func bounded<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let details = content().fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .vertical) {
            details
            AstraScrollView(gutter: .reserved) { details }.frame(height: 454)
        }
        .frame(maxHeight: 454)
    }
}

private extension WidgetSecretPermission {
    var approvalLabel: String { mode == .always ? "Always allow" : "Always ask" }

    var accessLabel: String {
        switch requester.permission {
        case "workspace_edit": "Workspace edit"
        case "full_access": "Full access"
        default: "Unavailable"
        }
    }
}
