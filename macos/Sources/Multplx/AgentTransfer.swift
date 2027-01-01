import SwiftUI

/// Moving responsibility is distinct from messaging or replacing an agent.
/// The host revalidates the task, parent, project scope and ownership leases.
struct AgentTransfer: Encodable, Identifiable, Sendable {
    let id = UUID()
    let target: NativeTarget
    let parent: NativeTarget
    let previousParent: NativeTarget
    let label: String

    enum CodingKeys: String, CodingKey { case target, parent }

    static func choices(for target: NativeTarget, in snapshot: NativeHostSnapshot) -> [Self] {
        guard !snapshot.readOnly, target.ownerID == snapshot.ownerID, target.taskID != "main",
              let task = snapshot.agents.first(where: { $0.target == target }), let old = task.parentID,
              ["idle", "failed"].contains(task.state), task.queue.isEmpty, !task.archived, target.turnID == nil,
              Set(snapshot.agents.map(\.id)).count == snapshot.agents.count else { return [] }
        let pending = Set(snapshot.questions.filter { $0.status == "pending" }.map(\.target))
        guard !pending.contains(target) else { return [] }
        let agents = Dictionary(uniqueKeysWithValues: snapshot.agents.map { ($0.id, $0) })
        guard let prior = agents[old], prior.target.ownerID == target.ownerID,
              !prior.archived, prior.target.turnID == nil, prior.queue.isEmpty,
              !prior.isWorking, !pending.contains(prior.target) else { return [] }

        // Peers share a session and can share a physical home. Follow the
        // recorded parents instead, excluding this assignment's own subtree.
        func root(of candidate: NativeAgent) -> String? {
            var node = candidate
            var seen = Set([target.conversationID])
            while seen.insert(node.id).inserted {
                guard node.target.ownerID == target.ownerID, !node.archived else { return nil }
                if node.target.taskID == "main" || node.isIndividual {
                    return node.parentID == nil && node.target.homeID == snapshot.homeID ? node.id : nil
                }
                guard let parentID = node.parentID, let next = agents[parentID] else { return nil }
                node = next
            }
            return nil
        }
        guard let source = root(of: prior) else { return [] }

        return snapshot.agents.compactMap { candidate in
            let parent = candidate.target
            guard candidate.id != old, candidate.state == "idle", parent.turnID == nil,
                  !candidate.paused, candidate.queue.isEmpty, !pending.contains(parent),
                  parent.taskID == "main" || candidate.isIndividual ||
                      ["coordinator", "sub-orchestrator"].contains(candidate.role),
                  root(of: candidate) == source else { return nil }
            return Self(target: target, parent: parent, previousParent: prior.target, label: candidate.name)
        }
    }

    func isCurrent(in snapshot: NativeHostSnapshot) -> Bool {
        Self.choices(for: target, in: snapshot).contains {
            $0.parent == parent && $0.previousParent == previousParent && $0.label == label
        }
    }

    @MainActor static func hasUnresolvedDrafts(_ drafts: ChatDrafts) -> Bool {
        !drafts.deliveries.isEmpty || drafts.managing || drafts.edit != nil || drafts.storageProblem != nil ||
            ([drafts.draft] + drafts.alternates).contains { $0.hasContent || $0.busy || $0.unconfirmed }
    }

    @MainActor func submit(host: NativeHostStore, drafts: ChatDrafts) async throws -> NativeReceipt {
        guard !Self.hasUnresolvedDrafts(drafts) else {
            throw WorkspaceFailure("Review the saved draft before transferring this assignment.")
        }
        guard host.isReady, let current = host.snapshot, isCurrent(in: current) else { throw NativeHostError.stale }
        guard !host.hasPendingAssignmentChange(target) else {
            throw NativeHostError.overloaded
        }
        host.pendingTransfers.insert(target)
        defer { host.pendingTransfers.remove(target) }
        let receipt: NativeReceipt = try await host.request("transfer", self, id: id.uuidString)
        guard receipt.status == "saved", receipt.id == id.uuidString else {
            throw NativeHostError(code: "unconfirmed", message: "Check the current parent before transferring again.")
        }
        return receipt
    }

    func confirmsTransfer(in snapshot: NativeHostSnapshot) -> Bool {
        guard !snapshot.readOnly, snapshot.ownerID == target.ownerID,
              snapshot.agents.contains(where: { $0.target.homeID == parent.homeID && $0.id == parent.conversationID }),
              let updated = snapshot.agents.first(where: { $0.id == target.conversationID }) else { return false }
        let next = updated.target
        return next.ownerID == target.ownerID && next.homeID == target.homeID && next.taskID == target.taskID
            && next.attemptID != target.attemptID && next.generation > target.generation
            && updated.parentID == parent.conversationID
    }
}

