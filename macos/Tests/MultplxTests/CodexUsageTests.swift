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
}
