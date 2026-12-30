import Foundation

/// The host authenticates the whole actor context, including project, role,
/// account, effective access and session. Never identify an agent by its label.
struct SecretActionRequester: WidgetSecretRedacted, Codable, Hashable, Sendable {
    let principal: String
    let permission: String
    let name: String

    init(principal: String, permission: String, name: String) {
        self.principal = principal
        self.permission = permission
        self.name = Self.displayName(name)
    }

    var fingerprint: String { validPrincipal ? String(principal.prefix(12)) : "Unknown" }

    private var validPrincipal: Bool {
        principal.utf8.count == 64 && principal.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var valid: Bool {
        validPrincipal && (permission == "workspace_edit" || permission == "full_access")
            && name.utf8.elementsEqual(Self.displayName(name).utf8)
    }

    private static func displayName(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(text.utf8.count), !WidgetSecretBinding.sensitive(text),
              text.unicodeScalars.allSatisfy({ scalar in
                  guard !scalar.properties.isDefaultIgnorableCodePoint else { return false }
                  switch scalar.properties.generalCategory {
                  case .format, .control, .unassigned, .surrogate, .privateUse, .lineSeparator, .paragraphSeparator:
                      return false
                  default: return true
                  }
              }) else { return "Agent" }
        return text
    }
}

enum SecretActionRecipient: WidgetSecretRedacted, Codable, Hashable, Sendable {
    case https(String)
    case local(SecretLocalProgram)

    // Structural checks only. The local executor must pin and revalidate the
    // selected program at delivery, even after a successful policy lookup.
    var valid: Bool {
        switch self {
        case .https(let destination): WidgetSecretBinding.validDestination(destination)
        case .local(let program): program.isValid
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.https(let a), .https(let b)): a.utf8.elementsEqual(b.utf8)
        case (.local(let a), .local(let b)): a == b && a.path.utf8.elementsEqual(b.path.utf8)
        default: false
        }
    }
}

enum WidgetSecretPermissionMode: String, Codable, Hashable, Sendable {
    case ask, always
}

struct WidgetSecretPermission: WidgetSecretRedacted, Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let requester: SecretActionRequester
    let recipient: SecretActionRecipient
    let mode: WidgetSecretPermissionMode

    fileprivate var valid: Bool {
        guard requester.valid, recipient.valid else { return false }
        if case .local = recipient { return requester.permission == "full_access" }
        return true
    }
}

/// Private credential metadata, stored only with the protected item. An exact
/// preference selects a recipient for review or reuse. It is never a capability
/// to read a value, skip a host claim, unlock the vault or retry a failed use.
struct WidgetSecretPolicy: WidgetSecretRedacted, Codable, Hashable, Sendable {
    private static let capacity = 16

    private struct Identity: Hashable {
        let principal: String
        let actor: String
    }

    private struct Entry: WidgetSecretRedacted, Codable, Hashable, Sendable {
        let principal: String
        let permission: WidgetSecretPermission
        var identity: Identity { Identity(principal: principal, actor: permission.requester.principal) }
    }

    // Change this version if either operation's fixed delivery contract changes.
    private let version: Int
    private let home: String
    private let alias: String
    private let credentialID: UUID
    private var entries: [Entry]

    init(alias: String, credentialID: UUID, in scope: WidgetSecretScope) throws {
        version = 1
        home = scope.home
        self.alias = alias
        self.credentialID = credentialID
        entries = []
        guard principal(in: scope) != nil else { throw WidgetSecretError.unauthorized }
    }

    func valid(alias: String, credentialID: UUID, home: String) -> Bool {
        guard version == 1, self.alias.utf8.elementsEqual(alias.utf8), WidgetSecretVault.validAlias(alias),
              self.credentialID == credentialID, self.home.utf8.elementsEqual(home.utf8), !home.isEmpty,
              entries.count <= Self.capacity else { return false }
        var ids = Set<UUID>()
        var requesters = Set<Identity>()
        for entry in entries {
            let permission = entry.permission
            guard !entry.principal.isEmpty, entry.principal.utf8.allSatisfy({ $0 < 128 }), permission.valid,
                  ids.insert(permission.id).inserted,
                  requesters.insert(entry.identity).inserted else { return false }
        }
        return true
    }

    private func principal(in scope: WidgetSecretScope) -> String? {
        guard scope.valid, valid(alias: alias, credentialID: credentialID, home: scope.home) else { return nil }
        return scope.principal
    }

    func permissions(in scope: WidgetSecretScope) -> [WidgetSecretPermission] {
        guard let principal = principal(in: scope) else { return [] }
        return entries.compactMap { $0.principal == principal ? $0.permission : nil }
    }

    func permission(for requester: SecretActionRequester, in scope: WidgetSecretScope) -> WidgetSecretPermission? {
        guard requester.valid else { return nil }
        return permissions(in: scope).first { $0.requester == requester }
    }

    /// The alias alone must identify one unambiguous operation per actor.
    /// Changing the recipient replaces the old preference, including Always.
    func remembering(_ requester: SecretActionRequester, recipient: SecretActionRecipient,
                     mode: WidgetSecretPermissionMode, in scope: WidgetSecretScope) throws -> Self {
        let permission = WidgetSecretPermission(id: UUID(), requester: requester, recipient: recipient, mode: mode)
        guard let principal = principal(in: scope), permission.valid else { throw WidgetSecretError.unauthorized }
        let entry = Entry(principal: principal, permission: permission)
        var next = self
        if let index = entries.firstIndex(where: { $0.identity == entry.identity }) {
            next.entries[index] = entry
        } else {
            guard entries.count < Self.capacity else { throw WidgetSecretError.permissionLimit }
            next.entries.append(entry)
        }
        return next
    }

    func changing(_ permission: WidgetSecretPermission, to mode: WidgetSecretPermissionMode,
                  in scope: WidgetSecretScope) throws -> Self {
        guard self.permission(for: permission.requester, in: scope) == permission else { throw WidgetSecretError.stale }
        return try remembering(permission.requester, recipient: permission.recipient, mode: mode, in: scope)
    }

    func removing(_ permission: WidgetSecretPermission, in scope: WidgetSecretScope) throws -> Self? {
        guard self.permission(for: permission.requester, in: scope) == permission else { throw WidgetSecretError.stale }
        var next = self
        next.entries.removeAll { $0.permission.id == permission.id }
        return next.entries.isEmpty ? nil : next
    }
}
