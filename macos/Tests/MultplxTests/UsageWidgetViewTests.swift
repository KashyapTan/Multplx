import SwiftUI
import Testing
@testable import Multplx

private actor UsageWidgetPeer: NativeHostTransport {
    let count: Int
    private(set) var reads = [String]()
    private let started = AsyncStream.makeStream(of: Void.self)
    private let resume = AsyncStream.makeStream(of: Void.self)
    private var paused = false
    private var binding = "private"
    private var unmatched = false
    func delayReceipt() { unmatched = true }
    private var stale = Set<String>()
    private(set) var limitReads = [String]()

    func expireBoth() { stale = ["codex", "claude"] }

    func pause() { paused = true }
    func waitUntilReading() async { for await _ in started.stream { return } }
    func release() { paused = false; resume.continuation.yield(()) }
    func changeAccount() { binding = "another" }

    init(count: Int) { self.count = count }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let data = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let now = Int(Date.now.timeIntervalSince1970)
        let names = ["codex", "claude", "cursor"].prefix(count)
        let target: [String: Any] = ["home_id": "home", "owner_id": "owner", "epoch": 1,
            "task_id": "main", "conversation_id": "main", "execution_id": "execution",
            "attempt_id": "first", "generation": 1, "revision": 2]
        let op = try #require(data["op"] as? String)
        if op == "hello" || op == "snapshot" {
            let providers = names.enumerated().map { index, name -> [String: Any] in
                let stamp = (now - (stale.contains(name) ? 65 : 0)) * 1000
                var usage: [String: Any] = ["observed_at_ms": stamp, "allowed": true,
                    "primary": [38, 62, 14][index], "primary_minutes": [300, 10080, 43200][index],
                    "primary_reset_at": now + 7200]
                if name == "codex" {
                    usage["details"] = ["daily_tokens": [[now / 86400, 462_000]], "daily_tokens_observed_at_ms": stamp]
                }
                return ["id": name, "state": "connected", "account": "\(binding)-\(name)", "version": "1",
                        "models": ["verified"], "auth_source": "cli", "supports_cli_login": true,
                        "requires_plan_consent": name == "cursor", "plan_approved": true, "usage": usage]
            }
            let snapshot: [String: Any] = [
                "home_id": "home", "owner_id": "owner", "cursor": 1, "observed_at_ms": now * 1000,
                "service": "foreground", "read_only": false, "usage_revision": 1,
                "agents": [["target": target, "name": "Empty chat", "state": "idle", "provider": "codex", "role": "orchestrator"]],
                "providers": providers
            ]
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "id": id, "snapshot": snapshot])
        }
        if op == "refresh_usage" {
            let name = try #require(data["provider"] as? String)
            #expect(data["account"] as? String == "\(binding)-\(name)")
            limitReads.append(name)
            stale.remove(name)
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "receipt", "id": id, "cursor": 1, "status": "saved", "message": "Saved"
            ])
        }
        let action = try #require(data["action"] as? [String: Any])
        let kind = try #require(action["kind"] as? String)
        #expect(op == "settings")
        #expect((data["target"] as? NSDictionary)?.isEqual(to: target) == true)
        #expect(action["days"] as? Int == 30)
        #expect(["usage_summary", "device_usage"].contains(kind))
        reads.append(kind)
        if paused {
            started.continuation.yield(())
            for await _ in resume.stream { break }
        }
        let device = kind == "device_usage"
        let providers = names.enumerated().map { index, name -> [String: Any] in
            let input = [124_000, 342_000, 82_000][index]
            let output = [18_300, 42_800, 5_640][index]
            let amount = [1.72, 1.67, 0.42][index]
            let rows = [0, 4, 17].map { age -> [String: Any] in
                let date = Date(timeIntervalSince1970: Double(now - age * 86_400))
                return ["date": date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()),
                        "has_tokens": true, "input_tokens": input - 1000, "output_tokens": output,
                        "cache_read_tokens": 1000, "cache_write_tokens": 0, "tools": 0,
                        "total_tokens": input + output, "unpriced_tokens": 0, "estimated_usd": amount]
            }
            return ["id": name, "source": "fixture", "scope": device ? "device" : "local", "status": "available",
                    "has_tokens": true, "has_tools": false, "note": "", "limits": [], "daily": rows,
                    "pending_receipts": device && unmatched && name == "codex",
                    "workspace_daily": unmatched && name == "codex" ? [] : rows]
        }
        let value: [String: Any] = ["generated_at": now, "days": 30, "providers": providers]
        return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id, "value": value])
    }
}

