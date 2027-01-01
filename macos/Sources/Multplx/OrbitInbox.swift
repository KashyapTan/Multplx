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
    var body: some View {
        let counts = workspace.activityCounts
        let summary = workspace.host.hasLiveSnapshot ? counts.inboxSummary : "Reconnect to check activity"
        HStack(spacing: 2) {
            shortcut(.question, icon: "circle-question-mark", count: counts.questions, summary: summary,
                     id: "orbit-inbox-questions")
            shortcut(.permission, icon: "shield-check", count: counts.approvals, summary: summary,
                     id: "orbit-inbox-approvals")
            shortcut(.all, icon: "circle-check", count: counts.results, summary: summary,
                     id: "orbit-inbox-button")
        }
        .padding(.horizontal, 7).frame(height: 32)
        .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AstraStyle.line).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-inbox-shortcuts")
    }

    private func shortcut(_ category: InboxCategory, icon: String, count: Int, summary: String, id: String) -> some View {
        Button {
            workspace.inbox.routeKey = category.filter.map { "inbox-" + $0 + ":" }
            workspace.showInbox()
        } label: {
            AstraIcon(icon, size: 16)
                .frame(width: 31, height: 26)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Circle().fill(AstraStyle.text).frame(width: 5, height: 5)
                            .overlay(Circle().stroke(AstraStyle.base, lineWidth: 1))
                            .offset(x: -2, y: 1)
                    }
                }
                .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false)
        .accessibilityLabel(Text(verbatim: category == .all ? "Inbox" : category.title))
        .accessibilityValue(Text(verbatim: summary))
        .help(Text(verbatim: category.title + " · " + summary))
        .accessibilityIdentifier(id)
    }
}

struct OrbitInbox: View {
    let workspace: Workspace
    var maximumHeight: CGFloat = .infinity
    @Environment(\.dismiss) private var dismiss
    @State private var category = InboxCategory.all
    @State private var search = ""
    @State private var backdrop: InboxBackdrop?
    @State private var restoring = false
    @State private var earlier: NativeEventFeed.EarlierActivity?
    @State private var earlierFailed = false
    @State private var selection: InboxSelection?
    @State private var lastRow: String?
    @State private var modelReview: ModelReview?
    @State private var secretReview: SecretUseDecision?
    @State private var headerHeight: CGFloat = 65
    @State private var listHeight: CGFloat = 120
    @State private var returning: InboxSettingsReturn?
    @FocusState private var focusedRow: String?
    @State private var issue: String?
    @State private var marking = Set<String>()

    private var feed: NativeEventFeed { workspace.host.events }

