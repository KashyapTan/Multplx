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

enum WorkspaceSheet: Identifiable {
    case setup, conversations
    var id: Self { self }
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
    var sheet: WorkspaceSheet?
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

    func start(navigate: @escaping (String?) -> Void) {
        notices.navigate = navigate
        guard run == nil, !demo else { return }
        if (try? PortfolioRuntime.defaultExecutable()) == nil { sheet = .setup }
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

    func send(_ text: String, to recipient: ChatRecipient, attachments: [ChatAttachment]) async throws {
        guard !demo else { throw WorkspaceFailure("Sample workspace is read-only.") }
        guard let home, let path = store.snapshot?.home,
              URL(fileURLWithPath: path).resolvingSymlinksInPath() == home else {
            throw WorkspaceFailure("The dashboard and chat are connected to different homes. Check Workspace setup.")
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
            WorkspaceView(workspace: workspace, registerWindow: statusMenu.register)
        } defaultValue: {
            .main
        }
        .defaultSize(width: 1130, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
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
        Settings { NotificationSettings(notices: workspace.notices) }
    }
}

private struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    let registerWindow: (OpenWindowAction) -> Void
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
                    Button("Workspace setup") { workspace.sheet = .setup }
                }.padding(12).background(.primary.opacity(0.06))
            }
            if let snapshot = workspace.store.snapshot {
                ZStack {
                    if workspace.demo && workspace.tab == .chat {
                        ContentUnavailableView("Sample workspace", systemImage: "bubble.left",
                            description: Text("Open Multplx normally to connect your conversation."))
                    } else if !workspace.demo {
                        ChatView(controller: workspace.chat,
                                 workers: snapshot.active.map { WorkerChatTarget(task: $0, statePath: snapshot.statePath) },
                                 onWorker: workspace.showTask, onHistory: { workspace.sheet = .conversations },
                                 onWorkerMessage: workspace.send)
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
                         onHistory: { workspace.sheet = .conversations })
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
                WorkspaceNavigation(selection: $workspace.tab)
            }
            ToolbarItemGroup {
                if !workspace.demo {
                    Button { workspace.sheet = .conversations } label: { Image(systemName: "clock.arrow.circlepath") }
                        .help("Conversation history").accessibilityLabel("Conversation history")
                        .disabled(workspace.home == nil)
                    Button { workspace.sheet = .setup } label: {
                        Image(systemName: workspace.startupError != nil || workspace.diagnosticsWarning != nil
                              || workspace.report?.problems.isEmpty == false
                              ? "wrench.and.screwdriver" : "slider.horizontal.3")
                    }
                        .help("Workspace setup").accessibilityLabel("Workspace setup")
                        .accessibilityIdentifier("workspace-setup")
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
        .onAppear { registerWindow(open) }
        .sheet(item: $workspace.sheet) { sheet in
            switch sheet {
            case .setup:
                RuntimeSetup(workspace: workspace)
            case .conversations:
                if let home = workspace.home {
                    ConversationHistory(home: home, controller: workspace.chat) {
                        workspace.tab = .chat
                    }
                }
            }
        }
    }
}

private struct WorkspaceNavigation: View {
    @Binding var selection: SectionTab

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SectionTab.allCases) { tab in
                Button { selection = tab } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 16, height: 16)
                        Text(tab.rawValue)
                            .font(.callout.weight(.medium))
                    }
                    .foregroundStyle(selection == tab ? .primary : .secondary)
                    .frame(width: 84, height: 26)
                    .background {
                        if selection == tab {
                            Capsule().fill(.background)
                                .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.rawValue)
                .accessibilityIdentifier("workspace-tab-\(tab.rawValue.lowercased())")
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.primary.opacity(0.07), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace navigation")
    }
}

private extension View {
    func visibleTab(_ visible: Bool) -> some View {
        opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible).disabled(!visible)
    }
}
