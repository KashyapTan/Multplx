import SwiftUI

struct AgentTimelineEntry: Identifiable, Equatable {
    let id: String
    let description: String
    let subject: String
    let date: Date

    @MainActor static func events(_ rows: [NativeEvent], in state: NativeHostSnapshot?, subject: String,
                                  messages: [NativeMessage] = []) -> [Self] {
        let events = rows.compactMap { event -> Self? in
            guard let date = event.agentDate else { return nil }
            let name: String
            switch event.actor {
            case "agent": name = state?.agents.first { $0.id == event.actorID }?.name ?? subject
            case "host", "provider", "human": name = event.author(in: state)
            default: name = subject
            }
            return Self(id: event.id, description: event.timelineDescription, subject: name, date: date)
        }
        return chronological(events, includingPeersIn: messages)
    }

    // Peer correspondence has public message rows but no separate Inbox events.
    // Keep the quoted body in Chat, out of the decision chronology.
    private static func chronological(_ events: [Self], includingPeersIn messages: [NativeMessage]) -> [Self] {
        var seen = Set<String>()
        let peers = messages.compactMap { message -> Self? in
            guard let peer = message.peerNotice?.attribution, let date = message.recordedDate,
                  seen.insert(message.id).inserted else { return nil }
            return Self(id: message.id, description: peer.timelineTitle, subject: peer.delivery, date: date)
        }
        // The host orders sub-millisecond peers. Stable sorting preserves
        // that order when two recorded times round to the same millisecond.
        return (events + peers).sorted { $0.date > $1.date }
    }

    /// A standalone graph has no event subscription. Use only recorded
    /// public message times and never treat untimed content as current.
    static func standalone(_ node: GraphNode) -> [Self] {
        if let agent = node.hostAgent {
            let events = agent.messages.compactMap { message -> Self? in
                guard let date = message.recordedDate, ["user", "assistant"].contains(message.role),
                      !ChatTranscript.isOperational(message.text) else { return nil }
                let user = message.role == "user"
                let title = user ? "Message" : "Reply"
                let description: String
                switch message.status {
                case "failed", "interrupted", "queued", "held": description = "\(title) \(message.status)"
                case "uncertain": description = "\(title) delivery unconfirmed"
                case "completed", "sent": description = user ? "Message sent" : "Reply received"
                default: description = "\(title) recorded"
                }
                return Self(id: message.id, description: description, subject: user ? "You" : node.title, date: date)
            }
            return chronological(events, includingPeersIn: agent.messages)
        }
        guard let task = node.task, let date = task.updatedAt, let change = task.latestChange else { return [] }
        return [Self(id: task.id, description: change, subject: node.title, date: date)]
    }
}

private extension NativeEvent {
    @MainActor var timelineDescription: String {
        switch kind {
        case "assignment": return "Task assigned"
        case "permission": return "Permission requested"
        case "application": return "Application review requested"
        case "decision": return "Decision recorded"
        case "reply": return "Reply recorded"
        case "question": return "Question asked"
        case "blocked": return "Task blocked"
        case "failed": return "Task failed"
        case "retirement": return "Agent retired"
        case "cancellation": return "Cancellation recorded"
        case "delivery": return "Delivery recorded"
        case "result" where delivered && verified: return "Result delivered"
        case "result" where verified: return "Result verified"
        case "note" where agentLabel == "Conversation turn":
            return "Turn " + status.replacingOccurrences(of: "_", with: " ")
        case "progress", "result", "note":
            let summary = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty, !ChatTranscript.isOperational(summary) else { return agentLabel }
            return AgentDisclosure.preview(summary) ?? summary
        default: return agentLabel
        }
    }
}

struct AgentTimeline: View {
    let entries: [AgentTimelineEntry]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
                row(entry)
            }
        }
    }

    private func row(_ entry: AgentTimelineEntry) -> some View {
        let first = entry.id == entries.first?.id
        let last = entry.id == entries.last?.id
        return HStack(alignment: .firstTextBaseline, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: entry.description).font(.astra(size: 14, weight: .semibold))
                    .lineLimit(3).help(entry.description)
                Text(verbatim: entry.subject).font(.astra(size: 13))
                    .foregroundStyle(AstraStyle.muted).help(entry.subject)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.date.formatted(date: Calendar.current.isDateInToday(entry.date) ? .omitted : .abbreviated,
                                      time: .shortened))
                .font(.astra(size: 12).monospacedDigit())
                .foregroundStyle(AstraStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .help(entry.date.formatted(date: .complete, time: .standard))
        }
        .padding(.leading, 32).padding(.bottom, last ? 0 : 23)
        .background(alignment: .topLeading) {
            // Each row owns the segment from its dot to the next row.
            // Spacing belongs inside the row, so wrapped names add no gaps.
            ZStack(alignment: .top) {
                if !last {
                    Rectangle().fill(AstraStyle.line).frame(width: 1).padding(.top, 9)
                }
                if !first {
                    Rectangle().fill(AstraStyle.line).frame(width: 1, height: 9)
                }
                Circle().fill(first ? AstraStyle.text : AstraStyle.muted)
                    .frame(width: 8, height: 8).padding(.top, 5)
            }
            .frame(width: 16, alignment: .top)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("agent-timeline-row-" + entry.id)
    }
}

/// Loading the chronology never marks an event read or acknowledged.
struct AgentTimelineFeed: View {
    let scope: AgentWorkspaceScope
    let feed: NativeEventFeed
    @Environment(NativeHostStore.self) private var host
    @State private var paging = false

    var body: some View {
        let entries = AgentTimelineEntry.events(scope.records(feed.rows), in: scope.changed ? nil : host.snapshot,
                                                subject: scope.recipient(scope.node), messages: scope.agent.messages)
        if !entries.isEmpty {
            AgentTimeline(entries: entries)
        } else if feed.problem == nil && (feed.hasPage || !feed.isLoading) {
            Text(feed.hasPage && host.hasLiveSnapshot ? "No timed events recorded." : "Event history unavailable.")
                .foregroundStyle(AstraStyle.muted)
        }
        if feed.hasEarlierPage {
            HStack(spacing: 8) {
                Button("Load earlier events") {
                    guard !paging else { return }
                    paging = true
                    Task {
                        defer { paging = false }
                        guard await host.readySnapshot(for: scope.target) != nil else { return }
                        if !feed.isCurrent { await feed.refresh() }
                        await feed.loadMore()
                    }
                }
                .disabled(paging || !feed.hasLivePage || scope.changed)
                .accessibilityIdentifier("agent-load-earlier")
                AstraRefreshIndicator(refreshing: paging, label: "Loading earlier events")
            }
        }
    }
}
