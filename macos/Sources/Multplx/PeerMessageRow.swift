import SwiftUI

extension NativeMessage {
    // Direction belongs to the host marker. The host supplies one name line
    // followed by plain text, which may itself contain apparent sender lines.
    var peerNotice: (attribution: PeerAttribution, body: Substring)? {
        let direction: String
        if hasSystemMarker("peer-in-") { direction = "From " }
        else if hasSystemMarker("peer-out-") { direction = "To " }
        else { return nil }

        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let header = String(parts[0])
        guard parts.count == 2, header.hasPrefix(direction), header.count > direction.count,
              !header.contains(where: \.isNewline), ActivityText.clean(header) == header else {
            return (PeerAttribution(route: direction + "another agent", status: status), "")
        }
        return (PeerAttribution(route: header, status: status), parts[1])
    }
}

struct PeerAttribution: Equatable {
    let route: String
    let status: String

    var title: String {
        let label: String
        switch status {
        case "queued": label = "Queued"
        case "starting", "steer_pending", "steer_submitted": label = "Sending"
        case "started", "sent", "completed", "steer_accepted": label = "Sent"
        case "failed": label = "Failed"
        case "interrupted": label = "Interrupted"
        case "cancelled": label = "Cancelled"
        case "steer_rejected": label = "Rejected"
        default: label = "Delivery unconfirmed"
        }
        return "Peer message · " + label
    }
}

struct PeerMessageRow: View {
    let peer: PeerAttribution
    let text: String
    @Environment(\.chatTextSize) private var textSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            AstraIcon("messages-square", size: 14).foregroundStyle(AstraStyle.muted).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: peer.route + " · " + peer.title)
                    .font(.astra(.callout, weight: .medium)).foregroundStyle(AstraStyle.muted)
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
