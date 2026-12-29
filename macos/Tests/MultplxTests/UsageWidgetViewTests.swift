import SwiftUI
import Testing
@testable import Multplx

enum UsageWidgetFixture: Sendable {
    case device, mixed, reference, missing
    var importsCursor: Bool { self == .mixed || self == .reference }
}

private actor UsageWidgetPeer: NativeHostTransport {
    let fixture: UsageWidgetFixture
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

    init(count: Int, fixture: UsageWidgetFixture = .device) {
        self.count = count
        self.fixture = fixture
    }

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
                // A reviewed mock refresh must return a newer reading even
                // if the initial snapshot and receipt share a clock second.
                let age = stale.contains(name) ? 65 : limitReads.contains(name) ? 0 : 2
                let stamp = (now - age) * 1000
                var usage: [String: Any] = ["observed_at_ms": stamp, "allowed": true,
                    "primary": [38, 62, 14][index], "primary_minutes": [300, 10080, 43200][index],
                    "primary_reset_at": now + 7200]
                if fixture == .reference {
                    usage["primary"] = [10, 50, 7][index]
                } else if name == "codex" {
                    if fixture == .device {
                        usage["details"] = ["daily_tokens": [[now / 86400, 462_000]], "daily_tokens_observed_at_ms": stamp]
                    } else {
                        usage["primary"] = fixture.importsCursor ? 10 : 0
                    }
                } else if fixture != .device {
                    usage = ["observed_at_ms": stamp, "allowed": true]
                    if name == "claude" {
                        if fixture.importsCursor { usage["details"] = ["remaining": "85.00", "currency": "USD"] }
                        else { usage["details"] = ["remaining_percent": 68] }
                    }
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
        let importing = action["cursor_csv"] as? String == "/fixture/cursor.csv"
        let days = importing ? 90 : 30
        #expect(action["days"] as? Int == days)
        if kind == "usage" { #expect(fixture.importsCursor) }
        else {
            #expect(["usage_summary", "device_usage"].contains(kind))
            reads.append(kind)
        }
        if paused {
            started.continuation.yield(())
            for await _ in resume.stream { break }
        }
        let device = kind == "device_usage"
        let providers = names.enumerated().compactMap { index, name -> [String: Any]? in
            if importing && name != "cursor" { return nil }
            let mixed = fixture.importsCursor
            let input = (mixed ? [100_000, 10_000, 150_000] : [124_000, 342_000, 82_000])[index]
            let output = (mixed ? [5_000, 500, 10_000] : [18_300, 42_800, 5_640])[index]
            let amount = (mixed ? [1.46 / 3, 0.03, 0.48] : [1.72, 1.67, 0.42])[index]
            let missing = fixture == .missing && name != "codex"
            let ages = missing ? [] : (mixed && name == "claude" ? [0] : [0, 4, 17])
            let rows = ages.map { age -> [String: Any] in
                let date = Date(timeIntervalSince1970: Double(now - age * 86_400))
                var row: [String: Any] = [
                    "date": date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()),
                    "has_tokens": true, "input_tokens": input - 1000, "output_tokens": output,
                    "cache_read_tokens": 1000, "cache_write_tokens": 0, "tools": 0,
                    "total_tokens": input + output, "unpriced_tokens": fixture == .missing ? input + output : 0
                ]
                if fixture != .missing { row["estimated_usd"] = amount }
                return row
            }
            let status = missing ? "unavailable" : mixed && name == "claude" ? "partial" : "available"
            let source = device && (!mixed || name == "codex") ? "device" : "local"
            return ["id": name, "source": "fixture", "scope": source, "status": status,
                    "has_tokens": !missing, "has_tools": false, "note": "", "limits": [], "daily": rows,
                    "pending_receipts": device && unmatched && name == "codex",
                    "workspace_daily": unmatched && name == "codex" ? [] : rows]
        }
        let value: [String: Any] = ["generated_at": now, "days": days, "providers": providers]
        return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id, "value": value])
    }
}

@MainActor private struct HostedUsageCard: View {
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    let area: TaskTileArea
    let size: CGSize
    let expanded: Bool
    @State private var item = WidgetBoardEntry(WidgetItem(.usage))

    var body: some View {
        let placement = TaskTilePlacement(inset: 12, bottom: 12, width: size.width, height: item.collapsed ? 36 : size.height)
        let slot = MixedWidgetPlan.Slot(item: item, placement: placement)
        WidgetFrame(slot: slot, area: area, workspace: workspace, update: { changed, _ in item = changed },
                    manipulation: .constant(nil), expanded: expanded, toggleExpansion: {}) { available in
            UsageWidget(context: WidgetContext(workspace: workspace, snapshot: snapshot, size: available,
                                               collapsed: item.collapsed, stale: false, expanded: expanded))
        }
    }
}

