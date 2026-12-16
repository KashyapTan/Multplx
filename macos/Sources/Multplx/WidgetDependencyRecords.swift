import Foundation

typealias NativeDependencyPage = NativeWidgetPage<NativeDependencyRow>

struct NativeDependency: Codable, Equatable, Sendable {
    let pin: NativeTarget?
    let status: String
    let currentState: String?

    enum CodingKeys: String, CodingKey {
        case pin, status, currentState = "current_state"
    }
}

struct NativeDependencyRow: Codable, Equatable, Sendable {
    let target: NativeTarget
    let projectID: String?
    let prerequisites: [NativeDependency]
    /// The first scheduler gate only. A clear gate does not imply submission,
    /// provider access, or a fresh checkout verification.
    let gate: String
    let paused, queueReady: Bool

    enum CodingKeys: String, CodingKey {
        case target, projectID = "project_id", prerequisites, gate, paused, queueReady = "queue_ready"
    }

    var total: Int { prerequisites.count }
    var remaining: Int? {
        guard prerequisites.allSatisfy({ ["pending", "satisfied"].contains($0.status) }) else { return nil }
        return prerequisites.filter { $0.status == "pending" }.count
    }
}

extension NativeDependencyPage {
    func validateDependencies(in snapshot: NativeHostSnapshot) throws {
        guard Set(rows.map { $0.target.conversationID }).count == rows.count else {
            throw NativeHostError.invalidFrame
        }
        guard !rows.isEmpty else { return }
        // Resolve each edge against this page's snapshot in constant expected
        // time. A conversation ID narrows the lookup, never the target check.
        var indices = [String: Int]()
        indices.reserveCapacity(snapshot.agents.count)
        for (index, agent) in snapshot.agents.enumerated() {
            guard indices.updateValue(index, forKey: agent.id) == nil else { throw NativeHostError.invalidFrame }
        }
        for row in rows {
            guard let index = indices[row.target.conversationID] else { throw NativeHostError.invalidFrame }
            let agent = snapshot.agents[index]
            guard agent.target == row.target,
                  agent.projectID == row.projectID, !agent.archived, agent.paused == row.paused,
                  projectID == nil || agent.projectID == projectID,
                  !row.prerequisites.isEmpty, !row.paused || !row.queueReady
            else { throw NativeHostError.invalidFrame }
            var seen = Set<String>()
            for edge in row.prerequisites {
                guard let pin = edge.pin else {
                    guard edge.status == "unknown", edge.currentState == nil else { throw NativeHostError.invalidFrame }
                    continue
                }
                guard seen.insert(pin.conversationID).inserted, let position = indices[pin.conversationID]
                else { throw NativeHostError.invalidFrame }
                let current = snapshot.agents[position]
                guard current.target.homeID == pin.homeID, current.target.taskID == pin.taskID,
                      projectID == nil || current.projectID == projectID,
                      edge.status == "stale" ? !current.target.belongsToAssignment(pin)
                          : current.target.belongsToAssignment(pin)
                else { throw NativeHostError.invalidFrame }
            }
        }
    }
}

extension NativeHostStore {
    func dependencyPage(snapshot: NativeHostSnapshot, projectID: String? = nil,
                        before: String? = nil) async throws -> NativeDependencyPage {
        let page: NativeDependencyPage = try await recordPage("read_dependencies", snapshot: snapshot,
                                                             projectID: projectID, before: before)
        try page.validateDependencies(in: snapshot)
        return page
    }
}
