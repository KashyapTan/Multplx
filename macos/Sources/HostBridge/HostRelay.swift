import Foundation

struct Wire: Decodable {
    static let limit = 1_048_576
    let v: Int
    let id: String?
    let op: String?
    let type: String?
    let cursor: UInt64?
    let relay_exit: Int32?
    let relay_signal: Bool?
    let owner_id: String?
    struct Owner: Decodable {
        let owner_id: String
    }
    let snapshot: Owner?
    let target: Owner?

    // Preserve the original request bytes. The Rust owner validates the
    // reviewed cursor, main conversation and complete target at commit.
    var isShutdown: Bool {
        op == "quit" || op == "quit_confirmed" || op == "quit_for_update"
    }

    static func decode(_ data: Data, request: Bool) throws -> Wire {
        guard !data.isEmpty, data.count <= limit, !data.contains(10), !data.contains(13),
              let frame = try? JSONDecoder().decode(Self.self, from: data), frame.v == 1,
              request ? frame.op != nil && frame.type == nil : frame.type != nil && frame.op == nil
        else { throw BridgeFailure.invalid }
        if frame.type == "event" {
            guard frame.id == nil, frame.cursor != nil, frame.owner_id?.isEmpty == false
            else { throw BridgeFailure.invalid }
        } else if frame.id?.isEmpty != false {
            throw BridgeFailure.invalid
        }
        return frame
    }

    static func rejected(_ id: String, status: Int32? = nil, signal: Bool = false, duplicate: Bool = false) -> Data? {
        var frame: [String: Any] = ["v": 1, "type": "error", "id": id, "retryable": true,
                                    "code": "overloaded", "message": "The workspace is busy. Try again shortly."]
        if duplicate {
            frame["code"] = "uncertain"
            frame["message"] = "The previous request is still unconfirmed. Review activity before retrying."
            frame["retryable"] = false
        }
        if let status {
            frame["code"] = "disconnected"
            frame["message"] = "The background workspace stopped. Check delivery before trying again."
            frame["relay_exit"] = status
            frame["relay_signal"] = signal
        }
        return try? JSONSerialization.data(withJSONObject: frame)
    }

    // Only an authenticated relay can upgrade a foreground snapshot. Preserve
    // recovery mode and all host-issued IDs, epochs, receipts and read-only flags.
    static func present(_ data: Data) throws -> Data {
        guard var frame = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var snapshot = frame["snapshot"] as? [String: Any],
              let owner = snapshot["owner_id"] as? String, !owner.isEmpty,
              let home = snapshot["home_id"] as? String, !home.isEmpty,
              let service = snapshot["service"] as? String else { throw BridgeFailure.invalid }
        if service == "recovery" { return data }
        guard service == "foreground" else { throw BridgeFailure.invalid }
        snapshot["service"] = "background"
        frame["snapshot"] = snapshot
        let result = try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes])
        guard result.count <= limit else { throw BridgeFailure.invalid }
        return result
    }
}

struct HostLaunch: Sendable {
    let executable: URL
    let home: URL
    let lease: ModeLock?
}

// The serial queue owns the process, pending requests and shutdown fence.
// Blocking reads and writes run elsewhere. Neither a viewer leaving nor a
// missing reply signals EOF to a potentially busy Rust owner.
final class HostRelay: @unchecked Sendable {
    typealias Reply = @Sendable (Data?) -> Void
    private struct Call {
        let size: Int
        let shutdownOwner: String?
        let reply: Reply
    }
    private let launch: @Sendable () throws -> HostLaunch
    private let changed: @Sendable (String, UInt64) -> Void
    private let lost: @Sendable () -> Void
    private let io = DispatchQueue(label: "Multplx.Relay")
    private let writer = DispatchQueue(label: "Multplx.Relay.writer")
    private var child: Process?
    private var lease: ModeLock?
    private var input: FileHandle?
    private var pending = [String: Call]()
    private var releases = [String: @Sendable () -> Void]()
    private var bytes = 0
    private var owner: String?
    private var closing = false
    private var shutdown: (Reply, Data)?

    init(launch: @escaping @Sendable () throws -> HostLaunch, changed: @escaping @Sendable (String, UInt64) -> Void,
         lost: @escaping @Sendable () -> Void) {
        self.launch = launch
        self.changed = changed
        self.lost = lost
    }

