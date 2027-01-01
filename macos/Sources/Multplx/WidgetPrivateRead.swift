import Foundation

/// The manifest declares a projection, never a destination or a secret name.
/// The host and the vault validate this independently of the renderer.
struct WidgetPrivateSource: Codable, Equatable, Sendable {
    let name: String
    let fields: [String]

    static func requested(in arguments: String) throws -> String? {
        struct Input: Decodable { let name: String }
        guard let name = try? JSONDecoder().decode(Input.self, from: Data(arguments.utf8)).name,
              name.hasPrefix("private.") else { return nil }
        // The trusted shell stringifies the object. Exact bytes reject extra
        // or duplicate keys, escapes and any attempt to pass an endpoint.
        guard name.wholeMatch(of: #/private\.[a-z][a-z0-9-]{0,31}/#) != nil,
              arguments.utf8.elementsEqual(#"{"name":"\#(name)"}"#.utf8) else {
            throw NativeHostError.invalidFrame
        }
        return name
    }
}

struct WidgetPrivateReadOption: Identifiable, Hashable, Sendable {
    let title: String
    let source: WidgetSecretSource
    var id: WidgetSecretSource { source }
}

extension WidgetExtensionItem {
    /// Settings and mounted readers use exactly the same active release.
    /// A candidate can coexist with it but contributes no options.
    var privateReadOptions: [WidgetPrivateReadOption] {
        guard enabled, let active,
              active.manifest.id == id, active.manifest.sdkVersion == 1,
              let digest = active.release_digest,
              let sources = active.manifest.privateSources, (1...3).contains(sources.count),
              Set(sources.map(\.name)).count == sources.count,
              sources.allSatisfy({ active.manifest.permissions.contains($0.name) })
        else { return [] }
        let options = sources.map {
            WidgetPrivateReadOption(title: active.manifest.name, source: WidgetSecretSource(
                widgetID: id, version: active.version, generation: generation, digest: digest,
                name: $0.name, fields: $0.fields
            ))
        }
        return options.allSatisfy { $0.source.valid } ? options : []
    }
}

extension WidgetExtensionRegistry {
    var privateReadOptions: [WidgetPrivateReadOption] {
        guard catalogLoaded else { return [] }
        return items.filter { !busy.contains($0.id) }.flatMap(\.privateReadOptions)
    }

    func readPrivate(_ name: String, for session: WidgetExtensionSession,
                     within budget: Duration = .seconds(18)) async -> Data {
        let deadline = ContinuousClock.now.advanced(by: min(budget, .seconds(18)))
        guard session.current, !session.preview, session.initialized, !Task.isCancelled,
              let source = session.item.privateReadOptions.first(where: { $0.source.name == name })?.source
        else { return WidgetPrivateProjection.unavailable }
        guard trackPrivateReader(session), let context = await session.gateway.readyPrivateContext(until: deadline),
              session.current, !Task.isCancelled else {
            return WidgetPrivateProjection.unavailable
        }
        do {
            // Wait without an authorization. The original target, release
            // and deadline must still match before the vault can be used.
            let slot = try await session.gateway.reservePrivate(until: deadline)
            defer { slot.release() }
            let transport = WidgetSecretTransport(session: session, registry: self, context: context,
                                                  source: source, slot: slot, deadline: deadline)
            guard transport.current else { return WidgetPrivateProjection.unavailable }
            let result = try await secretVault.read(source, in: context.scope, via: transport)
            // The vault's final grant validation can itself outlast the read.
            guard transport.current else { return WidgetPrivateProjection.unavailable }
            return result
        } catch {
            // Never surface vault, provider, transport or decoding error text.
            return WidgetPrivateProjection.unavailable
        }
    }
}

struct WidgetPrivateContext: Equatable, Sendable, WidgetSecretRedacted {
    let target: NativeTarget
    let scope: WidgetSecretScope
}

/// Only this native reader can be given a one-shot authorization by the
/// vault. Keep the constructor here, next to the live session admission.
@MainActor final class WidgetSecretTransport: WidgetSecretRedacted {
    private let session: WidgetExtensionSession
    private let registry: WidgetExtensionRegistry
    private let context: WidgetPrivateContext
    private let source: WidgetSecretSource
    private let slot: WidgetExtensionHost.PrivateSlot
    private let deadline: ContinuousClock.Instant
    private var used = false

