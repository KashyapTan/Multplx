import SwiftUI
import Testing
@testable import Multplx

actor UsageFixture: NativeHostTransport {
    private let today = Date()
    private var account = "test"
    private var cursorAccount: String?
    private var turn = "turn"
    private var recovery = false
    private let verified: Bool
    private var reading: [String: Any]?
    private var denyQuota = false
    private var metadataOnly = false
    enum History: Sendable { case available, empty, unreadable, denied }
    private var history = History.available
    private(set) var checks = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var held = false
    private let signal = AsyncStream.makeStream(of: Void.self)
    private(set) var queries: [Int] = []
    private(set) var imports: [String] = []

    func nextTurn() { turn = "next" }
    init(verified: Bool = false) { self.verified = verified }
    func failQuota() { denyQuota = true }
    func omitLimits() { metadataOnly = true }
    func setHistory(_ history: History) { self.history = history }
    func changeAccount() { account = "other"; reading = nil }
    func setCursorAccount(_ value: String?) { cursorAccount = value }
    func disconnect() { recovery = true }
    func hold() { held = true }
    func release() { held = false; waiting?.resume(); waiting = nil }
    func waitForRead() async {
        for await _ in signal.stream { return }
    }

    @MainActor func store() async -> NativeHostStore {
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: self)
        await host.refresh()
        return host
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let target: [String: Any] = ["home_id": "home", "owner_id": "owner", "epoch": 1,
            "task_id": "main", "conversation_id": "main", "execution_id": "execution",
            "attempt_id": "first", "generation": 1, "revision": 2, "session_id": "verified", "turn_id": turn]
        let operation = try #require(body["op"] as? String)
        if operation == "hello" || operation == "snapshot" {
            var provider: [String: Any] = ["id": "codex", "state": "connected", "account": account]
            if verified {
                provider["models"] = ["test-model"]
                provider["version"] = "1.2.3"
                provider["usage"] = reading
                provider["account_display"] = "ChatGPT · Personal · plus"
            }
            var providers = [provider]
            if let cursorAccount {
                providers.append(["id": "cursor", "state": "connected", "account": cursorAccount,
                                  "version": "1", "models": ["composer"], "auth_source": "cli",
                                  "supports_cli_login": true, "requires_plan_consent": true, "plan_approved": true])
            }
            let snapshot: [String: Any] = [
                "home_id": "home", "owner_id": "owner", "cursor": 1, "observed_at_ms": 1,
                "service": recovery ? "recovery" : "foreground", "read_only": recovery,
                "agents": [["target": target, "name": "Root", "state": "busy", "provider": "codex", "role": "orchestrator"]],
                "providers": providers
            ]
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "id": id, "snapshot": snapshot])
        }
        if operation == "refresh_usage" {
            checks += 1
            guard verified, body["provider"] as? String == "codex", body["account"] as? String == account,
                  (body["target"] as? NSDictionary)?.isEqual(to: target) == true else { throw NativeHostError.stale }
            if denyQuota {
                return try JSONSerialization.data(withJSONObject: [
                    "v": 1, "type": "error", "id": id, "code": "denied", "message": "private-test-binding"
                ])
            }
            reading = ["observed_at_ms": Int(Date.now.timeIntervalSince1970 * 1_000), "allowed": true,
                       "primary": 17, "primary_minutes": 45, "primary_reset_at": Int(today.timeIntervalSince1970) + 900,
                       "secondary": 34, "secondary_minutes": 2880]
            if metadataOnly {
                reading = ["observed_at_ms": Int(Date.now.timeIntervalSince1970 * 1_000),
                           "details": ["subscription": "enterprise"]]
            }
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "receipt", "id": id, "cursor": 1, "status": "saved", "message": "Saved"
            ])
        }
        guard operation == "settings", (body["target"] as? NSDictionary)?.isEqual(to: target) == true,
              let action = body["action"] as? [String: Any], action["kind"] as? String == "usage",
              let count = action["days"] as? Int else { throw NativeHostError.invalidFrame }
        if held {
            signal.continuation.yield(())
            await withCheckedContinuation { waiting = $0 }
        }
        let now = Int(today.timeIntervalSince1970)
        let observations = [29, 35, 25, 43, 72, 53, 31, 66, 56, 17, 64, 88, 72, 47, 0, 28, 48, 84,
                            94, 66, 27, 38, 61, 46, 68, 92, 58, 31, 49, 43]
        func row(_ daysAgo: Int, _ factor: Int, prices: String) -> String {
            let day = today.addingTimeInterval(Double(-daysAgo) * 86_400)
                .formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day())
            return """
            {"date":"\(day)", "input_tokens":\(factor * 2000), "output_tokens":\(factor * 400),
             "cache_read_tokens":\(factor * 7600), "cache_write_tokens":0, "total_tokens":\(factor * 10000),
             "tools":\(factor * 2), \(prices)}
            """
        }
        let days = observations.enumerated().compactMap { offset, value in
            value == 0 ? nil : row(29 - offset, value, prices: "\"estimated_usd\":\(Double(value) * 0.017), \"unpriced_tokens\":0")
        }
        let reported = row(2, 9, prices: "\"reported_usd\":0.4, \"unpriced_tokens\":0")
        let claude = row(0, 5, prices: "\"unpriced_tokens\":50000")
        let json = """
        {"generated_at":\(now),"days":DAY_COUNT,"providers":[
        {"id":"codex","status":"available","has_tokens":true,"has_tools":true,
        "source":"Codex session logs","note":"Limits reflect the last recorded snapshot.","plan":"plus",
        "limits":[{"window_minutes":300,"used_percent":62,"resets_at":\(now+7800),"observed_at":\(now-60)},
                  {"window_minutes":10080,"used_percent":34,"resets_at":\(now+230000),"observed_at":\(now-60)}],
        "daily":[\(days.joined(separator: ","))]},
        {"id":"claude","status":"partial","has_tokens":true,"has_tools":false,
        "source":"Claude Code session logs","note":"Missing prices for one model.","limits":[],"daily":[\(claude),\(reported)]},
        {"id":"cursor","status":"unavailable","has_tokens":false,"has_tools":false,
        "source":"Cursor usage export","note":"No export found.","limits":[],"daily":[]}]}
        """
        let cursor = """
        {"generated_at":\(now),"days":90,"providers":[
        {"id":"cursor","status":"available","has_tokens":true,"has_tools":false,
        "source":"Cursor usage export","note":"","limits":[],"daily":[\(reported)]}]}
        """
        let value: String
        if let path = action["cursor_csv"] as? String {
            imports.append(path)
            #expect(count == 90)
            value = path == "/fixture/valid.csv" ? cursor : json.replacingOccurrences(of: "DAY_COUNT", with: "90")
        } else {
            queries.append(count)
            switch history {
            case .denied:
                return try JSONSerialization.data(withJSONObject: [
                    "v": 1, "type": "error", "id": id, "code": "denied", "message": "private-history-binding"
                ])
            case .unreadable:
                value = """
                {"generated_at":\(now),"days":\(count),"providers":[
                {"id":"codex","status":"unavailable","read_incomplete":true,"has_tokens":false,"has_tools":false,
                 "source":"fixture","note":"","limits":[],"daily":[]}]}
                """
            case .empty:
                value = #"{"generated_at":\#(now),"days":\#(count),"providers":[]}"#
            case .available:
                value = json.replacingOccurrences(of: "DAY_COUNT", with: String(count))
            }
        }
        return Data("{\"v\":1,\"type\":\"settings\",\"id\":\"\(id)\",\"value\":\(value)}".utf8)
    }
}

