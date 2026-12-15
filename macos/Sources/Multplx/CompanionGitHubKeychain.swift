import Foundation
import Security

struct GitHubTokens: Codable, Sendable {
    let access: String
    var expires: Date?
    var refresh: String?
    var refreshExpires: Date?
}

protocol GitHubVault: Sendable {
    func load(_ account: GitHubAccount) async throws -> GitHubTokens
    func replace(_ pair: GitHubTokens, for account: GitHubAccount) async throws
    func remove(_ account: GitHubAccount) async throws
}

actor GitHubKeychain: GitHubVault {
    // Data protection confines access to the signed application's default access group.
    // Never fall back to file storage or a shared login Keychain item.
    private func query(_ account: GitHubAccount) -> [String: Any] {
        let reg = account.registration
        return [kSecClass as String: kSecClassGenericPassword,
                kSecUseDataProtectionKeychain as String: true,
                kSecAttrService as String: "Multplx.GitHub/\(reg.site.host)/\(reg.client)",
                kSecAttrAccount as String: String(account.id),
                kSecAttrSynchronizable as String: false]
    }

    func load(_ account: GitHubAccount) throws -> GitHubTokens {
        var request = query(account)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { throw GitHubError.signIn }
        guard status == errSecSuccess, let data = result as? Data,
              let pair = try? JSONDecoder().decode(GitHubTokens.self, from: data) else { throw GitHubError.keychain }
        return pair
    }

    func replace(_ pair: GitHubTokens, for account: GitHubAccount) throws {
        try Task.checkCancellation()
        var request = query(account)
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(pair),
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            request.merge(attributes) { _, new in new }
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GitHubError.keychain }
    }

    func remove(_ account: GitHubAccount) throws {
        let result = SecItemDelete(query(account) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw GitHubError.keychain }
    }
}
