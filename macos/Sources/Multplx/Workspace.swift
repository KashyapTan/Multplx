import SwiftUI
import Combine

enum SectionTab: String, CaseIterable, Identifiable {
    case chat = "Chat", agents = "Agents", tasks = "Tasks"
    var id: Self { self }
    var icon: String {
        switch self {
        case .chat: "bubble.left.and.bubble.right"
        case .agents: "point.3.connected.trianglepath.dotted"
        case .tasks: "checklist"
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
    let chat = ChatController()
    let notices = Notices()
    var tab = SectionTab.chat
    var selected: String?
    var filter = TaskFilter()
    var history = false
    var setup = false
    var conversations = false
    private var promptSubscription: AnyCancellable?
    private(set) var prompts: [WorkspaceNotice] = []
    var attentionCount: Int { prompts.count + (store.snapshot?.attention.count ?? 0) }
    private var run: Task<Void, Never>?
    var home: URL?
    var checking = false
    var report: StartupReport?
    var startupError: String?
    var diagnosticsWarning: String?

    init(demo: Bool = CommandLine.arguments.contains("--demo")) {
        self.demo = demo
        store = PortfolioStore(preview: demo)
        if demo { tab = .agents }
        else { notices.install() }
    }

    func start(open: OpenWindowAction) {
        notices.navigate = { [weak self] key in
            if let key { self?.showTask(key) } else { self?.tab = .chat }
            open(id: "workspace")
            NSApp.activate(ignoringOtherApps: true)
        }
        guard run == nil, !demo else { return }
        setup = (try? PortfolioRuntime.defaultExecutable()) == nil
        promptSubscription = chat.$pendingPrompts.sink { [weak self] pending in
            guard let self else { return }
            prompts = pending.map { WorkspaceNotice.prompt($0, home: self.home) }
            notices.update((store.snapshot?.attention.map(WorkspaceNotice.attention) ?? []) + prompts)
        }
        store.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            notices.update(snapshot.attention.map(WorkspaceNotice.attention) + prompts)
        }
        Task { await reconcile() }
        run = Task { [store] in await store.run() }
    }

    func showTask(_ key: String) {
        selected = key
        filter = TaskFilter()
        history = store.snapshot?.tasks.first { $0.id == key }?.isHistory == true
        tab = .tasks
    }

    func send(_ text: String) async throws {
        guard !demo else { throw WorkspaceFailure("Sample workspace is read-only.") }
        guard let path = store.snapshot?.home, URL(fileURLWithPath: path).resolvingSymlinksInPath() == home else {
            throw WorkspaceFailure("The dashboard and chat are connected to different homes. Check Workspace setup.")
        }
        if !chat.status.canSend && chat.status.needsTerminal { throw ConsoleDraft(text: text) }
        try await chat.send(text)
    }

    func answer(_ item: PortfolioAttention, _ text: String) async throws {
        guard !demo else { throw WorkspaceFailure("Sample workspace is read-only.") }
        await store.refresh()
        guard let snapshot = store.snapshot, store.error == nil, !store.isStale else {
            throw WorkspaceFailure("Reconnect to confirm the current question before answering.")
        }
        try await send(snapshot.answerMessage(for: item, text: text))
    }
}

@main
@MainActor
struct MultplxApp: App {
    @State private var workspace = Workspace()

    var body: some Scene {
        Window("Multplx", id: "workspace") {
            WorkspaceView(workspace: workspace)
        }
        .defaultSize(width: 1130, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            CommandMenu("Navigate") {
                ForEach(SectionTab.allCases) { tab in
                    Button(tab.rawValue) { workspace.tab = tab }
                        .keyboardShortcut(KeyEquivalent(Character(String(SectionTab.allCases.firstIndex(of: tab)! + 1))))
                }
                Divider()
                Button("Refresh workspace") { Task { await workspace.store.refresh() } }
                    .keyboardShortcut("r").disabled(workspace.demo)
            }
        }
        MenuBarExtra {
            StatusPanel(workspace: workspace, notices: workspace.notices)
        } label: {
            let count = workspace.attentionCount
            Image(systemName: count > 0 ? "bell.badge.fill" : "point.3.connected.trianglepath.dotted")
                .accessibilityLabel("Multplx")
            if count > 0 { Text(String(count)) }
        }.menuBarExtraStyle(.window)
        Settings { NotificationSettings(notices: workspace.notices) }
    }
}

private struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    @Environment(\.openWindow) private var open
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingInbox = false

