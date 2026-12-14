import Foundation
import Observation
#if canImport(HostBridge)
import HostBridge
#endif

@MainActor
@Observable final class NativeHostStore {
    let home: URL
    private(set) var snapshot: NativeHostSnapshot?
    private(set) var problem: NativeHostError?
    private(set) var draining = false
    private var expectedCursor: UInt64 = 0
    private var connected = false
    private var revalidating = false
    private let cache: NativeHostCache?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var observers: [(NativeHostSnapshot) -> Void] = []
    @ObservationIgnored private let transport: any NativeHostTransport

    #if canImport(HostBridge)
    let background: BackgroundHost
    #endif

    nonisolated static var defaultHome: URL {
        let manager = FileManager.default
        #if MULTPLX_UI_TESTS
        let temporary = manager.temporaryDirectory.resolvingSymlinksInPath()
        guard let path = ProcessInfo.processInfo.environment["MX_UI_TEST_HOME"] else {
            return temporary.appending(path: "mx-ui-" + UUID().uuidString + "/Workspace")
        }
        let directory = URL(filePath: path).resolvingSymlinksInPath()
        let parent = directory.deletingLastPathComponent().lastPathComponent
        precondition(directory.path.hasPrefix(temporary.path + "/") && directory.lastPathComponent == "Workspace"
            && parent.hasPrefix("mx-ui-") && UUID(uuidString: String(parent.dropFirst(6))) != nil)
        return directory
        #else
        let folder = Bundle.main.bundleIdentifier == "com.kashyaptan.multplx.dev"
            ? "Multplx Development/Workspace" : "Multplx/Workspace"
        return manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: folder, directoryHint: .isDirectory).resolvingSymlinksInPath()
        #endif
    }

    init(home: URL = defaultHome, transport: (any NativeHostTransport)? = nil, cache: NativeHostCache? = nil) {
        let canonical = home.resolvingSymlinksInPath()
        self.home = canonical
        self.cache = cache ?? (transport == nil ? NativeHostCache(home: canonical) : nil)
        #if canImport(HostBridge)
        let bridge = BackgroundHost()
        self.background = bridge
        self.transport = transport ?? NativeHostConnection(home: canonical, background: bridge)
        #else
        // Standalone transport tests supply the built helper explicitly.
        self.transport = transport ?? NativeHostPipe(home: canonical, executable: Bundle.main.bundleURL
            .appending(path: "Contents/MacOS/multplx-host"))
        #endif
    }

    private struct Shutdown: Codable, Sendable {
        let target: NativeTarget
        let cursor: UInt64
    }

    // Only the exact set of attempts the user reviewed may be drained. The
    // host repeats this check before committing, including changes in transit.
    @discardableResult
    func stopForQuit(target: NativeTarget, cursor: UInt64, id: String = UUID().uuidString,
                     forUpdate: Bool = false) async throws -> NativeReceipt {
        let receipt: NativeReceipt = try await request(forUpdate ? "quit_for_update" : "quit_confirmed",
                                                       Shutdown(target: target, cursor: cursor), id: id)
        do {
            guard receipt.status == "saved" else {
                throw NativeHostError(code: receipt.status, message: receipt.message)
            }
            #if canImport(HostBridge)
            try await (transport as? NativeHostConnection)?.waitForShutdown()
            #endif
            try await (transport as? NativeHostPipe)?.waitForShutdown()
            connected = false
            expectedCursor = 0
            generation = UUID()
            return receipt
        } catch {
            draining = false
            invalidate(error)
            throw error
        }
    }

    #if canImport(HostBridge)
    func switchBackground(_ enable: Bool) async throws {
        let status = background.status
        guard !draining, enable ? status.canEnable : status.canDisable else {
            throw NativeHostError(code: "background_unavailable", message: status.message)
        }
        if enable || status.allowsConnection {
            await refresh()
            guard isReady, let snapshot, let main = snapshot.main,
                  snapshot.affectedAttempts.isEmpty, snapshot.questions.isEmpty else {
                throw problem ?? NativeHostError(code: "work_pending",
                    message: "Finish active attempts, queued work and open questions before switching modes.")
            }
            try await stopForQuit(target: main.target, cursor: snapshot.cursor)
        }
        draining = true
        do {
            if enable { try await background.enable() }
            else { try await background.disable() }
        } catch {
            draining = false
            let reason = NativeHostError(code: "background_unavailable", message: error.localizedDescription)
            invalidate(reason)
            throw reason
        }
        draining = false
        connected = false
        await refresh()
        if let problem { throw problem }
    }
    #endif

    var isReady: Bool {
        guard let snapshot, connected, !draining, !revalidating, problem == nil,
              snapshot.cursor >= expectedCursor, !snapshot.readOnly, snapshot.main != nil else { return false }
        return snapshot.service == "foreground" || snapshot.service == "background"
    }

    func addObserver(_ observer: @escaping (NativeHostSnapshot) -> Void) {
        observers.append(observer)
        if let snapshot { observer(snapshot) }
    }

    func revalidateAfterWake() async {
        guard connected, !draining else { return }
        revalidating = true
        await refresh()
    }

    func refresh() async {
        guard !draining else { return }
        if let refreshing { return await refreshing.value }
        let task = Task {
            defer { refreshing = nil }
            do {
                repeat {
                    let floor = expectedCursor
                    try await readProjection()
                    guard snapshot?.cursor ?? 0 >= floor else { throw NativeHostError.stale }
                } while connected && (snapshot?.cursor ?? 0) < expectedCursor
            } catch {
                invalidate(error)
                if snapshot == nil, let offline = await cache?.load() {
                    snapshot = offline
                    for observer in observers { observer(offline) }
                }
            }
        }
        refreshing = task
        await task.value
    }

    private func readProjection() async throws {
        let id = UUID().uuidString
        let data = try NativeRequest(id: id, operation: connected ? "snapshot" : "hello", payload: NativeEmpty()).bytes()
        let (frame, _) = try await exchange(data, id: id)
        if frame.type == "error", let code = frame.code, let message = frame.message {
            throw NativeHostError(code: code, message: message, retryable: frame.retryable ?? false)
        }
        guard frame.type == "snapshot", let current = frame.snapshot else { throw NativeHostError.invalidFrame }
        try current.validate()
        if let snapshot, snapshot.service != "recovery" {
            guard current.homeID == snapshot.homeID,
                  !connected || current.ownerID == snapshot.ownerID,
                  current.ownerID != snapshot.ownerID || current.cursor >= snapshot.cursor else {
                throw NativeHostError.stale
            }
        }
        self.snapshot = current
        revalidating = false
        problem = nil
        connected = true
        for observer in observers { observer(current) }
        if let cache { Task { await cache.save(current) } }
    }

    func request<Payload: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ operation: String, _ payload: Payload, id: String = UUID().uuidString
    ) async throws -> Reply {
        try Task.checkCancellation()
        let data = try NativeRequest(id: id, operation: operation, payload: payload).bytes()
        let reading = operation == "read_evidence" || operation == "read_work"
        guard let current = snapshot, isReady || (reading && connected && problem == nil),
              let target = try? JSONDecoder().decode(NativeTargetPayload.self, from: data).target,
              target.ownerID == current.ownerID,
              let agent = current.agents.first(where: { $0.target == target }),
              reading || (operation == "open" && agent.archived) || (!agent.archived && Self.allowedStates.contains(agent.state)) else {
            throw problem ?? NativeHostError.stale
        }
        let shutdown = operation == "quit_confirmed" || operation == "quit_for_update"
        guard operation != "quit", !draining else { throw NativeHostError.stale }
        if shutdown {
            guard current.main?.target == target,
                  let binding = try? JSONDecoder().decode(Shutdown.self, from: data),
                  binding.cursor == current.cursor else { throw NativeHostError.stale }
            draining = true
        }
        let frame: NativeFrame
        let response: Data
        do {
            (frame, response) = try await exchange(data, id: id)
        } catch {
            if shutdown { draining = false }
            invalidate(error)
            throw error
        }
        if frame.type == "error", let code = frame.code, let message = frame.message {
            if shutdown { draining = false }
            if code == "stale_target" || (shutdown && code == "invalid_state") { await refresh() }
            throw NativeHostError(code: code, message: message, retryable: frame.retryable ?? false)
        }
        let settingsRead = ["settings", "update"].contains(operation) && frame.type == "settings"
        guard settingsRead || frame.type == (reading ? "artifact" : "receipt"),
              frame.type != "receipt" || frame.cursor != nil,
              let value = try? JSONDecoder().decode(Reply.self, from: response) else {
            if shutdown { draining = false }
            invalidate(NativeHostError.invalidFrame)
            throw NativeHostError.invalidFrame
        }
        if !reading, !settingsRead, !draining {
            expectedCursor = max(expectedCursor, frame.cursor ?? 0)
            await refresh()
        }
        return value
    }

    private static let allowedStates: Set<String> = [
        "idle", "starting", "busy", "stopping", "blocked", "interrupted", "uncertain", "failed",
        "completed", "cancelled", "unavailable", "queued", "waiting"
    ]

    private func exchange(_ data: Data, id: String) async throws -> (NativeFrame, Data) {
        let nonce = generation
        let reply = try await transport.exchange(data, id: id) { [weak self] change in
            Task { @MainActor [weak self] in
                guard let self, self.generation == nonce, !self.draining else { return }
                switch change {
                case .changed(let owner, let cursor):
                    guard let snapshot = self.snapshot, snapshot.ownerID == owner else { return }
                    guard cursor > snapshot.cursor else { return }
                    self.expectedCursor = max(self.expectedCursor, cursor)
                    await self.refresh()
                case .disconnected(let error):
                    self.invalidate(error)
                }
            }
        }
        guard nonce == generation else { throw NativeHostError.disconnected }
        let frame = try NativeFrame.decode(reply)
        guard frame.id == id else { throw NativeHostError.invalidFrame }
        if frame.type == "error", frame.code == nil || frame.message == nil { throw NativeHostError.invalidFrame }
        return (frame, reply)
    }

    private func invalidate(_ error: Error) {
        generation = UUID()
        connected = false
        expectedCursor = 0
        problem = error as? NativeHostError ?? .disconnected
    }
}
