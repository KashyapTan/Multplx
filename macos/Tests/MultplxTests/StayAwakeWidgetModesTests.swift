import Foundation
import Testing
@testable import Multplx

@MainActor struct StayAwakeWidgetModesTests {
    @Test func normalConsentUsesTheSelectedDurationWithoutAcquiringPower() throws {
        var requested: [Int] = []
        let session = StayAwakeSession(power: StayAwakePower(acquire: { _, seconds in
            requested.append(seconds)
            return nil
        }, release: { _ in false }))
        let selected = try #require(StayAwakeDuration(hours: 1, minutes: 10))
        #expect(StayAwakePrompt.propose(in: session, selected: selected, demo: true, closed: false) == nil)
        #expect(StayAwakePrompt.propose(in: session, selected: nil, demo: false, closed: false) == nil)
        let prompt = try #require(StayAwakePrompt.propose(in: session, selected: selected, demo: false, closed: false))
        #expect(!prompt.switching)
        #expect(prompt.message.contains(selected.label))
        #expect(prompt.message.contains("Closing the lid"))
        #expect(!prompt.message.contains("administrator"))
        #expect(requested.isEmpty)
        session.stop()
        session.confirm(prompt.request)
        #expect(requested.isEmpty)
    }

    @Test func changingToClosedLidReviewsTheActualRemainderWithoutLaunchingAnAuthorization() throws {
        let events = NotificationCenter()
        var now = ContinuousClock.now
        var authorizations = 0
        let settings = StayAwakePowerControl(
            directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            read: { false },
            launch: { _, event in
                authorizations += 1
                event(.ready)
                return { event(.ended) }
            },
            restore: { done in authorizations += 1; done() }
        )
        let idle = StayAwakePower(acquire: { _, _ in 1 }, release: { _ in true })
        let session = StayAwakeSession(power: idle, lid: settings, now: { now },
                                       application: events, workspace: { events })
        defer { session.stop() }
        let selected = try #require(StayAwakeDuration(hours: 1, minutes: 0))
        #expect(StayAwakePrompt.propose(in: session, selected: selected, demo: true, closed: true) == nil)
        let start = try #require(StayAwakePrompt.propose(in: session, selected: selected, demo: false, closed: true))
        #expect(!start.switching && start.request.closedLid)
        for required in ["whole Mac", "administrator", "manual Sleep", "battery", "restart", "Open lid", selected.label] {
            #expect(start.message.contains(required))
        }
        #expect(session.duration == nil)
        session.confirm(try #require(session.propose(selected, demo: false)))
        now += .seconds(1_500)
        let change = try #require(StayAwakePrompt.propose(in: session, selected: nil, demo: false, closed: true))
        #expect(change.switching && change.request.closedLid)
        #expect(change.request.seconds == 2_100)
        #expect(change.message.contains("00:35:00"))
        #expect(!session.closedLid && session.remaining == 2_100)
        session.stop()
        session.confirm(change.request)
        #expect(session.transition == nil)
        #expect(authorizations == 0)
    }

    @Test func cancellingPendingModeChangeLeavesTheOriginalTimerRunning() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let events = NotificationCenter()
        var settingsEnabled = false
        var releases = 0
        let control = StayAwakePowerControl(
            directory: directory, read: { settingsEnabled },
            launch: { _, event in
                settingsEnabled = true
                event(.ready)
                return { settingsEnabled = false; event(.ended) }
            }, restore: { _ in Issue.record("Cancel must not request repair") }
        )
        let idle = StayAwakePower(acquire: { _, _ in 1 }, release: { _ in releases += 1; return true })
        let session = StayAwakeSession(power: idle, lid: control, application: events, workspace: { events })
        defer { session.stop() }
        let duration = try #require(StayAwakeDuration(hours: 0, minutes: 15))
        session.confirm(try #require(session.propose(duration, demo: false)))
        let change = try #require(StayAwakePrompt.propose(in: session, selected: nil, demo: false, closed: true))
        session.confirm(change.request)
        #expect(session.transition == .starting)
        StayAwakePrompt.cancelModeChange(in: session)
        let deadline = ContinuousClock.now + .seconds(2)
        while session.transition != nil {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.duration == duration && !session.closedLid)
        #expect(releases == 0)
        #expect(!settingsEnabled)
        #expect(session.stop())
        #expect(releases == 2)
    }

    @Test func foldingNeverStopsAnActiveTimerButHidingAndDisablingDo() throws {
        let name = "timer-layout-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let events = NotificationCenter()
        var next: UInt32 = 0
        var released: [UInt32] = []
        let power = StayAwakePower(acquire: { _, _ in next += 1; return next },
                                    release: { id in released.append(id); return true })
        let session = StayAwakeSession(power: power, application: events, workspace: { events })
        let widgets = WorkspaceWidgets(defaults: defaults, awake: session)
        let duration = try #require(StayAwakeDuration(hours: 0, minutes: 15))
        var layout = WidgetLayout()
        for change in ["hide", "disable", "home"] {
            layout.enable(.stayAwake, true)
            widgets.activate("home", layout: layout)
            let prompt = try #require(StayAwakePrompt.propose(in: session, selected: duration, demo: false, closed: false))
            session.confirm(prompt.request)
            layout[.stayAwake].collapsed.toggle()
            widgets.activate("home", layout: layout)
            #expect(session.duration == duration)
            if change == "hide" { layout[.stayAwake].hidden = true }
            if change == "disable" { layout.enable(.stayAwake, false) }
            widgets.activate(change == "home" ? "other" : "home", layout: layout)
            #expect(session.duration == nil)
        }
        #expect(released == [1, 2, 3, 4, 5, 6])
    }

    @Test func recoveryBadgeReservesItsHitTargetEvenAtTheMinimumFoldedWidth() {
        for width in stride(from: 96, through: 480, by: 4) {
            let card = TaskTilePlacement(width: CGFloat(width), height: 36)
            let original = WidgetFrameMetrics(card, collapsed: true)
            let warning = WidgetFrameMetrics(card, collapsed: true, warning: true)
            #expect(warning.available.width > 0)
            #expect(warning.available.width + 24 == original.available.width)
            #expect(warning.available.height == 24)
        }
    }
}
