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
                symbol("circle-question-mark", count: counts.questions)
                symbol("shield-check", count: counts.approvals)
                symbol("circle-check", count: counts.results)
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
        AstraIcon(name, size: 16)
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
    var restoreStatusItem: () -> String = { "" }
    private struct ApprovedControl: Identifiable {
        let id = UUID()
        let action: ApplicationHandoff
    }
    @Environment(\.dismiss) private var dismiss
    @State private var category = InboxCategory.all
    @State private var search = ""
    @State private var backdrop: InboxBackdrop?
    @State private var restoring = false
    @State private var selection: InboxSelection?
    @State private var lastRow: String?
    @State private var modelReview: ModelReview?
    @State private var handoff: ApplicationHandoff?
    @State private var control: ApprovedControl?
    @FocusState private var focusedRow: String?
    @State private var issue: String?
    @State private var marking = Set<String>()

    private var feed: NativeEventFeed { workspace.host.events }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Inbox").font(.system(size: 18, weight: .semibold))
                Spacer()
                if feed.isLoading && !feed.hasPage { ProgressView().controlSize(.small) }
                AstraIconButton("Close Inbox", icon: "x") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(selection != nil || modelReview != nil || control != nil)
                    .accessibilityIdentifier("orbit-inbox-close")
            }
            .padding(.horizontal, 24).frame(height: 64)
            Divider()
            GeometryReader { proxy in
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = workspace.host.problem ?? feed.problem {
                        HStack {
                            Text(verbatim: problem.message).foregroundStyle(.secondary).textSelection(.enabled)
                            AstraIconButton("Retry", icon: "retry") {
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
                    list(compact: proxy.size.width < 620)
                }
                .padding(.horizontal, max(14, min(54, (proxy.size.width - 540) / 5)))
                .padding(.vertical, 18)
                .frame(maxWidth: 1040, maxHeight: .infinity, alignment: .topLeading)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .accessibilityElement(children: .contain).accessibilityIdentifier("orbit-inbox")
        .sheet(item: $selection, onDismiss: finishDetail) { selected in
            detail(selected)
        }
        .modelRequestSheet(decisions: workspace.chat.modelDecisions, selection: $modelReview, onDismiss: finishDetail)
        .onChange(of: modelReview?.request.id) { _, key in
            if let key {
                lastRow = "model-" + key
                backdrop = InboxBackdrop(workspace: workspace)
            }
        }
        .sheet(item: $control) { approved in
            RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem,
                         section: .preferences, approvedAction: approved.action)
        }
        .onChange(of: workspace.inbox.routeKey, initial: true) { _, route in
            guard let route, let destination = InboxCategory(route: route) else { return }
            guard selection == nil, modelReview == nil else { return }
            category = destination
            if destination == .result || route.hasSuffix(":") { workspace.inbox.routeKey = nil }
            else { followNotice() }
        }
        .onChange(of: feed.rows) { _, _ in followNotice() }
        .onChange(of: feed.isCurrent) { _, current in
            if current { followNotice() }
            restoreList()
        }
        .onChange(of: feed.problem) { _, problem in
            if problem != nil { restoreList() }
        }
        .task(id: restoring) {
            guard restoring, let backdrop else { return }
            defer { restoring = false }
            while !Task.isCancelled, feed.hasMore, feed.rows.count < backdrop.rows.count {
                await feed.loadMore()
            }
            if !Task.isCancelled { restoreList() }
        }
        .onDisappear {
            feed.pin(nil)
            workspace.inbox.routeKey = nil
        }
        .task(id: category) { await feed.follow(category: category.filter) }
    }

    private func projection(_ retained: InboxBackdrop?) -> InboxListProjection {
        let snapshot = workspace.host.snapshot
        return InboxListProjection(category: category, search: search, rows: retained?.rows ?? feed.rows,
                                   requests: retained?.requests ?? snapshot?.modelRequests ?? [], snapshot: snapshot)
    }

    @ViewBuilder private func list(compact: Bool) -> some View {
        let content = projection(backdrop?.matches(workspace.host.snapshot) == true ? backdrop : nil)
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let requests = content.requests
        let groups = content.groups
        let indices = workspace.store.snapshot.map { GraphModel($0).orbitIndices } ?? [:]
        HStack {
            if workspace.inbox.routeKey != nil && feed.hasPage {
                Text(feed.hasEarlierPage ? "Load earlier requests to find this notice." : "This request has changed or closed.")
                    .foregroundStyle(.secondary)
            }
            if workspace.inbox.routeKey == nil {
                TaskSearchField(prompt: "Search loaded items", text: $search, id: "orbit-inbox-search")
                    .frame(maxWidth: 300)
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
            .focused($focusedRow, equals: "inbox-category")
            .accessibilityIdentifier("orbit-inbox-category")
        }
        Group {
            AstraScrollView(gutter: .reserved) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(requests) { request in
                        ModelRequestButton(request: request, controller: workspace.chat)
                            .disabled(workspace.demo).padding(.bottom, 8)
                            .focused($focusedRow, equals: "model-" + request.id)
                    }
                    if requests.isEmpty && groups.isEmpty && feed.hasPage {
                        Text(!query.isEmpty ? "No matches in loaded items."
                             : feed.hasEarlierPage ? "No inbox items on this page."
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
            .disabled(restoring)
            .task(id: feed.rows.first?.id) {
                // Look past a bounded run of private activity (for example,
                // a large batch of assignments). Longer histories stay paged.
                for _ in 0..<2 {
                    guard !Task.isCancelled, backdrop == nil, feed.hasMore, !feed.isLoading,
                          category.groups(in: feed.rows, snapshot: workspace.host.snapshot).isEmpty else { break }
                    await feed.loadMore()
                }
            }
        }
    }

    private func select(_ value: InboxCategory) {
        workspace.inbox.routeKey = nil
        lastRow = nil
        backdrop = nil
        restoring = false
        issue = nil
        category = value
    }

    private func row(_ event: NativeEvent, compact: Bool, indices: [String: Int]) -> some View {
        let key = event.origin.taskID == "main" ? GraphModel.rootID : PortfolioTask.key(for: event.origin)
        let available = workspace.host.hasLiveSnapshot && feed.problem == nil
        let source = event.source(in: workspace.host.snapshot)
        return InboxRow(event: event, source: event.applicationAction?.actor ?? source?.name ?? event.origin.taskID,
                        preview: CodexPermissionReview(event, provider: source?.provider)?.preview ?? event.text,
                        index: indices[key], compact: compact,
                        actionable: available && (feed.displayedQuestion(for: event) != nil
                            || (event.applicationAction != nil && event.status == "pending")),
                        mayMark: available, marking: marking.contains(event.id),
                        open: { open(event) }, acknowledge: { mark(event, true) }, focused: $focusedRow)
            .id(event.id)
    }

    private func followNotice() {
        guard let key = workspace.inbox.routeKey, selection == nil, modelReview == nil,
              feed.isCurrent, let destination = InboxCategory(route: key), destination == category else { return }
        if let request = workspace.host.snapshot?.modelRequests.first(where: { WorkspaceNotice.model($0).inboxRoute == key }),
           !workspace.demo, let review = ModelReview(request, in: workspace.host.snapshot) {
            workspace.inbox.routeKey = nil
            modelReview = review
        } else if let event = workspace.inbox.destination(in: workspace) {
            open(event)
        }
    }

    private func detail(_ selected: InboxSelection) -> some View {
        let viewport = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1024, height: 672)
        let scale = workspace.zoom.scale
        return VStack(spacing: 0) {
            HStack {
                Text(selected.event.detailTitle).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                AstraIconButton("Close details", icon: "x") { selection = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("orbit-inbox-detail-close")
            }
            .frame(height: 54)
            Divider()
            if let issue { Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled) }
            OrbitInboxDetail(workspace: workspace, selection: selected, busy: marking.contains(selected.event.id),
                             mark: { mark($0, $1) }, resolved: { action in
                guard selection?.id == selected.id else { return }
                handoff = action
                selection = nil
            })
        }
        .padding(.horizontal, 22).padding(.bottom, 12)
        .frame(width: min(680, viewport.width * 0.85 / scale), height: min(590, viewport.height * 0.82 / scale))
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .workspaceScale(scale)
        .accessibilityElement(children: .contain).accessibilityIdentifier("orbit-inbox-detail")
    }

    // A reprojected head is capped at 100 rows. Restore only the pages
    // already reached, after closing the detail, against the current cursor.
    private func restoreList() {
        guard let backdrop, selection == nil, modelReview == nil else { return }
        if backdrop.matches(workspace.host.snapshot), feed.problem == nil {
            guard !feed.isLoading else { return }
            if feed.hasMore, feed.rows.count < backdrop.rows.count {
                restoring = true
                return
            }
        }
        self.backdrop = nil
        focusedRow = projection(nil).focus(after: lastRow, previous: projection(backdrop)) ?? "inbox-category"
    }

    private func finishDetail() {
        feed.pin(nil)
        restoreList()
        if let action = handoff {
            handoff = nil
            switch action {
            case .recenter: workspace.recenter()
            case .session(let target): _ = workspace.showAgent(target)
            default: control = ApprovedControl(action: action)
            }
        }
        if let key = workspace.inbox.routeKey, let destination = InboxCategory(route: key) {
            category = destination
            if destination == .result || key.hasSuffix(":") { workspace.inbox.routeKey = nil }
            else { followNotice() }
        }
    }

    private func open(_ event: NativeEvent) {
        workspace.inbox.routeKey = nil
        issue = nil
        lastRow = event.id
        backdrop = InboxBackdrop(workspace: workspace)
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

/// A display-only copy keeps the underlying scroll view, row identities
/// and disclosures mounted. It never authorizes a command.
private struct InboxBackdrop {
    let home, owner: String
    let rows: [NativeEvent]
    let requests: [NativeModelRequest]

    @MainActor init?(workspace: Workspace) {
        guard let snapshot = workspace.host.snapshot else { return nil }
        home = snapshot.homeID
        owner = snapshot.ownerID
        rows = workspace.host.events.rows
        requests = snapshot.modelRequests
    }

    func matches(_ snapshot: NativeHostSnapshot?) -> Bool {
        home == snapshot?.homeID && owner == snapshot?.ownerID
    }
}

private struct InboxRow: View {
    let event: NativeEvent
    let source: String
    let preview: String
    let index: Int?
    let compact, actionable, mayMark, marking: Bool
    let open, acknowledge: () -> Void
    let focused: FocusState<String?>.Binding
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
                        Text(verbatim: preview).font(.system(size: 15)).lineLimit(compact ? 3 : 2)
                        if compact { timestamp }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if !compact { timestamp }
                    if actionable {
                        Text(verb).font(.system(size: 13)).frame(width: 72, height: 30)
                            .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 9))
                    } else if event.category != "update" {
                        AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted)
                            .frame(width: 28)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).multilineTextAlignment(.leading)
            .focused(focused, equals: event.id)
            .help("\(verb) · \(source)")
            .accessibilityHint(verb)
            .accessibilityIdentifier("orbit-inbox-row-\(event.category)-\(event.id)")
            if event.category == "update" {
                if marking {
                    ProgressView().controlSize(.small).frame(width: 28, height: 28)
                } else if event.acknowledged {
                    AstraIcon("check").foregroundStyle(.secondary).frame(width: 28, height: 28)
                } else {
                    AstraIconButton("Acknowledge update from \(source)", icon: "circle-check", action: acknowledge)
                        .disabled(!mayMark)
                        .accessibilityIdentifier("orbit-inbox-ack-\(event.id)")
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
