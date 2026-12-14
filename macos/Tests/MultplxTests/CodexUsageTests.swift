import Foundation
import Testing
@testable import Multplx

@Suite(.serialized)
struct CodexUsageTests {
    private let method = "account/rateLimits/read"

    @Test @MainActor func readsOnlyOnRequestFromVerifiedSession() async throws {
        let fixture = try ChatProviderFixture()
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        #expect(try await controller.currentCodexUsage(home: fixture.home) == nil)
        try await fixture.bind(webSocket: false, managed: true)
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        #expect(try await controller.currentCodexUsage(home: fixture.root) == nil)
        try fixture.writeOwnerLock(valid: false)
        #expect(try await controller.currentCodexUsage(home: fixture.home) == nil)
        try fixture.writeOwnerLock(valid: true)
        #expect(fixture.calls(method).isEmpty)
        let start = Date()
        let result = try await controller.currentCodexUsage(home: fixture.home)
        let snapshot = try #require(result)
        #expect(snapshot.plan == "Plus")
        #expect(snapshot.spend == nil)
        #expect(snapshot.limits.map(\.windowMinutes) == [300, 10_080, 300])
        #expect(snapshot.limits.map(\.usedPercent) == [45, 2, 0])
        #expect(snapshot.limits.map(\.bucket) == [nil, nil, "Other"])
        #expect(snapshot.limits.map(\.resetsAt) == [Date(timeIntervalSince1970: 1_893_456_000), nil, nil])
        #expect(Set(snapshot.limits.map(\.observedAt)).count == 1)
        #expect(snapshot.limits.allSatisfy { $0.observedAt >= start })
        #expect(fixture.calls(method).count == 1)
        #expect(fixture.calls("initialize").count == 1)
        #expect(fixture.calls("turn/start").isEmpty)
        #expect(fixture.calls("thread/settings/update").isEmpty)
        #expect(fixture.calls("account/read").isEmpty)
        try fixture.mark("reject-quota")
        do {
            _ = try await controller.currentCodexUsage(home: fixture.home)
            Issue.record("Unsupported quota request succeeded")
        } catch {
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
        #expect(fixture.calls(method).count == 2)
        #expect(controller.status == .ready)
        #expect(controller.error == nil)
    }

    @Test @MainActor func discardsChangedAccountAndOwner() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        let session = controller.codexUsageSession
        try fixture.mark("switch-quota-account")
        #expect(try await controller.currentCodexUsage(home: fixture.home) == nil)
        #expect(session != controller.codexUsageSession)
        try fixture.unmark("switch-quota-account")
        try fixture.mark("replace-quota-owner")
        #expect(try await controller.currentCodexUsage(home: fixture.home) == nil)
        #expect(fixture.calls(method).count == 2)
    }

    @Test @MainActor func cancelledRefreshDoesNotPublishOrDisconnectChat() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready })
        try fixture.mark("hold-quota")
        let refresh = Task { try await controller.currentCodexUsage(home: fixture.home) }
        try #require(await chatEventually { fixture.calls(method).count == 1 })
        refresh.cancel()
        try fixture.mark("activity-quota")
        await #expect(throws: CancellationError.self) { try await refresh.value }
        #expect(controller.status == .ready)
    }

    @Test func validatesPartialAndLegacyReplies() throws {
        let bucket: ChatObject = [
            "planType": "fixture-secret",
            "primary": ["usedPercent": true, "windowDurationMins": 300],
            "secondary": ["usedPercent": 12.5, "windowDurationMins": 60, "resetsAt": -1]
        ]
        let snapshot = try #require(CodexUsageSnapshot(reply: ["rateLimits": bucket]))
        #expect(snapshot.plan == nil)
        #expect(snapshot.limits.map(\.usedPercent) == [12.5])
        #expect(snapshot.limits.first?.resetsAt == nil)
        #expect(CodexUsageSnapshot(reply: [:]) == nil)
        #expect(CodexUsageSnapshot(reply: ["rateLimits": ["planType": "plus"]]) == nil)
        #expect(CodexUsageSnapshot(reply: ["rateLimitsByLimitId": ["codex": [
            "primary": ["windowDurationMins": 0, "usedPercent": 5],
            "secondary": ["windowDurationMins": 60, "usedPercent": 101]
        ]]]) == nil)
    }

    @Test func preservesExactSpendUnitsAndUnlimitedCaps() throws {
        let usd: ChatObject = ["unit": "usd", "used": "12.1234567890123456789", "limit": "unlimited",
                               "remainingPercent": 100, "resetsAt": 1_893_456_000]
        let snapshot = try #require(CodexUsageSnapshot(reply: ["rateLimits": ["individualLimit": usd]]))
        #expect(snapshot.limits.isEmpty)
        let dollars = try #require(snapshot.spend)
        #expect(dollars.unit == .usd)
        #expect(dollars.used == Decimal(string: "12.1234567890123456789", locale: Locale(identifier: "en_US_POSIX")))
        #expect(dollars.limit == nil)
        #expect(dollars.resetsAt == Date(timeIntervalSince1970: 1_893_456_000))

        var meter: ChatObject = ["used": "25.75", "limit": "50"]
        for unit in [nil, "credit"] {
            meter["unit"] = unit
            let reply: ChatObject = ["rateLimitsByLimitId": ["codex": ["individualLimit": meter]]]
            let credits = try #require(CodexUsageSnapshot(reply: reply)?.spend)
            #expect(credits.unit == .credit)
            #expect(credits.used == 25.75)
            #expect(credits.limit == 50)
        }
    }

    @Test func malformedSpendNeverBecomesMoneyOrObscuresValidWindows() {
        let invalid: [ChatObject] = [
            ["unit": "other", "used": "2", "limit": "10"],
            ["unit": NSNull(), "used": "2", "limit": "10"],
            ["unit": "usd", "used": 2, "limit": "10"],
            ["unit": "usd", "used": "2.50 USD", "limit": "10"],
            ["unit": "usd", "used": "-1", "limit": "unlimited"],
            ["unit": "usd", "used": "5", "limit": "unknown"],
            ["unit": "usd", "used": "5"]
        ]
        for meter in invalid {
            var bucket: ChatObject = ["individualLimit": meter]
            #expect(CodexUsageSnapshot(reply: ["rateLimits": bucket]) == nil)
            bucket["primary"] = ["windowDurationMins": 60, "usedPercent": 10]
            let partial = CodexUsageSnapshot(reply: ["rateLimits": bucket])
            #expect(partial?.spend == nil)
            #expect(partial?.limits.count == 1)
        }
    }
}
