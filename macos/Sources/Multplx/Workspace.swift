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

}

@MainActor
@Observable final class Workspace {
    let demo: Bool
    let store: PortfolioStore
    let host: NativeHostStore
    let companionTools = CompanionToolsState()
    let github: CompanionGitHubReader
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
    private(set) var prompts: [WorkspaceNotice] = []
    var attentionCount: Int { prompts.count + (store.snapshot?.attention.count ?? 0) }
    private var started = false
    var home: URL?
    var opening = false
    var startupError: String? {
        guard let problem = host.problem else { return nil }
        guard let current = host.snapshot else { return problem.localizedDescription }
        let date = Date(timeIntervalSince1970: Double(current.observedAtMs) / 1000)
        return "Read-only history from \(date.formatted()). \(problem.localizedDescription)"
    }

    init(demo: Bool = CommandLine.arguments.contains("--demo"),
         settingsEnvironment: [String: String] = [:], host: NativeHostStore? = nil,
         github: CompanionGitHubReader? = nil) {
        let host = host ?? NativeHostStore()
        self.host = host
        self.github = github ?? CompanionGitHubReader()
        self.settingsEnvironment = settingsEnvironment
        chat = ChatController()
        #if MULTPLX_UI_TESTS
        providerConnections = ProviderConnections(open: { _ in true })
        #else
        providerConnections = ProviderConnections()
        #endif
        self.demo = demo
        store = PortfolioStore(preview: demo, host: host)
        if demo {
            tab = .agents
        } else {
            notices.install()
            host.addObserver { [weak self] _ in
                guard let self else { return }
                self.home = self.host.home
            }
            chat.bind(host: host)
            providerConnections.bind(host: host)
        }
    }

    func start(navigate: @escaping (String?) -> Void) {
        notices.navigate = navigate
        guard !started, !demo else { return }
        started = true
        promptSubscription = chat.$pendingPrompts.sink { [weak self] pending in
            guard let self else { return }
            prompts = host.isReady ? pending.map { WorkspaceNotice.prompt($0, home: self.home) } : []
            notices.update((store.snapshot?.attention.map(WorkspaceNotice.attention) ?? []) + prompts)
        }
        store.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            notices.update(snapshot.attention.map(WorkspaceNotice.attention) + prompts)
        }
        Task { await reconcile() }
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

    @discardableResult
    func showConversation(_ worker: WorkerChatTarget?) -> Bool {
        guard let worker else {
            showPrimaryChat()
            return true
        }
        guard chatSelection.select(worker, in: chat) else { return false }
        tab = .chat
        return true
    }

    func openNotice(task key: String?) {
        guard let key else { return showPrimaryChat() }
        if github.openNotice(key, in: self) { return }
        if prompts.contains(where: { $0.task == key }),
           let task = store.snapshot?.tasks.first(where: { $0.key == key }) {
            showConversation(WorkerChatTarget(task: task, statePath: store.snapshot?.statePath))
        } else {
            showTask(key)
        }
    }

    func resumeConversation(in provider: ChatHarness) {
        sheet = .conversations(provider)
    }

    func send(_ text: String, to recipient: ChatRecipient, attachments: [ChatAttachment]) async throws {
        guard !demo, host.isReady, home == host.home, !store.isStale,
              let snapshot = store.snapshot, snapshot.home == host.home.path else {
            throw WorkspaceFailure("Reconnect to confirm the current workspace before sending.")
        }
        switch recipient {
        case .orchestrator:
            try await chat.send(text, attachments: attachments)
        case .managedTask(let selected):
            guard let target = selected.nativeTarget,
                  snapshot.tasks.filter({ $0.key == selected.key }).map(\.nativeTarget) == [target] else {
                throw WorkspaceFailure("The selected agent changed. Reopen its conversation before sending.")
            }
            try await chat.send(text, attachments: attachments, to: selected)
        }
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
                Button("Reconnect Chat") { Task { await workspace.reconcile() } }
                    .disabled(workspace.demo || workspace.opening)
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
    private var compactDetail: Bool {
        let minimum = workspace.zoom.minimumContentSize(in: availableContent)
        return (settingsViewport?.width ?? minimum.width) < minimum.width + CompanionToolsState.idealWidth
    }

    private var sidebarBinding: Binding<Bool> { sidebar(showsTasks ? $taskSidebarVisible : $sidebarVisible) }

    // On compact windows, temporarily trade the sidebar for Tools. Asking for
    // the sidebar back hides Tools without stopping a personal shell.
    private func sidebar(_ preference: Binding<Bool>) -> Binding<Bool> {
        guard workspace.companionTools.visible && compactDetail else { return preference }
        return Binding(get: { false }, set: { show in
            if show {
                preference.wrappedValue = true
                workspace.companionTools.visible = false
            }
        })
    }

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
                    } }
                }.buttonStyle(AstraButtonStyle()).padding(12).background(AstraStyle.card)
            }
            ZStack {
                if !workspace.demo && workspace.home != nil {
                    let snapshot = workspace.store.snapshot
                    ChatView(controller: workspace.chat,
                             snapshot: snapshot, sidebarVisible: sidebar($sidebarVisible), project: $workspace.filter.project,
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
                                sidebarVisible: sidebar($taskSidebarVisible), extendsTitlebar: extendsTitlebar,
                                answer: workspace.answer, send: workspace.send,
                                showAgent: { focusedAgent = $0; workspace.tab = .agents },
                                showTask: workspace.showTask)
                        .visibleTab(workspace.tab == .tasks)
                } else if workspace.tab != .chat || workspace.home == nil {
                    if workspace.startupError == nil && workspace.store.error == nil {
                        WorkspaceLoading("Opening workspace…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView {
                            AstraIcon("network", size: 32)
                            Text("Workspace unavailable")
                        } description: {
                            Text("Open Settings to check the workspace connection.")
                        }.astraPanel()
                    }
                }
            }.animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: workspace.tab)
        }
        .workspaceScale(workspace.zoom.scale)
        .companionPanel(workspace: workspace, minimum: minimum, compact: compactDetail)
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
            case .conversations:
                if let home = workspace.home {
                    ConversationHistory(home: home, controller: workspace.chat, hasDraft: hasAnyDraft,
                                        select: workspace.showConversation)
                }
            }
        }
        .environment(workspace)
        .environment(workspace.host)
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
                CompanionTools(workspace: workspace)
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
