import Foundation
import os

/// Single-use handoff from a secure field. No raw getter, Codable conformance,
/// value preview or reflected payload. Copies made by platform APIs can outlive it.
final class WidgetSecretInput: Sendable, WidgetSecretRedacted {
    private let bytes: OSAllocatedUnfairLock<Data?>

    init(bytes: Data) {
        self.bytes = OSAllocatedUnfairLock(initialState: bytes.count <= 4096 ? bytes : nil)
    }

    convenience init(_ raw: String) { self.init(bytes: raw.utf8.count <= 4096 ? Data(raw.utf8) : Data()) }

    func discard() {
        bytes.withLock {
            if let bounds = $0?.indices { $0?.resetBytes(in: bounds) }
            $0 = nil
        }
    }

    fileprivate func take() throws -> Data {
        try bytes.withLock {
            guard let data = $0 else { throw WidgetSecretError.invalidInput }
            $0 = nil
            return data
        }
    }

    deinit { discard() }
}

/// Only the trusted native transport receives this one-use capability. A local
/// authorization cannot be encoded. An HTTPS authorization cannot write stdin.
final class WidgetSecretAuthorization: Encodable, Sendable, WidgetSecretRedacted {
    fileprivate let input: WidgetSecretInput
    private let action: (vault: WidgetSecretVault, review: SecretActionReview)?
    private let delivered = OSAllocatedUnfairLock(initialState: false)
    let scope: WidgetSecretScope
    fileprivate var wasDelivered: Bool { delivered.withLock { $0 } }

    fileprivate init(_ value: Data, scope: WidgetSecretScope,
                     action: (WidgetSecretVault, SecretActionReview)? = nil) {
        input = WidgetSecretInput(bytes: value)
        self.scope = scope
        self.action = action
    }

    func encode(to encoder: Encoder) throws {
        do {
            var bytes = try input.take()
            defer { bytes.resetBytes(in: bytes.indices) }
            try Task.checkCancellation()
            if case .local = action?.review.recipient { throw WidgetSecretError.unauthorized }
            var container = encoder.singleValueContainer()
            try container.encode(String(decoding: bytes, as: UTF8.self))
            delivered.withLock { $0 = true }
        } catch { throw WidgetSecretError.unauthorized }
    }

    func deliver(to destination: SecretLocalInput, for program: SecretLocalProgram) async -> Bool {
        defer { input.discard() }
        guard let action, action.review.recipient == .local(program),
              await action.vault.isCurrent(action.review), !Task.isCancelled,
              var bytes = try? input.take() else { return false }
        defer { bytes.resetBytes(in: bytes.indices) }
        guard destination.deliver(bytes) else { return false }
        delivered.withLock { $0 = true }
        return true
    }
}