@MainActor @Suite(.serialized) struct UsageWidgetViewTests {
    static func window(count: Int, size: CGSize, dark: Bool, fixture: UsageWidgetFixture = .device,
                       expanded: Bool = false) async throws -> HostedView<AnyView> {
        let peer = UsageWidgetPeer(count: count, fixture: fixture)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let workspace = Workspace(demo: false, host: host)
        if fixture.importsCursor {
            let scope = try #require(UsageCache.Scope(host: host, home: host.home))
            _ = try await workspace.usageCache.load(host: host, scope: scope, period: 30)
            try await workspace.usageCache.importCursor(URL(filePath: "/fixture/cursor.csv"), host: host, scope: scope)
        }
        let snapshot = try #require(workspace.store.snapshot)
        let area = TaskTileArea(overlay: CGSize(width: size.width + 24, height: size.height + 24))
        let frame = HostedUsageCard(workspace: workspace, snapshot: snapshot, area: area, size: size, expanded: expanded)
        .frame(width: area.size.width, height: area.size.height)
        .background(AstraStyle.base)
        .environment(\.scenePhase, .active)
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.accessibilityEnabled, true)
        let view = HostedView(AnyView(frame), width: area.size.width, height: area.size.height)
        view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        do {
            let expected = fixture.importsCursor ? "10% used" : fixture == .missing ? "0% used" : "38% used"
            try await view.wait(for: "device totals and provider limits") {
                view.widgetElements(scanVisibleContent: true).contains {
                    $0.id == "widget-usage-codex" && $0.value.contains("Device usage") && $0.value.contains(expected)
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
            #expect(!elements.contains { $0.label == "About usage" })
            var previous: CGRect?
            for period in UsageWidgetPeriod.allCases {
                let button = try #require(elements.first { $0.id == "widget-usage-period-\(period.id)" })
                let frame = try #require(button.frame)
                #expect((36...48).contains(frame.width), "Short period button at \(size.width) pt")
                #expect(button.label == period.label)
                #expect(button.isEnabled)
                if let previous { #expect(previous.maxX <= frame.minX + 1) }
                previous = frame
            }
            let right = try #require(previous?.maxX)
            for provider in ChatHarness.allCases {
                let row = try #require(elements.first { $0.id == "widget-usage-" + provider.rawValue })
                #expect(row.value.contains("output tokens"))
                let frame = try #require(row.frame)
                #expect(abs(right - frame.maxX) <= 5)
            }
        }
    }

    @Test func allGaugesAndMixedReadingsFitBetweenTheControlsAndBottomEdge() async throws {
        for fixture in [UsageWidgetFixture.device, .mixed, .reference] {
            for size in [CGSize(width: 192, height: 204), CGSize(width: 222, height: 186),
                         CGSize(width: 272, height: 204)] {
                let view = try await Self.window(count: 3, size: size, dark: true, fixture: fixture)
                defer { view.close() }
                let elements = view.widgetElements(scanVisibleContent: true)
                let control = try #require(elements.first { $0.id == "widget-usage-period-30" }?.frame)
                let placement = TaskTilePlacement(width: size.width, height: size.height)
                let visible = WidgetFrameMetrics(placement, collapsed: false).available
                var bottom = control.minY
                for provider in ChatHarness.allCases {
                    let row = try #require(elements.first { $0.id == "widget-usage-" + provider.rawValue })
                    let frame = try #require(row.frame)
                    #expect(frame.maxY <= bottom)
                    #expect(!row.label.contains("*"))
                    #expect(frame.height >= 24)
                    #expect(row.value.contains("% used") == (fixture != .mixed || provider == .codex))
                    bottom = frame.minY
                }
                #expect(control.maxY - bottom <= visible.height, "Provider content at \(size.width) pt")
            }
        }
    }

    @Test func sourceDetailsStayAccessibleAfterChangingPeriodsAndFolding() async throws {
        let view = try await Self.window(count: 3, size: CGSize(width: 272, height: 204), dark: true, fixture: .mixed)
        defer { view.close() }
        func elements() -> [HostedWidgetElement] { view.widgetElements(scanVisibleContent: true) }
        try #require(elements().first { $0.id == "widget-usage-period-30" }).press()
        try await view.wait(for: "30 day source readings") {
            elements().contains { $0.id == "widget-usage-codex" && $0.value.contains(300_000.formatted()) }
        }
        let readings = elements()
        for (name, source) in [("codex", "Device usage"), ("claude", "Workspace"), ("cursor", "Imported")] {
            let row = try #require(readings.first { $0.id == "widget-usage-" + name })
            #expect(row.value.contains(source))
            #expect(row.value.contains("UTC"))
            #expect(!row.label.contains(source))
            #expect(!row.label.contains("*"))
            #expect(!row.value.contains("private-"))
        }
        try #require(readings.first { $0.label == "Collapse Usage" }).press()
        try await view.wait(for: "folded readings") { elements().contains { $0.id == "widget-usage-folded" } }
        let folded = try #require(elements().first { $0.id == "widget-usage-folded" })
        #expect(folded.value.contains(300_000.formatted()))
        #expect(folded.value.contains("Partial history"))
        #expect(folded.value.contains("Imported"))
    }

    @Test func missingPricesAndLimitsRemainDistinctFromMeasuredZero() async throws {
        let view = try await Self.window(count: 3, size: CGSize(width: 410, height: 420), dark: false,
                                         fixture: .missing, expanded: true)
        defer { view.close() }
        let rows = view.widgetElements(scanVisibleContent: true)
        let codex = try #require(rows.first { $0.id == "widget-usage-codex" })
        #expect(codex.value.contains("0% used"))
        #expect(codex.value.contains("tokens without prices"))
        let claude = try #require(rows.first { $0.id == "widget-usage-claude" })
        #expect(claude.value.contains("32% used, 68% remaining"))
        let cursor = try #require(rows.first { $0.id == "widget-usage-cursor" })
        #expect(cursor.value.contains("No token data"))
        #expect(!cursor.value.contains("% used"))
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
