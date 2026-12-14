import Foundation
import Testing
@testable import Multplx

private let historicalTime = Date(timeIntervalSince1970: 1_783_521_005.789)

@Test func rolloutReportsEachTurnAndTheLatestActiveContext() throws {
    let records = #"""
    {"type":"event_msg","payload":{"type":"task_started","turn_id":"first","model_context_window":24000}}
    {"type":"turn_context","payload":{"model":"old-model","effort":"low","turn_id":"first"}}
    {"type":"response_item","timestamp":"2026-07-08T14:30:05.789Z","payload":{"type":"message","role":"assistant","id":"old-answer","content":[{"type":"output_text","text":"Old answer"}]}}
    {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":18000},"total_token_usage":{"total_tokens":880000},"model_context_window":24000}}}
    {"type":"event_msg","payload":{"type":"task_complete","turn_id":"first"}}
    """#
    var result = ChatTranscript.rollout(Data(records.utf8))
    #expect(result.messages.first?.model == "old-model")
    #expect(result.messages.first?.timestamp == historicalTime)
    #expect(result.telemetry == ChatSessionTelemetry(model: "old-model", effort: "low", contextUsed: 18_000, contextLimit: 24_000, totalTokens: 880_000))

    let compaction = #"""
    {"type":"compacted","payload":{"latest_token_usage_record":{"usage":{"total_tokens":20000}},"replacement_history":[]}}
    """#
    ChatTranscript.appendRollout(Data(compaction.utf8), to: &result)
    #expect(result.telemetry.contextUsed == nil)
    #expect(result.telemetry.contextLimit == 24_000)
    #expect(result.messages.map(\.id) == ["old-answer"])

    let switched = #"""
    {"type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"thread","thread_settings":{"model":"new-model","reasoning_effort":"xhigh"}}}
    """#
    ChatTranscript.appendRollout(Data(switched.utf8), to: &result)
    #expect(result.telemetry == ChatSessionTelemetry(model: "new-model", effort: "xhigh"))
    #expect(result.messages.map(\.model) == ["old-model"])

    let newTurn = #"""
    {"type":"event_msg","payload":{"type":"task_started","turn_id":"second","model_context_window":26000,"turn_attribution":{"turn_trigger":"queue"}}}
    {"type":"turn_context","payload":{"model":"new-model","effort":"xhigh","turn_id":"second"}}
    {"type":"response_item","timestamp":"2026-07-08T14:30:06Z","payload":{"type":"message","role":"user","id":"queued-human","content":[{"type":"input_text","text":"<environment_context>"},{"type":"input_text","text":"A queued request"}],"internal_chat_message_metadata_passthrough":{"content_item_kinds":["environments.environment_context","user.text"]}}}
    {"type":"response_item","timestamp":"2026-07-08T14:30:07Z","payload":{"type":"message","role":"user","id":"queued-wake","content":[{"type":"input_text","text":"\u2063MULTPLX_OP: wake"}],"internal_chat_message_metadata_passthrough":{"content_item_kinds":["user.text"]}}}
    {"type":"response_item","timestamp":"2026-07-08T14:30:08Z","payload":{"type":"message","role":"assistant","id":"new-answer","content":[{"type":"output_text","text":"New answer"}]}}
    {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":6000},"total_token_usage":{"total_tokens":900000},"model_context_window":26000}}}
    {"type":"event_msg","payload":{"type":"token_count","info":null}}
    """#
    ChatTranscript.appendRollout(Data(newTurn.utf8), to: &result)
    #expect(result.messages.map(\.id) == ["old-answer", "queued-human", "new-answer"])
    #expect(result.messages.map(\.model) == ["old-model", nil, "new-model"])
    #expect(result.messages[1].text == "A queued request")
    #expect(result.messages[1].timestamp == Date(timeIntervalSince1970: 1_783_521_006))
    #expect(result.telemetry == ChatSessionTelemetry(model: "new-model", effort: "xhigh", contextUsed: 6_000, contextLimit: 26_000, totalTokens: 900_000))

    let truncated = ChatTranscript.rollout(Data(#"{"type":"response_item","payload":{"type":"message","role":"assistant","id":"unknown","content":[{"type":"output_text","text":"Earlier answer"}]}}"#.utf8))
    #expect(truncated.messages.first?.model == nil)
    #expect(truncated.messages.first?.timestamp == nil)
    #expect(truncated.telemetry == ChatSessionTelemetry())
}

extension ChatProviderTests {
    @Test @MainActor func detachedHistoryPagesPastTheOldByteAndRowLimitsAndPreservesLoadedRows() async throws {
        let fixture = try ChatProviderFixture()
        try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        let header = #"{"type":"session_meta","payload":{"id":"\#(ChatProviderFixture.thread)"}}"#
        let context = #"{"type":"turn_context","payload":{"model":"historical-model","effort":"medium"}}"#
        let earlyRequest = #"{"type":"response_item","timestamp":"2026-07-08T14:30:06Z","payload":{"type":"message","role":"user","id":"earliest-request","content":[{"type":"input_text","text":"An earlier editable request"}]}}"#
        let text = String(repeating: "tool-output padding ", count: 32_000)
        let padding = #"{"type":"response_item","payload":{"type":"function_call_output","output":"\#(text)"}}"#
        let history = (0..<650).map { index in
            #"{"type":"response_item","timestamp":"2026-07-08T14:30:08Z","payload":{"type":"message","role":"assistant","id":"reply-\#(index)","content":[{"type":"output_text","text":"Historical answer \#(index)"}]}}"#
        }
        let initial = [header, context, earlyRequest] + Array(repeating: padding, count: 7) + history
        let data = Data((initial.joined(separator: "\n") + "\n").utf8)
        #expect(data.count > 3 * 1024 * 1024)
        try data.write(to: fixture.rollout)
        try await fixture.bind(webSocket: false)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.messages.count == 200 && controller.hasEarlierMessages })
        #expect(controller.messages.first?.id == "reply-450")
        for _ in 0..<3 { await controller.loadEarlierMessages() }
        #expect(!controller.hasEarlierMessages)
        #expect(controller.messages.count == 651)
        let editable = try #require(controller.messages.first)
        #expect(editable.id == "earliest-request")
        #expect(ChatReplay.unavailableReason(for: editable) == nil)
        #expect(editable.timestamp == Date(timeIntervalSince1970: 1_783_521_006))
        #expect(controller.messages[1].model == "historical-model")

        let append = try FileHandle(forWritingTo: fixture.rollout)
        defer { try? append.close() }
        try append.seekToEnd()
        let new = #"{"type":"response_item","timestamp":"2026-07-08T14:31:00Z","payload":{"type":"message","role":"user","id":"new-user","content":[{"type":"input_text","text":"New message"}]}}"#
        try append.write(contentsOf: Data(new.utf8))
        try append.write(contentsOf: Data("\n".utf8))
        try #require(await chatEventually { controller.messages.last?.id == "new-user" })
        #expect(controller.messages.first == editable)
        #expect(controller.messages.map(\.id) == ["earliest-request"] + history.indices.map { "reply-\($0)" } + ["new-user"])
    }

    @Test(arguments: ["native-older-page", "native-items-history"])
    @MainActor func nativeHistoryLoadsBothCursorKindsWithoutDuplicatingVisibleRows(flag: String) async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark(flag)
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.messages.count == 2 && controller.hasEarlierMessages })
        await controller.loadEarlierMessages()
        #expect(!controller.hasEarlierMessages)
        #expect(controller.messages.map(\.id) == ["earlier-user", "earlier-answer", "previous", "previous-answer"])
        #expect(controller.messages.first?.timestamp == Date(timeIntervalSince1970: 1_783_520_999))
        #expect(controller.messages.first.flatMap(ChatReplay.unavailableReason) == nil)
        try await controller.send("Send from the Mac app")
        #expect(controller.messages.first?.id == "earlier-user")
        #expect(controller.messages.last?.model == "fixture-primary")
    }

    @Test @MainActor func detachedChatFollowsAQueuedHumanTurnAfterCompaction() async throws {
        let fixture = try ChatProviderFixture()
        try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        let initial = #"""
        {"type":"session_meta","payload":{"id":"\#(ChatProviderFixture.thread)"}}
        {"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"fixture-primary","reasoning_effort":"medium"}}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":23000},"model_context_window":24000}}}
        """#
        try (initial + "\n").write(to: fixture.rollout, atomically: true, encoding: .utf8)
        try await fixture.bind(webSocket: false)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canSend && controller.sessionTelemetry.contextUsed == 23_000 })
        #expect(controller.sessionTelemetry.model == "fixture-primary")
        #expect(controller.sessionTelemetry.effort == "medium")
        let append = try FileHandle(forWritingTo: fixture.rollout)
        defer { try? append.close() }
        try append.seekToEnd()
        let compacted = #"{"type":"compacted","payload":{"latest_token_usage_record":{"usage":{"total_tokens":23100}}}}"#
        try append.write(contentsOf: Data((compacted + "\n").utf8))
        try #require(await chatEventually { controller.sessionTelemetry.contextUsed == nil })
        #expect(controller.sessionTelemetry.contextLimit == 24_000)

        try await controller.send("Real person on the queue")
        #expect(fixture.calls("queue").count == 1)
        let delivery = #"""
        {"type":"event_msg","payload":{"type":"task_started","model_context_window":26000,"turn_attribution":{"turn_trigger":"queue"}}}
        {"type":"turn_context","payload":{"model":"fixture-alternate","effort":"xhigh"}}
        {"type":"response_item","timestamp":"2026-07-08T14:30:06Z","payload":{"type":"message","role":"user","id":"human","content":[{"type":"input_text","text":"Real person on the queue"}],"internal_chat_message_metadata_passthrough":{"content_item_kinds":["user.text"]}}}
        {"type":"response_item","timestamp":"2026-07-08T14:30:07Z","payload":{"type":"message","role":"user","id":"wake","content":[{"type":"input_text","text":"\u2063MULTPLX_OP: Internal wake"}],"internal_chat_message_metadata_passthrough":{"content_item_kinds":["user.text"]}}}
        {"type":"response_item","timestamp":"2026-07-08T14:30:08Z","payload":{"type":"message","role":"assistant","id":"assistant","content":[{"type":"output_text","text":"Acknowledged"}]}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":6500},"model_context_window":26000}}}
        {"type":"event_msg","payload":{"type":"task_complete"}}
        """#
        try append.write(contentsOf: Data((delivery + "\n").utf8))
        try #require(await chatEventually { controller.messages.count == 2 })
        #expect(controller.messages.map(\.text) == ["Real person on the queue", "Acknowledged"])
        #expect(controller.messages.map(\.model) == [nil, "fixture-alternate"])
        #expect(controller.messages.first?.timestamp == Date(timeIntervalSince1970: 1_783_521_006))
        #expect(controller.sessionTelemetry == ChatSessionTelemetry(model: "fixture-alternate", effort: "xhigh",
                                                                    contextUsed: 6_500, contextLimit: 26_000))
        let changedWhileIdle = #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"fixture-other","reasoning_effort":"medium"}}}"#
        try append.write(contentsOf: Data((changedWhileIdle + "\n").utf8))
        try #require(await chatEventually { controller.sessionTelemetry.model == "fixture-other" })
        #expect(controller.sessionTelemetry == ChatSessionTelemetry(model: "fixture-other", effort: "medium"))
        #expect(controller.messages.last?.model == "fixture-alternate")
        #expect(!controller.isWorking)
    }

    @Test @MainActor func nativeChatKeepsHistoricalAttributionAfterModelChangeAndReconnect() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually {
            controller.sessionTelemetry.contextUsed == 34_000 && controller.messages.last?.model == "fixture-historical"
        })
        #expect(controller.sessionTelemetry == ChatSessionTelemetry(model: "fixture-primary", effort: "medium",
                                                                    contextUsed: 34_000, contextLimit: 258_400, totalTokens: 980_000))
        #expect(controller.messages.first?.timestamp == Date(timeIntervalSince1970: 1_783_521_000))
        #expect(controller.messages.last?.timestamp == historicalTime)

        let slash = try #require(controller.primarySlashContext)
        let selection = try await slash.execute(SlashInvocation("/model"))
        guard case .model(let request) = selection, let alternate = request.models.last else {
            Issue.record("The provider should expose the alternate model.")
            return
        }
        try await request.apply(alternate, "xhigh")
        #expect(controller.sessionTelemetry == ChatSessionTelemetry(model: "fixture-alternate", effort: "xhigh"))
        try await controller.send("Send from the Mac app")
        #expect(controller.messages.last?.model == "fixture-alternate")
        #expect(controller.messages.last?.timestamp == Date(timeIntervalSince1970: 1_783_521_009))
        #expect(controller.sessionTelemetry.contextUsed == 41_000)
        #expect(controller.messages.first(where: { $0.id == "previous-answer" })?.model == "fixture-historical")

        controller.reconnect()
        #expect(controller.sessionTelemetry == ChatSessionTelemetry())
        try #require(await chatEventually {
            controller.status == .ready && controller.sessionTelemetry.contextUsed == 34_000
        })
        #expect(controller.messages.first(where: { $0.id == "previous-answer" })?.model == "fixture-historical")
        #expect(controller.messages.last?.model == "fixture-alternate")
    }

    @Test @MainActor func savedHistoryUsesTheExactTranscriptAndNeverAppliesTheCurrentModel() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("saved-history-metadata")
        let library = HistoryLibrary(environment: fixture.environment)
        defer { library.close() }
        await library.open(fixture.home)
        await library.read(ChatProviderFixture.olderThread)
        #expect(library.error == nil)
        #expect(library.messages.map(\.text) == ["Saved request", "Saved answer"])
        #expect(library.messages.map(\.model) == [nil, "fixture-historical"])
        #expect(library.messages.map(\.timestamp) == [Date(timeIntervalSince1970: 1_783_521_000), historicalTime])
    }
}