/// All reads and mutations are serialized off the main actor. Listing only
/// requests metadata. Storing a value grants nothing and rotation revokes access.
actor WidgetSecretVault: WidgetSecretRedacted {
    nonisolated let storage: WidgetSecretStorage
    private let store: (any WidgetSecretStore)?
    private let temporary = WidgetSessionSecrets()
    private var encrypted: WidgetEncryptedSecrets? { store as? WidgetEncryptedSecrets }
    private var epoch = UUID()
    private var pending: [UUID: (revision: UUID, authorization: WidgetSecretAuthorization)] = [:]
    private var reviews = SecretActionReviews()
    private var repair: (id: UUID, scope: WidgetSecretScope)?

    init(storage: WidgetSecretStorage, store: (any WidgetSecretStore)?) {
        self.storage = storage
        self.store = store
    }

    private func backend(_ scope: WidgetSecretScope, temporary: Bool = false) throws -> any WidgetSecretStore {
        try Task.checkCancellation()
        guard scope.valid else { throw WidgetSecretError.stale }
        guard let store, storage != .unavailable else { throw WidgetSecretError.unavailable }
        if temporary && storage != .session { return self.temporary }
        if let encrypted {
            guard encrypted.scope?.sharesVault(with: scope) == true else { throw WidgetSecretError.locked }
            try checkingRevision { try encrypted.check() }
        }
        return store
    }

    // A replacement racing an edit is just as significant as a stale read.
    // Drop in-memory authority before reporting the changed file.
    private func checkingRevision(_ action: () throws -> Void) throws {
        do { try action() }
        catch WidgetSecretError.changed {
            let sources = invalidate()
            Task { await post(sources) }
            throw WidgetSecretError.changed
        }
    }

    private func items(_ scope: WidgetSecretScope) throws -> [WidgetSecretItem] {
        var items: [WidgetSecretItem] = []
        if encrypted == nil || encrypted?.scope?.sharesVault(with: scope) == true {
            items = try backend(scope).list(scope.home)
            guard storage == .session || !items.contains(where: \.temporary) else { throw WidgetSecretError.unavailable }
        }
        if storage != .session {
            items += try backend(scope, temporary: true).list(scope.home)
        }
        guard Set(items.map(\.account)).count == items.count, Set(items.map(\.id)).count == items.count,
              Set(items.map(\.credentialID)).count == items.count,
              items.allSatisfy({ item in
                  Self.validAlias(item.alias) && (item.binding == nil) == (item.principal == nil) &&
                      item.policy?.valid(alias: item.alias, credentialID: item.credentialID, home: scope.home) != false &&
                      (item.binding == nil || (item.bearer && item.binding?.valid == true))
              }) else { throw WidgetSecretError.unavailable }
        return items
    }

    func list(in scope: WidgetSecretScope) throws -> [WidgetSecretRecord] {
        try items(scope).sorted { $0.account < $1.account }.map { $0.record(in: scope, storage: storage) }
    }

    private func current(_ record: WidgetSecretRecord, _ scope: WidgetSecretScope,
                         in listed: [WidgetSecretItem]? = nil) throws -> WidgetSecretItem {
        guard record.scope == scope, let item = try (listed ?? items(scope)).first(where: { $0.record(in: scope, storage: storage) == record })
        else { throw WidgetSecretError.stale }
        return item
    }

    static func validate(_ value: Data, alias: String) throws {
        guard (1...4096).contains(value.count), !value.contains(0), let text = String(data: value, encoding: .utf8),
              !text.allSatisfy(\.isWhitespace) else { throw WidgetSecretError.invalidInput }
        guard Self.validAlias(alias), !alias.lowercased().contains(text.lowercased()) else { throw WidgetSecretError.invalidAlias }
    }

    static func bearer(_ value: Data) -> Bool {
        guard (16...4096).contains(value.count) else { return false }
        let body = value.prefix { $0 != 61 }
        return !body.isEmpty && value.dropFirst(body.count).allSatisfy { $0 == 61 } && body.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || "._~+/-".utf8.contains($0)
        }
    }

    // Finish working with the input before yielding for UI notifications.
    private func save(_ input: WidgetSecretInput, alias: String, replacing record: WidgetSecretRecord?, temporary: Bool,
                      in scope: WidgetSecretScope) throws -> (WidgetSecretItem?, WidgetSecretItem) {
        var value = try input.take()
        defer { value.resetBytes(in: value.indices) }
        try Self.validate(value, alias: alias)
        guard alias.lowercased().hasPrefix("temp-") == temporary else { throw WidgetSecretError.invalidAlias }
        let label = temporary ? String(alias.dropFirst(5)) : alias
        if Self.validCustomAlias(label), String(decoding: value, as: UTF8.self).lowercased().contains(label) {
            throw WidgetSecretError.invalidAlias
        }
        if let record {
            let prior = try current(record, scope)
            let replacement = prior.replacing(bearer: Self.bearer(value))
            let target = try backend(scope, temporary: prior.temporary)
            try checkingRevision { try target.update(scope.home, prior, to: replacement, value: value) }
            return (prior, replacement)
        }
        let target = try backend(scope, temporary: temporary)
        let list = try target.list(scope.home)
        guard !list.contains(where: { $0.account == alias.lowercased() }) else { throw WidgetSecretError.duplicate }
        guard list.count < 128 else { throw WidgetSecretError.limit }
        let item = WidgetSecretItem(id: UUID(), alias: alias, revision: UUID(), bearer: Self.bearer(value),
                                    binding: nil, principal: nil, generation: UUID(), policy: nil)
        try checkingRevision { try target.insert(scope.home, item, value) }
        return (nil, item)
    }

    @discardableResult
    func add(alias: String, input: WidgetSecretInput, in scope: WidgetSecretScope, temporary: Bool = false) async throws -> WidgetSecretRecord {
        let name = temporary ? Self.temporaryAlias(alias) : alias
        let (_, item) = try save(input, alias: name, replacing: nil, temporary: temporary, in: scope)
        await changed()
        return item.record(in: scope, storage: storage)
    }

    @discardableResult
    func rotate(_ record: WidgetSecretRecord, input: WidgetSecretInput, in scope: WidgetSecretScope) async throws -> WidgetSecretRecord {
        let (item, replacement) = try save(input, alias: record.alias, replacing: record,
                                           temporary: record.alias.lowercased().hasPrefix("temp-"), in: scope)
        await changed(item, replacement)
        return replacement.record(in: scope, storage: storage)
    }

    @discardableResult
    func bind(_ record: WidgetSecretRecord, to binding: WidgetSecretBinding,
              in scope: WidgetSecretScope) async throws -> WidgetSecretRecord {
        let list = try items(scope)
        let item = try current(record, scope, in: list)
        guard let principal = scope.principal, item.bearer, binding.valid else { throw WidgetSecretError.invalidBinding }
        guard !list.contains(where: {
            $0.id != item.id && $0.principal == principal && $0.binding?.source == binding.source
        }) else { throw WidgetSecretError.duplicate }
        // Check locally on explicit approval, before storing any endpoint.
        try validate(binding, for: item, in: scope)
        let replacement = item.replacing(binding: binding, principal: principal)
        try backend(scope, temporary: item.temporary).update(scope.home, item, to: replacement, value: nil)
        await changed(item, replacement)
        return replacement.record(in: scope, storage: storage)
    }

    private func validate(_ binding: WidgetSecretBinding, for item: WidgetSecretItem, in scope: WidgetSecretScope) throws {
        var value = try backend(scope, temporary: item.temporary).value(scope.home, item)
        defer { value.resetBytes(in: value.indices) }
        let source = binding.source
        let metadata = [binding.destination, source.name, source.widgetID, source.digest] + source.fields
        guard Self.bearer(value), !metadata.contains(where: { Data($0.utf8).range(of: value) != nil })
        else { throw WidgetSecretError.invalidBinding }
    }

    @discardableResult
    func revoke(_ record: WidgetSecretRecord, in scope: WidgetSecretScope) async throws -> WidgetSecretRecord {
        let item = try current(record, scope)
        let replacement = item.replacing()
        try backend(scope, temporary: item.temporary).update(scope.home, item, to: replacement, value: nil)
        await changed(item, replacement)
        return replacement.record(in: scope, storage: storage)
    }

    func delete(_ record: WidgetSecretRecord, in scope: WidgetSecretScope) async throws {
        let item = try current(record, scope)
        let target = try backend(scope, temporary: item.temporary)
        try checkingRevision { try target.delete(scope.home, item) }
        await changed(item)
    }

    private func changed(_ item: WidgetSecretItem? = nil, _ replacement: WidgetSecretItem? = nil) async {
        let sources = [item?.binding?.source, replacement?.binding?.source].compactMap { $0 }
        await retire(item.map { [$0] } ?? [], affectedWidgets: sources)
    }

    // Every record revision retires pending authority and refreshes Settings.
    // Only a widget connection or credential change should remount its frame.
    private func retire(_ items: [WidgetSecretItem], affectedWidgets sources: [WidgetSecretSource]) async {
        repair = nil
        let revisions = Set(items.map(\.revision))
        for request in pending.values where revisions.contains(request.revision) { request.authorization.input.discard() }
        await post(sources)
    }

    private func post(_ sources: [WidgetSecretSource]) async {
        await MainActor.run {
            NotificationCenter.default.post(name: .widgetSecretVaultDidChange, object: self,
                                            userInfo: ["sources": sources])
        }
    }

    private func authorized(_ source: WidgetSecretSource, _ scope: WidgetSecretScope) throws -> WidgetSecretItem {
        guard let principal = scope.principal, source.valid else { throw WidgetSecretError.unauthorized }
        let matches = try items(scope).filter { $0.principal == principal && $0.binding?.source == source }
        guard matches.count == 1, let item = matches.first else { throw WidgetSecretError.unauthorized }
        return item
    }

    func read(_ source: WidgetSecretSource, in scope: WidgetSecretScope, via transport: WidgetSecretTransport) async throws -> Data {
        let item = try authorized(source, scope)
        guard let binding = item.binding else { throw WidgetSecretError.unauthorized }
        let authorization = try authorization(for: item, in: scope)
        let request = UUID()
        let lease = epoch
        pending[request] = (item.revision, authorization)
        defer {
            authorization.input.discard()
            pending[request] = nil
        }
        try Task.checkCancellation()
        let output: Data
        do {
            output = try await transport.read(binding: binding, revision: item.revision, bearer: authorization)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WidgetSecretError.unauthorized
        }
        guard lease == epoch, try authorized(source, scope) == item else { throw WidgetSecretError.unauthorized }
        return output
    }

    private func authorization(for item: WidgetSecretItem, in scope: WidgetSecretScope) throws -> WidgetSecretAuthorization {
        var value = try backend(scope, temporary: item.temporary).value(scope.home, item)
        defer { value.resetBytes(in: value.indices) }
        guard Self.bearer(value) else { throw WidgetSecretError.unauthorized }
        return WidgetSecretAuthorization(value, scope: scope)
    }
}

