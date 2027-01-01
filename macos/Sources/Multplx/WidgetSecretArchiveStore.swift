import Foundation
import os

protocol WidgetSecretArchiveBacking: Sendable {
    func exists() throws -> Bool
    func read(home: String, password: Data) throws -> (payload: Data, revision: Data)
    func write(_ payload: Data, home: String, password: Data, replacing: Data?) throws -> Data
    func check(revision: Data) throws
}

extension WidgetSecretArchive: WidgetSecretArchiveBacking {}

extension WidgetSecretVault {
    static func encrypted(directory: URL) -> WidgetSecretVault {
        encrypted(using: WidgetSecretArchive(directory: directory))
    }

    static func encrypted(using archive: any WidgetSecretArchiveBacking) -> WidgetSecretVault {
        WidgetSecretVault(storage: .archive, store: WidgetEncryptedSecrets { _ in archive })
    }

    static func encryptedApplication(id: String) -> WidgetSecretVault {
        // This location is separate from the workspace, host state and app
        // bundle. Rebuilding a given channel does not move the user's vault.
        guard ["com.kashyaptan.multplx.dev", "com.kashyaptan.multplx.brew"].contains(id),
              Bundle.main.bundleIdentifier == id else { return WidgetSecretVault(storage: .unavailable, store: nil) }
        @Sendable func archive(_ home: String, in location: FileManager.SearchPathDirectory) throws -> WidgetSecretArchive {
            guard let base = FileManager.default.urls(for: location, in: .userDomainMask).first
            else { throw WidgetSecretError.unavailable }
            let suffix = home.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
            let directory = base.appending(path: id + ".secrets." + suffix, directoryHint: .isDirectory)
            return WidgetSecretArchive(directory: directory, createCacheRoot: location == .cachesDirectory)
        }
        let storage = WidgetEncryptedSecrets(
            witnessLocation: { try archive($0, in: .cachesDirectory) },
            location: { try archive($0, in: .applicationSupportDirectory) }
        )
        return WidgetSecretVault(storage: .archive, store: storage)
    }
}

/// Widget grants and in-flight reviews stay in memory. An encrypted agent
/// preference can resume only with its independent authenticated witness.
/// Losing either copy, including cache eviction, invalidates those preferences.
final class WidgetEncryptedSecrets: WidgetSecretStore, WidgetSecretRedacted {
    private struct Document: Codable, WidgetSecretRedacted {
        struct Entry: Codable, WidgetSecretRedacted {
            let id: UUID
            let alias: String
            let value: Data
            let generation: UUID?
            // Keep future preference formats from making the credential
            // inaccessible to an older application.
            let policy: Data?
        }

        let version: Int
        let entries: [Entry]
        let witness: UUID?
    }

    private struct Entry: Sendable, WidgetSecretRedacted {
        let item: WidgetSecretItem
        var value: Data
    }

    private struct Session: Sendable, WidgetSecretRedacted {
        let scope: WidgetSecretScope
        let archive: any WidgetSecretArchiveBacking
        var password: Data
        var revision: Data
        var witness: WidgetSecretPolicyWitness
        var entries: [String: Entry]
    }

    private let location: @Sendable (String) throws -> any WidgetSecretArchiveBacking
    private let witnessLocation: (@Sendable (String) throws -> any WidgetSecretArchiveBacking)?
    private let session = OSAllocatedUnfairLock<Session?>(initialState: nil)

    fileprivate init(witnessLocation: (@Sendable (String) throws -> any WidgetSecretArchiveBacking)? = nil,
                     location: @escaping @Sendable (String) throws -> any WidgetSecretArchiveBacking) {
        self.witnessLocation = witnessLocation
        self.location = location
    }

    var scope: WidgetSecretScope? { session.withLock { $0?.scope } }
    var canRemember: Bool { session.withLock { $0?.witness.canRemember == true } }
    var needsRepair: Bool { session.withLock { $0?.witness.needsRepair == true } }

    func exists(_ home: String) throws -> Bool { try location(home).exists() }

    func check() throws {
        if let active = session.withLock({ $0 }) {
            do {
                try active.archive.check(revision: active.revision)
                try active.witness.check()
            } catch { throw WidgetSecretError.changed }
        }
    }

    func lock() -> [WidgetSecretSource] {
        session.withLock { state in
            guard var active = state else { return [] }
            state = nil
            active.password.resetBytes(in: active.password.indices)
            for key in Array(active.entries.keys) {
                if let indices = active.entries[key]?.value.indices {
                    active.entries[key]?.value.resetBytes(in: indices)
                }
            }
            return active.entries.values.compactMap { $0.item.binding?.source }
        }
    }

