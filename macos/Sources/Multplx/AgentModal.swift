import ScrollChrome
import SwiftUI

extension View {
    /// Scale the conversation to the current content proposal on each resize.
    /// Only the opaque background extends under the native title bar.
    func agentWindow(scale: CGFloat, covered: Bool = false) -> some View {
        frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .contentShape(Rectangle())
            // Settings keeps the conversation mounted. Do not expose its
            // controls or leave the old identifier on an anonymous AX node.
            .accessibilityElement(children: covered ? .ignore : .contain)
            .accessibilityIdentifier(covered ? "" : "agent-window")
            .workspaceScale(scale)
            .background(AstraStyle.base.ignoresSafeArea())
            .background(AstraPresentationFocus().allowsHitTesting(false))
    }
}

struct AgentModal: View {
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
    var onClose: (() -> Void)?
    var pathPasteboard: NSPasteboard = .general

    @Environment(Workspace.self) private var workspace: Workspace?
    @EnvironmentObject private var controller: ChatController
    @Environment(PortfolioStore.self) private var store
    @Environment(NativeHostStore.self) private var host
    @Environment(FilePreviewNavigation.self) private var previews: FilePreviewNavigation?
    @State private var gallery = false
    @State private var optionsOpen = false
    @State private var standalonePreviews = FilePreviewNavigation()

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

    private var reader: FilePreviewNavigation { previews ?? workspace?.filePreviews ?? standalonePreviews }

    var body: some View {
        if previews == nil {
            inspector
                .background(AstraPresentationFocus(onMount: { reader.focus.anchor = $0 }).allowsHitTesting(false))
                .filePreviewLayer(reader, store: store, host: host, scale: 1)
        } else {
            inspector
        }
    }

    @ViewBuilder private var inspector: some View {
        if let workspace, let agent = node.hostAgent {
            let scope = AgentWorkspaceScope(agent: agent, node: node, model: model, snapshot: snapshot,
                                            changed: changed, readOnly: !sameWorkspace || stale || changed)
            @Bindable var active = selection
            AgentThreadsShell(workspace: workspace, scope: scope, selection: selection) { controls in
                AgentWorkspace(workspace: workspace, scope: scope, focus: focus, openTask: openTask, close: close,
                               tab: $active.workspaceTab, resumeVisit: selection.visit(in: workspace, agent: agent),
                               searchDetail: selection.searchDetail, threadControls: controls)
                    .id(selection.id)
            }
            .onChange(of: scope.readOnly ? nil : agent.handoffID, initial: true) { _, marker in
                if marker != nil { selection.adoptHandoff(current) }
            }
            .onChange(of: scope.readOnly || !agent.isIndividual ? nil : agent.provider, initial: true) { _, provider in
                if provider != nil { selection.adoptHandoff(current) }
            }
        } else {
            standaloneInspector.id(selection.id)
        }
    }

    // The standalone graph and status-only provider observations do not
    // have a workspace event source or a workspace navigation destination.
    private var standaloneInspector: some View {
        @Bindable var active = selection
        let tab = selection.workspaceTab
        return VStack(spacing: 0) {
            AgentConversationHeader(title: node.title, tab: $active.workspaceTab, optionsOpen: $optionsOpen,
                                    destinations: [.task], editing: false, close: close) {
                identity
                centerControl
            }
            Divider()
            if changed {
                notice("The assignment or owner changed. Reopen this agent to review its current conversation.")
            } else if stale {
                notice("Workspace data is stale. Sending will resume after refresh.")
            }
            if tab == .transcript {
                chat
            } else {
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        switch tab {
                        case .task: tasks
                        case .timeline:
                            let entries = AgentTimelineEntry.standalone(node)
                            if entries.isEmpty { empty("No timed events recorded.") }
                            else { AgentTimeline(entries: entries) }
                        default: empty("This view is unavailable in this workspace.")
                        }
                    }
                    .frame(maxWidth: 760, alignment: .leading).padding(.horizontal, 24).padding(.vertical, 24)
                }.chatMessageSurface().chatAppearance().id(tab)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .astraPanel()
        .interactiveDismissDisabled()
    }

    var centerControl: some View {
        WorkspaceToolbarButton(symbol: "scan", label: "Center this agent") {
            optionsOpen = false
            focus()
            close()
        }
        .disabled(changed || node.graphHidden)
    }

    private func close() {
        if let onClose {
            onClose()
        } else if let workspace, workspace.sheet?.agent?.id == selection.id {
            workspace.sheet = nil
        }
    }

    var avatarIndex: Int { changed ? -1 : model.orbitIndex(for: node.id) }

