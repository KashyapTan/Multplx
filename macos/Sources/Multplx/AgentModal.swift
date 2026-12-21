import SwiftUI

struct AgentModal: View {
    enum Tab: String, CaseIterable { case chat = "Chat", tasks = "Tasks", activity = "Activity", details = "Details" }

    let selection: GraphAgentSelection
    let current: GraphNode?
    let model: GraphModel
    let snapshot: PortfolioSnapshot
    let readOnly: Bool
    let stale: Bool
    let submissions: GraphAnswerSubmissions
    let send: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    let answer: (PortfolioAttention, String) async throws -> Void
    let focus: () -> Void
    let openTask: ((String) -> Void)?
    var pathPasteboard: NSPasteboard = .general

    @Environment(Workspace.self) private var workspace: Workspace?
    @EnvironmentObject private var controller: ChatController
    @Environment(PortfolioStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(NativeHostStore.self) private var host
    @State private var gallery = false
    @State private var tab = Tab.chat
    @State private var artifact: PortfolioArtifact?

    private var node: GraphNode { changed ? selection.node : current ?? selection.node }
    private var sameWorkspace: Bool { !readOnly && host.home.path == snapshot.home }
    private var changed: Bool {
        // Preview avatars are also inspected outside a mounted SwiftUI tree.
        // Only a live assignment change needs recovery or submission proof.
        if selection.matches(current) { return false }
        guard !readOnly, let expected = selection.node.hostAgent, let live = current?.hostAgent,
              selection.node.id == current?.id, expected.provider == live.provider else { return true }
        if selection.matches(current, afterRecoveryIn: host) { return false }
        return !controller.isCurrentFollowUp(from: expected.target, to: live.target)
    }
    private var provider: String? {
        (node.hostAgent?.provider ?? node.native?.provider ?? node.task?.provider).map(GraphModel.display)
    }
    private var status: String { node.statusLabel }

    var body: some View {
        if let workspace, let agent = node.hostAgent {
            let scope = AgentWorkspaceScope(agent: agent, node: node, model: model, snapshot: snapshot,
                                            changed: changed, readOnly: !sameWorkspace || stale || changed)
            @Bindable var active = selection
            AgentWorkspace(workspace: workspace, scope: scope, focus: focus, openTask: openTask, tab: $active.workspaceTab,
                           resumeVisit: selection.visit(in: workspace, agent: agent)) {
                details
            }
            .id(selection.id)
        } else {
            standaloneInspector
        }
    }

    // The standalone graph and status-only provider observations do not
    // have a workspace event source or a workspace navigation destination.
    private var standaloneInspector: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if changed {
                notice("The assignment or owner changed. Reopen this agent to review its current conversation.")
            } else if stale {
                notice("Workspace data is stale. Sending will resume after refresh.")
            }
            ZStack {
                chat.opacity(tab == .chat ? 1 : 0).allowsHitTesting(tab == .chat)
                    .disabled(tab != .chat).accessibilityHidden(tab != .chat)
                if tab != .chat {
                    AstraScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            switch tab {
                            case .tasks: tasks
                            case .details: details
                            case .activity: activity
                            case .chat: EmptyView()
                            }
                        }
                        .frame(maxWidth: 760, alignment: .leading).padding(.horizontal, 22).padding(.vertical, 24)
                    }.chatMessageSurface().id(tab)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .astraPanel()
        .interactiveDismissDisabled()
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: store) }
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

    var avatarIndex: Int { changed ? -1 : model.orbitIndex(for: node.id) }

    func avatar(inspect: @escaping () -> Void) -> some View {
        Button(action: inspect) {
            OrbitAvatar(index: avatarIndex, size: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Inspect \(OrbitCatalog.name(index: avatarIndex))")
        .help("Inspect \(OrbitCatalog.name(index: avatarIndex))")
        .disabled(!OrbitCatalog.names.indices.contains(avatarIndex))
    }

    private var identity: some View {
        HStack(spacing: 11) {
            avatar { gallery = true }
                .popover(isPresented: $gallery) { OrbitGallery(index: avatarIndex, model: model) }
                .onChange(of: avatarIndex) { gallery = false }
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
                .disabled(changed || node.graphHidden)
            WorkspaceToolbarButton(symbol: "x", label: "Close details") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private func notice(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).foregroundStyle(AstraStyle.muted)
            .textSelection(.enabled).lineLimit(3).help(text)
            .frame(maxWidth: 760, alignment: .leading).padding(.horizontal, 22).padding(.vertical, 8)
    }

    @ViewBuilder private var chat: some View {
        if node.native != nil {
            empty("Direct messages unavailable", detail: "The provider reported only this agent’s status.")
        } else if let agent = node.hostAgent, !changed, host.home.path == snapshot.home {
            NativeChatConversation(controller: controller, agent: agent,
                writable: sameWorkspace && !stale && agent.allowsConversation && host.hasLiveSnapshot)
        } else {
            empty("Conversation unavailable", detail: readOnly ? "Sample workspace · Read only" :
                  "The current workspace has no verified conversation for this assignment.")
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

    @ViewBuilder private var tasks: some View {
        if node.isRoot && sameWorkspace {
            TaskCreationButton().disabled(stale || changed)
        }
        if node.isRoot {
            ForEach(node.attention) { item in
                GraphInlineAnswer(item: item, isReadOnly: !sameWorkspace || stale || changed,
                                  selection: selection, submissions: submissions, onAnswer: answer)
            }
            ForEach(snapshot.artifacts.filter { $0.nativeTarget?.taskID == "main" }) { file in
                TaskArtifactRow(file: file) { artifact = file }
            }
        }
        let rows = changed ? [node.task].compactMap { $0 } : model.assignments(for: node)
        let liveQuestions = Set((node.attention + rows.flatMap { model.byID[$0.id]?.attention ?? [] }).map(GraphQuestionIdentity.init))
        let detached = selection.answers.keys.filter {
            selection.answers[$0]?.isEmpty == false
                && (changed || stale || !sameWorkspace || !liveQuestions.contains($0) || submissions.status[$0] == .submitted)
        }.sorted { $0.id < $1.id }
        ForEach(detached, id: \.self) { key in
            Text(key.text).font(.headline)
            Text(verbatim: selection.answers[key] ?? "").textSelection(.enabled)
            Button("Clear unsent answer") { selection.answers[key] = nil }
                .disabled(submissions.status[key] == .sending)
        }
        if rows.isEmpty { empty("No tasks recorded") }
        ForEach(rows) { task in
            VStack(alignment: .leading, spacing: 12) {
                Text(task.title).font(.system(size: 17, weight: .semibold)).textSelection(.enabled)
                HStack(spacing: 4) {
                    Text(task.project.displayName)
                    if let path = projectPath(task.project) {
                        WorkspacePathButton(path: path, actionLabel: "Copy project path", pasteboard: pathPasteboard)
                    }
                    Text(["·", task.statusLabel, task.briefRevision.map { "· Brief revision \($0)" }]
                        .compactMap { $0 }.joined(separator: " "))
                }.foregroundStyle(AstraStyle.muted)
                if let summary = task.summary, summary != task.title {
                    AgentDisclosure(text: summary, subject: "details")
                }
                if let scope = task.scope, scope != task.summary {
                    AgentDisclosure(text: scope, subject: "scope")
                }
                ForEach(changed ? [] : model.byID[task.id]?.attention ?? []) { item in
                    if item.kind == .question {
                        let key = GraphQuestionIdentity(item)
                        GraphInlineAnswer(item: item, isReadOnly: !sameWorkspace || stale || changed,
                                          selection: selection, submissions: submissions, onAnswer: answer)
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
                    Button {
                        // The workspace replaces content inside one sheet.
                        // Only the standalone graph owns a separate sheet.
                        if workspace == nil { dismiss() }
                        openTask(task.id)
                    } label: {
                        AstraLabel("Open task details", icon: "arrow-right")
                    }.buttonStyle(AstraButtonStyle()).disabled(changed)
                }
                Divider()
            }
        }
    }

    @ViewBuilder private var details: some View {
        if node.hostAgent == nil {
            fact("Role", node.role)
            fact("Status", status)
            fact("Provider", provider)
        }
        if let parent = node.parentID.flatMap({ model.byID[$0] }), node.hostAgent == nil {
            fact("Parent", parent.title)
        }
        let context = model.taskContext(for: node)
        if let project = context?.project {
            folder(node.native == nil ? "Project" : "Parent project", name: project.displayName, path: projectPath(project))
        }
        folder("Workspace", path: snapshot.home)
        if let agent = node.hostAgent {
            AgentInspection(agent: agent, snapshot: snapshot, readOnly: readOnly || stale || changed || !sameWorkspace
                || !host.isReady || host.snapshot?.agents.first(where: { $0.id == agent.id }) != agent)
        } else if let task = node.task {
            fact("Task", task.taskID)
            fact("Attempt", task.attemptID)
            fact("Workflow", task.workflowName)
            fact("Stage", task.workflowStage)
            fact("Delivery", task.deliveryStatus)
            fact("Commit", task.deliveryCommit)
            fact("Last update", task.updatedAt?.formatted())
        }
        fact("Parent attempt", node.native?.attemptID)
        if node.hostAgent == nil { fact("Connection", node.primary?.reason) }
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
        if let agent = node.hostAgent {
            Text(verbatim: agent.portfolioLabel).font(.headline)
            if let reason = agent.reason { AgentDisclosure(text: reason, subject: "details") }
            if agent.historyTruncated { EarlierMessagesNotice() }
            ChatMessageRows(messages: ChatTranscript.rows(for: agent), assistant: agent.name)
                .chatConversationColumn(inset: 0)
            if agent.messages.isEmpty {
                empty("No recorded activity", detail: "The host has no public messages for this conversation.")
            }
        } else if let update = node.task?.latestChange {
            Text(verbatim: update).textSelection(.enabled)
        } else { empty("No recorded activity") }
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
