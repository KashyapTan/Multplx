import SwiftUI

extension SecretActionRecipient {
    /// Structural checks only. Verifying the current executable is the
    /// vault's responsibility and must never block view rendering.
    var reviewDestination: String? {
        guard valid else { return nil }
        switch self {
        case .https(let address): return address
        case .local(let program): return program.path
        }
    }

    var reviewTitle: String {
        switch self {
        case .https: "HTTPS GET"
        case .local: "Local program"
        }
    }
}

/// The Inbox and Settings show the same immutable, user-selected recipient.
/// The enclosing sheet supplies vertical scrolling for unusually long paths.
struct SecretActionSummary: View {
    let recipient: SecretActionRecipient

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let destination = recipient.reviewDestination {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: recipient.reviewTitle).fontWeight(.medium)
                    exact(destination).accessibilityIdentifier("secret-action-destination")
                    if case .local(let program) = recipient {
                        Text("SHA-256").foregroundStyle(AstraStyle.muted)
                        exact(program.sha256).accessibilityIdentifier("secret-action-hash")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12).astraCard()
                switch recipient {
                case .https:
                    Text("Only approve a service you trust. It receives the secret as a bearer token and can retain or forward it. Redirects are blocked.")
                case .local:
                    Text("Only approve a dedicated program you trust. It can read, retain or forward the secret. Never approve a shell or interpreter.")
                    Text("The program receives the secret on standard input. It starts in / with no arguments or environment variables. Its configuration and dependencies can change.")
                        .foregroundStyle(AstraStyle.muted)
                }
            } else {
                AstraLabel("This recipient can’t be verified.", icon: "circle-alert")
            }
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func exact(_ value: String) -> some View {
        Text(verbatim: value)
            .font(.astra(size: 13).monospaced())
            .environment(\.layoutDirection, .leftToRight)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
