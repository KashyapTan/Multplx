import Foundation
import Testing
import HostBridge
@testable import Multplx

struct UsageWidgetTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func snapshot(account: String = "private-key", owner: String = "host") throws -> NativeHostSnapshot {
        let bytes = Data("""
        {"home_id":"test","owner_id":"\(owner)","cursor":1,"service":"foreground",
         "read_only":false,"observed_at_ms":1800000000000,
         "providers":[{"id":"codex","state":"connected","account":"\(account)","version":"1",
           "models":["test"],"usage":{"observed_at_ms":1800000000000,"primary":0,
           "primary_minutes":300,"primary_reset_at":1800000030,"secondary":98}}],
         "agents":[{"name":"Root","provider":"codex","state":"busy","role":"main",
           "actual_model":"actual","requested_model":"requested","usage":{"input_tokens":0,"output_tokens":213},
           "target":{"home_id":"test","owner_id":"\(owner)","epoch":1,"conversation_id":"main",
           "task_id":"main","attempt_id":"first","generation":1,"revision":1,"execution_id":"run"}},
           {"name":"Other","provider":"cursor","state":"idle","role":"worker",
           "target":{"home_id":"task-home","owner_id":"\(owner)","epoch":1,"conversation_id":"second",
           "task_id":"worker","attempt_id":"other","generation":1,"revision":1,"execution_id":"other"}}]}
        """.utf8)
        return try JSONDecoder().decode(NativeHostSnapshot.self, from: bytes)
    }

    private func reading(_ snapshot: NativeHostSnapshot, provider: ChatHarness = .codex,
                         period: UsageWidgetPeriod = .today, age: Double = 0) -> UsageWidgetReading {
        UsageWidgetReading(provider: provider, snapshot: snapshot, history: nil, period: period,
                           checking: false, failure: nil, now: now.addingTimeInterval(age))
    }

    @Test func realZeroMissingResetAndEarlyExpiry() throws {
        let host = try snapshot()
        let current = reading(host)
        #expect(current.limit == "5 hr · 0% used")
        #expect(current.quota.windows.map(\.used) == [0, 98])
        #expect(current.quota.windows.last?.reset == nil)
        #expect(current.quota.windows.first?.compactName == "5h")
        #expect(current.quota.windows.last?.compactName == nil)
        #expect(UsageQuota.Window("Day", minutes: 10_080, used: 50, reset: nil)?.compactName == "7d")
        #expect(UsageQuota.Window("Short", minutes: 20, used: 20, reset: nil)?.compactName == "20m")
        #expect(current.summary.contains("Checked " + now.formatted(date: .abbreviated, time: .shortened)))
        #expect(current.summary.contains("Resets "))
        #expect(current.summary.contains("98% used"))
        #expect(current.expiry == now.addingTimeInterval(30))
        #expect(reading(host, age: 30).limit == nil)
        #expect(reading(host, age: 31).expiry == nil)
        #expect(reading(host, age: -1).limit == nil)
        #expect(!current.summary.contains("private-key"))
        #expect(reading(host, period: .month).limit == current.limit)
    }

    @Test func noReadingCrossesAccountProviderOrOwner() throws {
        for (account, owner) in [("private-key", "host"), ("private-key", "other"), ("new", "host")] {
            var host = try snapshot(account: account, owner: owner)
            host.providers[0].usage = nil
            #expect(reading(host).quota.windows.isEmpty)
            #expect(reading(host, provider: .claude).limit == nil)
            host.providers[0].account = nil
            #expect(UsageWidgetReading.providers(in: host).isEmpty)
        }
    }

    @Test func allConnectedAccountsAppearWithOrWithoutAgents() throws {
        var host = try snapshot()
        let data = Data("""
        {"id":"claude","state":"connected","account":"private-key","version":"1",
         "models":["test"],"auth_source":"cli","supports_cli_login":true,
         "usage":{"observed_at_ms":1800000000000,"details":{"remaining_percent":68}}}
        """.utf8)
        host.providers.insert(try JSONDecoder().decode(NativeProviderInfo.self, from: data), at: 0)
        #expect(UsageWidgetReading.providers(in: host) == [.codex, .claude])
        #expect(reading(host, provider: .claude).limit == "68% remaining")
        #expect(reading(host).activity == nil)
        let summary = reading(host).summary
        host.agents.removeAll()
        #expect(UsageWidgetReading.providers(in: host) == [.codex, .claude])
        #expect(reading(host).summary == summary)
        #expect(!summary.contains("requested"))
        #expect(!summary.contains("213"))
    }

    @Test func accountDaysAreSeparateBoundedAndExpireIndependently() throws {
        let today = UInt64(now.timeIntervalSince1970 / 86_400)
        var host = try snapshot()
        let details = UsageDetails(dailyTokens: [[today, 0], [today - 6, 88], [today - 7, 12], [today - 29, 100]],
                                   dailyTokensObservedAtMs: 1_799_999_950_000)
        host.providers[0].usage?.details = details
        #expect(reading(host).account?.tokens == 0)
        #expect(reading(host, period: .week).account?.tokens == 88)
        #expect(reading(host, period: .week).account?.days == 2)
        #expect(reading(host, period: .month).account?.tokens == 200)
        #expect(reading(host).expiry == now.addingTimeInterval(10))
        #expect(reading(host, age: 10).account == nil)
        #expect(reading(host, age: 10).limit != nil)
        for malformed in [[[today]], [[today + 1, 1]], [[today - 30, 1]], [[today, 1], [today, 1]], [[today, UInt64.max]]] {
            var invalid = details
            invalid.dailyTokens = malformed
            #expect(UsageAccountTokens(invalid, period: .month, now: now) == nil)
        }
    }

    @Test func localSummaryIsReadOnlyAndDoesNotExtendToMutations() {
        for kind in ["usage_summary", "device_usage", "save_permissions"] {
            let request = Data(#"{"op":"settings","action":{"kind":"\#(kind)","days":30}}"#.utf8)
            let policy = HostOperation(nil, ordinary: 15, request: request)
            #expect(policy.name == "settings." + kind)
            #expect(policy.readOnly == (kind != "save_permissions"))
        }
    }
}
