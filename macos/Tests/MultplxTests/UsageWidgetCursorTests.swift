import Foundation
import Testing
@testable import Multplx

@MainActor struct UsageWidgetCursorTests {
    private func activity(at now: Date, scope: String) throws -> UsageWidgetHistory {
        let day = now.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day())
        let records = ["cursor", "codex", "claude"].map { provider in
            """
            {"id":"\(provider)","scope":"\(scope)","status":"available","has_tokens":true,
             "has_tools":false,"source":"observed","note":"","limits":[],"daily":[
             {"date":"\(day)","input_tokens":12,"output_tokens":4,"cache_read_tokens":6,
              "cache_write_tokens":1,"total_tokens":23,"unpriced_tokens":0,"estimated_usd":0.25,"tools":0}]}
            """
        }
        let data = Data("""
        {"generated_at":\(Int(now.timeIntervalSince1970)),"days":30,"providers":[\(records.joined(separator: ","))]}
        """.utf8)
        let report = try JSONDecoder().decode(UsageReport.self, from: data)
        return try UsageWidgetHistory(report: report, day: Int(now.timeIntervalSince1970 / 86_400))
    }

    @Test func exportReplacesOnlyCursorAndPreservesKnownCostsWhenCleared() async throws {
        let fixture = UsageFixture(verified: true)
        await fixture.setCursorAccount("private-binding")
        let host = await fixture.store()
        let snapshot = try #require(host.snapshot)
        #expect(UsageWidgetReading.providers(in: snapshot).contains(.cursor))
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageCache()
        let report = try await cache.load(host: host, scope: scope, period: 30)
        let device = try activity(at: report.generatedAt, scope: "device")
        let local = try activity(at: report.generatedAt, scope: "local")
        func row(_ history: UsageWidgetHistory?, provider: ChatHarness = .cursor,
                 period: UsageWidgetPeriod = .week) -> UsageWidgetReading {
            UsageWidgetReading(provider: provider, snapshot: snapshot, history: history, period: period,
                               checking: false, failure: nil, now: report.generatedAt, imported: cache.imported(for: scope))
        }

        #expect(row(nil).activity == nil)
        #expect(row(nil).summary.contains("Settings"))
        #expect(row(local).activity?.amounts.estimate == 0.25)
        #expect(row(device).activity?.amounts.tokens == 23)
        try await cache.importCursor(URL(filePath: "/fixture/valid.csv"), host: host, scope: scope)
        let cursor = row(device)
        #expect(cursor.scope == "Imported")
        #expect(cursor.importedAt == report.generatedAt)
        #expect(cursor.summary.contains(report.generatedAt.formatted(date: .abbreviated, time: .shortened)))
        #expect(!cursor.summary.contains("private-binding"))
        #expect(!cursor.summary.contains("/fixture"))
        #expect(cursor.activity?.amounts.byProvider == ["cursor": 90_000])
        #expect(cursor.activity?.input == 86_400)
        #expect(cursor.activity?.output == 3_600)
        #expect(cursor.activity?.amounts.cacheRead == 68_400)
        #expect(cursor.activity?.amounts.reported == 0.4)
        #expect(cursor.activity?.amounts.estimate == nil)
        #expect(cursor.account == nil)
        #expect(cursor.limit == nil)
        #expect(row(local, period: .month).activity?.amounts.tokens == 90_000)
        #expect(row(nil).activity?.amounts.tokens == 90_000)

        // The only exported event is two days old. An empty date range must
        // not turn into a measured zero or silently switch to device totals.
        #expect(row(device, period: .today).scope == "Imported")
        #expect(row(device, period: .today).activity?.amounts.tokens == nil)
        for provider in [ChatHarness.codex, .claude] {
            let other = row(device, provider: provider)
            #expect(other.importedAt == nil)
            #expect(other.activity?.amounts.tokens == 23)
            #expect(other.activity?.amounts.estimate == 0.25)
        }
        cache.clearImport()
        for source in [local, device] {
            let restored = row(source)
            #expect(restored.importedAt == nil)
            #expect(restored.activity?.amounts.tokens == 23)
            #expect(restored.activity?.amounts.estimate == 0.25)
            #expect(restored.activity?.amounts.reported == nil)
        }
        #expect(await fixture.imports == ["/fixture/valid.csv"])
        #expect(await fixture.queries == [30])
        #expect(await fixture.checks == 0)
    }

    @Test func exportIsBoundToTheWorkspaceAccountAndUTCDay() async throws {
        let fixture = UsageFixture(verified: true)
        await fixture.setCursorAccount("first")
        let host = await fixture.store()
        let original = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageCache()
        _ = try await cache.load(host: host, scope: original, period: 30)
        try await cache.importCursor(URL(filePath: "/fixture/valid.csv"), host: host, scope: original)
        let imported = try #require(cache.imported(for: original))
        let snapshot = try #require(host.snapshot)
        let midnight = Date(timeIntervalSince1970: Double(original.utcDay + 1) * 86_400)
        let expired = UsageWidgetReading(provider: .cursor, snapshot: snapshot, history: nil,
                                         period: .week, checking: false, failure: nil, now: midnight, imported: imported)
        #expect(expired.importedAt == nil)
        #expect(expired.activity == nil)

        let secondHost = await fixture.store()
        let secondScope = try #require(UsageCache.Scope(host: secondHost, home: secondHost.home))
        #expect(cache.imported(for: secondScope) == nil)
        await fixture.nextTurn()
        await host.refresh()
        let nextTurn = try #require(UsageCache.Scope(host: host, home: host.home))
        #expect(cache.imported(for: nextTurn) != nil)
        await fixture.setCursorAccount("second")
        await host.refresh()
        let changed = try #require(UsageCache.Scope(host: host, home: host.home))
        #expect(cache.imported(for: changed) == nil)
        _ = try await cache.load(host: host, scope: changed, period: 30)
        #expect(cache.imported == nil)
        #expect(await fixture.imports == ["/fixture/valid.csv"])
    }
}
