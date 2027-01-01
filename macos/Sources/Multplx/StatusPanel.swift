import ScrollChrome
import SwiftUI

private struct PortfolioObservation: View {
    let store: PortfolioStore

    var body: some View {
        if let date = store.lastObservation {
            Text(date, style: .relative).monospacedDigit().help(date.formatted())
        }
    }
}

enum StatusScope: String, CaseIterable, Identifiable {
    case attention, active, completed
    var id: Self { self }
    var title: String {
        switch self {
        case .attention: "Needs you"
        case .active: "Active"
        case .completed: "Completed"
        }
    }

    func tasks(in snapshot: PortfolioSnapshot?) -> [PortfolioTask] {
        guard let snapshot else { return [] }
        switch self {
        case .attention:
            return snapshot.tasks.filter { task in
                guard let agent = task.nativeAgent, !agent.archived, task.observationQuality == "current",
                      !task.decisions.contains(where: \.isOpen) else { return false }
                return !agent.isSettling && ["failed", "interrupted", "uncertain", "unavailable"].contains(agent.state)
            }
        case .active: return snapshot.active.filter { !$0.isCompletedForStatus }
        case .completed: return snapshot.tasks.filter(\.isCompletedForStatus)
        }
    }
}

private extension PortfolioTask {
    var isCompletedForStatus: Bool {
        let completed = ["done", "complete", "completed"].contains(state)
        return (isHistory && (completed || deliveryStatus == "merged"))
            || (completed && completionKind == "implementation-complete" && reviewURL != nil)
    }
}

struct StatusPanel: View {
    static let preferredSize = CGSize(width: 410, height: 388)

    let workspace: Workspace
    @ObservedObject var notices: Notices
    var inWorkspace = false
    var size = Self.preferredSize
    let openWorkspace: () -> Void
    @State private var scope: StatusScope?

    private var selection: StatusScope { scope ?? (count(for: .attention) > 0 ? .attention : .active) }

    private func reveal(_ tab: SectionTab, task: String? = nil) {
        if let task { workspace.showTask(task) }
        else if tab == .chat { workspace.showPrimaryChat() }
        else { workspace.tab = tab }
        openWorkspace()
    }

    private var usesInbox: Bool { workspace.host.snapshot?.inboxCounts != nil }

    private func tasks(in section: StatusScope) -> [PortfolioTask] {
        let snapshot = workspace.store.snapshot
        let rows = section.tasks(in: snapshot)
        guard usesInbox else { return rows }
        switch section {
        case .attention: return []
        case .active:
            let existing = Set(rows.map(\.id))
            return rows + StatusScope.attention.tasks(in: snapshot).filter { !existing.contains($0.id) }
        case .completed: return rows
        }
    }

    private func count(for section: StatusScope) -> Int {
        let tasks = tasks(in: section)
        return section == .attention ? workspace.attentionCount + tasks.count : tasks.count
    }

    @State private var confirmQuit = false
    @State private var showingFreshness = false
    @State private var refreshingPortfolio = false

