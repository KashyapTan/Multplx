import Foundation

typealias NativeDecisionPage = NativeWidgetPage<NativeDecision>

/// Exact structured human answer, original question and correlated reply.
/// A reply can precede a submission receipt. No timestamp is invented.
struct NativeDecision: Codable, Equatable, Sendable {
    let question, decision: NativeEvent
    let reply: NativeEvent?
    let submitted: Bool
    let choices: [String]
    let projectID: String?
    let taskName: String

    enum CodingKeys: String, CodingKey {
        case question, decision, reply, submitted, choices, projectID = "project_id", taskName = "task_name"
    }
}

extension NativeDecisionPage {
    func validateDecisions(in snapshot: NativeHostSnapshot) throws {
        var seen = Set<String>()
        for row in rows {
            let question = row.question, decision = row.decision
            guard question.kind == "question", decision.kind == "decision",
                  let id = question.questionID, !id.isEmpty, question.correlationID == id,
                  decision.questionID == id, decision.correlationID?.isEmpty == false,
                  (question.status == "answered") == (row.reply != nil),
                  let agent = snapshot.agents.first(where: { $0.id == question.origin.conversationID }),
                  agent.target.homeID == question.origin.homeID, agent.target.taskID == question.origin.taskID,
                  // Main's picker controls the default for future assignments only.
                  (agent.target.taskID == "main" ? nil : agent.projectID) == row.projectID,
                  projectID == nil || row.projectID == projectID
            else { throw NativeHostError.invalidFrame }
            for event in [question, decision] + [row.reply].compactMap({ $0 }) {
                guard !event.id.isEmpty, seen.insert(event.id).inserted,
                      event.origin.belongsToAssignment(question.origin),
                      event.target == nil || (event.target == agent.target && agent.target.belongsToAssignment(event.origin))
                else { throw NativeHostError.invalidFrame }
            }
            if let reply = row.reply {
                guard reply.kind == "reply", reply.questionID == id,
                      reply.correlationID == decision.correlationID else { throw NativeHostError.invalidFrame }
            }
        }
    }
}

extension NativeHostStore {
    func decisionPage(snapshot: NativeHostSnapshot, projectID: String? = nil,
                      before: String? = nil) async throws -> NativeDecisionPage {
        let page: NativeDecisionPage = try await recordPage("read_decisions", snapshot: snapshot,
                                                           projectID: projectID, before: before)
        try page.validateDecisions(in: snapshot)
        return page
    }
}
