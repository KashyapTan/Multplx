import SwiftUI

extension NativeEvent {
    var projectUpdateLabel: String {
        let label = agentLabel
        if category == "update" { return acknowledged ? "\(label), acknowledged" : label }
        if kind == "note", category == "activity" { return "Turn \(status)" }
        if status == "recorded" || label == inboxStatus { return label }
        return "\(label), \(inboxStatus.replacingOccurrences(of: " · ", with: ", "))"
    }

    fileprivate var projectGlyph: WidgetGlyph {
        switch kind {
        case "failed": .warning
        case "blocked": .blocked
        case "question", "permission": .question
        case "result" where verified: .verified
        case "note" where status == "completed": .complete
        case "note" where status == "failed" || status == "interrupted": .warning
        default: .update
        }
    }
}

@MainActor struct ProjectUpdatesWidget: View {
    let context: WidgetContext
    @State private var feed: NativeEventFeed?
    @State private var revision = 0
    @State private var readingEarlier = false
    private var workspace: Workspace { context.workspace }

    var body: some View {
        Group {
            if context.stale || !workspace.host.hasLiveSnapshot {
                Text("History unavailable")
            } else if let feed, let state = workspace.host.snapshot, feed.hasPage {
                let _ = revision
                let history = ProjectUpdatesHistory(state: state, events: feed.rows,
                    partial: !feed.isCurrent || feed.hasEarlierPage, defaults: workspace.widgetDefaults)
                content(history, feed: feed, state: state)
            } else if let feed, feed.problem != nil {
                retry(feed)
            } else {
                Text("Checking events…")
            }
        }
        .task(id: context.stale ? nil : ObjectIdentifier(workspace.host)) {
            guard !context.stale else { return }
            let stream = NativeEventFeed(host: workspace.host)
            feed = stream
            await stream.follow()
        }
    }

    @ViewBuilder private func content(_ history: ProjectUpdatesHistory, feed: NativeEventFeed,
                                      state: NativeHostSnapshot) -> some View {
        let count = history.count
        let label = count == 1 ? "1 new event" : "\(count) new events"
        if context.collapsed {
            WidgetRecordSummary(value: history.incomplete ? "Partial" : String(count),
                                label: history.incomplete ? "History incomplete" : label, stale: false)
        } else {
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if count == 0 && !history.incomplete {
                        Text("No new updates").foregroundStyle(.secondary)
                    }
                    if !feed.isCurrent && feed.problem == nil { Text("Updating…").foregroundStyle(.secondary) }
                    if feed.problem != nil { retry(feed) }
                    if history.unbound > 0 {
                        Text(history.unbound == 1 ? "1 event lacks a verified project." : "\(history.unbound) events lack a verified project.")
                            .foregroundStyle(.orange).font(.caption)
                    }
                    if feed.hasEarlierPage {
                        Button("Load earlier events") { readingEarlier = true }
                            .help("Load the next page of older project events.")
                            .disabled(!feed.hasMore || readingEarlier)
                            .task(id: readingEarlier) {
                                guard readingEarlier else { return }
                                await feed.loadMore()
                                readingEarlier = false
                            }
                    }
                    ForEach(history.groups) { group in
                        if group.id != history.groups.first?.id { Divider() }
                        Text(verbatim: group.name).fontWeight(.semibold)
                            .accessibilityAddTraits(.isHeader)
                            .help(group.lastVisit.map { "Updates since " + $0.formatted() } ?? "First visit on this Mac")
                        if group.missingHistory && !feed.hasEarlierPage && feed.isCurrent {
                            Text("History incomplete").font(.caption).foregroundStyle(.orange)
                        }
                        if !context.compact, let visit = group.lastVisit {
                            Text("Since \(visit.formatted())").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(group.events) { event in
                            eventButton(event, in: group, state: state, feed: feed)
                        }
                        if !group.events.isEmpty {
                            Button {
                                guard feed.isCurrent, !feed.hasEarlierPage, workspace.host.snapshot == state,
                                      !workspace.store.isStale else { return }
                                group.markVisited(defaults: workspace.widgetDefaults)
                                revision &+= 1
                            } label: {
                                Text("Mark visited").font(.caption.weight(.medium))
                                    .frame(minHeight: 22).contentShape(Rectangle())
                            }
                            .help("Count only future updates for this project as new on this Mac.")
                            .disabled(group.missingHistory)
                            .accessibilityLabel("Mark \(group.name) visited on this Mac")
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .widgetCount(history.incomplete || count < 2 ? 0 : count, label: "New events")
        }
    }

    private func eventButton(_ event: NativeEvent, in group: ProjectUpdatesHistory.Group,
                             state: NativeHostSnapshot, feed: NativeEventFeed) -> some View {
        let title = event.projectUpdateLabel
        let preview = CodexPermissionReview(event, provider: event.source(in: state)?.provider)?.preview ?? event.text
        let source = [event.author(in: state), event.agentDate?.formatted()].compactMap { $0 }.joined(separator: ", ")
        return Button {
            context.showInspector { close in
                ProjectUpdateSource(workspace: workspace, feed: feed, event: event,
                                    project: group.id, close: close)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    WidgetSymbol(event.projectGlyph, label: title)
                    Text(verbatim: title).font(.caption.weight(.medium)).lineLimit(2)
                }
                if !preview.isEmpty && preview != title {
                    Text(verbatim: preview).lineLimit(context.compact ? 2 : 4)
                }
                if !context.compact {
                    Text(verbatim: source).font(.caption).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading).contentShape(Rectangle())
        }
        .help(Text(verbatim: "\(source)\nRead the full event and inspect its source."))
        .accessibilityLabel(Text(verbatim: "\(group.name), \(title)"))
        .accessibilityValue(Text(verbatim: "\(source)\n\(preview)"))
        .accessibilityHint("Read the source event")
    }

    private func retry(_ feed: NativeEventFeed) -> some View {
        Button("History incomplete. Retry") { Task { await feed.refresh() } }.disabled(feed.isLoading)
            .help("Try loading project event history again.")
    }
}

@MainActor private struct ProjectUpdateSource: View {
    let workspace: Workspace
    let feed: NativeEventFeed
    let event: NativeEvent
    let project: String
    let close: () -> Void
    @State private var problem = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Project update").font(.headline)
                Spacer()
                AstraIconButton("Close project update", icon: "x", action: close)
            }
            if let current = feed.rows.first(where: { $0.id == event.id && $0.origin == event.origin }),
               let state = workspace.host.snapshot, feed.isCurrent {
                AstraScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(verbatim: current.projectUpdateLabel).fontWeight(.medium)
                        Text(verbatim: current.author(in: state)).foregroundStyle(.secondary)
                        if let date = current.agentDate { Text(date.formatted()).foregroundStyle(.secondary) }
                        if current.text != current.projectUpdateLabel {
                            PermissionRequestText(text: current.text,
                                review: CodexPermissionReview(current, provider: current.source(in: state)?.provider))
                        }
                        if let target = current.target {
                            Button("Open conversation activity") {
                                guard feed.isCurrent, !workspace.store.isStale,
                                      workspace.host.snapshot?.agents.contains(where: {
                                          $0.target == target && $0.projectID == project
                                              && target.belongsToAssignment(event.origin)
                                      }) == true, workspace.showAgent(target) else {
                                    problem = true
                                    return
                                }
                                workspace.sheet?.agent?.workspaceTab = .activity
                                close()
                            }
                            .help("Open the Activity tab for the conversation that recorded this event.")
                        }
                        if problem { Text("Assignment unavailable").foregroundStyle(.orange) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Event unavailable. Reopen the project’s updates.").foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}