    var body: some View {
        VStack(spacing: 0) {
            if workspace.demo {
                Text("Sample workspace · Read only").font(.caption).padding(5)
            }
            if workspace.checking {
                HStack { ProgressView().controlSize(.small); Text("Checking previous sessions…") }.padding(8)
            }
            if let error = workspace.startupError ?? workspace.store.error {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button("Retry") { Task { await workspace.reconcile(); await workspace.store.refresh() } }
                }.padding(12).background(.primary.opacity(0.06))
            }
            if let warning = workspace.diagnosticsWarning {
                HStack {
                    Label(warning, systemImage: "exclamationmark.triangle").lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button("Workspace setup") { workspace.setup = true }
                }.padding(12).background(.primary.opacity(0.06))
            }
            if let snapshot = workspace.store.snapshot {
                ZStack {
                    if workspace.demo && workspace.tab == .chat {
                        ContentUnavailableView("Sample workspace", systemImage: "bubble.left",
                            description: Text("Open Multplx normally to connect your conversation."))
                    } else if !workspace.demo {
                        ChatView(controller: workspace.chat, workers: snapshot.active.map {
                            ChatWorker(id: $0.id, title: $0.title, status: $0.statusLabel, provider: $0.provider,
                                       statePath: $0.ownerHome.map { $0 + "/state" } ?? snapshot.statePath, taskID: $0.taskID)
                        }, onWorker: workspace.showTask, onHistory: { workspace.conversations = true })
                        .visibleTab(workspace.tab == .chat)
                    }
                    AgentGraphView(snapshot: snapshot, isReadOnly: workspace.demo, isStale: workspace.store.isStale, onMessage: workspace.send,
                                   onAnswer: workspace.answer, onOpenTask: workspace.showTask)
                        .visibleTab(workspace.tab == .agents)
                    TaskBrowser(snapshot: snapshot, store: workspace.store, readOnly: workspace.demo, selected: $workspace.selected,
                                filter: $workspace.filter, history: $workspace.history, answer: workspace.answer)
                        .visibleTab(workspace.tab == .tasks)
                }.animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: workspace.tab)
            } else if workspace.tab == .chat && workspace.home != nil {
                ChatView(controller: workspace.chat, workers: [], onWorker: workspace.showTask,
                         onHistory: { workspace.conversations = true })
            } else if workspace.store.error == nil {
                ProgressView("Opening workspace…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Workspace unavailable", systemImage: "rectangle.connected.to.line.below",
                    description: Text("Check the installed Multplx CLI and retry."))
            }
        }
        .frame(minWidth: 850, minHeight: 540)
        .environmentObject(workspace.chat)
        .tint(.primary)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $workspace.tab) {
                    ForEach(SectionTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 258)
            }
            ToolbarItemGroup {
                if !workspace.demo {
                    Button { workspace.conversations = true } label: { Image(systemName: "clock.arrow.circlepath") }
                        .help("Conversation history").accessibilityLabel("Conversation history")
                        .disabled(workspace.home == nil)
                    Button { workspace.setup = true } label: {
                        Image(systemName: workspace.startupError != nil || workspace.diagnosticsWarning != nil
                              || workspace.report?.problems.isEmpty == false
                              ? "wrench.and.screwdriver" : "slider.horizontal.3")
                    }
                        .help("Workspace setup").accessibilityLabel("Workspace setup")
                }
                if workspace.store.isStale && !workspace.demo {
                    Image(systemName: "clock.badge.exclamationmark").help("Showing the last available workspace update")
                }
                Button { showingInbox.toggle() } label: {
                    let count = workspace.attentionCount
                    HStack {
                        Image(systemName: count > 0 ? "bell.badge" : "bell")
                        if count > 0 { Text(String(count)) }
                    }
                }.help("Needs your attention").accessibilityLabel("Needs your attention")
                    .popover(isPresented: $showingInbox) {
                        VStack(alignment: .leading) {
                            if !workspace.prompts.isEmpty {
                                Button("Review orchestrator prompt") { showingInbox = false; workspace.tab = .chat }
                            }
                            Inbox(items: workspace.store.snapshot?.attention ?? []) {
                                showingInbox = false
                                workspace.showTask($0)
                            }
                        }.padding(16).frame(width: 340)
                    }
            }
        }
        .onAppear { workspace.start(open: open) }
        .sheet(isPresented: $workspace.setup) { RuntimeSetup(workspace: workspace) }
        .sheet(isPresented: $workspace.conversations) {
            if let home = workspace.home {
                ConversationHistory(home: home, controller: workspace.chat) {
                    workspace.tab = .chat
                }
            }
        }
    }
}

private extension View {
    func visibleTab(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible).disabled(!visible)
    }
}
