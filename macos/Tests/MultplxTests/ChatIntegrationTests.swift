import Darwin
import Foundation
import Testing
@testable import Multplx

final class ChatProviderFixture {
    static let thread = "7591f52a-4782-436e-b841-2c353913a0c3"
    static let olderThread = "ff6ce0de-a33d-460b-93a5-05d3247ba321"

    let root: URL
    let home: URL
    let state: URL
    let codexHome: URL
    let executable: URL
    let launcher: URL
    let environment: [String: String]
    private let owner = Process()

    init() throws {
        let files = FileManager.default
        root = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Multplx chat fixture \(UUID())", isDirectory: true)
        home = root.appendingPathComponent("Workspace", isDirectory: true)
        state = home.appendingPathComponent("state", isDirectory: true)
        codexHome = root.appendingPathComponent("Codex Home", isDirectory: true)
        executable = root.appendingPathComponent("codex")
        launcher = root.appendingPathComponent("multplx")
        environment = ["PATH": "\(root.path):/usr/bin:/bin", "MX_TEST_CHAT_ROOT": root.path,
                       "MX_HOME": home.path, "MX_MACOS_EXECUTABLE": root.appendingPathComponent("mx").path,
                       "CODEX_HOME": codexHome.path, "LC_ALL": "C"]
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/chat-provider.py")
        let interpreter = ProcessInfo.processInfo.environment["MX_TEST_CHAT_PYTHON"] ?? "/usr/bin/python3"
        let sharedScript = root.appendingPathComponent("chat-provider.py").path
        let wrapper = """
        #!/bin/sh
        export MX_TEST_CHAT_COMMAND="${0##*/}"
        exec \(ChatRuntime.quote(interpreter)) \(ChatRuntime.quote(sharedScript)) "$@"

        """
        do {
            try files.createDirectory(at: state, withIntermediateDirectories: true)
            try files.createDirectory(at: codexHome, withIntermediateDirectories: true)
            try files.copyItem(atPath: fixture.path, toPath: sharedScript)
            for name in ["mx", "multplx", "codex", "tmux", "claude", "pi", "agent"] {
                let path = root.appendingPathComponent(name)
                try wrapper.write(to: path, atomically: true, encoding: .utf8)
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
            }
        } catch {
            try? files.removeItem(at: root)
            throw error
        }
    }

    deinit {
        // The idle fixture owner does not use the files below. Foundation
        // can reap it after this main-actor teardown returns.
        if owner.isRunning { owner.terminate() }
        try? FileManager.default.removeItem(at: root)
    }

    var rollout: URL { codexHome.appendingPathComponent("sessions/rollout.jsonl") }

    func mark(_ name: String) throws {
        try Data().write(to: root.appendingPathComponent(name))
    }

    func unmark(_ name: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(name))
    }

    func bind(webSocket: Bool, managed: Bool = false) async throws {
        owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
        owner.arguments = ["60"]
        owner.environment = environment
        try owner.run()
        let pid = owner.processIdentifier
        let result = try await ChatRuntime.command(URL(fileURLWithPath: "/bin/ps"),
            ["-p", String(pid), "-o", "lstart=", "-o", "command="], environment: environment)
        let marker = String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        var target: ChatObject = ["thread": Self.thread, "codex_home": codexHome.path, "executable": executable.path,
                                  "owner": ["pid": pid, "marker": marker]]
        if managed {
            target["cwd"] = home.path
            target["socket"] = root.appendingPathComponent("managed-codex.sock").path
        }
        try JSONSerialization.data(withJSONObject: target).write(to: state.appendingPathComponent(".codex-idle-hook-ready.json"))
        try writeOwnerLock(valid: true)
        if webSocket {
            let socket = codexHome.appendingPathComponent("app-server-control/app-server-control.sock")
            try FileManager.default.createDirectory(at: socket.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: socket)
        }
        try mark("live")
    }

    func writeOwnerLock(valid: Bool) throws {
        let pid = valid ? owner.processIdentifier : 1
        try "\(pid)\n".write(to: state.appendingPathComponent(".lock"), atomically: true, encoding: .utf8)
    }

    func stopOwner() async throws {
        await withCheckedContinuation { continuation in
            owner.terminationHandler = { _ in continuation.resume() }
            owner.terminate()
        }
        try unmark("live")
    }

    func calls(_ method: String, transport: String? = nil) -> [ChatObject] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("calls.jsonl")) else { return [] }
        return data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? ChatObject }
            .filter { $0["method"] as? String == method && (transport == nil || $0["transport"] as? String == transport) }
    }

    func request(_ call: ChatObject?) -> ChatObject? { call?["request"] as? ChatObject }
}

