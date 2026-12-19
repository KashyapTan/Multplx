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
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var incoming = Data()
    private var outgoing = Data()
    private var observe: (@Sendable (NativeHostChange) -> Void)?
    private struct Pending {
        let token = UUID()
        let continuation: CheckedContinuation<Data, Error>
    }
    private var pending: [String: Pending] = [:]

    init(home: URL, executable: URL, timeout: TimeInterval = 15) {
        self.home = home
        self.executable = executable
        self.timeout = timeout
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            io.async { [self] in
                guard pending.count < 32, pending[id] == nil,
                      outgoing.count + request.count <= 4 * NativeFrame.byteLimit else {
                    continuation.resume(throwing: NativeHostError(code: "overloaded",
                        message: "The workspace is busy. Wait for pending requests to finish."))
                    return
                }
                do {
                    struct Operation: Decodable { let op: String }
                    let operation = try JSONDecoder().decode(Operation.self, from: request).op
                    if reader == nil {
                        guard operation == "hello" else {
                            throw NativeHostError.disconnected
                        }
                        try launch()
                    }
                    self.observe = observe
                    let call = Pending(continuation: continuation)
                    let token = call.token
                    pending[id] = call
                    outgoing.append(request)
                    outgoing.append(10)
                    flush()
                    let delay = hostRequestTimeout(operation, ordinary: timeout)
                    io.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.pending[id]?.token == token else { return }
                        self.disconnect(.timedOut)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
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
        process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                               "TMPDIR": FileManager.default.temporaryDirectory.path, "LANG": "en_US.UTF-8"]
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        // Discovery reads this as data only. Never set the host’s executable search path.
        process.environment?["MULTPLX_DISCOVERY_PATH"] = ProcessInfo.processInfo.environment["PATH"]
        process.environment?["MULTPLX_DISCOVERY_PROFILES"] = DiscoveryProfiles.hints()
        #if MULTPLX_UI_TESTS
        process.environment?["MULTPLX_LIBRARY_FIXTURE_HOME"] = NativeUITestHome.libraryProfile(for: home)
        #endif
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

    private func flush() {
        guard let fd = input?.fileDescriptor else { return }
        while !outgoing.isEmpty {
            let n = outgoing.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n > 0 { outgoing.removeFirst(n); continue }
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
            guard n > 0 else { disconnect(.disconnected); return }
            incoming.append(contentsOf: buffer.prefix(n))
            while let newline = incoming.firstIndex(of: 10) {
                let bytes = incoming[..<newline]
                incoming.removeSubrange(...newline)
                guard let frame = try? NativeFrame.decode(bytes) else { disconnect(.invalidFrame); return }
                if frame.type == "event", let owner = frame.ownerID, let cursor = frame.cursor {
                    observe?(.changed(owner: owner, cursor: cursor))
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
        outgoing.removeAll()
        observe?(.disconnected(error))
        observe = nil
        for handler in pending.values { handler.continuation.resume(throwing: error) }
        pending.removeAll()
    }

    func waitForShutdown() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        repeat {
            let stopped = await withCheckedContinuation { continuation in
                io.async { [self] in continuation.resume(returning: child?.isRunning != true && reader == nil) }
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
