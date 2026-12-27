import SwiftUI

struct ProviderUpdateControls: View {
    @ObservedObject var connections: ProviderConnections
    let provider: ChatHarness

    @ViewBuilder var body: some View {
        let updates = connections.updates
        if let info = connections.info(provider), connections.host?.hasLiveSnapshot == true {
            if let message = updates.message(provider) {
                Text(verbatim: message).textSelection(.enabled)
                    .accessibilityIdentifier("provider-update-status-" + provider.rawValue)
            }
            if updates.working != provider, let version = info.version, !version.isEmpty {
                if updates.busy(provider) {
                    Text("Finish active work before updating this CLI.").foregroundStyle(AstraStyle.muted)
                } else if let review = updates.review(provider) {
                    if provider == .cursor {
                        Text("Verification may download the official Cursor release for comparison.")
                            .foregroundStyle(AstraStyle.muted)
                    }
                    HStack(spacing: 8) {
                        Text(verbatim: version + " · " + review.installer)
                            .foregroundStyle(AstraStyle.muted)
                        Spacer(minLength: 0)
                        Button("Update CLI") { updates.install(review) }
                            .accessibilityLabel("Update " + provider.packageName + " CLI")
                            .accessibilityIdentifier("provider-update-" + provider.rawValue)
                            .help("Check for and install updates using " + review.installer)
                            .disabled(!updates.canInstall(provider) || connections.host?.isReady != true)
                    }
                } else if info.canUseCLI, info.automaticUpdate == nil, info.connectID == nil,
                          connections.setup(for: provider).phase == .ready {
                    Text(verbatim: version + " · Update with the original installer, then choose Check again.")
                        .foregroundStyle(AstraStyle.muted)
                        .accessibilityIdentifier("provider-update-manual-" + provider.rawValue)
                }
            }
        }
    }
}
