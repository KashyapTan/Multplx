import Foundation
import Observation
#if canImport(HostBridge)
import HostBridge
#endif

@MainActor
@Observable final class NativeHostStore {
    let home: URL
    let toolDiscovery = LibraryDiscovery()
    let pullRequestPages = SessionPullRequestPages()
    let graphVisibility = AgentGraphVisibility()
    @ObservationIgnored private(set) var chatImages = ChatImageLoader() {
        didSet { imageReads.removeAll() }
    }
    @ObservationIgnored private var imageReads = Set<UUID>()
    @ObservationIgnored private var inspectionInvalidated = false
    let compactions = ContextCompactions()
    var pendingAgentActions: [NativeTarget: AgentAction] = [:]
    var pendingTransfers = Set<NativeTarget>()
    var pendingRecoveries = Set<NativeTarget>()

    // The successor can be visible before the receipt has verified it and
    // moved the draft. Only the original or its exact recovery waits.
    func isRecovering(_ target: NativeTarget) -> Bool {
        pendingRecoveries.contains { target == $0 || target.isRecovery(of: $0) }
    }

    func hasPendingAssignmentChange(_ target: NativeTarget) -> Bool {
        pendingAgentActions[target] != nil || pendingTransfers.contains(target) || isRecovering(target)
    }

    let threadCreation = WorkerThreadCreation()
    private(set) var snapshot: NativeHostSnapshot? {
        get {
            guard var state = published else { return nil }
            state.threadPreviews = threadCreation.previews(in: state)
            return state
        }
        set { published = newValue }
    }
    private var published: NativeHostSnapshot? {
        didSet {
            if oldValue?.ownerID != snapshot?.ownerID || oldValue?.workspaceSessionID != snapshot?.workspaceSessionID {
                chatImages = ChatImageLoader()
            }
            // Keep controls which only need liveness off the broad snapshot
            // dependency. Re-evaluate once at publication, not per button.
            let projection: HostControlState
            if let snapshot, snapshot.readOnly {
                projection = .readOnly
            } else if let snapshot, snapshot.main != nil,
                      snapshot.service == "foreground" || snapshot.service == "background" {
                projection = .ready
            } else {
                projection = .unavailable
            }
            if projection != projectionState { projectionState = projection }
            #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
            RenderTrace.event("Snapshot published", value: snapshot?.cursor ?? 0)
            traceReadiness()
            #endif
        }
    }
    private var projectionState: HostControlState = .unavailable
    private(set) var problem: NativeHostError? { didSet { traceReadiness() } }
    private(set) var draining = false { didSet { traceReadiness() } }
    private(set) var connectionState: HostConnectionState = .starting
    private(set) var lastObservation: Date?
    private(set) var diagnostics: [HostDiagnostic] = []
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var missedChecks = 0
    @ObservationIgnored private var probing = false
    @ObservationIgnored private var lastCheck: ContinuousClock.Instant?
    @ObservationIgnored private var pendingChecks: Set<String> = []
    @ObservationIgnored private var verifying: Set<String> = []
    @ObservationIgnored private var wake = UUID()
    @ObservationIgnored private var projectionFailure = UUID()
    @ObservationIgnored private var needsProjection = false
    @ObservationIgnored private var openingCursor: (owner: String, cursor: UInt64)?
    private var expectedCursor: UInt64 = 0 {
        didSet {
            #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
            guard oldValue != expectedCursor else { return }
            RenderTrace.event("Expected cursor", value: expectedCursor)
            traceReadiness()
            #endif
        }
    }
    private var connected = false { didSet { traceReadiness() } }
    private var revalidating = false { didSet { traceReadiness() } }
    private let cache: NativeHostCache?
    var connectionGeneration: UUID { generation }
    var wakeGeneration: UUID { wake }
    var widgetActivation: UUID { wakeGeneration }
    @ObservationIgnored private(set) var hasWidgetMounts = false
    @ObservationIgnored private var generation = UUID() {
        didSet { chatImages = ChatImageLoader() }
    }
    @ObservationIgnored private var conversationRecovery = ConversationRecovery()
    @ObservationIgnored private var bindingsOwner: String?
    @ObservationIgnored private var pendingConnection: ConnectionCheck?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var catchUp: Task<Void, Never>?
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
            return NativeUITestHome.unboundHome(in: temporary)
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

    deinit {
        monitor?.cancel()
        catchUp?.cancel()
        retry?.cancel()
    }

    private struct Shutdown: Codable, Sendable {
        let target: NativeTarget
        let cursor: UInt64
    }

