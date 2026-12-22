import SwiftUI

/// A live agent and the main conversation share this workspace. The shell
/// owns selection, so opening a relative never retargets a mounted composer.
struct AgentWorkspace<Details: View>: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let focus: () -> Void
    let openTask: ((String) -> Void)?
    @Binding var tab: AgentWorkspaceTab
    let resumeVisit: ResumePointsVisit?
    @ViewBuilder let details: () -> Details

    @Environment(\.dismiss) private var dismiss
    @Environment(NativeHostStore.self) private var host
    @EnvironmentObject private var controller: ChatController
    @State private var inspecting = false
    @State private var gallery = false
    @State private var artifact: PortfolioArtifact?
    @FocusState private var focusedTab: AgentWorkspaceTab?

    private var agent: NativeAgent { scope.agent }
    private var feed: NativeEventFeed { host.events(for: scope.target) }
    private var current: Bool { scope.matches(host.snapshot) && host.home.path == scope.snapshot.home }
    private var writable: Bool { current && !scope.readOnly && host.hasLiveSnapshot }
    private var canControl: Bool { writable && scope.canControlConversation(in: host.snapshot) }
    private var editing: Bool {
        guard tab == .transcript, !inspecting, canControl else { return false }
        let drafts = controller.drafts.drafts(for: scope.target)
        return drafts.edit != nil && agent.queue.contains { $0.held && $0.id == drafts.heldID }
    }

    var body: some View {
        let task = feed.task.flatMap { $0.target == scope.target ? $0 : nil }
        let rows = scope.records(feed.rows)
        let links = AgentWebResource.links(in: scope, task: task, rows: rows)
        let tabs = AgentWorkspaceTab.visible(browser: !links.isEmpty)
        VStack(spacing: 0) {
            header
            sections(tabs)
            Divider()
            if !inspecting, let failure = host.graphVisibility.errors[agent.target] {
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
            if !inspecting && tab == .transcript {
                transcript
            } else {
                AstraScrollView(gutter: .reserved) {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if inspecting {
                            details()
                        } else {
                            pane(task, rows: rows, links: links)
                        }
                    }
                    .frame(maxWidth: 780, alignment: .leading)
                    .padding(AstraScrollGutter.reserved.insets(24)).padding(.vertical, 22)
                    .frame(maxWidth: .infinity)
                }
                .id(inspecting ? "details" : tab.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .astraPanel()
        .interactiveDismissDisabled()
        .task(id: current ? scope.target : nil) {
            guard current else { return }
            await feed.follow()
        }
        .onDisappear {
            guard let resumeVisit, workspace.resumePointsEnabled, current, host.hasLiveSnapshot,
                  let state = host.snapshot, ResumePoint.key(agent, in: state) == resumeVisit.id else { return }
            let point = ResumePoint(id: resumeVisit.id, tab: tab.rawValue,
                                    message: resumeVisit.message, date: Date())
            workspace.resumePoints.record(point, defaults: workspace.widgetDefaults)
        }
        .onChange(of: tabs) { _, visible in
            if !visible.contains(tab) { tab = .transcript }
        }
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: workspace.store) }
    }

    private var header: some View {
        let index = scope.model.orbitIndex(for: scope.node.id)
        let title = scope.recipient(scope.node)
        return HStack(spacing: 10) {
            Button { gallery = true } label: {
                OrbitAvatar(index: index, size: 38).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Inspect \(OrbitCatalog.name(index: index))")
            .help("Inspect \(OrbitCatalog.name(index: index))")
            .popover(isPresented: $gallery) { OrbitGallery(index: index, model: scope.model) }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: 17, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .help(title).accessibilityLabel("Recipient").accessibilityValue("To \(title)")
                    .accessibilityIdentifier("graph-message-recipient")
                let state = [scope.node.role, scope.parent.map { "Reports to " + scope.recipient($0) }, agent.portfolioLabel]
                    .compactMap { $0 }.joined(separator: "  ·  ")
                Text(verbatim: state).font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(state)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                let pending = workspace.inbox.pendingCount(for: agent.target, in: workspace)
                if pending > 0 {
                    WorkspaceToolbarButton(symbol: "inbox", label: "Review pending decisions",
                                           count: pending) { workspace.showInbox() }
                        .accessibilityIdentifier("agent-open-inbox")
                        .accessibilityValue("\(pending) pending")
                }
                AgentGraphControl(agent: agent, readOnly: !writable, compact: true)
                WorkspaceToolbarButton(symbol: "scan", label: "Center this agent") { focus(); dismiss() }
                    .disabled(scope.changed || (host.graphVisibility.pending[agent.target] ?? agent.graphHidden))
                WorkspaceToolbarButton(symbol: "details", label: "Agent details",
                                       help: inspecting ? "Return to \(tab.rawValue)" : "Inspect the agent and manage its session") { inspecting.toggle() }
                    .accessibilityIdentifier("agent-tab-details")
                    .accessibilityAddTraits(inspecting ? .isSelected : [])
                    .astraSelection(inspecting)
                WorkspaceToolbarButton(symbol: "settings", label: "Agent settings") { workspace.sheet = .modelSetup }
                    .disabled(!writable || !agent.allowsConversation)
                WorkspaceToolbarButton(symbol: "x", label: "Close details") { dismiss() }
                    .keyboardShortcut(editing ? nil : .cancelAction)
            }
            .foregroundStyle(AstraStyle.muted)
        }
        .padding(.leading, 19).padding(.trailing, 12).padding(.top, 15).padding(.bottom, 9)
    }

    private func sections(_ tabs: [AgentWorkspaceTab]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(tabs) { section in
                        let selected = !inspecting && section == tab
                        Button {
                            inspecting = false
                            tab = section
                        } label: {
                            Text(section.rawValue)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(selected ? AstraStyle.text : AstraStyle.muted)
                                .padding(.horizontal, 11).frame(height: 36)
                                .overlay(alignment: .bottom) {
                                    if selected { Rectangle().frame(height: 2) }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("agent-tab-" + section.id)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .focused($focusedTab, equals: section)
                        .id(section)
                        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end]) { press in
                            guard let position = tabs.firstIndex(of: section) else { return .ignored }
                            let offset = press.key == .leftArrow ? -1 : 1
                            let next = press.key == .home ? 0 : press.key == .end ? tabs.count - 1
                                : (position + offset + tabs.count) % tabs.count
                            inspecting = false
                            tab = tabs[next]
                            focusedTab = tab
                            return .handled
                        }
                    }
                }.padding(.horizontal, 11)
            }
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: tab, initial: true) { _, selected in proxy.scrollTo(selected, anchor: .center) }
        }
    }

    @ViewBuilder private var transcript: some View {
        if current {
            NativeChatConversation(controller: controller, agent: agent, writable: canControl,
                                   resumeVisit: resumeVisit, connections: scope.node.isRoot && canControl ? workspace.providerConnections : nil)
        } else {
            // Never join a stale selection to the successor's live prompts.
            AstraScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if agent.historyTruncated { EarlierMessagesNotice() }
                    ChatMessageRows(messages: ChatTranscript.rows(for: agent), assistant: scope.node.title)
                }.chatConversationColumn().padding(.vertical, 22)
            }
            .chatMessageSurface()
        }
    }

    @ViewBuilder private func pane(_ task: NativeEventTask?, rows: [NativeEvent], links: [AgentWebResource]) -> some View {
        if let problem = feed.problem {
            AgentDisclosure(text: problem.message, subject: "error")
            Button("Retry") { Task { await feed.refresh() } }.disabled(!current || feed.isLoading)
        }
        switch tab {
        case .task:
            let progress = rows.first { $0.kind == "progress" && $0.target == scope.target && !$0.text.isEmpty }
            AgentWorkspaceTask(workspace: workspace, scope: scope, task: task, progress: progress, writable: writable && host.isReady,
                               openTask: openTask, showDetails: { inspecting = true })
        case .files:
            AgentWorkspaceFiles(scope: scope, writable: writable, open: { artifact = $0 })
        case .activity, .timeline, .results:
            AgentWorkspaceEvents(scope: scope, feed: feed, tab: tab, rows: rows, task: task,
                                 writable: writable, open: { artifact = $0 }, showDecision: { tab = .task })
        case .browser:
            Text("Assignment links").font(.title3.weight(.semibold))
            ForEach(links) { link in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(link.source).font(.headline)
                        Text(verbatim: link.url.absoluteString).textSelection(.enabled)
                    }
                    Spacer()
                    AstraIconButton("Open in Browser", icon: "browser") {
                        guard current, feed.isCurrent, CompanionBrowserLink.allows(link.url),
                              AgentWebResource.links(in: scope, task: feed.task, rows: feed.rows).contains(link) else { return }
                        workspace.openBrowserLink(link.url)
                    }.disabled(!writable || !feed.isCurrent)
                }
            }
        case .transcript: EmptyView()
        }
        if !feed.hasPage && feed.isLoading { ProgressView().controlSize(.small) }
    }

    private func notice(_ value: String) -> some View {
        Text(verbatim: value).font(.callout).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 10)
            .background(AstraStyle.rail)
    }
}