    fileprivate init(session: WidgetExtensionSession, registry: WidgetExtensionRegistry,
                     context: WidgetPrivateContext, source: WidgetSecretSource,
                     slot: WidgetExtensionHost.PrivateSlot, deadline: ContinuousClock.Instant) {
        self.session = session
        self.registry = registry
        self.context = context
        self.source = source
        self.slot = slot
        self.deadline = deadline
    }

    fileprivate var current: Bool {
        !Task.isCancelled && ContinuousClock.now < deadline &&
            session.current && !session.preview && session.initialized &&
            registry.binding == session.binding && registry.catalogLoaded && !registry.busy.contains(source.widgetID) &&
            session.gateway.privateContext == context && session.gateway.scope == session.binding &&
            registry.items.first(where: { $0.id == source.widgetID })?.privateReadOptions
                .contains(where: { $0.source == source }) == true
    }

    func read(binding: WidgetSecretBinding, revision: UUID, bearer: WidgetSecretAuthorization) async throws -> Data {
        guard !used, binding.valid, binding.source == source, bearer.scope == context.scope,
              current else { throw NativeHostError.stale }
        used = true
        var reply = try await send(.init(target: context.target, token: session.token, revision: revision,
                                         binding: binding, bearer: bearer), using: slot)
        // A worker can still be fetching the projection. Only the first
        // frame carries credentials. A lost or rejected frame is final.
        let receipt = reply.receipt
        while let pending = reply.receipt {
            guard pending == receipt, pending.wholeMatch(of: #/[0-9a-f]{32}/#) != nil,
                  reply.retry_after_ms == 500, reply.result_json == nil else { throw NativeHostError.invalidFrame }
            let next = ContinuousClock.now.advanced(by: .milliseconds(500))
            guard next < deadline else { throw NativeHostError.timedOut }
            try await Task.sleep(until: next, clock: .continuous)
            guard await session.gateway.readyPrivateContext(until: deadline) == context,
                  current else { throw NativeHostError.stale }
            let poll = try await session.gateway.reservePrivate(until: deadline)
            defer { poll.release() }
            reply = try await send(.init(target: context.target, token: session.token, revision: revision,
                                         receipt: pending), using: poll)
        }
        guard let text = reply.result_json, text.utf8.count <= 2048 else { throw NativeHostError.invalidFrame }
        return try WidgetPrivateProjection.checked(Data(text.utf8), fields: source.fields)
    }

    private func send(_ frame: WidgetPrivateFrame,
                      using slot: WidgetExtensionHost.PrivateSlot) async throws -> WidgetPrivateReply.Body {
        guard current else { throw NativeHostError.stale }
        let reply = try await slot.send(frame, in: session.binding, context: context)
        guard current, reply.value.ok, let body = reply.value.value else { throw NativeHostError.stale }
        return body
    }
}

/// The concrete frame is encode-only and never an argument to a widget RPC.
/// Display and reflection are deliberately independent of its stored values.
struct WidgetPrivateFrame: Encodable, Sendable, WidgetSecretRedacted {
    private struct Action: Encodable, Sendable {
        let kind = "widgets"
        let request: Request
    }
    private struct Request: Encodable, Sendable {
        let action, token, credentialRevision: String
        var receipt, id, releaseDigest, name, url: String?
        var version, generation: UInt64?
        var fields: [String]?
        var bearer: WidgetSecretAuthorization?
    }
    private let target: NativeTarget
    private let action: Action

    fileprivate init(target: NativeTarget, token: String, revision: UUID,
                     binding: WidgetSecretBinding, bearer: WidgetSecretAuthorization) {
        self.target = target
        let source = binding.source
        action = Action(request: Request(
            action: "private_read", token: token, credentialRevision: revision.uuidString.lowercased(),
            id: source.widgetID, releaseDigest: source.digest, name: source.name, url: binding.destination,
            version: source.version, generation: source.generation, fields: source.fields, bearer: bearer
        ))
    }

    fileprivate init(target: NativeTarget, token: String, revision: UUID, receipt: String) {
        self.target = target
        action = Action(request: Request(action: "private_poll", token: token,
                                         credentialRevision: revision.uuidString.lowercased(), receipt: receipt))
    }
}

struct WidgetPrivateReply: Decodable, Sendable, WidgetSecretRedacted {
    struct Body: Decodable, Sendable, WidgetSecretRedacted {
        let receipt, result_json: String?
        let retry_after_ms: Int?
    }
    struct Settings: Decodable, Sendable {
        let ok: Bool
        let value: Body?
    }
    let value: Settings
}
