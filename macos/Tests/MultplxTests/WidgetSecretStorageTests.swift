import SwiftUI
import Testing
import os
@testable import Multplx

/// An isolated, deterministic fake. All inputs and backing bytes are synthetic.
private final class SettingsArchive: WidgetSecretArchiveBacking, WidgetSecretWitnessProvider {
    private let companion: SettingsArchive?
    private let unreadable = OSAllocatedUnfairLock(initialState: false)
    var witnessStore: any WidgetSecretArchiveBacking { companion ?? self }
    init(companionOnly: Bool = false) {
        companion = companionOnly ? nil : SettingsArchive(companionOnly: true)
    }
    func damageWitness() { companion?.unreadable.withLock { $0 = true } }
    private struct Contents {
        let payload, revision: Data
        let home: String
    }

    private let contents = OSAllocatedUnfairLock<Contents?>(initialState: nil)

    static func input(_ byte: UInt8 = 76, count: Int = 24) -> WidgetSecretInput {
        WidgetSecretInput(bytes: Data(repeating: byte, count: count))
    }

    func exists() throws -> Bool {
        guard !unreadable.withLock({ $0 }) else { throw WidgetSecretArchiveError.unavailable }
        return contents.withLock { $0 != nil }
    }

    func read(home: String, password: Data) throws -> (payload: Data, revision: Data) {
        try contents.withLock {
            guard let saved = $0, saved.home == home, password == Data(repeating: 76, count: 24)
            else { throw WidgetSecretArchiveError.locked }
            return (saved.payload, saved.revision)
        }
    }

    func write(_ payload: Data, home: String, password: Data, replacing: Data?) throws -> Data {
        try contents.withLock {
            guard password == Data(repeating: 76, count: 24), replacing == $0?.revision else {
                throw WidgetSecretArchiveError.conflict
            }
            let revision = Data(UUID().uuidString.utf8)
            $0 = Contents(payload: payload, revision: revision, home: home)
            return revision
        }
    }

    func check(revision: Data) throws {
        guard contents.withLock({ $0?.revision == revision }) else { throw WidgetSecretArchiveError.conflict }
    }
}

