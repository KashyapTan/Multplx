import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct SecretPermissionsTests {
    private let scope = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "active", account: "fixture")
    private let recipient = SecretActionRecipient.https("https://api.example.com/summary")
    private let other = SecretActionRecipient.https("https://api.example.com/overview")

    private func requester(_ id: String) -> SecretActionRequester {
        SecretActionRequester(principal: String(repeating: id, count: 64), permission: "workspace_edit", name: "Worker")
    }

    /// Install previously reviewed metadata directly in a private in-memory
    /// test store. No application store, agent request or delivery is involved.
    private func fixture(sameDestination: Bool = false) async throws -> (WidgetSecretVault, WidgetSecretRecord) {
        let store = WidgetSessionSecrets()
        let vault = WidgetSecretVault(storage: .session, store: store)
        let input = WidgetSecretInput(bytes: Data(repeating: 76, count: 32))
        try await vault.add(alias: "build-test", input: input, in: scope)
        let item = try #require(store.list(scope.home).first)
        let policy = try WidgetSecretPolicy(alias: item.alias, credentialID: item.credentialID, in: scope)
            .remembering(requester("a"), recipient: recipient, mode: .ask, in: scope)
            .remembering(requester("b"), recipient: sameDestination ? recipient : other,
                         mode: sameDestination ? .ask : .always, in: scope)
        try store.update(scope.home, item, to: item.replacingPolicy(policy), value: nil)
        let record = try #require(try await vault.list(in: scope).first)
        return (vault, record)
    }

    private func current(_ vault: WidgetSecretVault) async throws -> SecretPermissionsModel {
        let record = try #require(try await vault.list(in: scope).first)
        let model = SecretPermissionsModel(vault: vault, record: record, visible: { true },
                                           ready: { true }, foreground: { true })
        await model.load()
        return model
    }

    @Test func changingOneExactApprovalPreservesOtherAgentsAndRevokeForgetsTheRecipient() async throws {
        let (vault, _) = try await fixture()
        let first = try await current(vault)
        let ask = try #require(first.entries?.first { $0.recipient == recipient })
        let otherAgent = try #require(first.entries?.first { $0.recipient == other })
        #expect(ask.mode == .ask && otherAgent.mode == .always)
        #expect(ask.requester.name == otherAgent.requester.name)
        #expect(ask.requester.fingerprint != otherAgent.requester.fingerprint)
        #expect(!first.canConfirm)
        #expect(await first.apply(.always, confirming: ask) == false)
        first.review(ask)
        #expect(first.change == .always)
        #expect(await first.apply(.always, confirming: otherAgent) == false)
        #expect(await first.apply(.revoke, confirming: ask) == false)
        #expect(await first.apply(.always, confirming: ask))
        #expect(await first.apply(.always, confirming: ask) == false)

        let second = try await current(vault)
        let always = try #require(second.entries?.first { $0.requester == ask.requester })
        #expect(always.mode == .always && always.id != ask.id && always.recipient == ask.recipient)
        #expect(second.entries?.contains(otherAgent) == true)
        second.review(always)
        #expect(second.change == .ask)
        #expect(await second.apply(.ask, confirming: always))

        let third = try await current(vault)
        let revised = try #require(third.entries?.first { $0.requester == ask.requester })
        #expect(revised.mode == .ask && revised.recipient == ask.recipient)
        third.review(revised)
        third.reviewRevocation()
        third.back()
        #expect(third.change == .always)
        #expect(await third.apply(.revoke, confirming: revised) == false)
        third.reviewRevocation()
        #expect(await third.apply(.revoke, confirming: revised))
        let remaining = try await current(vault)
        #expect(remaining.entries == [otherAgent] && remaining.record.id == first.record.id)
        #expect(!remaining.hasNamesake(otherAgent.requester))
    }

    @Test func sameNameAndDestinationExposeDistinctPermissionRows() async throws {
        let (vault, _) = try await fixture(sameDestination: true)
        let model = try await current(vault)
        let view = HostedView(SecretPermissionsSheet(model: model).environment(\.accessibilityEnabled, true),
                              width: 506, height: 400)
        defer { view.close() }
        func rows() -> [HostedWidgetElement] {
            view.widgetElements().filter { $0.role == .button && $0.label.contains("Worker") }
        }
        try await view.wait(for: "both matching permission rows") { rows().count == 2 }
        let labels = rows().map(\.label)
        #expect(Set(labels).count == 2)
        for id in ["a", "b"] {
            let actor = requester(id)
            #expect(labels.filter { $0.contains(actor.fingerprint) }.count == 1)
            #expect(!labels.contains { $0.contains(actor.principal) })
        }
    }

    @Test func backgroundOrStaleReviewsCannotUpgradeAccess() async throws {
        let (vault, record) = try await fixture()
        var visible = true, ready = true, foreground = true
        let model = SecretPermissionsModel(vault: vault, record: record, visible: { visible },
                                           ready: { ready }, foreground: { foreground })
        await model.load()
        let permission = try #require(model.entries?.first { $0.mode == .ask })
        model.review(permission)
        foreground = false
        #expect(await model.apply(.always, confirming: permission) == false)
        foreground = true
        ready = false
        #expect(!model.canConfirm)
        #expect(await model.apply(.always, confirming: permission) == false)
        ready = true
        visible = false
        #expect(await model.apply(.always, confirming: permission) == false)
        visible = true
        // Even another edit with the same mode and recipient changes the revision.
        try await vault.setMode(.ask, for: permission, record: record, in: scope)
        #expect(await model.apply(.always, confirming: permission) == false)
        #expect(model.issue != nil && model.entries == nil && model.selection == nil)
        let latest = try await current(vault)
        #expect(latest.entries?.first { $0.requester == permission.requester }?.mode == .ask)
    }

    @Test func unsignedOwnersSeeNoEntriesAndRotationClearsPreferences() async throws {
        let (vault, record) = try await fixture()
        for account in [nil, "other"] {
            let owner = WidgetSecretScope(homeID: "home", ownerID: "owner", sessionID: "active", account: account)
            let item = try #require(try await vault.list(in: owner).first)
            let model = SecretPermissionsModel(vault: vault, record: item, visible: { true },
                                               ready: { true }, foreground: { true })
            await model.load()
            #expect(model.entries == [] && !model.canConfirm)
        }
        let input = WidgetSecretInput(bytes: Data(repeating: 78, count: 32))
        try await vault.rotate(record, input: input, in: scope)
        let rotated = try await current(vault)
        #expect(rotated.entries == [])
    }

    @Test func unavailableHostStillAllowsNarrowingAnExistingPermission() async throws {
        let (vault, record) = try await fixture()
        let model = SecretPermissionsModel(vault: vault, record: record, visible: { true },
                                           ready: { false }, foreground: { true })
        await model.load()
        let permission = try #require(model.entries?.first { $0.mode == .always })
        model.review(permission)
        #expect(model.canConfirm)
        #expect(await model.apply(.ask, confirming: permission))
    }

    @Test func approvalSummaryRequiresAnExactRecipient() {
        #expect(recipient.reviewDestination == "https://api.example.com/summary")
        for value in ["http://api.example.com/", "https://api.example.com/a?b=c",
                      "https://user@api.example.com/read", "https://api.example.com/read#code"] {
            #expect(SecretActionRecipient.https(value).reviewDestination == nil)
        }
    }

    @Test func forgettingAllRequiresConfirmationAndKeepsTheWidgetAndValue() async throws {
        let (vault, record) = try await fixture()
        let source = WidgetSecretSource(widgetID: "metrics", version: 1, generation: 1,
                                        digest: String(repeating: "e", count: 64),
                                        name: "private.metrics", fields: ["count"])
        let binding = WidgetSecretBinding(source: source, destination: "https://api.example.com/metrics")
        let connected = try await vault.bind(record, to: binding, in: scope)
        let signedOut = WidgetSecretScope(homeID: "home", ownerID: "owner")
        let hidden = try #require(try await vault.list(in: signedOut).first)
        let manager = SecretPermissionsModel(vault: vault, record: hidden, visible: { true },
                                             ready: { false }, foreground: { true })
        await manager.load()
        #expect(manager.entries == [])
        await manager.forgetAll()
        manager.reviewForgetAll()
        manager.back()
        await manager.forgetAll()
        #expect(try await vault.listAgentPermissions(for: connected, in: scope).count == 2)
        manager.reviewForgetAll()
        await manager.forgetAll()
        let cleared = try await current(vault)
        #expect(cleared.entries == [] && cleared.record.id == connected.id)
        #expect(cleared.record.binding == binding && cleared.record.hasCurrentAccess)
    }
}
