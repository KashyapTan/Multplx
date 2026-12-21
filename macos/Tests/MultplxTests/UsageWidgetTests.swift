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
                         choice: UsageWidgetReading.Choice? = nil, prior: UsageWidgetAccount? = nil, stale: Bool = false, age: Double = 0) -> UsageWidgetReading {
        UsageWidgetReading(snapshot: snapshot, selection: provider, choice: choice, previous: prior, stale: stale,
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

    @Test func remainingBalanceStaysWithOriginalProvider() throws {
        var host = try snapshot()
        let data = Data("""
        {"id":"claude","state":"connected","account":"private-key","version":"1",
         "models":["test"],"auth_source":"cli","supports_cli_login":true,
         "usage":{"observed_at_ms":1800000000000,"details":{"remaining_percent":68}}}
        """.utf8)
        host.providers.append(try JSONDecoder().decode(NativeProviderInfo.self, from: data))
        let prior = try #require(UsageWidgetAccount(host, provider: .claude))
        #expect(reading(host, provider: .claude).summary == "68% remaining")
        host.providers[1].usage = nil
        host.providers[0].usage = nil
        #expect(reading(host, provider: .claude, prior: prior).summary == "Cached 68% remaining")
        #expect(reading(host, provider: .codex, prior: prior).summary == "No quota data")
    }

    @Test func separateProviderAndConversationScope() throws {
        let host = try snapshot()
        let codex = reading(host)
        let main = try #require(codex.conversation)
        #expect(main.usage?.inputTokens == 0)
        #expect(main.usage?.outputTokens == 213)
        #expect(main.actualModel == "actual")
        let cursor = reading(host, provider: .cursor, prior: UsageWidgetAccount(host))
        #expect(cursor.summary == "No quota data")
        #expect(cursor.quota.windows.isEmpty)
        #expect(cursor.conversation?.id == "second")
        #expect(cursor.conversation?.usage == nil)
        #expect(reading(host, provider: .claude).conversations.isEmpty)
    }

    private func worker(_ id: String, turn: String? = nil, owner: String = "host",
                        provider: String = "codex", revision: UInt64 = 1, tokens: UInt64 = 50) -> NativeAgent {
        let target = NativeTarget(homeID: id, ownerID: owner, epoch: 1, conversationID: id, taskID: "review",
                                  attemptID: "attempt", generation: 1, revision: revision,
                                  executionID: "execution", sessionID: "session", turnID: turn)
        return NativeAgent(target: target, name: "Review", role: "worker", provider: provider,
                           state: turn == nil ? "idle" : "busy",
                           usage: NativeUsage(inputTokens: tokens, outputTokens: 1))
    }

    @Test func selectedWorkerFollowsItsSettledTurnEvenWithDuplicateNames() throws {
        var host = try snapshot()
        let busy = worker("second-review", turn: "active")
        host.agents += [worker("first-review"), busy]
        let initial = reading(host)
        let choice = initial.choice(for: busy)
        let labels = initial.conversationLabels
        #expect(labels["main"] == "Root")
        #expect(labels["first-review"] == "Review · first-review")
        #expect(labels[busy.id] == "Review · second-review")
        let settled = worker(busy.id, tokens: 781)
        host.agents[3] = settled
        host.agents.swapAt(2, 3)
        let result = reading(host, choice: choice)
        #expect(result.conversation == settled)
        #expect(result.conversation?.usage?.inputTokens == 781)
        #expect(result.conversationLabels == labels)
    }

    @Test func removedOrReplacedAssignmentsStayUnavailableUntilReselected() throws {
        var host = try snapshot()
        let original = worker("selected")
        host.agents.append(original)
        let choice = reading(host).choice(for: original)
        host.agents.removeLast()
        #expect(reading(host, choice: choice).conversation == nil)
        #expect(reading(host).conversation?.id == "main")
        for changed in [worker(original.id, revision: 2), worker(original.id, owner: "other"),
                        worker(original.id, provider: "cursor")] {
            host.agents.append(changed)
            #expect(reading(host, choice: choice).conversation == nil)
            host.agents.removeLast()
        }
        var replacement = try snapshot(owner: "new-owner")
        replacement.agents.append(original)
        #expect(reading(replacement, choice: choice).conversation == nil)
    }

    @Test func manualChoicePinsTheProviderWhenQuotaBecomesAvailable() throws {
        var host = try snapshot()
        let selected = worker("cursor-review", provider: "cursor")
        host.agents.append(selected)
        let sample = host.providers[0].usage
        host.providers[0].usage = nil
        let choice = reading(host, provider: .cursor).choice(for: selected)
        host.providers[0].usage = sample
        let result = reading(host, choice: choice)
        #expect(result.provider == .cursor)
        #expect(result.conversation == selected)
        #expect(result.quota.windows.isEmpty)
    }
}
