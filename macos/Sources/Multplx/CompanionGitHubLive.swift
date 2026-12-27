import Foundation
import Observation

struct GitHubLiveClock {
    var now: @MainActor () -> Date = Date.init
    var pause: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
}

/// One foreground queue per reader. Widget and inspector share observations,
/// the authenticated client, and the reader's serialization of token rotation.
@MainActor @Observable
final class GitHubSessionPulls {
    struct Key: Hashable {
        let sessionID: String?
        let generation: UUID
        let account: GitHubAccount?
        let repositories: Set<GitHubRepository>
        let pulls: [GitHubPull]
        let active: Bool
    }

    struct Batch: Equatable {
        let id = UUID()
        let pulls: [GitHubPull]
        let focused: Bool
    }

    private struct Subscription {
        let pulls: [GitHubPull]
        let focused: Bool
        let lifetime: AsyncStream<Void>.Continuation
    }

    private let clock: GitHubLiveClock
    @ObservationIgnored private weak var reader: CompanionGitHubReader?
    @ObservationIgnored private var subscriptions: [UUID: Subscription] = [:]
    @ObservationIgnored private var checked: [GitHubPull: Date] = [:]
    @ObservationIgnored private var inspected: [GitHubPull: Date] = [:]
    @ObservationIgnored private var changed: [GitHubPull: Date] = [:]
    @ObservationIgnored private var nextBatch = Date.distantPast
    @ObservationIgnored private var wake: Task<Void, Never>?
    @ObservationIgnored var reading = false
    private(set) var generation = UUID()
    private(set) var current: Batch?
    private(set) var summaries: [GitHubPull: GitHubPullSummary] = [:]
    private(set) var details: [GitHubPull: GitHubPullDetails] = [:]
    private(set) var errors: [GitHubPull: GitHubError] = [:]
    private(set) var rateLimit: Date?

    init(clock: GitHubLiveClock) { self.clock = clock }

    func observe(_ pulls: [GitHubPull], focused: Bool, reader: CompanionGitHubReader) async {
        guard !pulls.isEmpty, !Task.isCancelled else { return }
        self.reader = reader
        let id = UUID()
        let lifetime = AsyncStream<Void>.makeStream()
        // SwiftUI cancels this task when the owning surface disappears. A
        // session or identity reset also finishes all outstanding lifetimes.
        if subscriptions.isEmpty {
            let threshold = clock.now().addingTimeInterval(-8)
            for pull in pulls where errors[pull] == nil && (checked[pull] ?? .distantPast) < threshold {
                checked[pull] = nil
            }
        }
        subscriptions[id] = Subscription(pulls: pulls, focused: focused, lifetime: lifetime.continuation)
        schedule()
        for await _ in lifetime.stream {}
        guard subscriptions.removeValue(forKey: id) != nil else { return }
        if let current, !subscriptions.values.contains(where: { sub in
            (!current.focused || sub.focused) && current.pulls.contains(where: sub.pulls.contains)
        }) { cancelRead() }
        schedule()
    }

    func refresh(_ pulls: [GitHubPull], focused: Bool) {
        for pull in pulls {
            checked[pull] = nil
            if focused { inspected[pull] = nil }
        }
        schedule()
    }

    func reset() {
        generation = UUID()
        wake?.cancel()
        wake = nil
        for entry in subscriptions.values { entry.lifetime.finish() }
        subscriptions.removeAll()
        cancelRead()
        summaries.removeAll()
        details.removeAll()
        errors.removeAll()
        checked.removeAll()
        inspected.removeAll()
        changed.removeAll()
        nextBatch = .distantPast
        rateLimit = nil
    }

    private func cancelRead() {
        // Let an in-flight grant rotation finish saving its replacement token.
        // The invalidated batch cannot start a GET or publish any results.
        if current != nil && reading { reader?.operation?.cancel() }
        current = nil
        reading = false
    }

    func revoke(_ repository: GitHubRepository) {
        func matches(_ pull: GitHubPull) -> Bool { pull.site == repository.site && pull.repo == repository.name }
        if current?.pulls.contains(where: matches) == true { cancelRead() }
        for pull in Set(summaries.keys).union(errors.keys).filter(matches) {
            discard(pull)
            checked[pull] = nil
            errors[pull] = nil
        }
        schedule()
    }

    private func discard(_ pull: GitHubPull) {
        summaries[pull] = nil
        details[pull] = nil
        inspected[pull] = nil
        changed[pull] = nil
    }

    func record(_ summary: GitHubPullSummary, details value: GitHubPullDetails? = nil) {
        let pull = summary.pull
        let now = clock.now()
        if let old = summaries[pull], old.state != summary.state { changed[pull] = now }
        if let cached = details[pull], !summary.matches(cached.snapshot) {
            details[pull] = nil
            inspected[pull] = nil
        }
        if let value {
            // Keep heavyweight patches only for visible inspectors and the most recent result.
            let focused = Set(subscriptions.values.filter(\.focused).flatMap(\.pulls))
            details = details.filter { focused.contains($0.key) }
            inspected = inspected.filter { focused.contains($0.key) }
            details[pull] = value
            inspected[pull] = now
        }
        summaries[pull] = summary
        errors[pull] = nil
        checked[pull] = now
    }

