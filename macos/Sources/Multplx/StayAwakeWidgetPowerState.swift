import Foundation
import Observation

@MainActor @Observable
final class StayAwakePowerState {
    enum Transition: String {
        case starting = "Waiting for authorization…"
        case stopping = "Checking sleep settings…"
        case uncertain = "Check sleep settings"
    }

    private(set) var transition: Transition?
    private(set) var active = false
    private(set) var issue: String?
    private(set) var timedOut = false
    private let control: StayAwakePowerControl
    private var lock: FileHandle?
    private var intent: StayAwakeIntent?
    private var mayRepair = false
    private var close: StayAwakePowerControl.Close?
    private var deadline: Task<Void, Never>?
    private var attempt = UUID()

    init(_ control: StayAwakePowerControl) { self.control = control }

    var busy: Bool { active || transition != nil }
    var warning: String? {
        if timedOut { return "Multplx is still checking whether normal sleep was restored." }
        guard transition == .uncertain else { return nil }
        return issue ?? "A previous Stay Awake request may still be blocking sleep. Check before closing your Mac."
    }

    func start(until end: ContinuousClock.Instant, now: @escaping () -> ContinuousClock.Instant,
               onReady: @escaping @MainActor () -> Void) {
        guard !busy else { return }
        transition = .starting
        issue = nil
        let id = UUID()
        attempt = id
        deadline = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            if self?.attempt == id { self?.stop() }
        }
        Task { [self] in
            do {
                let handle = try StayAwakeIntent.lock(control.directory)
                lock = handle
                guard try StayAwakeIntent.read(control.directory) == nil else { return uncertain() }
                let status = await control.read()
                guard transition == .starting else { return finish() }
                guard status == false else {
                    return finish("Sleep is already disabled or unavailable. Check the Mac’s power settings.")
                }
                let seconds = Int(now().duration(to: end).components.seconds)
                guard seconds > 0 else { return finish("The timer expired before authorization.") }
                let record = StayAwakeIntent(seconds: seconds)
                try record.save(control.directory)
                intent = record
                close = try control.start(seconds, handle) { [weak self] signal in
                    Task { @MainActor in
                        guard let self, self.attempt == id else { return }
                        switch signal {
                        case .ready:
                            guard self.transition == .starting else { return }
                            let verified = await self.verify(true)
                            guard self.attempt == id, self.transition == .starting else { return }
                            guard verified, now() < end else {
                                self.issue = "Couldn’t confirm closed-lid mode."
                                self.stop()
                                return
                            }
                            self.active = true
                            self.transition = nil
                            onReady()
                        case .ended:
                            self.close = nil
                            if self.transition == .starting {
                                self.issue = "Closed-lid mode wasn’t authorized or couldn’t start."
                            } else if self.active, now().advanced(by: .seconds(2)) < end {
                                self.issue = "Closed-lid mode ended early. Check the Mac’s sleep settings."
                            }
                            self.active = false
                            self.transition = .stopping
                            await self.reconcile(self.issue)
                        }
                    }
                }
            } catch {
                if intent != nil { await reconcile("Couldn’t request closed-lid mode.") }
                else { uncertain("Couldn’t verify the previous Stay Awake request. Check sleep settings.") }
            }
        }
    }

    /// Stop and shutdown can only release an existing authorization. They
    /// must never produce a new prompt, including after a crash.
    func stop() {
        guard active || transition == .starting || mayRepair else { return }
        mayRepair = false
        transition = .stopping
        active = false
        close?()
        close = nil
    }

    func recover(authorized: Bool = false) {
        if active {
            if authorized { stop(); return }
            let id = attempt
            Task {
                let ok = await verify(true)
                if !ok, attempt == id, active {
                    issue = "The Mac’s sleep setting changed. Check sleep settings."
                    stop()
                }
            }
            return
        }
        guard transition == nil || transition == .uncertain else { return }
        do {
            let record = try StayAwakeIntent.read(control.directory)
            guard record != nil || transition == .uncertain else { return }
            let handle = try StayAwakeIntent.lock(control.directory)
            guard try StayAwakeIntent.read(control.directory) == record else { return uncertain() }
            intent = record
            lock = handle
            mayRepair = authorized && record != nil
            transition = .stopping
            let id = UUID()
            attempt = id
            Task { [self] in
                let status = await control.read()
                do {
                    guard try StayAwakeIntent.read(control.directory) == record else { return uncertain() }
                    // Another copy can finish cleanup while we wait for its lock.
                    // A missing intent can settle read-only but never permits a write.
                    guard record != nil else {
                        if status == false { return finish() }
                        return uncertain("No matching record. Verify the Mac’s sleep setting manually.")
                    }
                    if status == false { return clear(nil) }
                    guard status == true else { return uncertain() }
                    guard mayRepair else {
                        return uncertain("Sleep is disabled on this Mac. Another app may be keeping it awake.")
                    }
                    close = try control.repair(handle) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.attempt == id else { return }
                            self.close = nil
                            self.mayRepair = false
                            await self.reconcile(nil)
                        }
                    }
                } catch { uncertain() }
            }
        } catch {
            uncertain("Another authorization may be pending or recovery is unavailable. Recheck sleep settings.")
        }
    }

    private func verify(_ expected: Bool) async -> Bool {
        for wait in [0, 200, 600, 1_200] {
            if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
            if await control.read() == expected { return true }
        }
        return false
    }

    private func reconcile(_ message: String?) async {
        guard await verify(false) else { return uncertain() }
        clear(message)
    }

    private func clear(_ message: String?) {
        do {
            guard let intent else { return uncertain() }
            try intent.clear(control.directory)
            finish(message)
        } catch { uncertain() }
    }

    private func uncertain(_ message: String? = nil) {
        finish(message)
        transition = .uncertain
    }

    func clearIssue() { if !busy { issue = nil } }

    func warnPending() { timedOut = true }

    private func finish(_ message: String? = nil) {
        deadline?.cancel()
        deadline = nil
        attempt = UUID()
        timedOut = false
        intent = nil
        mayRepair = false
        lock = nil
        close = nil
        active = false
        transition = nil
        issue = message
    }
}
