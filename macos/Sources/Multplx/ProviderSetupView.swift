import SwiftUI

/// Keep setup centered over the workspace. A compact display or a long
/// recovery message gets one scroll area for the entire decision.
struct ProviderWelcomePane: View {
    let connections: ProviderConnections
    let onSkip: () -> Void
    let onReady: () -> Void

    var body: some View {
        GeometryReader { bounds in
            let gutter = AstraScrollGutter.reserved
            AstraScrollView(gutter: gutter) {
                ProviderSetupView(connections: connections, onSkip: onSkip, onReady: onReady)
                    .padding(bounds.size.width < 420 ? 16 : 22)
                    .frame(maxWidth: 440, alignment: .leading)
                    .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 18))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18).strokeBorder(AstraStyle.line)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.06), radius: 12, y: 5)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("workspace-first-setup")
                    .padding(gutter.insets(16))
                    .padding(.top, 16).padding(.bottom, bounds.size.height < 500 ? 16 : 44)
                    .frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }
            .scrollContentBackground(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

struct ProviderSetupView: View {
    @ObservedObject var connections: ProviderConnections
    let onSkip: () -> Void
    let onReady: () -> Void

    @Environment(\.openModelSettings) private var openModelSettings
    @State private var selection: ChatHarness?

    var body: some View {
        Group {
            if connections.reviewedProviders.isEmpty {
                individual
            } else {
                ProviderReviewSummary(connections: connections, onSkip: onSkip, onReady: onReady, selection: $selection)
            }
        }
        .font(.astra(.body))
        .foregroundStyle(AstraStyle.text)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var individual: some View {
        let choices = connections.availableProviders
        let pending = connections.active ?? connections.recovering
        let preferred = pending ?? selection ?? connections.currentProvider
        let provider = pending ?? (choices.contains(preferred) ? preferred : (choices.first ?? preferred))
        let setup = connections.setup(for: provider)
        let selecting = choices.count > 1 && pending == nil && !connections.changingPlan
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                if !selecting { ProviderMark(provider: provider, size: 21) }
                Text(verbatim: selecting ? "Choose a provider" : provider.packageName)
                    .font(.astra(size: 18, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("provider-setup")
                Spacer(minLength: 0)
                if pending == nil && setup.phase != .ready && !connections.changingPlan {
                    WelcomeSkipButton(onSkip: onSkip)
                }
            }
            if selecting {
                providerPicker(choices, current: provider)
            }
            ProviderWelcomeControls(connections: connections, setup: setup).id(provider)
            if setup.phase == .ready && provider != connections.currentProvider {
                Button("Choose model") {
                    onReady()
                    openModelSettings?()
                }.buttonStyle(AstraButtonStyle(primary: true))
                    .accessibilityLabel("Choose a model for this chat")
                    .accessibilityIdentifier("provider-choose-model")
            }
        }
        .onChange(of: setup.phase == .ready && provider == connections.currentProvider, initial: true) { _, ready in
            if ready && connections.reviewedProviders.isEmpty { onReady() }
        }
    }

    private func providerPicker(_ choices: [ChatHarness], current: ChatHarness) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(choices, id: \.self) { choice in
                    providerButton(choice, current: current).fixedSize()
                        .frame(maxWidth: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(choices, id: \.self) { choice in
                    providerButton(choice, current: current)
                }
            }
        }
        .padding(4).astraCard(radius: 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Provider")
        .accessibilityIdentifier("provider-setup-selector")
    }

    private func providerButton(_ choice: ChatHarness, current: ChatHarness) -> some View {
        Button {
            selection = choice
        } label: {
            HStack(spacing: 6) {
                ProviderMark(provider: choice, size: 15)
                Text(verbatim: choice.packageName).font(.astra(size: 12, weight: .medium))
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 32)
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(choice == current)
        .accessibilityLabel(Text(verbatim: choice.packageName))
        .accessibilityAddTraits(choice == current ? .isSelected : [])
        .accessibilityIdentifier("provider-select-" + choice.rawValue)
        .help("Review " + choice.packageName)
    }
}

private struct WelcomeSkipButton: View {
    let onSkip: () -> Void

    var body: some View {
        Button("Set up later", action: onSkip)
            .astraButtonStyle(.plain)
            .font(.astra(size: 12, weight: .medium))
            .foregroundStyle(AstraStyle.muted)
            .fixedSize()
            .frame(minHeight: 28)
            .keyboardShortcut(.cancelAction)
            .help("Continue without connecting. Set up providers in Models & accounts.")
            .accessibilityIdentifier("provider-setup-later")
    }
}

struct ProviderSetupControls: View {
    enum Context { case chat, settings }
    @ObservedObject var connections: ProviderConnections
    let context: Context
    var provider: ChatHarness = .codex

    var body: some View {
        let setup = connections.setup(for: provider)
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                if context == .chat {
                    let browser = provider == .codex && setup.offers(.open)
                    ProviderMark(product: browser ? .chatGPT : ProviderProduct(provider))
                }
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
            if let issue = setup.diagnostics.first {
                Text(verbatim: issue).font(.astra(.callout)).textSelection(.enabled)
                    .accessibilityIdentifier("provider-setup-diagnostics")
                if setup.diagnostics.count > 1 {
                    AstraDisclosure("More diagnostics (\(setup.diagnostics.count - 1))") {
                        Text(verbatim: setup.diagnostics.dropFirst().joined(separator: "\n"))
                            .font(.astra(.callout)).textSelection(.enabled)
                    }.id(provider)
                }
            }
            if !setup.skippedPackages.isEmpty {
                AstraDisclosure("Skipped installations (\(setup.skippedPackages.count))") {
                    Text(verbatim: setup.skippedPackages.joined(separator: "\n"))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                .accessibilityIdentifier("provider-skipped-packages")
                .id(provider)
            }
            if !setup.detail.isEmpty {
                Text(verbatim: setup.detail)
                    .foregroundStyle(AstraStyle.text.opacity(0.82)).font(.astra(.callout))
                    .accessibilityIdentifier("provider-setup-detail")
            }
            if let details = setup.profileDetails {
                AstraDisclosure("Which profile settings apply?") {
                    Text(verbatim: details).font(.astra(.callout)).textSelection(.enabled)
                }
                .accessibilityIdentifier("provider-profile-details")
            }
            if context != .settings {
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
                                    connections.selectDisplayedAction(.review(copy), from: setup)
                                }
                                .accessibilityLabel("Verify " + copy.label)
                            }
                            if copy.requiresDownload == true {
                                Text("Verification downloads the official Cursor release for comparison.").font(.astra(.caption))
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
                        ProviderOptionsMenu(connections: connections, setup: setup, style: .plain)
                    }
                    if let rescan = setup.rescan {
                        Button(rescan.title) { connections.selectDisplayedAction(rescan.action, from: setup) }
                            .astraButtonStyle(.link)
                            .accessibilityIdentifier("provider-check-again")
                    }
                }
            }
            if let cancel = setup.cancel {
                Button(cancel.title) { connections.selectDisplayedAction(cancel.action, from: setup) }
                    .accessibilityIdentifier("provider-cancel")
            }
        }
        .font(.astra(.callout))
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Each action carries the exact installation and account review shown
/// when the person opened the menu, both in Settings and at first launch.
struct ProviderOptionsMenu: View {
    let connections: ProviderConnections
    let setup: ProviderSetup
    let style: AstraMenuStyle

    var body: some View {
        AstraMenu("More options", icon: "more-horizontal", style: style, items: setup.menuOptions.map { option in
            AstraMenuItem(option.title, id: alternativeID(option.action)) {
                connections.selectDisplayedAction(option.action, from: setup)
            }
        })
        .fixedSize()
        .help("More options")
        .accessibilityIdentifier("provider-more-options")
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
                else { connections.selectDisplayedAction(primary.action, from: setup) }
            } label: {
                AstraLabel(primary.title, icon: icon(primary.action))
            }
            .buttonStyle(AstraButtonStyle(primary: !settings))
            .accessibilityLabel(Text(verbatim: primary.title))
            .accessibilityIdentifier(identifier(primary.action))
            .disabled(!connections.showsAction(primary.action, from: setup))
            .astraAlert("Recover installation?", isPresented: Binding(presenting: $confirmation),
                   presenting: confirmation) { review in
                Button("Recover") { Task { await connections.updateInstallation(review, confirmed: true) } }
                    .disabled(review != setup || !connections.showsAction(.recoverInstallation, from: review))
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

/// Opt-ins belong to both previews. If the workspace, CLI, or primary
/// account changes, the next action must never include an earlier selection.
struct ProviderFirstRunSelection<Secondary: View>: View {
    @ObservedObject var connections: ProviderConnections
    let primary: ProviderSetup
    @ViewBuilder let secondary: () -> Secondary
    @State private var checked: [ChatHarness: ProviderSetup] = [:]

    private var others: [ProviderSetup] {
        connections.availableProviders.filter { $0 != primary.harness }
            .map { connections.setup(for: $0) }.filter(\.canConnectTogether)
    }

    var body: some View {
        let choices = others
        let selected = choices.filter { checked[$0.harness] == $0 }
        if !choices.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Also connect").font(.astra(size: 12, weight: .medium)).foregroundStyle(AstraStyle.muted)
                ForEach(choices, id: \.harness) { choice in
                    Toggle(isOn: Binding(get: { checked[choice.harness] == choice }, set: { value in
                        checked[choice.harness] = value ? choice : nil
                    })) {
                        HStack(spacing: 8) {
                            ProviderMark(provider: choice.harness, size: 15)
                            Text(verbatim: choice.harness.packageName)
                        }
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .toggleStyle(.checkbox).astraControlHover()
                    .accessibilityLabel(Text(verbatim: choice.harness.packageName))
                    .accessibilityIdentifier("provider-add-" + choice.harness.rawValue)
                }
                if !selected.isEmpty {
                    Text("Each CLI uses its own settings, integrations, billing and organization policies.")
                    if selected.contains(where: { $0.harness == .codex }) {
                        Text("Codex shares your active workspace and personal AGENTS.md. Trusted hooks can run commands and see prompts.")
                    }
                    if selected.contains(where: { $0.harness == .cursor }) {
                        Text("Review Cursor plan access separately after connecting.")
                    }
                }
            }
            .font(.astra(.callout))
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .astraCard(radius: 12)
        }
        ProviderWelcomeActions {
            if selected.isEmpty {
                ProviderSetupPrimary(connections: connections, setup: primary)
            } else {
                let reviews = [primary] + selected
                Button("Connect \(reviews.count) accounts") {
                    connections.connectDisplayedAccounts(reviews)
                }
                .buttonStyle(AstraButtonStyle(primary: true))
                .accessibilityLabel("Connect \(reviews.count) accounts")
                .accessibilityIdentifier("provider-connect-selected")
                .disabled(!reviews.allSatisfy { connections.showsAction(.connect, from: $0) })
            }
        } secondary: {
            secondary()
        }
        .onChange(of: primary) { checked.removeAll() }
        .onChange(of: choices) { _, current in
            checked = checked.filter { current.contains($0.value) }
        }
    }
}

private struct ProviderReviewSummary: View {
    @ObservedObject var connections: ProviderConnections
    let onSkip: () -> Void
    let onReady: () -> Void
    @Binding var selection: ChatHarness?
    @Environment(\.openModelSettings) private var openModelSettings

    var body: some View {
        let providers = connections.reviewedProviders
        let ready = providers.filter { connections.setup(for: $0).phase == .ready }
        let working = connections.active != nil || connections.changingPlan
        let currentReady = ready.contains(connections.currentProvider)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(working ? "Connecting accounts…" : "Provider accounts")
                    .font(.astra(size: 18, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("provider-setup")
                Spacer(minLength: 0)
                if !working && ready.isEmpty {
                    WelcomeSkipButton {
                        connections.endReview()
                        onSkip()
                    }
                }
            }
            ForEach(providers, id: \.self) { provider in
                let setup = connections.setup(for: provider)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ProviderMark(provider: provider)
                        Text(verbatim: provider.packageName).font(.astra(size: 14, weight: .medium))
                        Spacer()
                        if connections.active == provider {
                            ProgressView().controlSize(.small).accessibilityLabel("Connecting " + provider.packageName)
                        } else if ready.contains(provider) {
                            AstraLabel("Ready", icon: "circle-check").foregroundStyle(AstraStyle.muted)
                        } else if !working && !setup.offers(.approvePlan) {
                            Button("Review") {
                                selection = provider
                                connections.endReview()
                            }
                            .buttonStyle(AstraButtonStyle())
                            .accessibilityLabel("Review " + provider.packageName)
                            .accessibilityIdentifier("provider-review-" + provider.rawValue)
                        }
                    }
                    if setup.offers(.approvePlan) && connections.active == nil {
                        ProviderWelcomeControls(connections: connections, setup: setup)
                    } else if !working && !ready.contains(provider),
                              let issue = connections.message(provider) ?? (setup.hasConnectionPreview ? nil : setup.title) {
                        Text(verbatim: ProviderWelcomeControls.safe(issue))
                            .font(.astra(.callout)).textSelection(.enabled)
                    } else if ready.contains(provider), !setup.readyNotices.isEmpty {
                        Text(verbatim: ProviderWelcomeControls.safe(setup.readyNotices))
                            .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
            if let active = connections.active {
                if connections.setup(for: active).cancel != nil {
                    Button("Stop setup") { connections.cancel() }
                        .buttonStyle(AstraButtonStyle()).keyboardShortcut(.cancelAction)
                } else {
                    Text("Stopping setup…").foregroundStyle(AstraStyle.muted)
                }
            } else if !working {
                HStack {
                    if !currentReady {
                        Button("Back to setup") { connections.endReview() }
                            .buttonStyle(AstraButtonStyle())
                    }
                    Spacer(minLength: 0)
                    if !ready.isEmpty {
                        Button(currentReady ? "Continue" : "Choose model") {
                            connections.endReview()
                            onReady()
                            if !currentReady { openModelSettings?() }
                        }
                        .buttonStyle(AstraButtonStyle(primary: true))
                    }
                }
            }
        }
        .onChange(of: !working && currentReady && ready.count == providers.count, initial: true) { _, complete in
            if complete && !providers.isEmpty {
                connections.endReview()
                onReady()
            }
        }
    }
}

/// A deferred connection is an explicit review, separate from first launch.
/// The workspace keeps ownership of the editor while this overlay is open.
struct HomeProviderReview: View {
    let workspace: Workspace
    @ObservedObject var connections: ProviderConnections
    @ObservedObject var controller: ChatController
    let target: NativeTarget
    @State private var reviewHeight: CGFloat?

    private var locked: Bool {
        connections.active != nil || connections.changingPlan || connections.recovering != nil
    }

    private func close() {
        if workspace.providerReviewTarget == target { workspace.providerReviewTarget = nil }
    }

    var body: some View {
        ZStack {
            AstraModalBackdrop(disabled: locked, handlesEscape: !locked) { close() }
            AstraScrollView(gutter: .reserved) {
                review.onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) {
                    reviewHeight = $0
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxWidth: 456, maxHeight: reviewHeight)
            .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(AstraStyle.line).allowsHitTesting(false))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("home-provider-review")
            .padding(20)
        }
        .onChange(of: controller.main?.target, initial: true) { _, current in
            if current != target { close() }
        }
    }

    var review: some View {
        ProviderSetupView(connections: connections, onSkip: close, onReady: close)
            .padding(22)
    }
}