extension WidgetSecretVault {
    /// Status never asks for credentials. Explicit setup and unlock are the
    /// only paths to reading an archive with its passphrase.
    func status(in scope: WidgetSecretScope) -> WidgetSecretStatus {
        guard scope.valid else { return .unavailable }
        switch storage {
        case .unavailable: return .unavailable
        case .keychain: return .keychain
        case .session: return .session
        case .archive:
            guard let encrypted else { return .unavailable }
            if encrypted.scope?.sharesVault(with: scope) == true {
                do {
                    _ = try backend(scope)
                    return .unlocked
                } catch { return .locked }
            }
            do { return try encrypted.exists(scope.home) ? .locked : .needsSetup }
            catch { return .unavailable }
        }
    }

    func setup(password: WidgetSecretInput, confirmation: WidgetSecretInput, in scope: WidgetSecretScope) async throws {
        try open(password, confirming: confirmation, in: scope)
        await changed()
    }

    func unlock(password: WidgetSecretInput, in scope: WidgetSecretScope) async throws {
        try open(password, confirming: nil, in: scope)
        await changed()
    }

    private func open(_ password: WidgetSecretInput, confirming confirmation: WidgetSecretInput?,
                      in scope: WidgetSecretScope) throws {
        defer {
            password.discard()
            confirmation?.discard()
        }
        try Task.checkCancellation()
        guard let encrypted, scope.valid else { throw WidgetSecretError.unavailable }
        guard var bytes = try? password.take() else { throw WidgetSecretError.passphrase }
        defer { bytes.resetBytes(in: bytes.indices) }
        guard (20...256).contains(bytes.count), !bytes.contains(0), let text = String(data: bytes, encoding: .utf8),
              !text.allSatisfy(\.isWhitespace) else { throw WidgetSecretError.passphrase }
        if let confirmation {
            guard var copy = try? confirmation.take() else { throw WidgetSecretError.mismatch }
            defer { copy.resetBytes(in: copy.indices) }
            guard copy == bytes else { throw WidgetSecretError.mismatch }
        }
        try encrypted.open(scope, password: bytes, creating: confirmation != nil)
    }

