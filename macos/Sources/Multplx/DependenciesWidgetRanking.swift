import Foundation

struct DependenciesWidgetRanking {
    struct Dependent: Identifiable {
        let task: PortfolioTask
        let record: NativeDependencyRow
        var id: String { task.id }
        var outstanding: String {
            guard let count = record.remaining else { return "Stale or unavailable link" }
            switch count {
            case 0: return "Direct prerequisites met"
            case 1: return "Last missing prerequisite"
            default: return "\(count) prerequisites missing"
            }
        }

        var otherLimits: String {
            var limits = [String]()
            switch record.gate {
            case "capacity": limits.append("Capacity full")
            case "background_capacity": limits.append("Background capacity full")
            case "coordinator_capacity": limits.append("Coordinator capacity full")
            case "provider_capacity": limits.append("Provider capacity full")
            case "project_capacity": limits.append("Project capacity full")
            case "decision": limits.append("Decision pending")
            case "execution": limits.append("Execution in progress")
            case "none", "dependencies": break
            default: limits.append("Other limit")
            }
            if record.paused { limits.append("Queue paused") }
            else if !record.queueReady { limits.append("Queue not ready") }
            return limits.joined(separator: ", ")
        }
    }

    struct Prerequisite: Identifiable {
        let task: PortfolioTask
        let dependents: [Dependent]
        let lastFor: Int
        var id: String { task.id }
        var waiting: String {
            guard let first = dependents.first else { return "No dependent tasks" }
            let name = first.task.title
            switch dependents.count {
            case 1: return name
            case 2: return "\(name) and \(dependents[1].task.title)"
            default: return "\(name) and \(dependents.count - 1) others"
            }
        }

        var relationship: String {
            "\(waiting) \(dependents.count == 1 ? "needs" : "need") \(task.title)"
        }

        var lastRequirement: String? {
            guard lastFor > 0 else { return nil }
            return lastFor == 1 ? "Final prerequisite for one task" : "Final prerequisite for \(lastFor) tasks"
        }
    }

    let ranked: [Prerequisite]
    let unresolved: [Dependent]
    let met: [Dependent]

    var summary: (value: String, label: String) {
        if !unresolved.isEmpty {
            return ("Check", unresolved.count == 1 ? "1 task with missing links" : "\(unresolved.count) tasks with missing links")
        }
        if let top = ranked.first {
            return ("\(ranked.count)", ranked.count == 1 ? top.relationship : "\(ranked.count) pending prerequisites")
        }
        return met.isEmpty ? ("None", "No dependencies") : ("Met", "Prerequisites met")
    }

    init(records: [NativeDependencyRow], snapshot: PortfolioSnapshot) throws {
        let tasks = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0) })
        var seen = Set<String>()
        var links = [String: [Dependent]]()
        var unknown = [Dependent]()
        var satisfied = [Dependent]()
        for row in records {
            try Task.checkCancellation()
            let id = PortfolioTask.key(for: row.target)
            guard let task = tasks[id], task.nativeTarget == row.target,
                  task.nativeAgent?.projectID == row.projectID, !task.isHistory else {
                throw NativeHostError.stale
            }
            guard seen.insert(id).inserted else { throw NativeHostError.invalidFrame }
            let dependent = Dependent(task: task, record: row)
            if row.remaining == nil { unknown.append(dependent) }
            if row.remaining == 0 { satisfied.append(dependent) }
            for edge in row.prerequisites where edge.status == "pending" {
                guard let pin = edge.pin else { throw NativeHostError.invalidFrame }
                // Resolve to the one current task only after checking the full assignment pin.
                let key = PortfolioTask.key(for: pin)
                guard key != id, let current = tasks[key]?.nativeTarget, current.belongsToAssignment(pin) else {
                    throw NativeHostError.stale
                }
                links[key, default: []].append(dependent)
            }
        }
        ranked = links.compactMap { key, dependents -> Prerequisite? in
            guard let task = tasks[key] else { return nil }
            return Prerequisite(task: task, dependents: dependents,
                                lastFor: dependents.filter { $0.record.remaining == 1 }.count)
        }.sorted {
            if $0.lastFor != $1.lastFor { return $0.lastFor > $1.lastFor }
            if $0.task.title != $1.task.title { return $0.task.title < $1.task.title }
            return $0.id < $1.id
        }
        unresolved = unknown
        met = satisfied
    }

    /// Publish only a complete ranking. Reject page loops and rows repeated
    /// across pages rather than counting the same dependent twice.
    @MainActor static func load(snapshot: PortfolioSnapshot,
                                page: (String?) async throws -> NativeDependencyPage) async throws -> Self {
        var before: String?
        var seen = Set<String>()
        var records = [NativeDependencyRow]()
        repeat {
            try Task.checkCancellation()
            let next = try await page(before)
            records.append(contentsOf: next.rows)
            before = next.nextBefore
            if let before, !seen.insert(before).inserted || records.count >= snapshot.tasks.count {
                throw NativeHostError.invalidFrame
            }
        } while before != nil
        try Task.checkCancellation()
        return try Self(records: records, snapshot: snapshot)
    }
}
