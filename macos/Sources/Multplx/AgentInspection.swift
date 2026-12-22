import SwiftUI

extension PortfolioDecision {
    var isSettled: Bool { state == "answered" || state == "superseded" }
}

struct AgentInspection: View {
    let agent: NativeAgent
    let snapshot: PortfolioSnapshot
    let readOnly: Bool
    var showsTaskContext = true

    var body: some View {
        let target = agent.target
        VStack(alignment: .leading, spacing: 12) {
            Text("Assignment").font(.headline)
            AgentGraphControl(agent: agent, readOnly: readOnly)
            if let parentID = agent.parentID {
                let parent = snapshot.tasks.first { $0.nativeTarget?.conversationID == parentID }
                value("Parent", parent?.title ?? (parentID == snapshot.primary?.nativeTarget?.conversationID
                      ? "Orchestrator" : "Unavailable"))
            }
            if showsTaskContext { value("State", agent.portfolioLabel) }
            value("Provider", GraphModel.display(agent.provider))
            if agent.historyTruncated { value("History", "Only recent messages are available") }
            if agent.messages.isEmpty { value("Transcript", "No public messages reported") }
            if let actual = agent.actualModel, agent.requestedModel == actual {
                value("Requested and actual model", actual)
            } else {
                value("Requested model", agent.requestedModel ?? "No request recorded")
                value("Actual model", agent.actualModel ?? "Unverified · Provider did not report a model")
                if agent.actualModel != nil && agent.requestedModel != nil {
                    AstraLabel("Reported model differs from the request", icon: "triangle-alert")
                }
            }
            if !agent.queue.isEmpty || agent.paused {
                value("Queue", "\(agent.queue.count) saved · \(agent.queue.filter(\.held).count) held")
            }
            if showsTaskContext, let reason = agent.reason {
                AgentDisclosure(text: reason, subject: "details")
            }
            if let task = snapshot.tasks.first(where: { $0.nativeTarget == target }) {
                decisions(task.decisions)
            }
            DisclosureGroup("Identity and ownership") {
                VStack(alignment: .leading, spacing: 8) {
                    if let parentID = agent.parentID { value("Parent conversation", parentID) }
                    if let usage = agent.usage {
                        value("Tokens", "\(usage.inputTokens.formatted()) in · \(usage.outputTokens.formatted()) out")
                    }
                    value("Recorded state", agent.state)
                    value("Provider ID", agent.provider)
                    value("Home", target.homeID)
                    value("Owner", target.ownerID)
                    value("Epoch", String(target.epoch))
                    value("Conversation", target.conversationID)
                    value("Assignment", target.taskID)
                    value("Attempt", target.attemptID)
                    value("Generation", String(target.generation))
                    value("Revision", String(target.revision))
                    value("Execution", target.executionID)
                    value("Session", target.sessionID ?? "Unverified")
                    value("Turn", target.turnID ?? "No verified turn")
                    if let observed = snapshot.generatedAt { value("Observed", observed.formatted()) }
                }.padding(.top, 10)
            }
            if !readOnly, agent.projectID != nil, target.taskID != "main" {
                ProjectWorkReview(target: target)
            }
            AgentLifecycle(agent: agent, readOnly: readOnly)
            if !readOnly {
                AgentTransferButton(agent: agent)
            }
            AgentTeamStopButton(root: target, readOnly: readOnly)
        }
        .font(.system(size: 13))
    }

    @ViewBuilder
    private func decisions(_ items: [PortfolioDecision]) -> some View {
        let history = items.filter(\.isSettled)
        let current = items.filter { !$0.isSettled && (showsTaskContext || !$0.isOpen) }
        ForEach(current) { decision($0) }
        if !history.isEmpty {
            AstraDisclosure("Decision history (\(history.count))") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(history) { decision($0) }
                }.padding(.top, 10)
            }
        }
    }

    private func decision(_ item: PortfolioDecision) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Question · \(GraphModel.display(item.state))").fontWeight(.medium)
            AgentDisclosure(text: item.question, subject: "question")
        }
    }

    private func value(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(verbatim: value).textSelection(.enabled).multilineTextAlignment(.trailing)
        } label: {
            Text(verbatim: title).foregroundStyle(AstraStyle.muted)
        }
    }
}

