import Foundation
import LocalAuthentication
import os
import Security

/// The vault exclusively owns its backend. There is no global Keychain reader,
/// unscoped lookup, export or migration from another credential store.
protocol WidgetSecretStore: Sendable {
    func list(_ home: String) throws -> [WidgetSecretItem]
    func value(_ home: String, _ item: WidgetSecretItem) throws -> Data
    func insert(_ home: String, _ item: WidgetSecretItem, _ value: Data) throws
    func update(_ home: String, _ item: WidgetSecretItem, to replacement: WidgetSecretItem, value: Data?) throws
    func delete(_ home: String, _ item: WidgetSecretItem) throws
}

extension WidgetSecretVault {
    static let shared = WidgetSecretVault.application()

    static func session() -> WidgetSecretVault {
        WidgetSecretVault(storage: .session, store: WidgetSessionSecrets())
    }

    private static func application() -> WidgetSecretVault {
        let disabled = WidgetSecretVault(storage: .unavailable, store: nil)
        #if MULTPLX_UI_TESTS
        return disabled
        #else
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", let id = bundle.bundleIdentifier,
              let channel = bundle.infoDictionary?["MultplxChannel"] as? String else { return disabled }
        if channel == "homebrew", id == "com.kashyaptan.multplx.brew" { return .encryptedApplication(id: id) }
        let development = channel == "development" && id == "com.kashyaptan.multplx.dev"
        guard development || (channel == "release" && id == "com.kashyaptan.multplx" && LibraryKeychain.available),
              let task = SecTaskCreateFromSelf(nil) else { return disabled }
        func entitlement(_ name: String) -> Any? {
            SecTaskCopyValueForEntitlement(task, name as CFString, nil)
        }
        let appID = entitlement("com.apple.application-identifier") as? String
        let groups = entitlement("keychain-access-groups") as? [String]
        // Missing or invalid rights on a provisioned app must never downgrade a save.
        if development && appID == nil && groups == nil &&
            !FileManager.default.fileExists(atPath: bundle.bundleURL.appending(path: "Contents/embedded.provisionprofile").path) {
            return .encryptedApplication(id: id)
        }
        guard let team = bundle.infoDictionary?["MultplxTeamIdentifier"] as? String,
              let group = WidgetKeychainPolicy.privateGroup(id: id, team: team, appID: appID,
                                                           signer: entitlement("com.apple.developer.team-identifier") as? String,
                                                           groups: groups,
                                                           debug: entitlement("com.apple.security.get-task-allow") as? Bool)
        else { return disabled }
        return WidgetSecretVault(storage: .keychain, store: WidgetKeychainSecrets(group: group, client: AppleSecretItems()))
        #endif
    }
}

enum WidgetKeychainPolicy {
    static func privateGroup(id: String, team: String, appID: String?, signer: String?,
                             groups: [String]?, debug: Bool?) -> String? {
        let group = team + "." + id
        guard ["com.kashyaptan.multplx", "com.kashyaptan.multplx.dev"].contains(id),
              team.utf8.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }),
              signer == team, appID == group, groups == [group], debug != true else { return nil }
        return group
    }
}

/// Tests inject a dictionary-only peer. The live client is private to the
/// entitlement-checked application factory and absent from UI test setup.
protocol WidgetSecretItemClient: Sendable {
    func noninteractiveContext() -> Any
    func copy(_ request: [String: Any], result: inout CFTypeRef?) -> OSStatus
    func add(_ request: [String: Any]) -> OSStatus
    func update(_ request: [String: Any], _ changes: [String: Any]) -> OSStatus
    func delete(_ request: [String: Any]) -> OSStatus
}

private struct AppleSecretItems: WidgetSecretItemClient {
    func noninteractiveContext() -> Any {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    func copy(_ request: [String: Any], result: inout CFTypeRef?) -> OSStatus {
        SecItemCopyMatching(request as CFDictionary, &result)
    }

    func add(_ request: [String: Any]) -> OSStatus { SecItemAdd(request as CFDictionary, nil) }

    func update(_ request: [String: Any], _ changes: [String: Any]) -> OSStatus {
        SecItemUpdate(request as CFDictionary, changes as CFDictionary)
    }

    func delete(_ request: [String: Any]) -> OSStatus { SecItemDelete(request as CFDictionary) }
}

struct WidgetKeychainSecrets: WidgetSecretStore {
    private static let metadataLimit = 64 * 1024
    let group: String
    let client: any WidgetSecretItemClient