    var body: some View {
        if inWorkspace {
            panel.readerFrame()
        } else {
            panel.frame(width: size.width, height: size.height)
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: size.height < 320 ? 5 : 9) {
            HStack {
                WorkspaceBrand(scope: "status")
                Spacer()
                Group {
                    if workspace.demo { Text("Sample workspace") }
                    else if workspace.store.showsStaleWarning || workspace.store.error != nil {
                        Button("Last known state") { showingFreshness.toggle() }
                            .astraButtonStyle(.link)
                            .help("Show the last workspace update and retry")
                            .accessibilityIdentifier("workspace-freshness")
                            .astraPopover(isPresented: $showingFreshness) { freshnessDetails }
                    }
                    else {
                        PortfolioObservation(store: workspace.store)
                    }
                }.font(.astra(size: 12)).foregroundStyle(AstraStyle.muted)
            }
            Divider()
            if confirmQuit {
                Text("Quit Multplx?").font(.astra(size: 18, weight: .semibold))
                Text("Review active work before quitting. Saved conversations will remain available.").foregroundStyle(AstraStyle.muted)
                Spacer()
                HStack {
                    Spacer()
                    Button("Cancel") { confirmQuit = false }.keyboardShortcut(.cancelAction)
                    Button("Quit") { NSApp.terminate(nil) }.buttonStyle(AstraButtonStyle(primary: true))
                }.buttonStyle(AstraButtonStyle())
            } else {
                if !workspace.demo {
                    ConversationStatus(controller: workspace.chat) { reveal(.chat) }
                }
                HStack(spacing: 1) {
                    ForEach(StatusScope.allCases) { section in
                        AstraSegment(title: "\(section.title) · \(count(for: section))", selected: selection == section) {
                            scope = section
                        }
                        .accessibilityIdentifier("status-tab-\(section.rawValue)")
                    }
                }.padding(3).astraCard(radius: 11)
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if let issue = notices.issue {
                            AstraLabel(issue, icon: "circle-alert").font(.astra(.callout)).padding(8)
                        }
                        if let snapshot = workspace.store.snapshot {
                            if selection == .attention {
                                attentionRows(snapshot)
                            } else {
                                taskRows(snapshot, scope: selection)
                            }
                        } else {
                            empty(workspace.store.error ?? "Connecting to the workspace…")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(selection)
                Divider()
                footer
            }
        }
        .padding(inWorkspace ? 22 : size.width < 370 ? 10 : 15)
        .font(.astra(size: inWorkspace ? 15 : 13))
        .foregroundStyle(AstraStyle.text)
        .background(inWorkspace ? AstraStyle.base : AstraStyle.card.opacity(0.82))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("multplx-status-panel")
    }

    private var freshnessDetails: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Showing the last update").font(.astra(size: 16, weight: .semibold))
            if let error = workspace.store.error {
                Text(error).lineLimit(5).textSelection(.enabled)
            } else {
                Text("Refreshing the workspace. Task status may be out of date.")
            }
            if let date = workspace.store.lastObservation {
                Text("Last update \(date.formatted(.relative(presentation: .numeric)))")
                    .foregroundStyle(AstraStyle.muted).help(date.formatted())
            }
            HStack {
                Spacer()
                Button("Dismiss") { showingFreshness = false }.buttonStyle(AstraButtonStyle())
                Button(refreshingPortfolio ? "Refreshing…" : "Retry") {
                    refreshingPortfolio = true
                    Task {
                        await workspace.store.refresh()
                        refreshingPortfolio = false
                        if !workspace.store.isStale { showingFreshness = false }
                    }
                }.buttonStyle(AstraButtonStyle(primary: true)).disabled(refreshingPortfolio)
                    .accessibilityIdentifier("status-refresh-retry")
            }
        }
        .padding(18).frame(width: 360).foregroundStyle(AstraStyle.text).background(AstraStyle.rail)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if inWorkspace {
                Button("Done", action: openWorkspace).keyboardShortcut(.cancelAction).buttonStyle(AstraButtonStyle())
            } else {
                Button(action: openWorkspace) {
                    AstraLabel("Open workspace", icon: "arrow-up-right")
                }.buttonStyle(AstraButtonStyle())
            }
            Spacer()
            if !workspace.demo {
                let enabled = notices.enabled
                AstraIconButton(enabled ? "Turn alerts off" : "Enable alerts",
                                icon: enabled ? "bell" : "bell-off", size: 20) {
                    Task { await notices.setEnabled(!enabled) }
                }
                .disabled(notices.requestingAuthorization)
                .accessibilityValue(notices.requestingAuthorization ? "Checking permission" : (enabled ? "Alerts on" : "Alerts off"))
                .overlay {
                    if notices.requestingAuthorization {
                        ProgressView().controlSize(.small).padding(4).background(AstraStyle.rail, in: Circle())
                    }
                }
            }
            AstraIconButton("Quit Multplx", icon: "power", size: 20) { confirmQuit = true }
        }
        .astraButtonStyle(.plain)
        // Use the custom keyboard cue in the panel's fixed action bar.
        // The scrolling task list must retain its native accessibility tree.
        .focusEffectDisabled()
    }

    @ViewBuilder
    private func attentionRows(_ snapshot: PortfolioSnapshot) -> some View {
        if usesInbox {
            let counts = workspace.activityCounts
            if counts.questions > 0 { inboxRow(.question, "Questions", count: counts.questions, icon: "circle-help") }
            if counts.approvals > 0 { inboxRow(.permission, "Approvals", count: counts.approvals, icon: "shield-check") }
            if counts.results > 0 { inboxRow(.result, "Unread results", count: counts.results, icon: "circle-check") }
            if count(for: .attention) == 0 { empty("Nothing needs your attention") }
        } else {
            legacyAttentionRows(snapshot)
        }
    }

    private func inboxRow(_ category: InboxCategory, _ title: String, count: Int, icon: String) -> some View {
        StatusRow(title: "\(title) · \(count)", detail: nil, icon: icon, expanded: inWorkspace) {
            workspace.inbox.routeKey = "inbox-" + category.rawValue + ":"
            workspace.showInbox()
            openWorkspace()
        }
        .accessibilityHint("Review in Inbox")
    }

    @ViewBuilder
    private func legacyAttentionRows(_ snapshot: PortfolioSnapshot) -> some View {
        ForEach(workspace.prompts, id: \.key) { prompt in
            StatusRow(title: prompt.body, detail: prompt.title, icon: "circle-help", expanded: inWorkspace) {
                workspace.openNotice(task: prompt.task)
                openWorkspace()
            }
        }
        ForEach(snapshot.attention) { item in
            StatusRow(title: item.title,
                      detail: item.kind == .question ? item.text : "Pull request ready for review",
                      icon: item.kind == .question ? "circle-help" : "git-pull-request", expanded: inWorkspace) {
                if item.taskKey == GraphModel.rootID { reveal(.chat) }
                else { reveal(.tasks, task: item.taskKey) }
            }
            .accessibilityIdentifier("status-attention-\(item.id)")
        }
        ForEach(StatusScope.attention.tasks(in: snapshot)) { task in
            StatusRow(title: task.threadTitle, detail: task.summary.map { task.statusLabel + " · " + $0 } ?? task.statusLabel,
                      icon: "circle-alert", expanded: inWorkspace) {
                reveal(.tasks, task: task.id)
            }.accessibilityIdentifier("status-recovery-\(task.id)")
        }
        if count(for: .attention) == 0 { empty("Nothing needs your attention") }
    }

    @ViewBuilder
    private func taskRows(_ snapshot: PortfolioSnapshot, scope: StatusScope) -> some View {
        let tasks = tasks(in: scope)
        if tasks.isEmpty { empty(scope == .active ? "No active tasks" : "No completed tasks") }
        ForEach(tasks) { task in
            StatusRow(title: task.threadTitle, detail: "\(task.project.displayName) · \(task.statusLabel)",
                      icon: scope == .active ? "circle-dashed" : "circle-check", expanded: inWorkspace) {
                reveal(.tasks, task: task.id)
            }
            .accessibilityIdentifier("status-task-\(task.id)")
        }
    }

    private func empty(_ message: String) -> some View {
        Text(message).font(.astra(.callout)).foregroundStyle(.secondary).padding(8)
    }
}

