import Foundation

extension MCPInventory.Server {
    var canEditLocal: Bool {
        !managed && origin == "local" && sourceProvider == "multplx" && transport == "stdio"
            && libraryID?.isEmpty == false && revision?.isEmpty == false && projectID == nil
    }

    var canEdit: Bool { canManageSettings || canEditLocal }

    var discoveryProvider: String? {
        guard transport == "native", !managed, let sourceProvider,
              harnesses.contains(where: { $0.harness == sourceProvider }) else { return nil }
        return sourceProvider
    }
}

/// Load transport details only for an explicitly selected Multplx definition.
/// The host verifies the revision and supplies names of variables, never their values.
private struct MCPDefinition: Decodable, Sendable {
    let name, revision: String
    let transport, command, url, cwd: String?
    let targets, args, envVars: [String]?

    enum CodingKeys: String, CodingKey {
        case name, revision, transport, command, url, cwd, targets, args
        case envVars = "env_vars"
    }

    struct Action: Encodable, Sendable {
        let kind, revision: String
        let name, id: String?
    }

    struct Request: Encodable, Sendable {
        let target: NativeTarget
        let action: Action
    }

    struct Reply: Decodable, Sendable { let value: MCPDefinition }

    func draft(for server: MCPInventory.Server) throws -> MCPDraft {
        guard name == server.name, revision == server.revision else { throw NativeHostError.stale }
        var draft = MCPDraft(name: name, remote: server.transport == "http", address: url ?? "",
                             command: command ?? "", arguments: (args ?? []).map { .init($0) },
                             workspaceSettings: server.canManageSettings, cwd: cwd ?? "",
                             environment: (envVars ?? []).joined(separator: ", "), editing: server)
        if server.canEditLocal {
            guard let command, !command.isEmpty, url == nil else { throw NativeHostError.invalidFrame }
            draft.audience = LibraryAudience(destinations: Set(server.providers ?? []),
                                             recipients: Set(server.roles ?? []),
                                             conversationID: server.conversationID)
        } else {
            guard let targets, !targets.isEmpty, transport == server.transport,
                  (draft.remote ? url != nil && command == nil : command != nil && url == nil)
            else { throw NativeHostError.invalidFrame }
            draft.targets = Set(targets.compactMap(ChatHarness.init(rawValue:)))
            guard draft.targets.count == targets.count else { throw NativeHostError.invalidFrame }
        }
        return draft
    }
}

extension MCPDraft {
    @MainActor static func read(_ server: MCPInventory.Server, host: NativeHostStore,
                                target: NativeTarget) async throws -> Self {
        guard server.canEdit, let revision = server.revision, ExtensionSettings.current(host) == target else {
            throw NativeHostError.stale
        }
        let local = server.canEditLocal
        let action = MCPDefinition.Action(kind: local ? "library_read_local" : "read_mcp", revision: revision,
                                          name: local ? nil : server.name, id: local ? server.libraryID : nil)
        let request = MCPDefinition.Request(target: target, action: action)
        let reply: MCPDefinition.Reply = try await host.request("settings", request)
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        return try reply.value.draft(for: server)
    }
}
