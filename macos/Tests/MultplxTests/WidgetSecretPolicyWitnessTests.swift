import Foundation
import Testing
@testable import Multplx

/// Private fixtures only. The primary vault is never opened and the separate
/// archive uses a disposable passphrase generated independently in each test.
private final class WitnessFixture {
    let root: URL
    let password = Data(UUID().uuidString.utf8)
    let home = "fixture"
    var vault: WidgetSecretArchive { archive("Application Support") }
    var separate: WidgetSecretArchive { archive("Caches") }

    private func archive(_ parent: String) -> WidgetSecretArchive {
        let folder = root.appending(path: parent, directoryHint: .isDirectory)
        return WidgetSecretArchive(directory: folder.appending(path: "vault", directoryHint: .isDirectory),
                                   createCacheRoot: parent == "Caches")
    }
    var file: URL { separate.directory.appending(path: "vault.aea") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        for name in ["", "Application Support", "Caches"] {
            let folder = name.isEmpty ? root : root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func open(_ expected: UUID?, creating: Bool = false) throws -> WidgetSecretPolicyWitness {
        try .open(for: vault, storage: separate, home: home, password: password, expected: expected, creating: creating)
    }
}

struct WidgetSecretPolicyWitnessTests {
    @Test func freshProfileWithoutCachesCanRememberButEvictionCannotRestoreOldGrants() throws {
        let lab = try WitnessFixture()
        let caches = lab.separate.directory.deletingLastPathComponent()
        try FileManager.default.removeItem(at: caches)
        let setup = try lab.open(nil, creating: true)
        try #require(setup.canRemember && !setup.needsRepair)
        let token = try #require(try setup.advancing(password: lab.password).token)
        #expect(try lab.open(token).matches)
        try FileManager.default.removeItem(at: caches)
        let evicted = try lab.open(token)
        #expect(!evicted.matches && evicted.requiresAdvance)
    }

    @Test func cacheProvisioningRefusesLinksAndUntrustedParents() throws {
        let lab = try WitnessFixture()
        let fm = FileManager.default
        let caches = lab.separate.directory.deletingLastPathComponent()
        try fm.removeItem(at: caches)
        try fm.createSymbolicLink(at: caches, withDestinationURL: lab.vault.directory.deletingLastPathComponent())
        #expect(try lab.open(nil, creating: true).needsRepair)
        #expect(!fm.fileExists(atPath: lab.vault.directory.path))
        try fm.removeItem(at: caches)
        try fm.setAttributes([.posixPermissions: 0o720], ofItemAtPath: lab.root.path)
        #expect(try lab.open(nil, creating: true).needsRepair)
        #expect(!fm.fileExists(atPath: caches.path))
    }

    @Test func relaunchMatchesOnlyTheCurrentEncryptedRevision() throws {
        let lab = try WitnessFixture()
        let empty = try lab.open(nil, creating: true)
        #expect(!empty.matches && !empty.requiresAdvance && empty.canRemember)
        #expect(try !lab.separate.exists())
        let approved = try empty.advancing(password: lab.password)
        let original = try Data(contentsOf: lab.file)
        let token = try #require(approved.token)
        let protected = original.range(of: Data(token.uuidString.utf8)) == nil && original.range(of: lab.password) == nil
        #expect(protected)
        #expect(throws: WidgetSecretError.changed) { try empty.check() }
        let current = try lab.open(token)
        #expect(current.matches && current.requiresAdvance)
        try current.check()
        let unchanged = try Data(contentsOf: lab.file) == original
        #expect(unchanged)

        // Advance before the main write. A crash now leaves the old document
        // intact, but reopening that document cannot reactivate the old grant.
        let revoked = try current.advancing(password: lab.password)
        #expect(throws: WidgetSecretArchiveError.conflict) { try current.check() }
        #expect(throws: WidgetSecretArchiveError.conflict) { try approved.advancing(password: lab.password) }
        let stale = try lab.open(token)
        #expect(!stale.matches && stale.requiresAdvance)
        #expect(try lab.open(revoked.token).matches)
        // Conversely, restoring the previous companion alone cannot authorize
        // the latest document either.
        try original.write(to: lab.file)
        #expect(try !lab.open(revoked.token).matches)
        #expect(try !lab.vault.exists())
    }

    @Test func lossForcesReviewAndNewSetupRetiresAnOrphanedRevision() throws {
        let lab = try WitnessFixture()
        let original = try lab.open(nil).advancing(password: lab.password)
        let replacement = try lab.open(nil, creating: true)
        #expect(replacement.matches && replacement.token != original.token)
        #expect(try !lab.open(original.token).matches)
        try FileManager.default.removeItem(at: lab.file)
        let missing = try lab.open(replacement.token)
        #expect(!missing.matches && missing.requiresAdvance)
        let fresh = try missing.advancing(password: lab.password)
        #expect(fresh.matches && fresh.token != replacement.token)
        #expect(try !lab.open(replacement.token).matches)
    }

    @Test func unreadableOrWrongWorkspaceCannotAuthorizeOrOverwrite() throws {
        let lab = try WitnessFixture()
        let original = try lab.open(nil).advancing(password: lab.password)
        let wrong = try WidgetSecretPolicyWitness.open(for: lab.vault, storage: lab.separate, home: "other",
                                                       password: lab.password, expected: original.token)
        #expect(!wrong.matches && wrong.requiresAdvance && !wrong.canRemember)
        #expect(throws: WidgetSecretError.unavailable) { try wrong.advancing(password: lab.password) }
        try original.check()

        try Data([1, 2, 3]).write(to: lab.file)
        let damaged = try lab.open(original.token)
        #expect(!damaged.matches && damaged.requiresAdvance && !damaged.canRemember)
        #expect(throws: WidgetSecretError.unavailable) { try damaged.advancing(password: lab.password) }
        #expect(try lab.open(nil, creating: true).needsRepair)
        let untouched = try Data(contentsOf: lab.file) == Data([1, 2, 3])
        #expect(untouched)
    }


    @Test func confirmedResetChecksBothArchivesAndRetainsUnreadableBytes() throws {
        let lab = try WitnessFixture()
        let revision = try lab.vault.write(Data([1]), home: lab.home, password: lab.password, replacing: nil)
        let original = try lab.open(nil).advancing(password: lab.password)
        let readable = try Data(contentsOf: lab.file)
        let broken = Data([1, 2, 3])
        try broken.write(to: lab.file)
        let blocked = try lab.open(original.token)
        #expect(blocked.needsRepair && !blocked.matches)
        #expect(throws: WidgetSecretArchiveError.conflict) {
            try blocked.repairing(password: lab.password, vaultRevision: Data())
        }
        try readable.write(to: lab.file)
        #expect(throws: WidgetSecretArchiveError.conflict) {
            try blocked.repairing(password: lab.password, vaultRevision: revision)
        }
        try original.check()
        try broken.write(to: lab.file)
        let fresh = try lab.open(original.token).repairing(password: lab.password, vaultRevision: revision)
        #expect(!fresh.needsRepair && fresh.matches && fresh.token != original.token)
        #expect(try !lab.open(original.token).matches)
        #expect(try lab.open(fresh.token).matches)
        try lab.vault.check(revision: revision)
        let files = try FileManager.default.contentsOfDirectory(at: lab.separate.directory, includingPropertiesForKeys: nil)
        let retained = files.contains { $0.lastPathComponent.hasPrefix("disabled-") && (try? Data(contentsOf: $0)) == broken }
        #expect(retained)
    }
}
