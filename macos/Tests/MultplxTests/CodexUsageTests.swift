import Foundation
import Testing
@testable import Multplx

@MainActor
struct CodexUsageTests {
    @Test func rejectsStaleAccountWrongHomeAndReadOnlyRecovery() async throws {
        let fixture = UsageFixture()
        let host = await fixture.store()
        let cache = UsageCache()
        #expect(UsageCache.Scope(host: host, home: nil) == nil)
        #expect(UsageCache.Scope(host: host, home: host.home.appending(path: "other")) == nil)
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        await fixture.hold()
        let query = Task { try await cache.load(host: host, scope: scope, period: 7) }
        await fixture.waitForRead()
        await fixture.changeAccount()
        await host.refresh()
        await fixture.release()
        await #expect(throws: NativeHostError.stale) { try await query.value }
        #expect(cache.cached == nil)
        await fixture.disconnect()
        await host.refresh()
        #expect(UsageCache.Scope(host: host, home: host.home) == nil)
        await #expect(throws: NativeHostError.stale) { try await cache.load(host: host, scope: scope, period: 7) }
        #expect(await fixture.queries == [30])
    }

    @Test func cancelledRefreshDoesNotPublishOrDisconnectChat() async throws {
        let fixture = UsageFixture()
        let host = await fixture.store()
        let cache = UsageCache()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        await fixture.hold()
        let query = Task { try await cache.load(host: host, scope: scope, period: 7) }
        await fixture.waitForRead()
        query.cancel()
        await fixture.release()
        await #expect(throws: CancellationError.self) { try await query.value }
        #expect(cache.cached == nil)
        #expect(host.isReady)
        let report = try await cache.load(host: host, scope: scope, period: 7)
        let limits = try #require(report.providers.first { $0.id == "codex" }?.limits)
        #expect(limits.map(\.usedPercent) == [62, 34])
        #expect(limits.map(\.windowMinutes) == [300, 10_080])
        #expect(limits.first?.observedAt == report.generatedAt.addingTimeInterval(-60))
        #expect(limits.first?.resetsAt == report.generatedAt.addingTimeInterval(7800))
        #expect(await fixture.queries == [30, 30])
    }

    @Test func rejectsInvalidWindowsAndPeriodMismatch() throws {
        let data = Data("""
        {"generated_at":1234,"days":30,"providers":[{
        "id":"codex","source":"test","status":"available","note":"","has_tokens":true,"has_tools":true,
        "limits":[{"window_minutes":0,"used_percent":101,"observed_at":1234}],"daily":[]}]}
        """.utf8)
        let report = try JSONDecoder().decode(UsageReport.self, from: data)
        #expect(throws: WorkspaceFailure.self) { try report.validate(days: 30) }
        #expect(throws: WorkspaceFailure.self) { try report.validate(days: 90) }
    }

    @Test func quotaUsesOnlyFreshBoundObservationsAndReportedAllowance() throws {
        let data = Data("""
        {"id":"codex","state":"connected","models":["approved"],"account":"opaque","version":"1",
         "usage":{"observed_at_ms":1800000000123,"primary":0,"secondary":100,
                  "primary_reset_at":1800000020,"primary_minutes":75}}
        """.utf8)
        var info = try JSONDecoder().decode(NativeProviderInfo.self, from: data)
        let first = try #require(info.usage)
        let observed = Date(timeIntervalSince1970: 1_800_000_000.123)
        func sample(_ offset: Double, checking: Bool = false, failure: String? = nil) -> UsageQuota {
            UsageQuota(info: info, previous: first, checking: checking, failure: failure,
                       now: observed.addingTimeInterval(offset))
        }
        #expect(sample(0).observedAt == observed)
        #expect(sample(1).status == .observed(nil))
        #expect(sample(1).windows.map(\.used) == [0, 100])
        #expect(sample(1).windows.map(\.name) == ["75-minute window", "Secondary window"])
        #expect(sample(1).windows[0].reset == Date(timeIntervalSince1970: 1_800_000_020))
        #expect(sample(1).windows[1].reset == nil)
        #expect(sample(-1).status == .stale)
        #expect(sample(20).status == .stale)
        #expect(sample(0, checking: true).status == .checking)
        #expect(sample(0, failure: "Failed").status == .stale)
        info.usage = NativeAccountUsage(observedAtMs: first.observedAtMs, allowed: false, primary: 101,
            secondary: nil, primaryResetAt: nil, secondaryResetAt: nil, primaryMinutes: 0, secondaryMinutes: nil)
        #expect(sample(59).status == .observed(false))
        #expect(sample(59).windows.isEmpty)
        #expect(sample(60).status == .stale)
        info.usage = nil
        #expect(sample(5).status == .stale)
        info.account = nil
        #expect(sample(5).status == .unavailable)
        #expect(sample(5).windows.isEmpty)
    }
}
