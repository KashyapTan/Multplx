import Foundation

/// Shared only by the widgets in one open workspace. A chat switch or a
/// resize can replace a subscriber without launching a second device scan.
@MainActor final class UsageWidgetCache {
    struct Scan {
        let report: UsageReport
        let deadline: ContinuousClock.Instant
        let earliestJoin: ContinuousClock.Instant
        let reconciled: UsageWidgetHistory.Receipts
        let attempts: Int

        // A cheap first join can run promptly. A slow scan consumes at
        // most about 5% of the interval, and repeated unresolved matches
        // back off to the ordinary ten-minute cadence.
        static func interval(elapsed: Duration, incomplete: Bool, attempts: Int) -> Duration {
            let delay = Duration.seconds(10 << min(attempts, 6))
            return min(.seconds(600), max(incomplete ? .seconds(120) : delay, delay, elapsed * 20))
        }

        func nextRead(for receipts: UsageWidgetHistory.Receipts) -> ContinuousClock.Instant {
            guard !receipts.isEmpty, receipts != reconciled,
                  report.providers.contains(where: { $0.pendingReceipts == true && receipts[$0.id] != nil })
            else { return deadline }
            return earliestJoin
        }
    }

    private struct Pending {
        let id = UUID()
        let identity: UsageCache.Scope.Identity
        let task: Task<Scan, Error>
    }

    private var previous: (UsageCache.Scope.Identity, Scan)?
    private var pending: Pending?
    private var failed: (UsageCache.Scope.Identity, ContinuousClock.Instant)?
    private var checks = [ChatHarness: (UsageCache.Scope.Identity, ContinuousClock.Instant)]()
    private var dailySupport: UsageCache.Scope.Identity?

    func historical(_ scope: UsageCache.Scope, host: NativeHostStore, retry: Bool = false,
                    receipts: UsageWidgetHistory.Receipts = [:],
                    asOf now: ContinuousClock.Instant = .now) async throws -> Scan {
        let identity = scope.identity
        guard identity == UsageCache.Scope(displaying: host, home: scope.home)?.identity else { throw NativeHostError.stale }
        if let previous, previous.0 == identity, previous.1.nextRead(for: receipts) > now { return previous.1 }
        if !retry, let failed, failed.0 == identity, failed.1 > .now { throw NativeHostError.stale }
        let scan: Pending
        if let pending, pending.identity == identity {
            scan = pending
        } else {
            pending?.task.cancel()
            let attempts: Int
            if let previous, previous.0 == identity, previous.1.deadline > now, !receipts.isEmpty {
                attempts = min(previous.1.attempts + 1, 6)
            } else { attempts = 0 }
            previous = nil
            scan = Pending(identity: identity, task: Task {
                let start = ContinuousClock.now
                let report = try await Self.scan(identity: identity, host: host)
                let end = ContinuousClock.now
                let incomplete = report.providers.contains { $0.pendingReceipts == true && $0.readIncomplete == true }
                let interval = Scan.interval(elapsed: start.duration(to: end), incomplete: incomplete, attempts: attempts)
                return Scan(report: report, deadline: end.advanced(by: .seconds(600)),
                            earliestJoin: end.advanced(by: interval), reconciled: receipts, attempts: attempts)
            })
            pending = scan
        }
        defer { if pending?.id == scan.id { pending = nil } }
        let result: Scan
        do {
            result = try await scan.task.value
        } catch {
            if pending?.id == scan.id {
                failed = (identity, ContinuousClock.now.advanced(by: .seconds(60)))
            }
            throw error
        }
        guard identity == UsageCache.Scope(displaying: host, home: scope.home)?.identity else { throw NativeHostError.stale }
        if pending?.id == scan.id {
            previous = (identity, result)
            failed = nil
        }
        try Task.checkCancellation()
        return result
    }

    private static func scan(identity: UsageCache.Scope.Identity, host: NativeHostStore) async throws -> UsageReport {
        // One host slot, with a 20 second deadline. Only a read rejected
        // for admission or a changed target can be safely reissued.
        let delays = [1, 4, 16]
        for attempt in 0...delays.count {
            try Task.checkCancellation()
            guard let scope = UsageCache.Scope(displaying: host, home: identity.home),
                  scope.identity == identity else { throw NativeHostError.stale }
            do {
                let report = try await UsageWidgetHistory.load(host: host, scope: scope, device: true)
                try report.validate(days: 30)
                return report
            } catch let failure as NativeHostError {
                guard attempt < delays.count, ["busy", "stale_target"].contains(failure.code) else { throw failure }
                try await Task.sleep(for: .seconds(delays[attempt]))
            }
        }
        throw NativeHostError.stale
    }

    // Use the same reviewed, one-at-a-time account refresh as Settings.
    // A failed or pending check always waits for an explicit user retry.
    func refreshMissing(_ providers: [ChatHarness], identity: UsageCache.Scope.Identity,
                        connections: ProviderConnections, host: NativeHostStore) async {
        for provider in providers {
            guard !Task.isCancelled, let snapshot = host.snapshot,
                  UsageCache.Scope(displaying: host, home: identity.home)?.identity == identity else { return }
            guard connections.usageMessage(provider) == nil, connections.showsRefreshUsage(provider),
                  connections.status(provider) == .connected,
                  let account = connections.displayedAccount(provider) else { continue }
            let previous = checks[provider]
            let checked = previous?.0 == identity
            let info = snapshot.providers.first { $0.id == provider.rawValue }
            let quota = UsageQuota(info: info, previous: nil, checking: false, failure: nil, now: .now)
            let daily = UsageAccountTokens(info?.usage?.details, period: .month, now: .now)
            if provider == .codex, daily != nil { dailySupport = identity }
            if checked, let previous, previous.1.duration(to: .now) < .seconds(59) { continue }
            if case .observed = quota.status {
                // Active turns can refresh limits without refreshing daily
                // totals. Don't repeatedly probe a provider lacking that API.
                guard provider == .codex, daily == nil, !checked || dailySupport == identity else { continue }
            }
            checks[provider] = (identity, .now)
            await connections.refreshDisplayedUsage(account)
            if provider == .codex, connections.info(provider)?.usage?.details?.dailyTokens?.isEmpty == false {
                dailySupport = identity
            }
        }
    }
}

/// While a provider request is in flight its SwiftUI task identity stays
/// stable. Overlapping expirations collapse into a single follow-up pass.
struct UsageWidgetRefresh {
    private(set) var latest = Date.distantPast
    private var running: Date?
    private var deferred = false
    var request: Date { running ?? latest }

    mutating func start(busy: Bool) -> Bool {
        deferred = busy
        guard !busy else { return false }
        running = latest
        return true
    }

    mutating func wake(at date: Date = .now) {
        latest = max(latest, date)
    }

    mutating func available() {
        if deferred { wake() }
    }

    mutating func finish() { running = nil }
}