struct AgentTransferButton: View {
    let agent: NativeAgent
    @Environment(NativeHostStore.self) private var host
    @EnvironmentObject private var controller: ChatController
    @State private var selected: AgentTransfer?
    @State private var submission: MutationOutcome?
    @State private var checking = false
    private var working: Bool { submission == .pending || host.pendingTransfers.contains(agent.target) }
    @State private var outcome: String?

    var body: some View {
        let choices = host.snapshot.map { AgentTransfer.choices(for: agent.target, in: $0) } ?? []
        VStack(alignment: .leading, spacing: 8) {
            if let first = choices.first {
                AstraMenu("Transfer assignment…", items: choices.map { choice in
                    AstraMenuItem("\(choice.label) · \(choice.parent.conversationID)",
                                  id: "agent-transfer-to-" + choice.parent.conversationID) {
                        selected = choice
                    }
                })
                .id([first.target, first.previousParent] + choices.map(\.parent))
                .fixedSize().disabled(working || host.hasPendingAssignmentChange(agent.target) ||
                                      submission == .uncertain || !host.hasLiveSnapshot)
                .accessibilityIdentifier("agent-transfer")
            }
            if working {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(checking ? "Checking current parent…" : "Transferring assignment…")
                }
            }
            if submission == .uncertain {
                Button("Check current parent") {
                    guard submission == .uncertain else { return }
                    submission = .pending
                    checking = true
                    Task {
                        defer { checking = false }
                        await host.refresh()
                        guard host.isReady, let current = host.snapshot?.agents.first(where: { $0.id == agent.id }),
                              let parent = host.snapshot?.agents.first(where: { $0.id == current.parentID }) else {
                            submission = .uncertain
                            return
                        }
                        outcome = "Current parent · \(parent.name)"
                        submission = nil
                    }
                }
            }
            if let outcome, !working { Text(verbatim: outcome).textSelection(.enabled) }
        }
        .sheet(item: $selected) { intent in
            let drafts = controller.drafts.drafts(for: intent.target)
            let hasDraft = AgentTransfer.hasUnresolvedDrafts(drafts)
            let current = host.hasLiveSnapshot && agent.target == intent.target
                && host.snapshot.map { intent.isCurrent(in: $0) } == true
            VStack(alignment: .leading, spacing: 12) {
                Text("Transfer \(agent.name)?").font(.astra(.headline))
                Text("Move reporting responsibility to \(intent.label). This records a new attempt for the same assignment. No turn starts automatically. Its children continue their own work.")
                LabeledContent("Current parent", value: intent.previousParent.conversationID)
                LabeledContent("New parent", value: intent.parent.conversationID)
                LabeledContent("Conversation", value: intent.target.conversationID)
                LabeledContent("Revision", value: String(intent.target.revision))
                if hasDraft { Text("Review the existing draft in Chat. Drafts stay with the previous attempt.") }
                if !current { Text("The assignment or parent changed. Review the current team before continuing.") }
                HStack {
                    Spacer()
                    Button("Cancel", action: cancelReview).keyboardShortcut(.cancelAction)
                    Button("Transfer assignment") {
                        guard !working, submission != .uncertain, current, !hasDraft else { return }
                        submission = .pending
                        outcome = nil
                        selected = nil
                        Task {
                            do {
                                guard await host.readySnapshot(for: intent.target) != nil else {
                                    throw NativeHostError.stale
                                }
                                _ = try await intent.submit(host: host, drafts: drafts)
                                guard host.isReady, let snapshot = host.snapshot, intent.confirmsTransfer(in: snapshot) else {
                                    submission = .uncertain
                                    outcome = "Parent change unconfirmed. Check the current team before trying again."
                                    return
                                }
                                submission = .confirmed
                                outcome = "Transferred to \(intent.label)."
                            } catch {
                                submission = MutationOutcome.afterDispatch(error)
                                outcome = submission == .uncertain
                                    ? "Transfer unconfirmed. Check the current parent before trying again."
                                    : error.localizedDescription
                            }
                        }
                    }.disabled(!current || working || hasDraft).accessibilityIdentifier("agent-confirm-transfer")
                }
            }
            .padding(24).frame(width: 430).astraPanel()
            .astraModalClose(close: cancelReview)
        }
    }

    private func cancelReview() {
        selected = nil
        submission = .cancelled
        outcome = nil
    }
}
