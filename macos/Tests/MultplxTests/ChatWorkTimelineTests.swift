import SwiftUI
import Testing
@testable import Multplx

@Test func workTimelineKeepsTheAnswerSeparateAndMeasuresTheCompletedRun() throws {
    var agent = ChatFixture.agent(state: "idle")
    agent.messages = [
        .init(id: "u", role: "user", text: "Review", status: "sent", timestampMs: 1_000),
        .init(id: "run-a:update", role: "assistant", text: "Checking", status: "sent", timestampMs: 2_000),
        .init(id: "run-a:tool:t", role: "system", text: "Workspace tool", status: "completed", timestampMs: 3_000),
        .init(id: "run-a:work:r", role: "system", text: "Reasoning summary", status: "completed"),
        .init(id: "run-a:answer", role: "assistant", text: "Ready", status: "sent", timestampMs: 5_000),
        .init(id: "run-b:answer", role: "assistant", text: "Next", status: "sent")
    ]
    agent.workLog = [
        "run-a:tool:t": .init(name: "mx_delegate", input: "Review", output: "token=private"),
        "run-a:work:r": .init(name: "reasoning", output: "Checking the evidence"),
        "run-a:answer": .init(name: "answer", ended: 64_000)
    ]
    let rows = ChatTranscript.rows(for: agent)
    #expect(rows.map(\.text) == ["Review", "Ready", "Next"])
    let turn = try #require(rows[1].activity)
    #expect(turn.entries.map(\.kind) == [.commentary, .tool, .reasoning])
    #expect(turn.entries[1].title == "Delegate task")
    #expect(turn.entries[1].output == "[Sensitive content hidden]")
    #expect(turn.entries.last?.detail == "Checking the evidence")
    #expect(ChatWorkLabel.summary(turn, now: .now) == "Worked for 1m 3s")
    agent.prepareForOfflineCache()
    #expect(agent.workLog == nil)
}

@Test func workTimelineTracksProgressWithoutHidingRecovery() throws {
    var agent = ChatFixture.agent()
    agent.messages = [.init(id: "u", role: "user", text: "Review", status: "sent")]
    let pending = ChatTranscript.withPendingWork(ChatTranscript.rows(for: agent), for: agent)
    #expect(pending.last?.activity?.status == .running)
    agent.messages.append(.init(id: "exec:p", role: "assistant", text: "Reviewing", status: "sent"))
    agent.workLog = ["exec:p": .init(name: "commentary")]
    let rows = ChatTranscript.rows(for: agent)
    #expect(rows.last?.activity?.entries.first?.detail == "Reviewing")
    #expect(ChatTranscript.withPendingWork(rows, for: agent).count == 2)
    agent.messages.append(.init(id: "exec:denied", role: "system", text: "Denied", status: "interrupted"))
    #expect(ChatTranscript.rows(for: agent).last?.role == .recovery)
}

@Test @MainActor func nativeWorkActionsHaveDistinctSymbols() throws {
    let names = ["application", "inspect", "delegate", "send", "revise", "deliver", "cancel", "read_evidence",
                 "cleanup", "ask", "reply", "wait", "list_capabilities", "read_skill", "list_mcp_tools", "call_mcp",
                 "images", "record_evidence", "report_status", "start_hold"].map { "mx_" + $0 }
        + ["peer", "spawn", "approval", "done"]
    var symbols = Set<String>()
    for name in names {
        let action = try #require(ChatWorkAction.presentation(name))
        #expect(symbols.insert(action.symbol).inserted)
        #expect(NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil) != nil)
    }
    #expect(ChatWorkAction.presentation("unknown") == nil)
}

@Test @MainActor func chatChildListOpensOnlyTheSelectedConversation() async throws {
    var opened = [String]()
    let children = ["one", "two"].map { id in
        ChatChild(id: id, title: id, model: "model", status: "Done", avatar: 1) { opened.append(id) }
    }
    let view = HostedView(ChatChildList(children: children, dismiss: { opened.append("dismiss") })
        .environment(\.accessibilityEnabled, true), width: 370, height: 220)
    defer { view.close() }
    try await view.wait(for: "second child") { view.widgetElements().contains { $0.id == "chat-subagent-two" } }
    try #require(view.widgetElements().first { $0.id == "chat-subagent-two" }).press()
    try await view.wait(for: "selected destination") { opened == ["dismiss", "two"] }
}
