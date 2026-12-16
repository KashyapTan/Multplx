import AppKit
import IOKit.pwr_mgt
import Testing
@testable import Multplx

@MainActor private final class AwakeFixture {
    var now = ContinuousClock.now
    let events = NotificationCenter()
    var types: [String] = []
    var limits: [Int] = []
    var released: [IOPMAssertionID] = []
    var failAcquire: Int?
    var failRelease: IOPMAssertionID?

    func session() -> StayAwakeSession {
        let power = StayAwakePower(acquire: { [self] type, seconds in
            types.append(type)
            limits.append(seconds)
            return types.count == failAcquire ? nil : IOPMAssertionID(types.count)
        }, release: { [self] id in
            released.append(id)
            return id != failRelease
        })
        return StayAwakeSession(power: power, now: { self.now }, application: events, workspace: { self.events })
    }
}

@Test func stayAwakeWidgetBoundsAndFormatsDurations() {
    #expect(StayAwakeDuration(hours: 0, minutes: 0) == nil)
    #expect(StayAwakeDuration(hours: -1, minutes: 1) == nil)
    #expect(StayAwakeDuration(hours: Int.max, minutes: Int.max) == nil)
    #expect(StayAwakeDuration(hours: 24, minutes: 0) == nil)
    #expect(StayAwakeDuration(hours: 0, minutes: 60) == nil)
    #expect(StayAwakeDuration(hours: 1, minutes: -1) == nil)
    #expect(StayAwakeDuration(hours: 23, minutes: 59)?.seconds == 86_340)
    #expect(StayAwakeDuration(hours: 0, minutes: 1)?.label == "1 min")
    #expect(StayAwakeDuration(hours: 1, minutes: 5)?.label == "1 hr 5 min")
    #expect(StayAwakeDuration.countdown(3601) == "01:00:01")
    #expect(StayAwakeDuration.countdown(0) == "00:00:00")
}

@Test @MainActor func stayAwakeWidgetRequiresCurrentConfirmationAndStopsOnce() throws {
    let fake = AwakeFixture()
    let session = fake.session()
    let duration = try #require(StayAwakeDuration(hours: 1, minutes: 5))
    #expect(session.propose(duration, demo: true) == nil)
    let stale = try #require(session.propose(duration, demo: false))
    session.stop() // Widget hidden or disabled before the alert is answered.
    session.confirm(stale)
    let request = try #require(session.propose(duration, demo: false))
    #expect(fake.types.isEmpty)
    session.confirm(request)
    session.confirm(request)
    #expect(session.propose(duration, demo: false) == nil)
    #expect(fake.types == [kIOPMAssertPreventUserIdleSystemSleep, kIOPMAssertPreventUserIdleDisplaySleep])
    #expect(fake.limits == [3900, 3900])
    #expect(session.remaining == 3900)
    fake.now += .milliseconds(1999)
    #expect(session.remaining == 3899)
    session.stop()
    session.stop()
    session.confirm(request)
    #expect(session.duration == nil)
    #expect(session.remaining == 0)
    #expect(fake.released == [1, 2])
}

@Test @MainActor func stayAwakeWidgetCountsSleepAndCleansUpOnWakeAndQuit() throws {
    let fake = AwakeFixture()
    let session = fake.session()
    let duration = try #require(StayAwakeDuration(hours: 0, minutes: 1))
    session.confirm(try #require(session.propose(duration, demo: false)))
    fake.now += .seconds(59)
    fake.events.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(session.remaining == 1)
    #expect(fake.released.isEmpty)
    fake.now += .seconds(20)
    fake.events.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(session.duration == nil)
    #expect(fake.released == [1, 2])
    session.confirm(try #require(session.propose(duration, demo: false)))
    fake.events.post(name: NSApplication.willTerminateNotification, object: nil)
    #expect(session.duration == nil)
    #expect(fake.released == [1, 2, 3, 4])
}

@Test @MainActor func stayAwakeWidgetRollsBackPartialStartAndRetriesOnlyOutstandingRelease() throws {
    let duration = try #require(StayAwakeDuration(hours: 1, minutes: 0))
    let fake = AwakeFixture()
    let session = fake.session()
    fake.failAcquire = 1
    session.confirm(try #require(session.propose(duration, demo: false)))
    #expect(session.error != nil)
    #expect(fake.released.isEmpty)
    fake.failAcquire = 3
    session.confirm(try #require(session.propose(duration, demo: false)))
    #expect(session.error != nil)
    #expect(session.duration == nil)
    #expect(fake.released == [2])
    session.confirm(try #require(session.propose(duration, demo: false)))
    #expect(session.error == nil)
    fake.failRelease = 4
    session.stop()
    #expect(session.error != nil)
    #expect(session.duration == duration)
    #expect(fake.released == [2, 4, 5])
    fake.failRelease = nil
    session.stop()
    #expect(session.duration == nil)
    #expect(session.error == nil)
    #expect(fake.released == [2, 4, 5, 4])
}

@Test @MainActor func stayAwakeWidgetPartialFailureRemainsRetryableUntilExpiry() throws {
    let fake = AwakeFixture()
    let session = fake.session()
    let duration = try #require(StayAwakeDuration(hours: 0, minutes: 2))
    fake.failAcquire = 2
    fake.failRelease = 1
    session.confirm(try #require(session.propose(duration, demo: false)))
    #expect(fake.released == [1])
    #expect(session.cleanupMessage != nil)
    #expect(session.propose(duration, demo: false) == nil)
    #expect(!session.stop())
    fake.now += .seconds(121)
    fake.events.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(session.duration == nil)
    #expect(session.cleanupMessage == nil)
    #expect(session.stop())
    #expect(fake.released == [1, 1, 1])
}
