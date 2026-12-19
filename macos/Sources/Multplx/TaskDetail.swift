import SwiftUI

struct TaskDetail: View {
    let task: PortfolioTask
    let snapshot: PortfolioSnapshot
    let readOnly: Bool
    let reply: (PortfolioAttention) -> Void
    let open: (PortfolioArtifact) -> Void
    let message: (GraphComposeRequest) -> Void
    let showAgent: (String) -> Void
    let showTask: (String) -> Void
    @State private var recorded = false
    @Environment(NativeHostStore.self) private var host: NativeHostStore?
    @State private var reports: NativeEventFeed?

    private var scopedAgent: NativeAgent? {
        guard let host, host.home.path == snapshot.home, let agent = task.nativeAgent,
              agent.target.ownerID == host.snapshot?.ownerID,
              host.snapshot?.agents.contains(agent) == true else { return nil }
        return agent
    }

    var body: some View {
        let attention = snapshot.attention.filter { $0.taskKey == task.id }
        let blocker = scopedAgent.flatMap { agent in
            reports.flatMap { TaskBlockerReport.current($0, for: agent) }
        }
        AstraScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                header
                ForEach(attention) { notice($0) }
                if let blocker { TaskBlockerReport(report: blocker) }
                if let summary = task.summary, summary != task.title, summary != task.latestChange, !summary.isEmpty {
                    AgentDisclosure(text: summary, subject: "details")
                }
                if let change = task.latestChange, change != blocker?.text, change != task.title, !change.isEmpty {
                    VStack(alignment: .leading, spacing: 11) {
                        sectionTitle("Latest update")
                        AgentDisclosure(text: change, subject: "update")
                    }
                }
                if let agent = scopedAgent, let reports, reports.isCurrent,
                   let record = reports.task, record.target == agent.target, !record.dependencies.isEmpty {
                    prerequisites(record)
                }
                ForEach(task.dependencies.filter(\.blocking)) { dependency in
                    let target = snapshot.tasks.first { $0.id == dependency.taskKey }
                    Button { showTask(dependency.taskKey) } label: {
                        HStack {
                            AstraIcon("clock-3")
                            Text("Waiting for " + (target?.title ?? dependency.taskID))
                            if target != nil { AstraIcon("chevron-right", size: 13) }
                        }
                    }
                    .buttonStyle(AstraButtonStyle()).disabled(target == nil)
                }
                if let url = task.reviewURL, !attention.contains(where: { $0.url == url }) {
                    reviewLink(url)
                }
                if let agent = task.nativeAgent {
                    AgentInspection(agent: agent, snapshot: snapshot, readOnly: readOnly, showsTaskContext: false)
                }
                artifacts
                if task.nativeAgent == nil { recordedState }
            }
            .lineSpacing(4)
            .font(.system(size: 15))
            .frame(maxWidth: 742, alignment: .leading)
            .padding(.horizontal, 34).padding(.top, 18).padding(.bottom, 34)
            .frame(maxWidth: .infinity)
        }
        .task(id: scopedAgent?.target) {
            reports = nil
            guard let host, let agent = scopedAgent else { return }
            // One scoped read supplies both the pinned prerequisites and
            // blocker reports, independently of the agent modal and Inbox.
            let feed = NativeEventFeed(host: host, target: agent.target)
            reports = feed
            await feed.follow()
        }
    }

    @ViewBuilder private func prerequisites(_ record: NativeEventTask) -> some View {
        let links = record.prerequisites(in: snapshot)
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Dependencies")
            ForEach(links) { linked in
                Button {
                    guard let state = host?.snapshot, reports?.isCurrent == true,
                          let current = reports?.task, current.target == record.target,
                          current.canOpenPrerequisite(linked, in: state) else { return }
                    showTask(linked.key)
                } label: {
                    HStack {
                        Text(verbatim: linked.title)
                        Text(verbatim: linked.statusLabel).foregroundStyle(AstraStyle.muted)
                        AstraIcon("chevron-right", size: 13)
                    }
                }
                .buttonStyle(AstraButtonStyle())
                .help("Open prerequisite task details.")
                .accessibilityLabel(Text(verbatim: "Open prerequisite \(linked.title)"))
                .accessibilityValue(Text(verbatim: linked.statusLabel))
            }
            if links.count != record.dependencies.count {
                Text("Some earlier dependencies are unavailable.").foregroundStyle(AstraStyle.muted)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                AstraIcon("folder")
                let projectName = task.project.label(in: snapshot.projects)
                Text(verbatim: projectName).lineLimit(1).truncationMode(.middle).help(projectName)
                if let path = task.project.path { WorkspacePathButton(path: path, actionLabel: "Copy project path") }
                if task.nativeAgent == nil || snapshot.tasks.contains(where: { $0.title == task.title && $0.id != task.id }) {
                    Text("/").foregroundStyle(AstraStyle.muted)
                    Text(verbatim: task.taskID).foregroundStyle(AstraStyle.muted).lineLimit(1)
                        .truncationMode(.middle).help(task.taskID).textSelection(.enabled)
                }
                Spacer()
                HStack(spacing: 2) {
                    WorkspaceToolbarButton(symbol: "message-square", label: "Message agent",
                        help: !task.canMessage ? "No verified message route" : nil) {
                        message(GraphComposeRequest(mode: .message, recipient: .managedTask(task),
                            title: task.title, symbol: "bubble.left"))
                    }
                    .disabled(readOnly || !task.canMessage)
                    .accessibilityIdentifier("task-message-agent")
                    WorkspaceToolbarButton(symbol: "agent", label: "View agent") { showAgent(task.id) }
                        .accessibilityIdentifier("task-view-agent")
                }.foregroundStyle(AstraStyle.muted)
            }.font(.system(size: 13, weight: .medium))
            Text(task.title).font(.system(size: 28, weight: .semibold)).textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                AstraIcon(TaskSections.icon(task))
                Text("\(task.statusLabel)  ·  \(task.role.capitalized)")
                if let updated = task.updatedAt {
                    Text("·  Updated \(updated.formatted(.relative(presentation: .numeric)))")
                        .help(updated.formatted())
                }
            }.font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
    }

    private func notice(_ item: PortfolioAttention) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                AstraIcon(item.kind == .question ? "messages-square" : "git-pull-request", size: 19)
                Text(item.kind == .question ? "Your answer is needed" : "Pull request")
                    .font(.system(size: 14, weight: .semibold))
            }
            AgentDisclosure(text: item.text, subject: item.kind == .question ? "question" : "details")
            if item.kind == .question {
                Button { reply(item) } label: {
                    AstraLabel("Answer in conversation", icon: "reply")
                }
                .buttonStyle(AstraButtonStyle(primary: true)).disabled(readOnly)
            } else if let url = item.url { reviewLink(url) }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(AstraStyle.line))
    }

    private func reviewLink(_ url: URL) -> some View {
        Link(destination: url) {
            AstraLabel("Review pull request", icon: "open-external")
        }.buttonStyle(AstraButtonStyle(primary: true)).help(url.absoluteString)
    }

    private var artifacts: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            sectionTitle("Artifacts").padding(.bottom, 12)
            Divider()
            if task.artifacts.isEmpty {
                Text("No artifacts yet").font(.system(size: 14)).foregroundStyle(AstraStyle.muted)
                    .padding(.vertical, 12)
            }
            ForEach(task.artifacts) { file in
                TaskArtifactRow(file: file) { open(file) }
                    .accessibilityIdentifier("task-artifact-\(file.id)")
            }
            Divider()
            if !task.unavailableEvidence.isEmpty {
                AstraDisclosure("Evidence without a preview (\(task.unavailableEvidence.count))") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(task.unavailableEvidence) { file in
                            HStack {
                                Text(verbatim: file.displayTitle)
                                Text(file.kind)
                                if let path = file.sourcePath { WorkspacePathButton(path: path, actionLabel: "Copy artifact path") }
                            }
                        }
                    }.padding(10)
                }
                .font(.system(size: 13)).foregroundStyle(AstraStyle.muted).padding(.top, 15)
            }
        }
    }

    private var recordedState: some View {
        VStack(alignment: .leading, spacing: 15) {
            Button { recorded.toggle() } label: {
                HStack(spacing: 8) {
                    AstraIcon(recorded ? "chevron-down" : "chevron-right", size: 14)
                    Text("Recorded state")
                    Spacer()
                }.padding(6).contentShape(Rectangle())
            }.buttonStyle(.plain).astraSelection(false)
                .accessibilityIdentifier("task-recorded")
                .accessibilityValue(recorded ? "Expanded" : "Collapsed")
            if recorded {
                VStack(alignment: .leading, spacing: 9) {
                    fact("Task", task.taskID)
                    fact("State", task.state)
                    fact("Provider", task.provider)
                    fact("Commit", task.deliveryCommit)
                    let workflow = [task.workflowName, task.workflowStage].compactMap { $0 }.joined(separator: " · ")
                    fact("Workflow", workflow)
                    if let number = task.briefRevision { fact("Brief", "Revision \(number)") }
                    if !task.sessions.isEmpty {
                        AstraDisclosure("Sessions (\(task.sessions.count))") {
                            ForEach(task.sessions.indices, id: \.self) { index in
                                let session = task.sessions[index]
                                fact(session.current ? "Current session" : "Past session",
                                     [session.provider, session.state, session.sessionID].compactMap { $0 }.joined(separator: " · "))
                            }
                        }
                    }
                }.padding(.horizontal, 8)
            }
        }.foregroundStyle(AstraStyle.muted).font(.system(size: 13))
    }

    @ViewBuilder private func fact(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(label) {
                Text(verbatim: value).foregroundStyle(AstraStyle.text).textSelection(.enabled)
            }
        }
    }
}

