import CryptoKit
import Foundation

protocol WidgetSecretRedacted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension WidgetSecretRedacted {
    var description: String { "<private>" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

enum WidgetSecretStorage: Hashable, Sendable {
    case keychain, archive, session, unavailable
}

enum WidgetSecretStatus: Hashable, Sendable {
    case keychain, needsSetup, locked, unlocked, session, unavailable
}

enum WidgetSecretError: LocalizedError, Equatable, Sendable {
    case unavailable, invalidAlias, duplicate, invalidInput, stale, invalidBinding, unauthorized, limit
    case passphrase, mismatch, locked, changed, permissionLimit, permissionStorage

    var errorDescription: String? {
        switch self {
        case .unavailable: "Couldn’t access private storage. Check your Mac and try again."
        case .passphrase: "Use a passphrase of 20 to 256 UTF-8 bytes."
        case .mismatch: "The passphrases don’t match."
        case .locked: "Couldn’t unlock Secrets. Check your passphrase and the saved vault."
        case .changed: "The saved vault changed. Unlock Secrets again."
        case .invalidAlias: "Use a short name beginning with a letter and containing only letters, numbers, dashes or underscores."
        case .duplicate: "This name or connection is already in use."
        case .invalidInput: "Enter a secret of up to 4,096 bytes."
        case .stale: "This secret or workspace changed. Check Secrets and try again."
        case .invalidBinding: "Choose a supported connection and a valid access token."
        case .unauthorized: "This connection needs access. Review it in Secrets."
        case .limit: "Remove an unused secret before adding another."
        case .permissionLimit:
            "This secret has 16 permissions across sessions. Allow once or remove permissions in Settings → Secrets."
        case .permissionStorage:
            "Can’t verify saved permissions. Check access to this Mac’s cache and repair permissions in Settings → Secrets."
        }
    }
}

/// Only the stable workspace identifies the collection. The host owner changes
/// on restart. Controls and live mounts must be refreshed, while exact grants
/// may resume with the same verified account, session and installed release.
struct WidgetSecretScope: WidgetSecretRedacted, Hashable, Sendable {
    let home: String
    private let owner: String
    private let user, session: String?
    let principal: String?

    init(homeID: String, ownerID: String, sessionID: String? = nil, account: String? = nil) {
        home = homeID.isEmpty ? "" : Self.digest([homeID])
        owner = ownerID.isEmpty ? "" : Self.digest([ownerID])
        session = sessionID.map { Self.digest([$0]) }
        user = account.flatMap { $0.isEmpty ? nil : Self.digest([homeID, $0]) }
        if let sessionID, !sessionID.isEmpty, let account, !account.isEmpty {
            principal = Self.digest([homeID, sessionID, account])
        } else {
            principal = nil
        }
    }

    var valid: Bool { !home.isEmpty && !owner.isEmpty }

    func sharesVault(with next: Self) -> Bool {
        valid && next.valid && home == next.home && owner == next.owner && user == next.user
    }

    private static func digest(_ fields: [String]) -> String {
        var hash = SHA256()
        for field in fields {
            hash.update(data: Data("\(field.utf8.count):".utf8))
            hash.update(data: Data(field.utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }
}

struct WidgetSecretRecord: WidgetSecretRedacted, Identifiable, Hashable, Sendable {
    let id: UUID
    let alias: String
    let binding: WidgetSecretBinding?
    let revision: UUID
    let scope: WidgetSecretScope
    let canBind, hasCurrentAccess: Bool
    let storage: WidgetSecretStorage
}

extension WidgetSecretVault {
    static func suggestedAlias() -> String {
        "secret-" + UUID().uuidString.prefix(8).lowercased()
    }

    static func temporaryAlias(_ alias: String) -> String {
        alias.lowercased().hasPrefix("temp-") ? alias : "temp-" + alias
    }

    /// Restrict newly typed references separately from generated names and
    /// prior records. A name may be copied into a user-authored message.
    static func validCustomAlias(_ name: String) -> Bool {
        guard (4...21).contains(name.utf8.count), validAlias(name) else { return false }
        let words = name.split(separator: "-", omittingEmptySubsequences: false)
        let reserved: Set<String> = [
            "temp", "secret", "token", "password", "passwd", "privatekey", "apikey", "accesskey", "auth",
            "bearer", "credential", "cookie", "session", "key", "sk", "ghp", "gho", "githubpat", "xoxb",
            "akia", "eyj", "allow", "deny", "approve", "grant", "revoke", "always", "ignore", "execute",
            "exec", "run", "send"
        ]
        guard (1...2).contains(words.count),
              (4...20).contains(words.joined().utf8.count), !reserved.contains(words.joined()) else { return false }
        return words.allSatisfy { word in
            (2...10).contains(word.utf8.count) && word.utf8.allSatisfy { (97...122).contains($0) }
                && !reserved.contains(String(word))
        }
    }

    static func validAlias(_ alias: String) -> Bool {
        let bytes = alias.utf8
        func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
        guard (1...40).contains(bytes.count), let first = bytes.first, letter(first) else { return false }
        return !WidgetSecretBinding.sensitive(alias) && bytes.allSatisfy { letter($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
}

/// A private declaration has no endpoint, request body, headers or parameters.
/// It selects a fixed GET and its integer/boolean projection on one release.
struct WidgetSecretSource: WidgetSecretRedacted, Hashable, Codable, Sendable {
    let widgetID: String
    let version, generation: UInt64
    let digest, name: String
    let fields: [String]

    var valid: Bool {
        func slug(_ value: String, limit: Int) -> Bool {
            (1...limit).contains(value.utf8.count) && value.first?.isLowercase == true &&
                value.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
        }
        return slug(widgetID, limit: 48) && version > 0 && generation > 0 &&
            digest.utf8.count == 64 && digest.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase } &&
            name.hasPrefix("private.") && slug(String(name.dropFirst(8)), limit: 32) &&
            (1...8).contains(fields.count) && Set(fields).count == fields.count &&
            fields.allSatisfy { field in
                (1...32).contains(field.utf8.count) && field.first?.isLetter == true &&
                    field.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            }
    }
}

struct WidgetSecretBinding: WidgetSecretRedacted, Hashable, Codable, Sendable {
    enum Operation: String, Codable, Sendable { case getJSONBearer }
    let source: WidgetSecretSource
    let destination: String
    let operation: Operation

    init(source: WidgetSecretSource, destination: String) {
        self.source = source
        self.destination = destination
        operation = .getJSONBearer
    }

    var valid: Bool { source.valid && Self.validDestination(destination) }

    // Mirror the host's public DNS and plain-path checks. The host also
    // validates DNS answers and owns the no-redirect network transport.
    static func validDestination(_ text: String) -> Bool {
        guard text.utf8.count <= 256, text.hasPrefix("https://"), text.utf8.allSatisfy({ $0 < 128 }),
              let slash = text.dropFirst(8).firstIndex(of: "/") else { return false }
        let labels = text[text.index(text.startIndex, offsetBy: 8)..<slash].split(separator: ".", omittingEmptySubsequences: false)
        let path = text[slash...]
        guard labels.count >= 2, let last = labels.last, !last.isEmpty, last.allSatisfy(\.isLetter),
              !["local", "localhost", "internal", "onion", "arpa"].contains(String(last)),
              !path.contains("//"), !sensitive(text) else { return false }
        return labels.allSatisfy { label in
            label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                !label.hasPrefix("xn--") && label.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" } &&
                publicPart(label)
        } && path.split(separator: "/").allSatisfy(publicPart)
    }

    private static func publicPart(_ part: Substring) -> Bool {
        guard !part.isEmpty, part.count <= 64, part.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }),
              part.split(separator: ".").allSatisfy({ $0.count < 32 }) else { return false }
        let name = part.lowercased().filter { $0.isLetter || $0.isNumber }
        return !["", "key", "sig", "code", "user", "email", "account", "state", "url", "nonce", "callback", "redirect"].contains(name)
            && !["secret", "passwd", "password", "token", "auth", "apikey", "cookie", "credential",
                 "session", "accesskey", "signature", "bearer", "privatekey"].contains(where: name.contains)
    }

    static func sensitive(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.contains { $0.hasPrefix("sk-") }
            || ["ghp_", "github_pat_", "xoxb-", "xoxp-", "akia", "eyj", "api_key", "api-key"].contains(where: lower.contains)
    }
}

/// The private store atomically replaces this metadata and the item value.
/// A new revision invalidates stale controls, stale requests and pending results.
struct WidgetSecretItem: WidgetSecretRedacted, Codable, Equatable, Sendable {
    let id: UUID
    let alias: String
    let revision: UUID
    let bearer: Bool
    let binding: WidgetSecretBinding?
    let principal: String?
    // Stable across a vault unlock and independent of widget approvals.
    // Older records use their unique ID until the first value replacement.
    let generation: UUID?
    let policy: WidgetSecretPolicy?

    var credentialID: UUID { generation ?? id }

    var account: String { alias.lowercased() }

    var temporary: Bool { account.hasPrefix("temp-") }

    func record(in scope: WidgetSecretScope, storage: WidgetSecretStorage) -> WidgetSecretRecord {
        WidgetSecretRecord(id: id, alias: alias, binding: binding, revision: revision, scope: scope,
                           canBind: bearer, hasCurrentAccess: principal != nil && principal == scope.principal,
                           storage: temporary ? .session : storage)
    }

    func replacing(bearer: Bool? = nil, binding: WidgetSecretBinding? = nil, principal: String? = nil) -> Self {
        Self(id: id, alias: alias, revision: UUID(), bearer: bearer ?? self.bearer,
             binding: binding, principal: principal, generation: bearer == nil ? generation : UUID(),
             policy: bearer == nil ? policy : nil)
    }

    func replacingPolicy(_ policy: WidgetSecretPolicy?) -> Self {
        Self(id: id, alias: alias, revision: UUID(), bearer: bearer, binding: binding, principal: principal,
             generation: generation, policy: policy)
    }
}

extension Notification.Name {
    static let widgetSecretVaultDidChange = Notification.Name("Multplx.WidgetSecretVaultDidChange")
}