@MainActor
func chatEventually(_ test: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !test(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    return test()
}

@Suite(.serialized)
struct ChatProviderTests {
    @Test @MainActor func managedCodexAttachesToStartupWithPendingHumanApproval() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("pending-managed-startup-approval")
        try await fixture.bind(webSocket: false, managed: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready && controller.pendingPrompts.count == 1 })
        #expect(controller.isWorking)
        #expect(controller.needsNativeInput)
        #expect(!controller.showsTurnActivity)
        let initRequest = fixture.request(fixture.calls("initialize").first)?["params"] as? ChatObject
        #expect((initRequest?["capabilities"] as? ChatObject)?["requiredHumanApproval"] as? Bool == true)
        let params = fixture.request(fixture.calls("thread/resume").first)?["params"] as? ChatObject
        #expect(params?["threadId"] as? String == ChatProviderFixture.thread)
        #expect(fixture.calls("turn/start").isEmpty)
        #expect(fixture.calls("reply").isEmpty)
        let approval = try #require(controller.pendingPrompts.first)
        #expect(approval.title == "Required command approval")
        controller.resolve(approval, approve: true)
        try #require(await chatEventually { !controller.isWorking && controller.pendingPrompts.isEmpty })
        let reply = fixture.request(fixture.calls("reply").last)?["result"] as? ChatObject
        #expect(reply?["decision"] as? String == "accept")
    }

    @Test @MainActor func managedCodexRejectsAnAttachedThreadFromADifferentWorkspace() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("managed-wrong-cwd")
        try await fixture.bind(webSocket: false, managed: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.needsTerminal && !controller.status.canSend })
        #expect(controller.status.detail?.contains("expected conversation and workspace") == true)
        #expect(fixture.calls("queue").isEmpty)
        #expect(fixture.calls("turn/start").isEmpty)
    }

    @Test @MainActor func unsupportedManagedCodexCommandOffersOnlyTheExactConsole() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: false, managed: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        let context = try #require(controller.primarySlashContext)
        guard case .console(let fallback) = try await context.execute(SlashInvocation("/keymap")) else {
            Issue.record("Expected a manual console handoff"); return
        }
        #expect(fallback.manualReason != nil)
        #expect(fallback.invocation.text == "/keymap")
        #expect(controller.status == .ready)
        let session = try await fallback.resolve()
        #expect(session.command?.arguments == ["chat", "codex", "--mx-codex-console",
                                                ChatProviderFixture.thread, fixture.root.appendingPathComponent("managed-codex.sock").path])
        #expect(session.activate == nil)
        #expect(session.activateInTerminal == nil)
        #expect(controller.status.label == "Console active")
        session.onClose?()
        try #require(await chatEventually { controller.status == .ready })
        #expect(fixture.calls("turn/start").isEmpty)
        #expect(fixture.calls("thread/queue/add").isEmpty)
    }

    @Test @MainActor func chatControllerStreamsQueuesAndReconnectsThroughWebSocketProxy() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)

        try #require(await chatEventually { controller.status == .ready && controller.messages.count == 2 })
        #expect(controller.messages.map(\.text) == ["Previous request", "Previous response"])
        #expect(fixture.calls("pong").first?["payload"] as? String == "fixture-ping")
        let loaded = fixture.calls("thread/loaded/list").compactMap { fixture.request($0)?["params"] as? ChatObject }
        #expect(loaded.count == 2)
        #expect(loaded.last?["cursor"] as? String == "more")

        try await controller.send("  \n")
        #expect(fixture.calls("turn/start").isEmpty)
        do {
            try await controller.send(String(repeating: "🌲", count: 64_001))
            Issue.record("The UTF-8 limit should reject the oversized message.")
        } catch { #expect(error.localizedDescription == "The message exceeds 256 KB.") }

        try await controller.send("Show streamed reply")
        try #require(await chatEventually { controller.pendingPrompts.count == 3 })
        #expect(controller.isWorking)
        #expect(controller.error == nil)
        #expect(controller.messages.map(\.text) == ["Previous request", "Previous response", "Show streamed reply", "Streamed reply"])
        #expect(controller.pendingPrompts.map(\.id) == ["n:19", "s:19", "n:20"])
        let oldApproval = try #require(controller.pendingPrompts.first)
        let question = try #require(controller.pendingPrompts.last)
        controller.resolve(question, answers: ["answer": "Yes"])
        controller.resolve(oldApproval, approve: false)
        try #require(await chatEventually { controller.pendingPrompts.isEmpty })
        let replies = fixture.calls("reply").compactMap { fixture.request($0)?["result"] as? ChatObject }
        #expect((replies.first?["answers"] as? [String: [String: [String]]])?["answer"]?["answers"] == ["Yes"])
        #expect(replies.last?["decision"] as? String == "decline")

        try await controller.send("Hold this until idle")
        try #require(await chatEventually { !controller.isWorking && controller.queuedCount == 1 })
        #expect(controller.messages.last?.text == "Streamed reply.")
        let queue = fixture.request(fixture.calls("thread/queue/add").first)?["params"] as? ChatObject
        #expect(queue?["threadId"] as? String == ChatProviderFixture.thread)
        #expect(((queue?["input"] as? [ChatObject])?.first)?["text"] as? String == "Hold this until idle")

        try await controller.send("finish early")
        #expect(!controller.isWorking)
        #expect(controller.error == "Turn failed")
        try await controller.send("Send from the Mac app")
        #expect(Array(controller.messages.suffix(2).map(\.text)) == ["Send from the Mac app", "Streamed reply from the fixture."])
        #expect(!controller.messages.contains { $0.text.hasPrefix("Fixture internal") })
        #expect(controller.error == nil)
        do {
            try await controller.send("rejected")
            Issue.record("The provider should reject the turn.")
        } catch { #expect(error.localizedDescription == "Fixture rejected the turn") }
        do {
            try await controller.send("disconnect")
            Issue.record("Closing without a response should fail the pending send.")
        } catch { #expect(error.localizedDescription == "The Codex server closed the connection.") }
        #expect(controller.status.label == "Disconnected")

        controller.reconnect()
        let reconnected = try await chatEventually { controller.status == .ready }
        let handshakes = fixture.calls("initialize", transport: "proxy").count
        let subscriptions = fixture.calls("thread/resume", transport: "proxy").count
        let embedded = fixture.calls("initialize", transport: "stdio").count
        try #require(reconnected, """
            Reconnect ended in \(controller.status.label) (\(controller.status.detail ?? "no detail")). \
            Observations \(fixture.calls("primary-observation").count), proxy initializations \(handshakes), \
            subscriptions \(subscriptions), embedded initializations \(embedded).
            """)
        #expect(handshakes == 2)
        #expect(subscriptions == 2)
        #expect(embedded == 0)
        try await controller.send("Check stale approval")
        try #require(await chatEventually { controller.pendingPrompts.count == 3 })
        controller.resolve(oldApproval, approve: true)
        #expect(controller.pendingPrompts.count == 3)
        let permission = try #require(controller.pendingPrompts.first { $0.id == "s:19" })
        controller.resolve(permission, approve: true)
        try #require(await chatEventually { fixture.calls("reply").count == 3 })
        let permissionReply = fixture.request(fixture.calls("reply").last)
        #expect(permissionReply?["id"] as? String == "19")
        let permissionResult = permissionReply?["result"] as? ChatObject
        #expect(permissionResult?["scope"] as? String == "turn")
        #expect((permissionResult?["permissions"] as? [String: [String: Bool]])?["network"]?["enabled"] == true)

        try fixture.writeOwnerLock(valid: false)
        let approval = try #require(controller.pendingPrompts.first { $0.id == "n:19" })
        controller.resolve(approval, approve: true)
        #expect(controller.pendingPrompts.contains { $0.id == approval.id })
        do {
            try await controller.send("must not send")
            Issue.record("Sending must require the original process lock.")
        } catch { #expect(error.localizedDescription == "The orchestrator connection changed. Reconnect before sending.") }
        #expect(fixture.calls("thread/queue/add").count == 1)
        try #require(await chatEventually { controller.status.label == "Conversation unavailable" })
        #expect(!controller.status.canSend)
    }

    @Test(arguments: ["completed", "interrupted", "failed", "disconnect"])
    @MainActor func chatActivityFollowsTheLiveTurn(ending: String) async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: false, managed: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        #expect(!controller.showsTurnActivity)

        try await controller.send("Verify turn activity")
        #expect(controller.showsTurnActivity)
        #expect(controller.primaryDisplayMessages.filter { $0.activity?.status == .running }.count == 1)
        try fixture.mark("activity-tool")
        try fixture.mark("activity-reply")
        try #require(await chatEventually { controller.messages.last?.text == "Here’s what I found so far." })
        #expect(controller.showsTurnActivity)
        #expect(controller.error == nil)

        try fixture.mark("activity-approval")
        try #require(await chatEventually { controller.pendingPrompts.count == 1 })
        #expect(controller.isWorking)
        #expect(!controller.showsTurnActivity)
        controller.resolve(try #require(controller.pendingPrompts.first), approve: true)
        try #require(await chatEventually { controller.messages.last?.text.hasSuffix("The check is finishing.") == true })
        #expect(controller.showsTurnActivity)

        try fixture.mark("activity-\(ending)")
        try fixture.mark("activity-complete")
        try #require(await chatEventually { !controller.showsTurnActivity })
        #expect(!controller.isWorking)
        #expect(!controller.primaryDisplayMessages.contains { $0.activity?.status == .running })
        #expect(!controller.needsNativeInput)
        #expect(controller.pendingPrompts.isEmpty)
        #expect(controller.error == (ending == "failed" ? "Fixture turn failed" : nil))
        #expect(controller.status.canSend == (ending != "disconnect"))
    }

    @Test @MainActor func chatActivityUsesTheNewestObservationOnReconnect() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("activity-resume-active")
        try await fixture.bind(webSocket: false, managed: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        #expect(controller.showsTurnActivity)

        try fixture.mark("activity-resume-ended")
        controller.reconnect()
        #expect(!controller.showsTurnActivity)
        try #require(await chatEventually { controller.status == .ready })
        #expect(!controller.showsTurnActivity)
    }

    @Test @MainActor func chatUsesCurrentCodexClientAfterRecordedExecutableIsRemoved() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let route = fixture.state.appendingPathComponent(".codex-idle-hook-ready.json")
        let oldExecutable = fixture.root.appendingPathComponent("prior-install/codex").path
        var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: route)) as? ChatObject)
        record["executable"] = oldExecutable
        try JSONSerialization.data(withJSONObject: record).write(to: route)

        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        try await controller.send("Retain the exact thread across a CLI upgrade")
        let request = fixture.request(fixture.calls("turn/start").first)?["params"] as? ChatObject
        #expect(request?["threadId"] as? String == ChatProviderFixture.thread)
        #expect(ChatRuntime.target(home: fixture.home)?.executable == oldExecutable)
    }

    @Test @MainActor func chatControllerFollowsEmbeddedRolloutAndValidatesQueueReceipts() async throws {
        let fixture = try ChatProviderFixture()
        try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        let header = #"{"type":"session_meta","payload":{"id":"\#(ChatProviderFixture.thread)"}}"#
        let request = #"{"type":"response_item","payload":{"id":"stored-user","type":"message","role":"user","content":[{"text":"Stored question"}]}}"#
        let response = #"{"type":"response_item","payload":{"id":"stored-agent","type":"message","role":"assistant","content":[{"text":"Stored answer"}]}}"#
        try (header + "\n" + request + "\n").write(to: fixture.rollout, atomically: true, encoding: .utf8)
        try await fixture.bind(webSocket: false)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canSend && controller.messages.count == 1 })
        #expect(controller.status.needsTerminal)
        #expect(fixture.calls("thread/read", transport: "stdio").count == 1)
        #expect(fixture.calls("thread/resume").isEmpty)

        try await controller.send("literal 'quotes'\nand newline")
        let args = fixture.calls("queue").first?["args"] as? [String]
        #expect(args == ["queue", "--thread", ChatProviderFixture.thread, "--message=literal 'quotes'\nand newline"])
        #expect(fixture.calls("queue").first?["codexHome"] as? String == fixture.codexHome.path)
        try fixture.mark("queue-uncertain")
        do {
            try await controller.send("uncertain delivery")
            Issue.record("Sending requires a verified queue receipt.")
        } catch { #expect(error.localizedDescription == ChatFailure.uncertain.errorDescription) }

        let append = try FileHandle(forWritingTo: fixture.rollout)
        defer { try? append.close() }
        try append.seekToEnd()
        try append.write(contentsOf: Data((#"{"type":"event_msg","payload":{"type":"task_started"}}"# + "\n").utf8))
        try #require(await chatEventually { controller.showsTurnActivity })
        try append.write(contentsOf: Data(response.prefix(response.count / 2).utf8))
        try append.write(contentsOf: Data((response.dropFirst(response.count / 2) + "\n").utf8))
        try #require(await chatEventually { controller.messages.count == 2 })
        #expect(controller.messages.map(\.text) == ["Stored question", "Stored answer"])
        #expect(controller.showsTurnActivity)
        try append.write(contentsOf: Data((#"{"type":"event_msg","payload":{"type":"turn_aborted"}}"# + "\n").utf8))
        try #require(await chatEventually { !controller.showsTurnActivity })
    }

    @Test @MainActor func chatRPCUncertainRequestCanBeFollowedByAFreshRequest() async throws {
        let fixture = try ChatProviderFixture()
        let rpc = ChatRPC(executable: fixture.executable, codexHome: fixture.codexHome,
                          environment: fixture.environment, stdio: true, requestTimeout: .seconds(2))
        defer { rpc.close() }
        try await rpc.connect()
        do {
            _ = try await rpc.request("timeout")
            Issue.record("The provider left this request unanswered.")
        } catch { #expect(error.localizedDescription == ChatFailure.uncertain.errorDescription) }
        let initialized = try await rpc.request("initialize")
        #expect(initialized["codexHome"] as? String == fixture.codexHome.path)
        // The provider logs requests in pipe order before replying to initialize.
        #expect(fixture.calls("timeout").count == 1)
    }

    @Test @MainActor func chatFallsBackToVerifiedEmbeddedTranscriptWhenThreadIsNotLoaded() async throws {
        let fixture = try ChatProviderFixture()
        try FileManager.default.createDirectory(at: fixture.rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        let header = #"{"type":"session_meta","payload":{"id":"\#(ChatProviderFixture.thread)"}}"#
        try (header + "\n").write(to: fixture.rollout, atomically: true, encoding: .utf8)
        try fixture.mark("thread-not-loaded")
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canSend })
        #expect(controller.status.needsTerminal)
        #expect(fixture.calls("thread/loaded/list", transport: "proxy").count == 1)
        #expect(fixture.calls("thread/read", transport: "stdio").count == 1)
        #expect(fixture.calls("thread/resume").isEmpty)

        let foreign = #"{"type":"session_meta","payload":{"id":"\#(ChatProviderFixture.olderThread)"}}"#
        try (foreign + "\n").write(to: fixture.rollout, atomically: true, encoding: .utf8)
        try #require(await chatEventually { controller.status.label == "Conversation unavailable" })
        #expect(controller.status.detail == "The session owner or its transcript changed while connecting.")
        #expect(!controller.status.canSend)
        #expect(fixture.calls("queue").isEmpty)
    }
}
