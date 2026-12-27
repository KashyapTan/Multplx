import Foundation
import Observation

/// Aggregates only what the runtime observed. Missing days and unpriced activity
/// stay distinct from recorded zeroes, including when providers are combined.
struct UsageReport: Decodable, Sendable {
    struct Provider: Decodable, Identifiable, Sendable {
        let id: String
        let source: String
        let status: String
        let scope: String?
        let readIncomplete: Bool?
        let note: String
        let plan: String?
        let limits: [Limit]
        let hasTokens: Bool
        let hasTools: Bool
        let daily: [Day]
        let workspaceDaily: [Day]?
        let pendingReceipts: Bool?
        enum CodingKeys: String, CodingKey {
            case id, source, status, scope, note, plan, limits, daily
            case workspaceDaily = "workspace_daily", pendingReceipts = "pending_receipts"
            case hasTokens = "has_tokens", hasTools = "has_tools", readIncomplete = "read_incomplete"
        }

        var name: String { ChatHarness(rawValue: id)?.settingsName ?? id }
    }

    struct Limit: Decodable, Sendable {
        let windowMinutes: Int
        let usedPercent: Double
        private let resetSeconds: Int64?
        private let observedSeconds: Int64
        var resetsAt: Date? { resetSeconds.map { Date(timeIntervalSince1970: Double($0)) } }
        var observedAt: Date { Date(timeIntervalSince1970: Double(observedSeconds)) }

        enum CodingKeys: String, CodingKey {
            case windowMinutes = "window_minutes", usedPercent = "used_percent"
            case resetSeconds = "resets_at", observedSeconds = "observed_at"
        }

        var window: String {
            if windowMinutes.isMultiple(of: 1_440) { return "\(windowMinutes / 1_440)-day" }
            if windowMinutes.isMultiple(of: 60) { return "\(windowMinutes / 60)-hour" }
            return "\(windowMinutes)-minute"
        }
    }

    struct Day: Decodable, Sendable, Equatable {
        let date: String
        let hasTokens: Bool?
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheWriteTokens: Int
        let totalTokens: Int
        let unpricedTokens: Int
        let estimatedUsd: Double?
        let reportedUsd: Double?
        let tools: Int

        enum CodingKeys: String, CodingKey {
            case date, tools
            case hasTokens = "has_tokens"
            case inputTokens = "input_tokens", outputTokens = "output_tokens"
            case cacheReadTokens = "cache_read_tokens", cacheWriteTokens = "cache_write_tokens"
            case totalTokens = "total_tokens", unpricedTokens = "unpriced_tokens"
            case estimatedUsd = "estimated_usd", reportedUsd = "reported_usd"
        }

        // Leave headroom for the sum across all sources in a bounded host frame.
        var valid: Bool {
            [inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, totalTokens, unpricedTokens, tools]
                .allSatisfy { (0...Int.max / 10_000).contains($0) }
                && (hasTokens != false || totalTokens == 0)
                && totalTokens == inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens
                && unpricedTokens <= totalTokens
                && [estimatedUsd, reportedUsd].compactMap { $0 }.allSatisfy { (0...1e15).contains($0) }
        }
    }

    enum CodingKeys: String, CodingKey {
        case generatedSeconds = "generated_at", days, providers
    }

    private let generatedSeconds: Int64
    var generatedAt: Date { Date(timeIntervalSince1970: Double(generatedSeconds)) }
    let days: Int
    let providers: [Provider]

    func validate(days requested: Int) throws {
        let invalid = WorkspaceFailure("The usage report was incomplete or invalid. Refresh to try again.")
        guard days == requested, (1...365).contains(days),
              (0...253_402_300_799).contains(generatedSeconds) else { throw invalid }
        let iso = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
        let validDays = Set((0..<days).map {
            generatedAt.addingTimeInterval(-Double($0) * 86_400).formatted(iso)
        })
        guard Set(providers.map(\.id)).count == providers.count,
              providers.allSatisfy({ provider in
                  let baseline = provider.workspaceDaily ?? []
                  return ["codex", "claude", "cursor"].contains(provider.id)
                      && baseline.count <= days
                      && Set(baseline.map(\.date)).count == baseline.count
                      && baseline.allSatisfy { $0.valid && validDays.contains($0.date) }
                      && provider.daily.count <= days
                      && Set(provider.daily.map(\.date)).count == provider.daily.count
                      && (provider.hasTokens || provider.daily.allSatisfy { $0.totalTokens == 0 && $0.hasTokens != true })
                      && provider.daily.allSatisfy { $0.valid && validDays.contains($0.date) }
                      && provider.limits.allSatisfy { $0.windowMinutes > 0 && (0...100).contains($0.usedPercent) }
              }) else {
            throw invalid
        }
    }