@MainActor @Suite(.serialized) struct UsageTests {
    @Test func cacheExpandsOnDemandAndRefreshInvalidates() async throws {
        let fixture = UsageFixture()
        let host = await fixture.store()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageCache()
        for period in [30, 7, 90, 30] {
            let result = try await cache.load(host: host, scope: scope, period: period)
            #expect(result.days >= period)
        }
        cache.clear()
        _ = try await cache.load(host: host, scope: scope, period: 7)
        #expect(await fixture.queries == [30, 90, 30])
    }

    @Test func cursorImportReplacesOnlyAfterValidationAndNeverCrossesScopes() async throws {
        let fixture = UsageFixture()
        let host = await fixture.store()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageCache()
        let report = try await cache.load(host: host, scope: scope, period: 30)
        try await cache.importCursor(URL(filePath: "/fixture/valid.csv"), host: host, scope: scope)
        do {
            try await cache.importCursor(URL(filePath: "/fixture/bad.csv"), host: host, scope: scope)
            Issue.record("Invalid import should fail")
        } catch is WorkspaceFailure {}
        #expect(await fixture.imports == ["/fixture/valid.csv", "/fixture/bad.csv"])
        let series = report.series(providerID: "cursor", period: 7, cursor: cache.imported?.providers.first)
        #expect(series.totals.tokens == 90_000)
        #expect(series.totals.reported == 0.4)
        #expect(series.totals.reportedCost == "Reported cost · $0.40 USD")
        #expect(!series.totals.missingPrice)
        #expect(series.totals.tools == nil)
        await fixture.nextTurn()
        await host.refresh()
        let next = try #require(UsageCache.Scope(host: host, home: host.home))
        _ = try await cache.load(host: host, scope: next, period: 30)
        #expect(cache.imported != nil)
        await fixture.changeAccount()
        await host.refresh()
        let current = try #require(UsageCache.Scope(host: host, home: host.home))
        _ = try await cache.load(host: host, scope: current, period: 30)
        #expect(cache.imported == nil)
        #expect(await fixture.queries == [30, 30, 30])
    }