    private var childOpen: Bool { modelReview != nil || secretReview != nil }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                Divider()
                messages
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                headerHeight = height
            }
            list
        }
        // Both NSHostingView and attached sheets can keep the first scroll
        // proposal after a read. Always require the measured height, bounded
        // by the window when one is supplied. Only the list scrolls.
        .frame(height: min(maximumHeight, headerHeight + listHeight))
        .font(.astra(.body))
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .accessibilityElement(children: .contain).accessibilityIdentifier("orbit-inbox")
        .astraModalClose(disabled: childOpen)
        .onChange(of: InboxScope(workspace.host.snapshot)) { old, _ in
            guard old != nil else { return }
            select(.all)
            search = ""
            modelReview = nil
            secretReview = nil
        }
        .sheet(item: $secretReview, onDismiss: finishDetail) { decision in
            SecretUseSheet(decision: decision, threadTitle: decision.ticket.threadTitle(in: workspace.store.snapshot))
        }
        .modelRequestSheet(decisions: workspace.chat.modelDecisions, selection: $modelReview, onDismiss: finishDetail)
        .onChange(of: modelReview?.request.id) { _, key in
            if let key {
                selection = nil
                feed.pin(nil)
                lastRow = "model-" + key
                backdrop = InboxBackdrop(workspace: workspace, lazy: projection().usesLazyRows)
            }
        }
        .onAppear {
            guard let saved = workspace.inbox.takeSettingsReturn(in: workspace) else { return }
            category = saved.category
            search = saved.search
            returning = saved
            restoreList()
        }
        .onChange(of: workspace.inbox.routeKey, initial: true) { _, route in
            guard let route, let destination = InboxCategory(route: route) else { return }
            guard !childOpen else { return }
            returning = nil
            if selection != nil { collapse() }
            search = ""
            category = destination
            if destination == .result || route.hasSuffix(":") { workspace.inbox.routeKey = nil }
            else { followNotice() }
        }
        .onChange(of: feed.rows) { _, _ in
            if let selected = selection, feed.isCurrent, selected.displayed(in: feed) == nil {
                collapse()
            }
            followNotice()
        }
        .onChange(of: feed.isCurrent) { _, current in
            if current { followNotice() }
            restoreList()
        }
        .onChange(of: feed.problem) { _, problem in
            if problem != nil { restoreList() }
        }
        .task(id: restoring) {
            guard restoring, let depth = returning?.depth ?? backdrop?.rows.count else { return }
            defer { restoring = false }
            while !Task.isCancelled, feed.hasMore, feed.rows.count < depth {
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

    private var header: some View {
        HStack(spacing: 12) {
            Text("Inbox").font(.astra(.title3, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            AstraRefreshIndicator(refreshing: feed.isLoading && !feed.hasPage, label: "Checking activity…")
            TaskSearchField(prompt: "Search Inbox", text: Binding(get: { search }, set: { value in
                // The field can write back its existing value on focus changes.
                // Never unmount the reply editor as it receives the click.
                guard value != search else { return }
                search = value
                let query = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if let row = selection?.displayed(in: feed),
                   query.isEmpty || row.matches(query, in: workspace.host.snapshot) { return }
                // Filtering out the pin must leave keyboard focus in Search.
                select(category)
            }), id: "orbit-inbox-search")
            .frame(maxWidth: 200)
            AstraPicker("Inbox category", selection: Binding(get: { category }, set: { select($0) }),
                        options: InboxCategory.allCases.map {
                            AstraChoice($0, $0.title, id: "inbox-filter-" + $0.rawValue)
                        })
            .fixedSize().frame(minWidth: 112)
            .focused($focusedRow, equals: "inbox-category")
            .accessibilityIdentifier("orbit-inbox-category")
            AstraIconButton("Close Inbox", icon: "x") { dismiss() }
                .keyboardShortcut(.cancelAction).disabled(childOpen)
                .accessibilityIdentifier("orbit-inbox-close")
        }
        .padding(.horizontal, 20).frame(minHeight: 64)
    }

    @ViewBuilder private var messages: some View {
        if let problem = workspace.host.problem ?? feed.problem {
            HStack {
                Text(verbatim: problem.message).textSelection(.enabled)
                AstraIconButton("Retry", icon: "retry") {
                    Task {
                        if !workspace.host.isReady { await workspace.host.refresh() }
                        await feed.refresh(category: category.filter)
                    }
                }
            }.padding(12)
        } else if let issue {
            Text(verbatim: issue).textSelection(.enabled).foregroundStyle(.orange).padding(12)
        } else if workspace.inbox.routeKey != nil && feed.hasPage {
            Text(feed.hasEarlierPage ? "Load earlier requests to find this notice." : "This request has changed or closed.")
                .foregroundStyle(.secondary).padding(12)
        }
    }

    private func projection(_ retained: InboxBackdrop? = nil) -> InboxListProjection {
        let snapshot = workspace.host.snapshot
        var rows = retained?.rows ?? feed.rows
        // Refresh caps the head at 100. A reviewed item may be much older.
        // Show its freshly projected pin once, in chronological position.
        if retained == nil, let pin = selection?.displayed(in: feed),
           !rows.contains(where: { $0.id == pin.id }) {
            rows.append(pin)
        }
        return InboxListProjection(category: category, search: search, rows: rows,
                                   requests: retained?.requests ?? snapshot?.modelRequests ?? [], snapshot: snapshot,
                                   secrets: retained?.secrets ?? workspace.inbox.secrets.pending,
                                   outcomes: workspace.inbox.secrets.recent(in: workspace.host))
    }

    // A short feed sizes the sheet to its contents. Measure all its rows,
    // including controls inserted below an already visible request. A lazy
    // stack's initial height estimate can otherwise clip those controls.
    // Keep the stack stable while reviewing a proposal or editing a reply.
    @ViewBuilder private func rows<Content: View>(_ projection: InboxListProjection,
                                                 @ViewBuilder content: () -> Content) -> some View {
        if backdrop?.lazy ?? projection.usesLazyRows {
            LazyVStack(alignment: .leading, spacing: 0, content: content)
        } else {
            VStack(alignment: .leading, spacing: 0, content: content)
        }
    }

    private var list: some View {
        let content = projection()
        let indices = workspace.store.snapshot.map { GraphModel($0).orbitIndices } ?? [:]
        return ScrollViewReader { reader in
            AstraScrollView(gutter: .padded(trailing: 12)) {
                rows(content) {
                    if content.entries.isEmpty { emptyState }
                    ForEach(content.entries) { item in
                        switch item {
                        case .event(let event):
                            row(event, indices: indices)
                        case .automatic(let receipt):
                            SecretUseResultRow(receipt: receipt)
                        case .secret(let ticket):
                            let deferred = workspace.inbox.secrets.deferred(ticket)
                            SecretUseRow(ticket: ticket, runIfAllowed: deferred,
                                         threadTitle: ticket.threadTitle(in: workspace.store.snapshot)) {
                                Task {
                                    guard !childOpen, let decision = await workspace.inbox.secrets.open(
                                        ticket, runIfAllowed: deferred), !childOpen else { return }
                                    selection = nil
                                    feed.pin(nil)
                                    lastRow = item.id
                                    backdrop = InboxBackdrop(workspace: workspace, lazy: content.usesLazyRows)
                                    secretReview = decision
                                }
                            }
                            .disabled(!workspace.host.isReady)
                            .padding(.vertical, 8).focused($focusedRow, equals: item.id)
                        case .model(let request):
                            ModelRequestButton(request: request, controller: workspace.chat, inbox: true)
                                .disabled(workspace.demo).padding(.vertical, 8)
                                .focused($focusedRow, equals: item.id)
                        }
                    }
                    if feed.hasEarlierPage {
                        let request = feed.earlierActivity(category: category.filter)
                        if earlierFailed && feed.problem == nil {
                            Text("Couldn’t load earlier activity. Try again.").foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).accessibilityIdentifier("orbit-inbox-more-error")
                        }
                        Button("Load earlier activity") {
                            guard earlier == nil else { return }
                            earlierFailed = false
                            earlier = request
                        }
                        .buttonStyle(AstraButtonStyle()).disabled(request == nil)
                        .accessibilityIdentifier("orbit-inbox-more")
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                    listHeight = max(90, min(680, height))
                }
            }
            .frame(idealHeight: listHeight, maxHeight: listHeight)
            .onChange(of: selection?.event.id) { _, id in
                if let id { reader.scrollTo(id) }
            }
            .disabled(restoring)
            .task(id: earlier) {
                guard let request = earlier else { return }
                let anchor = content.entries.last?.id
                let succeeded = await feed.loadEarlierActivity(request)
                guard !Task.isCancelled, earlier == request else { return }
                earlier = nil
                earlierFailed = !succeeded
                if succeeded, let anchor, request.needsScrollRestore(at: workspace.host.snapshot?.cursor) {
                    reader.scrollTo(anchor, anchor: .bottom)
                }
            }
            .task(id: feed.rows.first?.id) {
                // Look past a bounded run of private activity (for example,
                // a large batch of assignments). Longer histories stay paged.
                for _ in 0..<2 {
                    guard !Task.isCancelled, backdrop == nil, feed.hasMore, !feed.isLoading,
                          projection().entries.isEmpty, search.isEmpty else { break }
                    await feed.loadMore()
                }
            }
        }
    }

    private var emptyState: some View {
        let searching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Text(!feed.hasPage ? "Waiting for the workspace…"
                    : searching ? "No matches in loaded items."
                    : feed.hasEarlierPage ? "No inbox items on this page."
                    : category == .all ? "No activity yet." : "No \(category.title.lowercased()) yet.")
            .foregroundStyle(AstraStyle.muted).padding(.vertical, 30)
            .frame(maxWidth: .infinity).accessibilityIdentifier("orbit-inbox-empty")
    }

    private func select(_ value: InboxCategory) {
        earlier = nil
        earlierFailed = false
        workspace.inbox.routeKey = nil
        selection = nil
        feed.pin(nil)
        lastRow = nil
        returning = nil
        backdrop = nil
        restoring = false
        issue = nil
        category = value
    }

    private func row(_ event: NativeEvent, indices: [String: Int]) -> some View {
        let sender = event.chatTarget(in: workspace.host.snapshot) ?? event.origin
        let key = sender.taskID == "main" ? GraphModel.rootID : PortfolioTask.key(for: sender)
        let source = event.source(in: workspace.host.snapshot)
        let selected = selection.flatMap { $0.matches(event) ? $0 : nil }
        return InboxRow(event: event, source: event.applicationAction?.actor ?? source?.name ?? event.origin.taskID,
                        preview: CodexPermissionReview(event, provider: source?.provider)?.preview ?? event.message(expanded: false),
                        index: indices[key], expanded: selected != nil, focused: $focusedRow,
                        open: { if selected == nil { open(event) } else { collapse() } }) {
            if let selected {
                OrbitInboxDetail(workspace: workspace, selection: selected, busy: marking.contains(event.id),
                                 mark: { mark($0, $1) }, resolved: { action in
                    guard selection?.id == selected.id, let action else { return }
                    switch action {
                    case .recenter: workspace.recenter()
                    case .session(let target): _ = workspace.showAgent(target)
                    default:
                        if workspace.sheet?.isSettings == true {
                            dismiss()
                        } else {
                            guard workspace.sheet?.id == WorkspaceSheet.activity.id else { return }
                            workspace.inbox.rememberSettingsReturn(event, category: category, search: search,
                                                                   depth: backdrop?.rows.count ?? feed.rows.count,
                                                                   in: workspace)
                        }
                        workspace.showApprovedSettings(action)
                    }
                })
            }
        }
    }

    private func collapse() {
        selection = nil
        feed.pin(nil)
        issue = nil
        restoreList()
    }

    private func followNotice() {
        guard let key = workspace.inbox.routeKey, selection == nil, !childOpen,
              feed.isCurrent, let destination = InboxCategory(route: key), destination == category else { return }
        if let request = workspace.host.snapshot?.modelRequests.first(where: { WorkspaceNotice.model($0).inboxRoute == key }),
           !workspace.demo, let review = ModelReview(request, in: workspace.host.snapshot) {
            workspace.inbox.routeKey = nil
            modelReview = review
        } else if let event = workspace.inbox.destination(in: workspace) {
            open(event)
        }
    }

    // A reprojected head is capped at 100 rows. Restore only the pages
    // already reached, after closing the detail, against the current cursor.
    private func restoreList() {
        guard selection == nil, !childOpen else { return }
        if let returning {
            guard feed.isCurrent else { return }
            if feed.hasMore && feed.rows.count < returning.depth {
                restoring = true
                return
            }
            self.returning = nil
            if let item = feed.rows.first(where: returning.matches) {
                open(item)
                focusedRow = item.id
            }
            return
        }
        guard let backdrop else { return }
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
        if let key = workspace.inbox.routeKey, let destination = InboxCategory(route: key) {
            category = destination
            if destination == .result || key.hasSuffix(":") { workspace.inbox.routeKey = nil }
            else { followNotice() }
        }
    }

    private func open(_ event: NativeEvent) {
        returning = nil
        workspace.inbox.routeKey = nil
        issue = nil
        lastRow = event.id
        if backdrop == nil { backdrop = InboxBackdrop(workspace: workspace, lazy: projection().usesLazyRows) }
        // A read receipt advances the cursor. Bind the original fact before
        // that write so the next page can revalidate it at any list depth.
        feed.pin(event)
        selection = InboxSelection(event: event, question: feed.displayedQuestion(for: event))
        if event.category == "result" && !event.read { mark(event, false, automatic: true) }
    }

    private func mark(_ event: NativeEvent, _ acknowledge: Bool, automatic: Bool = false) {
        guard let reviewed = selection, reviewed.matches(event),
              marking.insert(event.id).inserted else { return }
        issue = nil
        Task {
            defer { marking.remove(event.id) }
            guard await feed.readyPage(for: event), selection?.id == reviewed.id,
                  reviewed.current(in: feed) == event else {
                if !automatic && selection?.id == reviewed.id {
                    issue = "Activity is updating. Check this item and try again."
                }
                return
            }
            do {
                if acknowledge { try await feed.acknowledge(event) }
                else { try await feed.markRead(event) }
            } catch {
                if selection?.id == reviewed.id {
                    issue = "The inbox change is unconfirmed. " + error.localizedDescription
                }
            }
        }
    }
}

/// Restore the previous scroll depth and keyboard focus after collapsing
/// a deep pin. Saved rows never authorize a command.
private struct InboxBackdrop {
    let scope: InboxScope
    let rows: [NativeEvent]
    let requests: [NativeModelRequest]
    let secrets: [SecretUseTicket]
    let lazy: Bool

    @MainActor init?(workspace: Workspace, lazy: Bool) {
        guard let snapshot = workspace.host.snapshot, let current = InboxScope(snapshot) else { return nil }
        scope = current
        self.lazy = lazy
        rows = workspace.host.events.rows
        requests = snapshot.modelRequests
        secrets = workspace.inbox.secrets.pending
    }

    func matches(_ snapshot: NativeHostSnapshot?) -> Bool {
        scope == InboxScope(snapshot)
    }
}

private extension InboxListProjection {
    /// The host returns at most 100 events in a refreshed head page.
    var usesLazyRows: Bool { entries.count > 100 }
}

private struct InboxRow<Detail: View>: View {
    let event: NativeEvent
    let source: String
    let preview: String
    let index: Int?
    let expanded: Bool
    let focused: FocusState<String?>.Binding
    let open: () -> Void
    @ViewBuilder let detail: () -> Detail

    private var label: String {
        [source, preview, event.inboxLabel, event.inboxDate?.formatted()].compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                HStack(alignment: .top, spacing: 14) {
                    Group {
                        if let index { OrbitAvatar(index: index, size: 24) }
                        else { AstraAvatar(role: "worker", id: event.origin.conversationID, size: 24) }
                    }
                    .frame(width: 34, height: 34)
                    .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AstraStyle.line))
                    .frame(height: expanded ? 22 : 34, alignment: .top)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: source).font(.astra(.body, weight: .semibold)).lineLimit(expanded ? nil : 1)
                        if !expanded {
                            Text(verbatim: preview).font(.astra(.body)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                            InboxTime(event: event)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: event.inboxGlyph)
                        .font(.system(size: 16)).foregroundStyle(AstraStyle.muted)
                        .frame(width: 26, height: 22).help(event.inboxLabel)
                        .accessibilityLabel(Text(verbatim: event.inboxLabel))
                }
                .padding(.top, 14).padding(.bottom, expanded ? 0 : 14)
                .contentShape(Rectangle())
            }
            .astraButtonStyle(.plain).multilineTextAlignment(.leading)
            .focused(focused, equals: event.id)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Collapse details" : "Show details")
            .accessibilityIdentifier("orbit-inbox-row-\(event.category)-\(event.id)")
            if expanded {
                detail().padding(.leading, 48).padding(.bottom, 14)
            }
        }
        .padding(.horizontal, 14)
        .background(expanded ? AstraStyle.card : .clear,
                    in: RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .bottom) { if !expanded { Divider() } }
    }
}
