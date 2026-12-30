import Foundation
import os
import Testing
@testable import Multplx

struct WidgetSecretVaultActionTests {
    private let owner = WidgetSecretScope(homeID: "fixture", ownerID: "owner", sessionID: "one", account: "test|main")
    private let requester = SecretActionRequester(principal: String(repeating: "a", count: 64),
                                                   permission: "workspace_edit", name: "Agent")
    private let endpoint = "https://api.example.org/status"
    private let alias = "work"
    private let request = String(repeating: "1", count: 32)

    private func review(_ vault: WidgetSecretVault, destination: String? = nil) async throws -> SecretActionReview {
        try await vault.agentAction(alias: alias, recipient: .https(destination ?? endpoint), requestID: request,
                                    requester: requester, in: owner)
    }

    private func credential(_ vault: WidgetSecretVault) async throws -> WidgetSecretRecord {
        try await vault.add(alias: alias, input: WidgetSecretInput(UUID().uuidString), in: owner)
    }

    /// Seed the independent memory-only store with a synthetic preference.
    /// No live vault, transport, process, account, Keychain or app is used.
    private func remembered(_ mode: WidgetSecretPermissionMode) async throws -> (WidgetSecretVault, WidgetSecretRecord) {
        let store = WidgetSessionSecrets()
        let vault = WidgetSecretVault(storage: .session, store: store)
        _ = try await credential(vault)
        let item = try #require(store.list(owner.home).first)
        let policy = try WidgetSecretPolicy(alias: alias, credentialID: item.credentialID, in: owner)
            .remembering(requester, recipient: .https(endpoint), mode: mode, in: owner)
        try store.update(owner.home, item, to: item.replacingPolicy(policy), value: nil)
        let records = try await vault.list(in: owner)
        return (vault, try #require(records.first))
    }

    @Test func customReferencesStayDistinctFromGeneratedAndReservedNames() async throws {
        for label in ["work", "daily-report", "team-plans", "abcdefghij-klmnopqrst"] {
            #expect(WidgetSecretVault.validCustomAlias(label))
        }
        for label in ["", "abc", "daily-", "too-many-words", "work2", "work\n", "person al",
                      "Work", "private-key", "token", "temp-team", "secret-abcd", "always-run",
                      "abcdefghijk", "équipe", "w\u{200B}ork", "ignore-all", "team/password"] {
            #expect(!WidgetSecretVault.validCustomAlias(label))
        }
        let vault = WidgetSecretVault.session()
        let generated = WidgetSecretVault.suggestedAlias()
        #expect(!WidgetSecretVault.validCustomAlias(generated))
        #expect(WidgetSecretVault.validAlias(WidgetSecretVault.temporaryAlias(generated)))
        for temporary in [true, false] {
            await #expect(throws: WidgetSecretError.invalidAlias) {
                try await vault.add(alias: alias, input: WidgetSecretInput(UUID().uuidString + alias),
                                    in: owner, temporary: temporary)
            }
        }
        #expect(try await vault.list(in: owner).isEmpty)
    }

    @Test func preparingReviewDoesNotGrantAccessOrDiscloseTheValue() async throws {
        let vault = WidgetSecretVault.session()
        let record = try await credential(vault)
        let first = try await review(vault)
        #expect(first.requiredApproval == nil && first.requester == requester && first.scope == owner)
        #expect(first.alias == alias && first.recipient == .https(endpoint) && first.requestID == request)
        #expect(String(reflecting: first) == "<private>" && Mirror(reflecting: first).children.isEmpty)
        #expect(try await vault.listAgentPermissions(for: record, in: owner).isEmpty)
        let prior = try await vault.savedAgentAction(alias: alias, requestID: request, requester: requester, in: owner)
        #expect(prior == nil)
        let replaced = try await review(vault, destination: endpoint + "/v2")
        #expect(await vault.isCurrent(replaced))
        #expect(!(await vault.isCurrent(first)))
        await vault.reconcile(WidgetSecretScope(homeID: "fixture", ownerID: "owner", sessionID: "two", account: "test|main"))
        #expect(!(await vault.isCurrent(replaced)))
        let fresh = try await review(vault)
        await vault.lock()
        #expect(!(await vault.isCurrent(fresh)))
    }

