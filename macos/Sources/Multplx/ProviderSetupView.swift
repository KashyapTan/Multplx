import SwiftUI

struct ProviderSetupView: View {
    @ObservedObject var connections: ProviderConnections
    let onSkip: () -> Void
    let onReady: () -> Void

    var body: some View {
        let setup = connections.setup
        VStack(alignment: .leading, spacing: 20) {
            Text("Connect Codex")
                .font(.system(size: 23, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("provider-setup")
            ProviderSetupControls(connections: connections, context: .welcome)
            if setup.cancel == nil && setup.phase != .ready {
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
            if phase == .ready { onReady() }
        }
    }
}

struct ProviderSetupControls: View {
    enum Context { case welcome, chat, settings }
    @ObservedObject var connections: ProviderConnections
    let context: Context

    var body: some View {
        let setup = connections.setup
        VStack(alignment: .leading, spacing: context == .welcome ? 14 : 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if setup.working { ProgressView().controlSize(.small) }
                Text(verbatim: setup.title).fontWeight(.medium)
                    .accessibilityIdentifier("provider-setup-status")
            }
            if !setup.detail.isEmpty {
                Text(verbatim: setup.detail)
                    .foregroundStyle(AstraStyle.text.opacity(0.82)).font(.callout)
                    .accessibilityIdentifier("provider-setup-detail")
            }
            if context != .settings {
                ProviderSetupPrimary(connections: connections, setup: setup)
            }
            if setup.alternatives.count > 2, let separate = setup.alternatives.first {
                HStack(spacing: 16) {
                    Button(separate.title) { connections.select(separate.action, from: setup) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier(alternativeID(separate.action))
                    Menu("Other options") {
                        Text("Private sign-in")
                        ForEach(setup.alternatives.dropFirst(), id: \.title) { option in
                            Button(option.title) { connections.select(option.action, from: setup) }
                                .accessibilityIdentifier(alternativeID(option.action))
                        }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityIdentifier("provider-more-options")
                }
            } else if !setup.alternatives.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { alternatives(setup) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 9) { alternatives(setup) }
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
        case .use(.choose): "provider-choose-existing"
        case .use(.download): "provider-download"
        case .useCLI: "provider-cli-sign-in"
        default: "provider-private-sign-in"
        }
    }

    private func alternatives(_ setup: ProviderSetup) -> some View {
        ForEach(setup.alternatives, id: \.title) { option in
            Button(option.title) { connections.select(option.action, from: setup) }
                .buttonStyle(.link)
                .accessibilityIdentifier(alternativeID(option.action))
        }
    }
}

struct ProviderSetupPrimary: View {
    @ObservedObject var connections: ProviderConnections
    let setup: ProviderSetup
    var settings = false

    var body: some View {
        if let primary = setup.primary {
            Button(primary.title) { connections.select(primary.action, from: setup) }
                .buttonStyle(AstraButtonStyle(primary: true))
                .accessibilityIdentifier(identifier(primary.action))
                .disabled(connections.signingOut || connections.pendingSignOut != nil || connections.refreshingUsage != nil)
        }
    }

    private func identifier(_ action: ProviderSetup.Action) -> String {
        if action == .check { return "provider-check-again" }
        if action == .open { return "provider-open-login" }
        if action == .use(.choose) { return "provider-choose-existing" }
        return settings ? "models-provider-codex" : "chat-connect"
    }
}
