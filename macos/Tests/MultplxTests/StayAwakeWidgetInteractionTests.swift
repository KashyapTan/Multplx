import SwiftUI
import Testing
@testable import Multplx

/// Exercise the widget with a frozen clock and local notification centers.
/// No power or closed-lid operation in these tests uses the system driver.
@MainActor private final class TimerFixture {
    let name = "WidgetTimer-" + UUID().uuidString
    let events = NotificationCenter()
    var now = ContinuousClock.now
    var acquired: [Int] = []
    var released: [UInt32] = []
    var failRelease: UInt32?
    var disabled = false
    var repairs = 0
    var pendingSeconds: Int?
    var directory: URL { URL.temporaryDirectory.appending(path: name) }
    let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: name))
    }

    lazy var session: StayAwakeSession = {
        let power = StayAwakePower(acquire: { [unowned self] _, seconds in
            acquired.append(seconds)
            return UInt32(acquired.count)
        }, release: { [unowned self] id in
            released.append(id)
            return id != failRelease
        })
        let lid = StayAwakePowerControl(directory: directory, read: { [weak self] in self?.disabled },
            launch: { [weak self] seconds, event in
                self?.pendingSeconds = seconds
                return { event(.ended) }
            }, restore: { [weak self] done in
                self?.repairs += 1
                self?.disabled = false
                done()
            })
        return StayAwakeSession(power: power, lid: lid, now: { [unowned self] in now },
                                application: events, workspace: { [events] in events })
    }()

    func cleanUp() {
        failRelease = nil
        session.stop()
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: directory)
    }

    func mount(_ size: CGSize, folded: Bool = false) throws -> HostedView<some View> {
        try #require(!Notices.Delivery.system.available)
        let host = NativeHostStore(home: directory.appending(path: "Workspace"))
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults, awake: session)
        let context = WidgetContext(workspace: workspace, snapshot: .preview, size: size,
                                    collapsed: folded, stale: false)
        let content = StayAwakeWidget(context: context).buttonStyle(.plain).environment(\.accessibilityEnabled, true)
        return HostedView(content, width: size.width, height: size.height)
    }

    func start(minutes: Int) throws {
        let duration = try #require(StayAwakeDuration(hours: 0, minutes: minutes))
        let prompt = try #require(StayAwakePrompt.propose(in: session, selected: duration, demo: false, closed: false))
        session.confirm(prompt.request)
        #expect(acquired == [minutes * 60, minutes * 60])
    }
}

@Suite(.serialized) @MainActor
struct StayAwakeWidgetInteractionTests {
    private nonisolated static let sizes = [CGSize(width: 192, height: 152), CGSize(width: 456, height: 420)]

