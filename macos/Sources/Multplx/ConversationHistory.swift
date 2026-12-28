import SwiftUI

struct NewSessionView: View {
    let workspace: Workspace

    var body: some View { SessionPanel(workspace: workspace, creating: true) }
}

struct ConversationHistory: View {
    let workspace: Workspace

    var body: some View { SessionPanel(workspace: workspace, creating: false) }

    /// Updating a pending count must not move a button under the pointer.
    /// Freeze the opening order, but always show current titles and counts.
    static func sessions(_ snapshot: NativeHostSnapshot?, order: [String], search: String,
                         pages: WorkspaceSessionPages = WorkspaceSessionPages()) -> [NativeWorkspaceSession] {
        guard let snapshot, let current = snapshot.workspaceSessionID, snapshot.validSessionDirectory else { return [] }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let byID = Dictionary(uniqueKeysWithValues: snapshot.workspaceSessions.map { ($0.id, $0) })
        let known = Set(order)
        let added = snapshot.workspaceSessions.filter { $0.id != current && !known.contains($0.id) }
        var rows = [byID[current]].compactMap { $0 }
        rows += order.filter { $0 != current }.compactMap { byID[$0] }
        rows += added
        rows += pages.older(in: snapshot)
        return rows.filter { term.isEmpty || $0.label.localizedCaseInsensitiveContains(term) }
    }
}

private struct SessionPanel: View {
    let workspace: Workspace
    let creating: Bool
    @State private var busy = false
    @State private var problem: String?
    @State private var search = ""
    @State private var order = [String]()
    @State private var pages = WorkspaceSessionPages()
    @State private var loadingEarlier = false

    private var host: NativeHostStore { workspace.host }
    private var warning: String? {
        if let problem { return problem }
        if !host.hasLiveSnapshot { return "Reconnect to check activity and change sessions." }
        if creating && host.snapshot?.workspaceSessionID == nil {
            return "Update the workspace service to start a separate session."
        }
        return nil
    }

