import Foundation
import Testing
@testable import Multplx

struct UsageIntegrityTests {
    // 2026-01-01T00:00:00Z. Each UTC bucket spans one day, including on
    // machines where the local calendar is still in the preceding year.
    private func report(_ date: String, total: Int = 7, unpriced: Int = 7) throws -> UsageReport {
        try JSONDecoder().decode(UsageReport.self, from: Data("""
        {"generated_at":1767225600,"days":30,"providers":[
        {"id":"codex","source":"fixture","status":"available","note":"","limits":[],
         "has_tokens":true,"has_tools":false,"daily":[
            {"date":"\(date)","input_tokens":4,"output_tokens":1,"cache_read_tokens":2,"cache_write_tokens":0,
             "total_tokens":\(total),"unpriced_tokens":\(unpriced),"tools":0}
         ]}]}
        """.utf8))
    }

    @Test func utcWindowsIncludeExactlyTheSelectedDays() throws {
        let first = try report("2025-12-19")
        try first.validate(days: 30)
        let fortnight = first.series(providerID: nil, period: 14)
        #expect(fortnight.points.first?.amounts.tokens == 7)
        #expect(fortnight.points.last?.amounts.tokens == nil)
        #expect(first.series(providerID: nil, period: 7).totals.tokens == nil)
        let last = try report("2026-01-01")
        try last.validate(days: 30)
        #expect(last.series(providerID: nil, period: 30).points.last?.amounts.tokens == 7)
        #expect(last.series(providerID: nil, period: 30).totals.reportedCost == nil)
    }

    @Test func aMeasuredZeroRemainsDistinctFromAnAbsentDay() throws {
        let zero = try JSONDecoder().decode(UsageReport.self, from: Data("""
        {"generated_at":1767225600,"days":30,"providers":[
        {"id":"codex","source":"fixture","status":"available","note":"","limits":[],
         "has_tokens":true,"has_tools":false,"daily":[
           {"date":"2026-01-01","input_tokens":0,"output_tokens":0,"cache_read_tokens":0,"cache_write_tokens":0,
            "total_tokens":0,"unpriced_tokens":0,"tools":0}
         ]}]}
        """.utf8))
        try zero.validate(days: 30)
        let series = zero.series(providerID: nil, period: 7)
        #expect(series.totals.tokens == 0)
        #expect(series.points[5].amounts.tokens == nil)
        #expect(series.points[6].amounts.byProvider["codex"] == 0)
    }

    @Test func sourceFailureWithAndWithoutMeasuredDaysUsesExplicitCoverage() throws {
        let report = try JSONDecoder().decode(UsageReport.self, from: Data("""
        {"generated_at":1767225600,"days":30,"providers":[
        {"id":"codex","source":"fixture","status":"unavailable","read_incomplete":true,
         "note":"","limits":[],"has_tokens":false,"has_tools":false,"daily":[]},
        {"id":"claude","source":"fixture","status":"available","read_incomplete":false,
         "note":"","limits":[],"has_tokens":true,"has_tools":true,"daily":[
           {"date":"2025-12-31","has_tokens":false,"input_tokens":0,"output_tokens":0,"cache_read_tokens":0,
            "cache_write_tokens":0,"total_tokens":0,"unpriced_tokens":0,"tools":2},
           {"date":"2026-01-01","has_tokens":true,"input_tokens":0,"output_tokens":0,"cache_read_tokens":0,
            "cache_write_tokens":0,"total_tokens":0,"unpriced_tokens":0,"tools":1}
         ]}]}
        """.utf8))
        try report.validate(days: 30)
        let unavailable = report.series(providerID: "codex", period: 7)
        #expect(unavailable.emptyMessage == "Token history unavailable.")
        #expect(unavailable.coverage == "Couldn’t read all activity for Codex. Refresh local usage.")
        let combined = report.series(providerID: nil, period: 7)
        #expect(combined.coverage == unavailable.coverage)
        #expect(combined.emptyMessage == nil)
        #expect(combined.points[5].amounts.tokens == nil)
        #expect(combined.points[6].amounts.tokens == 0)
        #expect(combined.totals.byProvider == ["claude": 0])
        #expect(combined.totals.tools == 3)
        #expect(combined.dayWithoutTokens(combined.points[5]) == "Token counts unavailable")
        #expect(combined.dayWithoutTokens(combined.points[4]) == "Activity unavailable")
        #expect(combined.totals.missingPrice)
        #expect(combined.totals.reportedCost == nil)
    }

    @Test func malformedTotalsAndDatesDoNotReachTheChart() throws {
        for invalid in try [report("2025-12-31", total: 10), report("2025-12-31", unpriced: 8),
                            report("2025-12-32"), report("2025-12-02"), report("2026-01-02")] {
            #expect(throws: WorkspaceFailure.self) { try invalid.validate(days: 30) }
        }
    }

    @Test func enterprisePercentageCannotEstablishSpendOrBillingCurrency() throws {
        var details = UsageDetails(spendingLimit: "100", consumed: "59", remaining: "41",
                                   scope: "individual", remainingPercent: 41)
        #expect(details.balance == "41% remaining")
        #expect(!details.rows.contains { ["Spending limit", "Consumed", "Remaining"].contains($0.label) })
        details.currency = "not-a-currency"
        #expect(!details.rows.contains { $0.label == "Consumed" })
        details.currency = "USD"
        #expect(details.rows.contains { $0.label == "Consumed" && $0.value == "59 USD" })
        details.consumed = "NaN"
        #expect(!details.rows.contains { $0.label == "Consumed" })
    }

    @Test func quotaSummaryNamesScopeDenialAndExpiryWithoutConvertingToTokens() throws {
        let info = try JSONDecoder().decode(NativeProviderInfo.self, from: Data("""
        {"id":"codex","state":"connected","account":"opaque","version":"1","models":["fixture"],
         "usage":{"observed_at_ms":1767225600000,"details":{"scope":"individual","remaining_percent":0}}}
        """.utf8))
        func summary(_ offset: Double, failure: String? = nil) -> String {
            UsageQuota(info: info, previous: nil, checking: false, failure: failure,
                       now: Date(timeIntervalSince1970: 1_767_225_600 + offset)).summary
        }
        #expect(summary(1) == "Individual limit · 0% remaining")
        #expect(summary(2, failure: "offline") == "Out of date")
        #expect(summary(60) == "Out of date")
        #expect(info.denialExpiry(now: Date(timeIntervalSince1970: 1_767_225_601)) == nil)
    }
}
