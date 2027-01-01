import Foundation

struct GraphNode: Identifiable {
    enum Status {
        case active, waiting, attention, complete, unavailable

        var symbol: String {
            switch self {
            case .active: "circle.fill"
            case .waiting: "circle.lefthalf.filled"
            case .attention: "exclamationmark.circle.fill"
            case .complete: "checkmark.circle"
            case .unavailable: "circle.dashed"
            }
        }
    }

    let id: String
    let parentID: String?
    let title: String
    let subtitle: String
    let role: String
    let symbol: String
    let status: Status
    let statusLabel: String
    let isHistorical: Bool
    var graphHidden = false
    var task: PortfolioTask?
    var native: PortfolioNativeChild?
    var primary: PortfolioPrimary?
    // Editor-only nodes have no task, layout position or lifecycle actions.
    var threadDraft: NativeAgent?
    var attention: [PortfolioAttention] = []

    var isRoot: Bool { id == GraphModel.rootID }
    var branch: GraphLayout.Branch {
        .init(id: id, parentID: parentID, isHistorical: isHistorical, usesHostParent: task?.nativeAgent != nil)
    }

    var hostAgent: NativeAgent? { task?.nativeAgent ?? primary?.nativeAgent ?? threadDraft }
    var threadTitle: String { task?.threadTitle ?? title }
    var chatRecipient: ChatRecipient? {
        if isRoot { return hostAgent?.allowsConversation == false ? nil : .orchestrator }
        if let task, task.canMessage { return .managedTask(task) }
        return nil
    }
}

struct GraphModel {
    static let rootID = "graph:orchestrator"
    static let rootTitle = "Orchestrator"

    private struct TaskAddress: Hashable {
        let home: String
        let id: String
    }

    let nodes: [GraphNode]
    let byID: [String: GraphNode]
    let orbitIndices: [String: Int]

    func orbitIndex(for id: String) -> Int {
        orbitIndices[id] ?? -1
    }

    var displayedNodes: [GraphNode] { nodes.filter { !$0.graphHidden } }