    // User-triggered and system lock both invalidate in-flight delivery.
    // Independent temporary saves live until quit, and do not enter the archive.
    private func invalidate() -> [WidgetSecretSource] {
        epoch = UUID()
        repair = nil
        reviews.invalidate()
        for request in pending.values { request.authorization.input.discard() }
        pending.removeAll()
        return encrypted?.lock() ?? []
    }

    func lock() async {
        await post(invalidate())
    }

    func reconcile(_ scope: WidgetSecretScope?) async {
        if repair?.scope != scope { repair = nil }
        if let active = encrypted?.scope, scope?.sharesVault(with: active) != true {
            await lock()
        } else if reviews.changedScope(scope) || pending.values.contains(where: { $0.authorization.scope != scope }) {
            epoch = UUID()
            reviews.invalidate()
            for request in pending.values { request.authorization.input.discard() }
            pending.removeAll()
        }
    }
}

extension WidgetSecretVault {
    /// Issue a confirmation ticket only for the currently open archive with
    /// damaged permission storage. Any edit, lock or session switch retires it.
    func agentPermissionRepair(in scope: WidgetSecretScope) -> UUID? {
        guard let encrypted, (try? backend(scope)) != nil, encrypted.needsRepair else { return nil }
        if let repair, repair.scope == scope { return repair.id }
        let id = UUID()
        repair = (id, scope)
        return id
    }

