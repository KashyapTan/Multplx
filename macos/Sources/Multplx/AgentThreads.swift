import Foundation

/// A presentation only. A completed assignment may still await its parent's
/// acceptance, and an idle conversation can still have a question to answer.
enum AgentThreadStatus: String, CaseIterable {
    case needsMe = "Needs me", working = "Working", waiting = "Waiting", done = "Done"

    init(node: GraphNode, state: NativeHostSnapshot?) {
        guard let agent = node.hostAgent else { self = .waiting; return }
        if agent.archived || ["retired", "cancelled"].contains(agent.state) {
            self = .done
        } else if node.attention.contains(where: { $0.kind == .question }) || node.task?.needsApproval == true
                    || agent.pendingApplicationApproval == true || agent.awaitingModel
                    || state?.modelRequests.contains(where: { $0.target == agent.target }) == true
                    || (node.isRoot && state?.questions.contains(where: {
                        $0.kind == "permission" && $0.target == agent.target && $0.status == "pending" && !$0.id.isEmpty
                    }) == true) {
            self = .needsMe
        } else if agent.state == "completed" {
            self = .done
        } else if agent.isSettling || ["busy", "starting", "stopping"].contains(agent.state) {
            self = .working
        } else {
            self = .waiting
        }
    }
}

/// One row per session conversation, including graph-hidden and historical
/// agents. GraphLayout supplies a stable, cycle-safe depth-first order. Its
/// fallback edges are for placement only and must never imply delegation.
struct AgentThreads {
    struct Row: Identifiable {
        var id: String { node.id }
        let node: GraphNode
        let agent: NativeAgent
        let status: AgentThreadStatus
        let parent: String?
        let depth: Int
        let isLast: Bool
        let continuing: IndexSet
        fileprivate var threadSuffix: String?

        var provider: ChatHarness? { ChatHarness(rawValue: agent.provider) }

        var modelDescription: String { Self.modelDescription(for: agent) }

        static func modelDescription(for agent: NativeAgent) -> String {
            let name = ChatHarness(rawValue: agent.provider)?.displayName ?? (agent.provider.isEmpty || agent.provider == "pending"
                ? "Provider pending" : agent.provider)
            let model: String
            if let actual = agent.actualModel, !actual.isEmpty { model = actual }
            else if let requested = agent.preferences?.model ?? agent.requestedModel, !requested.isEmpty {
                model = "Requested " + requested
            } else { model = "Model unconfirmed" }
            var parts = [name, model]
            if let effort = agent.preferences?.effort, !effort.isEmpty {
                parts.append("Effort " + ModelChoice.effortName(effort))
            }
            return parts.joined(separator: " · ")
        }

        var roleDescription: String { agent.isIndividual ? role + " · Worker" : role }

        // Put the distinguishing part first on the narrower, tail-truncated line.
        var subtitle: String { threadSuffix.map { $0 + " · " + role } ?? role }
        var recipient: String { threadSuffix.map { node.title + " · " + $0 } ?? node.title }

        var role: String {
            if node.isRoot { return "Head orchestrator" }
            return node.role == "Coordinator" ? "Sub-orchestrator" : node.role
        }
    }

    let rows: [Row]

    init(model: GraphModel, state: NativeHostSnapshot?) {
        let branches = model.nodes.filter { $0.hostAgent != nil }.map(\.branch)
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: branches, showHistory: true)
        var parents = [String: String]()
        var last = [String: String]()
        for placement in layout.placements {
            guard let child = model.byID[placement.id]?.hostAgent,
                  let parentID = placement.parentID, let parent = model.byID[parentID]?.hostAgent,
                  child.parentID == parent.id, child.target.ownerID == parent.target.ownerID else { continue }
            parents[placement.id] = parentID
            last[parentID] = placement.id
        }

        var ordered = [Row]()
        var position = [String: Int]()
        for placement in layout.placements {
            guard let node = model.byID[placement.id], let agent = node.hostAgent else { continue }
            let parent = parents[node.id].flatMap { position[$0] }.map { ordered[$0] }
            var continuing = parent?.continuing ?? IndexSet()
            if let parent, !parent.isLast { continuing.insert(parent.depth - 1) }
            position[node.id] = ordered.count
            ordered.append(Row(node: node, agent: agent, status: AgentThreadStatus(node: node, state: state),
                               parent: parent?.id, depth: parent.map { $0.depth + 1 } ?? 0,
                               isLast: parent.map { last[$0.id] == node.id } ?? true, continuing: continuing))
        }
        Self.distinguishThreads(&ordered)
        rows = ordered
    }

    // Compare the full session before search or status grouping hides a peer.
    // Only extend a shared suffix. Row order and the current turn are irrelevant.
    private static func distinguishThreads(_ rows: inout [Row]) {
        let threads = rows.indices.filter { rows[$0].agent.isIndividual }
        guard threads.count > 1 else { return }
        let titles = Dictionary(grouping: threads) { rows[$0].node.title }
        for group in titles.values where group.count > 1 {
            var pending = group
            var width = 4
            while !pending.isEmpty {
                let suffixes = Dictionary(grouping: pending) { rows[$0].agent.id.suffix(width) }
                pending.removeAll(keepingCapacity: true)
                for (suffix, matches) in suffixes {
                    if matches.count == 1 {
                        rows[matches[0]].threadSuffix = String(suffix)
                    } else if matches.contains(where: { rows[$0].agent.id.count > width }) {
                        pending += matches
                    }
                }
                width += 1
            }
        }
    }
}

extension Workspace {
    /// Both rails enter through the same route. A click can outlive its
    /// session, the source editor or the exact turn shown in the list.
    @discardableResult
    func openThread(_ target: NativeTarget, from selection: GraphAgentSelection,
                    in snapshot: PortfolioSnapshot) -> Bool {
        guard sheet?.agent === selection, let original = selection.node.hostAgent?.target,
              let current = store.snapshot, snapshot.home == current.home,
              snapshot.primary?.nativeTarget?.conversationID == current.primary?.nativeTarget?.conversationID,
              chat.agent(for: target)?.target == target else { return false }
        let source = chat.displayedAgent(for: original)?.target ?? original
        if source == target {
            // A task can point back to the currently mounted Timeline, Files
            // or a clipped search result. Reuse its editor and visit.
            selection.searchDetail = nil
            selection.workspaceTab = .transcript
            return true
        }
        guard !chat.drafts.hasInput(for: source) || chat.drafts.canLeave(source) else { return false }
        return showAgent(target)
    }
}
