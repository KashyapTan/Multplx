import Foundation
import os
import Security
import Testing
@testable import Multplx

/// A one-item Security peer, without LAContext, platform queries or files.
/// Validate metadata-only listing and conditional updates at the API boundary.
private final class SyntheticSecretItems: WidgetSecretItemClient {
    private struct State {
        var account: String?
        var attributes, value: Data?
        var reads = 0
        var safe = true
        var blocked = false
        var stale = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let service: String
    let group = "A123456789.com.example.fixture"

    init(scope: WidgetSecretScope) { service = "Multplx.WidgetSecrets.v1/" + scope.home }

    var reads: Int { state.withLock { $0.reads } }
    var safe: Bool { state.withLock { $0.safe } }
    func block(_ blocked: Bool) { state.withLock { $0.blocked = blocked } }
    func conflict() { state.withLock { $0.stale = true } }
    func corrupt() { state.withLock { $0.attributes = Data() } }
    func noninteractiveContext() -> Any { true }

    private func inspect(_ request: [String: Any], _ current: inout State) {
        let correct = request[kSecUseAuthenticationContext as String] as? Bool == true &&
            request[kSecUseDataProtectionKeychain as String] as? Bool == true &&
            request[kSecAttrSynchronizable as String] as? Bool == false &&
            request[kSecClass as String] as? String == kSecClassGenericPassword as String &&
            request[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String &&
            request[kSecAttrAccessGroup as String] as? String == group &&
            request[kSecAttrService as String] as? String == service
        current.safe = current.safe && correct
    }

    private func matches(_ request: [String: Any], _ current: State) -> Bool {
        current.account != nil && current.account == request[kSecAttrAccount as String] as? String &&
            current.attributes == request[kSecAttrGeneric as String] as? Data
    }

    func copy(_ request: [String: Any], result: inout CFTypeRef?) -> OSStatus {
        state.withLockUnchecked {
            inspect(request, &$0)
            guard !$0.blocked else { return errSecInteractionNotAllowed }
            if request[kSecReturnAttributes as String] as? Bool == true {
                if request[kSecReturnData as String] != nil ||
                    request[kSecMatchLimit as String] as? String != kSecMatchLimitAll as String { $0.safe = false }
                guard let account = $0.account, let attributes = $0.attributes else { return errSecItemNotFound }
                result = [[kSecAttrAccount as String: account as Any, kSecAttrGeneric as String: attributes]] as NSArray
            } else {
                guard matches(request, $0), let bytes = $0.value else { return errSecItemNotFound }
                if request[kSecReturnData as String] as? Bool != true || request[kSecMatchLimit as String] != nil {
                    $0.safe = false
                }
                $0.reads += 1
                result = bytes as NSData
            }
            return errSecSuccess
        }
    }

    func add(_ request: [String: Any]) -> OSStatus {
        state.withLockUnchecked {
            inspect(request, &$0)
            guard $0.value == nil else { return errSecDuplicateItem }
            guard let data = request[kSecValueData as String] as? Data,
                  let attributes = request[kSecAttrGeneric as String] as? Data,
                  let account = request[kSecAttrAccount as String] as? String else { return errSecParam }
            if attributes.range(of: data) != nil || Data(account.utf8).range(of: data) != nil { $0.safe = false }
            $0.account = account
            $0.attributes = attributes
            $0.value = data
            return errSecSuccess
        }
    }

    func update(_ request: [String: Any], _ changes: [String: Any]) -> OSStatus {
        state.withLockUnchecked {
            inspect(request, &$0)
            guard matches(request, $0), !$0.stale else { return errSecItemNotFound }
            guard let attributes = changes[kSecAttrGeneric as String] as? Data,
                  attributes != $0.attributes else { return errSecParam }
            if let bytes = changes[kSecValueData as String] as? Data { $0.value = bytes }
            if let bytes = $0.value, attributes.range(of: bytes) != nil { $0.safe = false }
            $0.attributes = attributes
            return errSecSuccess
        }
    }

    func delete(_ request: [String: Any]) -> OSStatus {
        state.withLockUnchecked {
            inspect(request, &$0)
            guard matches(request, $0) else { return errSecItemNotFound }
            $0.account = nil
            $0.attributes = nil
            $0.value = nil
            return errSecSuccess
        }
    }
}

struct WidgetSecretVaultKeychainTests {
    let scope = WidgetSecretScope(homeID: "lab", ownerID: "first", sessionID: "main", account: "lab|one")

    private func fixture(_ items: SyntheticSecretItems) -> WidgetSecretVault {
        WidgetSecretVault(storage: .keychain, store: WidgetKeychainSecrets(group: items.group, client: items))
    }

