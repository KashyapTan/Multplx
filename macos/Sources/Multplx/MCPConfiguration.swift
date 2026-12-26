import Foundation

/// Deliberately no URL, file paths, command, argument strings, header names,
/// environment keys or values. Extra fields on a newer host are ignored.
struct MCPConfiguration: Decodable, Equatable, Sendable {
    enum Transport: String, Decodable, Sendable { case stdio, http, sse, unknown }
    let transport: Transport
    let tls: Bool?
    let arguments: Int?
    let environment, headers, authentication, cwd, toolRules: Bool?

    enum CodingKeys: String, CodingKey {
        case transport, tls, arguments, environment, headers, authentication, cwd
        case toolRules = "tool_rules"
    }
}

extension MCPServerRow {
    var originLabel: String {
        source + " · " + (server.canEdit ? "Editable" : "Read-only")
    }

    // Build a fresh allowlisted document. A preview is never an edit payload
    // or an approval, and no untyped server object is reflected into the UI.
    var configurationJSON: String {
        let configuration = server.configuration
        let mask = "••••••••"
        let transport: String
        if server.transport == "native" {
            switch server.kind {
            case "app", "application": transport = "application"
            case "connector": transport = "connector"
            case "plugin": transport = "plugin"
            default: transport = "native"
            }
        } else {
            transport = (configuration?.transport ?? MCPConfiguration.Transport(rawValue: server.transport)
                ?? .unknown).rawValue
        }
        var fields: [String: Any] = ["type": transport]
        if transport == "http" || transport == "sse" {
            let scheme = configuration?.tls.map { $0 ? "https://" : "http://" } ?? ""
            fields["url"] = scheme + mask
        } else if transport == "stdio" {
            fields["command"] = mask
        }
        if let count = configuration?.arguments, count > 0 {
            fields["args"] = [mask]
            fields["argument_count"] = count
        }
        if configuration?.environment == true { fields["env"] = mask }
        if configuration?.headers == true { fields["headers"] = mask }
        if configuration?.authentication == true { fields["authentication"] = mask }
        if configuration?.cwd == true { fields["cwd"] = mask }
        if configuration?.toolRules == true { fields["tool_rules"] = mask }
        fields["enabled"] = server.enabled
        fields["autostart"] = server.autostart
        fields["codex_enabled"] = server.codexEnabled
        fields["authenticated"] = server.authenticated
        let providers = Set(server.harnesses.compactMap { ChatHarness(rawValue: $0.harness)?.rawValue })
        if !providers.isEmpty { fields["providers"] = providers.sorted() }
        if server.savedOnly == true { fields["verified"] = false }
        // The title already contains the provider's public display name.
        // Only use safe identifiers for config keys, never opaque handles.
        let key = MCPDraft.identifier(name) ? name : "integration"
        guard let data = try? JSONSerialization.data(withJSONObject: [key: fields],
                                                       options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        else { return "Configuration unavailable" }
        return String(decoding: data, as: UTF8.self)
    }
}

struct MCPFilters: Equatable {
    var provider: String?
    var origin: String?
    var status: String?

    var count: Int { [provider, origin, status].compactMap { $0 }.count }

    func includes(_ row: MCPServerRow) -> Bool {
        if let provider, !row.providerIDs.contains(provider) { return false }
        if let origin, row.originGroup != origin { return false }
        if let status, row.summary != status { return false }
        return true
    }
}

extension MCPServerRow {
    var providerIDs: Set<String> {
        Set(server.harnesses.map(\.harness) + (server.providers ?? []) + [server.sourceProvider].compactMap { $0 })
    }

    var originGroup: String {
        switch server.origin {
        case "organization": "Organization"
        case "project": "Project"
        case "application": "Application"
        case "plugin": "Plugin"
        case "runtime": "Session"
        case "library": "Tool library"
        case "local": "Local command"
        default: server.managed ? "Workspace" : server.transport == "native" ? "Provider" : "Profile"
        }
    }
}