    func series(providerID: String?, period: Int, cursor: Provider? = nil) -> UsageSeries {
        let sources = providers.map { $0.id == "cursor" ? (cursor ?? $0) : $0 }
            .filter { providerID == nil || $0.id == providerID }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let today = calendar.startOfDay(for: generatedAt)
        let iso = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
        let count = max(1, min(period, days))
        var points = (0..<count).map { index in
            UsagePoint(index: index, date: today.addingTimeInterval(Double(index + 1 - count) * 86_400))
        }
        let indices = Dictionary(uniqueKeysWithValues: points.map { ($0.date.formatted(iso), $0.index) })
        var totals = UsageAmounts()
        if sources.contains(where: { $0.readIncomplete == true }) {
            totals.markIncomplete()
            for i in points.indices { points[i].amounts.markIncomplete() }
        }
        for source in sources {
            for day in source.daily {
                guard let i = indices[day.date] else { continue }
                totals.add(day, source: source)
                points[i].amounts.add(day, source: source)
            }
        }
        return UsageSeries(sources: sources, points: points, totals: totals)
    }
}

struct UsageSeries {
    let sources: [UsageReport.Provider]
    let points: [UsagePoint]
    let totals: UsageAmounts

    private var incompleteReads: [String] {
        sources.filter { $0.readIncomplete == true }.map(\.name)
    }

    var coverage: String? {
        let missing = sources.filter { $0.readIncomplete != true && totals.byProvider[$0.id] == nil }.map(\.name)
        var notes = [String]()
        if !incompleteReads.isEmpty {
            notes.append("Couldn’t read all activity for " + incompleteReads.joined(separator: ", ") + ". Refresh local usage.")
        }
        if sources.contains(where: { $0.status == "partial" && $0.readIncomplete != true }) {
            notes.append("Partial token history")
        }
        if totals.tokens != nil, !missing.isEmpty { notes.append("No tokens recorded for " + missing.joined(separator: ", ")) }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }

    var emptyMessage: String? {
        guard totals.tokens == nil else { return nil }
        if !incompleteReads.isEmpty { return "Token history unavailable." }
        if totals.tools != nil { return "Tool activity recorded. Token counts unavailable." }
        if coverage != nil { return "Token history unavailable." }
        return "No activity recorded in the last \(points.count) days."
    }

    func dayWithoutTokens(_ point: UsagePoint) -> String {
        if point.amounts.tools != nil { return "Token counts unavailable" }
        return incompleteReads.isEmpty ? "No recorded activity" : "Activity unavailable"
    }
}

struct UsagePoint: Identifiable {
    let index: Int
    let date: Date
    var amounts = UsageAmounts()

    var id: Date { date }
    var label: String {
        date.formatted(Date.FormatStyle(calendar: Calendar(identifier: .gregorian), timeZone: .gmt).month(.abbreviated).day())
    }
}

struct UsageAmounts {
    private(set) var byProvider: [String: Int] = [:]
    private(set) var tokens: Int?
    private(set) var tools: Int?
    private(set) var reported: Double?
    private(set) var estimate: Double?
    private(set) var missingPrice = false
    private(set) var input = 0
    private(set) var output = 0
    private(set) var cacheRead = 0
    private(set) var cacheWrite = 0
    private(set) var unpriced = 0

    mutating func markIncomplete() { missingPrice = true }

    mutating func add(_ day: UsageReport.Day, source: UsageReport.Provider) {
        // Legacy reports only have a provider-level flag. New reports
        // distinguish a measured zero from a day that only records tools.
        if source.hasTokens && (day.hasTokens ?? (day.totalTokens > 0 || day.tools == 0)) {
            byProvider[source.id, default: 0] += day.totalTokens
            tokens = (tokens ?? 0) + day.totalTokens
            input += day.inputTokens
            output += day.outputTokens
            cacheRead += day.cacheReadTokens
            cacheWrite += day.cacheWriteTokens
            unpriced += day.unpricedTokens
            if let value = day.estimatedUsd { estimate = (estimate ?? 0) + value }
        }
        if source.hasTools { tools = (tools ?? 0) + day.tools }
        if let value = day.reportedUsd { reported = (reported ?? 0) + value }
        if day.totalTokens > 0 && (source.status == "partial" || day.reportedUsd == nil
                                 || day.unpricedTokens > 0 || day.estimatedUsd != nil) {
            missingPrice = true
        }
    }