    @Test func sparseUTCWindowsAndDistinctCosts() async throws {
        let fixture = UsageFixture()
        let host = await fixture.store()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let report = try await UsageCache().load(host: host, scope: scope, period: 90)
        let month = report.series(providerID: nil, period: 30)
        #expect(month.points.count == 30)
        #expect(month.points[0].amounts.tokens == 290_000)
        #expect(month.points[14].amounts.tokens == nil)
        #expect(month.points[29].amounts.tokens == 480_000)
        #expect(month.points[29].amounts.tools == 86)
        #expect(month.totals.reported == 0.4)
        #expect(month.totals.unpriced == 50_000)
        #expect(month.totals.reportedCost == "Partial reported cost · $0.40 USD")
        #expect(month.points[29].amounts.byProvider == ["codex": 430_000, "claude": 50_000])
        #expect(month.coverage?.contains("Partial token history") == true)
        #expect(month.coverage?.contains("Cursor") == true)
        #expect(UsageFilters.periods == [7, 14, 30])
        let fortnight = report.series(providerID: nil, period: 14)
        #expect(fortnight.points.count == 14)
        #expect(fortnight.points.first?.date == month.points[16].date)
        #expect(fortnight.totals.tokens == fortnight.totals.byProvider.values.reduce(0, +))
        let codex = report.series(providerID: "codex", period: 7)
        #expect(codex.points.count == 7)
        #expect(codex.totals.tokens == 3_870_000)
        #expect(codex.totals.reported == nil)
        #expect(codex.totals.reportedCost == nil)
        #expect(codex.totals.missingPrice)
        #expect(codex.totals.byProvider == ["codex": 3_870_000])
        #expect(codex.sources.first?.limits.map(\.window) == ["5-hour", "7-day"])
        let week = report.series(providerID: nil, period: 7)
        #expect(week.totals.reportedCost == "Partial reported cost · $0.40 USD")
        let claude = report.series(providerID: "claude", period: 1)
        #expect(claude.totals.tools == nil)
        #expect(claude.totals.reportedCost == nil)
        #expect(claude.totals.missingPrice)
        #expect(claude.totals.unpriced == 50_000)
        #expect(UsageAmounts.usd(0.001) == "<$0.01")
        let cursor = report.series(providerID: "cursor", period: 90)
        #expect(cursor.totals.tokens == nil)
        #expect(cursor.sources.first?.status == "unavailable")
    }
    @Test func usageSettingsLoadsChangesPeriodAndResetsWhenDisconnected() async throws {
        let fixture = UsageFixture()
        let host = await fixture.store()
        let workspace = Workspace(demo: false, host: host)
        workspace.home = host.home
        let filters = UsageFilters()
        let page = UsageSettings(workspace: workspace, filters: filters).buttonStyle(AstraButtonStyle())
            .font(SettingsLayout.rowFont).padding(20).astraPanel().environment(\.accessibilityEnabled, true)
        let view = HostedView(page, width: 1010, height: 810)
        defer { view.close() }
        try await view.wait(for: "local usage") {
            workspace.usageCache.cached != nil && !view.views(NSScrollView.self).isEmpty
        }
        view.window.appearance = NSAppearance(named: .aqua)
        try await captureUsage("usage-light", host: view.host)
        view.window.appearance = NSAppearance(named: .darkAqua)
        try await captureUsage("usage-dark", host: view.host)
        let compact = HostedView(page, width: 575, height: 380)
        defer { compact.close() }
        try await compact.wait(for: "compact usage") {
            !compact.views(NSScrollView.self).isEmpty
        }
        try await captureUsage("usage-compact", host: compact.host)
        #expect(!filters.chartExpanded)
        try await view.clickButton("Tokens")
        try await view.wait(for: "expanded activity") {
            filters.chartExpanded && view.views(NSScrollView.self).contains { ($0.documentView?.frame.height ?? 0) > 720 }
        }
        try await view.clickButton("14 days")
        try await view.wait(for: "fortnight") { filters.period == 14 }
        filters.period = 7
        let report = try #require(workspace.usageCache.cached?.report)
        let week = report.series(providerID: nil, period: filters.period)
        // Host the plot directly so its click target is independent of limit
        // card height, locale and scroll position.
        let selection = Binding(get: { filters.day }, set: { filters.day = $0 })
        let chart = HostedView(UsageChart(series: week, pinned: selection, expanded: .constant(true)), width: 760, height: 390)
        defer { chart.close() }
        chart.window.displayIfNeeded()
        await Task.yield()
        try chart.click(CGPoint(x: chart.host.bounds.midX, y: 105))
        try await chart.wait(for: "pinned fourth day") { filters.day == 3 }
        #expect(week.totals.tokens == 4_010_000)
        #expect(week.points[3].amounts.tokens == 580_000)
        try await captureUsage("usage-week", host: view.host)
        #expect(await fixture.queries == [30])
        try await view.clickButton("Refresh local usage")
        try await view.wait(for: "explicit local refresh") { workspace.usageCache.cached != nil }
        await fixture.disconnect()
        await host.refresh()
        try await view.wait(for: "workspace disconnect") { view.views(NSScrollView.self).isEmpty }
        #expect(await fixture.queries == [30, 30])
        #expect(await fixture.checks == 0)
    }

