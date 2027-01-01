import Foundation

/// The declaration order is also the board's reading order. Omit empty lanes.
enum TaskBoardStatus: String, CaseIterable, Sendable {
    case queued, working, needsAnswer, needsApproval, blocked, waiting, needsModel, needsReview
    case idle, paused, stopping, interrupted, failed, unverified, unavailable
    case completed, cancelled, retired, archived

    var label: String {
        switch self {
        case .queued: "Queued"
        case .working: "Working"
        case .needsAnswer: "Needs answer"
        case .needsApproval: "Needs approval"
        case .blocked: "Blocked"
        case .waiting: "Waiting"
        case .needsModel: "Needs model"
        case .needsReview: "Needs review"
        case .idle: "Idle"
        case .paused: "Paused"
        case .stopping: "Stopping"
        case .interrupted: "Interrupted"
        case .failed: "Failed"
        case .unverified: "Needs verification"
        case .unavailable: "Unavailable"
        case .completed: "Completed"
        case .cancelled: "Cancelled"
        case .retired: "Retired"
        case .archived: "Archived"
        }
    }

    var symbol: String {
        switch self {
        case .queued: "circle.dashed"
        case .working: "circle.lefthalf.filled"
        case .needsAnswer: "questionmark.circle"
        case .needsApproval: "exclamationmark.shield"
        case .blocked: "exclamationmark.circle"
        case .waiting: "clock"
        case .needsModel: "cpu"
        case .needsReview: "doc.text.magnifyingglass"
        case .idle: "circle"
        case .paused: "pause.circle"
        case .stopping: "stop.circle"
        case .interrupted: "bolt.slash"
        case .failed: "xmark.circle"
        case .unverified: "exclamationmark.triangle"
        case .unavailable: "minus.circle"
        case .completed: "checkmark.circle"
        case .cancelled: "nosign"
        case .retired: "person.crop.circle.badge.minus"
        case .archived: "archivebox"
        }
    }
}

extension PortfolioTask {
    var cardTitle: String {
        for value in [threadTitle, summary, taskID] {
            if let line = value?.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isNewline).first {
                return String(line)
            }
        }
        return "Untitled task"
    }

    /// One card per task. A provider decision takes precedence over a question
    /// on the same assignment. Both remain independently actionable in Inbox.
    var boardStatus: TaskBoardStatus {
        if state == "retired" { return .retired }
        if nativeAgent?.archived == true || state == "archived" { return .archived }
        if isHistory {
            switch state {
            case "complete", "done", "completed": return .completed
            case "cancelled", "canceled": return .cancelled
            case "failed": return .failed
            default: return .archived
            }
        }
        if needsApproval { return .needsApproval }
        if decisions.contains(where: \.isOpen) { return .needsAnswer }
        if reviewURL != nil { return .needsReview }
        if nativeAgent?.awaitingModel == true { return .needsModel }
        // A worker can end a turn with a current blocker report and an idle
        // execution. Never relabel old or superseded work using message text.
        if let agent = nativeAgent, agent.reportedBlocker == true, agent.canDisplayBlocker { return .blocked }
        if dependencies.contains(where: \.blocking) { return .waiting }
        switch state {
        case "idle":
            if nativeAgent?.paused == true { return .paused }
            return nativeAgent?.queue.isEmpty == false ? .queued : .idle
        case "starting", "busy", "running", "working", "in-progress": return .working
        case "queued", "pending", "queued-request", "runnable", "accepted-request": return .queued
        case "blocked": return .blocked
        case "stopping": return .stopping
        case "interrupted": return .interrupted
        case "paused": return .paused
        case "failed": return .failed
        case "uncertain":
            guard nativeAgent?.isSettling == true else { return .unverified }
            return nativeAgent?.paused == true ? .stopping : .working
        case "complete", "done", "completed":
            // A report awaiting acceptance is still live work.
            return .needsReview
        case "cancelled", "canceled": return .cancelled
        case "unavailable": return .unavailable
        default:
            if state.hasPrefix("wait") { return .waiting }
            return isReconciliation ? .unverified : .unavailable
        }
    }

    var boardStatusLabel: String {
        switch boardStatus {
        case .needsAnswer, .needsApproval, .blocked, .needsReview: boardStatus.label
        default: statusLabel
        }
    }
}

struct TaskBoard: Sendable {
    struct Lane: Identifiable, Sendable {
        let id: TaskBoardStatus
        let tasks: [PortfolioTask]

        func visible(limit: Int, selected: String?) -> ArraySlice<PortfolioTask> {
            guard id == .completed else { return tasks[...] }
            // A deep link may point at a completion outside the first page.
            let index = selected.flatMap { key in tasks.firstIndex { $0.id == key } } ?? -1
            return tasks.prefix(max(limit, index + 1))
        }
    }

    static let pageSize = 10
    private(set) var lanes: [Lane] = []

    init(snapshot: PortfolioSnapshot, filter: TaskFilter = .init()) {
        var groups: [TaskBoardStatus: [PortfolioTask]] = [:]
        let term = filter.query
        for task in snapshot.tasks {
            if Task.isCancelled { return }
            guard filter.matches(task, term: term) else { continue }
            groups[task.boardStatus, default: []].append(task)
        }
        // Do not substitute message/activity or snapshot timestamps for
        // missing completions. Keep undated records in stable source order.
        groups[.completed]?.sort { lhs, rhs in
            switch (lhs.nativeAgent?.completedAtMs, rhs.nativeAgent?.completedAtMs) {
            case let (a?, b?): return a == b ? lhs.id < rhs.id : a > b
            case (_?, nil): return true
            default: return false
            }
        }
        lanes = TaskBoardStatus.allCases.compactMap { id in
            groups[id].map { Lane(id: id, tasks: $0) }
        }
    }

    func lane(for selection: String?) -> Lane? {
        guard let selection else { return nil }
        return lanes.first { lane in lane.tasks.contains { $0.id == selection } }
    }
}
