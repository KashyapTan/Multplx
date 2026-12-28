import Foundation

extension NativeAgent {
    // A new turn in an already open chat is normal. A different assignment,
    // project, role, provider or parent requires a new recipient selection.
    func sameRecipient(as prior: NativeAgent) -> Bool {
        target.belongsToAssignment(prior.target) && parentID == prior.parentID && role == prior.role
            && provider == prior.provider && projectID == prior.projectID
    }
}

/// A display-only chain of owner transitions actually seen by this viewer.
/// Never rewrite a request, receipt, question or queued item through it.
struct ConversationRecovery {
    private struct Lease: Hashable {
        let owner: String
        let epoch: UInt64

        init(_ target: NativeTarget) {
            owner = target.ownerID
            epoch = target.epoch
        }
    }

    private var priorLeases: [String: Set<Lease>] = [:]

    mutating func observe(_ next: NativeHostSnapshot, replacing previous: NativeHostSnapshot?) {
        guard let previous, previous.homeID == next.homeID,
              previous.service == "foreground" || previous.service == "background",
              next.service == "foreground" || next.service == "background",
              !previous.readOnly, !next.readOnly,
              let before = previous.main, let after = next.main else {
            priorLeases.removeAll()
            return
        }
        let rotated = previous.ownerID != next.ownerID
        guard rotated || !priorLeases.isEmpty else { return }
        let old = Dictionary(uniqueKeysWithValues: previous.agents.map { ($0.id, $0) })
        let current = Dictionary(uniqueKeysWithValues: next.agents.map { ($0.id, $0) })
        func unchanged(_ prior: NativeAgent, _ agent: NativeAgent) -> Bool {
            guard prior.target.ownerID == previous.ownerID, agent.target.ownerID == next.ownerID,
                  prior.target.epoch == before.target.epoch, agent.target.epoch == after.target.epoch,
                  !prior.archived, !agent.archived, agent.sameRecipient(as: prior) else { return false }
            return rotated ? agent.target.epoch > prior.target.epoch : agent.target.epoch == prior.target.epoch
        }

        var retained: [String: Set<Lease>] = [:]
        for agent in next.agents {
            guard let prior = old[agent.id], unchanged(prior, agent) else { continue }
            if let parent = agent.parentID {
                guard parent != agent.id, let previousParent = old[parent], let liveParent = current[parent],
                      unchanged(previousParent, liveParent) else { continue }
            } else if agent.id != after.id && !agent.isIndividual { continue }
            var origins = priorLeases[agent.id] ?? []
            if rotated { origins.insert(Lease(prior.target)) }
            if !origins.isEmpty { retained[agent.id] = origins }
        }
        priorLeases = retained
    }

    func target(for original: NativeTarget, in snapshot: NativeHostSnapshot) -> NativeTarget? {
        guard priorLeases[original.conversationID]?.contains(Lease(original)) == true,
              let agent = snapshot.agents.first(where: { $0.id == original.conversationID }),
              agent.target.ownerID == snapshot.ownerID, agent.target.belongsToAssignment(original)
        else { return nil }
        return agent.target
    }
}
