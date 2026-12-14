import SwiftUI

struct WorkerChatTarget: Identifiable {
    let task: PortfolioTask
    let statePath: String?
    var id: String { task.id }
}

/// Drafts belong to the controller's per-assignment shelf. Changing the
/// displayed conversation neither submits a draft nor changes its recipient.
struct ChatSelection {
    private(set) var worker: WorkerChatTarget?
    private(set) var showingWorker = false
    var hasWorkerDraft = false
    var selectedWorker: WorkerChatTarget? { showingWorker ? worker : nil }

    mutating func showPrimary() {
        showingWorker = false
        worker = nil
    }

    @discardableResult
    mutating func select(_ target: WorkerChatTarget) -> Bool {
        guard target.task.nativeTarget != nil else { return false }
        worker = target
        showingWorker = true
        return true
    }
}

struct ChatView: View {
    @ObservedObject var controller: ChatController
    let snapshot: PortfolioSnapshot?
    @Binding var sidebarVisible: Bool
    @Binding var project: String?
    let showAgents: (String?) -> Void
    let refresh: () async -> Void
    var onWorker: (String) -> Void = { _ in }
    var onHistory: ((ChatHarness) -> Void)? = nil
    var onWorkerMessage: ((String, ChatRecipient, [ChatAttachment]) async throws -> Void)? = nil
    let extendsTitlebar: Bool
    let isSelected: Bool
    @Binding var hasDraft: Bool
    @Binding var selection: ChatSelection
    var providerConnections: ProviderConnections?
    var settingsEnvironment = PortfolioRuntime.environment
    @Environment(\.openModelSettings) private var openModelSettings
    @Environment(\.displayScale) private var displayScale
    @State private var newTask = false

    private var worker: WorkerChatTarget? { selection.selectedWorker }

    private var selected: NativeAgent? {
        guard let worker else { return controller.main }
        return worker.task.nativeTarget.flatMap(controller.displayedAgent)
    }