    // A widget or settings save can advance the cursor while the app is
    // closing. Refresh only a positively idle foreground workspace before
    // the single stop. A reviewed list of active attempts stays pinned.
    func stopForUserQuit(_ reviewed: NativeHostSnapshot) async throws {
        guard let target = reviewed.main?.target else { throw NativeHostError.stale }
        var cursor = reviewed.cursor
        if reviewed.service == "foreground", !reviewed.readOnly, reviewed.permitsIdleTransition {
            let connection = generation
            let activation = wake
            await refresh()
            guard !Task.isCancelled, connection == generation, activation == wake,
                  isReady, let latest = snapshot, latest.cursor >= cursor,
                  latest.main?.target == target, latest.workspaceSessionID == reviewed.workspaceSessionID,
                  latest.service == reviewed.service, !latest.readOnly, latest.permitsIdleTransition
            else { throw NativeHostError.stale }
            cursor = latest.cursor
        }
        try await stopForQuit(target: target, cursor: cursor)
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
            finishSession()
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
        finishSession()
        do {
            if enable { try await background.enable() }
            else {
                try await background.disable()
                await (transport as? NativeHostConnection)?.backgroundDisabled()
            }
        } catch {
            draining = false
            let reason = NativeHostError(code: "background_unavailable", message: error.localizedDescription)
            invalidate(reason)
            throw reason
        }
        draining = false
        connectionState = .starting
        await refresh()
        if let problem { throw problem }
    }
    #endif

    /// The last accepted projection remains displayable while a newer cursor
    /// is in flight. Only an exact live turn can be stopped during cursor lag.
    var hasLiveSnapshot: Bool { displayState.isEnabled }

    private var displayState: HostControlState {
        guard connected else { return .disconnected }
        guard !draining, !revalidating, problem == nil else { return .unavailable }
        return projectionState
    }

    var isReady: Bool {
        guard hasLiveSnapshot, let snapshot else { return false }
        return snapshot.cursor >= expectedCursor
    }

    /// Prefer hasLiveSnapshot for views that don't show a synchronization
    /// indicator. Only those needing the distinction need to observe the cursor.
    func controlState(available: Bool = true, readOnly: Bool = false,
                      busy: Bool = false, pending: Bool = false) -> HostControlState {
        let state = displayState
        guard state == .ready else { return state }
        let phase: HostControlState = isReady ? .ready : .synchronizing
        return phase.applying(available: available, readOnly: readOnly, busy: busy, pending: pending)
    }

    /// A click may briefly wait for the already scheduled projection. Never
    /// replay a write or follow a new target. The caller must also re-check
    /// domain permissions and reviewed data after the wait.
    func readySnapshot(for target: NativeTarget, until deadline: ContinuousClock.Instant? = nil) async -> NativeHostSnapshot? {
        guard !Task.isCancelled, hasLiveSnapshot, let reviewed = snapshot,
              target.ownerID == reviewed.ownerID,
              reviewed.hasEditor(target) else { return nil }
        let session = generation
        let activation = wake
        if !isReady {
            guard await waitForProjection(until: deadline) else { return nil }
        }
        guard !Task.isCancelled, session == generation, activation == wake,
              isReady, let current = snapshot, current.homeID == reviewed.homeID,
              current.main?.id == reviewed.main?.id,
              current.hasEditor(target) else { return nil }
        return current
    }

    /// Every cursor advance schedules a host read. Share its publication
    /// signal instead of polling or launching one more read for every click.
    /// A slow transport must not keep an old user intent alive indefinitely.
    private func waitForProjection(until deadline: ContinuousClock.Instant?) async -> Bool {
        let limit = ContinuousClock.now.advanced(by: .milliseconds(1250))
        let end = min(deadline ?? limit, limit)
        guard end > .now else { return false }
        let token = UUID()
        let changes = eventChanges(token)
        let failure = projectionFailure
        let timeout = Task {
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            stopEventChanges(token)
        }
        defer {
            timeout.cancel()
            stopEventChanges(token)
        }
        for await _ in changes {
            guard failure == projectionFailure, hasLiveSnapshot, !Task.isCancelled else { return false }
            if isReady { return true }
        }
        return false
    }

    #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
    @ObservationIgnored private var tracedReady: Bool?
    #endif
    private func traceReadiness() {
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        guard RenderTrace.active, tracedReady != isReady else { return }
        tracedReady = isReady
        RenderTrace.event("Readiness", value: isReady ? 1 : 0)
        #endif
    }

