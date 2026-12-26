import CryptoKit
import Foundation

struct MCPInventory: Decodable, Equatable, Sendable {
    struct Provider: Decodable, Equatable, Sendable {
        let harness, status, detail: String
        var name: String { ChatHarness(rawValue: harness)?.displayName ?? LibraryAudience.label(harness) }
    }

    struct Assignment: Decodable, Equatable, Sendable {
        let projectID, conversationID: String?
        let roles: [String]
        let enabled, excluded, suspended: Bool

        enum CodingKeys: String, CodingKey {
            case projectID = "project_id", conversationID = "conversation_id", roles, enabled, excluded, suspended
        }

        var status: String {
            if excluded { return suspended ? "Excluded · Review" : "Excluded" }
            if suspended { return "Suspended" }
            return enabled ? "Assigned" : "Disabled"
        }
    }

    struct Server: Decodable, Equatable, Sendable {
        let name, transport, source: String
        let managed: Bool
        let revision: String?
        let harnesses: [Provider]
        let tools: [String]
        let codexEnabled: Bool?

        var id, kind, origin, sourceProvider, plugin, projectID, conversationID, libraryID: String?
        var providers, roles, liveChats, pendingTools: [String]?
        var effective: [String: [String]]?
        var assignments: [Assignment]?
        var observedAt, lastUsedAt: UInt64?
        var authenticated, excludable, savedOnly: Bool?
        var toolCount, pendingToolCount: Int?
        var configuration: MCPConfiguration?
        var enabled, autostart: Bool?

        enum CodingKeys: String, CodingKey {
            case name, transport, source, managed, revision, harnesses, tools, codexEnabled
            case configuration, enabled, autostart
            case id, kind, origin, plugin, providers, roles, effective, authenticated, excludable, assignments
            case sourceProvider = "source_provider", liveChats = "live_chats", savedOnly = "saved_only"
            case pendingTools = "pending_tools", pendingToolCount = "pending_tool_count"
            case projectID = "project_id", conversationID = "conversation_id", libraryID = "library_id"
            case observedAt = "observed_at", lastUsedAt = "last_used_at", toolCount = "tool_count"
        }

        var identity: String {
            if let id, !id.isEmpty { return id }
            // Older hosts scoped names by profile. Don't key by position or a changing revision.
            let profiles = harnesses.map(\.harness).sorted().joined(separator: ",")
            return [source, transport, name, profiles, projectID ?? "", libraryID ?? ""].joined(separator: "\u{1f}")
        }

        // A provider can report the same label through both its configuration
        // and its CLI. Plugin and project sources share the same source text.
        enum Report: String { case file = "Config file", cli = "CLI", saved = "Saved rule" }

        var report: Report? {
            if savedOnly == true { return .saved }
            guard !managed, let origin, ["provider", "plugin", "project"].contains(origin) else { return nil }
            if transport == "native" || source == "Provider CLI" { return .cli }
            if libraryID == nil { return .file }
            return nil
        }

        var canManageSettings: Bool {
            managed && (origin == nil || origin == "settings") && revision?.isEmpty == false
        }

        var canChangeCodex: Bool {
            guard canManageSettings, let codexEnabled else { return false }
            return codexEnabled || harnesses.contains { $0.harness == "codex" && $0.status == "configured" }
        }
    }

    struct Review: Decodable, Sendable {
        let revision: String
        let command, url, digest: String?
        let args: [String]?

        enum CodingKeys: String, CodingKey {
            case revision, command, url, args, digest = "executable_sha256"
        }

        func validates(_ server: Server) -> Bool {
            guard let original = server.revision else { return false }
            switch server.transport {
            case "stdio":
                guard let digest, digest.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else { return false }
                return revision == original + "." + digest && command?.hasPrefix("/") == true && url == nil
            case "http":
                return revision == original + ".http" && url?.isEmpty == false && command == nil
            default: return false
            }
        }
    }

    let servers: [Server]
    let warnings: [String]
    var cursor: String?
    var nativeRevision: String?
    var nativeDiscovery: [String: String]?
    var nativeObservedAt: [String: UInt64]?

