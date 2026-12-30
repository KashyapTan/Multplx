import SwiftUI
import Combine

// The menu bar and notification handlers retain the most recent destination.
// The workspace itself is always mounted, including while inspecting an agent.
enum SectionTab { case chat, agents, tasks }

enum WorkspaceSheet: Identifiable {
    case setup, modelSetup, librarySetup, githubSetup, activity, newSession, conversations(ChatHarness)
    case approvedSettings, accountReview(ChatHarness)
    case tasks, agent(GraphAgentSelection)
    case reviewGroup(ReviewGroup, String, String)

    var id: String {
        switch self {
        case .setup: "workspace-setup"
        case .approvedSettings: "approved-settings"
        case .modelSetup: "model-setup"
        case .accountReview(let provider): "account-review-\(provider.rawValue)"
        case .librarySetup: "library-setup"
        case .activity: "workspace-activity"
        case .newSession: "workspace-new-session"
        case .githubSetup: "github-setup"
        case .reviewGroup(_, _, let route): route
        case .conversations(let harness): "conversations-\(harness.rawValue)"
        case .tasks: "workspace-tasks"
        case .agent(let selection): selection.id.uuidString
        }
    }

    var agent: GraphAgentSelection? {
        if case .agent(let selection) = self { return selection }
        return nil
    }

    var isNativeSheet: Bool { !isSettings && agent == nil }

