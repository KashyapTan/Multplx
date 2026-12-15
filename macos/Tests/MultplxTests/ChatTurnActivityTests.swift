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

@Test func toolOutcomesAreScopedAndDetailsStayOutOfPreviews() throws {
    var agent = ChatFixture.agent("worker")
    agent.messages = [
        .init(id: "a:tool:1", role: "system", text: "Command · exit 42", status: "failed", timestampMs: 90_000),
        .init(id: "a:tool:2", role: "system", text: "File change", status: "declined"),
        .init(id: "a:tool:3", role: "system", text: "File search", status: "completed"),
        .init(id: "a:tool:4", role: "system", text: "Command", status: "cancelled")
    ]
    let work = try #require(ChatTranscript.rows(for: agent).first?.activity)
    #expect(work.status == .running)
    #expect(work.entries.map(\.title) == ["1. Command", "2. File change · Declined",
                                          "3. File search · Completed", "4. Command"])
    #expect(work.entries.map(\.status) == [.failed, .unknown, .completed, .interrupted])
    #expect(work.entries.allSatisfy { $0.detail == nil })
    let body = try #require(work.entries.first?.output)
    #expect(body.contains("Recorded") && body.contains("Exit code 42"))
}

@Test func legacyToolRowsNeverClaimSuccessOrRepeatPrivateFields() throws {
    var agent = ChatFixture.agent("worker")
    agent.messages = [
        .init(id: "a:tool:1", role: "system", text: "Tool ended", status: "completed"),
        .init(id: "a:tool:2", role: "system", text: "Tool ended", status: "completed"),
        .init(id: "a:tool:3", role: "system", text: "Tool started", status: "sent"),
        .init(id: "a:tool:4", role: "system", text: "Command · exit 1 https://private.invalid", status: "failed"),
        .init(id: "a:tool:5", role: "system", text: "Tool call", status: "ended")
    ]
    let work = try #require(ChatTranscript.rows(for: agent).first?.activity)
    #expect(work.entries.map(\.status) == [.unknown, .unknown, .unknown, .failed, .unknown])
    #expect(work.entries[0].title != work.entries[1].title)
    #expect(work.entries[0].output?.contains("weren’t recorded") == true)
    #expect(work.entries.allSatisfy { $0.detail == nil && !$0.title.contains("private") &&
        $0.output?.contains("private") == false && $0.output?.contains("Tool ended") == false })
}
