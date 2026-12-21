import SwiftUI
import Combine

// The menu bar and notification handlers retain the most recent destination.
// The workspace itself is always mounted, including while inspecting an agent.
enum SectionTab { case chat, agents, tasks }

enum WorkspaceSheet: Identifiable {
    case setup, modelSetup, librarySetup, activity, conversations(ChatHarness)
    case accountReview(ChatHarness)
    case tasks, companion, agent(GraphAgentSelection)
    case reviewGroup(ReviewGroup, String, String)

    var id: String {
        switch self {
        case .setup: "workspace-setup"
        case .modelSetup: "model-setup"
        case .accountReview(let provider): "account-review-\(provider.rawValue)"
        case .librarySetup: "library-setup"
        case .activity: "workspace-activity"
        case .reviewGroup(_, _, let route): route
        case .conversations(let harness): "conversations-\(harness.rawValue)"
        case .tasks: "workspace-tasks"
        case .companion: "workspace-companion"
        case .agent(let selection): selection.id.uuidString
        }
    }

    var agent: GraphAgentSelection? {
        if case .agent(let selection) = self { return selection }
        return nil
    }

    var isSettings: Bool {
        switch self {
        case .setup, .modelSetup, .accountReview, .librarySetup: true
        default: false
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
    let inbox = InboxSession()
    let widgets: WorkspaceWidgets
    let github: CompanionGitHubReader
    let settingsEnvironment: [String: String]
    let usageCache = UsageCache()
    let providerConnections: ProviderConnections
    @ObservationIgnored private let welcomeDefaults: UserDefaults
    @ObservationIgnored private var welcomeSettled = false
    private(set) var setupHomeID: String?
    @ObservationIgnored private var awaitingConnection: String?
    private(set) var offeringLibrary = false
    let chat: ChatController
    let notices: Notices
    let application = ApplicationPreferences()
    var tab = SectionTab.chat
    var zoom = WorkspaceZoom() {
        didSet {
            guard zoom.percent != oldValue.percent else { return }
            welcomeDefaults.set(zoom.percent, forKey: MacPreference.workspaceZoom.rawValue)
        }
    }
    var chatSelection = ChatSelection()
    var selected: String?
    var filter = TaskFilter()
    var history = false
    var findingAgent = false
    var navigationProblem: String?
    private(set) var resetSequence = 0
    private(set) var graphFocus: GraphFocusRequest?
    private(set) var settingsTarget: NativeTarget?
    let submissions = GraphAnswerSubmissions()
    private var answers: [GraphAgentSelection] = []

    var sheet: WorkspaceSheet? {
        didSet {
            if sheet != nil { findingAgent = false }
            if case .companion = oldValue, case .companion = sheet {
                return
            }
            if case .companion = oldValue { companionTools.visible = false }
            if sheet?.isSettings != true {
                settingsTarget = nil
            } else if oldValue?.isSettings != true {
                settingsTarget = oldValue?.agent.flatMap(settingsRecipient)
            }
        }
    }
    private var promptSubscription: AnyCancellable?
    private(set) var prompts: [WorkspaceNotice] = []
    // Model requests belong to the snapshot, not the paged event history.
    var activityCounts: NativeEventCounts {
        var counts = host.events.counts
        if host.hasLiveSnapshot { counts.questions += host.snapshot?.modelRequests.count ?? 0 }
        return counts
    }

    var attentionCount: Int {
        if host.snapshot != nil {
            let counts = activityCounts
            return counts.questions + counts.approvals + counts.results
        }
        return prompts.count + (store.snapshot?.attention.count ?? 0)
    }
    private var started = false
    var home: URL?
    var opening = false
    var displayedStartupError: String? {
        host.connectionState == .recovering ? nil : startupError
    }

    var startupError: String? {
        guard let problem = host.problem else { return nil }
        guard let current = host.snapshot else { return problem.localizedDescription }
        let date = host.lastObservation ?? Date(timeIntervalSince1970: Double(current.observedAtMs) / 1000)
        return "Read-only history from \(date.formatted()). \(problem.localizedDescription)"
    }

    init(demo: Bool = CommandLine.arguments.contains("--demo"),
         settingsEnvironment: [String: String] = [:], host: NativeHostStore? = nil,
         github: CompanionGitHubReader? = nil, welcomeDefaults: UserDefaults = .standard,
         awake: StayAwakeSession? = nil, noticeDelivery: Notices.Delivery? = nil) {
        self.welcomeDefaults = welcomeDefaults
        notices = Notices(defaults: welcomeDefaults, delivery: noticeDelivery ?? .system)
        widgets = WorkspaceWidgets(defaults: welcomeDefaults, awake: awake)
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
            zoom.set(welcomeDefaults.integer(forKey: MacPreference.workspaceZoom.rawValue))
            application.bind(self)
            host.addObserver { [weak self] snapshot in
                guard let self else { return }
                if self.home != self.host.home { self.home = self.host.home }
                self.updateWidgets(in: snapshot.homeID)
                self.reviewWelcome(snapshot)
                self.reviewLibraryOffer(snapshot)
            }
            providerConnections.bind(host: host)
            chat.bind(host: host)
        }
        if let id = host.snapshot?.homeID { updateWidgets(in: id) }
        reviewGroups.bind(self, enabled: { [weak self] in self?.reviewGroupsEnabled ?? false })
        inbox.bind(self)
    }

    // The host owns readiness and discovery. The shell only decides whether
    // this workspace should start with guidance or its existing conversation.
    private func reviewWelcome(_ snapshot: NativeHostSnapshot) {
        guard !welcomeSettled, host.isReady, !store.isStale, providerConnections.reviewedProviders.isEmpty else { return }
        guard let main = snapshot.main, snapshot.agents.count == 1,
              ChatHarness(rawValue: main.provider) != nil, main.state == "idle",
              !main.paused, !main.archived, main.hasPendingEffects != true,
              main.target.turnID == nil, main.target.sessionID == nil,
              main.queue.isEmpty, main.messages.isEmpty, !main.historyTruncated,
              snapshot.projects.isEmpty, snapshot.questions.isEmpty, snapshot.evidence.isEmpty,
              let provider = snapshot.providers.first(where: { $0.id == main.provider }) else {
            welcomeSettled = true
            setupHomeID = nil
            return
        }

        if setupHomeID == nil, welcomeDefaults.bool(forKey: welcomeKey(snapshot.homeID)) {
            welcomeSettled = true
        } else if ProviderAccount(provider).status == .connected && !provider.executionBlocked {
            // A later sign-out should leave the user in the workspace.
            finishWelcome(homeID: snapshot.homeID)
        } else if setupHomeID == nil {
            setupHomeID = snapshot.homeID
        }
    }

    // Offer a local scan only after a verified connection transition. The
    // composer stays available, including when the user ignores this invitation.
    private func reviewLibraryOffer(_ snapshot: NativeHostSnapshot) {
        guard host.isReady, !store.isStale else { return }
        let key = "orbit.library.offered." + snapshot.homeID
        if !snapshot.providers.contains(where: { ProviderAccount($0).status == .connected }) {
            awaitingConnection = snapshot.homeID
            if offeringLibrary { offeringLibrary = false }
        } else if awaitingConnection == snapshot.homeID {
            awaitingConnection = nil
            guard !welcomeDefaults.bool(forKey: key) else { return }
            welcomeDefaults.set(true, forKey: key)
            offeringLibrary = true
        }
    }

    func finishLibraryOffer(open: Bool) {
        offeringLibrary = false
        if open { sheet = .librarySetup }
    }

    private func welcomeKey(_ homeID: String) -> String { "orbit.welcome.completed." + homeID }

    func finishWelcome(homeID: String) {
        guard !demo, !welcomeSettled, host.snapshot?.homeID == homeID else { return }
        welcomeDefaults.set(true, forKey: welcomeKey(homeID))
        welcomeSettled = true
        setupHomeID = nil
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

    func showInbox() { sheet = .activity }

    func showTool(_ tool: CompanionToolsState.Tool) {
        guard !demo || tool == .github else { return }
        companionTools.open(tool)
        sheet = .companion
    }

    var missingTask: Bool {
        guard let selected, let snapshot = store.snapshot else { return false }
        return !snapshot.tasks.contains(where: { $0.id == selected })
    }

    func showTasks() {
        if missingTask { selected = nil }
        tab = .tasks
        sheet = .tasks
    }

    func showTask(_ key: String) {
        selected = key
        filter = TaskFilter()
        history = store.snapshot?.tasks.first { $0.id == key }?.isHistory == true
        // A stale notice must not fall through to the first unrelated task.
        tab = .tasks
        sheet = .tasks
    }

    func showPrimaryChat() {
        chatSelection.showPrimary()
        tab = .chat
        if let snapshot = store.snapshot, let root = GraphModel(snapshot).byID[GraphModel.rootID] {
            present(root)
        } else {
            sheet = nil
        }
    }

    func showHistory() {
        resumeConversation(in: chat.primaryProvider ?? chat.suggestedHarness ?? .codex)
    }

    func recenter() {
        graphFocus = nil
        resetSequence &+= 1
    }

    func centerAgent(_ key: String) {
        graphFocus = GraphFocusRequest(nodeID: key, sequence: (graphFocus?.sequence ?? 0) &+ 1)
    }

    /// Event links carry the complete target, including the execution and turn.
    /// Never substitute the latest assignment with the same display key.
    @discardableResult
    func showAgent(_ target: NativeTarget) -> Bool {
        guard let snapshot = store.snapshot, chat.agent(for: target)?.target == target else { return false }
        if target.taskID == "main" {
            guard snapshot.primary?.nativeTarget == target else { return false }
            showPrimaryChat()
            return true
        }
        guard let task = snapshot.tasks.first(where: { $0.nativeTarget == target }) else { return false }
        return showConversation(WorkerChatTarget(task: task, statePath: snapshot.statePath))
    }

    func showAgent(_ node: GraphNode) {
        // Keep the clicked identity even if a refresh overtook the click.
        // AgentModal compares this selection with the live projection.
        if node.isRoot {
            chatSelection.showPrimary()
        } else if let task = node.task, let target = task.nativeTarget,
                  chat.agent(for: target)?.target == target {
            let worker = WorkerChatTarget(task: task, statePath: store.snapshot?.statePath)
            guard chatSelection.select(worker, in: chat) else {
                navigationProblem = "Check the previous conversation’s saved draft before switching."
                return
            }
        }
        tab = .chat
        present(node)
    }

    private func present(_ node: GraphNode) {
        answers.removeAll { !$0.hasDraft }
        navigationProblem = nil
        if let saved = answers.first(where: { $0.matches(node) }) {
            sheet = .agent(saved)
        } else {
            let selection = GraphAgentSelection(node: node)
            answers.append(selection)
            sheet = .agent(selection)
        }
    }

    // Follow turns of this same assignment only. Keep a stale worker target
    // explicit so Settings can refuse it instead of falling back to main.
    private func settingsRecipient(_ selection: GraphAgentSelection) -> NativeTarget? {
        guard !selection.node.isRoot else { return nil }
        let original = selection.node.hostAgent?.target
        guard let snapshot = store.snapshot, let live = GraphModel(snapshot).byID[selection.node.id],
              selection.matches(live, afterRecoveryIn: host) else { return original }
        return live.hostAgent?.target
    }

    @discardableResult
    func showConversation(_ worker: WorkerChatTarget?) -> Bool {
        guard let worker else {
            showPrimaryChat()
            return true
        }
        let node = store.snapshot.flatMap { GraphModel($0).byID[worker.id] }
        guard demo || node?.hostAgent?.target == worker.task.nativeTarget,
              chatSelection.select(worker, in: chat) else { return false }
        tab = .chat
        if let node { present(node) }
        return true
    }

    func showReviewGroup(_ group: ReviewGroup, key: String, noticeRoute: String) {
        sheet = .reviewGroup(group, key, noticeRoute)
    }

    func openNotice(task key: String?) {
        if let key, reviewGroups.openNotice(key, in: self) { return }
        if inbox.route(key, in: self) { return }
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
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    statusMenu.showWorkspace()
                    workspace.sheet = .setup
                }
                .keyboardShortcut(",")
                .disabled(workspace.demo || (workspace.sheet != nil && workspace.sheet?.agent == nil))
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
                Button("Agent graph") {
                    workspace.tab = .agents
                    workspace.sheet = nil
                    workspace.findingAgent = false
                }.keyboardShortcut("2")
                    .disabled(workspace.setupHomeID != nil || (workspace.sheet != nil && workspace.sheet?.agent == nil))
                Group {
                    Button("Orchestrator", action: workspace.showPrimaryChat)
                        .keyboardShortcut("1")
                    Button("Tasks", action: workspace.showTasks).keyboardShortcut("3")
                    Button("Find Agent") { workspace.findingAgent = true }.keyboardShortcut("f")
                    Button("Recenter", action: workspace.recenter)
                        .keyboardShortcut("0", modifiers: [.option, .command])
                    Button("Conversation history", action: workspace.showHistory)
                        .keyboardShortcut("h", modifiers: [.command, .shift])
                        .disabled(workspace.home == nil || workspace.demo)
                }.disabled(workspace.setupHomeID != nil || workspace.sheet != nil || workspace.store.counts == nil)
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

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    let registerWindow: (OpenWindowAction) -> Void
    let restoreStatusItem: () -> String
    @Environment(\.openWindow) private var open
    @State private var availableContent: CGSize?
    @State private var viewport: CGSize?
    @State private var hasChatDraft = false
    @State private var extendsTitlebar = true
    @State private var expandedWidget: WidgetKind?
    @State private var widgetInspector: WidgetInspector?
    @AppStorage(MacPreference.workspaceTheme.rawValue) private var theme = WorkspaceTheme.orbit
    @AppStorage(MacPreference.privateChatLinks.rawValue) private var privateLinks = false
    @AppStorage(MacPreference.chatReadingWidth.rawValue) private var chatReadingWidth = ChatReadingWidth.comfortable
    @AppStorage(MacPreference.chatTextSize.rawValue) private var chatTextSize = ChatLayout.defaultTextSize

    var body: some View {
        let minimum = workspace.zoom.minimumContentSize(in: availableContent)
        let covered = workspace.sheet != nil || widgetInspector != nil
        VStack(spacing: 0) {
            Group {
                OrbitHeader(workspace: workspace)
                connectionStatus
                if workspace.offeringLibrary, workspace.setupHomeID == nil, workspace.host.isReady {
                    LibraryInvitation(workspace: workspace)
                }
            }
            .disabled(expandedWidget != nil)
            .accessibilityHidden(expandedWidget != nil)
            if let homeID = workspace.setupHomeID {
                welcome(homeID)
            } else {
                WorkspacePortfolio(workspace: workspace, covered: covered, hasChatDraft: $hasChatDraft,
                                   expandedWidget: $expandedWidget, widgetInspector: $widgetInspector)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(covered)
        .allowsHitTesting(!covered)
        .accessibilityHidden(covered)
        .overlay { WidgetInspectorOverlay(selection: $widgetInspector) }
        .onChange(of: workspace.sheet?.id) { _, id in if id != nil { widgetInspector = nil } }
        .workspaceScale(workspace.zoom.scale)
        .frame(minWidth: minimum.width, minHeight: minimum.height)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            if size.width > 0, size.height > 0 { viewport = size }
        }
        .background {
            Group {
                switch theme {
                case .orbit: OrbitStarfield().background(Color(white: 0.035))
                case .black: Color.black
                case .graphite: Color(white: 0.12)
                }
            }
                .ignoresSafeArea(.container, edges: extendsTitlebar ? .top : [])
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .background {
            WorkspaceTitlebar(scale: workspace.zoom.scale, zoomIn: { workspace.zoom.increase() },
                              onAvailableContent: { availableContent = $0 }) { extendsTitlebar = $0 }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .background(AstraPresentationFocus().allowsHitTesting(false))
        .onAppear { registerWindow(open) }
        // A single attached sheet can move between destinations without an
        // intermediate dismissal that reactivates the underlying composer.
        .sheet(isPresented: Binding(get: { workspace.sheet != nil }, set: { presented in
            if !presented { workspace.sheet = nil }
        })) {
            OrbitSheet(workspace: workspace, viewport: viewport ?? minimum,
                       hasDraft: hasChatDraft || workspace.chatSelection.hasWorkerDraft,
                       restoreStatusItem: restoreStatusItem)
        }
        .environment(workspace)
        .environment(workspace.host)
        .environment(workspace.store)
        .environmentObject(workspace.chat)
        .environment(\.openModelSettings, { workspace.sheet = .modelSetup })
        .readerViewport(scale: workspace.zoom.scale)
        .environment(\.openChatLink, { url in
            guard privateLinks, !workspace.demo, CompanionBrowserLink.allows(url) else { return false }
            workspace.openBrowserLink(url)
            return true
        })
        .environment(\.chatReadingWidth, chatReadingWidth)
        .environment(\.chatTextSize, CGFloat(min(max(chatTextSize, ChatLayout.textSizes.lowerBound), ChatLayout.textSizes.upperBound)))
        .preferredColorScheme(.dark)
        .tint(.primary)
    }

    private func welcome(_ homeID: String) -> some View {
        GeometryReader { bounds in
            AstraScrollView {
                ProviderSetupView(connections: workspace.providerConnections,
                                  onSkip: { workspace.finishWelcome(homeID: homeID) },
                                  onReady: { workspace.finishWelcome(homeID: homeID) })
                    .padding(26)
                    .frame(maxWidth: 498, alignment: .leading)
                    .background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 22))
                    .overlay {
                        RoundedRectangle(cornerRadius: 22).strokeBorder(AstraStyle.line)
                            .allowsHitTesting(false)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("workspace-first-setup")
                    .padding(.horizontal, 20)
                    .padding(.top, 12).padding(.bottom, 48)
                    .frame(maxWidth: .infinity, minHeight: bounds.size.height)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder private var connectionStatus: some View {
        if let problem = workspace.navigationProblem {
            HStack {
                Text(problem).textSelection(.enabled)
                AstraIconButton("Dismiss", icon: "x") { workspace.navigationProblem = nil }
            }.buttonStyle(AstraButtonStyle())
        }
        if workspace.demo {
            Text("Sample workspace · Read only").font(.caption).padding(5)
        }
        if let error = workspace.displayedStartupError ?? workspace.store.error {
            HStack {
                AstraLabel(error, icon: "triangle-alert").lineLimit(3).textSelection(.enabled).help(error)
                Spacer()
                HostDiagnosticsButton(host: workspace.host)
                Button("Retry") { Task { await workspace.reconcile() } }
                    .disabled(workspace.opening)
            }.buttonStyle(AstraButtonStyle()).padding(12).background(AstraStyle.card)
        }
    }
}

/// Keep frequent portfolio updates out of the enclosing window and sheet presenters.
private struct WorkspacePortfolio: View {
    @Bindable var workspace: Workspace
    let covered: Bool
    @Binding var hasChatDraft: Bool
    @Binding var expandedWidget: WidgetKind?
    @Binding var widgetInspector: WidgetInspector?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if let snapshot = workspace.store.snapshot {
            VStack(spacing: 0) {
                OrbitGraph(snapshot: snapshot, paused: covered || expandedWidget != nil || phase != .active,
                           findAgent: $workspace.findingAgent, focus: workspace.graphFocus,
                           resetSequence: workspace.resetSequence, onOpen: workspace.showAgent)
                if !workspace.demo {
                    OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: $hasChatDraft)
                        .padding(.bottom, 24)
                        .layoutPriority(1)
                }
            }
            .disabled(expandedWidget != nil)
            .allowsHitTesting(expandedWidget == nil)
            .accessibilityHidden(expandedWidget != nil)
            .overlay {
                OrbitTaskTile(workspace: workspace, snapshot: snapshot, expanded: $expandedWidget, inspector: $widgetInspector)
                    .disabled(workspace.widgets.quitting)
            }
            .id(snapshot.home)
        } else if workspace.displayedStartupError == nil && workspace.store.error == nil {
            WorkspaceLoading("Opening workspace…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                AstraIcon("network", size: 34)
                Text("Workspace unavailable")
            } description: {
                Text("Check the connection in Settings.")
            }
        }
    }
}

struct OrbitHeader: View {
    let workspace: Workspace

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                Image(nsImage: AppBrand.workspaceMark).renderingMode(.template).resizable()
                    .scaledToFit().frame(width: 31, height: 23).accessibilityHidden(true)
                Text("Multplx").font(.system(size: 16, weight: .medium)).tracking(-0.25)
                Divider().frame(height: 15).padding(.horizontal, 8)
                if workspace.setupHomeID == nil, let counts = workspace.store.counts {
                    navigation(counts)
                    WorkspaceToolbarButton(symbol: "search", label: "Find Agent", help: "Find Agent (⌘F)") {
                        workspace.findingAgent = true
                    }.accessibilityIdentifier("workspace-find-agent")
                }
                Spacer(minLength: 0)
                actions
            }
            OrbitInboxButton(workspace: workspace)
        }
        .padding(.horizontal, 28)
        .frame(height: 60)
    }

    static func agentCount(_ snapshot: PortfolioSnapshot) -> String {
        PortfolioCounts(snapshot).label
    }

    private func navigation(_ counts: PortfolioCounts) -> some View {
        let hint = workspace.demo ? "Open the orchestrator or tasks" : "Open the orchestrator, tasks or conversation history"
        return HStack(spacing: 5) {
            // Native menus reinterpret template images as untinted menu art.
            AstraIcon("workflow", size: 14)
            Menu(counts.label) {
                if let total = counts.total, total > counts.current {
                    Text("\(counts.current) on graph · \(total) in Tasks")
                    Divider()
                }
                Button("Orchestrator", action: workspace.showPrimaryChat)
                Button("Tasks", action: workspace.showTasks)
                if !workspace.demo {
                    Button("Conversation history", action: workspace.showHistory)
                        .disabled(workspace.home == nil)
                        .accessibilityIdentifier("workspace-history")
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
            .font(.system(size: 13))
            .accessibilityIdentifier("workspace-agent-menu")
            .help(hint)
            .accessibilityHint(hint)
        }.foregroundStyle(.primary.opacity(0.82))
    }

    private var actions: some View {
        HStack(spacing: 0) {
            WorkspaceToolbarButton(symbol: "scan", label: "Recenter",
                                   help: "Recenter the graph and reset pan, zoom and tilt (⌥⌘0)",
                                   action: workspace.recenter)
                .disabled(workspace.setupHomeID != nil || workspace.store.counts == nil)
                .accessibilityIdentifier("workspace-recenter")
            if !workspace.demo {
                WorkspaceToolbarButton(symbol: "square-terminal", label: "Terminal") {
                    workspace.showTool(.terminal)
                }.accessibilityIdentifier("workspace-terminal")
                WorkspaceToolbarButton(symbol: "browser", label: "Browser") {
                    workspace.showTool(.browser)
                }.accessibilityIdentifier("workspace-browser")
                WorkspaceToolbarButton(symbol: "settings", label: "Workspace settings") {
                    workspace.sheet = .setup
                }.accessibilityIdentifier("workspace-setup")
            }
        }
        .foregroundStyle(.primary.opacity(0.82))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace actions")
    }
}

struct OrbitSheet: View {
    @Bindable var workspace: Workspace
    let viewport: CGSize
    let hasDraft: Bool
    let restoreStatusItem: () -> String
    @State private var taskSidebarVisible = true

    static func size(in viewport: CGSize) -> CGSize {
        CGSize(width: floor(viewport.width * 0.92), height: floor(viewport.height * 0.92))
    }

    var body: some View {
        if let sheet = workspace.sheet {
            let size = Self.size(in: viewport)
            Group {
                switch sheet {
                case .setup:
                    RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem, displayLimit: viewport)
                case .librarySetup:
                    RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem,
                                 section: .library, displayLimit: viewport)
                case .modelSetup:
                    RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem,
                                 section: .models, displayLimit: viewport)
                case .accountReview(let provider):
                    RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem,
                                 section: .models, displayLimit: viewport, reviewProvider: provider)
                default:
                    destination(sheet)
                        .workspaceScale(workspace.zoom.scale)
                        .frame(width: size.width, height: size.height)
                }
            }
            .background(AstraPresentationFocus().allowsHitTesting(false))
            .id(sheet.id)
        }
    }

