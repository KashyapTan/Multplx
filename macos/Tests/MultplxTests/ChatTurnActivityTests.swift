import Foundation
import SwiftUI
import Testing
@testable import Multplx

@Test func codexActivitySurvivesDeltasCompletionAndOverlappingPages() throws {
    var log = ChatTranscript()
    log.lifecycle(.begin("t", at: Date(timeIntervalSince1970: 1)))
    func item(_ item: ChatObject, _ started: Bool = false) {
        log.item(item, turnID: "t", envelope: started ? ["startedAtMs": 1200] : ["completedAtMs": 1530], started: started)
    }
    func delta(_ method: String, _ id: String, _ text: String) {
        log.delta(method, params: ["itemId": id, "delta": text], turnID: "t", model: nil, timestamp: nil)
    }
    item(["type":"userMessage", "id":"u", "content":[["type":"text", "text":"What happened?"]]])
    item(["type":"agentMessage", "id":"c", "phase":"commentary", "text":""], true)
    delta("item/agentMessage/delta", "c", "Checking")
    #expect(log.messages.last?.activity?.entries.first?.detail == "Checking")
    item(["type":"agentMessage", "id":"c", "phase":"commentary", "text":"Checking now"])
    delta("item/reasoning/summaryTextDelta", "r", "Public summary")
    item(["type":"reasoning", "id":"r", "summary":["Public summary"], "content":["hidden"]])
    item(["type":"commandExecution", "id":"x", "command":"pwd"], true)
    delta("item/commandExecution/outputDelta", "x", "partial")
    #expect(log.messages.last?.activity?.entries.last?.output == "partial")
    let result: ChatObject = ["type":"commandExecution", "id":"x", "command":"pwd", "exitCode":1, "aggregatedOutput":"error"]
    item(result)
    item(result)
    delta("item/agentMessage/delta", "a", "The answer")
    item(["type":"agentMessage","phase":"final_answer","id":"a","text":"The answer."])
    var end = ChatTurnActivity.begin("t", at: nil, status: .completed)
    end.durationMs = 1200
    log.lifecycle(end)
    let earlier: [ChatObject] = [
        ["turnId":"t", "item":["type":"webSearch","id":"w","query":"scope"]],
        ["turnId":"t", "item":["type":"commandExecution","id":"x","command":"pwd","status":"inProgress"]]
    ]
    log.mergeHistory(ChatTranscript.itemRows(earlier))
    #expect(log.messages.map(\.id) == ["u","a"])
    let answer = try #require(log.messages.last)
    #expect(answer.text == "The answer.")
    let work = try #require(answer.activity)
    #expect(work.status == .completed)
    #expect(work.durationMs == 1200)
    #expect(work.entries.map(\.id).sorted() == ["c","r","w","x"])
    #expect(work.entries.first { $0.id == "c" }?.detail == "Checking now")
    #expect(work.entries.first { $0.id == "r" }?.detail == "Public summary")
    let command = try #require(work.entries.first { $0.id == "x" })
    #expect(command.output == "error")
    #expect(command.durationMs == 330)
    #expect(command.status == .failed)
}

