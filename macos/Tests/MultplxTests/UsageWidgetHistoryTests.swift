import Foundation
import Testing
@testable import Multplx

struct UsageWidgetHistoryTests {
    private let today = 1_767_225_600 / 86_400

    private func row(_ input: Int, _ output: Int, cached: Int = 0, price: Double? = nil,
                     reported: Double? = nil, date: String = "2026-01-01") -> [String: Any] {
        var result: [String: Any] = [
            "date": date, "input_tokens": input - cached, "output_tokens": output, "cache_read_tokens": cached,
            "cache_write_tokens": 0, "total_tokens": input + output, "has_tokens": true, "tools": 0,
            "unpriced_tokens": price == nil && reported == nil ? input + output : 0
        ]
        result["estimated_usd"] = price
        result["reported_usd"] = reported
        return result
    }

    private func report(_ daily: [[String: Any]], baseline: [[String: Any]]? = nil,
                        seconds: Int = 0, pending: Bool = false) throws -> UsageReport {
        var source: [String: Any] = [
            "id": "codex", "source": "fixture", "scope": baseline == nil ? "local" : "device",
            "status": "available", "note": "", "limits": [], "has_tokens": !daily.isEmpty,
            "has_tools": false, "daily": daily
        ]
        source["workspace_daily"] = baseline
        source["pending_receipts"] = pending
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

    @Test func aReceiptAfterUTCMidnightCannotRecountThePriorLogDay() throws {
        let logged = row(90, 10, reported: 0.75, date: "2025-12-31")
        let receipt = row(90, 10, reported: 0.75)
        let scan = try report([logged], baseline: [receipt])
        let joined = try UsageWidgetHistory(report: report([receipt]), day: today, backfill: scan)
        #expect(joined.totals[.today]?[.codex]?.amounts.tokens == nil)
        #expect(joined.totals[.week]?[.codex]?.amounts.tokens == 100)
        #expect(joined.totals[.month]?[.codex]?.amounts.reported == 0.75)
        let later = try report([row(104, 11, reported: 1.25)], seconds: 1)
        let added = try UsageWidgetHistory(report: later, day: today, backfill: scan)
        #expect(added.totals[.today]?[.codex]?.amounts.tokens == 15)
        #expect(added.totals[.today]?[.codex]?.amounts.reported == 0.5)
        #expect(added.totals[.week]?[.codex]?.amounts.tokens == 115)
        #expect(added.totals[.week]?[.codex]?.amounts.reported == 1.25)
    }

    @Test func delayedReceiptKeepsOneReadingUntilTheJoinedReportArrives() throws {
        for date in ["2025-12-31", "2026-01-01"] {
            let pending = try report([row(90, 10, price: 1.25, date: date)], baseline: [], pending: true)
            let receipt = row(90, 10, reported: 0.5)
            let summary = try report([receipt])
            let held = try UsageWidgetHistory(report: summary, day: today, backfill: pending)
            #expect(held.totals[.week]?[.codex]?.amounts.tokens == 100)
            #expect(held.totals[.week]?[.codex]?.amounts.reported == nil)
            let final = try report([row(90, 10, reported: 0.5, date: date)], baseline: [receipt])
            let joined = try UsageWidgetHistory(report: summary, day: today, backfill: final)
            #expect(joined.totals[.week]?[.codex]?.amounts.tokens == 100)
            #expect(joined.totals[.week]?[.codex]?.amounts.reported == 0.5)
            #expect(joined.totals[.week]?[.codex]?.amounts.estimate == nil)
        }
    }

    @Test func zeroDollarReceiptIsStillReportedWhenTokensIncrease() throws {
        let base = row(90, 10, price: 1)
        let scan = try report([base], baseline: [base])
        let current = try report([row(99, 11, price: 1, reported: 0)])
        let history = try UsageWidgetHistory(report: current, day: today, backfill: scan)
        let activity = try #require(history.totals[.today]?[.codex])
        #expect(activity.amounts.tokens == 110)
        #expect(activity.amounts.estimate == 1)
        #expect(activity.amounts.reported == 0)
        #expect(activity.amounts.unpriced == 0)
    }

    @Test func backgroundReaderTimeDoesNotOverrideItsEarlierReceiptBaseline() throws {
        let local = row(8, 2, reported: 1)
        let logged = row(17, 3, price: 0.25)
        let scan = try report([logged], baseline: [local], seconds: 5, pending: true)
        let updated = try report([row(17, 3, reported: 2)], seconds: 1)
        let held = try UsageWidgetHistory(report: updated, day: today, backfill: scan)
        #expect(held.pending["codex"]?.count == 1)
        #expect(held.totals[.today]?[.codex]?.partial == true)
        #expect(held.totals[.today]?[.codex]?.amounts.tokens == 20)
        for prior in [row(6, 2, reported: 0.75), local, local.merging(["tools": 5]) { _, next in next }] {
            let unchanged = try UsageWidgetHistory(report: report([prior], seconds: 10), day: today, backfill: scan)
            #expect(unchanged.pending.isEmpty)
        }
    }

    @Test func unchangedChargesCannotTurnAnEstimatedIncreaseIntoAReportedZero() throws {
        let local = row(90, 10, reported: 1)
        let earlier = row(90, 10, reported: 1, date: "2025-12-31")
        let scan = try report([earlier], baseline: [local])
        let current = try report([row(99, 11, price: 0.25, reported: 1)])
        let history = try UsageWidgetHistory(report: current, day: today, backfill: scan)
        let activity = try #require(history.totals[.today]?[.codex])
        #expect(activity.amounts.tokens == 10)
        #expect(activity.amounts.estimate == 0.25)
        #expect(activity.amounts.reported == nil)
        #expect(history.totals[.week]?[.codex]?.amounts.reported == 1)
    }
}
