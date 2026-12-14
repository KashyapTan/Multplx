import Foundation
import Observation

@MainActor
@Observable final class NativeHostStore {
    let home: URL
    private(set) var snapshot: NativeHostSnapshot?
    private(set) var problem: NativeHostError?
    private(set) var draining = false
    private var expectedCursor: UInt64 = 0
    private var connected = false
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var observers: [(NativeHostSnapshot) -> Void] = []
    @ObservationIgnored private let transport: any NativeHostTransport

    static var defaultHome: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Multplx/Workspace", directoryHint: .isDirectory).resolvingSymlinksInPath()
    }

    init(home: URL = defaultHome, transport: (any NativeHostTransport)? = nil) {
        self.home = home.resolvingSymlinksInPath()
        self.transport = transport ?? NativeHostPipe(home: self.home, executable: Bundle.main.bundleURL
            .appending(path: "Contents/MacOS/multplx-host"))
    }

    var isReady: Bool {
        guard let snapshot, connected, !draining, problem == nil,
              snapshot.cursor >= expectedCursor, !snapshot.readOnly else { return false }
        return snapshot.service == "foreground" || snapshot.service == "background"
    }

    func addObserver(_ observer: @escaping (NativeHostSnapshot) -> Void) {
        observers.append(observer)
        if let snapshot { observer(snapshot) }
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
        if let snapshot {
            guard current.homeID == snapshot.homeID,
                  !connected || current.ownerID == snapshot.ownerID,
                  current.ownerID != snapshot.ownerID || current.cursor >= snapshot.cursor else {
                throw NativeHostError.stale
            }
        }
        self.snapshot = current
        problem = nil
        connected = true
        for observer in observers { observer(current) }
    }

    func request<Payload: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ operation: String, _ payload: Payload, id: String = UUID().uuidString
    ) async throws -> Reply {
        try Task.checkCancellation()
        let data = try NativeRequest(id: id, operation: operation, payload: payload).bytes()
        let reading = operation == "read_evidence"
        guard let current = snapshot, isReady || (reading && connected && problem == nil),
              let target = try? JSONDecoder().decode(NativeTargetPayload.self, from: data).target,
              target.ownerID == current.ownerID,
              let agent = current.agents.first(where: { $0.target == target }),
              reading || (operation == "open" && agent.archived) || (!agent.archived && Self.allowedStates.contains(agent.state)) else {
            throw problem ?? NativeHostError.stale
        }
        if operation == "quit" { draining = true }
        let frame: NativeFrame
        let response: Data
        do {
            (frame, response) = try await exchange(data, id: id)
        } catch {
            draining = false
            invalidate(error)
            throw error
        }
        if frame.type == "error", let code = frame.code, let message = frame.message {
            draining = false
            if code == "stale_target" { await refresh() }
            throw NativeHostError(code: code, message: message, retryable: frame.retryable ?? false)
        }
        let settingsRead = operation == "settings" && frame.type == "settings"
        guard settingsRead || frame.type == (reading ? "artifact" : "receipt"),
              let value = try? JSONDecoder().decode(Reply.self, from: response) else {
            draining = false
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
