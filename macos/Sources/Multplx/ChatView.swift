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

struct ChatView: View {
    @ObservedObject var controller: ChatController
    let workers: [WorkerChatTarget]
    var onWorker: (String) -> Void = { _ in }
    var onHistory: ((ChatHarness) -> Void)? = nil
    var onWorkerMessage: ((String, ChatRecipient, [ChatAttachment]) async throws -> Void)? = nil
    let extendsTitlebar: Bool
    let isSelected: Bool
    @Binding var hasDraft: Bool

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var console: ConsolePresentation?
    @State private var worker: WorkerChatTarget?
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
            workerSidebar
            Rectangle()
                .fill(.primary.opacity(ChatLayout.sidebarRuleOpacity))
                .frame(width: 1 / displayScale)
                .ignoresSafeArea(.container, edges: extendsTitlebar ? .top : [])
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                headerRow { conversationHeader }
                if let provider = controller.inlineProvider {
                    ProviderConsole(controller: controller, provider: provider).id(provider)
                } else {
                    nativeConversation
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(item: $console) { panel in
            EmbeddedConsole(controller: controller, initialText: panel.text, existingOnly: panel.existingOnly)
        }
        .sheet(item: $worker) { selected in
            WorkerConversation(controller: controller, target: selected, onSend: onWorkerMessage)
        }
        .alert("Start a new chat?", isPresented: Binding(presenting: $newChatConfirmation),
               presenting: newChatConfirmation) { current in
            Button("Start New Chat") {
                guard !hasDraft else { newChatUnavailable = MessageComposer.draftChangeMessage; return }
                controller.start(provider: .codex, replacing: current)
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("The current Codex conversation is saved in history. Multplx will end its idle session and start a new chat.")
        }
        .alert("New Chat", isPresented: Binding(presenting: $newChatUnavailable),
               presenting: newChatUnavailable) { _ in
            if !hasDraft && controller.managedConversation == nil && controller.primaryProvider != nil {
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
            Label(error, systemImage: "exclamationmark.circle")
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
            Button("Review in Console") { openConsole() }
                .padding(.bottom, 12)
        }
        let showActivity = isSelected && controller.showsTurnActivity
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

    private func headerRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            Divider().accessibilityHidden(true)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: WorkspaceToolbarLayout.chatHeaderHeight)
            Divider().accessibilityHidden(true)
        }
    }

    private var conversationHeader: some View {
        HStack(spacing: 12) {
            conversationIdentity
            Spacer(minLength: 0)
            conversationControls
        }
        .padding(.leading, ChatLayout.columnInset)
        .padding(.trailing, WorkspaceToolbarLayout.trailingInset)
    }

