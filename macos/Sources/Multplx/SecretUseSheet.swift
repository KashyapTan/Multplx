import SwiftUI

struct SecretReviewDeadline: View {
    let expires: Date

    init?(_ request: NativeSecretRequest) {
        guard request.phase == "pending" else { return nil }
        expires = Date(timeIntervalSince1970: TimeInterval(request.deadline_ms) / 1_000)
    }

    init?(_ decision: SecretUseDecision) {
        // The sheet retains its original ticket while an approved action runs.
        guard decision.stage == .waiting || decision.stage == .preparing else { return nil }
        self.init(decision.ticket.request)
    }

    var body: some View {
        let time = expires.formatted(date: .omitted, time: .standard)
        HStack(spacing: 4) {
            AstraIcon("clock-3", size: 12).accessibilityHidden(true)
            Text("Until \(time)").accessibilityLabel("Request expires at \(time)")
        }
        .font(.astra(.subheadline)).foregroundStyle(AstraStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
        .help("This request expires at \(time) if you haven’t responded.")
    }
}

struct SecretUseRow: View {
    let ticket: SecretUseTicket
    let runIfAllowed: Bool
    var threadTitle: String? = nil
    let open: () -> Void
    @State private var anchor = NSView()

    var body: some View {
        Button {
            guard let window = anchor.window, window.isKeyWindow, window.isVisible,
                  !window.isMiniaturized, !anchor.isHiddenOrHasHiddenAncestor else { return }
            open()
        } label: {
            HStack(spacing: 10) {
                AstraIcon("shield-check").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(runIfAllowed ? "Run if allowed or review" : "Review secret request")
                        .font(.astra(size: 13, weight: .semibold))
                    if runIfAllowed {
                        Text("Starts the saved action if Always allow still matches. Otherwise opens a review.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: (threadTitle ?? ticket.requester.name) + " · " + ticket.request.alias)
                        .foregroundStyle(AstraStyle.muted).lineLimit(2)
                    SecretReviewDeadline(ticket.request)
                }
                Spacer(minLength: 4)
                AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted)
            }
            .font(.astra(.body)).padding(12).contentShape(Rectangle()).astraCard()
        }
        .astraButtonStyle(.plain)
        .background(SecretReviewAnchor(view: anchor).allowsHitTesting(false).accessibilityHidden(true))
        .accessibilityIdentifier("secret-use-request-" + ticket.id)
    }
}

private struct SecretReviewAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct SecretUseSheet: View {
    let decision: SecretUseDecision
    var threadTitle: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var destination = SecretEntryHandle()
    @State private var invalidAddress = false
    @State private var local = false
    @State private var anchor = NSView()
    @State private var approvedTitle: String?