    func recoveredTarget(for original: NativeTarget) -> NativeTarget? {
        guard hasLiveSnapshot, let snapshot else { return nil }
        return conversationRecovery.target(for: original, in: snapshot)
    }

    func addObserver(_ observer: @escaping (NativeHostSnapshot) -> Void) {
        observers.append(observer)
        if let snapshot { observer(snapshot) }
    }

    func revalidateAfterWake() async {
        guard !draining else { return }
        guard connected else {
            if connectionState == .unavailable || problem?.code == "background_unavailable" { await refresh() }
            return
        }
        wake = UUID()
        needsProjection = true
        revalidating = true
        await releaseWidgetViewer()
        await refresh()
    }

    // Both capabilities are released by the same viewer-scoped wake and Quit operation.
    func noteSecretClaim() { hasWidgetMounts = true }
    func noteWidgetMount() { hasWidgetMounts = true }

    /// Release only a token owned by this viewer. A pending projection or
    /// a new chat turn must not retain an invisible renderer’s subscription.
    func releaseWidgetMount(_ token: String) async throws {
        struct Release: Encodable { let token: String }
        guard connected, !draining else { throw NativeHostError.disconnected }
        let id = UUID().uuidString
        let bytes = try NativeRequest(id: id, operation: "release_widget_mount", payload: Release(token: token)).bytes()
        let (frame, _) = try await exchange(bytes, id: id)
        if frame.type == "error", let code = frame.code {
            throw NativeHostError(code: code, message: "Couldn’t release the widget.")
        }
        guard frame.type == "settings" else { throw NativeHostError.invalidFrame }
    }

    /// During wake or Quit there is no ready target. Only discard the
    /// authenticated viewer’s own capabilities, never replay an operation.
    func releaseWidgetViewer() async {
        guard hasWidgetMounts, connected, !draining else { return }
        hasWidgetMounts = false
        let id = UUID().uuidString
        do {
            let data = try NativeRequest(id: id, operation: "release_widget_viewer", payload: NativeEmpty()).bytes()
            let (frame, _) = try await exchange(data, id: id)
            if frame.type != "settings" { hasWidgetMounts = true }
        } catch {
            hasWidgetMounts = true
            // The service also reaps this viewer on XPC invalidation. Keep
            // the release pending for the next wake or termination.
        }
    }

    func refresh() async {
        await refresh(through: expectedCursor)
    }

    /// A read already in flight can predate an external CLI change. Join
    /// that read, then require one projection started after this signal.
    func refreshAfterProviderChange() async {
        needsProjection = true
        await refresh()
    }

    // A caller may join an older read, then need one that started after its
    // receipt or wake. Never extend its wait to cover subsequent worker events.
    private func refresh(through floor: UInt64) async {
        guard !draining else { return }
        let nonce = generation
        await oneProjection()
        guard generation == nonce, connected, !draining, retry == nil,
              (snapshot?.cursor ?? 0) < floor || needsProjection else { return }
        await oneProjection()
    }

    private func oneProjection() async {
        // Secondary refreshes must respect the same startup gate as Retry.
        guard HomebrewUpdateHandoff.startup.pending == nil else { return }
        if let refreshing { return await refreshing.value }
        catchUp?.cancel()
        catchUp = nil
        let task = Task {
            defer {
                refreshing = nil
                scheduleInspectionRefresh()
            }
            guard !draining else { return }
            let nonce = generation
            do {
                needsProjection = false
                verifying.formUnion(pendingChecks)
                pendingChecks.removeAll()
                let before = wake
                try await readProjection(floor: expectedCursor)
                if before == wake { verifying.removeAll() }
                if !draining, connected, (snapshot?.cursor ?? 0) < expectedCursor || needsProjection {
                    scheduleCatchUp()
                }
            } catch {
                guard !draining else { return }
                if nonce == generation { projectionFailed(error) }
                if snapshot == nil, let offline = await cache?.load(), !draining, snapshot == nil {
                    snapshot = offline
                    for observer in observers { observer(offline) }
                }
            }
        }
        refreshing = task
        await task.value
    }

    private func scheduleCatchUp() {
        guard catchUp == nil else { return }
        let nonce = generation
        catchUp = Task { [weak self] in
            // Coalesce a burst while still leaving the actor available for
            // reads and the next explicit request. isReady retains its fence.
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
            guard let self, !Task.isCancelled, generation == nonce, !draining else { return }
            catchUp = nil
            // The next queued thumbnail may have started during coalescing.
            // Never delay cursor catch-up, wake verification or lost receipts.
            if inspectionInvalidated, !imageReads.isEmpty, !needsProjection,
               let snapshot, snapshot.cursor >= expectedCursor { return }
            await oneProjection()
        }
    }

