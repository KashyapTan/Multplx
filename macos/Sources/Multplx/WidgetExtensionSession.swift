import Foundation

struct WidgetReviewDelay: Error { let seconds: Int }

// Only these public operation names may cross the frame boundary in an error.
enum WidgetMissingPermission: String, Error, CaseIterable {
    case workspace = "workspace.summary"
    case git = "git.changes"
}

struct WidgetExtensionProposal: Identifiable, Equatable, Sendable {
    let id: UUID
    let item: WidgetExtensionItem
    let method: String
    let text: String?
    let placement: String
}

@MainActor final class WidgetExtensionReview {
    struct Arguments: Decodable { let text: String? }
    let session: WidgetExtensionSession
    let data: Data
    let continuation: CheckedContinuation<Bool, Never>
    var timeout: Task<Void, Never>?
    var resolving = false
    var applying = false

    init(_ session: WidgetExtensionSession, _ data: Data, _ continuation: CheckedContinuation<Bool, Never>) {
        self.session = session
        self.data = data
        self.continuation = continuation
    }
}

struct WidgetExtensionRPC: Decodable, Sendable {
    let method, args_json: String

    // Bound recursion before JSONDecoder or serde examines arbitrary values.
    // Do not round-trip through NSNumber or normalize user-controlled keys.
    static func parse(_ bytes: Data) throws -> Self {
        guard bytes.count <= 257 * 1024 else { throw NativeHostError.tooLarge }
        let rpc = try JSONDecoder().decode(Self.self, from: bytes)
        guard rpc.args_json.utf8.count <= 128 * 1024, rpc.method.utf8.count <= 64 else {
            throw NativeHostError.tooLarge
        }
        guard rpc.args_json.utf8.first == 123, rpc.args_json.utf8.last == 125 else {
            throw NativeHostError.invalidFrame
        }
        var depth = 0, quoted = false, escaped = false
        for byte in rpc.args_json.utf8 {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && (byte == 123 || byte == 91) {
                depth += 1
                if depth > 24 { throw NativeHostError.tooLarge }
            } else if !quoted && (byte == 125 || byte == 93) {
                depth -= 1
                if depth < 0 { throw NativeHostError.invalidFrame }
            }
        }
        guard depth == 0, !quoted else { throw NativeHostError.invalidFrame }
        return rpc
    }
}

@MainActor final class WidgetExtensionSession {
    let title, html, placement: String
    let preview: Bool
    let item: WidgetExtensionItem
    let binding: WidgetExtensionScope
    let gateway: WidgetExtensionHost
    let token: String

    var onFailure: (@MainActor () -> Void)?
    private weak var registry: WidgetExtensionRegistry?
    private var closed = false
    private var broken = false
    private var outstanding = 0
    private var privateReads: Set<String> = []
    let storage = WidgetExtensionStorage()
    private var unconfirmedSave = false
    private var initializedOnce = false
    private var acknowledging = false
    private(set) var startupInterrupted = false
    var initialized: Bool { initializedOnce && !broken }

    init(registry: WidgetExtensionRegistry, gateway: WidgetExtensionHost, binding: WidgetExtensionScope,
         item: WidgetExtensionItem, placement: String, artifact: WidgetExtensionArtifact) {
        self.registry = registry
        self.gateway = gateway
        self.binding = binding
        self.item = item
        self.placement = placement
        title = artifact.manifest.name
        html = artifact.html
        preview = artifact.preview
        token = artifact.token
    }

    var current: Bool { !closed && !broken && authorized }

    var authorized: Bool {
        guard let registry, registry.binding == binding, registry.available,
              let entry = registry.items.first(where: { $0.id == item.id }) else { return false }
        if preview { return entry.enabled && entry == item && entry.state == "staging" }
        return entry.retainsMount(of: item, on: placement)
    }

    func ready(earlyReads: [String] = []) async throws {
        guard current, !acknowledging, !initializedOnce, !startupInterrupted else { throw NativeHostError.stale }
        acknowledging = true
        defer {
            acknowledging = false
            if !initializedOnce { startupInterrupted = true }
        }
        if !preview {
            _ = try await gateway.send(.init(action: "live_ready", token: token), in: binding,
                                       as: NativeEmpty.self, current: { self.current })
        }
        guard current, !Task.isCancelled else { throw NativeHostError.stale }
        initializedOnce = true
        if !preview { registry?.data.reportEarlyReads(earlyReads, for: item) }
        storage.offer(in: self)
    }

    func observeStorage(_ changed: (@MainActor (UInt64) -> Void)?) {
        storage.changed = changed
        if changed != nil { storage.offer(in: self) }
    }

    func failed() {
        guard !closed else { return }
        // A rejected or outstanding startup RPC cannot establish that
        // the widget itself failed. Leave its release eligible for retry.
        if !initializedOnce && (acknowledging || outstanding > 0) { startupInterrupted = true }
        broken = true
        onFailure?()
        disposed()
    }

