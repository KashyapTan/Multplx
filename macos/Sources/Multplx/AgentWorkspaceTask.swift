import SwiftUI

struct AgentWorkspaceTask: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let task: NativeEventTask?
    let progress: NativeEvent?
    let writable: Bool
    let openTask: ((String) -> Void)?
    let showDetails: () -> Void
    @EnvironmentObject private var controller: ChatController
    @State private var unavailable = false

    var body: some View {
        let agent = scope.agent
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: scope.node.title).font(.title2.weight(.semibold))
                    .textSelection(.enabled).accessibilityAddTraits(.isHeader)
                AstraInfoButton("Assignment details") {
                    fact("State", agent.portfolioLabel)
                    fact("Role", scope.node.role)
                    if let date = task?.acceptedAtMs.flatMap(AgentEventTime.date) {
                        fact("Assigned", date.formatted(date: .abbreviated, time: .standard))
                    }
                    fact("Revision", String(scope.target.revision))
                    fact("Requested model", agent.requestedModel ?? "No request recorded")
                    fact("Actual model", agent.actualModel ?? "Unverified")
                }
                .accessibilityIdentifier("agent-assignment-details")
            }
            if let brief = task?.text, !brief.isEmpty {
                AgentDisclosure(text: brief, subject: "assignment")
            }
            if let reason = agent.reason, !reason.isEmpty, reason != task?.text {
                AgentDisclosure(text: reason, subject: "details")
            }
        }
        if !scope.changed {
            ForEach(controller.questions(for: agent), id: \.chatIdentity) { question in
                if question.status == "pending", question.target == scope.target, question.answerBlocker(for: agent) == nil {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(question.kind == "question" ? "Your answer is needed" : "Permission requested")
                            .font(.headline)
                        Text(verbatim: "\(scope.recipient(scope.node)) · \(agent.provider) · Revision \(scope.target.revision)")
                            .font(.callout).foregroundStyle(AstraStyle.muted)
                        PermissionRequestText(text: question.text, review: CodexPermissionReview(question, provider: agent.provider))
                        if question.kind == "permission" {
                            OrbitInboxPermission(question: question, controller: controller)
                        } else {
                            OrbitInboxReply(question: question, controller: controller)
                        }
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 12))
                    .disabled(!writable || !agent.allowsConversation)
                } else {
                    ChatPromptView(question: question, agent: agent, controller: controller)
                        .disabled(!writable && question.status != "uncertain")
                }
            }
        }
        if scope.matches(workspace.host.snapshot),
           let report = TaskBlockerReport.current(workspace.host.events(for: scope.target), for: agent) {
            TaskBlockerReport(report: report)
        } else if let progress, progress.text != agent.reason {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Latest progress").font(.headline)
                    if let date = progress.agentDate {
                        Text(date, format: .dateTime.month().day().hour().minute())
                            .font(.callout).foregroundStyle(AstraStyle.muted).help(date.formatted())
                    }
                }
                AgentDisclosure(text: progress.text, subject: "update")
            }
        }
        VStack(alignment: .leading, spacing: 8) {
            if let project = scope.node.task?.project, project.registered { fact("Project", project.displayName) }
            if let requested = agent.requestedModel, requested != agent.actualModel {
                fact("Requested model", requested)
            }
            fact("\(GraphModel.display(agent.provider)) · Actual model", agent.actualModel ?? "Unverified")
            if let task, task.delivered || task.verified {
                fact("Result", task.delivered ? "Delivered" : "Verified")
            }
        }
        if let parent = scope.parent {
            relatives("Parent", [parent])
        } else if !scope.node.isRoot && !scope.changed {
            Text("Parent unavailable").foregroundStyle(AstraStyle.muted)
        }
        let children = scope.children
        if !children.isEmpty {
            relatives("Delegated to", children)
        }
        if let dependencies = task?.dependencies, !dependencies.isEmpty {
            let resolved = dependencies.compactMap(scope.dependency)
            relatives("Dependencies", resolved)
            if resolved.count != dependencies.count {
                Text("Some earlier dependencies are unavailable.").foregroundStyle(AstraStyle.muted)
            }
        }
        if unavailable {
            Text("The selected assignment changed. Reopen it from the graph.").foregroundStyle(.orange)
        }
        Divider()
        ViewThatFits(in: .horizontal) {
            HStack { actions }
            VStack(alignment: .leading) { actions }
        }
        .buttonStyle(AstraButtonStyle())
    }

    private func fact(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(verbatim: value).textSelection(.enabled).multilineTextAlignment(.trailing)
        } label: {
            Text(title).foregroundStyle(AstraStyle.muted)
        }
    }

    @ViewBuilder private var actions: some View {
        AstraIconButton("Details", icon: "details", action: showDetails)
        if scope.node.isRoot {
            TaskCreationButton().disabled(!writable)
        } else if let openTask {
            Button("Open task details") { openTask(scope.node.id) }.disabled(scope.changed)
        }
        AstraIconButton("Inbox", icon: "inbox") { workspace.sheet = .activity }
    }

    private func relatives(_ label: String, _ nodes: [GraphNode]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.headline)
            ForEach(nodes) { relative in
                Button {
                    guard let target = relative.hostAgent?.target,
                          scope.matches(workspace.host.snapshot),
                          workspace.showAgent(target) else {
                        unavailable = true
                        return
                    }
                } label: {
                    HStack(spacing: 10) {
                        OrbitAvatar(index: scope.model.orbitIndex(for: relative.id), size: 26)
                        Text(verbatim: scope.recipient(relative)).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        Text(verbatim: relative.statusLabel).foregroundStyle(AstraStyle.muted)
                        AstraIcon("chevron-right", size: 14)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).astraSelection(false)
                .accessibilityIdentifier("agent-relative-" + relative.id)
            }
        }
    }
}

struct AgentWorkspaceFiles: View {
    let scope: AgentWorkspaceScope
    let writable: Bool
    let open: (PortfolioArtifact) -> Void

    var body: some View {
        let files = scope.files
        HStack {
            Text("Files and evidence").font(.title3.weight(.semibold))
            Spacer()
            if !scope.node.isRoot, writable, scope.agent.projectID != nil {
                ProjectWorkReview(target: scope.target)
            }
        }
        if files.isEmpty {
            Text("No verified artifacts for this agent.").foregroundStyle(AstraStyle.muted)
        }
        ForEach(files) { file in
            TaskArtifactRow(file: file) { open(file) }
                .accessibilityIdentifier("agent-file-" + file.id)
        }
        if let unavailable = scope.node.task?.unavailableEvidence, !unavailable.isEmpty {
            AstraDisclosure("Evidence without a preview (\(unavailable.count))") {
                ForEach(unavailable) { file in
                    HStack(spacing: 6) {
                        Text(verbatim: file.displayTitle).textSelection(.enabled)
                        if let path = file.copyPath {
                            WorkspacePathButton(path: path, actionLabel: "Copy artifact path")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
