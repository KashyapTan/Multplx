import Foundation
import Observation

/// Keep answer drafts bound to the original question and assignment. Shared
/// chat drafts are owned by ChatController across graph, task and Chat views.
@Observable final class GraphAgentSelection: Identifiable {
    let id = UUID()
    private(set) var node: GraphNode
    @ObservationIgnored var resumeVisit: ResumePointsVisit?
    var searchDetail: WorkspaceSearchDetail?
    var workspaceTab = AgentWorkspaceTab.transcript
    var answers: [GraphQuestionIdentity: String] = [:]
    var hasDraft: Bool { answers.values.contains { !$0.isEmpty } }

    init(node: GraphNode) { self.node = node }

    // Advance the comparison point once per host-confirmed change. A later
    // provider change cannot reuse a handoff already seen by this selection.
    func adoptHandoff(_ current: GraphNode?) {
        guard let current, current.id == node.id, let old = node.hostAgent, let next = current.hostAgent,
              next.receivedHandoff(from: old) || next.changedThreadProvider(from: old) else { return }
        node = current
    }

    func matches(_ current: GraphNode?) -> Bool {
        guard let current, current.id == node.id else { return false }
        if let expected = node.hostAgent, let actual = current.hostAgent {
            if expected.handoffID != actual.handoffID { return actual.receivedHandoff(from: expected) }
            return expected.target.belongsToAssignment(actual.target)
                && expected.target.ownerID == actual.target.ownerID
                && expected.target.epoch == actual.target.epoch
                && (expected.provider == actual.provider || actual.changedThreadProvider(from: expected))
        }
        return current.hostAgent == nil && node.hostAgent == nil
            && node.task?.attemptID == current.task?.attemptID
            && node.task?.attemptGeneration == current.task?.attemptGeneration
            && node.task?.briefRevision == current.task?.briefRevision
            && node.native?.childID == current.native?.childID
            && node.native?.attemptID == current.native?.attemptID
    }

    @MainActor
    func matches(_ current: GraphNode?, afterRecoveryIn host: NativeHostStore) -> Bool {
        if matches(current) { return true }
        guard let current, current.id == node.id, let original = node.hostAgent,
              let actual = current.hostAgent, actual.sameRecipient(as: original) else { return false }
        return host.recoveredTarget(for: original.target) == actual.target
    }
}

extension Workspace {
    /// Inbox verifies the event-to-execution link. Only an exact public
    /// answer in this projection can become a transcript destination.
    @discardableResult
    func showAgent(_ target: NativeTarget, finalMessageID: String?) -> Bool {
        guard let finalMessageID else { return showAgent(target) }
        guard host.hasLiveSnapshot, let state = host.snapshot,
              let agent = state.agents.first(where: { $0.target == target }),
              chat.agent(for: target) == agent,
              agent.hasFinalReply(finalMessageID, in: chat.transcript(for: agent)),
              showAgent(target), let selection = sheet?.agent else { return false }
        selection.resumeVisit = ResumePointsVisit(id: ResumePoint.key(agent, in: state),
                                                 message: finalMessageID, source: .result)
        return true
    }
}

extension NativeAgent {
    func hasFinalReply(_ messageID: String, in transcript: [ChatMessage]) -> Bool {
        guard !messageID.isEmpty else { return false }
        let candidates = messages.filter { $0.id == messageID }
        guard candidates.count == 1, let answer = candidates.first,
              answer.id.utf8.elementsEqual(messageID.utf8), answer.role == "assistant", answer.status == "completed",
              !answer.text.isEmpty || !answer.attachments.isEmpty || !answer.images.isEmpty else { return false }
        return transcript.hasUniqueAnchor(messageID, role: .assistant)
    }
}
