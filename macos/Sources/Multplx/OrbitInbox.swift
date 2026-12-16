import SwiftUI

extension NativeEventCounts {
    var inboxSummary: String {
        let q = questions == 1 ? "1 open question" : "\(questions) open questions"
        let a = approvals == 1 ? "1 approval" : "\(approvals) approvals"
        let r = results == 1 ? "1 unread result" : "\(results) unread results"
        return [q, a, r].joined(separator: ", ")
    }
}

struct OrbitInboxButton: View {
    let workspace: Workspace
    @State private var hovering = false

    var body: some View {
        let counts = workspace.activityCounts
        let summary = workspace.host.hasLiveSnapshot
            ? counts.inboxSummary
            : "Reconnect to check activity"
        Button {
            workspace.inbox.routeKey = nil
            workspace.showInbox()
        } label: {
            HStack(spacing: 2) {
                symbol("questionmark.bubble", count: counts.questions)
                symbol("checkmark.shield", count: counts.approvals)
                symbol("checkmark.circle", count: counts.results)
            }
            .padding(.horizontal, 7).frame(height: 32)
            .background(hovering ? AstraStyle.selection : AstraStyle.hover, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AstraStyle.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .accessibilityLabel("Inbox").accessibilityValue(summary)
        .help("Inbox · " + summary)
        .accessibilityIdentifier("orbit-inbox-button")
    }

    private func symbol(_ name: String, count: Int) -> some View {
        Image(systemName: name).font(.system(size: 14))
            .frame(width: 31, height: 25)
            .overlay(alignment: .topTrailing) {
                if count > 0 {
                    Text(count > 99 ? "99+" : String(count))
                        .font(.system(size: 8, weight: .bold).monospacedDigit())
                        .foregroundStyle(AstraStyle.base).padding(.horizontal, 3).frame(minHeight: 11)
                        .background(AstraStyle.text, in: Capsule())
                        .overlay(Capsule().stroke(AstraStyle.base, lineWidth: 1))
                        .fixedSize().offset(x: 1, y: -1)
                }
            }
            .accessibilityHidden(true)
    }
}

struct OrbitInbox: View {
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var category = InboxCategory.all
    @State private var selection: InboxSelection?
    @State private var lastRow: String?
    @State private var issue: String?
    @State private var marking = Set<String>()

    private var feed: NativeEventFeed { workspace.host.events }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if selection != nil {
                    Button { leaveDetail() } label: { Image(systemName: "chevron.backward") }
                        .buttonStyle(.plain).accessibilityLabel("Back to Inbox")
                        .accessibilityIdentifier("orbit-inbox-back")
                }
                Text("Inbox").font(.system(size: 18, weight: .semibold))
                Spacer()
                if feed.isLoading && !feed.hasPage { ProgressView().controlSize(.small) }
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 32, height: 32)
                        .background(AstraStyle.hover, in: Circle())
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close Inbox").accessibilityIdentifier("orbit-inbox-close")
            }
            .padding(.horizontal, 24).frame(height: 64)
            Divider()
            GeometryReader { proxy in
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = workspace.host.problem ?? feed.problem {
                        HStack {
                            Text(verbatim: problem.message).foregroundStyle(.secondary).textSelection(.enabled)
                            Button("Retry") {
                                Task {
                                    if !workspace.host.isReady { await workspace.host.refresh() }
                                    await feed.refresh(category: category.filter)
                                }
                            }
                        }
                    } else if !feed.hasPage || !workspace.host.hasLiveSnapshot {
                        Text(feed.isLoading ? "Checking activity…" : "Waiting for the workspace…")
                            .foregroundStyle(.secondary)
                    }
                    if let issue {
                        Text(verbatim: issue).textSelection(.enabled).foregroundStyle(.orange)
                    }
                    if let selection {
                        OrbitInboxDetail(workspace: workspace, selection: selection,
                                         busy: marking.contains(selection.event.id), mark: { mark($0, $1) })
                            .id(selection.event)
                    } else {
                        list(compact: proxy.size.width < 620)
                    }
                }
                .padding(.horizontal, max(14, min(54, (proxy.size.width - 540) / 5)))
                .padding(.vertical, 18)
                .frame(maxWidth: 1040, maxHeight: .infinity, alignment: .topLeading)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .accessibilityElement(children: .contain).accessibilityIdentifier("orbit-inbox")
        .onChange(of: workspace.inbox.routeKey, initial: true) { _, route in
            guard let route, let destination = InboxCategory(route: route) else { return }
            leaveDetail()
            category = destination
            if destination == .result { workspace.inbox.routeKey = nil }
            else { followNotice() }
        }
        .onChange(of: feed.rows) { _, _ in followNotice() }
        .onChange(of: feed.isCurrent) { _, _ in followNotice() }
        .onDisappear {
            leaveDetail()
            workspace.inbox.routeKey = nil
        }
        .task(id: category) { await feed.follow(category: category.filter) }
    }

    @ViewBuilder private func list(compact: Bool) -> some View {
        let requests = (category == .all || category == .question)
            ? workspace.host.snapshot?.modelRequests ?? [] : []
        let groups = category.groups(in: feed.rows, snapshot: workspace.host.snapshot)
        let indices = workspace.store.snapshot.map { GraphModel($0).orbitIndices } ?? [:]
        HStack {
            if workspace.inbox.routeKey != nil && feed.hasPage {
                Text(feed.hasEarlierPage ? "Load earlier requests to find this notice." : "This request has changed or closed.")
                    .foregroundStyle(.secondary)
            }
            if category == .all && feed.hasEarlierPage {
                let earlier = InboxCategory.earlier(in: feed.rows, counts: feed.counts)
                if !earlier.isEmpty {
                    Menu("Earlier items") {
                        ForEach(earlier) { destination in
                            Button(destination.title) { select(destination) }
                        }
                    }.fixedSize()
                }
            }
            Spacer()
            Picker("Inbox category", selection: Binding(get: { category }, set: { select($0) })) {
                ForEach(InboxCategory.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu).labelsHidden().frame(width: 120)
            .accessibilityIdentifier("orbit-inbox-category")
        }
        ScrollViewReader { proxy in
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(requests) { request in
                        ModelRequestButton(request: request, controller: workspace.chat)
                            .disabled(workspace.demo).padding(.bottom, 8)
                    }
                    if requests.isEmpty && groups.isEmpty && feed.hasPage {
                        Text(feed.hasEarlierPage ? "No inbox items on this page."
                             : category == .all ? "No activity yet." : "No \(category.title.lowercased()) yet.")
                            .foregroundStyle(.secondary).padding(.vertical, 24)
                            .accessibilityIdentifier("orbit-inbox-empty")
                    }
                    ForEach(groups, id: \.category) { group in
                        Text(group.category.title).font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                            .padding(.top, 18).padding(.bottom, 6)
                        ForEach(InboxBatch.group(group.rows)) { batch in
                            row(batch.latest, compact: compact, indices: indices)
                            if !batch.earlier.isEmpty {
                                let count = batch.earlier.count
                                DisclosureGroup(count == 1 ? "1 earlier update" : "\(count) earlier updates") {
                                    ForEach(batch.earlier) { row($0, compact: compact, indices: indices) }
                                }
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("orbit-inbox-earlier-\(batch.latest.id)")
                                .padding(.leading, 36).font(.callout)
                            }
                        }
                    }
                    if feed.hasEarlierPage {
                        Button("Load earlier activity") {
                            guard feed.hasMore else { return }
                            Task { await feed.loadMore() }
                        }
                        .buttonStyle(AstraButtonStyle())
                        .disabled(!workspace.host.hasLiveSnapshot || feed.problem != nil)
                        .accessibilityIdentifier("orbit-inbox-more")
                        .frame(maxWidth: .infinity).padding(.vertical, 20)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(category)
            .task(id: feed.rows.first?.id) {
                // Look past a bounded run of private activity (for example,
                // a large batch of assignments). Longer histories stay paged.
                for _ in 0..<2 {
                    guard !Task.isCancelled, feed.hasMore, !feed.isLoading,
                          category.groups(in: feed.rows, snapshot: workspace.host.snapshot).isEmpty else { break }
                    await feed.loadMore()
                }
            }
            .onAppear { if let lastRow { proxy.scrollTo(lastRow, anchor: .center) } }
        }
    }

    private func select(_ value: InboxCategory) {
        workspace.inbox.routeKey = nil
        lastRow = nil
        issue = nil
        category = value
    }

    private func row(_ event: NativeEvent, compact: Bool, indices: [String: Int]) -> some View {
        let key = event.origin.taskID == "main" ? GraphModel.rootID : PortfolioTask.key(for: event.origin)
        let available = workspace.host.hasLiveSnapshot && feed.problem == nil
        return InboxRow(event: event, source: event.source(in: workspace.host.snapshot)?.name ?? event.origin.taskID,
                        index: indices[key], compact: compact,
                        actionable: available && feed.displayedQuestion(for: event) != nil,
                        mayMark: available && !marking.contains(event.id),
                        open: { open(event) }, acknowledge: { mark(event, true) })
            .id(event.id)
    }

    private func followNotice() {
        guard workspace.inbox.routeKey != nil, feed.isCurrent,
              let event = workspace.inbox.destination(in: workspace) else { return }
        open(event)
    }

    private func leaveDetail() {
        feed.pin(nil)
        selection = nil
    }

    private func open(_ event: NativeEvent) {
        workspace.inbox.routeKey = nil
        issue = nil
        lastRow = event.id
        // A read receipt advances the cursor. Bind the original fact before
        // that write so the next page can revalidate it at any list depth.
        feed.pin(event)
        selection = InboxSelection(event: event, question: feed.displayedQuestion(for: event))
        if event.category == "result" && !event.read { mark(event, false, automatic: true) }
    }

    private func mark(_ event: NativeEvent, _ acknowledge: Bool, automatic: Bool = false) {
        guard feed.isCurrent, selection.map({ $0.current(in: feed) == event }) ?? feed.rows.contains(event) else {
            if !automatic { issue = "Activity is updating. Check this item and try again." }
            return
        }
        guard marking.insert(event.id).inserted else { return }
        issue = nil
        Task {
            defer { marking.remove(event.id) }
            // A cursor change can preempt an automatic read before dispatch.
            // Leave Mark read available. Do not queue a retry or report a
            // delivery failure for a receipt we never sent.
            if automatic, selection?.current(in: feed) != event { return }
            do {
                if acknowledge { try await feed.acknowledge(event) }
                else { try await feed.markRead(event) }
            } catch {
                issue = "The inbox change is unconfirmed. " + error.localizedDescription
            }
        }
    }
}

private struct InboxRow: View {
    let event: NativeEvent
    let source: String
    let index: Int?
    let compact, actionable, mayMark: Bool
    let open, acknowledge: () -> Void
    @State private var hovering = false

    private var verb: String {
        if actionable { return event.category == "question" ? "Answer" : "Review" }
        return event.category == "result" ? "Review" : "View"
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: open) {
                HStack(spacing: 14) {
                    if let index { OrbitAvatar(index: index, size: 28) }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(verbatim: source).fontWeight(.semibold).lineLimit(1)
                            Text(verbatim: event.inboxStatus).foregroundStyle(.secondary).lineLimit(1)
                            if actionable || (event.category == "result" && event.inboxPriority) {
                                Circle().frame(width: 5, height: 5).accessibilityLabel("Needs review")
                            }
                        }.font(.system(size: 13))
                        Text(verbatim: event.text).font(.system(size: 15)).lineLimit(compact ? 3 : 2)
                        if compact { timestamp }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if !compact { timestamp }
                    if event.category != "update" {
                        Text(verb).font(.system(size: 13)).frame(width: 72, height: 30)
                            .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 9))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).multilineTextAlignment(.leading)
            .accessibilityIdentifier("orbit-inbox-row-\(event.category)-\(event.id)")
            if event.category == "update" {
                if event.acknowledged {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
                        .accessibilityLabel("Acknowledged").frame(width: 32, height: 32)
                } else {
                    Button(action: acknowledge) {
                        Image(systemName: "checkmark.circle").frame(width: 32, height: 32)
                            .background(AstraStyle.hover, in: Circle())
                    }
                    .buttonStyle(.plain).disabled(!mayMark)
                    .accessibilityLabel("Acknowledge update from \(source)")
                    .accessibilityIdentifier("orbit-inbox-ack-\(event.id)").help("Acknowledge update")
                }
            }
        }
        .padding(.vertical, 10).padding(.horizontal, 6)
        .background(hovering ? AstraStyle.hover : .clear, in: RoundedRectangle(cornerRadius: 12))
        .onHover { hovering = $0 }
    }

    @ViewBuilder private var timestamp: some View {
        if let date = event.inboxDate {
            Text(date, format: .dateTime.hour().minute()).font(.caption)
                .foregroundStyle(.secondary).help(date.formatted())
        }
    }
}
