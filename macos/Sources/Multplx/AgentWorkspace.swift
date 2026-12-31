import ScrollChrome
import SwiftUI

/// A live agent and the main conversation share this workspace. The shell
/// owns selection, so opening a relative never retargets a mounted composer.
struct AgentWorkspace: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let focus: () -> Void
    let openTask: ((String) -> Void)?
    let close: () -> Void
    @Binding var tab: AgentWorkspaceTab
    let resumeVisit: ResumePointsVisit?
    var searchDetail: WorkspaceSearchDetail? = nil
    var threadControls: AgentThreadControls?
    @State private var dismissedSearchDetail = false

    @Environment(NativeHostStore.self) private var host
    @EnvironmentObject private var controller: ChatController
    @State private var optionsOpen = false
    @State private var gallery = false
    @State private var restartEvents = false
    @State private var recoveredPage: Recovery?

    private struct Recovery: Equatable {
        let target: NativeTarget
        let cursor: UInt64
    }

    private struct EventSubscription: Equatable {
        let target: NativeTarget?
        let restart: Bool
    }

    private var agent: NativeAgent { scope.agent }
    private var draft: Bool { scope.node.threadDraft != nil }
    private var feed: NativeEventFeed { host.events(for: scope.target) }
    private var current: Bool { scope.matches(host.snapshot) && host.home.path == scope.snapshot.home }
    private var writable: Bool { current && !scope.readOnly && host.hasLiveSnapshot }
    private var canControl: Bool { writable && scope.canControlConversation(in: host.snapshot) }
    private var displayedSource: WorkspaceSearchDetail? {
        guard let searchDetail, !dismissedSearchDetail, tab == searchDetail.tab, current,
              searchDetail.target.belongsToAssignment(scope.target) else { return nil }
        return searchDetail
    }

    private var children: [ChatChild] {
        scope.children.compactMap { node in
            guard let child = node.hostAgent, child.role != "side_chat", !child.isIndividual else { return nil }
            return ChatChild(id: node.id, title: scope.recipient(node),
                             model: child.actualModel ?? child.requestedModel ?? child.provider,
                             status: node.statusLabel, avatar: scope.model.orbitIndex(for: node.id)) {
                guard scope.matches(workspace.host.snapshot) else { return }
                _ = workspace.showAgent(child.target)
            }
        }
    }

    private var editing: Bool {
        guard tab == .transcript, canControl else { return false }
        let drafts = controller.drafts.drafts(for: scope.target)
        return drafts.edit != nil && agent.queue.contains { $0.held && $0.id == drafts.heldID }
    }

    var body: some View {
        let source = displayedSource
        // A clipped message occupies the Chat tab but is a read-only record.
        let allowsHandoff = source == nil && !draft && !scope.node.isRoot && !scope.readOnly && !scope.changed
        VStack(spacing: 0) {
            AgentConversationHeader(title: scope.recipient(scope.node), tab: $tab, optionsOpen: $optionsOpen,
                                    destinations: draft ? [] : AgentWorkspaceTab.destinations, editing: editing, close: close,
                                    handoff: allowsHandoff ? AgentHandoff(agent) : nil, threadControls: threadControls,
                                    allowsSideChat: !draft && source == nil, threadProject: scope.threadProjectLabel,
                                    subagents: !draft && source == nil && current ? ChatSubagents(children: children) : nil) {
                options
            }
            Divider()
            if let failure = host.graphVisibility.errors[agent.target] {
                notice(failure)
            }
            if scope.changed {
                if let recovered = controller.displayedAgent(for: scope.target),
                   recovered.target.isRecovery(of: scope.target), host.hasLiveSnapshot {
                    Button("Open recovered conversation") {
                        _ = workspace.showAgent(recovered.target)
                    }
                    .buttonStyle(AstraButtonStyle())
                    .padding(.vertical, 10)
                } else {
                    notice("The assignment or owner changed. Reopen this agent to see its current conversation.")
                }
            } else if !writable {
                notice("Read only. Check the assignment and workspace connection to make changes.")
            }
            if let source {
                WorkspaceSearchSource(detail: source) { dismissedSearchDetail = true }
            } else if tab == .transcript {
                transcript
            } else {
                AstraScrollView(gutter: .reserved) {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        pane
                    }
                    .frame(maxWidth: 780, alignment: .leading)
                    .padding(AstraScrollGutter.reserved.insets(24)).padding(.vertical, 22)
                    .frame(maxWidth: .infinity)
                }
                .id(tab)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .astraPanel()
        .interactiveDismissDisabled()
        .task(id: EventSubscription(target: current && !draft ? scope.target : nil, restart: restartEvents)) {
            guard !Task.isCancelled, current, !draft else { return }
            await feed.follow()
        }
        .onChange(of: tab) { _, destination in
            if destination != .timeline && destination != .task { recoveredPage = nil }
            recoverEventsIfNeeded()
        }
        .onChange(of: feed.interruptedFirstPage) { _, interrupted in
            if interrupted != nil { recoverEventsIfNeeded() }
        }
        .onDisappear {
            guard let resumeVisit, workspace.resumePointsEnabled, current, host.hasLiveSnapshot,
                  let state = host.snapshot, ResumePoint.key(agent, in: state) == resumeVisit.id else { return }
            let point = ResumePoint(id: resumeVisit.id, tab: tab.rawValue,
                                    message: resumeVisit.message, date: Date())
            workspace.resumePoints.record(point, defaults: workspace.widgetDefaults)
        }
    }

    // Recover once per interrupted cursor and visit. A page still catching
    // up through normal invalidations is not a reason to restart the feed.
    private func recoverEventsIfNeeded() {
        guard tab == .timeline || tab == .task, current, host.isReady, let cursor = host.snapshot?.cursor,
              !feed.isLoading, feed.problem == nil,
              !feed.hasPage || feed.interruptedFirstPage == cursor else { return }
        let page = Recovery(target: scope.target, cursor: cursor)
        guard recoveredPage != page else { return }
        recoveredPage = page
        restartEvents.toggle()
    }

    @ViewBuilder private var options: some View {
        let index = scope.model.orbitIndex(for: scope.node.id)
        HStack(spacing: 10) {
            if !draft {
                Button { gallery = true } label: {
                    OrbitAvatar(index: index, size: 38).contentShape(Rectangle())
                }
                .astraButtonStyle(.plain)
                .accessibilityLabel("Inspect \(OrbitCatalog.name(index: index))")
                .help("Inspect \(OrbitCatalog.name(index: index))")
                .astraPopover(isPresented: $gallery) { OrbitGallery(index: index, model: scope.model) }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: scope.recipient(scope.node)).font(.astra(.headline))
                let state = [scope.node.role, scope.parent.map { "Reports to " + scope.recipient($0) }, draft ? "Draft" : agent.portfolioLabel]
                    .compactMap { $0 }.joined(separator: " · ")
                Text(verbatim: state).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            }.lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 4) {
            let pending = workspace.inbox.pendingCount(for: agent.target, in: workspace)
            if pending > 0 {
                WorkspaceToolbarButton(symbol: "inbox", label: "Review pending decisions", count: pending) {
                    optionsOpen = false
                    workspace.showInbox()
                }
                .accessibilityIdentifier("agent-open-inbox")
                .accessibilityValue("\(pending) pending")
            }
            if !draft {
                AgentGraphControl(agent: agent, readOnly: !writable, compact: true)
                WorkspaceToolbarButton(symbol: "scan", label: "Center this agent") {
                    optionsOpen = false
                    focus()
                    close()
                }
                .disabled(scope.changed || (host.graphVisibility.pending[agent.target] ?? agent.graphHidden))
            }
            WorkspaceToolbarButton(symbol: "settings", label: "Agent settings") {
                optionsOpen = false
                workspace.sheet = .modelSetup
            }
            .disabled(!writable || !agent.allowsConversation)
        }.foregroundStyle(AstraStyle.muted)
    }

    @ViewBuilder private var transcript: some View {
        if current {
            NativeChatConversation(controller: controller, agent: agent, writable: canControl,
                                   resumeVisit: resumeVisit,
                                   connections: scope.node.isRoot && canControl ? workspace.providerConnections : nil,
                                   inChatModal: true)
                .environment(\.askInSideChat, threadControls?.askInSideChat)
        } else {
            // Never join a stale selection to the successor's live prompts.
            AstraScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if agent.historyTruncated { EarlierMessagesNotice() }
                    ChatMessageRows(messages: ChatTranscript.rows(for: agent), assistant: scope.node.title,
                                    lazyHistorySpacing: 18) { _ in EmptyView() }
                }.chatConversationColumn().padding(.vertical, 22)
            }
            .chatMessageSurface().chatAppearance().filePreviewLinks(for: scope.target)
        }
    }

    @ViewBuilder private var pane: some View {
        if let problem = feed.problem {
            AgentDisclosure(text: problem.message, subject: "error")
            Button("Retry") { Task { await feed.refresh() } }.disabled(!current || feed.isLoading)
        }
        switch tab {
        case .task:
            let task = feed.task.flatMap { $0.target == scope.target ? $0 : nil }
            let progress = scope.records(feed.rows).first {
                $0.kind == "progress" && $0.target == scope.target && !$0.text.isEmpty
            }
            AgentWorkspaceTask(workspace: workspace, scope: scope, task: task, progress: progress, writable: writable,
                               openTask: openTask)
        case .files:
            AgentWorkspaceFiles(scope: scope, writable: writable) {
                workspace.filePreviews.open(FilePreviewRequest(artifact: $0))
            }
        case .timeline:
            AgentTimelineFeed(scope: scope, feed: feed)
        case .transcript: EmptyView()
        }
        if !feed.hasPage {
            AstraRefreshIndicator(refreshing: feed.isLoading, label: "Loading events")
        }
    }

    private func notice(_ value: String) -> some View {
        Text(verbatim: value).font(.astra(.callout)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 10)
            .background(AstraStyle.rail)
    }
}
