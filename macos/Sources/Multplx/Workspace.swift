import SwiftUI
import Combine

enum SectionTab: String, CaseIterable, Identifiable {
    case chat = "Chat", agents = "Agents", tasks = "Tasks"
    var id: Self { self }
    var icon: String {
        switch self {
        case .chat: "messages-square"
        case .agents: "workflow"
        case .tasks: "list-checks"
        }
    }
}

enum WorkspaceSheet: Identifiable {
    case setup, modelSetup, activity, conversations(ChatHarness)
    var id: String {
        switch self {
        case .setup: "workspace-setup"
        case .modelSetup: "model-setup"
        case .activity: "workspace-activity"
        case .conversations(let harness): "conversations-\(harness.rawValue)"
        }
    }
}

struct WorkspaceFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

extension PortfolioSnapshot {
    var active: [PortfolioTask] { tasks.filter { !$0.isHistory } }

    func answerMessage(for original: PortfolioAttention, text: String) throws -> String {
        guard let item = attention.first(where: { $0.id == original.id && $0.taskKey == original.taskKey }),
              item.kind == .question, WorkspaceNotice.attention(item).key == WorkspaceNotice.attention(original).key,
              let task = tasks.first(where: { $0.id == item.taskKey }) else {
            throw WorkspaceFailure("This question changed or closed. Check the current task before answering.")
        }
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { throw WorkspaceFailure("Enter an answer first.") }
        var context = ["Task \(task.taskID)", "owning home \(task.ownerHome ?? home)"]
        if let decision = item.decision { context.append("decision \(decision.id)") }
        if let revision = item.decision?.briefRevision ?? task.briefRevision { context.append("brief \(revision)") }
        if let revision = item.decision?.workflowRevision { context.append("workflow revision \(revision)") }
        return """
        My reply concerns \(context.joined(separator: ", ")).
        Verify the open question and revision through Multplx. Record my answer with the owning parent before relaying it. If the question changed, ask me first.
        Question: \(item.decision?.question ?? item.text)
        My answer: \(reply)
        """
    }
}

@MainActor
@Observable final class Workspace {
    let demo: Bool
    let store: PortfolioStore
    let settingsEnvironment: [String: String]
    let usageCache = UsageCache()
    let providerConnections: ProviderConnections
    let chat: ChatController
    let notices = Notices()
    var tab = SectionTab.chat
    var zoom = WorkspaceZoom()
    var chatSelection = ChatSelection()
    var selected: String?
    var filter = TaskFilter()
    var history = false
    var sheet: WorkspaceSheet?
    private var promptSubscription: AnyCancellable?
    private var providerSubscription: AnyCancellable?
    private var primarySubscription: AnyCancellable?
    private(set) var prompts: [WorkspaceNotice] = []
    var attentionCount: Int { prompts.count + (store.snapshot?.attention.count ?? 0) }
    private var run: Task<Void, Never>?
    private var started = false
    var home: URL?
    var opening = false
    var installing = false
    var checking = false
    var report: StartupReport?
    var startupError: String?
    var diagnosticsWarning: String?

    init(demo: Bool = CommandLine.arguments.contains("--demo"),
         settingsEnvironment: [String: String] = PortfolioRuntime.environment) {
        self.settingsEnvironment = settingsEnvironment
        chat = ChatController(environment: settingsEnvironment)
        providerConnections = ProviderConnections(environment: settingsEnvironment)
        self.demo = demo
        store = PortfolioStore(preview: demo)
        if demo { tab = .agents }
        else { notices.install() }
    }

