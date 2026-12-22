import Darwin
import Foundation
import HostBridge

enum NativeHostChange: Sendable {
    case changed(owner: String, cursor: UInt64)
    case disconnected(NativeHostError)
}

protocol NativeHostTransport: Sendable {
    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data
}

// All mutable state, descriptor operations and callbacks run on io. The child
// owns supervision. Closing its input is a loss-of-parent signal, never a
// request to kill a PID, service or other conversation.
final class NativeHostPipe: NativeHostTransport, @unchecked Sendable {
    private let io = DispatchQueue(label: "Multplx.private-host.io", qos: .userInitiated)
    private let executable: URL
    private let home: URL
    private let timeout: TimeInterval
    #if DEBUG
    private var fixtureProfile: URL?
    #endif
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var incoming = Data()
    private struct Outbound {
        let id: String
        var data: Data
        var started = false
    }
    private var outgoing: [Outbound] = []
    private var buffered = 0
    // Reserve IDs until the peer consumes them. Never give a late reply to a
    // retry using the same durable request ID. Bound this with the queue.
    private var expired: Set<String> = []
    private var ending = false
    private var observe: (@Sendable (NativeHostChange) -> Void)?
    private struct Pending {
        let token: UUID
        let continuation: CheckedContinuation<Data, Error>
    }
    private var pending: [String: Pending] = [:]

    init(home: URL, executable: URL, timeout: TimeInterval = 15) {
        self.home = home
        self.executable = executable
        self.timeout = timeout
    }

    #if DEBUG
    // SwiftPM uses an explicit private sibling. The host also has to accept
    // the fixture-only launch argument before it may open the workspace.
    convenience init(home: URL, executable: URL, fixtureProfile: URL) throws {
        let paths = try Self.fixturePaths(home: home, profile: fixtureProfile)
        self.init(home: paths.workspace, executable: executable)
        self.fixtureProfile = paths.user
    }

    private static func fixturePaths(home: URL, profile: URL) throws -> (workspace: URL, user: URL) {
        // Foundation can shorten /private/var back to /var. The host refuses
        // to follow that alias during discovery. Resolve the system temp
        // directory only, then verify every disposable child without following links.
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard let resolved = realpath(temporary.path, nil) else { throw NativeHostError.invalidFrame }
        defer { free(resolved) }
        let base = String(cString: resolved)
        let root = home.deletingLastPathComponent()
        let parent = root.deletingLastPathComponent().path
        guard home.isFileURL, profile.isFileURL, parent == temporary.path || parent == base,
              UUID(uuidString: root.lastPathComponent)?.uuidString == root.lastPathComponent,
              home.lastPathComponent == "Workspace", profile.path == root.appending(path: "user").path
        else { throw NativeHostError.invalidFrame }
        let physical = URL(filePath: base, directoryHint: .isDirectory).appending(path: root.lastPathComponent)
        let workspace = physical.appending(path: "Workspace")
        let user = physical.appending(path: "user")
        for directory in [physical, workspace, user] {
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o7777 == 0o700
            else { throw NativeHostError.invalidFrame }
        }
        return (workspace, user)
    }
    #endif

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let policy = HostOperation(nil, ordinary: timeout, request: request)
        let token = UUID()
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                io.async { [self] in
                    guard pending[id] == nil, !expired.contains(id) else {
                        continuation.resume(throwing: NativeHostError.unresolved)
                        return
                    }
                    guard pending.count + expired.count < policy.capacity,
                          buffered + request.count + 1 <= 4 * NativeFrame.byteLimit else {
                        continuation.resume(throwing: NativeHostError.overloaded)
                        return
                    }
                    do {
                        guard !ending else { throw NativeHostError.disconnected }
                        if reader == nil {
                            guard policy.name == "hello" else { throw NativeHostError.disconnected }
                            try launch()
                        }
                        self.observe = observe
                        pending[id] = Pending(token: token, continuation: continuation)
                        outgoing.append(Outbound(id: id, data: request + [10]))
                        buffered += request.count + 1
                        flush()
                        io.asyncAfter(deadline: .now() + policy.deadline) { [weak self] in
                            self?.expire(id, token: token, error: NativeHostError.timedOut)
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                // Cover cancellation racing registration on the serial queue.
                if Task.isCancelled { cancel(id, token: token, readOnly: policy.readOnly) }
            }
        } onCancel: {
            cancel(id, token: token, readOnly: policy.readOnly)
        }
    }

    private func cancel(_ id: String, token: UUID, readOnly: Bool) {
        io.async { [self] in
            // Once a mutation starts writing, wait for the receipt or deadline.
            guard readOnly || outgoing.contains(where: { $0.id == id && !$0.started }) else { return }
            expire(id, token: token, error: CancellationError())
        }
    }

    private func expire(_ id: String, token: UUID, error: Error) {
        guard pending[id]?.token == token, let call = pending.removeValue(forKey: id) else { return }
        if let index = outgoing.firstIndex(where: { $0.id == id && !$0.started }) {
            buffered -= outgoing.remove(at: index).data.count
            call.continuation.resume(throwing: error is CancellationError ? error : NativeHostError.overloaded)
        } else {
            expired.insert(id)
            call.continuation.resume(throwing: error)
        }
    }

    private func launch() throws {
        guard child?.isRunning != true else {
            throw NativeHostError(code: "owner_unresolved",
                message: "The previous workspace owner has not stopped. Check again before reconnecting.")
        }
        guard executable.isFileURL, executable.path == executable.resolvingSymlinksInPath().path,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw NativeHostError(code: "host_missing",
                message: "The bundled workspace helper is missing. Reinstall Multplx and try again.")
        }