private struct StatusRow: View {
    let title: String
    let detail: String?
    let icon: String
    var expanded = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                AstraIcon(icon)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title).lineLimit(expanded ? 2 : 1).truncationMode(.middle)
                    if let detail {
                        Text(verbatim: detail).font(.astra(size: expanded ? 14 : 12))
                            .foregroundStyle(AstraStyle.muted).lineLimit(3)
                    }
                }
                Spacer(minLength: 4)
                AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted)
            }
            .multilineTextAlignment(.leading)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .astraSelection(false)
        .help(detail.map { title + "\n" + $0 } ?? "Review in Inbox")
    }
}

private struct ConversationStatus: View {
    @ObservedObject var controller: ChatController
    let open: () -> Void

    var body: some View {
        let status = controller.main?.portfolioLabel ?? "Connection unverified"
        let detail = [controller.primaryProvider?.displayName, status].compactMap { $0 }.joined(separator: " · ")
        StatusRow(title: "Orchestrator", detail: detail, icon: "messages-square", action: open)
    }
}

struct NotificationOptions: View {
    @ObservedObject var notices: Notices

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let checking = notices.requestingAuthorization
            PreferenceSwitch(title: "Desktop notifications",
                             detail: "Show questions, approvals and results while Multplx runs. Alerts can include task titles.",
                             identifier: "notification-preference",
                             isOn: Binding(get: { notices.enabled }, set: { value in Task { await notices.setEnabled(value) } }),
                             blocked: checking, reason: checking ? "Waiting for notification permission…" : notices.issue)
                .settingsTarget("preferences.notifications")
            Divider()
            PreferenceSwitch(title: "Notification sounds", identifier: "notification-sounds",
                             isOn: Binding(get: { notices.soundsEnabled }, set: { notices.setSoundsEnabled($0) }))
                .settingsTarget("preferences.sounds")
        }
    }
}
