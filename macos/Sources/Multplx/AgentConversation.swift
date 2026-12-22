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
        func dimension(_ length: CGFloat, minimum: CGFloat) -> CGFloat {
            min(max(0, length - min(28, length * 0.05)), max(minimum, floor(length * 0.7)))
        }
        return CGSize(width: dimension(available.width, minimum: 720),
                      height: dimension(available.height, minimum: 490))
    }
}
