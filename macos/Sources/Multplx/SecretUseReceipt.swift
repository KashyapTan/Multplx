import SwiftUI

extension SecretUseOutcome {
    var title: String {
        switch self {
        case .succeeded: "Succeeded"
        case .failed: "Failed"
        case .unavailable, .permissionLimit: "Unavailable"
        case .unconfirmed: "Result unconfirmed"
        }
    }

    var caution: String? {
        guard self == .failed || self == .unconfirmed else { return nil }
        return "The destination may have received the secret. Check it before making another request."
    }
}

/// A brief, native status for saved approvals. Never retain the request,
/// alias, reviewer input, recipient or reply body in the Inbox.
struct SecretUseReceipt: Identifiable, WidgetSecretRedacted {
    let id = UUID()
    let date = Date()
    let expires = ContinuousClock.now.advanced(by: .seconds(300))
    let local: Bool
    let outcome: SecretUseOutcome
    private let owner, actor: WidgetSecretScope
    private let target: NativeTarget
    private let connection, wake: UUID
    private let project: String?
    private let role: String

    init(ticket: SecretUseTicket, recipient: SecretActionRecipient, outcome: SecretUseOutcome) {
        if case .local = recipient { local = true } else { local = false }
        self.outcome = outcome
        owner = ticket.owner
        actor = ticket.actor
        target = ticket.request.target
        connection = ticket.connection
        wake = ticket.wake
        project = ticket.project
        role = ticket.role
    }

    var heading: String { local ? "Automatic secret use · Local program" : "Automatic secret use · HTTPS GET" }

    @MainActor func matches(_ host: NativeHostStore, now: ContinuousClock.Instant = .now) -> Bool {
        guard now < expires, host.connectionGeneration == connection, host.wakeGeneration == wake,
              host.hasLiveSnapshot, let snapshot = host.snapshot, snapshot.widgetSecretScope == owner,
              let agent = snapshot.agents.first(where: { $0.id == target.conversationID }),
              !agent.archived, !agent.paused, agent.projectID == project, agent.role == role,
              snapshot.secretActorScope(agent) == actor else { return false }
        // The requesting turn can finish before the user opens the Inbox.
        // Keep only the same selected workspace, assignment and provider session.
        let current = agent.target
        return current.ownerID == target.ownerID && current.homeID == target.homeID && current.epoch == target.epoch
            && current.taskID == target.taskID && current.attemptID == target.attemptID
            && current.generation == target.generation && current.revision == target.revision
            && current.sessionID == target.sessionID
    }
}

struct SecretUseResultRow: View {
    let receipt: SecretUseReceipt

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: receipt.heading).font(.astra(size: 13, weight: .semibold))
                Spacer()
                Text(receipt.date, style: .time).font(.astra(.caption)).foregroundStyle(.secondary)
            }
            Text(verbatim: receipt.outcome.title)
            if let caution = receipt.outcome.caution {
                Text(verbatim: caution).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("secret-use-automatic-outcome")
    }
}
