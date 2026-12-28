import SwiftUI

struct AgentLifecycle: View {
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
                        .disabled(!host.controlState(available: request.available(in: host.snapshot),
                                                     readOnly: readOnly, pending: pending).isEnabled)
                }
            } else if !agent.queue.isEmpty && agent.target.taskID != "main" && agent.allowsConversation {
                Text(agent.isIndividual ? "Review queued messages in Chat." :
                        "Review queued messages in Chat. Cancellation protects unsent drafts.")
            } else if actions.isEmpty && !agent.allowsConversation {
                Text("Read-only entry.")
            }
            if agent.isIndividual {
                if !agent.archived, let reason = agent.archiveBlocker {
                    Text("Archive entry · \(reason)").textSelection(.enabled)
                }
            } else if agent.target.taskID != "main", agent.state != "retired", !agent.archived,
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
        .astraAlert("Discard this unsent draft?", isPresented: Binding(presenting: $discard), presenting: discard) { request in
            Button("Discard Draft", role: .destructive) {
                guard !pending, !readOnly, agent.target == request.target else { return }
                working = true
                result = nil
                recoveryPath = nil
                Task {
                    defer { working = false }
                    do {
                        guard await host.readySnapshot(for: request.target) != nil else { throw NativeHostError.stale }
                        try await request.perform(host: host)
                        result = "Draft discarded. The assignment remains cancelled."
                    } catch { result = error.localizedDescription }
                }
            }
            .disabled(!request.available(in: host.snapshot) || agent.target != request.target || readOnly || !host.hasLiveSnapshot)
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("This permanently removes the queued draft and its attachment references. Nothing will be sent.\n\n\(request.item.text.prefix(200))")
        }
        .sheet(item: $confirmation) { intent in
            VStack(alignment: .leading, spacing: 14) {
                Text("\(intent.action.title) for \(intent.label)?").font(.astra(.headline))
                Text(intent.action.detail)
                if intent.action == .cancel && !agent.queue.isEmpty {
                    Text("Routed messages will stay in the assignment history. If any unsent drafts remain, cancellation will stop without deleting them.")
                }
                if intent.action == .resume && agent.projectProfileOverlap == true {
                    Text("Resume uses the same checkout.")
                    if let reason = agent.reason { Text(verbatim: reason) }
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
                        .disabled(pending || readOnly || !host.hasLiveSnapshot || intent.target != agent.target || !actions.contains(intent.action)
                                  || (intent.action == .resume && intent.resume != AgentResume(agent.target, in: host.snapshot)))
                        .accessibilityHint(Text(intent.action.detail))
                        .accessibilityIdentifier("agent-confirm-action")
                }.buttonStyle(AstraButtonStyle())
            }.padding(24).frame(width: 420).astraPanel()
            .astraModalClose { confirmation = nil }
        }
    }

    @ViewBuilder private func controls(_ actions: [AgentAction]) -> some View {
        Button(agent.hasPausedAssignment ? "Refresh status" : "Check delivery") {
            working = true
            result = nil
            recoveryPath = nil
            Task {
                defer { working = false }
                await host.refresh()
                if let updated = host.snapshot?.agents.first(where: { $0.target.belongsToAssignment(agent.target) }),
                   host.problem == nil {
                    result = "Last recorded state · \(updated.portfolioLabel)"
                } else {
                    result = agent.hasPausedAssignment ? "Couldn’t refresh the status." : "Delivery remains unverified."
                }
            }
        }
        .help(agent.hasPausedAssignment ? "Refresh the status without resending anything" : "Refresh the delivery record without resending anything")
        .accessibilityIdentifier("agent-check-delivery")
        ForEach(actions) { action in
            let resume = action == .resume ? AgentResume(agent.target, in: host.snapshot) : nil
            Button(action.title) {
                confirmation = Intent(action: action, target: agent.target, label: agent.name, resume: resume)
            }
            .disabled(readOnly || !host.hasLiveSnapshot || (action == .resume && resume == nil))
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
                guard await host.readySnapshot(for: intent.target) != nil else { throw NativeHostError.stale }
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