    enum CodingKeys: String, CodingKey {
        case servers, warnings, cursor
        case nativeRevision = "native_revision"
        case nativeDiscovery = "native_discovery", nativeObservedAt = "native_observed_at"
    }

    var rows: [MCPServerRow] { rows(projects: [:]) }

    // Count the complete catalog before filtering, so search and reordering
    // never change which control opens a particular registration.
    func rows(projects: [String: String]) -> [MCPServerRow] {
        var seen = Set<String>()
        var duplicates = Set<String>()
        for server in servers where !seen.insert(server.name).inserted {
            duplicates.insert(server.name)
        }
        return servers.map {
            MCPServerRow(server: $0, projects: projects, disambiguate: duplicates.contains($0.name))
        }
    }
}

struct MCPServerRow: Identifiable, Sendable {
    let server: MCPInventory.Server
    let controlID: String
    let tools, pendingTools: [String]
    let source: String
    let project: String?
    let assignments: [Access]
    private let searchable: String
    var id: String { server.identity }
    var name: String { server.name }

    struct Access: Identifiable, Sendable {
        let assignment: MCPInventory.Assignment
        let label: String
        var id: String? { assignment.projectID }
    }

    init(server: MCPInventory.Server, projects: [String: String] = [:], disambiguate: Bool = false) {
        self.server = server
        if disambiguate {
            // Host-approved names exclude "#". Never expose the registration
            // handle or a legacy identity containing project/profile fields.
            let token = Data(SHA256.hash(data: Data(server.identity.utf8))).base64EncodedString()
            controlID = server.name + "#" + token
        } else {
            controlID = server.name
        }
        let disclosed = Set(server.tools.filter(MCPDraft.identifier))
        tools = disclosed.sorted()
        pendingTools = Set((server.pendingTools ?? []).filter(MCPDraft.identifier)).subtracting(disclosed).sorted()
        project = server.projectID.map { projects[$0] ?? "Project" }
        let origin: String
        switch server.origin {
        case "organization": origin = "Organization-managed " + Self.kind(server)
        case "application": origin = "Application connector"
        case "plugin": origin = server.kind == "plugin" ? "Provider plugin" : "Plugin " + Self.kind(server)
        case "provider": origin = Self.kind(server)
        case "local": origin = "Local command"
        case "library": origin = "Tool library · " + Self.kind(server)
        case "project": origin = "Project " + Self.kind(server)
        case "runtime": origin = "Session " + Self.kind(server)
        default:
            switch server.transport {
            case "stdio": origin = "Local command"
            case "http": origin = "Remote MCP"
            default: origin = Self.kind(server)
            }
        }
        // Keep the distinction visible even when the subtitle truncates.
        var parts = [server.report?.rawValue, origin].compactMap { $0 }
        let provider = server.sourceProvider.map(LibraryAudience.label)
        let labels: [String?] = [server.origin == nil || server.origin == "settings" ? server.source : nil,
                                  provider, server.plugin, project]
        for label in labels.compactMap({ $0 }) where !label.isEmpty && !parts.contains(label) {
            parts.append(label)
        }
        source = parts.joined(separator: " · ")
        let statuses = server.harnesses.flatMap { [$0.name, Self.status($0.status)] }
        assignments = (server.assignments ?? []).map { assignment in
            let scope = assignment.projectID.map { projects[$0] ?? "Project" } ?? "Workspace"
            let roles = assignment.roles.isEmpty ? "All roles" : LibraryAudience.names(assignment.roles)
            let pending = server.savedOnly == true && assignment.enabled && !assignment.suspended && !assignment.excluded
            let status = pending ? "Saved assignment" : assignment.status
            return Access(assignment: assignment, label: [scope, status, roles].joined(separator: " · "))
        }
        let audience = LibraryAudience.names((server.roles ?? []) + (server.providers ?? []))
        let metadata = [server.name, source, server.source, audience] + statuses + assignments.map(\.label)
        searchable = (metadata + tools + pendingTools).joined(separator: "\n")
    }

    private static func kind(_ server: MCPInventory.Server) -> String {
        switch server.kind {
        case "application", "app", "connector": "app connector"
        case "plugin": "plugin"
        default: "MCP"
        }
    }

    private var states: [String] { server.harnesses.map(\.status) }

