import CryptoKit
import Foundation
import Testing
@testable import Multplx

@Test func chatRPCDisarmsPipeOnEOFAheadOfMainActorTeardown() throws {
    let pipe = Pipe()
    let reader = pipe.fileHandleForReading
    defer { reader.readabilityHandler = nil }
    let message = DispatchSemaphore(value: 0)
    let eof = DispatchSemaphore(value: 0)
    ChatRPC.observePipe(reader) { data in
        if data == Data([42]) { message.signal() }
        if data.isEmpty { eof.signal() }
    }

    try pipe.fileHandleForWriting.write(contentsOf: Data([42]))
    try #require(message.wait(timeout: .now() + 2) == .success)
    #expect(reader.readabilityHandler != nil)
    try pipe.fileHandleForWriting.close()
    try #require(eof.wait(timeout: .now() + 2) == .success)
    // No main actor cleanup has run. The EOF source itself must already be silent.
    #expect(reader.readabilityHandler == nil)
}

@Test func chatFrameKeepsFragmentsAndPingSeparate() throws {
    var wire = ChatWebSocket()
    let raw = Data((wire.key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
    let accept = Data(Insecure.SHA1.hash(data: raw)).base64EncodedString()
    let hello = Data("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8)

    #expect(try wire.receive(Data(hello.prefix(17))).isEmpty)
    let ready = try wire.receive(Data(hello.dropFirst(17)) + Data([0x01, 2]) + Data("he".utf8))
    #expect(ready.count == 1)
    guard case .ready = ready.first else {
        Issue.record("The upgrade did not complete.")
        return
    }
    let frames = Data([0x89, 1, 42, 0x80, 3]) + Data("llo".utf8)
    let events = try wire.receive(frames)
    #expect(events.count == 2)
    guard case .ping(let ping) = events.first, case .message(let message) = events.last else {
        Issue.record("Control and text frames were not decoded independently.")
        return
    }
    #expect(ping == Data([42]))
    #expect(String(decoding: message, as: UTF8.self) == "hello")
}

@Test(arguments: ["task_complete", "turn_aborted"])
func chatRolloutRetainsEarlierMessagesAndHidesOperationalContent(terminalEvent: String) throws {
    func message(id: String, role: String, text: String, origin: String) -> ChatObject {
        [
            "type": "response_item",
            "payload": [
                "type": "message", "id": id, "role": role,
                "content": [["text": text]],
                "internal_chat_message_metadata_passthrough": ["content_item_kinds": [origin]]
            ]
        ]
    }
    func event(_ type: String) -> ChatObject {
        ["type": "event_msg", "payload": ["type": type]]
    }
    func lines(_ records: [ChatObject]) throws -> Data {
        try records.reduce(into: Data()) { result, record in
            result.append(try JSONSerialization.data(withJSONObject: record))
            result.append(0x0a)
        }
    }

    let initial = try lines([
        event("task_started"),
        message(id: "bootstrap", role: "user", text: ChatRuntime.startupPrompt, origin: "user.text"),
        message(id: "environment", role: "user", text: "Private environment", origin: "environments.environment_context"),
        message(id: "human", role: "user", text: "First line\nSecond line", origin: "user.text"),
        ["type": "response_item", "payload": ["type": "function_call", "name": "example"]]
    ])
    var transcript = ChatTranscript.rollout(initial)
    #expect(transcript.isWorking)
    #expect(transcript.messages.map(\.id) == ["human"])
    #expect(transcript.messages.first?.text == "First line\nSecond line")

    let update = try lines([
        message(id: "reply", role: "assistant", text: "Acknowledged.", origin: "assistant.text")
    ])
    ChatTranscript.appendRollout(update, to: &transcript)
    #expect(transcript.isWorking)
    #expect(transcript.messages.map(\.id) == ["human", "reply"])
    ChatTranscript.appendRollout(try lines([event(terminalEvent)]), to: &transcript)
    #expect(!transcript.isWorking)
}

@Test func fileChangePromptRoutesToProviderReview() {
    let prompt = ChatPrompt(method: "item/fileChange/requestApproval", id: 16,
                            params: ["reason": "Change a file"])
    guard case .console = prompt?.kind else {
        Issue.record("A file change should display the provider's diff and confirmation.")
        return
    }
    #expect(prompt?.title == "File change approval")
}

@Test func chatAttachmentPayloadPreservesNativeImageAndTextOnlyFileAccess() throws {
    let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                appropriateFor: FileManager.default.temporaryDirectory, create: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ChatAttachmentStore(directory: directory.appending(path: "Attachments", directoryHint: .isDirectory))
    let imageData = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMBAAZId1sAAAAASUVORK5CYII="))
    let image = try store.importAttachment(.image(imageData))
    let source = directory.appending(path: "Report (final).txt")
    try Data("Unique fixture content".utf8).write(to: source)
    let document = try store.importAttachment(.file(source))
    try FileManager.default.removeItem(at: source)
    let input = try ChatInput("Check these", attachments: [image, document], store: store)
    let native = try input.nativeInput()
    #expect(native.map { $0["type"] as? String } == ["text", "localImage"])
    #expect(native.last?["path"] as? String == image.url.path)
    let plain = try input.renderedText(nativeImages: false)
    #expect(plain.contains("Open and view the image"))
    #expect(plain.contains(document.url.path))
    #expect(try Data(contentsOf: document.url) == Data("Unique fixture content".utf8))
    #expect(try Data(contentsOf: image.url) == imageData)
    let fromNative = ChatInput.history(native, store: store)
    #expect(fromNative.text == "Check these")
    #expect(fromNative.attachments == [image, document])
    #expect(!fromNative.hasUnrestorableInput)
    let fromTerminal = ChatInput.history([["type": "input_text", "text": plain]], store: store)
    #expect(fromTerminal.text == "Check these")
    #expect(fromTerminal.attachments == fromNative.attachments)
    let imageOnly = try ChatInput("", attachments: [image], store: store)
    #expect(try ChatInput.history(imageOnly.nativeInput(), store: store).attachments == [image])
    store.discard(image)
    #expect(throws: ChatFailure.self) { try ChatInput("Stale", attachments: [image], store: store) }
    #expect(ChatInput.history(native, store: store).attachments == [document])
    #expect(ChatInput.history(native, store: store).hasUnrestorableInput)
}

@Test func consoleApprovalRequiresVisibleProviderControls() {
    let question = "Would you like to run the following command?"
    #expect(ChatRuntime.visibleConsoleApproval(question) == nil)
    #expect(ChatRuntime.visibleConsoleApproval(question + "\n  enter confirm · esc cancel") == question)
}

@Test(arguments: ["codex", "claude", "cursor", "pi"])
func chatLaunchCommandUsesManagedProviderArguments(provider: String) throws {
    let fixture = try ChatProviderFixture()
    var environment = fixture.environment
    environment["TMUX"] = "parent socket"
    environment["TMUX_PANE"] = "%9"
    let launch = try ChatRuntime.launchCommand(home: fixture.home, provider: provider, environment: environment)
    #expect(launch.executable == fixture.launcher)
    #expect(launch.arguments == ["chat", provider, ChatRuntime.startupPrompt])
    #expect(launch.environment["TMUX"] == nil)
    #expect(launch.environment["TMUX_PANE"] == nil)
    // Every primary can launch a Codex worker, even on an existing tmux server.
    #expect(launch.detachedArguments.contains("CODEX_HOME=\(fixture.codexHome.path)"))
}

@Test func harnessDetectionExcludesLaunchShimsAndFindsCursorAlias() throws {
    let fixture = try ChatProviderFixture()
    let files = FileManager.default
    let shim = fixture.root.appendingPathComponent("share/shell/shims", isDirectory: true)
    let tools = fixture.root.appendingPathComponent("provider tools", isDirectory: true)
    try files.createDirectory(at: shim, withIntermediateDirectories: true)
    try files.createDirectory(at: tools, withIntermediateDirectories: false)
    try files.copyItem(at: fixture.executable, to: shim.appendingPathComponent("codex"))
    try files.copyItem(at: fixture.executable, to: tools.appendingPathComponent("cursor-agent"))
    try files.createDirectory(at: tools.appendingPathComponent("pi"), withIntermediateDirectories: false)
    var environment = fixture.environment
    environment["PATH"] = "\(shim.path):\(tools.path)"
    #expect(ChatRuntime.detectedHarnesses(environment: environment) == [.cursor])
    environment["MULTPLX_ACTIVE"] = "1"
    environment["MX_REAL_CODEX"] = fixture.executable.path
    #expect(ChatRuntime.detectedHarnesses(environment: environment) == [.cursor, .codex])
}

@Test(arguments: [ChatHarness.claude, .cursor, .pi])
func nativeResumeLaunchOpensOnlyTheChosenProviderPicker(provider: ChatHarness) throws {
    let fixture = try ChatProviderFixture()
    let launch = try ChatRuntime.launchCommand(home: fixture.home, provider: provider.rawValue,
                                               resumePicker: true, environment: fixture.environment)
    #expect(launch.arguments == ["chat", provider.rawValue, "--resume"])
    #expect(launch.provider == provider)
    #expect(launch.detachedArguments.contains("MX_HOME=\(fixture.home.path)"))
    #expect(throws: ChatFailure.self) {
        try ChatRuntime.launchCommand(home: fixture.home, provider: "codex",
                                      resumePicker: true, environment: fixture.environment)
    }
}

@Test(arguments: [
    Data([0x80, 0]),                       // Continuation without an opening frame.
    Data([0x81, 0x80]),                    // A server frame must be unmasked.
    Data([0x09, 0]),                       // Control frames cannot be fragmented.
    Data([0x81, 0x7f, 0, 0, 0, 0, 2, 0, 0, 0]) // 32 MiB declared payload.
])
func chatFrameRejectsInvalidServerFrames(frame: Data) throws {
    var wire = ChatWebSocket()
    let raw = Data((wire.key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
    let accept = Data(Insecure.SHA1.hash(data: raw)).base64EncodedString()
    let hello = Data("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8)
    _ = try wire.receive(hello)
    #expect(throws: ChatFailure.self) { try wire.receive(frame) }
}

@Test(.enabled(if: ChatRuntime.findExecutable("tmux", environment: PortfolioRuntime.environment) != nil))
func detachedStartupCanExitBeforeHandshakeAndKeepsForegroundCommand() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Multplx startup fixture \(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }

    let launcher = directory.appendingPathComponent("multplx")
    try "#!/bin/sh\nprintf '%s\\n' 'Fixture provider rejected startup' >&2\nexit 53\n"
        .write(to: launcher, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)

    let codexHome = directory.appendingPathComponent("Codex Home", isDirectory: true).path
    let thread = "7591f52a-4782-436e-b841-2c353913a0c3"
    var environment = PortfolioRuntime.environment
    environment.removeValue(forKey: "TMUX")
    environment.removeValue(forKey: "TMUX_PANE")
    environment["CODEX_HOME"] = codexHome
    environment["MX_HOME"] = directory.path
    let launch = ChatRuntime.Launch(home: directory, executable: launcher,
        arguments: ["chat", "codex", "resume", thread, ChatRuntime.startupPrompt], environment: environment)

    guard case .detached = try await ChatRuntime.start(launch) else {
        Issue.record("The fixture expected the detached startup transport.")
        return
    }

    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while await ChatRuntime.hasOwnedConsole(home: directory), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(await !ChatRuntime.hasOwnedConsole(home: directory))

    let retry = launch.command
    #expect(retry.arguments == Array(launch.detachedArguments.suffix(5)))
    #expect(retry.arguments[3] == thread)
    #expect(retry.environment["CODEX_HOME"] == codexHome)
    #expect(retry.environment["MX_HOME"] == directory.path)
    do {
        try await ChatRuntime.command(retry.executable, retry.arguments, environment: retry.environment)
        Issue.record("The fixture provider was expected to fail.")
    } catch {
        #expect(error.localizedDescription == "Fixture provider rejected startup")
    }
}