    func avatar(inspect: @escaping () -> Void) -> some View {
        Button(action: inspect) {
            OrbitAvatar(index: avatarIndex, size: 28).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .accessibilityLabel("Inspect \(OrbitCatalog.name(index: avatarIndex))")
        .help("Inspect \(OrbitCatalog.name(index: avatarIndex))")
        .disabled(!OrbitCatalog.names.indices.contains(avatarIndex))
    }

    private var identity: some View {
        HStack(spacing: 11) {
            avatar { gallery = true }
                .astraPopover(isPresented: $gallery) { OrbitGallery(index: avatarIndex, model: model) }
                .onChange(of: avatarIndex) { gallery = false }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: node.title)
                    .font(.astra(size: 16, weight: .semibold)).tracking(-0.4)
                    .lineLimit(1).truncationMode(.middle).help(node.title)
                Text([node.isRoot ? nil : node.role, provider, status].compactMap { $0 }.joined(separator: " · "))
                    .font(.astra(size: 12)).foregroundStyle(AstraStyle.muted).lineLimit(1)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func notice(_ text: String) -> some View {
        Text(verbatim: text).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            .textSelection(.enabled).lineLimit(3).help(text)
            .frame(maxWidth: 760, alignment: .leading).padding(.horizontal, 22).padding(.vertical, 8)
    }

    @ViewBuilder private var chat: some View {
        if node.native != nil {
            empty("Direct messages unavailable", detail: "The provider reported only this agent’s status.")
        } else if let agent = node.hostAgent, !changed, host.home.path == snapshot.home {
            NativeChatConversation(controller: controller, agent: agent,
                writable: sameWorkspace && !stale && agent.allowsConversation && host.hasLiveSnapshot,
                inChatModal: workspace?.sheet?.isSettings != true)
        } else {
            empty("Conversation unavailable", detail: readOnly ? "Sample workspace · Read only" :
                  "The current workspace has no verified conversation for this assignment.")
        }
    }

    private func empty(_ title: String, detail: String? = nil) -> some View {
        VStack(spacing: 9) {
            Text(title).font(.astra(size: 16, weight: .medium))
            if let detail { Text(verbatim: detail).foregroundStyle(AstraStyle.muted) }
        }
        .multilineTextAlignment(.center).frame(maxWidth: 410).padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var tasks: some View {
        HStack {
            if let project = model.taskContext(for: node)?.project, node.native != nil,
               let path = snapshot.agentProjectPath(project) {
                WorkspacePathButton(path: path, actionLabel: "Copy project path", pasteboard: pathPasteboard)
            }
            WorkspacePathButton(path: snapshot.home, actionLabel: "Copy workspace path", pasteboard: pathPasteboard)
        }
        if node.isRoot {
            ForEach(node.attention) { item in
                GraphInlineAnswer(item: item, isReadOnly: !sameWorkspace || stale || changed,
                                  selection: selection, submissions: submissions, onAnswer: answer)
            }
            ForEach(snapshot.artifacts.filter { $0.nativeTarget?.taskID == "main" }) { file in
                TaskArtifactRow(file: file) { reader.open(file, in: snapshot) }
            }
        }
        let rows = changed ? [node.task].compactMap { $0 } : model.assignments(for: node)
        let liveQuestions = Set((node.attention + rows.flatMap { model.byID[$0.id]?.attention ?? [] }).map(GraphQuestionIdentity.init))
        let detached = selection.answers.keys.filter {
            selection.answers[$0]?.isEmpty == false
                && (changed || stale || !sameWorkspace || !liveQuestions.contains($0) || submissions.status[$0] == .submitted)
        }.sorted { $0.id < $1.id }
        ForEach(detached, id: \.self) { key in
            Text(key.text).font(.astra(.headline))
            Text(verbatim: selection.answers[key] ?? "").textSelection(.enabled)
            Button("Clear unsent answer") { selection.answers[key] = nil }
                .disabled(submissions.status[key] == .sending)
        }
        if rows.isEmpty { empty("No tasks recorded") }
        ForEach(rows) { task in
            VStack(alignment: .leading, spacing: 12) {
                Text(task.title).font(.astra(size: 17, weight: .semibold)).textSelection(.enabled)
                HStack(spacing: 4) {
                    Text(task.project.displayName)
                    if let path = snapshot.agentProjectPath(task.project) {
                        WorkspacePathButton(path: path, actionLabel: "Copy project path", pasteboard: pathPasteboard)
                    }
                    Text(["·", task.statusLabel, task.briefRevision.map { "· Brief revision \($0)" }]
                        .compactMap { $0 }.joined(separator: " "))
                }.foregroundStyle(AstraStyle.muted)
                if let summary = task.summary, summary != task.title {
                    AgentDisclosure(text: summary, subject: "summary")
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
                ForEach(task.artifacts) { file in
                    TaskArtifactRow(file: file) { reader.open(file, in: snapshot) }
                }
                if task.unavailableEvidence.contains(where: { $0.kind == "brief" }) {
                    Text("The accepted brief has no preview.").foregroundStyle(AstraStyle.muted)
                }
                if let openTask {
                    Button {
                        // Workspace routing replaces its current selection.
                        // The standalone graph owns its overlay separately.
                        onClose?()
                        openTask(task.id)
                    } label: {
                        AstraLabel("Open in Tasks", icon: "arrow-right")
                    }.buttonStyle(AstraButtonStyle()).disabled(changed)
                }
                Divider()
            }
        }
    }
}

extension PortfolioSnapshot {
    func agentProjectPath(_ project: PortfolioProject) -> String? {
        if let path = project.path { return path }
        return projects.first { $0.registered && $0.id == project.id && $0.checkouts.count <= 1 }?.path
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