    private func readProjection(floor: UInt64) async throws {
        let requestedAfterWake = wake
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        if connected, let delay = RenderTrace.snapshotDelayMS {
            let session = generation
            RenderTrace.event("Snapshot delay ms", value: UInt64(delay))
            try await Task.sleep(for: .milliseconds(delay))
            guard generation == session, !draining, requestedAfterWake == wake else { return }
        }
        #endif
        let id = UUID().uuidString
        let data = try NativeRequest(id: id, operation: connected ? "snapshot" : "hello", payload: NativeEmpty()).bytes()
        inspectionInvalidated = false
        let (frame, _) = try await exchange(data, id: id)
        if frame.type == "error", let code = frame.code, let message = frame.message {
            throw NativeHostError(code: code, message: message, retryable: frame.retryable ?? false)
        }
        guard frame.type == "snapshot", let current = frame.snapshot else { throw NativeHostError.invalidFrame }
        try current.validate()
        guard !draining, wake == requestedAfterWake else { return }
        guard current.cursor >= floor else { throw NativeHostError.stale }
        if let snapshot {
            guard current.homeID == snapshot.homeID else {
                throw NativeHostError(code: "workspace_changed",
                    message: "A different workspace answered. Check the active installation before reconnecting.")
            }
            guard !connected || current.ownerID == snapshot.ownerID,
                  current.cursor >= snapshot.cursor else {
                throw NativeHostError.stale
            }
        }
        try validateConnection(current)
        // The first event can overtake a hello on the hop to the main actor.
        // Only an event from the owner confirmed by the reply counts.
        if let openingCursor, openingCursor.owner == current.ownerID {
            if openingCursor.cursor == current.cursor { inspectionInvalidated = true }
            if openingCursor.cursor > current.cursor { expectedCursor = max(expectedCursor, openingCursor.cursor) }
        }
        openingCursor = nil
        let restored = !connected || revalidating || problem != nil
        let changed = restored || snapshot?.ownerID != current.ownerID || snapshot?.cursor != current.cursor
        let publish = restored || !verifying.isEmpty || snapshot?.sameContent(as: current) != true
        if publish {
            conversationRecovery.observe(current, replacing: snapshot)
            compactions.reconcile(current, verified: verifying)
            self.snapshot = current
        }
        lastObservation = Date(timeIntervalSince1970: Double(current.observedAtMs) / 1000)
        if revalidating { revalidating = false }
        if problem != nil { problem = nil }
        if !connected { connected = true }
        if connectionState != .connected { connectionState = .connected }
        failures = 0
        missedChecks = 0
        lastCheck = .now
        retry?.cancel()
        retry = nil
        pullRequestPages.reconcile(current, host: self)
        if publish { for observer in observers { observer(current) } }
        if changed { signalEventFeeds() }
        if let target = ExtensionSettings.current(self), target.ownerID != bindingsOwner {
            bindingsOwner = target.ownerID
            Task { await LibraryBindings.shared.restore(host: self, target: target) }
        }
        if publish, let cache { Task { await cache.save(current) } }
    }

    private struct ConnectionCheck {
        let id, provider, homeID: String
        let account: String?
    }

    /// A connect receipt only starts a probe. Hold its reviewed source and
    /// prior account until a terminal snapshot, including across pipe resets.
    func connect(_ provider: NativeProviderInfo, target: NativeTarget, id: String) async throws -> NativeReceipt {
        struct Payload: Encodable, Sendable {
            let target: NativeTarget
            let provider: String
            let authSource = "cli"
            let expectedAccount, migrateFrom: String?
            let inheritPersonalInstructions, approveCodexHooks, approveCodexWorkspace: Bool?
        }
        guard isReady, snapshot?.main?.target == target,
              snapshot?.providers.first(where: { $0.id == provider.id }) == provider,
              pendingConnection == nil, provider.canPreview,
              provider.preview?.account.isEmpty != true,
              provider.preview != nil || provider.state == "signed_out",
              !provider.needsMigration || provider.preview == nil || provider.preview?.matchesLegacy == true
        else { throw NativeHostError.stale }
        let prior = provider.needsMigration ? provider.account : nil
        let expected = provider.preview?.account
        // Private and CLI IDs use different namespaces. The host verifies
        // migrateFrom against the original identity even on fresh sign-in.
        pendingConnection = ConnectionCheck(id: id, provider: provider.id, homeID: target.homeID, account: expected)
        let codex: Bool? = provider.id == "codex" ? true : nil
        let payload = Payload(target: target, provider: provider.id, expectedAccount: expected, migrateFrom: prior,
                              inheritPersonalInstructions: codex, approveCodexHooks: codex, approveCodexWorkspace: codex)
        do {
            let receipt: NativeReceipt = try await request("connect", payload, id: id)
            if let problem { throw problem }
            return receipt
        } catch {
            if isReady && pendingConnection?.id == id && (error as? NativeHostError)?.code != "timeout" {
                pendingConnection = nil
            }
            throw error
        }
    }

