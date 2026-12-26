import Foundation

/// Only changes that can affect the inventory belong here. Streaming text,
/// usage counts and unrelated workspace cursor advances do not invalidate it.
struct MCPScope: Equatable {
    private struct Agent: Equatable {
        let target: NativeTarget
        let provider, role, state: String
        let project: String?
        let archived: Bool
        let permission: String?
    }

    let library: LibraryContext
    let sources: [String: MCPSource]
    let live: Bool
    let projects: [NativeProject]
    let changes: UInt64
    let application, native: UInt64?
    private let agents: [Agent]
    private let accounts: [String: String]

    @MainActor init(_ host: NativeHostStore) {
        let snapshot = host.snapshot
        library = LibraryContext(host)
        sources = Dictionary(uniqueKeysWithValues: (snapshot?.providers ?? []).compactMap { info in
            MCPSource(info).map { (info.id, $0) }
        })
        live = host.hasLiveSnapshot
        projects = snapshot?.projects ?? []
        changes = host.toolDiscovery.changes
        application = snapshot?.applicationRevision
        native = snapshot?.nativeRevision
        agents = (snapshot?.agents ?? []).map {
            Agent(target: $0.target, provider: $0.provider, role: $0.role, state: $0.state,
                  project: $0.projectID, archived: $0.archived, permission: $0.preferences?.permission)
        }
        accounts = Dictionary(uniqueKeysWithValues: (snapshot?.providers ?? []).compactMap { info in
            info.account.map { (info.id, $0) }
        })
    }

    func sameIdentity(as other: Self) -> Bool {
        library.target?.homeID == other.library.target?.homeID && accounts == other.accounts
    }
}

extension MCPInventory {
    @MainActor static func read(host: NativeHostStore, target: NativeTarget, refreshFiles: Bool) async throws -> Self {
        let first: Self = try await ExtensionSettings.read(refreshFiles ? .refreshMCP : .mcp, host: host, target: target)
        var servers = first.servers
        var warnings = first.warnings
        var next = first.cursor
        var seen = Set<String>()
        while let cursor = next {
            guard !cursor.isEmpty, seen.insert(cursor).inserted else { throw NativeHostError.invalidFrame }
            let page: Self = try await ExtensionSettings.read(.mcp, host: host, target: target, cursor: cursor)
            servers += page.servers
            warnings += page.warnings.filter { !warnings.contains($0) }
            next = page.cursor
        }
        servers = try uniqueServers(servers)
        return Self(servers: servers, warnings: warnings, nativeRevision: first.nativeRevision,
                    nativeDiscovery: first.nativeDiscovery,
                    nativeObservedAt: first.nativeObservedAt)
    }

    // Page boundaries can overlap while discovery advances. Coalesce only
    // identical evidence. Conflicting revisions must be read again together.
    static func uniqueServers(_ servers: [Server]) throws -> [Server] {
        var seen: [String: Server] = [:]
        return try servers.filter { server in
            if let prior = seen[server.identity] {
                guard server == prior else { throw NativeHostError.invalidFrame }
                return false
            }
            seen[server.identity] = server
            return true
        }
    }

    static let discoveryTTL: UInt64 = 300_000

    func needsDiscovery(_ provider: String, now: UInt64, lastSeen: UInt64? = nil) -> Bool {
        guard let observed = nativeObservedAt?[provider] ?? lastSeen, observed <= now else { return true }
        return now - observed >= Self.discoveryTTL
    }
}
