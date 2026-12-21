import SwiftUI

struct ProviderSetupView: View {
    @ObservedObject var connections: ProviderConnections
    let onSkip: () -> Void
    let onReady: () -> Void

    @Environment(\.openModelSettings) private var openModelSettings
    @State private var selection: ChatHarness?

    var body: some View {
        if connections.reviewedProviders.isEmpty {
            individual
        } else {
            ProviderReviewSummary(connections: connections, onSkip: onSkip, onReady: onReady)
        }
    }

    @ViewBuilder private var individual: some View {
        let choices = connections.availableProviders
        let preferred = connections.active ?? selection ?? connections.currentProvider
        let provider = choices.contains(preferred) ? preferred : (choices.first ?? preferred)
        let setup = connections.setup(for: provider)
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                AstraIcon("credentials", size: 22)
                Text("Connect " + (provider == .cursor ? provider.packageName : provider.displayName))
                    .font(.system(size: 23, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("provider-setup")
            }
            if choices.count > 1 {
                Picker("Provider", selection: Binding(get: { provider }, set: { selection = $0 })) {
                    ForEach(choices, id: \.self) { Text($0 == .cursor ? $0.packageName : $0.displayName).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                    .disabled(connections.active != nil || connections.changingPlan)
                    .accessibilityIdentifier("provider-setup-selector")
            }
            ProviderSetupControls(connections: connections, context: .welcome, provider: provider)
            if setup.phase == .ready && provider != connections.currentProvider {
                Button("Choose model") {
                    onReady()
                    openModelSettings?()
                }.buttonStyle(AstraButtonStyle(primary: true))
                    .accessibilityLabel("Choose a model for this chat")
                    .accessibilityIdentifier("provider-choose-model")
            }
            if setup.cancel == nil && setup.phase != .ready && !connections.changingPlan {
                Divider()
                Button("Set up later", action: onSkip)
                    .buttonStyle(.plain)
                    .foregroundStyle(AstraStyle.text)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("provider-setup-later")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: setup.phase, initial: true) { _, phase in
            if phase == .ready && provider == connections.currentProvider && connections.reviewedProviders.isEmpty { onReady() }
        }
    }
}

struct ProviderSetupControls: View {
    enum Context { case welcome, chat, settings }
    @ObservedObject var connections: ProviderConnections
    let context: Context
    var provider: ChatHarness = .codex

    var body: some View {
        let setup = connections.setup(for: provider)
        VStack(alignment: .leading, spacing: context == .welcome ? 12 : 7) {
            // The Settings row already identifies the signed-in account.
            if context != .settings || !setup.offers(.approvePlan) {
                HStack(alignment: .top, spacing: 8) {
                    if setup.working { ProgressView().controlSize(.small) }
                    else if setup.phase == .unavailable { AstraIcon("circle-alert") }
                    else if setup.phase == .ready { AstraIcon("circle-check") }
                    Text(verbatim: setup.title).fontWeight(.medium)
                        .accessibilityIdentifier("provider-setup-status")
                    if let package = setup.detectedPackage {
                        WorkspacePathButton(path: package.path, actionLabel: "Copy detected executable path",
                                            showsReviewButton: true)
                    }
                }
            }
            if let issue = setup.diagnostics.first {
                Text(verbatim: issue).font(.callout).textSelection(.enabled)
                    .accessibilityIdentifier("provider-setup-diagnostics")
                if setup.diagnostics.count > 1 {
                    AstraDisclosure("More diagnostics (\(setup.diagnostics.count - 1))") {
                        Text(verbatim: setup.diagnostics.dropFirst().joined(separator: "\n"))
                            .font(.callout).textSelection(.enabled)
                    }.id(provider)
                }
            }
            if !setup.skippedPackages.isEmpty {
                AstraDisclosure("Skipped installations (\(setup.skippedPackages.count))") {
                    Text(verbatim: setup.skippedPackages.joined(separator: "\n"))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout).foregroundStyle(AstraStyle.muted)
                .accessibilityIdentifier("provider-skipped-packages")
                .id(provider)
            }
            if !setup.detail.isEmpty {
                Text(verbatim: setup.detail)
                    .foregroundStyle(AstraStyle.text.opacity(0.82)).font(.callout)
                    .accessibilityIdentifier("provider-setup-detail")
            }
            if let details = setup.profileDetails {
                AstraDisclosure("Which profile settings apply?") {
                    Text(verbatim: details).font(.callout).textSelection(.enabled)
                }
                .accessibilityIdentifier("provider-profile-details")
            }
            if context == .welcome && setup.canConnectTogether {
                ProviderFirstRunSelection(connections: connections, primary: setup).id(provider)
            } else if context != .settings {
                ProviderSetupPrimary(connections: connections, setup: setup)
            }
            if !setup.otherInstallations.isEmpty {
                AstraDisclosure("Other installations") {
                    ForEach(setup.otherInstallations, id: \.self) { copy in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(verbatim: copy.label)
                                WorkspacePathButton(path: copy.path, actionLabel: "Copy alternative CLI path", showsReviewButton: true)
                                Spacer()
                                Button(copy.requiresDownload == true ? "Download and verify" : "Verify") {
                                    connections.select(.review(copy), from: setup)
                                }
                                .accessibilityLabel("Verify " + copy.label)
                            }
                            if copy.requiresDownload == true {
                                Text("Verification downloads the official Cursor release for comparison.").font(.caption)
                            }
                        }
                    }
                }
                .accessibilityIdentifier("provider-other-installations")
                .id(provider)
            }
            if setup.usesOptionsMenu || setup.rescan != nil {
                HStack(spacing: 16) {
                    if setup.usesOptionsMenu {
                        Menu("More options") {
                            ForEach(setup.menuOptions, id: \.title) { option in
                                Button(option.title) { connections.select(option.action, from: setup) }
                                    .accessibilityIdentifier(alternativeID(option.action))
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .accessibilityIdentifier("provider-more-options")
                    }
                    if let rescan = setup.rescan {
                        Button(rescan.title) { connections.select(rescan.action, from: setup) }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("provider-check-again")
                    }
                }
            }
            if let cancel = setup.cancel {
                let button = Button(cancel.title) { connections.select(cancel.action, from: setup) }
                    .accessibilityIdentifier("provider-cancel")
                if context == .welcome { button.keyboardShortcut(.cancelAction) }
                else { button }
            }
        }
        .font(context == .welcome ? .body : .callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func alternativeID(_ action: ProviderSetup.Action) -> String {
        switch action {
        case .check: "provider-check-again"
        case .choose: "provider-choose-cli"
        case .guide: "provider-install-guide"
        default: "provider-cli-sign-in"
        }
    }
}

struct ProviderSetupPrimary: View {
    @ObservedObject var connections: ProviderConnections
    let setup: ProviderSetup
    var settings = false
    @State private var confirmation: ProviderSetup?

    var body: some View {
        if connections.recovering == setup.harness {
            if settings { ProgressView().controlSize(.small).accessibilityLabel("Checking installation") }
        } else if let primary = setup.primary {
            Button {
                if primary.action == .recoverInstallation { confirmation = setup }
                else { connections.select(primary.action, from: setup) }
            } label: {
                AstraLabel(primary.title, icon: icon(primary.action))
            }
            .buttonStyle(AstraButtonStyle(primary: true))
            .accessibilityLabel(Text(verbatim: primary.title))
            .accessibilityIdentifier(identifier(primary.action))
            .disabled(!connections.canSelect(primary.action, from: setup))
            .alert("Recover installation?", isPresented: Binding(presenting: $confirmation),
                   presenting: confirmation) { review in
                Button("Recover") { Task { await connections.updateInstallation(review, confirmed: true) } }
                    .disabled(review != setup || !connections.canSelect(.recoverInstallation, from: review))
                Button("Cancel", role: .cancel) {}
            } message: { review in
                Text(verbatim: review.recovery?.action.confirmation ?? "Review the current installation.")
            }
        }
    }

    private func icon(_ action: ProviderSetup.Action) -> String {
        switch action {
        case .check, .recheckInstallation, .refreshUsage: "refresh"
        case .open: "open-external"
        case .verifyAccount, .approvePlan, .recoverInstallation: "shield-check"
        case .install: "download"
        default: "credentials"
        }
    }

    private func identifier(_ action: ProviderSetup.Action) -> String {
        if action == .recoverInstallation { return "provider-recover-" + setup.harness.rawValue }
        if action == .approvePlan { return "provider-cursor-plan-on" }
        if action == .check && setup.phase != .account { return "provider-check-again" }
        if action == .open { return "provider-open-login" }
        return settings ? "models-provider-" + setup.harness.rawValue : "chat-connect"
    }
}

/// Changing identity, workspace or even the preview invalidates the selection.
/// Extras start unchecked. A click on the default action only grants that CLI.
private struct ProviderFirstRunSelection: View {
    @ObservedObject var connections: ProviderConnections
    let primary: ProviderSetup
    @State private var checked: [ChatHarness: ProviderSetup] = [:]

    private var others: [ProviderSetup] {
        connections.availableProviders.filter { $0 != primary.harness }
            .map { connections.setup(for: $0) }.filter(\.canConnectTogether)
    }

    var body: some View {
        let choices = others
        let selected = choices.filter { checked[$0.harness] == $0 }
        if !choices.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                Text("Also connect").fontWeight(.medium)
                ForEach(choices, id: \.harness) { choice in
                    Toggle(isOn: Binding(get: { checked[choice.harness] == choice }, set: { value in
                        checked[choice.harness] = value ? choice : nil
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(choice.harness.packageName)
                            Text(verbatim: choice.title).font(.callout).foregroundStyle(AstraStyle.muted)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("provider-add-" + choice.harness.rawValue)
                }
                if !selected.isEmpty {
                    Text("Each selected CLI uses its native settings, integrations and billing policies. Existing charges and limits apply.").font(.callout)
                    if selected.contains(where: { $0.harness == .codex }) {
                        Text("Codex shares your active workspace and personal AGENTS.md. Trusted hooks can run commands and see prompts.").font(.callout)
                    }
                    if selected.contains(where: { $0.harness == .cursor }) {
                        Text("Review Cursor plan access separately after connecting.").font(.callout)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 10))
        }
        if selected.isEmpty {
            ProviderSetupPrimary(connections: connections, setup: primary)
        } else {
            Button("Connect \(selected.count + 1) accounts") {
                connections.connectSelected([primary] + selected)
            }
            .buttonStyle(AstraButtonStyle(primary: true))
            .accessibilityLabel("Connect \(selected.count + 1) accounts")
            .accessibilityIdentifier("provider-connect-selected")
        }
    }
}

private struct ProviderReviewSummary: View {
    @ObservedObject var connections: ProviderConnections
    let onSkip: () -> Void
    let onReady: () -> Void
    @Environment(\.openModelSettings) private var openModelSettings

    var body: some View {
        let providers = connections.reviewedProviders
        let ready = providers.filter { connections.setup(for: $0).phase == .ready }
        let working = connections.active != nil || connections.changingPlan
        let currentReady = ready.contains(connections.currentProvider)
        VStack(alignment: .leading, spacing: 14) {
            Text(working ? "Connecting accounts…" : "Provider accounts")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            ForEach(providers, id: \.self) { provider in
                let setup = connections.setup(for: provider)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(provider.packageName).fontWeight(.medium)
                        Spacer()
                        if connections.active == provider { ProgressView().controlSize(.small) }
                        else if ready.contains(provider) { AstraLabel("Ready", icon: "circle-check") }
                    }
                    if setup.offers(.approvePlan) {
                        ProviderSetupControls(connections: connections, context: .welcome, provider: provider)
                    } else if !working && !ready.contains(provider) {
                        Text(verbatim: connections.message(provider) ?? setup.title).font(.callout).textSelection(.enabled)
                    } else if ready.contains(provider) {
                        Text(verbatim: setup.detail).font(.callout).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
            if connections.active != nil {
                Button("Stop setup") { connections.cancel() }.keyboardShortcut(.cancelAction)
            } else if !working {
                if !ready.isEmpty {
                    Button(currentReady ? "Continue" : "Choose model") {
                        connections.endReview()
                        onReady()
                        if !currentReady { openModelSettings?() }
                    }
                    .buttonStyle(AstraButtonStyle(primary: true))
                }
                if !currentReady {
                    Button("Back to setup") { connections.endReview() }
                }
                if ready.isEmpty {
                    Button("Set up later") {
                        connections.endReview()
                        onSkip()
                    }
                } else if ready.count < providers.count {
                    Text("Finish other connections in Models & accounts.").font(.callout).foregroundStyle(AstraStyle.muted)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: !working && currentReady && ready.count == providers.count, initial: true) { _, complete in
            if complete && !providers.isEmpty {
                connections.endReview()
                onReady()
            }
        }
    }
}
