import Foundation
import os
import Testing
@testable import Multplx

/// Only synthetic values. Each test uses a fresh, private directory and no
/// application defaults, credentials, Security client, user account or network.
private final class TestVaultFolder: Sendable {
    let root: URL
    let passphrase = UUID().uuidString
    let scope = WidgetSecretScope(homeID: "lab", ownerID: "first", sessionID: "main", account: "provider|fixture")
    var directory: URL { root.appending(path: "fixture", directoryHint: .isDirectory) }
    var file: URL { directory.appending(path: "vault.aea") }
    var binding: WidgetSecretBinding {
        let source = WidgetSecretSource(widgetID: "example", version: 2, generation: 4, digest: String(repeating: "f", count: 64),
                                        name: "private.stats", fields: ["count", "isOpen"])
        return WidgetSecretBinding(source: source, destination: "https://stats.example.org/reading")
    }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func open() -> WidgetSecretVault { .encrypted(directory: directory) }
    func input() -> WidgetSecretInput { WidgetSecretInput(passphrase) }

    func setup(_ vault: WidgetSecretVault) async throws {
        try await vault.setup(password: input(), confirmation: input(), in: scope)
    }
}

private struct FaultingVaultArchive: WidgetSecretArchiveBacking, WidgetSecretWitnessProvider {
    let archive: WidgetSecretArchive
    let fault = OSAllocatedUnfairLock<WidgetSecretArchiveError?>(initialState: nil)

    var witnessStore: any WidgetSecretArchiveBacking {
        let path = archive.directory
        return WidgetSecretArchive(directory: path.deletingLastPathComponent().appending(path: path.lastPathComponent + ".permissions"))
    }

    func exists() throws -> Bool { try archive.exists() }

    func check(revision: Data) throws { try archive.check(revision: revision) }

    func read(home: String, password: Data) throws -> (payload: Data, revision: Data) {
        try archive.read(home: home, password: password)
    }

    func write(_ payload: Data, home: String, password: Data, replacing: Data?) throws -> Data {
        if let issue = fault.withLock({ $0 }) { throw issue }
        return try archive.write(payload, home: home, password: password, replacing: replacing)
    }
}

struct WidgetSecretVaultArchiveTests {
    private let requester = SecretActionRequester(principal: String(repeating: "a", count: 64),
                                                   permission: "workspace_edit", name: "Agent")

    // Simulate a previous release's binary document independently of the
    // actor and without granting a test-only authorization entry point.
    private func seed(_ lab: TestVaultFolder, mode: WidgetSecretPermissionMode = .always,
                      unknownPolicy: Bool = false) throws {
        let archive = WidgetSecretArchive(directory: lab.directory)
        let home = lab.scope.home
        let pass = Data(lab.passphrase.utf8)
        let witness = try WidgetSecretPolicyWitness.open(for: archive, home: home, password: pass, expected: nil)
            .advancing(password: pass)
        let token = try #require(witness.token)
        let generation = UUID()
        let policy = try WidgetSecretPolicy(alias: "work", credentialID: generation, in: lab.scope)
            .remembering(requester, recipient: .https(lab.binding.destination), mode: mode, in: lab.scope)
        let encoded = try PropertyListEncoder().encode(policy)
        let entry: [String: Any] = [
            "id": UUID().uuidString, "alias": "work", "generation": generation.uuidString,
            "value": Data(UUID().uuidString.utf8), "policy": unknownPolicy ? Data([0]) : encoded
        ]
        let document: [String: Any] = ["version": 1, "entries": [entry], "witness": token.uuidString]
        let payload = try PropertyListSerialization.data(fromPropertyList: document, format: .binary, options: 0)
        _ = try archive.write(payload, home: home, password: pass, replacing: nil)
    }

    private func restored(_ vault: WidgetSecretVault, lab: TestVaultFolder) async throws -> WidgetSecretRecord {
        try await vault.unlock(password: lab.input(), in: lab.scope)
        let entries = try await vault.list(in: lab.scope)
        return try #require(entries.first)
    }

