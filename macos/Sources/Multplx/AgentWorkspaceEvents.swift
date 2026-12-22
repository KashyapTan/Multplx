import SwiftUI

/// The same scoped feed supplies the chronology, durable results and activity.
/// Changing tabs, paging, and disclosing an event are all read-only.
struct AgentWorkspaceEvents: View {
    let scope: AgentWorkspaceScope
    let feed: NativeEventFeed
    let tab: AgentWorkspaceTab
    let rows: [NativeEvent]
    let task: NativeEventTask?
    let writable: Bool
    let open: (PortfolioArtifact) -> Void
    let showDecision: () -> Void

    var body: some View {
        Text(tab.rawValue).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
        switch tab {
        case .timeline: timeline
        case .results: results
        default: activity
        }
        if feed.hasEarlierPage {
            Button("Load earlier events") { Task { await feed.loadMore() } }
                .disabled(feed.isLoading || !feed.isCurrent || scope.changed)
                .accessibilityIdentifier("agent-load-earlier")
        }
    }

    @ViewBuilder private var timeline: some View {
        let dates = rows.filter { $0.agentDate != nil }.sorted { ($0.timestampMs ?? 0) > ($1.timestampMs ?? 0) }
        if let started = task?.acceptedAtMs.flatMap(AgentEventTime.date) {
            Text("Assigned \(started.formatted(date: .abbreviated, time: .standard))").foregroundStyle(AstraStyle.muted)
        }
        if dates.isEmpty {
            empty("No timed events recorded.")
        }
        ForEach(dates) { row in
            HStack(alignment: .top, spacing: 12) {
                Circle().fill(AstraStyle.muted).frame(width: 7, height: 7).padding(.top, 5).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    header(row, elapsed: AgentEventTime.elapsed(row, since: task))
                    eventText(row)
                }
            }
        }
        if dates.count < rows.count {
            Text("Events without recorded times appear in Activity.").font(.callout).foregroundStyle(AstraStyle.muted)
        }
    }

    @ViewBuilder private var results: some View {
        let results = rows.filter { $0.category == "result" }
        if results.isEmpty { empty("No results in these events.") }
        ForEach(results) { row in
            VStack(alignment: .leading, spacing: 12) {
                header(row)
                OrbitInboxResult(event: row, snapshot: scope.changed ? nil : host.snapshot)
                if let file = scope.verifiedFile(row) {
                    TaskArtifactRow(file: file) { open(file) }
                }
                if row.target == scope.target && !row.read {
                    AgentWorkspaceMarker(feed: feed, event: row)
                        .disabled(!writable || !feed.isCurrent)
                }
                Divider()
            }
        }
    }

    @Environment(NativeHostStore.self) private var host
    @ViewBuilder private var activity: some View {
        let agent = scope.agent
        if let reason = agent.reason, !reason.isEmpty { AgentDisclosure(text: reason, subject: "details") }
        if !agent.queue.isEmpty {
            DisclosureGroup("Queued messages (\(agent.queue.count))") {
                ForEach(agent.queue) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        if item.held { Text("On hold").font(.caption.weight(.semibold)) }
                        AgentDisclosure(text: item.text, subject: "message")
                    }.padding(.vertical, 6)
                }
            }
        }
        if rows.isEmpty { empty("No activity recorded.") }
        ForEach(rows) { row in
            VStack(alignment: .leading, spacing: 9) {
                header(row)
                eventText(row)
                if feed.displayedQuestion(for: row)?.target == scope.target, writable {
                    Button("Review decision", action: showDecision)
                } else if row.category == "update", row.target == scope.target, !row.acknowledged {
                    AgentWorkspaceMarker(feed: feed, event: row).disabled(!writable || !feed.isCurrent)
                }
                Divider()
            }
        }
    }

    @ViewBuilder private func eventText(_ row: NativeEvent) -> some View {
        if let review = CodexPermissionReview(row, provider: scope.agent.provider) {
            PermissionRequestText(text: row.text, review: review)
        } else if !row.text.isEmpty {
            AgentDisclosure(text: row.text, subject: "event")
        }
    }

    private func header(_ row: NativeEvent, elapsed: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            let historical = !row.origin.belongsToAssignment(scope.target)
            let actor = row.author(in: scope.changed ? nil : host.snapshot)
            Text(verbatim: [row.agentLabel, historical ? "Earlier assignment" : nil, actor]
                .compactMap { $0 }.joined(separator: " · ")).font(.headline)
            let status = row.category == "update" && !row.acknowledged ? GraphModel.display(row.status) : row.inboxStatus
            Text(verbatim: [status, row.agentDate?.formatted(date: .abbreviated, time: .standard),
                            elapsed.map { "\($0) after assignment" }]
                .compactMap { $0 }.joined(separator: " · ")).font(.callout).foregroundStyle(AstraStyle.muted)
        }
    }

    @ViewBuilder private func empty(_ title: String) -> some View {
        if feed.problem == nil && (feed.hasPage || !feed.isLoading) {
            Text(feed.hasPage && host.hasLiveSnapshot ? title : "Event history unavailable.").foregroundStyle(AstraStyle.muted)
        }
    }
}

struct AgentWorkspaceMarker: View {
    let feed: NativeEventFeed
    let event: NativeEvent
    @State private var marking = false
    @State private var failure: String?

    var body: some View {
        let reading = event.category == "result"
        let action = reading ? "Mark read" : "Acknowledge update"
        let pending = reading ? "Marking read…" : "Acknowledging…"
        Button(marking ? pending : action) {
            guard !marking else { return }
            marking = true
            failure = nil
            Task {
                defer { marking = false }
                do {
                    if event.category == "result" { try await feed.markRead(event) }
                    else { try await feed.acknowledge(event) }
                } catch {
                    failure = MutationOutcome.afterDispatch(error) == .uncertain
                        ? "Change unconfirmed. Check the latest event in Inbox before trying again."
                        : error.localizedDescription
                }
            }
        }
        .disabled(marking)
        .buttonStyle(AstraButtonStyle())
        if let failure { AgentDisclosure(text: failure, subject: "error") }
    }
}
