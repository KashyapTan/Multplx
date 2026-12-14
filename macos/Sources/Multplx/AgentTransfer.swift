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

        func eligibleAncestor(_ candidate: NativeAgent) -> Bool {
            var node = candidate
            var seen = Set([target.conversationID])
            while seen.insert(node.id).inserted {
                guard node.target.ownerID == target.ownerID, !node.archived else { return false }
                if node.target.taskID == "main" { return node.parentID == nil }
                guard let parentID = node.parentID, let next = agents[parentID] else { return false }
                node = next
            }
            return false
        }

        return snapshot.agents.compactMap { candidate in
            let parent = candidate.target
            guard candidate.id != old, candidate.state == "idle", parent.turnID == nil,
                  !candidate.paused, candidate.queue.isEmpty, !pending.contains(parent),
                  parent.taskID == "main" || ["coordinator", "sub-orchestrator"].contains(candidate.role),
                  eligibleAncestor(candidate) else { return nil }
            return Self(target: target, parent: parent, previousParent: prior.target, label: candidate.name)
        }
    }

    func isCurrent(in snapshot: NativeHostSnapshot) -> Bool {
        Self.choices(for: target, in: snapshot).contains {
            $0.parent == parent && $0.previousParent == previousParent && $0.label == label
        }
    }

    static func hasUnresolvedDrafts(_ drafts: ChatDrafts) -> Bool {
        drafts.managing || drafts.edit != nil || drafts.storageProblem != nil ||
            ([drafts.draft] + drafts.alternates).contains { $0.hasContent || $0.busy || $0.unconfirmed }
    }

    @MainActor func submit(host: NativeHostStore, drafts: ChatDrafts) async throws -> NativeReceipt {
        guard !Self.hasUnresolvedDrafts(drafts) else {
            throw WorkspaceFailure("Review the saved draft before transferring this assignment.")
        }
        guard host.isReady, let current = host.snapshot, isCurrent(in: current) else { throw NativeHostError.stale }
        return try await host.request("transfer", self, id: id.uuidString)
    }
}

struct AgentTransferButton: View {
    let agent: NativeAgent
    @Environment(NativeHostStore.self) private var host
    @EnvironmentObject private var controller: ChatController
    @State private var selected: AgentTransfer?
    @State private var working = false
    @State private var outcome: String?

    var body: some View {
        let choices = host.snapshot.map { AgentTransfer.choices(for: agent.target, in: $0) } ?? []
        VStack(alignment: .leading, spacing: 8) {
            if !choices.isEmpty {
                Menu("Transfer assignment…") {
                    ForEach(choices, id: \.parent) { choice in
                        Button("\(choice.label) · \(choice.parent.conversationID)") { selected = choice }
                    }
                }
                .fixedSize().disabled(working || !host.isReady)
                .accessibilityIdentifier("agent-transfer")
            }
            if working { ProgressView().controlSize(.small) }
            if let outcome { Text(verbatim: outcome).textSelection(.enabled) }
        }
        .sheet(item: $selected) { intent in
            let drafts = controller.drafts.drafts(for: intent.target)
            let hasDraft = AgentTransfer.hasUnresolvedDrafts(drafts)
            let current = host.isReady && agent.target == intent.target
                && host.snapshot.map { intent.isCurrent(in: $0) } == true
            VStack(alignment: .leading, spacing: 12) {
                Text("Transfer \(agent.name)?").font(.headline)
                Text("Move reporting responsibility to \(intent.label). This records a new attempt for the same assignment. No turn starts automatically. Its children continue their own work.")
                LabeledContent("Current parent", value: intent.previousParent.conversationID)
                LabeledContent("New parent", value: intent.parent.conversationID)
                LabeledContent("Conversation", value: intent.target.conversationID)
                LabeledContent("Revision", value: String(intent.target.revision))
                if hasDraft { Text("Review the existing draft in Chat. Drafts stay with the previous attempt.") }
                if !current { Text("The assignment or parent changed. Review the current team before continuing.") }
                HStack {
                    Spacer()
                    Button("Cancel") { selected = nil }.keyboardShortcut(.cancelAction)
                    Button("Transfer assignment") {
                        guard !working, current, !hasDraft else { return }
                        working = true
                        selected = nil
                        Task {
                            defer { working = false }
                            do {
                                let receipt = try await intent.submit(host: host, drafts: drafts)
                                outcome = "\(GraphModel.display(receipt.status)) · \(receipt.message)"
                            } catch {
                                outcome = error.localizedDescription
                            }
                        }
                    }.disabled(!current || working || hasDraft).accessibilityIdentifier("agent-confirm-transfer")
                }
            }
            .padding(24).frame(width: 430).astraPanel()
        }
    }
}
