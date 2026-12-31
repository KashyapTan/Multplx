import SwiftUI

struct WorkerChatTarget: Identifiable {
    let task: PortfolioTask
    let statePath: String?
    var id: String { task.id }
}

/// A primary notice hides the worker immediately. The interrupted recipient
/// stays separate from the visible composer and never authorizes a send.
struct ChatSelection {
    private(set) var worker: WorkerChatTarget?
    private(set) var interruptedWorker: WorkerChatTarget?
    private(set) var routeID = UUID()
    var hasWorkerDraft = false
    var selectedWorker: WorkerChatTarget? { worker }

    mutating func showPrimary() {
        guard let worker else { return }
        interruptedWorker = hasWorkerDraft ? worker : nil
        self.worker = nil
        routeID = UUID()
    }

    /// SwiftUI can report disappearance after the next composer has mounted,
    /// including a quick return to the same assignment.
    mutating func reportDraft(_ present: Bool, route: UUID, primary: (Bool) -> Void) {
        guard route == routeID else { return }
        if worker != nil { hasWorkerDraft = present }
        else { primary(present) }
    }

    @MainActor @discardableResult
    mutating func select(_ target: WorkerChatTarget, in chat: ChatController? = nil) -> Bool {
        guard let requested = target.task.nativeTarget, requested.taskID != "main" else { return false }
        if let chat, chat.agent(for: requested)?.target != requested { return false }
        let previous = worker ?? interruptedWorker
        let original = previous?.task.nativeTarget
        let sameOwner = original?.ownerID == requested.ownerID && original?.epoch == requested.epoch
        let returning = original.map {
            $0.belongsToAssignment(requested) && (sameOwner || chat?.displayedAgent(for: $0)?.target == requested)
        } ?? false
        if hasWorkerDraft && !returning {
            guard let original, let chat else { return false }
            // A confirmed recovery can rotate the attempt and migrate its shelf.
            let retained = chat.displayedAgent(for: original)?.target ?? original
            guard chat.drafts.canLeave(retained) else { return false }
        }
        if worker == nil || !returning { routeID = UUID() }
        worker = returning && sameOwner && hasWorkerDraft ? previous : target
        interruptedWorker = nil
        if !returning { hasWorkerDraft = chat?.drafts.hasInput(for: requested) == true }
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
    @State private var switchFailed = false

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
                    ContentUnavailableView {
                        Label {
                            Text("Assignment changed").font(.astra(.headline))
                        } icon: {
                            Image(systemName: "person.crop.circle.badge.exclamationmark")
                        }
                    } description: {
                        Text("Select the current assignment in Agents to continue.").font(.astra(.body))
                    }
                } else {
                    let route = selection.routeID
                    NativeChatConversation(controller: controller, agent: selected, writable: true,
                                           connections: providerConnections) { changed in
                        selection.reportDraft(changed, route: route) { hasDraft = $0 }
                    }
                    .id(route)
                    .environment(\.widgetConversationVisible, isSelected)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.astra(.body))
        .background(AstraStyle.base)
        .foregroundStyle(AstraStyle.text)
        .astraAlert("Couldn’t open this conversation", isPresented: $switchFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check the latest assignment and make sure the previous draft is saved.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(verbatim: selected?.name ?? worker?.task.title ?? "Orchestrator")
                .font(.astra(size: 19, weight: .semibold)).tracking(-0.45).lineLimit(1)
            if let agent = selected {
                HStack(spacing: 6) {
                    Circle().frame(width: 6, height: 6)
                    Text(verbatim: "\(agent.provider.capitalized) · \(agent.portfolioLabel)")
                    if let model = agent.actualModel { Text(verbatim: "· " + model) }
                    else if let requested = agent.requestedModel { Text(verbatim: "· Requested " + requested) }
                }
                .font(.astra(size: 12)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                .help("Requested model · \(agent.requestedModel ?? "Account default")\nEffective model · \(agent.actualModel ?? "Awaiting provider confirmation")")
            }
            Spacer(minLength: 0)
            HStack(spacing: worker == nil ? 0 : 6) {
                if let worker {
                    AstraIconButton("Open in Tasks", icon: "arrow-right") { onWorker(worker.id) }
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
                            if let target { switchFailed = !selection.select(target, in: controller) }
                            else { selection.showPrimary() }
                        }, showTask: onWorker, showAgents: showAgents, refresh: refresh)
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
    var resumeVisit: ResumePointsVisit?
    var connections: ProviderConnections?
    var inChatModal = false
    var draftPasteboard: NSPasteboard?
    var onDraftStateChanged: (Bool) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            if let agent {
                if writable {
                    if let workspace { WidgetChatPanel(workspace: workspace).id(agent.target.conversationID) }
                    ChatPendingMessages(controller: controller, agent: agent).chatConversationColumn()
                }
                transcript(agent)
                if agent.target.taskID == "main", let connections = connections ?? workspace?.providerConnections,
                   !controller.providerReady(agent) {
                    ChatConnection(connections: connections, provider: controller.suggestedHarness ?? .codex)
                        .disabled(!controller.hasLiveSnapshot || !writable)
                        .chatConversationColumn().padding(.vertical, 10)
                }
                if let warning = controller.snapshot?.providers.first(where: { $0.id == agent.provider })?.approvalWarning {
                    Text(verbatim: warning).font(.astra(.callout)).textSelection(.enabled)
                        .chatConversationColumn().padding(.vertical, 10)
                        .accessibilityIdentifier("chat-approval-warning")
                }
                if writable, controller.hasLiveSnapshot, let expiry = controller.usageDeniedUntil(agent) {
                    UsageDenialNotice(expiry: expiry, providerID: agent.provider, connections: connections ?? workspace?.providerConnections,
                                      refresh: controller.refresh)
                        .chatConversationColumn().padding(.bottom, 8)
                }
                // A submission scrolls to the end of the transcript. Keep
                // that edge clear of the controls even before the reply.
                ChatSessionControls(controller: controller, agent: agent, writable: writable)
                    .chatConversationColumn().padding(.top, 8)
            } else {
                Spacer()
                if let problem = controller.problem {
                    Text(problem).foregroundStyle(.orange).textSelection(.enabled).chatConversationColumn()
                    AstraIconButton("Check again", icon: "refresh") { Task { await controller.refresh() } }
                } else {
                    WorkspaceLoading("Opening workspace")
                }
                Spacer()
            }
            if writable, let agent, agent.isFailedWorker {
                let drafts = controller.drafts.drafts(for: agent.target)
                if drafts.edit == nil {
                    HStack {
                        if agent.hasPausedAssignment {
                            if agent.projectProfileOverlap == true {
                                Text("Resume uses the same checkout.")
                            }
                            if drafts.draft.hasContent {
                                Text("Your unsent draft stays here.")
                            }
                        } else {
                            Text(drafts.draft.hasContent
                                 ? "This worker failed. Your unsent draft stays here."
                                 : "This worker failed and can’t receive new messages.")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if let workspace, let main = controller.main {
                            Button("Open orchestrator") { _ = workspace.showAgent(main.target) }
                                .disabled(!controller.hasLiveSnapshot || !controller.drafts.canLeave(agent.target))
                                .accessibilityIdentifier("failed-worker-orchestrator")
                        }
                    }
                    .font(.astra(.callout)).buttonStyle(AstraButtonStyle())
                    .chatConversationColumn().padding(.bottom, 16)
                }
            }
            if writable, agent.map({ controller.showsComposer(for: $0) }) ?? true {
                ChatQueueComposer(controller: controller, agent: agent, canSend: agent.map(controller.canDisplaySend) ?? false,
                                  onDraftStateChanged: onDraftStateChanged, inChatModal: inChatModal)
                    .chatConversationColumn().padding(.bottom, inChatModal ? 20 : 25)
            }
        }
        .font(.astra(.body))
        .chatReferenceSurface()
        .modelRequestSheet(decisions: controller.modelDecisions)
    }

    private func transcript(_ agent: NativeAgent) -> some View {
        let transcript = controller.transcript(for: agent)
        let messages = ChatTranscript.withPendingWork(transcript, for: agent)
        let saved = writable ? [] : ReadOnlyChatDraft.saved(for: agent, in: controller)
        let questions = controller.questions(for: agent)
        let modelRequests = controller.snapshot?.modelRequests.filter { $0.target == agent.target } ?? []
        return GeometryReader { geometry in
            ChatTranscriptReader(visit: resumeVisit, messages: messages,
                                 submissions: controller.drafts.drafts(for: agent.target)) {
                VStack(alignment: .leading, spacing: 20) {
                    if agent.historyTruncated { EarlierMessagesNotice() }
                    if agent.awaitingModel {
                        Text("Choose a model in Inbox to start this task.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    } else if messages.isEmpty && questions.isEmpty && modelRequests.isEmpty && saved.isEmpty,
                              !agent.historyTruncated && !agent.hasPausedMessages && !agent.isFailedWorker {
                        Text(agent.target.taskID == "main" || agent.isIndividual
                             ? "What would you like to work on?" : "No messages yet")
                            .font(.astra(size: 23, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("chat-empty-prompt")
                    }
                    ChatMessageRows(messages: messages, assistant: agent.name, lazyHistorySpacing: 20,
                                    resumeViewport: resumeVisit == nil ? nil : geometry.size.height,
                                    restoredMessage: resumeVisit?.restoredMessage) { message in
                        if writable {
                            ConversationMessageActions(controller: controller, agent: agent, message: message)
                        }
                    }
                    .filePreviewLinks(for: agent.target)
                    if let workspace {
                        CompanionGitHubCards(workspace: workspace, agent: agent)
                        ChatInboxLink(workspace: workspace, target: agent.target)
                    }
                    ForEach(modelRequests) { request in
                        ModelRequestButton(request: request, controller: controller).disabled(!writable)
                    }
                    ForEach(questions, id: \.chatIdentity) { question in
                        ChatPromptView(question: question, agent: agent, controller: controller)
                            .disabled((!writable || !controller.hasLiveSnapshot) && question.status != "uncertain")
                    }
                    ForEach(saved) { draft in
                        ReadOnlyChatDraftRow(draft: draft) {
                            draft.copy(for: agent, in: controller, to: draftPasteboard ?? .general)
                        }
                    }
                }
                // Measure actual content before the viewport adds blank space.
                // Pending questions and cards also need to stay clear of the tray.
                .transformAnchorPreference(key: ChatTrayAnchor.self, value: .bottom) { item, bottom in
                    if item?.id == messages.last?.id { item?.transcriptEnd = bottom }
                }
                .transformAnchorPreference(key: AnswerSelectionAnchor.self, value: .bounds) { item, bounds in
                    item?.transcript = bounds
                }
                .chatConversationColumn(gutter: .reserved)
                .padding(.vertical, 30)
                .frame(minHeight: geometry.size.height, alignment: messages.isEmpty ? .center : .top)
            }
            .chatMessageSurface()
            .chatAppearance()
        }
    }
}

/// Approvals stay in Inbox. Only advertise requests from this conversation.
struct ChatInboxLink: View {
    let workspace: Workspace
    let target: NativeTarget

    var body: some View {
        let count = workspace.application.pendingCount(for: target)
        if count > 0 {
            let title = count == 1 ? "Review 1 request in Inbox" : "Review \(count) requests in Inbox"
            Button { workspace.showInbox() } label: {
                AstraLabel(title, icon: "inbox")
            }
            .buttonStyle(AstraButtonStyle())
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityIdentifier("chat-inbox-requests")
            .help("Open Inbox to review changes requested by this agent")
        }
    }
}

struct ChatConnection: View {
    @ObservedObject var connections: ProviderConnections
    let provider: ChatHarness

    var body: some View {
        if provider == .codex || connections.availableProviders.contains(provider) {
            ProviderSetupControls(connections: connections, context: .chat, provider: provider)
        } else {
            Text("\(provider.displayName) is unavailable. Review the provider in Settings.")
                .font(.astra(.callout)).foregroundStyle(.secondary)
        }
    }
}
