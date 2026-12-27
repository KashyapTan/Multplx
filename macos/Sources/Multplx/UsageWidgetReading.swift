import Foundation

enum UsageWidgetPeriod: Int, CaseIterable, Identifiable {
    case today = 1, week = 7, month = 30
    var id: Int { rawValue }
    var label: String { self == .today ? "Today UTC" : "Last \(rawValue) days including today UTC" }
    var short: String { "\(rawValue)D" }
}

/// Account totals have their own observation time. A fresh limit or a local
/// turn never extends the validity of an older account-wide token reading.
struct UsageAccountTokens {
    let tokens: UInt64
    let days: Int
    let expires: Date

    init?(_ details: UsageDetails?, period: UsageWidgetPeriod, now: Date) {
        guard let rows = details?.dailyTokens, (1...30).contains(rows.count),
              let timestamp = details?.dailyTokensObservedAtMs else { return nil }
        let sampled = Date(timeIntervalSince1970: Double(timestamp) / 1000)
        guard (0..<60).contains(now.timeIntervalSince(sampled)) else { return nil }
        let today = Int(now.timeIntervalSince1970 / 86_400)
        var seen = Set<Int>()
        var count = 0
        var sum: UInt64 = 0
        for row in rows {
            guard row.count == 2, let day = Int(exactly: row[0]), day <= today, day > today - 30,
                  seen.insert(day).inserted, row[1] <= UInt64(Int.max / 10_000) else { return nil }
            if day > today - period.rawValue {
                count += 1
                sum += row[1]
            }
        }
        guard count > 0 else { return nil }
        tokens = sum
        days = count
        expires = sampled.addingTimeInterval(60)
    }
}

/// The host prices observations before aggregation, while the actual model
/// and its cache categories are known. Never apply today's rate to a total.
struct UsageWidgetActivity {
    let amounts: UsageAmounts
    let device: Bool
    let partial: Bool
    let readIncomplete: Bool
    let incompletePrice: Bool

    init(_ source: UsageReport.Provider, since firstDay: String, updates: UsageReport.Provider?, awaitingJoin: Bool = false) {
        device = source.scope == "device"
        readIncomplete = source.readIncomplete == true || updates?.readIncomplete == true
        partial = readIncomplete || source.status == "partial" || awaitingJoin
        var totals = UsageAmounts()
        var unpriced = false
        let baseline = Dictionary(uniqueKeysWithValues: (source.workspaceDaily ?? []).map { ($0.date, $0) })
        for day in source.daily where day.date >= firstDay {
            totals.add(day, source: source)
            if day.totalTokens > 0 && day.estimatedUsd == nil && day.reportedUsd == nil { unpriced = true }
        }
        // A log can be dated yesterday and its receipt today. Subtract
        // the host baseline by receipt date, even without a displayed row
        // on that date. A pending match must be joined by the host first.
        if let updates, !awaitingJoin, source.workspaceDaily != nil {
            for current in updates.daily where current.date >= firstDay {
                guard let day = current.increase(since: baseline[current.date]) else { continue }
                totals.add(day, source: updates)
                if day.totalTokens > 0 && day.estimatedUsd == nil && day.reportedUsd == nil { unpriced = true }
            }
        }
        amounts = totals
        incompletePrice = unpriced || totals.unpriced > 0 || (totals.estimate != nil && totals.reported != nil)
    }

    var input: Int? { amounts.tokens.map { _ in amounts.input + amounts.cacheRead + amounts.cacheWrite } }
    var output: Int? { amounts.tokens.map { _ in amounts.output } }

    var displayPrice: String? {
        if let estimate = amounts.estimate { return "≈" + UsageAmounts.usd(estimate) }
        if let reported = amounts.reported { return UsageAmounts.usd(reported) }
        return nil
    }

    var price: String? {
        displayPrice.map { (incompletePrice ? "Partial " : "") + $0 }
    }

    var priceDetails: [String] {
        var lines = [String]()
        if let estimate = amounts.estimate {
            lines.append("Est. API cost · \(UsageAmounts.usd(estimate)) USD")
        }
        if let reported = amounts.reported {
            lines.append("Reported · \(UsageAmounts.usd(reported)) USD")
        }
        if amounts.unpriced > 0 { lines.append("\(amounts.unpriced.formatted()) tokens without prices") }
        if lines.isEmpty, amounts.tokens != nil { lines.append("Price unavailable") }
        return lines
    }
}

/// Compute daily totals once when the bounded report arrives, never during layout.
/// A scoped Cursor export is applied separately so clearing it restores this data.
struct UsageWidgetHistory {
    private(set) var totals: [UsageWidgetPeriod: [ChatHarness: UsageWidgetActivity]] = [:]
    // The affected rows, independent of period, generation time and any
    // unrelated provider. An unchanged observation cannot trigger a loop.
    typealias Receipts = [String: [UsageReport.Day]]
    private(set) var pending: Receipts = [:]
    let generated: Date

