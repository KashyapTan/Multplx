import AppKit

/// The flat view and the 3D texture use the same visible information. Stable
/// values also let Metal update just the changed card on snapshot refresh.
struct GraphCardContent: Equatable {
    let title: String
    let subtitle: String
    let status: String
    let detail: String
    let icon: String
    let statusIcon: String
    let root: Bool
    let historical: Bool
    let collapsed: Bool
    let role: String
    let agentID: String
    let attention: Bool
    let question: Bool
    @MainActor var avatar: String? { root ? nil : AstraAvatar(role: role, id: agentID).asset }

    init(_ node: GraphNode, placement: GraphLayout.Placement) {
        role = node.role
        agentID = node.id
        attention = node.status == .attention
        question = node.attention.contains { $0.kind == .question }
        root = node.isRoot
        historical = node.isHistorical
        title = node.title
        subtitle = node.subtitle
        status = node.statusLabel
        collapsed = placement.collapsedDescendants > 0
        if collapsed {
            detail = "\(placement.collapsedDescendants) folded"
        } else if placement.hiddenHistory > 0 {
            detail = "+\(placement.hiddenHistory) history"
        } else if root {
            detail = "\(placement.visibleChildren) direct"
        } else if let agent = node.hostAgent {
            detail = agent.queue.isEmpty ? GraphModel.display(agent.provider) : "\(agent.queue.count) queued"
        } else {
            detail = node.task?.taskID ?? node.native?.childID ?? ""
        }
        icon = node.graphIcon
        statusIcon = node.graphStatusIcon
    }

}

extension GraphNode {
    var graphIcon: String {
        if isRoot { return "network" }
        if native != nil { return "workflow" }
        return switch role {
        case "Coordinator": "git-branch"
        case "Reviewer": "list-checks"
        case "Researcher": "search"
        case "Tester": "circle-check"
        default: "square-terminal"
        }
    }
    var graphStatusIcon: String {
        switch status {
        case .active: isRoot ? "circle-dot" : "circle-dashed"
        case .unavailable: "circle-alert"
        case .attention: "circle-question-mark"
        case .complete: "circle-check"
        case .waiting: "clock-3"
        }
    }
}