    @Test func verifiedRememberedActionSurvivesRelaunchButOlderVaultCannotRestoreRevocation() async throws {
        let lab = try TestVaultFolder()
        try seed(lab, mode: .ask)
        let first = lab.open()
        let record = try await restored(first, lab: lab)
        let initial = try await first.listAgentPermissions(for: record, in: lab.scope)
        let ask = try #require(initial.first)
        try await first.setMode(.always, for: ask, record: record, in: lab.scope)
        let previous = try Data(contentsOf: lab.file)
        let protected = previous.range(of: Data(lab.binding.destination.utf8)) == nil
        #expect(protected)
        await first.lock()
        let next = lab.open()
        let owner = WidgetSecretScope(homeID: "lab", ownerID: "second", sessionID: "main", account: "provider|fixture")
        try await next.unlock(password: lab.input(), in: owner)
        let reopened = try await next.list(in: owner)
        let item = try #require(reopened.first)
        let current = try await next.listAgentPermissions(for: item, in: owner)
        let active = try #require(current.first)
        #expect(active.mode == .always && active.recipient == ask.recipient && active.id != ask.id)
        let review = try await next.savedAgentAction(alias: item.alias, requestID: String(repeating: "b", count: 32),
                                                     requester: requester, in: owner)
        #expect(review?.requiredApproval == .saved)
        try await next.revoke(active, record: item, in: owner)
        await next.lock()
        try previous.write(to: lab.file)
        let recovery = lab.open()
        let recovered = try await restored(recovery, lab: lab)
        #expect(recovered.id == item.id)
        #expect(try await recovery.listAgentPermissions(for: recovered, in: lab.scope).isEmpty)
    }

