import Foundation
import Testing
@testable import Multplx

@Test func isolatedStepFailureBelongsInExpandedActivity() throws {
    var agent = ChatFixture.agent()
    agent.messages = [
        .init(id: "u", role: "user", text: "Check status", status: "sent"),
        .init(id: "step", role: "system", text: "File unavailable", status: "failed"),
        .init(id: "step2", role: "system", text: "token=hidden", status: "completed")
    ]
    let rows = ChatTranscript.rows(for: agent)
    let work = try #require(rows.last?.activity)
    #expect(work.status == .running)
    #expect(work.entries.first?.status == .failed)
    #expect(work.entries.last?.detail == "[Sensitive content hidden]")
    #expect(ChatWorkLabel.summary(work, now: .now) == "Working…")
}

@Test func nativeTranscriptKeepsDistinctRequestsAndReconcilesOnlyMatchingIDs() {
    var agent = ChatFixture.agent()
    agent.messages = [
        .init(id: "first", role: "user", text: "again", status: "sent"),
        .init(id: "private", role: "internal", text: "invisible", status: "completed")
    ]
    let optimistic = ChatMessage(id: "second", role: .user, text: "again", status: "sending")
    #expect(ChatTranscript.rows(for: agent, pending: optimistic).map(\.id) == ["first", "second"])
    agent.messages.append(.init(id: "second", role: "user", text: "again", status: "acknowledged"))
    let rows = ChatTranscript.rows(for: agent, pending: optimistic)
    #expect(rows.map(\.id) == ["first", "second"])
    #expect(rows.last?.status == "acknowledged")
}
