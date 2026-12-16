import Foundation
import Testing
@testable import Multplx

struct ArtifactsWidgetTests {
    @Test func verifiedCurrentAndEarlierReportsRetainTheirSource() throws {
        var host = AgentFixture.snapshot()
        host.evidence.append(NativeEvidence(id: "missing", summary: "Unbound", path: "/tmp/untrusted",
                                            verified: true, target: nil))
        host.evidence.append(NativeEvidence(id: "e1", summary: "[Look](http://example.invalid)", path: nil,
                                            verified: true, target: AgentFixture.target("other")))
        let snapshot = try PortfolioSnapshot(native: host, home: AgentFixture.home)
        let rows = ArtifactsWidgetRow.rows(snapshot)
        #expect(rows.map(\.recordID) == ["e1", "e2", "e1"])
        #expect(Set(rows.map(\.id)).count == 3)
        #expect(rows.first?.project == "Shop")
        let earlier = try #require(rows.first { $0.report.isHistorical })
        #expect(earlier.source.revision == 1)
        #expect(earlier.project != "Shop")
        #expect(earlier.available(in: snapshot, stale: false))
        #expect(!earlier.available(in: snapshot, stale: true))
        #expect(!earlier.available(in: try AgentFixture.portfolio(generation: 2), stale: false))
        host.evidence.removeAll { $0.id == earlier.recordID }
        let revoked = try PortfolioSnapshot(native: host, home: AgentFixture.home)
        #expect(!earlier.available(in: revoked, stale: false))
        let readOnly = try PortfolioSnapshot(native: AgentFixture.snapshot(readOnly: true), home: AgentFixture.home)
        #expect(!earlier.available(in: readOnly, stale: false))
    }
}