    @Test func metadataOnlyListingAcrossRelaunchAndConditionalMutation() async throws {
        let client = SyntheticSecretItems(scope: scope)
        let first = fixture(client)
        let added = try await first.add(alias: "Example", input: WidgetSecretInput(UUID().uuidString), in: scope)
        let source = WidgetSecretSource(widgetID: "board", version: 3, generation: 1, digest: String(repeating: "a", count: 64),
                                        name: "private.stats", fields: ["count"])
        let binding = WidgetSecretBinding(source: source, destination: "https://stats.example.org/count")
        #expect(client.reads == 0)
        let saved = try await first.bind(added, to: binding, in: scope)
        #expect(client.reads == 1)
        let second = fixture(client)
        let next = WidgetSecretScope(homeID: "lab", ownerID: "second", sessionID: "main", account: "lab|one")
        let list = try await second.list(in: next)
        let item = try #require(list.first)
        #expect(item.id == saved.id && item.revision == saved.revision && item.binding == binding && item.hasCurrentAccess)
        let revoked = try await second.revoke(item, in: next)
        let rotated = try await second.rotate(revoked, input: WidgetSecretInput(UUID().uuidString), in: next)
        #expect(rotated.binding == nil)
        await #expect(throws: WidgetSecretError.stale) { try await first.delete(saved, in: scope) }
        try await second.delete(rotated, in: next)
        #expect(try await first.list(in: scope).isEmpty)
        #expect(client.reads == 1 && client.safe)
    }

    @Test func lockedMissingAndMalformedStoresNeverFallbackOrOverwrite() async throws {
        let client = SyntheticSecretItems(scope: scope)
        let vault = fixture(client)
        client.block(true)
        let input = WidgetSecretInput(UUID().uuidString)
        await #expect(throws: WidgetSecretError.unavailable) {
            try await vault.add(alias: "work", input: input, in: scope)
        }
        #expect(vault.storage == .keychain)
        client.block(false)
        #expect(try await vault.list(in: scope).isEmpty)
        await #expect(throws: WidgetSecretError.invalidInput) { try await vault.add(alias: "work", input: input, in: scope) }
        let item = try await vault.add(alias: "work", input: WidgetSecretInput(UUID().uuidString), in: scope)
        client.conflict()
        await #expect(throws: WidgetSecretError.stale) {
            try await vault.rotate(item, input: WidgetSecretInput(UUID().uuidString), in: scope)
        }
        #expect(try await vault.list(in: scope) == [item])
        client.corrupt()
        await #expect(throws: WidgetSecretError.unavailable) { try await vault.list(in: scope) }
        await #expect(throws: WidgetSecretError.unavailable) { try await vault.delete(item, in: scope) }
        #expect(client.reads == 0 && client.safe)
        let unavailable = WidgetSecretVault(storage: .unavailable, store: nil)
        await #expect(throws: WidgetSecretError.unavailable) { try await unavailable.list(in: scope) }
    }

    @Test func protectedPreferencesSurviveReopenAndOtherOwnersCannotReuseARevokedSnapshot() async throws {
        let client = SyntheticSecretItems(scope: scope)
        let store = WidgetKeychainSecrets(group: client.group, client: client)
        let first = fixture(client)
        let record = try await first.add(alias: "work", input: WidgetSecretInput(UUID().uuidString), in: scope)
        let item = try #require(store.list(scope.home).first)
        var policy = try WidgetSecretPolicy(alias: record.alias, credentialID: item.credentialID, in: scope)
        let recipient = SecretActionRecipient.https("https://api.example.org/summary")
        for index in 0..<16 {
            let requester = SecretActionRequester(principal: String(repeating: String(index, radix: 16), count: 64),
                                                   permission: "workspace_edit", name: "Agent")
            policy = try policy.remembering(requester, recipient: recipient, mode: .always, in: scope)
        }
        try store.update(scope.home, item, to: item.replacingPolicy(policy), value: nil)
        let second = fixture(client)
        let next = WidgetSecretScope(homeID: "lab", ownerID: "next", sessionID: "main", account: "lab|one")
        let records = try await second.list(in: next)
        let current = try #require(records.first)
        let displayed = try await second.listAgentPermissions(for: current, in: next)
        #expect(displayed.count == 16 && client.reads == 0)
        let permission = try #require(displayed.first)
        let request = String(repeating: "1", count: 32)
        let existing = try await first.savedAgentAction(alias: record.alias, requestID: request,
                                                        requester: permission.requester, in: scope)
        let review = try #require(existing)
        #expect(review.requiredApproval == .saved && review.recipient == recipient)
        try await second.revoke(permission, record: current, in: next)
        #expect(!(await first.isCurrent(review)))
        let removed = try await first.savedAgentAction(alias: record.alias, requestID: request,
                                                       requester: permission.requester, in: scope)
        #expect(removed == nil && client.safe)
    }

    @Test func onlyAnExactNonDebugPrivateGroupIsEligible() {
        let team = "A123456789"
        let beta = "com.kashyaptan.multplx.brew"
        let forgedGroup = team + "." + beta
        #expect(WidgetKeychainPolicy.privateGroup(id: beta, team: team, appID: forgedGroup, signer: team,
                                                 groups: [forgedGroup], debug: false) == nil)
        for id in ["com.kashyaptan.multplx", "com.kashyaptan.multplx.dev"] {
            let group = team + "." + id
            func valid(_ app: String?, _ signer: String?, _ groups: [String]?, _ debug: Bool?) -> Bool {
                WidgetKeychainPolicy.privateGroup(id: id, team: team, appID: app, signer: signer,
                                                 groups: groups, debug: debug) == group
            }
            #expect(valid(group, team, [group], nil) && valid(group, team, [group], false))
            #expect(!valid(group, team, [group], true))
            #expect(!valid(group, team, [group, "other"], false))
            #expect(!valid(nil, team, [group], nil) && !valid(group, nil, [group], nil))
            #expect(!valid(group, team, nil, nil) && !valid(group, team, [team + ".*"], nil))
        }
    }
}