    private func validateConnection(_ current: NativeHostSnapshot) throws {
        guard let check = pendingConnection, check.homeID == current.homeID,
              let value = current.providers.first(where: { $0.id == check.provider }) else { return }
        switch value.state {
        case "connected":
            guard value.accountSource == .cli, value.canUseCLI, value.account?.isEmpty == false,
                  check.account == nil || check.account == value.account else {
                throw NativeHostError(code: "account_changed",
                                      message: "The account or sign-in method changed. Check the workspace before continuing.")
            }
            pendingConnection = nil
        case "signed_out", "failed", "installed", "verification_required", "missing", "changed": pendingConnection = nil
        default: break
        }
    }

    /// Streaming output can overtake every projection. The host checks both
    /// the complete target and the active provider turn in its write transaction.
    /// Never substitute another turn or retry a Stop after a lost response.
    func stopCurrentTurn(_ target: NativeTarget) async throws -> NativeReceipt {
        try await dispatch("stop", NativeTargetPayload(target: target), id: UUID().uuidString,
                           decodeInBackground: false, stopping: target)
    }

    /// Streaming output can also overtake a request to hand off the exact
    /// live turn. The host validates both the source and destination before Stop.
    func handoff(_ request: AgentHandoff.Request, id: String, active: Bool) async throws -> NativeReceipt {
        try await dispatch("handoff", request, id: id, decodeInBackground: false,
                           stopping: active ? request.target : nil)
    }