    func repairAgentPermissions(_ ticket: UUID, in scope: WidgetSecretScope) async throws {
        guard let encrypted, repair?.id == ticket, repair?.scope == scope, encrypted.needsRepair
        else { throw WidgetSecretError.stale }
        let previous = try backend(scope).list(scope.home)
        repair = nil
        do { try checkingRevision { try encrypted.repairPermissions(scope.home) } }
        catch {
            await post([])
            throw error
        }
        await retire(previous, affectedWidgets: [])
    }

    func listAgentPermissions(for record: WidgetSecretRecord, in scope: WidgetSecretScope) throws -> [WidgetSecretPermission] {
        try current(record, scope).policy?.permissions(in: scope) ?? []
    }

    /// Remove preferences for this credential across sessions without
    /// disclosing which other accounts or actors had a saved preference.
    func forgetAllAgentPermissions(for record: WidgetSecretRecord, in scope: WidgetSecretScope) async throws {
        let item = try current(record, scope)
        let replacement = item.replacingPolicy(nil)
        let target = try backend(scope, temporary: item.temporary)
        try checkingRevision {
            if let archive = target as? WidgetEncryptedSecrets {
                try archive.forgetPermissions(scope.home, item, to: replacement)
            } else {
                try target.update(scope.home, item, to: replacement, value: nil)
            }
        }
        await retire([item], affectedWidgets: [])
    }

    func setMode(_ mode: WidgetSecretPermissionMode, for permission: WidgetSecretPermission,
                 record: WidgetSecretRecord, in scope: WidgetSecretScope) async throws {
        let item = try current(record, scope)
        guard let policy = item.policy else { throw WidgetSecretError.stale }
        let next = try policy.changing(permission, to: mode, in: scope)
        if mode == .always {
            try validateAction(permit: permission.requester, recipient: permission.recipient, for: item, in: scope)
        }
        _ = try persist(next, for: item, in: scope)
        await retire([item], affectedWidgets: [])
    }