@MainActor @Suite(.serialized)
struct WidgetSecretStorageTests {
    private let scope = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "first", account: "fixture")

    private func open(_ vault: WidgetSecretVault, _ request: SecretVaultPrompt = .setup) async throws {
        try await request.open(vault: vault, scope: scope, password: SettingsArchive.input(),
                               confirmation: request == .setup ? SettingsArchive.input() : nil, isCurrent: { true })
    }

    @Test func permanentIsDefaultAndTemporaryAlwaysRequiresAChoice() {
        func action(_ status: WidgetSecretStatus?, _ temporary: Bool = false,
                    storage: WidgetSecretStorage = .archive) -> WidgetSecretStorageAction {
            .init(storage: storage, status: status, temporary: temporary)
        }
        #expect(action(nil) == .unavailable)
        #expect(action(.needsSetup) == .prompt(.setup))
        #expect(action(.locked) == .prompt(.unlock))
        #expect(action(.unlocked) == .save(temporary: false))
        #expect(action(.unavailable) == .unavailable)
        #expect(action(.keychain, storage: .keychain) == .save(temporary: false))
        #expect(action(.unavailable, true, storage: .unavailable) == .unavailable)
        for state in [WidgetSecretStatus.needsSetup, .locked, .unlocked, .unavailable] {
            #expect(action(state, true) == .save(temporary: true))
        }
    }

    @Test func temporaryLifetimeIsAccessibleBesideTheAlias() async throws {
        func check(_ vault: WidgetSecretVault, temporary: Bool, rowMarker: Bool) async throws {
            let sample = String(UUID().uuidString.prefix(8))
            let item = try await vault.add(alias: "team", input: WidgetSecretInput(sample),
                                           in: scope, temporary: temporary)
            let model = SecretsSettingsModel(scope: scope, vault: vault, ready: { true },
                                            currentScope: { scope }, options: { [] })
            await model.load()
            if vault.storage == .archive { try #require(model.status == .needsSetup) }
            let pane = SecretsSettingsPane(model: model).environment(\.accessibilityEnabled, true)
            let view = HostedView(pane, width: 640, height: 220)
            defer { view.close() }
            var elements = [HostedWidgetElement]()
            try await view.wait(for: "secret row actions") {
                elements = view.widgetElements(scanVisibleContent: true)
                return elements.contains { $0.id == "secret-permissions" }
            }
            func count(_ text: String) -> Int {
                elements.filter { $0.label == text || $0.value == text }.count
            }
            let actions = elements.filter { $0.role == .button && $0.isEnabled }.map(\.label)
            let separate = ["Agent permissions for \(item.alias)", "Replace \(item.alias)", "Delete \(item.alias)"]
                .allSatisfy { actions.contains($0) }
            let disclosed = elements.contains { ($0.label + $0.value + $0.help).contains(sample) }
            #expect(!disclosed)
            #expect(separate && count(item.alias) > 0)
            #expect(count("Temporary, until you quit") == (rowMarker ? 1 : 0))
            if vault.storage == .session { #expect(count("In memory until you quit.") > 0) }
        }

        // The archive has never been opened. Both Keychain cases use memory-only stores.
        try await check(.encrypted(using: SettingsArchive()), temporary: true, rowMarker: true)
        try await check(.init(storage: .keychain, store: WidgetSessionSecrets()), temporary: true, rowMarker: true)
        try await check(.init(storage: .keychain, store: WidgetSessionSecrets()), temporary: false, rowMarker: false)
        try await check(.session(), temporary: true, rowMarker: false)
    }

    @Test func firstSaveUnlockAndTemporaryItemsStaySeparate() async throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        let page = SecretsSettingsModel(scope: scope, vault: vault, ready: { true },
                                        currentScope: { scope }, options: { [] })
        await page.load()
        #expect(page.status == .needsSetup && page.review == nil && page.records == [])
        page.open(.add)
        let opened = try #require(page.review)
        await page.apply(opened, alias: "team", input: SettingsArchive.input(75))
        #expect(page.records == [] && page.review == opened && opened.request == .add)
        try await open(vault)
        await page.load()
        #expect(page.status == .unlocked && page.records == [])
        await page.apply(opened, alias: "team", input: SettingsArchive.input(75))
        let saved = try #require(page.records?.first)
        #expect(saved.storage == .archive && saved.alias == "team")
        await page.lock()
        #expect(page.status == .locked && page.records == [])
        page.open(.add)
        await page.apply(try #require(page.review), alias: "team", input: SettingsArchive.input(74), temporary: true)
        let temporary = try #require(page.records?.first)
        #expect(temporary.storage == .session && temporary.alias == WidgetSecretVault.temporaryAlias("team"))
        #expect(page.status == .locked && !page.names(temporary: true).contains("team"))
        try await open(vault, .unlock)
        await page.load()
        #expect(page.records?.count == 2 && !page.names.contains("team") && page.status == .unlocked)
        let reopened = try #require(page.records?.first { $0.id == saved.id })
        page.open(.replace(reopened))
        await vault.lock()
        await page.load()
        #expect(page.records == [temporary] && page.review == nil)
    }

    @Test func canceledSetupStaleScopeAndWrongPassphraseNeverReplaceAnArchive() async throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        for current in [false, true] {
            await #expect(throws: WidgetSecretError.self) {
                try await SecretVaultPrompt.setup.open(vault: vault, scope: scope,
                    password: SettingsArchive.input(), confirmation: SettingsArchive.input(current ? 75 : 76),
                    isCurrent: { current })
            }
            #expect(await vault.status(in: scope) == .needsSetup)
        }
        try await open(vault)
        await vault.lock()
        await #expect(throws: WidgetSecretError.self) { try await open(vault) }
        await #expect(throws: WidgetSecretError.self) {
            try await SecretVaultPrompt.unlock.open(vault: vault, scope: scope,
                password: SettingsArchive.input(75), confirmation: nil, isCurrent: { true })
        }
        #expect(await vault.status(in: scope) == .locked)
        try await open(vault, .unlock)
        #expect(await vault.status(in: scope) == .unlocked)
    }

    @Test func settingsUnlockAfterLockStaysEnabledForARetryAndTheSuccessRefresh() async throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        let page = SecretsSettingsModel(scope: scope, vault: vault, ready: { true },
                                        currentScope: { scope }, options: { [] })
        try await open(vault)
        let saved = try await vault.add(alias: "work", input: SettingsArchive.input(75), in: scope)
        await page.load()
        page.present(.unlock)
        #expect(page.panel == nil)
        await page.lock()
        page.present(.unlock)
        let binding = page.panelBinding
        let opened = try #require(binding.wrappedValue)
        let sheet = page.unlockSheet(for: opened)
        let host = NSHostingView(rootView: sheet)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 240)
        host.layoutSubtreeIfNeeded()
        #expect(host.window == nil)
        #expect(sheet.request == .unlock && sheet.canSubmit)
        await #expect(throws: WidgetSecretError.self) {
            try await sheet.request.open(vault: vault, scope: scope, password: SettingsArchive.input(74),
                                         confirmation: nil, isCurrent: sheet.isCurrent)
        }
        await page.load()
        #expect(page.status == .locked && sheet.canSubmit)
        try await sheet.request.open(vault: vault, scope: scope, password: SettingsArchive.input(),
                                     confirmation: nil, isCurrent: sheet.isCurrent)
        // The vault's notification can refresh the parent before the sheet dismisses.
        await page.load()
        #expect(page.status == .unlocked && page.records?.first?.id == saved.id)
        #expect(sheet.isCurrent())
        binding.wrappedValue = nil
        #expect(!sheet.canSubmit && page.panel == nil)
    }

    @Test func aLateUnlockCannotDismissOrAuthorizeAReopenedPanel() async throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        let page = SecretsSettingsModel(scope: scope, vault: vault, ready: { true },
                                        currentScope: { scope }, options: { [] })
        try await open(vault)
        await page.load()
        await page.lock()
        page.present(.unlock)
        let binding = page.panelBinding
        let opened = try #require(binding.wrappedValue)
        let first = page.unlockSheet(for: opened)
        // This notification fires on the main actor inside vault.unlock().
        let observer = NotificationCenter.default.addObserver(
            forName: .widgetSecretVaultDidChange, object: vault, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard page.isShowing(opened) else { return }
                page.dismiss(opened)
                page.present(.unlock)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await #expect(throws: WidgetSecretError.stale) {
            try await first.request.open(vault: vault, scope: scope, password: SettingsArchive.input(),
                                         confirmation: nil, isCurrent: first.isCurrent)
        }
        let fresh = try #require(page.panel)
        binding.wrappedValue = nil
        #expect(fresh.id != opened.id && !first.canSubmit && page.isShowing(fresh))
        #expect(await vault.status(in: scope) == .locked)
        page.close()
        #expect(!page.isShowing(fresh))
    }

    @Test func permissionsRequireTheCurrentOpeningScopeAndRecordRevision() async throws {
        let vault = WidgetSecretVault.session()
        var active: WidgetSecretScope? = scope
        let page = SecretsSettingsModel(scope: scope, vault: vault, ready: { true },
                                        currentScope: { active }, options: { [] })
        let item = try await vault.add(alias: "work", input: SettingsArchive.input(75), in: scope)
        await page.load()
        page.present(.permissions(item))
        let binding = page.panelBinding
        let first = try #require(binding.wrappedValue)
        #expect(page.isShowing(first))
        binding.wrappedValue = nil
        page.present(.permissions(item))
        let next = try #require(page.panel)
        binding.wrappedValue = nil
        #expect(!page.isShowing(first) && page.isShowing(next))
        active = nil
        #expect(!page.isShowing(next))
        await page.load()
        active = scope
        await page.load()
        #expect(page.panel == nil)
        page.present(.permissions(item))
        let last = try #require(page.panel)
        try await vault.rotate(item, input: SettingsArchive.input(74), in: scope)
        await page.load()
        page.present(.permissions(item))
        #expect(page.panel == nil && !page.isShowing(last))
    }

    @Test func sleepSessionAndHostChangesRelockWithoutForegroundPrompts() async throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        let center = NotificationCenter()
        let lifecycle = WidgetSecretLifecycle(vault: vault, center: center)
        lifecycle.observe(scope)
        await lifecycle.pending?.value
        try await open(vault)
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(await vault.status(in: scope) == .unlocked)
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                      NSWorkspace.sessionDidResignActiveNotification] {
            let gated = OSAllocatedUnfairLock(initialState: false)
            let observer = NotificationCenter.default.addObserver(
                forName: .widgetSecretSessionDidLock, object: vault, queue: nil
            ) { _ in gated.withLock { $0 = true } }
            center.post(name: event, object: nil)
            NotificationCenter.default.removeObserver(observer)
            let immediate = gated.withLock { $0 }
            #expect(immediate)
            await lifecycle.pending?.value
            center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            #expect(await vault.status(in: scope) == .locked)
            try await open(vault, .unlock)
        }
        for changed in [WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "first", account: "other"),
                        WidgetSecretScope(homeID: "home", ownerID: "new", sessionID: "first", account: "fixture"), nil] {
            lifecycle.observe(changed)
            lifecycle.observe(scope)
            await lifecycle.pending?.value
            #expect(await vault.status(in: scope) == .locked)
            try await open(vault, .unlock)
        }
    }

    @Test func sessionChangesInvalidateSignedOutReviewsAsWell() async throws {
        let first = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "first")
        let second = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "second")
        #expect(first.principal == nil && second.principal == nil && first != second)
        var current = first
        let page = SecretsSettingsModel(scope: first, vault: .session(), ready: { true },
                                        currentScope: { current }, options: { [] })
        await page.load()
        page.open(.add)
        current = second
        await page.apply(try #require(page.review), alias: "team", input: SettingsArchive.input(74))
        #expect(page.records == nil && page.review == nil)
        #expect(try await page.vault.list(in: first).isEmpty)
    }

    @Test func correctingVaultConfirmationClearsTheOldFailureBeforeSubmitting() async throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        let view = HostedView(SecretVaultAccessSheet(vault: vault, scope: scope, request: .setup, isCurrent: { true })
            .environment(\.accessibilityEnabled, true), width: 420, height: 390)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try await view.wait(for: "passphrase fields") { view.views(SecretEntryField.self).count == 2 }
        let fields = view.views(SecretEntryField.self)
        let first = try #require(fields.first { $0.accessibilityIdentifier() == "secret-setup" })
        let repeatField = try #require(fields.first { $0.accessibilityIdentifier() == "secret-confirm-passphrase" })
        func canCreate() -> Bool? {
            view.widgetElements().first { $0.id == "secret-open-vault" }?.isEnabled
        }
        func mismatch() -> Bool {
            view.widgetElements().contains { $0.value == WidgetSecretError.mismatch.errorDescription }
        }
        let sample = String(repeating: "L", count: 24)
        try first.editTestDestination(sample)
        try await view.wait(for: "length hint") { view.widgetElements().contains { $0.label.contains("Long enough") } }
        #expect(canCreate() == false)
        try repeatField.editTestDestination(sample + "!")
        try await view.wait(for: "confirmation") { canCreate() == true }
        repeatField.submit?()
        try await view.wait(for: "mismatch") { mismatch() }
        #expect(first.byteCount == 0 && repeatField.byteCount == 0)
        try repeatField.editTestDestination(sample)
        try await view.wait(for: "correcting confirmation") { !mismatch() }
        #expect(canCreate() == false)
        try first.editTestDestination(sample)
        try await view.wait(for: "corrected entry") { canCreate() == true }
        #expect(!mismatch())
    }

    @Test func editingAfterFailedUnlockClearsWarningButLeavesVaultLocked() async throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        try await open(vault)
        await vault.lock()
        let view = HostedView(SecretVaultAccessSheet(vault: vault, scope: scope, request: .unlock, isCurrent: { true })
            .environment(\.accessibilityEnabled, true), width: 420, height: 280)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        let field = try #require(view.views(SecretEntryField.self).first)
        func warning() -> Bool {
            view.widgetElements().contains { $0.value == WidgetSecretError.locked.errorDescription }
        }
        try field.editTestDestination(String(repeating: "K", count: 24))
        field.submit?()
        try await view.wait(for: "failed unlock") { warning() }
        try field.editTestDestination(String(repeating: "L", count: 24))
        try await view.wait(for: "clear old warning") { !warning() }
        #expect(await vault.status(in: scope) == .locked)
    }

    @Test func setupAndUnlockUseOnlyProtectedNativeFields() throws {
        let vault = WidgetSecretVault.encrypted(using: SettingsArchive())
        func fields(in view: NSView) -> [SecretEntryField] {
            if let field = view as? SecretEntryField { return [field] }
            return view.subviews.flatMap(fields)
        }
        for request in [SecretVaultPrompt.setup, .unlock] {
            let host = NSHostingView(rootView: SecretVaultAccessSheet(vault: vault, scope: scope,
                                                                        request: request, isCurrent: { true }))
            host.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
            host.layoutSubtreeIfNeeded()
            #expect(host.window == nil)
            let entries = fields(in: host)
            #expect(entries.count == (request == .setup ? 2 : 1))
            for field in entries {
                let protected = field.stringValue.isEmpty && field.isAccessibilityProtectedContent()
                    && field.accessibilityValue() == nil && field.cell?.allowsUndo == false
                #expect(protected)
                field.stringValue = String(repeating: "Ł", count: 10)
                let bytes = field.byteCount
                #expect(bytes == 20)
                SecretEntry.dismantleNSView(field, coordinator: ())
                let cleared = field.stringValue.isEmpty && field.submit == nil && field.lengthChanged == nil
                #expect(cleared)
            }
        }
    }

    @Test func repairRequiresTheCurrentTicketAndNeverReplacesAnUnverifiedCompanion() async throws {
        let archive = SettingsArchive()
        let vault = WidgetSecretVault.encrypted(using: archive)
        let page = SecretsSettingsModel(scope: scope, vault: vault, ready: { true },
                                        currentScope: { scope }, options: { [] })
        try await open(vault)
        try await vault.add(alias: "test", input: SettingsArchive.input(72), in: scope)
        await page.load()
        page.open(.repair(UUID()))
        #expect(page.repairTicket == nil && page.review == nil)
        await vault.lock()
        archive.damageWitness()
        try await open(vault, .unlock)
        await page.load()
        let stale = try #require(page.repairTicket)
        page.open(.repair(stale))
        await vault.lock()
        try await open(vault, .unlock)
        await page.load()
        let fresh = try #require(page.repairTicket)
        #expect(fresh != stale && page.review == nil)
        await page.apply(.init(.repair(fresh)))
        #expect(page.issue == nil)
        page.open(.repair(fresh))
        await page.apply(try #require(page.review))
        #expect(page.issue == WidgetSecretError.permissionStorage.errorDescription)
        #expect(try await vault.list(in: scope).count == 1)
    }
}