    @Test func partialPermissionWriteCannotLeavePriorAutomaticAccessActive() async throws {
        let lab = try TestVaultFolder()
        try seed(lab)
        let prior = try Data(contentsOf: lab.file)
        let failing = FaultingVaultArchive(archive: WidgetSecretArchive(directory: lab.directory))
        let vault = WidgetSecretVault.encrypted(using: failing)
        let item = try await restored(vault, lab: lab)
        let grants = try await vault.listAgentPermissions(for: item, in: lab.scope)
        let active = try #require(grants.first)
        failing.fault.withLock { $0 = .unavailable }
        await #expect(throws: WidgetSecretError.changed) {
            try await vault.revoke(active, record: item, in: lab.scope)
        }
        #expect(await vault.status(in: lab.scope) == .locked)
        let intact = try Data(contentsOf: lab.file) == prior
        #expect(intact)
        let fresh = lab.open()
        let recovered = try await restored(fresh, lab: lab)
        #expect(try await fresh.listAgentPermissions(for: recovered, in: lab.scope).isEmpty)
    }

    @Test func losingTheSeparateWitnessDisablesRememberedActionsWithoutLosingTheValue() async throws {
        let lab = try TestVaultFolder()
        try seed(lab)
        let vault = lab.open()
        let item = try await restored(vault, lab: lab)
        let review = try await vault.savedAgentAction(alias: item.alias, requestID: String(repeating: "b", count: 32),
                                                      requester: requester, in: lab.scope)
        let live = try #require(review)
        try FileManager.default.removeItem(at: lab.root.appending(path: "fixture.permissions/vault.aea"))
        #expect(!(await vault.isCurrent(live)))
        #expect(await vault.status(in: lab.scope) == .locked)
        let restored = try await restored(vault, lab: lab)
        #expect(restored.id == item.id && restored.revision != item.revision)
        #expect(try await vault.listAgentPermissions(for: restored, in: lab.scope).isEmpty)
    }

    @Test func unknownPreferenceFormatIsIgnoredWithoutLosingTheCredential() async throws {
        let lab = try TestVaultFolder()
        try seed(lab, unknownPolicy: true)
        let vault = lab.open()
        let item = try await restored(vault, lab: lab)
        #expect(item.canBind && item.alias == "work")
        #expect(try await vault.listAgentPermissions(for: item, in: lab.scope).isEmpty)
    }

    @Test func damagedCompanionRepairRequiresCurrentConfirmationAndPreservesCredentialsAndWidgetGrants() async throws {
        let lab = try TestVaultFolder()
        try seed(lab)
        let marker = lab.root.appending(path: "fixture.permissions/vault.aea")
        let original = try Data(contentsOf: marker)
        try Data(original.prefix(19)).write(to: marker)
        let vault = lab.open()
        #expect(await vault.agentPermissionRepair(in: lab.scope) == nil)
        let initial = try await restored(vault, lab: lab)
        let proposed = await vault.agentPermissionRepair(in: lab.scope)
        let old = try #require(proposed)
        await #expect(throws: WidgetSecretError.permissionStorage) {
            try await vault.forgetAllAgentPermissions(for: initial, in: lab.scope)
        }
        let linked = try await vault.bind(initial, to: lab.binding, in: lab.scope)
        await #expect(throws: WidgetSecretError.stale) {
            try await vault.repairAgentPermissions(old, in: lab.scope)
        }
        let temporary = try await vault.add(alias: "team", input: WidgetSecretInput(UUID().uuidString),
                                            in: lab.scope, temporary: true)
        let current = await vault.agentPermissionRepair(in: lab.scope)
        let ticket = try #require(current)
        let foreign = WidgetSecretScope(homeID: "lab", ownerID: "first", sessionID: "other", account: "provider|fixture")
        await #expect(throws: WidgetSecretError.stale) {
            try await vault.repairAgentPermissions(ticket, in: foreign)
        }
        let affected = OSAllocatedUnfairLock(initialState: [[WidgetSecretSource]]())
        let observer = NotificationCenter.default.addObserver(forName: .widgetSecretVaultDidChange,
                                                              object: vault, queue: nil) { note in
            guard let sources = note.userInfo?["sources"] as? [WidgetSecretSource] else { return }
            affected.withLock { $0.append(sources) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await vault.repairAgentPermissions(ticket, in: lab.scope)
        let changes = affected.withLock { $0 }
        #expect(changes == [[]])
        #expect(await vault.agentPermissionRepair(in: lab.scope) == nil)
        await #expect(throws: WidgetSecretError.stale) {
            try await vault.repairAgentPermissions(ticket, in: lab.scope)
        }
        let restored = try await vault.list(in: lab.scope)
        let item = try #require(restored.first(where: { $0.id == initial.id }))
        #expect(item.binding == linked.binding && item.hasCurrentAccess && item.revision != linked.revision)
        #expect(restored.contains(temporary))
        #expect(try await vault.listAgentPermissions(for: item, in: lab.scope).isEmpty)
        let repaired = try Data(contentsOf: marker)
        let changed = repaired != original && repaired.count > 19
        #expect(changed)
        await vault.lock()
        let reopened = lab.open()
        let persisted = try await self.restored(reopened, lab: lab)
        #expect(persisted.id == initial.id && persisted.canBind)
        #expect(await reopened.agentPermissionRepair(in: lab.scope) == nil)
        #expect(try await reopened.listAgentPermissions(for: persisted, in: lab.scope).isEmpty)
    }

    @Test func pendingRepairIsRetiredOnLockAndCannotReplaceAfterAConcurrentVaultEdit() async throws {
        let lab = try TestVaultFolder()
        try seed(lab)
        let marker = lab.root.appending(path: "fixture.permissions/vault.aea")
        let damaged = Data(try Data(contentsOf: marker).prefix(21))
        try damaged.write(to: marker)
        let first = lab.open()
        _ = try await restored(first, lab: lab)
        let requested = await first.agentPermissionRepair(in: lab.scope)
        let original = try #require(requested)
        await first.lock()
        _ = try await restored(first, lab: lab)
        await #expect(throws: WidgetSecretError.stale) {
            try await first.repairAgentPermissions(original, in: lab.scope)
        }
        let next = await first.agentPermissionRepair(in: lab.scope)
        let ticket = try #require(next)
        let second = lab.open()
        _ = try await restored(second, lab: lab)
        try await second.add(alias: "other", input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        await #expect(throws: WidgetSecretError.changed) {
            try await first.repairAgentPermissions(ticket, in: lab.scope)
        }
        let unchanged = try Data(contentsOf: marker) == damaged
        #expect(unchanged)
        #expect(await first.status(in: lab.scope) == .locked)
    }

    @Test func permanentFirstSaveReopensAcrossBuildsWithNoRestoredGrant() async throws {
        let lab = try TestVaultFolder()
        let first = lab.open()
        #expect(first.storage == .archive)
        #expect(await first.status(in: lab.scope) == .needsSetup)
        await #expect(throws: WidgetSecretError.locked) {
            try await first.add(alias: "private", input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        }
        #expect(!FileManager.default.fileExists(atPath: lab.file.path))
        try await lab.setup(first)
        let alias = WidgetSecretVault.suggestedAlias()
        let token = UUID().uuidString
        let saved = try await first.add(alias: alias, input: WidgetSecretInput(token), in: lab.scope)
        #expect(saved.storage == .archive)
        let linked = try await first.bind(saved, to: lab.binding, in: lab.scope)
        #expect(linked.hasCurrentAccess)
        let data = try Data(contentsOf: lab.file)
        let confidential = [token, alias, lab.passphrase, lab.binding.destination]
        let safe = confidential.allSatisfy { data.range(of: Data($0.utf8)) == nil }
        #expect(safe)
        await first.lock()
        #expect(try await first.list(in: lab.scope).isEmpty)
        let afterUpdate = lab.open()
        let fresh = WidgetSecretScope(homeID: "lab", ownerID: "next", sessionID: "main", account: "provider|fixture")
        #expect(await afterUpdate.status(in: fresh) == .locked)
        await #expect(throws: WidgetSecretError.locked) {
            try await afterUpdate.unlock(password: WidgetSecretInput(UUID().uuidString), in: fresh)
        }
        let unchanged = try Data(contentsOf: lab.file) == data
        #expect(unchanged)
        try await afterUpdate.unlock(password: lab.input(), in: fresh)
        let entries = try await afterUpdate.list(in: fresh)
        let restored = try #require(entries.first)
        #expect(restored.alias == alias && restored.id == linked.id && restored.revision != linked.revision)
        #expect(restored.binding == nil && !restored.hasCurrentAccess && restored.canBind)
        await #expect(throws: WidgetSecretError.stale) { try await afterUpdate.delete(linked, in: fresh) }
        let authorized = try await afterUpdate.bind(restored, to: lab.binding, in: fresh)
        #expect(authorized.hasCurrentAccess)
    }

    @Test func lockTemporaryOverlapAndReopenCanNeverRestoreAnOldGrant() async throws {
        let lab = try TestVaultFolder()
        let vault = lab.open()
        try await lab.setup(vault)
        let permanent = try await vault.add(alias: "work", input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        try await vault.bind(permanent, to: lab.binding, in: lab.scope)
        await vault.lock()
        let temporary = try await vault.add(alias: "work", input: WidgetSecretInput(UUID().uuidString), in: lab.scope, temporary: true)
        #expect(temporary.storage == .session && temporary.alias == "temp-work")
        let active = try await vault.bind(temporary, to: lab.binding, in: lab.scope)
        try await vault.unlock(password: lab.input(), in: lab.scope)
        let all = try await vault.list(in: lab.scope)
        #expect(all.count == 2 && all.filter(\.hasCurrentAccess) == [active])
        let unbound = try #require(all.first(where: { $0.id == permanent.id }))
        #expect(unbound.binding == nil)
        await #expect(throws: WidgetSecretError.duplicate) { try await vault.bind(unbound, to: lab.binding, in: lab.scope) }
        await vault.lock()
        #expect(try await vault.list(in: lab.scope) == [active])
        let restarted = lab.open()
        try await restarted.unlock(password: lab.input(), in: lab.scope)
        let records = try await restarted.list(in: lab.scope)
        #expect(records.count == 1 && records.first?.id == permanent.id && records.first?.binding == nil)
    }

    @Test func confirmationAndLengthFailuresCreateNoFileAndTemporaryIsExplicit() async throws {
        let lab = try TestVaultFolder()
        let vault = lab.open()
        for text in [String(repeating: "a", count: 19), String(repeating: " ", count: 20),
                     String(repeating: "é", count: 129), lab.passphrase + "\0"] {
            await #expect(throws: WidgetSecretError.passphrase) {
                try await vault.setup(password: WidgetSecretInput(text), confirmation: lab.input(), in: lab.scope)
            }
        }
        let first = lab.input()
        await #expect(throws: WidgetSecretError.mismatch) {
            try await vault.setup(password: first, confirmation: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        }
        await #expect(throws: WidgetSecretError.passphrase) { try await vault.unlock(password: first, in: lab.scope) }
        let temp = try await vault.add(alias: "once", input: WidgetSecretInput(UUID().uuidString), in: lab.scope, temporary: true)
        #expect(temp.storage == .session)
        #expect(!FileManager.default.fileExists(atPath: lab.directory.path))
        #expect(await vault.status(in: lab.scope) == .needsSetup)
        await #expect(throws: WidgetSecretError.invalidAlias) {
            try await vault.add(alias: temp.alias, input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        }
    }

    @Test func failedEditsPreserveTheLastEncryptedVersionAndConflictLocks() async throws {
        let lab = try TestVaultFolder()
        let peer = FaultingVaultArchive(archive: WidgetSecretArchive(directory: lab.directory))
        let vault = WidgetSecretVault.encrypted(using: peer)
        try await lab.setup(vault)
        let record = try await vault.add(alias: "work", input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        let original = try Data(contentsOf: lab.file)
        peer.fault.withLock { $0 = .unavailable }
        await #expect(throws: WidgetSecretError.unavailable) {
            try await vault.rotate(record, input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        }
        #expect(try await vault.list(in: lab.scope) == [record])
        peer.fault.withLock { $0 = .conflict }
        await #expect(throws: WidgetSecretError.changed) { try await vault.delete(record, in: lab.scope) }
        #expect(await vault.status(in: lab.scope) == .locked)
        let unchanged = try Data(contentsOf: lab.file) == original
        #expect(unchanged)
        try await vault.unlock(password: lab.input(), in: lab.scope)
        #expect(try await vault.list(in: lab.scope).first?.id == record.id)
    }

    @Test func replacingAnUnlockedFileOrChangingAccountsLocksAuthority() async throws {
        let lab = try TestVaultFolder()
        let vault = lab.open()
        try await lab.setup(vault)
        let other = lab.open()
        try await other.unlock(password: lab.input(), in: lab.scope)
        try await other.add(alias: "separate", input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        await #expect(throws: WidgetSecretError.changed) { try await vault.list(in: lab.scope) }
        #expect(await vault.status(in: lab.scope) == .locked)
        try await vault.unlock(password: lab.input(), in: lab.scope)
        await vault.reconcile(WidgetSecretScope(homeID: "lab", ownerID: "first", sessionID: "main", account: "provider|other"))
        #expect(await vault.status(in: lab.scope) == .locked)
        let another = WidgetSecretScope(homeID: "different", ownerID: "first", sessionID: "main", account: "provider|fixture")
        await #expect(throws: WidgetSecretError.locked) { try await vault.unlock(password: lab.input(), in: another) }
        let signedOut = WidgetSecretScope(homeID: "lab", ownerID: "first", sessionID: "main")
        let switched = WidgetSecretScope(homeID: "lab", ownerID: "first", sessionID: "later")
        #expect(signedOut != switched && signedOut.sharesVault(with: switched))
    }

    @Test func rotateAndDeletePersistWhileAReplayedSetupCannotResetTheVault() async throws {
        let lab = try TestVaultFolder()
        let vault = lab.open()
        try await lab.setup(vault)
        let saved = try await vault.add(alias: "work", input: WidgetSecretInput(UUID().uuidString), in: lab.scope)
        let bound = try await vault.bind(saved, to: lab.binding, in: lab.scope)
        let newValue = WidgetSecretInput(UUID().uuidString + "\n" + UUID().uuidString)
        let rotated = try await vault.rotate(bound, input: newValue, in: lab.scope)
        #expect(rotated.id == bound.id && !rotated.canBind && !rotated.hasCurrentAccess)
        await vault.lock()
        await #expect(throws: WidgetSecretError.changed) { try await lab.setup(vault) }
        try await vault.unlock(password: lab.input(), in: lab.scope)
        let next = try await vault.list(in: lab.scope)
        let current = try #require(next.first)
        #expect(current.id == saved.id && !current.canBind && current.binding == nil)
        try await vault.delete(current, in: lab.scope)
        await vault.lock()
        try await vault.unlock(password: lab.input(), in: lab.scope)
        #expect(try await vault.list(in: lab.scope).isEmpty)
    }

    @Test func authenticatedButUnknownFormatIsNeverImportedOrRepaired() async throws {
        let lab = try TestVaultFolder()
        let file = WidgetSecretArchive(directory: lab.directory)
        let unsupported = try PropertyListSerialization.data(fromPropertyList: ["version": 2, "entries": []] as [String: Any],
                                                               format: .binary, options: 0)
        let revision = try file.write(unsupported, home: lab.scope.home, password: Data(lab.passphrase.utf8), replacing: nil)
        let vault = lab.open()
        await #expect(throws: WidgetSecretError.locked) { try await vault.unlock(password: lab.input(), in: lab.scope) }
        #expect(try await vault.list(in: lab.scope).isEmpty)
        try file.check(revision: revision)
    }
}
