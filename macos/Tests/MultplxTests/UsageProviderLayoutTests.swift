import SwiftUI
import Testing
@testable import Multplx

@MainActor struct UsageProviderLayoutTests {
    private func rows(usage: String = #""primary":10"#, age: TimeInterval = 0,
                      checking: Bool = false, allQuotas: Bool = false) throws -> [UsageWidgetReading] {
        let remaining = allQuotas ? #","remaining_percent":50"# : ""
        let cursor = allQuotas ? #","usage":{"observed_at_ms":1800000000000,"primary":7}"# : ""
        let snapshot = try JSONDecoder().decode(NativeHostSnapshot.self, from: Data("""
        {"home_id":"fixture","owner_id":"fixture","cursor":1,"service":"foreground",
         "read_only":false,"observed_at_ms":1800000000000,"providers":[
          {"id":"codex","state":"connected","account":"fixture","version":"1","models":["test"],
           "usage":{"observed_at_ms":1800000000000,\(usage)}},
          {"id":"claude","state":"connected","account":"fixture","version":"1","models":["test"],
           "auth_source":"cli","supports_cli_login":true,
           "usage":{"observed_at_ms":1800000000000,"details":{"remaining":"85.00","currency":"USD"\(remaining)}}},
          {"id":"cursor","state":"connected","account":"fixture","version":"1","models":["test"],
           "auth_source":"cli","supports_cli_login":true,"requires_plan_consent":true,"plan_approved":true\(cursor)}
         ]}
        """.utf8))
        func provider(_ name: String, _ scope: String, input: Int, output: Int, price: Double) -> String {
            """
            {"id":"\(name)","source":"fixture","scope":"\(scope)","status":"\(name == "claude" ? "partial" : "available")",
            "has_tokens":true,"has_tools":false,"note":"","limits":[],"daily":[
            {"date":"2027-01-15","input_tokens":\(input),"output_tokens":\(output),"estimated_usd":\(price),
             "cache_read_tokens":0,"cache_write_tokens":0,"total_tokens":\(input + output),"unpriced_tokens":0,"tools":0}]}
            """
        }
        func report(_ providers: [String]) throws -> UsageReport {
            try JSONDecoder().decode(UsageReport.self, from: Data("""
            {"generated_at":1800000000,"days":30,"providers":[\(providers.joined(separator: ","))]}
            """.utf8))
        }
        let local = try report([provider("codex", "device", input: 300_000, output: 15_000, price: 1.46),
                                provider("claude", "local", input: 10_000, output: 500, price: 0.03)])
        let imported = try report([provider("cursor", "local", input: 450_000, output: 30_000, price: 1.44)])
        let history = try UsageWidgetHistory(report: local, day: 1_800_000_000 / 86_400)
        return ChatHarness.allCases.map {
            UsageWidgetReading(provider: $0, snapshot: snapshot, history: history, period: .month,
                               checking: checking, failure: nil, now: local.generatedAt.addingTimeInterval(age), imported: imported)
        }
    }