    func exchange(_ request: Data, reply: @escaping Reply) {
        // Synchronous admission prevents the dispatch queue itself from
        // becoming an unbounded buffer. A stalled child cannot block this queue.
        io.sync {
            guard !closing, let frame = try? Wire.decode(request, request: true), let id = frame.id
            else { return reply(nil) }
            let policy = HostOperation(frame.op, ordinary: 20, request: request)
            guard pending[id] == nil, releases[id] == nil else { return reply(Wire.rejected(id, duplicate: true)) }
            guard pending.count < policy.capacity, bytes + request.count <= 4 * Wire.limit
            else { return reply(Wire.rejected(id)) }
            if child == nil {
                guard frame.op == "hello" else { return reply(nil) }
                do { try start(launch()) }
                catch { return reply(nil) }
            }
            guard let input else { return reply(nil) }
            if frame.isShutdown && frame.target == nil { return reply(nil) }
            closing = frame.isShutdown
            pending[id] = Call(size: request.count, shutdownOwner: closing ? frame.target?.owner_id : nil,
                               reply: reply)
            bytes += request.count
            writer.async { [weak self] in
                do { try input.write(contentsOf: request + [10]) }
                catch { self?.fail(input) }
            }
        }
    }

    // Only the listener submits these tiny control frames, at most one per
    // retained XPC viewer. Serialize behind accepted mounts even when normal
    // admission is full or shutdown may still be rejected by the owner.
    func releaseWidgets(_ viewer: UUID, completed: @escaping @Sendable () -> Void) {
        io.async { [self] in
            guard let input else { return completed() }
            let id = UUID().uuidString
            let bytes = Data(#"{"v":1,"op":"release_widget_viewer","id":"\#(id)","viewer":"\#(viewer.uuidString)"}"#.utf8)
            releases[id] = completed
            writer.async { [weak self] in
                do { try input.write(contentsOf: bytes + [10]) }
                catch { self?.fail(input) }
            }
        }
    }

    private func start(_ config: HostLaunch) throws {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1
        else { throw BridgeFailure.unavailable }
        process.executableURL = config.executable
        process.arguments = ["--home", config.home.path, "--stdio"]
        process.currentDirectoryURL = config.executable.deletingLastPathComponent()
        process.environment = DiscoveryProfiles.hostEnvironment()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // EOF and process exit can arrive in either order. Register before
        // launch so a fast exit cannot strand waitUntilExit on the reader's
        // run loop. Keep the lease until the last frame has been consumed.
        let drain = DispatchWorkItem { [self] in
            read(stdout.fileHandleForReading)
            io.sync { closeInput() }
        }
        process.terminationHandler = { [self] terminated in
            let signal = terminated.terminationReason == .uncaughtSignal
            let status = terminated.terminationStatus
            drain.notify(queue: io) { [self] in finished(status: status, signal: signal) }
        }
        try process.run()
        child = process
        lease = config.lease
        input = stdin.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async(execute: drain)
    }

    private func read(_ output: FileHandle) {
        var buffer = Data()
        defer { try? output.close() }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(output.fileDescriptor, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            buffer.append(contentsOf: chunk.prefix(count))
            while let newline = buffer.firstIndex(of: 10) {
                let line = buffer[..<newline]
                guard let frame = try? Wire.decode(line, request: false),
                      io.sync(execute: { consume(frame, data: line) }) else { return }
                buffer.removeSubrange(...newline)
            }
            if buffer.count > Wire.limit { return }
        }
    }

    private func consume(_ frame: Wire, data: Data) -> Bool {
        if frame.type == "event", let owner = frame.owner_id, let cursor = frame.cursor {
            changed(owner, cursor)
            return true
        }
        guard let id = frame.id else { return false }
        if let completed = releases.removeValue(forKey: id) {
            completed()
            return true
        }
        guard let call = pending.removeValue(forKey: id) else { return false }
        bytes -= call.size
        if frame.type == "snapshot" { owner = frame.snapshot?.owner_id }
        if let target = call.shutdownOwner, frame.type == "receipt" {
            // Receipt lookup can return a prior generation's saved shutdown.
            // Never acknowledge it or wait for the current owner to exit.
            guard target == owner else {
                closing = false
                call.reply(nil)
                return true
            }
            // Both saved and uncertain are terminal. Forward the original
            // result only once this exact process exits and releases its lease.
            shutdown = (call.reply, data)
        } else {
            if call.shutdownOwner != nil { closing = false }
            call.reply(data)
        }
        return true
    }

    private func fail(_ handle: FileHandle) {
        io.async { [self] in
            if input === handle { closeInput() }
        }
    }

    private func closeInput() {
        closing = true
        if let input { writer.async { try? input.close() } }
        input = nil
    }

    private func finished(status: Int32, signal: Bool) {
        child = nil
        owner = nil
        lease = nil
        closing = false
        for (id, call) in pending {
            call.reply(call.shutdownOwner == nil ? Wire.rejected(id, status: status, signal: signal) : nil)
        }
        pending.removeAll()
        for completed in releases.values { completed() }
        releases.removeAll()
        bytes = 0
        if let (reply, receipt) = shutdown, !signal, status == 0 {
            reply(receipt)
        } else {
            shutdown?.0(nil)
            lost()
        }
        shutdown = nil
    }
}