@Test func savedCodexActivityRejectsPrivateDataAndRetainsPartialAnswers() throws {
    let items: [ChatObject] = [
        ["type":"reasoning","id":"hidden","content":["private"],"encrypted_content":"secret"],
        ["type":"agentMessage","id":"p","text":"Part one","phase":"partial_answer"],
        ["type":"collabAgentToolCall","id":"agent","tool":"spawnAgent","receiverThreadIds":["worker"],
         "prompt":"private","agentsStates":["worker":["status":"running","message":"private"]]],
        ["type":"mcpToolCall","id":"m","tool":"find","arguments":["token":"private","path":"file"],
         "result":["content":[["type":"text","text":"found"]],"structuredContent":["hidden":"private"]]],
        ["type":"commandExecution","id":"cmd","command":"curl -H 'Authorization: Bearer private'"],
        ["type":"fileChange","id":"edit","changes":[["path":"file","diff":"private"]]],
        ["type":"agentMessage","id":"answer","text":"Part two","phase":"final_answer"]
    ]
    let rows = ChatTranscript.visibleTurn(["id":"t","status":"interrupted","items":items])
    #expect(rows.map(\.text) == ["Part one", "Part two"])
    let work = try #require(rows.last?.activity)
    #expect(work.status == .interrupted)
    #expect(work.entries.map(\.kind) == [.agent,.tool,.command,.tool])
    #expect(work.entries[1].output == "found")
    #expect(!String(describing: work).contains("private"))
    #expect(ChatTranscript.visibleTurn(["id":"failed","status":"failed","items":[]]).first?.activity?.status == .failed)
}