    @Test func invalidTargetsRequestsPrincipalsAndEmbeddedCredentialsNeverReachReview() async throws {
        let vault = WidgetSecretVault.session()
        let value = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20)
        try await vault.add(alias: alias, input: WidgetSecretInput(String(value)), in: owner)
        for url in ["http://api.example.org/", "https://127.0.0.1/", "https://example.org:8443/",
                    "https://example.org/?x=1", endpoint + "/" + value] {
            let review = try? await self.review(vault, destination: url)
            #expect(review == nil)
        }
        for identifier in ["", "agent", String(repeating: "F", count: 32), request + "3"] {
            let result = try? await vault.agentAction(alias: alias, recipient: .https(endpoint), requestID: identifier,
                                                      requester: requester, in: owner)
            #expect(result == nil)
        }
        let signedOut = WidgetSecretScope(homeID: "fixture", ownerID: "owner", sessionID: "one")
        let denied = try? await vault.agentAction(alias: alias, recipient: .https(endpoint), requestID: request,
                                                 requester: requester, in: signedOut)
        #expect(denied == nil)
        let unknown = SecretActionRequester(principal: "untrusted", permission: "read_only", name: "Agent")
        let invalid = try? await vault.agentAction(alias: alias, recipient: .https(endpoint), requestID: request,
                                                  requester: unknown, in: owner)
        #expect(invalid == nil)
    }

    @Test func exactPreferencesSupportAskAlwaysAndForgetWithoutRevivingStaleControls() async throws {
        let (vault, first) = try await remembered(.ask)
        let permissions = try await vault.listAgentPermissions(for: first, in: owner)
        let permission = try #require(permissions.first)
        let original = try await vault.savedAgentAction(alias: alias, requestID: request, requester: requester, in: owner)
        let ask = try #require(original)
        #expect(ask.requiredApproval == nil && permission.mode == .ask)
        try await vault.setMode(.always, for: permission, record: first, in: owner)
        #expect(!(await vault.isCurrent(ask)))
        await #expect(throws: WidgetSecretError.stale) {
            try await vault.revoke(permission, record: first, in: owner)
        }
        let all = try await vault.list(in: owner)
        let second = try #require(all.first)
        let saved = try await vault.savedAgentAction(alias: alias, requestID: request, requester: requester, in: owner)
        let automatic = try #require(saved)
        #expect(automatic.requiredApproval == .saved && automatic.credentialRevision == ask.credentialRevision)
        let active = try await vault.listAgentPermissions(for: second, in: owner)
        let exact = try #require(active.first)
        #expect(exact.mode == .always && exact.id != permission.id)
        try await vault.revoke(exact, record: second, in: owner)
        #expect(!(await vault.isCurrent(automatic)))
        let removed = try await vault.savedAgentAction(alias: alias, requestID: request, requester: requester, in: owner)
        #expect(removed == nil)
    }

    @Test func newAccountActorRoleAndSessionNeverInheritAnAutomaticPermission() async throws {
        let (vault, _) = try await remembered(.always)
        for other in [
            WidgetSecretScope(homeID: "fixture", ownerID: "owner", sessionID: "two", account: "test|main"),
            WidgetSecretScope(homeID: "fixture", ownerID: "owner", sessionID: "one", account: "test|other")
        ] {
            let permission = try await vault.savedAgentAction(alias: alias, requestID: request, requester: requester, in: other)
            #expect(permission == nil)
        }
        for changed in [
            SecretActionRequester(principal: String(repeating: "b", count: 64), permission: requester.permission, name: requester.name),
            SecretActionRequester(principal: requester.principal, permission: "full_access", name: requester.name),
            SecretActionRequester(principal: requester.principal, permission: requester.permission, name: "Different")
        ] {
            let permission = try await vault.savedAgentAction(alias: alias, requestID: request, requester: changed, in: owner)
            #expect(permission == nil)
        }
    }

    @Test func widgetChangesDoNotGrantAgentRightsAndRotationInvalidatesBoth() async throws {
        let (vault, record) = try await remembered(.always)
        let first = try await review(vault)
        let source = WidgetSecretSource(widgetID: "counts", version: 1, generation: 1,
                                        digest: String(repeating: "b", count: 64), name: "private.counts", fields: ["total"])
        let connected = try await vault.bind(record, to: .init(source: source, destination: endpoint + "/counts"), in: owner)
        #expect(!(await vault.isCurrent(first)))
        let active = try await vault.listAgentPermissions(for: connected, in: owner)
        #expect(active.count == 1 && active.first?.recipient == .https(endpoint))
        let renewed = try await review(vault)
        #expect(renewed.credentialRevision == first.credentialRevision)
        let rotated = try await vault.rotate(connected, input: WidgetSecretInput(UUID().uuidString), in: owner)
        #expect(!(await vault.isCurrent(renewed)))
        #expect(rotated.binding == nil)
        #expect(try await vault.listAgentPermissions(for: rotated, in: owner).isEmpty)
        let next = try await review(vault)
        #expect(next.credentialRevision != first.credentialRevision)
        try await vault.delete(rotated, in: owner)
        _ = try await credential(vault)
        #expect(!(await vault.isCurrent(next)))
        let recreated = try await review(vault)
        #expect(recreated.credentialRevision != next.credentialRevision)
    }

    @Test func forgetAllRemovesHiddenApprovalsForOnlyThisSecretAndKeepsItsWidget() async throws {
        let (vault, original) = try await remembered(.always)
        let source = WidgetSecretSource(widgetID: "board", version: 1, generation: 2,
                                        digest: String(repeating: "f", count: 64), name: "private.board", fields: ["total"])
        let connected = try await vault.bind(original, to: .init(source: source, destination: endpoint), in: owner)
        let other = WidgetSecretScope(homeID: "fixture", ownerID: "owner", sessionID: "another", account: "test|main")
        let changed = try await vault.list(in: other)
        let hidden = try #require(changed.first)
        #expect(try await vault.listAgentPermissions(for: hidden, in: other).isEmpty)
        let stale = try await review(vault)
        try await vault.forgetAllAgentPermissions(for: hidden, in: other)
        #expect(!(await vault.isCurrent(stale)))
        let all = try await vault.list(in: owner)
        let refreshed = try #require(all.first)
        #expect(refreshed.id == connected.id && refreshed.revision != connected.revision)
        #expect(refreshed.binding == connected.binding && refreshed.hasCurrentAccess)
        #expect(try await vault.listAgentPermissions(for: refreshed, in: owner).isEmpty)
        await #expect(throws: WidgetSecretError.stale) {
            try await vault.forgetAllAgentPermissions(for: hidden, in: other)
        }
    }

    @Test func agentEditsRefreshSettingsWithoutRemountingTheUnchangedWidget() async throws {
        let (vault, original) = try await remembered(.ask)
        let source = WidgetSecretSource(widgetID: "board", version: 1, generation: 2,
                                        digest: String(repeating: "f", count: 64), name: "private.board", fields: ["total"])
        let binding = WidgetSecretBinding(source: source, destination: endpoint)
        let changes = OSAllocatedUnfairLock(initialState: [[WidgetSecretSource]]())
        let observer = NotificationCenter.default.addObserver(forName: .widgetSecretVaultDidChange,
                                                              object: vault, queue: nil) { note in
            guard let sources = note.userInfo?["sources"] as? [WidgetSecretSource] else { return }
            changes.withLock { $0.append(sources) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let bound = try await vault.bind(original, to: binding, in: owner)
        let stale = try await review(vault)
        let initial = try await vault.listAgentPermissions(for: bound, in: owner)
        let permission = try #require(initial.first)
        try await vault.setMode(.always, for: permission, record: bound, in: owner)
        #expect(!(await vault.isCurrent(stale)))
        let active = try await vault.list(in: owner)
        let current = try #require(active.first)
        let updated = try await vault.listAgentPermissions(for: current, in: owner)
        let exact = try #require(updated.first)
        try await vault.revoke(exact, record: current, in: owner)
        let afterRevoke = try await vault.list(in: owner)
        let revokedPermission = try #require(afterRevoke.first)
        try await vault.forgetAllAgentPermissions(for: revokedPermission, in: owner)
        let afterForget = try await vault.list(in: owner)
        let unchanged = try #require(afterForget.first)
        #expect(unchanged.binding == binding && unchanged.hasCurrentAccess)
        let settings = changes.withLock { $0 }
        #expect(settings == [[source], [], [], []])

        let rotated = try await vault.rotate(unchanged, input: WidgetSecretInput(UUID().uuidString), in: owner)
        let reconnected = try await vault.bind(rotated, to: binding, in: owner)
        let revoked = try await vault.revoke(reconnected, in: owner)
        let final = try await vault.bind(revoked, to: binding, in: owner)
        try await vault.delete(final, in: owner)
        let affected = changes.withLock { Array($0.dropFirst(4)) }
        #expect(affected == Array(repeating: [source], count: 5))
    }

    @Test func claimsRequireExactModeAndRejectReplayAcrossLockAndExpiry() async throws {
        let record = try await credential(.session())
        let now = ContinuousClock.now
        var leases = SecretActionReviews()
        let id = UUID()
        let review = try leases.issue(request, for: record, credentialID: id, requester: requester,
                                      recipient: .https(endpoint), automatic: true, now: now)
        #expect(throws: WidgetSecretError.unauthorized) { try leases.claim(review, approval: .once, now: now) }
        try leases.claim(review, approval: .saved, now: now)
        #expect(throws: WidgetSecretError.unauthorized) { try leases.claim(review, approval: .saved, now: now) }
        leases.invalidate()
        #expect(throws: WidgetSecretError.stale) {
            try leases.issue(request, for: record, credentialID: id, requester: requester, recipient: .https(endpoint),
                             automatic: true, now: now.advanced(by: .seconds(301)))
        }
        let manual = try leases.issue(String(repeating: "b", count: 32), for: record, credentialID: id,
                                      requester: requester, recipient: .https(endpoint), automatic: false, now: now)
        #expect(throws: WidgetSecretError.unauthorized) { try leases.claim(manual, approval: .saved, now: now) }
        #expect(throws: WidgetSecretError.stale) {
            try leases.claim(manual, approval: .always, now: now.advanced(by: .seconds(151)))
        }
    }
}
