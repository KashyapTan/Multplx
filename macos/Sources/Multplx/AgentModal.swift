import SwiftUI

struct AgentModal: View {
    enum Tab: String, CaseIterable { case chat = "Chat", tasks = "Tasks", activity = "Activity", details = "Details" }

    let selection: GraphAgentSelection
    let current: GraphNode?
    let model: GraphModel
    let snapshot: PortfolioSnapshot
    let readOnly: Bool
    let stale: Bool
    let submitted: Set<GraphQuestionIdentity>
    let send: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    let answer: (PortfolioAttention, String) async throws -> Void
    let focus: () -> Void
    let openTask: ((String) -> Void)?
    var pathPasteboard: NSPasteboard = .general

    @EnvironmentObject private var controller: ChatController
    @Environment(PortfolioStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var conversation = AgentConversation()
    @State private var tab = Tab.chat
    @State private var busy = false
    @State private var artifact: PortfolioArtifact?
    @State private var console = false
    @State private var newTask: GraphComposeRequest?

    private var node: GraphNode { selection.matches(current) ? current ?? selection.node : selection.node }
    private var home: URL { URL(fileURLWithPath: snapshot.home).resolvingSymlinksInPath() }
    private var sameWorkspace: Bool { !readOnly && controller.home == home }
    private var changed: Bool {
        if !selection.matches(current) || conversation.changed { return true }
        guard node.isRoot else { return false }
        return (selection.primaryBinding != nil && selection.primaryBinding != controller.agentPrimaryBinding)
            || (selection.session != nil && controller.primarySessionID != selection.session)
            || (selection.provider != nil && controller.primaryProvider != nil && controller.primaryProvider != selection.provider)
    }

    private var primary: Bool { node.isRoot && sameWorkspace && !changed }
    private var provider: String? {
        if primary, let harness = controller.primaryProvider { return harness.displayName }
        return selection.provider?.displayName ?? (node.native?.provider ?? node.task?.provider).map(GraphModel.display)
    }
    private var status: String { primary ? controller.status.label : node.statusLabel }
    private var messages: [ChatMessage] {
        if primary { return controller.primaryDisplayMessages }
        return conversation.messages
    }
    private var showComposer: Bool {
        !readOnly && (selection.draft.hasContent || node.task != nil
                      || (primary && (controller.status.canSend || controller.primaryProvider != nil)))
    }
    private var canSend: Bool {
        guard sameWorkspace, !changed, !stale, !selection.reviewRequired,
              !controller.sendingMessage, !controller.changingConversation else { return false }
        if primary { return controller.canSendPrimary || (controller.inlineProvider != nil && controller.primaryProvider != nil) }
        return node.task?.chatRoute != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if changed {
                notice("This session changed. Copy or clear the original draft and reopen the agent to continue.")
            } else if stale {
                notice("Workspace data is stale. Sending will resume after refresh.")
            }
            ZStack {
                chat.conversationLayer(visible: tab == .chat)
                if tab != .chat {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            switch tab {
                            case .tasks: tasks
                            case .details: details
                            case .activity: activity
                            case .chat: EmptyView()
                            }
                        }
                        .chatConversationColumn().padding(.vertical, 24)
                    }.id(tab)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .astraPanel()
        .interactiveDismissDisabled()
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: store) }
        .sheet(item: $newTask) { request in
            GraphComposeSheet(request: request, workspaceHome: snapshot.home, onSend: send)
        }
        .sheet(isPresented: $console) {
            EmbeddedConsole(controller: controller, existingOnly: true, destination: controller.agentConsoleDestination)
        }
        .task(id: sameWorkspace && !changed) {
            if sameWorkspace && !changed && node.task != nil {
                await conversation.follow(selection, snapshot: snapshot, controller: controller)
            }
        }
        .onChange(of: controller.agentPrimaryBinding, initial: true) { _, binding in
            if primary && selection.primaryBinding == nil { selection.primaryBinding = binding }
        }
        .onChange(of: controller.primarySessionID, initial: true) { _, session in
            if primary && selection.session == nil {
                selection.provider = controller.primaryProvider ?? selection.provider
                selection.session = session
            }
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                identity.frame(minWidth: 174)
                tabs
                actions
            }
            VStack(spacing: 9) {
                HStack { identity; actions }
                tabs
            }
        }
        .padding(.vertical, 13).padding(.leading, 20).padding(.trailing, 12)
        .background(AstraStyle.card)
    }

    private var identity: some View {
        HStack(spacing: 11) {
            AstraAvatar(role: node.role, id: node.id, size: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: node.title)
                    .font(.system(size: 16, weight: .semibold)).tracking(-0.4)
                    .lineLimit(1).truncationMode(.middle).help(node.title)
                    .accessibilityLabel("Recipient").accessibilityValue("To \(node.title)")
                    .accessibilityIdentifier("graph-message-recipient")
                Text([node.isRoot ? nil : node.role, provider, status].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(AstraStyle.muted).lineLimit(1)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(Tab.allCases, id: \.self) { item in
                Button { tab = item } label: {
                    HStack(spacing: 4) {
                        Text(item.rawValue)
                        if item == .tasks && !node.attention.isEmpty {
                            Circle().frame(width: 5, height: 5)
                        }
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tab == item ? AstraStyle.text : AstraStyle.muted)
                    .frame(minWidth: 42, minHeight: 26).padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).astraSelection(tab == item)
                .accessibilityAddTraits(tab == item ? .isSelected : [])
                .accessibilityIdentifier("agent-tab-" + item.rawValue.lowercased())
            }
        }
        .fixedSize()
        .padding(3)
        .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(AstraStyle.line))
    }

    private var actions: some View {
        HStack(spacing: 0) {
            WorkspaceToolbarButton(symbol: "scan", label: "Center this agent") { focus(); dismiss() }
                .disabled(changed)
            WorkspaceToolbarButton(symbol: "x", label: "Close details") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }.disabled(busy)
    }

    private func notice(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).foregroundStyle(AstraStyle.muted)
            .textSelection(.enabled).lineLimit(3).help(text)
            .chatConversationColumn().padding(.vertical, 8)
    }

    private var chat: some View {
        VStack(spacing: 0) {
            if readOnly {
                empty("Sample workspace · Read only", detail: "Live conversations are unavailable in the sample workspace.")
            } else if node.native != nil {
                empty("No direct message connection", detail: "This provider reports the subagent’s status without a transcript or reply route.")
            } else if !sameWorkspace {
                empty("Conversation offline", detail: "Reconnect to the agent’s workspace to read its conversation.")
            } else if primary {
                primaryChat.disabled(stale)
            } else if node.task != nil {
                workerChat
            } else {
                empty("Conversation unavailable")
            }
            if selection.reviewRequired {
                HStack {
                    if primary && controller.agentConsoleDestination != nil {
                        Button("Review in Console") { console = true }
                    }
                    Button("I checked the conversation · Enable sending") { selection.reviewRequired = false }
                }.buttonStyle(AstraButtonStyle()).padding(.bottom, 8)
            }
            if showComposer, let recipient = selection.node.chatRecipient {
                MessageComposer(placeholder: "Message \(node.title)", editorID: "graph-composer",
                                sendLabel: "Send to \(node.title)", focusOnAppear: true,
                                canSend: { _, _ in canSend }, retainedDraft: selection.draft,
                                onBusyChanged: { busy = $0 }) { text, attachments in
                    try await deliver(text, attachments, to: recipient)
                }
                .chatConversationColumn().padding(.bottom, 18)
            }
        }
    }

    private func empty(_ title: String, detail: String? = nil) -> some View {
        VStack(spacing: 9) {
            Text(title).font(.system(size: 16, weight: .medium))
            if let detail { Text(verbatim: detail).foregroundStyle(AstraStyle.muted) }
        }
        .multilineTextAlignment(.center).frame(maxWidth: 410).padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var primaryChat: some View {
        if let harness = controller.inlineProvider, controller.primaryProvider == harness {
            if controller.messages.isEmpty {
                empty("No verified transcript available", detail: selection.primaryBinding?.supportsSend == true
                      ? nil : "Use the \(harness.displayName) console to check the live session.")
            } else {
                ProviderTranscript(controller: controller, provider: harness, restoreAttachments: true).padding(.horizontal, 24)
            }
            let draft = selection.draft
            if selection.primaryBinding?.requiresConsole(text: draft.text, files: draft.attachments) ?? true {
                notice("This message needs manual confirmation. Send opens the existing \(harness.displayName) console for review.")
            }
        } else {
            PrimaryTranscript(controller: controller) {
                empty(controller.status.canSend ? "No messages yet" : controller.status.label,
                      detail: controller.status.detail)
            }
            if let error = controller.error { notice(error) }
            if let prompt = controller.pendingPrompts.first {
                ViewThatFits(in: .vertical) {
                    promptView(prompt).fixedSize(horizontal: false, vertical: true)
                    ScrollView { promptView(prompt) }
                }.frame(maxHeight: 150).padding(.bottom, 8)
            } else if controller.needsNativeInput {
                Button("Review in Console") { console = true }.buttonStyle(AstraButtonStyle()).padding(.bottom, 8)
            }
            if ChatActivityIndicator.shouldShow(active: controller.showsTurnActivity, primaryVisible: tab == .chat,
                                                reduceMotion: reduceMotion) {
                ChatActivityIndicator().padding(.bottom, 9)
            }
        }
    }

    private func promptView(_ prompt: ChatPrompt) -> some View {
        ChatPromptView(prompt: prompt, controller: controller) { console = true }
            .id(prompt.id).chatConversationColumn()
    }

    @ViewBuilder private var workerChat: some View {
        if let error = conversation.error { notice(error) }
        if conversation.messages.isEmpty && conversation.outgoing.isEmpty {
            if conversation.loading { WorkspaceLoading("Loading conversation…").frame(maxHeight: .infinity) }
            else { empty(conversation.error == nil ? "No messages yet" : "Transcript unavailable") }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ChatMessageRows(messages: conversation.messages + conversation.outgoing, assistant: node.title,
                                    lazyHistorySpacing: 24) { message in
                        ChatMessageActions(message: message, unavailable: ChatReplay.unavailableReason(for: message)
                            ?? (canSend ? nil : "No verified live connection.")) { replay in
                            guard let recipient = selection.node.chatRecipient,
                                  (conversation.messages + conversation.outgoing).contains(where: replay.matches) else {
                                throw WorkspaceFailure("The selected message changed.")
                            }
                            try await replay.deliver { try await deliver($0, $1, to: recipient) }
                        }
                    }
                }.chatConversationColumn().padding(.vertical, 24)
            }.defaultScrollAnchor(.bottom)
        }
        if conversation.working && node.chatRecipient != nil && conversation.error == nil {
            WorkspaceLoading("Working…").padding(.bottom, 8)
        }
        if node.chatRecipient == nil { notice("No direct message connection") }
    }

    private func deliver(_ text: String, _ files: [ChatAttachment], to recipient: ChatRecipient) async throws {
        guard canSend else { throw WorkspaceFailure("Reconnect to the selected agent before sending.") }
        do {
            try await submit(text, files, to: recipient)
        } catch let failure as ChatFailure where failure.isDeliveryUnconfirmed {
            // A missing receipt can follow a successful write on any route.
            // Keep Return and Send blocked until this recipient is reviewed.
            selection.reviewRequired = true
            throw failure
        }
    }

    private func submit(_ text: String, _ files: [ChatAttachment], to recipient: ChatRecipient) async throws {
        if case .managedTask(let task) = recipient {
            if let session = selection.session {
                let worker = WorkerChatTarget(task: task, statePath: snapshot.statePath).worker
                let receipt = try await controller.agentReceipt(worker, workspace: home)
                guard try receipt.source(for: task).session == session else {
                    throw WorkspaceFailure("The agent session changed. Reopen the conversation.")
                }
            }
            try await conversation.submit(text, attachments: files) { try await send(text, recipient, files) }
        } else if let binding = selection.primaryBinding, binding.supportsSend {
            try await controller.sendAgentPrimary(text, attachments: files, to: binding, workspace: home)
        } else {
            let destination = controller.agentConsoleDestination
            do {
                try await send(text, recipient, files)
            } catch var draft as ConsoleDraft {
                guard let destination, destination == controller.agentConsoleDestination else {
                    throw WorkspaceFailure("The agent session changed. Reopen its conversation.")
                }
                draft.destination = destination
                throw draft
            }
        }
    }

    @ViewBuilder private var tasks: some View {
        if node.isRoot && !readOnly {
            Button {
                newTask = GraphComposeRequest(mode: .task, recipient: .orchestrator, title: node.title, symbol: node.symbol)
            } label: { AstraLabel("New task", icon: "plus") }
            .buttonStyle(AstraButtonStyle()).disabled(!canSend)
        }
        let rows = changed ? [node.task].compactMap { $0 } : model.assignments(for: node)
        let liveQuestions = Set(rows.flatMap { model.byID[$0.id]?.attention ?? [] }.map(GraphQuestionIdentity.init))
        let detached = selection.answers.keys.filter {
            selection.answers[$0]?.isEmpty == false && (changed || stale || !sameWorkspace || !liveQuestions.contains($0))
        }.sorted { $0.id < $1.id }
        ForEach(detached, id: \.self) { key in
            Text(key.text).font(.headline)
            Text(verbatim: selection.answers[key] ?? "").textSelection(.enabled)
            Button("Clear unsent answer") { selection.answers[key] = nil }
        }
        if rows.isEmpty { empty("No tasks recorded") }
        ForEach(rows) { task in
            VStack(alignment: .leading, spacing: 12) {
                Text(task.title).font(.system(size: 17, weight: .semibold)).textSelection(.enabled)
                HStack(spacing: 4) {
                    Text(task.project.name)
                    if let path = projectPath(task.project) {
                        WorkspacePathButton(path: path, actionLabel: "Copy project path", pasteboard: pathPasteboard)
                    }
                    Text(["·", task.statusLabel, task.briefRevision.map { "· Brief revision \($0)" }]
                        .compactMap { $0 }.joined(separator: " "))
                }.foregroundStyle(AstraStyle.muted)
                if let summary = task.summary, summary != task.title { Text(summary).textSelection(.enabled) }
                if let scope = task.scope, scope != task.summary { Text(scope).textSelection(.enabled) }
                ForEach(changed ? [] : model.byID[task.id]?.attention ?? []) { item in
                    if item.kind == .question {
                        let key = GraphQuestionIdentity(item)
                        GraphInlineAnswer(item: item, isReadOnly: !sameWorkspace || stale || changed,
                                          submitted: submitted.contains(key), onAnswer: answer,
                                          draft: Binding(get: { selection.answers[key] ?? "" }, set: { selection.answers[key] = $0 }))
                            .id(key)
                    } else if let url = item.url {
                        Link(destination: url) { AstraLabel("Review pull request", icon: "arrow-up-right") }
                    }
                }
                ForEach(task.artifacts) { file in TaskArtifactRow(file: file) { artifact = file } }
                if task.unavailableEvidence.contains(where: { $0.kind == "brief" }) {
                    Text("The accepted brief has no preview.").foregroundStyle(AstraStyle.muted)
                }
                if let openTask {
                    Button { dismiss(); openTask(task.id) } label: {
                        AstraLabel("Open task details", icon: "arrow-right")
                    }.buttonStyle(AstraButtonStyle()).disabled(busy)
                }
                Divider()
            }
        }
    }

    @ViewBuilder private var details: some View {
        let primaryTelemetry = controller.inlineProvider == nil ? controller.sessionTelemetry : controller.providerTelemetry
        let telemetry = primary ? primaryTelemetry : conversation.telemetry
        let latest = messages.last { $0.model != nil }?.model
        fact("Role", node.role)
        fact("Status", status)
        fact("Provider", provider)
        fact(telemetry.model == nil && latest != nil ? "Last reply model" : "Model", telemetry.model ?? latest ?? "Not reported")
        fact("Effort", telemetry.effort)
        fact("Session usage", telemetry.totalTokens.map { "\($0.formatted()) tokens" })
        let usage = primary ? controller.providerUsage : conversation.usage
        fact("Latest input", usage?.input.map { "\($0.formatted()) tokens" })
        fact("Latest output", usage?.output.map { "\($0.formatted()) tokens" })
        fact("Last call total", usage?.total.map { "\($0.formatted()) tokens" })
        fact("Context used", telemetry.contextUsed.map { "\($0.formatted()) tokens" } ?? "Not reported")
        fact("Context window", telemetry.contextLimit.map { "\($0.formatted()) tokens" } ?? "Not reported")
        Divider()
        if let parent = node.parentID.flatMap({ model.byID[$0] }) { fact("Parent", parent.title) }
        fact("Session", selection.session ?? node.native?.childID)
        let context = model.taskContext(for: node)
        if let project = context?.project {
            folder(node.native == nil ? "Project" : "Parent project", name: project.name, path: projectPath(project))
        } else if primary, let cwd = controller.primaryWorkingDirectory,
                  let project = snapshot.projects.first(where: { $0.path == cwd || $0.checkouts.contains(cwd) }) {
            folder("Project", name: project.name, path: cwd)
        }
        if let task = node.task {
            fact("Task", task.taskID)
            fact("Attempt", task.attemptID)
            fact("Workflow", task.workflowName)
            fact("Stage", task.workflowStage)
            fact("Delivery", task.deliveryStatus)
            fact("Commit", task.deliveryCommit)
            fact("Last update", task.updatedAt?.formatted())
        }
        fact("Parent attempt", node.native?.attemptID)
        folder("Workspace", path: context?.ownerHome ?? node.primary?.home ?? snapshot.home)
        fact("Connection", node.primary?.reason)
    }

    private func projectPath(_ project: PortfolioProject) -> String? {
        if let path = project.path { return path }
        return snapshot.projects.first { $0.registered && $0.id == project.id && $0.checkouts.count <= 1 }?.path
    }

    private func folder(_ label: String, name: String? = nil, path: String?) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(AstraStyle.muted).frame(width: 122, alignment: .leading)
            HStack(spacing: 4) {
                if let name { Text(verbatim: name).textSelection(.enabled) }
                if let path {
                    WorkspacePathButton(path: path, actionLabel: "Copy \(label.lowercased()) path", pasteboard: pathPasteboard)
                }
            }
        }
    }

    @ViewBuilder private func fact(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label).foregroundStyle(AstraStyle.muted).frame(width: 122, alignment: .leading)
                Text(verbatim: value).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var activity: some View {
        let turns = messages.compactMap(\.activity)
        if turns.isEmpty && node.task?.latestChange == nil {
            empty("No recorded activity", detail: "Public work updates appear here when the provider reports them.")
        }
        ForEach(turns) { turn in
            VStack(alignment: .leading, spacing: 7) {
                if let date = turn.startedAt {
                    Text(date.formatted()).font(.caption).foregroundStyle(AstraStyle.muted)
                }
                ChatWorkView(turn: turn, expanded: true)
            }
        }
        if let task = node.task, let update = task.latestChange {
            if let date = task.updatedAt { Text(date.formatted()).font(.caption).foregroundStyle(AstraStyle.muted) }
            Text(verbatim: update).textSelection(.enabled)
        }
    }
}

extension GraphModel {
    /// An observed child may reference the project of its recorded parent assignment.
    func taskContext(for node: GraphNode) -> PortfolioTask? {
        if let task = node.task { return task }
        guard let child = node.native, let parent = byID[child.parentTaskKey]?.task,
              child.attemptID == nil || child.attemptID == parent.attemptID else { return nil }
        return parent
    }

    /// A managed node owns its assignment and delegates its direct children.
    /// An observed native child has no task of its own.
    func assignments(for node: GraphNode) -> [PortfolioTask] {
        guard node.native == nil else { return [] }
        return [node.task].compactMap { $0 } + nodes.compactMap { $0.parentID == node.id ? $0.task : nil }
    }
}
