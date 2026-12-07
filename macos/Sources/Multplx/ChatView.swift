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

    @State private var console: ConsolePresentation?
    @State private var worker: WorkerChatTarget?
    @State private var chosenHarness: ChatHarness?
    @State private var showingSwitch = false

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
            Divider()
            VStack(spacing: 0) {
                conversationHeader
                Divider()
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
        .confirmationDialog("Switch conversation?", isPresented: $showingSwitch) {
            Button("Open provider console") { console = ConsolePresentation(text: nil, existingOnly: true) }
        } message: {
            Text("Finish any work in the live \(controller.primaryProvider?.displayName ?? "provider") session and exit it from its console or the terminal where it started. You can then start or resume a conversation.")
        }
    }

    @ViewBuilder private var nativeConversation: some View {
        conversation
        if let error = controller.error {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(Color.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .conversationColumn()
                .padding(.bottom, 10)
                .textSelection(.enabled)
        }
        if let prompt = controller.pendingPrompts.first {
            ChatPromptView(prompt: prompt, controller: controller) { openConsole() }
                .id(prompt.id)
                .conversationColumn()
                .padding(.bottom, 12)
        } else if controller.needsNativeInput {
            Button("Review in Console") { openConsole() }
                .padding(.bottom, 12)
        }
        composer
    }

    private var conversationHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text("Orchestrator").font(.headline)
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
                }
            }
            Spacer(minLength: 12)
            if controller.isWorking { ProgressView().controlSize(.small).help("Codex is working") }
            if controller.queuedCount > 0 {
                Text("\(controller.queuedCount) queued").font(.caption).foregroundStyle(.secondary)
            }
            Button { controller.reconnect() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Reconnect")
            .accessibilityLabel("Reconnect")
            if controller.primaryProvider != nil {
                Button("Switch conversation") { showingSwitch = true }
            }
            Button { openConsole() } label: {
                Label("Console", systemImage: "terminal")
            }
            .help("Open the native provider console")
            .disabled(controller.status.canStart && !controller.status.hasConsoleRetry)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private var conversation: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    if controller.messages.isEmpty || controller.status.canStart {
                        emptyConversation
                            .frame(minHeight: geometry.size.height)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 17) {
                            if !controller.status.canSend, let detail = controller.status.detail {
                                Label(detail, systemImage: "info.circle")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(controller.messages) { ChatMessageView(message: $0) }
                            Color.clear.frame(height: 1).id("conversation-end")
                        }
                        .conversationColumn()
                        .padding(.vertical, 24)
                    }
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: controller.messages.last?.id) { _, _ in
                    proxy.scrollTo("conversation-end", anchor: .bottom)
                }
                .onChange(of: controller.messages.last?.text.count) { _, _ in
                    if controller.isWorking { proxy.scrollTo("conversation-end", anchor: .bottom) }
                }
            }
        }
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
                    Button("Start Fresh") {
                        if let selectedHarness { controller.start(provider: selectedHarness) }
                    }.buttonStyle(.borderedProminent)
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
            canSend: { _, _ in controller.status.canSend }
        ) { text, attachments in
            try await controller.send(text, attachments: attachments)
        }
        .conversationColumn()
        .padding(.bottom, 18)
    }

    private var workerSidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Agents").font(.headline)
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
        .padding(.top, 16)
        .frame(width: 217)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial.opacity(0.4))
    }

    private func openConsole(command: String? = nil) {
        console = ConsolePresentation(text: command)
    }
}

private extension View {
    func conversationColumn() -> some View {
        frame(maxWidth: 720)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
    }
}

private struct ChatMessageView: View {
    let message: ChatMessage

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if message.role == .user { Spacer(minLength: 28) }
            VStack(alignment: .leading, spacing: 5) {
                Text(message.role == .user ? "You" : "Orchestrator")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !message.text.isEmpty {
                    Text(attributed)
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !message.attachments.isEmpty {
                    AttachmentRow(attachments: message.attachments)
                }
            }
            .padding(message.role == .user ? 12 : 0)
            .background {
                if message.role == .user {
                    RoundedRectangle(cornerRadius: 11).fill(Color.accentColor.opacity(0.08))
                }
            }
            if message.role == .assistant { Spacer(minLength: 24) }
        }
    }

    private var attributed: AttributedString {
        guard message.role == .assistant else { return AttributedString(message.text) }
        return (try? AttributedString(markdown: message.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(message.text)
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
    let controller: ChatController
    let target: WorkerChatTarget
    let onSend: ((String, ChatRecipient, [ChatAttachment]) async throws -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var messages: [ChatMessage] = []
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
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(messages) { ChatMessageView(message: $0) }
                    ForEach(outgoing.map(\.message)) { ChatMessageView(message: $0) }
                }
            }
            .defaultScrollAnchor(.bottom)
            if let onSend, target.task.chatRoute != nil {
                MessageComposer(placeholder: "Message \(worker.title)", editorID: "worker-composer",
                                sendLabel: "Send to \(worker.title)", focusOnAppear: true,
                                slash: controller.slashContext(for: .managedTask(target.task))) { text, attachments in
                    let message = ChatMessage(id: UUID().uuidString, role: .user, text: text, attachments: attachments)
                    let matches = Outgoing(message: message, occurrence: 0).matches
                    let knownCount = messages.filter(matches).count
                    let pendingCount = outgoing.last { matches($0.message) }?.occurrence ?? 0
                    let echo = Outgoing(message: message, occurrence: max(knownCount, pendingCount) + 1)
                    try await onSend(text, .managedTask(target.task), attachments)
                    if messages.filter(matches).count < echo.occurrence { outgoing.append(echo) }
                }
            } else {
                Label("No direct message connection", systemImage: "bubble.left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .frame(minWidth: 560, minHeight: 370)
        .task(id: worker.id) {
            guard readsTranscript else { return }
            while !Task.isCancelled {
                do {
                    let updated = try await controller.workerMessages(worker)
                    messages = updated
                    outgoing.removeAll { echo in updated.filter(echo.matches).count >= echo.occurrence }
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }
}
