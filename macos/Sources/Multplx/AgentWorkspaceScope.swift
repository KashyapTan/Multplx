import Foundation

/// One open assignment. A conversation can outlive the task, owner and
/// execution that the user selected. Only the current projection grants actions.
struct AgentWorkspaceScope {
    let agent: NativeAgent
    let node: GraphNode
    let model: GraphModel
    let snapshot: PortfolioSnapshot
    let changed: Bool
    let readOnly: Bool

    var target: NativeTarget { agent.target }

    // A later change to the session default cannot retarget an existing thread.
    var threadProjectLabel: String? {
        guard agent.isIndividual, let project = node.task?.project ?? snapshot.projects.first(where: { $0.id == agent.projectID }),
              project.id == agent.projectID else { return nil }
        return project.label(in: snapshot.projects)
    }

    private func projectedAgent(in state: NativeHostSnapshot?) -> NativeAgent? {
        guard !changed, let state, target.ownerID == state.ownerID,
              state.workspaceSessionID == nil || snapshot.primary?.nativeTarget?.conversationID == state.workspaceSessionID,
              let current = state.settingsAgent(target) else { return nil }
        return current
    }

    func matches(_ state: NativeHostSnapshot?) -> Bool {
        projectedAgent(in: state) == agent
    }

    // The event page may still show verification after the host accepted
    // this result. Use the latest disposition for the exact assignment.
    // Older hosts only expose delivery on the scoped event page.
    func resultStatus(for task: NativeEventTask?, in state: NativeHostSnapshot?) -> String? {
        guard let task, task.target == target, let current = projectedAgent(in: state) else { return nil }
        if current.parentDelivered ?? task.delivered { return "Delivered" }
        return task.verified && !task.delivered ? "Verified" : nil
    }

    // The conversation contains explicit recovery and held-queue controls.
    // ChatController separately authorizes messages, edits and reconciliation.
    func canControlConversation(in state: NativeHostSnapshot?) -> Bool {
        !readOnly && matches(state) && state?.readOnly == false && !agent.archived &&
            (agent.allowsConversation || agent.state == "uncertain" || agent.state == "stopping")
    }

    func related(_ id: String?) -> GraphNode? {
        guard !changed, let id, id != agent.id else { return nil }
        return model.nodes.first {
            $0.hostAgent?.id == id && $0.hostAgent?.target.ownerID == target.ownerID
        }
    }

    var parent: GraphNode? { related(agent.parentID) }

    /// Graph layout may put an unlinked agent near the root. It is not a
    /// delegation until the host reports this exact parent relationship.
    var children: [GraphNode] {
        guard !changed else { return [] }
        return model.nodes.filter {
            guard let child = $0.hostAgent else { return false }
            return child.id != agent.id && child.parentID == agent.id && child.target.ownerID == target.ownerID
        }
    }

    func recipient(_ node: GraphNode) -> String {
        if let task = node.task, task.threadSuffix != nil { return task.threadTitle }
        guard model.nodes.contains(where: { $0.id != node.id && $0.title == node.title }),
              let agent = node.hostAgent else { return node.title }
        return "\(node.title) · \(agent.id)"
    }

    var files: [PortfolioArtifact] {
        snapshot.artifacts.filter { $0.nativeTarget == target }
    }

    func dependency(_ pin: NativeTarget) -> GraphNode? {
        guard !changed, let node = model.byID[PortfolioTask.key(for: pin)],
              node.task?.matchesPrerequisite(pin, of: target) == true else { return nil }
        return node
    }

    func records(_ page: [NativeEvent]) -> [NativeEvent] {
        page.filter {
            $0.origin.conversationID == target.conversationID && $0.origin.homeID == target.homeID
                && $0.origin.taskID == target.taskID
        }
    }
}

// Scheduling pins an assignment before its first execution. Resolve only
// the same assignment under the current subject's owner. The pin itself
// never authorizes navigation, completion, a decision or any other action.
extension PortfolioTask {
    func matchesPrerequisite(_ pin: NativeTarget, of subject: NativeTarget) -> Bool {
        guard let current = nativeTarget, current.ownerID == subject.ownerID,
              current.taskID != "main", current.conversationID != subject.conversationID else { return false }
        return current.belongsToAssignment(pin)
    }
}

extension NativeEventTask {
    func prerequisites(in snapshot: PortfolioSnapshot) -> [PortfolioTask] {
        guard !dependencies.isEmpty else { return [] }
        let tasks = Dictionary(grouping: snapshot.tasks, by: \.id)
        return dependencies.compactMap { pin in
            guard let matches = tasks[PortfolioTask.key(for: pin)], matches.count == 1,
                  let task = matches.first, task.matchesPrerequisite(pin, of: target) else { return nil }
            return task
        }
    }

    func canOpenPrerequisite(_ task: PortfolioTask, in state: NativeHostSnapshot) -> Bool {
        guard target.ownerID == state.ownerID, state.agents.contains(where: { $0.target == target }),
              let destination = task.nativeTarget, state.agents.contains(where: { $0.target == destination }) else { return false }
        return dependencies.contains { task.matchesPrerequisite($0, of: target) }
    }
}

/// The tab bar exposes only the conversation and timeline. The remaining
/// destinations can also be opened by a widget or a saved resume point.
enum AgentWorkspaceTab: String, CaseIterable, Identifiable {
    case transcript = "Chat", timeline = "Timeline"
    case task = "Task", files = "Files"

    var id: String { self == .task ? "tasks" : rawValue.lowercased() }
    static let tabs: [Self] = [.transcript, .timeline]
    static let destinations: [Self] = [.task, .files]
}

extension NativeEvent {
    var agentDate: Date? { timestampMs.flatMap(AgentEventTime.date) }

    var agentLabel: String {
        switch kind {
        case "note" where category == "activity" && ["started", "completed", "failed", "interrupted", "not_submitted"].contains(status):
            "Conversation turn"
        case "progress": "Progress update"
        case "permission": "Permission request"
        case "question": "Question"
        case "result": "Result"
        case "assignment": "Assignment"
        case "delivery": "Delivery"
        default: GraphModel.display(kind)
        }
    }
}

enum AgentEventTime {
    static func date(_ milliseconds: UInt64) -> Date? {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        return milliseconds > 0 && date <= Date.distantFuture ? date : nil
    }
}