    var issue: String? {
        if server.savedOnly == true {
            if !assignments.isEmpty && assignments.allSatisfy({ $0.assignment.excluded }) {
                return "Excluded · Review"
            }
            return "Needs verification"
        }
        if states.contains("auth_required") { return "Sign-in required" }
        if states.contains(where: { ["failed", "conflict", "missing", "unavailable"].contains($0) }) {
            return "Needs attention"
        }
        if states.contains("restricted") { return "Restricted" }
        return nil
    }

    // A saved assignment, successful past use or a list of tools is not live evidence.
    var summary: String {
        if let issue { return issue }
        if states.contains("connected") { return "Connected" }
        if states.contains("available") { return "Available natively" }
        if states.contains("discovering") { return "Discovering…" }
        if states.contains("assigned") { return "Assigned" }
        if states.contains("previously_used") { return "Previously used" }
        if server.codexEnabled == false { return "Off in Codex" }
        if states.contains("configured") { return server.codexEnabled == true ? "Enabled" : "Configured" }
        return Self.status(states.first ?? "unknown")
    }

    var emptyToolsHint: String? {
        guard server.managed, server.codexEnabled == true, tools.isEmpty,
              let codex = server.harnesses.first(where: { $0.harness == "codex" }) else { return nil }
        switch codex.status {
        case "configured": return "Refresh during a Codex turn to see available tools."
        case "connected": return "No tool names to display."
        default: return nil
        }
    }

    static func status(_ raw: String) -> String {
        switch raw {
        case "connected": "Connected at refresh"
        case "available": "Available natively"
        case "auth_required": "Sign-in required"
        case "needs_assignment": "Needs assignment"
        case "not_started": "Not started"
        case "previously_used": "Previously used"
        case "failed", "unsupported", "unavailable": "Unavailable"
        case "configured", "disabled", "missing", "conflict", "assigned", "discovering", "excluded", "restricted":
            raw.capitalized
        default: "Unknown"
        }
    }

    func matches(_ search: String) -> Bool {
        search.isEmpty || searchable.localizedStandardContains(search) || summary.localizedStandardContains(search)
    }

    var libraryAction: String? {
        guard server.libraryID?.isEmpty == false else { return nil }
        if server.savedOnly == true { return "Review access…" }
        if server.excludable == true { return "Manage access…" }
        switch server.origin {
        case "library", "local": return "Manage in Tool library…"
        default: return "View in Tool library…"
        }
    }
}

/// Build immutable rows and the searchable tool index off the UI actor, once per catalog change.
struct MCPIndex: Sendable {
    let rows: [MCPServerRow]
    let counts: String
    let providers, origins, statuses: Set<String>
    let providerFiles: [String: Set<MCPProviderFile>]

    static func build(_ inventory: MCPInventory, projects: [NativeProject]) async -> Self {
        let names = Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let rows = inventory.rows(projects: names)
        let connected = rows.filter { $0.server.harnesses.contains { $0.status == "connected" } }.count
        let native = rows.filter { $0.server.harnesses.contains { $0.status == "available" } }.count
        let attention = rows.filter { $0.issue != nil }.count
        // Names alone cannot establish that a profile and CLI entry are
        // the same server. Keep independent evidence and management targets.
        let fileNames = Set(rows.lazy.filter { $0.server.report == .file }.map(\.name))
        let overlap = !fileNames.isEmpty && rows.contains {
            ($0.server.report == .cli || $0.server.report == .saved) && fileNames.contains($0.name)
        }
        let plural = overlap ? "entries" : "integrations"
        var parts = [rows.count == 1 ? "1 integration" : "\(rows.count) \(plural)"]
        if connected > 0 { parts.append("\(connected) connected") }
        if native > 0 { parts.append("\(native) available natively") }
        if attention > 0 { parts.append(attention == 1 ? "1 needs attention" : "\(attention) need attention") }
        return Self(rows: rows, counts: parts.joined(separator: " · "),
                    providers: Set(rows.flatMap(\.providerIDs)), origins: Set(rows.map(\.originGroup)),
                    statuses: Set(rows.map(\.summary)), providerFiles: MCPProviderFile.group(inventory.servers))
    }
}
