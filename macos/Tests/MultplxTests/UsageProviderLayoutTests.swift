import SwiftUI
import Testing
@testable import Multplx

@MainActor struct UsageProviderLayoutTests {
    private func rows() throws -> [UsageWidgetReading] {
        let snapshot = try JSONDecoder().decode(NativeHostSnapshot.self, from: Data("""
        {"home_id":"fixture","owner_id":"fixture","cursor":1,"service":"foreground",
         "read_only":false,"observed_at_ms":1800000000000,"providers":[
          {"id":"codex","state":"connected","account":"fixture","version":"1","models":["test"],
           "usage":{"observed_at_ms":1800000000000,"primary":10}},
          {"id":"claude","state":"connected","account":"fixture","version":"1","models":["test"],
           "auth_source":"cli","supports_cli_login":true,
           "usage":{"observed_at_ms":1800000000000,"details":{"remaining":"85.00","currency":"USD"}}},
          {"id":"cursor","state":"connected","account":"fixture","version":"1","models":["test"],
           "auth_source":"cli","supports_cli_login":true,"requires_plan_consent":true,"plan_approved":true}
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
                               checking: false, failure: nil, now: local.generatedAt, imported: imported)
        }
    }

    @Test func threeMixedSourcesFitDefaultRailWithoutScrolling() throws {
        let readings = try rows()
        #expect(readings.map(\.scope) == ["Device usage", "Workspace", "Imported"])
        #expect(readings[0].summary.contains("10% used"))
        #expect(readings[1].summary.contains("Partial history"))
        #expect(readings.allSatisfy { $0.activity?.price != nil })
        let size = WidgetFrameMetrics(TaskTilePlacement(width: 192, height: 204), collapsed: false).available
        let connections = ProviderConnections()
        // Measure intrinsic heights without a vertical proposal or clipping.
        // Reserve the period control, the two dividers and all five gaps.
        var height = 28 + 2 + CGFloat(5 * 2)
        for reading in readings {
            let view = UsageWidgetProvider(row: reading, width: size.width, expanded: false, dense: true,
                                           showScope: true, loading: false, connections: connections, open: .constant(false))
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
