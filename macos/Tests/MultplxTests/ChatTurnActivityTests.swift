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

@Test @MainActor func verifiedCommandDenialIsPassiveParentHistoryOnly() async throws {
    var parent = ChatFixture.agent()
    let text = "Command denied for Import. Codex ended the turn without running it. The queue is paused."
    parent.messages = [
        .init(id: "request", role: "user", text: "Review the import", status: "sent"),
        .init(id: "run:tool:1", role: "system", text: "File read", status: "completed"),
        .init(id: "run-child:denied", role: "system", text: text, status: "interrupted")
    ]
    let pending = ChatMessage(id: "next", role: .user, text: "Check the report", status: "sending")
    let rows = ChatTranscript.rows(for: parent, pending: pending)
    #expect(rows.map(\.id) == ["request", "activity:run:tool:1", "run-child:denied", "next"])
    let activity = try #require(rows.first { $0.activity != nil }?.activity)
    #expect(activity.entries.map(\.id) == ["run:tool:1"])
    let notice = try #require(rows.first { $0.role == .recovery })
    #expect(notice.status == "interrupted" && notice.text == text && notice.activity == nil)
    #expect(ChatReplay.unavailableReason(for: notice) != nil)
    #expect(ChatTranscript.recent(rows).map(\.id) == ["request", "next"])
    let (controller, peer) = try await ChatFixture.open(ChatFixture.projection([parent]))
    let drafts = controller.drafts.drafts(for: parent.target)
    drafts.draft.text = "Unsent update"
    #expect(controller.transcript(for: parent).last == notice)
    #expect(controller.pendingPrompts.isEmpty && controller.questions(for: parent).isEmpty)
    #expect(drafts.draft.text == "Unsent update")
    #expect(await peer.writes.isEmpty)
}

@Test func interruptedActivityRequiresTheExactCommandDenialMarker() throws {
    var parent = ChatFixture.agent()
    let text = "Command denied for Import."
    parent.messages = [
        .init(id: "run:tool:denied", role: "system", text: text, status: "interrupted"),
        .init(id: ":denied", role: "system", text: text, status: "interrupted"),
        .init(id: "run:interrupted", role: "system", text: text, status: "interrupted"),
        .init(id: "run:denied", role: "system", text: text, status: "failed"),
        .init(id: "other:denied", role: "assistant", text: text, status: "interrupted")
    ]
    let rows = ChatTranscript.rows(for: parent)
    let answer = try #require(rows.first)
    #expect(rows.count == 1 && answer.role == .assistant)
    #expect(answer.activity?.entries.map(\.status) == [.interrupted, .interrupted, .interrupted, .failed])
}