    @Test func quotaChecksOnlyOnRefreshAndHidesThePriorAccount() async throws {
        let fixture = UsageFixture(verified: true)
        let host = await fixture.store()
        let workspace = Workspace(demo: false, host: host)
        workspace.home = host.home
        let filters = UsageFilters()
        let page = UsageSettings(workspace: workspace, filters: filters).buttonStyle(AstraButtonStyle())
            .font(SettingsLayout.rowFont).padding(20).astraPanel().environment(\.accessibilityEnabled, true)
        let view = HostedView(page, width: 760, height: 760)
        defer { view.close() }
        func quota() -> UsageQuota {
            let connections = workspace.providerConnections
            return UsageQuota(info: host.snapshot?.providers.first, previous: nil,
                              checking: connections.refreshingUsage != nil,
                              failure: connections.usageMessage(.codex), now: Date())
        }
        try await view.wait(for: "local history without a live request") {
            workspace.usageCache.cached != nil && quota().status == .unavailable
        }
        try await captureUsage("quota-unavailable", host: view.host)
        try await view.clickButton("14 days")
        try await view.wait(for: "fortnight") { filters.period == 14 }
        #expect(await fixture.checks == 0)
        try await view.clickButton("Refresh Codex limits")
        try await view.wait(for: "current Codex usage") {
            quota().status == .observed(true) && workspace.usageCache.cached != nil
        }
        #expect(await fixture.checks == 1)
        #expect(quota().windows.first?.name == "45-minute window")
        #expect(quota().windows.first?.used == 17)
        #expect(quota().windows.compactMap(\.summary) == ["45 min · 17% used", "2 days · 34% used"])
        #expect(!filters.quotaExpanded[.codex, default: false])
        try await captureUsage("quota-current", host: view.host)
        let compact = HostedView(page, width: 475, height: 380)
        defer { compact.close() }
        try await compact.wait(for: "compact account usage") { !compact.views(NSScrollView.self).isEmpty }
        try await captureUsage("quota-compact", host: compact.host)
        filters.quotaExpanded[.codex] = true
        try await captureUsage("quota-expanded", host: view.host)
        await fixture.failQuota()
        try await view.clickButton("Refresh Codex limits")
        try await view.wait(for: "stale Codex usage") { quota().status == .stale }
        #expect(workspace.providerConnections.usageMessage(.codex)?.contains("private-test-binding") == false)
        try await captureUsage("quota-stale", host: view.host)
        #expect(await fixture.queries == [30])
        await fixture.changeAccount()
        await host.refresh()
        try await view.wait(for: "new account without a previous reading") {
            quota().status == .unavailable && quota().windows.isEmpty
        }
        #expect(await fixture.checks == 2)
    }