    func disposed() {
        guard !closed else { return }
        closed = true
        storage.changed = nil
        registry?.detach(self)
        registry?.dismissReview(for: self)
        // Hide immediately, then release the token after admitted writes
        // settle. The validator owns preview_result for isolated candidates.
        if !preview && storage.saves == 0 {
            if startupInterrupted && broken { registry?.interruptedStartup(self) }
            registry?.release(self, failed: broken && !startupInterrupted && !unconfirmedSave)
        }
    }

    func request(_ encoded: Data) async throws -> Data {
        guard current, let registry, outstanding < 8 else { throw NativeHostError.overloaded }
        outstanding += 1
        defer { outstanding -= 1 }
        let rpc = try WidgetExtensionRPC.parse(encoded)
        if (preview || !initialized) && rpc.method != "storage.read" { throw NativeHostError.stale }
        let conflicts = storage.conflicts
        switch rpc.method {
        case "data.read":
            let read = registry.data.begin(rpc.args_json, for: item)
            if read == nil, let manifest = item.active?.manifest,
               let args = try? JSONDecoder().decode([String: String].self, from: Data(rpc.args_json.utf8)),
               args.count == 1, let name = args["name"], let missing = WidgetMissingPermission(rawValue: name),
               !manifest.permissions.contains(name) { throw missing }
            do {
                let result = try await call(rpc.method, arguments: rpc.args_json)
                registry.data.finish(read, with: result)
                return result
            } catch {
                if current && !Task.isCancelled { registry.data.finish(read, with: nil) }
                throw error
            }
        case "storage.read":
            // An undeclared read is a definitive refusal. Use the code
            // being checked, which can differ from the active release.
            let release = preview ? item.candidate : item.active
            guard release?.manifest.permissions.contains("storage") == true else {
                throw WidgetExtensionFailure(message: "Storage access was not declared.")
            }
            do {
                let result = try await call(rpc.method, arguments: rpc.args_json)
                if !preview { storage.confirm(result, since: conflicts) }
                return result
            } catch {
                if !initializedOnce { startupInterrupted = true }
                throw error
            }
        case "storage.write":
            try Task.checkCancellation()
            storage.saves += 1
            defer {
                storage.saves -= 1
                if closed && storage.saves == 0 { registry.release(self, failed: broken && !unconfirmedSave) }
            }
            let result: Data
            do {
                result = try await call(rpc.method, arguments: rpc.args_json)
                unconfirmedSave = false
                if let revision = storage.confirm(result, since: conflicts) {
                    registry.storageWritten(revision, by: self)
                }
            } catch let failure as WidgetExtensionFailure
                where authorized && failure.message == "Widget changed. Refresh and try again." {
                // In store/storage.rs only a mismatched document revision
                // returns STALE, after the token and grant checks.
                guard current else {
                    registry.saveConflictAfterClose(in: binding)
                    throw NativeHostError.stale
                }
                storage.conflict()
                throw WidgetStorageConflict()
            } catch {
                // A lost receipt can trigger an unhandled JS rejection. It
                // does not prove a runtime bug or justify repeating a save.
                unconfirmedSave = true
                registry.unconfirmedSave(in: binding)
                throw error
            }
            // A closed renderer can no longer receive any payload.
            guard current else { throw NativeHostError.stale }
            return result
        case "agent.draft", "window.open", "notifications.propose":
            try registry.checkReviewAvailability()
            let data = try await call(rpc.method, arguments: rpc.args_json)
            let accepted = try await registry.review(self, method: rpc.method, data: data)
            guard current, !Task.isCancelled else { throw NativeHostError.stale }
            return Data((accepted ? #"{"accepted":true}"# : #"{"accepted":false}"#).utf8)
        default: throw NativeHostError.invalidFrame
        }
    }

    private struct Result: Decodable, Sendable { let result_json: String }

    func call(_ method: String, arguments: String) async throws -> Data {
        guard current else { throw NativeHostError.stale }
        if method == "data.read", let name = try WidgetPrivateSource.requested(in: arguments) {
            guard let registry, !preview, initialized else { throw NativeHostError.stale }
            guard privateReads.insert(name).inserted else { return WidgetPrivateProjection.unavailable }
            defer { privateReads.remove(name) }
            let result = await registry.readPrivate(name, for: self)
            guard current, !Task.isCancelled else { throw NativeHostError.stale }
            return result
        }
        let request = WidgetExtensionHost.Request(action: "call", token: token, method: method, argsJSON: arguments)
        do {
            let saving = method == "storage.write" && storage.saves > 0
            guard let reply = try await gateway.send(request, in: binding, as: Result.self, current: {
                saving ? !self.broken && self.authorized : self.current
            }), reply.result_json.utf8.count <= 128 * 1024, !Task.isCancelled
            else { throw NativeHostError.invalidFrame }
            guard saving || current else { throw NativeHostError.stale }

            return Data(reply.result_json.utf8)
        } catch let failure as WidgetExtensionFailure where failure.message == "Widget mount expired." {
            if !preview { registry?.expired(self) }
            throw NativeHostError.stale
        }
    }
}