    init(_ snapshot: PortfolioSnapshot, visibility: [NativeTarget: Bool] = [:]) {
        let current: Set<String>?
        if !visibility.isEmpty, let candidates = snapshot.graphCandidates {
            current = PortfolioSnapshot.graphMembership(snapshot.tasks, candidates: candidates, overrides: visibility)
        } else {
            current = snapshot.currentGraphAgents
        }
        let attention = Dictionary(grouping: snapshot.attention, by: \.taskKey)
        let tasks = Dictionary(snapshot.tasks.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let scoped = Set(snapshot.domains.compactMap(\.coordinatorKey))
        let taskAddresses = Dictionary(grouping: tasks.values, by: {
            TaskAddress(home: $0.ownerHome ?? snapshot.home, id: $0.taskID)
        })

        var homeOwners: [String: Set<String>] = [:]
        for descendant in snapshot.descendants where descendant.valid && descendant.ownershipVerified {
            if let home = descendant.validatedHome, let parent = descendant.parentTaskKey, tasks[parent] != nil {
                homeOwners[home, default: []].insert(parent)
            }
        }
        for domain in snapshot.domains {
            if let home = domain.validatedHome, let parent = domain.coordinatorKey, tasks[parent] != nil {
                homeOwners[home, default: []].insert(parent)
            }
        }

        func parentForTask(_ task: PortfolioTask) -> String? {
            if task.nativeTarget != nil { return task.parentKey }
            let ownerHome = task.ownerHome ?? snapshot.home
            if let parentID = task.parentID {
                let address = TaskAddress(home: task.parentHome ?? ownerHome, id: parentID)
                if let matches = taskAddresses[address], matches.count == 1, let parent = matches.first, parent.id != task.id {
                    return parent.id
                }
            }
            if let owners = homeOwners[ownerHome], owners.count == 1, let parent = owners.first, parent != task.id {
                return parent
            }
            return Self.rootID
        }

        let primary = snapshot.primary
        let verifiedLive = primary?.status == "live" && primary?.identityVerified == true
        let rootLabel = switch primary?.status {
        case "live" where verifiedLive: "Connected"
        case "stale": "Connection stale"
        case "unavailable": "Unavailable"
        case "unregistered": "Unregistered"
        default: "Connection unknown"
        }
        let rootAgent = primary?.nativeAgent
        let rootStatus: GraphNode.Status = if let rootAgent {
            if rootAgent.needsReconciliation || primary?.identityVerified == false { .unavailable }
            else if rootAgent.state == "busy" || rootAgent.isSettling { .active }
            else if rootAgent.state == "blocked" { .attention }
            else { .waiting }
        } else { verifiedLive ? .active : .unavailable }
        let root = GraphNode(
            id: Self.rootID, parentID: nil, title: Self.rootTitle, subtitle: "Main conversation",
            role: "Orchestrator", symbol: "point.3.connected.trianglepath.dotted", status: rootStatus,
            statusLabel: rootAgent?.portfolioLabel ?? rootLabel, isHistorical: false, primary: primary,
            attention: attention[Self.rootID] ?? []
        )

        let managed = snapshot.tasks.map { task in
            let attention = attention[task.id, default: []]
            let individual = task.nativeAgent?.isIndividual == true
            let coordinator = scoped.contains(task.id) || task.role.lowercased().contains("coordinator")
                || task.role.lowercased().contains("orchestrator")
            let role = individual ? "Individual thread" : coordinator ? "Coordinator" : Self.roleLabel(task.role)
            let status = Self.taskStatus(task, attention: attention)
            let hidden = task.nativeAgent.map { visibility[$0.target] ?? $0.graphHidden } ?? false
            // Chat also consumes these records. A hidden live conversation
            // stays current there and is excluded only by graph renderers.
            let membership = hidden ? snapshot.graphCandidates : current
            let historical = membership.map { !$0.contains(task.id) } ?? task.isHistory
            let label: String
            if attention.contains(where: { $0.kind == .question }) {
                label = "Answer needed"
            } else if !individual, let agent = task.nativeAgent, task.state == "completed", !agent.archived,
                      task.observationQuality == "current", let accepted = agent.parentDelivered {
                let disposition = agent.acceptedByUser == true ? "Accepted by you" : "Accepted by parent"
                label = accepted ? disposition : "Awaiting parent acceptance"
            } else {
                label = task.statusLabel
            }
            return GraphNode(
                id: task.id, parentID: parentForTask(task), title: task.title,
                subtitle: task.project.id == "unassigned" ? role : "\(role) · \(task.project.displayName)",
                role: role, symbol: coordinator ? "point.3.connected.trianglepath.dotted" : Self.taskSymbol(task.role),
                status: status, statusLabel: label,
                isHistorical: historical && attention.isEmpty, graphHidden: hidden, task: task, attention: attention
            )
        }

        let nativeKeys = Set(snapshot.nativeChildren.map(\.key))
        let native = snapshot.nativeChildren.map { child in
            let parent = child.parentNativeKey.flatMap { nativeKeys.contains($0) ? $0 : nil } ?? child.parentTaskKey
            let status: GraphNode.Status = switch child.state {
            case "result": .complete
            case "interrupted": .attention
            case "started": .waiting
            default: .unavailable
            }
            let label = switch child.state {
            case "started": "Start observed"
            case "result": "Result observed"
            case "interrupted": "Interrupted"
            default: "State unknown"
            }
            return GraphNode(
                id: child.key, parentID: parent, title: child.provider.map { "\(Self.display($0)) subagent" } ?? "Native subagent",
                subtitle: child.childID, role: "Native subagent", symbol: "person", status: status,
                statusLabel: label, isHistorical: child.historical || child.state == "result", native: child
            )
        }

        var seen: Set<String> = []
        let nodes = ([root] + managed + native).filter { seen.insert($0.id).inserted }
        self.nodes = nodes
        self.orbitIndices = snapshot.orbitIndices ?? OrbitDeck.assign(nodes.map(\.id), home: snapshot.home)
        self.byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
    }

    private static func taskStatus(_ task: PortfolioTask, attention: [PortfolioAttention]) -> GraphNode.Status {
        if !attention.isEmpty { return .attention }
        if task.state == "failed" || task.state == "interrupted" { return .attention }
        if task.state == "cancelled" || task.state == "retired" { return .unavailable }
        if task.state == "completed" || (task.nativeTarget == nil && task.isHistory) { return .complete }
        if task.isReconciliation { return .unavailable }
        if task.nativeAgent?.isSettling == true { return .active }
        let observed = task.observationQuality == "current" ? task.observationState ?? task.state : task.state
        switch observed {
        case "working", "running", "busy": return .active
        case "blocked", "failed", "waiting-human": return .attention
        default: return .waiting
        }
    }

    static func display(_ value: String) -> String {
        value.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static func roleLabel(_ role: String) -> String {
        switch role.lowercased() {
        case "implementation", "implementer": "Implementer"
        case "research", "researcher": "Researcher"
        case "review", "reviewer": "Reviewer"
        case "test", "tester": "Tester"
        case "", "unknown": "Agent"
        default: display(role)
        }
    }

    private static func taskSymbol(_ role: String) -> String {
        switch role.lowercased() {
        case "implementation", "implementer": "hammer"
        case "research", "researcher": "magnifyingglass"
        case "review", "reviewer": "checkmark.seal"
        case "test", "tester": "checklist"
        default: "person"
        }
    }
}

struct GraphQuestionIdentity: Hashable {
    let id: String
    let taskKey: String
    let text: String
    let brief: Int?
    let workflow: String?
    let target: NativeTarget?

    init(_ item: PortfolioAttention) {
        id = item.id
        taskKey = item.taskKey
        text = item.decision?.question ?? item.text
        brief = item.decision?.briefRevision
        workflow = item.decision?.workflowRevision
        target = item.nativeQuestion?.target
    }
}