    private var conversationIdentity: some View {
        HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(controller.conversationName ?? "Orchestrator").font(.headline).lineLimit(1)
                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.status.canSend ? Color.primary.opacity(0.68) : Color.secondary.opacity(0.38))
                        .frame(width: 5, height: 5)
                    if let provider = controller.primaryProvider {
                        Text("\(provider.displayName) · \(controller.status.label)")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(controller.status.label).font(.caption).foregroundStyle(.secondary)
                    }
                    if controller.queuedCount > 0 {
                        Text("· \(controller.queuedCount) queued").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var conversationControls: some View {
        HStack(spacing: 0) {
            // Align the visible symbol strokes within the shared hit targets.
            WorkspaceToolbarButton(symbol: "terminal", label: "Console", help: "Open the native provider console",
                                   symbolYOffset: -0.25) {
                openConsole()
            }
            .accessibilityIdentifier("chat-console")
            .disabled(controller.changingConversation || (controller.status.canStart && !controller.status.hasConsoleRetry))
            WorkspaceToolbarButton(symbol: "square.and.pencil", label: "New Chat", help: "Start a new conversation",
                                   symbolYOffset: -1.25, action: startNewChat)
                .accessibilityIdentifier("chat-new")
                .disabled(controller.changingConversation || controller.status.isStarting ||
                          (controller.status.canStart && selectedHarness == nil))
        }
    }

    private func startNewChat() {
        if hasDraft {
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
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    if controller.status.canStart || (controller.messages.isEmpty && !controller.hasEarlierMessages) {
                        emptyConversation
                            .frame(minHeight: geometry.size.height)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 19) {
                            if controller.hasEarlierMessages {
                                earlierMessagesButton
                            }
                            if !controller.status.canSend, let detail = controller.status.detail {
                                Label(detail, systemImage: "info.circle")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            ChatMessageRows(messages: controller.messages) { message in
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
                        .padding(.top, 22)
                        .padding(.bottom, 10)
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
                .onChange(of: controller.messages.last?.id) { _, _ in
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
                Label("Load earlier messages", systemImage: "arrow.up")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(controller.isLoadingEarlierMessages)
        .accessibilityIdentifier("chat-load-earlier")
        .frame(maxWidth: .infinity)
    }

    private var emptyConversation: some View {
        VStack(spacing: 10) {
            Image(systemName: controller.status.canSend ? "bubble.left" : "link")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            Text(controller.status.canSend ? "Start a conversation" : controller.status.label)
                .font(.title3.weight(.medium))
            if let detail = controller.status.detail {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            if controller.status.canStart {
                HStack(spacing: 8) {
                    ForEach(ChatHarness.allCases) { harness in
                        let detected = controller.detectedHarnesses.contains(harness)
                        Button { chosenHarness = harness } label: {
                            VStack(spacing: 3) {
                                Text(harness.displayName)
                                Text(detected ? "Detected" : "Not detected").font(.caption)
                            }
                            .frame(minWidth: 78).padding(.vertical, 4)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!detected)
                        .accessibilityIdentifier("chat-harness-\(harness.rawValue)")
                        .accessibilityAddTraits(selectedHarness == harness ? .isSelected : [])
                        .background {
                            if selectedHarness == harness {
                                RoundedRectangle(cornerRadius: 6).stroke(.primary.opacity(0.7))
                            }
                        }
                    }
                }.accessibilityElement(children: .contain).accessibilityLabel("Provider")
                if controller.detectedHarnesses.isEmpty {
                    Text("Install a supported provider CLI, then reconnect.").foregroundStyle(.secondary)
                }
                HStack {
                    Button("Start Fresh", action: startNewChat).buttonStyle(.borderedProminent)
                    if let onHistory {
                        Button("Resume Conversation") {
                            if let selectedHarness { onHistory(selectedHarness) }
                        }
                    }
                }.disabled(selectedHarness == nil)
            }
            HStack {
                if controller.status.hasConsoleRetry || (!controller.status.canStart && controller.status.needsTerminal) {
                    Button(controller.status.hasConsoleRetry ? "Retry in Console" : "Open Console") { openConsole() }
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
        .padding(.bottom, 18)
    }

    private var sidebarBrand: some View {
        let mark = AppBrand.workspaceMark
        let markHeight: CGFloat = 22
        return HStack(spacing: 8) {
            Image(nsImage: mark)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: markHeight * mark.size.width / mark.size.height, height: markHeight)
                .accessibilityLabel("Xpdite")
                .accessibilityIdentifier("chat-brand-mark")
            Text("Multplx")
                .font(.title3.weight(.semibold))
                .accessibilityIdentifier("chat-brand-title")
        }
    }

    private var workerSidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow { sidebarBrand.padding(.horizontal, 12) }
            Text("Agents")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("chat-agents-heading")
                .padding(.horizontal, 12)
            if workers.isEmpty {
                Text("No agents are running")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            }
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(workers) { target in
                        let agent = target.worker
                        HStack(spacing: 8) {
                            Button {
                                onWorker(agent.id)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "circle.grid.cross")
                                        .foregroundStyle(.secondary)
                                        .padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(agent.title).font(.callout.weight(.medium))
                                            .lineLimit(2)
                                        Text(agent.status)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if agent.provider?.lowercased().contains("codex") == true || target.task.chatRoute != nil {
                                Button { worker = target } label: {
                                    Image(systemName: "bubble.left")
                                }
                                .buttonStyle(.borderless)
                                .help("Open conversation with \(agent.title)")
                                .accessibilityLabel("Open conversation with \(agent.title)")
                                .accessibilityIdentifier("worker-chat-" + agent.id)
                            }
                        }
                        .padding(8)
                        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
                    }
                }
                .padding(.horizontal, 8)
            }
        }
        .frame(width: ChatLayout.sidebarWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            Rectangle()
                .fill(.regularMaterial.opacity(0.4))
                .ignoresSafeArea(.container, edges: extendsTitlebar ? .top : [])
        }
    }

    private func openConsole(command: String? = nil) {
        console = ConsolePresentation(text: command)
    }
}

private struct ChatPromptView: View {
    let prompt: ChatPrompt
    @ObservedObject var controller: ChatController
    let openConsole: () -> Void
    @State private var answers: [String: String] = [:]
    @State private var customAnswers: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(prompt.title, systemImage: "exclamationmark.bubble")
                .font(.callout.weight(.semibold))
            if let detail = prompt.detail, !detail.isEmpty {
                Text(detail).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).lineLimit(12)
            }
            switch prompt.kind {
            case .approval(let allowsAccept):
                HStack {
                    Button("Decline") { controller.resolve(prompt, approve: false) }
                    if allowsAccept {
                        Button("Approve Once") { controller.resolve(prompt, approve: true) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Review in Console", action: openConsole)
                    }
                }
            case .questions(let questions):
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(questions) { question in
                            Text(question.text).font(.callout)
                            ForEach(question.choices) { choice in
                                Button {
                                    customAnswers.remove(question.id)
                                    answers[question.id] = choice.label
                                } label: {
                                    Label(choice.label, systemImage: answers[question.id] == choice.label
                                          && !customAnswers.contains(question.id) ? "largecircle.fill.circle" : "circle")
                                }
                                .buttonStyle(.plain)
                                .help(choice.detail)
                            }
                            if question.allowsOther {
                                let binding = Binding(get: { customAnswers.contains(question.id) ? answers[question.id] ?? "" : "" },
                                    set: { value in customAnswers.insert(question.id); answers[question.id] = value })
                                if question.isSecret {
                                    SecureField("Answer", text: binding)
                                } else {
                                    TextField(question.choices.isEmpty ? "Answer" : "Other answer", text: binding)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 115)
                Button("Send Answers") { controller.resolve(prompt, answers: answers) }
                    .buttonStyle(.borderedProminent)
                    .disabled(questions.contains { answers[$0.id]?.isEmpty != false })
            case .console:
                Button("Review in Console", action: openConsole)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct WorkerConversation: View {
    @ObservedObject var controller: ChatController
    let target: WorkerChatTarget
    let onSend: ((String, ChatRecipient, [ChatAttachment]) async throws -> Void)?
    @Environment(\.dismiss) private var dismiss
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
            HStack {
                Text(worker.title).font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            Divider()
            if let error {
                Label(error, systemImage: "info.circle").foregroundStyle(.secondary)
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
                                slash: controller.slashContext(for: .managedTask(target.task)), onSend: sendWorkerMessage)
                .chatConversationColumn(inset: 0)
            } else {
                Label("No direct message connection", systemImage: "bubble.left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .frame(minWidth: 560, minHeight: 370)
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
