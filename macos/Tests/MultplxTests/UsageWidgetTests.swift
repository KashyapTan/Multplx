import Foundation
import Testing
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

    private func reading(_ snapshot: NativeHostSnapshot, provider: ChatHarness? = nil,
                         prior: UsageWidgetAccount? = nil, stale: Bool = false, age: Double = 0) -> UsageWidgetReading {
        UsageWidgetReading(snapshot: snapshot, selection: provider, previous: prior, stale: stale,
                           checking: false, failure: nil, now: now.addingTimeInterval(age))
    }

    @Test func realZeroMissingResetAndEarlyExpiry() throws {
        let host = try snapshot()
        let current = reading(host)
        #expect(current.summary == "0% used")
        #expect(current.spokenSummary == "Codex, 5-hour window, 0% used")
        #expect(current.quota.windows.map(\.used) == [0, 98])
        #expect(current.quota.windows.last?.reset == nil)
        #expect(current.expiry == now.addingTimeInterval(30))
        #expect(reading(host, age: 30).summary == "Cached 0%")
        #expect(reading(host, age: 31).expiry == nil)
        #expect(reading(host, stale: true).summary == "Cached 0%")
        #expect(reading(host, age: -1).cached)
        #expect(!current.spokenSummary.contains("private-key"))
    }

    @Test func staleReadingNeverCrossesAccountOrOwner() throws {
        let prior = try #require(UsageWidgetAccount(snapshot()))
        for (account, owner, expected) in [("private-key", "host", "Cached 0%"),
                                          ("private-key", "new-owner", "No quota data"),
                                          ("new-account", "host", "No quota data")] {
            var host = try snapshot(account: account, owner: owner)
            host.providers[0].usage = nil
            #expect(reading(host, prior: prior).summary == expected)
            host.providers[0].account = nil
            #expect(reading(host, prior: prior).quota.windows.isEmpty)
        }
    }

    @Test func separateProviderAndConversationScope() throws {
        let host = try snapshot()
        let codex = reading(host)
        let main = try #require(codex.conversation(nil))
        #expect(main.usage?.inputTokens == 0)
        #expect(main.usage?.outputTokens == 213)
        #expect(main.actualModel == "actual")
        let cursor = reading(host, provider: .cursor, prior: UsageWidgetAccount(host))
        #expect(cursor.summary == "No quota data")
        #expect(cursor.quota.windows.isEmpty)
        #expect(cursor.conversation(main.target)?.id == "second")
        #expect(cursor.conversation(nil)?.usage == nil)
        #expect(reading(host, provider: .claude).conversations.isEmpty)
    }
}