    func start(navigate: @escaping (String?) -> Void) {
        notices.navigate = navigate
        guard !started, !demo else { return }
        started = true
        providerSubscription = providerConnections.$active.dropFirst().sink { [weak self] active in
            if active == nil { self?.chat.refreshLaunchChoices() }
        }
        promptSubscription = chat.$pendingPrompts.sink { [weak self] pending in
            guard let self else { return }
            prompts = pending.map { WorkspaceNotice.prompt($0, home: self.home) }
            notices.update((store.snapshot?.attention.map(WorkspaceNotice.attention) ?? []) + prompts)
        }
        primarySubscription = chat.$primaryProvider.compactMap { $0 }.sink { [weak self] _ in
            guard let self, self.report?.hasPreviousSessionLock == true else { return }
            Task { await self.refreshPreviousSessionLock() }
        }
        store.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            notices.update(snapshot.attention.map(WorkspaceNotice.attention) + prompts)
        }
        Task { await reconcile() }
    }

    func startPortfolio() {
        guard run == nil else { return }
        run = Task { [store] in await store.run() }
    }

    func showTask(_ key: String) {
        selected = key
        filter = TaskFilter()
        history = store.snapshot?.tasks.first { $0.id == key }?.isHistory == true
        tab = .tasks
    }

    func showPrimaryChat() {
        chatSelection.showPrimary()
        tab = .chat
    }

    func openNotice(task key: String?) {
        if let key { showTask(key) } else { showPrimaryChat() }
    }

    func resumeConversation(in provider: ChatHarness) {
        if provider == .codex {
            sheet = .conversations(provider)
        } else {
            showPrimaryChat()
            chat.resume(provider: provider)
        }
    }

    func send(_ text: String, to recipient: ChatRecipient, attachments: [ChatAttachment]) async throws {
        guard !demo else { throw WorkspaceFailure("Sample workspace is read-only.") }
        guard let home, let path = store.snapshot?.home,
              URL(fileURLWithPath: path).resolvingSymlinksInPath() == home else {
            throw WorkspaceFailure("The dashboard and chat are connected to different homes. Check Workspace settings.")
        }
        switch recipient {
        case .orchestrator:
            if !chat.status.canSend && chat.status.needsTerminal {
                let input = try ChatInput(text, attachments: attachments)
                throw ConsoleDraft(text: try input.renderedText(nativeImages: false))
            }
            try await chat.send(text, attachments: attachments)
        case .managedTask(let selected):
            guard let route = selected.chatRoute else {
                throw WorkspaceFailure("The selected agent has no verified message route.")
            }
            await store.refresh()
            guard let snapshot = store.snapshot, store.error == nil, !store.isStale,
                  URL(fileURLWithPath: snapshot.home).resolvingSymlinksInPath() == home else {
                throw WorkspaceFailure("Reconnect to confirm the selected agent before sending.")
            }
            let candidates = snapshot.tasks.filter { $0.key == selected.key }
            guard candidates.count == 1, candidates.first?.chatRoute == route else {
                throw WorkspaceFailure("The selected agent’s assignment or session changed. Reopen its conversation before sending.")
            }
            try await chat.send(text, attachments: attachments, to: route, home: home)
        }
    }

    func answer(_ item: PortfolioAttention, _ text: String) async throws {
        guard !demo else { throw WorkspaceFailure("Sample workspace is read-only.") }
        await store.refresh()
        guard let snapshot = store.snapshot, store.error == nil, !store.isStale else {
            throw WorkspaceFailure("Reconnect to confirm the current question before answering.")
        }
        try await send(snapshot.answerMessage(for: item, text: text), to: .orchestrator, attachments: [])
    }
}

@main
@MainActor
struct MultplxApp: App {
    @NSApplicationDelegateAdaptor private var statusMenu: StatusMenu
    private var workspace: Workspace { statusMenu.workspace }

    var body: some Scene {
        WindowGroup("Multplx", id: "workspace", for: WorkspaceWindow.self) { _ in
            WorkspaceView(workspace: workspace, registerWindow: statusMenu.register,
                          restoreStatusItem: statusMenu.restoreStatusItem)
        } defaultValue: {
            .main
        }
        .defaultSize(width: 1240, height: 800)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    statusMenu.showWorkspace()
                    workspace.sheet = .setup
                }
                .keyboardShortcut(",")
                .disabled(workspace.sheet != nil)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Workspace", action: statusMenu.showWorkspace).keyboardShortcut("n")
            }
            CommandGroup(after: .toolbar) {
                Button("Zoom In") { workspace.zoom.increase() }
                    .keyboardShortcut("+").disabled(!workspace.zoom.canIncrease)
                Button("Zoom Out") { workspace.zoom.decrease() }
                    .keyboardShortcut("-").disabled(!workspace.zoom.canDecrease)
                Button("Actual Size") { workspace.zoom.reset() }.keyboardShortcut("0")
            }
            CommandMenu("Navigate") {
                ForEach(Array(SectionTab.allCases.enumerated()), id: \.element) { index, tab in
                    Button(tab.rawValue) { workspace.tab = tab }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
                Divider()
                Button("Workspace Activity", action: statusMenu.showWorkspaceActivity)
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Refresh workspace") { Task { await workspace.store.refresh() } }
                    .keyboardShortcut("r").disabled(workspace.demo)
                Button("Reconnect Chat", action: workspace.chat.reconnectFromWorkspace)
                    .disabled(workspace.home == nil || workspace.chat.changingConversation)
            }
        }
    }
}

private struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    let registerWindow: (OpenWindowAction) -> Void
    let restoreStatusItem: () -> String
    @Environment(\.openWindow) private var open
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var availableContent: CGSize?
    @State private var settingsViewport: CGSize?
    @State private var hasChatDraft = false
    @State private var extendsTitlebar = true
    @State private var sidebarVisible = true
    @State private var taskSidebarVisible = true
    @State private var focusedAgent: String?
    private var hasAnyDraft: Bool { hasChatDraft || workspace.chatSelection.hasWorkerDraft }
    @AppStorage("chatReadingWidth") private var chatReadingWidth = ChatReadingWidth.comfortable
    @AppStorage("chatTextSize") private var chatTextSize = ChatLayout.defaultTextSize

    private var showsChat: Bool { workspace.tab == .chat && !workspace.demo && workspace.home != nil }

    private var showsTasks: Bool { workspace.tab == .tasks && workspace.store.snapshot != nil }
    private var sidebarBinding: Binding<Bool> { showsTasks ? $taskSidebarVisible : $sidebarVisible }

    var body: some View {
        let minimum = workspace.zoom.minimumContentSize(in: availableContent)
        VStack(spacing: 0) {
            if workspace.demo {
                Text("Sample workspace · Read only").font(.caption).padding(5)
            }
            if let error = workspace.startupError ?? workspace.store.error {
                HStack {
                    AstraLabel(error, icon: "triangle-alert").lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button("Retry") { Task {
                        await workspace.reconcile()
                        if workspace.home != nil { await workspace.store.refresh() }
                    } }
                }.buttonStyle(AstraButtonStyle()).padding(12).background(AstraStyle.card)
            }
            ZStack {
                if !workspace.demo && workspace.home != nil {
                    let snapshot = workspace.store.snapshot
                    ChatView(controller: workspace.chat,
                             snapshot: snapshot, sidebarVisible: $sidebarVisible, project: $workspace.filter.project,
                             showAgents: { focusedAgent = $0; workspace.tab = .agents },
                             refresh: { await workspace.store.refresh() },
                             onWorker: workspace.showTask, onHistory: workspace.resumeConversation,
                             onWorkerMessage: workspace.send,
                             extendsTitlebar: extendsTitlebar,
                             isSelected: workspace.tab == .chat,
                             hasDraft: $hasChatDraft, selection: $workspace.chatSelection,
                             providerConnections: workspace.providerConnections,
                             settingsEnvironment: workspace.settingsEnvironment)
                    .environment(\.openModelSettings, { workspace.sheet = .modelSetup })
                    .visibleTab(workspace.tab == .chat)
                }
                if let snapshot = workspace.store.snapshot {
                    if workspace.demo {
                        ContentUnavailableView {
                            AstraIcon("messages-square", size: 32)
                            Text("Sample workspace")
                        } description: {
                            Text("Open Multplx normally to connect your conversation.")
                        }.astraPanel()
                            .visibleTab(workspace.tab == .chat)
                    }
                    AgentGraphView(snapshot: snapshot, focusedTask: focusedAgent, scale: workspace.zoom.scale,
                                   isReadOnly: workspace.demo, isStale: workspace.store.showsStaleWarning, onMessage: workspace.send,
                                   onAnswer: workspace.answer, onOpenTask: workspace.showTask)
                        .visibleTab(workspace.tab == .agents)
                    TaskBrowser(snapshot: snapshot, store: workspace.store, readOnly: workspace.demo, selected: $workspace.selected,
                                filter: $workspace.filter, history: $workspace.history,
                                sidebarVisible: $taskSidebarVisible, extendsTitlebar: extendsTitlebar,
                                answer: workspace.answer, send: workspace.send,
                                showAgent: { focusedAgent = $0; workspace.tab = .agents },
                                showTask: workspace.showTask)
                        .visibleTab(workspace.tab == .tasks)
                } else if workspace.tab != .chat || workspace.home == nil {
                    if workspace.startupError == nil && workspace.store.error == nil {
                        WorkspaceLoading(workspace.installing ? "Installing Multplx…" : "Opening workspace…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView {
                            AstraIcon("network", size: 32)
                            Text("Workspace unavailable")
                        } description: {
                            Text("Check the installed Multplx CLI and retry.")
                        }.astraPanel()
                    }
                }
            }.animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: workspace.tab)
        }
        .workspaceScale(workspace.zoom.scale)
        .frame(minWidth: minimum.width, minHeight: minimum.height)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if size.width > 0, size.height > 0 { settingsViewport = size }
        }
        .environmentObject(workspace.chat)
        .environment(workspace.store)
        .tint(.primary)
        .background(AstraStyle.base.ignoresSafeArea(.container, edges: extendsTitlebar ? .top : []))
        .background {
            WorkspaceTitlebar(scale: workspace.zoom.scale, zoomIn: { workspace.zoom.increase() },
                              onAvailableContent: { availableContent = $0 }) { extendsTitlebar = $0 }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .toolbar {
            if #available(macOS 26, *) {
                ToolbarItem(placement: .navigation) { sidebarToggle }.sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .principal) { workspaceNavigation }.sharedBackgroundVisibility(.hidden)
                // A principal item centers itself, but AppKit otherwise packs the actions beside it.
                ToolbarSpacer(.flexible, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) {
                    workspaceToolbar.padding(.trailing, WorkspaceToolbarLayout.toolbarTrailingPadding)
                }.sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) { sidebarToggle }
                ToolbarItem(placement: .principal) { workspaceNavigation }
                ToolbarItem(placement: .primaryAction) { Spacer() }
                ToolbarItem(placement: .primaryAction) { workspaceToolbar }
            }
        }
        .onAppear { registerWindow(open) }
        .onChange(of: workspace.tab) { _, tab in
            if tab != .agents { focusedAgent = nil }
        }
        .sheet(item: $workspace.sheet) { sheet in
            switch sheet {
            case .setup:
                RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem,
                             displayLimit: settingsViewport)
            case .modelSetup:
                RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem,
                             section: .models, displayLimit: settingsViewport)
            case .activity:
                StatusPanel(workspace: workspace, notices: workspace.notices, inWorkspace: true) {
                    workspace.sheet = nil
                }
            case .conversations(let provider):
                if provider != .codex {
                    ProviderHistory(provider: provider, controller: workspace.chat, hasDraft: hasAnyDraft,
                                    revealChat: workspace.showPrimaryChat)
                } else if let home = workspace.home {
                    ConversationHistory(home: home, controller: workspace.chat, hasDraft: hasAnyDraft,
                                        revealChat: workspace.showPrimaryChat)
                }
            }
        }
        .readerViewport(scale: workspace.zoom.scale)
        .environment(\.chatReadingWidth, chatReadingWidth)
        .environment(\.chatTextSize, CGFloat(min(max(chatTextSize, ChatLayout.textSizes.lowerBound), ChatLayout.textSizes.upperBound)))
    }

    @ViewBuilder private var sidebarToggle: some View {
        if (showsChat || showsTasks) && !sidebarBinding.wrappedValue {
            SidebarToggle(scope: showsTasks ? "task" : "chat", visible: sidebarBinding)
                .workspaceScale(workspace.zoom.scale)
        }
    }

    private var workspaceNavigation: some View {
        WorkspaceNavigation(selection: $workspace.tab)
            .workspaceScale(workspace.zoom.scale)
    }

    private var workspaceToolbar: some View {
        HStack(spacing: 0) {
            if !workspace.demo {
                WorkspaceToolbarButton(symbol: "history", label: "Conversation history") {
                    workspace.sheet = .conversations(workspace.chat.primaryProvider ?? workspace.chat.suggestedHarness ?? .codex)
                }
                .accessibilityIdentifier("workspace-history")
                .disabled(workspace.home == nil)
            }
            WorkspaceToolbarButton(symbol: "bell",
                                   label: "Workspace activity", count: workspace.attentionCount) {
                workspace.sheet = .activity
            }
            .accessibilityIdentifier("workspace-activity")
            if !workspace.demo {
                WorkspaceToolbarButton(symbol: "sliders-horizontal", label: "Workspace settings") {
                    workspace.sheet = .setup
                }
                .accessibilityIdentifier("workspace-setup")
            }
        }
        .fixedSize()
        .workspaceScale(workspace.zoom.scale)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace actions")
    }
}

