import Foundation

/// Only an existing usable connection can supply installed tools. In particular
/// an idle refresh must never initiate sign-in, migration or plan consent.
struct MCPSource: Equatable {
    let account: String
    let version: String?

    init?(_ info: NativeProviderInfo) {
        guard info.state == "connected", let account = info.account, !account.isEmpty,
              !info.executionBlocked, !info.needsMigration,
              !info.requiresPlanConsent || info.planApproved else { return nil }
        self.account = account
        version = info.version
    }
}

/// Track provider file definitions separately from assignments, live sessions,
/// workspace settings and the results of discovery itself.
struct MCPProviderFile: Hashable, Sendable {
    let id: String
    let revision: String?
    let disabled: Bool

    static func group(_ servers: [MCPInventory.Server]) -> [String: Set<Self>] {
        var files: [String: Set<Self>] = [:]
        for server in servers where server.report == .file {
            guard let provider = server.sourceProvider else { continue }
            files[provider, default: []].insert(Self(
                id: server.identity, revision: server.revision,
                disabled: server.harnesses.contains { $0.status == "disabled" }))
        }
        return files
    }
}

/// Per host. Keep one entry per provider so switching panes cannot defeat
/// cooldowns, and forget the previous account when the connection changes.
struct MCPDiscoverySchedule {
    private struct Entry {
        var source: MCPSource
        var files: Set<MCPProviderFile>
        var changed = false
        var running = false
        var observed: UInt64?
        var completed: UInt64?
        var failures = 0

        var cooldown: UInt64 {
            if failures > 0 { return min(1_800_000, MCPInventory.discoveryTTL << (failures - 1)) }
            return changed ? 30_000 : MCPInventory.discoveryTTL
        }
    }

    private var entries: [String: Entry] = [:]

    mutating func start(_ provider: String, source: MCPSource, files: Set<MCPProviderFile>,
                        inventory: MCPInventory, now: UInt64, force: Bool) -> Bool {
        let prior = entries[provider]
        var entry = prior.flatMap { $0.source.account == source.account ? $0 : nil }
            ?? Entry(source: source, files: files)
        defer { entries[provider] = entry }
        if entry.source != source || entry.files != files {
            entry.source = source
            entry.files = files
            entry.changed = true
        }
        let status = inventory.nativeDiscovery?[provider]
        if let observed = inventory.nativeObservedAt?[provider], observed != entry.observed {
            entry.observed = observed
            if status == "available" { entry.failures = 0 }
        }
        guard !entry.running, status != "disabled" else { return false }
        if !force {
            guard status != "discovering", status != "slow", status != "needs_authentication" else { return false }
            if entry.completed == nil && (status == "failed" || status == "temporarily_unavailable") {
                entry.completed = now
                entry.failures = 1
            }
            if let completed = entry.completed, now >= completed, now - completed < entry.cooldown { return false }
            if !entry.changed && !inventory.needsDiscovery(provider, now: now, lastSeen: entry.observed) { return false }
        }
        entry.changed = false
        entry.running = true
        return true
    }

    mutating func abandon(_ provider: String, source: MCPSource) {
        guard entries[provider]?.source.account == source.account else { return }
        entries[provider]?.running = false
        entries[provider]?.changed = true
    }

    mutating func finish(_ provider: String, source: MCPSource, now: UInt64, saved: Bool, status: String?) {
        guard var entry = entries[provider], entry.source.account == source.account else { return }
        entry.running = false
        entry.completed = now
        let failed = !saved || ["failed", "temporarily_unavailable", "partial", "slow", "discovering"].contains(status ?? "")
        entry.failures = failed ? min(4, entry.failures + 1) : 0
        entries[provider] = entry
    }
}