    @ViewBuilder private func destination(_ sheet: WorkspaceSheet) -> some View {
        switch sheet {
        case .activity:
            OrbitInbox(workspace: workspace, restoreStatusItem: restoreStatusItem)
        case .reviewGroup(let group, let key, let route):
            ReviewInspector(workspace: workspace, key: key, group: group,
                            close: { workspace.sheet = nil }, noticeRoute: route)
                .padding(24)
                .onExitCommand { workspace.sheet = nil }
        case .conversations:
            if let home = workspace.home {
                ConversationHistory(home: home, controller: workspace.chat,
                                    hasDraft: hasDraft, select: workspace.showConversation)
            } else { unavailable() }
        case .companion:
            CompanionToolSheet(workspace: workspace)
        case .tasks:
            if let snapshot = workspace.store.snapshot {
                if workspace.missingTask { unavailable(task: true) }
                else { tasks(snapshot) }
            } else { unavailable() }
        case .agent(let selection):
            if let snapshot = workspace.store.snapshot {
                let model = GraphModel(snapshot)
                AgentModal(selection: selection, current: model.byID[selection.node.id],
                           model: model, snapshot: snapshot, readOnly: workspace.demo,
                           stale: !workspace.store.hasLiveProjection, submissions: workspace.submissions,
                           send: workspace.send, answer: workspace.answer,
                           focus: { workspace.centerAgent(selection.node.id) }, openTask: workspace.showTask)
            } else { unavailable() }
        case .setup, .modelSetup, .accountReview, .librarySetup:
            EmptyView()
        }
    }

