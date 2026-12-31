import CryptoKit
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

private struct Send: Encodable {
    let target: NativeTarget
    let mode = "queue"
    let text: String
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

@Test @MainActor func packagedThreadsShareAHomeButKeepTheirOwnFilesAndGraphIdentity() async throws {
    let environment = ProcessInfo.processInfo.environment
    let path = try #require(environment["MX_TEST_PRIVATE_HOST"]
        ?? environment["MX_MAC_TEST_BUNDLE"].map { $0 + "/Contents/MacOS/multplx-host" })
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
    try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    let home = root.appending(path: "Workspace")
    let runtime = try IsolatedHost(executable: URL(filePath: path), root: root)
    let initial = try #require(runtime.request("hello", NativeEmpty()).snapshot)
    let intent = try #require(WorkerThreadIntent(initial))
    for _ in 0..<2 {
        let receipt = try runtime.request("create_worker_thread", intent)
        try #require(receipt.type == "receipt")
    }
    // A legacy host can retain unused threads. Only their first queued
    // messages should make them visible in Tasks and on the graph.
    let unused = try #require(runtime.request("snapshot", NativeEmpty()).snapshot)
    let blanks = unused.agents.filter(\.isIndividual)
    try #require(blanks.count == 2)
    let before = try PortfolioSnapshot(native: unused, home: home)
    #expect(before.tasks.isEmpty)
    let hidden = GraphModel(before)
    for agent in blanks {
        #expect(unused.isEmptyThread(agent))
        #expect(agent.messages.isEmpty && agent.queue.isEmpty && agent.target.sessionID == nil)
        #expect(hidden.byID[PortfolioTask.key(for: agent.target)] == nil)
        let message = Send(target: agent.target, text: agent.id)
        try #require(runtime.request("send", message).type == "receipt")
    }
    struct Batch: Encodable {
        let target: NativeTarget
        let items = [["id": "leaf", "name": "Leaf", "role": "researcher",
                      "text": "Check plans", "provider": "codex", "model": "fixture"]]
    }
    let delegated = try runtime.request("batch", Batch(target: intent.target))
    try #require(delegated.type == "receipt")
    let snapshot = try #require(runtime.request("snapshot", NativeEmpty()).snapshot)
    try await runtime.quit(intent.target)

    // Replay the host output unchanged in the same presentation layer as Chat.
    let host = NativeHostStore(home: home, transport: ChatPeer(snapshot))
    let store = PortfolioStore(host: host)
    await store.refresh()
    let portfolio = try #require(store.snapshot)
    let graph = GraphModel(portfolio)
    let direct = snapshot.agents.filter(\.isIndividual)
    try #require(direct.count == 2)
    #expect(Set(direct.map(\.id)) == Set(blanks.map(\.id)))
    #expect(portfolio.tasks.count == 3 && store.hasLiveProjection)
    let child = try #require(snapshot.agents.first { $0.target.taskID == "leaf" })
    #expect(graph.byID[PortfolioTask.key(for: child.target)]?.parentID == GraphModel.rootID)
    for agent in direct {
        #expect(agent.target.homeID == snapshot.homeID && agent.parentID == nil)
        #expect(!snapshot.isEmptyThread(agent))
        #expect(agent.messages.isEmpty && agent.queue.map(\.text) == [agent.id] && agent.target.sessionID == nil)
        let node = try #require(graph.byID[PortfolioTask.key(for: agent.target)])
        #expect(!node.isRoot && node.parentID == nil && node.chatRecipient != nil)
        #expect(AgentSettings(agent: agent, snapshot: snapshot).workerAccess != nil)
        let key = SHA256.hash(data: Data(agent.id.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = home.appending(path: "artifacts/scratch/" + key)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(agent.id.utf8).write(to: folder.appending(path: "result.txt"))
    }
    for agent in direct {
        let previews = FilePreviewNavigation()
        previews.open(href: "./result.txt", agent: agent.target)
        let page = try #require(previews.current)
        await previews.resolve(page, host: host)
        let request = try #require(previews.current?.request)
        guard case .text(let text) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("The selected individual thread's output could not be opened")
            return
        }
        #expect(text == agent.id)
    }
}