@MainActor @Suite(.serialized) struct UsageWidgetViewTests {
    static func window(count: Int, size: CGSize, dark: Bool) async throws -> HostedView<AnyView> {
        let peer = UsageWidgetPeer(count: count)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let workspace = Workspace(demo: false, host: host)
        let snapshot = try #require(workspace.store.snapshot)
        let area = TaskTileArea(overlay: CGSize(width: size.width + 24, height: size.height + 24))
        let placement = TaskTilePlacement(inset: 12, bottom: 12, width: size.width, height: size.height)
        let slot = WidgetBoardPlan.Slot(item: WidgetItem(.usage), placement: placement)
        let frame = WidgetFrame(slot: slot, area: area, workspace: workspace, update: { _, _ in },
                                resizing: .constant(nil), toggleExpansion: {}) { available in
            UsageWidget(context: WidgetContext(workspace: workspace, snapshot: snapshot, size: available,
                                               collapsed: false, stale: false))
        }
        .frame(width: area.size.width, height: area.size.height)
        .background(AstraStyle.base)
        .environment(\.scenePhase, .active)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.accessibilityEnabled, true)
        let view = HostedView(AnyView(frame), width: area.size.width, height: area.size.height)
        view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        do {
            try await view.wait(for: "device totals") {
                view.widgetElements(scanVisibleContent: true).contains {
                    $0.id == "widget-usage-codex" && $0.value.contains("Device usage")
                }
            }
        } catch {
            view.close()
            throw error
        }
        #expect(await peer.reads.sorted() == ["device_usage", "usage_summary"])
        return view
    }

    @Test func scanSurvivesSubscriberCancellationAndSharesOneDeadline() async throws {
        let peer = UsageWidgetPeer(count: 1)
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageWidgetCache()
        await peer.pause()
        let abandoned = Task { try await cache.historical(scope, host: host) }
        await peer.waitUntilReading()
        abandoned.cancel()
        let joined = Task { try await cache.historical(scope, host: host) }
        await peer.release()
        _ = await abandoned.result
        let first = try await joined.value
        let again = try await cache.historical(scope, host: host)
        #expect(first.deadline == again.deadline)
        #expect(await peer.reads == ["device_usage"])
        await peer.changeAccount()
        await host.refresh()
        await #expect(throws: NativeHostError.self) { try await cache.historical(scope, host: host) }
        let next = try #require(UsageCache.Scope(host: host, home: host.home))
        _ = try await cache.historical(next, host: host)
        #expect(await peer.reads == ["device_usage", "device_usage"])
    }

    @Test func onlyNewUnmatchedReceiptsCanAdvanceTheSharedDeviceDeadline() async throws {
        let peer = UsageWidgetPeer(count: 2)
        await peer.delayReceipt()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageWidgetCache()
        let first = try await cache.historical(scope, host: host)
        let summary = try await UsageWidgetHistory.load(host: host, scope: scope)
        let history = try UsageWidgetHistory(report: summary, day: scope.utcDay, backfill: first.report)
        let key = history.pending
        #expect(Set(key.keys) == ["codex"])
        #expect(first.nextRead(for: [:]) == first.deadline)
        #expect(first.nextRead(for: ["claude": []]) == first.deadline)
        #expect(first.nextRead(for: key) == first.earliestJoin)
        for _ in 0..<20 {
            let reused = try await cache.historical(scope, host: host, receipts: key)
            #expect(reused.deadline == first.deadline)
        }
        #expect(await peer.reads == ["device_usage", "usage_summary"])
        let wake = first.earliestJoin
        async let one = cache.historical(scope, host: host, receipts: key, asOf: wake)
        async let two = cache.historical(scope, host: host, receipts: key, asOf: wake)
        let (second, shared) = try await (one, two)
        #expect(second.deadline == shared.deadline)
        #expect(second.nextRead(for: key) == second.deadline)
        #expect(second.attempts == 1)
        #expect(await peer.reads == ["device_usage", "usage_summary", "device_usage"])
        typealias Scan = UsageWidgetCache.Scan
        #expect(Scan.interval(elapsed: .seconds(5), incomplete: false, attempts: 0) == .seconds(100))
        #expect(Scan.interval(elapsed: .zero, incomplete: true, attempts: 0) == .seconds(120))
        #expect(Scan.interval(elapsed: .zero, incomplete: false, attempts: 6) == .seconds(600))
    }

    @Test func changingAccountsFencesAnInFlightDeviceScan() async throws {
        let peer = UsageWidgetPeer(count: 1)
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageWidgetCache()
        await peer.pause()
        let request = Task { try await cache.historical(scope, host: host) }
        await peer.waitUntilReading()
        await peer.changeAccount()
        await host.refresh()
        await peer.release()
        await #expect(throws: NativeHostError.self) { try await request.value }
        #expect(await peer.reads == ["device_usage"])
    }

    @Test func concurrentLimitExpirationsWaitForTheActiveRequest() async throws {
        let peer = UsageWidgetPeer(count: 2)
        await peer.expireBoth()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let connections = ProviderConnections()
        connections.bind(host: host)
        let scope = try #require(UsageCache.Scope(host: host, home: host.home))
        let cache = UsageWidgetCache()

        var refresh = UsageWidgetRefresh()
        let first = refresh.request
        let started = refresh.start(busy: false)
        #expect(started)
        let deadline = Date.now.addingTimeInterval(-1)
        refresh.wake(at: deadline)
        refresh.wake(at: deadline)
        #expect(refresh.request == first)
        await cache.refreshMissing([.codex], identity: scope.identity, connections: connections, host: host)
        refresh.finish()
        #expect(refresh.request == deadline)
        let deferred = refresh.start(busy: true)
        #expect(!deferred)
        refresh.available()
        let next = refresh.request
        #expect(next > deadline)
        let resumed = refresh.start(busy: false)
        #expect(resumed)
        await cache.refreshMissing([.codex, .claude], identity: scope.identity, connections: connections, host: host)
        refresh.finish()
        refresh.wake(at: deadline)
        refresh.available()
        #expect(refresh.request == next)
        #expect(await peer.limitReads == ["codex", "claude"])
        #expect(connections.usageMessage(.codex) == nil)
        #expect(connections.usageMessage(.claude) == nil)
    }

    @Test func automaticQuotaChecksAreBoundedAndRespectFailures() async throws {
        for denied in [false, true] {
            let fixture = UsageFixture(verified: true)
            let host = await fixture.store()
            if denied { await fixture.failQuota() }
            let connections = ProviderConnections()
            connections.bind(host: host)
            let scope = try #require(UsageCache.Scope(host: host, home: host.home))
            let cache = UsageWidgetCache()
            for _ in 0..<2 {
                await cache.refreshMissing([.codex], identity: scope.identity, connections: connections, host: host)
            }
            #expect(await fixture.checks == 1)
            #expect((connections.usageMessage(.codex) != nil) == denied)
            #expect(await fixture.queries.isEmpty)
        }
    }

    @Test func periodControlsLeaveRoomForAllThreeLabelsAndProviders() async throws {
        for size in [CGSize(width: 192, height: 204), CGSize(width: 222, height: 186),
                     CGSize(width: 272, height: 204), CGSize(width: 410, height: 420)] {
            let view = try await Self.window(count: 3, size: size, dark: false)
            defer { view.close() }
            let elements = view.widgetElements(scanVisibleContent: true)
            var previous: CGRect?
            for period in UsageWidgetPeriod.allCases {
                let button = try #require(elements.first { $0.id == "widget-usage-period-\(period.id)" })
                let frame = try #require(button.frame)
                // The full “30 days” title needs more room than “30D”.
                let minimum: CGFloat = size.width == 410 ? 52 : 23
                #expect(frame.width >= minimum, "Period button at \(size.width) pt")
                #expect(button.label == period.label)
                #expect(button.isEnabled)
                if let previous { #expect(previous.maxX <= frame.minX + 1) }
                previous = frame
            }
            for provider in ChatHarness.allCases {
                let row = try #require(elements.first { $0.id == "widget-usage-" + provider.rawValue })
                #expect(row.value.contains("output tokens"))
            }
        }
    }

    @Test func showsAllProvidersWithoutAPromptAndSwitchesPeriods() async throws {
        let view = try await Self.window(count: 3, size: CGSize(width: 380, height: 460), dark: false)
        defer { view.close() }
        func elements() -> [HostedWidgetElement] { view.widgetElements(scanVisibleContent: true) }
        let initial = elements()
        for provider in ChatHarness.allCases {
            let row = try #require(initial.first { $0.id == "widget-usage-" + provider.rawValue })
            #expect(row.value.contains("input tokens") && row.value.contains("output tokens"))
            #expect(row.value.contains("Est. API cost"))
            #expect(!row.value.contains("private-"))
        }
        #expect(!initial.contains { $0.role == .menuButton })
        let codex = try #require(initial.first { $0.id == "widget-usage-codex" })
        #expect(codex.value.contains(124_000.formatted()))
        #expect(codex.value.contains(462_000.formatted()))
        for (days, input) in [(7, 248_000), (30, 372_000), (1, 124_000)] {
            try #require(elements().first { $0.id == "widget-usage-period-\(days)" }).press()
            try await view.wait(for: "selected \(days) day window") {
                elements().contains { $0.id == "widget-usage-codex" && $0.value.contains(input.formatted()) &&
                    $0.value.contains("38% used") }
            }
        }
        try #require(elements().first { $0.id == "widget-usage-codex" }).press()
        try await view.wait(for: "provider disclosure") {
            elements().contains { $0.label == "Refresh Codex limits" && $0.isEnabled }
        }
    }
}
