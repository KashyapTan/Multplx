import Foundation

/// Test archives can inject a separate backing without touching app storage.
protocol WidgetSecretWitnessProvider: Sendable {
    var witnessStore: any WidgetSecretArchiveBacking { get }
}

/// A restored password-protected vault must not reinstate a revoked grant.
/// Protect an independent random revision with Apple Encrypted Archive under
/// a distinct purpose and the same unlock passphrase. The companion contains
/// no aliases, preferences, values or keys. The app keeps it outside the vault
/// in Caches. Loss or mismatch discards preferences and requires fresh review.
///
/// This detects restoration of either archive alone. Restoring both matching
/// encrypted files together is indistinguishable from the original state
/// without trusted monotonic storage on an unprovisioned build.
struct WidgetSecretPolicyWitness: WidgetSecretRedacted, Sendable {
    private let backing: (any WidgetSecretArchiveBacking)?
    private let domain: String
    private let revision: Data?
    let token: UUID?
    private var damage: WidgetSecretArchive.DamagedCompanion?

    // A rotation or deletion must retire the previous marker even on a
    // mismatched unlock. A temporarily unreadable witness could reappear.
    let requiresAdvance: Bool
    var canRemember: Bool { backing != nil }
    var needsRepair: Bool { requiresAdvance && !canRemember }
    var matches: Bool { token != nil }

    static func open(for archive: any WidgetSecretArchiveBacking,
                     storage: (any WidgetSecretArchiveBacking)? = nil,
                     home: String, password: Data, expected: UUID?,
                     creating: Bool = false) throws -> Self {
        let domain = WidgetSecretArchive.permissionPrefix + home
        guard let backing = storage ?? companion(for: archive) else {
            return Self(backing: nil, domain: domain, revision: nil, token: nil, requiresAdvance: expected != nil)
        }
        do {
            guard try backing.exists() else {
                return Self(backing: backing, domain: domain, revision: nil, token: nil, requiresAdvance: expected != nil)
            }
            let opened = try backing.read(home: domain, password: password)
            guard let marker = WidgetSecretArchive.permissionMarker(opened.payload) else {
                throw WidgetSecretError.unavailable
            }
            try backing.check(revision: opened.revision)
            let current = Self(backing: backing, domain: domain, revision: opened.revision,
                               token: marker == expected ? marker : nil, requiresAdvance: true)
            // Explicit setup must retire an orphaned revision even if no
            // permissions have been set on the replacement vault yet.
            return creating ? try current.advancing(password: password) : current
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A damaged companion must not prevent recovery of saved values.
            // Pin it for a separately confirmed reset, without changing it.
            var blocked = Self(backing: nil, domain: domain, revision: nil, token: nil, requiresAdvance: true)
            if let vault = archive as? WidgetSecretArchive, let companion = backing as? WidgetSecretArchive {
                blocked.damage = try? companion.damagedCompanion(of: vault, home: domain, password: password)
            }
            return blocked
        }
    }

    private static func companion(for archive: any WidgetSecretArchiveBacking) -> (any WidgetSecretArchiveBacking)? {
        if let provider = archive as? any WidgetSecretWitnessProvider { return provider.witnessStore }
        // Isolated directory vaults keep both archives inside the supplied
        // test parent. Application vaults supply a separate Caches backing.
        guard let archive = archive as? WidgetSecretArchive else { return nil }
        let directory = archive.directory
        let sibling = directory.deletingLastPathComponent()
            .appending(path: directory.lastPathComponent + ".permissions", directoryHint: .isDirectory)
        return WidgetSecretArchive(directory: sibling)
    }

    func check() throws {
        guard let backing else { return }
        if let revision {
            try backing.check(revision: revision)
        } else if try backing.exists() {
            throw WidgetSecretError.changed
        }
    }

    /// Called only after an explicit reset of all saved agent permissions in
    /// this vault. A partial reset leaves no authority in the old document.
    func repairing(password: Data, vaultRevision: Data) throws -> Self {
        guard needsRepair, let damage else { throw WidgetSecretError.unavailable }
        let archive = try damage.retire(password: password, vaultRevision: vaultRevision)
        let empty = Self(backing: archive, domain: domain, revision: nil, token: nil, requiresAdvance: true)
        return try empty.advancing(password: password)
    }

    /// Compare and advance **before** committing a policy change in the main
    /// vault. A failed second write then invalidates the old preferences on
    /// reopen. No inactive permission can become active after a partial write.
    func advancing(password: Data) throws -> Self {
        guard let backing else { throw WidgetSecretError.unavailable }
        let fresh = UUID()
        let next = try backing.write(Data(fresh.uuidString.utf8), home: domain, password: password, replacing: revision)
        return Self(backing: backing, domain: domain, revision: next, token: fresh, requiresAdvance: true)
    }
}
