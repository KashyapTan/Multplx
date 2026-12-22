import Foundation
import Testing
@testable import Multplx

private func catalog(_ observed: UInt64, rows: String = "", status: String = "available") -> String {
    """
    {"servers":[\(rows)],"warnings":[],"native_observed_at":{"codex":\(observed)},
     "native_discovery":{"codex":"\(status)"}}
    """
}

private let fileRevision = String(repeating: "1a", count: 32)
private let fileRow = """
{"id":"config","name":"reports","managed":false,"origin":"provider","source_provider":"codex",
 "revision":"\(fileRevision)","source":"Provider configuration","transport":"unknown","tools":[],"harnesses":[]}
"""

extension ExtensionSettingsTests {
    @Test func mcpVisibleIdleRenewsOnExpiryAndCoalescesWhileDiscovering() async throws {
        let began = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        let original = catalog(100)
        let updated = catalog(300_100, rows: fileRow)
        let peer = ExtensionSettingsPeer([.catalog(original), .catalog(original), .catalog(original),
            .heldDiscovery(began.continuation, resume.stream), .catalog(updated), .catalog(updated)],
            discoveryAccount: "fixture")
        let host = await peer.connect()
        let model = MCPSettingsModel()
        model.milliseconds = { 300_099 }
        await model.synchronize(host: host)
        await model.checkFiles(host: host)
        model.active = false
        model.milliseconds = { 300_100 }
        await model.checkFiles(host: host)
        #expect(await peer.kinds == ["mcp", "mcp"])
        model.active = true
        await model.checkFiles(host: host)
        try #require(model.discovering == ["codex"])
        for await _ in began.stream { break }
        await model.synchronize(host: host)
        #expect(await peer.kinds == ["mcp", "mcp", "mcp", "discovery"])
        resume.continuation.finish()
        try await waitForSettings { model.discovering.isEmpty && !model.loading }
        #expect(model.index?.rows.first?.name == "reports")
        await model.checkFiles(host: host)
        #expect(await peer.kinds == ["mcp", "mcp", "mcp", "discovery", "mcp", "mcp"])
    }

    @Test func mcpRenewalBacksOffAfterFailuresAcrossPaneChanges() async throws {
        let expired = catalog(100)
        let failed = catalog(100, status: "failed")
        let peer = ExtensionSettingsPeer([.catalog(expired), .rejected, .catalog(failed),
            .catalog(failed), .catalog(failed), .rejected, .catalog(failed),
            .catalog(failed), .catalog(failed), .saved, .catalog(catalog(1_200_100))],
            discoveryAccount: "fixture")
        let host = await peer.connect()
        let first = MCPSettingsModel()
        first.milliseconds = { 300_100 }
        await first.synchronize(host: host)
        try await waitForSettings { first.discovering.isEmpty && !first.loading }
        #expect(first.discoveryFailures == ["codex"])
        let model = MCPSettingsModel()
        model.milliseconds = { 600_099 }
        await model.synchronize(host: host)
        #expect(model.discovering.isEmpty)
        model.milliseconds = { 600_100 }
        await model.checkFiles(host: host)
        try await waitForSettings { model.discovering.isEmpty && !model.loading }
        model.milliseconds = { 1_200_099 }
        await model.checkFiles(host: host)
        #expect(model.discovering.isEmpty && model.discoveryFailures == ["codex"])
        model.milliseconds = { 1_200_100 }
        await model.checkFiles(host: host)
        try await waitForSettings { model.discovering.isEmpty && !model.loading }
        #expect(model.discoveryFailures.isEmpty)
        #expect(await peer.kinds == ["mcp", "discovery", "mcp", "mcp", "mcp", "discovery",
                                     "mcp", "mcp", "mcp", "discovery", "mcp"])
    }

    @Test func mcpFileRevisionRefreshesOnlyItsInstalledSource() async throws {
        let original = catalog(100, rows: fileRow)
        let next = String(repeating: "ec", count: 32)
        let changed = original.replacingOccurrences(of: fileRevision, with: next)
        let peer = ExtensionSettingsPeer([.catalog(original), .catalog(changed), .saved,
            .catalog(changed), .catalog(changed)], discoveryAccount: "fixture")
        let host = await peer.connect()
        let model = MCPSettingsModel()
        model.milliseconds = { 100 }
        await model.synchronize(host: host)
        #expect(model.index?.providerFiles["codex"]?.first?.revision == fileRevision)
        model.expandedID = "config"
        model.milliseconds = { 30_100 }
        await model.checkFiles(host: host)
        try await waitForSettings { model.discovering.isEmpty && !model.loading }
        #expect(model.index?.providerFiles["codex"]?.first?.revision == next)
        let row = try #require(model.index?.rows.first)
        #expect(model.expandedID == row.id && !row.server.canEdit && !row.matches(next))
        model.milliseconds = { 60_100 }
        await model.checkFiles(host: host)
        try #require(await peer.kinds == ["mcp", "mcp", "discovery", "mcp", "mcp"])
        let discovery = await peer.calls[2]
        let frame = try #require(JSONSerialization.jsonObject(with: discovery) as? [String: Any])
        #expect(frame["installed_only"] as? Bool == true && frame["provider"] as? String == "codex")
    }

    @Test func mcpAutomaticRenewalSkipsUnavailableSourcesAndTracksProviderChanges() throws {
        var info = NativeProviderInfo(id: "codex", state: "connected", account: "fixture")
        let source = try #require(MCPSource(info))
        #expect(MCPSource(NativeProviderInfo(id: "codex", state: "signed_out", account: "fixture")) == nil)
        #expect(MCPSource(NativeProviderInfo(id: "codex", state: "disabled", account: "fixture")) == nil)
        info.executionBlocked = true
        #expect(MCPSource(info) == nil)
        info.executionBlocked = false
        info.requiresPlanConsent = true
        #expect(MCPSource(info) == nil)
        var schedule = MCPDiscoverySchedule()
        func start(_ status: String, _ now: UInt64, _ connection: MCPSource) -> Bool {
            let value = MCPInventory(servers: [], warnings: [], nativeDiscovery: ["codex": status],
                                     nativeObservedAt: ["codex": 100])
            return schedule.start("codex", source: connection, files: [], inventory: value, now: now, force: false)
        }
        for status in ["disabled", "needs_authentication", "slow", "discovering"] {
            #expect(!start(status, 300_100, source))
        }
        #expect(!start("available", 200, source))
        info.planApproved = true
        info.version = "2"
        let updated = try #require(MCPSource(info))
        #expect(start("available", 200, updated))
        #expect(!start("available", 900_000, updated))
    }
}
