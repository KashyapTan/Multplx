import AppKit
import Testing
@testable import Multplx

@MainActor private final class PowerFixture {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let events = NotificationCenter()
    var now = ContinuousClock.now
    var state: Bool? = false
    var signal: StayAwakePowerControl.Event?
    var started: [Int] = []
    var idleLimits: [Int] = []
    var repairs = 0
    var closes = 0
    var recorded = false
    var allowClose = true
    var promptError = false
    var readSuspension: CheckedContinuation<Void, Never>?
    var pauseRead = false
    var cancelled = false

    func session() -> StayAwakeSession {
        let lid = StayAwakePowerControl(directory: folder, read: {
            if self.pauseRead {
                self.pauseRead = false
                await withCheckedContinuation { self.readSuspension = $0 }
            }
            return self.state
        }, launch: { seconds, signal in
            self.started.append(seconds)
            self.recorded = try StayAwakeIntent.read(self.folder) != nil
            if self.promptError { throw CancellationError() }
            self.signal = signal
            return {
                self.closes += 1
                if self.allowClose {
                    self.state = false
                    signal(.ended)
                }
            }
        }, restore: { done in
            self.repairs += 1
            if self.cancelled { throw CancellationError() }
            self.state = false
            done()
        })
        let power = StayAwakePower(acquire: { _, seconds in
            self.idleLimits.append(seconds)
            return UInt32(self.idleLimits.count)
        }, release: { _ in true })
        return StayAwakeSession(power: power, lid: lid, now: { self.now },
                                application: events, workspace: { self.events })
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func request(_ timer: StayAwakeSession, closed: Bool = true) throws {
        let duration = try #require(StayAwakeDuration(hours: 0, minutes: 2))
        let request = try #require(timer.propose(duration, demo: false, closedLid: closed))
        timer.confirm(request)
    }

    func wait(_ test: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !test(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(test())
    }

    func activate(_ timer: StayAwakeSession) async throws {
        try request(timer)
        try await wait { signal != nil }
        #expect(recorded)
        #expect(!timer.closedLid)
        state = true
        signal?(.ready)
        try await wait { timer.closedLid }
    }

    func marker() throws {
        let lock = try StayAwakeIntent.lock(folder)
        defer { try? lock.close() }
        try StayAwakeIntent(seconds: 60).save(folder)
    }
}

@Test @MainActor func stayAwakePowerRefusesUnknownAndUnrelatedHoldsWithoutPrompt() async throws {
    for state: Bool? in [nil, true] {
        let fake = PowerFixture()
        defer { fake.remove() }
        fake.state = state
        let timer = fake.session()
        timer.recover()
        timer.restore()
        try fake.request(timer)
        try await fake.wait { timer.transition == nil }
        #expect(timer.error != nil)
        #expect(fake.started.isEmpty)
        #expect(fake.repairs == 0)
        #expect(fake.state == state)
        #expect(try StayAwakeIntent.read(fake.folder) == nil)
    }
}

@Test @MainActor func stayAwakePowerSwitchPreservesDeadlineAndRejectsStaleConfirmation() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    let timer = fake.session()
    try fake.request(timer, closed: false)
    fake.now += .seconds(40)
    let longer = try #require(StayAwakeDuration(hours: 2, minutes: 0))
    let request = try #require(timer.propose(longer, demo: false, closedLid: true))
    #expect(request.seconds == 80)
    fake.now += .seconds(6)
    timer.confirm(request)
    try await fake.wait { fake.signal != nil }
    #expect(fake.started == [74])
    fake.now += .seconds(10)
    fake.state = true
    fake.signal?(.ready)
    try await fake.wait { timer.closedLid }
    #expect(timer.remaining == 64)
    timer.restore()
    try await fake.wait { timer.transition == nil }
    #expect(!timer.closedLid)
    #expect(timer.remaining == 64)
    #expect(fake.idleLimits == [120, 120])
    timer.confirm(request)
    #expect(fake.started == [74])
    #expect(timer.stop())
    #expect(try StayAwakeIntent.read(fake.folder) == nil)
}

@Test @MainActor func stayAwakePowerCancellationDuringReadAndAuthorizationNeverStartsTimer() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    let timer = fake.session()
    fake.pauseRead = true
    try fake.request(timer)
    try await fake.wait { fake.readSuspension != nil }
    timer.stop()
    fake.readSuspension?.resume()
    try await fake.wait { !timer.needsCleanup }
    #expect(fake.started.isEmpty)
    fake.promptError = true
    try fake.request(timer)
    try await fake.wait { timer.transition == nil }
    #expect(timer.duration == nil)
    #expect(timer.error != nil)
    #expect(fake.idleLimits.isEmpty)
    #expect(try StayAwakeIntent.read(fake.folder) == nil)
}