    func request<Payload: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ operation: String, _ payload: Payload, id: String = UUID().uuidString,
        decodeInBackground: Bool = false
    ) async throws -> Reply {
        try await dispatch(operation, payload, id: id, decodeInBackground: decodeInBackground, stopping: nil)
    }

    /// A snapshot already in flight cannot rule out intake of a lost write.
    /// After a disconnect the next successful hello performs the same check.
    func verifyAfterLoss(_ id: String) {
        guard !verifying.contains(id), pendingChecks.insert(id).inserted else { return }
        needsProjection = true
        if connected { Task { await refresh() } }
    }

    private func dispatch<Payload: Encodable & Sendable, Reply: Decodable & Sendable>(
        _ operation: String, _ payload: Payload, id: String,
        decodeInBackground: Bool, stopping: NativeTarget?
    ) async throws -> Reply {
        try Task.checkCancellation()
        let data = try NativeRequest(id: id, operation: operation, payload: payload).bytes()
        let readType: String? = switch operation {
        case "read_events": "events"
        case "read_chat_image": "chat_image"
        case "read_sent_attachment": "sent_attachment"
        case "read_evidence", "read_work": "artifact"
        case "read_changes": "changes"
        case "read_performance": "performance"
        case "read_session_pull_requests": "settings"
        case "read_dependencies": "dependencies"
        case "read_decisions": "decisions"
        case "prepare_prompt_suggestion", "read_prompt_suggestion", "read_workspace_sessions", "search_workspace", "search_chat_references", "preview_worker_thread": "settings"
        default: nil
        }
        let reading = readType != nil
        guard let current = snapshot,
              let target = try? JSONDecoder().decode(NativeTargetPayload.self, from: data).target,
              target.ownerID == current.ownerID,
              let agent = current.chatAgents.first(where: { $0.target == target }),
              reading || (operation == "open" && agent.archived)
                  || (target.taskID != "main" && ["hide_from_graph", "restore_to_graph"].contains(operation))
                  || Self.allowsWrite(to: agent) else {
            throw problem ?? NativeHostError.stale
        }
        if let stopping {
            guard operation == "stop" || (operation == "handoff" && agent.canHandoff && !agent.handoffPending),
                  target == stopping, hasLiveSnapshot, connectionState == .connected,
                  !agent.archived, agent.state == "busy" || agent.state == "blocked",
                  !target.executionID.isEmpty, target.turnID?.isEmpty == false
            else { throw problem ?? NativeHostError.stale }
        } else if !isReady && !(reading && connected && problem == nil) {
            throw problem ?? NativeHostError.stale
        }
        if pendingChecks.contains(id) || verifying.contains(id) {
            throw NativeHostError.unresolved
        }
        let shutdown = operation == "quit_confirmed" || operation == "quit_for_update"
        guard operation != "quit", !draining else { throw NativeHostError.stale }
        if shutdown {
            guard current.main?.target == target,
                  let binding = try? JSONDecoder().decode(Shutdown.self, from: data),
                  binding.cursor == current.cursor else { throw NativeHostError.stale }
            draining = true
            connectionState = .shuttingDown
            retry?.cancel()
            retry = nil
        }
        let frame: NativeFrame
        let response: Data
        let requestedAt = ContinuousClock.now
        let session = generation
        do {
            let background = readType == "chat_image" || readType == "sent_attachment" || decodeInBackground
            (frame, response) = try await exchange(data, id: id, backgroundFrame: background)
        } catch {
            if (error as? NativeHostError)?.code == "not_sent" {
                if shutdown { draining = false; invalidate(NativeHostError.disconnected) }
                throw NativeHostError.notSent
            }
            guard generation == session else { throw NativeHostError.disconnected }
            if shutdown { draining = false; connectionState = .connected }
            if error is CancellationError { throw error }
            let failure = error as? NativeHostError ?? .disconnected
            if failure == .unresolved || failure.code == "overloaded" { throw failure }
            if failure.operationOnly && !shutdown {
                let policy = operationPolicy(data)
                if !policy.readOnly { verifyAfterLoss(id) }
                throw HostDiagnostic.timeout(policy)
            }
            invalidate(failure)
            throw failure.exitStatus == nil ? failure : NativeHostError.disconnected
        }
        if frame.type == "error", let code = frame.code, let message = frame.message {
            if shutdown { draining = false; connectionState = .connected }
            if operation == "send" || operation == "start_side_chat" {
                // The host may notice CLI drift on a rejected turn before a
                // cursor event. Refresh authority only. Delivery stays with Chat.
                await refreshAfterProviderChange()
            } else if code == "stale_target" || (shutdown && code == "invalid_state") {
                await refresh()
            }
            throw NativeHostError(code: code, message: message, retryable: frame.retryable ?? false)
        }
        let settingsRead = ["settings", "update", "private_https_execute"].contains(operation) && frame.type == "settings"
        let expectedType = readType ?? "receipt"
        let decoded: Reply?
        if decodeInBackground && (settingsRead || reading) {
            decoded = await Task.detached(priority: .userInitiated) {
                try? JSONDecoder().decode(Reply.self, from: response)
            }.value
            guard session == generation else { throw NativeHostError.disconnected }
        } else {
            decoded = try? JSONDecoder().decode(Reply.self, from: response)
        }
        if (settingsRead || (reading && frame.type == expectedType)), decoded == nil {
            let failure = NativeHostError(code: "invalid_payload",
                message: "This view received incompatible data. Check the app version and refresh the view.")
            record(operationPolicy(data), id, failure, stage: "decode", start: requestedAt)
            throw failure
        }
        guard settingsRead || frame.type == expectedType,
              frame.type != "receipt" || frame.cursor != nil, let value = decoded else {
            if shutdown { draining = false }
            invalidate(NativeHostError.invalidFrame)
            throw NativeHostError.invalidFrame
        }
        if !reading, !settingsRead, !draining {
            let receiptCursor = frame.cursor ?? 0
            expectedCursor = max(expectedCursor, receiptCursor)
            await refresh(through: receiptCursor)
        }
        return value
    }

    // Eligibility can change without a cursor advance. Defer this refresh
    // through the current projection and the whole image transfer. A durable
    // cursor advance still follows the normal path immediately.
    func beginImageRead(_ id: UUID) {
        imageReads.insert(id)
    }

    func finishImageRead(_ id: UUID) {
        if imageReads.remove(id) != nil { scheduleInspectionRefresh() }
    }

    private func scheduleInspectionRefresh() {
        guard inspectionInvalidated, connected, !draining, refreshing == nil, imageReads.isEmpty else { return }
        scheduleCatchUp()
    }

    // The viewer may read archived files. Offer a save only when the same
    // current recipient also permits an ordinary write through dispatch.
    func canSaveChatImage(_ item: ChatImageItem) -> Bool {
        guard let current = currentChatImage(item), current.target == item.target, !current.image.saved,
              let agent = snapshot?.chatAgents.first(where: { $0.target == current.target }) else { return false }
        return agent.sideSourceUnavailable != true && Self.allowsWrite(to: agent)
    }

    private static func allowsWrite(to agent: NativeAgent) -> Bool {
        !agent.archived && allowedStates.contains(agent.state)
    }

    private static let allowedStates: Set<String> = [
        "idle", "starting", "busy", "stopping", "blocked", "interrupted", "uncertain", "failed",
        "completed", "cancelled", "unavailable", "queued", "waiting"
    ]

    private func exchange(_ data: Data, id: String, backgroundFrame: Bool = false) async throws -> (NativeFrame, Data) {
        let start = ContinuousClock.now
        do {
            let (frame, response) = try await receive(data, id: id, backgroundFrame: backgroundFrame)
            if frame.type == "error", let code = frame.code {
                record(operationPolicy(data), id, NativeHostError(code: code, message: "", retryable: frame.retryable ?? false),
                       stage: "request", start: start)
            }
            return (frame, response)
        } catch {
            if let failure = error as? NativeHostError {
                record(operationPolicy(data), id, failure, stage: "exchange", start: start)
            }
            throw error
        }
    }

    private func receive(_ data: Data, id: String, backgroundFrame: Bool) async throws -> (NativeFrame, Data) {
        let nonce = generation
        let reply = try await transport.exchange(data, id: id) { [weak self] change in
            Task { @MainActor [weak self] in
                guard let self, self.generation == nonce, !self.draining else { return }
                switch change {
                case .changed(let owner, let cursor):
                    #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
                    RenderTrace.event("Host event", value: cursor)
                    #endif
                    if !self.connected {
                        if self.openingCursor?.owner != owner || cursor > (self.openingCursor?.cursor ?? 0) {
                            self.openingCursor = (owner, cursor)
                        }
                        return
                    }
                    guard let snapshot = self.snapshot, snapshot.ownerID == owner else { return }
                    guard cursor >= snapshot.cursor else { return }
                    if cursor > snapshot.cursor { self.expectedCursor = max(self.expectedCursor, cursor) }
                    // A reader can settle before its overlapping snapshot is published.
                    if cursor == snapshot.cursor || self.refreshing != nil {
                        self.inspectionInvalidated = true
                        self.scheduleInspectionRefresh()
                    } else if self.catchUp == nil {
                        await self.oneProjection()
                    }
                case .disconnected(let error):
                    self.record(HostOperation("event_stream", ordinary: 0), UUID().uuidString, error,
                                stage: "stream", start: .now)
                    self.invalidate(error)
                }
            }
        }
        let frame: NativeFrame
        if backgroundFrame {
            frame = try await Task.detached(priority: .userInitiated) { try NativeFrame.decode(reply) }.value
        } else {
            frame = try NativeFrame.decode(reply)
        }
        guard nonce == generation else { throw NativeHostError.disconnected }
        guard frame.id == id else { throw NativeHostError.invalidFrame }
        if frame.type == "error", frame.code == nil || frame.message == nil { throw NativeHostError.invalidFrame }
        return (frame, reply)
    }

    private func invalidate(_ error: Error) {
        generation = UUID()
        catchUp?.cancel()
        catchUp = nil
        openingCursor = nil
        connected = false
        expectedCursor = 0
        revalidating = false
        problem = error as? NativeHostError ?? .disconnected
        signalEventFeeds()
        scheduleRecovery()
    }
}