        let process = Process()
        let fromHost = Pipe()
        let toHost = Pipe()
        let readFD = fromHost.fileHandleForReading.fileDescriptor
        let writeFD = toHost.fileHandleForWriting.fileDescriptor
        guard fcntl(readFD, F_SETFL, O_NONBLOCK) != -1, fcntl(writeFD, F_SETFL, O_NONBLOCK) != -1,
              fcntl(writeFD, F_SETNOSIGPIPE, 1) != -1 else { throw NativeHostError.disconnected }
        process.executableURL = executable
        process.arguments = ["--home", home.path, "--stdio"]
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        try configureEnvironment(process)
        process.standardInput = toHost
        process.standardOutput = fromHost
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch {
            throw NativeHostError(code: "launch_failed",
                message: "The bundled workspace helper could not start. Check the installation and try again.")
        }
        child = process
        input = toHost.fileHandleForWriting
        output = fromHost.fileHandleForReading
        let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: io)
        source.setEventHandler { [weak self] in self?.readFrames() }
        reader = source
        source.resume()
    }

    private func configureEnvironment(_ process: Process) throws {
        #if DEBUG
        if let profile = fixtureProfile {
            let paths = try Self.fixturePaths(home: home, profile: profile)
            guard home.path == paths.workspace.path, profile.path == paths.user.path else {
                throw NativeHostError.invalidFrame
            }
            process.arguments?.append("--require-library-fixture")
            process.environment = ["HOME": profile.path, "TMPDIR": profile.path, "LANG": "en_US.UTF-8",
                                   "MULTPLX_LIBRARY_FIXTURE_HOME": profile.path]
            return
        }
        #endif
        process.environment = DiscoveryProfiles.hostEnvironment()
        #if MULTPLX_UI_TESTS
        process.environment?["MULTPLX_LIBRARY_FIXTURE_HOME"] = NativeUITestHome.libraryProfile(for: home)
        #endif
    }

    private func flush() {
        guard let fd = input?.fileDescriptor else { return }
        while !outgoing.isEmpty {
            let n = outgoing[0].data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                buffered -= n
                outgoing[0].started = true
                outgoing[0].data.removeFirst(n)
                if outgoing[0].data.isEmpty { outgoing.removeFirst() }
                continue
            }
            if n == -1, errno == EINTR { continue }
            if n == -1, errno == EAGAIN {
                if writer == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: io)
                    source.setEventHandler { [weak self] in self?.flush() }
                    writer = source
                    source.resume()
                }
                return
            }
            disconnect(.disconnected)
            return
        }
        writer?.cancel()
        writer = nil
    }

    private func readFrames() {
        guard let fd = output?.fileDescriptor else { return }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        // Bound each pass so a continuous event stream cannot starve Stop.
        for _ in 0..<16 {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n == -1, errno == EINTR { continue }
            if n == -1, errno == EAGAIN { return }
            guard n > 0 else {
                // EOF and the termination handler can arrive in either order.
                // Drain complete frames first, then allow bounded time for status.
                ending = true
                reader?.cancel()
                let truncated = !incoming.isEmpty
                io.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                    guard let self, self.ending else { return }
                    let failure: NativeHostError
                    if truncated { failure = .invalidFrame }
                    else if let child = self.child, !child.isRunning {
                        failure = .exited(child.terminationStatus, signalled: child.terminationReason == .uncaughtSignal)
                    } else { failure = .disconnected }
                    self.disconnect(failure)
                }
                return
            }
            incoming.append(contentsOf: buffer.prefix(n))
            while let newline = incoming.firstIndex(of: 10) {
                let bytes = incoming[..<newline]
                incoming.removeSubrange(...newline)
                guard let frame = try? NativeFrame.decode(bytes) else { disconnect(.invalidFrame); return }
                if frame.type == "event" {
                    guard frame.id == nil, let owner = frame.ownerID, !owner.isEmpty, let cursor = frame.cursor
                    else { disconnect(.invalidFrame); return }
                    observe?(.changed(owner: owner, cursor: cursor))
                } else if let id = frame.id, expired.remove(id) != nil {
                    continue
                } else if let id = frame.id, let handler = pending.removeValue(forKey: id) {
                    handler.continuation.resume(returning: bytes)
                } else {
                    disconnect(.invalidFrame)
                    return
                }
            }
            guard incoming.count <= NativeFrame.byteLimit else { disconnect(.tooLarge); return }
        }
    }

    private func disconnect(_ error: NativeHostError) {
        reader?.cancel()
        writer?.cancel()
        reader = nil
        writer = nil
        try? input?.close()
        try? output?.close()
        input = nil
        output = nil
        incoming.removeAll()
        let unsent = Set(outgoing.filter { !$0.started }.map(\.id))
        outgoing.removeAll()
        buffered = 0
        expired.removeAll()
        ending = false
        observe?(.disconnected(error))
        observe = nil
        for (id, handler) in pending {
            handler.continuation.resume(throwing: unsent.contains(id) ? NativeHostError.notSent : error)
        }
        pending.removeAll()
    }

    func waitForShutdown() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        repeat {
            let stopped: Bool = try await withCheckedThrowingContinuation { continuation in
                io.async { [self] in
                    if let child, !child.isRunning, reader == nil {
                        guard child.terminationReason == .exit, child.terminationStatus == 0 else {
                            continuation.resume(throwing: NativeHostError.exited(
                                child.terminationStatus, signalled: child.terminationReason == .uncaughtSignal))
                            return
                        }
                        continuation.resume(returning: true)
                    } else {
                        continuation.resume(returning: false)
                    }
                }
            }
            if stopped { return }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw NativeHostError.timedOut
    }

    deinit {
        reader?.cancel()
        writer?.cancel()
        try? input?.close()
        try? output?.close()
    }
}
