import Darwin
import Foundation
import Testing
@testable import Multplx

/// Run the delivered executable directly with no login environment, command
/// tools or account. Every request and response uses the app's wire types.
private final class IsolatedHost {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var pending = Data()

    init(executable: URL, root: URL) throws {
        process.executableURL = executable
        process.currentDirectoryURL = root
        process.arguments = ["--home", root.appending(path: "Workspace").path, "--stdio"]
        process.environment = ["HOME": root.path, "TMPDIR": root.path, "PATH": root.appending(path: "empty").path]
        process.standardInput = input
        process.standardOutput = output
        try #require(fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1)
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    func request<Payload: Encodable>(_ op: String, _ payload: Payload) throws -> NativeFrame {
        let id = UUID().uuidString
        let request = try NativeRequest(id: id, operation: op, payload: payload).bytes()
        try input.fileHandleForWriting.write(contentsOf: request + [10])
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let newline = pending.firstIndex(of: 10) {
                let frame = try NativeFrame.decode(pending[..<newline])
                pending.removeSubrange(...newline)
                if frame.type == "event" { continue }
                try #require(frame.id == id)
                return frame
            }
            try #require(pending.count <= NativeFrame.byteLimit)
            let file = output.fileHandleForReading
            var fd = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&fd, 1, 100)
            if ready == -1 && errno == EINTR { continue }
            try #require(ready >= 0)
            if ready == 0 { continue }
            let chunk = file.availableData
            try #require(!chunk.isEmpty)
            pending.append(chunk)
        }
        throw NativeHostError.timedOut
    }

    func quit(_ target: NativeTarget) async throws {
        let receipt = try request("quit", NativeTargetPayload(target: target))
        try #require(receipt.type == "receipt")
        let deadline = ContinuousClock.now + .seconds(10)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!process.isRunning)
        #expect(process.terminationStatus == 0)
    }
}

@Test func packagedRuntimeServesPrivateSnapshotsWithoutShell() async throws {
    let environment = ProcessInfo.processInfo.environment
    let executable: URL
    if let bundle = environment["MX_MAC_TEST_BUNDLE"] {
        let contents = URL(filePath: bundle).appending(path: "Contents")
        for legacy in ["Resources/mx", "Resources/multplx", "Resources/RuntimeSetup.sh", "MacOS/mx"] {
            #expect(!FileManager.default.fileExists(atPath: contents.appending(path: legacy).path))
        }
        executable = contents.appending(path: "MacOS/multplx-host")
    } else {
        executable = URL(filePath: try #require(environment["MX_TEST_PRIVATE_HOST"]))
    }
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: "Native test " + UUID().uuidString).resolvingSymlinksInPath()
    try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    try files.createDirectory(at: root.appending(path: "empty"), withIntermediateDirectories: false)

    let first = try IsolatedHost(executable: executable, root: root)
    let initial = try #require(first.request("hello", NativeEmpty()).snapshot)
    let original = try #require(initial.main)
    #expect(initial.service == "foreground")
    #expect(original.target.sessionID == nil)
    #expect(original.target.turnID == nil)
    #expect(original.queue.isEmpty && original.messages.isEmpty)

    // Text resembling a provider command is literal queued user data, even
    // before sign-in. It must survive owner replacement exactly once.
    struct Send: Encodable {
        let target: NativeTarget
        let mode = "queue"
        let text: String
    }
    struct Hold: Encodable {
        let target: NativeTarget
        let itemID: String
    }
    let draft = Send(target: original.target, text: "/model $HOME\nKeep this draft.")
    let saved = try first.request("send", draft)
    try #require(saved.type == "receipt")
    let queued = try #require(first.request("snapshot", NativeEmpty()).snapshot?.main)
    #expect(queued.queue.map(\.text) == [draft.text])
    #expect(queued.messages.isEmpty && queued.target.turnID == nil)
    let hold = Hold(target: queued.target, itemID: try #require(queued.queue.first?.id))
    try #require(first.request("hold", hold).type == "receipt")
    let followUp = Send(target: queued.target, text: "Keep the second slot.")
    try #require(first.request("send", followUp).type == "receipt")
    let held = try #require(first.request("snapshot", NativeEmpty()).snapshot?.main)
    #expect(held.queue.map(\.text) == [draft.text, followUp.text])
    #expect(held.queue.map(\.held) == [true, false])
    try await first.quit(held.target)

    let second = try IsolatedHost(executable: executable, root: root)
    let reopened = try #require(second.request("hello", NativeEmpty()).snapshot)
    let current = try #require(reopened.main)
    #expect(reopened.homeID == initial.homeID)
    #expect(reopened.ownerID != initial.ownerID)
    #expect(current.target.epoch > queued.target.epoch)
    #expect(current.queue == held.queue)
    let refused = try second.request("send", draft)
    #expect(refused.type == "error" && refused.code == "stale_target")
    let after = try #require(second.request("snapshot", NativeEmpty()).snapshot?.main)
    #expect(after.queue == current.queue)
    #expect(after.messages.isEmpty && after.target.turnID == nil)
    try await second.quit(after.target)
}