private struct WorkspaceNavigation: View {
    @Binding var selection: SectionTab
    @State private var hovered: SectionTab?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private func fillOpacity(for tab: SectionTab) -> Double {
        let active = selection == tab
        let opacity = active ? (hovered == tab ? 0.13 : 0.105) : (hovered == tab ? 0.05 : 0)
        return contrast == .increased ? opacity * 1.6 : opacity
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SectionTab.allCases) { tab in
                Button { selection = tab } label: {
                    HStack(spacing: 6) {
                        AstraIcon(tab.icon)
                        Text(tab.rawValue)
                            .font(.system(size: 13, weight: selection == tab ? .semibold : .medium))
                    }
                    .foregroundStyle(selection == tab ? .primary : .secondary)
                    .frame(width: 90, height: 28)
                    .background {
                        RoundedRectangle(cornerRadius: WorkspaceToolbarLayout.cornerRadius)
                            .fill(.primary.opacity(fillOpacity(for: tab)))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: WorkspaceToolbarLayout.cornerRadius))
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hovered = tab }
                    else if hovered == tab { hovered = nil }
                }
                .accessibilityLabel(tab.rawValue)
                .accessibilityIdentifier("workspace-tab-\(tab.rawValue.lowercased())")
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(3)
        .background(AstraStyle.hover.opacity(0.55), in: RoundedRectangle(cornerRadius: 11))
        // At narrow widths the adjustable Tasks split can pass behind the tabs.
        .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(AstraStyle.line).allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace navigation")
    }
}

private extension View {
    func visibleTab(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible).disabled(!visible)
    }
}
