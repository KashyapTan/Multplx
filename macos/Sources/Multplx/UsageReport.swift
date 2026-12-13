import Foundation
import Observation

/// Aggregates only what the runtime observed. Missing days and unpriced activity
/// stay distinct from recorded zeroes, including when providers are combined.
struct UsageReport: Decodable, Sendable {
    struct Provider: Decodable, Identifiable, Sendable {
        let id: String
        let source: String
        let status: String
        let note: String
        let plan: String?
        let limits: [Limit]
        let hasTokens: Bool
        let hasTools: Bool
        let daily: [Day]
        var name: String { ChatHarness(rawValue: id)?.displayName ?? id }
    }

    struct Limit: Decodable, Sendable {
        let windowMinutes: Int
        let usedPercent: Double
        let resetsAt: Date?
        let observedAt: Date
        var bucket: String? = nil

        var window: String {
            if windowMinutes.isMultiple(of: 1_440) { return "\(windowMinutes / 1_440)-day" }
            if windowMinutes.isMultiple(of: 60) { return "\(windowMinutes / 60)-hour" }
            return "\(windowMinutes)-minute"
        }
    }

    struct Day: Decodable, Sendable {
        let date: String
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheWriteTokens: Int
        let totalTokens: Int
        let unpricedTokens: Int
        let estimatedUsd: Double?
        let reportedUsd: Double?
        let tools: Int
    }

    let generatedAt: Date
    let days: Int
    let providers: [Provider]

    static func load(home: URL, days: Int, environment: [String: String], cursorCSV: URL? = nil) async throws -> Self {
        var environment = environment
        environment["MX_HOME"] = home.path
        let executable = try PortfolioRuntime.defaultExecutable(environment: environment)
        // An imported filename belongs only to the short-lived validation process.
        environment["MX_USAGE_CURSOR_CSV"] = cursorCSV?.path
        var arguments = ["usage", "--json", "--days", String(days)]
        if cursorCSV != nil { arguments.append("--cursor-only") }
        let result = try await WorkspaceCommand.run(executable, arguments,
            environment: environment, timeout: .seconds(30),
            timeoutMessage: "Reading usage timed out. Refresh to try again.")
        guard result.status == 0 else {
            throw WorkspaceFailure(result.diagnostic.isEmpty ? "Couldn’t read usage. Check the installed Multplx CLI." : result.diagnostic)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let report = try? decoder.decode(Self.self, from: result.output), report.days == days else {
            throw WorkspaceFailure("Couldn’t read the usage report. Check the installed Multplx CLI.")
        }
        return report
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
}

struct UsagePoint: Identifiable {
    let index: Int
    let date: Date
    var amounts = UsageAmounts()

    var id: Int { index }
    var label: String {
        date.formatted(Date.FormatStyle(calendar: Calendar(identifier: .gregorian), timeZone: .gmt).month(.abbreviated).day())
    }
}

struct UsageAmounts {
    private(set) var tokens: Int?
    private(set) var tools: Int?
    private(set) var reported: Double?
    private(set) var estimated: Double?
    private(set) var input = 0
    private(set) var output = 0
    private(set) var cacheRead = 0
    private(set) var cacheWrite = 0
    private(set) var unpriced = 0

    mutating func add(_ day: UsageReport.Day, source: UsageReport.Provider) {
        if source.hasTokens {
            tokens = (tokens ?? 0) + day.totalTokens
            input += day.inputTokens
            output += day.outputTokens
            cacheRead += day.cacheReadTokens
            cacheWrite += day.cacheWriteTokens
            unpriced += day.unpricedTokens
        }
        if source.hasTools { tools = (tools ?? 0) + day.tools }
        if let value = day.reportedUsd { reported = (reported ?? 0) + value }
        if let value = day.estimatedUsd { estimated = (estimated ?? 0) + value }
    }

    // The runtime uses API estimates only for events without a reported price.
    var cost: Double? {
        guard reported != nil || estimated != nil else { return nil }
        return (reported ?? 0) + (estimated ?? 0)
    }

    var costLabel: String {
        if estimated != nil && reported != nil { return "Combined cost" }
        return reported != nil ? "Reported cost" : "Estimated cost"
    }

    var costDetails: String {
        var parts = [String]()
        if let reported { parts.append("\(Self.usd(reported)) reported") }
        if let estimated { parts.append("\(Self.usd(estimated)) at API rates") }
        if unpriced > 0 { parts.append("\(unpriced.formatted()) tokens unpriced") }
        return parts.joined(separator: "  ·  ")
    }

    static func usd(_ value: Double) -> String {
        if value > 0 && value < 0.01 { return "<$0.01" }
        return value.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }
}

/// Keep the snapshot in memory across Settings visits. A wider query can
/// answer shorter periods. Only aggregates survive an explicit CSV import.
@MainActor @Observable final class UsageCache {
    private struct Scope: Equatable {
        let home: URL
        let paths: [String?]
        let utcDay: Int

        init(home: URL, environment: [String: String]) {
            self.home = home
            paths = ["HOME", "CODEX_HOME", "CLAUDE_CONFIG_DIR", "CURSOR_CONFIG_DIR",
                     "PI_CODING_AGENT_DIR", "MX_MACOS_EXECUTABLE"].map { environment[$0] }
            utcDay = Int(Date.now.timeIntervalSince1970 / 86_400)
        }
    }

    private var scope: Scope?
    private(set) var cached: (report: UsageReport, fetched: ContinuousClock.Instant)?
    private(set) var imported: UsageReport?

    func clear() { cached = nil }
    func clearImport() { imported = nil }

    func load(home: URL, period: Int, environment: [String: String]) async throws -> UsageReport {
        let current = Scope(home: home, environment: environment)
        if current != scope {
            clear()
            clearImport()
            scope = current
        }
        let days = max(30, period)
        if let cached, cached.report.days >= days, cached.fetched.duration(to: .now) < .seconds(300) {
            return cached.report
        }
        let report = try await UsageReport.load(home: home, days: days, environment: environment)
        try Task.checkCancellation()
        guard scope == current else { throw CancellationError() }
        cached = (report, .now)
        return report
    }

    func importCursor(_ csv: URL, home: URL, environment: [String: String]) async throws {
        let current = Scope(home: home, environment: environment)
        guard scope == current else { throw WorkspaceFailure("Refresh usage before importing.") }
        let report = try await UsageReport.load(home: home, days: 90, environment: environment, cursorCSV: csv)
        try Task.checkCancellation()
        guard scope == current else { throw CancellationError() }
        guard report.providers.count == 1, let cursor = report.providers.first,
              cursor.id == "cursor", !cursor.daily.isEmpty else {
            throw WorkspaceFailure("No Cursor activity found in the last 90 days.")
        }
        imported = report
    }
}