    private func query(_ home: String, _ item: WidgetSecretItem? = nil) throws -> [String: Any] {
        var result: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecUseAuthenticationContext as String: client.noninteractiveContext(),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: false,
            kSecAttrService as String: "Multplx.WidgetSecrets.v1/" + home
        ]
        if let item {
            result[kSecAttrAccount as String] = item.account
            // Compare the whole prior revision in the query. A concurrent
            // rotation, removal or regrant cannot affect a replacement item.
            result[kSecAttrGeneric as String] = try metadata(item)
        }
        return result
    }

    private func metadata(_ item: WidgetSecretItem) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(item), bytes.count <= Self.metadataLimit else {
            throw WidgetSecretError.unavailable
        }
        return bytes
    }

    func list(_ home: String) throws -> [WidgetSecretItem] {
        var request = try query(home)
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var response: CFTypeRef?
        let status = client.copy(request, result: &response)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = response as? [[String: Any]] else { throw WidgetSecretError.unavailable }
        return try rows.map { row in
            guard let metadata = row[kSecAttrGeneric as String] as? Data, metadata.count <= Self.metadataLimit,
                  let item = try? JSONDecoder().decode(WidgetSecretItem.self, from: metadata),
                  row[kSecAttrAccount as String] as? String == item.account,
                  metadata == (try self.metadata(item)) else { throw WidgetSecretError.unavailable }
            return item
        }
    }

    func value(_ home: String, _ item: WidgetSecretItem) throws -> Data {
        var request = try query(home, item)
        request[kSecReturnData as String] = true
        var response: CFTypeRef?
        try check(client.copy(request, result: &response))
        guard let value = response as? Data else { throw WidgetSecretError.unavailable }
        return value
    }

    func insert(_ home: String, _ item: WidgetSecretItem, _ value: Data) throws {
        var request = try query(home, item)
        request[kSecValueData as String] = value
        try check(client.add(request))
    }

    func update(_ home: String, _ item: WidgetSecretItem, to replacement: WidgetSecretItem, value: Data?) throws {
        let request = try query(home, item)
        var patch: [String: Any] = [kSecAttrGeneric as String: try metadata(replacement)]
        if let value { patch[kSecValueData as String] = value }
        try check(client.update(request, patch))
    }

    func delete(_ home: String, _ item: WidgetSecretItem) throws {
        try check(client.delete(try query(home, item)))
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: break
        case errSecDuplicateItem: throw WidgetSecretError.duplicate
        case errSecItemNotFound: throw WidgetSecretError.stale
        default: throw WidgetSecretError.unavailable
        }
    }
}

final class WidgetSessionSecrets: WidgetSecretStore {
    private struct Entry {
        let item: WidgetSecretItem
        let bytes: Data
    }

    private let entries = OSAllocatedUnfairLock(initialState: [String: [String: Entry]]())

    func list(_ home: String) -> [WidgetSecretItem] {
        entries.withLock { $0[home]?.values.map(\.item) ?? [] }
    }

    func value(_ home: String, _ item: WidgetSecretItem) throws -> Data {
        try entries.withLock {
            guard let entry = $0[home]?[item.account], entry.item == item else { throw WidgetSecretError.stale }
            return entry.bytes
        }
    }

    func insert(_ home: String, _ item: WidgetSecretItem, _ value: Data) throws {
        try entries.withLock {
            guard $0[home]?[item.account] == nil else { throw WidgetSecretError.duplicate }
            $0[home, default: [:]][item.account] = Entry(item: item, bytes: value)
        }
    }

    func update(_ home: String, _ item: WidgetSecretItem, to replacement: WidgetSecretItem, value: Data?) throws {
        try entries.withLock {
            guard let entry = $0[home]?[item.account], entry.item == item else { throw WidgetSecretError.stale }
            $0[home]?[item.account] = Entry(item: replacement, bytes: value ?? entry.bytes)
        }
    }

    func delete(_ home: String, _ item: WidgetSecretItem) throws {
        try entries.withLock {
            guard $0[home]?[item.account]?.item == item else { throw WidgetSecretError.stale }
            $0[home]?[item.account] = nil
        }
    }
}
