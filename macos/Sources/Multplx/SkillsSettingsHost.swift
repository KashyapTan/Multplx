import Foundation

/// Both catalogs belong to the root workspace. A child selection or a newer
/// turn must never change the recipient of a pending confirmation.
enum ExtensionSettings {
    enum Catalog: String, Encodable, Sendable { case mcp, skills, refreshMCP = "mcp_refresh" }

    enum Change: Encodable, Sendable {
        case importSkill(URL)
        case setSkill(String, Bool)
        case editSkill(ManagedSkill, String)
        case removeSkill(ManagedSkill)
        case addMCP(MCPDraft.Server)
        case editMCP(String, String, MCPDraft.Server)
        case removeMCP(String, String)
        case setMCPEnabled(String, String, Bool)

        private enum Key: String, CodingKey { case kind, path, skillID = "skill_id", enabled, server, name, revision, instructions }

        func encode(to encoder: Encoder) throws {
            var body = encoder.container(keyedBy: Key.self)
            switch self {
            case .importSkill(let url):
                guard url.isFileURL, url.path.hasPrefix("/") else {
                    throw WorkspaceFailure("Choose a local SKILL.md file or skill folder.")
                }
                try body.encode("import_skill", forKey: .kind)
                try body.encode(url.path, forKey: .path)
            case .setSkill(let id, let enabled):
                try body.encode("set_skill", forKey: .kind)
                try body.encode(id, forKey: .skillID)
                try body.encode(enabled, forKey: .enabled)
            case .editSkill(let skill, let instructions):
                try body.encode("edit_skill", forKey: .kind)
                try body.encode(skill.id, forKey: .skillID)
                try body.encode(skill.revision, forKey: .revision)
                try body.encode(instructions, forKey: .instructions)
            case .removeSkill(let skill):
                try body.encode("remove_skill", forKey: .kind)
                try body.encode(skill.id, forKey: .skillID)
                try body.encode(skill.revision, forKey: .revision)
            case .addMCP(let server):
                try body.encode("add_mcp", forKey: .kind)
                try body.encode(server, forKey: .server)
            case .editMCP(let name, let revision, let server):
                try body.encode("edit_mcp", forKey: .kind)
                try body.encode(name, forKey: .name)
                try body.encode(revision, forKey: .revision)
                try body.encode(server, forKey: .server)
            case .setMCPEnabled(let name, let revision, let enabled):
                try body.encode("set_mcp_enabled", forKey: .kind)
                try body.encode(name, forKey: .name)
                try body.encode(revision, forKey: .revision)
                try body.encode(enabled, forKey: .enabled)
            case .removeMCP(let name, let revision):
                try body.encode("remove_mcp", forKey: .kind)
                try body.encode(name, forKey: .name)
                try body.encode(revision, forKey: .revision)
            }
        }
    }

    private struct Request<Action: Encodable & Sendable>: Encodable, Sendable {
        let target: NativeTarget
        let action: Action
    }

    private struct List: Encodable, Sendable {
        let kind: String
        var name: String?
        var revision: String?
        var skillID: String?
        var cursor: String?
    }
    private struct Reply<Value: Decodable & Sendable>: Decodable, Sendable { let value: Value }

    @MainActor static func liveTarget(_ host: NativeHostStore) -> NativeTarget? {
        guard host.hasLiveSnapshot, let main = host.snapshot?.main, !main.archived else { return nil }
        return main.target
    }

    @MainActor static func current(_ host: NativeHostStore) -> NativeTarget? {
        guard host.isReady, let main = host.snapshot?.main, !main.archived else { return nil }
        return main.target
    }

    @MainActor static func read<Value: Decodable & Sendable>(
        _ catalog: Catalog, host: NativeHostStore, target: NativeTarget, review: MCPInventory.Server? = nil,
        cursor: String? = nil
    ) async throws -> Value {
        guard current(host) == target else { throw NativeHostError.stale }
        let kind = review == nil ? catalog.rawValue : "review_mcp"
        let action = List(kind: cursor == nil ? kind : "mcp_page",
                          name: review?.name, revision: review?.revision, cursor: cursor)
        let reply: Reply<Value> = try await host.request("settings", Request(target: target, action: action),
                                                         decodeInBackground: true)
        if catalog == .skills, liveTarget(host) == target, !host.isReady {
            _ = await host.readySnapshot(for: target)
        }
        guard current(host) == target else { throw NativeHostError.stale }
        return reply.value
    }

    struct Preview: Encodable, Sendable {
        let kind = "view_skill"
        let skillID: String
        let revision: String?
        let library: Bool
        let projectID: String?
    }

    @MainActor static func viewSkill(_ action: Preview, host: NativeHostStore, target: NativeTarget) async throws -> SkillPreview {
        guard await host.readySnapshot(for: target) != nil, current(host) == target else { throw NativeHostError.stale }
        let reply: Reply<SkillPreview> = try await host.request("settings", Request(target: target, action: action),
                                                               decodeInBackground: true)
        guard liveTarget(host) == target else { throw NativeHostError.stale }
        return reply.value
    }

    @MainActor static func reviewSkill(_ skill: ManagedSkill, host: NativeHostStore, target: NativeTarget) async throws -> SkillInstructions {
        guard current(host) == target else { throw NativeHostError.stale }
        let action = List(kind: "review_skill", revision: skill.revision, skillID: skill.id)
        let reply: Reply<SkillInstructions> = try await host.request("settings", Request(target: target, action: action))
        guard current(host) == target else { throw NativeHostError.stale }
        return reply.value
    }

    @MainActor static func save(_ change: Change, host: NativeHostStore, target: NativeTarget) async throws {
        guard current(host) == target else { throw NativeHostError.stale }
        let receipt: NativeReceipt = try await host.request("settings", Request(target: target, action: change))
        guard receipt.status == "saved" else {
            throw NativeHostError(code: "unconfirmed", message: "Refresh to check whether your change was saved.")
        }
    }

    static func message(_ error: Error, writing: Bool) -> String {
        if let validation = error as? WorkspaceFailure { return validation.localizedDescription }
        if let host = error as? NativeHostError {
            switch host.code {
            case "invalid_state", "unsupported": return host.message
            case "stale_target": return "The workspace changed. Refresh and review the latest settings."
            default: break
            }
        }
        return writing ? "The change is unconfirmed. Refresh and check the saved settings before trying again."
                       : "Could not load settings. Check the workspace connection and refresh."
    }
}
