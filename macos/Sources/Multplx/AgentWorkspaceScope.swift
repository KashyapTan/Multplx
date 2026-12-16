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

    func matches(_ state: NativeHostSnapshot?) -> Bool {
        guard !changed, let state, target.ownerID == state.ownerID else { return false }
        return state.agents.first { $0.id == agent.id } == agent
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
        page.filter { $0.origin.conversationID == target.conversationID }
    }

    func verifiedFile(_ row: NativeEvent) -> PortfolioArtifact? {
        guard let id = row.evidenceID, row.verified else { return nil }
        return files.first {
            $0.evidenceID == id && $0.evidenceTarget?.belongsToAssignment(row.origin) == true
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

enum AgentWorkspaceTab: String, CaseIterable, Identifiable {
    case task = "Task", timeline = "Timeline", results = "Results", files = "Files"
    case activity = "Activity", transcript = "Transcript", browser = "Browser"
    var id: String {
        switch self {
        case .task: "tasks"
        case .transcript: "chat"
        default: rawValue.lowercased()
        }
    }
    static func visible(browser: Bool) -> [Self] { allCases.filter { $0 != .browser || browser } }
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

    // This interval is between two recorded events, never a running timer.
    static func elapsed(_ row: NativeEvent, since task: NativeEventTask?) -> String? {
        guard let task, row.origin.belongsToAssignment(task.target),
              let start = task.acceptedAtMs.flatMap(date), let end = row.agentDate, end >= start else { return nil }
        return Duration.seconds(end.timeIntervalSince(start)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds],
                                                                             width: .abbreviated, maximumUnitCount: 2))
    }
}

/// A link to inspect in the user's browser, never a claim that an agent
/// controlled a browser. Only use the current brief and verified material.
struct AgentWebResource: Identifiable, Equatable {
    let url: URL
    let source: String
    var id: String { url.absoluteString }

    @MainActor private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    @MainActor
    static func links(in scope: AgentWorkspaceScope, task: NativeEventTask?, rows: [NativeEvent]) -> [Self] {
        guard !scope.changed else { return [] }
        var result = [Self]()
        var seen = Set<String>()
        func append(_ value: String, source: String) {
            guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme), url.user == nil, url.password == nil,
                  url.host?.isEmpty == false, CompanionBrowserLink.allows(url),
                  seen.insert(url.absoluteString).inserted else { return }
            result.append(Self(url: url, source: source))
        }
        func extract(_ text: String, source: String) {
            guard text.localizedCaseInsensitiveContains("http"), let detector else { return }
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                append(String(text[range]), source: source)
            }
        }
        if task?.target == scope.target, let text = task?.text { extract(text, source: "Assignment") }
        for file in scope.files where !file.isHistorical {
            if let path = file.sourcePath { append(path, source: file.displayTitle) }
        }
        for row in rows where row.target == scope.target && row.verified && row.category == "result"
                && row.origin.belongsToAssignment(scope.target) && !["superseded", "revoked"].contains(row.status) {
            extract(row.text, source: "Verified result")
        }
        return result
    }
}