    func open(_ scope: WidgetSecretScope, password: Data, creating: Bool) throws {
        guard self.scope == nil else { throw WidgetSecretError.stale }
        do {
            let archive = try location(scope.home)
            let storage = try witnessLocation?(scope.home)
            let next: Session
            if creating {
                guard try !archive.exists() else { throw WidgetSecretArchiveError.conflict }
                let witness: WidgetSecretPolicyWitness
                do {
                    witness = try WidgetSecretPolicyWitness.open(for: archive, storage: storage, home: scope.home,
                                                                 password: password, expected: nil, creating: true)
                } catch WidgetSecretError.unavailable { throw WidgetSecretError.permissionStorage }
                var payload = try encode([:], witness: witness.token)
                defer { payload.resetBytes(in: payload.indices) }
                let revision = try archive.write(payload, home: scope.home, password: password, replacing: nil)
                next = Session(scope: scope, archive: archive, password: password, revision: revision,
                               witness: witness, entries: [:])
            } else {
                var opened = try archive.read(home: scope.home, password: password)
                defer { opened.payload.resetBytes(in: opened.payload.indices) }
                let document = try decode(opened.payload)
                let witness = try WidgetSecretPolicyWitness.open(for: archive, storage: storage, home: scope.home,
                                                                 password: password, expected: document.witness)
                let entries = try restore(document, home: scope.home, acceptingPolicy: document.witness != nil && witness.matches)
                try archive.check(revision: opened.revision)
                try witness.check()
                next = Session(scope: scope, archive: archive, password: password, revision: opened.revision,
                               witness: witness, entries: entries)
            }
            try Task.checkCancellation()
            session.withLock { $0 = next }
        } catch is CancellationError { throw CancellationError() }
        catch WidgetSecretArchiveError.conflict { throw WidgetSecretError.changed }
        catch WidgetSecretArchiveError.unavailable { throw WidgetSecretError.unavailable }
        catch WidgetSecretError.unavailable { throw WidgetSecretError.unavailable }
        catch WidgetSecretError.permissionStorage { throw WidgetSecretError.permissionStorage }
        catch { throw WidgetSecretError.locked }
    }