struct ReplySheet: View {
    let item: PortfolioAttention
    let answer: (PortfolioAttention, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var failure: String?
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Answer in conversation").font(.system(size: 18, weight: .semibold))
            Text(item.title).font(.callout).foregroundStyle(AstraStyle.muted).lineLimit(2)
            Divider()
            AstraScrollView {
                Text(verbatim: item.text).textSelection(.enabled).lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            TextField("Your answer", text: $text, axis: .vertical).lineLimit(4...6).textFieldStyle(.plain)
                .padding(13).background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(AstraStyle.line))
                .disabled(sending).accessibilityIdentifier("task-answer")
            if let failure {
                Text(failure).foregroundStyle(AstraStyle.muted).textSelection(.enabled).lineLimit(2).help(failure)
            }
            HStack {
                Spacer()
                if sending { WorkspaceLoading("Sending answer…") }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(sending)
                    .buttonStyle(AstraButtonStyle())
                Button("Send answer") {
                    sending = true
                    Task {
                        defer { sending = false }
                        do { try await answer(item, text); dismiss() }
                        catch {
                            failure = error.localizedDescription
                        }
                    }
                }.keyboardShortcut(.defaultAction)
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .font(.system(size: 15)).padding(24).readerFrame().background(AstraStyle.base)
        .interactiveDismissDisabled(sending)
    }
}
