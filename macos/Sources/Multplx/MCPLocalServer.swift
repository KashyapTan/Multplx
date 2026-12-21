import Foundation

/// A command saved once in the workspace library. No provider profile writes.
struct MCPLocalServer: Encodable, Sendable {
    let name, command: String
    let args: [String]
    let cwd: String?
    let envVars: [String]

    init(_ draft: MCPDraft) throws {
        guard draft.usesLibrary, MCPDraft.identifier(draft.name), draft.name.utf8.count <= 64,
              !draft.name.hasPrefix("."), !draft.name.hasPrefix("-") else {
            throw WorkspaceFailure("Use up to 64 letters, numbers, underscores, dots or hyphens. Start with a letter, number or underscore.")
        }
        guard !draft.audience.destinations.isEmpty, !draft.audience.recipients.isEmpty else {
            throw WorkspaceFailure("Choose at least one destination and one role.")
        }
        let path = draft.command.contains("/")
        guard !draft.command.isEmpty, path || draft.command.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw WorkspaceFailure("Enter a program name or executable path. Add each argument separately.")
        }
        if path && !draft.command.hasPrefix("/") && draft.cwd.isEmpty {
            throw WorkspaceFailure("Choose a working directory for this relative path or enter an absolute executable path.")
        }
        guard draft.cwd.isEmpty || draft.cwd.hasPrefix("/") else {
            throw WorkspaceFailure("Enter an absolute path for the working directory.")
        }
        let names = draft.environment.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        envVars = names == [""] ? [] : names
        guard Set(envVars).count == envVars.count,
              envVars.allSatisfy({ MCPDraft.identifier($0) && $0.wholeMatch(of: #/[A-Za-z_][A-Za-z0-9_]*/#) != nil }) else {
            throw WorkspaceFailure("Enter each environment variable name once, separated by commas. Leave out values.")
        }
        name = draft.name
        command = draft.command
        args = draft.arguments.map(\.value)
        cwd = draft.cwd.isEmpty ? nil : draft.cwd
        guard try JSONEncoder().encode(self).count <= 65_536 else {
            throw WorkspaceFailure("Shorten the server arguments and try again.")
        }
    }
}

private struct MCPLocalRequest: Encodable, Sendable {
    let target: NativeTarget
    let action: Action

    struct Action: Encodable, Sendable {
        let kind: String
        let server: MCPLocalServer
        var choice: LibraryChoice?
        var id, revision: String?
    }

    struct Reply: Decodable, Sendable { let value: LibraryCatalog }
}

struct MCPLocalReview {
    let server: MCPLocalServer
    let item: LibraryItem
    let choice: LibraryChoice
    var editing: MCPInventory.Server?

    var requiresApproval: Bool { choice.enabled && item.requiresApproval }

    @MainActor static func preview(_ draft: MCPDraft, host: NativeHostStore, target: NativeTarget) async throws -> Self {
        let server = try MCPLocalServer(draft)
        let original = draft.editing
        if let original {
            guard original.canEditLocal, original.name == server.name,
                  draft.audience.conversationID == original.conversationID else { throw NativeHostError.stale }
        }
        let kind = original == nil ? "library_preview_local" : "library_preview_edit_local"
        let request = MCPLocalRequest(target: target, action: .init(kind: kind, server: server,
                                      id: original?.libraryID, revision: original?.revision))
        let reply: MCPLocalRequest.Reply = try await host.request("settings", request)
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        guard reply.value.items.count == 1, let item = reply.value.items.first,
              item.name == server.name, item.source == "multplx", !item.imported, item.projectID == nil,
              !item.id.isEmpty, !item.revision.isEmpty else { throw NativeHostError.invalidFrame }
        if let original, original.libraryID != item.id { throw NativeHostError.stale }
        if let reason = item.blocked { throw WorkspaceFailure(reason) }
        guard item.isLocal, !item.disabled, item.environment.sorted() == server.envVars.sorted(),
              item.sourceValues == !server.envVars.isEmpty else { throw NativeHostError.invalidFrame }
        for provider in LibraryAudience.providers where draft.audience.destinations.contains(provider) {
            if let reason = item.incompatible[provider] {
                throw WorkspaceFailure("\(LibraryAudience.label(provider)) — \(reason) Or deselect this destination.")
            }
        }
        var choice = draft.audience.choice(for: item, enable: original == nil || draft.enableLocal)
        choice.autostart = choice.enabled && draft.autostart
        return Self(server: server, item: item, choice: choice, editing: original)
    }

    @MainActor func add(host: NativeHostStore, target: NativeTarget, approved: Bool) async throws -> String? {
        guard !requiresApproval || approved else {
            throw WorkspaceFailure("Allow access to the listed variables or edit the command.")
        }
        var consent = choice
        consent.approveEnvironment = requiresApproval && approved
        let kind = editing == nil ? "library_add_local" : "library_edit_local"
        let request = MCPLocalRequest(target: target, action: .init(kind: kind, server: server, choice: consent,
                                      id: editing?.libraryID, revision: editing?.revision))
        let receipt: NativeReceipt = try await host.request("settings", request)
        guard receipt.status == "saved" else { throw NativeHostError.invalidFrame }
        var notices: [String] = []
        if let editing, let revision = editing.revision {
            do {
                try await LibraryBindings.shared.remove(home: target.homeID, id: item.id, revision: revision)
            } catch {
                notices.append("Automatic access was removed. Unlock your Mac and check Keychain for the previous entry.")
            }
        }
        if consent.approveEnvironment {
            let result = await LibraryBindings.changed(host: host, target: target, projectID: nil, ids: [item.id])
            if let notice = result.notice { notices.append(notice) }
        }
        return notices.isEmpty ? nil : notices.joined(separator: " ")
    }
}