    // The Settings chart reports actual USD only. The widget presents the
    // model-based API estimate separately, never as a subscription charge.
    var reportedCost: String? {
        guard let reported else { return nil }
        return (missingPrice ? "Partial reported cost" : "Reported cost") + " · " + Self.usd(reported) + " USD"
    }

    static func usd(_ value: Double) -> String {
        if value > 0 && value < 0.01 { return "<$0.01" }
        return value.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }
}

/// Keep the snapshot in memory across Settings visits. A wider query can
/// answer shorter periods. Only aggregates survive an explicit CSV import.
@MainActor @Observable final class UsageCache {
    struct Scope: Hashable {
        let home: URL
        let target: NativeTarget
        let accounts: [[String?]]
        let utcDay: Int

        struct Identity: Hashable {
            let home: URL
            let homeID, owner: String
            let epoch: UInt64
            let accounts: [[String?]]
            let utcDay: Int
        }

        var identity: Identity {
            Identity(home: home, homeID: target.homeID, owner: target.ownerID, epoch: target.epoch, accounts: accounts, utcDay: utcDay)
        }

        // A new turn invalidates a pending read, but cannot invalidate an
        // already imported daily aggregate for the same connected account.
        func sharesImport(with previous: Scope?) -> Bool {
            guard let previous else { return false }
            return identity == previous.identity
        }

        @MainActor init?(host: NativeHostStore, home: URL?) {
            guard host.isReady else { return nil }
            self.init(displaying: host, home: home)
        }

        @MainActor init?(displaying host: NativeHostStore, home: URL?) {
            guard home?.path == host.home.path, host.hasLiveSnapshot, let snapshot = host.snapshot,
                  let main = snapshot.main, !main.archived else { return nil }
            self.home = host.home
            target = main.target
            accounts = snapshot.providers.sorted { $0.id < $1.id }.map {
                [$0.id, $0.state, $0.account, $0.authSource, $0.version, $0.connectID, $0.cliProfile.map(String.init)]
            }
            utcDay = Int(Date.now.timeIntervalSince1970 / 86_400)
        }
    }

    private struct Query: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind = "usage"
            let days: Int
            let cursorCSV: String?
        }
        let target: NativeTarget
        let action: Action
    }

    private struct Reply: Decodable, Sendable {
        let type: String
        let value: UsageReport
    }

    let widget = UsageWidgetCache()
    private var scope: Scope?
    private(set) var cached: (report: UsageReport, fetched: ContinuousClock.Instant)?
    private(set) var imported: UsageReport?

    func clear() { cached = nil }
    func clearImport() { imported = nil }
    func imported(for current: Scope) -> UsageReport? {
        current.sharesImport(with: scope) ? imported : nil
    }

    private func read(_ days: Int, host: NativeHostStore, scope expected: Scope, csv: URL? = nil) async throws -> UsageReport {
        guard expected == Scope(host: host, home: expected.home), (1...365).contains(days) else {
            throw NativeHostError.stale
        }
        let action = Query.Action(days: days, cursorCSV: csv?.path)
        let reply: Reply = try await host.request("settings", Query(target: expected.target, action: action))
        try Task.checkCancellation()
        guard expected == scope, expected == Scope(host: host, home: expected.home) else { throw NativeHostError.stale }
        guard reply.type == "settings" else { throw NativeHostError.invalidFrame }
        try reply.value.validate(days: days)
        return reply.value
    }

    func load(host: NativeHostStore, scope current: Scope, period: Int) async throws -> UsageReport {
        guard current == Scope(host: host, home: current.home) else { throw NativeHostError.stale }
        if current != scope {
            clear()
            if !current.sharesImport(with: scope) { clearImport() }
            scope = current
        }
        let days = max(30, period)
        if let cached, cached.report.days >= days, cached.fetched.duration(to: .now) < .seconds(300) {
            return cached.report
        }
        let report = try await read(days, host: host, scope: current)
        cached = (report, .now)
        return report
    }

    func importCursor(_ csv: URL, host: NativeHostStore, scope current: Scope) async throws {
        guard current == scope, csv.isFileURL, csv.path.hasPrefix("/") else {
            throw WorkspaceFailure("Refresh usage before importing a local file.")
        }
        let report = try await read(90, host: host, scope: current, csv: csv)
        guard report.providers.count == 1, let cursor = report.providers.first,
              cursor.id == "cursor", !cursor.daily.isEmpty else {
            throw WorkspaceFailure("No Cursor activity found in the last 90 days.")
        }
        imported = report
    }
}