    @Test func limitsCanSucceedWithNoLocalHistoryAndWithoutQueryingItAgain() async throws {
        let fixture = UsageFixture(verified: true)
        await fixture.setHistory(.empty)
        let host = await fixture.store()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageCache()
        let local = try await cache.load(host: host, scope: scope, period: 14)
        #expect(local.series(providerID: nil, period: 14).totals.tokens == nil)
        let connections = ProviderConnections()
        connections.bind(host: host)
        let account = try #require(connections.displayedAccount(.codex))
        await connections.refreshDisplayedUsage(account)
        #expect(connections.info(.codex)?.usage?.primary == 17)
        #expect(connections.usageMessage(.codex) == nil)
        #expect(await fixture.checks == 1)
        #expect(await fixture.queries == [30])
        #expect(cache.cached?.report.providers.isEmpty == true)
    }

    @Test func failedIngestionDoesNotShowAnEmptyHistoryOrPreventQuotaRefresh() async throws {
        let fixture = UsageFixture(verified: true)
        await fixture.setHistory(.unreadable)
        let host = await fixture.store()
        let workspace = Workspace(demo: false, host: host)
        workspace.home = host.home
        let page = UsageSettings(workspace: workspace).buttonStyle(AstraButtonStyle())
            .font(SettingsLayout.rowFont).padding(20).astraPanel().environment(\.accessibilityEnabled, true)
        let view = HostedView(page, width: 760, height: 760)
        defer { view.close() }
        func shows(_ text: String) -> Bool {
            view.displayedText(text) != nil
                || view.widgetElements(scanVisibleContent: true).contains { $0.label == text || $0.value == text }
        }
        let status = "Token history unavailable."
        let recovery = "Couldn’t read all activity for Codex. Refresh local usage."
        let empty = "No activity recorded in the last 30 days."
        try await view.wait(for: "history report") { workspace.usageCache.cached != nil }
        let report = try #require(workspace.usageCache.cached?.report)
        let series = report.series(providerID: nil, period: 30)
        #expect(series.emptyMessage == status)
        #expect(series.coverage == recovery)
        try await captureUsage("usage-unreadable", host: view.host)
        try await view.wait(for: status) { shows(status) }
        try await view.wait(for: recovery) { shows(recovery) }
        #expect(!shows(empty))
        try await view.clickButton("Refresh Codex limits")
        try await view.wait(for: "independent limits") { workspace.providerConnections.info(.codex)?.usage?.primary == 17 }
        #expect(shows(status))
        #expect(shows(recovery))
        #expect(!shows(empty))
        #expect(await fixture.queries == [30])
        #expect(await fixture.checks == 1)

        // A rejected retry must only claim earlier activity when a chart remains visible.
        await fixture.setHistory(.denied)
        try await view.clickButton("Refresh local usage")
        try await view.wait(for: "failed refresh after unavailable history") {
            shows("Couldn’t read local activity. Refresh local usage to try again.")
        }
        #expect(!shows(empty))
        #expect(!shows("private-history-binding"))
        await fixture.setHistory(.available)
        try await view.clickButton("Refresh local usage")
        try await view.wait(for: "restored activity") {
            workspace.usageCache.cached != nil && view.widgetElements().contains { $0.label == "Tokens" && $0.isEnabled }
        }
        let recovered = try #require(workspace.usageCache.cached?.report)
        let tokens = try #require(recovered.series(providerID: nil, period: 30).totals.tokens)
        await fixture.setHistory(.denied)
        try await view.clickButton("Refresh local usage")
        try await view.wait(for: "failed refresh with retained activity") {
            shows("Showing earlier activity. Refresh local usage to try again.")
        }
        #expect(view.widgetElements().contains { $0.label == "Tokens" && $0.value == tokens.formatted() })
        #expect(workspace.providerConnections.info(.codex)?.usage?.primary == 17)
        #expect(await fixture.queries == [30, 30, 30, 30])
        #expect(await fixture.checks == 1)
    }

    @Test func verifiedPlanWithoutTelemetryDoesNotClaimLiveQuota() async throws {
        let fixture = UsageFixture(verified: true)
        await fixture.omitLimits()
        let host = await fixture.store()
        let connections = ProviderConnections()
        connections.bind(host: host)
        let account = try #require(connections.displayedAccount(.codex))
        await connections.refreshDisplayedUsage(account)
        #expect(connections.usageMessage(.codex) != nil)
        #expect(connections.status(.codex) == .connected)
        #expect(await fixture.checks == 1)
        #expect(await fixture.queries.isEmpty)
    }

    private func captureUsage(_ name: String, host: NSView) async throws {
        guard let directory = ProcessInfo.processInfo.environment["MX_USAGE_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(240))
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
}
