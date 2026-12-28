import SwiftUI

extension NativeMessage {
    // Direction belongs to the host marker. The host supplies one name line
    // followed by plain text, which may itself contain apparent sender lines.
    var peerNotice: (attribution: PeerAttribution, body: Substring)? {
        let direction: PeerAttribution.Direction
        if hasSystemMarker("peer-in-") { direction = .incoming }
        else if hasSystemMarker("peer-out-") { direction = .outgoing }
        else { return nil }

        let prefix = direction.rawValue + " "
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let header = String(parts[0])
        guard parts.count == 2, header.hasPrefix(prefix), header.count > prefix.count,
              !header.contains(where: \.isNewline), ActivityText.clean(header) == header else {
            return (PeerAttribution(direction: direction, name: "another agent", status: status), "")
        }
        let name = String(header.dropFirst(prefix.count))
        return (PeerAttribution(direction: direction, name: name, status: status), parts[1])
    }
}

struct PeerAttribution: Equatable {
    enum Direction: String { case incoming = "From", outgoing = "To" }
    let direction: Direction
    let name: String
    let status: String

    private var statusNote: String? {
        switch status {
        case "queued": "Queued"
        case "starting", "steer_pending", "steer_submitted": "Sending"
        case "started", "sent", "completed", "steer_accepted": nil
        case "failed": "Failed"
        case "interrupted": "Interrupted"
        case "cancelled": "Cancelled"
        case "steer_rejected": "Rejected"
        default: "Delivery unconfirmed"
        }
    }

    var caption: String {
        let label = direction.rawValue + " " + name
        return statusNote.map { label + " · " + $0 } ?? label
    }

    private var route: String { direction.rawValue.lowercased() + " " + name }
    var timelineTitle: String { "Message " + route }
    var delivery: String { statusNote ?? (direction == .incoming ? "Received" : "Sent") }

    func metadata(at timestamp: Date?) -> String {
        let message = "Peer message " + route + " · " + delivery
        guard let timestamp else { return message }
        return message + " · " + timestamp.formatted(date: .abbreviated, time: .standard)
    }
}

struct PeerMessageRow: View {
    let peer: PeerAttribution
    let text: String
    let timestamp: Date?
    @Environment(\.chatTextSize) private var textSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            AstraIcon("messages-square", size: 14).foregroundStyle(AstraStyle.muted).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                let metadata = Text(verbatim: peer.metadata(at: timestamp))
                Text(verbatim: peer.caption)
                    .font(.astra(.callout, weight: .medium)).foregroundStyle(AstraStyle.muted)
                    .help(metadata).accessibilityLabel(metadata)
                AgentDisclosure(text: text, subject: "peer message").font(.astra(size: textSize))
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Rectangle().fill(AstraStyle.line).frame(width: 2) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-peer-message")
    }
}