    @Test(arguments: sizes)
    func setupValidatesZeroAndWrapsMinutesBeforeSelectingAPreset(size: CGSize) async throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanUp() }
        let view = try fixture.mount(size)
        defer { view.close() }

        func fields() -> [String] {
            view.views(NSTextField.self).filter(\.isEditable).map(\.stringValue)
        }
        func canStart() -> Bool? {
            view.widgetElements().first { $0.id == "awake.start" }?.isEnabled
        }
        try await view.wait(for: "one-hour timer setup") { fields() == ["01", "00"] && canStart() == true }
        try await view.pressWidget("Decrease hours")
        try await view.wait(for: "invalid zero duration") { fields() == ["00", "00"] && canStart() == false }
        try await view.pressWidget("Decrease minutes")
        try await view.wait(for: "minute wrap") { fields() == ["00", "59"] && canStart() == true }
        try await view.pressWidget("Set timer to 30 minutes")
        try await view.wait(for: "half-hour preset") { fields() == ["00", "30"] }
        #expect(fixture.acquired.isEmpty)
        #expect(!fixture.session.needsCleanup)
    }

    @Test(arguments: sizes + [CGSize(width: 96, height: 24)])
    func activeTimerStopsAndOnlyRetriesUnreleasedAssertions(size: CGSize) async throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanUp() }
        try fixture.start(minutes: 15)
        fixture.now += .seconds(61)
        let folded = size.height == 24
        let view = try fixture.mount(size, folded: folded)
        defer { view.close() }
        #expect(fixture.session.remaining == 839)
        if folded {
            try await view.wait(for: "folded countdown") {
                view.widgetElements().contains { $0.id == "awake.remaining" && $0.value.contains("00:13:59") }
            }
        } else {
            fixture.failRelease = 2
        }
        try await view.pressWidget("Stop Stay Awake")
        try await view.wait(for: "both release attempts") { fixture.released == [1, 2] }
        if !folded {
            #expect(fixture.session.cleanupUnconfirmed)
            fixture.failRelease = nil
            try await view.pressWidget("Retry stopping Stay Awake")
            try await view.wait(for: "single retained assertion released") { fixture.released == [1, 2, 2] }
        }
        try await view.wait(for: "timer setup after stop") {
            view.widgetElements().contains { folded ? $0.value.contains("Stay Awake is off") : $0.id == "awake.start" }
        }
        #expect(!fixture.session.needsCleanup)
        #expect(fixture.session.remaining == 0)
        #expect(fixture.repairs == 0)
    }

    @Test func minimumFoldedTimerAnnouncesRemainingTimeAndClearsOnWakeAfterExpiry() async throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanUp() }
        try fixture.start(minutes: 1)
        fixture.now += .seconds(51)
        let tile = TaskTilePlacement(width: 96, height: 36)
        let size = WidgetFrameMetrics(tile, collapsed: true).available
        let view = try fixture.mount(size, folded: true)
        defer { view.close() }
        try await view.wait(for: "last nine seconds") {
            view.widgetElements().contains { $0.id == "awake.remaining" && $0.value.contains("00:00:09") }
        }
        fixture.now += .seconds(10)
        fixture.events.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await view.wait(for: "off after expiry") {
            view.widgetElements().contains { $0.value.contains("Stay Awake is off") }
        }
        #expect(fixture.released == [1, 2])
        #expect(!fixture.session.needsCleanup)
    }

    @Test(arguments: [false, true])
    func pendingModeChangeCanBeCancelledOrStoppedWithoutWaitingForAuthorization(stop: Bool) async throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanUp() }
        try fixture.start(minutes: 15)
        fixture.now += .seconds(60)
        let session = fixture.session
        let change = try #require(StayAwakePrompt.propose(in: session, selected: nil, demo: false, closed: true))
        session.confirm(change.request)
        let view = try fixture.mount(CGSize(width: 192, height: 152))
        defer { view.close() }
        try await view.wait(for: "pending change with accessible idle timer") {
            fixture.pendingSeconds == 840 && view.widgetElements().contains { $0.id == "awake.stop" }
        }
        try await view.pressWidget(stop ? "Stop the idle timer" : "Cancel the timer change")
        try await view.wait(for: "mode change cancelled") { session.transition == nil }
        #expect(!session.closedLid)
        #expect(session.remaining == (stop ? 0 : 840))
        #expect(fixture.released == (stop ? [1, 2] : []))
        #expect(fixture.repairs == 0)
        #expect(try StayAwakeIntent.read(fixture.directory) == nil)
    }

    @Test(arguments: sizes)
    func interruptedSessionRequiresExplicitRestoreBeforeReturningToSetup(size: CGSize) async throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanUp() }
        let record = StayAwakeIntent(seconds: 600)
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try record.save(fixture.directory)
        fixture.disabled = true
        fixture.session.recover()
        let view = try fixture.mount(size)
        defer { view.close() }
        try await view.wait(for: "restore action") {
            view.widgetElements().contains { $0.id == "awake.restore" }
        }
        #expect(fixture.session.cleanupUnconfirmed)
        #expect(fixture.repairs == 0)
        #expect(try StayAwakeIntent.read(fixture.directory) == record)
        #expect(!view.widgetElements().contains { $0.id == "awake.start" })
        try await view.pressWidget("Open lid and restore sleep on this Mac")
        try await view.wait(for: "setup after confirmed repair") {
            view.widgetElements().contains { $0.id == "awake.start" }
        }
        #expect(fixture.repairs == 1)
        #expect(!fixture.session.needsCleanup)
        #expect(try StayAwakeIntent.read(fixture.directory) == nil)
        #expect(fixture.acquired.isEmpty)
    }
}