    func revoke(_ permission: WidgetSecretPermission, record: WidgetSecretRecord, in scope: WidgetSecretScope) async throws {
        let item = try current(record, scope)
        guard let policy = item.policy else { throw WidgetSecretError.stale }
        let next = try policy.removing(permission, in: scope)
        _ = try persist(next, for: item, in: scope)
        await retire([item], affectedWidgets: [])
    }

    private func persist(_ policy: WidgetSecretPolicy?, for item: WidgetSecretItem,
                         in scope: WidgetSecretScope) throws -> WidgetSecretItem {
        let replacement = item.replacingPolicy(policy)
        let target = try backend(scope, temporary: item.temporary)
        try checkingRevision { try target.update(scope.home, item, to: replacement, value: nil) }
        return replacement
    }

    // The alias selects exactly one credential. It never selects a recipient
    // or bypasses the current main account and authenticated requester.
    private func actionItem(_ alias: String, requestID: String, requester: SecretActionRequester,
                            in scope: WidgetSecretScope) throws -> WidgetSecretItem {
        guard scope.principal != nil, requester.valid, Self.validAlias(alias),
              SecretActionReviews.validRequestID(requestID) else { throw WidgetSecretError.unauthorized }
        guard let item = try items(scope).first(where: { $0.alias == alias }) else { throw WidgetSecretError.unavailable }
        return item
    }

    private func validateAction(permit requester: SecretActionRequester, recipient: SecretActionRecipient,
                                for item: WidgetSecretItem, in scope: WidgetSecretScope) throws {
        guard scope.principal != nil, requester.valid, recipient.valid else { throw WidgetSecretError.unauthorized }
        let labels: [String]
        switch recipient {
        case .https(let url):
            guard item.bearer else { throw WidgetSecretError.invalidBinding }
            labels = [requester.name, url]
        case .local(let program):
            guard requester.permission == "full_access", program.isCurrent else { throw WidgetSecretError.unauthorized }
            labels = [requester.name, program.path, program.sha256]
        }
        var value = try backend(scope, temporary: item.temporary).value(scope.home, item)
        defer { value.resetBytes(in: value.indices) }
        try Self.validate(value, alias: item.alias)
        if case .https = recipient, !Self.bearer(value) { throw WidgetSecretError.invalidBinding }
        guard !labels.contains(where: { Data($0.utf8).range(of: value) != nil }) else { throw WidgetSecretError.invalidBinding }
    }

    func agentAction(alias: String, recipient: SecretActionRecipient, requestID: String, requester: SecretActionRequester,
                     in scope: WidgetSecretScope) throws -> SecretActionReview {
        let item = try actionItem(alias, requestID: requestID, requester: requester, in: scope)
        try validateAction(permit: requester, recipient: recipient, for: item, in: scope)
        return try reviews.issue(requestID, for: item.record(in: scope, storage: storage), credentialID: item.credentialID,
                                 requester: requester, recipient: recipient, automatic: false)
    }

    /// A remembered Ask preference is a suggestion only. No prompt, unlock,
    /// fallback to another action or credential is allowed during this lookup.
    func savedAgentAction(alias: String, requestID: String, requester: SecretActionRequester,
                          in scope: WidgetSecretScope) throws -> SecretActionReview? {
        let item = try actionItem(alias, requestID: requestID, requester: requester, in: scope)
        guard let permission = item.policy?.permission(for: requester, in: scope) else { return nil }
        try validateAction(permit: requester, recipient: permission.recipient, for: item, in: scope)
        return try reviews.issue(requestID, for: item.record(in: scope, storage: storage), credentialID: item.credentialID,
                                 requester: requester, recipient: permission.recipient, automatic: permission.mode == .always)
    }

