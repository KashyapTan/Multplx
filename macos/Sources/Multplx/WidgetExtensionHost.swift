import Foundation

struct WidgetExtensionSource: Codable, Equatable, Sendable { let name, url: String }

struct WidgetExtensionManifest: Codable, Equatable, Sendable {
    let id, name: String
    let sdkVersion: Int
    let surfaces, permissions: [String]
    var sources: [WidgetExtensionSource]?
}

struct WidgetExtensionRelease: Codable, Equatable, Sendable {
    let version: UInt64
    let manifest: WidgetExtensionManifest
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

    enum CodingKeys: String, CodingKey {
        case id, revision, generation, enabled, state, active, candidate, previous, error, grants, placements, shared
        case projectID = "project_id"
    }

    var name: String { active?.manifest.name ?? candidate?.manifest.name ?? id }
    var version: UInt64? { active?.version }
    var surfaces: [String] { active?.manifest.surfaces ?? [] }

    /// Candidate and sharing metadata can change without replacing the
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
    case approve(projectID: String?, jiraPin: String? = nil)
    case regrant(projectID: String?, jiraPin: String? = nil)
    case reject, disable, enable, remove, revoke, rollback
    case place([String])
    case share(Bool)

    struct Change: Encodable, Sendable {
        let id: String
        let expectedRevision: UInt64
        var op: String
        var version: UInt64?
        var grants, placements: [String]?
        var projectID, jiraPin: String?
        var shared: Bool?
    }

    func change(for item: WidgetExtensionItem) throws -> Change {
        var change = Change(id: item.id, expectedRevision: item.revision, op: "")
        switch self {
        case .approve(let projectID, let jiraPin), .regrant(let projectID, let jiraPin):
            let release: WidgetExtensionRelease?
            if case .approve = self {
                release = item.state == "pending" ? item.candidate : nil
            } else {
                release = ["pending", "staging"].contains(item.state) ? nil : item.active
            }
            guard let release,
                  release.manifest.permissions.contains("git.changes") == (projectID != nil),
                  release.manifest.permissions.contains("jira.assigned") == (jiraPin != nil)
            else { throw NativeHostError.stale }
            change.op = "approve"
            change.version = release.version
            change.grants = release.manifest.permissions
            change.projectID = projectID
            change.jiraPin = jiraPin
        case .reject:
            guard let candidate = item.candidate else { throw NativeHostError.stale }
            change.op = "reject"
            change.version = candidate.version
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
        case .share(let shared):
            change.op = "share"
            change.shared = shared
        }
        return change
    }
}

struct WidgetExtensionCatalog: Decodable, Sendable {
    let revision: UInt64
    let items: [WidgetExtensionItem]
    let warning: String?
}

struct WidgetExtensionJiraReview: Decodable, Equatable, Sendable {
    let pin, destination: String
    var name, identity: String?
}

/// A token is native-only. It never reaches the HTML or a durable snapshot.
struct WidgetExtensionArtifact: Decodable, Sendable {
    let token, id: String
    let version, revision, generation: UInt64
    let manifest: WidgetExtensionManifest
    let html: String
    let preview: Bool
    let grants: [String]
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

    func current(_ target: NativeTarget) -> Bool {
        host.isReady && host.snapshot?.main?.target == target
    }

    // Bound simultaneous frame bytes and leave room for chat, Stop and
    // recovery. Reserve priority for bounded viewer cleanup.
    private var inFlight = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire(_ request: Request) async throws {
        if inFlight < 6 {
            inFlight += 1
        } else {
            if request.action == "call", waiters.count >= 24 { throw NativeHostError.overloaded }
            let cleanup = request.action == "release_widget_mount"
            guard waiters.count < (cleanup ? 384 : 256) else { throw NativeHostError.overloaded }
            await withCheckedContinuation {
                if cleanup { waiters.insert($0, at: 0) } else { waiters.append($0) }
            }
        }
    }

    private func release() {
        if waiters.isEmpty { inFlight -= 1 } else { waiters.removeFirst().resume() }
    }

    func send<T: Decodable & Sendable>(
        _ request: Request, in binding: WidgetExtensionScope, as type: T.Type,
        current: @MainActor () -> Bool = { true }
    ) async throws -> T? {
        // Reserve before yielding. An accepted save can be queued behind
        // other frames or the next snapshot when the user chooses Quit.
        if request.writes { try handoff.beginExtensionWrite() }
        defer { if request.writes { handoff.endExtensionWrite() } }
        try await acquire(request)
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
        try await acquire(.init(action: "release_widget_mount"))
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
