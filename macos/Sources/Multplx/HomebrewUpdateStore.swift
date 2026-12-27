import Foundation
import Observation

/// One in-memory result shared by Home and Settings. The foreground view
/// owns the monitor task, so no timer runs after the user opts out.
@MainActor @Observable
final class HomebrewUpdateStore {
    let tap: HomebrewUpdateCheck?
    private(set) var release: HomebrewUpdateCheck.Release?
    private(set) var checking = false
    private(set) var failed = false

    var latest: UInt64? { release?.version }
    var available: UInt64? {
        guard let tap, let latest, latest > tap.installed else { return nil }
        return latest
    }

    private let transport: any GitHubTransport
    private let now: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var due: ContinuousClock.Instant?
    @ObservationIgnored private var alarm: Task<Void, Error>?

    init(tap: HomebrewUpdateCheck? = .current,
         transport: any GitHubTransport = GitHubTransportSession(limit: HomebrewUpdateCheck.byteLimit),
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        self.tap = tap
        self.transport = transport
        self.now = now
    }

    /// A different updater may have relinked the app in the background.
    /// Verify the cached offer locally without advancing the network deadline.
    func revalidateOffer() async {
        guard let tap, tap.isKeg, let cached = release, available != nil,
              !checking, !Task.isCancelled else { return }
        do {
            _ = try await tap.runningInstallation()
        } catch {
            guard !Task.isCancelled, !checking, release == cached else { return }
            release = nil
            failed = true
        }
    }

    /// Explicit checks ignore the background schedule but never overlap it.
    func refresh(ifDue: Bool = false) async {
        guard let tap, !checking, !Task.isCancelled else { return }
        if ifDue, let due, now() < due {
            await revalidateOffer()
            return
        }
        checking = true
        defer {
            checking = false
            alarm?.cancel() // Recalculate even if a manual check moved the deadline earlier.
        }
        do {
            let result = try await tap.fetch(using: transport)
            guard !Task.isCancelled else { return }
            release = result
            failed = false
        } catch {
            guard !Task.isCancelled else { return }
            release = nil
            failed = true
        }
        due = now().advanced(by: .seconds(failed ? 30 * 60 : 6 * 60 * 60))
    }

    func monitor() async {
        guard tap != nil else { return }
        while !Task.isCancelled {
            await refresh(ifDue: true)
            guard !Task.isCancelled else { return }
            // An in-flight check wakes us when it settles. An inactive scene
            // cancels the alarm as well as its own monitor.
            let delay = checking ? .seconds(30) : due.map { now().duration(to: $0) } ?? Duration.zero
            let timer = Task { try await Task.sleep(for: delay) }
            alarm = timer
            await withTaskCancellationHandler {
                _ = await timer.result
            } onCancel: {
                timer.cancel()
            }
        }
    }
}
