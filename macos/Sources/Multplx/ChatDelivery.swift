import Foundation

/// The send receipt acknowledges storage. Only the host's user row records
/// what happened to the guidance in the provider's existing turn.
enum SteerStatus: String {
    case pending = "steer_pending", submitted = "steer_submitted"
    case accepted = "steer_accepted", rejected = "steer_rejected", unconfirmed = "steer_unconfirmed"

    var settled: Bool { self == .accepted || self == .rejected }
    var label: String? {
        switch self {
        case .pending, .submitted, .accepted: nil
        case .rejected: "Guidance rejected"
        case .unconfirmed: "Guidance unconfirmed"
        }
    }
}

extension NativeMessage {
    /// The host records “sent” at provider handoff, before the turn settles.
    var settlesSubmission: Bool {
        role == "user" && (["completed", "failed", "interrupted"].contains(status)
            || SteerStatus(rawValue: status)?.settled == true)
    }
}

enum ChatDeliveryState: String, Codable, Sendable {
    case pending, sending, queued, accepted, failed, uncertain, checking
}

/// Own the submitted input independently of the next editor buffer.
/// The request ID also identifies the public queue item and user transcript row.
struct ChatDelivery: Identifiable, Equatable {
    let id: String
    let text: String
    let attachments: [ChatAttachment]
    let timestamp: Date
    var state: ChatDeliveryState = .pending
    var detail: String?
    var missingAttachment = false
    var chatReferences: [ChatReference] = []

    /// A queued edit changes the content without changing the sender's ID.
    /// Once stored by the host, retain its opaque handles instead of stale
    /// local staging files after a verified host row or edit receipt.
    func projected(text: String, files: [String], state: ChatDeliveryState, chatReferences: [ChatReference] = []) -> Self {
        Self(id: id, text: text, attachments: files.map(ChatAttachment.init(reference:)),
             timestamp: timestamp, state: state, chatReferences: chatReferences)
    }

    func row(in agent: NativeAgent) -> ChatMessage {
        let item = agent.queue.first { $0.clientMessageID == id }
        let files = item.map { $0.attachments.map(ChatAttachment.init(reference:)) } ?? attachments
        return ChatMessage(id: id, role: .user, text: item?.text ?? text, attachments: files,
                           chatReferences: item == nil ? chatReferences : agent.references(for: id),
                           timestamp: timestamp, hasUnrestorableInput: missingAttachment,
                           status: state.rawValue, localDelivery: state, deliveryDetail: detail)
    }
}
