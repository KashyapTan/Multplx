import SwiftUI

struct ChatView: View {
    @ObservedObject var controller: ChatController
    let workers: [ChatWorker]
    var onWorker: (String) -> Void = { _ in }
    var onHistory: (() -> Void)? = nil

    @State private var draft = ""
    @State private var sending = false
    @State private var sendError: String?
    @State private var console: ConsolePresentation?
    @State private var worker: ChatWorker?

    private struct ConsolePresentation: Identifiable {
        let id = UUID()
        let text: String?
    }

    var body: some View {
        HStack(spacing: 0) {
            workerSidebar
            Divider()
            VStack(spacing: 0) {
                conversationHeader
                Divider()
                conversation
                if let error = sendError ?? controller.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(Color.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 10)
                        .textSelection(.enabled)
                }
                if let prompt = controller.pendingPrompts.first {
                    ChatPromptView(prompt: prompt, controller: controller) { openConsole() }
                        .id(prompt.id)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 12)
                } else if controller.needsNativeInput {
                    Button("Review in Console") { openConsole() }
                        .padding(.bottom, 12)
                }
                composer
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(item: $console) { panel in
            EmbeddedConsole(controller: controller, initialText: panel.text)
                .frame(minWidth: 700, minHeight: 420)
        }
        .sheet(item: $worker) { selected in
            WorkerConversation(controller: controller, worker: selected)
        }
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
                    Text(controller.status.label).font(.caption).foregroundStyle(.secondary)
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
            Button { openConsole() } label: {
                Label("Console", systemImage: "terminal")
            }
            .help("Open the native provider console")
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
                        .frame(maxWidth: 780)
                        .padding(24)
                        .frame(maxWidth: .infinity)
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
            HStack {
                if controller.status.canStart {
                    Menu("Start Fresh") {
                        Button("Codex") { controller.start(provider: "codex") }
                        Button("Claude") { controller.start(provider: "claude") }
                        Button("Cursor") { controller.start(provider: "cursor") }
                        Button("Pi") { controller.start(provider: "pi") }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    if let onHistory {
                        Button("Resume Conversation", action: onHistory)
                            .buttonStyle(.borderedProminent)
                    }
                }
                if controller.status.needsTerminal {
                    Button(controller.status.hasConsoleRetry ? "Retry in Console" : "Open Console") { openConsole() }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 12) {
            TextField("Message the orchestrator", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...7)
                .padding(.vertical, 7)
                .onSubmit(submit)
                .accessibilityLabel("Message the orchestrator")
                .accessibilityIdentifier("chat-composer")
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 27, height: 25)
            }
            .buttonStyle(.borderedProminent)
            .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || (!controller.status.canSend && !draft.hasPrefix("/")))
            .accessibilityLabel("Send")
            .keyboardShortcut(.return, modifiers: [.command])
        }
        .padding(10)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.09)))
        .padding(.horizontal, 24)
        .padding(.bottom, 18)
        .frame(maxWidth: 830)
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
                    ForEach(workers) { agent in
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
                            if agent.provider?.lowercased().contains("codex") == true {
                                Button { worker = agent } label: {
                                    Image(systemName: "bubble.left")
                                }
                                .buttonStyle(.borderless)
                                .help("Read worker conversation")
                                .accessibilityLabel("Read worker conversation")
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

    private func submit() {
        let outgoing = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !outgoing.isEmpty, !sending else { return }
        if outgoing.hasPrefix("/") {
            openConsole(command: outgoing)
            draft = ""
            return
        }
        sending = true
        sendError = nil
        Task {
            defer { sending = false }
            do {
                try await controller.send(outgoing)
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) == outgoing { draft = "" }
            } catch {
                sendError = error.localizedDescription
            }
        }
    }

    private func openConsole(command: String? = nil) {
        console = ConsolePresentation(text: command)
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
                Text(attributed)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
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
    let worker: ChatWorker
    @Environment(\.dismiss) private var dismiss
    @State private var messages: [ChatMessage] = []
    @State private var error: String?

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
            } else if messages.isEmpty {
                Text("No messages yet").foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(messages) { ChatMessageView(message: $0) }
                }
            }
            .defaultScrollAnchor(.bottom)
        }
        .padding(22)
        .frame(minWidth: 560, minHeight: 370)
        .task(id: worker.id) {
            while !Task.isCancelled {
                do {
                    messages = try await controller.workerMessages(worker)
                    error = nil
                } catch {
                    self.error = error.localizedDescription
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }
}
