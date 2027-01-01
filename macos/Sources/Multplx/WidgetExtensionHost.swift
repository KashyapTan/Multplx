import Foundation

struct WidgetExtensionSource: Codable, Equatable, Sendable { let name, url: String }

struct WidgetExtensionManifest: Codable, Equatable, Sendable {
    let id, name: String
    let sdkVersion: Int
    let surfaces, permissions: [String]
    var sources: [WidgetExtensionSource]?
    var privateSources: [WidgetPrivateSource]?
}

struct WidgetExtensionRelease: Codable, Equatable, Sendable {
    let version: UInt64
    let manifest: WidgetExtensionManifest
    var release_digest: String?
}

struct WidgetExtensionItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let revision, generation: UInt64
    let enabled: Bool
    let state: String
    let active, candidate: WidgetExtensionRelease?
    let previous: UInt64?
    let error: String?
    let grants, placements: [String]
    var projectID: String?
    var shared = false
    var revoked: Bool?

    enum CodingKeys: String, CodingKey {
        case id, revision, generation, enabled, state, active, candidate, previous, error, grants, placements, shared, revoked
        case projectID = "project_id"
    }

    var name: String { active?.manifest.name ?? candidate?.manifest.name ?? id }
    var version: UInt64? { active?.version }
    var surfaces: [String] { active?.manifest.surfaces ?? [] }

    /// Candidate metadata can change without replacing the
    /// active renderer. Keep the same authority checks for every surface.
    func retainsMount(of prior: Self, on placement: String) -> Bool {
        id == prior.id && generation == prior.generation && active == prior.active &&
            grants == prior.grants && projectID == prior.projectID &&
            prior.mounted(on: placement) && mounted(on: placement)
    }

    func mounted(on placement: String) -> Bool {
        enabled && surfaces.contains(placement) &&
            (placement == "expanded" || placement == "window" || placements.contains(placement))
    }
}

enum WidgetExtensionAction: Equatable, Sendable {
    case selectProject(NativeProject)
    case disable, enable, remove, revoke, restore, rollback
    case place([String])

    struct Change: Encodable, Sendable {
        let id: String
        let expectedRevision: UInt64
        var op: String
        var version: UInt64?
        var placements: [String]?
        var projectID: String?
    }

    func change(for item: WidgetExtensionItem) throws -> Change {
        var change = Change(id: item.id, expectedRevision: item.revision, op: "")
        switch self {
        case .selectProject(let project):
            guard let release = item.active, release.manifest.permissions.contains("git.changes"),
                  !project.id.isEmpty else { throw NativeHostError.stale }
            change.op = "select_project"
            change.version = release.version
            change.projectID = project.id
        case .restore:
            guard let version = item.version, item.revoked == true else { throw NativeHostError.stale }
            change.op = "restore"
            change.version = version
        case .disable: change.op = "disable"
        case .enable: change.op = "enable"
        case .remove: change.op = "remove"
        case .revoke: change.op = "revoke"
        case .rollback:
            guard let previous = item.previous else { throw NativeHostError.stale }
            change.op = "rollback"
            change.version = previous
        case .place(let placements):
            change.op = "place"
            change.placements = placements
        }
        return change
    }
}

struct WidgetExtensionCatalog: Decodable, Sendable {
    let revision: UInt64
    let items: [WidgetExtensionItem]
    let warning: String?
}

/// A token is native-only. It never reaches the HTML or a durable snapshot.
struct WidgetExtensionArtifact: Decodable, Sendable {
    let token, id: String
    let version, revision, generation: UInt64
    let manifest: WidgetExtensionManifest
    let html: String
    let preview: Bool
    let grants: [String]
    var release_digest: String?
}

/// Turn IDs can change while the widget stays visible. Bind to the same
/// stable part of the main target as the host, plus this transport lifetime.
struct WidgetExtensionScope: Equatable, Sendable {
    fileprivate let connection: UUID
    private let activation: UUID
    private let session: String?
    private let home, owner, conversation, task, attempt, role: String
    private let epoch, generation, revision: UInt64

    @MainActor init?(_ host: NativeHostStore) {
        guard host.hasLiveSnapshot, let snapshot = host.snapshot, snapshot.widgetRevision != nil,
              let main = snapshot.main, !main.archived else { return nil }
        let target = main.target
        connection = host.connectionGeneration
        activation = host.widgetActivation
        session = snapshot.workspaceSessionID
        home = target.homeID
        owner = target.ownerID
        conversation = target.conversationID
        task = target.taskID
        attempt = target.attemptID
        role = main.role
        epoch = target.epoch
        generation = target.generation
        revision = target.revision
    }
}

struct WidgetExtensionFailure: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

@MainActor final class WidgetExtensionHost {
    struct Request: Encodable, Sendable {
        let action: String
        var request: WidgetExtensionAction.Change?
        var id: String?
        var revision: UInt64?
        var surface: String?
        var preview: Bool?
        var token: String?
        var ok: Bool?
        var method: String?
        var argsJSON: String?