    init(report: UsageReport, day: Int, backfill: UsageReport? = nil) throws {
        try report.validate(days: 30)
        guard Int(report.generatedAt.timeIntervalSince1970 / 86_400) == day else { throw NativeHostError.stale }
        if let backfill {
            try backfill.validate(days: 30)
            guard Int(backfill.generatedAt.timeIntervalSince1970 / 86_400) == day else { throw NativeHostError.stale }
        }
        generated = report.generatedAt
        let format = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
        let newer = report.generatedAt >= (backfill?.generatedAt ?? .distantFuture)
        for provider in ChatHarness.allCases {
            let current = report.providers.first { $0.id == provider.rawValue }
            let scan = backfill?.providers.first { $0.id == provider.rawValue }
            // A local-only scan and the summary cover identical counters.
            let preferSummary = newer && scan?.scope != "device" && current?.hasTokens == true
            guard let source = preferSummary ? current : scan ?? current else { continue }
            let updates = newer && source.scope == "device" ? current : nil
            // The background reader can start later than a summary even
            // though it captured the host baseline first. Check actual
            // receipts independently of the report creation timestamps.
            if let scan, scan.pendingReceipts == true, let current, current.hasTokens {
                let baseline = Dictionary(uniqueKeysWithValues: (scan.workspaceDaily ?? []).map { ($0.date, $0) })
                let changed = current.daily.filter { day in
                    guard day.hasTokens ?? (day.totalTokens > 0 || day.tools == 0) else { return false }
                    guard let previous = baseline[day.date] else { return true }
                    if day.totalTokens != previous.totalTokens { return day.totalTokens > previous.totalTokens }
                    guard let charge = day.reportedUsd else { return false }
                    return previous.reportedUsd == nil || charge > (previous.reportedUsd ?? 0)
                }
                if !changed.isEmpty { pending[scan.id] = changed }
            }
            for period in UsageWidgetPeriod.allCases {
                let first = generated.addingTimeInterval(-Double(period.rawValue - 1) * 86_400).formatted(format)
                totals[period, default: [:]][provider] = UsageWidgetActivity(
                    source, since: first, updates: updates, awaitingJoin: pending[source.id] != nil
                )
            }
        }
    }

    private struct Query: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind: String
            let days = 30
        }
        let target: NativeTarget
        let action: Action
    }

    private struct Reply: Decodable, Sendable {
        let type: String
        let value: UsageReport
    }

    @MainActor static func load(host: NativeHostStore, scope: UsageCache.Scope, device: Bool = false) async throws -> UsageReport {
        guard await host.readySnapshot(for: scope.target) != nil,
              scope == UsageCache.Scope(host: host, home: scope.home) else { throw NativeHostError.stale }
        let query = Query(target: scope.target, action: .init(kind: device ? "device_usage" : "usage_summary"))
        let reply: Reply = try await host.request("settings", query, decodeInBackground: true)
        try Task.checkCancellation()
        guard reply.type == "settings",
              let current = UsageCache.Scope(displaying: host, home: scope.home),
              current.identity == scope.identity, device || current.target == scope.target else {
            throw NativeHostError.stale
        }
        return reply.value
    }
}

struct UsageWidgetReading: Identifiable {
    let id: ChatHarness
    let quota: UsageQuota
    let account: UsageAccountTokens?
    let activity: UsageWidgetActivity?
    let period: UsageWidgetPeriod
    let importedAt: Date?
    private let dailyExpiry: Date?

    static func providers(in snapshot: NativeHostSnapshot) -> [ChatHarness] {
        ChatHarness.allCases.filter { provider in
            let info = snapshot.providers.first { $0.id == provider.rawValue }
            return [.connected, .planReview].contains(ProviderAccount(info).status)
        }
    }

    init(provider: ChatHarness, snapshot: NativeHostSnapshot, history: UsageWidgetHistory?,
         period: UsageWidgetPeriod, checking: Bool, failure: String?, now: Date, imported: UsageReport? = nil) {
        id = provider
        self.period = period
        let info = snapshot.providers.first { $0.id == provider.rawValue }
        quota = UsageQuota(info: info, previous: nil, checking: checking, failure: failure, now: now)
        // UsageCache grants access only within the same workspace, owner,
        // accounts and UTC day. An explicit import replaces Cursor alone.
        if provider == .cursor, let imported, imported.providers.count == 1,
           let source = imported.providers.first, source.id == provider.rawValue,
           Int(imported.generatedAt.timeIntervalSince1970 / 86_400) == Int(now.timeIntervalSince1970 / 86_400) {
            importedAt = imported.generatedAt
            let format = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
            let first = imported.generatedAt.addingTimeInterval(-Double(period.rawValue - 1) * 86_400)
            activity = UsageWidgetActivity(source, since: first.formatted(format), updates: nil)
        } else {
            importedAt = nil
            activity = history?.totals[period]?[provider]
        }
        if !snapshot.readOnly, snapshot.service != "recovery",
           [.connected, .planReview].contains(ProviderAccount(info).status) {
            let details = info?.usage?.details
            account = UsageAccountTokens(details, period: period, now: now)
            // Older days can be present without a bucket today. Expire
            // them on schedule regardless of the chosen display period.
            dailyExpiry = account?.expires ?? UsageAccountTokens(details, period: .month, now: now)?.expires
        } else {
            account = nil
            dailyExpiry = nil
        }
    }