    var body: some View {
        let snapshot = host.snapshot
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(creating ? "New session" : "Chat history")
                    .font(.astra(.title2, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(creating ? "workspace-session-new" : "workspace-session-history")
                Spacer(minLength: 0)
                AstraRefreshIndicator(refreshing: busy || loadingEarlier, label: "Checking sessions")
                AstraIconButton("Close", icon: "x", action: close)
                    .background(AstraStyle.hover, in: Circle())
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("workspace-session-close")
            }
            .disabled(busy)
            .padding(.leading, 22).padding(.trailing, 16).padding(.vertical, 14)
            Divider()
            if creating {
                Text("Start with an empty graph and a fresh orchestrator chat. Earlier work keeps running. Return to it anytime in Chat history.")
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 22).padding(.vertical, 18)
            } else if let snapshot, snapshot.workspaceSessionID == nil {
                Text("Update the workspace service to see saved sessions.")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(AstraStyle.muted)
                    .padding(22)
                    .accessibilityIdentifier("workspace-session-update")
            } else {
                directory(snapshot)
            }
            if let warning {
                HStack {
                    Text(verbatim: warning).font(.astra(.callout)).lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true).help(warning)
                        .accessibilityIdentifier("workspace-session-error")
                    Spacer(minLength: 8)
                    Button("Refresh") { refresh() }.disabled(busy)
                }
                .padding(.horizontal, 22).padding(.bottom, 16)
            }
            if creating {
                HStack {
                    Spacer()
                    Button("Cancel", action: close).buttonStyle(AstraButtonStyle())
                    Button("Start new session") { change(from: snapshot) }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .disabled(!host.hasLiveSnapshot || snapshot?.workspaceSessionID == nil)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("workspace-session-create")
                }
                .disabled(busy)
                .padding(.horizontal, 22).padding(.bottom, 18)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.astra(.body))
        .astraPanel()
        .interactiveDismissDisabled(busy)
        .astraModalClose(disabled: busy, close: close)
    }

    @ViewBuilder private func directory(_ snapshot: NativeHostSnapshot?) -> some View {
        let rows = ConversationHistory.sessions(snapshot, order: order, search: search, pages: pages)
        let paged = snapshot?.workspaceSessionsBefore != nil
        let scrollable = paged || (snapshot?.workspaceSessions.count ?? 0) > 5
        let more = snapshot.map { pages.hasMore(in: $0) } ?? false
        if scrollable {
            TaskSearchField(prompt: more ? "Find a loaded session" : "Find a session",
                            text: $search, id: "history-session-search")
                .padding(.horizontal, 16).padding(.top, 12)
        }
        Group {
            if rows.isEmpty {
                Text(search.isEmpty ? "No sessions available" : "No matching sessions")
                    .foregroundStyle(AstraStyle.muted).padding(22)
            } else if scrollable {
                AstraScrollView(gutter: .reserved) {
                    LazyVStack(spacing: 0) { sessionRows(rows, snapshot: snapshot) }
                }
                .frame(minHeight: 106, idealHeight: 280, maxHeight: 280)
            } else {
                VStack(spacing: 0) { sessionRows(rows, snapshot: snapshot) }
            }
        }
        .padding(9)
        .disabled(busy)
        .onAppear {
            if order.isEmpty { order = ConversationHistory.sessions(snapshot, order: [], search: "").map(\.id) }
        }
        if let snapshot, paged {
            HStack {
                if more {
                    Button("Load earlier sessions") { readPages(snapshot, refresh: false) }
                        .accessibilityIdentifier("history-earlier")
                }
                Spacer()
                AstraIconButton("Refresh session history", icon: "refresh") { readPages(snapshot, refresh: true) }
            }
            .padding(.horizontal, 20).padding(.bottom, 12)
            .disabled(busy || loadingEarlier || !host.hasLiveSnapshot)
            .onChange(of: [snapshot.workspaceBackgroundActiveCount, snapshot.workspaceBackgroundPendingCount]) {
                if !pages.older(in: snapshot).isEmpty { readPages(snapshot, refresh: true) }
            }
        }
    }

    private func readPages(_ snapshot: NativeHostSnapshot, refresh: Bool) {
        guard !busy, !loadingEarlier else { return }
        loadingEarlier = true
        problem = nil
        Task {
            defer { loadingEarlier = false }
            do {
                if refresh {
                    await host.refresh()
                    var replacement = WorkspaceSessionPages()
                    for _ in 0..<pages.loadedCount {
                        guard replacement.hasMore(in: snapshot) else { break }
                        replacement = try await replacement.loadingEarlier(host: host, reviewed: snapshot)
                    }
                    pages = replacement
                } else {
                    pages = try await pages.loadingEarlier(host: host, reviewed: snapshot)
                }
            } catch {
                if !busy { problem = error.localizedDescription }
            }
        }
    }

    private func sessionRows(_ rows: [NativeWorkspaceSession], snapshot: NativeHostSnapshot?) -> some View {
        ForEach(rows) { session in
            let current = session.id == snapshot?.workspaceSessionID
            SessionRow(session: session, current: current, live: host.hasLiveSnapshot) {
                if current { close() }
                else { change(from: snapshot, selecting: session.id) }
            }
            .disabled(!current && !host.hasLiveSnapshot)
        }
    }

    private func close() {
        guard !busy else { return }
        workspace.cancelSessionPanel()
    }

    private func refresh() {
        guard !busy else { return }
        busy = true
        Task {
            await host.refresh()
            busy = false
            problem = nil
        }
    }

    private func change(from reviewed: NativeHostSnapshot?, selecting destination: String? = nil) {
        guard !busy else { return }
        guard let intent = WorkspaceSessionIntent(from: reviewed, selecting: destination, pages: pages) else {
            problem = NativeHostError.stale.message
            return
        }
        busy = true
        problem = nil
        let sourceSheet = workspace.sheet?.id
        // A successful switch discards the old selection and its editor.
        // Carry only the presentation preference across the host request.
        let openChat = creating && workspace.sessionOrigin != nil
        Task {
            defer { busy = false }
            do {
                try await workspace.chat.workspaceSelection.perform(intent, host: host, chat: workspace.chat)
                guard sourceSheet == workspace.sheet?.id else { return }
                if openChat, let main = host.snapshot?.main?.target,
                   main.conversationID != intent.expectedWorkspaceSessionID,
                   main.conversationID == workspace.displayedSessionID, workspace.showAgent(main) { return }
                workspace.sheet = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

private struct SessionRow: View {
    let session: NativeWorkspaceSession
    let current, live: Bool
    let action: () -> Void
    @State private var hovering = false

    private var timestamp: String {
        guard let date = AgentEventTime.date(session.updatedAtMs) else { return "" }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                AstraAvatar(role: "Orchestrator", id: GraphModel.rootID, size: 19)
                    .foregroundStyle(AstraStyle.muted)
                    .frame(width: 31, height: 31)
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AstraStyle.line))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: session.label).lineLimit(1)
                    if live, let activity = session.activity {
                        Text(verbatim: activity).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                    }
                }
                Spacer(minLength: 8)
                Text(verbatim: current ? "Current" : timestamp)
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                    .fixedSize()
            }
            .padding(.horizontal, 11).padding(.vertical, 6)
            .frame(minHeight: 53)
            .background(hovering ? AstraStyle.hover : current ? AstraStyle.rail : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityIdentifier("history-row-" + session.id)
        .accessibilityAddTraits(current ? .isSelected : [])
        .help(session.label)
    }
}

struct EarlierMessagesNotice: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("Recent messages only").font(.astra(.callout)).foregroundStyle(.secondary)
                .accessibilityIdentifier("chat-history-truncated")
            AstraInfoButton("Earlier messages", detail: "The workspace retains earlier messages.")
        }
    }
}
