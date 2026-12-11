import Foundation
import Testing
@testable import Multplx

@Test func chatWorkLabelsRequireRealTimingAndDistinguishStates() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let now = start.addingTimeInterval(63)
    var turn = ChatTurnActivity.begin("turn", at: nil)
    #expect(ChatWorkLabel.summary(turn, now: now) == "Working…")
    turn.startedAt = start
    #expect(ChatWorkLabel.summary(turn, now: now) == "Working · 1m 3s")
    #expect(ChatWorkLabel.summary(turn, now: start.addingTimeInterval(-1)) == "Working…")
    turn.add(.init(id: "tool", kind: .command, title: "Command", status: .completed))
    turn.finish(.completed, at: nil)
    #expect(ChatWorkLabel.summary(turn, now: now) == "1 step")
    turn.durationMs = 63_000
    #expect(ChatWorkLabel.summary(turn, now: now) == "Worked for 1m 3s")
    turn.status = .failed
    #expect(ChatWorkLabel.summary(turn, now: now) == "Failed after 1m 3s")
    turn.status = .interrupted
    #expect(ChatWorkLabel.summary(turn, now: now) == "Interrupted after 1m 3s")
    #expect(ChatWorkLabel.duration(-1) == nil)
    #expect(ChatWorkLabel.duration(812) == "<1s")
    #expect(ChatWorkLabel.duration(3_661_000) == "1h 1m")
}

@Test func chatPresentationSharesOneFooterAndKeepsEveryAnswer() throws {
    let question = ChatMessage(id: "q", role: .user, text: "**verbatim**")
    let first = ChatMessage(id: "1", role: .assistant, text: "First")
    let next = ChatMessage(id: "2", role: .assistant, text: "**Second**", timestamp: .now)
    let other = ChatMessage(id: "3", role: .assistant, text: "Third", model: "Other")
    let rows = ChatMessageGroup.rows([question, first, next, other])
    #expect(rows.map(\.id) == ["q", "1", "3"])
    #expect(rows.map(\.copyText) == ["**verbatim**", "First\n\n**Second**", "Third"])
    #expect(rows[1].timestamp == next.timestamp)

    var turn = ChatTurnActivity.begin("a", at: nil)
    turn.add(.init(id: "step", kind: .command, title: "Command", detail: "pwd", status: .running))
    let pending = try #require(ChatMessageGroup.rows([turn.row]).first)
    #expect(!pending.hasAnswer)
    let answer = ChatMessage(id: "4", role: .assistant, text: "Fourth", activity: turn, turnID: turn.id)
    let following = ChatMessage(id: "5", role: .assistant, text: "Fifth", turnID: "b")
    let finished = ChatMessageGroup.rows([answer, following])
    #expect(finished.count == 2)
    #expect(finished[0].id == pending.id)
    #expect(finished[0].copyText == "Fourth")
}

@Test func chatMarkdownPreservesBlockHierarchyAndInlineEmphasis() {
    let blocks = ChatMarkdownBlock.parse("""
    ## Conclusion

    A **strong** answer.

    3. Three
    4. Four

    > Note

    ```swift
    print("*code*")
    ```

    Key | Value
    --- | ---
    One | Two
    """)
    #expect(blocks.map(\.kind) == [.heading(2), .prose, .prose, .prose, .prose, .code, .table])
    #expect(blocks.compactMap(\.marker) == ["3.", "4."])
    #expect(blocks.filter(\.quote).map { String($0.text.characters) } == ["Note"])
    #expect(blocks.contains { $0.text.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized } })
    #expect(blocks.last?.rows.map { $0.map { String($0.characters) } } == [["Key", "Value"], ["One", "Two"]])
    #expect(blocks.contains { $0.kind == .code && String($0.text.characters).contains("*code*") })
}

@Test @MainActor func chatWorkSurvivesFixtureHistoryLoading() async throws {
    let fixture = try ChatProviderFixture()
    try await fixture.bind(webSocket: false, managed: true)
    var environment = fixture.environment
    environment["MX_TEST_CHAT_WORK"] = "1"
    let controller = ChatController(environment: environment)
    defer { controller.configure(home: nil) }
    controller.configure(home: fixture.home)
    try #require(await chatEventually { controller.status == .ready && !controller.messages.isEmpty })
    let groups = ChatMessageGroup.rows(controller.messages)
    #expect(groups.map(\.copyText) == ["Can I ship the sidebar fix?", "The sidebar is ready for review."])
    let work = try #require(groups.last?.activity)
    #expect(ChatWorkLabel.summary(work, now: .now) == "Worked for 2m 14s")
    #expect(work.entries.map(\.kind) == [.commentary, .reasoning, .agent, .command])
    #expect(work.entries.last?.output == "All layout tests passed.")
}
