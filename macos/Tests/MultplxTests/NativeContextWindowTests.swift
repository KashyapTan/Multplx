import Foundation
import Testing
@testable import Multplx

struct NativeContextWindowTests {
    private func agent(_ conversation: String, context: String? = nil, bound: Bool = true) throws -> NativeAgent {
        let session = bound ? #""provider-session""# : "null"
        let field = context.map { #","context_window":\#($0)"# } ?? ""
        let frame = #"""
        {
          "target":{"home_id":"home","owner_id":"owner","epoch":1,"conversation_id":"\#(conversation)",
                    "task_id":"main","attempt_id":"attempt","generation":1,"revision":1,"execution_id":"execution",
                    "session_id":\#(session),"turn_id":null},
          "name":"Orchestrator","role":"orchestrator","provider":"codex","state":"idle","actual_model":"fixture",
          "usage":{"input_tokens":10000,"output_tokens":600}\#(field)
        }
        """#
        return try JSONDecoder().decode(NativeAgent.self, from: Data(frame.utf8))
    }

    @Test func contextFollowsTheSelectedConversationAndSurvivesRoundTrip() throws {
        let first = try agent("main", context: #"{"used_tokens":7,"capacity_tokens":16}"#)
        let other = try agent("new", context: #"{"used_tokens":0,"capacity_tokens":8}"#)
        let restored = try JSONDecoder().decode(NativeAgent.self, from: JSONEncoder().encode(first))
        #expect([first, other, restored].map { $0.contextWindow?.usedTokens } == [7, 0, 7])
        #expect(first.contextWindow?.remainingTokens == 9)
        #expect(first.contextWindow?.usedFraction == 0.4375)
        #expect(other.contextWindow?.remainingTokens == 8)
        #expect(other.contextWindow?.usedFraction == 0)
        let full = try #require(NativeContextWindow(usedTokens: .max, capacityTokens: .max))
        #expect(full.remainingTokens == 0)
        #expect(full.usedFraction == 1)
    }

    @Test func legacyUnknownOrMalformedContextKeepsTheRestOfTheSnapshot() throws {
        for report: String? in [
            nil, "null", "false", "{}", #"{"used_tokens":1}"#,
            #"{"used_tokens":-1,"capacity_tokens":20}"#, #"{"used_tokens":21,"capacity_tokens":20}"#,
            #"{"used_tokens":0,"capacity_tokens":0}"#, #"{"used_tokens":1,"capacity_tokens":"20"}"#
        ] {
            let current = try agent("new", context: report)
            #expect(current.contextWindow == nil)
            #expect(current.usage?.inputTokens == 10000)
        }
    }

    @Test func replacementModelChangeAndUncertainTurnHideThePriorReading() throws {
        let report = #"{"used_tokens":10,"capacity_tokens":20}"#
        let reset = try agent("main", context: report, bound: false)
        #expect(reset.contextWindow == nil)
        var selected = try agent("main", context: report)
        selected.requestedModel = "another"
        #expect(selected.contextWindow == nil)
        selected.requestedModel = "fixture"
        selected.turnVerification = "owner_lost"
        #expect(selected.contextWindow == nil)
        selected.turnVerification = nil
        selected.questionAccountMatches = false
        #expect(selected.contextWindow == nil)
    }
}
