import Foundation
import Observation

/// Keep answer drafts bound to the original question and assignment. Shared
/// chat drafts are owned by ChatController across graph, task and Chat views.
@Observable final class GraphAgentSelection: Identifiable {
    let id = UUID()
    let node: GraphNode
    @ObservationIgnored var resumeVisit: ResumePointsVisit?
    var workspaceTab = AgentWorkspaceTab.transcript
    var answers: [GraphQuestionIdentity: String] = [:]
    var hasDraft: Bool { answers.values.contains { !$0.isEmpty } }

    init(node: GraphNode) { self.node = node }

    func matches(_ current: GraphNode?) -> Bool {
        guard let current, current.id == node.id else { return false }
        if let expected = node.hostAgent, let actual = current.hostAgent {
            return expected.target.belongsToAssignment(actual.target)
                && expected.target.ownerID == actual.target.ownerID
                && expected.target.epoch == actual.target.epoch
                && expected.provider == actual.provider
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

    static func size(in available: CGSize) -> CGSize {
        CGSize(width: min(720, floor(max(0, available.width) * 0.92)),
               height: min(620, floor(max(0, available.height) * 0.92)))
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
              !answer.text.isEmpty || !answer.attachments.isEmpty else { return false }
        let rows = transcript.filter { $0.id == messageID }
        guard rows.count == 1, let row = rows.first, row.role == .assistant else { return false }
        // An activity group can own a different scroll ID than its answer.
        // Ambiguous anchors must not send the user to a different message.
        let anchor = ChatMessageGroup(first: row).id
        return transcript.lazy.filter { ChatMessageGroup(first: $0).id == anchor }.prefix(2).count == 1
    }
}