    private func encode(_ entries: [String: Entry], witness: UUID?) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let records = try entries.values.sorted { $0.item.account < $1.item.account }.map { entry in
            let item = entry.item
            let policy = try item.policy.map { try encoder.encode($0) }
            return Document.Entry(id: item.id, alias: item.alias, value: entry.value,
                                  generation: item.generation, policy: policy)
        }
        guard let payload = try? encoder.encode(Document(version: 1, entries: records, witness: witness)),
              payload.count <= 2 * 1024 * 1024 else {
            throw WidgetSecretError.unavailable
        }
        return payload
    }

    private func decode(_ payload: Data) throws -> Document {
        guard payload.count <= 2 * 1024 * 1024,
              let document = try? PropertyListDecoder().decode(Document.self, from: payload),
              document.version == 1, document.entries.count <= 128,
              Set(document.entries.map(\.id)).count == document.entries.count else { throw WidgetSecretError.locked }
        return document
    }

    private func restore(_ document: Document, home: String, acceptingPolicy: Bool) throws -> [String: Entry] {
        var result: [String: Entry] = [:]
        for entry in document.entries {
            try WidgetSecretVault.validate(entry.value, alias: entry.alias)
            let policy: WidgetSecretPolicy?
            if acceptingPolicy, let bytes = entry.policy {
                policy = try? PropertyListDecoder().decode(WidgetSecretPolicy.self, from: bytes)
            } else { policy = nil }
            let valid = policy?.valid(alias: entry.alias, credentialID: entry.generation ?? entry.id, home: home) == true
            let item = WidgetSecretItem(id: entry.id, alias: entry.alias, revision: UUID(),
                                        bearer: WidgetSecretVault.bearer(entry.value), binding: nil, principal: nil,
                                        generation: entry.generation, policy: valid ? policy : nil)
            guard !item.temporary, result[item.account] == nil else { throw WidgetSecretError.locked }
            result[item.account] = Entry(item: item, value: entry.value)
        }
        return result
    }

    private func active(_ home: String) throws -> Session {
        guard let current = session.withLock({ $0 }), current.scope.home == home else { throw WidgetSecretError.locked }
        return current
    }

    func list(_ home: String) throws -> [WidgetSecretItem] {
        try active(home).entries.values.map(\.item)
    }

    /// Only the confirmed recovery path may replace a damaged companion.
    /// Never recover a permission by trusting the primary archive alone.
    func repairPermissions(_ home: String) throws {
        var next = try active(home)
        guard next.witness.needsRepair else { throw WidgetSecretError.stale }
        try check()
        do {
            next.witness = try next.witness.repairing(password: next.password, vaultRevision: next.revision)
        } catch WidgetSecretArchiveError.conflict { throw WidgetSecretError.changed }
        catch WidgetSecretError.changed { throw WidgetSecretError.changed }
        catch { throw WidgetSecretError.permissionStorage }
        do {
            try next.archive.check(revision: next.revision)
            try next.witness.check()
            next.entries = next.entries.mapValues { Entry(item: $0.item.replacingPolicy(nil), value: $0.value) }
            try persist(next)
        } catch { throw WidgetSecretError.changed }
    }

    func value(_ home: String, _ item: WidgetSecretItem) throws -> Data {
        guard let entry = try active(home).entries[item.account], entry.item == item else { throw WidgetSecretError.stale }
        return entry.value
    }

    // The archive owner atomically compares the previous ciphertext before
    // replacement. A failed write leaves the in-memory working copy unchanged.
    private func commit(_ proposed: Session, policyChanged: Bool = false) throws {
        var next = proposed
        // Revoke the old permission set before replacing the encrypted data.
        // A failed second write must invalidate both the live lease and the
        // permissions in the surviving archive on the next unlock.
        if policyChanged {
            try check()
            guard next.witness.canRemember else { throw WidgetSecretError.permissionStorage }
            do { next.witness = try next.witness.advancing(password: next.password) }
            catch { throw WidgetSecretError.changed }
        }
        do { try persist(next) }
        catch {
            if policyChanged { throw WidgetSecretError.changed }
            throw error
        }
    }

    private func persist(_ proposed: Session) throws {
        var next = proposed
        var payload = try encode(next.entries, witness: next.witness.token)
        defer { payload.resetBytes(in: payload.indices) }
        do {
            next.revision = try next.archive.write(payload, home: next.scope.home, password: next.password,
                                                  replacing: next.revision)
        } catch is CancellationError { throw CancellationError() }
        catch WidgetSecretArchiveError.conflict { throw WidgetSecretError.changed }
        catch { throw WidgetSecretError.unavailable }
        let committed = next
        session.withLock { $0 = committed }
    }

    func insert(_ home: String, _ item: WidgetSecretItem, _ value: Data) throws {
        var next = try active(home)
        guard next.password != value else { throw WidgetSecretError.invalidInput }
        guard next.entries[item.account] == nil else { throw WidgetSecretError.duplicate }
        next.entries[item.account] = Entry(item: item, value: value)
        try commit(next)
    }

    func update(_ home: String, _ item: WidgetSecretItem, to replacement: WidgetSecretItem, value: Data?) throws {
        try update(home, item, to: replacement, value: value, forgetting: false)
    }

    func forgetPermissions(_ home: String, _ item: WidgetSecretItem, to replacement: WidgetSecretItem) throws {
        try update(home, item, to: replacement, value: nil, forgetting: true)
    }

    private func update(_ home: String, _ item: WidgetSecretItem, to replacement: WidgetSecretItem,
                        value: Data?, forgetting: Bool) throws {
        var next = try active(home)
        guard next.password != value else { throw WidgetSecretError.invalidInput }
        guard let existing = next.entries[item.account], existing.item == item else { throw WidgetSecretError.stale }
        next.entries[item.account] = Entry(item: replacement, value: value ?? existing.value)
        if value != nil || item.policy != replacement.policy || forgetting {
            let needsAdvance = item.policy != replacement.policy || ((value != nil || forgetting) && next.witness.requiresAdvance)
            try commit(next, policyChanged: needsAdvance)
        } else {
            let updated = next
            session.withLock { $0 = updated }
        }
    }

    func delete(_ home: String, _ item: WidgetSecretItem) throws {
        var next = try active(home)
        guard next.entries[item.account]?.item == item else { throw WidgetSecretError.stale }
        next.entries[item.account] = nil
        try commit(next, policyChanged: item.policy != nil || next.witness.requiresAdvance)
    }
}
