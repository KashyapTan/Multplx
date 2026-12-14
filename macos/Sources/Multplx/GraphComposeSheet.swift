import SwiftUI

struct GraphComposeSheet: View {
    let request: GraphComposeRequest
    let workspaceHome: String
    let onSend: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    @EnvironmentObject private var controller: ChatController
    @Environment(PortfolioStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var workerMessages: [ChatMessage] = []
    @State private var error: String?
    @State private var busy = false
    @State private var inspecting = false
    @State private var expanded = false
    @State private var artifact: PortfolioArtifact?

    private var task: PortfolioTask? {
        if case .managedTask(let task) = request.recipient { return task }
        return nil
    }

    private var messages: [ChatMessage] { task == nil ? controller.messages : workerMessages }

    private var role: String {
        if let task {
            let provider = task.harness ?? task.provider.flatMap { ChatHarness(rawValue: $0.lowercased()) }
            return [task.role.capitalized, provider?.displayName ?? task.provider]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return [controller.primaryProvider?.displayName, controller.status.label]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        let available = ConsoleSheetLayout.size(on: NSScreen.main?.visibleFrame.size)
        VStack(alignment: .leading, spacing: 15) {
            header
            Divider()
            if request.mode == .message {
                if !messages.isEmpty {
                    transcript(expanded: false).frame(maxHeight: 165)
                } else if let error {
                    AstraLabel(error, icon: "circle-info").font(.callout).foregroundStyle(AstraStyle.muted)
                        .lineLimit(2).help(error)
                }
                if let files = task?.artifacts, !files.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(files) { file in
                                Button { artifact = file } label: {
                                    HStack {
                                        AstraLabel(file.title, icon: file.format.icon).lineLimit(1).frame(maxWidth: 240)
                                        AstraIcon("arrow-up-right", size: 14)
                                    }
                                }
                                .buttonStyle(AstraButtonStyle())
                            }
                        }
                    }.scrollBounceBehavior(.basedOnSize)
                }
            }
            MessageComposer(
                placeholder: request.mode.placeholder, editorID: "graph-composer",
                sendLabel: "Send to \(request.title)",
                sendActionTitle: request.mode == .task ? "Create task" : "Send message",
                editorHeight: available.height < 550 ? 72 : 100, focusOnAppear: true,
                slash: controller.slashContext(for: request.recipient, workspaceHome: workspaceHome),
                onBusyChanged: { busy = $0 }, onCancel: { dismiss() }, onSent: { dismiss() }
            ) { text, attachments in
                try await onSend(request.mode.message(for: text), request.recipient, attachments)
            }.layoutPriority(1)
        }
        .padding(24)
        .frame(width: min(640, available.width))
        .frame(maxHeight: available.height)
        .fixedSize(horizontal: false, vertical: true)
        .astraPanel()
        .interactiveDismissDisabled()
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: store) }
        .sheet(isPresented: $expanded) {
            VStack(spacing: 16) {
                HStack {
                    Text(request.title).font(.system(size: 18, weight: .semibold))
                    Spacer()
                    Button("Done") { expanded = false }.keyboardShortcut(.cancelAction).buttonStyle(AstraButtonStyle())
                }
                transcript(expanded: true)
            }
            .padding(24).frame(width: min(640, available.width), height: min(500, available.height)).astraPanel()
        }
        .task(id: request.id) {
            guard request.mode == .message, let task, let route = task.chatRoute else { return }
            let worker = WorkerChatTarget(task: task, statePath: nil).worker
            do {
                workerMessages = try await controller.workerConversation(worker, route: route, preview: true).messages
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            AstraAvatar(role: task?.role ?? "Orchestrator", id: task?.key ?? GraphModel.rootID, size: 24)
                .frame(width: 36, height: 36).astraCard(radius: 9)
            VStack(alignment: .leading, spacing: 4) {
                if request.mode == .task { Text("New task").font(.system(size: 17, weight: .semibold)) }
                Text(verbatim: request.mode == .task ? "To \(request.title)" : request.title)
                    .font(request.mode == .task ? .callout : .system(size: 17, weight: .semibold))
                    .lineLimit(2).help(request.title)
                    .accessibilityLabel("Recipient")
                    .accessibilityValue("To \(request.title)")
                    .accessibilityIdentifier("graph-message-recipient")
                if request.mode == .message {
                    Text(verbatim: role).font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
                }
            }
            Spacer()
            if request.mode == .message {
                if !messages.isEmpty {
                    WorkspaceToolbarButton(symbol: "history", label: "Conversation history") { expanded = true }
                }
                WorkspaceToolbarButton(symbol: "scan", label: "Inspect agent") { inspecting.toggle() }
                    .popover(isPresented: $inspecting) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(request.title).font(.system(size: 16, weight: .semibold))
                            Text(role).foregroundStyle(AstraStyle.muted)
                            Divider()
                            if let task {
                                HStack(spacing: 6) {
                                    AstraLabel(task.project.name, icon: "folder")
                                    if let path = task.project.path { WorkspacePathButton(path: path, actionLabel: "Copy project path") }
                                }
                                Text(verbatim: task.taskID).textSelection(.enabled)
                                AstraLabel(task.statusLabel, icon: TaskSections.icon(task))
                                if let summary = task.summary { Text(verbatim: summary).lineLimit(8).textSelection(.enabled) }
                            } else {
                                HStack(spacing: 6) {
                                    AstraLabel("Workspace", icon: "folder")
                                    WorkspacePathButton(path: workspaceHome, actionLabel: "Copy workspace path")
                                }
                            }
                        }.padding(18).frame(width: 310, alignment: .leading).astraPanel()
                    }
            }
            WorkspaceToolbarButton(symbol: "x", label: "Close") { dismiss() }.disabled(busy)
        }
    }

    private func transcript(expanded: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ChatMessageRows(messages: expanded ? messages : Array(messages.suffix(2)), assistant: request.title)
            }.padding(.vertical, 6)
        }.defaultScrollAnchor(.bottom)
    }
}