// One supervisor per workspace. A probe never launches a process, issues a
// mutation or grants authority. Only a checked hello/snapshot can restore it.
extension NativeHostStore {
    func startSupervision() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard let self else { return }
                await self.checkHealth()
            }
        }
    }

    func becameActive() async {
        guard !draining else { return }
        if connectionState == .unavailable || problem?.code == "background_unavailable" {
            await refresh()
        } else if lastCheck.map({ $0.duration(to: .now) >= .seconds(10) }) == true {
            await checkHealth()
        }
    }

    private struct Health: Decodable {
        struct Identity: Decodable {
            let owner_id, home_id: String
            let cursor: UInt64
        }
        let value: Identity
    }

    func checkHealth() async {
        guard !probing, connected, !draining, let baseline = snapshot else { return }
        probing = true
        defer { probing = false }
        let session = generation
        let id = UUID().uuidString
        do {
            let data = try NativeRequest(id: id, operation: "health", payload: NativeEmpty()).bytes()
            let (frame, response) = try await exchange(data, id: id)
            guard !draining, session == generation else { return }
            if frame.type == "error", let code = frame.code {
                throw NativeHostError(code: code, message: frame.message ?? NativeHostError.disconnected.message,
                                      retryable: frame.retryable ?? false)
            }
            guard frame.type == "settings",
                  let current = try? JSONDecoder().decode(Health.self, from: response).value else {
                throw NativeHostError.invalidFrame
            }
            guard current.owner_id == baseline.ownerID, current.home_id == baseline.homeID,
                  current.cursor >= baseline.cursor else { throw NativeHostError.stale }
            missedChecks = 0
            lastCheck = .now
            if current.cursor > (snapshot?.cursor ?? 0) {
                expectedCursor = max(expectedCursor, current.cursor)
                await refresh()
            }
        } catch {
            guard !draining, session == generation, !(error is CancellationError) else { return }
            let failure = error as? NativeHostError ?? .disconnected
            if failure.code == "overloaded" { return }
            if failure.code == "timeout" {
                missedChecks += 1
                guard missedChecks >= 2 else { return }
                invalidate(NativeHostError(code: "unresponsive",
                    message: "The workspace missed repeated checks. Wait for reconnection before retrying."))
            } else {
                invalidate(failure)
            }
        }
    }

    private func projectionFailed(_ error: Error) {
        let failure = error as? NativeHostError ?? .disconnected
        guard connected, failure.operationOnly else { invalidate(failure); return }
        // A slow snapshot is not a broken transport. Preserve ownership and
        // the cursor floor. Only known stale or unverified data blocks writes.
        if revalidating || (snapshot?.cursor ?? 0) < expectedCursor {
            problem = failure
            // A recovery can clear the problem before a suspended waiter
            // runs. Keep that failure visible to all earlier readiness checks.
            projectionFailure = UUID()
            signalEventFeeds()
        }
        scheduleRecovery()
    }

    static func delay(at attempt: Int) -> TimeInterval {
        min(30, 0.5 * pow(2, Double(min(7, max(0, attempt)))) * Double.random(in: 0.8...1.2))
    }

    private func scheduleRecovery() {
        guard !draining else { return }
        guard problem?.canRecover != false else {
            retry?.cancel()
            retry = nil
            connectionState = .interventionRequired
            return
        }
        guard retry == nil else { return }
        let delay = Self.delay(at: failures)
        failures = min(failures + 1, 8)
        if problem != nil { connectionState = failures >= 3 ? .unavailable : .recovering }
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, !draining else { return }
            retry = nil
            await refresh()
            if !draining, !connected, retry == nil { scheduleRecovery() }
        }
    }

    /// The foreground helper acknowledged shutdown and exited normally.
    /// Only the same, reverified linked app may reconnect after a failed brew.
    func reconnectAfterUpdate(_ previous: NativeTarget, through cursor: UInt64) async -> Bool {
        guard draining, !connected, connectionState == .shuttingDown,
              snapshot?.main?.target == previous else { return false }
        draining = false
        expectedCursor = cursor
        await refresh()
        guard isReady, let current = snapshot, let main = current.main,
              current.service == "foreground", current.homeID == previous.homeID,
              current.ownerID != previous.ownerID, main.target.epoch > previous.epoch,
              current.cursor >= cursor else { return false }
        return true
    }

    func finishSession() {
        catchUp?.cancel()
        catchUp = nil
        draining = true
        connectionState = .shuttingDown
        retry?.cancel()
        retry = nil
        connected = false
        expectedCursor = 0
        generation = UUID()
    }

    private func operationPolicy(_ data: Data) -> HostOperation {
        HostOperation(nil, ordinary: snapshot?.service == "background" ? 20 : 15, request: data)
    }

    private func record(_ operation: HostOperation, _ id: String, _ failure: NativeHostError,
                        stage: String, start: ContinuousClock.Instant) {
        let backgroundRoute = snapshot?.service == "background" || (snapshot == nil && background.status.allowsConnection)
        diagnostics.append(HostDiagnostic(operation: operation, requestID: id, failure: failure,
                                          state: connectionState, background: backgroundRoute,
                                          stage: stage, elapsed: start.duration(to: .now)))
        if diagnostics.count > 24 { diagnostics.removeFirst(diagnostics.count - 24) }
    }
}
