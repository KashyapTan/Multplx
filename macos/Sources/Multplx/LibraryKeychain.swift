import Foundation
import LocalAuthentication
import Security

protocol LibraryVault: Sendable {
    func store(home: String, id: String, revision: String, values: [String: String]) async throws
    func load(home: String, id: String, revision: String) async throws -> [String: String]
    func remove(home: String, id: String, revision: String) async throws
}

/// Device-only, application-private items. Never consult provider credentials
/// or fall back to a file when data-protection Keychain access is unavailable.
actor LibraryKeychain: LibraryVault {
    enum Failure: Error { case unavailable }

    // Packaging/seal.py provisions the data-protection access group only
    // for the distribution app. Development and tests use session entry.
    static var available: Bool {
        #if MULTPLX_DISTRIBUTION && !MULTPLX_UI_TESTS
        Bundle.main.bundleURL.pathExtension == "app"
        #else
        false
        #endif
    }

    private func query(_ home: String, _ id: String, _ revision: String) throws -> [String: Any] {
        guard Self.available else { throw Failure.unavailable }
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
                kSecUseDataProtectionKeychain as String: true,
                kSecUseAuthenticationContext as String: context,
                kSecAttrService as String: "Multplx.MCP/\(home)/\(id)",
                kSecAttrAccount as String: revision,
                kSecAttrSynchronizable as String: false]
    }

    func store(home: String, id: String, revision: String, values: [String: String]) throws {
        try Task.checkCancellation()
        var request = try query(home, id, revision)
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(values),
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            request.merge(attributes) { _, new in new }
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.unavailable }
    }

    func load(home: String, id: String, revision: String) throws -> [String: String] {
        var request = try query(home, id, revision)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { throw Failure.unavailable }
        return values
    }

    func remove(home: String, id: String, revision: String) throws {
        let request = try query(home, id, revision)
        let status = SecItemDelete(request as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable }
    }
}
