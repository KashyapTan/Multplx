import Foundation
import Testing
@testable import Multplx

struct UsageWidgetHistoryTests {
    private let today = 1_767_225_600 / 86_400

    private func row(_ input: Int, _ output: Int, cached: Int = 0, price: Double? = nil,
                     date: String = "2026-01-01") -> [String: Any] {
        var result: [String: Any] = [
            "date": date, "input_tokens": input - cached, "output_tokens": output, "cache_read_tokens": cached,
            "cache_write_tokens": 0, "total_tokens": input + output, "has_tokens": true, "tools": 0,
            "unpriced_tokens": price == nil ? input + output : 0
        ]
        result["estimated_usd"] = price
        return result
    }

    private func report(_ daily: [[String: Any]], baseline: [[String: Any]]? = nil,
                        seconds: Int = 0) throws -> UsageReport {
        var source: [String: Any] = [
            "id": "codex", "source": "fixture", "scope": baseline == nil ? "local" : "device",
            "status": "available", "note": "", "limits": [], "has_tokens": !daily.isEmpty,
            "has_tools": false, "daily": daily
        ]
        source["workspace_daily"] = baseline
        let data = try JSONSerialization.data(withJSONObject: [
            "generated_at": 1_767_225_600 + seconds, "days": 30, "providers": [source]
        ])
        return try JSONDecoder().decode(UsageReport.self, from: data)
    }

    @Test func onlySubsequentWorkspaceTokensAreAddedToDeviceUsage() throws {
        let local = row(90, 10, cached: 5, price: 0.5)
        let device = try report([row(970, 30, cached: 100, price: 2)], baseline: [local])
        let initial = try UsageWidgetHistory(report: report([local]), day: today, backfill: device)
        #expect(initial.totals[.today]?[.codex]?.amounts.tokens == 1000)
        let increase = try report([row(100, 12, cached: 10, price: 0.75)], seconds: 1)
        let updated = try UsageWidgetHistory(report: increase, day: today, backfill: device)
        let data = try #require(updated.totals[.today]?[.codex])
        #expect(data.device)
        #expect(data.input == 980)
        #expect(data.output == 32)
        #expect(data.amounts.cacheRead == 105)
        #expect(data.amounts.estimate == 2.25)
        #expect(data.amounts.reported == nil)
        #expect(!data.incompletePrice)
        #expect(data.price == "≈$2.25")
    }

    @Test func ambiguousPricingCannotIncreaseAPriceOrDoubleCountCache() throws {
        let device = try report([row(150, 30, price: 1)], baseline: [row(95, 20, cached: 30, price: 0.75)])
        let current = try report([row(101, 21, cached: 0, price: 0.5)], seconds: 20)
        let history = try UsageWidgetHistory(report: current, day: today, backfill: device)
        let data = try #require(history.totals[.today]?[.codex])
        #expect(data.input == 156)
        #expect(data.output == 31)
        #expect(data.amounts.unpriced == 7)
        #expect(data.amounts.estimate == 1)
        #expect(data.incompletePrice)
        #expect(data.price == "Partial ≈$1.00")
    }

    @Test func olderSummariesAndWorkspaceOnlyProvidersNeverOverlap() throws {
        let old = try report([row(80, 20)])
        let new = try report([row(130, 20)], seconds: 3)
        let device = try report([row(205, 40)], baseline: [], seconds: 5)
        let earlier = try UsageWidgetHistory(report: old, day: today, backfill: device)
        #expect(earlier.totals[.today]?[.codex]?.amounts.tokens == 245)
        let workspace = try UsageWidgetHistory(report: new, day: today, backfill: old)
        #expect(workspace.totals[.today]?[.codex]?.amounts.tokens == 150)
        #expect(workspace.totals[.today]?[.codex]?.device == false)
    }

    @Test func dailyWindowsKeepUnpricedUsageAndZeroSeparate() throws {
        let rows = [row(0, 0), row(5, 4, date: "2025-12-26"), row(10, 6, date: "2025-12-25")]
        let history = try UsageWidgetHistory(report: report(rows), day: today)
        #expect(history.totals[.today]?[.codex]?.input == 0)
        #expect(history.totals[.week]?[.codex]?.amounts.tokens == 9)
        #expect(history.totals[.month]?[.codex]?.amounts.tokens == 25)
        #expect(history.totals[.month]?[.codex]?.price == nil)
        #expect(history.totals[.month]?[.claude] == nil)
        #expect(throws: NativeHostError.self) { try UsageWidgetHistory(report: report(rows), day: today + 1) }
        #expect(throws: WorkspaceFailure.self) {
            try UsageWidgetHistory(report: report(rows, baseline: [rows[0], rows[0]]), day: today)
        }
    }
}
