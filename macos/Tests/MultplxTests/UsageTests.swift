import SwiftUI
import Testing
@testable import Multplx

private struct UsageFixture {
    let home: URL
    let environment: [String: String]
    let today = Date()

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let mx = home.appendingPathComponent("mx")
        environment = ["MX_MACOS_EXECUTABLE": mx.path, "HOME": home.path, "PATH": "/usr/bin:/bin"]
        try """
        #!/bin/sh
        [ "$HOME" = "$MX_HOME" ] && [ "$1 $2 $3" = 'usage --json --days' ] || exit 1
        if [ "$5" = --cursor-only ]; then
          [ "$4" = 90 ] && [ "$#" = 5 ] && [ "$MX_USAGE_CURSOR_CSV" = "$MX_HOME/valid.csv" ] || exit 1
          exec cat "$MX_HOME/import"
        fi
        [ -z "$MX_USAGE_CURSOR_CSV" ] || exit 2
        echo "$4" >> "$MX_HOME/commands"
        sed "s/DAY_COUNT/$4/" "$MX_HOME/report"
        """.write(to: mx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mx.path)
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
        let pi = row(2, 9, prices: "\"reported_usd\":0.4, \"unpriced_tokens\":0")
        let claude = row(0, 5, prices: "\"unpriced_tokens\":50000")
        let json = """
        {"generated_at":\(now),"days":DAY_COUNT,"providers":[
        {"id":"codex","status":"available","has_tokens":true,"has_tools":true,
        "source":"Codex session logs","note":"Limits reflect the last recorded snapshot.","plan":"plus",
        "limits":[{"window_minutes":300,"used_percent":62,"resets_at":\(now+7800),"observed_at":\(now-60)},
                  {"window_minutes":10080,"used_percent":34,"resets_at":\(now+230000),"observed_at":\(now-60)}],
        "daily":[\(days.joined(separator: ","))]},
        {"id":"pi","status":"available","has_tokens":true,"has_tools":true,
        "source":"Pi session logs","note":"","limits":[],"daily":[\(pi)]},
        {"id":"claude","status":"partial","has_tokens":true,"has_tools":false,
        "source":"Claude Code session logs","note":"Missing prices for one model.","limits":[],"daily":[\(claude)]},
        {"id":"cursor","status":"unavailable","has_tokens":false,"has_tools":false,
        "source":"Cursor usage export","note":"No export found.","limits":[],"daily":[]}]}
        """
        try json.write(to: home.appendingPathComponent("report"), atomically: true, encoding: .utf8)
        let cursor = """
        {"generated_at":\(now),"days":90,"providers":[
        {"id":"cursor","status":"available","has_tokens":true,"has_tools":false,
        "source":"Cursor usage export","note":"","limits":[],"daily":[\(pi)]}]}
        """
        try cursor.write(to: home.appendingPathComponent("import"), atomically: true, encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}

struct UsageTests {
    @Test @MainActor func cacheExpandsOnDemandAndRefreshInvalidates() async throws {
        let fixture = try UsageFixture()
        defer { fixture.remove() }
        let cache = UsageCache()
        for period in [30, 7, 90, 30] {
            let result = try await cache.load(home: fixture.home, period: period, environment: fixture.environment)
            #expect(result.days >= period)
        }
        cache.clear()
        _ = try await cache.load(home: fixture.home, period: 7, environment: fixture.environment)
        let commands = try String(contentsOf: fixture.home.appendingPathComponent("commands"), encoding: .utf8)
        #expect(commands == "30\n90\n30\n")
    }

    @Test @MainActor func cursorImportReplacesOnlyAfterValidationAndNeverCrossesScopes() async throws {
        let fixture = try UsageFixture()
        defer { fixture.remove() }
        let cache = UsageCache()
        let report = try await cache.load(home: fixture.home, period: 30, environment: fixture.environment)
        try await cache.importCursor(fixture.home.appendingPathComponent("valid.csv"),
                                     home: fixture.home, environment: fixture.environment)
        do {
            try await cache.importCursor(fixture.home.appendingPathComponent("bad.csv"),
                                         home: fixture.home, environment: fixture.environment)
            Issue.record("Invalid import should fail")
        } catch is WorkspaceFailure {}
        let series = report.series(providerID: "cursor", period: 7, cursor: cache.imported?.providers.first)
        #expect(series.totals.tokens == 90_000)
        #expect(series.totals.reported == 0.4)
        #expect(series.totals.tools == nil)
        var other = fixture.environment
        other["CURSOR_CONFIG_DIR"] = fixture.home.appendingPathComponent("other").path
        _ = try await cache.load(home: fixture.home, period: 30, environment: other)
        #expect(cache.imported == nil)
        let commands = try String(contentsOf: fixture.home.appendingPathComponent("commands"), encoding: .utf8)
        #expect(commands == "30\n30\n")
    }

