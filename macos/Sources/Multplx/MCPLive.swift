import Foundation

/// The Settings boundary. Keep transport, schemas, tool descriptions and arbitrary
/// provider diagnostics (which can contain credentials) out of the view model.
struct MCPLiveServer: Equatable {
    let harness: ChatHarness
    let name: String
    let status: String
    let detail: String
    let tools: [String]

    static func identifier(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count), value != ".", value != "..",
              value.utf8.allSatisfy({ byte in
                  switch byte {
                  case 45, 46, 48...57, 65...90, 95, 97...122: true
                  default: false
                  }
              }) else { return false }
        let lower = value.lowercased()
        return !["sk-", "ghp_", "github_pat_", "xoxb-", "xoxp-", "akia", "eyj"].contains(where: lower.hasPrefix)
    }

    static func codex(_ row: ChatObject, startup: Bool = false) -> Self? {
        guard let name = row["name"] as? String, identifier(name) else { return nil }
        let state = row[startup ? "status" : "runtimeStatus"] as? String
        let catalog = row["tools"] as? ChatObject ?? [:]
        let tools = catalog.compactMap { key, value -> String? in
            let name = (value as? ChatObject)?["name"] as? String ?? key
            return identifier(name) ? name : nil
        }
        let status: String
        var detail: String
        switch state {
        case "connected" where !startup, "ready" where startup:
            status = "connected"
            detail = "Codex confirmed the connection."
        case "starting":
            status = "starting"
            detail = "Codex is connecting."
        case "authenticationRequired" where !startup, "failed" where row["failureReason"] as? String == "reauthenticationRequired":
            status = "auth_required"
            detail = "Sign in to the server in Codex."
        case "failed":
            status = "failed"
            detail = "Codex could not connect. Check the server in Console."
        case "cancelled":
            status = "cancelled"
            detail = "Codex cancelled startup."
        case "disabled":
            status = "disabled"
            detail = "Disabled in Codex."
        case "notStarted":
            status = "not_started"
            detail = "Codex has not started this server."
        default:
            // A catalog may be cached. A null runtimeStatus also means config
            // changed, so never treat advertised tools as a live connection.
            if !row.keys.contains("runtimeStatus"), row["serverCapabilities"] is ChatObject {
                status = "connected"
                detail = "Codex confirmed initialization."
            } else if row["authStatus"] as? String == "notLoggedIn" {
                status = "auth_required"
                detail = "Sign in to the server in Codex."
            } else {
                status = "unknown"
                detail = "Codex has not confirmed the connection."
            }
        }
        if row["toolsError"] is String { detail += " Tool discovery failed." }
        if tools.count < catalog.count { detail += " Some tool names are hidden." }
        return Self(harness: .codex, name: name, status: status, detail: detail, tools: Set(tools).sorted())
    }
}

struct MCPLiveSnapshot: Equatable {
    var servers: [MCPLiveServer] = []
    var detail = ""
    var matchesProfile = true

    static func pi(_ catalog: [String: [String]]) -> Self {
        let servers = catalog.keys.sorted().filter(MCPLiveServer.identifier).map { name in
            MCPLiveServer(harness: .pi, name: name, status: "unknown",
                          detail: "Registered in Pi. Connection status unavailable.",
                          tools: Set((catalog[name] ?? []).filter(MCPLiveServer.identifier)).sorted())
        }
        return Self(servers: servers, detail: "Tools registered in the primary Pi session. Use /reload in Pi to apply changes.")
    }

    // Older builds can ignore threadId and launch a separate discovery session.
    // Only query versions with known support for thread-bound discovery.
    static func supportsThreadScope(_ version: String?) -> Bool {
        guard let version, version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else { return false }
        return version.compare("0.162.1", options: .numeric) != .orderedAscending
    }

    @MainActor
    static func codex(thread: String, request: @MainActor (ChatObject) async throws -> ChatObject) async throws -> Self {
        var params: ChatObject = ["threadId": thread, "detail": "toolsAndAuthOnly", "limit": 20]
        var servers: [String: MCPLiveServer] = [:]
        var cursors = Set<String>()
        var partial = false
        for _ in 0..<16 {
            let page = try await request(params)
            guard let rows = page["data"] as? [ChatObject] else {
                throw ChatFailure.wire("Invalid Codex MCP inventory.")
            }
            for row in rows {
                guard let server = MCPLiveServer.codex(row) else { partial = true; continue }
                // A thread can have multiple environments with the same server
                // name. Never collapse different connections into one status.
                if servers[server.name] != nil {
                    servers[server.name] = MCPLiveServer(harness: .codex, name: server.name, status: "unknown",
                        detail: "Multiple Codex environments register this name. Check Console.", tools: [])
                } else {
                    servers[server.name] = server
                }
            }
            if page["nextCursor"] == nil || page["nextCursor"] is NSNull {
                return Self(servers: servers.values.sorted { $0.name < $1.name },
                            detail: "Live status for the primary Codex conversation." + (partial ? " Some server names are hidden." : ""))
            }
            guard let next = page["nextCursor"] as? String, !next.isEmpty, cursors.insert(next).inserted else { break }
            params["cursor"] = next
        }
        throw ChatFailure.wire("Incomplete Codex MCP inventory.")
    }
}