@Test func rolloutActivityKeepsIdentityAndIgnoresEncryptedAndRawThoughts() throws {
    let initial = #"""
    {"type":"event_msg","payload":{"type":"task_started","turn_id":"turn"}}
    {"type":"response_item","payload":{"type":"message","role":"assistant","id":"progress","phase":"commentary","content":[{"type":"output_text","text":"Working"}]}}
    {"type":"response_item","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Summary"}],"encrypted_content":"private","content":[{"type":"reasoning_text","text":"private"}]}}
    {"type":"response_item","timestamp":"2026-01-01T00:00:00Z","payload":{"type":"function_call","name":"exec_command","call_id":"call","arguments":"{\"cmd\":\"echo hi\"}"}}
    """#
    var snapshot = ChatTranscript.rollout(Data(initial.utf8))
    #expect(snapshot.messages.last?.activity?.entries.last?.status == .running)
    let rest = #"""
    {"type":"response_item","timestamp":"2026-01-01T00:00:01Z","payload":{"type":"function_call_output","call_id":"call","output":"hi"}}
    {"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","id":"answer","content":[{"type":"output_text","text":"Done"}]}}
    {"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn"}}
    """#
    ChatTranscript.appendRollout(Data(rest.utf8), to: &snapshot)
    #expect(snapshot.messages.map(\.text) == ["Done"])
    let work = try #require(snapshot.messages.first?.activity)
    #expect(work.entries.map(\.kind) == [.commentary,.reasoning,.command])
    #expect(work.entries.last?.detail == "echo hi")
    #expect(work.entries.last?.output == "hi")
    #expect(work.entries.last?.durationMs == 1000)
    #expect(!String(describing: work).contains("private"))
}

@Test func claudeActivityReadsOnlyBoundPublicMessagesAndResults() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let source = ProviderActivitySource(provider: .claude, session: "session", url: url, generation: "owner")
    let content = #"""
    {"type":"user","sessionId":"session","uuid":"u","message":{"role":"user","content":"Look"}}
    {"type":"assistant","sessionId":"other","uuid":"wrong","message":{"role":"assistant","content":"private"}}
    {"type":"assistant","sessionId":"session","uuid":"agent","message":{"role":"assistant","content":[{"type":"thinking","thinking":"private"},{"type":"text","text":"Checking"},{"type":"tool_use","name":"Agent","id":"c","input":{"description":"Research","prompt":"private"}}]}}
    {"type":"user","sessionId":"session","uuid":"result","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"c","content":"ok"}]}}
    {"type":"assistant","sessionId":"session","uuid":"final","message":{"role":"assistant","content":"Done","stop_reason":"end_turn"}}
    """#
    try Data((content + "\n{\"type\":").utf8).write(to: url)
    let snapshot = try #require(source.read(previous: nil))
    #expect(snapshot.messages.map(\.text) == ["Look", "Done"])
    let work = try #require(snapshot.messages.last?.activity)
    #expect(work.entries.map(\.kind) == [.commentary,.agent])
    #expect(work.entries.last?.output == "ok")
    #expect(!String(describing: work).contains("private"))
}

@Test func piActivityFollowsOnlySelectedSessionAndBranch() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    var source = ProviderActivitySource(provider: .pi, session: "session", url: url, generation: "owner", leaf: "f")
    let content = #"""
    {"type":"session","id":"session"}
    {"type":"message","id":"u","message":{"role":"user","content":"Check"}}
    {"type":"message","id":"other","parentId":"u","message":{"role":"assistant","content":"private"}}
    {"type":"message","id":"a","parentId":"u","message":{"role":"assistant","content":[{"type":"thinking","thinking":"private"},{"type":"toolCall","name":"bash","id":"cmd","arguments":{"command":"ls"}}]}}
    {"type":"message","id":"r","parentId":"a","message":{"role":"toolResult","toolCallId":"cmd","isError":true,"content":[{"type":"text","text":"failed"}]}}
    {"type":"message","id":"f","parentId":"r","message":{"role":"assistant","content":[{"type":"text","text":"Done"}],"stopReason":"stop"}}
    """#
    try Data((content + "\n").utf8).write(to: url)
    let snapshot = try #require(source.read(previous: nil))
    #expect(snapshot.messages.map(\.text) == ["Check","Done"])
    let entry = try #require(snapshot.messages.last?.activity?.entries.first)
    #expect(entry.kind == .command && entry.status == .failed)
    #expect(entry.output == "failed")
    source = ProviderActivitySource(provider: .pi, session: "wrong", url: url, generation: "owner", leaf: "f")
    #expect(source.read(previous: snapshot) == nil)
}

@Test func cursorActivityRejectsReplacedOwnersAndKeepsPublicResults() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("state"), withIntermediateDirectories: true)
    let home = try ChatRuntime.canonicalSlashHome(root)
    let state = home.appendingPathComponent("state")
    let owner: ChatObject = ["pid":42, "started":"today"]
    let route: ChatObject = ["schema":"mx-workspace-connection.v1", "harness":"cursor", "owner":owner,
                            "home":home.path, "state":state.path]
    var receipt: ChatObject = ["schema":"mx-chat-activity.v1", "provider":"cursor", "owner":owner,
                              "home":home.path, "sessionID":"s"]
    let binding = state.appendingPathComponent(".chat-activity-cursor.json")
    try JSONSerialization.data(withJSONObject: route).write(to: state.appendingPathComponent("workspace-connection.json"))
    try JSONSerialization.data(withJSONObject: receipt).write(to: binding)
    let source = try #require(ProviderActivitySource.hook(.cursor, home: home))
    let rows = source.messages([
        ["type":"prompt","turn":"t","sessionID":"s","text":"Run task-dispatch","timestamp":1000],
        ["type":"pre-tool","turn":"t","sessionID":"s","name":"Shell","id":"x","command":"pwd","timestamp":1100],
        ["type":"result","turn":"t","sessionID":"s","name":"Shell","id":"x","duration":52,"output":"ok"],
        ["type":"stop","turn":"t","sessionID":"s","status":"completed","timestamp":1400],
        ["type":"response","turn":"t","sessionID":"s","text":"Completed task-17","timestamp":1410],
        ["type":"response","turn":"t","sessionID":"other","text":"private"]
    ])
    #expect(rows.map(\.text) == ["Run task-dispatch","Completed task-17"])
    #expect(ActivityText.clean("Run task-dispatch with `sk-proj-example123`") == "[Sensitive content hidden]")
    let work = try #require(rows.last?.activity)
    #expect(work.entries.count == 1)
    #expect(work.entries.first?.durationMs == 52)
    #expect(work.entries.first?.output == "ok")
    #expect(work.durationMs == 400)
    receipt["owner"] = ["pid":42, "started":"replaced"]
    try JSONSerialization.data(withJSONObject: receipt).write(to: binding)
    #expect(ProviderActivitySource.hook(.cursor, home: home) == nil)
}

@Test func currentCodexRolloutPrefersTypedCommandOverExecWrapper() throws {
    let data = #"""
    {"type":"event_msg","payload":{"type":"task_started","turn_id":"t"}}
    {"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"wrapper","input":"private"}}
    {"type":"event_msg","payload":{"type":"item_completed","turn_id":"t","started_at_ms":1234,"completed_at_ms":1236,"item":{"type":"CommandExecution","id":"exec-id","command":["/bin/zsh","-lc","printf ok"],"status":"completed","aggregated_output":"ok","exit_code":0}}}
    {"type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"wrapper","output":"private"}}
    {"type":"event_msg","payload":{"type":"task_complete","turn_id":"t","duration_ms":200}}
    """#
    let snapshot = ChatTranscript.rollout(Data(data.utf8))
    let work = try #require(snapshot.messages.last?.activity)
    #expect(work.entries.map(\.id) == ["exec-id"])
    #expect(work.entries.first?.detail == "/bin/zsh -lc printf ok")
    #expect(work.entries.first?.output == "ok")
    #expect(work.entries.first?.durationMs == 2)
    #expect(work.durationMs == 200)
}

extension NativeSessionTests {
    @Test(arguments: [ChatHarness.claude, .pi, .cursor])
    @MainActor func providerTranscriptPagesEarlierRowsAndResetsForNewSessions(provider: ChatHarness) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = ProviderActivitySource(provider: provider, session: "s", url: url, generation: "owner", leaf: "400")
        var lines = [#"{"type":"session","id":"s"}"#]
        for index in 0...400 {
            switch provider {
            case .claude:
                lines.append(#"{"type":"user","sessionId":"s","uuid":"\#(index)","message":{"role":"user","content":"Message \#(index)"}}"#)
            case .pi:
                lines.append(#"{"type":"message","id":"\#(index)","parentId":"\#(index-1)","message":{"role":"user","content":"Message \#(index)"}}"#)
            case .cursor:
                lines.append(#"{"type":"prompt","turn":"\#(index)","sessionID":"s","text":"Message \#(index)"}"#)
            case .codex: return
            }
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let snapshot = try #require(source.read(previous: nil))
        #expect(snapshot.messages.count == 401)
        let controller = ChatController()
        _ = NSApplication.shared
        let transcript = ProviderTranscript(controller: controller, provider: provider)
        func showsLoadEarlier() -> Bool {
            NSHostingView(rootView: transcript.earlierMessagesControl).fittingSize.height > 0
        }
        controller.installProviderActivity(snapshot)
        #expect(showsLoadEarlier())
        #expect(controller.hasEarlierMessages)
        #expect(controller.messages.first?.text == "Message 201")
        let view = HostedView(transcript, width: 630, height: 440)
        defer { view.close() }
        try await view.wait(for: "provider transcript") { !view.views(NSScrollView.self).isEmpty }
        let load = CGPoint(x: view.host.bounds.midX, y: 15)
        try view.click(load)
        try await view.wait(for: "second provider page") { controller.messages.count == 400 }
        #expect(controller.messages.count == 400)
        #expect(controller.messages.first?.text == "Message 1")
        #expect(controller.hasEarlierMessages)
        controller.installProviderActivity(snapshot)
        #expect(controller.messages.count == 400)
        try view.click(load)
        try await view.wait(for: "last provider page") { !controller.hasEarlierMessages }
        #expect(!controller.hasEarlierMessages)
        #expect(!showsLoadEarlier())
        #expect(controller.messages == snapshot.messages)
        let next = ProviderActivitySource(provider: provider, session: "s", url: url, generation: "next", leaf: "400")
        controller.installProviderActivity(try #require(next.read(previous: snapshot)))
        #expect(controller.messages.count == 200)
        #expect(controller.hasEarlierMessages)
    }
}
