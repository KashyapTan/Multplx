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
    #expect(ChatWorkLabel.summary(turn, now: now) == "Work details")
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

@Test func chatPresentationKeepsSeparateDetailsAndExactCopyForEveryAnswer() throws {
    let question = ChatMessage(id: "q", role: .user, text: "**verbatim**")
    let first = ChatMessage(id: "1", role: .assistant, text: "First")
    let next = ChatMessage(id: "2", role: .assistant, text: "**Second**", timestamp: .now)
    let other = ChatMessage(id: "3", role: .assistant, text: "Third", model: "Other")
    let rows = ChatMessageGroup.rows([question, first, next, other])
    #expect(rows.map(\.id) == ["q", "1", "2", "3"])
    #expect(rows.map(\.copyText) == ["**verbatim**", "First", "**Second**", "Third"])
    #expect(rows[2].timestamp == next.timestamp)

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

@Test func chatInlineCodeInheritsTheReaderFontWithoutChangingSourceOrLinks() throws {
    let source = "Keep [`file.swift`](https://example.invalid) and **`42`** *emphasis* with `count + 1`."
    let original = try #require(ChatMarkdownBlock.parse(source).first?.text)
    let visible = original.chatInlineText
    let inline = AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self
    let link = AttributeScopes.FoundationAttributes.LinkAttribute.self
    #expect(String(visible.characters) == String(original.characters))
    #expect(original.runs.contains { $0[inline]?.contains(.code) == true })
    #expect(!visible.runs.contains { $0[inline]?.contains(.code) == true })
    #expect(visible.runs.contains { $0[inline]?.contains(.stronglyEmphasized) == true })
    #expect(visible.runs.contains { $0[inline]?.contains(.emphasized) == true })
    #expect(visible.runs.contains { $0[link]?.absoluteString == "https://example.invalid" })
    let message = ChatMessage(id: "reply", role: .assistant, text: source)
    #expect(ChatMessageGroup(first: message).copyText == source)
}

@Test func chatCodeUsesReaderTypographyExceptWhenColumnAlignmentMatters() {
    for snippet in ["swift test", "func count() {\n    return 3\n}", "λ", ""] {
        #expect(!ChatCodeStyle.needsFixedColumns(snippet))
    }
    for aligned in ["foo\tbar", "total  bytes\n   12    248", "line\n    ^ error", "| a |\n| b |", "┌──┐\n└──┘"] {
        #expect(ChatCodeStyle.needsFixedColumns(aligned))
    }
}

@Test func chatWorkingStatusCoversQuietTurnsWithoutDuplicatingWork() throws {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func display(_ rows: [ChatMessage], active: Bool = true, waiting: Bool = false) -> [ChatMessage] {
        ChatTurnActivity.display(rows, active: active, waiting: waiting, turnID: "current", startedAt: start)
    }

    let quiet = try #require(display([]).first?.activity)
    #expect(quiet.entries.isEmpty)
    #expect(ChatWorkLabel.summary(quiet, now: start.addingTimeInterval(5)) == "Working · 5s")
    #expect(display([], active: false).isEmpty)
    #expect(display([], waiting: true).isEmpty)
    let answer = ChatMessage(id: "answer", role: .assistant, text: "Visible answer", turnID: "current")
    let partial = display([answer])
    #expect(partial.count == 1)
    #expect(partial.first?.text == answer.text)
    #expect(partial.first?.activity == quiet)

    var live = quiet
    live.add(.init(id: "command", kind: .command, title: "Run tests", status: .running))
    #expect(display([live.row]).compactMap(\.activity) == [live])
    let waiting = try #require(display([live.row], waiting: true).first?.activity)
    #expect(waiting.status == .waiting)
    #expect(waiting.entries.first?.status == .waiting)
    #expect(ChatWorkLabel.summary(waiting, now: start.addingTimeInterval(7)) == "Waiting for your input")
    let idle = try #require(display([live.row], active: false).first?.activity)
    #expect(idle.status == .unknown)
    #expect(idle.entries.first?.status == .unknown)
    #expect(ChatWorkLabel.summary(idle, now: start.addingTimeInterval(17)) == "Work details")
    live.finish(.completed, at: start.addingTimeInterval(9))
    #expect(display([live.row], active: false).compactMap(\.activity) == [live])
    #expect(ChatWorkLabel.summary(live, now: start.addingTimeInterval(25)) == "Worked for 9s")
}