private struct AgentLifecycle: View {
    let agent: NativeAgent
    let readOnly: Bool
    @Environment(NativeHostStore.self) private var host
    @State private var confirmation: Intent?
    @State private var discard: CancelledQueueDiscard?
    @State private var working = false
    @State private var recoveryPath: String?
    @State private var result: String?

    private struct Intent: Identifiable {
        let id = UUID()
        let action: AgentAction
        let target: NativeTarget
        let label: String
        let resume: AgentResume?
    }

    private var pending: Bool {
        working || host.pendingAgentActions[agent.target] != nil || host.pendingTransfers.contains(agent.target)
    }

    var body: some View {
        let actions = host.snapshot.map { AgentAction.available(for: agent.target, in: $0) } ?? []
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if let reason = agent.reportingBlocker, !agent.archived,
               !["cancelled", "retired"].contains(agent.state) {
                Text(verbatim: reason).textSelection(.enabled)
                if actions.contains(.complete) {
                    Text("Review the verified result before choosing Mark complete.")
                }
            }
            if agent.isSettling {
                Text("Waiting for this turn to finish.")
            } else if agent.state == "uncertain" {
                Text("Delivery unconfirmed. Saved work stays paused until the host verifies the result.")
            } else if agent.state == "cancelled" && !agent.queue.isEmpty {
                Text("This assignment is cancelled. You can copy unsent text or discard an individual draft. Routed messages are protected.")
                ForEach(agent.queue) { item in
                    let request = CancelledQueueDiscard(target: agent.target, item: item)
                    Text(verbatim: item.text).textSelection(.enabled)
                    if !item.attachments.isEmpty { Text("Attachments · \(item.attachments.count)") }
                    Button("Discard unsent draft…") { discard = request }
                        .disabled(pending || readOnly || !host.isReady || !request.available(in: host.snapshot))
                }
            } else if !agent.queue.isEmpty && agent.target.taskID != "main" && agent.allowsConversation {
                Text("Review queued messages in Chat. Cancellation protects unsent drafts.")
            } else if actions.isEmpty && !agent.allowsConversation {
                Text("Read-only entry.")
            }
            if agent.target.taskID != "main", agent.state != "retired", !agent.archived,
               agent.hasLifecycleProjection {
                AstraDisclosure("Unavailable actions") {
                    if let snapshot = host.snapshot, let reason = AgentAction.archiveRestriction(agent, in: snapshot) {
                        Text("Archive entry · \(reason)").textSelection(.enabled)
                    }
                    if let reason = agent.retirementBlocker {
                        Text("Retire agent · \(reason)").textSelection(.enabled)
                    }
                    if let reason = agent.completionBlocker {
                        Text("Mark complete · \(reason)").textSelection(.enabled)
                    }
                    if let reason = agent.cancellationBlocker {
                        Text("Cancel assignment · \(reason)").textSelection(.enabled)
                    }
                }
            }
            if pending {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for confirmation…")
                }.accessibilityElement(children: .combine)
            } else if let result {
                HStack {
                    Text(verbatim: result).textSelection(.enabled)
                    if let recoveryPath { WorkspacePathButton(path: recoveryPath, actionLabel: "Copy recovery folder path") }
                }
            }
            if let issue = host.problem { AgentDisclosure(text: issue.message, subject: "error") }
            ViewThatFits(in: .horizontal) {
                HStack { controls(actions) }
                VStack(alignment: .leading) { controls(actions) }
            }
            .buttonStyle(AstraButtonStyle())
            .disabled(pending)
        }
        .alert("Discard this unsent draft?", isPresented: Binding(presenting: $discard), presenting: discard) { request in
            Button("Discard Draft", role: .destructive) {
                guard !pending, !readOnly, agent.target == request.target else { return }
                working = true
                result = nil
                recoveryPath = nil
                Task {
                    defer { working = false }
                    do {
                        try await request.perform(host: host)
                        result = "Draft discarded. The assignment remains cancelled."
                    } catch { result = error.localizedDescription }
                }
            }
            .disabled(!request.available(in: host.snapshot) || agent.target != request.target || readOnly || !host.isReady)
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("This permanently removes the queued draft and its attachment references. Nothing will be sent.\n\n\(request.item.text.prefix(200))")
        }
        .sheet(item: $confirmation) { intent in
            VStack(alignment: .leading, spacing: 14) {
                Text("\(intent.action.title) for \(intent.label)?").font(.headline)
                Text(intent.action.detail)
                if intent.action == .cancel && !agent.queue.isEmpty {
                    Text("Routed messages will stay in the assignment history. If any unsent drafts remain, cancellation will stop without deleting them.")
                }
                if let review = intent.resume?.review { Text(verbatim: review) }
                if intent.target != agent.target || !actions.contains(intent.action) {
                    Text("This action is no longer available. Go back to review the latest assignment details.")
                }
                let children = host.snapshot?.agents.filter { $0.parentID == intent.target.conversationID } ?? []
                if !children.isEmpty {
                    Text("Only this agent is affected. These direct reports keep their own work and questions.")
                    Text(verbatim: children.map(\.name).joined(separator: ", ")).textSelection(.enabled)
                }
                Text("\(GraphModel.display(agent.provider)) · Revision \(intent.target.revision)")
                    .foregroundStyle(AstraStyle.muted).textSelection(.enabled)
                HStack {
                    Spacer()
                    Button("Go back") { confirmation = nil }.keyboardShortcut(.cancelAction)
                    Button(intent.action.title) { perform(intent) }
                        .disabled(pending || readOnly || !host.isReady || intent.target != agent.target || !actions.contains(intent.action)
                                  || (intent.action == .resume && intent.resume != AgentResume(agent.target, in: host.snapshot)))
                        .accessibilityHint(Text(intent.action.detail))
                        .accessibilityIdentifier("agent-confirm-action")
                }.buttonStyle(AstraButtonStyle())
            }.padding(24).frame(width: 420).astraPanel()
        }
    }

    @ViewBuilder private func controls(_ actions: [AgentAction]) -> some View {
        Button("Check delivery") {
            working = true
            result = nil
            recoveryPath = nil
            Task {
                defer { working = false }
                await host.refresh()
                if let updated = host.snapshot?.agents.first(where: { $0.target.belongsToAssignment(agent.target) }),
                   host.problem == nil {
                    result = "Last recorded state · \(updated.portfolioLabel)"
                } else { result = "Delivery remains unverified." }
            }
        }
        .help("Refresh the delivery record without resending anything")
        .accessibilityIdentifier("agent-check-delivery")
        ForEach(actions) { action in
            let resume = action == .resume ? AgentResume(agent.target, in: host.snapshot) : nil
            Button(action.title) {
                confirmation = Intent(action: action, target: agent.target, label: agent.name, resume: resume)
            }
            .disabled(readOnly || !host.isReady || (action == .resume && resume == nil))
            .help(action.detail)
            .accessibilityIdentifier("agent-action-" + action.rawValue)
        }
    }

    private func perform(_ intent: Intent) {
        guard !pending, !readOnly, intent.target == agent.target else { return }
        confirmation = nil
        working = true
        result = nil
        recoveryPath = nil
        Task {
            defer { working = false }
            do {
                let receipt = try await intent.action.perform(on: intent.target, host: host, id: intent.id.uuidString, reviewed: intent.resume)
                guard host.isReady, let current = host.snapshot, current.cursor >= receipt.cursor else {
                    result = "Change unconfirmed. Check delivery before trying again."
                    return
                }
                if intent.action == .retire, let path = ProjectWorkSnapshot.recoveryPath(receipt.message) {
                    result = "\(GraphModel.display(receipt.status)) · Agent retired. Branch and files kept on disk."
                    recoveryPath = path
                } else {
                    result = "\(GraphModel.display(receipt.status)) · \(receipt.message)"
                }
            } catch {
                result = error.localizedDescription
                if host.isReady { await host.refresh() }
            }
        }
    }
}