    private func checkedItem(_ review: SecretActionReview) throws -> WidgetSecretItem {
        let item = try current(reviews.record(review), review.scope)
        guard item.credentialID == review.credentialRevision else { throw WidgetSecretError.stale }
        if review.requiredApproval == .saved {
            guard let permission = item.policy?.permission(for: review.requester, in: review.scope),
                  permission.mode == .always, permission.recipient == review.recipient
            else { throw WidgetSecretError.unauthorized }
        }
        return item
    }

    func isCurrent(_ review: SecretActionReview) -> Bool {
        !Task.isCancelled && (try? checkedItem(review)) != nil
    }

    private func remember(_ review: SecretActionReview, approval: SecretActionApproval,
                          for item: WidgetSecretItem) throws -> WidgetSecretItem {
        if approval == .saved { return item }
        if approval == .once, !item.temporary, item.policy == nil, encrypted?.canRemember == false {
            // A missing secure preference store must never turn an explicit
            // one-use request into durable authority.
            return item
        }
        let scope = review.scope
        let mode: WidgetSecretPermissionMode = approval == .always ? .always : .ask
        let policy = try item.policy ?? WidgetSecretPolicy(alias: item.alias, credentialID: item.credentialID, in: scope)
        if let existing = policy.permission(for: review.requester, in: scope),
           existing.mode == mode, existing.recipient == review.recipient { return item }
        let next: WidgetSecretPolicy
        do {
            next = try policy.remembering(review.requester, recipient: review.recipient, mode: mode, in: scope)
        } catch WidgetSecretError.permissionLimit where approval == .once {
            // A full preferences list cannot widen a one-time authorization.
            return item
        }
        let replacement = try persist(next, for: item, in: scope)
        reviews.updated(review, record: replacement.record(in: scope, storage: storage))
        return replacement
    }

    /// Confirm the exact native claim before changing preferences. Consume the
    /// review before yielding so a repeated click cannot dispatch a second use.
    func perform(_ review: SecretActionReview, approval: SecretActionApproval,
                 via transport: SecretActionTransport) async throws -> SecretActionResult {
        try reviews.claim(review, approval: approval)
        defer { reviews.finish(review) }
        guard await transport.authorizes(review, approval: approval) else { throw WidgetSecretError.unauthorized }
        let original = try checkedItem(review)
        try validateAction(permit: review.requester, recipient: review.recipient, for: original, in: review.scope)
        // Verifying a selected program can take time. Recheck the live claim,
        // foreground authority and exact item before changing a preference.
        guard await transport.authorizes(review, approval: approval),
              try checkedItem(review) == original else { throw WidgetSecretError.stale }
        let approved = try remember(review, approval: approval, for: original)
        if original != approved { await retire([original], affectedWidgets: []) }
        guard await transport.authorizes(review, approval: approval),
              try checkedItem(review) == approved else { throw WidgetSecretError.stale }
        let authorization = try agentAuthorization(approved, review: review)
        let request = UUID()
        pending[request] = (approved.revision, authorization)
        defer {
            authorization.input.discard()
            pending[request] = nil
        }
        let result: SecretActionResult
        do {
            result = try await transport.execute(review: review, bearer: authorization)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WidgetSecretError.unauthorized
        }
        try Task.checkCancellation()
        guard result != .succeeded || authorization.wasDelivered,
              try checkedItem(review) == approved else { throw WidgetSecretError.stale }
        return result
    }

    private func agentAuthorization(_ item: WidgetSecretItem, review: SecretActionReview) throws -> WidgetSecretAuthorization {
        let scope = review.scope
        var value = try backend(scope, temporary: item.temporary).value(scope.home, item)
        defer { value.resetBytes(in: value.indices) }
        try Self.validate(value, alias: item.alias)
        if case .https = review.recipient, !Self.bearer(value) { throw WidgetSecretError.unauthorized }
        return WidgetSecretAuthorization(value, scope: scope, action: (self, review))
    }
}