    var isSettings: Bool {
        switch self {
        case .setup, .approvedSettings, .modelSetup, .accountReview, .librarySetup, .githubSetup: true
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
    let filePreviews = FilePreviewNavigation()
    let host: NativeHostStore
    // A notification or an Inbox link may replace Settings without closing
    // its editor first. Keep the reviewed profile and draft together in memory.
    let personalInstructions: PersonalInstructions
    let inbox = InboxSession()
    let widgets: WorkspaceWidgets
    let github: CompanionGitHubReader
    let settingsEnvironment: [String: String]
    let usageCache = UsageCache()
    let providerConnections: ProviderConnections
    @ObservationIgnored private let welcomeDefaults: UserDefaults
    @ObservationIgnored private var welcomeSettled = false
    private(set) var setupHomeID: String?
    var providerReviewTarget: NativeTarget? {
        willSet {
            if newValue != nil && providerReviewTarget == nil { overlayFocus.remember() }
        }
    }
    @ObservationIgnored private var awaitingConnection: String?
    private(set) var offeringLibrary = false
    let chat: ChatController
    let notices: Notices
    let application = ApplicationPreferences()
    let updates: HomebrewUpdateStore
    let updatePrompt = HomeUpdatePrompt()
    var tab = SectionTab.chat
    var zoom = WorkspaceZoom() {
        didSet {
            guard zoom.percent != oldValue.percent else { return }
            welcomeDefaults.set(zoom.percent, forKey: MacPreference.workspaceZoom.rawValue)
        }
    }
    var chatSelection = ChatSelection()
    var selected: String?
    private(set) var taskRevealSequence = 0
    var filter = TaskFilter()
    var history = false
    @ObservationIgnored let overlayFocus = WorkspaceOverlayFocus()
    @ObservationIgnored private(set) var finderID = UUID()
    @ObservationIgnored var searchDestination: (finder: UUID, session: String)?
    var findingAgent = false {
        willSet {
            if newValue && !findingAgent {
                finderID = UUID()
                if sheet == nil { overlayFocus.remember() }
            }
        }
    }
    var orbitFilters = OrbitFilters() {
        didSet {
            if oldValue != orbitFilters { saveSessionVisibility(defaults: welcomeDefaults) }
        }
    }
    var displayedSessionID: String? {
        didSet {
            guard displayedSessionID != oldValue else { return }
            filePreviews.close()
            overlayFocus.clear()
            providerReviewTarget = nil
            orbitFilters = sessionVisibility(defaults: welcomeDefaults)
            // A new host session must not restore a previous chat or Inbox.
            settingsOrigin = nil
            sessionOrigin = nil
            if oldValue != nil {
                expireSettingsHandoff()
                github.sessionChanged()
            }
        }
    }
    var navigationProblem: String?
    private(set) var resetSequence = 0
    private(set) var graphFocus: GraphFocusRequest?
    private(set) var settingsTarget: NativeTarget?
    let submissions = GraphAnswerSubmissions()
    private var answers: [GraphAgentSelection] = []
    // Retain the mounted chat, including its scroll position and disclosures.
    private var settingsOrigin: GraphAgentSelection?
    private(set) var sessionOrigin: GraphAgentSelection?
    var threadSearchRequest = 0
    var mountedAgent: GraphAgentSelection? { sheet?.agent ?? settingsOrigin }

    struct SettingsHandoff: Identifiable {
        let id = UUID()
        let action: ApplicationHandoff
    }

    private(set) var settingsHandoff: SettingsHandoff?
    private(set) var settingsReturnsToInbox = false

    /// Deliver a verified Inbox handoff exactly once, including when Inbox
    /// was opened by an already mounted Preferences page.
    func showApprovedSettings(_ action: ApplicationHandoff) {
        guard !demo, action != .unavailable, settingsHandoff == nil else { return }
        if case .activity = sheet {
            sheet = .approvedSettings
            settingsReturnsToInbox = true
        } else if sheet?.isSettings != true {
            return
        }
        settingsHandoff = SettingsHandoff(action: action)
    }

    func takeSettingsHandoff() -> ApplicationHandoff? {
        guard sheet?.isSettings == true, let handoff = settingsHandoff else { return nil }
        settingsHandoff = nil
        return handoff.action
    }

    private func expireSettingsHandoff() {
        settingsHandoff = nil
        if settingsReturnsToInbox {
            inbox.cancelSettingsReturn()
            settingsReturnsToInbox = false
        }
    }

    func closeSettings() {
        guard sheet?.isSettings == true else { return }
        if settingsReturnsToInbox {
            // Explicitly returning keeps Inbox's saved search and read depth.
            settingsReturnsToInbox = false
            sheet = .activity
        } else {
            sheet = settingsOrigin.map(WorkspaceSheet.agent)
        }
    }

    var sheet: WorkspaceSheet? {
        willSet {
            if sheet == nil, newValue?.isNativeSheet == false { overlayFocus.remember() }
        }
        didSet {
            if sheet != nil {
                findingAgent = false
                providerReviewTarget = nil
            }
            if case .newSession = sheet {
                sessionOrigin = oldValue?.agent
            } else {
                sessionOrigin = nil
            }
            if sheet?.isSettings != true {
                expireSettingsHandoff()
                settingsOrigin = nil
                settingsTarget = nil
            } else if oldValue?.isSettings != true {
                settingsOrigin = oldValue?.agent
                settingsTarget = settingsOrigin.flatMap(settingsRecipient)
            } else if settingsHandoff != nil {
                // Superseding navigation must not run a previously queued action.
                expireSettingsHandoff()
            }
        }
    }
    private var promptSubscription: AnyCancellable?
    private(set) var prompts: [WorkspaceNotice] = []
    // Live model choices and secret requests are absent from the paged history.
    var activityCounts: NativeEventCounts {
        var counts = host.events.counts
        if host.hasLiveSnapshot {
            counts.questions += host.snapshot?.modelRequests.count ?? 0
            counts.approvals += inbox.secrets.pending.count
        }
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
         awake: StayAwakeSession? = nil, noticeDelivery: Notices.Delivery? = nil,
         updates: HomebrewUpdateStore? = nil) {
        self.updates = updates ?? HomebrewUpdateStore()
        self.welcomeDefaults = welcomeDefaults
        notices = Notices(defaults: welcomeDefaults, delivery: noticeDelivery ?? .system)
        widgets = WorkspaceWidgets(defaults: welcomeDefaults, awake: awake)
        let host = host ?? NativeHostStore()
        self.host = host
        personalInstructions = PersonalInstructions(host: host, demo: demo)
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
            widgets.extensions.bind(host, handoff: widgets.handoff) { [weak self] in
                guard let self else { return false }
                return !self.updateHandoff
            }
            host.addObserver { [weak self] snapshot in
                guard let self else { return }
                if self.home != self.host.home { self.home = self.host.home }
                self.reconcileWorkspaceSession(snapshot)
                self.updateWidgets(in: snapshot.homeID)
                self.reviewWelcome(snapshot)
                self.reviewLibraryOffer(snapshot)
            }
            providerConnections.bind(host: host) { [weak self] in
                guard let self else { return false }
                return !self.widgets.quitting && !self.updateHandoff
            }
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

        if provider.automaticUpdate != nil || providerConnections.updates.working?.rawValue == provider.id {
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
        guard host.isReady, !store.isStale, providerConnections.updates.working == nil,
              !snapshot.providers.contains(where: { $0.automaticUpdate != nil }) else { return }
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
            prompts = host.hasLiveSnapshot ? pending.map { WorkspaceNotice.prompt($0, home: self.home) } : []
            notices.update((store.snapshot?.attention.map(WorkspaceNotice.attention) ?? []) + prompts)
        }
        store.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            notices.update(snapshot.attention.map(WorkspaceNotice.attention) + prompts)
        }
        Task { await reconcile() }
    }

    func showInbox() { sheet = .activity }

    func showGitHubPanel() { sheet = .githubSetup }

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
        taskRevealSequence &+= 1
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

    func showNewSession() {
        guard !demo, setupHomeID == nil, host.hasLiveSnapshot else { return }
        sheet = .newSession
    }

    func cancelSessionPanel() {
        if case .newSession = sheet {
            sheet = sessionOrigin.map(WorkspaceSheet.agent)
        } else if case .conversations = sheet {
            sheet = nil
        }
    }

    /// History reads the host's session directory independently of the graph.
    /// A rejected portfolio must leave a route back to a healthy session.
    var canOpenHistory: Bool {
        guard !demo, home == host.home, setupHomeID == nil, !findingAgent, sheet == nil else { return false }
        if store.counts != nil { return true }
        guard let snapshot = host.snapshot, snapshot.workspaceSessionID != nil else { return false }
        return snapshot.validSessionDirectory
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
        if let node = host.snapshot?.draftNode(target) {
            chatSelection.showPrimary()
            showAgent(node)
            return true
        }
        guard let task = snapshot.tasks.first(where: { $0.nativeTarget == target }) else { return false }
        return showConversation(WorkerChatTarget(task: task, statePath: snapshot.statePath))
    }

    // Search is a conversation picker. Recheck the exact assignment instead
    // of following a reused row key or changing the graph to reveal it.
    func openSearchResult(_ node: GraphNode, in snapshot: PortfolioSnapshot) {
        guard let current = store.snapshot,
              let match = GraphModel(current).byID[node.id],
              match.hostAgent?.target == node.hostAgent?.target,
              GraphAgentSelection(node: node).matches(match) else { return }
        if let target = node.hostAgent?.target, !demo, chat.agent(for: target)?.target != target { return }
        showAgent(node, in: snapshot)
    }

    // Don't route a click from an outgoing session into its replacement.
    // Within the same session, AgentModal still validates the exact assignment.
    func showAgent(_ node: GraphNode, in snapshot: PortfolioSnapshot) {
        guard let current = store.snapshot, snapshot.home == current.home,
              snapshot.primary?.nativeTarget?.conversationID == current.primary?.nativeTarget?.conversationID else { return }
        showAgent(node)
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
            saved.workspaceTab = .transcript
            saved.resumeVisit = nil
            saved.searchDetail = nil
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

    init() { AstraTypography.install() }

    var body: some Scene {
        WindowGroup("Multplx", id: "workspace", for: WorkspaceWindow.self) { _ in
            WorkspaceView(workspace: workspace, registerWindow: statusMenu.register,
                          restoreStatusItem: statusMenu.restoreStatusItem)
                .astraWindowControls()
                .font(.astra(.body))
                #if MULTPLX_UI_TESTS
                .defaultAppStorage(workspace.widgetDefaults)
                #endif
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
                .disabled(workspace.filePreviews.isPresented || workspace.demo || workspace.updateHandoff || workspace.findingAgent ||
                          (workspace.sheet != nil && workspace.sheet?.agent == nil))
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
                    .disabled(workspace.filePreviews.isPresented || workspace.updateHandoff || workspace.setupHomeID != nil ||
                              (workspace.sheet != nil && workspace.sheet?.agent == nil))
                Group {
                    Button("Orchestrator", action: workspace.showPrimaryChat)
                        .keyboardShortcut("1")
                    Button("Tasks", action: workspace.showTasks).keyboardShortcut("3")
                    Button("Recenter", action: workspace.recenter)
                        .keyboardShortcut("0", modifiers: [.option, .command])
                }.disabled(workspace.filePreviews.isPresented || workspace.updateHandoff || workspace.setupHomeID != nil ||
                           workspace.sheet != nil || workspace.providerReviewTarget != nil ||
                           workspace.findingAgent || workspace.store.counts == nil)
                Button(workspace.sheet?.agent == nil ? "Search agents" : "Search threads") {
                    if workspace.sheet?.agent != nil { workspace.threadSearchRequest &+= 1 }
                    else { workspace.findingAgent = true }
                }.keyboardShortcut("f")
                    .disabled(workspace.filePreviews.isPresented || workspace.updateHandoff || workspace.setupHomeID != nil ||
                              (workspace.sheet != nil && workspace.sheet?.agent?.node.hostAgent == nil) ||
                              workspace.providerReviewTarget != nil || workspace.findingAgent || workspace.store.counts == nil)
                Button("Chat history", action: workspace.showHistory)
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                    .disabled(workspace.filePreviews.isPresented || workspace.updateHandoff || !workspace.canOpenHistory)
                Divider()
                Button("Workspace Activity", action: statusMenu.showWorkspaceActivity)
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(workspace.filePreviews.isPresented || workspace.updateHandoff)
                Button("Refresh workspace") { Task { await workspace.store.refresh() } }
                    .keyboardShortcut("r").disabled(workspace.demo || workspace.updateHandoff)
                Button("Reconnect Chat") { Task { await workspace.reconcile() } }
                    .disabled(workspace.demo || workspace.opening || workspace.updateHandoff)
            }
        }
        WindowGroup("Widget", id: WidgetWindow.sceneID, for: WidgetDestination.self) { $destination in
            WidgetWindow(workspace: workspace, destination: destination, registerFallback: statusMenu.registerFallback)
                .astraWindowControls()
                #if MULTPLX_UI_TESTS
                .defaultAppStorage(workspace.widgetDefaults)
                #endif
        }
        .defaultSize(width: 760, height: 560)
        .commandsRemoved()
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
    @State private var expandedWidget: WidgetBoardID?
    @State private var widgetInspector: WidgetInspector?
    @AppStorage(MacPreference.workspaceTheme.rawValue) private var theme = WorkspaceTheme.orbit
    @AppStorage(MacPreference.chatReadingWidth.rawValue) private var chatReadingWidth = ChatReadingWidth.comfortable
    @AppStorage(MacPreference.chatTextSize.rawValue) private var chatTextSize = ChatLayout.defaultTextSize

    var body: some View {
        let minimum = workspace.zoom.minimumContentSize(in: availableContent)
        let covered = workspace.sheet != nil || widgetInspector != nil || workspace.findingAgent ||
            workspace.providerReviewTarget != nil
        let widgetPresented = workspace.widgetOverlay != nil
        let homeCovered = covered || workspace.filePreviews.isPresented || widgetPresented
        home(covered: covered || widgetPresented, homeCovered: homeCovered)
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
        .background(AstraPresentationFocus(onMount: { anchor in
            workspace.overlayFocus.anchor = anchor
            workspace.filePreviews.focus.anchor = anchor
        }).allowsHitTesting(false))
        .onChange(of: covered) {
            if !covered { workspace.overlayFocus.restore() }
        }
        .onAppear { registerWindow(open) }
        .background {
            if !workspace.demo && !workspace.widgets.quitting && !workspace.updateHandoff {
                WidgetExtensionVisibility(changed: workspace.widgets.extensions.workspaceVisible)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay {
            if let target = workspace.providerReviewTarget {
                HomeProviderReview(workspace: workspace, connections: workspace.providerConnections,
                                   controller: workspace.chat, target: target)
                    .workspaceScale(workspace.zoom.scale)
            } else if workspace.findingAgent {
                agentFinder
            } else if workspace.sheet?.isNativeSheet == false || workspace.sessionOrigin != nil {
                presentation(in: viewport ?? minimum, inWindow: true)
            }
        }
        // An attached sheet can navigate directly to an in-window chat.
        // A late dismissal must never clear that new destination.
        .sheet(isPresented: workspace.filePreviews.suspending(Binding(get: {
            workspace.sheet?.isNativeSheet == true
        }, set: { presented in
            if !presented, workspace.sheet?.isNativeSheet == true {
                if workspace.sessionOrigin != nil { workspace.cancelSessionPanel() }
                else { workspace.sheet = nil }
            }
        }))) {
            if workspace.sheet?.isNativeSheet == true {
                presentation(in: viewport ?? minimum)
                    .font(.astra(.body))
            }
        }
        .modifier(WidgetWorkspaceLayer(workspace: workspace))
        .filePreviewLayer(workspace.filePreviews, store: workspace.store, host: workspace.host, scale: workspace.zoom.scale)
        .modifier(HomeUpdateHandoffLayer(workspace: workspace))
        .environment(workspace)
        .environment(workspace.host)
        .environment(workspace.store)
        .environmentObject(workspace.chat)
        .environment(\.openModelSettings, { workspace.sheet = .modelSetup })
        .readerViewport(scale: workspace.zoom.scale)
        .environment(\.chatReadingWidth, chatReadingWidth)
        .environment(\.chatTextSize, CGFloat(min(max(chatTextSize, ChatLayout.textSizes.lowerBound), ChatLayout.textSizes.upperBound)))
        .preferredColorScheme(theme == .orbit ? nil : .dark)
        .tint(.primary)
    }

    private func home(covered: Bool, homeCovered: Bool) -> some View {
        VStack(spacing: 0) {
            Group {
                OrbitHeader(workspace: workspace)
                connectionStatus
                if workspace.offeringLibrary, workspace.setupHomeID == nil, workspace.host.hasLiveSnapshot {
                    LibraryInvitation(workspace: workspace)
                }
            }
            .disabled(expandedWidget != nil)
            .accessibilityHidden(expandedWidget != nil)
            if let homeID = workspace.setupHomeID {
                welcome(homeID)
            } else {
                WorkspacePortfolio(workspace: workspace, covered: homeCovered,
                                   hasChatDraft: $hasChatDraft,
                                   expandedWidget: $expandedWidget, widgetInspector: $widgetInspector)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(covered)
        .allowsHitTesting(!covered)
        // Group the native graph with Home before hiding it. Otherwise
        // AppKit can route a search result's accessibility hit to the graph.
        .accessibilityElement(children: covered ? .ignore : .contain)
        .accessibilityHidden(covered)
        // At fractional zoom a hidden group can still receive accessibility
        // hits. Prioritize the foreground surface over mounted backgrounds.
        .accessibilitySortPriority(homeCovered ? 0 : 1)
        .modifier(HomeUpdateLayer(workspace: workspace, covered: covered || expandedWidget != nil))
        .overlay { WidgetInspectorOverlay(selection: $widgetInspector) }
        .onChange(of: workspace.sheet?.id) { _, id in
            if id != nil { widgetInspector = nil }
            workspace.filePreviews.close()
        }
        .onChange(of: workspace.displayedSessionID) {
            widgetInspector = nil
            expandedWidget = nil
            // reconcileWorkspaceSession owns finder dismissal, including
            // the interval between a search switch and its source read.
        }
    }

    private func presentation(in size: CGSize, inWindow: Bool = false) -> some View {
        OrbitSheet(workspace: workspace, viewport: size,
                   hasDraft: hasChatDraft || workspace.chatSelection.hasWorkerDraft,
                   restoreStatusItem: restoreStatusItem, inWindow: inWindow)
    }

    private var agentFinder: some View {
        ZStack {
            AstraModalBackdrop { workspace.findingAgent = false }
            if let snapshot = workspace.store.snapshot {
                OrbitFinder(model: GraphModel(snapshot, visibility: workspace.host.graphVisibility.pending),
                            presented: $workspace.findingAgent,
                            open: { workspace.openSearchResult($0, in: snapshot) })
                    .frame(maxWidth: 530)
                    .workspaceDialog("orbit-agent-finder")
                    .workspaceScale(workspace.zoom.scale)
                    .padding(20)
            }
        }
    }

    private func welcome(_ homeID: String) -> some View {
        ProviderWelcomePane(connections: workspace.providerConnections,
                            onSkip: { workspace.finishWelcome(homeID: homeID) },
                            onReady: { workspace.finishWelcome(homeID: homeID) })
    }

    @ViewBuilder private var connectionStatus: some View {
        if let problem = workspace.navigationProblem {
            HStack {
                Text(problem).textSelection(.enabled)
                AstraIconButton("Dismiss", icon: "x") { workspace.navigationProblem = nil }
            }.buttonStyle(AstraButtonStyle())
        }
        if workspace.demo {
            Text("Sample workspace · Read only").font(.astra(.caption)).padding(5)
        }
        if let recovery = workspace.updatePrompt.recovery {
            HomeUpdateRecovery(workspace: workspace, message: recovery)
        } else if let error = workspace.displayedStartupError ?? workspace.store.error {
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

/// Only the window can resize the orbit. Banners, queue changes and incoming
/// messages share a bounded dock instead of moving the projection or camera.
struct WorkspaceDockLayout {
    static let preferredGutter: CGFloat = 24
    let inset: CGFloat
    let gutter: CGFloat
    var height: CGFloat { inset - gutter }

    init(availableHeight: CGFloat, demo: Bool) {
        // At the minimum window size, leave 327 pt of graph below the header.
        // Give the full editor priority over the bottom margin on short displays.
        inset = demo ? 0 : min(320, max(0, floor(availableHeight * 0.32)))
        gutter = min(Self.preferredGutter, max(0, inset - 144))
    }
}

/// Keep frequent portfolio updates out of the enclosing window and sheet presenters.
private struct WorkspacePortfolio: View {
    @Bindable var workspace: Workspace
    let covered: Bool
    @Binding var hasChatDraft: Bool
    @Binding var expandedWidget: WidgetBoardID?
    @Binding var widgetInspector: WidgetInspector?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if let snapshot = workspace.store.snapshot {
            GeometryReader { viewport in
                let dock = WorkspaceDockLayout(availableHeight: viewport.size.height, demo: workspace.demo)
                OrbitGraph(snapshot: snapshot, paused: covered || expandedWidget != nil || phase != .active,
                           findAgent: $workspace.findingAgent, filters: $workspace.orbitFilters,
                           focus: workspace.graphFocus,
                           resetSequence: workspace.resetSequence, hasLiveProjection: workspace.store.hasLiveProjection,
                           onOpen: { workspace.showAgent($0, in: snapshot) })
                    .padding(.bottom, dock.inset)
                    .overlay(alignment: .bottom) {
                        if !workspace.demo {
                            OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: $hasChatDraft,
                                          maximumHeight: dock.height,
                                          preferredInset: WorkspaceDockLayout.preferredGutter - dock.gutter)
                                .frame(maxHeight: dock.height, alignment: .bottom)
                                .padding(.bottom, dock.gutter)
                        }
                    }
            }
            .disabled(expandedWidget != nil)
            .allowsHitTesting(expandedWidget == nil)
            .accessibilityHidden(expandedWidget != nil)
            .overlay {
                OrbitTaskTile(workspace: workspace, snapshot: snapshot, expanded: $expandedWidget,
                              inspector: $widgetInspector, covered: covered)
                    .disabled(workspace.widgets.quitting)
            }
            .id(snapshot.home)
            .id(workspace.displayedSessionID)
        } else if workspace.displayedStartupError == nil && workspace.store.error == nil {
            WorkspaceLoading("Opening workspace…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                AstraIcon("network", size: 34)
                Text("Workspace unavailable").font(.astra(.headline))
            } description: {
                Text("Check the connection in Settings.").font(.astra(.body))
            }
        }
    }
}

struct OrbitHeader: View {
    let workspace: Workspace

    var body: some View {
        OrbitHeaderLayout {
            Button(action: workspace.recenter) {
                WorkspaceBrand(scope: "workspace")
                    .frame(height: WorkspaceToolbarLayout.actionHeight)
                    .contentShape(Rectangle())
                    .accessibilityHidden(true)
            }
            .astraButtonStyle(.plain)
            .help("Recenter the graph and reset pan, zoom and tilt (⌥⌘0)")
            .disabled(!ready)
            .accessibilityIdentifier("workspace-recenter")
            .accessibilityLabel("Recenter")
            .accessibilityValue("Multplx")
            OrbitInboxButton(workspace: workspace)
            actions
        }
        .padding(.horizontal, 28)
        .frame(height: 60)
    }

    private var ready: Bool { workspace.setupHomeID == nil && workspace.store.counts != nil }

    private var actions: some View {
        HStack(spacing: 0) {
            if !workspace.demo {
                HomeUpdateButton(workspace: workspace)
                WorkspaceToolbarButton(symbol: "new-session", label: "New session", action: workspace.showNewSession)
                    .disabled(!ready || !workspace.host.hasLiveSnapshot)
                    .accessibilityIdentifier("workspace-new-session")
                NewThreadButton(workspace: workspace, selection: nil) {
                    AstraIcon("plus", size: 18)
                        .frame(width: WorkspaceToolbarLayout.actionWidth, height: WorkspaceToolbarLayout.actionHeight)
                        .contentShape(Rectangle())
                }
                .astraButtonStyle(.plain)
                .astraSelection(false)
                .accessibilityIdentifier("workspace-new-thread")
            }
            WorkspaceToolbarButton(symbol: "search", label: "Search agents", help: "Search agents (⌘F)") {
                workspace.findingAgent = true
            }
            .disabled(!ready)
            .accessibilityIdentifier("workspace-find-agent")
            if !workspace.demo {
                WorkspaceToolbarButton(symbol: "history", label: "Chat history", help: "Chat history (⇧⌘H)",
                                       action: workspace.showHistory)
                    .disabled(!workspace.canOpenHistory)
                    .accessibilityIdentifier("workspace-history")
                WorkspaceToolbarButton(symbol: "settings", label: "Workspace settings", help: "Settings (⌘,)") {
                    workspace.sheet = .setup
                }.accessibilityIdentifier("workspace-setup")
            }
        }
        .foregroundStyle(.primary.opacity(0.82))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace actions")
    }
}

private extension View {
    func workspaceDialog(_ id: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return background(AstraStyle.base)
            .clipShape(shape)
            .contentShape(shape)
            .overlay { shape.strokeBorder(AstraStyle.line).allowsHitTesting(false) }
            .shadow(color: .black.opacity(0.22), radius: 28, y: 10)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(id)
    }
}

struct OrbitSheet: View {
    @Bindable var workspace: Workspace
    let viewport: CGSize
    let hasDraft: Bool
    let restoreStatusItem: () -> String

    // A New Session confirmation can be attached above the existing chat.
    // Keep its exact editor, scroll position and panels mounted until commit.
    var inWindow = false

    static func size(in viewport: CGSize) -> CGSize {
        CGSize(width: floor(viewport.width * 0.92), height: floor(viewport.height * 0.92))
    }

    private var logicalViewport: CGSize {
        CGSize(width: viewport.width / workspace.zoom.scale, height: viewport.height / workspace.zoom.scale)
    }

    var body: some View {
        ZStack {
            if let selection = workspace.mountedAgent ?? (inWindow ? workspace.sessionOrigin : nil) {
                let covered = workspace.sheet?.isSettings == true || workspace.sessionOrigin != nil ||
                    workspace.filePreviews.isPresented || workspace.widgetOverlay != nil
                agentLayer(selection, covered: covered)
                    .disabled(covered)
                    .allowsHitTesting(!covered)
                    .accessibilityHidden(covered)
                    .accessibilitySortPriority(covered ? 0 : 1)
                    .opacity(workspace.sheet?.isSettings == true ? 0 : 1)
            }
            if let sheet = workspace.sheet, sheet.agent == nil, !inWindow || !sheet.isNativeSheet {
                if sheet.isSettings {
                    settings(sheet)
                        .background(AstraPresentationFocus().allowsHitTesting(false))
                } else {
                    destination(sheet)
                        .background(AstraPresentationFocus().allowsHitTesting(false))
                        .id(sheet.id)
                }
            }
        }
    }

    private func agentLayer(_ selection: GraphAgentSelection, covered: Bool) -> some View {
        Group {
            if let snapshot = workspace.store.snapshot {
                let model = GraphModel(snapshot, visibility: workspace.host.graphVisibility.pending)
                let editor = selection.node.threadDraft.flatMap { workspace.host.snapshot?.draftNode($0.target) }
                AgentModal(selection: selection, current: model.byID[selection.node.id] ?? editor,
                           model: model, snapshot: snapshot, readOnly: workspace.demo,
                           stale: !workspace.store.hasLiveProjection, submissions: workspace.submissions,
                           send: workspace.send, answer: workspace.answer,
                           focus: { workspace.centerAgent(selection.node.id) }, openTask: workspace.showTask)
            } else { unavailable() }
        }
        .agentWindow(scale: workspace.zoom.scale, covered: covered)
    }

    @ViewBuilder private func destination(_ sheet: WorkspaceSheet) -> some View {
        let size = Self.size(in: logicalViewport)
        Group {
            switch sheet {
            case .activity:
                OrbitInbox(workspace: workspace, maximumHeight: size.height)
                    .frame(width: min(700, size.width))
            case .newSession:
                NewSessionView(workspace: workspace)
                    .frame(width: min(530, size.width))
                    .frame(maxHeight: size.height)
            case .conversations:
                if workspace.home != nil {
                    ConversationHistory(workspace: workspace)
                        .frame(width: min(530, size.width))
                        .frame(maxHeight: size.height)
                } else { unavailable().astraModalClose { workspace.sheet = nil } }
            default:
                largeSheet(sheet)
                    .frame(width: size.width, height: size.height)
                    .astraModalClose { workspace.sheet = nil }
            }
        }
        .workspaceScale(workspace.zoom.scale)
    }

    private func settings(_ sheet: WorkspaceSheet) -> some View {
        let section: SetupSection
        var review: ChatHarness?
        switch sheet {
        case .accountReview(let provider):
            section = .models
            review = provider
        case .approvedSettings:
            // Avoid mounting Preferences and starting unrelated reads before
            // the approved destination appears. Run actions in RuntimeSetup.
            if case .section(let destination) = workspace.settingsHandoff?.action, !destination.isLink {
                section = destination
            } else {
                section = .preferences
            }
        case .setup where workspace.personalInstructions.hasUnsavedChanges:
            section = .instructions
        case .modelSetup: section = .models
        case .librarySetup: section = .library
        case .githubSetup: section = .github
        default: section = .chat
        }
        return RuntimeSetup(workspace: workspace, restoreStatusItem: restoreStatusItem,
                            section: section, displayLimit: viewport, reviewProvider: review,
                            onClose: workspace.closeSettings)
            .background(AstraStyle.base.ignoresSafeArea())
    }

    @ViewBuilder private func largeSheet(_ sheet: WorkspaceSheet) -> some View {
        switch sheet {
        case .reviewGroup(let group, let key, let route):
            ReviewInspector(workspace: workspace, key: key, group: group,
                            close: { workspace.sheet = nil }, noticeRoute: route)
                .padding(24)
                .onExitCommand { workspace.sheet = nil }
        case .tasks:
            if let snapshot = workspace.store.snapshot {
                if workspace.missingTask { unavailable(task: true) }
                else { tasks(snapshot) }
            } else { unavailable() }
        default:
            EmptyView()
        }
    }

    private func unavailable(task: Bool = false) -> some View {
        VStack(spacing: 14) {
            Text(task ? "Task no longer available" : "Workspace unavailable")
                .font(.astra(.title3, weight: .bold)).textSelection(.enabled)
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
                Text("Tasks").font(.astra(.title3, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                TaskBoardToolbar(snapshot: snapshot, store: workspace.store,
                                 readOnly: workspace.demo, filter: $workspace.filter,
                                 previews: workspace.filePreviews)
                WorkspaceToolbarButton(symbol: "x", label: "Close tasks") { workspace.sheet = nil }
                    .keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 22).frame(height: 62)
            Divider()
            TaskBrowser(snapshot: snapshot, store: workspace.store,
                        selected: $workspace.selected, filter: $workspace.filter,
                        showAgent: { workspace.openTaskChat($0, in: snapshot) },
                        revealSequence: workspace.taskRevealSequence)
        }.astraPanel().id(snapshot.primary?.nativeTarget?.conversationID)
    }
}