    var body: some View {
        HStack(spacing: 0) {
            if sidebarVisible { workerSidebar }
            VStack(spacing: 0) {
                header
                if worker != nil && selected == nil {
                    ContentUnavailableView("Assignment changed", systemImage: "person.crop.circle.badge.exclamationmark",
                                           description: Text("Select the current assignment in Agents to continue."))
                } else {
                    NativeChatConversation(controller: controller, agent: selected, writable: true,
                                           connections: providerConnections) { changed in
                        if worker == nil { hasDraft = changed }
                        else { selection.hasWorkerDraft = changed }
                    }
                    .id(selected?.id ?? "main")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(AstraStyle.base)
        .foregroundStyle(AstraStyle.text)
        .sheet(isPresented: $newTask) { TaskCreationSheet() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(verbatim: selected?.name ?? worker?.task.title ?? "Orchestrator")
                .font(.system(size: 19, weight: .semibold)).tracking(-0.45).lineLimit(1)
            if let agent = selected {
                HStack(spacing: 6) {
                    Circle().frame(width: 6, height: 6)
                    Text(verbatim: "\(agent.provider.capitalized) · \(agent.portfolioLabel)")
                    if let model = agent.actualModel { Text(verbatim: "· " + model) }
                    else if let requested = agent.requestedModel { Text(verbatim: "· Requested " + requested) }
                }
                .font(.system(size: 12)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                .help("Requested model · \(agent.requestedModel ?? "Account default")\nEffective model · \(agent.actualModel ?? "Awaiting provider confirmation")")
            }
            Spacer(minLength: 0)
            if let worker {
                Button("Open task details") { onWorker(worker.id) }.buttonStyle(AstraButtonStyle())
                Button("Done") { selection.showPrimary() }.buttonStyle(AstraButtonStyle())
            } else if let openModelSettings {
                WorkspaceToolbarButton(symbol: "settings", label: "Models and accounts", action: openModelSettings)
                    .accessibilityIdentifier("chat-model-settings")
            }
            if let onHistory {
                WorkspaceToolbarButton(symbol: "history", label: "Conversation history") {
                    onHistory(controller.suggestedHarness ?? .codex)
                }
                .accessibilityIdentifier("chat-history")
            }
        }
        .padding(.leading, ChatLayout.columnInset)
        .padding(.trailing, WorkspaceToolbarLayout.trailingInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: WorkspaceToolbarLayout.chatHeaderHeight)
        .padding(.bottom, 1 / displayScale)
        .background(AstraStyle.card, ignoresSafeAreaEdges: [])
    }

    private var workerSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarHeading(scope: "chat", visible: $sidebarVisible)
                .frame(height: WorkspaceToolbarLayout.chatHeaderHeight)
                .padding(.bottom, 1 / displayScale)
            ChatSidebar(snapshot: snapshot, selection: worker?.id, project: $project,
                        select: { target in
                            if let target { selection.select(target) }
                            else { selection.showPrimary() }
                        }, showTask: onWorker, showAgents: showAgents, refresh: refresh) {
                newTask = true
            }
        }
        .frame(width: ChatLayout.sidebarWidth)
        .padding(.trailing, 1 / displayScale)
        .background(AstraStyle.rail.ignoresSafeArea(.container, edges: extendsTitlebar ? .top : []))
    }
}

/// The Chat tab and agent sheet share one native projection and composer.
struct NativeChatConversation: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent?
    let writable: Bool
    @Environment(Workspace.self) private var workspace: Workspace?
    var connections: ProviderConnections?
    var onDraftStateChanged: (Bool) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            if let agent {
                transcript(agent)
                if agent.target.taskID == "main", let connections, !controller.providerReady(agent) {
                    ChatConnection(connections: connections, provider: controller.suggestedHarness ?? .codex)
                        .disabled(!controller.isReady || !writable)
                        .chatConversationColumn().padding(.vertical, 10)
                }
                ChatSessionControls(controller: controller, agent: agent, writable: writable)
                    .chatConversationColumn()
            } else {
                Spacer()
                if let problem = controller.problem {
                    Text(problem).foregroundStyle(.orange).textSelection(.enabled).chatConversationColumn()
                    Button("Check again") { Task { await controller.refresh() } }.buttonStyle(AstraButtonStyle())
                } else {
                    WorkspaceLoading("Opening workspace")
                }
                Spacer()
            }
            if writable {
                ChatQueueComposer(controller: controller, agent: agent, canSend: agent.map(controller.canSend) ?? false,
                                  onDraftStateChanged: onDraftStateChanged)
                    .chatConversationColumn().padding(.bottom, 25)
            }
        }
    }

    private func transcript(_ agent: NativeAgent) -> some View {
        let messages = controller.transcript(for: agent)
        let questions = controller.questions(for: agent)
        return GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if agent.historyTruncated { EarlierMessagesNotice() }
                    if messages.isEmpty && questions.isEmpty && !agent.historyTruncated {
                        VStack(spacing: 10) {
                            Text(agent.target.taskID == "main" ? "What would you like to work on?" : "No messages yet")
                                .font(.system(size: 23, weight: .semibold))
                            if let account = controller.snapshot?.providers.first(where: { $0.id == agent.provider }),
                               controller.providerReady(agent) {
                                let display = ProviderAccount(account).display
                                Text(verbatim: "\(display) · \(agent.requestedModel ?? "Account default")")
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    ChatMessageRows(messages: messages, assistant: agent.name, lazyHistorySpacing: 24) { message in
                        if writable && controller.canSend(agent) {
                            ChatMessageActions(message: message, unavailable: ChatReplay.unavailableReason(for: message)) {
                                try await controller.replay($0, to: agent.target)
                            }
                        }
                    }
                    if let workspace { CompanionGitHubCards(workspace: workspace, agent: agent) }
                    ForEach(questions, id: \.chatIdentity) { question in
                        ChatPromptView(question: question, agent: agent, controller: controller)
                            .disabled(!writable && question.status != "uncertain")
                    }
                }
                .chatConversationColumn()
                .padding(.vertical, 30)
                .frame(minHeight: geometry.size.height, alignment: messages.isEmpty ? .center : .top)
            }
            .defaultScrollAnchor(.bottom)
        }
    }
}

private struct ChatConnection: View {
    @ObservedObject var connections: ProviderConnections
    let provider: ChatHarness

    var body: some View {
        VStack(spacing: 8) {
            if let detail = connections.message(provider) {
                Text(verbatim: detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if connections.active == provider {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel sign-in") { connections.cancel() }
                }
            } else if connections.status(provider) == .unavailable {
                Text("\(provider.displayName) is unavailable. Review the provider in Settings.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Button("Connect \(provider.displayName)") { connections.connect(provider) }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(connections.active != nil)
                    .accessibilityIdentifier("chat-connect")
            }
        }
        .frame(maxWidth: .infinity)
    }
}