@Test @MainActor func stayAwakePowerLateSignalsNeverRearmAnExpiredOrCancelledTimer() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    let timer = fake.session()
    try fake.request(timer)
    try await fake.wait { fake.signal != nil }
    let old = try #require(fake.signal)
    fake.now += .seconds(121)
    fake.state = true
    old(.ready)
    try await fake.wait { !timer.needsCleanup }
    #expect(fake.closes == 1)
    #expect(fake.idleLimits.isEmpty)
    fake.signal = nil
    try await fake.activate(timer)
    old(.ended)
    await Task.yield()
    #expect(timer.closedLid)
    fake.now += .seconds(120)
    timer.recover()
    try await fake.wait { !timer.needsCleanup }
    #expect(fake.closes == 2)
}

@Test @MainActor func stayAwakePowerReadsCrashMarkerWithoutElevationAndChecksRestore() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    let timer = fake.session()
    try fake.marker()
    fake.state = true
    timer.recover()
    try await fake.wait { timer.cleanupUnconfirmed }
    #expect(fake.started.isEmpty && fake.repairs == 0)
    #expect(timer.cleanupMessage != nil)
    #expect(!timer.stop())
    #expect(fake.repairs == 0)
    fake.cancelled = true
    timer.restore()
    try await fake.wait { timer.cleanupUnconfirmed }
    #expect(fake.repairs == 1)
    #expect(try StayAwakeIntent.read(fake.folder) != nil)
    fake.cancelled = false
    timer.restore()
    try await fake.wait { !timer.needsCleanup }
    #expect(fake.repairs == 2)
    #expect(try StayAwakeIntent.read(fake.folder) == nil)
}

@Test @MainActor func stayAwakePowerWillNotRestoreWithUnknownStatusOrCompetingOwner() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    try fake.marker()
    let lock = try StayAwakeIntent.lock(fake.folder)
    let timer = fake.session()
    fake.state = true
    timer.restore()
    #expect(timer.cleanupUnconfirmed)
    try lock.close()
    fake.state = nil
    timer.restore()
    try await fake.wait { timer.cleanupUnconfirmed }
    #expect(fake.repairs == 0)
    #expect(try StayAwakeIntent.read(fake.folder) != nil)
    fake.state = false
    timer.recover()
    try await fake.wait { !timer.needsCleanup }
    #expect(fake.repairs == 0)
}

@Test @MainActor func stayAwakePowerQuitDeadlineCannotSettlePendingAuthorization() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    let timer = fake.session()
    fake.allowClose = false
    try fake.request(timer)
    try await fake.wait { fake.signal != nil }
    #expect(!(await timer.prepareToQuit(timeout: .zero)))
    #expect(timer.cleanupUnconfirmed)
    #expect(try StayAwakeIntent.read(fake.folder) != nil)
    fake.signal?(.ready)
    fake.signal?(.ended)
    try await fake.wait { !timer.needsCleanup }
    #expect(timer.duration == nil)
    #expect(fake.idleLimits.isEmpty)
}

@Test @MainActor func stayAwakePowerMissingRecordAfterLockContentionOnlySettlesIfOff() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    try fake.marker()
    let lock = try StayAwakeIntent.lock(fake.folder)
    let timer = fake.session()
    fake.state = true
    timer.recover()
    #expect(timer.cleanupUnconfirmed)
    let record = try #require(try StayAwakeIntent.read(fake.folder))
    try record.clear(fake.folder)
    try lock.close()
    timer.restore()
    try await fake.wait { timer.cleanupUnconfirmed }
    #expect(fake.repairs == 0)
    fake.state = false
    timer.restore()
    try await fake.wait { !timer.needsCleanup }
    #expect(fake.repairs == 0)
}

@Test @MainActor func stayAwakePowerQuitDuringRestoreReadRevokesApproval() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    try fake.marker()
    fake.pauseRead = true
    fake.state = true
    let timer = fake.session()
    timer.restore()
    try await fake.wait { fake.readSuspension != nil }
    #expect(!(await timer.prepareToQuit(timeout: .zero)))
    fake.readSuspension?.resume()
    try await fake.wait { timer.transition == .uncertain }
    #expect(fake.repairs == 0)
    #expect(try StayAwakeIntent.read(fake.folder) != nil)
}

@Test @MainActor func stayAwakePowerUnexpectedExitReportsChangeAndDoesNotStaleNextTimer() async throws {
    let fake = PowerFixture()
    defer { fake.remove() }
    let timer = fake.session()
    try await fake.activate(timer)
    fake.state = false
    fake.signal?(.ended)
    try await fake.wait { !timer.closedLid && timer.transition == nil }
    #expect(timer.error != nil)
    #expect(timer.duration != nil)
    #expect(timer.stop())
    try fake.request(timer, closed: false)
    #expect(timer.error == nil)
    #expect(timer.stop())
}