    @Test func quotaOnlyShowsFreshReportedProportions() throws {
        let mixed = try rows()
        #expect(UsageWidgetQuota(mixed[0].quota)?.consumed == 10)
        #expect(UsageWidgetQuota(mixed[1].quota) == nil) // Remaining dollars are not a percentage.
        #expect(UsageWidgetQuota(mixed[2].quota) == nil)
        #expect(UsageWidgetQuota(try rows(age: 60)[0].quota) == nil)
        #expect(UsageWidgetQuota(try rows(checking: true)[0].quota) == nil)
        #expect(UsageWidgetQuota(try rows(usage: #""primary":101"#)[0].quota) == nil)
        #expect(UsageWidgetQuota(try rows(usage: #""allowed":false"#)[0].quota) == nil)
        for percent in [0, 7, 50, 100] {
            let observed = try rows(usage: #""primary":\#(percent)"#)[0]
            #expect(UsageWidgetQuota(observed.quota)?.consumed == UInt64(percent))
            let remaining = try rows(usage: #""details":{"remaining_percent":\#(percent)}"#)[0]
            #expect(UsageWidgetQuota(remaining.quota)?.consumed == UInt64(100 - percent))
            #expect(remaining.summary.contains("\(100 - percent)% used"))
        }
        let secondary = try rows(usage: #""primary_reset_at":1800003600,"secondary":87"#)[0]
        #expect(UsageWidgetQuota(secondary.quota)?.windowID == "Secondary")
    }

    @Test(arguments: [CGSize(width: 192, height: 204), CGSize(width: 222, height: 186),
                      CGSize(width: 272, height: 204), CGSize(width: 410, height: 420),
                      CGSize(width: 782, height: 441)])
    func threeMixedSourcesFitDefaultRailWithoutScrolling(_ frame: CGSize) throws {
        let readings = try rows()
        #expect(readings.map(\.scope) == ["Device usage", "Workspace", "Imported"])
        #expect(readings[0].summary.contains("10% used"))
        #expect(readings[1].summary.contains("Partial history"))
        #expect(readings[1].foldedPrice == "≈$0.03")
        #expect(readings.allSatisfy { $0.activity?.displayPrice?.first == "≈" })
        for row in readings {
            #expect(row.summary.contains(row.scope))
            #expect(row.summary.contains("input tokens"))
            #expect(row.summary.contains("output tokens"))
        }
        try checkFit(readings, frame: frame, tight: frame.height == 186)
    }

    @Test func threeQuotaBarsFitBelowThreePairsOfReadings() throws {
        let readings = try rows(allQuotas: true)
        #expect(readings.compactMap { UsageWidgetQuota($0.quota)?.consumed } == [10, 50, 7])
        try checkFit(readings, frame: CGSize(width: 192, height: 204), tight: true)
        try checkFit(readings, frame: CGSize(width: 222, height: 186), tight: true, short: true)
        try checkFit(readings, frame: CGSize(width: 272, height: 204), tight: true)
    }

    @Test func compactUsageBarsLeaveRoomBetweenRowsWithoutShrinkingContext() throws {
        for (bar, expected) in [
            (UsageQuotaGauge(percent: 10, roomy: false, tight: true), 10),
            (UsageQuotaGauge(percent: 50, roomy: false), 11),
            (UsageQuotaGauge(percent: 100, roomy: true), 13),
            (UsageQuotaGauge(fraction: 0.34, label: "81,600/240K tokens (34%)", roomy: true, labelPadding: 12), 18)
        ] {
            let renderer = ImageRenderer(content: bar)
            renderer.proposedSize = ProposedViewSize(width: 240, height: nil)
            let image = try #require(renderer.cgImage)
            #expect(image.height == expected)
        }
        let size = WidgetFrameMetrics(TaskTilePlacement(width: 192, height: 204), collapsed: false).available
        #expect(UsageWidgetLayout(size: size, count: 3, gauges: 3).gap >= 2)
        #expect(UsageWidgetLayout(size: size, count: 3, gauges: 1).gap >= 3)
    }

    private func checkFit(_ readings: [UsageWidgetReading], frame: CGSize, tight: Bool, short: Bool = false) throws {
        let size = WidgetFrameMetrics(TaskTilePlacement(width: frame.width, height: frame.height), collapsed: false).available
        let connections = ProviderConnections()
        let layout = UsageWidgetLayout(size: size, count: readings.count,
                                       gauges: readings.compactMap { UsageWidgetQuota($0.quota) }.count)
        #expect(layout.tight == tight)
        #expect(layout.short == short)
        // Measure intrinsic heights without a vertical proposal or clipping.
        // Reserve the period control, the two dividers and all five gaps.
        var height = layout.controlsHeight + 2 + layout.gap * 5
        for reading in readings {
            let view = UsageWidgetProvider(row: reading, width: size.width, expanded: frame.width > 480,
                                           dense: layout.dense, tight: layout.tight, short: layout.short,
                                           loading: false, connections: connections,
                                           open: .constant(false))
            // The 222 × 186 fixture must make one group-wide choice even
            // when the three providers have different text widths.
            #expect(view.showsProviderName == !(short && frame.width == 222))
            let renderer = ImageRenderer(content: view)
            renderer.proposedSize = ProposedViewSize(width: size.width, height: nil)
            let image = try #require(renderer.cgImage)
            #expect(image.width <= Int(size.width))
            #expect(image.height >= 24)
            height += CGFloat(image.height)
        }
        #expect(height <= size.height)
    }
}