    private func unavailable(task: Bool = false) -> some View {
        VStack(spacing: 14) {
            Text(task ? "Task no longer available" : "Workspace unavailable")
                .font(.title3.bold()).textSelection(.enabled)
            if let problem = workspace.displayedStartupError ?? workspace.store.error {
                Text(problem).textSelection(.enabled)
            }
            HStack {
                Button("Close") { workspace.sheet = nil }.keyboardShortcut(.cancelAction)
                if task { Button("Browse tasks", action: workspace.showTasks) }
                else {
                    Button("Retry") { Task { await workspace.reconcile() } }
                        .disabled(workspace.opening)
                }
            }.buttonStyle(AstraButtonStyle())
        }.padding(26)
    }

    private func tasks(_ snapshot: PortfolioSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack {
                if !taskSidebarVisible { SidebarToggle(scope: "task", visible: $taskSidebarVisible) }
                Text("Tasks").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                WorkspaceToolbarButton(symbol: "x", label: "Close tasks") { workspace.sheet = nil }
                    .keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).frame(height: 48)
            Divider()
            TaskBrowser(snapshot: snapshot, store: workspace.store,
                        readOnly: workspace.demo,
                        selected: $workspace.selected, filter: $workspace.filter, history: $workspace.history,
                        sidebarVisible: $taskSidebarVisible, extendsTitlebar: false,
                        answer: workspace.answer, send: workspace.send,
                        showAgent: { key in
                            if let node = GraphModel(snapshot).byID[key] { workspace.showAgent(node) }
                        }, showTask: workspace.showTask)
        }.astraPanel()
    }
}