    func failed(_ pull: GitHubPull, _ error: GitHubError) {
        switch error {
        case .rate(let until): rateLimit = until
        case .offline, .cliMissing: break
        default: discard(pull)
        }
        checked[pull] = clock.now()
        errors[pull] = error
    }

    func finishedOperation() {
        current = nil
        reading = false
        if !subscriptions.isEmpty { schedule() }
    }

    /// Reopened pull requests should move out of the closed filter promptly.
    /// A large session shares a paced budget instead of multiplying the rate.
    static func interval(_ summary: GitHubPullSummary, changed: Date?, count: Int, now: Date) -> TimeInterval {
        let recent = now.addingTimeInterval(-86_400)
        let active = summary.state == .open || (changed ?? .distantPast) >= recent
            || ((try? Date(summary.updated, strategy: .iso8601)) ?? now) >= recent
        return max(active ? 15 : 90, TimeInterval(count) * 4)
    }

    private func due(_ pull: GitHubPull, focused: Bool, count: Int, now: Date) -> (date: Date, details: Bool) {
        let size = focused ? 1 : count
        if let failure = errors[pull], let checked = checked[pull] {
            let delay: TimeInterval
            switch failure {
            case .rate(let until): delay = until.timeIntervalSince(checked)
            case .moved: delay = 3
            case .offline: delay = 30
            default: delay = 120
            }
            return (checked.addingTimeInterval(max(delay, TimeInterval(size) * 4)), focused)
        }
        let summaryDate: Date
        if let value = summaries[pull], let last = checked[pull] {
            let interval = Self.interval(value, changed: changed[pull], count: size, now: now)
            summaryDate = last.addingTimeInterval(interval)
        } else { summaryDate = .distantPast }
        let detailDate = inspected[pull]?.addingTimeInterval(60) ?? .distantPast
        if focused && (detailDate <= summaryDate || detailDate <= now) { return (detailDate, true) }
        return (summaryDate, false)
    }

    private func schedule() {
        wake?.cancel()
        wake = nil
        guard !subscriptions.isEmpty, let reader, !reader.busy else { return }
        let now = clock.now()
        if let rateLimit, rateLimit <= now { self.rateLimit = nil }
        let focus = subscriptions.values.filter(\.focused).flatMap(\.pulls)
        let focused = Set(focus)
        var seen = Set<GitHubPull>()
        let pulls = (focus + subscriptions.values.flatMap(\.pulls)).filter {
            seen.insert($0).inserted && reader.canRead($0)
        }
        guard !pulls.isEmpty else { return }
        let due = pulls.map { pull in
            (pull, self.due(pull, focused: focused.contains(pull), count: pulls.count, now: now))
        }
        guard let (first, plan) = due.first(where: { focused.contains($0.0) && $0.1.date <= now })
                ?? due.min(by: { $0.1.date < $1.1.date }) else { return }
        let date = max(plan.date, rateLimit ?? .distantPast, plan.details ? .distantPast : nextBatch)
        if date > now {
            let delay = min(86_400, date.timeIntervalSince(now))
            wake = Task { [weak self, clock] in
                do { try await clock.pause(delay) } catch { return }
                if !Task.isCancelled { self?.schedule() }
            }
            return
        }
        // Keep the oldest due item in its batch even when earlier rows in the
        // list have become eligible for a retry while another read was busy.
        var group = [first]
        if !plan.details {
            let peers = due.filter { pull, item in
                pull != first && !item.details && item.date <= now && pull.site == first.site && pull.repo == first.repo
            }.sorted { $0.1.date < $1.1.date }
            group += peers.prefix(GitHubAPI.summaryLimit - 1).map(\.0)
        }
        let batch = Batch(pulls: group, focused: plan.details)
        current = batch
        nextBatch = now.addingTimeInterval(1)
        reader.readSession(batch)
    }
}

extension CompanionGitHubReader {
    private var readableRepositories: Set<GitHubRepository> {
        guard let connection else { return [] }
        return connection.account.registration.usesCLI ? allowed : Set(access?.repositories ?? [])
    }

    func liveKey(sessionID: String?, pulls: [GitHubPull], active: Bool) -> GitHubSessionPulls.Key {
        .init(sessionID: sessionID, generation: live.generation, account: connection?.account,
              repositories: readableRepositories, pulls: pulls, active: active)
    }

    func canRead(_ pull: GitHubPull) -> Bool {
        guard let registration = connection?.account.registration, registration.site == pull.site else { return false }
        let repo = GitHubRepository(pull: pull)
        return registration.usesCLI ? allowed.contains(repo) : access?.repositories.contains(repo) == true
    }

    func sessionSummary(_ pull: GitHubPull) -> GitHubPullSummary? { live.summaries[pull] }
    func sessionDetails(_ pull: GitHubPull) -> GitHubPullDetails? { live.details[pull] }
    func sessionLoading(_ pull: GitHubPull) -> Bool { live.current?.pulls.contains(pull) == true }

    func sessionIssue(_ pull: GitHubPull) -> GitHubError? {
        if let until = live.rateLimit, canRead(pull) { return .rate(until) }
        return live.errors[pull]
    }

    func observe(pulls: [GitHubPull], active: Bool, focused: Bool = false) async {
        guard active else { return }
        await live.observe(pulls.filter(canRead), focused: focused, reader: self)
    }

    func refreshSession(_ pulls: [GitHubPull], focused: Bool = false) {
        live.refresh(pulls.filter(canRead), focused: focused)
    }
}
