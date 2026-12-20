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
    @ObservationIgnored private var bindingsOwner: String?
    @ObservationIgnored private var pendingConnection: ConnectionCheck?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var observers: [(NativeHostSnapshot) -> Void] = []
    @ObservationIgnored private let transport: any NativeHostTransport
    @ObservationIgnored private var eventListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    @ObservationIgnored private var scopedEvents: [NativeTarget: NativeEventFeed] = [:]
    @ObservationIgnored private(set) lazy var events = NativeEventFeed(host: self)

    func events(for target: NativeTarget) -> NativeEventFeed {
        if let feed = scopedEvents[target] { return feed }
        // The modal owns the lifetime of its subscription. Do not accumulate
        // entire conversations when opening many agents in sequence.
        scopedEvents = scopedEvents.filter { $0.value.following }
        let feed = NativeEventFeed(host: self, target: target)
        scopedEvents[target] = feed
        return feed
    }

    func eventChanges(_ token: UUID) -> AsyncStream<Void> {
        let (changes, listener) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        eventListeners[token] = listener
        listener.yield(())
        return changes
    }

    func stopEventChanges(_ token: UUID) {
        eventListeners.removeValue(forKey: token)?.finish()
    }

    private func signalEventFeeds() {
        for listener in eventListeners.values { listener.yield(()) }
    }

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
        guard let home = NativeUITestHome.validate(path, temporary: temporary) else {
            preconditionFailure("Expected a private, disposable XCTest workspace")
        }
        return home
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
                  snapshot.permitsIdleTransition else {
                throw problem ?? NativeHostError(code: "work_pending",
                    message: "Finish setup, active work and open questions, then refresh before switching modes.")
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

    /// The last accepted projection remains displayable while a newer cursor
    /// is in flight. This is a presentation hint only, never permission to act.
    var hasLiveSnapshot: Bool {
        guard let snapshot, connected, !draining, !revalidating, problem == nil,
              !snapshot.readOnly, snapshot.main != nil else { return false }
        return snapshot.service == "foreground" || snapshot.service == "background"
    }

    var isReady: Bool {
        guard hasLiveSnapshot, let snapshot else { return false }
        return snapshot.cursor >= expectedCursor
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
        try validateConnection(current)
        let changed = !connected || revalidating || snapshot?.ownerID != current.ownerID
            || snapshot?.cursor != current.cursor
        self.snapshot = current
        revalidating = false
        problem = nil
        connected = true
        for observer in observers { observer(current) }
        if changed { signalEventFeeds() }
        if let target = ExtensionSettings.current(self), target.ownerID != bindingsOwner {
            bindingsOwner = target.ownerID
            Task { await LibraryBindings.shared.restore(host: self, target: target) }
        }
        if let cache { Task { await cache.save(current) } }
    }

    private struct ConnectionCheck {
        let id, provider, homeID: String
        let source: ProviderSignIn
        let account: String?
        let explicitSource: Bool
    }

    /// A connect receipt only starts a probe. Hold its reviewed source and
    /// prior account until a terminal snapshot, including across pipe resets.
    func connect(_ provider: NativeProviderInfo, target: NativeTarget, source: ProviderSignIn,
                 priorAccount: String?, id: String, inheritPersonalInstructions: Bool = false,
                 approveCodexHooks: Bool = false, approveCodexWorkspace: Bool = false,
                 retryPrivateLogin: Bool = false) async throws -> NativeReceipt {
        struct Payload: Encodable, Sendable {
            let target: NativeTarget
            let provider: String
            let authSource: String?
            let inheritPersonalInstructions: Bool?
            let approveCodexHooks: Bool?
            let approveCodexWorkspace: Bool?
            let retryPrivateLogin: Bool?
        }
        guard isReady, snapshot?.main?.target == target,
              snapshot?.providers.first(where: { $0.id == provider.id }) == provider,
              pendingConnection == nil, provider.allows(source),
              !retryPrivateLogin || (provider.canSwitchClaudeAccount && source == .workspace && priorAccount == nil)
        else { throw NativeHostError.stale }
        pendingConnection = ConnectionCheck(id: id, provider: provider.id, homeID: target.homeID, source: source,
                                            account: priorAccount, explicitSource: provider.explicitSource)
        let inherit = provider.id == "codex" && provider.explicitSource && inheritPersonalInstructions
        let payload = Payload(target: target, provider: provider.id,
                              authSource: provider.explicitSource ? source.rawValue : nil,
                              inheritPersonalInstructions: inherit ? true : nil,
                              approveCodexHooks: inherit && approveCodexHooks ? true : nil,
                              approveCodexWorkspace: inherit && approveCodexWorkspace && source == .cli ? true : nil,
                              retryPrivateLogin: retryPrivateLogin ? true : nil)
        do {
            let receipt: NativeReceipt = try await request("connect", payload, id: id)
            if let problem { throw problem }
            return receipt
        } catch {
            if isReady && pendingConnection?.id == id { pendingConnection = nil }
            throw error
        }
    }

    private func validateConnection(_ current: NativeHostSnapshot) throws {
        guard let check = pendingConnection, check.homeID == current.homeID,
              let value = current.providers.first(where: { $0.id == check.provider }) else { return }
        switch value.state {
        case "connected":
            guard value.accountSource == check.source,
                  !check.explicitSource || value.authSource != nil,
                  value.allows(check.source),
                  check.account == nil || check.account == value.account else {
                throw NativeHostError(code: "account_changed",
                                      message: "The account or sign-in method changed. Check the workspace before continuing.")
            }
            pendingConnection = nil
        case "signed_out", "failed", "installed": pendingConnection = nil
        default: break
        }
    }

    func request<Payload: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ operation: String, _ payload: Payload, id: String = UUID().uuidString
    ) async throws -> Reply {
        try Task.checkCancellation()
        let data = try NativeRequest(id: id, operation: operation, payload: payload).bytes()
        let readType: String? = switch operation {
        case "read_events": "events"
        case "read_evidence", "read_work": "artifact"
        case "read_changes": "changes"
        case "read_performance": "performance"
        case "read_dependencies": "dependencies"
        case "read_decisions": "decisions"
        default: nil
        }
        let reading = readType != nil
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
        let session = generation
        do {
            (frame, response) = try await exchange(data, id: id)
        } catch {
            guard generation == session else { throw NativeHostError.disconnected }
            if shutdown { draining = false }
            // A dismissed read may be cancelled before it reaches the pipe.
            if !(reading && error is CancellationError) { invalidate(error) }
            throw error
        }
        if frame.type == "error", let code = frame.code, let message = frame.message {
            if shutdown { draining = false }
            if code == "stale_target" || (shutdown && code == "invalid_state") { await refresh() }
            throw NativeHostError(code: code, message: message, retryable: frame.retryable ?? false)
        }
        let settingsRead = ["settings", "update"].contains(operation) && frame.type == "settings"
        let expectedType = readType ?? "receipt"
        guard settingsRead || frame.type == expectedType,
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
        signalEventFeeds()
    }
}