    var expiry: Date? {
        var deadlines = [dailyExpiry].compactMap { $0 }
        if case .observed = quota.status, let observed = quota.observedAt {
            deadlines.append(observed.addingTimeInterval(60))
            deadlines.append(contentsOf: quota.windows.compactMap(\.reset))
        }
        return deadlines.min()
    }

    var limit: String? {
        switch quota.status {
        case .observed(false): return quota.details?.restriction ?? "Limit reached"
        case .observed:
            if let percent = quota.details?.percent { return "\(percent)% remaining" }
            if let window = quota.windows.compactMap(\.summary).first { return window }
            return quota.details?.balance
        default: return nil
        }
    }

    var scope: String {
        if importedAt != nil { return "Imported" }
        guard let activity else { return "" }
        return activity.device ? "Device usage" : "Workspace"
    }

    var accountLabel: String? {
        guard let account else { return nil }
        let coverage = account.days == period.rawValue ? "" : " · \(account.days)/\(period.rawValue) days"
        return "Account · \(account.tokens.formatted()) tokens" + coverage
    }

    var foldedPrice: String { activity?.displayPrice ?? "—" }

    var summary: String {
        var lines = [period.label]
        if let activity {
            if let importedAt {
                lines.append("Imported \(importedAt.formatted(date: .abbreviated, time: .shortened))")
            } else if activity.device {
                lines.append("Device usage · recorded chats and CLI activity on this Mac, possibly across accounts")
            } else {
                lines.append("Workspace · recorded chats across sessions")
            }
            if let input = activity.input, let output = activity.output {
                lines += ["\(input.formatted()) input tokens", "\(output.formatted()) output tokens"]
                let cache = activity.amounts.cacheRead + activity.amounts.cacheWrite
                if cache > 0 { lines.append("\(cache.formatted()) cached input tokens included") }
            } else {
                lines.append(activity.readIncomplete ? "History unavailable" : "No token data")
            }
            if activity.partial { lines.append("Partial history") }
            if activity.incompletePrice { lines.append("Incomplete pricing") }
            lines += activity.priceDetails
            if activity.amounts.estimate != nil { lines.append("Standard API prices, excluding plan fees and discounts") }
        }
        if importedAt == nil, id == .cursor, activity?.amounts.tokens == nil {
            lines.append("Import a Cursor dashboard CSV in Settings → Usage.")
        }
        if let accountLabel { lines.append(accountLabel) }
        if case .observed = quota.status {
            if let remaining = quota.details?.percent {
                lines.append("Account limit · \(100 - remaining)% used, \(remaining)% remaining")
            } else if let limit, quota.windows.isEmpty || quota.status == .observed(false) {
                lines.append("Account limit · " + limit)
            }
            for window in quota.windows {
                lines.append(window.summary ?? window.name)
                if let reset = window.reset { lines.append("Resets \(reset.formatted(date: .abbreviated, time: .shortened))") }
            }
            if let observed = quota.observedAt {
                lines.append("Checked \(observed.formatted(date: .abbreviated, time: .shortened))")
            }
        } else {
            lines.append(quota.title)
        }
        return lines.joined(separator: ", ")
    }
}

private extension UsageReport.Day {
    func increase(since baseline: Self?) -> Self? {
        guard let baseline else { return self }
        let output = outputTokens - baseline.outputTokens
        let total = totalTokens - baseline.totalTokens
        let input = total - output
        guard input >= 0, output >= 0, total > 0 else { return nil }
        // Cache classification can improve after the first observation.
        // Compare inclusive input first. If classifications or price totals
        // regressed, count the increase without inventing its price.
        let read = cacheReadTokens - baseline.cacheReadTokens
        let write = cacheWriteTokens - baseline.cacheWriteTokens
        let missing = unpricedTokens - baseline.unpricedTokens
        let valid = min(read, write) >= 0 && read + write <= input
        let priced = valid && (0...total).contains(missing)
            && (estimatedUsd ?? 0) >= (baseline.estimatedUsd ?? 0)
            && (reportedUsd ?? 0) >= (baseline.reportedUsd ?? 0)
        func amount(_ current: Double?, _ previous: Double?) -> Double? {
            guard priced, missing < total, let current,
                  previous == nil || current > (previous ?? 0) else { return nil }
            return current - (previous ?? 0)
        }
        return Self(date: date, hasTokens: true, inputTokens: valid ? input - read - write : input,
                    outputTokens: output, cacheReadTokens: valid ? read : 0, cacheWriteTokens: valid ? write : 0,
                    totalTokens: total, unpricedTokens: priced ? missing : total,
                    estimatedUsd: amount(estimatedUsd, baseline.estimatedUsd),
                    reportedUsd: amount(reportedUsd, baseline.reportedUsd), tools: 0)
    }
}
