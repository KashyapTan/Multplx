import SwiftUI

struct WorkerChatTarget: Identifiable {
    let task: PortfolioTask
    let statePath: String?

    var id: String { task.id }
    var worker: ChatWorker {
        ChatWorker(id: id, title: task.title, status: task.statusLabel, provider: task.provider,
                   statePath: task.ownerState ?? task.ownerHome.map { $0 + "/state" } ?? statePath, taskID: task.taskID)
    }
}

/// A primary-chat deep link may interrupt a worker draft. Keep its composer mounted
/// with its original attempt and recipient until the user returns to it.
struct ChatSelection {
    private(set) var worker: WorkerChatTarget?
    private(set) var showingWorker = false
    var hasWorkerDraft = false
    var selectedWorker: WorkerChatTarget? { showingWorker ? worker : nil }

    mutating func showPrimary() {
        showingWorker = false
        if !hasWorkerDraft { worker = nil }
    }

    mutating func select(_ target: WorkerChatTarget) -> Bool {
        if worker?.id != target.id {
            guard !hasWorkerDraft else { return false }
            worker = target
        }
        showingWorker = true
        return true
    }
}

extension View {
    /// Keep drafts and provider sessions mounted, but expose only the active conversation to VoiceOver.
    func conversationLayer(visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .disabled(!visible)
            .accessibilityElement(children: .contain)
            .accessibilityHidden(!visible)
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
    @State private var newTask: GraphComposeRequest?
    @State private var blockedSwitch = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var console: ConsolePresentation?
    private var worker: WorkerChatTarget? { selection.selectedWorker }
    private var hasAnyDraft: Bool { hasDraft || selection.hasWorkerDraft }
    @State private var chosenHarness: ChatHarness?
    @State private var newChatConfirmation: ChatController.ManagedConversation?
    @State private var newChatUnavailable: String?
    @State private var earlierAnchor: ChatMessage.ID?
    @State private var isReadingEarlier = false

    private var selectedHarness: ChatHarness? {
        if let chosenHarness, controller.detectedHarnesses.contains(chosenHarness) { return chosenHarness }
        return controller.suggestedHarness
    }

    private struct ConsolePresentation: Identifiable {
        let id = UUID()
        let text: String?
        var existingOnly = false
    }

    var body: some View {
        HStack(spacing: 0) {
            if sidebarVisible {
                workerSidebar
                Rectangle()
                    .fill(.primary.opacity(ChatLayout.sidebarRuleOpacity))
                    .frame(width: 1 / displayScale)
                    .ignoresSafeArea(.container, edges: extendsTitlebar ? .top : [])
                    .accessibilityHidden(true)
            }
            VStack(spacing: 0) {
                conversationHeaderRow
                ZStack {
                    // Preserve the primary draft and the provider's live terminal when reading a worker.
                    VStack(spacing: 0) {
                        if let provider = controller.inlineProvider {
                            ProviderConsole(controller: controller, provider: provider).id(provider)
                        } else {
                            nativeConversation
                        }
                    }
                    .conversationLayer(visible: worker == nil)
                    if let target = selection.worker {
                        WorkerConversation(controller: controller, target: target, onSend: onWorkerMessage,
                                           hasDraft: $selection.hasWorkerDraft)
                            .id(target.id)
                            .conversationLayer(visible: worker != nil)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(ChatSessionPickerHost(active: isSelected && worker == nil))
        .background(AstraStyle.base)
        .foregroundStyle(AstraStyle.text)
        .sheet(item: $console) { panel in
            EmbeddedConsole(controller: controller, initialText: panel.text, existingOnly: panel.existingOnly)
        }
        .sheet(item: $newTask) { request in
            if let snapshot, let onWorkerMessage {
                GraphComposeSheet(request: request, workspaceHome: snapshot.home, onSend: onWorkerMessage)
            }
        }
        .alert("Finish your agent message", isPresented: $blockedSwitch) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(MessageComposer.draftChangeMessage)
        }
        .alert("Start a new chat?", isPresented: Binding(presenting: $newChatConfirmation),
               presenting: newChatConfirmation) { current in
            Button("Start New Chat") {
                guard !hasAnyDraft else { newChatUnavailable = MessageComposer.draftChangeMessage; return }
                controller.start(provider: .codex, replacing: current)
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("The current Codex conversation is saved in history. Multplx will end its idle session and start a new chat.")
        }
        .alert("New Chat", isPresented: Binding(presenting: $newChatUnavailable),
               presenting: newChatUnavailable) { _ in
            if !hasAnyDraft && controller.managedConversation == nil && controller.primaryProvider != nil {
                Button("Open Console") { console = ConsolePresentation(text: nil, existingOnly: true) }
            }
            Button("OK", role: .cancel) { }
        } message: { reason in
            Text(reason)
        }
    }

    @ViewBuilder private var nativeConversation: some View {
        conversation
        if let error = controller.error {
            AstraLabel(error, icon: "circle-alert")
                .font(.callout)
                .foregroundStyle(Color.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .chatConversationColumn()
                .padding(.bottom, 10)
                .textSelection(.enabled)
        }
        if let prompt = controller.pendingPrompts.first {
            ChatPromptView(prompt: prompt, controller: controller) { openConsole() }
                .id(prompt.id)
                .chatConversationColumn()
                .padding(.bottom, 12)
        } else if controller.needsNativeInput {
            Button("Review in Console") { openConsole() }.buttonStyle(AstraButtonStyle())
                .padding(.bottom, 12)
        }
        let showActivity = ChatActivityIndicator.shouldShow(
            active: controller.showsTurnActivity, primaryVisible: isSelected && worker == nil, reduceMotion: reduceMotion
        )
        VStack(spacing: 0) {
            if showActivity {
                ChatActivityIndicator()
                    .padding(.bottom, 9.5)
                    .transition(.identity)
            }
            composer
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: showActivity)
    }

    private var conversationHeaderRow: some View {
        VStack(spacing: 0) {
            conversationHeader
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: WorkspaceToolbarLayout.chatHeaderHeight)
                .background(AstraStyle.card, ignoresSafeAreaEdges: [])
            Rectangle().fill(AstraStyle.line.opacity(0.7))
                .frame(height: 1 / displayScale).accessibilityHidden(true)
        }
    }

    private var conversationHeader: some View {
        HStack(spacing: 12) {
            conversationIdentity
            Spacer(minLength: 0)
            if let worker {
                if !controller.pendingPrompts.isEmpty || controller.needsNativeInput || controller.error != nil {
                    Button("Review orchestrator") { selection.showPrimary() }.buttonStyle(AstraButtonStyle())
                }
                Button("Open task details") { onWorker(worker.id) }.buttonStyle(AstraButtonStyle())
                Button("Done") { selectWorker(nil) }.buttonStyle(AstraButtonStyle())
            } else {
                if let target = selection.worker, selection.hasWorkerDraft {
                    Button("Return to agent draft") { selectWorker(target) }
                        .buttonStyle(AstraButtonStyle())
                        .help(target.task.title)
                }
                conversationControls
            }
        }
        .padding(.leading, ChatLayout.columnInset)
        .padding(.trailing, WorkspaceToolbarLayout.trailingInset)
    }

    private var conversationIdentity: some View {
        HStack(spacing: 10) {
            Text(verbatim: worker?.task.title ?? controller.conversationName ?? "Orchestrator")
                .font(.system(size: 19, weight: .semibold))
                .tracking(-0.45)
                .lineLimit(1)
            HStack(spacing: 6) {
                Circle().frame(width: 6, height: 6)
                if let worker {
                    Text(verbatim: worker.task.statusLabel)
                } else if let provider = controller.primaryProvider {
                    Text("\(provider.displayName) · \(controller.status.label)")
                } else {
                    Text(controller.status.label)
                }
                if worker == nil && controller.queuedCount > 0 {
                    Text("· \(controller.queuedCount) queued")
                }
            }
            .font(.system(size: 12)).foregroundStyle(AstraStyle.muted).lineLimit(1)
        }
    }

    private var conversationControls: some View {
        HStack(spacing: 0) {
            WorkspaceToolbarButton(symbol: "square-terminal", label: "Console", help: "Open the native provider console") {
                openConsole()
            }
            .accessibilityIdentifier("chat-console")
            .disabled(controller.changingConversation || (controller.status.canStart && !controller.status.hasConsoleRetry))
            WorkspaceToolbarButton(symbol: "square-pen", label: "New Chat", help: "Start a new conversation",
                                   action: startNewChat)
                .accessibilityIdentifier("chat-new")
                .disabled(controller.changingConversation || controller.status.isStarting ||
                          (controller.status.canStart && selectedHarness == nil))
        }
    }

    private func startNewChat() {
        if hasAnyDraft {
            newChatUnavailable = MessageComposer.draftChangeMessage
        } else if let reason = controller.conversationChangeUnavailable {
            newChatUnavailable = reason
        } else if let current = controller.managedConversation {
            newChatConfirmation = current
        } else if let selectedHarness {
            controller.start(provider: selectedHarness)
        }
    }

    private var conversation: some View {
        let displayed = controller.primaryDisplayMessages
        return GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    if controller.status.canStart || (displayed.isEmpty && !controller.hasEarlierMessages) {
                        emptyConversation
                            .frame(minHeight: geometry.size.height)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            if controller.hasEarlierMessages {
                                earlierMessagesButton
                            }
                            if !controller.status.canSend, let detail = controller.status.detail {
                                AstraLabel(detail, icon: "circle-info")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            ChatMessageRows(messages: displayed) { message in
                                let destination = controller.primaryReplayDestination
                                ChatMessageActions(message: message,
                                                   unavailable: controller.replayAvailability(for: message, destination: destination)) {
                                    try await controller.replay($0, to: destination)
                                }
                            }
                            .id(controller.primarySlashContext?.sourceID)
                            Color.clear.frame(height: 1)
                                .id("conversation-end")
                                .onGeometryChange(for: Bool.self) { geometry in
                                    guard let viewport = geometry.bounds(of: .scrollView) else { return false }
                                    return geometry.frame(in: .scrollView).maxY <= viewport.maxY + 28
                                } action: { nearEnd in
                                    if nearEnd, earlierAnchor == nil, !controller.isLoadingEarlierMessages {
                                        isReadingEarlier = false
                                    }
                                }
                        }
                        .chatConversationColumn()
                        .padding(.top, 30)
                        .padding(.bottom, 20)
                        .frame(minHeight: geometry.size.height, alignment: .top)
                    }
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: controller.messages.first?.id) { _, first in
                    guard let anchor = earlierAnchor, first != anchor else { return }
                    earlierAnchor = nil
                    if let row = ChatMessageGroup.rows(controller.messages).first(where: { group in
                        group.first.id == anchor || group.continuations.contains { $0.id == anchor }
                    }) {
                        proxy.scrollTo(row.id, anchor: .top)
                    } else {
                        isReadingEarlier = false
                    }
                }
                .onChange(of: displayed.last?.id) { _, _ in
                    if !isReadingEarlier { proxy.scrollTo("conversation-end", anchor: .bottom) }
                }
                .onChange(of: controller.messages.last?.text.count) { _, _ in
                    if controller.isWorking, !isReadingEarlier { proxy.scrollTo("conversation-end", anchor: .bottom) }
                }
                .onChange(of: controller.primaryReplayDestination) { _, _ in
                    earlierAnchor = nil
                    isReadingEarlier = false
                }
            }
        }
    }

    private var earlierMessagesButton: some View {
        Button {
            let anchor = controller.messages.first?.id
            earlierAnchor = anchor
            isReadingEarlier = anchor != nil
            Task {
                await controller.loadEarlierMessages()
                if controller.messages.first?.id == anchor {
                    earlierAnchor = nil
                    isReadingEarlier = false
                }
            }
        } label: {
            if controller.isLoadingEarlierMessages {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading earlier messages")
                }
            } else {
                AstraLabel("Load earlier messages", icon: "arrow-up")
            }
        }
        .buttonStyle(AstraButtonStyle())
        .controlSize(.small)
        .disabled(controller.isLoadingEarlierMessages)
        .accessibilityIdentifier("chat-load-earlier")
        .frame(maxWidth: .infinity)
    }

    private var providerPicker: some View {
        HStack(spacing: 2) {
            ForEach(ChatHarness.allCases) { harness in
                let detected = controller.detectedHarnesses.contains(harness)
                let selected = selectedHarness == harness
                Button { chosenHarness = harness } label: {
                    Text(harness.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(selected ? AstraStyle.text : AstraStyle.muted)
                        .frame(width: 78, height: 31)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .astraSelection(selected)
                .disabled(!detected)
                .help(detected ? "Select \(harness.displayName)" : "\(harness.displayName) CLI not detected")
                .accessibilityIdentifier("chat-harness-\(harness.rawValue)")
                .accessibilityValue(detected ? "Detected" : "Not detected")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AstraStyle.line))
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Provider")
    }

    private var emptyConversation: some View {
        VStack(spacing: 10) {
            Image(nsImage: AppBrand.workspaceMark)
                .renderingMode(.template)
                .resizable().scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: 89)
                .accessibilityLabel("Multplx Orbit")
                .accessibilityIdentifier("chat-empty-mark")
            Text(controller.status.canSend ? "What would you like to work on?" : controller.status.label)
                .font(.system(size: 23, weight: .semibold))
            if let detail = controller.status.detail {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            if controller.status.canStart {
                providerPicker
                if controller.detectedHarnesses.isEmpty {
                    Text("Install a supported provider CLI, then reconnect.").foregroundStyle(AstraStyle.muted)
                } else {
                    Text("Start a conversation or return to a saved session.")
                        .font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                }
                HStack(spacing: 10) {
                    if let onHistory {
                        Button("Resume Conversation") {
                            guard let selectedHarness else { return }
                            // Codex opens a read-only preview first. Its sheet guards the actual resume.
                            if hasAnyDraft && selectedHarness != .codex {
                                newChatUnavailable = MessageComposer.draftChangeMessage
                            } else {
                                onHistory(selectedHarness)
                            }
                        }.buttonStyle(AstraButtonStyle())
                    }
                    Button("Start Fresh", action: startNewChat).buttonStyle(AstraButtonStyle(primary: true))
                }
                .disabled(selectedHarness == nil)
                .padding(.top, 4)
            }
            HStack {
                if controller.status.hasConsoleRetry || (!controller.status.canStart && controller.status.needsTerminal) {
                    Button(controller.status.hasConsoleRetry ? "Retry in Console" : "Open Console") { openConsole() }
                        .buttonStyle(AstraButtonStyle())
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private var composer: some View {
        MessageComposer(
            placeholder: "Message the orchestrator", editorID: "chat-composer",
            slash: controller.primarySlashContext,
            layout: .primary(controller.primaryProvider == .codex && controller.status.canSend ? controller.sessionTelemetry : nil),
            canSend: { _, _ in controller.canSendPrimary },
            onDraftStateChanged: { hasDraft = $0 }
        ) { text, attachments in
            try await controller.send(text, attachments: attachments)
        }
        .disabled(controller.changingConversation)
        .chatConversationColumn()
        .padding(.bottom, 25)
    }

    private var workerSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarHeading(scope: "chat", visible: $sidebarVisible)
                .frame(height: WorkspaceToolbarLayout.chatHeaderHeight)
                .padding(.bottom, 1 / displayScale)
            ChatSidebar(snapshot: snapshot, selection: worker?.id, project: $project,
                        select: selectWorker, showTask: onWorker, showAgents: showAgents, refresh: refresh) {
                newTask = GraphComposeRequest(mode: .task, recipient: .orchestrator, title: "Orchestrator",
                                              symbol: "point.3.connected.trianglepath.dotted")
            }
        }
        .frame(width: ChatLayout.sidebarWidth)
        .background(AstraStyle.rail.ignoresSafeArea(.container, edges: extendsTitlebar ? .top : []))
    }

    private func selectWorker(_ target: WorkerChatTarget?) {
        guard let target else { selection.showPrimary(); return }
        if !selection.select(target) { blockedSwitch = true }
    }

    private func openConsole(command: String? = nil) {
        console = ConsolePresentation(text: command)
    }
}

private struct WorkerConversation: View {
    @ObservedObject var controller: ChatController
    let target: WorkerChatTarget
    let onSend: ((String, ChatRecipient, [ChatAttachment]) async throws -> Void)?
    @Binding var hasDraft: Bool
    @State private var messages: [ChatMessage] = []
    @State private var replayDestination: ChatController.WorkerReplayDestination?
    @State private var outgoing: [Outgoing] = []
    @State private var error: String?

    private struct Outgoing {
        let message: ChatMessage
        let occurrence: Int

        func matches(_ candidate: ChatMessage) -> Bool {
            candidate.role == .user && candidate.text == message.text
                && candidate.attachments.map(\.id) == message.attachments.map(\.id)
        }
    }

    private var worker: ChatWorker { target.worker }
    private var readsTranscript: Bool {
        target.task.chatRoute != nil || worker.provider?.lowercased().contains("codex") == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error {
                AstraLabel(error, icon: "circle-info").foregroundStyle(.secondary)
            } else if !readsTranscript {
                Text("Conversation history is unavailable for this provider.").foregroundStyle(.secondary)
            } else if messages.isEmpty && outgoing.isEmpty {
                Text("No messages yet").foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ChatMessageRows(messages: messages, assistant: worker.title) { message in
                        let destination = replayDestination
                        ChatMessageActions(message: message, unavailable: replayReason(for: message, canDeliver: destination != nil)) {
                            try await controller.replay($0, worker: worker, to: destination, onSend: sendWorkerMessage)
                        }
                    }
                    ChatMessageRows(messages: outgoing.map(\.message), assistant: worker.title) { message in
                        ChatMessageActions(message: message, unavailable: replayReason(for: message, canDeliver: true)) {
                            try await $0.deliver(using: sendWorkerMessage)
                        }
                    }
                }
                .chatConversationColumn(inset: 0)
            }
            .defaultScrollAnchor(.bottom)
            if onSend != nil, target.task.chatRoute != nil {
                MessageComposer(placeholder: "Message \(worker.title)", editorID: "worker-composer",
                                sendLabel: "Send to \(worker.title)", focusOnAppear: true,
                                slash: controller.slashContext(for: .managedTask(target.task)),
                                onDraftStateChanged: { hasDraft = $0 }, onSend: sendWorkerMessage)
                .chatConversationColumn(inset: 0)
            } else {
                AstraLabel("No direct message connection", icon: "message-square")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .onDisappear { controller.closeWorkerHistory() }
        .task(id: worker.id) {
            guard readsTranscript else { return }
            while !Task.isCancelled {
                do {
                    let snapshot = try await controller.workerConversation(worker, route: target.task.chatRoute)
                    messages = snapshot.messages
                    replayDestination = snapshot.replayDestination
                    outgoing.removeAll { echo in snapshot.messages.filter(echo.matches).count >= echo.occurrence }
                    error = nil
                } catch {
                    replayDestination = nil
                    self.error = error.localizedDescription
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    private func replayReason(for message: ChatMessage, canDeliver: Bool) -> String? {
        if let reason = ChatReplay.unavailableReason(for: message) { return reason }
        guard canDeliver, onSend != nil, target.task.chatRoute != nil else {
            return "This message has no verified live agent connection."
        }
        return controller.sendingMessage ? "A message is being sent." : nil
    }

    private func sendWorkerMessage(_ text: String, _ attachments: [ChatAttachment]) async throws {
        guard let onSend, target.task.chatRoute != nil else {
            throw WorkspaceFailure("This message has no verified live agent connection.")
        }
        let message = ChatMessage(id: UUID().uuidString, role: .user, text: text, attachments: attachments, timestamp: .now)
        let matches = Outgoing(message: message, occurrence: 0).matches
        let knownCount = messages.filter(matches).count
        let pendingCount = outgoing.last { matches($0.message) }?.occurrence ?? 0
        let echo = Outgoing(message: message, occurrence: max(knownCount, pendingCount) + 1)
        try await onSend(text, .managedTask(target.task), attachments)
        if messages.filter(matches).count < echo.occurrence { outgoing.append(echo) }
    }
}