    private var ticket: SecretUseTicket { decision.ticket }
    private var busy: Bool { decision.stage != .waiting || !decision.ready }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Review secret request").font(.astra(.title3, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                SecretReviewDeadline(decision)
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("secret-use-close")
            }
            AstraScrollView(gutter: Self.reviewGutter) { reviewDocument }
            if !decision.approving { controls }
        }
        .padding(20).frame(width: 488, height: 454)
        .font(.astra(.body)).buttonStyle(AstraButtonStyle())
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .background(SecretReviewAnchor(view: anchor).allowsHitTesting(false).accessibilityHidden(true))
        .astraModalClose()
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretSessionDidLock)) { _ in dismiss() }
        .onChange(of: decision.visible, initial: true) { _, visible in
            if !visible && !decision.approving { dismiss() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("secret-use-sheet")
    }

    static let reviewGutter = AstraScrollGutter.padded(trailing: 12)

    // Keep both approvals below the exact recipient and warnings, even when they require scrolling.
    var reviewDocument: some View {
        VStack(alignment: .leading, spacing: 14) {
            identity
            Divider()
            if decision.approving {
                Text(verbatim: status).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("secret-use-status")
            } else if let review = decision.review {
                SecretActionSummary(recipient: review.recipient)
                Text("The agent gets only the outcome. Always allow saves this exact access even if the action fails. Change it in Settings → Secrets.")
                    .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Always allow") { confirm(review, always: true) }
                        .accessibilityIdentifier("secret-use-always")
                    Button("Allow once") { confirm(review, always: false) }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .accessibilityIdentifier("secret-use-once")
                }
                .disabled(busy)
            } else {
                destinationEditor
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(decision.stage == .preparing)
    }

    private var status: String {
        switch decision.outcome {
        case nil: "Waiting for the result. Closing this review won’t cancel the request."
        case .succeeded: "The action succeeded. Only the outcome was sent to the agent."
        case .failed: "The action failed. " + (SecretUseOutcome.failed.caution ?? "")
        case .unavailable: "This request is unavailable. Check Settings → Secrets before trying again."
        case .permissionLimit: "The action didn’t run. The permission list is full. Next time, choose Allow once or remove a saved permission in Settings → Secrets, including in another session."
        case .unconfirmed: "The result couldn’t be confirmed. " + (SecretUseOutcome.unconfirmed.caution ?? "")
        }
    }

    @ViewBuilder private var controls: some View {
        Divider()
        HStack(spacing: 8) {
            Button("Deny") { Task { await decision.deny() } }
                .accessibilityIdentifier("secret-use-deny")
            Spacer()
            if decision.review != nil {
                Button("Change destination") { decision.edit() }
                    .accessibilityIdentifier("secret-use-edit")
            } else if local, let program = decision.pendingProgram {
                Button("Review destination") {
                    Task { await decision.prepare(.local(program)) }
                }
                .accessibilityIdentifier("secret-use-review")
            } else if !local {
                Button("Review destination", action: reviewAddress)
                    .accessibilityIdentifier("secret-use-review")
            }
        }
        .disabled(busy)
    }

    private func reviewAddress() {
        guard !busy, !local, decision.review == nil else { return }
        guard let url = destination.takeDestination() else {
            invalidAddress = true
            destination.focus()
            return
        }
        invalidAddress = false
        Task { await decision.prepare(.https(url)) }
    }

    private func confirm(_ review: SecretActionReview, always: Bool) {
        Task {
            guard let window = anchor.window, window.isKeyWindow, window.isVisible,
                  !window.isMiniaturized, !anchor.isHiddenOrHasHiddenAncestor else { return }
            // The host can release this exact turn before the result is
            // shown. Keep its reviewed label only for this sheet's result.
            approvedTitle = threadTitle
            await decision.allow(review, always: always)
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: (decision.approving ? approvedTitle : threadTitle) ?? ticket.requester.name)
                .font(.astra(.headline))
            Text(verbatim: [ticket.role, ticket.localAllowed ? "Full access" : "Workspace edit",
                            ticket.requester.fingerprint].joined(separator: " · "))
                .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
            HStack(spacing: 8) {
                Text("Secret")
                Text(verbatim: ticket.request.alias).monospaced()
                    .accessibilityIdentifier("secret-use-name")
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var destinationEditor: some View {
        if ticket.localAllowed {
            Picker("Destination", selection: $local) {
                Text("HTTPS GET").tag(false)
                Text("Local program").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).astraControlHover()
            .accessibilityIdentifier("secret-use-kind")
            .onChange(of: local) {
                invalidAddress = false
                decision.edit()
            }
        }
        if local && ticket.localAllowed {
            Text("Choose a trusted program. It can read, keep or forward the secret.")
                .fixedSize(horizontal: false, vertical: true)
            SecretLocalProgramPicker(anchor: anchor, onChoose: { decision.edit() }) { program in
                Task { await decision.prepare(.local(program)) }
            }
            .disabled(busy)
            if let program = decision.pendingProgram {
                Text(verbatim: URL(fileURLWithPath: program.path).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
            }
        } else {
            Text("Send the secret as a bearer token in an HTTPS GET. Only use a website you trust.")
                .fixedSize(horizontal: false, vertical: true)
            SecretEntry(handle: destination, purpose: .destination,
                        lengthChanged: { _ in invalidAddress = false }, submit: reviewAddress)
                .frame(height: 20).astraField().privacySensitive()
            if invalidAddress {
                Text("Enter a public HTTPS address with a plain path.")
                    .accessibilityIdentifier("secret-use-invalid-address")
            }
            Text("The address stays hidden until review. Leave out credentials, queries and fragments.")
                .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
        }
        if decision.unavailable {
            Text("Can’t use this secret here. Check the destination and Settings → Secrets.")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("secret-use-unavailable")
        }
    }
}
