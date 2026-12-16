import AppKit
import Combine
import IOKit.pwr_mgt
import Observation

struct StayAwakeDuration: Equatable {
    let seconds: Int

    init?(hours: Int, minutes: Int) {
        guard (0...23).contains(hours), (0...59).contains(minutes), hours + minutes > 0 else { return nil }
        seconds = hours * 3600 + minutes * 60
    }

    var label: String {
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        if hours == 0 { return "\(minutes) min" }
        if minutes == 0 { return "\(hours) hr" }
        return "\(hours) hr \(minutes) min"
    }

    static func countdown(_ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

/// Both assertions are restricted to idle sleep. Neither simulates activity or wakes a sleeping display.
@MainActor
struct StayAwakePower {
    var acquire: (String, Int) -> IOPMAssertionID?
    var release: (IOPMAssertionID) -> Bool

    static let system = Self(acquire: { type, seconds in
        guard seconds > 0 else { return nil }
        var id = IOPMAssertionID(kIOPMNullAssertionID)
        let result = IOPMAssertionCreateWithDescription(
            type as CFString, "Multplx Stay Awake timer" as CFString, nil, nil, nil,
            TimeInterval(seconds), kIOPMAssertionTimeoutActionRelease as CFString, &id
        )
        return result == kIOReturnSuccess ? id : nil
    }, release: { id in
        let result = IOPMAssertionRelease(id)
        return result == kIOReturnSuccess || result == kIOReturnNotFound
    })
}

@MainActor @Observable
final class StayAwakeSession {
    struct Request {
        let duration: StayAwakeDuration
        let closedLid: Bool
        let seconds: Int
        fileprivate let existingEnd: ContinuousClock.Instant?
        fileprivate let generation: UUID
    }

    typealias Transition = StayAwakePowerState.Transition
    private let lid: StayAwakePowerState?
    var closedLid: Bool { lid?.active == true }
    var transition: Transition? { lid?.transition }
    private var quitting = false
    private var generation = UUID()
    private let power: StayAwakePower
    private let now: () -> ContinuousClock.Instant
    private let application: NotificationCenter
    private let workspace: () -> NotificationCenter
    private var observers: [AnyCancellable] = []
    private var assertions: [IOPMAssertionID] = []
    private var expiry: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?
    private(set) var duration: StayAwakeDuration?
    private var issue: String?
    var error: String? { issue ?? lid?.issue }

    init(power: StayAwakePower, lid: StayAwakePowerControl? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         application: NotificationCenter = .default,
         workspace: @escaping () -> NotificationCenter = { NSWorkspace.shared.notificationCenter }) {
        self.lid = lid.map(StayAwakePowerState.init)
        self.power = power
        self.now = now
        self.application = application
        self.workspace = workspace
    }

    var remaining: Int {
        guard let deadline else { return 0 }
        let time = now().duration(to: deadline).components
        return max(0, Int(time.seconds) + (time.attoseconds > 0 ? 1 : 0))
    }

    func propose(_ requested: StayAwakeDuration, demo: Bool, closedLid: Bool = false) -> Request? {
        guard !demo, !quitting, transition == nil, !self.closedLid, !closedLid || lid != nil,
              duration == nil || (closedLid && remaining > 0 && issue == nil) else { return nil }
        return Request(duration: duration ?? requested, closedLid: closedLid,
                       seconds: duration == nil ? requested.seconds : remaining,
                       existingEnd: deadline, generation: generation)
    }

    func confirm(_ request: Request) {
        guard !quitting, request.generation == generation, transition == nil,
              request.existingEnd == deadline, !closedLid else { return }
        generation = UUID()
        issue = nil
        lid?.clearIssue()
        let end = deadline ?? now().advanced(by: .seconds(request.seconds))
        guard now() < end else { stop(); return }
        if request.closedLid {
            let id = generation
            lid?.start(until: end, now: now) { [weak self] in
                guard let self else { return }
                guard generation == id, !quitting, now() < end else { lid?.stop(); return }
                if deadline == nil { start(request.duration, until: end) }
            }
        } else {
            start(request.duration, until: end)
        }
    }

    private func start(_ requested: StayAwakeDuration, until end: ContinuousClock.Instant) {
        deadline = end
        duration = requested
        for type in [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep] {
            guard let id = power.acquire(type, remaining) else {
                stop()
                if issue == nil { issue = "macOS couldn’t start Stay Awake. Try again." }
                return
            }
            assertions.append(id)
        }
        monitor(until: end)
    }

    private func monitor(until end: ContinuousClock.Instant) {
        observers = [
            application.publisher(for: NSApplication.willTerminateNotification)
                .sink { [weak self] _ in self?.stop() },
            workspace().publisher(for: NSWorkspace.didWakeNotification)
                .sink { [weak self] _ in if self?.remaining == 0 { self?.stop() } }
        ]
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, self?.deadline == end else { return }
            self?.stop()
        }
    }

    var cleanupMessage: String? { lid?.warning ?? (assertions.isEmpty ? nil : issue) }
    var cleanupUnconfirmed: Bool { cleanupMessage != nil }
    var needsCleanup: Bool { duration != nil || lid?.busy == true }

    func recover() {
        if deadline != nil && remaining == 0 { stop() }
        lid?.recover()
    }

    /// Called only after the user explicitly asks to return to open-lid mode.
    func restore() {
        guard !quitting else { return }
        generation = UUID()
        if transition == .starting { lid?.stop() }
        else { lid?.recover(authorized: true) }
    }

    func prepareToQuit(timeout: Duration = .seconds(8)) async -> Bool {
        guard !quitting else { return false }
        quitting = true
        defer { quitting = false }
        stop()
        let end = ContinuousClock.now + timeout
        while transition == .starting || transition == .stopping {
            guard ContinuousClock.now < end, !Task.isCancelled else {
                lid?.warnPending()
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !needsCleanup
    }

    /// Release only the assertions this session acquired. Failed releases
    /// stay available for Retry Stop until their system timeout.
    @discardableResult func stop() -> Bool {
        generation = UUID()
        lid?.stop()
        issue = nil
        assertions.removeAll { power.release($0) }
        if !assertions.isEmpty, let deadline, remaining > 0 {
            // Keep the IDs available for a retry, including after a partial start.
            issue = "macOS couldn’t confirm release. Retry Stop or quit Multplx."
            if expiry == nil { monitor(until: deadline) }
            return false
        }
        // A timed-out ID may already have been released by the system.
        assertions.removeAll()
        expiry?.cancel()
        expiry = nil
        observers.removeAll()
        deadline = nil
        duration = nil
        return !needsCleanup
    }
}