        // Keep user decisions and proposals on their original target.
        // Storage keeps its token and exact compare-and-swap arguments.
        var followsTurn: Bool {
            ["catalog", "mount", "preview_result", "live_ready"].contains(action) ||
                (action == "call" && (method == "storage.read" || method == "storage.write"))
        }

        var writes: Bool {
            ["manage", "preview_result", "live_ready", "runtime_error"].contains(action) || method == "storage.write"
        }
    }

    struct Payload: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind = "widgets"
            let request: Request
        }
        let target: NativeTarget
        let action: Action
    }

    private struct Settings<T: Decodable & Sendable>: Decodable, Sendable {
        struct Result: Decodable, Sendable {
            let ok: Bool
            let value: T?
            let error: String?

            enum CodingKeys: CodingKey { case ok, value, error }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                ok = try fields.decode(Bool.self, forKey: .ok)
                // A successful receipt must include its value, even for an
                // acknowledgment whose only valid payload is explicit null.
                value = ok ? try fields.decode(T?.self, forKey: .value) : nil
                error = try fields.decodeIfPresent(String.self, forKey: .error)
            }
        }
        let value: Result
    }

    private let host: NativeHostStore
    private let handoff: WidgetHandoff
    private let allowed: @MainActor () -> Bool

    init(_ host: NativeHostStore, handoff: WidgetHandoff, allowed: @escaping @MainActor () -> Bool) {
        self.host = host
        self.handoff = handoff
        self.allowed = allowed
    }

    var available: Bool { !handoff.pending && allowed() && host.hasLiveSnapshot }
    var scope: WidgetExtensionScope? { available ? WidgetExtensionScope(host) : nil }

    // A menu can outlive its project. Recheck the complete choice, including
    // its path, before sending only the registered ID to the host.
    func current(_ action: WidgetExtensionAction) -> Bool {
        guard case .selectProject(let project) = action else { return true }
        return host.snapshot?.projects.contains(project) == true
    }

    func current(_ target: NativeTarget) -> Bool {
        host.isReady && host.snapshot?.main?.target == target
    }

    var privateContext: WidgetPrivateContext? {
        guard available, host.isReady, let target = host.snapshot?.main?.target,
              let scope = host.widgetSecretScope, scope.principal != nil else { return nil }
        return WidgetPrivateContext(target: target, scope: scope)
    }

    // A workspace change can arrive between live_ready and the first read.
    // Join the pending projection before opening the vault. Never follow a
    // different account or target, or repeat an exchange that has started.
    func readyPrivateContext(until deadline: ContinuousClock.Instant) async -> WidgetPrivateContext? {
        if let current = privateContext { return current }
        guard available, !host.isReady, let target = host.snapshot?.main?.target,
              let scope = host.widgetSecretScope, scope.principal != nil,
              await host.readySnapshot(for: target, until: deadline) != nil,
              let current = privateContext, current.target == target, current.scope == scope
        else { return nil }
        return current
    }

    // Reserve before vault resolution. A slot is returned unused when
    // authorization fails, or consumed by exactly one native exchange.
    @MainActor final class PrivateSlot {
        private var gateway: WidgetExtensionHost?
        fileprivate init(_ gateway: WidgetExtensionHost) { self.gateway = gateway }

        func release() {
            gateway?.release()
            gateway = nil
        }

        func send(_ frame: WidgetPrivateFrame, in binding: WidgetExtensionScope,
                  context: WidgetPrivateContext) async throws -> WidgetPrivateReply {
            guard let gateway else { throw NativeHostError.stale }
            self.gateway = nil
            defer { gateway.release() }
            guard binding == gateway.scope, gateway.privateContext == context, !Task.isCancelled,
                  let reply: WidgetPrivateReply = try? await gateway.host.request("settings", frame),
                  binding == gateway.scope, gateway.privateContext == context,
                  !Task.isCancelled else { throw NativeHostError.stale }
            return reply
        }
    }

    func reservePrivate(until deadline: ContinuousClock.Instant) async throws -> PrivateSlot {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw NativeHostError.timedOut }
        try await acquire("call", until: deadline)
        return PrivateSlot(self)
    }

    // Bound simultaneous frame bytes and leave room for chat, Stop and
    // recovery. Reserve priority for bounded viewer cleanup.
    private var inFlight = 0
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiters: [Waiter] = []

    private func acquire(_ action: String, until deadline: ContinuousClock.Instant? = nil) async throws {
        if inFlight < 6 {
            inFlight += 1
            return
        }
        if action == "call", waiters.count >= 24 { throw NativeHostError.overloaded }
        let cleanup = action == "release_widget_mount"
        guard waiters.count < (cleanup ? 384 : 256) else { throw NativeHostError.overloaded }
        let id = UUID()
        // Only private reads have a whole-operation deadline. Preserve
        // admission for already accepted writes and cleanup on cancellation.
        let timer = deadline.map { limit in
            Task { [weak self] in
                do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
                self?.withdraw(id)
            }
        }
        defer { timer?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(id: id, continuation: continuation)
                if cleanup { waiters.insert(waiter, at: 0) } else { waiters.append(waiter) }
            }
        } onCancel: {
            if deadline != nil { Task { @MainActor [weak self] in self?.withdraw(id) } }
        }
    }

    private func withdraw(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: NativeHostError.timedOut)
    }

    private func release() {
        if waiters.isEmpty { inFlight -= 1 } else { waiters.removeFirst().continuation.resume() }
    }

    func send<T: Decodable & Sendable>(
        _ request: Request, in binding: WidgetExtensionScope, as type: T.Type,
        current: @MainActor () -> Bool = { true }
    ) async throws -> T? {
        // Reserve before yielding. An accepted save can be queued behind
        // other frames or the next snapshot when the user chooses Quit.
        if request.writes { try handoff.beginExtensionWrite() }
        defer { if request.writes { handoff.endExtensionWrite() } }
        try await acquire(request.action)
        defer { release() }
        let (target, reply): (NativeTarget, Settings<T>) = try await dispatch(request, in: binding, current: current)
        // A management receipt can arrive after its own change signal.
        // Only a frame callback must still have the original live consumer.
        // Return late mount replies to the owner so it can release the token.
        if request.action != "mount" && request.action != "runtime_error" {
            if !host.isReady {
                // The host already replied. Await the latest projection, but
                // never redispatch a request after receiving its receipt.
                let latest = request.followsTurn ? host.snapshot?.main?.target : target
                guard let latest, await host.readySnapshot(for: latest) != nil ||
                        (request.followsTurn && host.isReady) else { throw NativeHostError.stale }
            }
            guard binding == scope, !Task.isCancelled,
                  !["call", "live_ready"].contains(request.action) || current() else { throw NativeHostError.stale }
        }
        guard reply.value.ok else {
            throw WidgetExtensionFailure(message: reply.value.error ?? "The widget request was declined.")
        }
        if request.action == "live_ready" || request.action == "runtime_error" {
            guard reply.value.value == nil else { throw NativeHostError.invalidFrame }
        }
        return reply.value.value
    }

    // A tool can stage a widget just before its turn finishes. Both
    // readySnapshot and the Rust settings gate may reject the old target
    // before dispatch. Rebind only these definite rejections, keeping the
    // original connection, workspace, role and widget authority throughout.
    private func dispatch<T: Decodable & Sendable>(
        _ request: Request, in binding: WidgetExtensionScope, current: @MainActor () -> Bool
    ) async throws -> (NativeTarget, Settings<T>) {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            guard binding == scope, current(), let target = host.snapshot?.main?.target else {
                throw NativeHostError.stale
            }
            if await host.readySnapshot(for: target) != nil {
                guard binding == scope, current() else { throw NativeHostError.stale }
                if request.action == "mount" { host.noteWidgetMount() }
                let payload = Payload(target: target, action: .init(request: request))
                do {
                    let reply: Settings<T> = try await host.request("settings", payload, decodeInBackground: true)
                    return (target, reply)
                } catch let error as NativeHostError where error.code == "stale_target" {
                    guard request.followsTurn, attempt < 2, binding == scope, current() else { throw error }
                    if target == host.snapshot?.main?.target { await host.refresh() }
                }
            }
            guard request.followsTurn, target != host.snapshot?.main?.target else { throw NativeHostError.stale }
        }
        throw NativeHostError.stale
    }

    // Failure can change the active revision. Keep full settings authority
    // and retry only definite rejection before effect on this same binding.
    func reportFailure(_ session: WidgetExtensionSession) async throws {
        for attempt in 0..<3 {
            guard session.authorized, scope == session.binding else { throw NativeHostError.stale }
            do {
                _ = try await send(.init(action: "runtime_error", token: session.token),
                                   in: session.binding, as: NativeEmpty.self, current: { session.authorized })
                return
            } catch let error as NativeHostError where attempt < 2 &&
                ["stale_target", "overloaded", "not_sent"].contains(error.code) {
                try await Task.sleep(for: .milliseconds(50 * (attempt + 1)))
            }
        }
    }

    func releaseMount(_ token: String, in binding: WidgetExtensionScope) async throws {
        try await acquire("release_widget_mount")
        defer { release() }
        for attempt in 0..<3 {
            // XPC invalidation/host shutdown reaps the old viewer. Never
            // forward its token to a replacement transport.
            guard binding.connection == host.connectionGeneration else { return }
            do {
                try await host.releaseWidgetMount(token)
                return
            } catch let error as NativeHostError where attempt < 2 &&
                ["overloaded", "not_sent", "timeout"].contains(error.code) {
                try await Task.sleep(for: .milliseconds(50 * (attempt + 1)))
            }
        }
    }
}
