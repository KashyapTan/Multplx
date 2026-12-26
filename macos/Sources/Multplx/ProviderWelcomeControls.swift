import SwiftUI

/// Present the action and the exact preview that authorized it together.
/// Every command keeps the reviewed ProviderSetup captured by its button.
struct ProviderWelcomeControls: View {
    @ObservedObject var connections: ProviderConnections
    let setup: ProviderSetup

    /// The host supplies user-facing diagnostics. Keep sign-in URLs,
    /// unmasked addresses, credentials and local paths out of the welcome
    /// surface, without hiding independent billing and recovery notices.
    static func safe(_ text: String) -> String {
        let privateDetail = #"(?i)(?:\b(?:https?|file)://|(?:^|[\s"'(])(?:~/|/[\w.-]+/)|[\w.%+-]+@[\w.-]+|\bbearer\s+\S+|\b(?:authorization|password|secret|(?:access_|refresh_|id_)?token|api[_-]?key)\s*[:=])"#
        return text.components(separatedBy: "\n").map { line in
            line.range(of: privateDetail, options: .regularExpression) == nil
                ? line : "Check the CLI connection, then try again."
        }.joined(separator: "\n")
    }

    var body: some View {
        let detail = setup.phase == .ready ? setup.readyNotices : setup.detail
        VStack(alignment: .leading, spacing: 14) {
            if !setup.hasConnectionPreview {
                status
            } else if let issue = setup.diagnostics.first {
                diagnostic(issue)
            }
            if let consent = setup.connectionConsent {
                consentRows(consent)
            } else if !detail.isEmpty {
                Text(verbatim: Self.safe(detail))
                    .foregroundStyle(AstraStyle.text)
                    .accessibilityIdentifier("provider-setup-detail")
            }
            disclosures
            if setup.canConnectTogether {
                ProviderFirstRunSelection(connections: connections, primary: setup) { secondary }
                    .id(setup.harness)
            } else if setup.primary != nil || setup.cancel != nil || setup.usesOptionsMenu || setup.rescan != nil {
                ProviderWelcomeActions {
                    ProviderSetupPrimary(connections: connections, setup: setup)
                } secondary: { secondary }
            }
        }
        .font(SettingsLayout.secondaryFont)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                Group {
                    if setup.working {
                        ProgressView().controlSize(.small)
                    } else {
                        AstraIcon(statusIcon, size: 16)
                    }
                }
                .frame(width: 18, height: 18).accessibilityHidden(true)
                Text(verbatim: Self.safe(setup.title))
                    .font(SettingsLayout.rowFont.weight(.medium))
                    .accessibilityIdentifier("provider-setup-status")
                if let details = setup.profileDetails {
                    AstraInfoButton("Profile settings") {
                        Text(verbatim: ProviderSetup.consent(setup.harness))
                        Text(verbatim: details)
                    }
                    .accessibilityIdentifier("provider-profile-details")
                    .id(setup.harness)
                }
                if let package = setup.detectedPackage {
                    WorkspacePathButton(path: package.path, actionLabel: "Copy detected executable path",
                                        showsReviewButton: true)
                }
            }
            if let issue = setup.diagnostics.first { diagnostic(issue) }
        }
    }

    private func diagnostic(_ issue: String) -> some View {
        Text(verbatim: Self.safe(issue)).textSelection(.enabled)
            .accessibilityIdentifier("provider-setup-diagnostics")
    }

    private var statusIcon: String {
        switch setup.phase {
        case .ready: "circle-check"
        case .checking: "refresh"
        case .package: setup.detectedPackage == nil ? "download" : "terminal"
        case .signingIn: "open-external"
        case .account: setup.offers(.verifyAccount) ? "shield-check" : "user"
        case .unavailable: "circle-alert"
        }
    }

    private func consentRows(_ consent: ProviderSetup.Consent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !consent.introduction.isEmpty {
                Text(verbatim: consent.introduction)
                    .accessibilityIdentifier("provider-setup-introduction")
            }
            term(consent.access, icon: "credentials", id: "provider-setup-access")
            term(consent.billing, icon: "chart-pie", id: "provider-setup-detail")
            if let workspace = consent.workspace {
                term(workspace, icon: "workflow", id: "provider-setup-workspace")
            }
        }
    }

    private func term(_ text: String, icon: String, id: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            AstraIcon(icon, size: 14).frame(width: 18, height: 16)
                .foregroundStyle(AstraStyle.muted).accessibilityHidden(true)
            Text(verbatim: text).font(.astra(.callout)).accessibilityIdentifier(id)
        }
    }

    @ViewBuilder private var disclosures: some View {
        if setup.diagnostics.count > 1 {
            AstraDisclosure("More diagnostics (\(setup.diagnostics.count - 1))") {
                Text(verbatim: Self.safe(setup.diagnostics.dropFirst().joined(separator: "\n")))
                    .font(.astra(.callout)).textSelection(.enabled)
            }.id(setup.harness)
        }
        if !setup.skippedPackages.isEmpty {
            AstraDisclosure("Skipped installations (\(setup.skippedPackages.count))") {
                Text(verbatim: setup.skippedPackages.joined(separator: "\n"))
                    .font(.astra(.callout)).textSelection(.enabled)
            }
            .accessibilityIdentifier("provider-skipped-packages")
            .id(setup.harness)
        }
        if !setup.otherInstallations.isEmpty {
            AstraDisclosure("Other installations") {
                ForEach(setup.otherInstallations, id: \.self) { copy in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: copy.label)
                            WorkspacePathButton(path: copy.path, actionLabel: "Copy alternative CLI path",
                                                showsReviewButton: true)
                        }
                        if copy.requiresDownload == true {
                            Text("Verification downloads the official Cursor release for comparison.")
                                .font(.astra(.callout))
                        }
                        Button(copy.requiresDownload == true ? "Download and verify" : "Verify") {
                            connections.selectDisplayedAction(.review(copy), from: setup)
                        }
                        .buttonStyle(AstraButtonStyle())
                        .accessibilityLabel("Verify " + copy.label)
                    }
                }
            }
            .accessibilityIdentifier("provider-other-installations")
            .id(setup.harness)
        }
    }

    private var secondary: some View {
        HStack(spacing: 4) {
            if let cancel = setup.cancel {
                Button(cancel.title) { connections.selectDisplayedAction(cancel.action, from: setup) }
                    .buttonStyle(AstraButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("provider-cancel")
            }
            if let rescan = setup.rescan {
                AstraIconButton(rescan.title, icon: "refresh") {
                    connections.selectDisplayedAction(rescan.action, from: setup)
                }
                .accessibilityIdentifier("provider-check-again")
            }
            if setup.usesOptionsMenu {
                Menu {
                    ForEach(setup.menuOptions, id: \.title) { option in
                        Button(option.title) { connections.selectDisplayedAction(option.action, from: setup) }
                            .accessibilityIdentifier(option.action == .choose ? "provider-choose-cli" :
                                option.action == .guide ? "provider-install-guide" : "provider-cli-sign-in")
                    }
                } label: {
                    AstraIcon("more-horizontal", size: 16)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                        .accessibilityElement(children: .ignore)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .astraSelection(false)
                .accessibilityLabel("More options").help("More options")
                .accessibilityIdentifier("provider-more-options")
            }
        }
    }
}

struct ProviderWelcomeActions<Primary: View, Secondary: View>: View {
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let secondary: () -> Secondary

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                primary().fixedSize()
                Spacer(minLength: 0)
                secondary().fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                primary()
                secondary()
            }
        }
    }
}