    @Test func sparseUTCWindowsAndDistinctCosts() async throws {
        let fixture = try UsageFixture()
        defer { fixture.remove() }
        let report = try await UsageReport.load(home: fixture.home, days: 90, environment: fixture.environment)
        let month = report.series(providerID: nil, period: 30)
        #expect(month.points.count == 30)
        #expect(month.points[0].amounts.tokens == 290_000)
        #expect(month.points[14].amounts.tokens == nil)
        #expect(month.points[29].amounts.tokens == 480_000)
        #expect(month.points[29].amounts.tools == 86)
        #expect(month.totals.reported == 0.4)
        #expect(month.totals.unpriced == 50_000)
        let codex = report.series(providerID: "codex", period: 7)
        #expect(codex.points.count == 7)
        #expect(codex.totals.tokens == 3_870_000)
        #expect(codex.totals.reported == nil)
        #expect(codex.totals.estimated == codex.totals.cost)
        #expect(codex.sources.first?.limits.map(\.window) == ["5-hour", "7-day"])
        let week = report.series(providerID: nil, period: 7)
        #expect(week.totals.cost == (codex.totals.estimated ?? 0) + 0.4)
        let claude = report.series(providerID: "claude", period: 90)
        #expect(claude.totals.tools == nil)
        #expect(claude.totals.cost == nil)
        #expect(UsageMetric.cost.formatted(claude.totals) == "Unavailable")
        #expect(UsageAmounts.usd(0.001) == "<$0.01")
        let cursor = report.series(providerID: "cursor", period: 90)
        #expect(cursor.totals.tokens == nil)
        #expect(cursor.sources.first?.status == "unavailable")
    }
}

@MainActor
extension NativeSessionTests {
    @Test func usageSettingsLoadsChangesPeriodAndResetsWhenDisconnected() async throws {
        let fixture = try UsageFixture()
        defer { fixture.remove() }
        let workspace = Workspace(demo: false, settingsEnvironment: fixture.environment)
        workspace.home = fixture.home
        let filters = UsageFilters()
        var checks = 0
        let page = UsageSettings(workspace: workspace, readCodex: { home in
            #expect(home == fixture.home)
            checks += 1
            return CodexUsageSnapshot(plan: "Pro", limits: [
                .init(windowMinutes: 300, usedPercent: 43, resetsAt: .now.addingTimeInterval(3600), observedAt: .now)
            ], spend: .init(unit: .credit, used: 120, limit: 500, resetsAt: nil))
        }, filters: filters).buttonStyle(AstraButtonStyle())
            .font(.system(size: 14)).padding(20).astraPanel()
        let view = HostedView(page, width: 1010, height: 810)
        defer { view.close() }
        try await view.wait(for: "local usage") {
            workspace.usageCache.cached != nil && view.views(NSScrollView.self).contains { ($0.documentView?.frame.height ?? 0) > 650 }
        }
        view.window.appearance = NSAppearance(named: .aqua)
        try await captureUsage("usage-light", host: view.host)
        view.window.appearance = NSAppearance(named: .darkAqua)
        try await captureUsage("usage-dark", host: view.host)
        let compact = HostedView(page, width: 575, height: 380)
        defer { compact.close() }
        try await compact.wait(for: "compact usage") {
            compact.views(NSScrollView.self).contains { ($0.documentView?.frame.height ?? 0) > 650 }
        }
        try await captureUsage("usage-compact", host: compact.host)
        filters.period = 7
        let report = try #require(workspace.usageCache.cached?.report)
        let week = report.series(providerID: nil, period: filters.period)
        // Host the plot directly so its click target is independent of limit
        // card height, locale, and whether the Sources list is scrolled.
        let selection = Binding(get: { filters.day }, set: { filters.day = $0 })
        let chart = HostedView(UsageChart(series: week, pinned: selection), width: 760, height: 390)
        defer { chart.close() }
        chart.window.displayIfNeeded()
        await Task.yield()
        try chart.click(CGPoint(x: chart.host.bounds.midX, y: chart.host.bounds.midY))
        try await chart.wait(for: "pinned fourth day") { filters.day == 3 }
        #expect(week.totals.tokens == 4_010_000)
        #expect(week.points[3].amounts.tokens == 580_000)
        try await captureUsage("usage-week", host: view.host)
        let commands = try String(contentsOf: fixture.home.appendingPathComponent("commands"), encoding: .utf8)
        #expect(commands == "30\n")
        #expect(checks == 0)
        try view.click(CGPoint(x: view.host.bounds.maxX - 40, y: 36))
        try await view.wait(for: "explicit Codex check and local refresh") {
            checks == 1 && workspace.usageCache.cached != nil
        }
        try await captureUsage("usage-live", host: view.host)
        workspace.home = nil
        try await view.wait(for: "workspace disconnect") {
            view.views(NSScrollView.self).allSatisfy { ($0.documentView?.frame.height ?? 0) <= $0.bounds.height }
        }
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
